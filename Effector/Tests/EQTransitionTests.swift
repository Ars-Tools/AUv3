import EQ
import Effector
import Foundation
import Testing

struct EQTransitionTests {
    private func render(_ effect: any EffectProcessor, _ source: [Float]) -> [Float] {
        var samples = source
        samples.withUnsafeMutableBufferPointer { buffer in
            var channel = buffer.baseAddress!
            withUnsafePointer(to: &channel) { pointer in
                effect.process(channels: UnsafeBufferPointer(start: pointer, count: 1), frameCount: buffer.count)
            }
        }
        return samples
    }

    @Test("Moving EQ bands converge across short blocks and preserve independent channels")
    func rapidEdits() {
        let filter = ParametricEQ()
        filter.prepare(sampleRate: 48_000, maxChannels: 6, maxFrames: 64)
        let frames = 37
        let samples = UnsafeMutablePointer<Float>.allocate(capacity: 6 * frames)
        defer { samples.deallocate() }
        let channels = (0..<6).map { samples.advanced(by: $0 * frames) }
        var peak: Float = 0
        var settled: Float = 0
        for block in 0..<360 {
            if block < 200 {
                filter.bands[2].frequencyHz = 200 + Double(block) * 12
                filter.bands[2].gainDB = sin(Double(block) * 0.1) * 12
                filter.bands[2].q = 0.5 + Double(block % 9)
            } else if block == 200 {
                filter.bands[2] = ParametricBand(id: 2, shape: .peaking, frequencyHz: 1000, gainDB: 6, q: 1)
            }
            for frame in 0..<frames {
                let phase = Double(block * frames + frame) * .pi / 24
                for channel in 0..<6 { channels[channel][frame] = Float(channel) * 0.02 * Float(sin(phase)) }
            }
            channels.withUnsafeBufferPointer { filter.process(channels: $0, frameCount: frames) }
            for frame in 0..<frames {
                let output = channels[5][frame]
                peak = max(peak, abs(output))
                if block >= 350 { settled = max(settled, abs(output)) }
                #expect(channels[0][frame] == 0)
                #expect(abs(channels[1][frame] * 5 - output) < 0.00001)
            }
        }
        #expect(peak < 0.55)
        #expect(abs(settled - 0.199526) < 0.001)
    }

    @Test("EQ changes keep a sustained signal continuous and settle to the requested level")
    func sustainedSignal() {
        let level: Float = 0.10
        let steady = Array(repeating: level, count: 4096)
        let parametric = ParametricEQ()
        parametric.prepare(sampleRate: 48000, maxChannels: 1, maxFrames: 128)
        parametric.bands[4].frequencyHz = 12000
        let before = render(parametric, steady)
        parametric.bands[4].gainDB = 18
        let after = render(parametric, steady)
        let shelfStep = abs(after[0] - before.last!)
        #expect(shelfStep < 0.002)
        #expect(after.allSatisfy { abs($0 - level) < 0.002 })
        #expect(abs(after.last! - level) < 0.0001)

        for effect in [parametric, GraphicEQ()] as [any EffectProcessor] {
            effect.prepare(sampleRate: 48000, maxChannels: 1, maxFrames: 128)
            let initial = render(effect, steady)
            effect.setParameterValue(12, for: "outputGain")
            let boosted = render(effect, steady)
            let gainStep = abs(boosted[0] - initial.last!)
            #expect(gainStep < 0.002)
            #expect(zip(boosted, boosted.dropFirst()).allSatisfy { abs($1 - $0) < 0.002 })
            #expect(abs(boosted.last! - 0.398107) < 0.0001)
        }
    }
}
