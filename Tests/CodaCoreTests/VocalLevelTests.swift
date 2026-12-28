import Foundation
import Testing
@testable import CodaCore

/// Synthetic proof that the vocal slider removes the centre vocal
/// instead of merely turning everything down: a centre 220/440 Hz
/// "vocal", a centre 60 Hz bass and a pure-side 880 Hz accompaniment.
@Suite("Vocal level tests")
struct VocalLevelTests {
    private func amplitudes(level: Float) -> (vocal220: Double, vocal440: Double,
                                              accompaniment: Double, bass: Double) {
        let sampleRate = 44100.0
        let frames = 44100
        var samples = [Float](repeating: 0, count: frames * 2)
        for frame in 0..<frames {
            let t = Double(frame) / sampleRate
            let vocal = 0.25 * sin(2 * .pi * 220 * t) + 0.5 * sin(2 * .pi * 440 * t)
            let bass = 0.3 * sin(2 * .pi * 60 * t)
            let accompaniment = 0.4 * sin(2 * .pi * 880 * t)
            samples[frame * 2] = Float(vocal + bass + accompaniment)
            samples[frame * 2 + 1] = Float(vocal + bass - accompaniment)
        }
        VocalLevel.set(level)
        let processor = VocalLevelProcessor()
        // Two passes: the first settles the 30 ms gain ramp and filters.
        for _ in 0..<2 {
            samples.withUnsafeMutableBufferPointer { buffer in
                processor.process(buffer.baseAddress!, frames: frames, sampleRate: sampleRate)
            }
        }
        VocalLevel.set(1)
        func amplitude(_ frequency: Double) -> Double {
            let segment = Array(samples[(frames / 2 * 2)...].enumerated()
                .filter { $0.offset % 2 == 0 }.map(\.element))
            var real = 0.0, imaginary = 0.0
            for (index, value) in segment.enumerated() {
                let phase = 2 * Double.pi * frequency * Double(index) / sampleRate
                real += Double(value) * cos(phase)
                imaginary += Double(value) * sin(phase)
            }
            return 2 * hypot(real, imaginary) / Double(segment.count)
        }
        return (amplitude(220), amplitude(440), amplitude(880), amplitude(60))
    }

    @Test func levelZeroRemovesCentreVocalKeepsAccompanimentAndBass() {
        let result = amplitudes(level: 0)
        #expect(result.vocal440 < 0.05)
        #expect(result.vocal220 < 0.06)
        #expect(result.accompaniment > 0.4)
        #expect(result.bass > 0.15)
    }

    @Test func levelOneIsTransparent() {
        let result = amplitudes(level: 1)
        #expect(abs(result.vocal440 - 0.5) < 0.02)
        #expect(abs(result.accompaniment - 0.4) < 0.02)
    }
}
