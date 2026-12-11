//
//  DelayUI.swift
//  AUv3.Space — Theme-Adaptive Stereo Ping-Pong Delay SwiftUI Console (`MUIE`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI

public struct StereoDelayView: View {
    @Bindable public var delay: StereoDelay

    public init(delay: StereoDelay) {
        self.delay = delay
    }

    public var body: some View {
        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: delay.effectName,
                    isBypassed: $delay.isBypassed,
                    accentRole: .primary,
                    onReset: { delay.resetDefaults() }
                )

                HStack(spacing: 12) {
                    Knob(
                        label: "Time L",
                        value: $delay.timeLMs,
                        mapping: .logarithmic(5.0...2_000.0),
                        defaultValue: 375.0,
                        valueString: String(format: "%.0f ms", delay.timeLMs),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Time R",
                        value: $delay.timeRMs,
                        mapping: .logarithmic(5.0...2_000.0),
                        defaultValue: 500.0,
                        valueString: String(format: "%.0f ms", delay.timeRMs),
                        accentRole: .tertiary,
                        size: 34
                    )
                    Knob(
                        label: "Feedback",
                        value: $delay.feedbackPercent,
                        range: 0.0...92.0,
                        defaultValue: 38.0,
                        valueString: String(format: "%.0f %%", delay.feedbackPercent),
                        accentRole: .primary,
                        size: 34
                    )
                    Knob(
                        label: "Ping-Pong",
                        value: $delay.crossfeedPercent,
                        range: 0.0...100.0,
                        defaultValue: 25.0,
                        valueString: String(format: "%.0f %%", delay.crossfeedPercent),
                        accentRole: .primary,
                        size: 34
                    )
                    Knob(
                        label: "Low Cut",
                        value: $delay.lowCutHz,
                        mapping: .logarithmic(20.0...1_500.0),
                        defaultValue: 140.0,
                        valueString: String(format: "%.0f Hz", delay.lowCutHz),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "High Cut",
                        value: $delay.highCutHz,
                        mapping: .logarithmic(800.0...20_000.0),
                        defaultValue: 6_200.0,
                        valueString: delay.highCutHz >= 1_000
                            ? String(format: "%.1f kHz", delay.highCutHz * 0.001)
                            : String(format: "%.0f Hz", delay.highCutHz),
                        accentRole: .secondary,
                        size: 34
                    )
                    Knob(
                        label: "Mix",
                        value: $delay.mixPercent,
                        range: 0.0...100.0,
                        defaultValue: 25.0,
                        valueString: String(format: "%.0f %%", delay.mixPercent),
                        size: 34
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
