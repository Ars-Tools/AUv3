import Accelerate
import FSP
import Synchronization

/// Multi-channel `Float64` input conditioning filter bank (`MUTE.FSP` + `vDSP_biquadmD`)
/// placed ahead of microphone strip Gain, Parametric EQ, and Compressor:
/// - Section 0: 2nd-order Butterworth DC-cut high-pass (`8 Hz`) across active channels when `dcCutEnabled` is true.
/// - Sections 1–2: 4th-order Linkwitz–Riley subwoofer safety low-pass (`120 Hz`) on channels marked in `lfeChannelMask` when `lfeSafetyLPFEnabled` is true.
final class StageInputFilterBank: @unchecked Sendable {
    static let dcCutoffHz: Double = 8.0
    static let lfeCutoffHz: Double = 120.0
    private static let sectionCount: Int = 3
    private static let chunkFrames: Int = 256

    private var capacity: Int
    private var sampleRate: Double
    private var setup: vDSP_biquadm_SetupD
    private var scratch: UnsafeMutablePointer<Double>
    private var inPtrs: UnsafeMutablePointer<UnsafePointer<Double>>
    private var outPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Double>>
    private let dcCoeffs: UnsafeMutablePointer<Double>
    private let lfeCoeffs: UnsafeMutablePointer<Double>
    private let identityCoeffs: UnsafeMutablePointer<Double>

    // Bit 0: dcCutEnabled, Bit 1: lfeSafetyLPFEnabled, Bits 32..63: lfeChannelMask.
    private let desiredPacked = Atomic<UInt64>(0x3)
    private var appliedPacked: UInt64 = .max
    private var wasBypassed: Bool = true
    private let resetRequested = Atomic<Bool>(true)

    init(sampleRate: Double, maxChannels: Int) {
        let chCap = max(1, maxChannels)
        let fs = max(8_000.0, sampleRate)
        self.capacity = chCap
        self.sampleRate = fs

        dcCoeffs = .allocate(capacity: 5)
        dcCoeffs.initialize(repeating: 0, count: 5)
        lfeCoeffs = .allocate(capacity: 10)
        lfeCoeffs.initialize(repeating: 0, count: 10)
        identityCoeffs = .allocate(capacity: 10)
        for s in 0..<2 {
            identityCoeffs[s * 5 + 0] = 1.0
            identityCoeffs[s * 5 + 1] = 0.0
            identityCoeffs[s * 5 + 2] = 0.0
            identityCoeffs[s * 5 + 3] = 0.0
            identityCoeffs[s * 5 + 4] = 0.0
        }

        scratch = .allocate(capacity: chCap * Self.chunkFrames)
        scratch.initialize(repeating: 0, count: chCap * Self.chunkFrames)
        inPtrs = .allocate(capacity: chCap)
        outPtrs = .allocate(capacity: chCap)
        for ch in 0..<chCap {
            let row = scratch.advanced(by: ch * Self.chunkFrames)
            inPtrs.advanced(by: ch).initialize(to: UnsafePointer(row))
            outPtrs.advanced(by: ch).initialize(to: row)
        }

        let initIdentity = [Double](repeating: 0, count: 5 * Self.sectionCount * chCap).enumerated().map { idx, _ in
            idx % 5 == 0 ? 1.0 : 0.0
        }
        setup = vDSP_biquadm_CreateSetupD(
            initIdentity,
            vDSP_Length(Self.sectionCount),
            vDSP_Length(chCap)
        )!

        Self.computeCoefficients(sampleRate: fs, dcOut: dcCoeffs, lfeOut: lfeCoeffs)
    }

    deinit {
        vDSP_biquadm_DestroySetupD(setup)
        outPtrs.deinitialize(count: capacity)
        outPtrs.deallocate()
        inPtrs.deinitialize(count: capacity)
        inPtrs.deallocate()
        scratch.deallocate()
        identityCoeffs.deallocate()
        lfeCoeffs.deallocate()
        dcCoeffs.deallocate()
    }

    private static func computeCoefficients(
        sampleRate: Double,
        dcOut: UnsafeMutablePointer<Double>,
        lfeOut: UnsafeMutablePointer<Double>
    ) {
        let fs = max(8_000.0, sampleRate)
        let dcNorm = Model.Cascade.butterworthHPF(
            ω₀: min(dcCutoffHz, 0.40 * fs) / fs,
            order: 2
        ).normalized
        let lfeNorm = Model.Cascade.linkwitzRileyLPF(
            ω₀: min(lfeCutoffHz, 0.40 * fs) / fs,
            order: 4
        ).normalized
        for i in 0..<5 { dcOut[i] = dcNorm[i] }
        for i in 0..<10 { lfeOut[i] = lfeNorm[i] }
    }

    /// Reconfigures sample rate and channel capacity while rendering is stopped.
    func prepare(sampleRate: Double, maxChannels: Int) {
        let chCap = max(1, maxChannels)
        let fs = max(8_000.0, sampleRate)
        Self.computeCoefficients(sampleRate: fs, dcOut: dcCoeffs, lfeOut: lfeCoeffs)
        self.sampleRate = fs

        if chCap != capacity {
            vDSP_biquadm_DestroySetupD(setup)
            outPtrs.deinitialize(count: capacity)
            outPtrs.deallocate()
            inPtrs.deinitialize(count: capacity)
            inPtrs.deallocate()
            scratch.deallocate()

            capacity = chCap
            scratch = .allocate(capacity: chCap * Self.chunkFrames)
            scratch.initialize(repeating: 0, count: chCap * Self.chunkFrames)
            inPtrs = .allocate(capacity: chCap)
            outPtrs = .allocate(capacity: chCap)
            for ch in 0..<chCap {
                let row = scratch.advanced(by: ch * Self.chunkFrames)
                inPtrs.advanced(by: ch).initialize(to: UnsafePointer(row))
                outPtrs.advanced(by: ch).initialize(to: row)
            }

            let initIdentity = [Double](repeating: 0, count: 5 * Self.sectionCount * chCap).enumerated().map { idx, _ in
                idx % 5 == 0 ? 1.0 : 0.0
            }
            setup = vDSP_biquadm_CreateSetupD(
                initIdentity,
                vDSP_Length(Self.sectionCount),
                vDSP_Length(chCap)
            )!
        }

        appliedPacked = .max
        wasBypassed = true
        resetRequested.store(true, ordering: .releasing)
    }

    func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    func setDCCutEnabled(_ enabled: Bool) {
        updateBits(clearMask: 0x1, setBits: enabled ? 0x1 : 0)
    }

    func setLFESafetyLPFEnabled(_ enabled: Bool) {
        updateBits(clearMask: 0x2, setBits: enabled ? 0x2 : 0)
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

    private func syncSetupCoefficients(for packed: UInt64) {
        let dcOn = (packed & 0x1) != 0
        let lfeOn = (packed & 0x2) != 0
        let lfeMask = UInt32(truncatingIfNeeded: packed >> 32)
        let sec0 = dcOn ? UnsafePointer(dcCoeffs) : UnsafePointer(identityCoeffs)
        for ch in 0..<capacity {
            vDSP_biquadm_SetCoefficientsDoubleD(
                setup,
                sec0,
                0,
                vDSP_Length(ch),
                1,
                1
            )
            let isChLFE = lfeOn && (ch < 32) && ((lfeMask & (1 << UInt32(ch))) != 0)
            let sec12 = isChLFE ? UnsafePointer(lfeCoeffs) : UnsafePointer(identityCoeffs)
            vDSP_biquadm_SetCoefficientsDoubleD(
                setup,
                sec12,
                1,
                vDSP_Length(ch),
                2,
                1
            )
        }
        appliedPacked = packed
    }

    func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        let count = min(channels.count, capacity)
        guard count > 0, frameCount > 0 else { return }

        let packed = desiredPacked.load(ordering: .acquiring)
        let dcOn = (packed & 0x1) != 0
        let lfeOn = (packed & 0x2) != 0
        let lfeMask = UInt32(truncatingIfNeeded: packed >> 32)
        let visibleMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((1 << UInt32(count)) - 1)
        let anyActiveLFE = lfeOn && ((lfeMask & visibleMask) != 0)

        if !dcOn && !anyActiveLFE {
            wasBypassed = true
            return
        }

        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) || wasBypassed {
            vDSP_biquadm_ResetStateD(setup)
            wasBypassed = false
        }
        if packed != appliedPacked {
            syncSetupCoefficients(for: packed)
        }

        var offset = 0
        while offset < frameCount {
            let n = min(Self.chunkFrames, frameCount - offset)
            let len = vDSP_Length(n)
            for ch in 0..<count {
                vDSP_vspdp(
                    channels[ch].advanced(by: offset), 1,
                    scratch.advanced(by: ch * Self.chunkFrames), 1,
                    len
                )
            }
            for ch in count..<capacity {
                vDSP_vclrD(scratch.advanced(by: ch * Self.chunkFrames), 1, len)
            }

            vDSP_biquadmD(
                setup,
                inPtrs, 1,
                outPtrs, 1,
                len
            )

            for ch in 0..<count {
                let chActive = dcOn || (lfeOn && ch < 32 && ((lfeMask & (1 << UInt32(ch))) != 0))
                if chActive {
                    vDSP_vdpsp(
                        scratch.advanced(by: ch * Self.chunkFrames), 1,
                        channels[ch].advanced(by: offset), 1,
                        len
                    )
                }
            }
            offset += n
        }
    }
}
