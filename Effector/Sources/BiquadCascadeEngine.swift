//
//  BiquadCascadeEngine.swift
//  AUv3.Effector — Multi-Channel Double-Precision Biquad Engine Powered by `MUTE.FSP` + `vDSP_biquadmD`
//

import Accelerate
import FSP
import Foundation
import Synchronization
import simd

// MARK: - Analytic Biquad Cascade Frequency Response (`MUTE.FSP.Model.Biquad`)

public enum BiquadResponse {
    /// Evaluate exact cascade magnitude in dB across `frequenciesHz` using `MUTE.FSP.Model.Biquad` power polynomials.
    public static func magnitudeDB(
        sections: [Model.Biquad],
        frequenciesHz: [Double],
        sampleRate: Double,
        additionalGainDB: Double = 0.0
    ) -> [Double] {
        let fs = max(1_000.0, sampleRate)
        let polyPairs: [(p: SIMD3<Double>, q: SIMD3<Double>)] = sections.map { sec in
            let b = sec.b
            let a = sec.a
            let bt = b.x * b.z
            let at = a.x * a.z
            let p = SIMD3<Double>(
                fma(-2.0, bt, simd_length_squared(b)),
                2.0 * (b.x + b.z) * b.y,
                4.0 * bt
            )
            let q = SIMD3<Double>(
                fma(-2.0, at, simd_length_squared(a)),
                2.0 * (a.x + a.z) * a.y,
                4.0 * at
            )
            return (p, q)
        }

        return frequenciesHz.map { fHz in
            let wNorm = max(0.0, min(0.4995, fHz / fs))
            let x = __cospi(2.0 * wNorm)
            var magSq = 1.0
            for (p, q) in polyPairs {
                let num = max(1.0e-30, fma(x, fma(x, p.z, p.y), p.x))
                let den = max(1.0e-30, fma(x, fma(x, q.z, q.y), q.x))
                magSq *= (num / den)
            }
            return 10.0 * log10(max(1.0e-24, magSq)) + additionalGainDB
        }
    }

    /// Generate `count` logarithmically spaced frequencies across `rangeHz` (default `20 Hz .. 20 kHz`).
    public static func logFrequencies(
        count: Int = 128,
        rangeHz: ClosedRange<Double> = 20.0...20_000.0
    ) -> [Double] {
        let n = max(2, count)
        let lo = max(1.0, rangeHz.lowerBound)
        let hi = max(lo * 1.01, rangeHz.upperBound)
        let ratio = hi / lo
        return (0..<n).map { i in
            let u = Double(i) / Double(n - 1)
            return lo * pow(ratio, u)
        }
    }
}

// MARK: - Lock-Free Real-Time Multi-Channel `vDSP_biquadmD` Engine

/// Real-time safe wrapper around `Accelerate.vDSP_biquadmD` fed by `MUTE.FSP.Model.Biquad` sections.
/// Pre-allocates all `Float64` channel buffers and double-buffered 5-coefficient tables during `prepare`.
public final class MultiChannelBiquadEngine: @unchecked Sendable {
    public private(set) var stages: Int
    public private(set) var maxChannels: Int
    public private(set) var maxFrames: Int
    public private(set) var sampleRate: Double

    private var setup: vDSP_biquadm_SetupD?

    // Double-buffered normalized coefficients: [slot 0 | slot 1], each of length `5 * stages * maxChannels`
    // Layout required by `vDSP_biquadm_CreateSetupD` / `vDSP_biquadm_SetCoefficientsDoubleD`:
    // For each stage s in 0..<stages, for each channel c in 0..<maxChannels: [b0, b1, b2, a1, a2]
    // Wait: Let's verify Apple's exact `vDSP_biquadm` coefficient layout!
    // In Apple's Accelerate documentation & MUTE `Filter+SOS.swift` lines 280-283:
    // `vDSP_biquadm_SetCoefficientsDoubleD(setup, coeffs, startStage, startChannel, numStages, numChannels)`
    // When setting 1 channel at a time (`numChannels = 1`, `numStages = stages`), `coeffs` is simply `5 * stages` contiguous doubles `[b0, b1, b2, a1, a2]`!
    private var coeffSlot0: [Double]
    private var coeffSlot1: [Double]
    private let activeSlotAndGen = Atomic<Int>(0) // low bit = slot (0 or 1), upper bits = generation counter
    private var writerLock = os_unfair_lock_s()
    private var appliedGen: Int = -1
    private let resetRequested = Atomic<Bool>(false)

    // Pre-allocated audio-thread scratch storage (`maxChannels * maxFrames` Float64 + pointer tables)
    private var channelScratch64: [Double]
    private var inPtrs: [UnsafePointer<Double>]
    private var outPtrs: [UnsafeMutablePointer<Double>]

    public init(stages: Int, sampleRate: Double = 48_000.0, maxChannels: Int = 8, maxFrames: Int = 4096) {
        let s = max(1, stages)
        let ch = max(1, maxChannels)
        let fr = max(64, maxFrames)
        self.stages = s
        self.maxChannels = ch
        self.maxFrames = fr
        self.sampleRate = max(8_000.0, sampleRate)

        var unityStage: [Double] = []
        unityStage.reserveCapacity(5 * s)
        for _ in 0..<s {
            unityStage.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
        }
        self.coeffSlot0 = unityStage
        self.coeffSlot1 = unityStage
        self.channelScratch64 = [Double](repeating: 0.0, count: ch * fr)

        var initialTable: [Double] = []
        initialTable.reserveCapacity(5 * s * ch)
        for _ in 0..<(s * ch) {
            initialTable.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
        }
        self.setup = vDSP_biquadm_CreateSetupD(initialTable, vDSP_Length(s), vDSP_Length(ch))

        // Dummy valid pointers overwritten in-place inside `process` without heap allocation
        let base = self.channelScratch64.withUnsafeMutableBufferPointer { $0.baseAddress! }
        self.inPtrs = [UnsafePointer<Double>](repeating: UnsafePointer(base), count: ch)
        self.outPtrs = [UnsafeMutablePointer<Double>](repeating: base, count: ch)
    }

    deinit {
        if let setup {
            vDSP_biquadm_DestroySetupD(setup)
        }
    }

    /// Re-allocate setup off the audio thread if stage count, channel capacity, or max frame size grows.
    public func prepare(stages newStages: Int? = nil, sampleRate newSR: Double, maxChannels newCh: Int, maxFrames newFrames: Int) {
        let s = max(1, newStages ?? stages)
        let ch = max(1, newCh)
        let fr = max(64, newFrames)
        self.sampleRate = max(8_000.0, newSR)

        if s != stages || ch > maxChannels || setup == nil {
            if let old = setup {
                vDSP_biquadm_DestroySetupD(old)
            }
            stages = s
            maxChannels = ch
            var initTable: [Double] = []
            initTable.reserveCapacity(5 * s * ch)
            for _ in 0..<(s * ch) {
                initTable.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
            }
            setup = vDSP_biquadm_CreateSetupD(initTable, vDSP_Length(s), vDSP_Length(ch))

            var unity: [Double] = []
            unity.reserveCapacity(5 * s)
            for _ in 0..<s {
                unity.append(contentsOf: [1.0, 0.0, 0.0, 0.0, 0.0])
            }
            os_unfair_lock_lock(&writerLock)
            coeffSlot0 = unity
            coeffSlot1 = unity
            os_unfair_lock_unlock(&writerLock)
            appliedGen = -1
        }

        if ch * fr > channelScratch64.count {
            maxFrames = fr
            channelScratch64 = [Double](repeating: 0.0, count: ch * fr)
        } else {
            maxFrames = max(maxFrames, fr)
        }

        let base = channelScratch64.withUnsafeMutableBufferPointer { $0.baseAddress! }
        if inPtrs.count != maxChannels {
            inPtrs = [UnsafePointer<Double>](repeating: UnsafePointer(base), count: maxChannels)
            outPtrs = [UnsafeMutablePointer<Double>](repeating: base, count: maxChannels)
        }
    }

    public func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    /// Stage new `MUTE.FSP.Model.Biquad` sections from any UI/control thread without blocking the audio thread.
    public func updateSections(_ sections: [Model.Biquad]) {
        os_unfair_lock_lock(&writerLock)
        let current = activeSlotAndGen.load(ordering: .acquiring)
        let curSlot = current & 1
        let curGen = current >> 1
        let nextSlot = 1 - curSlot

        let writeCount = min(stages, sections.count)
        if nextSlot == 0 {
            for idx in 0..<stages {
                let base = idx * 5
                if idx < writeCount {
                    let norm = sections[idx].normalized
                    coeffSlot0[base + 0] = norm[0]
                    coeffSlot0[base + 1] = norm[1]
                    coeffSlot0[base + 2] = norm[2]
                    coeffSlot0[base + 3] = norm[3]
                    coeffSlot0[base + 4] = norm[4]
                } else {
                    coeffSlot0[base + 0] = 1.0
                    coeffSlot0[base + 1] = 0.0
                    coeffSlot0[base + 2] = 0.0
                    coeffSlot0[base + 3] = 0.0
                    coeffSlot0[base + 4] = 0.0
                }
            }
        } else {
            for idx in 0..<stages {
                let base = idx * 5
                if idx < writeCount {
                    let norm = sections[idx].normalized
                    coeffSlot1[base + 0] = norm[0]
                    coeffSlot1[base + 1] = norm[1]
                    coeffSlot1[base + 2] = norm[2]
                    coeffSlot1[base + 3] = norm[3]
                    coeffSlot1[base + 4] = norm[4]
                } else {
                    coeffSlot1[base + 0] = 1.0
                    coeffSlot1[base + 1] = 0.0
                    coeffSlot1[base + 2] = 0.0
                    coeffSlot1[base + 3] = 0.0
                    coeffSlot1[base + 4] = 0.0
                }
            }
        }

        let nextPacked = ((curGen &+ 1) << 1) | nextSlot
        activeSlotAndGen.store(nextPacked, ordering: .releasing)
        os_unfair_lock_unlock(&writerLock)
    }

    /// Lock-free, zero-allocation in-place multi-channel filtering on `Float32` buffers using `vDSP_biquadmD`.
    public func process(
        channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>,
        frameCount: Int,
        outputGainLinear: Float = 1.0
    ) {
        guard let setup, frameCount > 0, !channels.isEmpty else { return }
        let chCount = min(channels.count, maxChannels)

        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) {
            vDSP_biquadm_ResetStateD(setup)
        }

        let packed = activeSlotAndGen.load(ordering: .acquiring)
        let gen = packed >> 1
        let slot = packed & 1
        if gen != appliedGen {
            appliedGen = gen
            let stageLen = vDSP_Length(stages)
            if slot == 0 {
                coeffSlot0.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for ch in 0..<maxChannels {
                        vDSP_biquadm_SetCoefficientsDoubleD(setup, ptr, 0, vDSP_Length(ch), stageLen, 1)
                    }
                }
            } else {
                coeffSlot1.withUnsafeBufferPointer { buf in
                    guard let ptr = buf.baseAddress else { return }
                    for ch in 0..<maxChannels {
                        vDSP_biquadm_SetCoefficientsDoubleD(setup, ptr, 0, vDSP_Length(ch), stageLen, 1)
                    }
                }
            }
        }

        // Process in chunks of `maxFrames` so even unexpectedly large offline render blocks never allocate
        var processed = 0
        channelScratch64.withUnsafeMutableBufferPointer { scratch in
            guard let scratchBase = scratch.baseAddress else { return }
            while processed < frameCount {
                let chunk = min(maxFrames, frameCount - processed)
                for ch in 0..<chCount {
                    let src32 = channels[ch].advanced(by: processed)
                    let dst64 = scratchBase.advanced(by: ch * maxFrames)
                    vDSP_vspdp(src32, 1, dst64, 1, vDSP_Length(chunk))
                    inPtrs[ch] = UnsafePointer(dst64)
                    outPtrs[ch] = dst64
                }
                // Fill unused channels in `vDSP_biquadmD` setup with safe pointer to channel 0 scratch or set active filters
                for ch in chCount..<maxChannels {
                    let unused = scratchBase.advanced(by: ch * maxFrames)
                    vDSP_vclrD(unused, 1, vDSP_Length(chunk))
                    inPtrs[ch] = UnsafePointer(unused)
                    outPtrs[ch] = unused
                }

                vDSP_biquadmD(setup, &inPtrs, 1, &outPtrs, 1, vDSP_Length(chunk))

                var gain = outputGainLinear
                for ch in 0..<chCount {
                    let src64 = scratchBase.advanced(by: ch * maxFrames)
                    let dst32 = channels[ch].advanced(by: processed)
                    vDSP_vdpsp(src64, 1, dst32, 1, vDSP_Length(chunk))
                    if abs(gain - 1.0) > 1.0e-6 {
                        vDSP_vsmul(dst32, 1, &gain, dst32, 1, vDSP_Length(chunk))
                    }
                }
                processed += chunk
            }
        }
    }
}
