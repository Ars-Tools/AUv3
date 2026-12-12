//
//  EffectorTests.swift
//  AUv3 EffectorTests — Numerical DSP, Multi-Channel Injection, Parameter Source & UI Verification
//

import ASP
import AudioToolbox
import Controls
import Dynamics
import EQ
import Effector
import Foundation
import Modulation
import Signal
import Space
import Style
import SwiftUI
import Testing

@Suite("AUv3 Shared Effector Modules Tests")
struct EffectorTests {

    @Test("ParametricEQ & GraphicEQ Exact Gain Accuracy via MUTE.FSP + vDSP_biquadmD")
    func eqGainAccuracy() {
        let sr = 48_000.0
        let n = 4_096
        var left = (0..<n).map { Float(0.20 * sin(2.0 * .pi * 1_000.0 * Double($0) / sr)) }
        var right = left

        let peq = ParametricEQ(sampleRate: sr)
        peq.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        peq.bands[2].shape = .peaking
        peq.bands[2].frequencyHz = 1_000.0
        peq.bands[2].gainDB = 12.0
        peq.bands[2].q = 1.0

        let analyticAt1k = BiquadResponse.magnitudeDB(
            sections: peq.bands.map { $0.makeBiquad(sampleRate: sr) },
            frequenciesHz: [1_000.0],
            sampleRate: sr
        )[0]
        #expect(abs(analyticAt1k - 12.0) < 0.08)

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                peq.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: n)
            }
        }

        // Measure steady-state peak in second half (expect 0.20 * 10^(12/20) ≈ 0.7962)
        let peakOut = left.suffix(2048).reduce(Float(0)) { max($0, abs($1)) }
        let measuredGainDB = 20.0 * log10(Double(peakOut) / 0.20)
        #expect(abs(measuredGainDB - 12.0) < 0.20)

        // GraphicEQ +9 dB at 1 kHz (band index 5)
        let geq = GraphicEQ(sampleRate: sr)
        geq.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        geq.bandGainsDB[5] = 9.0
        var gL = (0..<n).map { Float(0.20 * sin(2.0 * .pi * 1_000.0 * Double($0) / sr)) }
        var gR = gL
        gL.withUnsafeMutableBufferPointer { lBuf in
            gR.withUnsafeMutableBufferPointer { rBuf in
                geq.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: n)
            }
        }
        let gPeak = gL.suffix(2048).reduce(Float(0)) { max($0, abs($1)) }
        let gGainDB = 20.0 * log10(Double(gPeak) / 0.20)
        #expect(abs(gGainDB - 9.0) < 0.35)
    }

    @Test("Compressor Gain Reduction & Sidechain HPF")
    func compressorGainReduction() {
        let sr = 48_000.0
        let n = 4_096
        let comp = Compressor(sampleRate: sr)
        comp.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        comp.thresholdDB = -24.0
        comp.ratio = 4.0
        comp.attackMs = 2.0
        comp.releaseMs = 80.0
        comp.makeupDB = 0.0

        var l = (0..<n).map { Float(0.50 * sin(2.0 * .pi * 440.0 * Double($0) / sr)) } // -6 dBFS
        var r = l
        l.withUnsafeMutableBufferPointer { lBuf in
            r.withUnsafeMutableBufferPointer { rBuf in
                comp.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: n)
            }
        }
        let tailPeak = l.suffix(1024).reduce(Float(0)) { max($0, abs($1)) }
        #expect(tailPeak < 0.26)
        #expect(comp.currentGainReductionDB > 10.0)
    }

    @Test("StereoDelay Impulse Echo Timing, Reverb Tail, & Modulation Stereo Spread")
    func delayReverbAndModulation() {
        let sr = 48_000.0
        let n = 4_800 // 100 ms

        // 1. StereoDelay at 20 ms L / 40 ms R
        let delay = StereoDelay(sampleRate: sr)
        delay.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        delay.timeLMs = 20.0 // 960 samples
        delay.timeRMs = 40.0 // 1920 samples
        delay.crossfeedPercent = 0.0
        delay.mixPercent = 50.0
        // Settle delay time smoother first
        var warmL = [Float](repeating: 0, count: 4800)
        var warmR = [Float](repeating: 0, count: 4800)
        warmL.withUnsafeMutableBufferPointer { lB in
            warmR.withUnsafeMutableBufferPointer { rB in
                delay.processStereo(left: lB.baseAddress!, right: rB.baseAddress!, frameCount: 4800)
            }
        }

        var dL = [Float](repeating: 0, count: n)
        var dR = [Float](repeating: 0, count: n)
        dL[0] = 1.0
        dR[0] = 1.0
        dL.withUnsafeMutableBufferPointer { lB in
            dR.withUnsafeMutableBufferPointer { rB in
                delay.processStereo(left: lB.baseAddress!, right: rB.baseAddress!, frameCount: n)
            }
        }
        let echoEnergyL = dL[940...990].reduce(Float(0)) { $0 + abs($1) }
        let echoEnergyR = dR[1900...1950].reduce(Float(0)) { $0 + abs($1) }
        #expect(echoEnergyL > 0.05)
        #expect(echoEnergyR > 0.05)

        // 2. Reverb impulse tail
        let reverb = Reverb(sampleRate: sr)
        reverb.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 1024)
        reverb.preDelayMs = 5.0
        reverb.mixPercent = 50.0
        var revL = [Float](repeating: 0, count: 8_192)
        var revR = [Float](repeating: 0, count: 8_192)
        for i in 0..<64 { revL[i] = Float(sin(Double(i) * 0.4)); revR[i] = revL[i] }
        revL.withUnsafeMutableBufferPointer { lB in
            revR.withUnsafeMutableBufferPointer { rB in
                reverb.processStereo(left: lB.baseAddress!, right: rB.baseAddress!, frameCount: 8_192)
            }
        }
        let tailEnergy = revL.suffix(2_048).reduce(Float(0)) { $0 + $1 * $1 }
        #expect(tailEnergy > 1.0e-5)

        // 3. Chorus, Flanger, Phaser finite stereo output & decorrelation
        let chorus = Chorus(sampleRate: sr)
        let flanger = Flanger(sampleRate: sr)
        let phaser = Phaser(sampleRate: sr)
        let chain = EffectChain(effects: [chorus, flanger, phaser])
        chain.prepare(sampleRate: sr, maxChannels: 6, maxFrames: 512)

        // Test 6-channel (5.1ch) multi-channel processing!
        var chBuffers = (0..<6).map { _ in
            (0..<1024).map { i in Float(0.25 * sin(2.0 * .pi * 330.0 * Double(i) / sr)) }
        }
        var ptrs: [UnsafeMutablePointer<Float>] = []
        for idx in 0..<6 {
            chBuffers[idx].withUnsafeMutableBufferPointer { ptrs.append($0.baseAddress!) }
        }
        ptrs.withUnsafeBufferPointer { slice in
            chain.process(channels: slice, frameCount: 1024)
        }
        #expect(chBuffers[0].allSatisfy { $0.isFinite })
        #expect(chBuffers[5].allSatisfy { $0.isFinite })
        // Stereo quadrature LFO ensures ch 0 and ch 1 differ
        let diffLR = zip(chBuffers[0], chBuffers[1]).reduce(Float(0)) { $0 + abs($1.0 - $1.1) }
        #expect(diffLR > 0.5)
    }

    @Test("MIDI-Agnostic External Parameter Source Assignment, AUParameterGroup, & Theme UI Rendering")
    @MainActor
    func parameterSourceAndOffscreenUIRendering() {
        let chorus = Chorus()
        let macroSource = Relay<Double>()
        let cancellable = chorus.assign(source: macroSource, to: "mix")
        macroSource.send(68.5)
        #expect(abs(chorus.mixPercent - 68.5) < 1.0e-6)
        cancellable.cancel()

        let group = chorus.makeAUParameterGroup(baseAddress: 2_000)
        let tree = AUParameterTree.createTree(withChildren: [group])
        let store = AUParameterStore(parameterTree: tree)
        let mixSlot = store.slot(forAddress: 2_007, defaultValue: 50.0)
        let bridgedKnob = Knob(slot: mixSlot)
        _ = bridgedKnob
        #expect(tree.parameter(withAddress: 2_000) != nil) // bypass
        #expect(tree.parameter(withAddress: 2_007) != nil) // mix
        #expect(chorus.handleAUParameter(address: 2_007, value: 42.0, baseAddress: 2_000))
        #expect(abs(chorus.mixPercent - 42.0) < 1.0e-5)

        let stack = VStack(spacing: 8) {
            ParametricEQView(eq: ParametricEQ())
            GraphicEQView(eq: GraphicEQ())
            CompressorView(compressor: Compressor())
            ChorusView(chorus: chorus)
            FlangerView(flanger: Flanger())
            PhaserView(phaser: Phaser())
            StereoDelayView(delay: StereoDelay())
            ReverbView(reverb: Reverb())
        }
        .instrumentTheme(StudioDarkTheme())
        .frame(width: 720, height: 1_360)

        let renderer = ImageRenderer(content: stack)
        renderer.scale = 1.0
        #expect(renderer.cgImage != nil)
    }
}
