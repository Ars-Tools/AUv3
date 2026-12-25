//
//  ParametricDSP.swift
//  AUv3.EQ — Multi-Band Parametric Equalizer (MUTE.FSP + MUTE.KSP)
//

import AudioToolbox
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
            return Model.Biquad.PEQ(ω₀: 0.125, Q: 1.0, dB: 0.0)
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
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var bands: [ParametricBand] {
        didSet { pushCoefficients() }
    }

    public var outputGainDB: Double = 0.0 {
        didSet {
            let clamped = max(-24.0, min(24.0, outputGainDB))
            if clamped != outputGainDB { outputGainDB = clamped; return }
            let lin = Float(pow(10.0, clamped / 20.0))
            outputGainBits.store(lin.bitPattern, ordering: .releasing)
        }
    }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private let outputGainBits = Atomic<UInt32>(Float(1.0).bitPattern)
    @ObservationIgnored private var engine: EQFilterBank
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    /// Analyzer tap; with `spectrumChannels > 1` the plot shows the mean of per-channel power spectra.
    @ObservationIgnored public let spectrumTap: AudioTap

    public init(bands: [ParametricBand] = ParametricBand.defaultFiveBands(), sampleRate: Double = 48_000.0,
                spectrumChannels: Int = 1) {
        self.spectrumTap = AudioTap(capacityPowerOfTwo: 16_384, fftSize: 4_096, maxChannels: spectrumChannels)
        let initialBands = bands.isEmpty ? ParametricBand.defaultFiveBands() : bands
        self.bands = initialBands
        self.sampleRate = max(8_000.0, sampleRate)
        self.engine = EQFilterBank(stages: initialBands.count, sampleRate: self.sampleRate)
        pushCoefficients()
    }

    private func pushCoefficients() {
        let sections = bands.map { $0.makeBiquad(sampleRate: sampleRate) }
        engine.updateSections(sections)
    }

    public func resetDefaults() {
        bands = ParametricBand.defaultFiveBands()
        outputGainDB = 0.0
    }

    public func responseCurveDB(frequenciesHz: [Double] = BiquadResponse.logFrequencies(count: 128)) -> [Double] {
        let sections = bands.map { $0.makeBiquad(sampleRate: sampleRate) }
        return BiquadResponse.magnitudeDB(
            sections: sections,
            frequenciesHz: frequenciesHz,
            sampleRate: sampleRate,
            additionalGainDB: outputGainDB
        )
    }

    // MARK: - EffectProcessor Conformance

    public var parameterDescriptors: [ParameterDescriptor] {
        var list: [ParameterDescriptor] = []
        let shapeNames = ParametricFilterShape.allCases.map(\.label)
        for b in bands {
            let idx = b.id + 1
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
        if id == "outputGain" { return outputGainDB }
        for b in bands {
            let prefix = "band\(b.id + 1)."
            guard id.hasPrefix(prefix) else { continue }
            let field = String(id.dropFirst(prefix.count))
            switch field {
            case "enabled": return b.isEnabled ? 1.0 : 0.0
            case "shape":   return Double(b.shape.rawValue)
            case "freq":    return b.frequencyHz
            case "gain":    return b.gainDB
            case "q":       return b.q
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
        for i in bands.indices {
            let prefix = "band\(bands[i].id + 1)."
            guard id.hasPrefix(prefix) else { continue }
            let field = String(id.dropFirst(prefix.count))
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
        self.sampleRate = max(8_000.0, sampleRate)
        engine = EQFilterBank(stages: bands.count, sampleRate: self.sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        pushCoefficients()
    }

    public func reset() {
        engine.requestReset()
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0 else { return }
        if bypassAtomic.load(ordering: .acquiring) {
            spectrumTap.pushChannels(channels, count: frameCount)
            return
        }
        let linGain = Float(bitPattern: outputGainBits.load(ordering: .acquiring))
        engine.process(channels: channels, frameCount: frameCount, outputGainLinear: linGain)
        spectrumTap.pushChannels(channels, count: frameCount)
    }
}
