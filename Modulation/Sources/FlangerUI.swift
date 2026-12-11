//
//  FlangerUI.swift
//  AUv3.Modulation — Theme-Adaptive Jet Flanger SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct FlangerView: View {
    @Bindable public var flanger: Flanger

    public init(flanger: Flanger) {
        self.flanger = flanger
    }

    public var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: flanger.effectName,
                    isBypassed: $flanger.isBypassed,
                    accentRole: .secondary,
                    onReset: { flanger.resetDefaults() }
                )

                HStack(spacing: 14) {
                    Knob(
                        label: "Rate",
                        value: $flanger.rateHz,
                        mapping: .logarithmic(0.02...10.0),
                        defaultValue: 0.28,
                        valueString: String(format: "%.2f Hz", flanger.rateHz),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Depth",
                        value: $flanger.depthMs,
                        range: 0.0...6.0,
                        defaultValue: 2.4,
                        valueString: String(format: "%.2f ms", flanger.depthMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Manual",
                        value: $flanger.manualMs,
                        range: 0.3...10.0,
                        defaultValue: 2.8,
                        valueString: String(format: "%.2f ms", flanger.manualMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Regen",
                        value: $flanger.feedbackPercent,
                        range: -92.0...92.0,
                        defaultValue: 62.0,
                        valueString: String(format: "%+.0f %%", flanger.feedbackPercent),
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Width",
                        value: $flanger.stereoWidthPercent,
                        range: 0.0...100.0,
                        defaultValue: 100.0,
                        valueString: String(format: "%.0f %%", flanger.stereoWidthPercent),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Mix",
                        value: $flanger.mixPercent,
                        range: 0.0...100.0,
                        defaultValue: 45.0,
                        valueString: String(format: "%.0f %%", flanger.mixPercent),
                        size: 34
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
