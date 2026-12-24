import Controls
import Dynamics
import EQ
import Panels
import Style
import SwiftUI

/// Microphone channel rack. With Link Processing off and more than one microphone, every channel stays
/// visible: the EQ page overlays all channels' curves on one Bode plot (the selected channel is editable)
/// above a stack of compact channel rows, and the Comp page stacks one compressor row per channel.
public struct MicrophoneChannelView: View {
    @Environment(\.instrumentTheme) private var theme
    private let rack: MicrophoneRack
    private let count, selected, revision: Int
    private let patterns: [Double]
    private let inspect: (Int) -> Void
    private let beginEdit, close: () -> Void
    private let setPattern: (Double) -> Void
    private let recordEdit: ([SingleEffectState], Int) -> Void
    private let tint: ((Int, Int) -> Color)?
    private let titles: [String]?

    public init(rack: MicrophoneRack, count: Int, selected: Int, revision: Int, patterns: [Double],
                titles: [String]? = nil,
                tint: ((Int, Int) -> Color)? = nil,
                inspect: @escaping (Int) -> Void, beginEdit: @escaping () -> Void,
                setPattern: @escaping (Double) -> Void, recordEdit: @escaping ([SingleEffectState], Int) -> Void,
                close: @escaping () -> Void, showsCompressor: Bool = false) {
        self.rack = rack
        _compressorSelected = State(initialValue: showsCompressor)
        self.count = min(max(1, count), rack.strips.count)
        self.selected = selected
        self.revision = revision
        self.patterns = patterns
        self.titles = titles
        self.tint = tint
        self.inspect = inspect
        self.beginEdit = beginEdit
        self.setPattern = setPattern
        self.recordEdit = recordEdit
        self.close = close
    }

    @State private var compressorSelected: Bool

    /// Every channel is shown at once when processing is independent per microphone.
    var isStacked: Bool { count > 1 && !rack.linked }

    public var body: some View {
        let i = min(count - 1, max(0, selected))
        let visibleMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((1 << UInt32(count)) - 1)
        let hasLFE = (rack.lfeChannelMask & visibleMask) != 0
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                TabButton(title: "EQ", isSelected: !compressorSelected, accent: scopeColor(i)) { compressorSelected = false }
                TabButton(title: "Comp", isSelected: compressorSelected, accent: scopeColor(i)) { compressorSelected = true }
                if count > 1 {
                    TabButton(title: "Link Processing", isSelected: rack.linked) {
                        beginEdit()
                        rack.setLinked(!rack.linked, from: i)
                    }.help("Link gain, EQ and compression across all microphones")
                }
                TabButton(title: "DC Cut", isSelected: rack.dcCutEnabled) {
                    beginEdit()
                    rack.dcCutEnabled.toggle()
                }.help("8 Hz Butterworth high-pass filter removing subsonic DC bias ahead of EQ and compression")
                if hasLFE {
                    TabButton(title: "LFE 120 Hz", isSelected: rack.lfeSafetyLPFEnabled) {
                        beginEdit()
                        rack.lfeSafetyLPFEnabled.toggle()
                    }.help("120 Hz Linkwitz–Riley subwoofer safety low-pass filter on LFE channels. Turn off when chaining an external DAW crossover.")
                }
                TabButton(title: "Bypass All", isSelected: rack.bypassed) {
                    beginEdit()
                    rack.bypassed.toggle()
                }.help("Bypass EQ and compression (keeps DC Cut and LFE 120 Hz settings)")
                Spacer()
                PushButton("Stage", icon: "xmark") { close() }
            }
            Group {
                if isStacked {
                    stacked(selected: i)
                } else {
                    single(selected: i)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .id(rack.linked)
            .id(revision)
        }
        .padding(16)
        .foregroundStyle(theme.surface.primaryText)
        .background(theme.surface.canvasBackground)
    }

    // MARK: Linked or single microphone

    private func single(selected i: Int) -> some View {
        let index = rack.linked ? 0 : i
        let strip = rack.strips[index]
        let accent = scopeColor(i)
        return VStack(spacing: 12) {
            HStack(spacing: 12) {
                MenuLabel(count > 1 ? "All Mics" : mic(i), accent: accent).frame(width: 102)
                gainSlider(strip, accent: accent)
                patternMenu(i, width: 160)
            }
            ViewThatFits(in: .vertical) {
                singleControls(strip, accent: accent).fixedSize(horizontal: false, vertical: true)
                ScrollView { singleControls(strip, accent: accent) }
            }
        }
        .modifier(StripEditRecorder(strip: strip, index: index, record: recordEdit))
        .id(ObjectIdentifier(strip))
    }

    @ViewBuilder private func singleControls(_ strip: MicrophoneStrip, accent: Color) -> some View {
        if compressorSelected {
            CompressorView(compressor: strip.compressor, accent: accent)
        } else {
            ParametricEQView(eq: strip.eq, plotMinHeight: 148, plotMaxHeight: 206,
                             isMasterBypassed: rack.bypassed, accent: accent)
        }
    }

    // MARK: Independent channels, all visible

    @ViewBuilder private func stacked(selected i: Int) -> some View {
        if compressorSelected {
            scrollingWhenNeeded {
                VStack(spacing: 6) {
                    ForEach(0..<count, id: \.self) { index in
                        compressorRow(index, isSelected: index == i)
                    }
                }
            }
        } else {
            let overlays = (0..<count).filter { $0 != i }.map { index in
                BodeOverlayCurve(id: index, curveDB: rack.strips[index].eq.responseCurveDB(),
                                 color: channelColor(index),
                                 isBypassed: rack.bypassed || rack.strips[index].eq.isBypassed)
            }
            VStack(spacing: 8) {
                ParametricEQView(eq: rack.strips[i].eq, plotMinHeight: 132, plotMaxHeight: 196,
                                 isMasterBypassed: rack.bypassed, accent: channelColor(i),
                                 overlayCurves: overlays, title: "EQ · \(mic(i))")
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
        let strip = rack.strips[index]
        let accent = channelColor(index)
        return HStack(spacing: 10) {
            channelButton(index, isSelected: isSelected)
            gainSlider(strip, accent: accent)
            TabButton(title: strip.eq.isBypassed ? "EQ Off" : "EQ On", isSelected: !strip.eq.isBypassed, accent: accent) {
                beginEdit()
                strip.eq.isBypassed.toggle()
            }
            .help("Bypass this channel's EQ")
            patternMenu(index, width: 132)
        }
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(rowBackground(isSelected: isSelected, accent: accent))
        .modifier(StripEditRecorder(strip: strip, index: index, record: recordEdit))
    }

    private func compressorRow(_ index: Int, isSelected: Bool) -> some View {
        let strip = rack.strips[index]
        let accent = channelColor(index)
        return HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 6) {
                channelButton(index, isSelected: isSelected)
                gainSlider(strip, accent: accent)
                patternMenu(index, width: 132)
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
                Text(mic(index))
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

    /// `setPattern` edits the inspected microphone, so a row selects its channel first.
    private func patternMenu(_ index: Int, width: CGFloat) -> some View {
        let cardioid = patterns.indices.contains(index) && patterns[index] > 0.5
        return Menu {
            Button("Omni") { select(index); setPattern(0) }
            Button("Cardioid") { select(index); setPattern(1) }
        } label: {
            MenuLabel(cardioid ? "Room · Cardioid" : "Room · Omni", accent: tint?(index, count)).frame(width: width)
        }
        .buttonStyle(.plain)
        .help("Pickup of room reflections at this mic, aimed at the source")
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
        rack.linked && count > 1 ? theme.surface.primaryAccent : channelColor(i)
    }

    private func channelColor(_ i: Int) -> Color {
        tint?(i, count) ?? theme.surface.secondaryAccent
    }

    private func mic(_ i: Int) -> String {
        if let titles, titles.indices.contains(i) { return titles[i] }
        return count == 2 ? (i == 0 ? "Mic L" : "Mic R") : "Mic \(i + 1)"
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
