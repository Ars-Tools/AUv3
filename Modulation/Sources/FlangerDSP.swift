//
//  FlangerDSP.swift
//  AUv3.Modulation — Through-Zero / Comb Stereo Flanger
//

import Accelerate
import AudioToolbox
import Effector
import Foundation
import Observation
import Style
import Synchronization

private struct FlangerSnapshot: Sendable {
    var rateHz: Double = 0.28
    var depthMs: Double = 2.4
    var manualMs: Double = 2.8
    var feedback: Float = 0.62
    var stereoSpreadRad: Double = .pi * 0.5
    var mix: Float = 0.45
}

@Observable
public final class Flanger: EffectProcessor, @unchecked Sendable {
    public let effectID = "modulation.flanger"
    public let effectName = "Jet Flanger"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var rateHz: Double = 0.28           { didSet { publishSnapshot() } }
    public var depthMs: Double = 2.4           { didSet { publishSnapshot() } }
    public var manualMs: Double = 2.8          { didSet { publishSnapshot() } }
    public var feedbackPercent: Double = 62.0  { didSet { publishSnapshot() } }
    public var stereoWidthPercent: Double = 100.0 { didSet { publishSnapshot() } }
    public var mixPercent: Double = 45.0       { didSet { publishSnapshot() } }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var snap0 = FlangerSnapshot()
    @ObservationIgnored private var snap1 = FlangerSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private var delayRing: [Float] = []
    @ObservationIgnored private var delayCapacity: Int = 4096
    @ObservationIgnored private var writeIdx: Int = 0
    @ObservationIgnored private var lfoPhase: Double = 0.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        allocateBuffers(sampleRate: self.sampleRate, channels: 8)
        publishSnapshot()
    }

    public func resetDefaults() {
        rateHz = 0.28
        depthMs = 2.4
        manualMs = 2.8
        feedbackPercent = 62.0
        stereoWidthPercent = 100.0
        mixPercent = 45.0
    }

    private func allocateBuffers(sampleRate sr: Double, channels ch: Int) {
        let needed = max(1024, Int(ceil(sr * 0.030)))
        var cap = 1024
        while cap < needed { cap <<= 1 }
        delayCapacity = cap
        if delayRing.count < ch * cap {
            delayRing = [Float](repeating: 0, count: ch * cap)
        }
    }

    private func publishSnapshot() {
        let snap = FlangerSnapshot(
            rateHz: max(0.02, min(10.0, rateHz)),
            depthMs: max(0.0, min(6.0, depthMs)),
            manualMs: max(0.3, min(10.0, manualMs)),
            feedback: Float(max(-92.0, min(92.0, feedbackPercent)) * 0.01),
            stereoSpreadRad: (.pi * 0.5) * (max(0.0, min(100.0, stereoWidthPercent)) * 0.01),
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
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        allocateBuffers(sampleRate: self.sampleRate, channels: self.maxChannels)
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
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
        let manualSmp = s.manualMs * 0.001 * fs
        let depthSmp = s.depthMs * 0.001 * fs
        let mask = delayCapacity - 1
        let dryGain = 1.0 - 0.5 * s.mix
        let wetGain = 0.5 * s.mix

        delayRing.withUnsafeMutableBufferPointer { ringBuf in
            guard let ringBase = ringBuf.baseAddress else { return }
            for i in 0..<frameCount {
                let basePh = lfoPhase
                for ch in 0..<chCount {
                    let chRing = ringBase.advanced(by: ch * delayCapacity)
                    let mod01 = 0.5 * (1.0 + sin(basePh + Double(ch) * s.stereoSpreadRad))
                    let d = max(1.0, min(Double(mask - 2), manualSmp + depthSmp * mod01))
                    let intD = Int(d)
                    let frac = Float(d - Double(intD))
                    let r0 = (writeIdx - intD) & mask
                    let r1 = (r0 - 1) & mask
                    let delayed = chRing[r0] + frac * (chRing[r1] - chRing[r0])

                    let x = channels[ch][i]
                    let fbSample = tanh(x + s.feedback * delayed)
                    chRing[writeIdx] = fbSample
                    channels[ch][i] = dryGain * x + wetGain * delayed
                }
                writeIdx = (writeIdx + 1) & mask
                lfoPhase += phaseInc
                if lfoPhase >= 2.0 * .pi { lfoPhase -= 2.0 * .pi }
            }
        }
    }
}
