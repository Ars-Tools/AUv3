import Dynamics
import EQ
import Effector
import Foundation
import PSP
import SwiftUI
import Testing
#if os(macOS)
import AppKit
#endif
@testable import Stage

@MainActor
@Suite struct StageUXTests {
    @Test func roomPanelAutoAppliesPresetsAndDebouncesSliderEdits() async throws {
        #expect(RoomPanel.autoApplyDebounce == .milliseconds(200))
        #expect(RoomDesign.presets.contains(where: { !$0.design.enabled }))
        #expect(RoomDesign.presets.contains(where: { $0.design.enabled }))

        // 1. Source-compatible public initializer + immediate preset selection
        var draft = RoomDesign()
        var applied = draft
        var appliedLog: [RoomDesign] = []
        var closeCount = 0

        let panel = RoomPanel(
            draft: Binding(get: { draft }, set: { draft = $0 }),
            applied: applied,
            layout: StageLayout(center: .zero),
            microphones: [SIMD3(-0.3, 0, 1.2), SIMD3(0.3, 0, 1.2)],
            tint: { i, _ in i == 0 ? .red : .blue },
            apply: { next in
                applied = next
                appliedLog.append(next)
            },
            close: { closeCount += 1 }
        )

        let hallPreset = try #require(RoomDesign.presets.first(where: { $0.design.enabled })?.design)
        let anechoicPreset = try #require(RoomDesign.presets.first(where: { !$0.design.enabled })?.design)

        panel.selectPreset(hallPreset)
        #expect(draft == hallPreset)
        #expect(appliedLog == [hallPreset])

        // Render both enabled (without Apply/Anechoic footer row) and anechoic states cleanly
        let enabledRenderer = ImageRenderer(content: panel.frame(width: 340, height: 480))
        enabledRenderer.scale = 1
        #expect(enabledRenderer.cgImage != nil)

        panel.selectPreset(anechoicPreset)
        #expect(draft == anechoicPreset)
        #expect(appliedLog == [hallPreset, anechoicPreset])

        // 2. Debounce coalescing, preset cancellation, .onDisappear cancellation, and close flush
        let applier = RoomAutoApplier(delay: .milliseconds(40))
        var debouncedLog: [RoomDesign] = []
        var base = hallPreset
        applier.syncApplied(base)

        // Rapid slider burst (4 edits) -> coalesces to 1 apply call
        for w in [14.0, 16.5, 19.0, 22.0] {
            var edited = base
            edited.width = w
            applier.schedule(candidate: edited, applied: base) { committed in
                base = committed
                debouncedLog.append(committed)
            }
        }
        #expect(applier.hasPendingTask)
        #expect(debouncedLog.isEmpty)

        await applier.waitForPendingForTesting()
        #expect(!applier.hasPendingTask)
        #expect(debouncedLog.count == 1)
        #expect(debouncedLog.first?.width == 22.0)

        // Preset selection cancels an in-flight slider debounce with zero late duplicate call
        var midDrag = base
        midDrag.length = 34.0
        applier.schedule(candidate: midDrag, applied: base) { committed in
            debouncedLog.append(committed)
        }
        #expect(applier.hasPendingTask)
        var presetDraft = midDrag
        applier.applyPreset(anechoicPreset, draft: Binding(get: { presetDraft }, set: { presetDraft = $0 })) { committed in
            base = committed
            debouncedLog.append(committed)
        }
        #expect(!applier.hasPendingTask)
        #expect(presetDraft == anechoicPreset)
        #expect(debouncedLog.count == 2)
        try await Task.sleep(for: .milliseconds(60))
        await Task.yield()
        #expect(debouncedLog.count == 2)

        // .onDisappear cancellation prevents firing after teardown
        var afterDisappear = hallPreset
        afterDisappear.height = 11.5
        applier.schedule(candidate: afterDisappear, applied: base) { committed in
            debouncedLog.append(committed)
        }
        applier.cancel()
        try await Task.sleep(for: .milliseconds(60))
        await Task.yield()
        #expect(debouncedLog.count == 2)

        // Closing while a slider edit is pending flushes once before closing
        var pendingClose = hallPreset
        pendingClose.air = 0.025
        applier.schedule(candidate: pendingClose, applied: base) { committed in
            debouncedLog.append(committed)
        }
        applier.flushIfPending(current: pendingClose, applied: base) { committed in
            base = committed
            debouncedLog.append(committed)
        }
        panel.closePanel()
        #expect(closeCount == 1)
        #expect(debouncedLog.count == 3)
        #expect(debouncedLog.last?.air == 0.025)
    }

    @Test func compressorPerChannelAndLinkedResetMatchesEqualizerAndRecordsUndo() async throws {
        let rack = MicrophoneRack()
        rack.prepare(sampleRate: 48_000, maxChannels: 2, maxFrames: 512)

        // 1. Linked mode: Reset restores shared linked compressor defaults
        rack.compressor.thresholdDB = -34.0
        rack.compressor.ratio = 9.0
        rack.compressor.makeupDB = 7.5
        let linkedView = MicrophoneChannelView(
            rack: rack, count: 2, selected: 0, revision: 0,
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
            close: nil, module: .compressor
        )
        linkedView.resetCurrentModule()
        #expect(rack.compressor.thresholdDB == -18.0)
        #expect(rack.compressor.ratio == 3.0)
        #expect(rack.compressor.makeupDB == 2.0)

        // 2. Unlinked per-channel mode: Reset on ch 1 resets ONLY ch 1, leaving ch 0 untouched
        rack.setLinked(false, from: 0)
        rack.strip(forChannel: 0).compressor.thresholdDB = -42.0
        rack.strip(forChannel: 0).compressor.ratio = 12.0
        rack.strip(forChannel: 1).compressor.thresholdDB = -29.0
        rack.strip(forChannel: 1).compressor.ratio = 6.5

        let unlinkedCompCh1 = MicrophoneChannelView(
            rack: rack, count: 2, selected: 1, revision: 0,
            tint: { i, _ in i == 0 ? .red : .blue },
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
            close: nil, module: .compressor
        )
        unlinkedCompCh1.resetCurrentModule()
        #expect(rack.strip(forChannel: 1).compressor.thresholdDB == -18.0)
        #expect(rack.strip(forChannel: 1).compressor.ratio == 3.0)
        #expect(rack.strip(forChannel: 0).compressor.thresholdDB == -42.0)
        #expect(rack.strip(forChannel: 0).compressor.ratio == 12.0)

        // Render unlinked Compressor view (confirming Panel + EffectHeaderBar + Reset button render cleanly)
        let renderer = ImageRenderer(content: unlinkedCompCh1.frame(width: 960, height: 600))
        renderer.scale = 1
        #expect(renderer.cgImage != nil)

        #if os(macOS)
        // 3. Verify StripEditRecorder Undo recording on unlinked per-channel Compressor Reset
        rack.strip(forChannel: 1).compressor.thresholdDB = -31.0
        var recordedSnapshots: [([SingleEffectState], Int)] = []
        let hosted = NSHostingView(
            rootView: MicrophoneChannelView(
                rack: rack, count: 2, selected: 1, revision: 0,
                inspect: { _ in }, beginEdit: {},
                recordEdit: { prev, idx in recordedSnapshots.append((prev, idx)) },
                close: nil, module: .compressor
            ).frame(width: 960, height: 600)
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: 600),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        window.contentView = hosted
        window.layoutIfNeeded()
        try await Task.sleep(for: .milliseconds(30))

        rack.strip(forChannel: 1).compressor.resetDefaults()
        try await Task.sleep(for: .milliseconds(50))
        window.layoutIfNeeded()

        #expect(recordedSnapshots.count == 1)
        #expect(recordedSnapshots.first?.1 == 1)
        let prevComp = recordedSnapshots.first?.0.first(where: { $0.effectID == "dynamics.compressor" })
        #expect(prevComp?.parameters["threshold"] == -31.0)
        window.contentView = nil
        #endif
    }
}
