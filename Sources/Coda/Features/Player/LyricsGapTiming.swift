import Foundation
import MelismaModel

/// Pure gap-based lyric advance policy (no SwiftUI / UIKit dependency so the
/// exact decision table can be unit-tested directly).
///
/// Rule (user spec, authoritative):
/// - **Large inter-line gap (>= 3.0 s of clear silence / interlude):**
///   allow showing the next line EARLY so it waits on screen to be sung.
/// - **Small inter-line gap (< 3.0 s, tightly connected singing):**
///   NEVER advance early — keep focus on the current line until its cue ends
///   and switch exactly at the next line's own start timestamp.
///
/// Why 3.0 s (rationale documented in the handoff .md):
/// 1. In pop/rap vocals, normal breath / phrase pauses between tightly sung
///    lines cluster around 0.1–2.5 s; build 224's `1.0...3.5 s` window treated
///    ordinary breath pauses as "advance early" and rejected pauses > 3.5 s
///    (exactly backwards).
/// 2. MelismaKit's `LyricsTimeline` itself only creates interlude-dot markers
///    when a bounds gap reaches 4.0 s. A 3.0 s threshold sits cleanly above
///    normal breathing while still classifying clear pauses/interludes (and
///    has NO upper bound, so 4 s, 10 s, 30 s instrumental breaks all qualify).
/// 3. Even for large gaps, switching happens `postFinishDelay` (0.25 s) AFTER
///    the previous line's last syllable finishes — never cutting off the line
///    currently being sung.
enum LyricsGapTiming {
    static let longGapThreshold: TimeInterval = 3.0
    static let postFinishDelay: TimeInterval = 0.25
    static let minimumLeadBuffer: TimeInterval = 0.35

    /// `firstCue` is the TRUE first sung timestamp (first syllable start for
    /// AM/TTML word timing, line `time` for plain LRC), NOT an extended line end.
    static func gapDuration(firstCue: TimeInterval, previousFinish: TimeInterval?) -> TimeInterval? {
        guard let prev = previousFinish, prev.isFinite, firstCue.isFinite else { return nil }
        return firstCue - prev
    }

    static func isLongGap(firstCue: TimeInterval, previousFinish: TimeInterval?) -> Bool {
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: previousFinish) else { return false }
        return gap >= longGapThreshold
    }

    /// Returns the timestamp at which focus may move to this line to wait for
    /// singing, or `nil` when the gap is small (focus must NOT move early).
    static func leadStart(firstCue: TimeInterval, previousFinish: TimeInterval?) -> TimeInterval? {
        guard isLongGap(firstCue: firstCue, previousFinish: previousFinish),
              let prev = previousFinish else { return nil }
        return min(firstCue - minimumLeadBuffer, prev + postFinishDelay)
    }
}
