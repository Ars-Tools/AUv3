//
//  DelayDSP.swift
//  AUv3.Space — Stereo / True Ping-Pong Delay (`MUTE.FSP` + `MUCE.Auxiliary` + C11 Cubic Kernel)
//

import AudioToolbox
import Auxiliary
import Effector
import EffectorKernels
import FSP
import Foundation
import Observation
import Style
import Synchronization

@Observable
public final class StereoDelay: EffectProcessor, @unchecked Sendable {
    public let effectID = "space.delay"
    public let effectName = "Stereo Ping-Pong Delay"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var timeLMs: Double = 375.0         { didSet { publishSnapshot() } }
    public var timeRMs: Double = 500.0         { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 38.0  { didSet { publishSnapshot() } }
    public var crossfeedPercent: Double = 25.0 { didSet { publishSnapshot() } }
    public var lowCutHz: Double = 140.0        { didSet { updateWetFilter() } }
    public var highCutHz: Double = 6_200.0     { didSet { updateWetFilter() } }
    public var mixPercent: Double = 25.0       { didSet { publishSnapshot() } }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_delay_params_t>
    @ObservationIgnored private var activeParams = efx_delay_params_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private let wetFilter: MultiChannelBiquadEngine
    @ObservationIgnored private var delayRingMem: Autorelease.Memory
    @ObservationIgnored private var wetScratchMem: Autorelease.Memory
    @ObservationIgnored private var wetPtrsMem: Autorelease.Memory
    @ObservationIgnored private var audioChunkPtrsMem: Autorelease.Memory
    @ObservationIgnored private var delayCapacity: Int
    @ObservationIgnored private var ringChannelCapacity: Int = 8
    @ObservationIgnored private var scratchFrameCapacity: Int = 4096
    @ObservationIgnored private var writeIdx: Int32 = 0
    @ObservationIgnored private var smoothDelaySamplesL: Double = 18_000.0
    @ObservationIgnored private var smoothDelaySamplesR: Double = 24_000.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        self.sampleRate = sr
        let cap = Self.computeDelayCap(sampleRate: sr)
        self.delayCapacity = cap
        self.smoothDelaySamplesL = 375.0 * 0.001 * sr
        self.smoothDelaySamplesR = 500.0 * 0.001 * sr

        let initParams = Self.makeCParams(
            sampleRate: sr, timeLMs: 375.0, timeRMs: 500.0,
            feedbackPercent: 38.0, crossfeedPercent: 25.0, mixPercent: 25.0
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initParams, count: 1)
        self.activeParams = initParams

        self.wetFilter = MultiChannelBiquadEngine(stages: 2, sampleRate: sr, maxChannels: 8, maxFrames: 4096)
        self.delayRingMem = Autorelease.Memory(repeating: Float(0), count: 8 * cap)
        self.wetScratchMem = Autorelease.Memory(repeating: Float(0), count: 8 * 4096)
        self.wetPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        self.audioChunkPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        rebuildWetPointers(channels: 8, frames: 4096)
        updateWetFilter()
    }

    public func resetDefaults() {
        timeLMs = 375.0
        timeRMs = 500.0
        feedbackPercent = 38.0
        crossfeedPercent = 25.0
        lowCutHz = 140.0
        highCutHz = 6_200.0
        mixPercent = 25.0
    }

    private static func computeDelayCap(sampleRate sr: Double) -> Int {
        let needed = max(65_536, Int(ceil(sr * 2.2)))
        var cap = 65_536
        while cap < needed { cap <<= 1 }
        return cap
    }

    private func rebuildWetPointers(channels: Int, frames: Int) {
        let base = wetScratchMem.assumingMemoryBound(to: Float.self)
        let ptrs = wetPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
        for c in 0..<channels {
            ptrs[c] = base.advanced(by: c * frames)
        }
    }

    private static func makeCParams(
        sampleRate: Double,
        timeLMs: Double,
        timeRMs: Double,
        feedbackPercent: Double,
        crossfeedPercent: Double,
        mixPercent: Double
    ) -> efx_delay_params_t {
        efx_delay_params_t(
            sample_rate: max(8_000.0, sampleRate),
            time_l_ms: max(5.0, min(2_000.0, timeLMs)),
            time_r_ms: max(5.0, min(2_000.0, timeRMs)),
            feedback: Float(max(0.0, min(92.0, feedbackPercent)) * 0.01),
            crossfeed: Float(max(0.0, min(100.0, crossfeedPercent)) * 0.01),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
    }

    private func updateWetFilter() {
        let fs = max(8_000.0, sampleRate)
        let hp = Model.Biquad.HPF(ω₀: max(20.0, min(1_500.0, lowCutHz)) / fs, Q: 0.7071067811865475)
        let lp = Model.Biquad.LPF(ω₀: min(0.485, max(800.0, min(20_000.0, highCutHz)) / fs), Q: 0.7071067811865475)
        wetFilter.updateSections([hp, lp])
    }

    private func publishSnapshot() {
        let p = Self.makeCParams(
            sampleRate: sampleRate, timeLMs: timeLMs, timeRMs: timeRMs,
            feedbackPercent: feedbackPercent, crossfeedPercent: crossfeedPercent, mixPercent: mixPercent
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
    }

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "timeL", name: "Time L", unit: .milliseconds, range: 5.0...2_000.0, defaultValue: 375.0, mapping: .logarithmic(5.0...2_000.0)),
            ParameterDescriptor(id: "timeR", name: "Time R", unit: .milliseconds, range: 5.0...2_000.0, defaultValue: 500.0, mapping: .logarithmic(5.0...2_000.0)),
            ParameterDescriptor(id: "feedback", name: "Feedback", unit: .percent, range: 0.0...92.0, defaultValue: 38.0),
            ParameterDescriptor(id: "crossfeed", name: "Ping-Pong", unit: .percent, range: 0.0...100.0, defaultValue: 25.0),
            ParameterDescriptor(id: "lowCut", name: "Low Cut", unit: .hertz, range: 20.0...1_500.0, defaultValue: 140.0, mapping: .logarithmic(20.0...1_500.0)),
            ParameterDescriptor(id: "highCut", name: "High Cut", unit: .hertz, range: 800.0...20_000.0, defaultValue: 6_200.0, mapping: .logarithmic(800.0...20_000.0)),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 25.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "timeL":     return timeLMs
        case "timeR":     return timeRMs
        case "feedback":  return feedbackPercent
        case "crossfeed": return crossfeedPercent
        case "lowCut":    return lowCutHz
        case "highCut":   return highCutHz
        case "mix":       return mixPercent
        default:          return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "timeL":     timeLMs = max(5.0, min(2_000.0, value))
        case "timeR":     timeRMs = max(5.0, min(2_000.0, value))
        case "feedback":  feedbackPercent = max(0.0, min(92.0, value))
        case "crossfeed": crossfeedPercent = max(0.0, min(100.0, value))
        case "lowCut":    lowCutHz = max(20.0, min(1_500.0, value))
        case "highCut":   highCutHz = max(800.0, min(20_000.0, value))
        case "mix":       mixPercent = max(0.0, min(100.0, value))
        default: break
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        let sr = max(8_000.0, sampleRate)
        let ch = max(1, maxChannels)
        let fr = max(64, maxFrames)
        self.sampleRate = sr
        self.maxChannels = ch
        self.maxFrames = fr
        self.started = false

        wetFilter.prepare(stages: 2, sampleRate: sr, maxChannels: ch, maxFrames: fr)

        let cap = Self.computeDelayCap(sampleRate: sr)
        if cap != delayCapacity || ch > ringChannelCapacity {
            delayCapacity = cap
            ringChannelCapacity = max(ringChannelCapacity, ch)
            delayRingMem = Autorelease.Memory(repeating: Float(0), count: ringChannelCapacity * cap)
        } else {
            memset(delayRingMem.start, 0, delayRingMem.count)
        }
        if ch > ringChannelCapacity || fr > scratchFrameCapacity {
            ringChannelCapacity = max(ringChannelCapacity, ch)
            scratchFrameCapacity = max(scratchFrameCapacity, fr)
            wetScratchMem = Autorelease.Memory(repeating: Float(0), count: ringChannelCapacity * scratchFrameCapacity)
            wetPtrsMem = Autorelease.Memory(byteCount: ringChannelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            audioChunkPtrsMem = Autorelease.Memory(byteCount: ringChannelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            rebuildWetPointers(channels: ringChannelCapacity, frames: scratchFrameCapacity)
        }
        writeIdx = 0
        smoothDelaySamplesL = max(5.0, min(2_000.0, timeLMs)) * 0.001 * sr
        smoothDelaySamplesR = max(5.0, min(2_000.0, timeRMs)) * 0.001 * sr
        updateWetFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        wetFilter.requestReset()
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !rtBypass.read(), frameCount > 0, let chBase = channels.baseAddress, !channels.isEmpty else { return }

        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            memset(delayRingMem.start, 0, delayRingMem.count)
            writeIdx = 0
            let latest = paramsMailbox.acquireLatest().pointer.pointee
            activeParams = latest
            smoothDelaySamplesL = latest.time_l_ms * 0.001 * latest.sample_rate
            smoothDelaySamplesR = latest.time_r_ms * 0.001 * latest.sample_rate
            started = true
        } else if !started {
            let latest = paramsMailbox.acquireLatest().pointer.pointee
            activeParams = latest
            smoothDelaySamplesL = latest.time_l_ms * 0.001 * latest.sample_rate
            smoothDelaySamplesR = latest.time_r_ms * 0.001 * latest.sample_rate
            started = true
        } else {
            let acq = paramsMailbox.acquireLatest()
            if acq.updated { activeParams = acq.pointer.pointee }
        }

        let chCount = min(channels.count, maxChannels)
        let ringBase = delayRingMem.assumingMemoryBound(to: Float.self)
        let wetBase = wetScratchMem.assumingMemoryBound(to: Float.self)
        let wetPtrs = wetPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
        let audioPtrs = audioChunkPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
        let dryGain = 1.0 - activeParams.mix
        let wetGain = activeParams.mix

        var offset = 0
        while offset < frameCount {
            let chunk = min(scratchFrameCapacity, frameCount - offset)
            for ch in 0..<chCount {
                audioPtrs[ch] = chBase[ch].advanced(by: offset)
            }

            withUnsafePointer(to: &activeParams) { pPtr in
                efx_stereo_delay_f32(
                    ringBase,
                    Int32(delayCapacity),
                    &writeIdx,
                    &smoothDelaySamplesL,
                    &smoothDelaySamplesR,
                    pPtr,
                    UnsafePointer(audioPtrs),
                    wetBase,
                    Int32(scratchFrameCapacity),
                    Int32(chCount),
                    Int32(chunk)
                )
            }

            wetFilter.process(
                channels: UnsafeBufferPointer(start: wetPtrs, count: chCount),
                frameCount: chunk
            )

            efx_wet_dry_mix_f32(
                UnsafePointer(audioPtrs),
                UnsafePointer(wetBase),
                Int32(scratchFrameCapacity),
                Int32(chCount),
                Int32(chunk),
                dryGain,
                wetGain
            )

            offset += chunk
        }
    }
}
