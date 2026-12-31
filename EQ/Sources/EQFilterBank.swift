//
//  EQFilterBank.swift
//  AUv3.EQ — Active-Channel-Only C11 `Float64` Biquad Cascade (`MUCE.Auxiliary.TripleBufferMailbox`, `/ a0` Last)
//

import Auxiliary
import Effector
import EffectorKernels
import FSP
import Synchronization

/// Lock-free multi-channel `Float64` Direct-Form I EQ cascade.
/// - Processes strictly `0..<activeChannels` (zero wasted CPU on unused channels).
/// - Stores one `efx_biquad_coeff_t` per stage (`48 B × stages`, zero 128-frame broadcast).
/// - Divides by `a0` strictly last in C11 (`y0 = (...) / a0`).
final class EQFilterBank: @unchecked Sendable {
    private let stages: Int
    private let capacity: Int
    private let sampleRate: Double
    private let trimFrames: Int32

    private let controlLock = Mutex<Void>(())
    private let mailbox: TripleBufferMailbox<efx_biquad_coeff_t>
    private let statesMem: Autorelease.Memory
    private let activeCoeffsMem: Autorelease.Memory
    private let resetRequested = Atomic<Bool>(false)

    private var trim: Float = 1.0
    private var target: Float = 1.0
    private var remaining: Int32 = 0
    private var started = false
    package private(set) var lastActiveChannelCount: Int = 0

    init(stages: Int, sampleRate: Double, maxChannels: Int = 8, maxFrames: Int = 128) {
        let s = max(1, stages)
        let ch = max(1, maxChannels)
        let sr = max(8_000.0, sampleRate)
        self.stages = s
        self.capacity = ch
        self.sampleRate = sr
        self.trimFrames = Int32(max(1, Int((sr * 0.005).rounded())))

        let idCoeff = identityKernelBiquad()
        self.mailbox = TripleBufferMailbox(repeating: idCoeff, count: s)
        self.statesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: ch * s)
        self.activeCoeffsMem = Autorelease.Memory(repeating: idCoeff, count: s)
        let _ = maxFrames
    }

    func updateSections(_ sections: [Model.Biquad]) {
        controlLock.withLock { _ in
            let sCount = stages
            mailbox.write { dst in
                for st in 0..<sCount {
                    dst[st] = st < sections.count ? makeKernelBiquad(sections[st], canonicalFlat: true) : identityKernelBiquad()
                }
            }
        }
    }

    /// Render-thread-only direct coefficient update (used by lock-free `applyAUParameterFast`).
    @inline(__always)
    func setActiveSectionRT(at stage: Int, _ section: Model.Biquad) {
        guard stage >= 0 && stage < stages else { return }
        let activeCoeffs = activeCoeffsMem.assumingMemoryBound(to: efx_biquad_coeff_t.self)
        activeCoeffs[stage] = makeKernelBiquad(section, canonicalFlat: true)
    }

    /// Ensure RT `activeCoeffsMem` has consumed any pending UI `TripleBufferMailbox` snapshot before applying RT overrides.
    @inline(__always)
    func syncMailboxToActiveRT() {
        let activeCoeffs = activeCoeffsMem.assumingMemoryBound(to: efx_biquad_coeff_t.self)
        if !started {
            let ptr = mailbox.acquireLatest().pointer
            activeCoeffs.update(from: ptr, count: stages)
        } else {
            let acq = mailbox.acquireLatest()
            if acq.updated {
                activeCoeffs.update(from: acq.pointer, count: stages)
            }
        }
    }

    func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int, outputGainLinear: Float) {
        let count = min(channels.count, capacity)
        guard count > 0, frameCount > 0, let chBase = channels.baseAddress else { return }
        lastActiveChannelCount = count

        let states = statesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        let activeCoeffs = activeCoeffsMem.assumingMemoryBound(to: efx_biquad_coeff_t.self)

        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) {
            efx_biquad_states_reset(states, Int32(capacity * stages))
            started = false
        }

        syncMailboxToActiveRT()

        if !started {
            trim = outputGainLinear
            target = outputGainLinear
            remaining = 0
            started = true
        } else if outputGainLinear != target {
            target = outputGainLinear
            remaining = trimFrames
        }

        efx_biquad_cascade_process_f32(
            states,
            Int32(capacity),
            Int32(stages),
            UnsafePointer(activeCoeffs),
            chBase,
            Int32(count),
            Int32(frameCount),
            &trim,
            target,
            &remaining
        )
    }
}
