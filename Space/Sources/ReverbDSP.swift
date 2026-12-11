//
//  ReverbDSP.swift
//  AUv3.Space — Concert Hall Moorer-Schroeder Reverb with `MUTE.FSP` + `vDSP_biquadmD` Tone Shaping
//

import Accelerate
import AudioToolbox
import Effector
import FSP
import Foundation
import Observation
import Style
import Synchronization

private struct ReverbSnapshot: Sendable {
    var preDelaySamples: Int = 960
    var decaySeconds: Double = 2.4
    var roomSize: Double = 1.0
    var damping: Float = 0.32
    var diffusion: Float = 0.52
    var stereoWidth: Float = 1.0
    var mix: Float = 0.22
}

@Observable
public final class Reverb: EffectProcessor, @unchecked Sendable {
    // 8 mutually prime comb lengths (@ 48 kHz reference) + stereo offset of 23 samples
    private static let baseCombLengths: [Int] = [1559, 1657, 1777, 1879, 1993, 2089, 2213, 2333]
    private static let baseAllPassLengths: [Int] = [241, 557, 439, 347]
    private static let stereoSpreadSamples = 29

    public let effectID = "space.reverb"
    public let effectName = "Concert Hall Reverb"

    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public var preDelayMs: Double = 20.0      { didSet { publishSnapshot() } }
    public var decaySeconds: Double = 2.4     { didSet { publishSnapshot() } }
    public var sizePercent: Double = 78.0     { didSet { publishSnapshot() } }
    public var dampingPercent: Double = 32.0  { didSet { publishSnapshot() } }
    public var diffusionPercent: Double = 72.0 { didSet { publishSnapshot() } }
    public var lowCutHz: Double = 110.0       { didSet { updateToneFilter() } }
    public var airShelfDB: Double = -1.5      { didSet { updateToneFilter() } }
    public var mixPercent: Double = 22.0      { didSet { publishSnapshot() } }

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var snap0 = ReverbSnapshot()
    @ObservationIgnored private var snap1 = ReverbSnapshot()
    @ObservationIgnored private let activeSlot = Atomic<Int>(0)
    @ObservationIgnored private var snapLock = os_unfair_lock_s()

    @ObservationIgnored private let toneEngine: MultiChannelBiquadEngine

    // Pre-allocated delay lines for Left/Even (side 0) & Right/Odd (side 1)
    @ObservationIgnored private var preDelayRing: [Float] = []
    @ObservationIgnored private var preDelayMask: Int = 16_383
    @ObservationIgnored private var preDelayWrite: Int = 0

    @ObservationIgnored private var combBuffers: [Float] = []       // 2 sides * 8 combs * maxCombCap
    @ObservationIgnored private var maxCombCap: Int = 8192
    @ObservationIgnored private var combWriteIdx: [Int] = [Int](repeating: 0, count: 16)
    @ObservationIgnored private var combFilterStore: [Float] = [Float](repeating: 0, count: 16)
    @ObservationIgnored private var combLengths: [Int] = [Int](repeating: 1600, count: 16)
    @ObservationIgnored private var combFeedback: [Float] = [Float](repeating: 0.84, count: 16)

    @ObservationIgnored private var apBuffers: [Float] = []         // 2 sides * 4 allpasses * maxAPCap
    @ObservationIgnored private var maxAPCap: Int = 2048
    @ObservationIgnored private var apWriteIdx: [Int] = [Int](repeating: 0, count: 8)
    @ObservationIgnored private var apLengths: [Int] = [Int](repeating: 300, count: 8)

    @ObservationIgnored private var wetScratch: [Float] = []
    @ObservationIgnored private var wetPtrs: [UnsafeMutablePointer<Float>] = []
    @ObservationIgnored private var appliedDecay: Double = -1.0
    @ObservationIgnored private var appliedSize: Double = -1.0
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.toneEngine = MultiChannelBiquadEngine(stages: 2, sampleRate: sampleRate, maxChannels: 8, maxFrames: 4096)
        allocateBuffers(sampleRate: self.sampleRate, channels: 8, frames: 4096)
        updateToneFilter()
        publishSnapshot()
    }

    public func resetDefaults() {
        preDelayMs = 20.0
        decaySeconds = 2.4
        sizePercent = 78.0
        dampingPercent = 32.0
        diffusionPercent = 72.0
        lowCutHz = 110.0
        airShelfDB = -1.5
        mixPercent = 22.0
    }

    private func allocateBuffers(sampleRate sr: Double, channels ch: Int, frames fr: Int) {
        let scale = sr / 48_000.0
        var pdCap = 8192
        let pdNeed = max(4096, Int(ceil(sr * 0.20)))
        while pdCap < pdNeed { pdCap <<= 1 }
        preDelayMask = pdCap - 1
        if preDelayRing.count < pdCap {
            preDelayRing = [Float](repeating: 0, count: pdCap)
        }

        var cCap = 4096
        let cNeed = Int(ceil(Double(Self.baseCombLengths.max()! + Self.stereoSpreadSamples) * scale * 1.8)) + 64
        while cCap < cNeed { cCap <<= 1 }
        maxCombCap = cCap
        if combBuffers.count < 16 * cCap {
            combBuffers = [Float](repeating: 0, count: 16 * cCap)
        }

        var aCap = 1024
        let aNeed = Int(ceil(Double(Self.baseAllPassLengths.max()! + Self.stereoSpreadSamples) * scale * 1.8)) + 64
        while aCap < aNeed { aCap <<= 1 }
        maxAPCap = aCap
        if apBuffers.count < 8 * aCap {
            apBuffers = [Float](repeating: 0, count: 8 * aCap)
        }

        if wetScratch.count < ch * fr {
            wetScratch = [Float](repeating: 0, count: ch * fr)
        }
        let base = wetScratch.withUnsafeMutableBufferPointer { $0.baseAddress! }
        wetPtrs = [UnsafeMutablePointer<Float>](repeating: base, count: ch)
        appliedDecay = -1.0
        appliedSize = -1.0
    }

    private func updateToneFilter() {
        let fs = max(8_000.0, sampleRate)
        let hp = Model.Biquad.HPF(ω₀: max(20.0, min(800.0, lowCutHz)) / fs, Q: 0.7071)
        let air = Model.Biquad.HSF(ω₀: min(0.45, 6_500.0 / fs), Q: 0.7071, dB: max(-15.0, min(9.0, airShelfDB)))
        toneEngine.updateSections([hp, air])
    }

    private func publishSnapshot() {
        let fs = max(8_000.0, sampleRate)
        let pdSmp = max(1, min(preDelayMask - 2, Int((max(0.0, min(150.0, preDelayMs)) * 0.001 * fs).rounded())))
        let sizeNorm = 0.45 + 1.05 * (max(10.0, min(100.0, sizePercent)) * 0.01)
        let diff = Float(0.20 + 0.52 * (max(0.0, min(100.0, diffusionPercent)) * 0.01))
        let damp = Float(0.05 + 0.75 * (max(0.0, min(100.0, dampingPercent)) * 0.01))
        let snap = ReverbSnapshot(
            preDelaySamples: pdSmp,
            decaySeconds: max(0.20, min(18.0, decaySeconds)),
            roomSize: sizeNorm,
            damping: damp,
            diffusion: diff,
            stereoWidth: 1.0,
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
            ParameterDescriptor(id: "preDelay", name: "Pre-Delay", unit: .milliseconds, range: 0.0...150.0, defaultValue: 20.0),
            ParameterDescriptor(id: "decay", name: "Decay RT60", unit: .seconds, range: 0.20...18.0, defaultValue: 2.4, mapping: .logarithmic(0.20...18.0)),
            ParameterDescriptor(id: "size", name: "Hall Size", unit: .percent, range: 10.0...100.0, defaultValue: 78.0),
            ParameterDescriptor(id: "damping", name: "HF Damp", unit: .percent, range: 0.0...100.0, defaultValue: 32.0),
            ParameterDescriptor(id: "diffusion", name: "Diffusion", unit: .percent, range: 0.0...100.0, defaultValue: 72.0),
            ParameterDescriptor(id: "lowCut", name: "Low Cut", unit: .hertz, range: 20.0...800.0, defaultValue: 110.0, mapping: .logarithmic(20.0...800.0)),
            ParameterDescriptor(id: "airShelf", name: "Air Shelf", unit: .decibels, range: -15.0...9.0, defaultValue: -1.5),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 22.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "preDelay":  return preDelayMs
        case "decay":     return decaySeconds
        case "size":      return sizePercent
        case "damping":   return dampingPercent
        case "diffusion": return diffusionPercent
        case "lowCut":    return lowCutHz
        case "airShelf":  return airShelfDB
        case "mix":       return mixPercent
        default:          return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "preDelay":  preDelayMs = max(0.0, min(150.0, value))
        case "decay":     decaySeconds = max(0.20, min(18.0, value))
        case "size":      sizePercent = max(10.0, min(100.0, value))
        case "damping":   dampingPercent = max(0.0, min(100.0, value))
        case "diffusion": diffusionPercent = max(0.0, min(100.0, value))
        case "lowCut":    lowCutHz = max(20.0, min(800.0, value))
        case "airShelf":  airShelfDB = max(-15.0, min(9.0, value))
        case "mix":       mixPercent = max(0.0, min(100.0, value))
        default: break
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        toneEngine.prepare(stages: 2, sampleRate: self.sampleRate, maxChannels: self.maxChannels, maxFrames: self.maxFrames)
        allocateBuffers(sampleRate: self.sampleRate, channels: self.maxChannels, frames: self.maxFrames)
        updateToneFilter()
        publishSnapshot()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
        toneEngine.requestReset()
    }

    private func updateCombGeometryIfNeeded(size: Double, decay: Double) {
        guard abs(size - appliedSize) > 1.0e-5 || abs(decay - appliedDecay) > 1.0e-5 else { return }
        appliedSize = size
        appliedDecay = decay
        let srScale = (sampleRate / 48_000.0) * size
        for side in 0..<2 {
            let spread = side * Self.stereoSpreadSamples
            for c in 0..<8 {
                let idx = side * 8 + c
                let len = max(64, min(maxCombCap - 4, Int((Double(Self.baseCombLengths[c] + spread) * srScale).rounded())))
                combLengths[idx] = len
                if combWriteIdx[idx] >= len { combWriteIdx[idx] %= len }
                // RT60 exact feedback gain: g = 10^(-3 * L / (T60 * fs))
                let g = pow(10.0, (-3.0 * Double(len)) / max(100.0, decay * sampleRate))
                combFeedback[idx] = Float(min(0.985, max(0.05, g)))
            }
            for a in 0..<4 {
                let idx = side * 4 + a
                let len = max(32, min(maxAPCap - 4, Int((Double(Self.baseAllPassLengths[a] + spread) * srScale).rounded())))
                apLengths[idx] = len
                if apWriteIdx[idx] >= len { apWriteIdx[idx] %= len }
            }
        }
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            preDelayRing.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclr(p, 1, vDSP_Length($0.count)) } }
            combBuffers.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclr(p, 1, vDSP_Length($0.count)) } }
            apBuffers.withUnsafeMutableBufferPointer { if let p = $0.baseAddress { vDSP_vclr(p, 1, vDSP_Length($0.count)) } }
            for i in 0..<16 { combFilterStore[i] = 0; combWriteIdx[i] = 0 }
            for i in 0..<8 { apWriteIdx[i] = 0 }
            preDelayWrite = 0
        }

        let chCount = min(channels.count, maxChannels)
        let s = (activeSlot.load(ordering: .acquiring) == 0) ? snap0 : snap1
        updateCombGeometryIfNeeded(size: s.roomSize, decay: s.decaySeconds)

        let invCh = 1.0 / Float(chCount)
        let inputAtten: Float = 0.032
        let damp1 = s.damping
        let damp2 = 1.0 - damp1
        let apGain = s.diffusion
        let dryGain = 1.0 - s.mix
        let wetGain = s.mix

        var offset = 0
        preDelayRing.withUnsafeMutableBufferPointer { pdBuf in
            combBuffers.withUnsafeMutableBufferPointer { cBuf in
                apBuffers.withUnsafeMutableBufferPointer { aBuf in
                    wetScratch.withUnsafeMutableBufferPointer { wetBuf in
                        guard let pdBase = pdBuf.baseAddress,
                              let combBase = cBuf.baseAddress,
                              let apBase = aBuf.baseAddress,
                              let wetBase = wetBuf.baseAddress else { return }

                        while offset < frameCount {
                            let chunk = min(maxFrames, frameCount - offset)
                            for i in 0..<chunk {
                                var monoIn: Float = 0.0
                                for ch in 0..<chCount {
                                    monoIn += channels[ch][offset + i]
                                }
                                monoIn *= (invCh * inputAtten)

                                pdBase[preDelayWrite] = monoIn
                                let pdRead = (preDelayWrite - s.preDelaySamples) & preDelayMask
                                let tankIn = pdBase[pdRead]
                                preDelayWrite = (preDelayWrite + 1) & preDelayMask

                                var outSide0: Float = 0.0
                                var outSide1: Float = 0.0

                                // 8 Parallel damped feedback comb filters per stereo side
                                for c in 0..<8 {
                                    let idx0 = c
                                    let line0 = combBase.advanced(by: idx0 * maxCombCap)
                                    let w0 = combWriteIdx[idx0]
                                    let y0 = line0[w0]
                                    let fs0 = y0 * damp2 + combFilterStore[idx0] * damp1
                                    combFilterStore[idx0] = fs0
                                    line0[w0] = tankIn + fs0 * combFeedback[idx0]
                                    combWriteIdx[idx0] = (w0 + 1 >= combLengths[idx0]) ? 0 : (w0 + 1)
                                    outSide0 += y0

                                    let idx1 = 8 + c
                                    let line1 = combBase.advanced(by: idx1 * maxCombCap)
                                    let w1 = combWriteIdx[idx1]
                                    let y1 = line1[w1]
                                    let fs1 = y1 * damp2 + combFilterStore[idx1] * damp1
                                    combFilterStore[idx1] = fs1
                                    line1[w1] = tankIn + fs1 * combFeedback[idx1]
                                    combWriteIdx[idx1] = (w1 + 1 >= combLengths[idx1]) ? 0 : (w1 + 1)
                                    outSide1 += y1
                                }

                                // 4 Series Schroeder diffusing all-pass stages per stereo side
                                for a in 0..<4 {
                                    let idx0 = a
                                    let ap0 = apBase.advanced(by: idx0 * maxAPCap)
                                    let w0 = apWriteIdx[idx0]
                                    let bufOut0 = ap0[w0]
                                    let v0 = outSide0
                                    outSide0 = -v0 + bufOut0
                                    ap0[w0] = v0 + bufOut0 * apGain
                                    apWriteIdx[idx0] = (w0 + 1 >= apLengths[idx0]) ? 0 : (w0 + 1)

                                    let idx1 = 4 + a
                                    let ap1 = apBase.advanced(by: idx1 * maxAPCap)
                                    let w1 = apWriteIdx[idx1]
                                    let bufOut1 = ap1[w1]
                                    let v1 = outSide1
                                    outSide1 = -v1 + bufOut1
                                    ap1[w1] = v1 + bufOut1 * apGain
                                    apWriteIdx[idx1] = (w1 + 1 >= apLengths[idx1]) ? 0 : (w1 + 1)
                                }

                                for ch in 0..<chCount {
                                    wetBase[ch * maxFrames + i] = (ch % 2 == 0) ? outSide0 : outSide1
                                }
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
    }
}
