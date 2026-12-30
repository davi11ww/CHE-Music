// SPDX-License-Identifier: AGPL-3.0-or-later
// Apple Music-style lyrics rendered by MelismaKit
// (https://github.com/kmgcc/melismakit, AGPL-3.0).
// See ThirdPartyNotices/MelismaKit.md.
import MelismaKit
import MelismaModel
import SwiftUI

/// Now-playing lyrics column backed by MelismaKit: word-by-word sweep,
/// long-tone emphasis, background-vocal expansion, duet alignment,
/// translation/romanization sub-lines and interlude dots.
///
/// Coda's own models stay the source of truth; this view only maps
/// `ParsedLyrics` into a MelismaKit `LyricsDocument` and feeds the
/// controller the player's clock. MelismaKit requires iOS 18+, which is
/// why this fork's iOS deployment target is 18 (macOS 15 already matches).
struct MelismaLyricsColumn: View {
    let lyrics: ParsedLyrics
    /// Overlay variant for Selfie Sing / KTV: same Melisma motion
    /// (word sweep, row blur/scale transitions) anchored near the top of
    /// a short transparent band, passed lines hidden, so it reads like
    /// the main lyrics page instead of hard-cutting line by line.
    var overlayStyle = false

    /// Only clock sampling and tap-to-seek need the player. Observing it
    /// would re-run this body on unrelated updates; the sampling task
    /// reads live values instead, like `AppleMusicLyricsColumn` does.
    private var player: PlayerService { .shared }
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.nowPlayingLyricsPresented) private var isPresented
    #if os(iOS)
    @Environment(\.nowPlayingLyricsInterface) private var lyricsInterface
    @Environment(\.nowPlayingLyricsInitialFocusPrepared) private var onInitialFocusPrepared
    #endif

    @State private var controller = LyricsController()
    @State private var installedLyrics: ParsedLyrics?
    @State private var lastSyncedTime: TimeInterval?
    @State private var lastMediaDuration: TimeInterval?
    #if os(iOS)
    @State private var scrollAccumulation: Double = 0
    #endif

    private func configuration(width: CGFloat) -> LyricsConfiguration {
        var config = LyricsConfiguration()
        // The … menu's size step scales MelismaKit's responsive default
        // (30pt up to 500pt wide, 36 below 900, 44 above); secondary and
        // background rows derive from it, so spacing follows the size.
        let base = width <= 500 ? 30.0 : width < 900 ? 36.0 : 44.0
        config.typography.fontSize = base * settings.lyricsFontSize.scale
        // Side margin from the … menu's width slider (0 = touching the
        // edge, 48 = well inset); wide screens keep a floor so the
        // column does not stretch across a desktop window.
        // +16 of render bleed on each side (the player view is widened
        // by the same amount below): the active line's scale-up and glow
        // overflow the text margin, and without bleed room the renderer
        // clips glyphs at both edges — even at the 0 width setting.
        config.layout.horizontalPadding = (width <= 532
            ? settings.lyricsHorizontalPadding
            : max(settings.lyricsHorizontalPadding, 28)) + 16
        if overlayStyle {
            config.layout.focusPosition = 0.04
            config.layout.focusOffset = 0
            // Passed lines stay rendered (they scroll out under the
            // top fade): hiding them made sung lines vanish outright
            // and left nothing to scroll back to.
            config.layout.hidesPassedLines = false
            config.appearance.contentOpacity = 1
            // Over bright MV footage the default long-note glow
            // (exposure 5, plus-lighter) saturates into a visible
            // white box around some glyphs; keep it gentler here.
            config.effects.glowExposure = 2.2
            config.effects.glowRadiusScale = 0.7
            // Pin the CJK face so rare characters resolve through
            // PingFang's coverage instead of an arbitrary fallback.
            config.typography.cjkFontFamily = "PingFang SC"
        }
        config.content.showsTranslation = settings.showLyricsTranslation
        config.content.showsRomanization = settings.lyricsAnnotation == .romaji
        config.content.showsRuby = settings.lyricsAnnotation == .furigana
        config.content.preferredTranslationLanguage = "zh-Hans"
        // Coda's now-playing page always sits on dark artwork-derived
        // backgrounds, so keep the bright-ink palette regardless of the
        // window appearance.
        config.appearance.palette = .dark
        // ProMotion: ask the render loop for the full 120 Hz explicitly
        // (preferredFrameRateRange 60...120) instead of relying on the
        // library default, so natural lyric scrolling follows at display
        // rate on 120 Hz phones. CADisableMinimumFrameDurationOnPhone is
        // already set in Info.plist.
        config.performance.fpsCap = 120
        // Apple Music lyric presentation, matched frame-by-frame to the
        // reference recording: the sung line stays bright white and
        // sharp, other rows sit dimmer and blur more with distance,
        // rows dissolve at the top/bottom edges, the interlude dots
        // breathe before the first line, manual browsing springs back
        // to the sung line, and after the last line the lyrics STAY on
        // it through the outro instead of travelling away.
        config.behavior.outro.autoHide = false
        config.appearance.contentOpacity = 1
        config.appearance.inactiveRowOpacity = 0.55
        config.effects.isBlurEnabled = true
        config.effects.blurRadius = 1.6
        config.effects.blurRowStep = 1.6
        config.effects.maxBlurRadius = 6
        config.effects.blurTransition = 0.45
        config.effects.topEdgeFadeFraction = 0.10
        config.effects.bottomEdgeFadeFraction = 0.16
        config.effects.wordFadeWidth = 0.8
        config.effects.inactiveRowScale = 0.985
        config.layout.interludeDotScale = 1.2
        config.layout.hidesPassedLines = false
        if !overlayStyle {
            config.layout.focusPosition = 0.30
        }
        // Focus advance is decided in document(): only a clear pause
        // (>= 1s) moves to the next line early to wait; fast lines
        // with small gaps enter on their own cue. MelismaKit's own
        // lead-in/bridge would advance every line, so both are off.
        config.behavior.timing.isLeadInEnabled = false
        config.behavior.timing.bridgeShortGap = 0
        config.motion.springDuration = 0.55
        config.motion.springBounce = 0.35
        config.behavior.interaction.browseResumeDelay = 3.5
        return config
    }

    var body: some View {
        GeometryReader { geometry in
            LyricsPlayer(controller: controller, configuration: configuration(width: geometry.size.width + 32))
            .onLineTap { event in
                // event.seekTime is on the lyric timeline; convert back to
                // media time before handing it to the player.
                player.seek(to: event.seekTime - player.lyricsTimeOffset)
                controller.synchronize(
                    time: event.seekTime,
                    playing: player.lyricsClockIsAdvancing,
                    rate: 1,
                    seek: true,
                    motion: .cascade
                )
                lastSyncedTime = event.seekTime
            }
            #if os(iOS)
            .onUserScroll { event in
                handleUserScroll(event)
            }
            #endif
            .frame(width: geometry.size.width + 32)
            .offset(x: -16)
            .accessibilityIdentifier("syncedLyricsScroll")
            .onAppear {
                installIfNeeded()
                #if os(iOS)
                DispatchQueue.main.async { onInitialFocusPrepared?() }
                #endif
            }
            .onChange(of: lyrics) { _ in
                installIfNeeded()
            }
            .task(id: isPresented) {
                guard isPresented else { return }
                installIfNeeded()
                await sampleClock()
            }
        }
    }

    // MARK: - Clock

    /// MelismaKit extrapolates between samples, so 10 Hz sampling of the
    /// live playback position is plenty and keeps SwiftUI out of the loop.
    private func sampleClock() async {
        while !Task.isCancelled {
            let time = player.livePlaybackTime + player.lyricsTimeOffset
            // Only extrapolate while audio is really advancing. After an
            // external interruption `isPlaying` can stay true with the
            // engine stopped; extrapolating then and snapping back on
            // every sample is what made the lyrics twitch in place.
            let playing = player.lyricsClockIsAdvancing
            if let duration = mediaDuration, duration != lastMediaDuration {
                lastMediaDuration = duration
                controller.setMediaDuration(duration)
            }
            // A jump the extrapolation cannot explain is a seek (scrubber,
            // queue change); resync immediately instead of sweeping across.
            let jumped = lastSyncedTime.map { abs(time - $0) > 1.5 } ?? false
            controller.synchronize(
                time: time,
                playing: playing,
                rate: 1,
                seek: jumped,
                motion: .immediate
            )
            lastSyncedTime = time
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private var mediaDuration: TimeInterval? {
        player.duration > 0 ? player.duration : nil
    }

    #if os(iOS)
    private func applyScrollControlsToggle() {
        guard let lyricsInterface else { return }
        if scrollAccumulation > 90, lyricsInterface.isVisible {
            lyricsInterface.onVisibilityChange(false)
            scrollAccumulation = 0
        } else if scrollAccumulation < -24, !lyricsInterface.isVisible {
            lyricsInterface.onVisibilityChange(true)
            scrollAccumulation = 0
        }
    }

    /// Preserve the portrait player's hide/show-controls-on-scroll
    /// behaviour that the native scroll view used to provide.
    private func handleUserScroll(_ event: LyricsScrollEvent) {
        guard let lyricsInterface else { return }
        switch event.phase {
        case .began:
            scrollAccumulation = 0
        case .changed:
            scrollAccumulation += event.delta
            // Finger swiping up (toward later lyrics) tucks the controls
            // away; a short downward swipe pops them straight back out —
            // no long drag needed to reach the playback bar again.
            // In the KTV overlay the toggle also resizes the MV card
            // and the lyric viewport, so firing it mid-drag fought
            // the gesture and made scrolling feel stuck; there it
            // waits for the finger to lift (see .ended).
            if !overlayStyle {
                applyScrollControlsToggle()
            }
        case .ended:
            if overlayStyle {
                applyScrollControlsToggle()
            }
            scrollAccumulation = 0
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Document mapping

    private func installIfNeeded() {
        guard installedLyrics != lyrics else { return }
        installedLyrics = lyrics
        lastMediaDuration = mediaDuration
        controller.install(
            document: Self.document(from: lyrics, title: player.currentTrack?.name),
            mediaDuration: mediaDuration,
            time: player.livePlaybackTime + player.lyricsTimeOffset,
            playing: player.lyricsClockIsAdvancing
        )
        lastSyncedTime = nil
    }

    /// Lyric feeds occasionally embed emoji, private-use codepoints or
    /// stray control characters. The Metal glyph atlas rasterises
    /// alpha masks, and colour-font / missing glyphs come out as
    /// solid white boxes, so swap anything without a normal outline
    /// glyph for a musical note (or drop pure formatting scalars).
    static func sanitized(_ text: String) -> String {
        var result = ""
        result.reserveCapacity(text.count)
        for scalar in text.unicodeScalars {
            switch scalar.value {
            case 0x200B...0x200F, 0x202A...0x202E, 0x2060...0x2064,
                 0xFE00...0xFE0F, 0xFEFF, 0x00AD:
                continue // zero-width / bidi / variation selectors
            case 0xE000...0xF8FF, 0xF0000...0xFFFFD, 0x100000...0x10FFFD:
                result.append("♪") // private use: no glyph anywhere
            default:
                if scalar.properties.isEmojiPresentation
                    || (scalar.properties.isEmoji && scalar.value > 0xFFFF) {
                    result.append("♪")
                } else if scalar.properties.generalCategory == .control
                            && scalar != "\n" && scalar != "\t" {
                    continue
                } else {
                    result.unicodeScalars.append(scalar)
                }
            }
        }
        return result
    }

    static func document(from lyrics: ParsedLyrics, title: String?) -> LyricsDocument {
        let timeline = lyrics.synchronizedLines
        let groups: [LyricGroup] = timeline.enumerated().compactMap { index, line in
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let display = lyrics.lines.indices.contains(index) ? lyrics.lines[index] : nil
            let nextTime = timeline.indices.contains(index + 1) ? timeline[index + 1].time : nil
            // Apple Music scrolls to the next line as soon as the sung
            // line finishes and waits there for the words. MelismaKit
            // instead holds focus on the finished line through short
            // gaps (its lead-in only advances ~1s before the next cue),
            // so hand it the previous line's finish time: melismaLine
            // bridges short gaps with an invisible lead word, moving
            // focus at the finish while the word sweep still starts
            // on the authored first syllable. Long gaps keep the
            // interlude dots.
            let previousFinish = index > 0 ? Self.finishTime(of: timeline[index - 1]) : nil
            let main = melismaLine(
                from: line,
                display: display,
                nextLineTime: nextTime,
                previousFinish: previousFinish
            )
            let background = line.backgroundVocal.map { vocal in
                melismaBackgroundLine(from: vocal, agent: line.agent)
            }
            return LyricGroup(main: main, background: background)
        }
        let wordTimed = timeline.contains { !$0.syllables.isEmpty }
        return LyricsDocument(
            groups: groups,
            title: title,
            declaredTimingMode: wordTimed ? .word : .line
        )
    }

    /// When a line is actually done being sung: the last syllable's
    /// end when word timing exists (authored line durations often
    /// stretch across the pause to the next cue), else the authored
    /// duration.
    private static func finishTime(of line: TimedLyricLine) -> TimeInterval {
        let start = max(0, line.time)
        if let syllableEnd = line.syllables.map(\.endTime).max() {
            return max(start, syllableEnd)
        }
        return start + max(0, line.duration ?? 0)
    }

    private static func melismaLine(
        from line: TimedLyricLine,
        display: LyricLine?,
        nextLineTime: TimeInterval?,
        previousFinish: TimeInterval? = nil
    ) -> MelismaModel.LyricLine {
        let start = max(0, line.time)
        let syllableEnd = line.syllables.map(\.endTime).max()
        let authoredEnd = line.duration.map { start + max(0, $0) } ?? syllableEnd
        // With word timing the line finishes at its last syllable;
        // keeping a stretched authored end would hold focus (and the
        // highlight) through the pause instead of advancing.
        let end = syllableEnd ?? authoredEnd ?? nextLineTime ?? (start + 5)
        // Short pause since the previous line finished: begin this
        // line's range there so focus scrolls to it and waits, like
        // Apple Music. Gaps of 3.5s+ stay interludes with dots.
        let gap = previousFinish.map { start - $0 }
        // Only bridge a clear pause (>= 1s): scroll to the next
        // line just after this one finishes (+0.3s vocal tail) and
        // wait there, like AM. Small gaps (fast singing) never
        // advance early; the line enters on its own cue.
        let waitsFromPrevious = gap.map { $0 >= 1.0 && $0 <= 3.5 } ?? false
        let rangeStart = waitsFromPrevious
            ? min(start - 0.4, (previousFinish ?? start) + 0.3)
            : start
        let range = LyricRange(rangeStart, max(end, start))

        var translations: [LyricTextLayer] = []
        if let translation = line.translation ?? display?.translation,
           !translation.isEmpty {
            translations.append(LyricTextLayer(language: "zh-Hans", text: sanitized(translation)))
        }
        var romanizations: [LyricTextLayer] = []
        if !line.romanizationSyllables.isEmpty {
            romanizations.append(LyricTextLayer(
                language: "ja-Latn",
                words: line.romanizationSyllables.map {
                    MelismaModel.LyricWord(
                        text: sanitized($0.text),
                        range: LyricRange(max(0, $0.startTime), max($0.endTime, $0.startTime))
                    )
                }
            ))
        } else if let romanization = line.romanization ?? display?.romaji,
                  !romanization.isEmpty {
            romanizations.append(LyricTextLayer(language: "ja-Latn", text: sanitized(romanization)))
        }

        let isDuet = line.agent?.alignment == .flipped
        let agent = line.agent?.identifier ?? ""

        var mainWords = line.syllables.isEmpty
            ? [MelismaModel.LyricWord(text: sanitized(line.text),
                                      range: LyricRange(start, max(end, start)))]
            : words(from: line.syllables, furigana: display?.furigana)
        if waitsFromPrevious {
            // Invisible lead word spanning the pause: MelismaKit
            // derives the line bounds from its words, so this is what
            // moves focus here at the previous finish; the authored
            // words keep their own timing and sweep on cue.
            mainWords.insert(
                MelismaModel.LyricWord(text: " ",
                                       range: LyricRange(rangeStart, start)),
                at: 0
            )
        }
        return MelismaModel.LyricLine(
            range: range,
            words: mainWords,
            translations: translations,
            romanizations: romanizations,
            isWordTimed: !line.syllables.isEmpty,
            isDuet: isDuet,
            agent: agent,
            isEndEstimated: authoredEnd == nil
        )
    }

    private static func melismaBackgroundLine(
        from vocal: LyricBackgroundVocal,
        agent: LyricAgent?
    ) -> MelismaModel.LyricLine {
        let start = max(0, vocal.time)
        let syllableEnd = vocal.syllables.map(\.endTime).max()
        let end = vocal.duration.map { start + max(0, $0) } ?? syllableEnd ?? (start + 5)
        let range = LyricRange(start, max(end, start))
        var translations: [LyricTextLayer] = []
        if let translation = vocal.translation, !translation.isEmpty {
            translations.append(LyricTextLayer(language: "zh-Hans", text: sanitized(translation)))
        }
        let backgroundWords = vocal.syllables.isEmpty
            ? [MelismaModel.LyricWord(text: sanitized(vocal.text), range: range)]
            : words(from: vocal.syllables, furigana: nil)
        return MelismaModel.LyricLine(
            range: range,
            words: backgroundWords,
            translations: translations,
            isWordTimed: !vocal.syllables.isEmpty,
            isBackground: true,
            agent: agent?.identifier ?? ""
        )
    }

    /// Map timed syllables to MelismaKit words, attaching furigana ruby to
    /// the syllable that completes each annotated segment when the segment
    /// boundaries line up with syllable boundaries.
    private static func words(
        from syllables: [LyricSyllable],
        furigana: [RubySegment]?
    ) -> [MelismaModel.LyricWord] {
        var rubyBySyllable: [Int: RubySyllable] = [:]
        if let furigana {
            var syllableIndex = 0
            for segment in furigana {
                var accumulated = ""
                var lastIndex: Int?
                while syllableIndex < syllables.count, accumulated.count < segment.text.count {
                    accumulated += syllables[syllableIndex].text
                    lastIndex = syllableIndex
                    syllableIndex += 1
                }
                if accumulated == segment.text, let ruby = segment.ruby, let lastIndex {
                    let syllable = syllables[lastIndex]
                    rubyBySyllable[lastIndex] = RubySyllable(
                        text: sanitized(ruby),
                        range: LyricRange(
                            max(0, syllable.startTime),
                            max(syllable.endTime, syllable.startTime)
                        )
                    )
                }
            }
        }
        return syllables.enumerated().map { index, syllable in
            MelismaModel.LyricWord(
                text: sanitized(syllable.text),
                range: LyricRange(
                    max(0, syllable.startTime),
                    max(syllable.endTime, syllable.startTime)
                ),
                ruby: rubyBySyllable[index].map { [$0] } ?? []
            )
        }
    }
}
