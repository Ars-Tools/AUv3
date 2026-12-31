//
//  EffectChain.swift
//  AUv3.Effector — Lock-Free `MUTE.DSP.Kernel` Multi-Slot Insert Effect Chain & Header Controls
//

import AudioToolbox
import Auxiliary
import Controls
import CoreAudio
import DSP
import Foundation
import Observation
import Panels
import Style
import SwiftUI
import Synchronization

/// Immutable compiled `MUTE.DSP.Kernel<Float32>` + `DSP.Workspace` topology swapped lock-free onto RT.
private final class CompiledChainTopology: @unchecked Sendable {
    let kernelsByChannelCount: [DSP.Kernel<Float32>]
    let workspace: DSP.Workspace
    let chunkCapacity: Int

    init(effects: [any EffectProcessor], sampleRate: Double, maxChannels: Int, maxFrames: Int) {
        let safeSR = max(8_000.0, sampleRate)
        let safeCh = max(1, maxChannels)
        let safeCap = max(64, maxFrames)
        self.chunkCapacity = safeCap

        if effects.isEmpty {
            self.kernelsByChannelCount = []
            self.workspace = DSP.Workspace(byteCount: 0)
            return
        }

        var built: [DSP.Kernel<Float32>] = []
        built.reserveCapacity(safeCh)
        var maxWS = 0

        for ch in 1...safeCh {
            var stream = AnyStream(DSP.input(Float32.self, count: ch))
            for fx in effects {
                stream = AnyStream(stream.injectingPrepared(fx, preparedCapacity: safeCap))
            }
            if let k = try? stream(sampleRate: safeSR, capacity: safeCap) {
                maxWS = max(maxWS, k.workspaceByteCount)
                built.append(k)
            }
        }

        self.kernelsByChannelCount = built
        self.workspace = DSP.Workspace(byteCount: maxWS)
    }
}

/// Ordered multi-slot insert chain backed by lock-free `MUTE.DSP.Kernel<Float32>` + `MUCE.Auxiliary.ScalarMailbox`.
/// Structural edits (`prepare`, `append`, `setEffects`) compile off-RT and swap atomically with zero dry dropouts.
@Observable
public final class EffectChain: @unchecked Sendable {
    public var isBypassed: Bool = false {
        didSet { bypassMailbox.write(isBypassed) }
    }

    public private(set) var effects: [any EffectProcessor] = []

    @ObservationIgnored private let bypassMailbox = ScalarMailbox<Bool>(false)
    @ObservationIgnored private let topologyMailbox = ScalarMailbox<UInt>(0)
    @ObservationIgnored private let controlLock = Mutex<[CompiledChainTopology]>([])
    @ObservationIgnored private let desiredResetEpoch = Atomic<UInt64>(0)
    @ObservationIgnored private var appliedResetEpoch: UInt64 = 0
    @ObservationIgnored private var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 2
    @ObservationIgnored private var maxFrames: Int = 1024

    public init(effects: [any EffectProcessor] = []) {
        self.effects = effects
        for fx in effects {
            fx.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        }
        publishTopology(effects: effects)
    }

    deinit {
        let raw = topologyMailbox.read()
        if raw != 0, let ptr = UnsafeMutableRawPointer(bitPattern: raw) {
            Unmanaged<CompiledChainTopology>.fromOpaque(ptr).release()
        }
    }

    private func publishTopology(effects snapshotEffects: [any EffectProcessor]) {
        let compiled = CompiledChainTopology(
            effects: snapshotEffects,
            sampleRate: sampleRate,
            maxChannels: maxChannels,
            maxFrames: maxFrames
        )
        let retainedPtr = UInt(bitPattern: Unmanaged.passRetained(compiled).toOpaque())
        controlLock.withLock { retired in
            let prevRaw = topologyMailbox.read()
            topologyMailbox.write(retainedPtr)
            if prevRaw != 0, let ptr = UnsafeMutableRawPointer(bitPattern: prevRaw) {
                let prevObj = Unmanaged<CompiledChainTopology>.fromOpaque(ptr).takeRetainedValue()
                retired.append(prevObj)
                if retired.count > 8 {
                    retired.removeFirst(retired.count - 8)
                }
            }
        }
    }

    public func prepare(sampleRate: Double, maxChannels: Int = 2, maxFrames: Int = 1024) {
        self.sampleRate = max(8_000.0, sampleRate)
        self.maxChannels = max(1, maxChannels)
        self.maxFrames = max(64, maxFrames)
        for fx in effects {
            fx.prepare(sampleRate: self.sampleRate, maxChannels: self.maxChannels, maxFrames: self.maxFrames)
        }
        publishTopology(effects: effects)
    }

    public func reset() {
        _ = desiredResetEpoch.wrappingAdd(1, ordering: .releasing)
    }

    public func append(_ effect: any EffectProcessor) {
        effect.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        effects.append(effect)
        publishTopology(effects: effects)
    }

    public func setEffects(_ newEffects: [any EffectProcessor]) {
        for fx in newEffects {
            fx.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        }
        effects = newEffects
        publishTopology(effects: newEffects)
    }

    /// Compose the chain's current effects onto any `MUTE.DSP.Stream`.
    public func stream<S: DSP.Stream>(from source: S) -> AnyStream<S.Element> {
        var acc = AnyStream(source)
        for fx in effects {
            acc = AnyStream(acc.injecting(fx))
        }
        return acc
    }

    /// Wait-free real-time audio thread processing (`1..N` channels): zero locks, zero ARC, zero dry dropouts.
    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassMailbox.read(), frameCount > 0, let base = channels.baseAddress, !channels.isEmpty else { return }
        let raw = topologyMailbox.read()
        guard raw != 0, let ptr = UnsafeMutableRawPointer(bitPattern: raw) else { return }

        let topo = Unmanaged<CompiledChainTopology>.fromOpaque(ptr).takeUnretainedValue()
        guard !topo.kernelsByChannelCount.isEmpty else { return }

        let chCount = min(channels.count, topo.kernelsByChannelCount.count)
        let kernel = topo.kernelsByChannelCount[chCount - 1]

        let reqEpoch = desiredResetEpoch.load(ordering: .acquiring)
        var flags: RenderFlags = []
        if reqEpoch != appliedResetEpoch {
            appliedResetEpoch = reqEpoch
            flags.insert(.reset)
        }

        var offset = 0
        while offset < frameCount {
            let chunk = min(topo.chunkCapacity, frameCount - offset)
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
                flags: flags,
                inputs: inPlanes,
                workspace: topo.workspace,
                into: outPlanes
            )
            flags.remove(.reset)
            offset += chunk
        }
    }

    public func processStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard !bypassMailbox.read(), frameCount > 0 else { return }
        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: 2) { ptrs in
            ptrs[0] = left
            ptrs[1] = right
            process(channels: UnsafeBufferPointer(ptrs), frameCount: frameCount)
        }
    }

    public func process(audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard !bypassMailbox.read(), frameCount > 0 else { return }
        let abl = UnsafeMutableAudioBufferListPointer(audioBufferList)
        let maxCh = abl.count
        guard maxCh > 0 else { return }
        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: maxCh) { ptrs in
            var valid = 0
            for i in 0..<maxCh {
                let buf = abl[i]
                if buf.mNumberChannels == 1, let data = buf.mData?.assumingMemoryBound(to: Float.self) {
                    ptrs[valid] = data
                    valid += 1
                }
            }
            if valid > 0 {
                process(channels: UnsafeBufferPointer(start: ptrs.baseAddress, count: valid), frameCount: frameCount)
            }
        }
    }
}

// MARK: - Reusable Theme-Adaptive Effector Module Header Bar

public struct EffectHeaderBar: View {
    public let title: String
    @Binding public var isBypassed: Bool
    public var accent: Color?
    public var accentRole: AccentRole
    public var onReset: (() -> Void)?

    @Environment(\.instrumentTheme) private var theme

    public init(
        title: String,
        isBypassed: Binding<Bool>,
        accent: Color? = nil,
        accentRole: AccentRole = .primary,
        onReset: (() -> Void)? = nil
    ) {
        self.title = title
        self._isBypassed = isBypassed
        self.accent = accent
        self.accentRole = accentRole
        self.onReset = onReset
    }

    public var body: some View {
        let s = theme.surface
        let activeColor = accent ?? s.color(for: accentRole)
        HStack(spacing: 8) {
            TabButton(
                title: isBypassed ? "Bypassed" : "Active",
                isSelected: !isBypassed,
                accent: accent,
                accentRole: accentRole
            ) {
                isBypassed.toggle()
            }

            Text(title.uppercased())
                .font(.system(size: 10, weight: .bold, design: s.headerFontDesign))
                .tracking(1.2)
                .foregroundStyle(isBypassed ? s.secondaryText : activeColor)
                .lineLimit(1)

            Spacer(minLength: 4)

            if let onReset {
                PushButton("Reset", icon: "arrow.counterclockwise", accent: accent, accentRole: accentRole) {
                    onReset()
                }
            }
        }
    }
}
