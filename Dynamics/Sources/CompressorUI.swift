//
//  CompressorUI.swift
//  AUv3.Dynamics — Theme-Adaptive Studio Compressor SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct CompressorView: View {
    @Bindable public var compressor: Compressor
    public var accent: Color?
    @Environment(\.instrumentTheme) private var theme

    public init(compressor: Compressor, accent: Color? = nil) {
        self.compressor = compressor
        self.accent = accent
    }

    public var body: some View {
        let s = theme.surface
        let grNorm = min(1.0, max(0.0, compressor.currentGainReductionDB / 24.0))

        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: compressor.effectName,
                    isBypassed: $compressor.isBypassed,
                    accent: accent,
                    accentRole: .tertiary,
                    onReset: { compressor.resetDefaults() }
                )

                // Gain Reduction Meter Bar
                HStack(spacing: 8) {
                    Text("GAIN REDUCTION")
                        .font(.system(size: 8.5, weight: .bold, design: s.labelFontDesign))
                        .foregroundStyle(s.secondaryText)
                    SignalMeter(value: grNorm, accent: accent ?? s.tertiaryAccent)
                        .frame(height: 12)
                    Text(String(format: "−%.1f dB", compressor.currentGainReductionDB))
                        .font(.system(size: 9.5, weight: .bold, design: s.readoutFontDesign))
                        .foregroundStyle(s.primaryText)
                        .frame(width: 58, alignment: .trailing)
                }

                HStack(spacing: 12) {
                    Knob(
                        label: "Thresh",
                        value: $compressor.thresholdDB,
                        range: -60.0...0.0,
                        defaultValue: -18.0,
                        valueString: String(format: "%.1f dB", compressor.thresholdDB),
                        accent: accent,
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Ratio",
                        value: $compressor.ratio,
                        mapping: .logarithmic(1.0...20.0),
                        defaultValue: 3.0,
                        valueString: String(format: "%.1f:1", compressor.ratio),
                        accent: accent,
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Knee",
                        value: $compressor.kneeDB,
                        range: 0.0...24.0,
                        defaultValue: 6.0,
                        valueString: String(format: "%.1f dB", compressor.kneeDB),
                        accent: accent,
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Attack",
                        value: $compressor.attackMs,
                        mapping: .logarithmic(0.2...200.0),
                        defaultValue: 12.0,
                        valueString: String(format: "%.1f ms", compressor.attackMs),
                        accent: accent,
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Release",
                        value: $compressor.releaseMs,
                        mapping: .logarithmic(15.0...1_500.0),
                        defaultValue: 140.0,
                        valueString: String(format: "%.0f ms", compressor.releaseMs),
                        accent: accent,
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "SC HPF",
                        value: $compressor.sidechainHPFHz,
                        mapping: .logarithmic(20.0...600.0),
                        defaultValue: 90.0,
                        valueString: String(format: "%.0f Hz", compressor.sidechainHPFHz),
                        accent: accent,
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Makeup",
                        value: $compressor.makeupDB,
                        range: -12.0...24.0,
                        defaultValue: 2.0,
                        valueString: String(format: "%+.1f dB", compressor.makeupDB),
                        accent: accent,
                        size: 34
                    )
                    Knob(
                        label: "Mix",
                        value: $compressor.mixPercent,
                        range: 0.0...100.0,
                        defaultValue: 100.0,
                        valueString: String(format: "%.0f %%", compressor.mixPercent),
                        accent: accent,
                        size: 34
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
