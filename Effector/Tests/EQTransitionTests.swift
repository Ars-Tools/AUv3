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

    @Test("Band changes take effect on the first sample of the next render")
    func immediateBandUpdates() {
        for (effect, id) in [(ParametricEQ() as any EffectProcessor, "band5.gain"),
                             (GraphicEQ() as any EffectProcessor, "band.9")] {
            effect.prepare(sampleRate: 48_000, maxChannels: 1, maxFrames: 128)
            _ = render(effect, [0])
            effect.setParameterValue(12, for: id)
            let first = render(effect, [0.1])
            #expect(first[0] > 0.12)

            effect.setParameterValue(0, for: id)
            #expect(render(effect, [0, 0]) == [0, 0])
            effect.setParameterValue(-12, for: id)
            let next = render(effect, [0.1])
            #expect(next[0] < 0.09)
        }
    }

    @Test("Hard bypass passes dry audio and freezes the filter state")
    func bypass() {
        for (effect, id) in [(ParametricEQ() as any EffectProcessor, "band3.gain"),
                             (GraphicEQ() as any EffectProcessor, "band.5")] {
            effect.prepare(sampleRate: 48_000, maxChannels: 1, maxFrames: 13)
            effect.setParameterValue(12, for: id)
            let tail = [Float](repeating: 0, count: 128)
            let reference = render(effect, [0.5] + tail)
            #expect(reference.dropFirst().contains { abs($0) > 0.001 })
            effect.reset()
            _ = render(effect, [0.5])
            effect.isBypassed = true
            let dry = [Float](repeating: -0.25, count: 77)
            #expect(render(effect, dry) == dry)
            effect.isBypassed = false
            #expect(render(effect, tail) == Array(reference.dropFirst()))
        }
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

    @Test("High shelf preserves DC and output trim retains its separate 5 ms ramp")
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
            #expect(abs(boosted[120] - 0.249054) < 0.0001)
            #expect(abs(boosted[240] - 0.398107) < 0.0001)
            #expect(abs(boosted.last! - 0.398107) < 0.0001)
        }
    }
}
