//
//  Phase4AuditTests.swift
//  AUv3 EffectorTests — Adversarial Phase 4 DSP, Acoustics, Precision & Concurrency Regression Suite
//

import Auxiliary
import DSP
import Dynamics
import FSP
import Foundation
import Modulation
import Space
import Testing
@testable import EQ
@testable import Effector

@Suite("Phase 4 Audit Regression Suite")
struct Phase4AuditTests {

    @Test("Declarative @PipeBuilder EffectStage Chain & Lock-Free EffectChain Zero Dry Dropout")
    func pipeBuilderChainAndLockFreeEffectChain() async throws {
        let sr = 48_000.0
        let cap = 256

        let eq = ParametricEQ(sampleRate: sr)
        eq.bands[2].frequencyHz = 1_000.0
        eq.bands[2].gainDB = 6.0
        let comp = Compressor(sampleRate: sr)
        comp.isBypassed = true
        let chorus = Chorus(sampleRate: sr)
        chorus.mixPercent = 20.0
        let reverb = Reverb(sampleRate: sr)
        reverb.mixPercent = 15.0

        // 1. Native MUTE.DSP @PipeBuilder chain using `EffectStage`
        let pipeGraph = Pipe(AnyStream(DSP.input(Float32.self, count: 2))) {
            EffectStage(eq)
            EffectStage(comp)
            EffectStage(chorus)
            EffectStage(reverb)
        }
        let kernel = try pipeGraph(sampleRate: sr, capacity: cap)
        let ws = kernel.makeWorkspace()

        var l = (0..<cap).map { Float(0.20 * sin(2.0 * .pi * 1_000.0 * Double($0) / sr)) }
        var r = l
        l.withUnsafeMutableBufferPointer { lb in
            r.withUnsafeMutableBufferPointer { rb in
                let ptrs = [lb.baseAddress!, rb.baseAddress!]
                ptrs.withUnsafeBufferPointer { table in
                    let outPlanes = PlanarMutableBuffer<Float32>.planes(
                        pointers: table.baseAddress!, channelCount: 2, frameCount: cap
                    )
                    kernel(
                        sampleTime: 0, frameCount: cap,
                        inputs: PlanarBuffer(outPlanes), workspace: ws, into: outPlanes
                    )
                }
            }
        }
        #expect(l.allSatisfy { $0.isFinite } && r.allSatisfy { $0.isFinite })
        #expect(l.reduce(Float(0), { max($0, abs($1)) }) > 0.24)

        // 2. Lock-free EffectChain: concurrent `setEffects` edits NEVER drop out to raw 1.0 dry amplitude!
        let attenEQ1 = ParametricEQ(sampleRate: sr)
        attenEQ1.outputGainDB = -12.0 // linear ~0.251
        let attenEQ2 = ParametricEQ(sampleRate: sr)
        attenEQ2.outputGainDB = -12.0

        let chain = EffectChain(effects: [attenEQ1])
        chain.prepare(sampleRate: sr, maxChannels: 4, maxFrames: 128)
        // Settle initial trim
        var warm = [Float](repeating: 0.80, count: 512)
        warm.withUnsafeMutableBufferPointer { wb in
            var p = wb.baseAddress!
            withUnsafePointer(to: &p) { chain.process(channels: UnsafeBufferPointer(start: $0, count: 1), frameCount: 512) }
        }

        let stopFlag = ScalarMailbox<Bool>(false)
        let writerTask = Task.detached {
            var toggle = false
            while !stopFlag.read() {
                toggle.toggle()
                chain.setEffects(toggle ? [attenEQ1] : [attenEQ2])
            }
        }

        var maxObservedSample: Float = 0.0
        for _ in 0..<400 {
            var block = [Float](repeating: 0.80, count: 128)
            block.withUnsafeMutableBufferPointer { bb in
                var p = bb.baseAddress!
                withUnsafePointer(to: &p) {
                    chain.process(channels: UnsafeBufferPointer(start: $0, count: 1), frameCount: 128)
                }
            }
            for s in block {
                if abs(s) > maxObservedSample { maxObservedSample = abs(s) }
            }
        }
        stopFlag.write(true)
        await writerTask.value

        // If `trylock` had ever failed and dropped dry, `maxObservedSample` would jump to `0.80`!
        // With `-12 dB` trim (`0.80 * 0.2512 ≈ 0.201`), every single block stays attenuated (< 0.25)!
        #expect(maxObservedSample < 0.25, "EffectChain dropped dry under contention: \(maxObservedSample)")
    }

    @Test("Reverb True Schroeder All-Pass Energy Invariance, SR-Invariant HF Damping & Glitch-Free Size Sweep")
    func reverbUnityAllPassSampleRateInvarianceAndSmoothSize() {
        let sr = 48_000.0
        let frames = 16_384

        // 1. Diffusion 0%, 50%, 100% must preserve total wet energy within < 1.5 dB (was 81 dB swing!)
        var energies: [Double] = []
        for diff in [0.0, 50.0, 100.0] {
            let rev = Reverb(sampleRate: sr)
            rev.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
            rev.preDelayMs = 2.0
            rev.decaySeconds = 2.0
            rev.dampingPercent = 0.0
            rev.lowCutHz = 20.0
            rev.airShelfDB = 0.0
            rev.diffusionPercent = diff
            rev.mixPercent = 100.0

            var l = [Float](repeating: 0, count: frames)
            var r = [Float](repeating: 0, count: frames)
            l[0] = 1.0; r[0] = 1.0
            l.withUnsafeMutableBufferPointer { lb in
                r.withUnsafeMutableBufferPointer { rb in
                    rev.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frames)
                }
            }
            let e = zip(l, r).reduce(0.0) { $0 + Double($1.0 * $1.0 + $1.1 * $1.1) }
            energies.append(e)
        }
        let minE = energies.min() ?? 1e-12
        let maxE = energies.max() ?? 1.0
        let spreadDB = 10.0 * log10(maxE / max(1e-12, minE))
        #expect(spreadDB < 1.5, "Schroeder all-pass energy varied by \(spreadDB) dB across Diffusion 0..100%")

        // 2. Sample-rate-invariant HF damping between 48 kHz and 96 kHz on a 7.5 kHz burst
        func hfDecayRatioDB(sampleRate fs: Double) -> Double {
            let totalFrames = Int(fs * 0.90)
            let burstFrames = Int(fs * 0.015)
            let rev = Reverb(sampleRate: fs)
            rev.prepare(sampleRate: fs, maxChannels: 2, maxFrames: 2048)
            rev.preDelayMs = 5.0
            rev.decaySeconds = 2.2
            rev.dampingPercent = 65.0
            rev.airShelfDB = 0.0
            rev.mixPercent = 100.0

            var l = [Float](repeating: 0, count: totalFrames)
            var r = [Float](repeating: 0, count: totalFrames)
            for i in 0..<burstFrames {
                let s = Float(0.5 * sin(2.0 * .pi * 7_500.0 * Double(i) / fs))
                l[i] = s; r[i] = s
            }
            l.withUnsafeMutableBufferPointer { lb in
                r.withUnsafeMutableBufferPointer { rb in
                    rev.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: totalFrames)
                }
            }
            let w1 = Int(fs * 0.10)..<Int(fs * 0.25)
            let w2 = Int(fs * 0.45)..<Int(fs * 0.65)
            let rms1 = sqrt(l[w1].reduce(0.0) { $0 + Double($1 * $1) } / Double(w1.count))
            let rms2 = sqrt(l[w2].reduce(0.0) { $0 + Double($1 * $1) } / Double(w2.count))
            return 20.0 * log10(max(1e-12, rms2) / max(1e-12, rms1))
        }

        let decay48 = hfDecayRatioDB(sampleRate: 48_000.0)
        let decay96 = hfDecayRatioDB(sampleRate: 96_000.0)
        #expect(decay48 < -8.0 && decay96 < -8.0)
        #expect(abs(decay48 - decay96) < 3.0, "HF decay differed between 48k (\(decay48) dB) and 96k (\(decay96) dB)")

        // 3. Live continuous `Hall Size` sweep produces finite, click-free output
        let sweepRev = Reverb(sampleRate: sr)
        sweepRev.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 128)
        sweepRev.mixPercent = 60.0
        var prevSample: Float = 0.0
        var maxStep: Float = 0.0
        for b in 0..<80 {
            sweepRev.sizePercent = 15.0 + Double(b) * 1.0
            var l = (0..<64).map { i in Float(0.15 * sin(2.0 * .pi * 330.0 * Double(b * 64 + i) / sr)) }
            var r = l
            l.withUnsafeMutableBufferPointer { lb in
                r.withUnsafeMutableBufferPointer { rb in
                    sweepRev.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 64)
                }
            }
            for s in l {
                #expect(s.isFinite)
                if b > 2 { maxStep = max(maxStep, abs(s - prevSample)) }
                prevSample = s
            }
        }
        #expect(maxStep < 0.25)
    }

    @Test("Phaser Mix=100% Deep Spectral Notches & Zero 32-Sample ZOH Staircase Aliasing")
    func phaserFullMixNotchesAndSmoothSampleFeedback() {
        let sr = 48_000.0
        let phaser = Phaser(sampleRate: sr)
        phaser.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        phaser.stageCount = 2 // Single 180-deg all-pass notch right at centerHz!
        phaser.centerHz = 1_000.0
        phaser.resonanceQ = 0.7071
        phaser.depthOctaves = 0.0
        phaser.rateHz = 0.03
        phaser.feedbackPercent = 0.0
        phaser.mixPercent = 100.0 // Previously produced 0 dB flat all-pass; now produces deep notch at 1 kHz!

        func steadyPeakGain(freqHz: Double) -> Double {
            phaser.reset()
            let n = 4_096
            var l = (0..<n).map { Float(0.40 * sin(2.0 * .pi * freqHz * Double($0) / sr)) }
            var r = l
            l.withUnsafeMutableBufferPointer { lb in
                r.withUnsafeMutableBufferPointer { rb in
                    phaser.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: n)
                }
            }
            let pk = l.suffix(2_048).reduce(Float(0)) { max($0, abs($1)) }
            return 20.0 * log10(max(1e-9, Double(pk)) / 0.40)
        }

        // With stageCount = 2 (two 2nd-order APFs = 4 poles), 1 kHz is the -360 deg center peak and the -180 deg notch sits near ~520 Hz!
        let notchGainDB = steadyPeakGain(freqHz: 525.0)
        let passGainDB = steadyPeakGain(freqHz: 80.0)
        #expect(notchGainDB < -18.0, "Phaser Mix=100% failed to notch: \(notchGainDB) dB")
        #expect(abs(passGainDB) < 1.5, "Phaser passband deviated: \(passGainDB) dB")

        // Verify true 1-sample feedback has no 32-sample block-boundary staircase jump
        let fbPhaser = Phaser(sampleRate: sr)
        fbPhaser.prepare(sampleRate: sr, maxChannels: 1, maxFrames: 1024)
        fbPhaser.stageCount = 6
        fbPhaser.feedbackPercent = 80.0
        fbPhaser.rateHz = 1.2
        fbPhaser.depthOctaves = 2.5
        fbPhaser.mixPercent = 100.0

        let len = 2_048
        var sig = (0..<len).map { Float(0.35 * sin(2.0 * .pi * 180.0 * Double($0) / sr)) }
        sig.withUnsafeMutableBufferPointer { sb in
            var p = sb.baseAddress!
            withUnsafePointer(to: &p) {
                fbPhaser.process(channels: UnsafeBufferPointer(start: $0, count: 1), frameCount: len)
            }
        }
        #expect(sig.allSatisfy { $0.isFinite })
        var boundarySecondDiffMax: Float = 0
        var interiorSecondDiffMean: Float = 0
        var interiorCount = 0
        for i in 256..<(len - 1) {
            let d2 = abs(sig[i + 1] - 2.0 * sig[i] + sig[i - 1])
            if i % 32 == 0 {
                boundarySecondDiffMax = max(boundarySecondDiffMax, d2)
            } else {
                interiorSecondDiffMean += d2
                interiorCount += 1
            }
        }
        interiorSecondDiffMean /= Float(max(1, interiorCount))
        #expect(boundarySecondDiffMax < 4.0 * interiorSecondDiffMean + 0.005)
    }

    @Test("StereoDelay True Asymmetric Ping-Pong When Time L == Time R & Compressor Bass Ripple Suppression")
    func pingPongAlternationAndCompressorBassRipple() {
        let sr = 48_000.0

        // 1. StereoDelay with Time L == Time R == 20 ms (960 samples) & Ping-Pong = 100%
        let delay = StereoDelay(sampleRate: sr)
        delay.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 2048)
        delay.timeLMs = 20.0
        delay.timeRMs = 20.0
        delay.feedbackPercent = 65.0
        delay.crossfeedPercent = 100.0
        delay.lowCutHz = 20.0
        delay.highCutHz = 20_000.0
        delay.mixPercent = 100.0

        // Settle delay smoother
        var zL = [Float](repeating: 0, count: 2048), zR = zL
        zL.withUnsafeMutableBufferPointer { lb in
            zR.withUnsafeMutableBufferPointer { rb in
                delay.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 2048)
            }
        }

        let n = 3_200
        var dL = [Float](repeating: 0, count: n)
        var dR = [Float](repeating: 0, count: n)
        for k in 0..<16 { dL[k] = 0.8; dR[k] = 0.8 } // Centered mono pulse!
        dL.withUnsafeMutableBufferPointer { lb in
            dR.withUnsafeMutableBufferPointer { rb in
                delay.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: n)
            }
        }
        let bounce1L = dL[940...1000].reduce(Float(0)) { $0 + abs($1) }
        let bounce1R = dR[940...1000].reduce(Float(0)) { $0 + abs($1) }
        let bounce2L = dL[1900...1960].reduce(Float(0)) { $0 + abs($1) }
        let bounce2R = dR[1900...1960].reduce(Float(0)) { $0 + abs($1) }

        // Bounce 1 (~20 ms) must ping Left; Bounce 2 (~40 ms) must pong Right!
        #expect(bounce1L > 2.0 && bounce1R < 0.05 * bounce1L)
        #expect(bounce2R > 1.0 && bounce2L < 0.05 * bounce2R)

        // 2. Compressor low piano E1 (41.2 Hz) with fast 15 ms release: 5 ms RMS pre-window suppresses 3rd-harmonic THD
        func measure3rdHarmonicRatio(rmsWindowMs: Double) -> Double {
            let f0 = 41.2034
            let len = 16_384
            let comp = Compressor(sampleRate: sr)
            comp.prepare(sampleRate: sr, maxChannels: 1, maxFrames: 1024)
            comp.thresholdDB = -24.0
            comp.ratio = 8.0
            comp.kneeDB = 0.0
            comp.attackMs = 2.0
            comp.releaseMs = 15.0
            comp.sidechainHPFHz = 20.0
            comp.rmsWindowMs = rmsWindowMs

            var buf = (0..<len).map { Float(0.60 * sin(2.0 * .pi * f0 * Double($0) / sr)) }
            buf.withUnsafeMutableBufferPointer { bb in
                var p = bb.baseAddress!
                withUnsafePointer(to: &p) {
                    comp.process(channels: UnsafeBufferPointer(start: $0, count: 1), frameCount: len)
                }
            }
            // Measure DFT magnitude at f0 and 3*f0 over final 8192 steady-state samples
            let tailStart = len - 8_192
            let mCount = 8_192
            func mag(at freq: Double) -> Double {
                var re = 0.0, im = 0.0
                for nIdx in 0..<mCount {
                    let w = 0.5 * (1.0 - cos(2.0 * .pi * Double(nIdx) / Double(mCount - 1)))
                    let s = Double(buf[tailStart + nIdx]) * w
                    let ang = 2.0 * .pi * freq * Double(nIdx) / sr
                    re += s * cos(ang)
                    im -= s * sin(ang)
                }
                return hypot(re, im)
            }
            return mag(at: 3.0 * f0) / max(1e-12, mag(at: f0))
        }

        let thd3Raw = measure3rdHarmonicRatio(rmsWindowMs: 0.0)
        let thd3RMS = measure3rdHarmonicRatio(rmsWindowMs: 5.0)
        #expect(thd3RMS < 0.45 * thd3Raw, "RMS pre-window did not reduce 41.2 Hz 3rd-harmonic distortion (\(thd3RMS) vs \(thd3Raw))")
    }

    @Test("TripleBufferMailbox Multi-Write Safety, First-Block Non-Identity, Active-Channel Biquads & NaN Recovery")
    func mailboxRapidWritesActiveChannelsAndNaNRecovery() {
        let sr = 48_000.0

        // 1. MultiChannelBiquadEngine: 5 rapid `updateSections` before block 0 must NOT render block 0 as identity!
        let bq = MultiChannelBiquadEngine(stages: 1, sampleRate: sr, maxChannels: 8, maxFrames: 256)
        for db in [3.0, -6.0, 9.0, -3.0, 12.0] {
            bq.updateSections([Model.Biquad.PEQ(ω₀: 1_000.0 / sr, Q: 1.0, dB: db)])
        }
        var blk0L = [Float](repeating: 0.2, count: 64)
        var blk0R = [Float](repeating: 0.2, count: 64)
        blk0L.withUnsafeMutableBufferPointer { lb in
            blk0R.withUnsafeMutableBufferPointer { rb in
                let ptrs = [lb.baseAddress!, rb.baseAddress!]
                ptrs.withUnsafeBufferPointer { bq.process(channels: $0, frameCount: 64) }
            }
        }
        // First sample of block 0 must immediately reflect +12 dB 1 kHz PEQ (`0.2 * 1.0944 = 0.21888 > 0.20` identity), AND process strictly 2 channels (not 8)!
        #expect(blk0L[0] > 0.215 && abs(blk0L[0] - 0.218884) < 0.001)
        #expect(bq.lastActiveChannelCount == 2)

        // 2. ParametricEQ & GraphicEQ prepared for 8 channels but called with 2 channels process strictly 2 channels
        let peq = ParametricEQ(sampleRate: sr)
        peq.prepare(sampleRate: sr, maxChannels: 8, maxFrames: 256)
        let geq = GraphicEQ(sampleRate: sr)
        geq.prepare(sampleRate: sr, maxChannels: 8, maxFrames: 256)
        blk0L.withUnsafeMutableBufferPointer { lb in
            blk0R.withUnsafeMutableBufferPointer { rb in
                peq.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 64)
                geq.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 64)
            }
        }
        #expect(peq.lastActiveChannelCount == 2 && geq.lastActiveChannelCount == 2)

        // 3. Inject NaN & +/-Inf into all 7 effectors, run `resetDefaults()` (7-8 rapid writes), and verify clean finite recovery!
        let allFX: [any EffectProcessor] = [
            peq, geq, Compressor(sampleRate: sr),
            Chorus(sampleRate: sr), Flanger(sampleRate: sr), Phaser(sampleRate: sr),
            StereoDelay(sampleRate: sr), Reverb(sampleRate: sr),
        ]
        for fx in allFX {
            fx.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 256)
            var poisonL = [Float](repeating: 0, count: 128)
            var poisonR = [Float](repeating: 0, count: 128)
            poisonL[0] = .nan; poisonL[1] = .infinity; poisonL[2] = -.infinity
            poisonR[0] = .nan; poisonR[1] = -.infinity
            poisonL.withUnsafeMutableBufferPointer { lb in
                poisonR.withUnsafeMutableBufferPointer { rb in
                    fx.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 128)
                }
            }
            #expect(poisonL.allSatisfy { $0.isFinite } && poisonR.allSatisfy { $0.isFinite }, "\(fx.effectID) leaked NaN/Inf")

            // Follow immediately with clean sine without calling `reset()` -> must stay finite and non-poisoned!
            var cleanL = (0..<256).map { Float(0.25 * sin(2.0 * .pi * 440.0 * Double($0) / sr)) }
            var cleanR = cleanL
            cleanL.withUnsafeMutableBufferPointer { lb in
                cleanR.withUnsafeMutableBufferPointer { rb in
                    fx.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: 256)
                }
            }
            #expect(cleanL.allSatisfy { $0.isFinite } && cleanR.allSatisfy { $0.isFinite }, "\(fx.effectID) failed post-NaN recovery")
            #expect(cleanL.contains { abs($0) > 0.05 }, "\(fx.effectID) muted permanently after NaN")
        }
    }
}
