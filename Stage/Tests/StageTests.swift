import EQ
import Foundation
import Metal
import Viewport
import Visualizers
import PSP
import Testing
import simd
import SwiftUI
import ImageIO
import UniformTypeIdentifiers
@testable import Stage

@Suite struct StageTests {
    @Test func linkedMoveClipsAtPairBoundary() throws {
        let initial = [SIMD3<Double>(2,1,0), SIMD3<Double>(3,2,0)]
        let move = try #require(MicrophoneMove(from: initial, index: 0, to: [5,1,1],
                                               drag: StageDrag(linked: true),
                                               limits: [0...4,0...4,0...2]))
        #expect(move.positions == [SIMD3(3,1,1), SIMD3(4,2,1)])
        #expect(MicrophoneMove(from: initial, index: 0, to: .zero, drag: StageDrag(), limits: []) == nil)
    }

    @Test func channelIsolation() throws {
        let rack = MicrophoneRack()
        rack.prepare(sampleRate: 48000, maxChannels: 3, maxFrames: 512)
        rack.dcCutEnabled = false
        rack.setLinked(false, from: 0)
        rack.strips[2].gainDB = -6
        let state = try JSONEncoder().encode(rack.captureState())
        rack.resetAllToCleanDefaults()
        rack.applyState(try JSONDecoder().decode(MicrophoneState.self, from: state))
        #expect(!rack.linked && !rack.dcCutEnabled && rack.strips[2].gainDB == -6)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 1536)
        defer { samples.deallocate() }
        samples.initialize(repeating: 1, count: 1536)
        [samples, samples+512, samples+1024].withUnsafeBufferPointer {
            rack.process(channels: $0, frameCount: 512)
        }
        #expect(samples[0] == 1 && samples[1023] == 1)
        #expect(abs(samples[1535] - 0.501187) < 0.00001)
    }

    @Test func dcCutAndLFESafetyLPFWithOptOut() {
        let sr = 48_000.0
        let rack = MicrophoneRack(sampleRate: sr)
        rack.prepare(sampleRate: sr, maxChannels: 6, maxFrames: 2_048)
        // Channel 3 = LFE (5.1 layout: L, R, C, LFE, Ls, Rs)
        rack.setLFEChannelMask(1 << 3)
        rack.bypassed = true // Even when EQ/Comp are bypassed, DC Cut and LFE Safety LPF protect outputs.

        let frames = 16_384
        var buffers = (0..<6).map { _ in [Float](repeating: 0, count: frames) }
        for f in 0..<frames {
            let t = Double(f) / sr
            let dcAndSubAndHigh = Float(0.35 + 0.25 * sin(2.0 * .pi * 45.0 * t) + 0.25 * sin(2.0 * .pi * 1_200.0 * t))
            for ch in 0..<6 {
                buffers[ch][f] = dcAndSubAndHigh
            }
        }

        buffers.withUnsafeMutableBufferPointer { outer in
            let ptrs = (0..<6).map { outer[$0].withUnsafeMutableBufferPointer { $0.baseAddress! } }
            ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: frames) }
        }

        // Settle over final 4096 frames:
        let tailRange = (frames - 4_096)..<frames
        let lMean = buffers[0][tailRange].reduce(0, +) / Float(tailRange.count)
        let lRMS = sqrt(buffers[0][tailRange].reduce(0) { $0 + $1 * $1 } / Float(tailRange.count))
        let lfeMean = buffers[3][tailRange].reduce(0, +) / Float(tailRange.count)
        let lfeRMS = sqrt(buffers[3][tailRange].reduce(0) { $0 + $1 * $1 } / Float(tailRange.count))

        // Full-range L: DC bias stripped (~0), both 45 Hz and 1.2 kHz preserved (RMS ~ sqrt(0.25^2/2 * 2) = 0.25)
        #expect(abs(lMean) < 0.015)
        #expect(lRMS > 0.23 && lRMS < 0.27)
        // LFE ch3: DC bias stripped AND 1.2 kHz attenuated by > 45 dB, leaving only 45 Hz (RMS ~ 0.25 / sqrt(2) = 0.1768)
        #expect(abs(lfeMean) < 0.015)
        #expect(lfeRMS > 0.16 && lfeRMS < 0.19)

        // Opt-out DC Cut and toggle ch3 LFE mode off -> bit-exact pass-through
        rack.dcCutEnabled = false
        rack.setLFE(false, forChannel: 3)
        #expect(rack.hasExplicitLFEMask && !rack.isLFE(channel: 3) && rack.lfeChannelMask == 0)
        var passthrough = (0..<6).map { _ in [Float](repeating: 0.42, count: 256) }
        passthrough.withUnsafeMutableBufferPointer { outer in
            let ptrs = (0..<6).map { outer[$0].withUnsafeMutableBufferPointer { $0.baseAddress! } }
            ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: 256) }
        }
        #expect(passthrough[0][255] == 0.42 && passthrough[3][255] == 0.42)
    }

    @Test func perChannelLFEModeIsolationCh0CollisionCodableAndUndoHelper() throws {
        let sr = 48_000.0
        let rack = MicrophoneRack(sampleRate: sr)
        rack.prepare(sampleRate: sr, maxChannels: 4, maxFrames: 1_024)
        rack.dcCutEnabled = false

        // Configure linked main mics (+6 dB gain, active EQ) before toggling Channel 0 to LFE.
        rack.strips[0].gainDB = 6.0
        rack.strips[0].eq.isBypassed = false
        rack.strips[0].eq.bands[2].frequencyHz = 1_000.0
        rack.strips[0].eq.bands[2].gainDB = 6.0

        // Toggle Channel 0 -> LFE while linked == true: ch0 gets clean bypassed ch0LFEStrip; ch1..3 keep linked strips[0].
        rack.setLFE(true, forChannel: 0)
        #expect(rack.linked && rack.isLinked)
        #expect(rack.hasExplicitLFEMask && rack.isLFE(channel: 0) && !rack.isLFE(channel: 1))
        let ch0Strip = rack.strip(forChannel: 0)
        let mainStrip = rack.strip(forChannel: 1)
        #expect(ch0Strip !== mainStrip)
        #expect(ch0Strip.gainDB == 0 && ch0Strip.eq.isBypassed && ch0Strip.compressor.isBypassed)
        #expect(mainStrip.gainDB == 6.0 && !mainStrip.eq.isBypassed)

        // Render 8192 frames of 40 Hz + 1.5 kHz across [Ch0=LFE, Ch1=MainL, Ch2=MainR]
        let frames = 8_192
        var bufs = (0..<3).map { _ in [Float](repeating: 0, count: frames) }
        for f in 0..<frames {
            let t = Double(f) / sr
            let sig = Float(0.20 * sin(2.0 * .pi * 40.0 * t) + 0.20 * sin(2.0 * .pi * 1_500.0 * t))
            for ch in 0..<3 { bufs[ch][f] = sig }
        }
        bufs.withUnsafeMutableBufferPointer { outer in
            let ptrs = (0..<3).map { outer[$0].withUnsafeMutableBufferPointer { $0.baseAddress! } }
            ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: frames) }
        }
        let tail = (frames - 2_048)..<frames
        let ch0RMS = sqrt(bufs[0][tail].reduce(0) { $0 + $1 * $1 } / Float(tail.count))
        let ch1RMS = sqrt(bufs[1][tail].reduce(0) { $0 + $1 * $1 } / Float(tail.count))
        // Ch0 LFE strips 1.5 kHz via 120 Hz LR4 and stays at 0 dB (~0.20 / sqrt(2) = 0.1414); Ch1 Main is +6 dB boosted (> 0.35).
        #expect(ch0RMS > 0.12 && ch0RMS < 0.16)
        #expect(ch1RMS > 0.35)

        // Edit ch0 LFE strip independently, unlink and relink -> ch0 LFE strip stays isolated.
        ch0Strip.gainDB = -3.0
        rack.setLinked(false, from: 1)
        #expect(rack.strip(forChannel: 0).gainDB == -3.0)
        #expect(rack.strip(forChannel: 1).gainDB == 6.0 && rack.strip(forChannel: 2).gainDB == 6.0)
        rack.strip(forChannel: 2).gainDB = 3.0
        rack.setLinked(true, from: 2)
        #expect(rack.strip(forChannel: 0).gainDB == -3.0)
        #expect(rack.strip(forChannel: 1).gainDB == 3.0)

        // Explicit LFE mask persists in MicrophoneState; replacingStripState updates ch0 LFE & linked bus independently.
        let prevMain = mainStrip.capture()
        mainStrip.eq.outputGainDB = 4.5
        let prevCh0 = ch0Strip.capture()
        ch0Strip.eq.isBypassed = false
        ch0Strip.eq.outputGainDB = -5.0

        var captured = rack.captureState()
        #expect(captured.lfeChannelMask == 1)
        let data = try JSONEncoder().encode(captured)
        let decoded = try JSONDecoder().decode(MicrophoneState.self, from: data)
        #expect(decoded == captured)

        captured.replacingStripState(prevMain, forRecordKey: MicrophoneState.linkedRecordKey)
        captured.replacingStripState(prevCh0, forRecordKey: 0)
        rack.applyState(captured)
        #expect(rack.isLFE(channel: 0) && rack.hasExplicitLFEMask)
        #expect(abs(rack.strip(forChannel: 1).eq.outputGainDB - 0.0) < 1e-9)
        #expect(rack.strip(forChannel: 0).eq.isBypassed && abs(rack.strip(forChannel: 0).eq.outputGainDB - 0.0) < 1e-9)

        // Implicit hardware LFE mask (`explicit: false`) encodes `lfeChannelMask == nil` and restores hardware fallback.
        let hwRack = MicrophoneRack(sampleRate: sr)
        hwRack.setLFEChannelMask(1 << 3, explicit: false)
        #expect(!hwRack.hasExplicitLFEMask && hwRack.isLFE(channel: 3))
        let hwSnap = hwRack.captureState()
        #expect(hwSnap.lfeChannelMask == nil)
        hwRack.setLFE(true, forChannel: 1)
        #expect(hwRack.hasExplicitLFEMask && hwRack.lfeChannelMask == ((1 << 3) | (1 << 1)))
        hwRack.applyState(hwSnap)
        #expect(!hwRack.hasExplicitLFEMask && hwRack.lfeChannelMask == (1 << 3))

        // Legacy JSON containing obsolete `lfeSafetyLPFEnabled` decodes cleanly.
        let legacyJSON = #"{"masterBypassed":false,"modules":[],"dcCutEnabled":true,"lfeSafetyLPFEnabled":false}"#.data(using: .utf8)!
        let legacyState = try JSONDecoder().decode(MicrophoneState.self, from: legacyJSON)
        #expect(legacyState.lfeChannelMask == nil && legacyState.dcCutEnabled == true)
    }

    @Test func microphonePickupTraitsBatchGroupAndCodableRoundTrip() throws {
        // 1. Declarative MicrophonePickup traits & StageChannel.defaultPickups
        #expect(MicrophonePickup.allCases == [.omni, .subcardioid, .cardioid, .supercardioid, .hypercardioid, .figure8, .lowFrequency])
        #expect(MicrophonePickup.omni.polarCardioidWeight == 0.0 && MicrophonePickup.subcardioid.polarCardioidWeight == 0.5 && MicrophonePickup.cardioid.polarCardioidWeight == 1.0 && MicrophonePickup.lowFrequency.polarCardioidWeight == 0.0)
        #expect(MicrophonePickup.omni.polarPattern == 0.0)
        #expect(MicrophonePickup.subcardioid.polarPattern == 0.25)
        #expect(MicrophonePickup.cardioid.polarPattern == 0.5)
        #expect(abs(MicrophonePickup.supercardioid.polarPattern - GA.Transducer3D.supercardioidPolarPattern) < 1e-15)
        #expect(MicrophonePickup.hypercardioid.polarPattern == 0.75)
        #expect(MicrophonePickup.figure8.polarPattern == 1.0)
        #expect(MicrophonePickup.lowFrequency.polarPattern == 0.0)
        for p in MicrophonePickup.allCases where p != .lowFrequency {
            #expect(p.lowPassCutoffHz == nil)
            #expect(p.participatesInArrayGroup)
            #expect(p.participatesInLinkedProcessing)
            #expect(!p.defaultsInsertChainToBypass)
        }
        #expect(MicrophonePickup.lowFrequency.lowPassCutoffHz == 120.0)
        #expect(!MicrophonePickup.lowFrequency.participatesInArrayGroup)
        #expect(!MicrophonePickup.lowFrequency.participatesInLinkedProcessing)
        #expect(MicrophonePickup.lowFrequency.defaultsInsertChainToBypass)

        // Exact GA.Transducer3D correspondence: G(theta) = (1 - p) + p * cos(theta)
        let origin = SIMD3<Double>(0, 0, 0)
        let axis = SIMD3<Double>(1, 0, 0)
        #expect(MicrophonePickup.omni.transducer(position: origin, direction: axis) == GA.Transducer3D.omni(position: origin, direction: axis))
        #expect(MicrophonePickup.subcardioid.transducer(position: origin, direction: axis) == GA.Transducer3D.subcardioid(position: origin, direction: axis))
        #expect(MicrophonePickup.cardioid.transducer(position: origin, direction: axis) == GA.Transducer3D.cardioid(position: origin, direction: axis))
        #expect(MicrophonePickup.supercardioid.transducer(position: origin, direction: axis) == GA.Transducer3D.supercardioid(position: origin, direction: axis))
        #expect(MicrophonePickup.hypercardioid.transducer(position: origin, direction: axis) == GA.Transducer3D.hypercardioid(position: origin, direction: axis))
        #expect(MicrophonePickup.figure8.transducer(position: origin, direction: axis) == GA.Transducer3D.figure8(position: origin, direction: axis))
        let fig8 = MicrophonePickup.figure8.transducer(position: origin, direction: axis)
        #expect(abs(fig8.gain(along: SIMD3(1, 0, 0)) - 1.0) < 1e-15)
        #expect(abs(fig8.gain(along: SIMD3(0, 1, 0)) - 0.0) < 1e-15)
        #expect(abs(fig8.gain(along: SIMD3(-1, 0, 0)) + 1.0) < 1e-15)

        // Legacy and extended Codable raw values round-trip cleanly
        let legacyPickupsJSON = #"["Omni","Cardioid","Low-Frequency"]"#.data(using: .utf8)!
        #expect(try JSONDecoder().decode([MicrophonePickup].self, from: legacyPickupsJSON) == [.omni, .cardioid, .lowFrequency])
        let extendedPickups: [MicrophonePickup] = [.subcardioid, .supercardioid, .hypercardioid, .figure8]
        let extendedData = try JSONEncoder().encode(extendedPickups)
        #expect(try JSONDecoder().decode([MicrophonePickup].self, from: extendedData) == extendedPickups)

        let surround = StageChannel.surround5_1()
        #expect(surround.defaultPickups == [.omni, .omni, .omni, .lowFrequency, .omni, .omni])

        // 2. Hardware sync (`explicit: false`) + batch `setPickupForArrayGroup` skips `.lowFrequency`
        let rack = MicrophoneRack(sampleRate: 48_000)
        rack.setPickups(surround.defaultPickups, explicit: false)
        #expect(!rack.hasExplicitPickups && rack.pickups(count: 6) == [.omni, .omni, .omni, .lowFrequency, .omni, .omni])
        #expect(rack.lowPassChannelMask == (1 << 3) && rack.isolatedStripMask == (1 << 3) && rack.arrayExcludedChannelMask == (1 << 3))
        #expect(rack.captureState().pickups == nil)

        // Customize LFE ch 3 strip, then batch-switch array group to `.cardioid` -> ch 3 stays `.lowFrequency` & keeps its strip!
        rack.strip(forChannel: 3).gainDB = -4.0
        rack.strips[0].gainDB = 2.5
        rack.setPickupForArrayGroup(.cardioid, count: 6)
        #expect(rack.hasExplicitPickups)
        #expect(rack.pickups(count: 6) == [.cardioid, .cardioid, .cardioid, .lowFrequency, .cardioid, .cardioid])
        #expect(rack.strip(forChannel: 3).gainDB == -4.0)
        #expect(rack.strip(forChannel: 0).gainDB == 2.5)
        #expect(rack.lowPassChannelMask == (1 << 3) && rack.arrayExcludedChannelMask == (1 << 3))

        // Switching ch 1 from `.cardioid` -> `.lowFrequency` isolates it and resets its insert chain to Bypass.
        rack.setPickup(.lowFrequency, forChannel: 1)
        #expect(rack.pickup(forChannel: 1) == .lowFrequency)
        #expect(rack.strip(forChannel: 1).gainDB == 0 && rack.strip(forChannel: 1).eq.isBypassed && rack.strip(forChannel: 1).compressor.isBypassed)
        #expect(rack.lowPassChannelMask == ((1 << 3) | (1 << 1)))
        #expect(rack.isolatedStripMask == ((1 << 3) | (1 << 1)))
        #expect(rack.arrayExcludedChannelMask == ((1 << 3) | (1 << 1)))

        // 3. Codable round-trip of `pickups` + legacy `lfeChannelMask`-only fallback + hardware fallback
        let encoded = try JSONEncoder().encode(rack.captureState())
        let freshRack = MicrophoneRack(sampleRate: 48_000)
        freshRack.setPickups(surround.defaultPickups, explicit: false)
        freshRack.applyState(try JSONDecoder().decode(MicrophoneState.self, from: encoded))
        #expect(freshRack.hasExplicitPickups)
        #expect(freshRack.pickups(count: 6) == [.cardioid, .lowFrequency, .cardioid, .lowFrequency, .cardioid, .cardioid])
        #expect(freshRack.strip(forChannel: 3).gainDB == -4.0)

        let legacyMaskOnly = MicrophoneState(lfeChannelMask: 1 << 2)
        freshRack.applyState(legacyMaskOnly)
        #expect(freshRack.hasExplicitPickups && freshRack.pickup(forChannel: 2) == .lowFrequency && freshRack.pickup(forChannel: 0) == .omni)

        freshRack.applyState(nil)
        #expect(!freshRack.hasExplicitPickups && freshRack.pickups(count: 6) == surround.defaultPickups)
    }

    @Test func lfeExclusionFromArrayAxisAndCollectiveMoves() throws {
        let limits: [ClosedRange<Double>] = [-2.5...3.5, -2.5...3.5, 0.2...3.0]

        // 1. 0 non-LFE mics (both LFE) & 1 non-LFE mic (Stereo [Main, LFE]): axis and group rotation are nil.
        let pair = [SIMD3<Double>(0.48, -0.32, 1.18), SIMD3<Double>(1.04, -0.32, 1.18)]
        #expect(MicrophoneArrayAxis(microphones: pair, lfeChannelMask: 0b11) == nil)
        #expect(MicrophoneMove(translatingAll: pair, selectedIndex: 0, by: SIMD3(0.2, 0, 0), drag: StageDrag(), limits: limits, lfeChannelMask: 0b11) == nil)
        #expect(MicrophoneArrayAxis(microphones: pair, lfeChannelMask: 0b10) == nil)
        #expect(MicrophoneMove(rotatingAll: pair, selectedIndex: 0, byAngleRadians: 0.4, limits: limits, lfeChannelMask: 0b10) == nil)
        let singleMainMove = try #require(
            MicrophoneMove(translatingAll: pair, selectedIndex: 0, by: SIMD3(0.5, 0.2, 0.1), drag: StageDrag(), limits: limits, lfeChannelMask: 0b10)
        )
        #expect(abs(singleMainMove.positions[0].x - 0.98) < 1e-9)
        #expect(singleMainMove.positions[1] == pair[1])

        // 2. 2.1 layout where Channel 0 is LFE parked right at the +X/+Y/+Z corner wall: [LFE, L, R]
        let lfeCorner = SIMD3<Double>(3.49, 3.49, 2.99)
        let mics2_1 = [lfeCorner, pair[0], pair[1]]
        let maskCh0: UInt32 = 0b001
        let axis2_1 = try #require(MicrophoneArrayAxis(microphones: mics2_1, plane: 0.80, lfeChannelMask: maskCh0))
        let refAxis = try #require(MicrophoneArrayAxis(microphones: pair, plane: 0.80))
        #expect(simd_distance(axis2_1.centroidXY, refAxis.centroidXY) < 1e-9)
        #expect(abs(axis2_1.maxZ - refAxis.maxZ) < 1e-9)
        #expect(simd_distance(axis2_1.forwardXY, refAxis.forwardXY) < 1e-9)

        // Collective translation ignores LFE at corner wall and leaves LFE untouched.
        let translated = try #require(
            MicrophoneMove(translatingAll: mics2_1, selectedIndex: 1, by: SIMD3(0.5, 0.5, 0.3), drag: StageDrag(), limits: limits, lfeChannelMask: maskCh0)
        )
        #expect(translated.positions[0] == lfeCorner)
        #expect(abs(translated.positions[1].x - (pair[0].x + 0.5)) < 1e-9)
        #expect(abs(translated.positions[2].z - (pair[1].z + 0.3)) < 1e-9)

        // Collective rotation rotates only non-LFE mics around non-LFE centroid and leaves LFE untouched.
        let rotated = try #require(
            MicrophoneMove(rotatingAll: mics2_1, selectedIndex: 1, byAngleRadians: .pi / 2.0, limits: limits, lfeChannelMask: maskCh0)
        )
        #expect(rotated.positions[0] == lfeCorner)
        #expect(abs(simd_distance(rotated.positions[1], rotated.positions[2]) - simd_distance(pair[0], pair[1])) < 1e-9)

        // Option-drag (`drag.linked = true`) on Main L moves Main L+R without LFE; on LFE moves only LFE.
        let linkedMainDrag = try #require(
            MicrophoneMove(from: mics2_1, index: 1, to: pair[0] + SIMD3(0.2, 0, 0), drag: StageDrag(linked: true), limits: limits, lfeChannelMask: maskCh0)
        )
        #expect(linkedMainDrag.positions[0] == lfeCorner)
        #expect(abs(linkedMainDrag.positions[2].x - (pair[1].x + 0.2)) < 1e-9)

        let linkedLFEDrag = try #require(
            MicrophoneMove(from: mics2_1, index: 0, to: lfeCorner - SIMD3(0.3, 0, 0), drag: StageDrag(linked: true), limits: limits, lfeChannelMask: maskCh0)
        )
        #expect(abs(linkedLFEDrag.positions[0].x - (lfeCorner.x - 0.3)) < 1e-9)
        #expect(linkedLFEDrag.positions[1] == pair[0] && linkedLFEDrag.positions[2] == pair[1])
    }

    @Test func geometryUsesSceneCoordinates() {
        var room = RoomDesign()
        room.enabled = true
        let layout = StageLayout(center: SIMD3(3,-4,1))
        let scene = RecordingGeometry(layout: layout, room: room, microphones: [[2,2,1]], tint: .one)
        let mesh = scene.wireframe()
        #expect(mesh.vertices.count == 50)
        #expect(mesh.vertices.first == SIMD3<Float>(-0.5,-8.5,1))
        #expect(scene.arrayAxisTriangles().isEmpty)
    }

    @Test func multiMicArrayAxisTranslationAndHorizontalRotation() throws {
        // 1. Player Ears stereo: L=(0.48, -0.32, 1.18), R=(1.04, -0.32, 1.18) -> forward=(0, +1) into the piano
        let playerEars = [SIMD3<Double>(0.48, -0.32, 1.18), SIMD3<Double>(1.04, -0.32, 1.18)]
        let axis = try #require(MicrophoneArrayAxis(microphones: playerEars, plane: 0.80))
        #expect(abs(axis.centroidXY.x - 0.76) < 1e-9)
        #expect(abs(axis.centroidXY.y - (-0.32)) < 1e-9)
        #expect(abs(axis.forwardXY.x - 0.0) < 1e-9)
        #expect(abs(axis.forwardXY.y - 1.0) < 1e-9)

        // Concert AB stereo: L=(1.74, 0.72, 1.30), R=(1.94, 1.49, 1.36) -> forward points -X into open lid
        let concertAB = [SIMD3<Double>(1.74, 0.72, 1.30), SIMD3<Double>(1.94, 1.49, 1.36)]
        let abAxis = try #require(MicrophoneArrayAxis(microphones: concertAB, plane: 0.80))
        #expect(abAxis.forwardXY.x < -0.95)
        #expect(abAxis.forwardXY.y > 0.20)

        // 2-mic RecordingGeometry emits both spoke lines and 3D gizmo triangles
        var room = RoomDesign()
        room.enabled = false
        let multiScene = RecordingGeometry(
            layout: StageLayout(center: .zero),
            room: room,
            microphones: playerEars,
            tint: .one,
            plane: 0.80
        )
        #expect(multiScene.wireframe().vertices.count > 52)
        #expect(!multiScene.arrayAxisTriangles().isEmpty)
        #expect(multiScene.arrayAxisTriangles().count % 3 == 0)

        // 2. Collective rigid translation clamps uniformly without squashing stereo spacing
        let limits: [ClosedRange<Double>] = [-2.5...3.5, -2.5...3.5, 0.2...3.0]
        let startBaseline = simd_distance(playerEars[0], playerEars[1])
        let moved = try #require(
            MicrophoneMove(
                translatingAll: playerEars,
                selectedIndex: 1,
                by: SIMD3(5.0, 0.5, 0.2),
                drag: StageDrag(),
                limits: limits
            )
        )
        #expect(moved.index == 1)
        #expect(abs(moved.positions[1].x - 3.5) < 1e-9)
        #expect(abs(moved.positions[0].x - (3.5 - startBaseline)) < 1e-9)
        #expect(abs(simd_distance(moved.positions[0], moved.positions[1]) - startBaseline) < 1e-9)

        // 3. Collective rigid horizontal rotation (+90 deg CCW around centroid): forward (0, 1) -> (-1, 0)
        let rotated = try #require(
            MicrophoneMove(
                rotatingAll: playerEars,
                selectedIndex: 0,
                byAngleRadians: .pi / 2.0,
                limits: limits
            )
        )
        let rotAxis = try #require(MicrophoneArrayAxis(microphones: rotated.positions, plane: 0.80))
        #expect(abs(rotAxis.centroidXY.x - axis.centroidXY.x) < 1e-9)
        #expect(abs(rotAxis.centroidXY.y - axis.centroidXY.y) < 1e-9)
        #expect(abs(rotAxis.forwardXY.x - (-1.0)) < 1e-6)
        #expect(abs(rotAxis.forwardXY.y - 0.0) < 1e-6)
        #expect(abs(simd_distance(rotated.positions[0], rotated.positions[1]) - startBaseline) < 1e-9)

        // 4. Rigid rotation boundary clamping near wall preserves exact baseline length
        let nearWall = [SIMD3<Double>(3.10, 0.0, 1.2), SIMD3<Double>(3.48, 0.80, 1.2)]
        let wallBaseline = simd_distance(nearWall[0], nearWall[1])
        let wallRotated = try #require(
            MicrophoneMove(
                rotatingAll: nearWall,
                selectedIndex: 0,
                byAngleRadians: -.pi / 2.0,
                limits: limits
            )
        )
        #expect(wallRotated.positions.allSatisfy { limits[0].contains($0.x) && limits[1].contains($0.y) })
        #expect(abs(simd_distance(wallRotated.positions[0], wallRotated.positions[1]) - wallBaseline) < 1e-9)
    }

    @Test func eqSpectrumTapCapturesPreEQWhenBypassedAndPostEQWhenActive() {
        let sr = 48_000.0
        let rack = MicrophoneRack(sampleRate: sr)
        rack.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 4_096)
        rack.parametricEQ.bands[2].frequencyHz = 1_000.0
        rack.parametricEQ.bands[2].gainDB = 12.0
        rack.parametricEQ.bands[2].q = 1.2
        rack.parametricEQ.bands[2].isEnabled = true

        let n = 4_096
        var left = [Float](repeating: 0, count: n)
        var right = [Float](repeating: 0, count: n)
        func fillSine() {
            for i in 0..<n {
                let s = Float(0.15 * sin(2.0 * .pi * 1_000.0 * Double(i) / sr))
                left[i] = s
                right[i] = s
            }
        }

        // 1. Bypassed EQ: tap receives raw pre-EQ signal
        rack.parametricEQ.isBypassed = true
        fillSine()
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: n) }
            }
        }
        let rawSpec = rack.parametricEQ.spectrumTap.computeLogSpectrumDB(
            columns: 161, freqRange: 20.0...20_000.0, sampleRate: sr, smoothing: 0.0
        )
        let col1k = Int(round(log(1_000.0 / 20.0) / log(20_000.0 / 20.0) * 160.0))
        let rawPeak = rawSpec[(col1k - 2)...(col1k + 2)].max() ?? -100.0

        // 2. Active EQ (+12 dB @ 1 kHz): tap receives boosted post-EQ signal
        rack.parametricEQ.isBypassed = false
        for _ in 0..<2 {
            fillSine()
            left.withUnsafeMutableBufferPointer { lBuf in
                right.withUnsafeMutableBufferPointer { rBuf in
                    let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                    ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: n) }
                }
            }
        }
        let activeSpec = rack.parametricEQ.spectrumTap.computeLogSpectrumDB(
            columns: 161, freqRange: 20.0...20_000.0, sampleRate: sr, smoothing: 0.0
        )
        let activePeak = activeSpec[(col1k - 2)...(col1k + 2)].max() ?? -100.0
        #expect(activePeak - rawPeak > 10.0 && activePeak - rawPeak < 13.5)

        // 3. Master Bypass All: tap reverts to raw pre-EQ signal level
        rack.bypassed = true
        fillSine()
        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                let ptrs = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: n) }
            }
        }
        let masterBypassSpec = rack.parametricEQ.spectrumTap.computeLogSpectrumDB(
            columns: 161, freqRange: 20.0...20_000.0, sampleRate: sr, smoothing: 0.0
        )
        let masterBypassPeak = masterBypassSpec[(col1k - 2)...(col1k + 2)].max() ?? -100.0
        #expect(abs(masterBypassPeak - rawPeak) < 0.5)
    }

    @Test func fastAUParameterDispatchAndCCallbacksRoundTrip() {
        let rack = MicrophoneRack(sampleRate: 48_000.0)
        let raw = Unmanaged.passUnretained(rack).toOpaque()

        // Strip 0 EQ band 0 gain (addr 1004) & Strip 1 Compressor ratio (addr 2202)
        microphoneParameterCallback(raw, 1_004, 6.5)
        microphoneParameterCallback(raw, 2_202, 4.2)

        var outEQ: Float = 0
        var outComp: Float = 0
        #expect(microphoneReadParameterCallback(raw, 1_004, &outEQ) && abs(outEQ - 6.5) < 1e-4)
        #expect(microphoneReadParameterCallback(raw, 2_202, &outComp) && abs(outComp - 4.2) < 1e-4)
        #expect(!microphoneReadParameterCallback(raw, 999, &outEQ))
        microphoneResetCallback(raw)
    }

    @Test func configurableDCCutCutoffPreserves32FootPipeOrganSubBassAndSerializes() throws {
        let sr = 48_000.0
        let rack = MicrophoneRack(sampleRate: sr)
        #expect(rack.dcCutCutoffHz == 8.0)
        #expect(rack.captureState().dcCutCutoffHz == nil)

        // Clamping to [1.5, 20.0] Hz
        rack.dcCutCutoffHz = 0.1
        #expect(rack.dcCutCutoffHz == 1.5)
        rack.dcCutCutoffHz = 80.0
        #expect(rack.dcCutCutoffHz == 20.0)

        // 2.0 Hz DC cut strips DC bias while preserving 32' C0 (16.35 Hz) within < 0.05 dB
        rack.dcCutCutoffHz = 2.0
        rack.prepare(sampleRate: sr, maxChannels: 2, maxFrames: 2_048)
        rack.bypassed = true

        let frames = 96_000 // 2.0 s settle time for 2 Hz HPF
        var lowL = [Float](repeating: 0, count: frames)
        var lowR = [Float](repeating: 0, count: frames)
        let fC0 = 16.351597831287414
        for i in 0..<frames {
            let s = Float(0.30 + 0.40 * sin(2.0 * .pi * fC0 * Double(i) / sr))
            lowL[i] = s
            lowR[i] = s
        }
        lowL.withUnsafeMutableBufferPointer { lb in
            lowR.withUnsafeMutableBufferPointer { rb in
                let ptrs = [lb.baseAddress!, rb.baseAddress!]
                ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: frames) }
            }
        }
        let tail = (frames - 16_384)..<frames
        let lowMean = lowL[tail].reduce(0, +) / Float(tail.count)
        let lowPeak = lowL[tail].reduce(Float(0)) { max($0, abs($1)) }
        let lowGainDB = 20.0 * log10(Double(lowPeak) / 0.40)
        #expect(abs(lowMean) < 0.015)
        #expect(abs(lowGainDB) < 0.08)

        // Live lock-free update to 18.0 Hz significantly attenuates 16.35 Hz (~ -3.9 dB)
        rack.dcCutCutoffHz = 18.0
        var hiL = [Float](repeating: 0, count: 48_000)
        var hiR = [Float](repeating: 0, count: 48_000)
        for i in 0..<48_000 {
            let s = Float(0.40 * sin(2.0 * .pi * fC0 * Double(i) / sr))
            hiL[i] = s
            hiR[i] = s
        }
        hiL.withUnsafeMutableBufferPointer { lb in
            hiR.withUnsafeMutableBufferPointer { rb in
                let ptrs = [lb.baseAddress!, rb.baseAddress!]
                ptrs.withUnsafeBufferPointer { rack.process(channels: $0, frameCount: 48_000) }
            }
        }
        let hiPeak = hiL.suffix(12_000).reduce(Float(0)) { max($0, abs($1)) }
        let hiGainDB = 20.0 * log10(Double(hiPeak) / 0.40)
        #expect(hiGainDB < -3.0 && hiGainDB > -4.8)

        // Codable round-trip + default reset
        rack.dcCutCutoffHz = 3.0
        let snap = rack.captureState()
        #expect(snap.dcCutCutoffHz == 3.0)
        let encoded = try JSONEncoder().encode(snap)
        let restored = MicrophoneRack(sampleRate: sr)
        restored.applyState(try JSONDecoder().decode(MicrophoneState.self, from: encoded))
        #expect(restored.dcCutCutoffHz == 3.0)

        restored.applyState(nil)
        #expect(restored.dcCutCutoffHz == 8.0)

        // Custom init cutoff
        let organRack = MicrophoneRack(sampleRate: sr, dcCutCutoffHz: 2.5)
        #expect(organRack.dcCutCutoffHz == 2.5)
    }
}

@MainActor @Suite struct MicrophoneChannelStackTests {
    private func rack(linked: Bool) -> MicrophoneRack {
        let rack = MicrophoneRack()
        rack.prepare(sampleRate: 48_000, maxChannels: 4, maxFrames: 512)
        rack.setLinked(linked, from: 0)
        for (k, strip) in rack.strips.prefix(4).enumerated() {
            strip.gainDB = Double(k) * -2
            strip.eq.isBypassed = k == 3
            if var band = strip.eq.bands.first {
                band.gainDB = Double(k) * 3 - 4
                band.isEnabled = true
                strip.eq.bands[0] = band
            }
        }
        return rack
    }

    private func view(_ rack: MicrophoneRack, count: Int, compressor: Bool) -> some View {
        MicrophoneChannelView(
            rack: rack, count: count, selected: 1, revision: 0,
            tint: { i, _ in [Color.red, .green, .blue, .orange][i % 4] },
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in }, close: {},
            showsCompressor: compressor
        )
        .frame(width: 1_000, height: 720)
    }

    @discardableResult
    private func render(_ content: some View, to name: String?) -> Bool {
        let renderer = ImageRenderer(content: content)
        renderer.scale = 1
        guard let image = renderer.cgImage else { return false }
        if let name {
            let dir = URL(fileURLWithPath: "/tmp/forte_shots", isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let dest = CGImageDestinationCreateWithURL(dir.appendingPathComponent(name) as CFURL,
                                                           UTType.png.identifier as CFString, 1, nil) {
                CGImageDestinationAddImage(dest, image, nil)
                CGImageDestinationFinalize(dest)
            }
        }
        return image.width > 0
    }

    @Test func stackedLayoutBuildsForFourIndependentChannels() {
        let rack = rack(linked: false)
        #expect(MicrophoneChannelView(rack: rack, count: 4, selected: 0, revision: 0,
                                      inspect: { _ in }, beginEdit: {},
                                      recordEdit: { _, _ in }, close: {}).isStacked)
        #expect(render(view(rack, count: 4, compressor: false), to: "mic_stack_eq.png"))
        #expect(render(view(rack, count: 4, compressor: true), to: "mic_stack_comp.png"))
    }

    @Test func singleStripForLinkedOrMonoRack() {
        let linked = rack(linked: true)
        #expect(!MicrophoneChannelView(rack: linked, count: 4, selected: 0, revision: 0,
                                       inspect: { _ in }, beginEdit: {},
                                       recordEdit: { _, _ in }, close: {}).isStacked)
        #expect(render(view(linked, count: 4, compressor: false), to: nil))
        #expect(render(view(linked, count: 4, compressor: true), to: nil))
        let mono = rack(linked: false)
        #expect(!MicrophoneChannelView(rack: mono, count: 1, selected: 0, revision: 0,
                                       inspect: { _ in }, beginEdit: {},
                                       recordEdit: { _, _ in }, close: {}).isStacked)
        #expect(render(view(mono, count: 1, compressor: false), to: nil))
        #expect(render(view(mono, count: 1, compressor: true), to: nil))
    }

    @Test func externalModuleRoutesAndPrimaryScopeAcrossMonoStereoAndSurround5_1() {
        #expect(MicrophoneChannelModule.allCases == [.equalizer, .compressor])
        #expect(MicrophoneChannelModule.equalizer.id == "Equalizer")
        #expect(MicrophoneChannelModule.compressor.id == "Compressor")

        let palette: [Color] = [.red, .green, .blue, .orange, .purple, .cyan]

        func modularView(
            _ rack: MicrophoneRack,
            count: Int,
            selected: Int = 0,
            titles: [String]? = nil,
            module: MicrophoneChannelModule,
            width: CGFloat = 1_000
        ) -> some View {
            MicrophoneChannelView(
                rack: rack,
                count: count,
                selected: selected,
                revision: 0,
                titles: titles,
                tint: { i, _ in palette[i % palette.count] },
                inspect: { _ in },
                beginEdit: {},
                recordEdit: { _, _ in },
                close: nil,
                module: module
            )
            .frame(width: width, height: 720)
        }

        // 1. Module resolution overrides showsCompressor when module != nil
        let monoRack = rack(linked: true)
        let eqOverride = MicrophoneChannelView(
            rack: monoRack, count: 1, selected: 0, revision: 0,
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
            close: nil, showsCompressor: true, module: .equalizer
        )
        let compOverride = MicrophoneChannelView(
            rack: monoRack, count: 1, selected: 0, revision: 0,
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
            close: nil, showsCompressor: false, module: .compressor
        )
        #expect(!eqOverride.isCompressor)
        #expect(compOverride.isCompressor)

        // 2. 1ch Mono (Equalizer & Compressor, close: nil)
        for mod in MicrophoneChannelModule.allCases {
            #expect(render(modularView(monoRack, count: 1, module: mod), to: nil))
        }

        // 3. 2ch Stereo (Linked & Unlinked; wide inline pills + narrow compact menu fallback) + 1-click unlink
        let stereoRack = MicrophoneRack()
        stereoRack.prepare(sampleRate: 48_000, maxChannels: 2, maxFrames: 512)
        stereoRack.strips[0].gainDB = -3.5
        #expect(stereoRack.linked)

        for mod in MicrophoneChannelModule.allCases {
            #expect(render(modularView(stereoRack, count: 2, selected: 0, module: mod, width: 1_000), to: nil))
            #expect(render(modularView(stereoRack, count: 2, selected: 0, module: mod, width: 460), to: nil))
        }

        var beginCount = 0
        var inspectedIndex: Int?
        let interactiveStereo = MicrophoneChannelView(
            rack: stereoRack, count: 2, selected: 0, revision: 0,
            inspect: { inspectedIndex = $0 },
            beginEdit: { beginCount += 1 },
            recordEdit: { _, _ in },
            close: nil,
            module: .equalizer
        )
        interactiveStereo.selectChannel(1)
        #expect(!stereoRack.linked)
        #expect(beginCount == 1)
        #expect(inspectedIndex == 1)
        #expect(abs(stereoRack.strips[1].gainDB - (-3.5)) < 1e-9)

        interactiveStereo.selectChannel(0)
        #expect(!stereoRack.linked)
        #expect(beginCount == 1)
        #expect(inspectedIndex == 0)

        for mod in MicrophoneChannelModule.allCases {
            #expect(render(modularView(stereoRack, count: 2, selected: 1, module: mod, width: 1_000), to: nil))
            #expect(render(modularView(stereoRack, count: 2, selected: 1, module: mod, width: 460), to: nil))
        }

        // 4. 6ch 5.1 Surround with LFE mask (Linked & Unlinked, compact menu fallback for count > 4)
        let surround = StageChannel.surround5_1()
        let surroundTitles = surround.map(\.menuTitle)
        let surroundRack = MicrophoneRack()
        surroundRack.prepare(sampleRate: 48_000, maxChannels: 6, maxFrames: 512)
        surroundRack.setLFEChannelMask(surround.lfeBitmask)
        #expect(surroundRack.lfeChannelMask != 0)

        for mod in MicrophoneChannelModule.allCases {
            #expect(render(modularView(surroundRack, count: 6, selected: 0, titles: surroundTitles, module: mod), to: nil))
            // Viewing independent LFE channel 3 while Link Processing remains ON
            #expect(render(modularView(surroundRack, count: 6, selected: 3, titles: surroundTitles, module: mod), to: nil))
        }

        // Selecting LFE ch 3 while linked keeps Link Processing ON; clicking non-LFE ch 0 from LFE returns to linked main mics;
        // clicking non-LFE ch 1 while already viewing linked main mics unlinks.
        var surroundBegins = 0
        var surroundInspected: Int?
        let surroundFromMain = MicrophoneChannelView(
            rack: surroundRack, count: 6, selected: 0, revision: 0, titles: surroundTitles,
            inspect: { surroundInspected = $0 }, beginEdit: { surroundBegins += 1 }, recordEdit: { _, _ in },
            close: nil, module: .equalizer
        )
        surroundFromMain.selectChannel(3)
        #expect(surroundRack.linked && surroundBegins == 0 && surroundInspected == 3)

        let surroundFromLFE = MicrophoneChannelView(
            rack: surroundRack, count: 6, selected: 3, revision: 0, titles: surroundTitles,
            inspect: { surroundInspected = $0 }, beginEdit: { surroundBegins += 1 }, recordEdit: { _, _ in },
            close: nil, module: .equalizer
        )
        surroundFromLFE.selectChannel(0)
        #expect(surroundRack.linked && surroundBegins == 0 && surroundInspected == 0)

        surroundFromMain.selectChannel(1)
        #expect(!surroundRack.linked && surroundBegins == 1 && surroundInspected == 1)

        for mod in MicrophoneChannelModule.allCases {
            #expect(render(modularView(surroundRack, count: 6, selected: 3, titles: surroundTitles, module: mod), to: nil))
        }
    }

    @Test func showsInputFiltersFlagControlsToolbarButtonsAcrossLayouts() throws {
        let surround = StageChannel.surround5_1()
        let surroundTitles = surround.map(\.menuTitle)
        let surroundRack = MicrophoneRack()
        surroundRack.prepare(sampleRate: 48_000, maxChannels: 6, maxFrames: 512)
        surroundRack.setLFEChannelMask(surround.lfeBitmask)

        // Default `showsInputFilters` is true for backward compatibility; explicit false hides DC Cut & LFE 120 Hz.
        let defaultView = MicrophoneChannelView(
            rack: surroundRack, count: 6, selected: 0, revision: 0,
            titles: surroundTitles,
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in }
        )
        let hiddenView = MicrophoneChannelView(
            rack: surroundRack, count: 6, selected: 0, revision: 0,
            titles: surroundTitles,
            inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
            close: nil, module: .equalizer, showsInputFilters: false
        )
        #expect(defaultView.showsInputFilters)
        #expect(!hiddenView.showsInputFilters)

        func pngBytes(_ view: some View) -> Data? {
            let renderer = ImageRenderer(content: view)
            renderer.scale = 1
            guard let cg = renderer.cgImage else { return nil }
            let buf = NSMutableData()
            guard let dest = CGImageDestinationCreateWithData(buf, UTType.png.identifier as CFString, 1, nil) else {
                return nil
            }
            CGImageDestinationAddImage(dest, cg, nil)
            guard CGImageDestinationFinalize(dest) else { return nil }
            return buf as Data
        }

        // Compare identical 5.1 layout with showsInputFilters: true vs false — both render cleanly and differ in the header bar.
        let withFiltersPNG = try #require(pngBytes(
            MicrophoneChannelView(
                rack: surroundRack, count: 6, selected: 0, revision: 0,
                titles: surroundTitles,
                inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
                close: nil, module: .equalizer, showsInputFilters: true
            ).frame(width: 900, height: 520)
        ))
        let withoutFiltersPNG = try #require(pngBytes(
            MicrophoneChannelView(
                rack: surroundRack, count: 6, selected: 0, revision: 0,
                titles: surroundTitles,
                inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
                close: nil, module: .equalizer, showsInputFilters: false
            ).frame(width: 900, height: 520)
        ))
        #expect(!withFiltersPNG.isEmpty && !withoutFiltersPNG.isEmpty)
        #expect(withFiltersPNG != withoutFiltersPNG)

        // Render mono (count == 1, module != nil, close == nil), stereo (wide & compact), and unlinked 5.1 with showsInputFilters: false.
        let monoRack = rack(linked: true)
        for mod in [nil] + MicrophoneChannelModule.allCases.map(Optional.some) {
            #expect(render(
                MicrophoneChannelView(
                    rack: monoRack, count: 1, selected: 0, revision: 0,
                    inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
                    close: nil, module: mod, showsInputFilters: false
                ).frame(width: 720, height: 520),
                to: nil
            ))
        }

        let stereoRack = rack(linked: false)
        for width in [CGFloat(900), CGFloat(460)] {
            #expect(render(
                MicrophoneChannelView(
                    rack: stereoRack, count: 2, selected: 1, revision: 0,
                    inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
                    close: nil, module: .compressor, showsInputFilters: false
                ).frame(width: width, height: 560),
                to: nil
            ))
        }

        surroundRack.setLinked(false, from: 3)
        #expect(render(
            MicrophoneChannelView(
                rack: surroundRack, count: 6, selected: 3, revision: 0,
                titles: surroundTitles,
                inspect: { _ in }, beginEdit: {}, recordEdit: { _, _ in },
                close: nil, module: .compressor, showsInputFilters: false
            ).frame(width: 900, height: 720),
            to: nil
        ))
    }

    @Test func microphoneHandlesGroupInspectCallbackFallbackAndMinimumDragDistance() {
        #expect(MicrophoneHandles.dragMinimumDistance == 5)

        let positions = [SIMD3<Double>(-0.30, 0.0, 1.15), SIMD3<Double>(0.30, 0.0, 1.15)]
        let limits: [ClosedRange<Double>] = [-2.0...2.0, -2.0...2.0, 0.2...2.5]
        let proj = ViewportProjection(size: CGSize(width: 480, height: 320), matrix: matrix_identity_float4x4)
        let preview = GestureState<MicrophoneMove?>(initialValue: nil)

        // 1. Default `inspectGroup == nil` falls back to `inspect(selection)`
        var inspectedIndex: Int?
        let fallbackHandles = MicrophoneHandles(
            positions: positions,
            selection: 1,
            preview: preview,
            drag: StageDrag(),
            projection: proj,
            plane: 0.80,
            limits: limits,
            tint: { i, _ in i == 0 ? .red : .blue },
            inspect: { inspectedIndex = $0 },
            commit: { _ in }
        )
        fallbackHandles.triggerGroupInspect()
        #expect(inspectedIndex == 1)

        // 2. Explicit `inspectGroup` invokes `inspectGroup()` without calling per-mic `inspect`
        inspectedIndex = nil
        var groupCalls = 0
        let groupHandlesA = MicrophoneHandles(
            positions: positions,
            selection: 1,
            preview: preview,
            drag: StageDrag(),
            projection: proj,
            plane: 0.80,
            limits: limits,
            tint: { i, _ in i == 0 ? .red : .blue },
            inspect: { inspectedIndex = $0 },
            inspectGroup: { groupCalls += 1 },
            commit: { _ in }
        )
        groupHandlesA.triggerGroupInspect()
        #expect(groupCalls == 1)
        #expect(inspectedIndex == nil)

        let groupHandlesB = MicrophoneHandles(
            positions: positions,
            selection: 0,
            preview: preview,
            drag: StageDrag(),
            projection: proj,
            plane: 0.80,
            limits: limits,
            labels: ["L", "R"],
            tint: { i, _ in i == 0 ? .red : .blue },
            inspect: { inspectedIndex = $0 },
            commit: { _ in },
            inspectGroup: { groupCalls += 1 }
        )
        groupHandlesB.triggerGroupInspect()
        #expect(groupCalls == 2)
        #expect(inspectedIndex == nil)
        #expect(render(groupHandlesB, to: nil))
    }

    @Test func roomPanelStandardAndCathedralLimitsRenderWithoutClamping() {
        #expect(RoomDimensionLimits.standard.width == 5.0...36.0)
        #expect(RoomDimensionLimits.standard.length == 5.0...48.0)
        #expect(RoomDimensionLimits.standard.height == 2.6...24.0)
        #expect(RoomDimensionLimits.cathedral.width == 5.0...45.0)
        #expect(RoomDimensionLimits.cathedral.length == 5.0...110.0)
        #expect(RoomDimensionLimits.cathedral.height == 2.6...45.0)

        // 1. Anechoic mode with default limits
        var anechoic = RoomDesign()
        let defaultPanel = RoomPanel(
            draft: Binding(get: { anechoic }, set: { anechoic = $0 }),
            applied: anechoic,
            layout: StageLayout(center: .zero),
            microphones: [SIMD3(-0.3, 0, 1.2), SIMD3(0.3, 0, 1.2)],
            apply: { _ in },
            close: {}
        )
        #expect(defaultPanel.limits == .standard)
        #expect(render(defaultPanel.frame(width: 340, height: 480), to: nil))

        // 2. Cathedral-scale enabled room (`42 × 95 × 38 m`) with `.cathedral` limits
        var cathedral = RoomDesign()
        cathedral.enabled = true
        cathedral.width = 42.0
        cathedral.length = 95.0
        cathedral.height = 38.0
        let cathedralPanel = RoomPanel(
            draft: Binding(get: { cathedral }, set: { cathedral = $0 }),
            applied: cathedral,
            layout: StageLayout(center: .zero, footprints: [CGRect(x: -4, y: -2, width: 8, height: 3)]),
            microphones: [SIMD3(-2.0, 12.0, 4.5), SIMD3(2.0, 12.0, 4.5)],
            limits: .cathedral,
            apply: { _ in },
            close: {}
        )
        #expect(cathedralPanel.limits == .cathedral)
        #expect(render(cathedralPanel.frame(width: 360, height: 640), to: nil))
        #expect(cathedral.width == 42.0 && cathedral.length == 95.0 && cathedral.height == 38.0)
    }
}
