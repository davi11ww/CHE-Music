import Foundation
import MelismaModel

/// Pure lyric advance policy (no SwiftUI / UIKit dependency so the exact
/// decision table can be unit-tested directly).
///
/// Build 227 feedback (authoritative, AM-matched), retuned in build 230:
/// - After the **current line's last sung syllable finishes**, as soon as a real
///   pause begins, focus/scroll jumps to the NEXT line and WAITS there. The
///   next line is shown (focused, un-dimmed) but its real syllables are **not
///   swept early** — word-by-word sweep still starts exactly at the first real
///   syllable cue. The waiting is implemented by prepending one invisible
///   space lead word spanning `[leadStart, firstCue)`; real words keep their
///   authored timestamps.
/// - **Any real pause (gap >= 0.45 s, short pause or long interlude)**:
///   AM behaviour — jump to the next line after the previous line finished
///   and WAIT there.
///
///   Build 230 tuning (真机反馈 build 227 仍偏晚，小幅前移):
///   - old (build 227): `leadStart = min(prevFinish + 0.25, firstCue - 0.35)`
///   - new (build 230): `leadStart = max(prevFinish + 0.05,
///                       min(prevFinish + 0.15, firstCue - 0.45))`
///   i.e. `postFinishDelay` 0.25 → 0.15 s, `minimumLeadBuffer` 0.35 → 0.45 s,
///   plus a 0.05 s floor after `prevFinish` so focus never jumps onto the
///   previous line while it is still finishing.
///
///   Segment table by `gap = firstCue - prevFinish`:
///   - gap < 0.45 s (contiguous singing / overlap): NO lead word; focus stays
///     on the previous line and switches exactly at `firstCue` (unchanged).
///   - 0.45 s <= gap < 0.50 s: old start = prev + 0.10…0.15; new start =
///     prev + 0.05 (firstCue - 0.45 falls at/before prev, floored at +0.05):
///     ~0.05–0.10 s earlier, waiting 0.40–0.45 s before the real cue.
///   - 0.50 s <= gap < 0.60 s: new start = firstCue - 0.45 (wait window 0.45 s);
///     old start = firstCue - 0.35 → 0.10 s earlier.
///   - gap >= 0.60 s (breath pause through long interlude >= 3.0 s): new start
///     = prevFinish + 0.15; old = prevFinish + 0.25 → 0.10 s earlier, waiting
///     at least 0.45 s (whole interlude for long gaps).
///   In every pause case only the invisible space lead word is highlighted;
///   real syllables still begin at their authored `firstCue`, so no real lyric
///   is sung/highlighted early and the previous line's last syllable has
///   always ended before the switch.
/// - **Contiguous singing (gap < 0.45 s, including overlaps)**: no lead word;
///   the range starts at the next line's own first cue, so focus switches at
///   that cue. This is the "紧接不提前" branch, and it can still never preempt
///   a line that is being sung because `previousFinish` is the true last
///   syllable end (never a stretched line duration and never the next line's
///   early `line.time`).
///
/// Why 0.45 s: below that the next syllable starts essentially right after
/// the previous one ends (legato / next line directly in); inserting a lead
/// word there would flash focus for a very short moment and steal attention
/// from the line still finishing. Pop/rap breath pauses normally cluster around
/// 0.45–2.5 s and interrogative long interludes are >= 3.0 s; `longGapThreshold`
/// is kept for callers/diagnostics that want to classify an interlude, but it
/// no longer gates lead insertion (any pause qualifies).
enum LyricsGapTiming {
    static let longGapThreshold: TimeInterval = 3.0
    static let postFinishDelay: TimeInterval = 0.15
    static let minimumLeadBuffer: TimeInterval = 0.45
    /// 切句永远不早于上一句最后一个真实音节结束后的 0.05 s（3 帧@60Hz），
    /// 即使 firstCue - minimumLeadBuffer 落到 prevFinish 之前也有下限保护。
    static let minimumAfterFinish: TimeInterval = 0.05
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
    ///
    /// Build 230: `max(prev + 0.05, min(prev + 0.15, firstCue - 0.45))`.
    /// The 0.05 s floor guarantees the switch happens after the previous
    /// line's last real syllable ended; `firstCue - 0.45` keeps a >= 0.45 s
    /// (0.40 s at the 0.45 s boundary) waiting window before real words sweep.
    static func leadStart(firstCue: TimeInterval, previousFinish: TimeInterval?) -> TimeInterval? {
        guard let prev = previousFinish, prev.isFinite, firstCue.isFinite else { return nil }
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: prev),
              gap + epsilon >= minimumPauseGap else { return nil }
        let earliestAfterFinish = prev + postFinishDelay
        let latestBeforeCue = firstCue - minimumLeadBuffer
        let desired = min(earliestAfterFinish, latestBeforeCue)
        let start = max(prev + minimumAfterFinish, desired)
        // Never move focus before the previous line has actually finished,
        // and never at/after the next real cue (that would have no wait window).
        guard start > prev, start + epsilon < firstCue else { return nil }
        return start
    }
}
