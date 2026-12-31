//
//  FlangerDSP.swift
//  AUv3.Modulation — 4-Point Cubic Comb Stereo Flanger (`MUCE.Auxiliary` + C11 Kernel)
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
public final class Flanger: EffectProcessor, @unchecked Sendable {
    public let effectID = "modulation.flanger"
    public let effectName = "Jet Flanger"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var rateHz: Double = 0.28              { didSet { publishSnapshot() } }
    public var depthMs: Double = 2.4              { didSet { publishSnapshot() } }
    public var manualMs: Double = 2.8             { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 62.0     { didSet { publishSnapshot() } }
    public var stereoWidthPercent: Double = 100.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 45.0          { didSet { publishSnapshot() } }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_flanger_params_t>
    @ObservationIgnored private var activeParams = efx_flanger_params_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private var delayRingMem: Autorelease.Memory
    @ObservationIgnored private var delayCapacity: Int
    @ObservationIgnored private var ringChannelCapacity: Int = 8
    @ObservationIgnored private var writeIdx: Int32 = 0
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        self.sampleRate = sr
        let cap = Self.computeDelayCap(sampleRate: sr)
        self.delayCapacity = cap

        let initParams = Self.makeCParams(
            sampleRate: sr, rateHz: 0.28, depthMs: 2.4, manualMs: 2.8,
            feedbackPercent: 62.0, stereoWidthPercent: 100.0, mixPercent: 45.0
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initParams, count: 1)
        self.activeParams = initParams
        self.delayRingMem = Autorelease.Memory(repeating: Float(0), count: 8 * cap)
    }

    public func resetDefaults() {
        rateHz = 0.28
        depthMs = 2.4
        manualMs = 2.8
        feedbackPercent = 62.0
        stereoWidthPercent = 100.0
        mixPercent = 45.0
    }

    private static func computeDelayCap(sampleRate sr: Double) -> Int {
        let needed = max(1024, Int(ceil(sr * 0.030)))
        var cap = 1024
        while cap < needed { cap <<= 1 }
        return cap
    }

    private static func makeCParams(
        sampleRate: Double,
        rateHz: Double,
        depthMs: Double,
        manualMs: Double,
        feedbackPercent: Double,
        stereoWidthPercent: Double,
        mixPercent: Double
    ) -> efx_flanger_params_t {
        efx_flanger_params_t(
            sample_rate: max(8_000.0, sampleRate),
            rate_hz: max(0.02, min(10.0, rateHz)),
            depth_ms: max(0.0, min(6.0, depthMs)),
            manual_ms: max(0.3, min(10.0, manualMs)),
            stereo_spread_rad: (.pi * 0.5) * (max(0.0, min(100.0, stereoWidthPercent)) * 0.01),
            feedback: Float(max(-92.0, min(92.0, feedbackPercent)) * 0.01),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
    }

    private func publishSnapshot() {
        let p = Self.makeCParams(
            sampleRate: sampleRate, rateHz: rateHz, depthMs: depthMs, manualMs: manualMs,
            feedbackPercent: feedbackPercent, stereoWidthPercent: stereoWidthPercent, mixPercent: mixPercent
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
    }

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "rate", name: "Rate", unit: .hertz, range: 0.02...10.0, defaultValue: 0.28, mapping: .logarithmic(0.02...10.0)),
            ParameterDescriptor(id: "depth", name: "Depth", unit: .milliseconds, range: 0.0...6.0, defaultValue: 2.4),
            ParameterDescriptor(id: "manual", name: "Manual", unit: .milliseconds, range: 0.3...10.0, defaultValue: 2.8),
            ParameterDescriptor(id: "feedback", name: "Regen", unit: .percent, range: -92.0...92.0, defaultValue: 62.0),
            ParameterDescriptor(id: "width", name: "Width", unit: .percent, range: 0.0...100.0, defaultValue: 100.0),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 45.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "rate":     return rateHz
        case "depth":    return depthMs
        case "manual":   return manualMs
        case "feedback": return feedbackPercent
        case "width":    return stereoWidthPercent
        case "mix":      return mixPercent
        default:         return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "rate":     rateHz = max(0.02, min(10.0, value))
        case "depth":    depthMs = max(0.0, min(6.0, value))
        case "manual":   manualMs = max(0.3, min(10.0, value))
        case "feedback": feedbackPercent = max(-92.0, min(92.0, value))
        case "width":    stereoWidthPercent = max(0.0, min(100.0, value))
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

        let cap = Self.computeDelayCap(sampleRate: sr)
        if cap != delayCapacity || ch > ringChannelCapacity {
            delayCapacity = cap
            ringChannelCapacity = max(ringChannelCapacity, ch)
            delayRingMem = Autorelease.Memory(repeating: Float(0), count: ringChannelCapacity * cap)
        } else {
            memset(delayRingMem.start, 0, delayRingMem.count)
        }
        writeIdx = 0
        lfoPhase = 0.0
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !rtBypass.read(), frameCount > 0, let chBase = channels.baseAddress, !channels.isEmpty else { return }

        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            memset(delayRingMem.start, 0, delayRingMem.count)
            writeIdx = 0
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
        let ringBase = delayRingMem.assumingMemoryBound(to: Float.self)

        withUnsafePointer(to: &activeParams) { pPtr in
            efx_flanger_process_f32(
                ringBase,
                Int32(delayCapacity),
                &writeIdx,
                &lfoPhase,
                pPtr,
                chBase,
                Int32(chCount),
                Int32(frameCount)
            )
        }
    }
}
