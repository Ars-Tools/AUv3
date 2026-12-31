# AUv3 — Shared Real-Time Effector DSP & Theme-Adaptive UI Modules

`AUv3` provides modular, individually importable Swift 6.4 (`ApproachableConcurrency`) audio effector targets designed for injection into the Swift AUv3 signal path of multiple instruments (`Forte`, etc.) on **macOS 27+**, **Mac Catalyst 27+**, and **iOS 27+**.

All biquad sections use `MUTE.FSP.Model.Biquad`. Both EQs use `MUTE.KSP` for filtering. Other effects retain the shared `Accelerate.vDSP_biquadmD` engine. SwiftUI views delegate visual decoration to the host instrument via **`MUIE`** (`@Environment(\.instrumentTheme)`).

---

## Products & Targets

| SwiftPM Product | `import` Module | Path | Contents |
| :--- | :--- | :--- | :--- |
| **`AUv3.Effector`** | `import Effector` | `Effector/Sources` | `EffectProcessor` (`1..N` channel real-time injection, `AudioBufferList` & `MUTE.DSP.Stream` adapters), MIDI-agnostic `ParameterDescriptor` / external `MUCE.Signal` source assignment / `AUParameterGroup` builder, `MultiChannelBiquadEngine` (`MUTE.FSP.Model.Biquad` + `vDSP_biquadmD`), `BiquadResponse`, `EffectChain`, `EffectHeaderBar` |
| **`AUv3.EQ`** | `import EQ` | `EQ/Sources` | `ParametricEQ` + `ParametricEQView` (interactive `BodePlotView` + 5-band HPF/LSF/PEQ/HSF/LPF/Notch), `GraphicEQ` + `GraphicEQView` (10-band ISO octave EQ) |
| **`AUv3.Dynamics`** | `import Dynamics` | `Dynamics/Sources` | `Compressor` + `CompressorView` (soft-knee feed-forward bus compressor with `vDSP_biquadmD` sidechain HPF & live Gain Reduction meter) |
| **`AUv3.Modulation`** | `import Modulation` | `Modulation/Sources` | `Chorus` + `ChorusView` (cubic-interpolated quadrature chorus + warmth LPF), `Flanger` + `FlangerView` (bipolar regen comb flanger), `Phaser` + `PhaserView` (2/4/6/8-stage `Model.Biquad.APF` + `vDSP_biquadmD` all-pass phaser) |
| **`AUv3.Stage`** | `import Stage` | `Stage/Sources` | Recording geometry, microphone placement, room editor and linked or independent microphone channel strips |
| **`AUv3.Space`** | `import Space` | `Space/Sources` | `StereoDelay` + `StereoDelayView` (smoothed stereo / ping-pong delay with HPF+LPF loop), `Reverb` + `ReverbView` (pre-delay + 8-comb / 4-allpass Moorer-Schroeder concert hall reverb with air shelf) |

---

## Recording a physical instrument

Use **MUTE.PSP** to configure a RoomTransfer from point emitters, receiver poses and a room. Positions are in metres with Z up. Each frame supplies volume acceleration in m³/s² per emitter. The kernel adds pressure in Pa to planar buffers. Choose freeField to generate the direct path, or external with the same time advance as the instrument's direct solver. Prepare scene changes on a serial worker and keep the emitter count fixed during rendering.

Use **MUGE.Viewport** for the Metal surface, camera and picking. StageRenderer opens one encoder and passes it to the instrument's InstrumentRenderer implementation. The instrument draws its snapshot and leaves the encoder open for the room and microphone geometry. Set the same StageLayout and receiver coordinates on RoomPanel and RecordingGeometry. MicrophoneHandles accepts instrument-specific movement bounds and colors. SwiftUI controls use the host's instrumentTheme.

Prepare MicrophoneRack before rendering and pass normalized microphone buffers to it after the pressure conversion. The first channel owns the linked processing settings. Effect addresses start at 1000 and 1200 for the first microphone, then at 2000 and 2200 with a stride of 300 for each additional microphone. Preset storage and undo belong to the host.

## EQ rendering

The parametric and graphic EQs publish the six original FSP coefficients per section, including `a₀`. The KSP filter bank applies the latest complete snapshot at the next active `process` call with no band interpolation or output crossfade. Multiple edits between calls can coalesce. The caller must split rendering at event offsets for changes within a block.

Output trim retains its separate 5 ms linear amplitude ramp. Hard bypass leaves audio untouched and suspends DSP, including filter history and the trim ramp. Call `reset()` to clear history on the next active render.

## Building & Testing

```bash
swift test
```
