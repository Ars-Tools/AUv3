import PSP
import Controls
import Panels
import Style
import SwiftUI

/// Floor-relative geometry for the plan and the 3D stage, in metres.
public struct StageLayout: Equatable, Sendable {
    public let center: SIMD3<Double>
    public let footprints: [CGRect]
    public init(center: SIMD3<Double>, footprints: [CGRect] = []) {
        self.center = center
        self.footprints = footprints
    }
}

/// Configurable room dimension slider bounds [m] for `RoomPanel`.
public struct RoomDimensionLimits: Equatable, Sendable {
    public var width: ClosedRange<Double>
    public var length: ClosedRange<Double>
    public var height: ClosedRange<Double>

    public init(
        width: ClosedRange<Double>,
        length: ClosedRange<Double>,
        height: ClosedRange<Double>
    ) {
        self.width = width
        self.length = length
        self.height = height
    }

    /// Standard recital / concert-hall slider bounds (`5...36 m` W × `5...48 m` L × `2.6...24 m` H).
    public static let standard = RoomDimensionLimits(
        width: 5.0...36.0,
        length: 5.0...48.0,
        height: 2.6...24.0
    )

    /// Extended church & cathedral nave/vault slider bounds (`5...45 m` W × `5...110 m` L × `2.6...45 m` H).
    public static let cathedral = RoomDimensionLimits(
        width: 5.0...45.0,
        length: 5.0...110.0,
        height: 2.6...45.0
    )
}

@MainActor
final class RoomAutoApplier {
    static let defaultDelay: Duration = .milliseconds(200)

    private var task: Task<Void, Never>?
    private var lastDispatched: RoomDesign?
    let delay: Duration

    var hasPendingTask: Bool { task != nil }

    init(delay: Duration = RoomAutoApplier.defaultDelay) {
        self.delay = delay
    }

    func syncApplied(_ applied: RoomDesign) {
        lastDispatched = applied
    }

    func applyPreset(
        _ design: RoomDesign,
        draft: Binding<RoomDesign>,
        apply: (RoomDesign) -> Void
    ) {
        task?.cancel()
        task = nil
        lastDispatched = design
        draft.wrappedValue = design
        apply(design)
    }

    func schedule(
        candidate: RoomDesign,
        applied: RoomDesign,
        apply: @escaping @MainActor (RoomDesign) -> Void
    ) {
        task?.cancel()
        task = nil
        let baseline = lastDispatched ?? applied
        guard candidate != baseline else { return }
        let wait = delay
        task = Task { @MainActor [weak self] in
            try? await Task.sleep(for: wait)
            guard let self, !Task.isCancelled else { return }
            self.task = nil
            let latestBaseline = self.lastDispatched ?? applied
            guard candidate != latestBaseline else { return }
            self.lastDispatched = candidate
            apply(candidate)
        }
    }

    func flushIfPending(
        current: RoomDesign,
        applied: RoomDesign,
        apply: (RoomDesign) -> Void
    ) {
        guard task != nil else { return }
        task?.cancel()
        task = nil
        let baseline = lastDispatched ?? applied
        guard current != baseline else { return }
        lastDispatched = current
        apply(current)
    }

    func cancel() {
        task?.cancel()
        task = nil
    }

    func waitForPendingForTesting() async {
        await task?.value
    }
}

public struct RoomPanel: View {
    public static let autoApplyDebounce: Duration = RoomAutoApplier.defaultDelay

    @Environment(\.instrumentTheme) private var theme
    @Binding private var draft: RoomDesign
    private let applied: RoomDesign
    private let layout: StageLayout
    private let microphones: [SIMD3<Double>]
    private let tint: ((Int, Int) -> Color)?
    public let limits: RoomDimensionLimits
    private let apply: (RoomDesign) -> Void
    private let close: () -> Void
    @State private var autoApplier = RoomAutoApplier()

    public init(draft: Binding<RoomDesign>, applied: RoomDesign, layout: StageLayout,
                microphones: [SIMD3<Double>], tint: ((Int, Int) -> Color)? = nil,
                limits: RoomDimensionLimits = .standard,
                apply: @escaping (RoomDesign) -> Void, close: @escaping () -> Void) {
        _draft = draft
        self.applied = applied
        self.layout = layout
        self.microphones = microphones
        self.tint = tint
        self.limits = limits
        self.apply = apply
        self.close = close
    }

    func selectPreset(_ design: RoomDesign) {
        autoApplier.applyPreset(design, draft: $draft, apply: apply)
    }

    func closePanel() {
        autoApplier.flushIfPending(current: draft, applied: applied, apply: apply)
        close()
    }

    public var body: some View {
        let commit = apply
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Room").font(.system(size: 18, weight: .semibold, design: theme.surface.headerFontDesign))
                Spacer()
                Menu {
                    ForEach(RoomDesign.presets.indices, id: \.self) { i in
                        let preset = RoomDesign.presets[i]
                        Button(preset.name) {
                            selectPreset(preset.design)
                        }
                    }
                } label: {
                    MenuLabel(draft.name).frame(width: 164)
                }.buttonStyle(.plain)
                PushButton("", icon: "xmark") {
                    closePanel()
                }.accessibilityLabel("Close room")
            }
            if draft.enabled {
                ViewThatFits(in: .vertical) {
                    settings.fixedSize(horizontal: false, vertical: true)
                    ScrollView { settings }
                }
            } else {
                Text("Room reflections are off. Select a room to hear the instrument in a space.")
                    .font(.system(.callout, design: theme.surface.labelFontDesign)).foregroundStyle(theme.surface.secondaryText).fixedSize(horizontal: false, vertical: true)
            }
        }
        .foregroundStyle(theme.surface.primaryText)
        .padding(14)
        .background(theme.surface.panelBottom, in: RoundedRectangle(cornerRadius: theme.surface.panelCornerRadius))
        .overlay(RoundedRectangle(cornerRadius: theme.surface.panelCornerRadius).strokeBorder(theme.surface.borderHairline.opacity(0.6)))
        .onAppear {
            autoApplier.syncApplied(applied)
        }
        .onChange(of: applied) { _, newApplied in
            autoApplier.syncApplied(newApplied)
        }
        .onChange(of: draft) { _, newDraft in
            autoApplier.schedule(candidate: newDraft, applied: applied) { design in
                commit(design)
            }
        }
        .onDisappear {
            autoApplier.cancel()
        }
    }

    private var settings: some View {
        let r = draft
        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 14) {
                RoomPlan(room: r, microphones: microphones, layout: layout, tint: tint)
                    .frame(width: 116, height: 86)
                VStack(alignment: .leading, spacing: 5) {
                    Text("Estimated RT60").font(.system(.callout, design: theme.surface.labelFontDesign)).foregroundStyle(theme.surface.secondaryText)
                    Text(String(format: "%.2f s", r.decaySeconds))
                        .font(.system(size: 24, weight: .medium, design: theme.surface.readoutFontDesign))
                        .foregroundStyle(theme.surface.highlightBright)
                    Text(String(format: "%.0f m³", r.width * r.length * r.height)).font(.system(.callout, design: theme.surface.labelFontDesign))
                }.monospacedDigit()
            }
            dimension("Width", $draft.width, limits.width)
            dimension("Length", $draft.length, limits.length)
            dimension("Height", $draft.height, limits.height)
            Divider()
            Text("Surface absorption").font(.system(.headline, design: theme.surface.headerFontDesign))
            surface("Walls", $draft.walls)
            surface("Floor", $draft.floor)
            surface("Ceiling", $draft.ceiling)
            Controls.Slider(title: "Air", value: $draft.air, range: 0...0.05,
                            valueText: String(format: "%.3f dB/m", r.air))
        }
    }

    private func dimension(_ title: String, _ value: Binding<Double>, _ range: ClosedRange<Double>) -> some View {
        Controls.Slider(title: title, value: value, range: range, valueText: String(format: "%.1f m", value.wrappedValue))
    }

    private func surface(_ title: String, _ value: Binding<Double>) -> some View {
        HStack(spacing: 6) {
            Controls.Slider(title: title, value: value, range: 0.03...0.98,
                            valueText: String(format: "%.0f%%", value.wrappedValue * 100))
            Menu {
                Button("Stone · 4%") { value.wrappedValue = 0.04 }
                Button("Wood · 12%") { value.wrappedValue = 0.12 }
                Button("Curtain · 45%") { value.wrappedValue = 0.45 }
                Button("Acoustic panel · 80%") { value.wrappedValue = 0.8 }
            } label: { Image(systemName: "square.stack.3d.up") }
                .buttonStyle(.plain).accessibilityLabel("Choose \(title) material")
        }
    }
}

private struct RoomPlan: View {
    @Environment(\.instrumentTheme) private var theme
    let room: RoomDesign
    let microphones: [SIMD3<Double>]
    let layout: StageLayout
    let tint: ((Int, Int) -> Color)?

    var body: some View {
        Canvas { context, size in
            let scale = min((size.width - 8) / room.width, (size.height - 8) / room.length)
            context.translateBy(x: size.width / 2, y: size.height / 2)
            let w = scale * room.width, l = scale * room.length
            let outline = Path(CGRect(x: -w/2, y: -l/2, width: w, height: l))
            context.fill(outline, with: .color(theme.surface.panelTop))
            context.stroke(outline, with: .color(theme.surface.borderHairline), lineWidth: 1.5)
            for rect in layout.footprints {
                let bounds = CGRect(x: (rect.minX - layout.center.x) * scale,
                                    y: (layout.center.y - rect.maxY) * scale,
                                    width: rect.width * scale, height: rect.height * scale)
                context.fill(Path(bounds), with: .color(theme.surface.primaryAccent))
            }
            for (idx, m) in microphones.enumerated() {
                let dot = CGRect(x: (m.x - layout.center.x) * scale - 2.2, y: (layout.center.y - m.y) * scale - 2.2, width: 4.4, height: 4.4)
                let col = tint?(idx, microphones.count) ?? theme.surface.secondaryAccent
                context.fill(Path(ellipseIn: dot), with: .color(col))
            }
        }.background(theme.surface.recessedWell, in: RoundedRectangle(cornerRadius: theme.surface.controlCornerRadius))
    }
}
