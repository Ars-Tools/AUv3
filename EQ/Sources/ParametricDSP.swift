//
//  ParametricDSP.swift
//  AUv3.EQ — Multi-Band Parametric Equalizer (`MUTE.FSP` + `MUCE.Auxiliary` + C11 `/ a0`-Last)
//

import AudioToolbox
import Auxiliary
import DSP
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization
import Visualizers

public enum ParametricFilterShape: Int, CaseIterable, Identifiable, Sendable {
    case highPass  = 0
    case lowShelf  = 1
    case peaking   = 2
    case highShelf = 3
    case lowPass   = 4
    case notch     = 5

    public var id: Int { rawValue }

    public var label: String {
        switch self {
        case .highPass:  return "HPF"
        case .lowShelf:  return "Low Shelf"
        case .peaking:   return "Bell"
        case .highShelf: return "High Shelf"
        case .lowPass:   return "LPF"
        case .notch:     return "Notch"
        }
    }

    public var usesGainDB: Bool {
        switch self {
        case .lowShelf, .peaking, .highShelf:
            return true
        case .highPass, .lowPass, .notch:
            return false
        }
    }
}

public struct ParametricBand: Identifiable, Equatable, Sendable {
    public let id: Int
    public var isEnabled: Bool
    public var shape: ParametricFilterShape
    public var frequencyHz: Double
    public var gainDB: Double
    public var q: Double

    public init(
        id: Int,
        isEnabled: Bool = true,
        shape: ParametricFilterShape,
        frequencyHz: Double,
        gainDB: Double = 0.0,
        q: Double = 0.7071
    ) {
        self.id = id
        self.isEnabled = isEnabled
        self.shape = shape
        self.frequencyHz = max(20.0, min(20_000.0, frequencyHz))
        self.gainDB = max(-24.0, min(24.0, gainDB))
        self.q = max(0.10, min(18.0, q))
    }

    public func makeBiquad(sampleRate: Double) -> Model.Biquad {
        guard isEnabled else {
            return .identity
        }
        let fs = max(8_000.0, sampleRate)
        let w0 = max(0.0002, min(0.495, frequencyHz / fs))
        let safeQ = max(0.10, min(18.0, q))
        let safeDB = max(-24.0, min(24.0, gainDB))

        switch shape {
        case .highPass:
            return Model.Biquad.HPF(ω₀: w0, Q: safeQ)
        case .lowShelf:
            return Model.Biquad.LSF(ω₀: w0, Q: safeQ, dB: safeDB)
        case .peaking:
            return Model.Biquad.PEQ(ω₀: w0, Q: safeQ, dB: safeDB)
        case .highShelf:
            return Model.Biquad.HSF(ω₀: w0, Q: safeQ, dB: safeDB)
        case .lowPass:
            return Model.Biquad.LPF(ω₀: w0, Q: safeQ)
        case .notch:
            return Model.Biquad.BSF(ω₀: w0, Q: safeQ)
        }
    }

    public static func defaultFiveBands() -> [ParametricBand] {
        [
            ParametricBand(id: 0, isEnabled: true, shape: .lowShelf, frequencyHz: 65.0, gainDB: 0.0, q: 0.75),
            ParametricBand(id: 1, isEnabled: true, shape: .peaking, frequencyHz: 220.0, gainDB: 0.0, q: 1.00),
            ParametricBand(id: 2, isEnabled: true, shape: .peaking, frequencyHz: 850.0, gainDB: 0.0, q: 1.10),
            ParametricBand(id: 3, isEnabled: true, shape: .peaking, frequencyHz: 3_000.0, gainDB: 0.0, q: 1.20),
            ParametricBand(id: 4, isEnabled: true, shape: .highShelf, frequencyHz: 9_000.0, gainDB: 0.0, q: 0.75),
        ]
    }
}

@Observable
public final class ParametricEQ: EffectProcessor, @unchecked Sendable {
    public let effectID = "eq.parametric"
    public let effectName = "Parametric EQ"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var bands: [ParametricBand] {
        didSet {
            guard !isSyncingFromRT else { return }
            syncBandsToRTAndEngine()
        }
    }

    public var outputGainDB: Double = 0.0 {
        didSet {
            guard !isSyncingFromRT else { return }
            let clamped = max(-24.0, min(24.0, outputGainDB))
            if clamped != outputGainDB { outputGainDB = clamped; return }
            rtOutputGainDB.write(clamped)
            rtOutputGainLinear.write(Float(pow(10.0, clamped / 20.0)))
        }
    }

    @ObservationIgnored public let bandCount: Int
    @ObservationIgnored private var isSyncingFromRT = false
    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let rtOutputGainDB = ScalarMailbox<Double>(0.0)
    @ObservationIgnored private let rtOutputGainLinear = ScalarMailbox<Float>(1.0)
    @ObservationIgnored private let rtBandScalars: [ScalarMailbox<Double>]
    @ObservationIgnored private let rtDirtyBandMask = Atomic<UInt32>(0)
    @ObservationIgnored private let rtAutomationDirty = Atomic<Bool>(false)

    @ObservationIgnored private var engine: EQFilterBank
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    /// Analyzer tap; with `spectrumChannels > 1` the plot shows the mean of per-channel power spectra.
    @ObservationIgnored public let spectrumTap: AudioTap
    @ObservationIgnored package var lastActiveChannelCount: Int { engine.lastActiveChannelCount }

    public init(
        bands: [ParametricBand] = ParametricBand.defaultFiveBands(),
        sampleRate: Double = 48_000.0,
        spectrumChannels: Int = 1
    ) {
        self.spectrumTap = AudioTap(capacityPowerOfTwo: 16_384, fftSize: 4_096, maxChannels: max(1, spectrumChannels))
        let initialBands = bands.isEmpty ? ParametricBand.defaultFiveBands() : bands
        self.bandCount = initialBands.count
        self.bands = initialBands
        self.sampleRate = max(8_000.0, sampleRate)

        var mailboxes: [ScalarMailbox<Double>] = []
        mailboxes.reserveCapacity(initialBands.count * 5)
        for b in initialBands {
            mailboxes.append(ScalarMailbox(b.isEnabled ? 1.0 : 0.0))
            mailboxes.append(ScalarMailbox(Double(b.shape.rawValue)))
            mailboxes.append(ScalarMailbox(b.frequencyHz))
            mailboxes.append(ScalarMailbox(b.gainDB))
            mailboxes.append(ScalarMailbox(b.q))
        }
        self.rtBandScalars = mailboxes
        self.engine = EQFilterBank(stages: initialBands.count, sampleRate: self.sampleRate)
        syncBandsToRTAndEngine()
    }

    private func syncBandsToRTAndEngine() {
        let n = min(bandCount, bands.count)
        for i in 0..<n {
            let base = i * 5
            let b = bands[i]
            rtBandScalars[base + 0].write(b.isEnabled ? 1.0 : 0.0)
            rtBandScalars[base + 1].write(Double(b.shape.rawValue))
            rtBandScalars[base + 2].write(b.frequencyHz)
            rtBandScalars[base + 3].write(b.gainDB)
            rtBandScalars[base + 4].write(b.q)
        }
        rtDirtyBandMask.store(0, ordering: .releasing)
        let sections = bands.prefix(bandCount).map { $0.makeBiquad(sampleRate: sampleRate) }
        engine.updateSections(sections)
    }

    /// Synchronize `@Observable` properties from lock-free RT parameter mailboxes when needed on control/UI access.
    package func syncModelFromRTIfNeeded() {
        guard rtAutomationDirty.exchange(false, ordering: .acquiringAndReleasing) else { return }
        isSyncingFromRT = true
        defer { isSyncingFromRT = false }

        let byp = rtBypass.read()
        if isBypassed != byp { isBypassed = byp }
        let outDB = rtOutputGainDB.read()
        if outputGainDB != outDB { outputGainDB = outDB }

        var updated = bands
        let n = min(bandCount, updated.count)
        for i in 0..<n {
            let base = i * 5
            let en = rtBandScalars[base + 0].read() >= 0.5
            let shRaw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(rtBandScalars[base + 1].read().rounded())))
            let sh = ParametricFilterShape(rawValue: shRaw) ?? .peaking
            let hz = rtBandScalars[base + 2].read()
            let db = rtBandScalars[base + 3].read()
            let qv = rtBandScalars[base + 4].read()
            updated[i] = ParametricBand(id: updated[i].id, isEnabled: en, shape: sh, frequencyHz: hz, gainDB: db, q: qv)
        }
        if bands != updated {
            bands = updated
        }
    }

    /// Wait-free, zero-allocation, zero-`@Observable` RT parameter write.
    @inline(__always)
    package func applyFastParameterRT(rel: Int, value: Float) -> Bool {
        if rel == 0 {
            rtBypass.write(value >= 0.5)
            rtAutomationDirty.store(true, ordering: .releasing)
            return true
        }
        if rel >= 1 && rel <= 5 * bandCount {
            let bandIdx = (rel - 1) / 5
            let field = (rel - 1) % 5
            let slotIdx = bandIdx * 5 + field
            switch field {
            case 0:
                rtBandScalars[slotIdx].write(value >= 0.5 ? 1.0 : 0.0)
            case 1:
                let raw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(value.rounded())))
                rtBandScalars[slotIdx].write(Double(raw))
            case 2:
                rtBandScalars[slotIdx].write(max(20.0, min(20_000.0, Double(value))))
            case 3:
                rtBandScalars[slotIdx].write(max(-24.0, min(24.0, Double(value))))
            case 4:
                rtBandScalars[slotIdx].write(max(0.10, min(18.0, Double(value))))
            default:
                return false
            }
            if bandIdx < 32 {
                _ = rtDirtyBandMask.bitwiseOr(1 << UInt32(bandIdx), ordering: .acquiringAndReleasing)
            }
            rtAutomationDirty.store(true, ordering: .releasing)
            return true
        }
        if rel == 1 + 5 * bandCount {
            let db = max(-24.0, min(24.0, Double(value)))
            rtOutputGainDB.write(db)
            rtOutputGainLinear.write(expf(Float(db) * 0.11512925464970229))
            rtAutomationDirty.store(true, ordering: .releasing)
            return true
        }
        return false
    }

    /// Wait-free, zero-allocation, zero-`@Observable` RT parameter read.
    @inline(__always)
    package func readFastParameterRT(rel: Int) -> Float? {
        if rel == 0 {
            return rtBypass.read() ? 1.0 : 0.0
        }
        if rel >= 1 && rel <= 5 * bandCount {
            return Float(rtBandScalars[rel - 1].read())
        }
        if rel == 1 + 5 * bandCount {
            return Float(rtOutputGainDB.read())
        }
        return nil
    }

    public func resetDefaults() {
        bands = ParametricBand.defaultFiveBands()
        outputGainDB = 0.0
    }

    public func responseCurveDB(frequenciesHz: [Double] = BiquadResponse.logFrequencies(count: 128)) -> [Double] {
        let sections = (0..<bandCount).map { i -> Model.Biquad in
            makeBandFromRTSlots(index: i).makeBiquad(sampleRate: sampleRate)
        }
        return BiquadResponse.magnitudeDB(
            sections: sections,
            frequenciesHz: frequenciesHz,
            sampleRate: sampleRate,
            additionalGainDB: rtOutputGainDB.read()
        )
    }

    @inline(__always)
    private func makeBandFromRTSlots(index: Int) -> ParametricBand {
        let base = index * 5
        let en = rtBandScalars[base + 0].read() >= 0.5
        let shRaw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(rtBandScalars[base + 1].read().rounded())))
        let sh = ParametricFilterShape(rawValue: shRaw) ?? .peaking
        let hz = rtBandScalars[base + 2].read()
        let db = rtBandScalars[base + 3].read()
        let qv = rtBandScalars[base + 4].read()
        return ParametricBand(id: index, isEnabled: en, shape: sh, frequencyHz: hz, gainDB: db, q: qv)
    }

    // MARK: - EffectProcessor Conformance

    public var parameterDescriptors: [ParameterDescriptor] {
        var list: [ParameterDescriptor] = []
        list.reserveCapacity(bandCount * 5 + 1)
        let shapeNames = ParametricFilterShape.allCases.map(\.label)
        for i in 0..<bandCount {
            let b = makeBandFromRTSlots(index: i)
            let idx = i + 1
            list.append(ParameterDescriptor(
                id: "band\(idx).enabled",
                name: "Band \(idx) On",
                unit: .boolean,
                range: 0...1,
                defaultValue: b.isEnabled ? 1 : 0
            ))
            list.append(ParameterDescriptor(
                id: "band\(idx).shape",
                name: "Band \(idx) Shape",
                unit: .indexed,
                range: 0...Double(shapeNames.count - 1),
                defaultValue: Double(b.shape.rawValue),
                valueStrings: shapeNames
            ))
            list.append(ParameterDescriptor(
                id: "band\(idx).freq",
                name: "Band \(idx) Freq",
                unit: .hertz,
                range: 20.0...20_000.0,
                defaultValue: b.frequencyHz,
                mapping: .logarithmic(20.0...20_000.0)
            ))
            list.append(ParameterDescriptor(
                id: "band\(idx).gain",
                name: "Band \(idx) Gain",
                unit: .decibels,
                range: -24.0...24.0,
                defaultValue: 0.0
            ))
            list.append(ParameterDescriptor(
                id: "band\(idx).q",
                name: "Band \(idx) Q",
                unit: .generic,
                unitLabel: "Q",
                range: 0.10...18.0,
                defaultValue: b.q,
                mapping: .logarithmic(0.10...18.0)
            ))
        }
        list.append(ParameterDescriptor(
            id: "outputGain",
            name: "Output Trim",
            unit: .decibels,
            range: -24.0...24.0,
            defaultValue: 0.0
        ))
        return list
    }

    public func parameterValue(for id: String) -> Double {
        if id == "outputGain" { return rtOutputGainDB.read() }
        for i in 0..<bandCount {
            let prefix = "band\(i + 1)."
            guard id.hasPrefix(prefix) else { continue }
            let field = id.dropFirst(prefix.count)
            let base = i * 5
            switch field {
            case "enabled": return rtBandScalars[base + 0].read() >= 0.5 ? 1.0 : 0.0
            case "shape":   return rtBandScalars[base + 1].read()
            case "freq":    return rtBandScalars[base + 2].read()
            case "gain":    return rtBandScalars[base + 3].read()
            case "q":       return rtBandScalars[base + 4].read()
            default:        break
            }
        }
        return 0.0
    }

    public func setParameterValue(_ value: Double, for id: String) {
        syncModelFromRTIfNeeded()
        if id == "outputGain" {
            outputGainDB = max(-24.0, min(24.0, value))
            return
        }
        for i in bands.indices {
            let prefix = "band\(bands[i].id + 1)."
            guard id.hasPrefix(prefix) else { continue }
            let field = id.dropFirst(prefix.count)
            switch field {
            case "enabled":
                bands[i].isEnabled = value >= 0.5
            case "shape":
                let raw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(value.rounded())))
                bands[i].shape = ParametricFilterShape(rawValue: raw) ?? .peaking
            case "freq":
                bands[i].frequencyHz = max(20.0, min(20_000.0, value))
            case "gain":
                bands[i].gainDB = max(-24.0, min(24.0, value))
            case "q":
                bands[i].q = max(0.10, min(18.0, value))
            default:
                break
            }
            return
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        syncModelFromRTIfNeeded()
        self.sampleRate = max(8_000.0, sampleRate)
        engine = EQFilterBank(stages: bandCount, sampleRate: self.sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        syncBandsToRTAndEngine()
    }

    public func reset() {
        engine.requestReset()
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if rtBypass.read() {
            spectrumTap.pushChannels(channels, count: frameCount)
            return
        }
        engine.syncMailboxToActiveRT()
        let dirtyMask = rtDirtyBandMask.exchange(0, ordering: .acquiringAndReleasing)
        if dirtyMask != 0 {
            let limit = min(32, bandCount)
            for i in 0..<limit where (dirtyMask & (1 << UInt32(i))) != 0 {
                let b = makeBandFromRTSlots(index: i)
                engine.setActiveSectionRT(at: i, b.makeBiquad(sampleRate: sampleRate))
            }
        }
        let linGain = rtOutputGainLinear.read()
        engine.process(channels: channels, frameCount: frameCount, outputGainLinear: linGain)
        spectrumTap.pushChannels(channels, count: frameCount)
    }
}
