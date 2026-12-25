---
description: Modular effector architecture, MUTE.KSP and vDSP_biquadmD DSP rules, and MUIE theme separation invariants for AUv3.
---

# AUv3 Agent Handoff & Engineering Rules

## 1. Modular Target Design & Unprefixed Naming
- Keep targets granular (`<TargetName>/{Sources,Tests}`), with **no `AUv3` prefix on type names**:
  - `Effector` (`AUv3.Effector`) — `EffectProcessor`, `ParameterDescriptor`, `MultiChannelBiquadEngine`, `BiquadResponse`, `EffectChain`, `EffectHeaderBar`
  - `EQ` (`AUv3.EQ`) — `ParametricEQ`, `ParametricEQView`, `GraphicEQ`, `GraphicEQView`
  - `Dynamics` (`AUv3.Dynamics`) — `Compressor`, `CompressorView` (default `meter: .vu` — a `MUIE.Visualizers` `VUMeterView` with an `IN` / `GR` / `OUT` source switch, `0 VU = -18 dBFS` RMS, `GR` reads `-gainReductionDB`, face set by the host via `.vuMeterStyle(_:)`; `meter: .tachometer` keeps the round `TachometerView` (`.tachometerStyle(_:)`); `meter: .compact` keeps a `SignalMeter` row; `meter: .strip` is a header-less 118 pt VU row for stacked multi-channel racks such as `Stage`'s `MicrophoneChannelView`). `Compressor` detects on the linked channel power average `Σ_c hpf(x_c)² / N` (per-channel SC HPF, so antiphase mics never cancel) and publishes lock-free block-RMS `currentInputLevelDBFS` / `currentOutputLevelDBFS` from the same power average (also while bypassed)
  - `Stage` (`AUv3.Stage`) — `MicrophoneRack` / `MicrophoneChannelView` hold only channel processing (gain, EQ, Comp, DC Cut, LFE); mic pickup patterns belong to the host's microphone inspector. When linked, strip 0 processes every mic and its `ParametricEQ(spectrumChannels:)` analyzer shows the mean per-mic power spectrum; the panel names a mic only when there is one
  - `Modulation` (`AUv3.Modulation`) — `Chorus`, `ChorusView`, `Flanger`, `FlangerView`, `Phaser`, `PhaserView`
  - `Space` (`AUv3.Space`) — `StereoDelay`, `StereoDelayView`, `Reverb`, `ReverbView`

## 2. Core Engineering Invariants
1. **`MUTE` Filter Foundation**:
   - Design all biquad sections with `MUTE.FSP.Model.Biquad` (`LPF`, `HPF`, `BPF`, `BSF`, `APF`, `LSF`, `HSF`, `PEQ`, where `ω₀ = f / sampleRate` in `[0 .. 0.5]`).
   - Parametric and graphic EQs use `MUTE.KSP` (`EQFilterBank`) with all six coefficients, including `a₀`, and hard bypass. Other effects use `Accelerate.vDSP_biquadmD` (`MultiChannelBiquadEngine`).
   - Always pass `.define("ACCELERATE_NEW_LAPACK")` and `.define("ACCELERATE_LAPACK_ILP64")` in `cSettings`.
2. **Real-Time Audio Safety (`1..N` Channels)**:
   - Pre-allocate KSP filter banks and coefficient rows, `vDSP_biquadm_SetupD` objects, delay rings, and `Float64` conversion buffers inside `prepare(sampleRate:maxChannels:maxFrames:)`.
   - `process(channels:frameCount:)` must be **100% allocation-free, lock-free, and multi-channel (`1..N`) safe**. Use double-buffered parameter/coefficient snapshots swapped via `Synchronization.Atomic`.
3. **MIDI-Agnostic Parameter Source Assignment**:
   - Effectors must **never** parse or depend on MIDI directly. Expose parameters via `parameterDescriptors`, `setParameterValue(_:for:)`, `assign(source:to:)` (`MUCE.Signal<Double>`), and `makeAUParameterGroup(baseAddress:)`.
   - Note: Do not depend on `MUTE.ASP` until the Swift 6.4 compiler crash on noncopyable `AVAudioConverter` in `ASP/Sources/IO+Buffer.swift` is resolved; use `MUTE.DSP`, `MUTE.ESP`, and `MUTE.FSP`.
4. **Layout in `AUv3`, Visual Decoration in Host App (`MUIE`)**:
   - Define control layout and interaction inside `*UI.swift` using `MUIE` (`Panel`, `Knob`, `Controls.Slider`, `TabButton`, `PushButton`, `MenuLabel`, `SignalMeter`, `BodePlotView`), reading all colors, fonts, and corner radii from `@Environment(\.instrumentTheme)`. Never hardcode instrument-specific colors, and keep all UI text strictly in English.

## 3. Verification Commands
```bash
swift test --package-path /Users/Kota/Sites/Ars/AUv3
```
*(In sandboxed agent sessions, pass `--disable-sandbox --scratch-path /tmp/auv3_build`.)*
