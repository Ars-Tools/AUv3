//
//  DelayDSP.swift
//  AUv3.Space — Multi-Channel Stereo / Ping-Pong Delay with `MUTE.FSP` + `vDSP_biquadmD` Band-Limiting
//

import Accelerate
import AudioToolbox
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization

private struct DelaySnapshot: Sendable {
    var timeLMs: Double = 375.0
    var timeRMs: Double = 500.0
    var feedback: Float = 0.38
    var crossfeed: Float = 0.25
    var mix: Float = 0.25
}

@Observable
public final class StereoDelay: EffectProcessor, @unchecked Sendable {
    public let effectID = "space.delay"
    public let effectName = "Stereo Ping-Pong Delay"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var timeLMs: Double = 375.0        { didSet { publishSnapshot() } }
    public var timeRMs: Double = 500.0        { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 38.0 { didSet { publishSnapshot() } }
    public var crossfeedPercent: Double = 25.0 { didSet { publishSnapshot() } }
    public var lowCutHz: Double = 140.0       { didSet { updateWetFilter() } }
    public var highCutHz: Double = 6_200.0    { didSet { updateWetFilter() } }
    public var mixPercent: Double = 25.0      { didSet { publishSnapshot() } }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var snap0 = DelaySnapshot()
    @ObservationIgnored private var snap1 = DelaySnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private let wetFilter: MultiChannelBiquadEngine
    @ObservationIgnored private var delayRing: [Float] = []
    @ObservationIgnored private var wetScratch: [Float] = []
    @ObservationIgnored private var tapScratch: [Float] = [Float](repeating: 0, count: 8)
    @ObservationIgnored private var wetPtrs: [UnsafeMutablePointer<Float>] = []
    @ObservationIgnored private var delayCapacity: Int = 131_072 // power of two (~2.7s @ 48kHz)
    @ObservationIgnored private var writeIdx: Int = 0
    @ObservationIgnored private var smoothDelaySamplesL: Double = 18_000.0
    @ObservationIgnored private var smoothDelaySamplesR: Double = 24_000.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.wetFilter = MultiChannelBiquadEngine(stages: 2, sampleRate: sampleRate, maxChannels: 8, maxFrames: 4096)
        allocateBuffers(sampleRate: self.sampleRate, channels: 8, frames: 4096)
        smoothDelaySamplesL = timeLMs * 0.001 * self.sampleRate
        smoothDelaySamplesR = timeRMs * 0.001 * self.sampleRate
        updateWetFilter()
        publishSnapshot()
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

    private func allocateBuffers(sampleRate sr: Double, channels ch: Int, frames fr: Int) {
        let needed = max(65_536, Int(ceil(sr * 2.2)))
        var cap = 65_536
        while cap < needed { cap <<= 1 }
        delayCapacity = cap
        if delayRing.count < ch * cap {
            delayRing = [Float](repeating: 0, count: ch * cap)
        }
        if wetScratch.count < ch * fr {
            wetScratch = [Float](repeating: 0, count: ch * fr)
        }
        if tapScratch.count < ch {
            tapScratch = [Float](repeating: 0, count: ch)
        }
        let base = wetScratch.withUnsafeMutableBufferPointer { $0.baseAddress! }
        wetPtrs = [UnsafeMutablePointer<Float>](repeating: base, count: ch)
    }

    private func updateWetFilter() {
        let fs = max(8_000.0, sampleRate)
        let hp = Model.Biquad.HPF(ω₀: max(20.0, min(1_500.0, lowCutHz)) / fs, Q: 0.7071)
        let lp = Model.Biquad.LPF(ω₀: min(0.485, max(800.0, min(20_000.0, highCutHz)) / fs), Q: 0.7071)
        wetFilter.updateSections([hp, lp])
    }

    private func publishSnapshot() {
        let snap = DelaySnapshot(
            timeLMs: max(5.0, min(2_000.0, timeLMs)),
            timeRMs: max(5.0, min(2_000.0, timeRMs)),
            feedback: Float(max(0.0, min(92.0, feedbackPercent)) * 0.01),
            crossfeed: Float(max(0.0, min(100.0, crossfeedPercent)) * 0.01),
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
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        wetFilter.prepare(stages: 2, sampleRate: self.sampleRate, maxChannels: self.maxChannels, maxFrames: self.maxFrames)
        allocateBuffers(sampleRate: self.sampleRate, channels: self.maxChannels, frames: self.maxFrames)
        smoothDelaySamplesL = timeLMs * 0.001 * self.sampleRate
        smoothDelaySamplesR = timeRMs * 0.001 * self.sampleRate
        updateWetFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        wetFilter.requestReset()
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            delayRing.withUnsafeMutableBufferPointer { buf in
                if let p = buf.baseAddress { vDSP_vclr(p, 1, vDSP_Length(buf.count)) }
            }
            writeIdx = 0
            let sSnap = (activeSlot.load(ordering: .acquiring) == 0) ? snap0 : snap1
            smoothDelaySamplesL = sSnap.timeLMs * 0.001 * sampleRate
            smoothDelaySamplesR = sSnap.timeRMs * 0.001 * sampleRate
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snap0 : snap1
        let targetL = s.timeLMs * 0.001 * sampleRate
        let targetR = s.timeRMs * 0.001 * sampleRate
        let slewCoeff = 1.0 - exp(-1.0 / max(32.0, 0.006 * sampleRate))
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
                        smoothDelaySamplesL += slewCoeff * (targetL - smoothDelaySamplesL)
                        smoothDelaySamplesR += slewCoeff * (targetR - smoothDelaySamplesR)

                        for ch in 0..<chCount {
                            let dSmp = (ch % 2 == 0) ? smoothDelaySamplesL : smoothDelaySamplesR
                            let clamped = max(1.0, min(Double(mask - 2), dSmp))
                            let intD = Int(clamped)
                            let frac = Float(clamped - Double(intD))
                            let chRing = ringBase.advanced(by: ch * delayCapacity)
                            let r0 = (writeIdx - intD) & mask
                            let r1 = (r0 - 1) & mask
                            tapScratch[ch] = chRing[r0] + frac * (chRing[r1] - chRing[r0])
                        }

                        for ch in 0..<chCount {
                            let partner = (chCount >= 2) ? ((ch + 1) % chCount) : ch
                            let selfTap = tapScratch[ch]
                            let crossTap = tapScratch[partner]
                            let blendedTap = (1.0 - s.crossfeed) * selfTap + s.crossfeed * crossTap
                            let x = channels[ch][offset + i]
                            ringBase[ch * delayCapacity + writeIdx] = tanh(x + s.feedback * blendedTap)
                            wetBase[ch * maxFrames + i] = selfTap
                        }

                        writeIdx = (writeIdx + 1) & mask
                    }

                    for ch in 0..<chCount {
                        wetPtrs[ch] = wetBase.advanced(by: ch * maxFrames)
                    }
                    wetPtrs.withUnsafeBufferPointer { wetSlice in
                        wetFilter.process(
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
