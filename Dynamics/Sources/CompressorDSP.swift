//
//  CompressorDSP.swift
//  AUv3.Dynamics — Soft-Knee Bus Compressor (`MUTE.FSP` + `MUCE.Auxiliary` + C11 RMS/Ballistics Kernel)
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
public final class Compressor: EffectProcessor, @unchecked Sendable {
    public let effectID = "dynamics.compressor"
    public let effectName = "Studio Compressor"

    public var isBypassed: Bool {
        get {
            access(keyPath: \.isBypassed)
            return rtBypass.read()
        }
        set {
            guard rtBypass.read() != newValue else { return }
            withMutation(keyPath: \.isBypassed) {
                rtBypass.write(newValue)
            }
        }
    }

    public var thresholdDB: Double {
        get { access(keyPath: \.thresholdDB); return rtScalars[0].read() }
        set {
            let v = max(-60.0, min(0.0, newValue))
            guard rtScalars[0].read() != v else { return }
            withMutation(keyPath: \.thresholdDB) { rtScalars[0].write(v); publishFromRTScalars() }
        }
    }

    public var ratio: Double {
        get { access(keyPath: \.ratio); return rtScalars[1].read() }
        set {
            let v = max(1.0, min(20.0, newValue))
            guard rtScalars[1].read() != v else { return }
            withMutation(keyPath: \.ratio) { rtScalars[1].write(v); publishFromRTScalars() }
        }
    }

    public var kneeDB: Double {
        get { access(keyPath: \.kneeDB); return rtScalars[2].read() }
        set {
            let v = max(0.0, min(24.0, newValue))
            guard rtScalars[2].read() != v else { return }
            withMutation(keyPath: \.kneeDB) { rtScalars[2].write(v); publishFromRTScalars() }
        }
    }

    public var attackMs: Double {
        get { access(keyPath: \.attackMs); return rtScalars[3].read() }
        set {
            let v = max(0.2, min(200.0, newValue))
            guard rtScalars[3].read() != v else { return }
            withMutation(keyPath: \.attackMs) { rtScalars[3].write(v); publishFromRTScalars() }
        }
    }

    public var releaseMs: Double {
        get { access(keyPath: \.releaseMs); return rtScalars[4].read() }
        set {
            let v = max(15.0, min(1_500.0, newValue))
            guard rtScalars[4].read() != v else { return }
            withMutation(keyPath: \.releaseMs) { rtScalars[4].write(v); publishFromRTScalars() }
        }
    }

    public var sidechainHPFHz: Double {
        get { access(keyPath: \.sidechainHPFHz); return rtScalars[5].read() }
        set {
            let v = max(20.0, min(600.0, newValue))
            guard rtScalars[5].read() != v else { return }
            withMutation(keyPath: \.sidechainHPFHz) {
                rtScalars[5].write(v)
                publishSidechainAndParamsFromRTScalars()
            }
        }
    }

    public var makeupDB: Double {
        get { access(keyPath: \.makeupDB); return rtScalars[6].read() }
        set {
            let v = max(-12.0, min(24.0, newValue))
            guard rtScalars[6].read() != v else { return }
            withMutation(keyPath: \.makeupDB) { rtScalars[6].write(v); publishFromRTScalars() }
        }
    }

    public var mixPercent: Double {
        get { access(keyPath: \.mixPercent); return rtScalars[7].read() }
        set {
            let v = max(0.0, min(100.0, newValue))
            guard rtScalars[7].read() != v else { return }
            withMutation(keyPath: \.mixPercent) { rtScalars[7].write(v); publishFromRTScalars() }
        }
    }

    /// Sample-rate-invariant RMS power pre-smoothing window (`ms`; `0` = instantaneous sample-squared detector).
    public var rmsWindowMs: Double {
        get { access(keyPath: \.rmsWindowMs); return rtScalars[8].read() }
        set {
            let v = max(0.0, min(50.0, newValue))
            guard rtScalars[8].read() != v else { return }
            withMutation(keyPath: \.rmsWindowMs) { rtScalars[8].write(v); publishFromRTScalars() }
        }
    }

    /// Latest block peak gain reduction in positive dB for UI metering.
    public var currentGainReductionDB: Double {
        Double(grMailbox.read())
    }

    /// Latest block RMS level before the compressor in dBFS (power average across channels), for UI metering.
    public var currentInputLevelDBFS: Double {
        Self.dbfs(inputRMSMailbox.read())
    }

    /// Latest block RMS level after gain reduction, makeup and mix in dBFS (power average across channels).
    public var currentOutputLevelDBFS: Double {
        Self.dbfs(outputRMSMailbox.read())
    }

    private static func dbfs(_ rms: Float) -> Double {
        rms > 1.0e-9 ? 20.0 * log10(Double(rms)) : -.infinity
    }

    @ObservationIgnored private let rtBypass = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let grMailbox = ScalarMailbox<Float>(0.0)
    @ObservationIgnored private let inputRMSMailbox = ScalarMailbox<Float>(0.0)
    @ObservationIgnored private let outputRMSMailbox = ScalarMailbox<Float>(0.0)

    // Lock-free RT parameter slots (`[threshold, ratio, knee, attack, release, scHPF, makeup, mix, rmsWindow]`)
    @ObservationIgnored private let rtScalars: [ScalarMailbox<Double>]
    @ObservationIgnored private let rtParamsDirty = Atomic<Bool>(false)
    @ObservationIgnored private let rtHPFDirty = Atomic<Bool>(false)
    @ObservationIgnored private let rtAutomationDirty = Atomic<Bool>(false)

    @ObservationIgnored private let controlLock = Mutex<Void>(())
    @ObservationIgnored private let paramsMailbox: TripleBufferMailbox<efx_compressor_params_t>
    @ObservationIgnored private var activeParams = efx_compressor_params_t()
    @ObservationIgnored private var compState = efx_compressor_state_t()
    @ObservationIgnored private var started = false

    @ObservationIgnored private var scStatesMem: Autorelease.Memory
    @ObservationIgnored private var scActiveCoeff = identityKernelBiquad()
    @ObservationIgnored private let scCoeffMailbox: TripleBufferMailbox<efx_biquad_coeff_t>

    @ObservationIgnored private var scChannelsMem: Autorelease.Memory
    @ObservationIgnored private var scMutPtrsMem: Autorelease.Memory
    @ObservationIgnored private var scConstPtrsMem: Autorelease.Memory
    @ObservationIgnored private var audioChunkPtrsMem: Autorelease.Memory
    @ObservationIgnored private var scChannelCapacity: Int
    @ObservationIgnored private var scratchCapacity: Int
    @ObservationIgnored private let resetAtomic = Atomic<Bool>(false)
    @ObservationIgnored public private(set) var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 8
    @ObservationIgnored private var maxFrames: Int = 4096

    public init(sampleRate: Double = 48_000.0) {
        let sr = max(8_000.0, sampleRate)
        let initCap = 4_096
        let initCh = 8
        self.sampleRate = sr
        self.scratchCapacity = initCap
        self.scChannelCapacity = initCh

        self.rtScalars = [
            ScalarMailbox(-18.0),
            ScalarMailbox(3.0),
            ScalarMailbox(6.0),
            ScalarMailbox(12.0),
            ScalarMailbox(140.0),
            ScalarMailbox(90.0),
            ScalarMailbox(2.0),
            ScalarMailbox(100.0),
            ScalarMailbox(5.0),
        ]

        let initialParams = Self.makeCParams(
            thresholdDB: -18.0, ratio: 3.0, kneeDB: 6.0,
            attackMs: 12.0, releaseMs: 140.0, scHPFHz: 90.0,
            makeupDB: 2.0, mixPercent: 100.0, rmsWindowMs: 5.0, sampleRate: sr
        )
        self.paramsMailbox = TripleBufferMailbox(repeating: initialParams, count: 1)
        self.activeParams = initialParams

        let initHPF = Self.makeSidechainCoeff(hz: 90.0, sampleRate: sr)
        self.scCoeffMailbox = TripleBufferMailbox(repeating: initHPF, count: 1)
        self.scActiveCoeff = initHPF
        self.scStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: initCh)

        self.scChannelsMem = Autorelease.Memory(repeating: Float(0), count: initCh * initCap)
        self.scMutPtrsMem = Autorelease.Memory(
            byteCount: initCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride
        )
        self.scConstPtrsMem = Autorelease.Memory(
            byteCount: initCh * MemoryLayout<UnsafePointer<Float>>.stride
        )
        self.audioChunkPtrsMem = Autorelease.Memory(
            byteCount: initCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride
        )
        rebuildSidechainPointers(channels: initCh, frames: initCap)
    }

    private func rebuildSidechainPointers(channels: Int, frames: Int) {
        let base = scChannelsMem.assumingMemoryBound(to: Float.self)
        let mutPtrs = scMutPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
        let constPtrs = scConstPtrsMem.assumingMemoryBound(to: UnsafePointer<Float>.self)
        for c in 0..<channels {
            let row = base.advanced(by: c * frames)
            mutPtrs[c] = row
            constPtrs[c] = UnsafePointer(row)
        }
    }

    private static func makeSidechainCoeff(hz: Double, sampleRate: Double) -> efx_biquad_coeff_t {
        let fs = max(8_000.0, sampleRate)
        let clampedHz = max(20.0, min(600.0, hz))
        let sec: Model.Biquad = clampedHz <= 20.5
            ? .identity
            : Model.Biquad.HPF(ω₀: min(0.45, clampedHz / fs), Q: 0.7071067811865475)
        return makeKernelBiquad(sec, canonicalFlat: true)
    }

    @inline(__always)
    private static func makeCParams(
        thresholdDB: Double,
        ratio: Double,
        kneeDB: Double,
        attackMs: Double,
        releaseMs: Double,
        scHPFHz: Double,
        makeupDB: Double,
        mixPercent: Double,
        rmsWindowMs: Double,
        sampleRate: Double
    ) -> efx_compressor_params_t {
        let fs = max(8_000.0, sampleRate)
        let attSamples = max(1.0, max(0.2, min(200.0, attackMs)) * 0.001 * fs)
        let relSamples = max(1.0, max(15.0, min(1_500.0, releaseMs)) * 0.001 * fs)
        let clampedRMS = max(0.0, min(50.0, rmsWindowMs))
        let rmsCoeff: Float = clampedRMS > 0.001
            ? Float(exp(-1.0 / max(1.0, clampedRMS * 0.001 * fs)))
            : 0.0
        return efx_compressor_params_t(
            threshold_db: Float(max(-60.0, min(0.0, thresholdDB))),
            ratio: Float(max(1.0, min(20.0, ratio))),
            knee_db: Float(max(0.0, min(24.0, kneeDB))),
            rms_coeff: rmsCoeff,
            attack_coeff: Float(exp(-1.0 / attSamples)),
            release_coeff: Float(exp(-1.0 / relSamples)),
            makeup_linear: Float(pow(10.0, max(-12.0, min(24.0, makeupDB)) / 20.0)),
            mix: Float(max(0.0, min(100.0, mixPercent)) * 0.01),
            hpf_enabled: scHPFHz > 20.5
        )
    }

    private func publishFromRTScalars() {
        rtParamsDirty.store(false, ordering: .releasing)
        let p = Self.makeCParams(
            thresholdDB: rtScalars[0].read(),
            ratio: rtScalars[1].read(),
            kneeDB: rtScalars[2].read(),
            attackMs: rtScalars[3].read(),
            releaseMs: rtScalars[4].read(),
            scHPFHz: rtScalars[5].read(),
            makeupDB: rtScalars[6].read(),
            mixPercent: rtScalars[7].read(),
            rmsWindowMs: rtScalars[8].read(),
            sampleRate: sampleRate
        )
        controlLock.withLock { _ in
            paramsMailbox.write { $0[0] = p }
        }
    }

    private func publishSidechainAndParamsFromRTScalars() {
        let coeff = Self.makeSidechainCoeff(hz: rtScalars[5].read(), sampleRate: sampleRate)
        rtHPFDirty.store(false, ordering: .releasing)
        controlLock.withLock { _ in
            scCoeffMailbox.write { $0[0] = coeff }
        }
        publishFromRTScalars()
    }

    /// Notify `@Observable` subscribers on control/UI thread if RT parameter automation occurred, without clobbering RT mailboxes.
    package func notifyObserversFromRTIfNeeded() {
        guard rtAutomationDirty.load(ordering: .acquiring),
              rtAutomationDirty.exchange(false, ordering: .acquiringAndReleasing) else { return }
        withMutation(keyPath: \.isBypassed) {}
        withMutation(keyPath: \.thresholdDB) {}
        withMutation(keyPath: \.ratio) {}
        withMutation(keyPath: \.kneeDB) {}
        withMutation(keyPath: \.attackMs) {}
        withMutation(keyPath: \.releaseMs) {}
        withMutation(keyPath: \.sidechainHPFHz) {}
        withMutation(keyPath: \.makeupDB) {}
        withMutation(keyPath: \.mixPercent) {}
    }

    /// Wait-free, zero-allocation, zero-`@Observable` RT parameter write.
    @inline(__always)
    package func applyFastParameterRT(rel: Int, value: Float) -> Bool {
        if rel == 0 {
            let b = value >= 0.5
            if rtBypass.read() != b {
                rtBypass.write(b)
                rtAutomationDirty.store(true, ordering: .releasing)
            }
            return true
        }
        let d = Double(value)
        let slotIdx: Int
        let clamped: Double
        switch rel {
        case 1: slotIdx = 0; clamped = max(-60.0, min(0.0, d))
        case 2: slotIdx = 1; clamped = max(1.0, min(20.0, d))
        case 3: slotIdx = 2; clamped = max(0.0, min(24.0, d))
        case 4: slotIdx = 3; clamped = max(0.2, min(200.0, d))
        case 5: slotIdx = 4; clamped = max(15.0, min(1_500.0, d))
        case 6: slotIdx = 5; clamped = max(20.0, min(600.0, d))
        case 7: slotIdx = 6; clamped = max(-12.0, min(24.0, d))
        case 8: slotIdx = 7; clamped = max(0.0, min(100.0, d))
        default: return false
        }
        if rtScalars[slotIdx].read() != clamped {
            rtScalars[slotIdx].write(clamped)
            if rel == 6 {
                rtHPFDirty.store(true, ordering: .releasing)
            }
            rtParamsDirty.store(true, ordering: .releasing)
            rtAutomationDirty.store(true, ordering: .releasing)
        }
        return true
    }

    /// Wait-free, zero-allocation, zero-`@Observable` RT parameter read.
    @inline(__always)
    package func readFastParameterRT(rel: Int) -> Float? {
        switch rel {
        case 0: return rtBypass.read() ? 1.0 : 0.0
        case 1...8: return Float(rtScalars[rel - 1].read())
        default: return nil
        }
    }

    public func resetDefaults() {
        thresholdDB = -18.0
        ratio = 3.0
        kneeDB = 6.0
        attackMs = 12.0
        releaseMs = 140.0
        makeupDB = 2.0
        sidechainHPFHz = 90.0
        mixPercent = 100.0
        rmsWindowMs = 5.0
    }

    // MARK: - EffectProcessor Conformance

    public var parameterDescriptors: [ParameterDescriptor] {
        [
            ParameterDescriptor(id: "threshold", name: "Threshold", unit: .decibels, range: -60.0...0.0, defaultValue: -18.0),
            ParameterDescriptor(id: "ratio", name: "Ratio", unit: .ratio, range: 1.0...20.0, defaultValue: 3.0, mapping: .logarithmic(1.0...20.0)),
            ParameterDescriptor(id: "knee", name: "Soft Knee", unit: .decibels, range: 0.0...24.0, defaultValue: 6.0),
            ParameterDescriptor(id: "attack", name: "Attack", unit: .milliseconds, range: 0.2...200.0, defaultValue: 12.0, mapping: .logarithmic(0.2...200.0)),
            ParameterDescriptor(id: "release", name: "Release", unit: .milliseconds, range: 15.0...1_500.0, defaultValue: 140.0, mapping: .logarithmic(15.0...1_500.0)),
            ParameterDescriptor(id: "sidechainHPF", name: "SC HPF", unit: .hertz, range: 20.0...600.0, defaultValue: 90.0, mapping: .logarithmic(20.0...600.0)),
            ParameterDescriptor(id: "makeup", name: "Makeup", unit: .decibels, range: -12.0...24.0, defaultValue: 2.0),
            ParameterDescriptor(id: "mix", name: "Mix", unit: .percent, range: 0.0...100.0, defaultValue: 100.0),
        ]
    }

    public func parameterValue(for id: String) -> Double {
        switch id {
        case "threshold":    return rtScalars[0].read()
        case "ratio":        return rtScalars[1].read()
        case "knee":         return rtScalars[2].read()
        case "attack":       return rtScalars[3].read()
        case "release":      return rtScalars[4].read()
        case "sidechainHPF": return rtScalars[5].read()
        case "makeup":       return rtScalars[6].read()
        case "mix":          return rtScalars[7].read()
        default:             return 0.0
        }
    }

    public func setParameterValue(_ value: Double, for id: String) {
        switch id {
        case "threshold":    thresholdDB = max(-60.0, min(0.0, value))
        case "ratio":        ratio = max(1.0, min(20.0, value))
        case "knee":         kneeDB = max(0.0, min(24.0, value))
        case "attack":       attackMs = max(0.2, min(200.0, value))
        case "release":      releaseMs = max(15.0, min(1_500.0, value))
        case "sidechainHPF": sidechainHPFHz = max(20.0, min(600.0, value))
        case "makeup":       makeupDB = max(-12.0, min(24.0, value))
        case "mix":          mixPercent = max(0.0, min(100.0, value))
        default: break
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        self.started = false

        let framesGrew = self.maxFrames > scratchCapacity
        let channelsGrew = self.maxChannels > scChannelCapacity
        if channelsGrew {
            scStatesMem = Autorelease.Memory(repeating: efx_biquad_df1_t(), count: self.maxChannels)
        } else {
            efx_biquad_states_reset(scStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self), Int32(scChannelCapacity))
        }
        if framesGrew || channelsGrew {
            scratchCapacity = max(scratchCapacity, self.maxFrames)
            scChannelCapacity = max(scChannelCapacity, self.maxChannels)
            scChannelsMem = Autorelease.Memory(repeating: Float(0), count: scChannelCapacity * scratchCapacity)
            scMutPtrsMem = Autorelease.Memory(
                byteCount: scChannelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride
            )
            scConstPtrsMem = Autorelease.Memory(
                byteCount: scChannelCapacity * MemoryLayout<UnsafePointer<Float>>.stride
            )
            audioChunkPtrsMem = Autorelease.Memory(
                byteCount: scChannelCapacity * MemoryLayout<UnsafeMutablePointer<Float>>.stride
            )
            rebuildSidechainPointers(channels: scChannelCapacity, frames: scratchCapacity)
        }
        compState = efx_compressor_state_t()
        publishSidechainAndParamsFromRTScalars()
    }

    public func reset() {
        resetAtomic.store(true, ordering: .releasing)
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, let chBase = channels.baseAddress, !channels.isEmpty else { return }
        let chCount = min(channels.count, maxChannels)

        let inRMS = efx_block_rms_f32(chBase, Int32(chCount), Int32(frameCount))
        inputRMSMailbox.write(inRMS)

        guard !rtBypass.read() else {
            outputRMSMailbox.write(inRMS)
            grMailbox.write(0.0)
            return
        }

        let scStates = scStatesMem.assumingMemoryBound(to: efx_biquad_df1_t.self)
        if resetAtomic.exchange(false, ordering: .acquiringAndReleasing) {
            compState = efx_compressor_state_t()
            efx_biquad_states_reset(scStates, Int32(scChannelCapacity))
            started = false
        }

        if !started {
            activeParams = paramsMailbox.acquireLatest().pointer.pointee
            scActiveCoeff = scCoeffMailbox.acquireLatest().pointer.pointee
            started = true
        } else {
            let pAcq = paramsMailbox.acquireLatest()
            if pAcq.updated { activeParams = pAcq.pointer.pointee }
            let scAcq = scCoeffMailbox.acquireLatest()
            if scAcq.updated { scActiveCoeff = scAcq.pointer.pointee }
        }

        if rtParamsDirty.exchange(false, ordering: .acquiringAndReleasing) {
            activeParams = Self.makeCParams(
                thresholdDB: rtScalars[0].read(),
                ratio: rtScalars[1].read(),
                kneeDB: rtScalars[2].read(),
                attackMs: rtScalars[3].read(),
                releaseMs: rtScalars[4].read(),
                scHPFHz: rtScalars[5].read(),
                makeupDB: rtScalars[6].read(),
                mixPercent: rtScalars[7].read(),
                rmsWindowMs: rtScalars[8].read(),
                sampleRate: sampleRate
            )
        }
        if rtHPFDirty.exchange(false, ordering: .acquiringAndReleasing) {
            scActiveCoeff = Self.makeSidechainCoeff(hz: rtScalars[5].read(), sampleRate: sampleRate)
        }

        let scMutPtrs = scMutPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
        let scConstPtrs = scConstPtrsMem.assumingMemoryBound(to: UnsafePointer<Float>.self)

        var maxBlockGR: Float = 0.0
        var offset = 0
        var unityGain: Float = 1.0
        var zeroRamp: Int32 = 0

        while offset < frameCount {
            let chunk = min(scratchCapacity, frameCount - offset)
            for ch in 0..<chCount {
                let src = chBase[ch].advanced(by: offset)
                if activeParams.hpf_enabled {
                    scMutPtrs[ch].update(from: src, count: chunk)
                } else {
                    scConstPtrs[ch] = UnsafePointer(src)
                }
            }

            if activeParams.hpf_enabled {
                withUnsafePointer(to: &scActiveCoeff) { coeffPtr in
                    efx_biquad_cascade_process_f32(
                        scStates,
                        Int32(scChannelCapacity),
                        1,
                        coeffPtr,
                        UnsafePointer(scMutPtrs),
                        Int32(chCount),
                        Int32(chunk),
                        &unityGain,
                        1.0,
                        &zeroRamp
                    )
                }
                for ch in 0..<chCount {
                    scConstPtrs[ch] = UnsafePointer(scMutPtrs[ch])
                }
            }

            let audioPtrs = audioChunkPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
            for ch in 0..<chCount {
                audioPtrs[ch] = chBase[ch].advanced(by: offset)
            }
            withUnsafePointer(to: &activeParams) { pPtr in
                efx_compressor_process_f32(
                    &compState,
                    pPtr,
                    UnsafePointer(audioPtrs),
                    UnsafePointer(scConstPtrs),
                    Int32(chCount),
                    Int32(chunk),
                    &maxBlockGR
                )
            }

            offset += chunk
        }

        grMailbox.write(maxBlockGR)
        let outRMS = efx_block_rms_f32(chBase, Int32(chCount), Int32(frameCount))
        outputRMSMailbox.write(outRMS)
    }
}
