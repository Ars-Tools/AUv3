//
//  EffectProtocol.swift
//  AUv3.Effector — Shared Real-Time AUv3 Signal-Path Injection, `@PipeBuilder` Stage & Parameter Core
//

@_exported import ASP
import AudioToolbox
import Auxiliary
import CoreAudio
import CoreMedia
import DSP
package import EffectorKernels
import FSP
import Foundation
@_exported import Signal
import Style

extension ASP.AUParameterSlot: @retroactive Style.ParameterSlot {}

// MARK: - Package-Internal Unnormalized Biquad Conversion (`MUTE.FSP` -> `EffectorKernels`)

@inline(__always)
package func makeKernelBiquad(_ section: Model.Biquad, canonicalFlat: Bool = true) -> efx_biquad_coeff_t {
    if canonicalFlat && section.b == section.a {
        return efx_biquad_coeff_t(b0: 1.0, b1: 0.0, b2: 0.0, a0: 1.0, a1: 0.0, a2: 0.0)
    }
    let a0 = section.a.x != 0.0 ? section.a.x : 1.0
    return efx_biquad_coeff_t(
        b0: section.b.x,
        b1: section.b.y,
        b2: section.b.z,
        a0: a0,
        a1: section.a.y,
        a2: section.a.z
    )
}

@inline(__always)
package func identityKernelBiquad() -> efx_biquad_coeff_t {
    efx_biquad_coeff_t(b0: 1.0, b1: 0.0, b2: 0.0, a0: 1.0, a1: 0.0, a2: 0.0)
}

// MARK: - MIDI-Agnostic Parameter Descriptor & Source Binding

public struct ParameterDescriptor: Sendable, Identifiable, Equatable {
    public let id: String
    public let name: String
    public let unit: AudioUnitParameterUnit
    public let unitLabel: String
    public let range: ClosedRange<Double>
    public let defaultValue: Double
    public let mapping: ValueMapping
    public let valueStrings: [String]

    public init(
        id: String,
        name: String,
        unit: AudioUnitParameterUnit = .generic,
        unitLabel: String = "",
        range: ClosedRange<Double>,
        defaultValue: Double,
        mapping: ValueMapping? = nil,
        valueStrings: [String] = []
    ) {
        self.id = id
        self.name = name
        self.unit = unit
        self.unitLabel = unitLabel
        self.range = range
        self.defaultValue = defaultValue
        self.mapping = mapping ?? .linear(range)
        self.valueStrings = valueStrings
    }

    public func clamp(_ raw: Double) -> Double {
        max(range.lowerBound, min(range.upperBound, raw))
    }

    public func format(_ value: Double) -> String {
        if !valueStrings.isEmpty {
            let idx = max(0, min(valueStrings.count - 1, Int(value.rounded())))
            return valueStrings[idx]
        }
        switch unit {
        case .hertz:
            return value >= 1_000.0
                ? String(format: "%.2f kHz", value * 0.001)
                : String(format: "%.0f Hz", value)
        case .decibels:
            return String(format: "%+.1f dB", value)
        case .milliseconds:
            return String(format: "%.1f ms", value)
        case .seconds:
            return String(format: "%.2f s", value)
        case .percent:
            return String(format: "%.0f %%", value)
        case .ratio:
            return String(format: "%.1f : 1", value)
        default:
            return unitLabel.isEmpty
                ? String(format: "%.2f", value)
                : String(format: "%.2f %@", value, unitLabel)
        }
    }
}

// MARK: - Swift-Layer Real-Time AUv3 Insert Effect Protocol (1..N Channels)

public protocol EffectProcessor: AnyObject, Sendable {
    var effectID: String { get }
    var effectName: String { get }
    var isBypassed: Bool { get set }

    var parameterDescriptors: [ParameterDescriptor] { get }
    func parameterValue(for id: String) -> Double
    func setParameterValue(_ value: Double, for id: String)

    /// Pre-allocate all filter states, delay lines, and scratch buffers off the audio thread.
    func prepare(sampleRate: Double, maxChannels: Int, maxFrames: Int)

    /// Clear filter & delay histories without reallocating.
    func reset()

    /// Lock-free, zero-allocation in-place multi-channel audio render entry point (`1..N` channels).
    func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int)
}

public extension EffectProcessor {
    /// Convenience 2-channel stereo in-place injection for instrument render callbacks.
    @inlinable
    func processStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard !isBypassed, frameCount > 0 else { return }
        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: 2) { ptrs in
            ptrs[0] = left
            ptrs[1] = right
            process(channels: UnsafeBufferPointer(ptrs), frameCount: frameCount)
        }
    }

    /// Direct in-place `AudioBufferList` injection inside `AUAudioUnit.internalRenderBlock` (mono, stereo, or arbitrary N-channel surround).
    @inlinable
    func process(audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard !isBypassed, frameCount > 0 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let maxCh = abl.count
        guard maxCh > 0 else { return }

        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: maxCh) { ptrs in
            var validCount = 0
            for i in 0..<maxCh {
                let buf = abl[i]
                if buf.mNumberChannels == 1,
                   let data = buf.mData?.assumingMemoryBound(to: Float.self) {
                    ptrs[validCount] = data
                    validCount += 1
                }
            }
            if validCount > 0 {
                let slice = UnsafeBufferPointer(start: ptrs.baseAddress, count: validCount)
                process(channels: slice, frameCount: frameCount)
            }
        }
    }

    /// Build an `AUParameterGroup` so host DAWs / AUv3 parameter trees can expose & automate any effector.
    func makeAUParameterGroup(
        identifier: String? = nil,
        name: String? = nil,
        baseAddress: AUParameterAddress
    ) -> AUParameterGroup {
        let flags: AudioUnitParameterOptions = [.flag_IsReadable, .flag_IsWritable, .flag_CanRamp]
        var nodes: [AUParameterNode] = []
        nodes.reserveCapacity(parameterDescriptors.count + 1)

        let bypassParam = AUParameterTree.createParameter(
            withIdentifier: "bypass",
            name: "Bypass",
            address: baseAddress,
            min: 0.0,
            max: 1.0,
            unit: .boolean,
            unitName: nil,
            flags: flags,
            valueStrings: nil,
            dependentParameters: nil
        )
        bypassParam.value = isBypassed ? 1.0 : 0.0
        nodes.append(bypassParam)

        for (offset, desc) in parameterDescriptors.enumerated() {
            let safeParamID = desc.id.replacingOccurrences(of: ".", with: "_")
            let p = AUParameterTree.createParameter(
                withIdentifier: safeParamID,
                name: desc.name,
                address: baseAddress + AUParameterAddress(offset + 1),
                min: AUValue(desc.range.lowerBound),
                max: AUValue(desc.range.upperBound),
                unit: desc.unit,
                unitName: desc.unitLabel.isEmpty ? nil : desc.unitLabel,
                flags: flags,
                valueStrings: desc.valueStrings.isEmpty ? nil : desc.valueStrings,
                dependentParameters: nil
            )
            p.value = AUValue(parameterValue(for: desc.id))
            nodes.append(p)
        }

        let safeGroupID = (identifier ?? effectID).replacingOccurrences(of: ".", with: "_")
        return AUParameterTree.createGroup(
            withIdentifier: safeGroupID,
            name: name ?? effectName,
            children: nodes
        )
    }

    /// Route an incoming AUParameter value change (from `implementorValueObserver` or render event) to this effector.
    @discardableResult
    func handleAUParameter(address: AUParameterAddress, value: AUValue, baseAddress: AUParameterAddress) -> Bool {
        guard address >= baseAddress else { return false }
        let rel = Int(address - baseAddress)
        if rel == 0 {
            isBypassed = value >= 0.5
            return true
        }
        let paramIdx = rel - 1
        guard parameterDescriptors.indices.contains(paramIdx) else { return false }
        setParameterValue(Double(value), for: parameterDescriptors[paramIdx].id)
        return true
    }

    /// Assign any arbitrary external parameter source (`MUCE.Signal<Double>`, `AUParameter`, macro, LFO, or envelope) without MIDI coupling.
    @discardableResult
    func assign<S: Signal>(
        source: S,
        to parameterID: String
    ) -> any CancellableToken where S.Element == Double {
        source.sink { [weak self] newValue in
            self?.setParameterValue(newValue, for: parameterID)
        }
    }

    /// Compose this effector directly onto any `MUTE.DSP.Stream`.
    func stream<S: DSP.Stream>(from source: S) -> Inject.StatefulNe<S> {
        source.injecting(self)
    }

    /// Wrap this effector as a `MUTE.DSP.PipeStage` (`AnyStream<Element> -> AnyStream<Element>`) for `@PipeBuilder` `Pipe` chains.
    func pipeStage<Element: RealElement>(as _: Element.Type = Float32.self) -> EffectStage<Element> {
        EffectStage(as: Element.self, self)
    }
}

// MARK: - Declarative `@PipeBuilder` Stage & `MUTE.DSP.Stream` Injection

/// First-class `MUTE.DSP.PipeStage` wrapper enabling declarative `@PipeBuilder` `Pipe` chains of any `AUv3` effector
/// without nested generic type explosion (`Pipe(AnyStream(DSP.input(Float32.self, count: 2))) { EffectStage(eq); EffectStage(comp) }`).
public struct EffectStage<Element: RealElement>: DSP.PipeStage {
    public typealias Input = AnyStream<Element>
    public typealias Output = AnyStream<Element>
    private let injectClosure: @Sendable (AnyStream<Element>) -> AnyStream<Element>

    public init<E: EffectProcessor>(as _: Element.Type = Element.self, _ effector: E) {
        self.injectClosure = { AnyStream($0.injecting(effector)) }
    }

    public init<E: EffectProcessor>(as _: Element.Type = Element.self, _ makeEffector: @escaping @Sendable () -> E) {
        self.injectClosure = { AnyStream($0.injecting(makeEffector)) }
    }

    public init<E: EffectProcessor>(_ effector: E) where Element == Float32 {
        self.injectClosure = { AnyStream($0.injecting(effector)) }
    }

    public init<E: EffectProcessor>(_ makeEffector: @escaping @Sendable () -> E) where Element == Float32 {
        self.injectClosure = { AnyStream($0.injecting(makeEffector)) }
    }

    public func apply(to input: AnyStream<Element>) -> AnyStream<Element> {
        injectClosure(input)
    }
}

@inline(__always)
package func alignEffectorWorkspace64(_ bytes: Int) -> Int {
    (max(0, bytes) + 63) & ~63
}

package extension DSP.Stream {
    /// Internal zero-copy stage injection for an already-prepared `EffectProcessor` (used by `EffectChain` & `MicrophoneStrip`).
    func injectingPrepared(_ fx: any EffectProcessor, preparedCapacity: Int) -> Inject.StatefulNe<Self> {
        let safeCap = max(1, preparedCapacity)
        return DSP.inject(self, makeKernelStage: { _, capacity, channelCount in
            let safeCh = max(1, channelCount)
            let chunkCap = max(1, min(safeCap, capacity))
            let ptrBytes = alignEffectorWorkspace64(safeCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            let isFloat32 = (Element.self == Float32.self)
            let sampleBytes = isFloat32 ? 0 : alignEffectorWorkspace64(safeCh * chunkCap * MemoryLayout<Float>.stride)
            let totalWorkspace = ptrBytes + sampleBytes

            let proc: @Sendable (RenderContext<Element>, PlanarMutableBuffer<Element>) -> Void = { ctx, out in
                if ctx.flags.contains(.reset) || ctx.flags.contains(.bypassed) {
                    fx.reset()
                    if ctx.flags.contains(.bypassed) { return }
                }
                let totalFrames = min(ctx.frameCount, out.frameCount)
                let chCount = min(channelCount, out.channelCount)
                guard totalFrames > 0, chCount > 0, let ws = ctx.workspace else { return }

                let ptrTable = ws.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)

                if isFloat32 {
                    var offset = 0
                    while offset < totalFrames {
                        let chunk = min(chunkCap, totalFrames - offset)
                        for ch in 0..<chCount {
                            ptrTable[ch] = UnsafeMutableRawPointer(out.channelPointer(ch).advanced(by: offset))
                                .assumingMemoryBound(to: Float.self)
                        }
                        fx.process(
                            channels: UnsafeBufferPointer(start: ptrTable, count: chCount),
                            frameCount: chunk
                        )
                        offset += chunk
                    }
                } else {
                    let f32Base = ws.advanced(by: ptrBytes).assumingMemoryBound(to: Float32.self)
                    var offset = 0
                    while offset < totalFrames {
                        let chunk = min(chunkCap, totalFrames - offset)
                        for ch in 0..<chCount {
                            let dst32 = f32Base.advanced(by: ch * chunkCap)
                            ptrTable[ch] = dst32
                            Element.Copy(
                                x: UnsafePointer(out.channelPointer(ch).advanced(by: offset)),
                                inc: 1,
                                y: dst32,
                                inc: 1,
                                length: chunk
                            )
                        }
                        fx.process(
                            channels: UnsafeBufferPointer(start: ptrTable, count: chCount),
                            frameCount: chunk
                        )
                        for ch in 0..<chCount {
                            let src32 = f32Base.advanced(by: ch * chunkCap)
                            Element.Copy(
                                x: UnsafePointer(src32),
                                inc: 1,
                                y: out.channelPointer(ch).advanced(by: offset),
                                inc: 1,
                                length: chunk
                            )
                        }
                        offset += chunk
                    }
                }
            }
            return (workspaceByteCount: totalWorkspace, process: proc)
        })
    }
}

public extension DSP.Stream {
    /// Inject an isolated per-`Kernel` `EffectProcessor` stage into a `MUTE.DSP.Stream` (`Float32` zero-copy or `Float64` `AltVec` scratch).
    func injecting<E: EffectProcessor>(
        _ makeEffector: @escaping @Sendable () -> E
    ) -> Inject.StatefulNe<Self> {
        DSP.inject(self, makeKernelStage: { sampleRate, capacity, channelCount in
            let safeCh = max(1, channelCount)
            let safeCap = max(1, capacity)
            let fx = makeEffector()
            fx.prepare(sampleRate: sampleRate, maxChannels: safeCh, maxFrames: safeCap)

            let ptrBytes = alignEffectorWorkspace64(safeCh * MemoryLayout<UnsafeMutablePointer<Float>>.stride)
            let isFloat32 = (Element.self == Float32.self)
            let sampleBytes = isFloat32 ? 0 : alignEffectorWorkspace64(safeCh * safeCap * MemoryLayout<Float>.stride)
            let totalWorkspace = ptrBytes + sampleBytes

            let proc: @Sendable (RenderContext<Element>, PlanarMutableBuffer<Element>) -> Void = { ctx, out in
                if ctx.flags.contains(.reset) || ctx.flags.contains(.bypassed) {
                    fx.reset()
                    if ctx.flags.contains(.bypassed) { return }
                }
                let totalFrames = min(ctx.frameCount, out.frameCount)
                let chCount = min(channelCount, out.channelCount)
                guard totalFrames > 0, chCount > 0, let ws = ctx.workspace else { return }

                let ptrTable = ws.assumingMemoryBound(to: UnsafeMutablePointer<Float>.self)

                if isFloat32 {
                    var offset = 0
                    while offset < totalFrames {
                        let chunk = min(safeCap, totalFrames - offset)
                        for ch in 0..<chCount {
                            ptrTable[ch] = UnsafeMutableRawPointer(out.channelPointer(ch).advanced(by: offset))
                                .assumingMemoryBound(to: Float.self)
                        }
                        fx.process(
                            channels: UnsafeBufferPointer(start: ptrTable, count: chCount),
                            frameCount: chunk
                        )
                        offset += chunk
                    }
                } else {
                    let f32Base = ws.advanced(by: ptrBytes).assumingMemoryBound(to: Float32.self)
                    var offset = 0
                    while offset < totalFrames {
                        let chunk = min(safeCap, totalFrames - offset)
                        for ch in 0..<chCount {
                            let dst32 = f32Base.advanced(by: ch * safeCap)
                            ptrTable[ch] = dst32
                            Element.Copy(
                                x: UnsafePointer(out.channelPointer(ch).advanced(by: offset)),
                                inc: 1,
                                y: dst32,
                                inc: 1,
                                length: chunk
                            )
                        }
                        fx.process(
                            channels: UnsafeBufferPointer(start: ptrTable, count: chCount),
                            frameCount: chunk
                        )
                        for ch in 0..<chCount {
                            let src32 = f32Base.advanced(by: ch * safeCap)
                            Element.Copy(
                                x: UnsafePointer(src32),
                                inc: 1,
                                y: out.channelPointer(ch).advanced(by: offset),
                                inc: 1,
                                length: chunk
                            )
                        }
                        offset += chunk
                    }
                }
            }
            return (workspaceByteCount: totalWorkspace, process: proc)
        })
    }

    /// Inject an existing `EffectProcessor` instance into a `MUTE.DSP.Stream`.
    func injecting<E: EffectProcessor>(_ effector: E) -> Inject.StatefulNe<Self> {
        injecting { effector }
    }
}
