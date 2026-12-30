import Foundation
import MelismaModel

/// Pure lyric advance policy (no SwiftUI / UIKit dependency so the exact
/// decision table can be unit-tested directly).
///
/// Build 227 feedback (authoritative, AM-matched):
/// - After the **current line's last sung syllable finishes**, as soon as a real
///   pause begins, focus/scroll jumps to the NEXT line and WAITS there. The
///   next line is shown (focused, un-dimmed) but its real syllables are **not
///   swept early** — word-by-word sweep still starts exactly at the first real
///   syllable cue. The waiting is implemented by prepending one invisible
///   space lead word spanning `[leadStart, firstCue)`; real words keep their
///   authored timestamps.
/// - **Any real pause (gap >= 0.45 s, short pause or long interlude)**:
///   AM behaviour — jump to the next line after the previous line finished
///   and WAIT there. The wait window is at least `minimumLeadBuffer` (0.35 s):
///   `leadStart = min(prevFinish + 0.25, firstCue - 0.35)`; it is never
///   earlier than `prevFinish`. A long interlude (>= 3.0 s) therefore waits
///   through the whole pause; a 0.6–2.9 s breath pause jumps right after the
///   previous syllable finishes (or ~0.35 s before the next cue if the pause
///   is only ~0.45 s), instead of staying frozen on the finished line.
/// - **Contiguous singing (gap < 0.45 s, including overlaps)**: no lead word;
///   the range starts at the next line's own first cue, so focus switches at
///   that cue. This is the "紧接不提前" branch, and it can still never preempt
///   a line that is being sung because `previousFinish` is the true last
///   syllable end (never a stretched line duration and never the next line's
///   early `line.time`).
///
/// Why 0.45 s: below that the next syllable starts essentially right after
/// the previous one ends (legato / next line directly in); inserting a lead
/// word there would flash focus for < 0.35 s and steal attention from the
/// line still finishing. Pop/rap breath pauses normally cluster around
/// 0.45–2.5 s and interrogative long interludes are >= 3.0 s; `longGapThreshold`
/// is kept for callers/diagnostics that want to classify an interlude, but it
/// no longer gates lead insertion (any pause qualifies).
enum LyricsGapTiming {
    static let longGapThreshold: TimeInterval = 3.0
    static let postFinishDelay: TimeInterval = 0.25
    static let minimumLeadBuffer: TimeInterval = 0.35
    static let minimumPauseGap: TimeInterval = 0.45

    /// `firstCue` is the TRUE first sung timestamp (first syllable start for
    /// AM/TTML word timing, line `time` for plain LRC), NOT an extended line
    /// end and NOT AM's earlier line-level `line.time`.
    static func gapDuration(firstCue: TimeInterval, previousFinish: TimeInterval?) -> TimeInterval? {
        guard let prev = previousFinish, prev.isFinite, firstCue.isFinite else { return nil }
        return firstCue - prev
    }

    static func isLongGap(firstCue: TimeInterval, previousFinish: TimeInterval?) -> Bool {
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: previousFinish) else { return false }
        return gap >= longGapThreshold
    }

    /// A real pause between the end of the previous sung line and the next
    /// line's first syllable. Contiguous singing (below this) keeps the old
    /// "switch exactly at the next cue" behaviour.
    /// Tolerance for Double timestamp subtraction (millisecond media clocks
    /// can otherwise turn an exact 0.45 s pause into 0.4499999999999993).
    private static let epsilon: TimeInterval = 1e-6

    static func isPause(firstCue: TimeInterval, previousFinish: TimeInterval?) -> Bool {
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: previousFinish) else { return false }
        return gap + epsilon >= minimumPauseGap
    }

    /// Timestamp at which focus may move to this line and wait (AM behaviour).
    /// Returns `nil` only for contiguous singing / overlapping lines.
    static func leadStart(firstCue: TimeInterval, previousFinish: TimeInterval?) -> TimeInterval? {
        guard let prev = previousFinish, prev.isFinite, firstCue.isFinite else { return nil }
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: prev),
              gap + epsilon >= minimumPauseGap else { return nil }
        let earliestAfterFinish = prev + postFinishDelay
        let latestBeforeCue = firstCue - minimumLeadBuffer
        let start = min(earliestAfterFinish, latestBeforeCue)
        // Never move focus before the previous line has actually finished.
        guard start > prev else { return nil }
        return start
    }
}
