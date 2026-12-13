//
//  BiquadCascadeEngine.swift
//  AUv3.Effector — Multi-Channel Double-Precision Biquad Engine Powered by `MUTE.FSP` + `vDSP_biquadmD`
//

import Accelerate
import FSP
import Foundation
import Synchronization
import simd
import os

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

    private static let renderSlotMask = 1
    private static let pendingFlag = 2
    private let publication = Atomic<Int>(0)
    private let writerLock = OSAllocatedUnfairLock()
    private var coefficients: UnsafeMutableBufferPointer<Double>
    private var started = false
    private let transitionSeconds: Double
    private var nextSetup: vDSP_biquadm_SetupD?
    private var fadeWeights: [Double] = []
    private var fadeRemaining = 0
    private var fadeScratch: UnsafeMutableBufferPointer<Double>?
    private var fadePtrs: [UnsafeMutablePointer<Double>] = []
    private var transitionFrames = 0
    private var currentGain: Float = 1
    private var targetGain: Float = 1
    private var gainRemaining = 0
    private let resetRequested = Atomic<Bool>(false)

    // Pre-allocated audio-thread scratch storage (`maxChannels * maxFrames` Float64 + pointer tables)
    private var channelScratch64: UnsafeMutableBufferPointer<Double>
    private var inPtrs: [UnsafePointer<Double>]
    private var outPtrs: [UnsafeMutablePointer<Double>]

    public init(stages: Int, sampleRate: Double = 48_000.0, maxChannels: Int = 8, maxFrames: Int = 4096, transitionSeconds: Double = 0) {
        let s = max(1, stages)
        let ch = max(1, maxChannels)
        let fr = max(64, maxFrames)
        self.stages = s
        self.maxChannels = ch
        self.maxFrames = fr
        self.sampleRate = max(8_000.0, sampleRate)

        self.transitionSeconds = transitionSeconds.isFinite ? max(0, min(1, transitionSeconds)) : 0
        self.coefficients = .allocate(capacity: 10 * s)
        self.coefficients.initialize(repeating: 0)
        for index in stride(from: 0, to: 10 * s, by: 5) { coefficients[index] = 1 }
        self.channelScratch64 = .allocate(capacity: ch * fr)
        self.inPtrs = []
        self.outPtrs = []
        prepare(sampleRate: sampleRate, maxChannels: ch, maxFrames: fr)
    }

    deinit {
        channelScratch64.deallocate()
        fadeScratch?.deallocate()
        coefficients.deallocate()
        if let nextSetup { vDSP_biquadm_DestroySetupD(nextSetup) }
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

        started = false
        gainRemaining = 0
        transitionFrames = Int((sampleRate * transitionSeconds).rounded())
        fadeRemaining = 0
        fadeWeights = (0..<transitionFrames).map { frame in
            let fraction = Double(frame) / Double(max(1, transitionFrames - 1))
            return fraction * fraction * (3 - 2 * fraction)
        }
        if s != stages || ch != maxChannels || setup == nil {
            if let setup { vDSP_biquadm_DestroySetupD(setup) }
            if stages != s {
                coefficients.deallocate()
                coefficients = .allocate(capacity: 10 * s)
                coefficients.initialize(repeating: 0)
                for index in stride(from: 0, to: 10 * s, by: 5) { coefficients[index] = 1 }
                publication.store(0, ordering: .relaxed)
            }
            stages = s
            maxChannels = ch
            let table = [Double](repeating: 0, count: 5 * s * ch)
            setup = vDSP_biquadm_CreateSetupD(table, vDSP_Length(s), vDSP_Length(ch))
            if let nextSetup { vDSP_biquadm_DestroySetupD(nextSetup) }
            nextSetup = transitionFrames > 0 ? vDSP_biquadm_CreateSetupD(table, vDSP_Length(s), vDSP_Length(ch)) : nil
        }
        maxFrames = fr
        let capacity = maxChannels * maxFrames
        if channelScratch64.count < capacity {
            channelScratch64.deallocate()
            channelScratch64 = .allocate(capacity: capacity)
        }
        let base = channelScratch64.baseAddress!
        outPtrs = (0..<maxChannels).map { base.advanced(by: $0 * maxFrames) }
        inPtrs = outPtrs.map { UnsafePointer($0) }
        if nextSetup != nil {
            if (fadeScratch?.count ?? 0) < capacity {
                fadeScratch?.deallocate()
                fadeScratch = .allocate(capacity: capacity)
            }
            let fadeBase = fadeScratch!.baseAddress!
            fadePtrs = (0..<maxChannels).map { fadeBase.advanced(by: $0 * maxFrames) }
        }
    }

    public func requestReset() {
        resetRequested.store(true, ordering: .releasing)
    }

    /// Stage new `MUTE.FSP.Model.Biquad` sections from any UI/control thread without blocking the audio thread.
    public func updateSections(_ sections: [Model.Biquad]) {
        writerLock.withLock {
            let previous = publication.bitwiseAnd(Self.renderSlotMask, ordering: .acquiringAndReleasing).oldValue
            let renderSlot = previous & Self.renderSlotMask
            let destination = coefficients.baseAddress!.advanced(by: (1 - renderSlot) * stages * 5)
            for stage in 0..<stages {
                let row = destination.advanced(by: 5 * stage)
                if stage < sections.count {
                    let values = sections[stage].normalized
                    for index in 0..<5 { row[index] = values[index] }
                } else {
                    row[0] = 1
                    for index in 1..<5 { row[index] = 0 }
                }
            }
            publication.store(renderSlot | Self.pendingFlag, ordering: .releasing)
        }
    }

    private func consumeSections(_ setup: vDSP_biquadm_SetupD) {
        guard fadeRemaining == 0 else { return }
        let state = publication.load(ordering: .acquiring)
        let current = state & Self.renderSlotMask
        var slot = current
        if state & Self.pendingFlag != 0 {
            let next = 1 - current
            if publication.compareExchange(expected: state, desired: next, ordering: .acquiringAndReleasing).exchanged {
                slot = next
            } else if started {
                return
            }
        } else if started {
            return
        }
        let source = coefficients.baseAddress!.advanced(by: slot * stages * 5)
        let destination: vDSP_biquadm_SetupD
        if started, let nextSetup {
            destination = nextSetup
            vDSP_biquadm_CopyStateD(nextSetup, setup)
            fadeRemaining = transitionFrames
        } else {
            destination = setup
        }
        for channel in 0..<maxChannels {
            vDSP_biquadm_SetCoefficientsDoubleD(destination, source, 0, vDSP_Length(channel), vDSP_Length(stages), 1)
        }
    }

    private func filter(_ active: vDSP_biquadm_SetupD, channels: Int, frames: Int) {
        guard fadeRemaining > 0, let nextSetup else {
            vDSP_biquadmD(active, &inPtrs, 1, &outPtrs, 1, vDSP_Length(frames))
            return
        }
        vDSP_biquadmD(nextSetup, &inPtrs, 1, &fadePtrs, 1, vDSP_Length(frames))
        vDSP_biquadmD(active, &inPtrs, 1, &outPtrs, 1, vDSP_Length(frames))
        let offset = transitionFrames - fadeRemaining
        for channel in 0..<channels {
            let previous = outPtrs[channel]
            let incoming = fadePtrs[channel]
            for frame in 0..<frames {
                previous[frame] += fadeWeights[offset + frame] * (incoming[frame] - previous[frame])
            }
        }
        fadeRemaining -= frames
        if fadeRemaining == 0 {
            self.setup = nextSetup
            self.nextSetup = active
        }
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
            started = false
            fadeRemaining = 0
        }
        consumeSections(setup)
        if !started || transitionFrames == 0 {
            currentGain = outputGainLinear
            targetGain = outputGainLinear
            gainRemaining = 0
        } else if targetGain != outputGainLinear {
            targetGain = outputGainLinear
            gainRemaining = transitionFrames
        }
        started = true

        // Process in chunks of `maxFrames` so even unexpectedly large offline render blocks never allocate
        var processed = 0
        while processed < frameCount {
            var chunk = min(maxFrames, frameCount - processed)
            if gainRemaining > 0 { chunk = min(chunk, gainRemaining) }
            if fadeRemaining > 0 { chunk = min(chunk, fadeRemaining) }
            for ch in 0..<chCount {
                let src32 = channels[ch].advanced(by: processed)
                let dst64 = outPtrs[ch]
                vDSP_vspdp(src32, 1, dst64, 1, vDSP_Length(chunk))
            }
            for ch in chCount..<maxChannels {
                let unused = outPtrs[ch]
                vDSP_vclrD(unused, 1, vDSP_Length(chunk))
            }

            filter(self.setup!, channels: chCount, frames: chunk)

            var slope = gainRemaining > 0 ? (targetGain - currentGain) / Float(gainRemaining) : 0
            for channel in 0..<chCount {
                let source = outPtrs[channel]
                let destination = channels[channel].advanced(by: processed)
                vDSP_vdpsp(source, 1, destination, 1, vDSP_Length(chunk))
                var gain = currentGain
                if gainRemaining > 0 {
                    vDSP_vrampmul(destination, 1, &gain, &slope, destination, 1, vDSP_Length(chunk))
                } else if gain != 1 {
                    vDSP_vsmul(destination, 1, &gain, destination, 1, vDSP_Length(chunk))
                }
            }
            if gainRemaining > 0 {
                gainRemaining -= chunk
                currentGain = gainRemaining == 0 ? targetGain : currentGain + slope * Float(chunk)
            }
            processed += chunk
        }
    }
}
