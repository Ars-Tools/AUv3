import Controls
import Dynamics
import EQ
import Effector
import Panels
import Style
import SwiftUI

public enum MicrophoneChannelModule: String, CaseIterable, Identifiable, Sendable {
    case equalizer  = "Equalizer"
    case compressor = "Compressor"
    public var id: String { rawValue }
}

/// Microphone channel rack. With Link Processing off and more than one microphone, every channel stays
/// visible: the EQ page overlays all channels' curves on one Bode plot (the selected channel is editable)
/// above a stack of compact channel rows, and the Comp page stacks one compressor row per channel.
public struct MicrophoneChannelView: View {
    @Environment(\.instrumentTheme) private var theme
    private let rack: MicrophoneRack
    private let count, selected, revision: Int
    private let inspect: (Int) -> Void
    private let beginEdit: () -> Void
    private let close: (() -> Void)?
    private let recordEdit: ([SingleEffectState], Int) -> Void
    private let tint: ((Int, Int) -> Color)?
    private let titles: [String]?
    private let module: MicrophoneChannelModule?
    let showsInputFilters: Bool

    public init(
        rack: MicrophoneRack, count: Int, selected: Int, revision: Int,
        titles: [String]? = nil,
        tint: ((Int, Int) -> Color)? = nil,
        inspect: @escaping (Int) -> Void, beginEdit: @escaping () -> Void,
        recordEdit: @escaping ([SingleEffectState], Int) -> Void,
        close: (() -> Void)? = nil,
        showsCompressor: Bool = false,
        module: MicrophoneChannelModule? = nil,
        showsInputFilters: Bool = true
    ) {
        self.rack = rack
        _compressorSelected = State(initialValue: module == .compressor || showsCompressor)
        self.count = min(max(1, count), rack.strips.count)
        self.selected = selected
        self.revision = revision
        self.titles = titles
        self.tint = tint
        self.inspect = inspect
        self.beginEdit = beginEdit
        self.recordEdit = recordEdit
        self.close = close
        self.module = module
        self.showsInputFilters = showsInputFilters
    }

    @State private var compressorSelected: Bool

    /// Resolved active module (`module` when externally header-switched, else internal `@State`).
    var isCompressor: Bool { module.map { $0 == .compressor } ?? compressorSelected }

    /// Every channel is shown at once when processing is independent per microphone.
    var isStacked: Bool { count > 1 && !rack.linked }

    private func isIsolated(_ idx: Int) -> Bool {
        !rack.pickup(forChannel: idx).participatesInLinkedProcessing
    }

    private var linkedParticipantCount: Int {
        var n = 0
        for idx in 0..<count where !isIsolated(idx) { n += 1 }
        return n
    }

    public var body: some View {
        let i = min(count - 1, max(0, selected))
        VStack(spacing: 12) {
            toolbar(selected: i)
            Group {
                if isStacked {
                    stacked(selected: i)
                } else {
                    single(selected: i)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .id(rack.linked)
            .id(rack.isolatedStripMask)
            .id(revision)
        }
        .padding(16)
        .foregroundStyle(theme.surface.primaryText)
        .background(theme.surface.canvasBackground)
    }

    // MARK: Sub-Toolbar & Primary Channel Scope

    @ViewBuilder
    private func toolbar(selected i: Int) -> some View {
        ViewThatFits(in: .horizontal) {
            if count <= 4 {
                toolbarRow(compactScopeMenu: false, selected: i)
            }
            toolbarRow(compactScopeMenu: true, selected: i)
        }
    }

    private func toolbarRow(compactScopeMenu: Bool, selected i: Int) -> some View {
        HStack(spacing: 8) {
            if module == nil {
                HStack(spacing: 6) {
                    TabButton(title: "EQ", isSelected: !isCompressor, accent: scopeColor(i)) {
                        compressorSelected = false
                    }
                    TabButton(title: "Comp", isSelected: isCompressor, accent: scopeColor(i)) {
                        compressorSelected = true
                    }
                }
                .fixedSize(horizontal: !compactScopeMenu, vertical: false)

                Divider().frame(height: 16)
            }

            if count > 1 {
                scopeControls(compactMenu: compactScopeMenu, selected: i)
                    .fixedSize(horizontal: !compactScopeMenu, vertical: false)

                Divider().frame(height: 16)
            }

            HStack(spacing: 6) {
                if showsInputFilters {
                    let cutoffText = rack.dcCutCutoffHz.rounded() == rack.dcCutCutoffHz
                        ? String(format: "%.0f Hz", rack.dcCutCutoffHz)
                        : String(format: "%.1f Hz", rack.dcCutCutoffHz)
                    TabButton(title: "DC Cut", isSelected: rack.dcCutEnabled) {
                        beginEdit()
                        rack.dcCutEnabled.toggle()
                    }
                    .help("\(cutoffText) Butterworth high-pass filter removing subsonic DC bias ahead of EQ and compression")
                }

                TabButton(title: "Bypass All", isSelected: rack.bypassed) {
                    beginEdit()
                    rack.bypassed.toggle()
                }
                .help("Bypass EQ and compression (keeps DC Cut and LFE 120 Hz low-pass settings)")
            }
            .fixedSize(horizontal: !compactScopeMenu, vertical: false)

            Spacer(minLength: 4)

            if let close {
                PushButton("Stage", icon: "xmark") { close() }
                    .fixedSize(horizontal: !compactScopeMenu, vertical: false)
            }
        }
    }

    @ViewBuilder
    private func scopeControls(compactMenu: Bool, selected i: Int) -> some View {
        let nMain = linkedParticipantCount
        let viewingIsolated = isIsolated(i)
        HStack(spacing: 6) {
            TabButton(
                title: "Link Processing",
                isSelected: rack.linked,
                accent: theme.surface.primaryAccent
            ) {
                beginEdit()
                rack.setLinked(!rack.linked, from: i)
            }
            .help("Link gain, EQ and compression across full-range microphones (Low-Frequency channels stay independent)")

            if compactMenu {
                Menu {
                    Button {
                        if !rack.linked {
                            beginEdit()
                            rack.setLinked(true, from: i)
                        }
                        if isIsolated(i),
                           let firstMain = (0..<count).first(where: { !isIsolated($0) }) {
                            inspect(firstMain)
                        }
                    } label: {
                        if rack.linked && !viewingIsolated {
                            Label("Link Processing", systemImage: "checkmark")
                        } else {
                            Text("Link Processing")
                        }
                    }
                    Divider()
                    ForEach(0..<count, id: \.self) { idx in
                        let chIsolated = isIsolated(idx)
                        let isActive = (!rack.linked || chIsolated) && idx == i
                        Button {
                            selectChannel(idx)
                        } label: {
                            if isActive {
                                Label(micLabel(idx), systemImage: "checkmark")
                            } else {
                                Text(micLabel(idx))
                            }
                        }
                    }
                } label: {
                    let menuText: String = {
                        if rack.linked && !viewingIsolated {
                            return nMain < count ? "Linked (\(nMain) Ch)" : "All (\(count) Ch)"
                        }
                        return micLabel(i)
                    }()
                    MenuLabel(menuText, accent: scopeColor(i))
                }
                .buttonStyle(.plain)
                .focusEffectDisabled()
                .help("Select an individual microphone channel or link full-range channels")
            } else {
                ForEach(0..<count, id: \.self) { idx in
                    let chIsolated = isIsolated(idx)
                    TabButton(
                        title: micLabel(idx),
                        isSelected: (!rack.linked || chIsolated) && idx == i,
                        accent: channelColor(idx)
                    ) {
                        selectChannel(idx)
                    }
                    .help(chIsolated
                        ? "Inspect independent \(rack.pickup(forChannel: idx).title.lowercased()) channel \(mic(idx))"
                        : "Edit \(mic(idx))")
                }
            }
        }
    }

    func selectChannel(_ idx: Int) {
        guard (0..<count).contains(idx) else { return }
        let current = min(count - 1, max(0, selected))
        if rack.linked {
            if isIsolated(idx) {
                // Isolated channels (e.g. Low-Frequency) remain independent of Link Processing without unlinking main mics.
                inspect(idx)
            } else if isIsolated(current) || linkedParticipantCount < 2 {
                // Return from an isolated channel to viewing the linked main mics (or single main mic) without unlinking.
                inspect(idx)
            } else {
                beginEdit()
                rack.setLinked(false, from: idx)
                inspect(idx)
            }
        } else {
            inspect(idx)
        }
    }

    // MARK: Linked or single microphone

    private func single(selected i: Int) -> some View {
        let viewingIndividual = !rack.linked || isIsolated(i) || linkedParticipantCount <= 1
        let strip = rack.strip(forChannel: i)
        let recordKey = (rack.linked && !isIsolated(i)) ? MicrophoneState.linkedRecordKey : i
        let accent = scopeColor(i)
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                // Name the channel when mono, viewing an isolated channel, or when <= 1 linked participant exists.
                if count == 1 || viewingIndividual {
                    HStack(spacing: 6) {
                        Circle().fill(accent).frame(width: 8, height: 8)
                        Text(micLabel(i))
                            .font(.system(size: 11, weight: .semibold, design: theme.surface.labelFontDesign))
                            .lineLimit(1)
                    }
                    .frame(width: 112, alignment: .leading)
                }
                gainSlider(strip, accent: accent)
            }
            ViewThatFits(in: .vertical) {
                singleControls(strip, accent: accent).fixedSize(horizontal: false, vertical: true)
                ScrollView { singleControls(strip, accent: accent) }
            }
        }
        .modifier(StripEditRecorder(strip: strip, index: recordKey, record: recordEdit))
        .id(ObjectIdentifier(strip))
    }

    @ViewBuilder private func singleControls(_ strip: MicrophoneStrip, accent: Color) -> some View {
        if isCompressor {
            CompressorView(compressor: strip.compressor, accent: accent)
        } else {
            ParametricEQView(eq: strip.eq, plotMinHeight: 148, plotMaxHeight: 206,
                             isMasterBypassed: rack.bypassed, accent: accent)
        }
    }

    // MARK: Independent channels, all visible

    func resetCurrentModule() {
        let i = min(count - 1, max(0, selected))
        let strip = rack.strip(forChannel: i)
        if isCompressor {
            strip.compressor.resetDefaults()
        } else {
            strip.eq.resetDefaults()
        }
    }

    @ViewBuilder private func stacked(selected i: Int) -> some View {
        let selectedStrip = rack.strip(forChannel: i)
        if isCompressor {
            VStack(spacing: 8) {
                Panel {
                    EffectHeaderBar(
                        title: "Comp · \(micLabel(i))",
                        isBypassed: Bindable(selectedStrip.compressor).isBypassed,
                        accent: channelColor(i),
                        accentRole: .tertiary,
                        onReset: { resetCurrentModule() }
                    )
                }
                .id(i)
                scrollingWhenNeeded {
                    VStack(spacing: 6) {
                        ForEach(0..<count, id: \.self) { index in
                            compressorRow(index, isSelected: index == i)
                        }
                    }
                }
            }
        } else {
            let overlays = (0..<count).filter { $0 != i }.map { index in
                let st = rack.strip(forChannel: index)
                return BodeOverlayCurve(id: index, curveDB: st.eq.responseCurveDB(),
                                        color: channelColor(index),
                                        isBypassed: rack.bypassed || st.eq.isBypassed)
            }
            VStack(spacing: 8) {
                ParametricEQView(eq: selectedStrip.eq, plotMinHeight: 132, plotMaxHeight: 196,
                                 isMasterBypassed: rack.bypassed, accent: channelColor(i),
                                 overlayCurves: overlays, title: "EQ · \(micLabel(i))")
                    .id(i)
                scrollingWhenNeeded {
                    VStack(spacing: 4) {
                        ForEach(0..<count, id: \.self) { index in
                            eqRow(index, isSelected: index == i)
                        }
                    }
                }
            }
        }
    }

    private func eqRow(_ index: Int, isSelected: Bool) -> some View {
        let strip = rack.strip(forChannel: index)
        let accent = channelColor(index)
        return HStack(spacing: 10) {
            channelButton(index, isSelected: isSelected)
            gainSlider(strip, accent: accent)
            TabButton(title: strip.eq.isBypassed ? "EQ Off" : "EQ On", isSelected: !strip.eq.isBypassed, accent: accent) {
                beginEdit()
                strip.eq.isBypassed.toggle()
            }
            .help("Bypass this channel's EQ")
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(rowBackground(isSelected: isSelected, accent: accent))
        .modifier(StripEditRecorder(strip: strip, index: index, record: recordEdit))
    }

    private func compressorRow(_ index: Int, isSelected: Bool) -> some View {
        let strip = rack.strip(forChannel: index)
        let accent = channelColor(index)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                channelButton(index, isSelected: isSelected)
                gainSlider(strip, accent: accent)
            }
            .frame(width: 140)
            CompressorView(compressor: strip.compressor, accent: accent, meter: .strip)
        }
        .padding(8)
        .background(rowBackground(isSelected: isSelected, accent: accent))
        .modifier(StripEditRecorder(strip: strip, index: index, record: recordEdit))
    }

    // MARK: Shared pieces

    /// Lays the rows out directly when they fit and scrolls only when they overflow.
    private func scrollingWhenNeeded(@ViewBuilder _ rows: () -> some View) -> some View {
        let rows = rows()
        return ViewThatFits(in: .vertical) {
            rows.fixedSize(horizontal: false, vertical: true)
            ScrollView { rows }
        }
    }

    private func channelButton(_ index: Int, isSelected: Bool) -> some View {
        Button {
            select(index)
        } label: {
            HStack(spacing: 6) {
                Circle().fill(channelColor(index)).frame(width: 8, height: 8)
                Text(micLabel(index))
                    .font(.system(size: 11, weight: isSelected ? .bold : .semibold, design: theme.surface.labelFontDesign))
                    .foregroundStyle(isSelected ? channelColor(index) : theme.surface.primaryText)
                    .lineLimit(1)
            }
            .frame(width: 112, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .help("Select \(mic(index)) for editing and on the Stage")
    }

    private func gainSlider(_ strip: MicrophoneStrip, accent: Color) -> some View {
        Controls.Slider(title: "Gain", value: Bindable(strip).gainDB, range: -36...12,
                        valueText: String(format: "%+.1f dB", strip.gainDB),
                        accent: accent, onBeginEdit: { beginEdit() })
    }

    private func select(_ index: Int) {
        if index != min(count - 1, max(0, selected)) { inspect(index) }
    }

    private func rowBackground(isSelected: Bool, accent: Color) -> some View {
        let s = theme.surface
        let shape = RoundedRectangle(cornerRadius: s.controlCornerRadius + 2)
        return shape
            .fill(isSelected ? accent.opacity(0.10) : s.recessedWell.opacity(0.45))
            .overlay(shape.strokeBorder(isSelected ? accent.opacity(0.55) : s.borderHairline,
                                        lineWidth: isSelected ? 1 : 0.6))
    }

    private func scopeColor(_ i: Int) -> Color {
        (rack.linked && !isIsolated(i) && linkedParticipantCount > 1)
            ? theme.surface.primaryAccent
            : channelColor(i)
    }

    private func channelColor(_ i: Int) -> Color {
        tint?(i, count) ?? theme.surface.secondaryAccent
    }

    private func mic(_ i: Int) -> String {
        if let titles, titles.indices.contains(i) { return titles[i] }
        return count == 2 ? (i == 0 ? "Mic L" : "Mic R") : "Mic \(i + 1)"
    }

    private func micLabel(_ i: Int) -> String {
        let base = mic(i)
        if rack.pickup(forChannel: i) == .lowFrequency, !base.localizedCaseInsensitiveContains("LFE") {
            return "\(base) · LFE"
        }
        return base
    }
}

/// Records one undo step per strip, coalescing continuous edits that arrive within 400 ms.
private struct StripEditRecorder: ViewModifier {
    let strip: MicrophoneStrip
    let index: Int
    let record: ([SingleEffectState], Int) -> Void
    @State private var lastEdit: ContinuousClock.Instant?

    func body(content: Content) -> some View {
        content
            .onChange(of: strip.capture()) { previous, _ in
                let now = ContinuousClock.now
                if lastEdit.map({ $0.duration(to: now) > .milliseconds(400) }) ?? true {
                    record(previous, index)
                }
                lastEdit = now
            }
    }
}
