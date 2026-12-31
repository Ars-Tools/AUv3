//
//  ChorusDSP.swift
//  AUv3.Modulation — Multi-Channel Quadrature Chorus (`MUTE.FSP` + `MUCE.Auxiliary` + C11 Cubic Kernel)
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
public final class Chorus: EffectProcessor, @unchecked Sendable {
    public let effectID = "modulation.chorus"
    public let effectName = "Ensemble Chorus"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var rateHz: Double = 0.65              { didSet { publishSnapshot() } }
    public var depthMs: Double = 4.2              { didSet { publishSnapshot() } }
    public var centerDelayMs: Double = 14.0       { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 15.0     { didSet { publishSnapshot() } }
    public var toneLPFHz: Double = 7_500.0        { didSet { updateToneFilter() } }
    public var stereoWidthPercent: Double = 100.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 35.0          { didSet { publishSnapshot() } }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_chorus_params_t>
    @ObservationIgnored private var activeParams = efx_chorus_params_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private let toneEngine: MultiChannelBiquadEngine
    @ObservationIgnored private var delayRingMem: Autorelease.Memory
    @ObservationIgnored private var wetScratchMem: Autorelease.Memory
    @ObservationIgnored private var wetPtrsMem: Autorelease.Memory
    @ObservationIgnored private var audioChunkPtrsMem: Autorelease.Memory
    @ObservationIgnored private var delayCapacity: Int = 8192
    @ObservationIgnored private var ringChannelCapacity: Int = 8
    @ObservationIgnored private var scratchFrameCapacity: Int = 4096
    @ObservationIgnored private var writeIdx: Int32 = 0
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        self.sampleRate = sr
        let initCap = Self.computeDelayCap(sampleRate: sr)
        self.delayCapacity = initCap
        self.ringChannelCapacity = 8
        self.scratchFrameCapacity = 4096

        let initParams = Self.makeCParams(
            sampleRate: sr, rateHz: 0.65, depthMs: 4.2, centerDelayMs: 14.0,
            feedbackPercent: 15.0, stereoWidthPercent: 100.0, mixPercent: 35.0
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initParams, count: 1)
        self.activeParams = initParams

        self.toneEngine = MultiChannelBiquadEngine(stages: 1, sampleRate: sr, maxChannels: 8, maxFrames: 4096)
        self.delayRingMem = Autorelease.Memory(repeating: Float(0), count: 8 * initCap)
        self.wetScratchMem = Autorelease.Memory(repeating: Float(0), count: 8 * 4096)
        self.wetPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        self.audioChunkPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        rebuildWetPointers(channels: 8, frames: 4096)
        updateToneFilter()
    }

    public func resetDefaults() {
        rateHz = 0.65
        depthMs = 4.2
        centerDelayMs = 14.0
        feedbackPercent = 15.0
        toneLPFHz = 7_500.0
        stereoWidthPercent = 100.0
        mixPercent = 35.0
    }

    private static func computeDelayCap(sampleRate sr: Double) -> Int {
        let needed = max(2048, Int(ceil(sr * 0.080)))
        var cap = 2048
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
        rateHz: Double,
        depthMs: Double,
        centerDelayMs: Double,
        feedbackPercent: Double,
        stereoWidthPercent: Double,
        mixPercent: Double
    ) -> efx_chorus_params_t {
        efx_chorus_params_t(
            sample_rate: max(8_000.0, sampleRate),
            rate_hz: max(0.05, min(8.0, rateHz)),
            depth_ms: max(0.0, min(12.0, depthMs)),
            center_delay_ms: max(3.0, min(35.0, centerDelayMs)),
            stereo_spread_rad: (.pi * 0.5) * (max(0.0, min(100.0, stereoWidthPercent)) * 0.01),
            feedback: Float(max(-75.0, min(75.0, feedbackPercent)) * 0.01),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
    }

    private func updateToneFilter() {
        let fs = max(8_000.0, sampleRate)
        let hz = max(800.0, min(20_000.0, toneLPFHz))
        let sec = Model.Biquad.LPF(ω₀: min(0.49, hz / fs), Q: 0.7071067811865475)
        toneEngine.updateSections([sec])
    }

    private func publishSnapshot() {
        let p = Self.makeCParams(
            sampleRate: sampleRate, rateHz: rateHz, depthMs: depthMs, centerDelayMs: centerDelayMs,
            feedbackPercent: feedbackPercent, stereoWidthPercent: stereoWidthPercent, mixPercent: mixPercent
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
    }

    // MARK: - EffectProcessor

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "rate", name: "Rate", unit: .hertz, range: 0.05...8.0, defaultValue: 0.65, mapping: .logarithmic(0.05...8.0)),
            ParameterDescriptor(id: "depth", name: "Depth", unit: .milliseconds, range: 0.0...12.0, defaultValue: 4.2),
            ParameterDescriptor(id: "delay", name: "Pre-Delay", unit: .milliseconds, range: 3.0...35.0, defaultValue: 14.0),
            ParameterDescriptor(id: "feedback", name: "Feedback", unit: .percent, range: -75.0...75.0, defaultValue: 15.0),
            ParameterDescriptor(id: "tone", name: "Warmth LPF", unit: .hertz, range: 800.0...20_000.0, defaultValue: 7_500.0, mapping: .logarithmic(800.0...20_000.0)),
            ParameterDescriptor(id: "width", name: "Width", unit: .percent, range: 0.0...100.0, defaultValue: 100.0),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 35.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "rate":     return rateHz
        case "depth":    return depthMs
        case "delay":    return centerDelayMs
        case "feedback": return feedbackPercent
        case "tone":     return toneLPFHz
        case "width":    return stereoWidthPercent
        case "mix":      return mixPercent
        default:         return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "rate":     rateHz = max(0.05, min(8.0, value))
        case "depth":    depthMs = max(0.0, min(12.0, value))
        case "delay":    centerDelayMs = max(3.0, min(35.0, value))
        case "feedback": feedbackPercent = max(-75.0, min(75.0, value))
        case "tone":     toneLPFHz = max(800.0, min(20_000.0, value))
        case "width":    stereoWidthPercent = max(0.0, min(100.0, value))
        case "mix":      mixPercent = max(0.0, min(100.0, value))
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

        toneEngine.prepare(stages: 1, sampleRate: sr, maxChannels: ch, maxFrames: fr)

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
        lfoPhase = 0.0
        updateToneFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        toneEngine.requestReset()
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
                efx_chorus_delay_f32(
                    ringBase,
                    Int32(delayCapacity),
                    &writeIdx,
                    &lfoPhase,
                    pPtr,
                    UnsafePointer(audioPtrs),
                    wetBase,
                    Int32(scratchFrameCapacity),
                    Int32(chCount),
                    Int32(chunk)
                )
            }

            toneEngine.process(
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
