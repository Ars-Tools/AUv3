//
//  EffectProtocol.swift
//  AUv3.Effector — Shared Real-Time AUv3 Signal-Path Injection & Arbitrary Parameter Assignment Core
//

@_exported import ASP
import AudioToolbox
import CoreAudio
import CoreMedia
import DSP
import Foundation
@_exported import Signal
import Style

extension ASP.AUParameterSlot: @retroactive Style.ParameterSlot {}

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

    /// Pre-allocate all `vDSP_biquadmD` setups, delay lines, and scratch buffers off the audio thread.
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
}

// MARK: - `MUTE.DSP.Stream` Bridge Injection

public extension DSP.Stream {
    /// Inject an `EffectProcessor` inline into a `MUTE.DSP.Stream` double-precision audio graph.
    func injecting(_ effector: some EffectProcessor, maxFrames: Int = 4096) -> some DSP.Stream {
        let chCount = self.count
        return DSP.inject(self) { [effector] _, length, target, stride in
            guard !effector.isBypassed, length > 0, chCount > 0 else { return }
            withUnsafeTemporaryAllocation(of: Float.self, capacity: chCount * length) { f32Buf in
                guard let base = f32Buf.baseAddress else { return }
                withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: chCount) { ptrs in
                    for ch in 0..<chCount {
                        let src64 = UnsafePointer(target.advanced(by: ch * stride))
                        let dst32 = base.advanced(by: ch * length)
                        for i in 0..<length {
                            dst32[i] = Float(src64[i])
                        }
                        ptrs[ch] = dst32
                    }
                    effector.process(channels: UnsafeBufferPointer(ptrs), frameCount: length)
                    for ch in 0..<chCount {
                        let src32 = base.advanced(by: ch * length)
                        let dst64 = target.advanced(by: ch * stride)
                        for i in 0..<length {
                            dst64[i] = Float64(src32[i])
                        }
                    }
                }
            }
        }
    }
}
