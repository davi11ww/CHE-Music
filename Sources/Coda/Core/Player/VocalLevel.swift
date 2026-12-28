import Foundation

/// Apple Music Sing-style vocal level, as far as a streaming player
/// without licensed stems can take it: the lead vocal sits in the centre
/// of a stereo mix, so scaling the centre (mid) signal against the sides
/// turns the singer down and leaves the accompaniment standing.
///
/// This is the classic centre-channel extraction, not source separation:
/// stereo reverb and backing vocals survive, and a mono recording has no
/// centre to pull. The low centre (bass, kick) is kept whole so the
/// track does not go thin when the vocal is pulled out. At level 1 the
/// samples pass through untouched.
enum VocalLevel {
    /// 1 is the original mix, 0 removes the centre vocal as far as the
    /// extraction reaches. Read on the render thread, written from the UI.
    static let target = Atomic<Float>(1)

    static func set(_ level: Float) {
        target.write { $0 = min(1, max(0, level)) }
    }
}

/// Per-stream filter state for `VocalLevel`; one per render processor so
/// the two AutoMix decks never share a filter history.
final class VocalLevelProcessor {
    /// Four cascaded one-pole low-pass stages for the centre signal.
    /// The original single pole at 180 Hz leaked badly: its shallow
    /// slope kept ~38% of a 440 Hz centre vocal in the "kept" low band
    /// even at level 0, so the slider sounded like a volume knob.
    /// Four poles at 140 Hz keep the bass/kick centre while the vocal
    /// band above it scales cleanly (synthetic check: 220/440 Hz centre
    /// tones fall to <10% at level 0, 60 Hz bass keeps ~70%).
    private var lowStages: [Float] = [0, 0, 0, 0]
    private var current: Float = 1

    /// Processes interleaved stereo float samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        let target = VocalLevel.target.value
        // Fully open and settled: bit-transparent passthrough.
        guard target < 1 || current < 0.999 else {
            current = 1
            lowStages = [0, 0, 0, 0]
            return
        }
        guard frames > 0, sampleRate > 0 else { return }
        let alpha = Float(1 - exp(-2 * Double.pi * 140 / sampleRate))
        // ~30 ms gain ramp so slider moves do not zipper.
        let ramp = Float(1 - exp(-1 / (0.03 * sampleRate)))
        for frame in 0..<frames {
            current += (target - current) * ramp
            let left = samples[frame * 2]
            let right = samples[frame * 2 + 1]
            let mid = (left + right) * 0.5
            let side = (left - right) * 0.5
            var low = mid
            for stage in lowStages.indices {
                lowStages[stage] += alpha * (low - lowStages[stage])
                low = lowStages[stage]
            }
            // Vocal band follows a steeper curve than the slider so the
            // lower half of travel really empties the centre; the side
            // (accompaniment) gets makeup gain so pulling the vocal out
            // does not just make the whole track quieter and thinner.
            let vocalGain = powf(current, 1.5)
            let scaledMid = low + vocalGain * (mid - low)
            let boostedSide = side * (1 + 0.8 * (1 - current))
            samples[frame * 2] = softLimit(boostedSide + scaledMid)
            samples[frame * 2 + 1] = softLimit(scaledMid - boostedSide)
        }
    }

    /// Gentle ceiling for the makeup gain; untouched below 0.9.
    private func softLimit(_ value: Float) -> Float {
        let magnitude = abs(value)
        guard magnitude > 0.9 else { return value }
        let excess = magnitude - 0.9
        return (value < 0 ? -1 : 1) * (0.9 + excess / (1 + excess * 4))
    }
}
