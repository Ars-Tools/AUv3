//
//  EffectChain.swift
//  AUv3.Effector — Real-Time Multi-Slot Insert Effect Chain & Theme-Adaptive Header Controls
//

import Accelerate
import AudioToolbox
import Controls
import CoreAudio
import Foundation
import Observation
import Panels
import Style
import SwiftUI
import Synchronization

/// Ordered multi-slot insert chain injectable directly into any Swift `AUAudioUnit` render path.
@Observable
public final class EffectChain: @unchecked Sendable {
    public var isBypassed: Bool = false {
        didSet { bypassAtomic.store(isBypassed, ordering: .releasing) }
    }

    public private(set) var effects: [any EffectProcessor] = []

    @ObservationIgnored private let bypassAtomic = Atomic<Bool>(false)
    @ObservationIgnored private var chainLock = os_unfair_lock_s()
    @ObservationIgnored private var renderSnapshot: [any EffectProcessor] = []
    @ObservationIgnored private var sampleRate: Double = 48_000.0
    @ObservationIgnored private var maxChannels: Int = 2
    @ObservationIgnored private var maxFrames: Int = 1024

    public init(effects: [any EffectProcessor] = []) {
        self.effects = effects
        self.renderSnapshot = effects
    }

    public func prepare(sampleRate: Double, maxChannels: Int = 2, maxFrames: Int = 1024) {
        self.sampleRate = sampleRate
        self.maxChannels = maxChannels
        self.maxFrames = maxFrames
        for fx in effects {
            fx.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        }
        os_unfair_lock_lock(&chainLock)
        renderSnapshot = effects
        os_unfair_lock_unlock(&chainLock)
    }

    public func reset() {
        for fx in effects {
            fx.reset()
        }
    }

    public func append(_ effect: any EffectProcessor) {
        effect.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        effects.append(effect)
        os_unfair_lock_lock(&chainLock)
        renderSnapshot = effects
        os_unfair_lock_unlock(&chainLock)
    }

    public func setEffects(_ newEffects: [any EffectProcessor]) {
        for fx in newEffects {
            fx.prepare(sampleRate: sampleRate, maxChannels: maxChannels, maxFrames: maxFrames)
        }
        effects = newEffects
        os_unfair_lock_lock(&chainLock)
        renderSnapshot = newEffects
        os_unfair_lock_unlock(&chainLock)
    }

    /// Real-time audio thread processing (`1..N` channels). Uses non-blocking `os_unfair_lock_trylock`
    /// so structural chain edits on the UI thread can never stall the audio callback.
    public func process(channels: UnsafeBufferPointer<UnsafeMutablePointer<Float>>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0, !channels.isEmpty else { return }
        guard os_unfair_lock_trylock(&chainLock) else { return }
        let count = renderSnapshot.count
        for i in 0..<count {
            let fx = renderSnapshot[i]
            if !fx.isBypassed {
                fx.process(channels: channels, frameCount: frameCount)
            }
        }
        os_unfair_lock_unlock(&chainLock)
    }

    public func processStereo(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int
    ) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0 else { return }
        withUnsafeTemporaryAllocation(of: UnsafeMutablePointer<Float>.self, capacity: 2) { ptrs in
            ptrs[0] = left
            ptrs[1] = right
            process(channels: UnsafeBufferPointer(ptrs), frameCount: frameCount)
        }
    }

    public func process(audioBufferList: UnsafeMutablePointer<AudioBufferList>, frameCount: Int) {
        guard !bypassAtomic.load(ordering: .acquiring), frameCount > 0 else { return }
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
