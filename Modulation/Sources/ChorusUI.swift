//
//  ChorusUI.swift
//  AUv3.Modulation — Theme-Adaptive Ensemble Chorus SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct ChorusView: View {
    @Bindable public var chorus: Chorus

    public init(chorus: Chorus) {
        self.chorus = chorus
    }

    public var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: chorus.effectName,
                    isBypassed: $chorus.isBypassed,
                    accentRole: .secondary,
                    onReset: { chorus.resetDefaults() }
                )

                HStack(spacing: 12) {
                    Knob(
                        label: "Rate",
                        value: $chorus.rateHz,
                        mapping: .logarithmic(0.05...8.0),
                        defaultValue: 0.65,
                        valueString: String(format: "%.2f Hz", chorus.rateHz),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Depth",
                        value: $chorus.depthMs,
                        range: 0.0...12.0,
                        defaultValue: 4.2,
                        valueString: String(format: "%.1f ms", chorus.depthMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Pre-Delay",
                        value: $chorus.centerDelayMs,
                        range: 3.0...35.0,
                        defaultValue: 14.0,
                        valueString: String(format: "%.1f ms", chorus.centerDelayMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Feedback",
                        value: $chorus.feedbackPercent,
                        range: -75.0...75.0,
                        defaultValue: 15.0,
                        valueString: String(format: "%+.0f %%", chorus.feedbackPercent),
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Warmth",
                        value: $chorus.toneLPFHz,
                        mapping: .logarithmic(800.0...20_000.0),
                        defaultValue: 7_500.0,
                        valueString: chorus.toneLPFHz >= 1_000
                            ? String(format: "%.1f kHz", chorus.toneLPFHz * 0.001)
                            : String(format: "%.0f Hz", chorus.toneLPFHz),
                        accentRole: .primary,
                        size: 34
                    )
                    Knob(
                        label: "Width",
                        value: $chorus.stereoWidthPercent,
                        range: 0.0...100.0,
                        defaultValue: 100.0,
                        valueString: String(format: "%.0f %%", chorus.stereoWidthPercent),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Mix",
                        value: $chorus.mixPercent,
                        range: 0.0...100.0,
                        defaultValue: 35.0,
                        valueString: String(format: "%.0f %%", chorus.mixPercent),
                        size: 34
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
