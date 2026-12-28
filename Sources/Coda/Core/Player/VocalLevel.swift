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
    private var lowMid: Float = 0
    private var current: Float = 1

    /// Processes interleaved stereo float samples in place.
    func process(_ samples: UnsafeMutablePointer<Float>, frames: Int, sampleRate: Double) {
        let target = VocalLevel.target.value
        // Fully open and settled: bit-transparent passthrough.
        guard target < 1 || current < 0.999 else { current = 1; lowMid = 0; return }
        guard frames > 0, sampleRate > 0 else { return }
        // One-pole low-pass for the centre signal at ~180 Hz: below it the
        // centre (bass, kick drum) stays, above it the vocal scales.
        let alpha = Float(1 - exp(-2 * Double.pi * 180 / sampleRate))
        // ~30 ms gain ramp so slider moves do not zipper.
        let ramp = Float(1 - exp(-1 / (0.03 * sampleRate)))
        for frame in 0..<frames {
            current += (target - current) * ramp
            let left = samples[frame * 2]
            let right = samples[frame * 2 + 1]
            let mid = (left + right) * 0.5
            let side = (left - right) * 0.5
            lowMid += alpha * (mid - lowMid)
            let scaledMid = lowMid + current * (mid - lowMid)
            samples[frame * 2] = side + scaledMid
            samples[frame * 2 + 1] = scaledMid - side
        }
    }
}
