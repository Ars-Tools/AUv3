//
//  CompressorDSP.swift
//  AUv3.Dynamics — Soft-Knee Bus Compressor with `MUTE.FSP` + `vDSP_biquadmD` Sidechain HPF
//

import Accelerate
import AudioToolbox
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization

private struct CompressorSnapshot: Sendable {
    var thresholdDB: Float = -18.0
    var ratio: Float = 3.0
    var kneeDB: Float = 6.0
    var attackCoeff: Float = 0.99
    var releaseCoeff: Float = 0.999
    var makeupLinear: Float = 1.0
    var mix: Float = 1.0
}

@Observable
public final class Compressor: EffectProcessor, @unchecked Sendable {
    public let effectID = "dynamics.compressor"
    public let effectName = "Studio Compressor"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var thresholdDB: Double = -18.0 { didSet { publishSnapshot() } }
    public var ratio: Double = 3.0        { didSet { publishSnapshot() } }
    public var kneeDB: Double = 6.0       { didSet { publishSnapshot() } }
    public var attackMs: Double = 12.0    { didSet { publishSnapshot() } }
    public var releaseMs: Double = 140.0  { didSet { publishSnapshot() } }
    public var makeupDB: Double = 2.0     { didSet { publishSnapshot() } }
    public var sidechainHPFHz: Double = 90.0 { didSet { updateSidechainFilter() } }
    public var mixPercent: Double = 100.0 { didSet { publishSnapshot() } }

    /// Latest instantaneous gain reduction in positive dB (`0 .. 36 dB`) for UI metering.
    public var currentGainReductionDB: Double {
        Double(Float(bitPattern: grBits.load(ordering: .acquiring)))
    }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private let grBits = Atomic<UInt32>(Float(0.0).bitPattern)
    @ObservationIgnored private var snapSlot0 = CompressorSnapshot()
    @ObservationIgnored private var snapSlot1 = CompressorSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private let sidechainEngine: MultiChannelBiquadEngine
    @ObservationIgnored private var sidechainMonoBuf: [Float] = [Float](repeating: 0, count: 4096)
    @ObservationIgnored private var dryScratch: [Float] = [Float](repeating: 0, count: 8 * 4096)
    @ObservationIgnored private var envDB: Float = -96.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.sidechainEngine = MultiChannelBiquadEngine(stages: 1, sampleRate: sampleRate, maxChannels: 1, maxFrames: 4096)
        updateSidechainFilter()
        publishSnapshot()
    }

    public func resetDefaults() {
        thresholdDB = -18.0
        ratio = 3.0
        kneeDB = 6.0
        attackMs = 12.0
        releaseMs = 140.0
        makeupDB = 2.0
        sidechainHPFHz = 90.0
        mixPercent = 100.0
    }

    private func updateSidechainFilter() {
        let fs = max(8_000.0, sampleRate)
        let hz = max(20.0, min(600.0, sidechainHPFHz))
        let sec: Model.Biquad = hz <= 20.5
            ? Model.Biquad.PEQ(ω₀: 0.125, Q: 1.0, dB: 0.0)
            : Model.Biquad.HPF(ω₀: hz / fs, Q: 0.7071)
        sidechainEngine.updateSections([sec])
    }

    private func publishSnapshot() {
        let fs = max(8_000.0, sampleRate)
        let attSamples = max(1.0, attackMs * 0.001 * fs)
        let relSamples = max(1.0, releaseMs * 0.001 * fs)
        let snap = CompressorSnapshot(
            thresholdDB: Float(max(-60.0, min(0.0, thresholdDB))),
            ratio: Float(max(1.0, min(20.0, ratio))),
            kneeDB: Float(max(0.0, min(24.0, kneeDB))),
            attackCoeff: Float(exp(-1.0 / attSamples)),
            releaseCoeff: Float(exp(-1.0 / relSamples)),
            makeupLinear: Float(pow(10.0, max(-12.0, min(24.0, makeupDB)) / 20.0)),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
        os_unfair_lock_lock(&snapLock)
        let next = 1 - activeSlot.load(ordering: .acquiring)
        if next == 0 { snapSlot0 = snap } else { snapSlot1 = snap }
        activeSlot.store(next, ordering: .releasing)
        os_unfair_lock_unlock(&snapLock)
    }

    // MARK: - EffectProcessor Conformance

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "threshold", name: "Threshold", unit: .decibels, range: -60.0...0.0, defaultValue: -18.0),
            ParameterDescriptor(id: "ratio", name: "Ratio", unit: .ratio, range: 1.0...20.0, defaultValue: 3.0, mapping: .logarithmic(1.0...20.0)),
            ParameterDescriptor(id: "knee", name: "Soft Knee", unit: .decibels, range: 0.0...24.0, defaultValue: 6.0),
            ParameterDescriptor(id: "attack", name: "Attack", unit: .milliseconds, range: 0.2...200.0, defaultValue: 12.0, mapping: .logarithmic(0.2...200.0)),
            ParameterDescriptor(id: "release", name: "Release", unit: .milliseconds, range: 15.0...1_500.0, defaultValue: 140.0, mapping: .logarithmic(15.0...1_500.0)),
            ParameterDescriptor(id: "sidechainHPF", name: "SC HPF", unit: .hertz, range: 20.0...600.0, defaultValue: 90.0, mapping: .logarithmic(20.0...600.0)),
            ParameterDescriptor(id: "makeup", name: "Makeup", unit: .decibels, range: -12.0...24.0, defaultValue: 2.0),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 100.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "threshold":    return thresholdDB
        case "ratio":        return ratio
        case "knee":         return kneeDB
        case "attack":       return attackMs
        case "release":      return releaseMs
        case "sidechainHPF": return sidechainHPFHz
        case "makeup":       return makeupDB
        case "mix":          return mixPercent
        default:             return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "threshold":    thresholdDB = max(-60.0, min(0.0, value))
        case "ratio":        ratio = max(1.0, min(20.0, value))
        case "knee":         kneeDB = max(0.0, min(24.0, value))
        case "attack":       attackMs = max(0.2, min(200.0, value))
        case "release":      releaseMs = max(15.0, min(1_500.0, value))
        case "sidechainHPF": sidechainHPFHz = max(20.0, min(600.0, value))
        case "makeup":       makeupDB = max(-12.0, min(24.0, value))
        case "mix":          mixPercent = max(0.0, min(100.0, value))
        default: break
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        sidechainEngine.prepare(stages: 1, sampleRate: self.sampleRate, maxChannels: 1, maxFrames: self.maxFrames)
        if sidechainMonoBuf.count < self.maxFrames {
            sidechainMonoBuf = [Float](repeating: 0, count: self.maxFrames)
        }
        if dryScratch.count < self.maxChannels * self.maxFrames {
            dryScratch = [Float](repeating: 0, count: self.maxChannels * self.maxFrames)
        }
        updateSidechainFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        sidechainEngine.requestReset()
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            envDB = -96.0
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snapSlot0 : snapSlot1
        let invCh = 1.0 / Float(chCount)
        let slope = 1.0 - (1.0 / max(1.0, s.ratio))
        let halfKnee = 0.5 * s.kneeDB

        var maxBlockGR: Float = 0.0
        var offset = 0

        sidechainMonoBuf.withUnsafeMutableBufferPointer { scBuf in
            dryScratch.withUnsafeMutableBufferPointer { dryBuf in
                guard let scBase = scBuf.baseAddress, let dryBase = dryBuf.baseAddress else { return }
                var scChannelPtr = scBase

                while offset < frameCount {
                    let chunk = min(maxFrames, frameCount - offset)

                    // 1. Sum linked sidechain detector & cache dry signal for parallel mix
                    vDSP_vclr(scBase, 1, vDSP_Length(chunk))
                    for ch in 0..<chCount {
                        let src = channels[ch].advanced(by: offset)
                        let dryDst = dryBase.advanced(by: ch * maxFrames)
                        memcpy(dryDst, src, chunk * MemoryLayout<Float>.stride)
                        vDSP_vadd(scBase, 1, src, 1, scBase, 1, vDSP_Length(chunk))
                    }
                    var scale = invCh
                    vDSP_vsmul(scBase, 1, &scale, scBase, 1, vDSP_Length(chunk))

                    // 2. High-pass filter sidechain detector via `MUTE.FSP` + `vDSP_biquadmD`
                    withUnsafePointer(to: &scChannelPtr) { ptrToPtr in
                        sidechainEngine.process(
                            channels: UnsafeBufferPointer(start: ptrToPtr, count: 1),
                            frameCount: chunk
                        )
                    }

                    // 3. Soft-knee gain computer + decoupled attack/release ballistics
                    for i in 0..<chunk {
                        let absX = max(1.0e-6, abs(scBase[i]))
                        let inDB = 20.0 * log10f(absX)
                        let over = inDB - s.thresholdDB

                        let targetGR: Float
                        if s.kneeDB > 0.01 && abs(over) < halfKnee {
                            let u = over + halfKnee
                            targetGR = slope * (u * u) / (2.0 * s.kneeDB)
                        } else if over >= halfKnee {
                            targetGR = slope * over
                        } else {
                            targetGR = 0.0
                        }

                        // Smooth GR in dB domain (attack when GR increases, release when GR relaxes)
                        let curGR = max(0.0, -envDB)
                        let coeff = (targetGR > curGR) ? s.attackCoeff : s.releaseCoeff
                        let smoothedGR = coeff * curGR + (1.0 - coeff) * targetGR
                        envDB = -smoothedGR
                        if smoothedGR > maxBlockGR { maxBlockGR = smoothedGR }

                        let wetGain = powf(10.0, (-smoothedGR) * 0.05) * s.makeupLinear
                        let dryMix = 1.0 - s.mix
                        let wetMix = s.mix * wetGain
                        for ch in 0..<chCount {
                            let dryVal = dryBase[ch * maxFrames + i]
                            channels[ch][offset + i] = dryMix * dryVal + wetMix * dryVal
                        }
                    }

                    offset += chunk
                }
            }
        }

        grBits.store(maxBlockGR.bitPattern, ordering: .releasing)
    }
}
