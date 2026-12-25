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

    /// Latest block RMS level before the compressor in dBFS (power average across channels), for UI metering.
    public var currentInputLevelDBFS: Double {
        Self.dbfs(Float(bitPattern: inputRMSBits.load(ordering: .acquiring)))
    }

    /// Latest block RMS level after gain reduction, makeup and mix in dBFS (power average across channels).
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
    /// Per-channel sidechain copies (`maxChannels × scratchCapacity`) filtered by the SC HPF.
    @ObservationIgnored private var scChannels: UnsafeMutablePointer<Float>
    @ObservationIgnored private var scChannelPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    @ObservationIgnored private var scChannelCapacity: Int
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
        self.scChannelCapacity = 8
        self.scChannels = .allocate(capacity: 8 * initCap)
        self.scChannels.initialize(repeating: 0, count: 8 * initCap)
        self.scChannelPtrs = .allocate(capacity: 8)
        self.sidechainEngine = MultiChannelBiquadEngine(stages: 1, sampleRate: sampleRate, maxChannels: 8, maxFrames: initCap)
        for c in 0..<8 { scChannelPtrs[c] = scChannels.advanced(by: c * initCap) }
        updateSidechainFilter()
        publishSnapshot()
    }

    deinit {
        scScratch.deallocate()
        gainScratch.deallocate()
        scChannels.deallocate()
        scChannelPtrs.deallocate()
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
        sidechainEngine.prepare(stages: 1, sampleRate: self.sampleRate, maxChannels: self.maxChannels, maxFrames: self.maxFrames)
        let framesGrew = self.maxFrames > scratchCapacity
        if framesGrew {
            scScratch.deallocate()
            gainScratch.deallocate()
            scratchCapacity = self.maxFrames
            scScratch = .allocate(capacity: scratchCapacity)
            scScratch.initialize(repeating: 0, count: scratchCapacity)
            gainScratch = .allocate(capacity: scratchCapacity)
            gainScratch.initialize(repeating: 1, count: scratchCapacity)
        }
        if framesGrew || self.maxChannels > scChannelCapacity {
            scChannels.deallocate()
            scChannelPtrs.deallocate()
            scChannelCapacity = max(scChannelCapacity, self.maxChannels)
            scChannels = .allocate(capacity: scChannelCapacity * scratchCapacity)
            scChannels.initialize(repeating: 0, count: scChannelCapacity * scratchCapacity)
            scChannelPtrs = .allocate(capacity: scChannelCapacity)
            for c in 0..<scChannelCapacity { scChannelPtrs[c] = scChannels.advanced(by: c * scratchCapacity) }
        }
        updateSidechainFilter()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        sidechainEngine.requestReset()
    }

    /// Block RMS of the channel power average `sqrt(Σ_c mean(x_c²) / N)` (`vDSP_measqv`), allocation-free.
    /// Matches the linked detector, so antiphase channels never cancel on the meters.
    private static func blockRMS(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, count: Int,
                                 frameCount: Int) -> Float {
        guard count > 0 else { return 0 }
        var sum: Float = 0
        for ch in 0..<count {
            var ms: Float = 0
            vDSP_measqv(channels[ch], 1, &ms, vDSP_Length(frameCount))
            sum += ms
        }
        return sqrtf(sum / Float(count))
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

            // 1. Linked detector = channel power average `Σ_c hpf(x_c)² / N` (`vDSP_vsq` / `vDSP_vma`),
            //    so microphones in antiphase never cancel in the sidechain.
            if s.hpfEnabled {
                for ch in 0..<chCount {
                    memcpy(scChannelPtrs[ch], channels[ch].advanced(by: offset), chunk * MemoryLayout<Float>.stride)
                }
                // 2. High-pass filter each sidechain channel via `MUTE.FSP` + `vDSP_biquadmD`
                sidechainEngine.process(
                    channels: UnsafeBufferPointer(start: scChannelPtrs, count: chCount),
                    frameCount: chunk
                )
            }
            for ch in 0..<chCount {
                let x: UnsafePointer<Float> = s.hpfEnabled
                    ? UnsafePointer(scChannelPtrs[ch])
                    : UnsafePointer(channels[ch].advanced(by: offset))
                if ch == 0 {
                    vDSP_vsq(x, 1, scBase, 1, len)
                } else {
                    vDSP_vma(x, 1, x, 1, scBase, 1, scBase, 1, len)
                }
            }
            if chCount > 1 {
                var scale = invCh
                vDSP_vsmul(scBase, 1, &scale, scBase, 1, len)
            }

            // 3. Vectorized level detector `over = 10 * log10(max(1e-12, x²)) - thresholdDB` (`vDSP` + `vvlog10f`)
            var floorEps: Float = 1.0e-12
            vDSP_vthr(scBase, 1, &floorEps, scBase, 1, len)
            vvlog10f(scBase, scBase, &n32)
            var ten: Float = 10.0
            var negThresh: Float = -s.thresholdDB
            vDSP_vsmsa(scBase, 1, &ten, &negThresh, scBase, 1, len)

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
