//
//  MicrophoneRack.swift
//  AUv3.Stage — Multi-Channel Microphone Rack (`MUTE.DSP` `@PipeBuilder` Kernels + Lock-Free RT AUParameters)
//

import AudioToolbox
import Auxiliary
import DSP
import Dynamics
import EQ
import Effector
import EffectorKernels
import Foundation
import Observation
import PSP
import Synchronization
import Visualizers

/// Serializable snapshot of a single effector's bypass flag and parameter values
public struct SingleEffectState: Codable, Equatable, Sendable {
    public var effectID: String
    public var isBypassed: Bool
    public var parameters: [String: Double]

    public init(effectID: String, isBypassed: Bool, parameters: [String: Double]) {
        self.effectID = effectID
        self.isBypassed = isBypassed
        self.parameters = parameters
    }
}

/// Complete serializable state of the microphone processing
public struct MicrophoneState: Codable, Equatable, Sendable {
    /// Record key passed to `MicrophoneChannelView`'s `recordEdit` callback when editing the linked main-mics bus.
    public static let linkedRecordKey: Int = -1

    public var masterBypassed: Bool
    public var modules: [SingleEffectState]
    public var independent: [[SingleEffectState]]?
    public var gainsDB: [Double]?
    public var dcCutEnabled: Bool?
    /// Explicit DC-cut high-pass cutoff [Hz] (`nil` defaults to `MicrophoneRack.defaultDCCutCutoffHz` = `8.0 Hz`).
    public var dcCutCutoffHz: Double?
    /// Explicit per-channel pickup modes (`nil` when no explicit override was set, allowing host layout fallback).
    public var pickups: [MicrophonePickup]?
    /// Explicit per-channel LFE bitmask override (`nil` when no explicit override was set, allowing host layout fallback).
    public var lfeChannelMask: UInt32?
    public var isLinked: Bool?
    public var lfeStrips: [Int: [SingleEffectState]]?
    public var lfeGainsDB: [Int: Double]?

    public init(
        masterBypassed: Bool = false,
        modules: [SingleEffectState] = [],
        independent: [[SingleEffectState]]? = nil,
        gainsDB: [Double]? = nil,
        dcCutEnabled: Bool? = nil,
        dcCutCutoffHz: Double? = nil,
        pickups: [MicrophonePickup]? = nil,
        lfeChannelMask: UInt32? = nil,
        isLinked: Bool? = nil,
        lfeStrips: [Int: [SingleEffectState]]? = nil,
        lfeGainsDB: [Int: Double]? = nil
    ) {
        self.masterBypassed = masterBypassed
        self.modules = modules
        self.independent = independent
        self.gainsDB = gainsDB
        self.dcCutEnabled = dcCutEnabled
        self.dcCutCutoffHz = dcCutCutoffHz
        self.pickups = pickups
        self.lfeChannelMask = lfeChannelMask
        self.isLinked = isLinked
        self.lfeStrips = lfeStrips
        self.lfeGainsDB = lfeGainsDB
    }

    /// Replaces the serialized module states for `key` (`-1` / `Self.linkedRecordKey` for linked main mics,
    /// or `0..<cap` for an unlinked or isolated channel such as `.lowFrequency`).
    public mutating func replacingStripState(_ previous: [SingleEffectState], forRecordKey key: Int) {
        if key < 0 {
            modules = previous
            return
        }
        let resolvedLinked = isLinked ?? (independent == nil)
        let chIsIsolated = (lfeStrips?[key] != nil)
            || (pickups?.indices.contains(key) == true && !pickups![key].participatesInLinkedProcessing)
            || (key < 32 && (((lfeChannelMask ?? 0) & (1 << UInt32(key))) != 0))

        if chIsIsolated || resolvedLinked {
            if key == 0 && !chIsIsolated {
                modules = previous
            } else {
                var dict = lfeStrips ?? [:]
                dict[key] = previous
                lfeStrips = dict
            }
            if key >= 1, var ind = independent, ind.indices.contains(key - 1) {
                ind[key - 1] = previous
                independent = ind
            }
        } else {
            if key == 0 {
                modules = previous
            } else if var ind = independent, ind.indices.contains(key - 1) {
                ind[key - 1] = previous
                independent = ind
            }
        }
    }
}

/// C-callable stereo bridge. Keep the rack alive for the entire render lifetime.
public let microphoneStereoCallback: @convention(c) (
    UnsafeMutableRawPointer,
    UnsafeMutablePointer<Float>,
    UnsafeMutablePointer<Float>,
    Int32
) -> Void = { rawCtx, leftPtr, rightPtr, frameCount in
    let chain = Unmanaged<MicrophoneRack>.fromOpaque(rawCtx).takeUnretainedValue()
    var stereo = (leftPtr, rightPtr)
    withUnsafePointer(to: &stereo) { ptr in
        ptr.withMemoryRebound(to: UnsafeMutablePointer<Float>.self, capacity: 2) {
            chain.process(channels: UnsafeBufferPointer(start: $0, count: 2), frameCount: Int(frameCount))
        }
    }
}

/// C-callable bridge for arbitrary `1..N` host output channels
public let microphoneMultiChannelCallback: @convention(c) (
    UnsafeMutableRawPointer,
    UnsafePointer<UnsafeMutablePointer<Float>>,
    Int32,
    Int32
) -> Void = { rawCtx, chPtrs, chCount, frameCount in
    guard chCount > 0, frameCount > 0 else { return }
    let chain = Unmanaged<MicrophoneRack>.fromOpaque(rawCtx).takeUnretainedValue()
    let slice = UnsafeBufferPointer(start: chPtrs, count: Int(chCount))
    chain.process(channels: slice, frameCount: Int(frameCount))
}

/// Render-thread C callback raising lock-free filter/envelope reset flags across all strips.
public let microphoneResetCallback: @convention(c) (UnsafeMutableRawPointer) -> Void = { rawCtx in
    Unmanaged<MicrophoneRack>.fromOpaque(rawCtx)._withUnsafeGuaranteedRef { $0.reset() }
}

/// Render-thread C callback applying an integer-indexed AUParameter update with zero allocations or locks.
public let microphoneParameterCallback: @convention(c) (UnsafeMutableRawPointer, UInt64, Float) -> Void = { rawCtx, address, value in
    Unmanaged<MicrophoneRack>.fromOpaque(rawCtx)._withUnsafeGuaranteedRef {
        _ = $0.applyAUParameterFast(address: address, value: value)
    }
}

/// Render-thread C callback reading an integer-indexed AUParameter value with zero allocations or locks.
public let microphoneReadParameterCallback: @convention(c) (UnsafeMutableRawPointer, UInt64, UnsafeMutablePointer<Float>) -> Bool = { rawCtx, address, outPtr in
    Unmanaged<MicrophoneRack>.fromOpaque(rawCtx)._withUnsafeGuaranteedRef { rack in
        guard let v = rack.readAUParameterFast(address: address) else { return false }
        outPtr.pointee = v
        return true
    }
}

// MARK: - `@PipeBuilder` Strip Gain & Prepared Effect Stages

private final class StripGainRampState: @unchecked Sendable {
    let target = ScalarMailbox<Float>(1.0)
    var current: Float = 1.0
    var destination: Float = 1.0
    var rampFrames: Int32 = 240
    var remaining: Int32 = 0

    func resetToTarget(sampleRate: Double) {
        rampFrames = Int32(max(1, Int(sampleRate * 0.005)))
        let g = target.read()
        current = g
        destination = g
        remaining = 0
    }
}

private struct StripGainStage: DSP.PipeStage {
    typealias Input = AnyStream<Float32>
    typealias Output = AnyStream<Float32>
    let state: StripGainRampState

    func apply(to input: AnyStream<Float32>) -> AnyStream<Float32> {
        let st = state
        return AnyStream(DSP.inject(input, makeKernelStage: { _, _, channelCount in
            let safeCh = max(1, channelCount)
            let ptrBytes = alignEffectorWorkspace64(safeCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            return (workspaceByteCount: ptrBytes, process: { ctx, out in
                if ctx.flags.contains(.bypassed) { return }
                let frames = min(ctx.frameCount, out.frameCount)
                let chCount = min(safeCh, out.channelCount)
                guard frames > 0, chCount > 0, let ws = ctx.workspace else { return }

                let tgt = st.target.read()
                if tgt != st.destination {
                    st.destination = tgt
                    st.remaining = st.rampFrames
                }
                guard st.remaining > 0 || tgt != 1.0 else {
                    st.current = 1.0
                    return
                }
                let ptrs = ws.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)
                for ch in 0..<chCount {
                    ptrs[ch] = out.channelPointer(ch)
                }
                efx_gain_ramp_f32(
                    UnsafePointer(ptrs),
                    Int32(chCount),
                    Int32(frames),
                    &st.current,
                    tgt,
                    &st.remaining
                )
            })
        }))
    }
}

private struct PreparedEffectStage: DSP.PipeStage {
    typealias Input = AnyStream<Float32>
    typealias Output = AnyStream<Float32>
    let effect: any EffectProcessor
    let capacity: Int

    func apply(to input: AnyStream<Float32>) -> AnyStream<Float32> {
        AnyStream(input.injectingPrepared(effect, preparedCapacity: capacity))
    }
}

@Observable
public final class MicrophoneStrip: @unchecked Sendable {
    public let eq: ParametricEQ
    public let compressor: Compressor
    public var gainDB: Double = 0 {
        didSet { gainState.target.write(Float(pow(10.0, min(12.0, max(-36.0, gainDB)) / 20.0))) }
    }

    @ObservationIgnored private let gainState = StripGainRampState()
    @ObservationIgnored private var kernelsByChannelCount: [DSP.Kernel<Float32>] = []
    @ObservationIgnored private var workspace = DSP.Workspace(byteCount: 0)
    @ObservationIgnored private var chunkCapacity: Int = 4096

    fileprivate init(rate: Double, spectrumChannels: Int = 1, initialMaxChannels: Int = 1) {
        eq = ParametricEQ(sampleRate: rate, spectrumChannels: spectrumChannels)
        compressor = Compressor(sampleRate: rate)
        eq.isBypassed = true
        compressor.isBypassed = true
        prepare(rate, initialMaxChannels, 4096)
    }

    fileprivate func prepare(_ rate: Double, _ channels: Int, _ frames: Int) {
        let safeRate = max(8_000.0, rate)
        let safeCh = max(1, channels)
        let safeFrames = max(64, frames)
        chunkCapacity = safeFrames

        eq.prepare(sampleRate: safeRate, maxChannels: safeCh, maxFrames: safeFrames)
        compressor.prepare(sampleRate: safeRate, maxChannels: safeCh, maxFrames: safeFrames)
        gainState.resetToTarget(sampleRate: safeRate)

        var built: [DSP.Kernel<Float32>] = []
        built.reserveCapacity(safeCh)
        var maxWS = 0

        for ch in 1...safeCh {
            let stripStream = Pipe(AnyStream(DSP.input(Float32.self, count: ch))) {
                StripGainStage(state: gainState)
                PreparedEffectStage(effect: eq, capacity: safeFrames)
                PreparedEffectStage(effect: compressor, capacity: safeFrames)
            }
            if let k = try? stripStream(sampleRate: safeRate, capacity: safeFrames) {
                maxWS = max(maxWS, k.workspaceByteCount)
                built.append(k)
            }
        }
        kernelsByChannelCount = built
        workspace.ensureCapacity(maxWS)
    }

    fileprivate func process(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, _ frames: Int) {
        guard frames > 0, let base = channels.baseAddress, !channels.isEmpty, !kernelsByChannelCount.isEmpty else { return }
        let chCount = min(channels.count, kernelsByChannelCount.count)
        let kernel = kernelsByChannelCount[chCount - 1]

        var offset = 0
        while offset < frames {
            let chunk = min(chunkCapacity, frames - offset)
            let outPlanes = PlanarMutableBuffer<Float32>.planes(
                pointers: base,
                channelCount: chCount,
                frameCount: chunk,
                frameOffset: offset
            )
            let inPlanes = PlanarBuffer<Float32>(outPlanes)
            kernel(
                sampleTime: Int64(offset),
                frameCount: chunk,
                inputs: inPlanes,
                workspace: workspace,
                into: outPlanes
            )
            offset += chunk
        }
    }

    fileprivate var modules: [any EffectProcessor] { [eq, compressor] }

    public func capture() -> [SingleEffectState] {
        modules.map { fx in
            let pairs = fx.parameterDescriptors.map { ($0.id, fx.parameterValue(for: $0.id)) }
            return .init(effectID: fx.effectID, isBypassed: fx.isBypassed,
                         parameters: Dictionary(uniqueKeysWithValues: pairs))
        }
    }

    fileprivate func restore(_ state: [SingleEffectState], gain: Double) {
        gainDB = min(12, max(-36, gain))
        for fx in modules {
            if let snap = state.first(where: { $0.effectID == fx.effectID }) {
                for (id, v) in snap.parameters { fx.setParameterValue(v, for: id) }
                fx.isBypassed = snap.isBypassed
            } else {
                fx.isBypassed = true
                if fx === eq { eq.resetDefaults() } else { compressor.resetDefaults() }
                fx.isBypassed = true
            }
        }
    }

    fileprivate func resetToCleanBypass() {
        gainDB = 0
        eq.resetDefaults()
        eq.isBypassed = true
        eq.reset()
        compressor.resetDefaults()
        compressor.isBypassed = true
        compressor.reset()
    }
}

@Observable
public final class MicrophoneRack: @unchecked Sendable {
    @ObservationIgnored private let storageStrips: [MicrophoneStrip]
    @ObservationIgnored private let ch0IsolatedStrip: MicrophoneStrip
    public var strips: [MicrophoneStrip] {
        syncRTParametersToModelIfNeeded()
        return storageStrips
    }
    public var parametricEQ: ParametricEQ {
        syncRTParametersToModelIfNeeded()
        return storageStrips[0].eq
    }
    public var compressor: Compressor {
        syncRTParametersToModelIfNeeded()
        return storageStrips[0].compressor
    }
    public var allModules: [any EffectProcessor] {
        syncRTParametersToModelIfNeeded()
        return storageStrips[0].modules
    }
    public private(set) var linked = true {
        didSet { linkedRT.write(linked) }
    }
    public var isLinked: Bool { linked }
    public var bypassed = false {
        didSet { bypassedRT.write(bypassed) }
    }
    /// Default DC-cut HPF cutoff frequency [Hz] (`8.0 Hz`).
    public static let defaultDCCutCutoffHz: Double = StageInputFilterBank.dcCutoffHz
    /// Allowed DC-cut HPF cutoff range [Hz] (`1.5...20.0 Hz`).
    public static let dcCutCutoffRangeHz: ClosedRange<Double> = StageInputFilterBank.dcCutoffRangeHz

    /// Removes subsonic/DC bias (2nd-order Butterworth HPF at `dcCutCutoffHz`, default `8.0 Hz`) ahead of EQ and compression.
    public var dcCutEnabled = true {
        didSet { inputFilter.setDCCutEnabled(dcCutEnabled) }
    }
    /// Configurable cutoff frequency [Hz] of the 2nd-order Butterworth DC-cut HPF (`1.5...20.0 Hz`, default `8.0 Hz`).
    /// Use `2.0...4.0 Hz` (or `dcCutEnabled = false`) when preserving 32' pipe organ fundamentals (`16.35 Hz`).
    public var dcCutCutoffHz: Double = StageInputFilterBank.dcCutoffHz {
        didSet {
            let clamped = StageInputFilterBank.clampDCCutoff(dcCutCutoffHz)
            if clamped != dcCutCutoffHz {
                dcCutCutoffHz = clamped
                return
            }
            inputFilter.setDCCutoffHz(clamped)
        }
    }

    /// Per-channel pickup assignments (`0..<strips.count`), declaratively driving acoustic weights, 120 Hz LPF, `"All"` array exclusion, and strip isolation.
    public private(set) var pickups: [MicrophonePickup]
    /// True when pickup assignments were explicitly set/toggled by the user or preset rather than inferred from hardware layout.
    public private(set) var hasExplicitPickups: Bool = false
    public var hasExplicitLFEMask: Bool { hasExplicitPickups }

    /// Bit `i` set iff `pickups[i].lowPassCutoffHz != nil` (`120 Hz` 4th-order Linkwitz–Riley LPF).
    public private(set) var lowPassChannelMask: UInt32 = 0
    /// Bit `i` set iff `!pickups[i].participatesInLinkedProcessing` (isolated independent strip).
    public private(set) var isolatedStripMask: UInt32 = 0
    /// Bit `i` set iff `!pickups[i].participatesInArrayGroup` (excluded from `"All"` centroid, collective move/rotate, and batch actions).
    public private(set) var arrayExcludedChannelMask: UInt32 = 0
    public var lfeChannelMask: UInt32 { lowPassChannelMask }

    @ObservationIgnored private var hardwarePickups: [MicrophonePickup]
    @ObservationIgnored private let linkedRT = ScalarMailbox<Bool>(true)
    @ObservationIgnored private let bypassedRT = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let isolatedMaskRT = ScalarMailbox<UInt32>(0)
    @ObservationIgnored private let rtParamDirty = Atomic<Bool>(false)
    @ObservationIgnored private let nonLFEPtrsMem: Autorelease.Memory
    @ObservationIgnored private let inputFilter: StageInputFilterBank
    @ObservationIgnored package var lastInputFilterActiveChannels: Int { inputFilter.lastActiveChannelCount }

    public init(sampleRate: Double = 48_000, dcCutCutoffHz: Double = MicrophoneRack.defaultDCCutCutoffHz) {
        let cap = GA.MIMORoomProcessor.maxReceivers
        let clampedDC = StageInputFilterBank.clampDCCutoff(dcCutCutoffHz)
        // Strip 0 processes linked group mics: its analyzer averages per-mic power spectra.
        storageStrips = (0..<cap).map {
            MicrophoneStrip(
                rate: sampleRate,
                spectrumChannels: $0 == 0 ? cap : 1,
                initialMaxChannels: $0 == 0 ? cap : 1
            )
        }
        ch0IsolatedStrip = MicrophoneStrip(rate: sampleRate, spectrumChannels: 1, initialMaxChannels: 1)
        pickups = [MicrophonePickup](repeating: .omni, count: cap)
        hardwarePickups = [MicrophonePickup](repeating: .omni, count: cap)
        nonLFEPtrsMem = Autorelease.Memory(byteCount: cap * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
        inputFilter = StageInputFilterBank(sampleRate: sampleRate, maxChannels: cap, dcCutoffHz: clampedDC)
        self.dcCutCutoffHz = clampedDC
    }

    /// Flushes pending RT AUParameter change notifications to `@Observable` subscribers on non-RT access.
    public func syncRTParametersToModelIfNeeded() {
        guard rtParamDirty.load(ordering: .acquiring),
              rtParamDirty.exchange(false, ordering: .acquiringAndReleasing) else { return }
        for strip in storageStrips {
            strip.eq.notifyObserversFromRTIfNeeded()
            strip.compressor.notifyObserversFromRTIfNeeded()
        }
        ch0IsolatedStrip.eq.notifyObserversFromRTIfNeeded()
        ch0IsolatedStrip.compressor.notifyObserversFromRTIfNeeded()
    }

    public func pickup(forChannel channel: Int) -> MicrophonePickup {
        guard pickups.indices.contains(channel) else { return .omni }
        return pickups[channel]
    }

    public func pickups(count: Int) -> [MicrophonePickup] {
        let n = min(max(0, count), pickups.count)
        return Array(pickups.prefix(n))
    }

    public func isLFE(channel: Int) -> Bool {
        pickup(forChannel: channel) == .lowFrequency
    }

    public func strip(forChannel channel: Int) -> MicrophoneStrip {
        syncRTParametersToModelIfNeeded()
        let clamped = min(max(0, channel), storageStrips.count - 1)
        let mode = pickups[clamped]
        if clamped == 0 && !mode.participatesInLinkedProcessing {
            return ch0IsolatedStrip
        }
        if linked && mode.participatesInLinkedProcessing {
            return storageStrips[0]
        }
        return storageStrips[clamped]
    }

    /// Sets the pickup mode for `channel`, marking `hasExplicitPickups = true` and resetting its strip to `Bypass` when `pickup.defaultsInsertChainToBypass`.
    public func setPickup(_ pickup: MicrophonePickup, forChannel channel: Int, resetStripIfNeeded: Bool = true) {
        guard pickups.indices.contains(channel) else { return }
        var next = pickups
        next[channel] = pickup
        applyPickups(next, explicit: true, resetNewBypassDefaults: resetStripIfNeeded)
    }

    /// Sets per-channel pickup modes (`explicit: false` for hardware `AVAudioChannelLayout` sync; `explicit: true` for user/preset override).
    public func setPickups(_ newPickups: [MicrophonePickup], explicit: Bool = false, resetNewBypassDefaults: Bool = true) {
        let cap = strips.count
        let normalized: [MicrophonePickup] = (0..<cap).map { idx in
            if idx < newPickups.count { return newPickups[idx] }
            return explicit ? hardwarePickups[idx] : .omni
        }
        if !explicit {
            hardwarePickups = normalized
        }
        applyPickups(normalized, explicit: explicit, resetNewBypassDefaults: resetNewBypassDefaults)
    }

    /// Batch-assigns `pickup` to all active channels (`0..<min(strips.count, count)`) where `participatesInArrayGroup == true`, leaving `.lowFrequency` channels untouched.
    public func setPickupForArrayGroup(_ pickup: MicrophonePickup, count: Int) {
        let n = min(max(0, count), pickups.count)
        guard n > 0 else { return }
        var next = pickups
        for i in 0..<n where next[i].participatesInArrayGroup {
            next[i] = pickup
        }
        applyPickups(next, explicit: true, resetNewBypassDefaults: true)
    }

    /// Convenience wrapper toggling `.lowFrequency` vs `.omni` on `channel`, marking `hasExplicitPickups = true`.
    public func setLFE(_ enabled: Bool, forChannel channel: Int, resetStripToBypass: Bool = true) {
        guard pickups.indices.contains(channel) else { return }
        if enabled {
            setPickup(.lowFrequency, forChannel: channel, resetStripIfNeeded: resetStripToBypass)
        } else {
            let fallback: MicrophonePickup = (hardwarePickups[channel] == .lowFrequency) ? .omni : hardwarePickups[channel]
            let restored: MicrophonePickup = (pickups[channel] == .lowFrequency) ? fallback : pickups[channel]
            var next = pickups
            next[channel] = restored
            applyPickups(next, explicit: true, resetNewBypassDefaults: false)
        }
    }

    /// Convenience wrapper applying a `.lowFrequency` bitmask (`explicit: false` for hardware layout sync; `explicit: true` for override).
    public func setLFEChannelMask(_ mask: UInt32, explicit: Bool = false, resetNewLFEToBypass: Bool = true) {
        let next: [MicrophonePickup] = (0..<strips.count).map { ch in
            let isBitSet = (ch < 32) && ((mask & (1 << UInt32(ch))) != 0)
            if isBitSet { return .lowFrequency }
            if explicit {
                return pickups[ch] == .lowFrequency ? .omni : pickups[ch]
            }
            return .omni
        }
        setPickups(next, explicit: explicit, resetNewBypassDefaults: resetNewLFEToBypass)
    }

    private func applyPickups(_ next: [MicrophonePickup], explicit: Bool, resetNewBypassDefaults: Bool) {
        let oldPickups = pickups
        let oldIsolatedMask = isolatedStripMask

        var nextLowPass: UInt32 = 0
        var nextIsolated: UInt32 = 0
        var nextExcluded: UInt32 = 0
        for ch in 0..<min(32, next.count) {
            let bit: UInt32 = 1 << UInt32(ch)
            let p = next[ch]
            if p.lowPassCutoffHz != nil { nextLowPass |= bit }
            if !p.participatesInLinkedProcessing { nextIsolated |= bit }
            if !p.participatesInArrayGroup { nextExcluded |= bit }
        }

        if hasExplicitPickups != explicit {
            hasExplicitPickups = explicit
        }

        let newlyIsolatedCh0 = ((nextIsolated & 1) != 0) && ((oldIsolatedMask & 1) == 0)
        let newlyJoinedCh0 = ((nextIsolated & 1) == 0) && ((oldIsolatedMask & 1) != 0)
        let ch0WillReset = resetNewBypassDefaults && (next[0] != oldPickups[0]) && next[0].defaultsInsertChainToBypass

        // Preserve unlinked Channel 0 state across ch0IsolatedStrip <-> strips[0] when not resetting to bypass.
        if newlyIsolatedCh0 && !ch0WillReset && !linked {
            ch0IsolatedStrip.restore(strips[0].capture(), gain: strips[0].gainDB)
        } else if newlyJoinedCh0 && !linked {
            strips[0].restore(ch0IsolatedStrip.capture(), gain: ch0IsolatedStrip.gainDB)
        }

        if pickups != next {
            pickups = next
        }
        if arrayExcludedChannelMask != nextExcluded {
            arrayExcludedChannelMask = nextExcluded
        }
        if lowPassChannelMask != nextLowPass {
            lowPassChannelMask = nextLowPass
            inputFilter.setLFEChannelMask(nextLowPass)
        }
        if isolatedStripMask != nextIsolated {
            isolatedStripMask = nextIsolated
            isolatedMaskRT.write(nextIsolated)
            // Compact linked-group slot assignment on strips[0] changed: clear biquad/sidechain memory.
            strips[0].eq.reset()
            strips[0].compressor.reset()
        }

        if resetNewBypassDefaults {
            for ch in next.indices where next[ch] != oldPickups[ch] && next[ch].defaultsInsertChainToBypass {
                let target = (ch == 0 && !next[0].participatesInLinkedProcessing) ? ch0IsolatedStrip : strips[ch]
                target.resetToCleanBypass()
            }
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int = 2, maxFrames: Int = 4096) {
        let clampedMax = min(strips.count, max(1, maxChannels))
        inputFilter.prepare(sampleRate: sampleRate, maxChannels: clampedMax)
        for (i, strip) in strips.enumerated() {
            strip.prepare(sampleRate, i == 0 ? clampedMax : 1, maxFrames)
        }
        ch0IsolatedStrip.prepare(sampleRate, 1, maxFrames)
    }

    public func reset() {
        inputFilter.requestReset()
        for strip in strips {
            strip.eq.reset()
            strip.compressor.reset()
        }
        ch0IsolatedStrip.eq.reset()
        ch0IsolatedStrip.compressor.reset()
    }

    public func resetAllToCleanDefaults() { applyState(nil) }

    public func setLinked(_ value: Bool, from index: Int) {
        syncRTParametersToModelIfNeeded()
        guard linked != value, storageStrips.indices.contains(index) else { return }
        if value {
            let srcChannel: Int? = pickups[index].participatesInLinkedProcessing
                ? index
                : storageStrips.indices.first(where: { pickups[$0].participatesInLinkedProcessing })
            if let srcChannel, srcChannel != 0 {
                let source = storageStrips[srcChannel]
                storageStrips[0].restore(source.capture(), gain: source.gainDB)
            }
            storageStrips[0].eq.reset()
            storageStrips[0].compressor.reset()
        } else {
            let linkedSettings = storageStrips[0].capture()
            let linkedGain = storageStrips[0].gainDB
            for i in 1..<storageStrips.count where pickups[i].participatesInLinkedProcessing {
                storageStrips[i].restore(linkedSettings, gain: linkedGain)
            }
        }
        linked = value
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, let base = channels.baseAddress, channels.count <= storageStrips.count else { return }
        let count = min(channels.count, storageStrips.count)
        inputFilter.process(channels: channels, frameCount: frameCount)
        let isLinked = linkedRT.read()
        let isMasterBypassed = bypassedRT.read()
        let isolatedMask = isolatedMaskRT.read()
        let nonLFEPtrs = nonLFEPtrsMem.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)

        if isMasterBypassed {
            if isLinked {
                if isolatedMask == 0 {
                    storageStrips[0].eq.spectrumTap.pushChannels(channels, count: frameCount)
                } else {
                    var linkedCount = 0
                    for i in 0..<count {
                        let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                        if chIsolated {
                            let isoStrip = (i == 0) ? ch0IsolatedStrip : storageStrips[i]
                            isoStrip.eq.spectrumTap.pushChannels(
                                UnsafeBufferPointer(start: base.advanced(by: i), count: 1),
                                count: frameCount
                            )
                        } else {
                            nonLFEPtrs[linkedCount] = base[i]
                            linkedCount += 1
                        }
                    }
                    if linkedCount > 0 {
                        storageStrips[0].eq.spectrumTap.pushChannels(
                            UnsafeBufferPointer(start: nonLFEPtrs, count: linkedCount),
                            count: frameCount
                        )
                    }
                }
            } else {
                for i in 0..<count {
                    let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                    let target = (i == 0 && chIsolated) ? ch0IsolatedStrip : storageStrips[i]
                    target.eq.spectrumTap.pushChannels(
                        UnsafeBufferPointer(start: base.advanced(by: i), count: 1),
                        count: frameCount
                    )
                }
            }
            return
        }

        if isLinked {
            if isolatedMask == 0 {
                storageStrips[0].process(channels, frameCount)
            } else {
                var linkedCount = 0
                for i in 0..<count {
                    let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                    if chIsolated {
                        let isoStrip = (i == 0) ? ch0IsolatedStrip : storageStrips[i]
                        isoStrip.process(UnsafeBufferPointer(start: base.advanced(by: i), count: 1), frameCount)
                    } else {
                        nonLFEPtrs[linkedCount] = base[i]
                        linkedCount += 1
                    }
                }
                if linkedCount > 0 {
                    storageStrips[0].process(UnsafeBufferPointer(start: nonLFEPtrs, count: linkedCount), frameCount)
                }
            }
        } else {
            for i in 0..<count {
                let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                let target = (i == 0 && chIsolated) ? ch0IsolatedStrip : storageStrips[i]
                target.process(UnsafeBufferPointer(start: base.advanced(by: i), count: 1), frameCount)
            }
        }
    }

    // Preserve the original EQ and compressor addresses for the linked pair / mic 1.
    private func address(_ index: Int, _ compressor: Bool) -> AUParameterAddress {
        AUParameterAddress((index == 0 ? 1000 : 2000 + (index - 1) * 300) + (compressor ? 200 : 0))
    }

    public func makeAUParameterGroups() -> [AUParameterGroup] {
        var groups = [AUParameterGroup]()
        for i in strips.indices {
            for (j, fx) in strips[i].modules.enumerated() {
                groups.append(fx.makeAUParameterGroup(
                    identifier: i == 0 ? nil : "mic\(i + 1)_\(fx.effectID)",
                    name: i == 0 ? nil : "Mic \(i + 1) · \(fx.effectName)",
                    baseAddress: address(i, j == 1)))
            }
        }
        return groups
    }

    private func resolve(_ a: AUParameterAddress) -> ((any EffectProcessor), AUParameterAddress)? {
        guard a >= 1000, a < address(strips.count, false) else { return nil }
        let i = a < 2000 ? 0 : 1 + Int((a - 2000) / 300)
        let base = address(i, false)
        if a < base + 100 { return (strips[i].eq, base) }
        if (base+200..<base+300).contains(a) { return (strips[i].compressor, base+200) }
        return nil
    }

    @discardableResult
    public func handleAUParameter(address: AUParameterAddress, value: AUValue) -> Bool {
        if applyAUParameterFast(address: address, value: value) {
            syncRTParametersToModelIfNeeded()
            return true
        }
        guard let (fx, base) = resolve(address) else { return false }
        return fx.handleAUParameter(address: address, value: value, baseAddress: base)
    }

    public func provideAUParameterValue(address: AUParameterAddress) -> AUValue? {
        if let fast = readAUParameterFast(address: address) { return fast }
        guard let (fx, base) = resolve(address) else { return nil }
        if address == base { return fx.isBypassed ? 1 : 0 }
        let i = Int(address - base) - 1
        let descs = fx.parameterDescriptors
        guard descs.indices.contains(i) else { return nil }
        return AUValue(fx.parameterValue(for: descs[i].id))
    }

    @inline(__always)
    fileprivate func resolveFast(_ address: UInt64) -> (stripIndex: Int, isCompressor: Bool, rel: Int)? {
        guard address >= 1_000 else { return nil }
        let stripIdx: Int
        let stripBase: UInt64
        if address < 2_000 {
            if address >= 1_300 { return nil }
            stripIdx = 0
            stripBase = 1_000
        } else {
            stripIdx = 1 + Int((address - 2_000) / 300)
            stripBase = 2_000 + UInt64(stripIdx - 1) * 300
        }
        guard stripIdx >= 0 && stripIdx < storageStrips.count else { return nil }
        if address < stripBase + 100 {
            return (stripIdx, false, Int(address - stripBase))
        }
        if address >= stripBase + 200 && address < stripBase + 300 {
            return (stripIdx, true, Int(address - (stripBase + 200)))
        }
        return nil
    }

    @inline(__always)
    private func resolveStripRT(index: Int) -> MicrophoneStrip {
        if index == 0 && !linkedRT.read() && ((isolatedMaskRT.read() & 1) != 0) {
            return ch0IsolatedStrip
        }
        return storageStrips[index]
    }

    /// Wait-free, zero-allocation, zero-ARC, zero-`@Observable` RT parameter update.
    @discardableResult
    public func applyAUParameterFast(address: UInt64, value: Float) -> Bool {
        guard let target = resolveFast(address) else { return false }
        let strip = resolveStripRT(index: target.stripIndex)
        let applied: Bool
        if target.isCompressor {
            applied = strip.compressor.applyFastParameterRT(rel: target.rel, value: value)
        } else {
            applied = strip.eq.applyFastParameterRT(rel: target.rel, value: value)
        }
        if applied {
            rtParamDirty.store(true, ordering: .releasing)
        }
        return applied
    }

    /// Wait-free, zero-allocation, zero-ARC, zero-`@Observable` RT parameter read.
    public func readAUParameterFast(address: UInt64) -> Float? {
        guard let target = resolveFast(address) else { return nil }
        let strip = resolveStripRT(index: target.stripIndex)
        if target.isCompressor {
            return strip.compressor.readFastParameterRT(rel: target.rel)
        } else {
            return strip.eq.readFastParameterRT(rel: target.rel)
        }
    }

    public func captureState() -> MicrophoneState {
        syncRTParametersToModelIfNeeded()
        var isoMods: [Int: [SingleEffectState]] = [:]
        var isoGains: [Int: Double] = [:]
        for ch in 0..<strips.count where !pickups[ch].participatesInLinkedProcessing {
            let s = (ch == 0) ? ch0IsolatedStrip : strips[ch]
            isoMods[ch] = s.capture()
            isoGains[ch] = s.gainDB
        }

        var state = MicrophoneState(
            masterBypassed: bypassed,
            modules: strips[0].capture(),
            dcCutEnabled: dcCutEnabled,
            dcCutCutoffHz: dcCutCutoffHz == Self.defaultDCCutCutoffHz ? nil : dcCutCutoffHz,
            pickups: hasExplicitPickups ? pickups : nil,
            lfeChannelMask: hasExplicitPickups ? lowPassChannelMask : nil,
            isLinked: linked,
            lfeStrips: isoMods.isEmpty ? nil : isoMods,
            lfeGainsDB: isoGains.isEmpty ? nil : isoGains
        )
        if !linked {
            state.independent = (1..<strips.count).map { strips[$0].capture() }
            state.gainsDB = (0..<strips.count).map { ch in
                ((ch == 0 && !pickups[0].participatesInLinkedProcessing) ? ch0IsolatedStrip : strips[ch]).gainDB
            }
        } else {
            state.gainsDB = [strips[0].gainDB]
        }
        return state
    }

    public func applyState(_ state: MicrophoneState?) {
        if let explicitPickups = state?.pickups {
            let normalized: [MicrophonePickup] = (0..<strips.count).map { idx in
                idx < explicitPickups.count ? explicitPickups[idx] : hardwarePickups[idx]
            }
            applyPickups(normalized, explicit: true, resetNewBypassDefaults: false)
        } else if let legacyMask = state?.lfeChannelMask {
            let converted: [MicrophonePickup] = (0..<strips.count).map { ch in
                (ch < 32 && ((legacyMask & (1 << UInt32(ch))) != 0)) ? .lowFrequency : .omni
            }
            applyPickups(converted, explicit: true, resetNewBypassDefaults: false)
        } else {
            applyPickups(hardwarePickups, explicit: false, resetNewBypassDefaults: false)
        }

        let resolvedLinked = state?.isLinked ?? (state?.independent == nil)
        let gains = state?.gainsDB ?? []
        let ch0IsIsolated = !pickups[0].participatesInLinkedProcessing
        let ch0NonIsoGain = (ch0IsIsolated && !resolvedLinked) ? 0 : (gains.first ?? 0)
        strips[0].restore(state?.modules ?? [], gain: ch0NonIsoGain)

        if let extra = state?.independent {
            for (idx, strip) in strips.dropFirst().enumerated() {
                let ch = idx + 1
                let mods = state?.lfeStrips?[ch] ?? (extra.indices.contains(idx) ? extra[idx] : (state?.modules ?? []))
                let gain = state?.lfeGainsDB?[ch] ?? (gains.indices.contains(ch) ? gains[ch] : 0)
                strip.restore(mods, gain: gain)
            }
        } else {
            for ch in 1..<strips.count {
                if !pickups[ch].participatesInLinkedProcessing {
                    strips[ch].restore(state?.lfeStrips?[ch] ?? [], gain: state?.lfeGainsDB?[ch] ?? 0)
                } else {
                    strips[ch].restore([], gain: 0)
                }
            }
        }

        if ch0IsIsolated {
            let fallbackMods = (!resolvedLinked) ? (state?.modules ?? []) : []
            let fallbackGain = (!resolvedLinked) ? (gains.first ?? 0) : 0
            ch0IsolatedStrip.restore(
                state?.lfeStrips?[0] ?? fallbackMods,
                gain: state?.lfeGainsDB?[0] ?? fallbackGain
            )
        } else {
            ch0IsolatedStrip.restore([], gain: 0)
        }

        linked = resolvedLinked
        bypassed = state?.masterBypassed ?? false
        dcCutEnabled = state?.dcCutEnabled ?? true
        dcCutCutoffHz = state?.dcCutCutoffHz ?? Self.defaultDCCutCutoffHz
    }
}
