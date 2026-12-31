//
//  BiquadCascadeEngine.swift
//  AUv3.Effector — Multi-Channel `Float64` Biquad Engine (`MUTE.FSP` + `MUCE.Auxiliary` + C11 `/ a0`-Last)
//

import Auxiliary
internal import EffectorKernels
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

// MARK: - Lock-Free Real-Time Multi-Channel `Float64` Biquad Cascade Engine

/// Real-time safe C11 Direct-Form I `Float64` biquad engine fed by `MUTE.FSP.Model.Biquad` sections
/// via `MUCE.Auxiliary.TripleBufferMailbox` (zero `1.0 / a0` pre-division; processes strictly `0..<activeChannels`).
public final class MultiChannelBiquadEngine: @unchecked Sendable {
    public private(set) var stages: Int
    public private(set) var maxChannels: Int
    public private(set) var maxFrames: Int
    public private(set) var sampleRate: Double
    package private(set) var lastActiveChannelCount: Int = 0

    private let controlLock = Mutex<Void>(())
    private var mailbox: TripleBufferMailbox<efx_biquad_coeff_t>
    private var activeStatesMem: Autorelease.Memory
    private var nextStatesMem: Autorelease.Memory
    private var activeCoeffsMem: Autorelease.Memory
    private var nextCoeffsMem: Autorelease.Memory

    private let transitionSeconds: Double
    private var transitionFrames: Int32 = 0
    private var fadeRemaining: Int32 = 0
    private var currentGain: Float = 1.0
    private var targetGain: Float = 1.0
    private var gainRemaining: Int32 = 0
    private var started = false
    private let resetRequested = Atomic<Bool>(false)

    public init(
        stages: Int,
        sampleRate: Double = 48_000.0,
        maxChannels: Int = 8,
        maxFrames: Int = 4096,
        transitionSeconds: Double = 0
    ) {
        let s = max(1, stages)
        let ch = max(1, maxChannels)
        let fr = max(64, maxFrames)
        let sr = max(8_000.0, sampleRate)
        let tSec = transitionSeconds.isFinite ? max(0.0, min(1.0, transitionSeconds)) : 0.0

        self.stages = s
        self.maxChannels = ch
        self.maxFrames = fr
        self.sampleRate = sr
        self.transitionSeconds = tSec
        self.transitionFrames = Int32((sr * tSec).rounded())

        let idCoeff = identityKernelBiquad()
        self.mailbox = TripleBufferMailbox(repeating: idCoeff, count: s)
        self.activeStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * s)
        self.nextStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * s)
        self.activeCoeffsMem = Autorelease.Memory(repeating: idCoeff, count: s)
        self.nextCoeffsMem = Autorelease.Memory(repeating: idCoeff, count: s)
    }

    /// Re-allocate state storage off the audio thread if stage count or channel capacity grows.
    public func prepare(stages newStages: Int? = nil, sampleRate newSR: Double, maxChannels newCh: Int, maxFrames newFrames: Int) {
        let s = max(1, newStages ?? stages)
        let ch = max(1, newCh)
        let fr = max(64, newFrames)
        let sr = max(8_000.0, newSR)

        controlLock.withLock { _ in
            self.sampleRate = sr
            self.maxFrames = fr
            self.transitionFrames = Int32((sr * transitionSeconds).rounded())
            self.started = false
            self.fadeRemaining = 0
            self.gainRemaining = 0

            let idCoeff = identityKernelBiquad()
            if s != stages {
                self.mailbox = TripleBufferMailbox(repeating: idCoeff, count: s)
                self.activeCoeffsMem = Autorelease.Memory(repeating: idCoeff, count: s)
                self.nextCoeffsMem = Autorelease.Memory(repeating: idCoeff, count: s)
            }
            if s != stages || ch > maxChannels {
                self.activeStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * s)
                self.nextStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * s)
            } else {
                efx_biquad_states_reset(activeStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self), Int32(maxChannels * stages))
                efx_biquad_states_reset(nextStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self), Int32(maxChannels * stages))
            }
            self.stages = s
            self.maxChannels = ch
        }
    }

    public func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    /// Stage new `MUTE.FSP.Model.Biquad` sections from any UI/control thread without blocking the audio thread.
    public func updateSections(_ sections: [Model.Biquad]) {
        controlLock.withLock { _ in
            let sCount = stages
            mailbox.write { dst in
                for st in 0..<sCount {
                    dst[st] = st < sections.count ? makeKernelBiquad(sections[st]) : identityKernelBiquad()
                }
            }
        }
    }

    /// Lock-free, zero-allocation in-place multi-channel filtering on `Float32` buffers (`0..<activeChannels` only).
    public func process(
        channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>,
        frameCount: Int,
        outputGainLinear: Float = 1.0
    ) {
        guard frameCount > 0, let chBase = channels.baseAddress, !channels.isEmpty else { return }
        let chCount = min(channels.count, maxChannels)
        lastActiveChannelCount = chCount

        let activeStates = activeStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        let nextStates = nextStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        let activeCoeffs = activeCoeffsMem.assumingMemoryBound(to: efx_biquad_coeff_t.self)
        let nextCoeffs = nextCoeffsMem.assumingMemoryBound(to: efx_biquad_coeff_t.self)

        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) {
            efx_biquad_states_reset(activeStates, Int32(maxChannels * stages))
            efx_biquad_states_reset(nextStates, Int32(maxChannels * stages))
            started = false
            fadeRemaining = 0
        }

        if !started {
            let latest = mailbox.acquireLatest().pointer
            activeCoeffs.update(from: latest, count: stages)
            currentGain = outputGainLinear
            targetGain = outputGainLinear
            gainRemaining = 0
            started = true
        } else {
            if fadeRemaining == 0 {
                let acq = mailbox.acquireLatest()
                if acq.updated {
                    if transitionFrames > 0 {
                        nextCoeffs.update(from: acq.pointer, count: stages)
                        nextStates.update(from: activeStates, count: chCount * stages)
                        fadeRemaining = transitionFrames
                    } else {
                        activeCoeffs.update(from: acq.pointer, count: stages)
                    }
                }
            }
            if targetGain != outputGainLinear {
                targetGain = outputGainLinear
                if transitionFrames > 0 {
                    gainRemaining = transitionFrames
                } else {
                    currentGain = outputGainLinear
                    gainRemaining = 0
                }
            }
        }

        if fadeRemaining > 0 {
            efx_biquad_crossfade_process_f32(
                activeStates,
                nextStates,
                Int32(maxChannels),
                Int32(stages),
                UnsafePointer(activeCoeffs),
                UnsafePointer(nextCoeffs),
                chBase,
                Int32(chCount),
                Int32(frameCount),
                transitionFrames,
                &fadeRemaining,
                &currentGain,
                targetGain,
                &gainRemaining
            )
            if fadeRemaining == 0 {
                activeCoeffs.update(from: nextCoeffs, count: stages)
            }
        } else {
            efx_biquad_cascade_process_f32(
                activeStates,
                Int32(maxChannels),
                Int32(stages),
                UnsafePointer(activeCoeffs),
                chBase,
                Int32(chCount),
                Int32(frameCount),
                &currentGain,
                targetGain,
                &gainRemaining
            )
        }
    }
}
