//
//  GraphicUI.swift
//  AUv3.EQ — 10-Band ISO Graphic EQ SwiftUI Console (`MUIE.Controls` & `MUIE.Panels`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI
import Visualizers

public struct GraphicEQView: View {
    @Bindable public var eq: GraphicEQ

    public init(eq: GraphicEQ) {
        self.eq = eq
    }

    public var body: some View {
        let curve = eq.responseCurveDB()

        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: eq.effectName,
                    isBypassed: $eq.isBypassed,
                    accentRole: .secondary,
                    onReset: { eq.resetFlat() }
                )

                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let _ = timeline.date
                    let specDB = eq.spectrumTap.computeLogSpectrumDB(
                        columns: 160,
                        freqRange: 20.0...20_000.0,
                        sampleRate: eq.sampleRate,
                        smoothing: 0.68
                    )
                    BodePlotView(
                        responseCurveDB: curve,
                        handles: .constant([]),
                        dbRange: -16.0...16.0,
                        freqRange: 20.0...20_000.0,
                        spectrumCurveDB: specDB,
                        spectrumDBRange: -84.0 ... -3.0,
                        isSpectrumActive: !eq.isBypassed,
                        isBypassed: eq.isBypassed
                    )
                }
                .frame(height: 82)
                .allowsHitTesting(false)

                HStack(spacing: 6) {
                    ForEach(0..<GraphicEQ.iso10FrequenciesHz.count, id: \.self) { idx in
                        Knob(
                            label: GraphicEQ.iso10ShortLabels[idx],
                            value: Binding(
                                get: { eq.bandGainsDB[idx] },
                                set: { eq.bandGainsDB[idx] = max(-15.0, min(15.0, $0)) }
                            ),
                            range: -15.0...15.0,
                            defaultValue: 0.0,
                            valueString: String(format: "%+.1f dB", eq.bandGainsDB[idx]),
                            accentRole: .secondary,
                            size: 28
                        )
                    }

                    Divider().frame(height: 52)

                    Knob(
                        label: "Output",
                        value: $eq.outputGainDB,
                        range: -18.0...18.0,
                        defaultValue: 0.0,
                        valueString: String(format: "%+.1f dB", eq.outputGainDB),
                        size: 32
                    )
                }
                .frame(maxWidth: .infinity)
            }
        }
    }
}
