//
//  ReverbUI.swift
//  AUv3.Space — Theme-Adaptive Concert Hall Reverb SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct ReverbView: View {
    @Bindable public var reverb: Reverb

    public init(reverb: Reverb) {
        self.reverb = reverb
    }

    public var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: reverb.effectName,
                    isBypassed: $reverb.isBypassed,
                    accentRole: .primary,
                    onReset: { reverb.resetDefaults() }
                )

                HStack(spacing: 11) {
                    Knob(
                        label: "Pre-Delay",
                        value: $reverb.preDelayMs,
                        range: 0.0...150.0,
                        defaultValue: 20.0,
                        valueString: String(format: "%.0f ms", reverb.preDelayMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Decay",
                        value: $reverb.decaySeconds,
                        mapping: .logarithmic(0.20...18.0),
                        defaultValue: 2.4,
                        valueString: String(format: "%.2f s", reverb.decaySeconds),
                        accentRole: .primary,
                        size: 34
                    )
                    Knob(
                        label: "Hall Size",
                        value: $reverb.sizePercent,
                        range: 10.0...100.0,
                        defaultValue: 78.0,
                        valueString: String(format: "%.0f %%", reverb.sizePercent),
                        accentRole: .primary,
                        size: 34
                    )
                    Knob(
                        label: "HF Damp",
                        value: $reverb.dampingPercent,
                        range: 0.0...100.0,
                        defaultValue: 32.0,
                        valueString: String(format: "%.0f %%", reverb.dampingPercent),
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Diffusion",
                        value: $reverb.diffusionPercent,
                        range: 0.0...100.0,
                        defaultValue: 72.0,
                        valueString: String(format: "%.0f %%", reverb.diffusionPercent),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Low Cut",
                        value: $reverb.lowCutHz,
                        mapping: .logarithmic(20.0...800.0),
                        defaultValue: 110.0,
                        valueString: String(format: "%.0f Hz", reverb.lowCutHz),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Air Shelf",
                        value: $reverb.airShelfDB,
                        range: -15.0...9.0,
                        defaultValue: -1.5,
                        valueString: String(format: "%+.1f dB", reverb.airShelfDB),
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Mix",
                        value: $reverb.mixPercent,
                        range: 0.0...100.0,
                        defaultValue: 22.0,
                        valueString: String(format: "%.0f %%", reverb.mixPercent),
                        size: 34
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
