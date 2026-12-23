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
    public var masterBypassed: Bool
    public var modules: [SingleEffectState]
    public var independent: [[SingleEffectState]]?
    public var gainsDB: [Double]?

    public init(masterBypassed: Bool = false, modules: [SingleEffectState] = []) {
        self.masterBypassed = masterBypassed
        self.modules = modules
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

    fileprivate init(rate: Double) {
        eq = ParametricEQ(sampleRate: rate)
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
            for ch in channels {
                for f in 0..<moving { ch[f] *= current + Float(f + 1) * delta }
                if gain != 1 {
                    for f in moving..<frames { ch[f] *= gain }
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
}

@Observable
public final class MicrophoneRack: @unchecked Sendable {
    public let strips: [MicrophoneStrip]
    public var parametricEQ: ParametricEQ { strips[0].eq }
    public var compressor: Compressor { strips[0].compressor }
    public var allModules: [any EffectProcessor] { strips[0].modules }
    public private(set) var linked = true {
        didSet { linkedRT.store(linked, ordering: .releasing) }
    }
    public var bypassed = false {
        didSet { bypassedRT.store(bypassed, ordering: .releasing) }
    }
    @ObservationIgnored private let linkedRT = Atomic<Bool>(true)
    @ObservationIgnored private let bypassedRT = Atomic<Bool>(false)
    @ObservationIgnored private let lfeMaskRT = Atomic<UInt32>(0)
    @ObservationIgnored private let lfeResetMaskRT = Atomic<UInt32>(0)
    @ObservationIgnored private let lfeCoeffs: UnsafeMutablePointer<Double>
    @ObservationIgnored private let lfeStates: UnsafeMutablePointer<SIMD4<Double>>

    public init(sampleRate: Double = 48_000) {
        let cap = RoomTransfer.maxReceivers
        strips = (0..<cap).map { _ in MicrophoneStrip(rate: sampleRate) }
        lfeCoeffs = .allocate(capacity: 5)
        lfeCoeffs.initialize(repeating: 0, count: 5)
        lfeStates = .allocate(capacity: cap)
        lfeStates.initialize(repeating: .zero, count: cap)
        Self.writeLFE120HzCoeffs(sampleRate: sampleRate, into: lfeCoeffs)
    }

    deinit {
        lfeCoeffs.deallocate()
        lfeStates.deallocate()
    }

    private static func writeLFE120HzCoeffs(sampleRate: Double, into dst: UnsafeMutablePointer<Double>) {
        let fs = max(8_000.0, sampleRate)
        let w0 = 2.0 * .pi * min(120.0, 0.40 * fs) / fs
        let c = cos(w0)
        let alpha = sin(w0) * 0.7071067811865475
        let invA0 = 1.0 / (1.0 + alpha)
        let b1 = (1.0 - c) * invA0
        let b0 = 0.5 * b1
        dst[0] = b0
        dst[1] = b1
        dst[2] = b0
        dst[3] = (-2.0 * c) * invA0
        dst[4] = (1.0 - alpha) * invA0
    }

    /// Sets the CoreAudio `.1` LFE channel bitmask (`0` for Stereo or Discrete N-channel; bit `c` for `LFEScreen`/`LFE2`).
    /// Marked channels pass through a zero-allocation 4th-order Linkwitz–Riley 120 Hz subwoofer low-pass filter.
    public func setLFEChannelMask(_ mask: UInt32) {
        let prev = lfeMaskRT.exchange(mask, ordering: .acquiringAndReleasing)
        let newlyEnabled = mask & ~prev
        if newlyEnabled != 0 {
            _ = lfeResetMaskRT.bitwiseOr(newlyEnabled, ordering: .acquiringAndReleasing)
        }
    }

    public var lfeChannelMask: UInt32 {
        lfeMaskRT.load(ordering: .acquiring)
    }

    public func prepare(sampleRate: Double, maxChannels: Int = 2, maxFrames: Int = 4096) {
        Self.writeLFE120HzCoeffs(sampleRate: sampleRate, into: lfeCoeffs)
        _ = lfeResetMaskRT.store(0xFFFF_FFFF, ordering: .releasing)
        for (i, strip) in strips.enumerated() {
            strip.prepare(sampleRate, i == 0 ? maxChannels : 1, maxFrames)
        }
    }

    public func reset() {
        _ = lfeResetMaskRT.store(0xFFFF_FFFF, ordering: .releasing)
        for strip in strips {
            strip.eq.reset()
            strip.compressor.reset()
        }
    }

    public func resetAllToCleanDefaults() { applyState(nil) }

    public func setLinked(_ value: Bool, from index: Int) {
        guard linked != value, strips.indices.contains(index) else { return }
        let source = strips[value ? index : 0]
        let settings = source.capture()
        if value {
            if index != 0 { strips[0].restore(settings, gain: source.gainDB) }
        } else {
            for strip in strips.dropFirst() { strip.restore(settings, gain: source.gainDB) }
        }
        linked = value
    }

    @inline(__always)
    private func applyLFELowPassIfNeeded(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        let mask = lfeMaskRT.load(ordering: .acquiring)
        guard mask != 0 else { return }
        let resetBits = lfeResetMaskRT.exchange(0, ordering: .acquiringAndReleasing)
        let b0 = lfeCoeffs[0], b1 = lfeCoeffs[1], b2 = lfeCoeffs[2]
        let a1 = lfeCoeffs[3], a2 = lfeCoeffs[4]
        let limit = min(channels.count, strips.count)
        for c in 0..<limit {
            let bit: UInt32 = 1 << UInt32(c)
            if (resetBits & bit) != 0 {
                lfeStates[c] = .zero
            }
            guard (mask & bit) != 0 else { continue }
            let buf = channels[c]
            var st = lfeStates[c]
            for f in 0..<frameCount {
                let x = Double(buf[f])
                let y1 = b0 * x + st[0]
                st[0] = b1 * x - a1 * y1 + st[1]
                st[1] = b2 * x - a2 * y1
                let y2 = b0 * y1 + st[2]
                st[2] = b1 * y1 - a1 * y2 + st[3]
                st[3] = b2 * y1 - a2 * y2
                buf[f] = Float(y2)
            }
            lfeStates[c] = st
        }
    }

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, let base = channels.baseAddress, channels.count <= strips.count else { return }
        applyLFELowPassIfNeeded(channels: channels, frameCount: frameCount)
        let isLinked = linkedRT.load(ordering: .acquiring)
        if bypassedRT.load(ordering: .acquiring) {
            if isLinked {
                strips[0].eq.spectrumTap.pushChannels(channels, count: frameCount)
            } else {
                for i in 0..<min(channels.count, strips.count) {
                    strips[i].eq.spectrumTap.pushChannels(
                        UnsafeBufferPointer(start: base.advanced(by: i), count: 1),
                        count: frameCount
                    )
                }
            }
            return
        }
        if isLinked {
            strips[0].process(channels, frameCount)
        } else {
            for i in 0..<min(channels.count, strips.count) {
                strips[i].process(UnsafeBufferPointer(start: base.advanced(by: i), count: 1), frameCount)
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
        var state = MicrophoneState(masterBypassed: bypassed, modules: strips[0].capture())
        if !linked { state.independent = strips.dropFirst().map { $0.capture() } }
        state.gainsDB = strips.prefix(linked ? 1 : strips.count).map(\.gainDB)
        return state
    }

    public func applyState(_ state: MicrophoneState?) {
        let gains = state?.gainsDB ?? []
        strips[0].restore(state?.modules ?? [], gain: gains.first ?? 0)
        if let extra = state?.independent {
            for (i, strip) in strips.dropFirst().enumerated() {
                strip.restore(extra.indices.contains(i) ? extra[i] : state?.modules ?? [],
                              gain: gains.indices.contains(i+1) ? gains[i+1] : 0)
            }
        }
        linked = state?.independent == nil
        bypassed = state?.masterBypassed ?? false
    }
}
