//
//  GraphicDSP.swift
//  AUv3.EQ — 10-Band ISO Octave Graphic Equalizer (`MUTE.FSP` + `MUCE.Auxiliary` + C11 `/ a0`-Last)
//

import AudioToolbox
import Auxiliary
import Effector
import FSP
import Foundation
import Observation
import Style
import Visualizers

@Observable
public final class GraphicEQ: EffectProcessor, @unchecked Sendable {
    public static let iso10FrequenciesHz: [Double] = [
        31.25, 62.5, 125.0, 250.0, 500.0,
        1_000.0, 2_000.0, 4_000.0, 8_000.0, 16_000.0,
    ]

    public static let iso10ShortLabels: [String] = [
        "31", "63", "125", "250", "500",
        "1k", "2k", "4k", "8k", "16k",
    ]

    public let effectID = "eq.graphic10"
    public let effectName = "10-Band Graphic EQ"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var bandGainsDB: [Double] {
        didSet {
            if bandGainsDB.count != Self.iso10FrequenciesHz.count {
                bandGainsDB = Array(repeating: 0.0, count: Self.iso10FrequenciesHz.count)
                return
            }
            pushCoefficients()
        }
    }

    public var outputGainDB: Double = 0.0 {
        didSet {
            let clamped = max(-18.0, min(18.0, outputGainDB))
            if clamped != outputGainDB { outputGainDB = clamped; return }
            rtOutputGainLinear.write(Float(pow(10.0, clamped / 20.0)))
        }
    }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let rtOutputGainLinear = ScalarMailbox<Float>(1.0)
    @ObservationIgnored private var engine: EQFilterBank
    @ObservationIgnored private var tapChannelCapacity: Int
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored public private(set) var spectrumTap: AudioTap
    @ObservationIgnored package var lastActiveChannelCount: Int { engine.lastActiveChannelCount }

    public init(sampleRate: Double = 48_000.0, spectrumChannels: Int = 2) {
        let safeCh = max(1, spectrumChannels)
        self.tapChannelCapacity = safeCh
        self.spectrumTap = AudioTap(capacityPowerOfTwo: 16_384, fftSize: 4_096, maxChannels: safeCh)
        self.bandGainsDB = Array(repeating: 0.0, count: Self.iso10FrequenciesHz.count)
        self.sampleRate = max(8_000.0, sampleRate)
        self.engine = EQFilterBank(stages: Self.iso10FrequenciesHz.count, sampleRate: self.sampleRate)
        pushCoefficients()
    }

    private func makeSections() -> [Model.Biquad] {
        let fs = max(8_000.0, sampleRate)
        return zip(Self.iso10FrequenciesHz, bandGainsDB).map { freqHz, gainDB in
            let clampedDB = max(-15.0, min(15.0, gainDB))
            guard abs(clampedDB) > 1.0e-4, freqHz < fs * 0.48 else {
                return .identity
            }
            let w0 = max(0.0002, min(0.475, freqHz / fs))
            return Model.Biquad.PEQ(ω₀: w0, BW: 0.92, dB: clampedDB)
        }
    }

    private func pushCoefficients() {
        engine.updateSections(makeSections())
    }

    public func resetFlat() {
        bandGainsDB = Array(repeating: 0.0, count: Self.iso10FrequenciesHz.count)
        outputGainDB = 0.0
    }

    public func responseCurveDB(frequenciesHz: [Double] = BiquadResponse.logFrequencies(count: 128)) -> [Double] {
        BiquadResponse.magnitudeDB(
            sections: makeSections(),
            frequenciesHz: frequenciesHz,
            sampleRate: sampleRate,
            additionalGainDB: outputGainDB
        )
    }

    // MARK: - EffectProcessor Conformance

    public var parameterDescriptors: [ParameterDescriptor] {
        var list = Self.iso10FrequenciesHz.indices.map { idx in
            ParameterDescriptor(
                id: "band.\(idx)",
                name: "\(Self.iso10ShortLabels[idx]) Hz",
                unit: .decibels,
                range: -15.0...15.0,
                defaultValue: 0.0
            )
        }
        list.append(ParameterDescriptor(
            id: "outputGain",
            name: "Output Trim",
            unit: .decibels,
            range: -18.0...18.0,
            defaultValue: 0.0
        ))
        return list
    }

    public func parameterValue(for id: String) -> Double {
        if id == "outputGain" { return outputGainDB }
        if id.hasPrefix("band."), let idx = Int(id.dropFirst(5)), bandGainsDB.indices.contains(idx) {
            return bandGainsDB[idx]
        }
        return 0.0
    }

    public func setParameterValue(_ value: Double, for id: String) {
        if id == "outputGain" {
            outputGainDB = max(-18.0, min(18.0, value))
            return
        }
        if id.hasPrefix("band."), let idx = Int(id.dropFirst(5)), bandGainsDB.indices.contains(idx) {
            bandGainsDB[idx] = max(-15.0, min(15.0, value))
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        let safeCh = max(1, maxChannels)
        if safeCh > tapChannelCapacity {
            tapChannelCapacity = safeCh
            spectrumTap = AudioTap(capacityPowerOfTwo: 16_384, fftSize: 4_096, maxChannels: safeCh)
        }
        engine = EQFilterBank(
            stages: Self.iso10FrequenciesHz.count,
            sampleRate: self.sampleRate,
            maxChannels: safeCh,
            maxFrames: maxFrames
        )
        pushCoefficients()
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
        let linGain = rtOutputGainLinear.read()
        engine.process(channels: channels, frameCount: frameCount, outputGainLinear: linGain)
        spectrumTap.pushChannels(channels, count: frameCount)
    }
}
