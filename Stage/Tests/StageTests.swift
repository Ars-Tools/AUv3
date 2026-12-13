import Foundation
import PSP
import Testing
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
        rack.setLinked(false, from: 0)
        rack.strips[2].gainDB = -6
        let state = try JSONEncoder().encode(rack.captureState())
        rack.resetAllToCleanDefaults()
        rack.applyState(try JSONDecoder().decode(MicrophoneState.self, from: state))
        #expect(!rack.linked && rack.strips[2].gainDB == -6)
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 1536)
        defer { samples.deallocate() }
        samples.initialize(repeating: 1, count: 1536)
        [samples, samples+512, samples+1024].withUnsafeBufferPointer {
            rack.process(channels: $0, frameCount: 512)
        }
        #expect(samples[0] == 1 && samples[1023] == 1)
        #expect(abs(samples[1535] - 0.501187) < 0.00001)
    }

    @Test func geometryUsesSceneCoordinates() {
        var room = RoomDesign()
        room.enabled = true
        let layout = StageLayout(center: SIMD3(3,-4,1))
        let scene = RecordingGeometry(layout: layout, room: room, microphones: [[2,2,1]], tint: .one)
        let mesh = scene.wireframe()
        #expect(mesh.vertices.count == 50)
        #expect(mesh.vertices.first == SIMD3<Float>(-0.5,-8.5,1))
    }
}
