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
    /// Metal needle gauge (`TachometerView`) beside the controls; the face follows `.tachometerStyle(_:)`.
    case tachometer
    /// Single-row bar meter for dense layouts.
    case compact
    /// Header-less channel-strip row: small needle gauge, bypass and compact knobs, for stacked multi-channel racks.
    case strip
}

public struct CompressorView: View {
    @Bindable public var compressor: Compressor
    public var accent: Color?
    public var meter: CompressorMeterStyle
    @Environment(\.instrumentTheme) private var theme

    /// Full-scale gain reduction shown by the meters.
    public static let meterRangeDB: ClosedRange<Double> = 0...24

    public init(compressor: Compressor, accent: Color? = nil, meter: CompressorMeterStyle = .tachometer) {
        self.compressor = compressor
        self.accent = accent
        self.meter = meter
    }

    private var knobSize: CGFloat { meter == .strip ? 28 : 34 }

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
            VStack(spacing: 2) {
                TachometerView(
                    value: { source.currentGainReductionDB },
                    range: Self.meterRangeDB, majorTicks: 3, minorTicks: 4, warningStart: 12,
                    accent: accent
                )
                .frame(width: 64, height: 64)
                readout
            }
            .frame(width: 66)
            TabButton(title: compressor.isBypassed ? "Off" : "On", isSelected: !compressor.isBypassed,
                      accent: accent, accentRole: .tertiary) {
                compressor.isBypassed.toggle()
            }
            .help("Bypass this channel's compressor")
            knobs
        }
        .foregroundStyle(s.primaryText)
    }

    private var panel: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: compressor.effectName,
                    isBypassed: $compressor.isBypassed,
                    accent: accent,
                    accentRole: .tertiary,
                    onReset: { compressor.resetDefaults() }
                )
                switch meter {
                case .compact, .strip:
                    compactMeter
                    knobs
                case .tachometer:
                    ViewThatFits(in: .horizontal) {
                        HStack(alignment: .center, spacing: 14) {
                            gauge
                            knobs
                        }
                        VStack(spacing: 10) {
                            gauge
                            knobs
                        }
                    }
                }
            }
        }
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

    private var knobs: some View {
        HStack(spacing: 12) {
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
            Knob(
                label: "Makeup",
                value: $compressor.makeupDB,
                range: -12.0...24.0,
                defaultValue: 2.0,
                valueString: String(format: "%+.1f dB", compressor.makeupDB),
                accent: accent,
                size: knobSize
            )
            Knob(
                label: "Mix",
                value: $compressor.mixPercent,
                range: 0.0...100.0,
                defaultValue: 100.0,
                valueString: String(format: "%.0f %%", compressor.mixPercent),
                accent: accent,
                size: knobSize
            )
        }
        .frame(maxWidth: .infinity)
    }
}
