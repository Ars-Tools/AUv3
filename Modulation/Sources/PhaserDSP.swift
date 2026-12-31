//
//  PhaserDSP.swift
//  AUv3.Modulation — Multi-Stage All-Pass Phaser (`MUCE.Auxiliary` + C11 True 1-Sample Feedback, `/ a0` Last)
//

import AudioToolbox
import Auxiliary
import Effector
import EffectorKernels
import Foundation
import Observation
import Style
import Synchronization

@Observable
public final class Phaser: EffectProcessor, @unchecked Sendable {
    public static let maxAllPassStages = Int(EFX_PHASER_MAX_STAGES)

    public let effectID = "modulation.phaser"
    public let effectName = "All-Pass Phaser"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var rateHz: Double = 0.40          { didSet { publishSnapshot() } }
    public var depthOctaves: Double = 2.2     { didSet { publishSnapshot() } }
    public var centerHz: Double = 850.0       { didSet { publishSnapshot() } }
    public var resonanceQ: Double = 0.75      { didSet { publishSnapshot() } }
    public var stageCount: Int = 6            { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 45.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 50.0      { didSet { publishSnapshot() } }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_phaser_params_t>
    @ObservationIgnored private var activeParams = efx_phaser_params_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private var apStatesMem: Autorelease.Memory
    @ObservationIgnored private var feedbackStateMem: Autorelease.Memory
    @ObservationIgnored private var channelCapacity: Int = 8
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        self.sampleRate = sr

        let initParams = Self.makeCParams(
            sampleRate: sr, rateHz: 0.40, depthOctaves: 2.2, centerHz: 850.0,
            resonanceQ: 0.75, stageCount: 6, feedbackPercent: 45.0, mixPercent: 50.0
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initParams, count: 1)
        self.activeParams = initParams

        self.apStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: 8 * Self.maxAllPassStages)
        self.feedbackStateMem = Autorelease.Memory(repeating: Double(0), count: 8)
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

    private static func makeCParams(
        sampleRate: Double,
        rateHz: Double,
        depthOctaves: Double,
        centerHz: Double,
        resonanceQ: Double,
        stageCount: Int,
        feedbackPercent: Double,
        mixPercent: Double
    ) -> efx_phaser_params_t {
        let clampedStages = [2, 4, 6, 8].min(by: { abs($0 - stageCount) < abs($1 - stageCount) }) ?? 6
        return efx_phaser_params_t(
            sample_rate: max(8_000.0, sampleRate),
            rate_hz: max(0.03, min(8.0, rateHz)),
            depth_octaves: max(0.0, min(4.0, depthOctaves)),
            center_hz: max(120.0, min(4_500.0, centerHz)),
            q: max(0.25, min(4.0, resonanceQ)),
            stereo_spread_rad: .pi * 0.5,
            feedback: max(-0.85, min(0.85, feedbackPercent * 0.01)),
            stages: Int32(clampedStages),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
    }

    private func publishSnapshot() {
        let p = Self.makeCParams(
            sampleRate: sampleRate, rateHz: rateHz, depthOctaves: depthOctaves,
            centerHz: centerHz, resonanceQ: resonanceQ, stageCount: stageCount,
            feedbackPercent: feedbackPercent, mixPercent: mixPercent
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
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
        let sr = max(8_000.0, sampleRate)
        let ch = max(1, maxChannels)
        self.sampleRate = sr
        self.maxChannels = ch
        self.started = false
        let _ = maxFrames

        if ch > channelCapacity {
            channelCapacity = ch
            apStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * Self.maxAllPassStages)
            feedbackStateMem = Autorelease.Memory(repeating: Double(0), count: ch)
        } else {
            efx_biquad_states_reset(
                apStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self),
                Int32(channelCapacity * Self.maxAllPassStages)
            )
            memset(feedbackStateMem.start, 0, feedbackStateMem.count)
        }
        lfoPhase = 0.0
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !rtBypass.read(), frameCount > 0, let chBase = channels.baseAddress, !channels.isEmpty else { return }

        let apStates = apStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        let fbState = feedbackStateMem.assumingMemoryBound(to: Double.self)

        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            efx_biquad_states_reset(apStates, Int32(channelCapacity * Self.maxAllPassStages))
            memset(feedbackStateMem.start, 0, feedbackStateMem.count)
            lfoPhase = 0.0
            started = false
        }

        if !started {
            activeParams = paramsMailbox.acquireLatest().pointer.pointee
            started = true
        } else {
            let acq = paramsMailbox.acquireLatest()
            if acq.updated { activeParams = acq.pointer.pointee }
        }

        let chCount = min(channels.count, maxChannels)
        withUnsafePointer(to: &activeParams) { pPtr in
            efx_phaser_process_f32(
                apStates,
                fbState,
                Int32(channelCapacity),
                &lfoPhase,
                pPtr,
                chBase,
                Int32(chCount),
                Int32(frameCount)
            )
        }
    }
}
