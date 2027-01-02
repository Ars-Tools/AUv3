//
//  CompressorUI.swift
//  AUv3.Dynamics — Theme-Adaptive Studio Compressor SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI
import Visualizers

/// Gain-reduction metering used by `CompressorView`.
public enum CompressorMeterStyle: Sendable {
    /// Metal VU meter (`VUMeterView`) beside the controls with an `IN` / `GR` / `OUT` source switch;
    /// the face follows `.vuMeterStyle(_:)`.
    case vu
    /// Metal round needle gauge (`TachometerView`) of gain reduction; the face follows `.tachometerStyle(_:)`.
    case tachometer
    /// Single-row bar meter for dense layouts.
    case compact
    /// Header-less channel-strip row: small VU meter with source switch, bypass and compact knobs,
    /// for stacked multi-channel racks.
    case strip
}

/// Signal shown on the compressor's VU meter.
public enum CompressorMeterSource: String, CaseIterable, Sendable {
    case input = "IN"
    case gainReduction = "GR"
    case output = "OUT"

    public var title: String {
        switch self {
        case .input: "INPUT"
        case .gainReduction: "GAIN REDUCTION"
        case .output: "OUTPUT"
        }
    }
}

public struct CompressorView: View {
    @Bindable public var compressor: Compressor
    public var accent: Color?
    public var meter: CompressorMeterStyle
    public var title: String?
    @Environment(\.instrumentTheme) private var theme
    @State private var meterSource: CompressorMeterSource = .gainReduction

    /// Full-scale gain reduction shown by the meters.
    public static let meterRangeDB: ClosedRange<Double> = 0...24

    /// RMS level that reads 0 VU on the `IN` / `OUT` meter.
    nonisolated public static let vuReferenceDBFS: Double = -18

    /// Level in VU for a meter source: `-GR` for gain reduction, RMS re `vuReferenceDBFS` otherwise.
    nonisolated public static func vuReading(_ source: CompressorMeterSource, of compressor: Compressor) -> Double {
        switch source {
        case .gainReduction: -compressor.currentGainReductionDB
        case .input: compressor.currentInputLevelDBFS - vuReferenceDBFS
        case .output: compressor.currentOutputLevelDBFS - vuReferenceDBFS
        }
    }

    public init(compressor: Compressor, accent: Color? = nil, meter: CompressorMeterStyle = .vu, title: String? = nil) {
        self.compressor = compressor
        self.accent = accent
        self.meter = meter
        self.title = title
    }

    private var knobSize: CGFloat {
        switch meter {
        case .strip: 28
        case .vu: 42
        case .tachometer, .compact: 36
        }
    }

    public var body: some View {
        if meter == .strip {
            stripRow
        } else {
            panel
        }
    }

    private var stripRow: some View {
        let s = theme.surface
        let source = compressor
        return HStack(alignment: .center, spacing: 12) {
            VStack(spacing: 3) {
                vuMeter(source: source, width: 118)
                sourceSwitch
            }
            .frame(width: 118)
            TabButton(title: compressor.isBypassed ? "Off" : "On", isSelected: !compressor.isBypassed,
                      accent: accent, accentRole: .tertiary) {
                compressor.isBypassed.toggle()
            }
            .help("Bypass this channel's compressor")
            rackDivider(height: 46)
            stripKnobs
        }
        .foregroundStyle(s.primaryText)
    }

    private var panel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: title ?? compressor.effectName,
                    isBypassed: $compressor.isBypassed,
                    accent: accent,
                    accentRole: .tertiary,
                    onReset: { compressor.resetDefaults() }
                )
                switch meter {
                case .vu:
                    ViewThatFits(in: .horizontal) {
                        WeightedRackRow(spacing: 16) {
                            vuPanel
                            rackDivider(height: 88)
                            sectionedKnobs(dividerHeight: 76)
                        }
                        VStack(spacing: 12) {
                            vuPanel
                            WeightedRackRow(spacing: 14) {
                                sectionedKnobs(dividerHeight: 72)
                            }
                        }
                    }
                case .compact, .strip:
                    compactMeter
                    WeightedRackRow(spacing: 14) {
                        sectionedKnobs(dividerHeight: 68)
                    }
                case .tachometer:
                    ViewThatFits(in: .horizontal) {
                        WeightedRackRow(spacing: 16) {
                            gauge
                            rackDivider(height: 88)
                            sectionedKnobs(dividerHeight: 76)
                        }
                        VStack(spacing: 12) {
                            gauge
                            WeightedRackRow(spacing: 14) {
                                sectionedKnobs(dividerHeight: 72)
                            }
                        }
                    }
                }
            }
        }
    }

    private func vuMeter(source: Compressor, width: CGFloat) -> some View {
        let selected = meterSource
        return VUMeterView(vu: { Self.vuReading(selected, of: source) }, title: selected.title, accent: accent)
            .frame(width: width)
    }

    private var sourceSwitch: some View {
        HStack(spacing: 3) {
            ForEach(CompressorMeterSource.allCases, id: \.self) { option in
                TabButton(title: option.rawValue, isSelected: meterSource == option,
                          accent: accent, accentRole: .tertiary) {
                    meterSource = option
                }
            }
        }
        .help("Meter the input level, gain reduction, or output level (0 VU = \(Int(Self.vuReferenceDBFS)) dBFS RMS)")
    }

    private var vuPanel: some View {
        VStack(spacing: 5) {
            vuMeter(source: compressor, width: 192)
            HStack(spacing: 8) {
                sourceSwitch
                Spacer(minLength: 4)
                readout.frame(width: 56, alignment: .trailing)
            }
        }
        .frame(width: 192)
    }

    private var gauge: some View {
        let s = theme.surface
        let source = compressor
        return VStack(spacing: 4) {
            TachometerView(
                value: { source.currentGainReductionDB },
                range: Self.meterRangeDB, majorTicks: 6, minorTicks: 4, warningStart: 12,
                labels: ["0", "4", "8", "12", "16", "20", "24"], title: "GR dB",
                accent: accent
            )
            .frame(width: 128, height: 128)
            Text("GAIN REDUCTION")
                .font(.system(size: 8.5, weight: .bold, design: s.labelFontDesign))
                .foregroundStyle(s.secondaryText)
            readout
        }
        .frame(width: 128)
    }

    private var compactMeter: some View {
        let s = theme.surface
        return HStack(spacing: 8) {
            Text("GAIN REDUCTION")
                .font(.system(size: 8.5, weight: .bold, design: s.labelFontDesign))
                .foregroundStyle(s.secondaryText)
            TimelineView(.periodic(from: .now, by: 1.0 / 30.0)) { _ in
                SignalMeter(
                    value: min(1.0, max(0.0, compressor.currentGainReductionDB / Self.meterRangeDB.upperBound)),
                    accent: accent ?? s.tertiaryAccent
                )
            }
            .frame(height: 12)
            readout.frame(width: 58, alignment: .trailing)
        }
    }

    // Gain reduction lives in a lock-free atomic outside Observation, so poll the text at 10 Hz.
    private var readout: some View {
        let s = theme.surface
        return TimelineView(.periodic(from: .now, by: 0.1)) { _ in
            Text(String(format: "−%.1f dB", compressor.currentGainReductionDB))
                .font(.system(size: 9.5, weight: .bold, design: s.readoutFontDesign))
                .foregroundStyle(s.primaryText)
                .monospacedDigit()
        }
    }

    private func rackDivider(height: CGFloat) -> some View {
        Rectangle()
            .fill(theme.surface.borderHairline)
            .frame(width: 1, height: height)
    }

    @ViewBuilder
    private func sectionedKnobs(dividerHeight: CGFloat) -> some View {
        knobSection("DYNAMICS", weight: 3) {
            threshKnob
            ratioKnob
            kneeKnob
        }
        rackDivider(height: dividerHeight)
        knobSection("TIMING · SC", weight: 3) {
            attackKnob
            releaseKnob
            scHPFKnob
        }
        rackDivider(height: dividerHeight)
        knobSection("OUTPUT", weight: 2) {
            makeupKnob
            mixKnob
        }
    }

    private var stripKnobs: some View {
        WeightedRackRow(spacing: 10) {
            HStack(spacing: 6) {
                threshKnob
                ratioKnob
                kneeKnob
            }
            .layoutValue(key: RackColumnWeightKey.self, value: 3)
            rackDivider(height: 44)
            HStack(spacing: 6) {
                attackKnob
                releaseKnob
                scHPFKnob
            }
            .layoutValue(key: RackColumnWeightKey.self, value: 3)
            rackDivider(height: 44)
            HStack(spacing: 6) {
                makeupKnob
                mixKnob
            }
            .layoutValue(key: RackColumnWeightKey.self, value: 2)
        }
    }

    private func knobSection<Content: View>(
        _ title: String,
        weight: CGFloat,
        @ViewBuilder content: () -> Content
    ) -> some View {
        let s = theme.surface
        return VStack(spacing: 8) {
            Text(title)
                .font(.system(size: 8.5, weight: .bold, design: s.labelFontDesign))
                .tracking(0.8)
                .foregroundStyle(s.secondaryText)
                .lineLimit(1)
            HStack(spacing: 8) {
                content()
            }
        }
        .layoutValue(key: RackColumnWeightKey.self, value: weight)
    }

    private var threshKnob: some View {
        Knob(
            label: "Thresh",
            value: $compressor.thresholdDB,
            range: -60.0...0.0,
            defaultValue: -18.0,
            valueString: String(format: "%.1f dB", compressor.thresholdDB),
            accent: accent,
            accentRole: .tertiary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var ratioKnob: some View {
        Knob(
            label: "Ratio",
            value: $compressor.ratio,
            mapping: .logarithmic(1.0...20.0),
            defaultValue: 3.0,
            valueString: String(format: "%.1f:1", compressor.ratio),
            accent: accent,
            accentRole: .tertiary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var kneeKnob: some View {
        Knob(
            label: "Knee",
            value: $compressor.kneeDB,
            range: 0.0...24.0,
            defaultValue: 6.0,
            valueString: String(format: "%.1f dB", compressor.kneeDB),
            accent: accent,
            accentRole: .tertiary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var attackKnob: some View {
        Knob(
            label: "Attack",
            value: $compressor.attackMs,
            mapping: .logarithmic(0.2...200.0),
            defaultValue: 12.0,
            valueString: String(format: "%.1f ms", compressor.attackMs),
            accent: accent,
            accentRole: .secondary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var releaseKnob: some View {
        Knob(
            label: "Release",
            value: $compressor.releaseMs,
            mapping: .logarithmic(15.0...1_500.0),
            defaultValue: 140.0,
            valueString: String(format: "%.0f ms", compressor.releaseMs),
            accent: accent,
            accentRole: .secondary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var scHPFKnob: some View {
        Knob(
            label: "SC HPF",
            value: $compressor.sidechainHPFHz,
            mapping: .logarithmic(20.0...600.0),
            defaultValue: 90.0,
            valueString: String(format: "%.0f Hz", compressor.sidechainHPFHz),
            accent: accent,
            accentRole: .secondary,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var makeupKnob: some View {
        Knob(
            label: "Makeup",
            value: $compressor.makeupDB,
            range: -12.0...24.0,
            defaultValue: 2.0,
            valueString: String(format: "%+.1f dB", compressor.makeupDB),
            accent: accent,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }

    private var mixKnob: some View {
        Knob(
            label: "Mix",
            value: $compressor.mixPercent,
            range: 0.0...100.0,
            defaultValue: 100.0,
            valueString: String(format: "%.0f %%", compressor.mixPercent),
            accent: accent,
            size: knobSize
        )
        .frame(maxWidth: .infinity)
    }
}

private struct RackColumnWeightKey: LayoutValueKey {
    static let defaultValue: CGFloat = 0
}

/// Distributes horizontal rack width across weighted sections (e.g. `3 : 3 : 2` for 8 knobs)
/// while keeping fixed-width children (meters and hairline dividers) at their exact intrinsic width.
private struct WeightedRackRow: Layout {
    var spacing: CGFloat = 16

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
        var minWidth: CGFloat = totalSpacing
        var idealWidth: CGFloat = totalSpacing
        var maxHeight: CGFloat = 0

        for subview in subviews {
            let minSize = subview.sizeThatFits(.init(width: 0, height: proposal.height))
            let idealSize = subview.sizeThatFits(.init(width: nil, height: proposal.height))
            minWidth += minSize.width
            idealWidth += idealSize.width
            maxHeight = max(maxHeight, idealSize.height)
        }

        let width: CGFloat
        if let proposed = proposal.width, proposed.isFinite {
            width = max(minWidth, proposed)
        } else {
            width = idealWidth
        }
        return CGSize(width: width, height: maxHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let totalSpacing = spacing * CGFloat(max(0, subviews.count - 1))
        var fixedWidth: CGFloat = totalSpacing
        var totalWeight: CGFloat = 0
        var minWidths = [CGFloat](repeating: 0, count: subviews.count)

        for (index, subview) in subviews.enumerated() {
            let weight = subview[RackColumnWeightKey.self]
            if weight > 0 {
                totalWeight += weight
                minWidths[index] = subview.sizeThatFits(.init(width: 0, height: bounds.height)).width
            } else {
                let w = subview.sizeThatFits(.init(width: nil, height: bounds.height)).width
                minWidths[index] = w
                fixedWidth += w
            }
        }

        let flexBudget = max(0, bounds.width - fixedWidth)
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let weight = subview[RackColumnWeightKey.self]
            let w: CGFloat
            if weight > 0 && totalWeight > 0 {
                w = max(minWidths[index], flexBudget * (weight / totalWeight))
            } else {
                w = minWidths[index]
            }
            let childProposal = ProposedViewSize(width: w, height: bounds.height)
            let h = subview.sizeThatFits(childProposal).height
            let y = bounds.midY - h * 0.5
            subview.place(at: CGPoint(x: x, y: y), anchor: .topLeading, proposal: childProposal)
            x += w + spacing
        }
    }
}
