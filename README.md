# AUv3 — Shared Real-Time Effector DSP & Theme-Adaptive UI Modules

`AUv3` provides modular, individually importable Swift 6.4 (`ApproachableConcurrency`) audio effector targets designed for injection into the Swift AUv3 signal path of multiple instruments (`Forte`, etc.) on **macOS 27+** and **iOS 27+**.

All biquad sections use `MUTE.FSP.Model.Biquad`. Both EQs use `MUTE.KSP` for filtering. Other effects retain the shared `Accelerate.vDSP_biquadmD` engine. SwiftUI views delegate visual decoration to the host instrument via **`MUIE`** (`@Environment(\.instrumentTheme)`).

---

## Products & Targets

| SwiftPM Product | `import` Module | Path | Contents |
| :--- | :--- | :--- | :--- |
| **`AUv3.Effector`** | `import Effector` | `Effector/Sources` | `EffectProcessor` (`1..N` channel real-time injection, `AudioBufferList` & `MUTE.DSP.Stream` adapters), MIDI-agnostic `ParameterDescriptor` / external `Publisher` source assignment / `AUParameterGroup` builder, `MultiChannelBiquadEngine` (`MUTE.FSP.Model.Biquad` + `vDSP_biquadmD`), `BiquadResponse`, `EffectChain`, `EffectHeaderBar` |
| **`AUv3.EQ`** | `import EQ` | `EQ/Sources` | `ParametricEQ` + `ParametricEQView` (interactive `BodePlotView` + 5-band HPF/LSF/PEQ/HSF/LPF/Notch), `GraphicEQ` + `GraphicEQView` (10-band ISO octave EQ) |
| **`AUv3.Dynamics`** | `import Dynamics` | `Dynamics/Sources` | `Compressor` + `CompressorView` (soft-knee feed-forward bus compressor with `vDSP_biquadmD` sidechain HPF & live Gain Reduction meter) |
| **`AUv3.Modulation`** | `import Modulation` | `Modulation/Sources` | `Chorus` + `ChorusView` (cubic-interpolated quadrature chorus + warmth LPF), `Flanger` + `FlangerView` (bipolar regen comb flanger), `Phaser` + `PhaserView` (2/4/6/8-stage `Model.Biquad.APF` + `vDSP_biquadmD` all-pass phaser) |
| **`AUv3.Space`** | `import Space` | `Space/Sources` | `StereoDelay` + `StereoDelayView` (smoothed stereo / ping-pong delay with HPF+LPF loop), `Reverb` + `ReverbView` (pre-delay + 8-comb / 4-allpass Moorer-Schroeder concert hall reverb with air shelf) |

---

## EQ rendering

The parametric and graphic EQs publish the six original FSP coefficients per section, including `a₀`. The KSP filter bank applies the latest complete snapshot at the next active `process` call with no band interpolation or output crossfade. Multiple edits between calls can coalesce. The caller must split rendering at event offsets for changes within a block.

Output trim retains its separate 5 ms linear amplitude ramp. Hard bypass leaves audio untouched and suspends DSP, including filter history and the trim ramp. Call `reset()` to clear history on the next active render.

## Building & Testing

```bash
swift test
```
