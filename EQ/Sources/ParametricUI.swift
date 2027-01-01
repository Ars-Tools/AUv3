//
//  ParametricUI.swift
//  AUv3.EQ — Interactive Theme-Adaptive Parametric EQ View (`MUIE.Controls` & `MUIE.Panels`)
//

import Controls
import Effector
import Panels
import Style
import SwiftUI
import Visualizers

public struct ParametricEQView: View {
    @Bindable public var eq: ParametricEQ
    public var plotMinHeight: CGFloat
    public var plotMaxHeight: CGFloat
    public var isMasterBypassed: Bool
    public var accent: Color?
    /// Other channels' responses drawn underneath this EQ's editable curve.
    public var overlayCurves: [BodeOverlayCurve]
    /// Replaces the effect name in the header (e.g. the channel being edited).
    public var title: String?
    @State private var selectedBandIndex: Int = 0

    public init(
        eq: ParametricEQ,
        plotMinHeight: CGFloat = 128,
        plotMaxHeight: CGFloat = 220,
        isMasterBypassed: Bool = false,
        accent: Color? = nil,
        overlayCurves: [BodeOverlayCurve] = [],
        title: String? = nil
    ) {
        self.eq = eq
        self.overlayCurves = overlayCurves
        self.title = title
        self.plotMinHeight = plotMinHeight
        self.plotMaxHeight = plotMaxHeight
        self.isMasterBypassed = isMasterBypassed
        self.accent = accent
    }

    private func role(for idx: Int) -> AccentRole {
        switch idx % 3 {
        case 0: return .secondary
        case 1: return .primary
        default: return .tertiary
        }
    }

    public var body: some View {
        let curveDB = eq.responseCurveDB()
        let safeIdx = max(0, min(max(0, eq.bands.count - 1), selectedBandIndex))

        Panel {
            VStack(alignment: .leading, spacing: 10) {
                EffectHeaderBar(
                    title: title ?? eq.effectName,
                    isBypassed: $eq.isBypassed,
                    accent: accent,
                    onReset: { eq.resetDefaults() }
                )

                let effectivelyBypassed = isMasterBypassed || eq.isBypassed
                TimelineView(.animation(minimumInterval: 1.0 / 30.0)) { timeline in
                    let _ = timeline.date
                    let specDB = eq.spectrumTap.computeLogSpectrumDB(
                        columns: 160,
                        freqRange: ParametricBand.frequencyRangeHz,
                        sampleRate: eq.sampleRate,
                        smoothing: 0.68
                    )
                    BodePlotView(
                        responseCurveDB: curveDB,
                        handles: Binding(
                            get: {
                                eq.bands.map { b in
                                    BodeBandHandle(
                                        id: b.id,
                                        label: "\(b.id + 1)",
                                        frequencyHz: b.frequencyHz,
                                        gainDB: b.shape.usesGainDB ? b.gainDB : 0.0,
                                        isEnabled: b.isEnabled,
                                        isSelected: safeIdx == b.id,
                                        accentRole: role(for: b.id)
                                    )
                                }
                            },
                            set: { updated in
                                var bands = eq.bands
                                for handle in updated {
                                    guard let index = bands.firstIndex(where: { $0.id == handle.id }) else { continue }
                                    bands[index].isEnabled = handle.isEnabled
                                    bands[index].frequencyHz = max(ParametricBand.frequencyRangeHz.lowerBound, min(ParametricBand.frequencyRangeHz.upperBound, handle.frequencyHz))
                                    if bands[index].shape.usesGainDB {
                                        bands[index].gainDB = max(-24, min(24, handle.gainDB))
                                    }
                                }
                                if bands != eq.bands { eq.bands = bands }
                            }
                        ),
                        dbRange: -18.0...18.0,
                        freqRange: ParametricBand.frequencyRangeHz,
                        spectrumCurveDB: specDB,
                        spectrumDBRange: -84.0 ... -3.0,
                        isSpectrumActive: !effectivelyBypassed,
                        isBypassed: effectivelyBypassed,
                        curveAccent: accent,
                        onSelectHandle: { idx in
                            if eq.bands.indices.contains(idx) {
                                selectedBandIndex = idx
                            }
                        },
                        overlayCurves: overlayCurves
                    )
                }
                .frame(minHeight: plotMinHeight, maxHeight: plotMaxHeight)

                // Band Selector Strip + Focused Band Hardware Knobs
                HStack(spacing: 10) {
                    HStack(spacing: 4) {
                        ForEach(eq.bands.indices, id: \.self) { idx in
                            TabButton(
                                title: "B\(idx + 1)",
                                isSelected: safeIdx == idx,
                                accent: accent,
                                accentRole: role(for: idx)
                            ) {
                                selectedBandIndex = idx
                            }
                        }
                    }

                    if eq.bands.indices.contains(safeIdx) {
                        let band = eq.bands[safeIdx]
                        TabButton(
                            title: band.isEnabled ? "On" : "Off",
                            isSelected: band.isEnabled,
                            accent: accent,
                            accentRole: role(for: safeIdx)
                        ) {
                            eq.bands[safeIdx].isEnabled.toggle()
                        }

                        Menu {
                            ForEach(ParametricFilterShape.allCases) { s in
                                Button(s.label) {
                                    eq.bands[safeIdx].shape = s
                                }
                            }
                        } label: {
                            MenuLabel(band.shape.label, accent: accent, accentRole: role(for: safeIdx))
                                .frame(width: 96)
                        }
                        .buttonStyle(.plain)
                        .focusEffectDisabled()
                    }

                    Spacer(minLength: 4)

                    if eq.bands.indices.contains(safeIdx) {
                        let b = eq.bands[safeIdx]
                        HStack(spacing: 12) {
                            Knob(
                                label: "Freq",
                                value: Binding(
                                    get: { eq.bands[safeIdx].frequencyHz },
                                    set: { eq.bands[safeIdx].frequencyHz = $0 }
                                ),
                                mapping: .logarithmic(ParametricBand.frequencyRangeHz),
                                defaultValue: 1_000.0,
                                valueString: b.frequencyHz >= 1_000
                                    ? String(format: "%.2f kHz", b.frequencyHz * 0.001)
                                    : String(format: "%.0f Hz", b.frequencyHz),
                                accent: accent,
                                accentRole: role(for: safeIdx),
                                size: 34
                            )

                            Knob(
                                label: "Gain",
                                value: Binding(
                                    get: { eq.bands[safeIdx].gainDB },
                                    set: { eq.bands[safeIdx].gainDB = $0 }
                                ),
                                range: -24.0...24.0,
                                defaultValue: 0.0,
                                valueString: String(format: "%+.1f dB", b.gainDB),
                                accent: accent,
                                accentRole: role(for: safeIdx),
                                size: 34
                            )
                            .opacity(b.shape.usesGainDB ? 1.0 : 0.35)

                            Knob(
                                label: "Q",
                                value: Binding(
                                    get: { eq.bands[safeIdx].q },
                                    set: { eq.bands[safeIdx].q = $0 }
                                ),
                                mapping: .logarithmic(0.10...18.0),
                                defaultValue: 0.7071,
                                valueString: String(format: "%.2f", b.q),
                                accent: accent,
                                accentRole: role(for: safeIdx),
                                size: 34
                            )

                            Knob(
                                label: "Output",
                                value: $eq.outputGainDB,
                                range: -24.0...24.0,
                                defaultValue: 0.0,
                                valueString: String(format: "%+.1f dB", eq.outputGainDB),
                                accent: accent,
                                size: 34
                            )
                        }
                    }
                }
            }
        }
    }
}
