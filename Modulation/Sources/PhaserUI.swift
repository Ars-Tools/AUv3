//
//  PhaserUI.swift
//  AUv3.Modulation — Theme-Adaptive Multi-Stage All-Pass Phaser SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct PhaserView: View {
    @Bindable public var phaser: Phaser

    public init(phaser: Phaser) {
        self.phaser = phaser
    }

    public var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: phaser.effectName,
                    isBypassed: $phaser.isBypassed,
                    accentRole: .tertiary,
                    onReset: { phaser.resetDefaults() }
                )

                HStack(spacing: 10) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 4) {
                            ForEach([2, 4, 6, 8], id: \.self) { st in
                                TabButton(
                                    title: "\(st)P",
                                    isSelected: phaser.stageCount == st,
                                    accentRole: .tertiary
                                ) {
                                    phaser.stageCount = st
                                }
                            }
                        }
                    }

                    Spacer(minLength: 4)

                    HStack(spacing: 12) {
                        Knob(
                            label: "Rate",
                            value: $phaser.rateHz,
                            mapping: .logarithmic(0.03...8.0),
                            defaultValue: 0.40,
                            valueString: String(format: "%.2f Hz", phaser.rateHz),
                            accentRole: .tertiary,
                            size: 34
                        )
                        Knob(
                            label: "Sweep",
                            value: $phaser.depthOctaves,
                            range: 0.0...4.0,
                            defaultValue: 2.2,
                            valueString: String(format: "%.1f oct", phaser.depthOctaves),
                            accentRole: .tertiary,
                            size: 34
                        )
                        Knob(
                            label: "Center",
                            value: $phaser.centerHz,
                            mapping: .logarithmic(120.0...4_500.0),
                            defaultValue: 850.0,
                            valueString: String(format: "%.0f Hz", phaser.centerHz),
                            accentRole: .secondary,
                            size: 34
                        )
                        Knob(
                            label: "Notch Q",
                            value: $phaser.resonanceQ,
                            range: 0.25...4.0,
                            defaultValue: 0.75,
                            valueString: String(format: "%.2f", phaser.resonanceQ),
                            accentRole: .secondary,
                            size: 34
                        )
                        Knob(
                            label: "Feedback",
                            value: $phaser.feedbackPercent,
                            range: -85.0...85.0,
                            defaultValue: 45.0,
                            valueString: String(format: "%+.0f %%", phaser.feedbackPercent),
                            accentRole: .tertiary,
                            size: 34
                        )
                        Knob(
                            label: "Mix",
                            value: $phaser.mixPercent,
                            range: 0.0...100.0,
                            defaultValue: 50.0,
                            valueString: String(format: "%.0f %%", phaser.mixPercent),
                            size: 34
                        )
                    }
                }
            }
        }
    }
}
