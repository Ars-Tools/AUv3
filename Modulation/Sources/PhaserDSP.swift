//
//  PhaserDSP.swift
//  AUv3.Modulation — Multi-Stage All-Pass Phaser Powered by `MUTE.FSP.Model.Biquad.APF` + `vDSP_biquadmD`
//

import Accelerate
import AudioToolbox
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization

private struct PhaserSnapshot: Sendable {
    var rateHz: Double = 0.40
    var depthOctaves: Double = 2.2
    var centerHz: Double = 850.0
    var q: Double = 0.75
    var stages: Int = 6
    var feedback: Double = 0.45
    var stereoSpreadRad: Double = .pi * 0.5
    var mix: Float = 0.50
}

@Observable
public final class Phaser: EffectProcessor, @unchecked Sendable {
    public static let maxAllPassStages = 8
    private static let controlBlockSize = 32

    public let effectID = "modulation.phaser"
    public let effectName = "All-Pass Phaser"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var rateHz: Double = 0.40          { didSet { publishSnapshot() } }
    public var depthOctaves: Double = 2.2     { didSet { publishSnapshot() } }
    public var centerHz: Double = 850.0       { didSet { publishSnapshot() } }
    public var resonanceQ: Double = 0.75      { didSet { publishSnapshot() } }
    public var stageCount: Int = 6            { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 45.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 50.0      { didSet { publishSnapshot() } }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var snap0 = PhaserSnapshot()
    @ObservationIgnored private var snap1 = PhaserSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private var setup: vDSP_biquadm_SetupD?
    @ObservationIgnored private var coeffScratch: [Double] = [Double](repeating: 0, count: 5 * maxAllPassStages)
    @ObservationIgnored private var blockScratch64: [Double] = [Double](repeating: 0, count: 8 * controlBlockSize)
    @ObservationIgnored private var inPtrs: [UnsafePointer<Double>] = []
    @ObservationIgnored private var outPtrs: [UnsafeMutablePointer<Double>] = []
    @ObservationIgnored private var feedbackState: [Double] = [Double](repeating: 0, count: 8)
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        allocateSetup(channels: 8)
        publishSnapshot()
    }

    deinit {
        if let setup {
            vDSP_biquadm_DestroySetupD(setup)
        }
    }

    public func resetDefaults() {
        rateHz = 0.40
        depthOctaves = 2.2
        centerHz = 850.0
        resonanceQ = 0.75
        stageCount = 6
        feedbackPercent = 45.0
        mixPercent = 50.0
    }

    private func allocateSetup(channels ch: Int) {
        if let old = setup {
            vDSP_biquadm_DestroySetupD(old)
        }
        maxChannels = max(1, ch)
        var initTable: [Double] = []
        initTable.reserveCapacity(5 * Self.maxAllPassStages * maxChannels)
        for _ in 0..<(Self.maxAllPassStages * maxChannels) {
            initTable.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
        }
        setup = vDSP_biquadm_CreateSetupD(initTable, vDSP_Length(Self.maxAllPassStages), vDSP_Length(maxChannels))
        blockScratch64 = [Double](repeating: 0.0, count: maxChannels * Self.controlBlockSize)
        feedbackState = [Double](repeating: 0.0, count: maxChannels)
        let base = blockScratch64.withUnsafeMutableBufferPointer { $0.baseAddress! }
        inPtrs = [UnsafePointer<Double>](repeating: UnsafePointer(base), count: maxChannels)
        outPtrs = [UnsafeMutablePointer<Double>](repeating: base, count: maxChannels)
    }

    private func publishSnapshot() {
        let clampedStages = [2, 4, 6, 8].min(by: { abs($0 - stageCount) < abs($1 - stageCount) }) ?? 6
        let snap = PhaserSnapshot(
            rateHz: max(0.03, min(8.0, rateHz)),
            depthOctaves: max(0.0, min(4.0, depthOctaves)),
            centerHz: max(120.0, min(4_500.0, centerHz)),
            q: max(0.25, min(4.0, resonanceQ)),
            stages: clampedStages,
            feedback: max(-0.85, min(0.85, feedbackPercent * 0.01)),
            stereoSpreadRad: .pi * 0.5,
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
        os_unfair_lock_lock(&snapLock)
        let next = 1 - activeSlot.load(ordering: .acquiring)
        if next == 0 { snap0 = snap } else { snap1 = snap }
        activeSlot.store(next, ordering: .releasing)
        os_unfair_lock_unlock(&snapLock)
    }

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "rate", name: "Rate", unit: .hertz, range: 0.03...8.0, defaultValue: 0.40, mapping: .logarithmic(0.03...8.0)),
            ParameterDescriptor(id: "depth", name: "Sweep", unit: .generic, unitLabel: "oct", range: 0.0...4.0, defaultValue: 2.2),
            ParameterDescriptor(id: "center", name: "Center", unit: .hertz, range: 120.0...4_500.0, defaultValue: 850.0, mapping: .logarithmic(120.0...4_500.0)),
            ParameterDescriptor(id: "q", name: "Notch Q", unit: .generic, unitLabel: "Q", range: 0.25...4.0, defaultValue: 0.75),
            ParameterDescriptor(id: "stages", name: "Stages", unit: .indexed, range: 0...3, defaultValue: 2, valueStrings: ["2-Stage", "4-Stage", "6-Stage", "8-Stage"]),
            ParameterDescriptor(id: "feedback", name: "Feedback", unit: .percent, range: -85.0...85.0, defaultValue: 45.0),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 50.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "rate":     return rateHz
        case "depth":    return depthOctaves
        case "center":   return centerHz
        case "q":        return resonanceQ
        case "stages":   return Double(max(0, min(3, (stageCount / 2) - 1)))
        case "feedback": return feedbackPercent
        case "mix":      return mixPercent
        default:         return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "rate":     rateHz = max(0.03, min(8.0, value))
        case "depth":    depthOctaves = max(0.0, min(4.0, value))
        case "center":   centerHz = max(120.0, min(4_500.0, value))
        case "q":        resonanceQ = max(0.25, min(4.0, value))
        case "stages":   stageCount = (max(0, min(3, Int(value.rounded()))) + 1) * 2
        case "feedback": feedbackPercent = max(-85.0, min(85.0, value))
        case "mix":      mixPercent = max(0.0, min(100.0, value))
        default: break
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        if maxChannels > self.maxChannels || setup == nil {
            allocateSetup(channels: maxChannels)
        }
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard let setup, !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            vDSP_biquadm_ResetStateD(setup)
            for i in feedbackState.indices { feedbackState[i] = 0.0 }
            lfoPhase = 0.0
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snap0 : snap1
        let fs = sampleRate
        let dryGain = 1.0 - s.mix
        let wetGain = s.mix
        let phaseIncPerSample = 2.0 * .pi * s.rateHz / fs

        var offset = 0
        blockScratch64.withUnsafeMutableBufferPointer { blockBuf in
            coeffScratch.withUnsafeMutableBufferPointer { coeffBuf in
                guard let blockBase = blockBuf.baseAddress, let coeffPtr = coeffBuf.baseAddress else { return }

                while offset < frameCount {
                    let subLen = min(Self.controlBlockSize, frameCount - offset)

                    // Update per-channel cascaded `MUTE.FSP.Model.Biquad.APF` coefficients (zero heap allocations!)
                    for ch in 0..<chCount {
                        let lfo = sin(lfoPhase + Double(ch) * s.stereoSpreadRad)
                        let baseFreq = max(60.0, min(fs * 0.44, s.centerHz * exp2(0.5 * s.depthOctaves * lfo)))
                        for st in 0..<Self.maxAllPassStages {
                            let idx = st * 5
                            if st < s.stages {
                                let spreadRatio = exp2(0.18 * Double(st) - 0.09 * Double(s.stages - 1))
                                let fStage = max(50.0, min(fs * 0.46, baseFreq * spreadRatio))
                                let apf = Model.Biquad.APF(ω₀: fStage / fs, Q: s.q)
                                let invA0 = 1.0 / apf.a.x
                                coeffPtr[idx + 0] = apf.b.x * invA0
                                coeffPtr[idx + 1] = apf.b.y * invA0
                                coeffPtr[idx + 2] = apf.b.z * invA0
                                coeffPtr[idx + 3] = apf.a.y * invA0
                                coeffPtr[idx + 4] = apf.a.z * invA0
                            } else {
                                coeffPtr[idx + 0] = 1.0
                                coeffPtr[idx + 1] = 0.0
                                coeffPtr[idx + 2] = 0.0
                                coeffPtr[idx + 3] = 0.0
                                coeffPtr[idx + 4] = 0.0
                            }
                        }
                        vDSP_biquadm_SetCoefficientsDoubleD(
                            setup,
                            coeffPtr,
                            0,
                            vDSP_Length(ch),
                            vDSP_Length(Self.maxAllPassStages),
                            1
                        )
                    }

                    for ch in 0..<chCount {
                        let dst64 = blockBase.advanced(by: ch * Self.controlBlockSize)
                        let src32 = channels[ch].advanced(by: offset)
                        let fb = feedbackState[ch]
                        for i in 0..<subLen {
                            dst64[i] = Double(src32[i]) + s.feedback * fb
                        }
                        inPtrs[ch] = UnsafePointer(dst64)
                        outPtrs[ch] = dst64
                    }
                    for ch in chCount..<maxChannels {
                        let unused = blockBase.advanced(by: ch * Self.controlBlockSize)
                        vDSP_vclrD(unused, 1, vDSP_Length(subLen))
                        inPtrs[ch] = UnsafePointer(unused)
                        outPtrs[ch] = unused
                    }

                    vDSP_biquadmD(setup, &inPtrs, 1, &outPtrs, 1, vDSP_Length(subLen))

                    for ch in 0..<chCount {
                        let wet64 = blockBase.advanced(by: ch * Self.controlBlockSize)
                        let dst32 = channels[ch].advanced(by: offset)
                        feedbackState[ch] = tanh(wet64[subLen - 1])
                        for i in 0..<subLen {
                            dst32[i] = dryGain * dst32[i] + wetGain * Float(wet64[i])
                        }
                    }

                    lfoPhase += phaseIncPerSample * Double(subLen)
                    while lfoPhase >= 2.0 * .pi { lfoPhase -= 2.0 * .pi }
                    offset += subLen
                }
            }
        }
    }
}
