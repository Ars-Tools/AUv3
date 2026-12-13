import Accelerate
import FSP
import KSP
import Synchronization
import os

/// One KSP cascade per channel, sharing [stage][coefficient][frame] rows.
/// Only the render thread owns bank state, scratch space and trim. Writers serialize
/// changes to the inactive slot. Construct during preparation, with rendering stopped.
final class EQFilterBank: @unchecked Sendable {
    private let bank: UnsafeMutablePointer<biquad_filterbank_t>
    private let stages: Int
    private let capacity: Int
    private let frames: Int
    private let samples: UnsafeMutablePointer<Double>
    private let coefficients: UnsafeMutablePointer<Double>

    // Bit 0 owns the current render slot. Bit 1 publishes the opposite slot.
    private static let slotMask = 1
    private static let pending = 2
    private let publication = Atomic<Int>(0)
    private let writers = OSAllocatedUnfairLock()
    private let resetRequested = Atomic<Bool>(false)

    // Only the existing output trim is ramped. Band changes have no internal ramp.
    private let trimFrames: Int
    private var trim: Float = 1
    private var target: Float = 1
    private var remaining = 0
    private var started = false

    init(stages: Int, sampleRate: Double, maxChannels: Int = 8, maxFrames: Int = 128) {
        self.stages = max(1, stages)
        capacity = max(1, maxChannels)
        // KSP reads six Double rows per stage. Bound their footprint for large offline renders.
        frames = max(1, min(128, maxFrames))
        bank = biquad_filter_create(self.stages, capacity)
        samples = .allocate(capacity: capacity * frames)
        coefficients = .allocate(capacity: 2 * self.stages * 6 * frames)
        coefficients.initialize(repeating: 0, count: 2 * self.stages * 6 * frames)
        trimFrames = max(1, Int((sampleRate * 0.005).rounded()))
        write([], slot: 0)
    }

    deinit {
        biquad_filter_destroy(bank)
        samples.deallocate()
        coefficients.deallocate()
    }

    private func write(_ sections: [Model.Biquad], slot: Int) {
        for stage in 0..<stages {
            let rows = coefficients + (slot * stages + stage) * 6 * frames
            var b = SIMD3<Double>(1, 0, 0)
            var a = b
            if stage < sections.count {
                let section = sections[stage]
                // A flat section must pass through even if the previous filter has a tail.
                if section.b != section.a {
                    b = section.b
                    a = section.a
                }
            }
            for i in 0..<3 {
                (rows + i * frames).update(repeating: b[i], count: frames)
                (rows + (i + 3) * frames).update(repeating: a[i], count: frames)
            }
        }
    }

    func updateSections(_ sections: [Model.Biquad]) {
        writers.withLock {
            // Withdraw any unconsumed snapshot before reusing its storage.
            let old = publication.bitwiseAnd(Self.slotMask, ordering: .acquiringAndReleasing).oldValue
            let current = old & Self.slotMask
            write(sections, slot: 1 - current)
            publication.store(current | Self.pending, ordering: .releasing)
        }
    }

    private func renderRows() -> UnsafePointer<Double> {
        let state = publication.load(ordering: .acquiring)
        var slot = state & Self.slotMask
        if state & Self.pending != 0,
           publication.compareExchange(expected: state, desired: 1 - slot, ordering: .acquiringAndReleasing).exchanged {
            slot = 1 - slot
        }
        return UnsafePointer(coefficients + slot * stages * 6 * frames)
    }

    func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int, outputGainLinear: Float) {
        let count = min(channels.count, capacity)
        guard count > 0, frameCount > 0 else { return }
        if resetRequested.exchange(false, ordering: .acquiringAndReleasing) {
            biquad_filter_reset(bank)
            started = false
        }
        if !started {
            trim = outputGainLinear
            target = trim
            remaining = 0
            started = true
        } else if outputGainLinear != target {
            target = outputGainLinear
            remaining = trimFrames
        }

        let rows = renderRows()
        let stride = 6 * frames
        var offset = 0
        while offset < frameCount {
            var n = min(frames, frameCount - offset)
            if remaining > 0 { n = min(n, remaining) }
            let length = vDSP_Length(n)
            for ch in 0..<count {
                vDSP_vspdp(channels[ch] + offset, 1, samples + ch * frames, 1, length)
            }
            for ch in count..<capacity {
                vDSP_vclrD(samples + ch * frames, 1, length)
            }
            biquad_filter_active(bank, rows, stride, rows + frames, stride, rows + 2 * frames, stride,
                                 rows + 3 * frames, stride, rows + 4 * frames, stride, rows + 5 * frames, stride,
                                 samples, frames, samples, frames, n)

            var slope = remaining > 0 ? (target - trim) / Float(remaining) : 0
            for ch in 0..<count {
                let out = channels[ch] + offset
                vDSP_vdpsp(samples + ch * frames, 1, out, 1, length)
                var gain = trim
                if remaining > 0 {
                    vDSP_vrampmul(out, 1, &gain, &slope, out, 1, length)
                } else if gain != 1 {
                    vDSP_vsmul(out, 1, &gain, out, 1, length)
                }
            }
            if remaining > 0 {
                remaining -= n
                trim = remaining == 0 ? target : trim + slope * Float(n)
            }
            offset += n
        }
    }
}
