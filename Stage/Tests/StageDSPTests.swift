//
//  StageDSPTests.swift
//  AUv3 StageTests — Concurrent Lock-Free RT AUParameter Stress, Active-Channel Biquad & HIG Verification
//

import AudioToolbox
import Dynamics
import Foundation
import PSP
import Synchronization
import Testing
import simd
@testable import EQ
@testable import Stage

@Suite struct StageDSPTests {

    @Test("Lock-free RT microphoneParameterCallback under concurrent MainActor reads & active-channel biquads")
    func concurrentRTParameterAutomationAndActiveChannelCount() async throws {
        let sr = 48_000.0
        let rack = MicrophoneRack(sampleRate: sr)
        rack.strips[0].eq.isBypassed = false
        rack.strips[0].compressor.isBypassed = false

        // Without calling `prepare(maxChannels: 2)`, `rack` has `maxReceivers` (>= 8) capacity.
        // Rendering 2 stereo channels must still filter strictly 2 active channels!
        var initL = [Float](repeating: 0.1, count: 128)
        var initR = [Float](repeating: 0.1, count: 128)
        let rawRack = Unmanaged.passUnretained(rack).toOpaque()
        initL.withUnsafeMutableBufferPointer { lb in
            initR.withUnsafeMutableBufferPointer { rb in
                microphoneStereoCallback(rawRack, lb.baseAddress!, rb.baseAddress!, 128)
            }
        }
        #expect(rack.lastInputFilterActiveChannels == 2)
        #expect(rack.strips[0].eq.lastActiveChannelCount == 2)

        // Concurrent RT render + AUParameter automation vs MainActor UI curve/state reads (2,000 iterations)
        let rtDone = Atomic<Bool>(false)
        let rtTask = Task.detached {
            var left = [Float](repeating: 0, count: 64)
            var right = [Float](repeating: 0, count: 64)
            let raw = Unmanaged.passUnretained(rack).toOpaque()
            for iter in 0..<2_000 {
                let gain = Float(-12.0 + Double(iter % 25))
                let freq = Float(200.0 + Double((iter * 37) % 4_000))
                let thresh = Float(-36.0 + Double(iter % 30))
                let ratio = Float(1.5 + Double(iter % 10))

                // EQ Band 3 freq (1013), gain (1014), outputGain (1026); Compressor threshold (1201), ratio (1202)
                microphoneParameterCallback(raw, 1_013, freq)
                microphoneParameterCallback(raw, 1_014, gain)
                microphoneParameterCallback(raw, 1_026, gain * 0.25)
                microphoneParameterCallback(raw, 1_201, thresh)
                microphoneParameterCallback(raw, 1_202, ratio)

                var readBack: Float = 0
                let ok = microphoneReadParameterCallback(raw, 1_014, &readBack)
                #expect(ok && abs(readBack - gain) < 1e-4)

                for i in 0..<64 {
                    let s = Float(0.25 * sin(2.0 * .pi * 880.0 * Double(iter * 64 + i) / sr))
                    left[i] = s
                    right[i] = s
                }
                left.withUnsafeMutableBufferPointer { lb in
                    right.withUnsafeMutableBufferPointer { rb in
                        microphoneStereoCallback(raw, lb.baseAddress!, rb.baseAddress!, 64)
                    }
                }
                #expect(left[63].isFinite && right[63].isFinite)
            }
            rtDone.store(true, ordering: .releasing)
        }

        while !rtDone.load(ordering: .acquiring) {
            let curve = await MainActor.run { rack.parametricEQ.responseCurveDB() }
            #expect(curve.count == 128 && curve.allSatisfy { $0.isFinite })
            let gr = await MainActor.run { rack.compressor.currentGainReductionDB }
            #expect(gr.isFinite && gr >= 0.0)
            try await Task.sleep(for: .milliseconds(1))
        }
        await rtTask.value

        let finalState = rack.captureState()
        #expect(finalState.modules.count == 2)
    }

    @MainActor
    @Test("HIG >= 44pt Microphone Handle Hit Target & Watertight Closed 3D Array Gizmo")
    func higTouchTargetAndWatertightGizmo() {
        #expect(MicrophoneHandles.minimumHitTargetSize >= 44)
        var room = RoomDesign()
        room.enabled = false
        let geom = RecordingGeometry(
            layout: StageLayout(center: .zero),
            room: room,
            microphones: [SIMD3(0.48, -0.32, 1.18), SIMD3(1.04, -0.32, 1.18)],
            tint: .one
        )
        let tris = geom.arrayAxisTriangles()
        // Closed pole (8 quads + 16 cap tris = 96v) + double-sided ring (96v) + closed 5-face shaft (30v) + closed 6-tri pyramid (18v) + double-sided 8-seg arc (96v) = 336 vertices
        #expect(tris.count == 336 && tris.count % 3 == 0)
    }

    @Test("applyAUParameterFast & microphoneParameterCallback Synchronize @Observable Model, Unlinking & captureState()")
    func applyAUParameterFastSyncsObservableModelAndCaptureState() throws {
        let rack = MicrophoneRack(sampleRate: 48_000.0)
        rack.prepare(sampleRate: 48_000.0, maxChannels: 4, maxFrames: 512)
        let raw = Unmanaged.passUnretained(rack).toOpaque()

        // Wire an AUParameterTree whose implementorValueObserver routes exclusively through `applyAUParameterFast`
        let tree = AUParameterTree.createTree(withChildren: rack.makeAUParameterGroups())
        tree.implementorValueObserver = { param, value in
            _ = rack.applyAUParameterFast(address: param.address, value: value)
        }
        tree.implementorValueProvider = { param in
            rack.readAUParameterFast(address: param.address) ?? 0
        }

        // 1. Compressor bypass via AUParameterTree (address 1_200): false -> true -> false
        rack.compressor.isBypassed = false
        #expect(!rack.compressor.isBypassed)
        let compBypassParam = try #require(tree.parameter(withAddress: 1_200))
        compBypassParam.value = 1.0
        #expect(rack.compressor.isBypassed == true)
        compBypassParam.value = 0.0
        #expect(rack.compressor.isBypassed == false)

        // Also verify Compressor scalar parameters via fast RT callback
        microphoneParameterCallback(raw, 1_201, -27.5) // threshold
        microphoneParameterCallback(raw, 1_202, 6.0)   // ratio
        #expect(abs(rack.compressor.thresholdDB - (-27.5)) < 1e-5)
        #expect(abs(rack.compressor.ratio - 6.0) < 1e-5)

        // 2. Mid-buffer RT event `address: 1_000 (eqBypass), value: 0.0` updates `rack.parametricEQ.isBypassed`
        #expect(rack.parametricEQ.isBypassed == true)
        microphoneParameterCallback(raw, 1_000, 0.0)
        #expect(rack.parametricEQ.isBypassed == false)

        // 3. Mid-buffer RT event `eqBand1Gain (1_004) = +12.0 dB` and `eqBand1Freq (1_003) = 16.35 Hz` (32' C0)
        microphoneParameterCallback(raw, 1_003, 10.0)
        #expect(abs(rack.parametricEQ.bands[0].frequencyHz - 16.0) < 1e-5)
        microphoneParameterCallback(raw, 1_003, 16.35)
        #expect(abs(rack.parametricEQ.bands[0].frequencyHz - 16.35) < 1e-4)
        microphoneParameterCallback(raw, 1_004, 12.0)
        #expect(abs(rack.parametricEQ.bands[0].gainDB - 12.0) < 1e-5)

        // Reset both strips' EQ bypass to true, then unlink and test per-strip address `2_000` + `captureState()`!
        microphoneParameterCallback(raw, 1_000, 1.0)
        #expect(rack.parametricEQ.isBypassed == true)

        // 4. Unlink (`setLinked(false, from: 0)` copies pending +12.0 dB to strip 1!), then toggle strip 1 EQ active via `2_000`
        rack.setLinked(false, from: 0)
        #expect(abs(rack.strips[1].eq.bands[0].gainDB - 12.0) < 1e-5)
        #expect(rack.strips[0].eq.isBypassed && rack.strips[1].eq.isBypassed)

        let strip1EQBypass = try #require(tree.parameter(withAddress: 2_000))
        strip1EQBypass.value = 0.0
        microphoneParameterCallback(raw, 2_004, -7.5) // strip 1 band 1 gain

        #expect(!rack.strips[1].eq.isBypassed && rack.strips[0].eq.isBypassed)
        #expect(abs(rack.strips[1].eq.bands[0].gainDB - (-7.5)) < 1e-5)
        #expect(abs(rack.strips[0].eq.bands[0].gainDB - 12.0) < 1e-5)

        // Verify `captureState()` (used by `AUAudioUnit.fullState`) persists all fast RT parameter mutations!
        let encoded = try JSONEncoder().encode(rack.captureState())
        let restored = MicrophoneRack(sampleRate: 48_000.0)
        restored.prepare(sampleRate: 48_000.0, maxChannels: 4, maxFrames: 512)
        restored.applyState(try JSONDecoder().decode(MicrophoneState.self, from: encoded))

        #expect(!restored.linked)
        #expect(restored.strips[0].eq.isBypassed && !restored.strips[1].eq.isBypassed)
        #expect(!restored.strips[0].compressor.isBypassed)
        #expect(abs(restored.strips[0].compressor.thresholdDB - (-27.5)) < 1e-5)
        #expect(abs(restored.strips[0].eq.bands[0].gainDB - 12.0) < 1e-5)
        #expect(abs(restored.strips[1].eq.bands[0].gainDB - (-7.5)) < 1e-5)
    }
}
