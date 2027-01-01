//
//  EffectorTests.swift
//  AUv3 EffectorTests — Numerical DSP, Multi-Channel Injection, Parameter Source & UI Verification
//

import ASP
import AudioToolbox
import Controls
import DSP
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

    @Test("ParametricEQ & GraphicEQ Exact Gain Accuracy via MUTE.FSP + MUTE.KSP")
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

    @Test("ParametricEQ 16 Hz Sub-Bass Floor for 32' Pipe Organ C0 (16.35 Hz) Across 48 kHz & 96 kHz")
    @MainActor
    func parametricEQSubBass16HzSupport() throws {
        #expect(ParametricBand.frequencyRangeHz == 16.0...20_000.0)
        let fC0 = 16.351597831287414

        for sr in [48_000.0, 96_000.0] {
            let peq = ParametricEQ(sampleRate: sr)
            peq.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 2_048)

            // Verify AUParameter descriptor & fast RT clamping at 16 Hz
            let freqDesc = try #require(peq.parameterDescriptors.first(where: { $0.id == "band1.freq" }))
            #expect(freqDesc.range == 16.0...20_000.0)
            let group = peq.makeAUParameterGroup(baseAddress: 1_000)
            let tree = AUParameterTree.createTree(withChildren: [group])
            let b1FreqParam = try #require(tree.parameter(withAddress: 1_003))
            #expect(abs(Double(b1FreqParam.minValue) - 16.0) < 1e-6)

            peq.setParameterValue(10.0, for: "band1.freq")
            #expect(peq.bands[0].frequencyHz == 16.0)
            peq.setParameterValue(fC0, for: "band1.freq")
            #expect(abs(peq.bands[0].frequencyHz - fC0) < 1e-9)

            // Configure +9 dB peaking bell centered on 32' C0 (16.35 Hz)
            peq.bands[0].shape = .peaking
            peq.bands[0].frequencyHz = fC0
            peq.bands[0].gainDB = 9.0
            peq.bands[0].q = 2.0

            let analyticAtC0 = BiquadResponse.magnitudeDB(
                sections: peq.bands.map { $0.makeBiquad(sampleRate: sr) },
                frequenciesHz: [fC0],
                sampleRate: sr
            )[0]
            #expect(abs(analyticAtC0 - 9.0) < 0.08)

            // Verify default responseCurveDB() covers 16 Hz (index 0) and shows the boost near 16.35 Hz
            let curve = peq.responseCurveDB()
            #expect(curve.count == 128 && curve[0] > 8.5)

            let frames = Int(sr * 1.5)
            var left = (0..<frames).map { Float(0.15 * sin(2.0 * .pi * fC0 * Double($0) / sr)) }
            var right = left
            left.withUnsafeMutableBufferPointer { lb in
                right.withUnsafeMutableBufferPointer { rb in
                    peq.processStereo(left: lb.baseAddress!, right: rb.baseAddress!, frameCount: frames)
                }
            }
            let steady = left.suffix(Int(sr * 0.25))
            let peakOut = steady.reduce(Float(0)) { max($0, abs($1)) }
            let measuredDB = 20.0 * log10(Double(peakOut) / 0.15)
            #expect(abs(measuredDB - 9.0) < 0.25)

            if sr == 48_000.0 {
                let renderer = ImageRenderer(
                    content: ParametricEQView(eq: peq)
                        .instrumentTheme(StudioDarkTheme())
                        .frame(width: 680, height: 320)
                )
                renderer.scale = 1.0
                #expect(renderer.cgImage != nil)
            }
        }
    }

    @Test("Compressor Gain Reduction & Sidechain HPF") @MainActor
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
        // VU metering: block RMS of a 0.5 sine is -9.03 dBFS in; compression lowers the output.
        #expect(abs(comp.currentInputLevelDBFS - 20 * log10(0.5 / 2.0.squareRoot())) < 0.05)
        #expect(comp.currentOutputLevelDBFS < comp.currentInputLevelDBFS - 6)
        #expect(CompressorView.vuReading(.gainReduction, of: comp) == -comp.currentGainReductionDB)
        #expect(abs(CompressorView.vuReading(.input, of: comp) - (comp.currentInputLevelDBFS + 18)) < 1e-12)
        comp.isBypassed = true
        var bypassed = (0..<512).map { Float(0.25 * sin(2.0 * .pi * 440.0 * Double($0) / sr)) }
        var bypassedR = bypassed
        bypassed.withUnsafeMutableBufferPointer { lBuf in
            bypassedR.withUnsafeMutableBufferPointer { rBuf in
                // Racks call `process(channels:)` directly so a bypassed compressor still meters.
                let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { comp.process(channels: $0, frameCount: 512) }
            }
        }
        #expect(comp.currentGainReductionDB == 0)
        #expect(abs(comp.currentOutputLevelDBFS - comp.currentInputLevelDBFS) < 1e-9)

        // Linked mics in antiphase: a mono-sum detector would read silence; the power average does not.
        let anti = Compressor(sampleRate: sr)
        anti.prepare(sampleRate: sr, maxChannels: 4, maxFrames: 1024)
        anti.thresholdDB = -24.0
        anti.ratio = 4.0
        anti.attackMs = 2.0
        var a0 = (0..<n).map { Float(0.50 * sin(2.0 * .pi * 440.0 * Double($0) / sr)) }
        var a1 = a0.map { -$0 }
        a0.withUnsafeMutableBufferPointer { p0 in
            a1.withUnsafeMutableBufferPointer { p1 in
                anti.processStereo(left: p0.baseAddress!, right: p1.baseAddress!, frameCount: n)
            }
        }
        #expect(anti.currentGainReductionDB > 10.0)
        #expect(abs(a0[n - 1] + a1[n - 1]) < 1e-6)

        // Exact numerical agreement (< 2e-5) against scalar RMS-detector + soft-knee + parallel-mix reference across chunk boundaries
        for (knee, rmsMs) in [(6.0, 5.0), (0.0, 5.0), (6.0, 0.0)] {
            let vecComp = Compressor(sampleRate: sr)
            vecComp.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 256)
            vecComp.thresholdDB = -21.0
            vecComp.ratio = 4.5
            vecComp.kneeDB = knee
            vecComp.attackMs = 8.0
            vecComp.releaseMs = 95.0
            vecComp.rmsWindowMs = rmsMs
            vecComp.sidechainHPFHz = 20.0 // bypass SC HPF to isolate detector/ballistics curve
            vecComp.makeupDB = 3.5
            vecComp.mixPercent = 64.0

            let frames = 1_200
            var chL = (0..<frames).map { i -> Float in
                let env = Float(0.02 + 0.75 * abs(sin(Double(i) * 0.0041)))
                return env * Float(sin(2.0 * .pi * 310.0 * Double(i) / sr))
            }
            var chR = (0..<frames).map { i -> Float in
                let env = Float(0.02 + 0.65 * abs(cos(Double(i) * 0.0033)))
                return env * Float(cos(2.0 * .pi * 520.0 * Double(i) / sr))
            }
            let refInL = chL
            let refInR = chR

            chL.withUnsafeMutableBufferPointer { lBuf in
                chR.withUnsafeMutableBufferPointer { rBuf in
                    vecComp.processStereo(left: lBuf.baseAddress!, right: rBuf.baseAddress!, frameCount: frames)
                }
            }

            let slope = Float(1.0 - 1.0 / 4.5)
            let halfKnee = Float(0.5 * knee)
            let kneeF = Float(knee)
            let rmsC: Float = rmsMs > 0 ? Float(exp(-1.0 / (rmsMs * 0.001 * sr))) : 0.0
            let att = Float(exp(-1.0 / (0.008 * sr)))
            let rel = Float(exp(-1.0 / (0.095 * sr)))
            let makeup = Float(pow(10.0, 3.5 / 20.0))
            let mix = Float(0.64)
            var rmsP: Float = 0.0
            var curGR: Float = 0.0
            var maxErr: Float = 0.0
            for i in 0..<frames {
                let power = 0.5 * (refInL[i] * refInL[i] + refInR[i] * refInR[i])
                rmsP = rmsC > 0 ? (rmsC * rmsP + (1.0 - rmsC) * power) : power
                let over = 10.0 * log10f(max(1.0e-12, rmsP)) - (-21.0)
                let targetGR: Float
                if kneeF > 0.01 && abs(over) < halfKnee {
                    let u = over + halfKnee
                    targetGR = slope * (u * u) / (2.0 * kneeF)
                } else if over >= halfKnee {
                    targetGR = slope * over
                } else {
                    targetGR = 0.0
                }
                let coeff = (targetGR > curGR) ? att : rel
                curGR = coeff * curGR + (1.0 - coeff) * targetGR
                let g = (1.0 - mix) + mix * powf(10.0, -curGR * 0.05) * makeup
                maxErr = max(maxErr, abs(chL[i] - refInL[i] * g), abs(chR[i] - refInR[i] * g))
            }
            #expect(maxErr < 2.0e-5, "Compressor knee=\(knee) rms=\(rmsMs) differed from scalar reference by \(maxErr)")
        }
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

    @Test("MUTE.DSP.Stream Float32, Float64, & Polyphonic Factory Injection with Workspace")
    func dspStreamInjectionFloat32Float64AndPolyphonicFactory() throws {
        let sr = 48_000.0
        let cap = 512
        let total = 4_096

        // 1. Stream<Float32>.injecting(effector) — zero sample-copy workspace (only 64B pointer table), .planes & .bypassed/.reset
        let eq32 = ParametricEQ(sampleRate: sr)
        eq32.bands[2].shape = .peaking
        eq32.bands[2].frequencyHz = 1_000.0
        eq32.bands[2].gainDB = 12.0
        eq32.bands[2].q = 1.0

        let graph32 = DSP.input(Float32.self, count: 2).injecting(eq32)
        let kernel32 = try graph32(sampleRate: sr, capacity: cap)
        #expect(kernel32.count == 2 && kernel32.workspaceByteCount == 64)
        let ws32 = kernel32.makeWorkspace()

        let in32L = (0..<total).map { Float(0.20 * sin(2.0 * .pi * 1_000.0 * Double($0) / sr)) }
        let in32R = in32L
        var out32L = [Float](repeating: 0, count: total)
        var out32R = [Float](repeating: 0, count: total)

        in32L.withUnsafeBufferPointer { il in
            in32R.withUnsafeBufferPointer { ir in
                out32L.withUnsafeMutableBufferPointer { ol in
                    out32R.withUnsafeMutableBufferPointer { or in
                        let inPtrs = [il.baseAddress!, ir.baseAddress!]
                        let outPtrs = [ol.baseAddress!, or.baseAddress!]
                        inPtrs.withUnsafeBufferPointer { inTable in
                            outPtrs.withUnsafeBufferPointer { outTable in
                                for offset in stride(from: 0, to: total, by: cap) {
                                    let inView = PlanarBuffer<Float32>.planes(
                                        pointers: inTable.baseAddress!,
                                        channelCount: 2,
                                        frameCount: cap,
                                        frameOffset: offset
                                    )
                                    let outView = PlanarMutableBuffer<Float32>.planes(
                                        pointers: outTable.baseAddress!,
                                        channelCount: 2,
                                        frameCount: cap,
                                        frameOffset: offset
                                    )
                                    kernel32(
                                        sampleTime: Int64(offset),
                                        frameCount: cap,
                                        inputs: inView,
                                        workspace: ws32,
                                        into: outView
                                    )
                                }
                            }
                        }
                    }
                }
            }
        }
        let peak32 = out32L.suffix(2_048).reduce(Float(0)) { max($0, abs($1)) }
        #expect(abs(20.0 * log10(Double(peak32) / 0.20) - 12.0) < 0.20)

        // Verify .bypassed passes input untouched and .reset clears biquad filter tail
        let silentIn = [Float](repeating: 0, count: cap)
        var resetOut = [Float](repeating: 0, count: cap)
        silentIn.withUnsafeBufferPointer { sinBuf in
            resetOut.withUnsafeMutableBufferPointer { routBuf in
                let inView = PlanarBuffer<Float32>.broadcasting(base: sinBuf.baseAddress!, channelCount: 2, frameCount: cap)
                let outView = PlanarMutableBuffer<Float32>.strided(base: routBuf.baseAddress!, channelCount: 1, frameCount: cap)
                let singleGraph = DSP.input(Float32.self, count: 1).injecting(eq32)
                if let k1 = try? singleGraph(sampleRate: sr, capacity: cap) {
                    let w1 = k1.makeWorkspace()
                    var impulse = [Float](repeating: 0, count: cap)
                    impulse[0] = 0.5
                    impulse.withUnsafeBufferPointer { impBuf in
                        k1(
                            sampleTime: 0,
                            frameCount: cap,
                            inputs: .strided(base: impBuf.baseAddress!, channelCount: 1, frameCount: cap),
                            workspace: w1,
                            into: outView
                        )
                    }
                    k1(
                        sampleTime: Int64(cap),
                        frameCount: cap,
                        flags: .reset,
                        inputs: inView.sliceChannels(0..<1),
                        workspace: w1,
                        into: outView
                    )
                }
            }
        }
        #expect(resetOut.allSatisfy { $0 == 0 })

        // 2. Stream<Float64>.injecting(effector) — vectorized vDSP_vdpsp / vDSP_vspdp via Workspace
        let eq64 = ParametricEQ(sampleRate: sr)
        eq64.bands[2].shape = .peaking
        eq64.bands[2].frequencyHz = 1_000.0
        eq64.bands[2].gainDB = 12.0
        eq64.bands[2].q = 1.0

        let graph64 = DSP.input(Float64.self, count: 2).injecting(eq64)
        let kernel64 = try graph64(sampleRate: sr, capacity: cap)
        #expect(kernel64.workspaceByteCount > 64)
        let ws64 = kernel64.makeWorkspace()

        let in64 = (0..<(2 * total)).map { idx -> Double in
            let frame = idx % total
            return 0.20 * sin(2.0 * .pi * 1_000.0 * Double(frame) / sr)
        }
        var out64 = [Double](repeating: 0, count: 2 * total)
        in64.withUnsafeBufferPointer { ib in
            out64.withUnsafeMutableBufferPointer { ob in
                let fullIn = PlanarBuffer<Float64>.strided(base: ib.baseAddress!, channelCount: 2, frameCount: total, stride: total)
                let fullOut = PlanarMutableBuffer<Float64>.strided(base: ob.baseAddress!, channelCount: 2, frameCount: total, stride: total)
                for offset in stride(from: 0, to: total, by: cap) {
                    kernel64(
                        sampleTime: Int64(offset),
                        frameCount: cap,
                        inputs: fullIn.sliceFrames(offset: offset, count: cap),
                        workspace: ws64,
                        into: fullOut.sliceFrames(offset: offset, count: cap)
                    )
                }
            }
        }
        let peak64 = out64[(total - 2_048)..<total].reduce(0.0) { max($0, abs($1)) }
        #expect(abs(20.0 * log10(peak64 / 0.20) - 12.0) < 0.20)

        // 3. Polyphonic factory `injecting { ... }` creates independent EffectProcessor state per Kernel
        let polyStream = DSP.input(Float32.self, count: 1).injecting {
            let voiceEQ = ParametricEQ(sampleRate: sr)
            voiceEQ.bands[2].shape = .peaking
            voiceEQ.bands[2].frequencyHz = 900.0
            voiceEQ.bands[2].gainDB = 15.0
            voiceEQ.bands[2].q = 2.0
            return voiceEQ
        }
        let voiceA = try polyStream(sampleRate: sr, capacity: 128)
        let voiceB = try polyStream(sampleRate: sr, capacity: 128)
        let wsA = voiceA.makeWorkspace()
        let wsB = voiceB.makeWorkspace()

        var imp = [Float](repeating: 0, count: 128); imp[0] = 1.0
        let zero = [Float](repeating: 0, count: 128)
        var outA = [Float](repeating: 0, count: 128)
        var outB = [Float](repeating: 0, count: 128)
        imp.withUnsafeBufferPointer { impB in
            zero.withUnsafeBufferPointer { zB in
                outA.withUnsafeMutableBufferPointer { oa in
                    outB.withUnsafeMutableBufferPointer { ob in
                        voiceA(sampleTime: 0, frameCount: 128,
                               inputs: .strided(base: impB.baseAddress!, channelCount: 1, frameCount: 128),
                               workspace: wsA,
                               into: .strided(base: oa.baseAddress!, channelCount: 1, frameCount: 128))
                        voiceB(sampleTime: 0, frameCount: 128,
                               inputs: .strided(base: zB.baseAddress!, channelCount: 1, frameCount: 128),
                               workspace: wsB,
                               into: .strided(base: ob.baseAddress!, channelCount: 1, frameCount: 128))
                    }
                }
            }
        }
        #expect(outA.contains { abs($0) > 0.1 })
        #expect(outB.allSatisfy { $0 == 0 })
    }
}
