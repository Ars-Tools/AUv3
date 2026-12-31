//
//  ReverbDSP.swift
//  AUv3.Space — Concert Hall Moorer-Schroeder Reverb (`MUTE.FSP` + `MUCE.Auxiliary` + C11 Unity All-Pass)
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
public final class Reverb: EffectProcessor, @unchecked Sendable {
    // 16 mutually prime comb lengths (@ 48 kHz: 8 Left + 8 Right distinct primes)
    private static let primeCombLengths: [Int] = [
        1559, 1657, 1777, 1879, 1993, 2089, 2213, 2333,
        1583, 1693, 1801, 1907, 2017, 2113, 2239, 2357,
    ]
    // 8 mutually prime all-pass lengths (@ 48 kHz: 4 Left + 4 Right distinct primes)
    private static let primeAllPassLengths: [Int] = [
        241, 557, 439, 347,
        269, 587, 463, 373,
    ]

    public let effectID = "space.reverb"
    public let effectName = "Concert Hall Reverb"

    public var isBypassed: Bool = false {
        didSet { rtBypass.write(isBypassed) }
    }

    public var preDelayMs: Double = 20.0       { didSet { publishSnapshot() } }
    public var decaySeconds: Double = 2.4      { didSet { publishSnapshot() } }
    public var sizePercent: Double = 78.0      { didSet { publishSnapshot() } }
    public var dampingPercent: Double = 32.0   { didSet { publishSnapshot() } }
    public var diffusionPercent: Double = 72.0 { didSet { publishSnapshot() } }
    public var lowCutHz: Double = 110.0        { didSet { updateToneFilter() } }
    public var airShelfDB: Double = -1.5       { didSet { updateToneFilter() } }
    public var mixPercent: Double = 22.0       { didSet { publishSnapshot() } }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_reverb_params_t>
    @ObservationIgnored private var activeParams = efx_reverb_params_t()
    @ObservationIgnored private var tankState = efx_reverb_state_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private let toneEngine: MultiChannelBiquadEngine

    @ObservationIgnored private var preDelayRingMem: Autorelease.Memory
    @ObservationIgnored private var preDelayCap: Int
    @ObservationIgnored private var combRingsMem: Autorelease.Memory
    @ObservationIgnored private var maxCombCap: Int
    @ObservationIgnored private var apRingsMem: Autorelease.Memory
    @ObservationIgnored private var maxAPCap: Int

    @ObservationIgnored private var wetScratchMem: Autorelease.Memory
    @ObservationIgnored private var wetPtrsMem: Autorelease.Memory
    @ObservationIgnored private var audioChunkPtrsMem: Autorelease.Memory
    @ObservationIgnored private var channelCapacity: Int = 8
    @ObservationIgnored private var scratchFrameCapacity: Int = 4096
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)

    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        self.sampleRate = sr

        let caps = Self.computeCapacities(sampleRate: sr)
        self.preDelayCap = caps.pdCap
        self.maxCombCap = caps.combCap
        self.maxAPCap = caps.apCap

        let initParams = Self.makeCParams(
            sampleRate: sr,
            preDelayCap: caps.pdCap,
            maxCombCap: caps.combCap,
            maxAPCap: caps.apCap,
            preDelayMs: 20.0,
            decaySeconds: 2.4,
            sizePercent: 78.0,
            dampingPercent: 32.0,
            diffusionPercent: 72.0,
            mixPercent: 22.0
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initParams, count: 1)
        self.activeParams = initParams

        self.toneEngine = MultiChannelBiquadEngine(stages: 2, sampleRate: sr, maxChannels: 8, maxFrames: 4096)
        self.preDelayRingMem = Autorelease.Memory(repeating: Float(0), count: 2 * caps.pdCap)
        self.combRingsMem = Autorelease.Memory(repeating: Float(0), count: 16 * caps.combCap)
        self.apRingsMem = Autorelease.Memory(repeating: Float(0), count: 8 * caps.apCap)
        self.wetScratchMem = Autorelease.Memory(repeating: Float(0), count: 8 * 4096)
        self.wetPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        self.audioChunkPtrsMem = Autorelease.Memory(byteCount: 8 * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        rebuildWetPointers(channels: 8, frames: 4096)
        updateToneFilter()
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

    private static func computeCapacities(sampleRate sr: Double) -> (pdCap: Int, combCap: Int, apCap: Int) {
        let scale = sr / 48_000.0
        var pdCap = 8192
        let pdNeed = max(4096, Int(ceil(sr * 0.22)))
        while pdCap < pdNeed { pdCap <<= 1 }

        var cCap = 4096
        let cNeed = Int(ceil(Double(primeCombLengths.max()!) * scale * 1.8)) + 64
        while cCap < cNeed { cCap <<= 1 }

        var aCap = 1024
        let aNeed = Int(ceil(Double(primeAllPassLengths.max()!) * scale * 1.8)) + 64
        while aCap < aNeed { aCap <<= 1 }

        return (pdCap, cCap, aCap)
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
        preDelayCap: Int,
        maxCombCap: Int,
        maxAPCap: Int,
        preDelayMs: Double,
        decaySeconds: Double,
        sizePercent: Double,
        dampingPercent: Double,
        diffusionPercent: Double,
        mixPercent: Double
    ) -> efx_reverb_params_t {
        let fs = max(8_000.0, sampleRate)
        let pdMask = preDelayCap - 1
        let pdSmp = max(1, min(pdMask - 2, Int((max(0.0, min(150.0, preDelayMs)) * 0.001 * fs).rounded())))
        let sizeNorm = 0.45 + 1.05 * (max(10.0, min(100.0, sizePercent)) * 0.01)
        let diff = Float(0.20 + 0.52 * (max(0.0, min(100.0, diffusionPercent)) * 0.01))
        let clampedDecay = max(0.20, min(18.0, decaySeconds))

        // Sample-rate-invariant 1-pole loop damping cutoff: 18 kHz (0%) -> 1.2 kHz (100%)
        let clampedDamp = max(0.0, min(100.0, dampingPercent))
        let dampHz = 18_000.0 * pow(1.0 / 15.0, clampedDamp * 0.01)
        let dampPole = Float(exp(-2.0 * .pi * min(0.42 * fs, dampHz) / fs))

        let srScale = (fs / 48_000.0) * sizeNorm
        var p = efx_reverb_params_t()
        p.sample_rate = fs
        p.pre_delay_samples = Int32(pdSmp)
        p.damp_pole = dampPole
        p.diffusion = diff
        p.mix = Float(max(0.0, min(100.0, mixPercent)) * 0.01)

        withUnsafeMutableBytes(of: &p.target_comb_lengths) { lenBuf in
            withUnsafeMutableBytes(of: &p.comb_feedback) { fbBuf in
                let lenPtr = lenBuf.bindMemory(to: Float.self)
                let fbPtr = fbBuf.bindMemory(to: Float.self)
                for k in 0..<16 {
                    let exactIntLen = max(64, min(maxCombCap - 8, Int((Double(primeCombLengths[k]) * srScale).rounded())))
                    lenPtr[k] = Float(exactIntLen)
                    // Exact DC RT60 feedback gain: g = 10^(-3 * L / (T60 * fs))
                    let g = pow(10.0, (-3.0 * Double(exactIntLen)) / max(100.0, clampedDecay * fs))
                    fbPtr[k] = Float(min(0.992, max(0.05, g)))
                }
            }
        }
        withUnsafeMutableBytes(of: &p.target_ap_lengths) { apBuf in
            let apPtr = apBuf.bindMemory(to: Float.self)
            for k in 0..<8 {
                let exactIntLen = max(32, min(maxAPCap - 8, Int((Double(primeAllPassLengths[k]) * srScale).rounded())))
                apPtr[k] = Float(exactIntLen)
            }
        }
        return p
    }

    private func updateToneFilter() {
        let fs = max(8_000.0, sampleRate)
        let hp = Model.Biquad.HPF(ω₀: max(20.0, min(800.0, lowCutHz)) / fs, Q: 0.7071067811865475)
        let air = Model.Biquad.HSF(ω₀: min(0.45, 6_500.0 / fs), Q: 0.7071067811865475, dB: max(-15.0, min(9.0, airShelfDB)))
        toneEngine.updateSections([hp, air])
    }

    private func publishSnapshot() {
        let p = Self.makeCParams(
            sampleRate: sampleRate,
            preDelayCap: preDelayCap,
            maxCombCap: maxCombCap,
            maxAPCap: maxAPCap,
            preDelayMs: preDelayMs,
            decaySeconds: decaySeconds,
            sizePercent: sizePercent,
            dampingPercent: dampingPercent,
            diffusionPercent: diffusionPercent,
            mixPercent: mixPercent
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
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
        let sr = max(8_000.0, sampleRate)
        let ch = max(1, maxChannels)
        let fr = max(64, maxFrames)
        self.sampleRate = sr
        self.maxChannels = ch
        self.maxFrames = fr
        self.started = false

        toneEngine.prepare(stages: 2, sampleRate: sr, maxChannels: ch, maxFrames: fr)

        let caps = Self.computeCapacities(sampleRate: sr)
        if caps.pdCap != preDelayCap {
            preDelayCap = caps.pdCap
            preDelayRingMem = Autorelease.Memory(repeating: Float(0), count: 2 * preDelayCap)
        } else {
            memset(preDelayRingMem.start, 0, preDelayRingMem.count)
        }
        if caps.combCap != maxCombCap {
            maxCombCap = caps.combCap
            combRingsMem = Autorelease.Memory(repeating: Float(0), count: 16 * maxCombCap)
        } else {
            memset(combRingsMem.start, 0, combRingsMem.count)
        }
        if caps.apCap != maxAPCap {
            maxAPCap = caps.apCap
            apRingsMem = Autorelease.Memory(repeating: Float(0), count: 8 * maxAPCap)
        } else {
            memset(apRingsMem.start, 0, apRingsMem.count)
        }

        if ch > channelCapacity || fr > scratchFrameCapacity {
            channelCapacity = max(channelCapacity, ch)
            scratchFrameCapacity = max(scratchFrameCapacity, fr)
            wetScratchMem = Autorelease.Memory(repeating: Float(0), count: channelCapacity * scratchFrameCapacity)
            wetPtrsMem = Autorelease.Memory(byteCount: channelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            audioChunkPtrsMem = Autorelease.Memory(byteCount: channelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            rebuildWetPointers(channels: channelCapacity, frames: scratchFrameCapacity)
        }

        efx_reverb_state_reset(&tankState)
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
            memset(preDelayRingMem.start, 0, preDelayRingMem.count)
            memset(combRingsMem.start, 0, combRingsMem.count)
            memset(apRingsMem.start, 0, apRingsMem.count)
            efx_reverb_state_reset(&tankState)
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
        let pdBase = preDelayRingMem.assumingMemoryBound(to: Float.self)
        let combBase = combRingsMem.assumingMemoryBound(to: Float.self)
        let apBase = apRingsMem.assumingMemoryBound(to: Float.self)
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
                efx_reverb_tank_f32(
                    &tankState,
                    pdBase,
                    Int32(preDelayCap),
                    combBase,
                    Int32(maxCombCap),
                    apBase,
                    Int32(maxAPCap),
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
