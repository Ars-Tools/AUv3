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

    public init(sampleRate: Double = 48_000) {
        strips = (0..<RoomTransfer.maxReceivers).map { _ in MicrophoneStrip(rate: sampleRate) }
    }

    public func prepare(sampleRate: Double, maxChannels: Int = 2, maxFrames: Int = 4096) {
        for (i, strip) in strips.enumerated() {
            strip.prepare(sampleRate, i == 0 ? maxChannels : 1, maxFrames)
        }
    }

    public func reset() {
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

    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard frameCount > 0, let base = channels.baseAddress, channels.count <= strips.count else { return }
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
        guard let (fx, base) = resolve(address) else { return false }
        return fx.handleAUParameter(address: address, value: value, baseAddress: base)
    }

    public func provideAUParameterValue(address: AUParameterAddress) -> AUValue? {
        guard let (fx, base) = resolve(address) else { return nil }
        if address == base { return fx.isBypassed ? 1 : 0 }
        let i = Int(address - base) - 1
        let descs = fx.parameterDescriptors
        guard descs.indices.contains(i) else { return nil }
        return AUValue(fx.parameterValue(for: descs[i].id))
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
