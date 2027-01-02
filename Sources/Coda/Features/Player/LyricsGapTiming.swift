import Foundation
import MelismaModel

/// Pure lyric advance policy (no SwiftUI / UIKit dependency so the exact
/// decision table can be unit-tested directly).
///
/// Build 227 feedback (authoritative, AM-matched), retuned in build 230 and
/// again for the pre-entry pass:
/// - After the **current line's last sung syllable finishes**, as soon as a real
///   pause begins, focus/scroll jumps to the NEXT line and WAITS there. The
///   next line is shown (focused, un-dimmed) but its real syllables are **not
///   swept early** — word-by-word sweep still starts exactly at the first real
///   syllable cue. The waiting is implemented by prepending one invisible
///   space lead word spanning `[leadStart, firstCue)`; real words keep their
///   authored timestamps.
/// - The switch never happens before the previous line's true last-syllable
///   end (`previousFinish`), so the line still being sung is never preempted;
///   contiguous singing / overlaps (gap below `minimumPauseGap`) and plain
///   line-timed LRC (inferred duration ends at the next cue, gap 0) keep the
///   exact cue switch.
///
/// Current phone tuning (`Policy.phonePreEntry`, "下一句提前进场、提前到位等着唱";
/// iPad/Mac keep `Policy.legacy` untouched):
/// - `minimumPauseGap` 0.45 → 0.25 s: pauses that used to switch right on
///   the cue now get a visible pre-entry and settle before the first word.
/// - `minimumLeadBuffer` 0.45 → 0.50 s: for mid-length pauses the next line
///   starts at `firstCue - 0.50`, giving the faster scroll spring time to
///   come to rest before the cue instead of still moving as the line starts.
/// - `postFinishDelay` 0.15 → 0.12 s: long pauses and interludes move focus
///   slightly sooner after the previous syllable ends.
/// - `minimumAfterFinish` stays 0.05 s (3 frames @60Hz) so focus never lands
///   on the next line while the previous syllable is still sounding, and a
///   0.15 s minimum wait window avoids a one-frame focus flash.
///
/// Resulting table by `gap = firstCue - prevFinish` (seconds):
/// - gap < 0.25 (contiguous singing / overlap): no lead word; switch at the
///   next line's own first cue (unchanged).
/// - 0.25 <= gap < 0.62: `start = max(prev + 0.05, min(prev + 0.12,
///   firstCue - 0.50))` → waits ~0.20–0.50 s before the real cue.
/// - gap >= 0.62: `start = prev + 0.12` → waits at least 0.50 s (through the
///   whole instrumental interlude for long gaps).
/// In every pause case only the invisible space lead word is highlighted;
/// real syllables still begin at their authored `firstCue`, so no real lyric
/// is sung/highlighted early and the previous line's last syllable has
/// always ended before the switch.
///
/// Why 0.25 s: shorter gaps cannot fit a settled scroll before the cue
/// without trimming the previous line's real syllable or flashing focus for
/// a couple of frames; they stay on the exact-cue path. Pop/rap breath
/// pauses normally cluster around 0.3–2.5 s, and long interludes are >= 3 s;
/// `longGapThreshold` is kept for callers/diagnostics that classify breaks.
enum LyricsGapTiming {
    /// Tunables of the pre-entry policy. `.phonePreEntry` is used only on
    /// iPhone playback lyrics; iPad and Mac keep `.legacy` (the previous
    /// build 230 timing and spring) so this phone-only pass does not alter
    /// their lyric behaviour.
    struct Policy: Equatable {
        let postFinishDelay: TimeInterval
        let minimumLeadBuffer: TimeInterval
        let minimumAfterFinish: TimeInterval
        let minimumPauseGap: TimeInterval
        let minimumLeadWindow: TimeInterval

        static let phonePreEntry = Policy(
        postFinishDelay: 0.12,
        minimumLeadBuffer: 0.50,
        minimumAfterFinish: 0.05,
        minimumPauseGap: 0.25,
        minimumLeadWindow: 0.15
    )

        /// Build 230 values (0.15 / 0.45 / 0.05 / 0.45; no extra window check).
        static let legacy = Policy(
            postFinishDelay: 0.15,
            minimumLeadBuffer: 0.45,
            minimumAfterFinish: 0.05,
            minimumPauseGap: 0.45,
            minimumLeadWindow: 0.05
        )
    }

    static let longGapThreshold: TimeInterval = 3.0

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

    /// Tolerance for Double timestamp subtraction (millisecond media clocks
    /// can otherwise turn an exact 0.25 s pause into 0.2499999999999993).
    private static let epsilon: TimeInterval = 1e-6

    static func isPause(firstCue: TimeInterval, previousFinish: TimeInterval?,
                        policy: Policy = .phonePreEntry) -> Bool {
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: previousFinish) else { return false }
        return gap + epsilon >= policy.minimumPauseGap
    }

    /// Timestamp at which focus may move to this line and wait (AM behaviour).
    /// Returns `nil` for contiguous singing / overlapping lines and for
    /// windows too short to avoid a focus flash.
    static func leadStart(firstCue: TimeInterval, previousFinish: TimeInterval?,
                          policy: Policy = .phonePreEntry) -> TimeInterval? {
        guard let prev = previousFinish, prev.isFinite, firstCue.isFinite else { return nil }
        guard let gap = gapDuration(firstCue: firstCue, previousFinish: prev),
              gap + epsilon >= policy.minimumPauseGap else { return nil }
        let earliestAfterFinish = prev + policy.postFinishDelay
        let latestBeforeCue = firstCue - policy.minimumLeadBuffer
        let desired = min(earliestAfterFinish, latestBeforeCue)
        let start = max(prev + policy.minimumAfterFinish, desired)
        // Never move focus before the previous line has actually finished,
        // and keep at least `minimumLeadWindow` before the next real cue so
        // the switch is a settled wait rather than a flash.
        guard start > prev,
              firstCue - start + epsilon >= policy.minimumLeadWindow,
              start + epsilon < firstCue else { return nil }
        return start
    }
}
