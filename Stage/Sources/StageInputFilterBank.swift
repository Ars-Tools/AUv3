//
//  StageInputFilterBank.swift
//  AUv3.Stage — Active-Channel-Only `Float64` Input Conditioning (`MUTE.FSP` + `MUTE.DSP` + C11 `/ a0`-Last)
//

import Auxiliary
import DSP
import Effector
import EffectorKernels
import FSP
import Synchronization

/// Multi-channel `Float64` input conditioning filter bank (`MUTE.FSP` + C11 Direct-Form I `/ a0`-last)
/// placed ahead of microphone strip Gain, Parametric EQ, and Compressor:
/// - Section 0: 2nd-order Butterworth DC-cut high-pass (configurable `1.5...20.0 Hz`, default `8.0 Hz`, $Q = 1/\sqrt{2}$) across active channels when `dcCutEnabled` is true.
/// - Sections 1–2: 4th-order Linkwitz–Riley subwoofer low-pass (`120 Hz`, two cascaded Butterworth sections, $-6.02\text{ dB}$ @ 120 Hz) unconditionally active on every channel marked in `lfeChannelMask`.
final class StageInputFilterBank: @unchecked Sendable {
    static let dcCutoffHz: Double = 8.0
    static let dcCutoffRangeHz: ClosedRange<Double> = 1.5...20.0
    static let lfeCutoffHz: Double = 120.0
    private static let sectionCount: Int = 3

    private let controlLock = Mutex<Void>(())
    private var capacity: Int
    private var sampleRate: Double
    private var configuredDCCutoffHz: Double
    private var statesMem: Autorelease.Memory
    private let coeffsMailbox: TripleBufferMailbox<efx_biquad_coeff_t> // [0] = dc, [1..2] = lfe LR4
    private var activeCoeffs: (dc: efx_biquad_coeff_t, lfe0: efx_biquad_coeff_t, lfe1: efx_biquad_coeff_t)
    private var started = false

    // Bit 0: dcCutEnabled, Bits 32..63: lfeChannelMask.
    private let desiredPacked = Atomic<UInt64>(0x1)
    private var wasBypassed: Bool = true
    private let resetRequested = Atomic<Bool>(true)
    package private(set) var lastActiveChannelCount: Int = 0

    init(sampleRate: Double, maxChannels: Int, dcCutoffHz: Double = StageInputFilterBank.dcCutoffHz) {
        let chCap = max(1, maxChannels)
        let fs = max(8_000.0, sampleRate)
        let dcHz = Self.clampDCCutoff(dcCutoffHz)
        self.capacity = chCap
        self.sampleRate = fs
        self.configuredDCCutoffHz = dcHz
        self.statesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: chCap * Self.sectionCount)

        let computed = Self.computeCoefficients(sampleRate: fs, dcCutoffHz: dcHz)
        self.activeCoeffs = computed
        self.coeffsMailbox = TripleBufferMailbox([computed.dc, computed.lfe0, computed.lfe1])
    }

    static func clampDCCutoff(_ hz: Double) -> Double {
        let v = hz.isFinite ? hz : dcCutoffHz
        return min(dcCutoffRangeHz.upperBound, max(dcCutoffRangeHz.lowerBound, v))
    }

    private static func computeCoefficients(
        sampleRate: Double,
        dcCutoffHz: Double
    ) -> (dc: efx_biquad_coeff_t, lfe0: efx_biquad_coeff_t, lfe1: efx_biquad_coeff_t) {
        let fs = max(8_000.0, sampleRate)
        let dcSec = Model.Cascade.butterworthHPF(
            ω₀: min(clampDCCutoff(dcCutoffHz), 0.40 * fs) / fs,
            order: 2
        )
        let lfeSec = Model.Cascade.linkwitzRileyLPF(
            ω₀: min(lfeCutoffHz, 0.40 * fs) / fs,
            order: 4
        )
        let dc = dcSec.first.map { makeKernelBiquad($0, canonicalFlat: false) } ?? identityKernelBiquad()
        let lfe0 = lfeSec.count > 0 ? makeKernelBiquad(lfeSec[0], canonicalFlat: false) : identityKernelBiquad()
        let lfe1 = lfeSec.count > 1 ? makeKernelBiquad(lfeSec[1], canonicalFlat: false) : identityKernelBiquad()
        return (dc, lfe0, lfe1)
    }

    /// Reconfigures sample rate and channel capacity while rendering is stopped.
    func prepare(sampleRate: Double, maxChannels: Int) {
        let chCap = max(1, maxChannels)
        let fs = max(8_000.0, sampleRate)
        controlLock.withLock { _ in
            self.sampleRate = fs
            let computed = Self.computeCoefficients(sampleRate: fs, dcCutoffHz: configuredDCCutoffHz)
            coeffsMailbox.write { dst in
                dst[0] = computed.dc
                dst[1] = computed.lfe0
                dst[2] = computed.lfe1
            }
            if chCap > capacity {
                capacity = chCap
                statesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: chCap * Self.sectionCount)
            } else {
                capacity = chCap
                efx_biquad_states_reset(
                    statesMem.assumingMemoryBound(to: efx_biquad_df1_t.self),
                    Int32(capacity * Self.sectionCount)
                )
            }
            started = false
            wasBypassed = true
            resetRequested.store(true, ordering: .releasing)
        }
    }

    /// Updates the DC-cut HPF cutoff frequency (`1.5...20.0 Hz`) off the audio thread and stages new coefficients lock-free.
    func setDCCutoffHz(_ hz: Double) {
        let clamped = Self.clampDCCutoff(hz)
        controlLock.withLock { _ in
            guard configuredDCCutoffHz != clamped else { return }
            configuredDCCutoffHz = clamped
            let computed = Self.computeCoefficients(sampleRate: sampleRate, dcCutoffHz: clamped)
            coeffsMailbox.write { dst in
                dst[0] = computed.dc
                dst[1] = computed.lfe0
                dst[2] = computed.lfe1
            }
        }
    }

    func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    func setDCCutEnabled(_ enabled: Bool) {
        updateBits(clearMask: 0x1, setBits: enabled ? 0x1 : 0)
    }

    func setLFEChannelMask(_ mask: UInt32) {
        updateBits(clearMask: 0xFFFF_FFFF_0000_0000, setBits: UInt64(mask) << 32)
    }

    private func updateBits(clearMask: UInt64, setBits: UInt64) {
        while true {
            let cur = desiredPacked.load(ordering: .acquiring)
            let next = (cur & ~clearMask) | setBits
            if cur == next { return }
            if desiredPacked.compareExchange(expected: cur, desired: next, ordering: .acquiringAndReleasing).exchanged {
                return
            }
        }
    }

    func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        let count = min(channels.count, capacity)
        guard count > 0, frameCount > 0, let chBase = channels.baseAddress else { return }
        lastActiveChannelCount = count

        let packed = desiredPacked.load(ordering: .acquiring)
        let dcOn = (packed & 0x1) != 0
        let lfeMask = UInt32(truncatingIfNeeded: packed >> 32)
        let visibleMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((1 << UInt32(count)) - 1)
        let anyActiveLFE = (lfeMask & visibleMask) != 0

        if !dcOn && !anyActiveLFE {
            wasBypassed = true
            return
        }

        let states = statesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) || wasBypassed {
            efx_biquad_states_reset(states, Int32(capacity * Self.sectionCount))
            wasBypassed = false
        }

        if !started {
            let ptr = coeffsMailbox.acquireLatest().pointer
            activeCoeffs = (ptr[0], ptr[1], ptr[2])
            started = true
        } else {
            let acq = coeffsMailbox.acquireLatest()
            if acq.updated {
                activeCoeffs = (acq.pointer[0], acq.pointer[1], acq.pointer[2])
            }
        }

        var dcC = activeCoeffs.dc
        var lfePair = (activeCoeffs.lfe0, activeCoeffs.lfe1)
        withUnsafePointer(to: &dcC) { dcPtr in
            withUnsafePointer(to: &lfePair) { lfeRaw in
                lfeRaw.withMemoryRebound(to: efx_biquad_coeff_t.self, capacity: 2) { lfePtr in
                    efx_stage_input_filter_process_f32(
                        states,
                        Int32(capacity),
                        dcPtr,
                        lfePtr,
                        dcOn,
                        lfeMask,
                        chBase,
                        Int32(count),
                        Int32(frameCount)
                    )
                }
            }
        }
    }

    /// `MUTE.DSP.PipeStage` adapter for declarative `@PipeBuilder` stage graphs.
    func pipeStage() -> StageInputFilterStage {
        StageInputFilterStage(bank: self)
    }
}

struct StageInputFilterStage: DSP.PipeStage {
    typealias Input = AnyStream<Float32>
    typealias Output = AnyStream<Float32>
    let bank: StageInputFilterBank

    func apply(to input: AnyStream<Float32>) -> AnyStream<Float32> {
        let filterBank = bank
        return AnyStream(DSP.inject(input, makeKernelStage: { _, _, channelCount in
            let safeCh = max(1, channelCount)
            let ptrBytes = alignEffectorWorkspace64(safeCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            return (workspaceByteCount: ptrBytes, process: { ctx, out in
                if ctx.flags.contains(.reset) {
                    filterBank.requestReset()
                }
                if ctx.flags.contains(.bypassed) { return }
                let frames = min(ctx.frameCount, out.frameCount)
                let chCount = min(safeCh, out.channelCount)
                guard frames > 0, chCount > 0, let ws = ctx.workspace else { return }
                let ptrs = ws.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
                for ch in 0..<chCount {
                    ptrs[ch] = out.channelPointer(ch)
                }
                filterBank.process(channels: UnsafeBufferPointer(start: ptrs, count: chCount), frameCount: frames)
            })
        }))
    }
}
