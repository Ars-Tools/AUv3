//
//  ChorusDSP.swift
//  AUv3.Modulation — Multi-Channel Quadrature Chorus with `MUTE.FSP` + `vDSP_biquadmD` Warmth LPF
//

import Accelerate
import AudioToolbox
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization

private struct ChorusSnapshot: Sendable {
    var rateHz: Double = 0.65
    var depthMs: Double = 4.2
    var centerDelayMs: Double = 14.0
    var feedback: Float = 0.15
    var stereoSpreadRad: Double = .pi * 0.5
    var mix: Float = 0.35
}

@Observable
public final class Chorus: EffectProcessor, @unchecked Sendable {
    public let effectID = "modulation.chorus"
    public let effectName = "Ensemble Chorus"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var rateHz: Double = 0.65        { didSet { publishSnapshot() } }
    public var depthMs: Double = 4.2        { didSet { publishSnapshot() } }
    public var centerDelayMs: Double = 14.0 { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 15.0 { didSet { publishSnapshot() } }
    public var toneLPFHz: Double = 7_500.0  { didSet { updateToneFilter() } }
    public var stereoWidthPercent: Double = 100.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 35.0    { didSet { publishSnapshot() } }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var snap0 = ChorusSnapshot()
    @ObservationIgnored private var snap1 = ChorusSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private let toneEngine: MultiChannelBiquadEngine
    @ObservationIgnored private var delayRing: [Float] = []
    @ObservationIgnored private var wetScratch: [Float] = []
    @ObservationIgnored private var wetPtrs: [UnsafeMutablePointer<Float>] = []
    @ObservationIgnored private var delayCapacity: Int = 8192 // power of two
    @ObservationIgnored private var writeIdx: Int = 0
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.toneEngine = MultiChannelBiquadEngine(stages: 1, sampleRate: sampleRate, maxChannels: 8, maxFrames: 4096)
        allocateBuffers(sampleRate: self.sampleRate, channels: 8, frames: 4096)
        updateToneFilter()
        publishSnapshot()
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

    private func allocateBuffers(sampleRate sr: Double, channels ch: Int, frames fr: Int) {
        // Max delay ~60ms -> power-of-two capacity
        let needed = max(2048, Int(ceil(sr * 0.080)))
        var cap = 2048
        while cap < needed { cap <<= 1 }
        delayCapacity = cap
        if delayRing.count < ch * cap {
            delayRing = [Float](repeating: 0, count: ch * cap)
        }
        if wetScratch.count < ch * fr {
            wetScratch = [Float](repeating: 0, count: ch * fr)
        }
        let base = wetScratch.withUnsafeMutableBufferPointer { $0.baseAddress! }
        wetPtrs = [UnsafeMutablePointer<Float>](repeating: base, count: ch)
    }

    private func updateToneFilter() {
        let fs = max(8_000.0, sampleRate)
        let hz = max(800.0, min(20_000.0, toneLPFHz))
        let sec = Model.Biquad.LPF(ω₀: min(0.49, hz / fs), Q: 0.7071)
        toneEngine.updateSections([sec])
    }

    private func publishSnapshot() {
        let snap = ChorusSnapshot(
            rateHz: max(0.05, min(8.0, rateHz)),
            depthMs: max(0.0, min(12.0, depthMs)),
            centerDelayMs: max(3.0, min(35.0, centerDelayMs)),
            feedback: Float(max(-75.0, min(75.0, feedbackPercent)) * 0.01),
            stereoSpreadRad: (.pi * 0.5) * (max(0.0, min(100.0, stereoWidthPercent)) * 0.01),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01)
        )
        os_unfair_lock_lock(&snapLock)
        let next = 1 - activeSlot.load(ordering: .acquiring)
        if next == 0 { snap0 = snap } else { snap1 = snap }
        activeSlot.store(next, ordering: .releasing)
        os_unfair_lock_unlock(&snapLock)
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
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        toneEngine.prepare(stages: 1, sampleRate: self.sampleRate, maxChannels: self.maxChannels, maxFrames: self.maxFrames)
        allocateBuffers(sampleRate: self.sampleRate, channels: self.maxChannels, frames: self.maxFrames)
        updateToneFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        toneEngine.requestReset()
    }

    @inline(__always)
    private static func readCubic(ring: UnsafePointer<Float>, mask: Int, writeIdx: Int, delaySamples: Double) -> Float {
        let d = max(1.0, min(Double(mask - 3), delaySamples))
        let intPart = Int(d)
        let frac = Float(d - Double(intPart))
        let i1 = (writeIdx - intPart) & mask
        let i0 = (i1 + 1) & mask
        let i2 = (i1 - 1) & mask
        let i3 = (i1 - 2) & mask

        let y0 = ring[i0], y1 = ring[i1], y2 = ring[i2], y3 = ring[i3]
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * frac + c2) * frac + c1) * frac + c0
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            delayRing.withUnsafeMutableBufferPointer { buf in
                if let p = buf.baseAddress { vDSP_vclr(p, 1, vDSP_Length(buf.count)) }
            }
            writeIdx = 0
            lfoPhase = 0.0
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snap0 : snap1
        let fs = sampleRate
        let phaseInc = 2.0 * .pi * s.rateHz / fs
        let centerSmp = s.centerDelayMs * 0.001 * fs
        let depthSmp = s.depthMs * 0.001 * fs
        let mask = delayCapacity - 1
        let dryGain = 1.0 - s.mix
        let wetGain = s.mix

        var offset = 0
        delayRing.withUnsafeMutableBufferPointer { ringBuf in
            wetScratch.withUnsafeMutableBufferPointer { wetBuf in
                guard let ringBase = ringBuf.baseAddress, let wetBase = wetBuf.baseAddress else { return }

                while offset < frameCount {
                    let chunk = min(maxFrames, frameCount - offset)
                    for i in 0..<chunk {
                        let basePh = lfoPhase
                        for ch in 0..<chCount {
                            let chRing = ringBase.advanced(by: ch * delayCapacity)
                            let phase = basePh + Double(ch) * s.stereoSpreadRad
                            let modDelay = centerSmp + depthSmp * sin(phase)
                            let delayed = Self.readCubic(ring: chRing, mask: mask, writeIdx: writeIdx, delaySamples: modDelay)
                            let x = channels[ch][offset + i]
                            chRing[writeIdx] = x + s.feedback * delayed
                            wetBase[ch * maxFrames + i] = delayed
                        }
                        writeIdx = (writeIdx + 1) & mask
                        lfoPhase += phaseInc
                        if lfoPhase >= 2.0 * .pi { lfoPhase -= 2.0 * .pi }
                    }

                    for ch in 0..<chCount {
                        wetPtrs[ch] = wetBase.advanced(by: ch * maxFrames)
                    }
                    wetPtrs.withUnsafeBufferPointer { wetSlice in
                        toneEngine.process(
                            channels: UnsafeBufferPointer(start: wetSlice.baseAddress, count: chCount),
                            frameCount: chunk
                        )
                    }

                    for ch in 0..<chCount {
                        let dst = channels[ch].advanced(by: offset)
                        let wetCh = wetBase.advanced(by: ch * maxFrames)
                        for i in 0..<chunk {
                            dst[i] = dryGain * dst[i] + wetGain * wetCh[i]
                        }
                    }

                    offset += chunk
                }
            }
        }
    }
}
