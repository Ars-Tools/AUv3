import Controls
import Dynamics
import EQ
import Panels
import Style
import SwiftUI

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
                close: @escaping () -> Void) {
        self.rack = rack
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

    @State private var compressorSelected = false
    @State private var lastEdit: ContinuousClock.Instant?

    public var body: some View {
        let i = min(count - 1, max(0, selected))
        let strip = rack.strips[rack.linked ? 0 : i]
        let focused = patterns.indices.contains(i) && patterns[i] > 0.5
        let visibleMask: UInt32 = count >= 32 ? 0xFFFF_FFFF : ((1 << UInt32(count)) - 1)
        let hasLFE = (rack.lfeChannelMask & visibleMask) != 0
        VStack(spacing: 12) {
            HStack(spacing: 10) {
                Menu {
                    ForEach(0..<count, id: \.self) { index in
                        Button(mic(index)) { inspect(index) }
                    }
                } label: { MenuLabel(mic(i), accent: tint?(i, count)).frame(width: 96) }.buttonStyle(.plain)
                if count > 1 {
                    TabButton(title: "Link Processing", isSelected: rack.linked) {
                        beginEdit()
                        rack.setLinked(!rack.linked, from: i)
                    }.help("Link gain, EQ and compression using the selected microphone")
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
            HStack(spacing: 12) {
                Controls.Slider(title: "Gain", value: Bindable(strip).gainDB, range: -36...12,
                                valueText: String(format: "%+.1f dB", strip.gainDB),
                                onBeginEdit: { beginEdit() })
                Menu {
                    Button("Omni") { setPattern(0) }
                    Button("Cardioid") { setPattern(1) }
                } label: {
                    MenuLabel(focused ? "Room · Cardioid" : "Room · Omni").frame(width: 160)
                }.buttonStyle(.plain).help("Pickup of room reflections at the selected mic, aimed at the source")
                TabButton(title: "EQ", isSelected: !compressorSelected) { compressorSelected = false }
                TabButton(title: "Comp", isSelected: compressorSelected) { compressorSelected = true }
            }
            ViewThatFits(in: .vertical) {
                controls(strip).fixedSize(horizontal: false, vertical: true)
                ScrollView { controls(strip) }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .onChange(of: strip.capture()) { previous, _ in
                let now = ContinuousClock.now
                if lastEdit.map({ $0.duration(to: now) > .milliseconds(400) }) ?? true {
                    recordEdit(previous, rack.linked ? 0 : i)
                }
                lastEdit = now
            }
            .id(ObjectIdentifier(strip))
            .id(rack.linked)
            .id(revision)
            .onChange(of: i) { lastEdit = nil }
            .onChange(of: revision) { lastEdit = nil }
            .onChange(of: rack.linked) { lastEdit = nil }
        }
        .padding(16)
        .foregroundStyle(theme.surface.primaryText)
        .background(theme.surface.canvasBackground)
    }

    @ViewBuilder private func controls(_ strip: MicrophoneStrip) -> some View {
        if compressorSelected {
            CompressorView(compressor: strip.compressor)
        } else {
            ParametricEQView(eq: strip.eq, plotMinHeight: 148, plotMaxHeight: 206, isMasterBypassed: rack.bypassed)
        }
    }

    private func mic(_ i: Int) -> String {
        if let titles, titles.indices.contains(i) { return titles[i] }
        return count == 2 ? (i == 0 ? "Mic L" : "Mic R") : "Mic \(i + 1)"
    }
}
