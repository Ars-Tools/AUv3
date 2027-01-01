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
    /// Supported parametric band frequency range [Hz] (`16 Hz` covers 32' pipe organ C0 at `16.35 Hz`).
    public static let frequencyRangeHz: ClosedRange<Double> = 16.0...20_000.0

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
        self.frequencyHz = max(Self.frequencyRangeHz.lowerBound, min(Self.frequencyRangeHz.upperBound, frequencyHz))
        self.gainDB = max(-24.0, min(24.0, gainDB))
        self.q = max(0.10, min(18.0, q))
    }

    public func makeBiquad(sampleRate: Double) -> Model.Biquad {
        guard isEnabled else {
            return .identity
        }
        let fs = max(8_000.0, sampleRate)
        let w0 = max(1.0e-5, min(0.495, frequencyHz / fs))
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

    public var isBypassed: Bool {
        get {
            access(keyPath: \.isBypassed)
            return rtBypass.read()
        }
        set {
            guard rtBypass.read() != newValue else { return }
            withMutation(keyPath: \.isBypassed) {
                rtBypass.write(newValue)
            }
        }
    }

    public var bands: [ParametricBand] {
        get {
            access(keyPath: \.bands)
            return (0..<bandCount).map { makeBandFromRTSlots(index: $0) }
        }
        set {
            let source = newValue.isEmpty ? ParametricBand.defaultFiveBands() : newValue
            let current = (0..<bandCount).map { makeBandFromRTSlots(index: $0) }
            let normalized = (0..<bandCount).map { idx -> ParametricBand in
                guard idx < source.count else { return current[idx] }
                let b = source[idx]
                return ParametricBand(
                    id: idx,
                    isEnabled: b.isEnabled,
                    shape: b.shape,
                    frequencyHz: b.frequencyHz,
                    gainDB: b.gainDB,
                    q: b.q
                )
            }
            guard normalized != current else { return }
            withMutation(keyPath: \.bands) {
                writeBandsToRTAndEngine(normalized)
            }
        }
    }

    public var outputGainDB: Double {
        get {
            access(keyPath: \.outputGainDB)
            return rtOutputGainDB.read()
        }
        set {
            let clamped = max(-24.0, min(24.0, newValue))
            guard rtOutputGainDB.read() != clamped else { return }
            withMutation(keyPath: \.outputGainDB) {
                rtOutputGainDB.write(clamped)
                rtOutputGainLinear.write(Float(pow(10.0, clamped / 20.0)))
            }
        }
    }

    @ObservationIgnored public let bandCount: Int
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
        self.sampleRate = max(8_000.0, sampleRate)

        var mailboxes: [ScalarMailbox<Double>] = []
        mailboxes.reserveCapacity(initialBands.count * 5)
        for (idx, raw) in initialBands.enumerated() {
            let b = ParametricBand(
                id: idx,
                isEnabled: raw.isEnabled,
                shape: raw.shape,
                frequencyHz: raw.frequencyHz,
                gainDB: raw.gainDB,
                q: raw.q
            )
            mailboxes.append(ScalarMailbox(b.isEnabled ? 1.0 : 0.0))
            mailboxes.append(ScalarMailbox(Double(b.shape.rawValue)))
            mailboxes.append(ScalarMailbox(b.frequencyHz))
            mailboxes.append(ScalarMailbox(b.gainDB))
            mailboxes.append(ScalarMailbox(b.q))
        }
        self.rtBandScalars = mailboxes
        self.engine = EQFilterBank(stages: initialBands.count, sampleRate: self.sampleRate)
        pushRTSlotsToEngine()
    }

    private func writeBandsToRTAndEngine(_ updated: [ParametricBand]) {
        let n = min(bandCount, updated.count)
        for i in 0..<n {
            let base = i * 5
            let b = updated[i]
            rtBandScalars[base + 0].write(b.isEnabled ? 1.0 : 0.0)
            rtBandScalars[base + 1].write(Double(b.shape.rawValue))
            rtBandScalars[base + 2].write(b.frequencyHz)
            rtBandScalars[base + 3].write(b.gainDB)
            rtBandScalars[base + 4].write(b.q)
        }
        pushRTSlotsToEngine()
    }

    private func pushRTSlotsToEngine() {
        rtDirtyBandMask.store(0, ordering: .releasing)
        let sections = (0..<bandCount).map { makeBandFromRTSlots(index: $0).makeBiquad(sampleRate: sampleRate) }
        engine.updateSections(sections)
    }

    /// Notify `@Observable` subscribers on control/UI thread if RT parameter automation occurred, without clobbering RT mailboxes.
    package func notifyObserversFromRTIfNeeded() {
        guard rtAutomationDirty.load(ordering: .acquiring),
              rtAutomationDirty.exchange(false, ordering: .acquiringAndReleasing) else { return }
        withMutation(keyPath: \.isBypassed) {}
        withMutation(keyPath: \.bands) {}
        withMutation(keyPath: \.outputGainDB) {}
    }

    /// Wait-free, zero-allocation, zero-`@Observable` RT parameter write.
    @inline(__always)
    package func applyFastParameterRT(rel: Int, value: Float) -> Bool {
        if rel == 0 {
            let b = value >= 0.5
            if rtBypass.read() != b {
                rtBypass.write(b)
                rtAutomationDirty.store(true, ordering: .releasing)
            }
            return true
        }
        if rel >= 1 && rel <= 5 * bandCount {
            let bandIdx = (rel - 1) / 5
            let field = (rel - 1) % 5
            let slotIdx = bandIdx * 5 + field
            let newVal: Double
            switch field {
            case 0: newVal = value >= 0.5 ? 1.0 : 0.0
            case 1: newVal = Double(max(0, min(ParametricFilterShape.allCases.count - 1, Int(value.rounded()))))
            case 2: newVal = max(ParametricBand.frequencyRangeHz.lowerBound, min(ParametricBand.frequencyRangeHz.upperBound, Double(value)))
            case 3: newVal = max(-24.0, min(24.0, Double(value)))
            case 4: newVal = max(0.10, min(18.0, Double(value)))
            default: return false
            }
            if rtBandScalars[slotIdx].read() != newVal {
                rtBandScalars[slotIdx].write(newVal)
                if bandIdx < 32 {
                    _ = rtDirtyBandMask.bitwiseOr(1 << UInt32(bandIdx), ordering: .acquiringAndReleasing)
                }
                rtAutomationDirty.store(true, ordering: .releasing)
            }
            return true
        }
        if rel == 1 + 5 * bandCount {
            let db = max(-24.0, min(24.0, Double(value)))
            if rtOutputGainDB.read() != db {
                rtOutputGainDB.write(db)
                rtOutputGainLinear.write(expf(Float(db) * 0.11512925464970229))
                rtAutomationDirty.store(true, ordering: .releasing)
            }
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

    public func responseCurveDB(
        frequenciesHz: [Double] = BiquadResponse.logFrequencies(count: 128, rangeHz: ParametricBand.frequencyRangeHz)
    ) -> [Double] {
        access(keyPath: \.bands)
        access(keyPath: \.outputGainDB)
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
                range: ParametricBand.frequencyRangeHz,
                defaultValue: b.frequencyHz,
                mapping: .logarithmic(ParametricBand.frequencyRangeHz)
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
        if id == "outputGain" {
            outputGainDB = max(-24.0, min(24.0, value))
            return
        }
        for i in 0..<bandCount {
            let prefix = "band\(i + 1)."
            guard id.hasPrefix(prefix) else { continue }
            let field = id.dropFirst(prefix.count)
            var current = bands
            switch field {
            case "enabled":
                current[i].isEnabled = value >= 0.5
            case "shape":
                let raw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(value.rounded())))
                current[i].shape = ParametricFilterShape(rawValue: raw) ?? .peaking
            case "freq":
                current[i].frequencyHz = max(ParametricBand.frequencyRangeHz.lowerBound, min(ParametricBand.frequencyRangeHz.upperBound, value))
            case "gain":
                current[i].gainDB = max(-24.0, min(24.0, value))
            case "q":
                current[i].q = max(0.10, min(18.0, value))
            default:
                return
            }
            bands = current
            return
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        engine = EQFilterBank(stages: bandCount, sampleRate: self.sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        pushRTSlotsToEngine()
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
