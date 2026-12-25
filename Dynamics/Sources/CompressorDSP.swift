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
    var hpfEnabled: Bool = true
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

    /// Latest block RMS level before the compressor in dBFS (loudest channel), for UI metering.
    public var currentInputLevelDBFS: Double {
        Self.dbfs(Float(bitPattern: inputRMSBits.load(ordering: .acquiring)))
    }

    /// Latest block RMS level after gain reduction, makeup and mix in dBFS (loudest channel).
    public var currentOutputLevelDBFS: Double {
        Self.dbfs(Float(bitPattern: outputRMSBits.load(ordering: .acquiring)))
    }

    private static func dbfs(_ rms: Float) -> Double {
        rms > 1.0e-9 ? 20 * log10(Double(rms)) : -.infinity
    }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private let grBits = Atomic<UInt32>(Float(0.0).bitPattern)
    @ObservationIgnored private let inputRMSBits = Atomic<UInt32>(Float(0.0).bitPattern)
    @ObservationIgnored private let outputRMSBits = Atomic<UInt32>(Float(0.0).bitPattern)
    @ObservationIgnored private var snapSlot0 = CompressorSnapshot()
    @ObservationIgnored private var snapSlot1 = CompressorSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private let sidechainEngine: MultiChannelBiquadEngine
    @ObservationIgnored private var scScratch: UnsafeMutablePointer<Float>
    @ObservationIgnored private var gainScratch: UnsafeMutablePointer<Float>
    @ObservationIgnored private var scratchCapacity: Int
    @ObservationIgnored private var envDB: Float = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        let initCap = 4_096
        self.scratchCapacity = initCap
        self.scScratch = .allocate(capacity: initCap)
        self.scScratch.initialize(repeating: 0, count: initCap)
        self.gainScratch = .allocate(capacity: initCap)
        self.gainScratch.initialize(repeating: 1, count: initCap)
        self.sidechainEngine = MultiChannelBiquadEngine(stages: 1, sampleRate: sampleRate, maxChannels: 1, maxFrames: initCap)
        updateSidechainFilter()
        publishSnapshot()
    }

    deinit {
        scScratch.deallocate()
        gainScratch.deallocate()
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
        publishSnapshot()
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
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01),
            hpfEnabled: sidechainHPFHz > 20.5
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
        if self.maxFrames > scratchCapacity {
            scScratch.deallocate()
            gainScratch.deallocate()
            scratchCapacity = self.maxFrames
            scScratch = .allocate(capacity: scratchCapacity)
            scScratch.initialize(repeating: 0, count: scratchCapacity)
            gainScratch = .allocate(capacity: scratchCapacity)
            gainScratch.initialize(repeating: 1, count: scratchCapacity)
        }
        updateSidechainFilter()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        sidechainEngine.requestReset()
    }

    /// Loudest per-channel block RMS (`vDSP_rmsqv`), allocation-free.
    private static func blockRMS(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, count: Int,
                                 frameCount: Int) -> Float {
        var loudest: Float = 0
        for ch in 0..<count {
            var rms: Float = 0
            vDSP_rmsqv(channels[ch], 1, &rms, vDSP_Length(frameCount))
            if rms > loudest { loudest = rms }
        }
        return loudest
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, !channels.isEmpty else { return }
        let inputRMS = Self.blockRMS(channels, count: min(channels.count, maxChannels), frameCount: frameCount)
        inputRMSBits.store(inputRMS.bitPattern, ordering: .releasing)
        guard !bypassAtomic.load(ordering: .acquiring) else {
            outputRMSBits.store(inputRMS.bitPattern, ordering: .releasing)
            grBits.store(Float(0).bitPattern, ordering: .releasing)
            return
        }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            envDB = 0.0
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snapSlot0 : snapSlot1
        let invCh = 1.0 / Float(chCount)
        let slope = 1.0 - (1.0 / max(1.0, s.ratio))
        let halfKnee = 0.5 * s.kneeDB
        let scBase = scScratch
        let gainBase = gainScratch

        var curGR = max(0.0, -envDB)
        let att = s.attackCoeff
        let oneMinusAtt = 1.0 - att
        let rel = s.releaseCoeff
        let oneMinusRel = 1.0 - rel
        var maxBlockGR: Float = 0.0
        var offset = 0

        while offset < frameCount {
            let chunk = min(maxFrames, frameCount - offset)
            let len = vDSP_Length(chunk)
            var n32 = Int32(chunk)

            // 1. Sum linked sidechain detector across 1..N channels via vDSP
            if chCount == 1 {
                memcpy(scBase, channels[0].advanced(by: offset), chunk * MemoryLayout<Float>.stride)
            } else if chCount == 2 {
                var half: Float = 0.5
                vDSP_vasm(
                    channels[0].advanced(by: offset), 1,
                    channels[1].advanced(by: offset), 1,
                    &half,
                    scBase, 1,
                    len
                )
            } else {
                vDSP_vadd(
                    channels[0].advanced(by: offset), 1,
                    channels[1].advanced(by: offset), 1,
                    scBase, 1,
                    len
                )
                for ch in 2..<chCount {
                    vDSP_vadd(scBase, 1, channels[ch].advanced(by: offset), 1, scBase, 1, len)
                }
                var scale = invCh
                vDSP_vsmul(scBase, 1, &scale, scBase, 1, len)
            }

            // 2. High-pass filter sidechain detector via `MUTE.FSP` + `vDSP_biquadmD`
            if s.hpfEnabled {
                var scChannelPtr = scBase
                withUnsafePointer(to: &scChannelPtr) { ptrToPtr in
                    sidechainEngine.process(
                        channels: UnsafeBufferPointer(start: ptrToPtr, count: 1),
                        frameCount: chunk
                    )
                }
            }

            // 3. Vectorized level detector `over = 20 * log10(max(1e-6, |x|)) - thresholdDB` (`vDSP` + `vvlog10f`)
            vDSP_vabs(scBase, 1, scBase, 1, len)
            var floorEps: Float = 1.0e-6
            vDSP_vthr(scBase, 1, &floorEps, scBase, 1, len)
            vvlog10f(scBase, scBase, &n32)
            var twenty: Float = 20.0
            var negThresh: Float = -s.thresholdDB
            vDSP_vsmsa(scBase, 1, &twenty, &negThresh, scBase, 1, len)

            // 4. Branchless vectorized soft/hard-knee gain computer -> `scBase[0..<chunk] = targetGR`
            var zero: Float = 0.0
            var slp = slope
            if s.kneeDB > 0.01 {
                var posHalfKnee = halfKnee
                var negHalfKnee = -halfKnee
                var kneeMax = s.kneeDB
                var invTwoKnee: Float = 1.0 / (2.0 * s.kneeDB)
                vDSP_vsadd(scBase, 1, &posHalfKnee, gainBase, 1, len)
                vDSP_vclip(gainBase, 1, &zero, &kneeMax, gainBase, 1, len)
                vDSP_vsq(gainBase, 1, gainBase, 1, len)
                vDSP_vsadd(scBase, 1, &negHalfKnee, scBase, 1, len)
                vDSP_vthr(scBase, 1, &zero, scBase, 1, len)
                vDSP_vsma(gainBase, 1, &invTwoKnee, scBase, 1, scBase, 1, len)
                vDSP_vsmul(scBase, 1, &slp, scBase, 1, len)
            } else {
                vDSP_vthr(scBase, 1, &zero, scBase, 1, len)
                vDSP_vsmul(scBase, 1, &slp, scBase, 1, len)
            }

            // 5. Tight 1-pole decoupled attack/release ballistics recurrence
            for i in 0..<chunk {
                let targetGR = scBase[i]
                curGR = (targetGR > curGR)
                    ? fma(att, curGR, oneMinusAtt * targetGR)
                    : fma(rel, curGR, oneMinusRel * targetGR)
                gainBase[i] = curGR
            }

            var chunkMaxGR: Float = 0.0
            vDSP_maxv(gainBase, 1, &chunkMaxGR, len)
            if chunkMaxGR > maxBlockGR { maxBlockGR = chunkMaxGR }

            // 6. Vectorized dB -> linear (`vvexpf`) + parallel mix (`vDSP_vsmsa`) + in-place channel multiply (`vDSP_vmul`)
            var dbToLn: Float = -0.11512925464970229 // -ln(10) / 20
            vDSP_vsmul(gainBase, 1, &dbToLn, gainBase, 1, len)
            vvexpf(gainBase, gainBase, &n32)
            var wetScale: Float = s.mix * s.makeupLinear
            var dryMix: Float = 1.0 - s.mix
            vDSP_vsmsa(gainBase, 1, &wetScale, &dryMix, gainBase, 1, len)

            for ch in 0..<chCount {
                let chPtr = channels[ch].advanced(by: offset)
                vDSP_vmul(chPtr, 1, gainBase, 1, chPtr, 1, len)
            }

            offset += chunk
        }

        envDB = -curGR
        grBits.store(maxBlockGR.bitPattern, ordering: .releasing)
        let outputRMS = Self.blockRMS(channels, count: chCount, frameCount: frameCount)
        outputRMSBits.store(outputRMS.bitPattern, ordering: .releasing)
    }
}
