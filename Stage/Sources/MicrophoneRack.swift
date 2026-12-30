import Accelerate
import AudioToolbox
import Dynamics
import EQ
import Effector
import Foundation
import PSP
import Observation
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

/// Render-thread C callback applying an integer-indexed AUParameter update with zero allocations.
public let microphoneParameterCallback: @convention(c) (UnsafeMutableRawPointer, UInt64, Float) -> Void = { rawCtx, address, value in
    Unmanaged<MicrophoneRack>.fromOpaque(rawCtx)._withUnsafeGuaranteedRef {
        _ = $0.applyAUParameterFast(address: address, value: value)
    }
}

/// Render-thread C callback reading an integer-indexed AUParameter value with zero allocations.
public let microphoneReadParameterCallback: @convention(c) (UnsafeMutableRawPointer, UInt64, UnsafeMutablePointer<Float>) -> Bool = { rawCtx, address, outPtr in
    Unmanaged<MicrophoneRack>.fromOpaque(rawCtx)._withUnsafeGuaranteedRef { rack in
        guard let v = rack.readAUParameterFast(address: address) else { return false }
        outPtr.pointee = v
        return true
    }
}

@Observable
public final class MicrophoneStrip: @unchecked Sendable {
    public let eq: ParametricEQ
    public let compressor: Compressor
    public var gainDB: Double = 0 {
        didSet { target.store(Float(pow(10, min(12, max(-36, gainDB)) / 20)), ordering: .releasing) }
    }
    @ObservationIgnored private let target = Atomic<Float>(1)
    @ObservationIgnored private var current: Float = 1
    @ObservationIgnored private var rampFrames = 240
    @ObservationIgnored private var remaining = 0
    @ObservationIgnored private var destination: Float = 1

    fileprivate init(rate: Double, spectrumChannels: Int = 1) {
        eq = ParametricEQ(sampleRate: rate, spectrumChannels: spectrumChannels)
        compressor = Compressor(sampleRate: rate)
        eq.isBypassed = true
        compressor.isBypassed = true
    }

    fileprivate func prepare(_ rate: Double, _ channels: Int, _ frames: Int) {
        eq.prepare(sampleRate: rate, maxChannels: channels, maxFrames: frames)
        compressor.prepare(sampleRate: rate, maxChannels: channels, maxFrames: frames)
        rampFrames = max(1, Int(rate * 0.005))
        current = target.load(ordering: .acquiring)
        destination = current
        remaining = 0
    }

    fileprivate func process(_ channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, _ frames: Int) {
        let gain = target.load(ordering: .acquiring)
        if gain != destination {
            destination = gain
            remaining = rampFrames
        }
        if remaining > 0 || gain != 1 {
            let moving = min(remaining, frames)
            let delta = remaining > 0 ? (gain - current) / Float(remaining) : 0
            let finishesThisBlock = remaining > 0 && remaining == moving
            let rampLen = finishesThisBlock ? (moving - 1) : moving
            let steadyStart = finishesThisBlock ? (moving - 1) : moving
            for ch in channels {
                if rampLen > 0 {
                    var start = current + delta
                    var step = delta
                    vDSP_vrampmul(ch, 1, &start, &step, ch, 1, vDSP_Length(rampLen))
                }
                if gain != 1 && steadyStart < frames {
                    var g = gain
                    vDSP_vsmul(
                        ch.advanced(by: steadyStart), 1,
                        &g,
                        ch.advanced(by: steadyStart), 1,
                        vDSP_Length(frames - steadyStart)
                    )
                }
            }
            remaining -= moving
            current = remaining == 0 ? gain : current + Float(moving) * delta
        }
        eq.process(channels: channels, frameCount: frames)
        compressor.process(channels: channels, frameCount: frames)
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
    public let strips: [MicrophoneStrip]
    private let ch0IsolatedStrip: MicrophoneStrip
    public var parametricEQ: ParametricEQ { strips[0].eq }
    public var compressor: Compressor { strips[0].compressor }
    public var allModules: [any EffectProcessor] { strips[0].modules }
    public private(set) var linked = true {
        didSet { linkedRT.store(linked, ordering: .releasing) }
    }
    public var isLinked: Bool { linked }
    public var bypassed = false {
        didSet { bypassedRT.store(bypassed, ordering: .releasing) }
    }
    /// Removes subsonic/DC bias (`8 Hz` 2nd-order Butterworth HPF via `vDSP_biquadmD`) ahead of EQ and compression.
    public var dcCutEnabled = true {
        didSet { inputFilter.setDCCutEnabled(dcCutEnabled) }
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
    @ObservationIgnored private let linkedRT = Atomic<Bool>(true)
    @ObservationIgnored private let bypassedRT = Atomic<Bool>(false)
    @ObservationIgnored private let isolatedMaskRT = Atomic<UInt32>(0)
    @ObservationIgnored private let nonLFEPtrs: UnsafeMutablePointer<UnsafeMutablePointer<Float>>
    @ObservationIgnored private let inputFilter: StageInputFilterBank

    public init(sampleRate: Double = 48_000) {
        let cap = GA.MIMORoomProcessor.maxReceivers
        // Strip 0 processes linked group mics: its analyzer averages per-mic power spectra.
        strips = (0..<cap).map { MicrophoneStrip(rate: sampleRate, spectrumChannels: $0 == 0 ? cap : 1) }
        ch0IsolatedStrip = MicrophoneStrip(rate: sampleRate, spectrumChannels: 1)
        pickups = [MicrophonePickup](repeating: .omni, count: cap)
        hardwarePickups = [MicrophonePickup](repeating: .omni, count: cap)
        nonLFEPtrs = .allocate(capacity: cap)
        inputFilter = StageInputFilterBank(sampleRate: sampleRate, maxChannels: cap)
    }

    deinit {
        nonLFEPtrs.deallocate()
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
        let clamped = min(max(0, channel), strips.count - 1)
        let mode = pickups[clamped]
        if clamped == 0 && !mode.participatesInLinkedProcessing {
            return ch0IsolatedStrip
        }
        if linked && mode.participatesInLinkedProcessing {
            return strips[0]
        }
        return strips[clamped]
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
            isolatedMaskRT.store(nextIsolated, ordering: .releasing)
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
        inputFilter.prepare(sampleRate: sampleRate, maxChannels: min(strips.count, max(1, maxChannels)))
        for (i, strip) in strips.enumerated() {
            strip.prepare(sampleRate, i == 0 ? maxChannels : 1, maxFrames)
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
        guard linked != value, strips.indices.contains(index) else { return }
        if value {
            // Copy from `index` if it participates in Link Processing; otherwise copy from the first participating channel.
            let srcChannel: Int? = pickups[index].participatesInLinkedProcessing
                ? index
                : strips.indices.first(where: { pickups[$0].participatesInLinkedProcessing })
            if let srcChannel, srcChannel != 0 {
                let source = strips[srcChannel]
                strips[0].restore(source.capture(), gain: source.gainDB)
            }
            strips[0].eq.reset()
            strips[0].compressor.reset()
        } else {
            let linkedSettings = strips[0].capture()
            let linkedGain = strips[0].gainDB
            for i in 1..<strips.count where pickups[i].participatesInLinkedProcessing {
                strips[i].restore(linkedSettings, gain: linkedGain)
            }
        }
        linked = value
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, let base = channels.baseAddress, channels.count <= strips.count else { return }
        let count = min(channels.count, strips.count)
        inputFilter.process(channels: channels, frameCount: frameCount)
        let isLinked = linkedRT.load(ordering: .acquiring)
        let isMasterBypassed = bypassedRT.load(ordering: .acquiring)
        let isolatedMask = isolatedMaskRT.load(ordering: .acquiring)

        if isMasterBypassed {
            if isLinked {
                if isolatedMask == 0 {
                    strips[0].eq.spectrumTap.pushChannels(channels, count: frameCount)
                } else {
                    var linkedCount = 0
                    for i in 0..<count {
                        let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                        if chIsolated {
                            let isoStrip = (i == 0) ? ch0IsolatedStrip : strips[i]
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
                        strips[0].eq.spectrumTap.pushChannels(
                            UnsafeBufferPointer(start: nonLFEPtrs, count: linkedCount),
                            count: frameCount
                        )
                    }
                }
            } else {
                for i in 0..<count {
                    let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                    let target = (i == 0 && chIsolated) ? ch0IsolatedStrip : strips[i]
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
                strips[0].process(channels, frameCount)
            } else {
                var linkedCount = 0
                for i in 0..<count {
                    let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                    if chIsolated {
                        let isoStrip = (i == 0) ? ch0IsolatedStrip : strips[i]
                        isoStrip.process(UnsafeBufferPointer(start: base.advanced(by: i), count: 1), frameCount)
                    } else {
                        nonLFEPtrs[linkedCount] = base[i]
                        linkedCount += 1
                    }
                }
                if linkedCount > 0 {
                    strips[0].process(UnsafeBufferPointer(start: nonLFEPtrs, count: linkedCount), frameCount)
                }
            }
        } else {
            for i in 0..<count {
                let chIsolated = (i < 32) && ((isolatedMask & (1 << UInt32(i))) != 0)
                let target = (i == 0 && chIsolated) ? ch0IsolatedStrip : strips[i]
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
        if applyAUParameterFast(address: address, value: value) { return true }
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
        guard stripIdx >= 0 && stripIdx < strips.count else { return nil }
        if address < stripBase + 100 {
            return (stripIdx, false, Int(address - stripBase))
        }
        if address >= stripBase + 200 && address < stripBase + 300 {
            return (stripIdx, true, Int(address - (stripBase + 200)))
        }
        return nil
    }

    /// Direct integer-indexed AU parameter update (zero `String` or `[ParameterDescriptor]` allocations on RT thread).
    @discardableResult
    public func applyAUParameterFast(address: UInt64, value: Float) -> Bool {
        guard let target = resolveFast(address) else { return false }
        let strip = strips[target.stripIndex]
        let rel = target.rel
        if !target.isCompressor {
            let eq = strip.eq
            if rel == 0 {
                let b = value >= 0.5
                if eq.isBypassed != b { eq.isBypassed = b }
                return true
            }
            let bandCount = eq.bands.count
            if rel >= 1 && rel <= 5 * bandCount {
                let bandIdx = (rel - 1) / 5
                let field = (rel - 1) % 5
                switch field {
                case 0:
                    let en = value >= 0.5
                    if eq.bands[bandIdx].isEnabled != en { eq.bands[bandIdx].isEnabled = en }
                case 1:
                    let raw = max(0, min(ParametricFilterShape.allCases.count - 1, Int(value.rounded())))
                    let sh = ParametricFilterShape(rawValue: raw) ?? .peaking
                    if eq.bands[bandIdx].shape != sh { eq.bands[bandIdx].shape = sh }
                case 2:
                    let hz = max(20.0, min(20_000.0, Double(value)))
                    if eq.bands[bandIdx].frequencyHz != hz { eq.bands[bandIdx].frequencyHz = hz }
                case 3:
                    let db = max(-24.0, min(24.0, Double(value)))
                    if eq.bands[bandIdx].gainDB != db { eq.bands[bandIdx].gainDB = db }
                case 4:
                    let q = max(0.10, min(18.0, Double(value)))
                    if eq.bands[bandIdx].q != q { eq.bands[bandIdx].q = q }
                default:
                    return false
                }
                return true
            }
            if rel == 1 + 5 * bandCount {
                let db = max(-24.0, min(24.0, Double(value)))
                if eq.outputGainDB != db { eq.outputGainDB = db }
                return true
            }
            return false
        } else {
            let comp = strip.compressor
            switch rel {
            case 0:
                let b = value >= 0.5
                if comp.isBypassed != b { comp.isBypassed = b }
            case 1:
                let v = max(-60.0, min(0.0, Double(value)))
                if comp.thresholdDB != v { comp.thresholdDB = v }
            case 2:
                let v = max(1.0, min(20.0, Double(value)))
                if comp.ratio != v { comp.ratio = v }
            case 3:
                let v = max(0.0, min(24.0, Double(value)))
                if comp.kneeDB != v { comp.kneeDB = v }
            case 4:
                let v = max(0.2, min(200.0, Double(value)))
                if comp.attackMs != v { comp.attackMs = v }
            case 5:
                let v = max(15.0, min(1_500.0, Double(value)))
                if comp.releaseMs != v { comp.releaseMs = v }
            case 6:
                let v = max(20.0, min(600.0, Double(value)))
                if comp.sidechainHPFHz != v { comp.sidechainHPFHz = v }
            case 7:
                let v = max(-12.0, min(24.0, Double(value)))
                if comp.makeupDB != v { comp.makeupDB = v }
            case 8:
                let v = max(0.0, min(100.0, Double(value)))
                if comp.mixPercent != v { comp.mixPercent = v }
            default:
                return false
            }
            return true
        }
    }

    /// Direct integer-indexed AU parameter read (zero allocations on RT thread).
    public func readAUParameterFast(address: UInt64) -> Float? {
        guard let target = resolveFast(address) else { return nil }
        let strip = strips[target.stripIndex]
        let rel = target.rel
        if !target.isCompressor {
            let eq = strip.eq
            if rel == 0 { return eq.isBypassed ? 1.0 : 0.0 }
            let bandCount = eq.bands.count
            if rel >= 1 && rel <= 5 * bandCount {
                let b = eq.bands[(rel - 1) / 5]
                switch (rel - 1) % 5 {
                case 0: return b.isEnabled ? 1.0 : 0.0
                case 1: return Float(b.shape.rawValue)
                case 2: return Float(b.frequencyHz)
                case 3: return Float(b.gainDB)
                case 4: return Float(b.q)
                default: return nil
                }
            }
            if rel == 1 + 5 * bandCount { return Float(eq.outputGainDB) }
            return nil
        } else {
            let comp = strip.compressor
            switch rel {
            case 0: return comp.isBypassed ? 1.0 : 0.0
            case 1: return Float(comp.thresholdDB)
            case 2: return Float(comp.ratio)
            case 3: return Float(comp.kneeDB)
            case 4: return Float(comp.attackMs)
            case 5: return Float(comp.releaseMs)
            case 6: return Float(comp.sidechainHPFHz)
            case 7: return Float(comp.makeupDB)
            case 8: return Float(comp.mixPercent)
            default: return nil
            }
        }
    }

    public func captureState() -> MicrophoneState {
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
    }
}
