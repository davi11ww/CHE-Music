// SPDX-License-Identifier: AGPL-3.0-or-later
// Apple Music-style lyrics rendered by MelismaKit
// (https://github.com/kmgcc/melismakit, AGPL-3.0).
// See ThirdPartyNotices/MelismaKit.md.
import Combine
import Foundation
import MelismaKit
import MelismaModel
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit

/// KTV only: reference to the active KTV MV model. A stable object reference
/// (not a fresh closure) keeps the environment value equal across body passes;
/// nil on the normal lyrics page and Selfie Sing, so their tap-to-seek
/// behavior is unchanged.
private struct KTVMusicVideoKey: EnvironmentKey {
    static let defaultValue: MusicVideoModel? = nil
}

extension EnvironmentValues {
    var ktvMusicVideo: MusicVideoModel? {
        get { self[KTVMusicVideoKey.self] }
        set { self[KTVMusicVideoKey.self] = newValue }
    }
}
#endif

private final class LyricsClockState {
    var lastSyncedTime: TimeInterval?
    var needsSeekOnNextSample = true
    /// A tapped row runs MelismaKit's own cascade (staggered spring wave,
    /// up to ~1 s). While it settles, clock samples must not turn a small
    /// engine-time discontinuity into a second `.immediate` seek that wipes
    /// the cascade and snaps the column.
    var tapSeekGuardUntil: CFTimeInterval = 0
    var lastMediaDuration: TimeInterval?
    /// Set when the app leaves for the background; consumed once on return.
    var needsForegroundResync = false
    #if os(iOS)
    /// Scroll delta accumulator for hiding/showing the player controls. It
    /// changes on every scroll event and never affects this view's body;
    /// keeping it out of `@State` avoids re-rendering `LyricsPlayer` per
    /// finger movement.
    var scrollAccumulation: Double = 0
    #endif
}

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
    /// KTV overlay-only: use MelismaKit's native compact Metal edge fades instead
    /// of wrapping the Metal view in an outer SwiftUI `.mask` (offscreen pass).
    var edgeFadeCompact = false
    #if os(iOS)
    @ObservedObject private var screenCapture = ScreenCaptureMonitor.shared
    #endif

    /// Only clock sampling and tap-to-seek need the player. Observing it
    /// would re-run this body on unrelated updates; the sampling task
    /// reads live values instead, like `AppleMusicLyricsColumn` does.
    private var player: PlayerService { .shared }
    @EnvironmentObject private var settings: SettingsManager
    @Environment(\.nowPlayingLyricsPresented) private var isPresented
    @Environment(\.scenePhase) private var scenePhase
    #if os(iOS)
    /// KTV only: forwards the same media-time target to the MV model so the
    /// music video jumps with the song. nil outside KTV.
    @Environment(\.ktvMusicVideo) private var ktvMusicVideo
    @Environment(\.nowPlayingLyricsInterface) private var lyricsInterface
    @Environment(\.nowPlayingLyricsInitialFocusPrepared) private var onInitialFocusPrepared
    #endif

    @State private var controller = LyricsController()
    @State private var installedLyrics: ParsedLyrics?
    /// Non-UI clock bookkeeping. These fields change at 10 Hz from
    /// `sampleClock()` and on every scrub event; keeping them in `@State`
    /// invalidated this SwiftUI body on every write (re-creating the
    /// `LyricsPlayer` value and re-diffing the player tree during drags).
    /// A plain reference box stores them without publishing.
    @State private var clockState = LyricsClockState()
    /// Opt-in (`设置 → 诊断 → 帧率浮层`, `diag.fpsOverlay`) probe of the
    /// **actual MelismaKit render cadence**. Zero work when the switch is off:
    /// `onFrame` is not even attached. See `LyricsFrameRateProbe`.
    @State private var frameRateProbe = LyricsFrameRateProbe()
    /// The translation flag actually handed to MelismaKit. Normally it
    /// tracks `settings.showLyricsTranslation` immediately; during a rapid
    /// tap burst it holds the last applied value until a 0.30 s coalescing
    /// window ends, so MelismaKit's whole-column `contentToggle` reflow
    /// (every prepared row, batched from the current line outward) starts
    /// once for the final state instead of restarting on every tap. The
    /// one-shot `Task` in `applyTranslationSetting()` sleeps only while a
    /// coalesced toggle is pending and is cancelled by the next tap.
    @State private var appliedShowsTranslation: Bool?
    @State private var translationApplyDeadline: Double = 0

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
        // Translation sub-lines follow the coalesced flag, not the raw
        // setting: a single toggle applies immediately, rapid taps inside
        // the 0.30 s window hand MelismaKit only the final state, so its
        // contentToggle reflow is not restarted per tap (see
        // `applyTranslationSetting()`). `focusPosition` is untouched, so
        // MelismaKit keeps anchoring the current line while row heights
        // change around it.
        config.content.showsTranslation = appliedShowsTranslation ?? settings.showLyricsTranslation
        config.content.showsRomanization = settings.lyricsAnnotation == .romaji
        config.content.showsRuby = settings.lyricsAnnotation == .furigana
        config.content.preferredTranslationLanguage = "zh-Hans"
        // Coda's now-playing page always sits on dark artwork-derived
        // backgrounds, so keep the bright-ink palette regardless of the
        // window appearance.
        config.appearance.palette = .dark
        // ProMotion: keep MelismaKit's default `fpsCap = 0` on normal playback.
        // MelismaKit v1.3.0 `LyricsView.configureDisplayLink` maps `cap <= 0` to
        //   CAFrameRateRange(minimum: min(60, screen.maxFPS),
        //                    maximum: screen.maxFPS,
        //                    preferred: screen.maxFPS)      // 60...120 on ProMotion
        // whereas ANY positive cap (the old `fpsCap = 120`) maps to
        //   CAFrameRateRange(minimum: 1, maximum: cap, preferred: cap) // 1...120
        // `minimum: 1` lets the system/thermal governor quietly downshift the
        // whole lyrics page to 30/40/60 fps under load. Only screen capture
        // deliberately caps at 60 (`fpsCapForCurrentMode`). The display link
        // is keyed by `.id("melisma-fpscap-\(fpsCapForCurrentMode)")`, so the
        // initial attach (and the rare capture flip) builds the right range.
        // CADisableMinimumFrameDurationOnPhone is already set in Info.plist.
        config.performance.fpsCap = fpsCapForCurrentMode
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
        if overlayStyle && edgeFadeCompact {
            // Matches the old 20pt / 24pt outer mask fade on a ~250pt band,
            // done inside Metal instead of an outer offscreen SwiftUI mask.
            config.effects.topEdgeFadeFraction = 0.075
            config.effects.bottomEdgeFadeFraction = 0.09
        } else {
            config.effects.topEdgeFadeFraction = 0.10
            config.effects.bottomEdgeFadeFraction = 0.16
        }
        if !overlayStyle {
            // Current-line glow: lift MelismaKit's long-syllable emphasis
            // glow to its exposure cap with a wider reach so the sung line
            // carries a visible halo on the fluid backdrop. The KTV overlay
            // keeps the gentler values above (bright MV footage saturates).
            config.effects.glowExposure = 6
            config.effects.glowRadiusScale = 1.25
        }
        config.effects.wordFadeWidth = 0.8
        config.effects.inactiveRowScale = 0.985
        config.layout.interludeDotScale = 1.2
        config.layout.hidesPassedLines = false
        if !overlayStyle {
            config.layout.focusPosition = 0.30
        }
        // AM-matched advance (LyricsGapTiming, build 227 → build 230 →
        // current pre-entry retune):
        // - After the previous line's last real syllable ends and a pause
        //   begins (gap >= 0.25s, short pause or long interlude), an invisible
        //   space lead word starting at
        //   max(prevFinish + 0.05, min(prevFinish + 0.12, firstCue - 0.50))
        //   moves focus to the next line so it arrives and waits on screen;
        //   real syllable words keep their exact timestamps and sweep only
        //   from firstCue. The 0.05s floor never moves focus before prevFinish.
        // - Contiguous singing (gap < 0.25s / overlaps) and plain line-timed
        //   LRC keep the exact-cue switch: starting earlier there would cut
        //   the previous still-active syllable or whole-line highlight.
        config.behavior.timing.isLeadInEnabled = false
        config.behavior.timing.bridgeShortGap = 0
        config.behavior.timing.advanceStrategy = .conservative
        config.behavior.timing.trackOffset = 0
        // MelismaKit computes effectiveSweepAdvance = highlightAdvance - 0.1;
        // setting 0.1 cancels its built-in 100ms sweep lead so real word
        // timestamps are not pulled early by this change.
        config.behavior.timing.highlightAdvance = 0.1
        config.behavior.timing.highlightAnticipation = 0
        config.behavior.timing.preservesCompletedParallelHighlight = true
        config.motion.focusesInterludeSlot = false
        // Slightly quicker, lower-overshoot line-change scroll than the old
        // 0.55s / 0.35 bounce: with the 0.20–0.50s lead window above the next
        // line reaches its focus slot and settles before the first syllable
        // instead of still visibly travelling at the cue. MelismaKit's
        // dynamic cadence scales this further for dense cue intervals; no
        // timers or display links are added.
        if Self.phoneLyricsPreEntryEnabled {
            // iPhone-only pre-entry retune. iPad/Mac keep 0.55s / 0.35.
            config.motion.springDuration = 0.40
            config.motion.springBounce = 0.22
        } else {
            config.motion.springDuration = 0.55
            config.motion.springBounce = 0.35
        }
        // Translation toggle: MelismaKit's contentToggle reflow animates
        // translated rows in/out (height + slight shift + glyph fade)
        // without resetting word sweep or scrolling. Its dedicated
        // resizeSpring defaults to stiffness 120; stiffen it to a
        // critically damped k=160 (isSoft makes MelismaKit derive
        // damping = 2*sqrt(mass*stiffness) ≈ 25.30, omega ≈ 12.65 rad/s,
        // ≈0.37 s settle) so the column height reflow tracks the toggle
        // continuously with no overshoot, instead of lagging behind the
        // batched row re-layout and reading as stiff. Normal line-change
        // springs (springDuration/springBounce above) are untouched.
        config.motion.resizeSpring = SpringParameters(
            mass: 1,
            damping: 25.30,
            stiffness: 160,
            isSoft: true
        )
        config.motion.isSpringEnabled = true
        config.behavior.interaction.browseResumeDelay = 3.5
        return config
    }

    private var fpsCapForCurrentMode: Int {
        #if os(iOS)
        // `0` = follow native display refresh with MelismaKit's 60...120 range.
        // The previous `120` passed a positive cap and silently produced
        // `CAFrameRateRange(minimum: 1, maximum: 120, preferred: 120)`.
        return screenCapture.isCaptured ? 60 : 0
        #else
        return 0
        #endif
    }

    private var frameRateRequestDescription: String {
        let cap = fpsCapForCurrentMode
        if cap > 0 {
            let rate = min(120, max(1, cap))
            return "fpsCap=\(cap)（CAFrameRateRange \(1)...\(rate)，preferred=\(rate)；录屏专用上限）"
        }
        #if os(iOS)
        let rate = max(60, UIScreen.main.maximumFramesPerSecond)
        return "fpsCap=0（跟随原生刷新，CAFrameRateRange \(min(60, rate))...\(rate)，preferred=\(rate)）"
        #else
        return "fpsCap=0（跟随原生刷新）"
        #endif
    }

    private func lyricsPlayerView(width: CGFloat) -> LyricsPlayer {
        var view = LyricsPlayer(controller: controller, configuration: configuration(width: width))
            .onLineTap { event in
                // event.seekTime is on the lyric timeline; convert back to
                // media time before handing it to the player.
                let mediaTarget = event.seekTime - player.lyricsTimeOffset
                player.seek(to: mediaTarget)
                #if os(iOS)
                // KTV: ask the MV layer to follow the same lyric-positioned
                // jump (existing syncOffset, clamped to MV duration, keeping
                // its play/pause state). nil on normal lyrics / Selfie Sing.
                ktvMusicVideo?.requestLyricSeek(audioTime: mediaTarget)
                #endif
                // MelismaKit documents `.cascade` as the Apple-Music-style
                // lyric-row tap choreography: bidirectional staggered wave
                // with the configured spring. Protect that one-shot wave
                // from the 10 Hz clock sampler re-seeking with `.immediate`
                // while the engine finishes the same seek.
                clockState.tapSeekGuardUntil = CACurrentMediaTime() + 0.9
                controller.synchronize(
                    time: event.seekTime,
                    playing: player.lyricsClockIsAdvancing,
                    rate: 1,
                    seek: true,
                    motion: .cascade
                )
                clockState.lastSyncedTime = event.seekTime
                clockState.needsSeekOnNextSample = false
            }
        #if os(iOS)
        view = view.onUserScroll { event in
            handleUserScroll(event)
        }
        #endif
        if DiagFlags.fpsOverlay {
            let probe = frameRateProbe
            let sceneName = overlayStyle ? "KTV伴唱" : "播放页"
            let cap = fpsCapForCurrentMode
            view = view.onFrame { frame in
                probe.record(frame, scene: sceneName, fpsCap: cap)
            }
        }
        return view
    }

    /// A hidden lyrics surface (kept alive behind the artwork page so returning
    /// does not rebuild its Metal hosts) must not keep MelismaKit's display link
    /// spinning at 120 fps for an opacity-0 view. Synchronising `playing: false`
    /// lets its clock/springs settle and `LyricsView.displayTick` stop the link;
    /// re-entering the page resumes via `sampleClock()` and re-anchors to live time.
    /// Lyrics Metal is only allowed to tick while the lyrics surface is both
    /// the current player page and in the foreground. Background audio keeps
    /// the process alive, so without the `scenePhase` gate a backgrounded app
    /// could keep a 120 Hz Metal display link running invisibly. Hiding the
    /// page behind artwork in the foreground settles the controller to
    /// `playing: false`; app background relies on MelismaKit's own UIScene
    /// notification to stop the link/render queue and only records that
    /// the return to `.active` owes one seek re-anchor
    /// (`foregroundResyncIfNeeded()`), without touching its clock or
    /// manual-scroll state here.
    private var surfacePresented: Bool { isPresented && scenePhase != .background }

    private func pauseIfHidden() {
        guard !surfacePresented else { return }
        #if os(iOS)
        // App background is different from the lyrics page being hidden
        // behind the artwork page in the foreground: MelismaKit stops its
        // own display link on UIScene.didEnterBackground and pauses its
        // render queue, while its clock keeps extrapolating. Returning
        // with an ordinary sample therefore looked like "no discontinuity"
        // to the renderer: the focus springs had long settled, so the
        // lyrics came back static — no scroll, no word sweep animation.
        // Only `seek: true` makes MelismaKit set seekPending,
        // resumeFollowing() and wake() the link, so mark the one-shot
        // resync; it is consumed in `.active`, not by the first sample
        // after `surfacePresented` flips back at `.inactive`.
        if scenePhase == .background || UIApplication.shared.applicationState == .background {
            clockState.needsForegroundResync = true
            clockState.lastSyncedTime = nil
            clockState.needsSeekOnNextSample = false
            return
        }
        #endif
        controller.synchronize(
            time: player.livePlaybackTime + player.lyricsTimeOffset,
            playing: false,
            rate: 1,
            seek: false,
            motion: .immediate
        )
        clockState.lastSyncedTime = nil
        clockState.needsSeekOnNextSample = true
    }

    var body: some View {
        GeometryReader { geometry in
            lyricsPlayerView(width: geometry.size.width + 32)
            // MelismaKit v1.3.0 `LyricsView.configuration.didSet` never updates an
            // already-created CADisplayLink's `preferredFrameRateRange`. Re-keying
            // ONLY LyricsPlayer on the singleton `@StateObject controller` on
            // capture-state flip makes `controller.attach(newView)` create a fresh
            // display link configured with the new fpsCap, while controller keeps
            // the current document and playback position. Happens ONLY on flip.
            .id("melisma-fpscap-\(fpsCapForCurrentMode)")
            .frame(width: geometry.size.width + 32)
            .offset(x: -16)
            .accessibilityIdentifier("syncedLyricsScroll")
            .onAppear {
                #if os(iOS)
                screenCapture.noteApplied("歌词Metal渲染", frameRateRequestDescription)
                #endif
                installIfNeeded()
                pauseIfHidden()
                #if os(iOS)
                DispatchQueue.main.async { onInitialFocusPrepared?() }
                #endif
            }
            .onChange(of: lyrics) { _ in
                installIfNeeded()
                pauseIfHidden()
            }
            .onChange(of: scenePhase) { phase in
                if phase == .background {
                    // Even if the lyrics surface was already hidden, the
                    // renderer's springs settle in the background; the
                    // return to `.active` owes one seek re-anchor. The
                    // flag survives `.inactive` and a hidden surface: it
                    // is consumed only by `foregroundResyncIfNeeded()`
                    // once the surface is presented in `.active`.
                    clockState.needsForegroundResync = true
                    clockState.lastSyncedTime = nil
                    clockState.needsSeekOnNextSample = false
                } else if phase == .active {
                    // Re-anchor immediately when the lyrics surface is
                    // already visible, instead of waiting for the next
                    // 100 ms sample; otherwise the restarted surface task
                    // (or the sample loop) performs it when shown.
                    foregroundResyncIfNeeded()
                }
            }
            #if os(iOS)
            .onChange(of: screenCapture.isCaptured) { _ in
                screenCapture.noteApplied("歌词Metal渲染", frameRateRequestDescription)
                clockState.lastSyncedTime = nil
                if surfacePresented {
                    controller.synchronize(time: player.livePlaybackTime + player.lyricsTimeOffset,
                                           playing: player.lyricsClockIsAdvancing, rate: 1, seek: true, motion: .immediate)
                } else {
                    pauseIfHidden()
                }
            }
            #endif
            .onReceive(NowPlayingScrubPreviewBus.shared.publisher) { preview in
                handleScrubPreview(preview)
            }
            .task(id: surfacePresented) {
                guard surfacePresented else {
                    pauseIfHidden()
                    return
                }
                installIfNeeded()
                foregroundResyncIfNeeded()
                await sampleClock()
            }
            // Only observes the translation setting: a single toggle
            // applies immediately, rapid taps coalesce to one final-state
            // application (0.30 s window). Wakes only on setting changes;
            // no resident timer, display link or polling.
            .task(id: settings.showLyricsTranslation) {
                await applyTranslationSetting()
            }
        }
    }

    /// Applies the translation flag to MelismaKit at most once per 0.30 s
    /// burst. The first tap is immediate; taps arriving while MelismaKit
    /// is still working through the previous contentToggle reflow
    /// coalesce to the final setting, so the whole-column reflow starts
    /// once instead of restarting (and discarding finished batches) on
    /// every tap. SwiftUI cancels the one-shot sleep when the setting
    /// changes again, so no intermediate state is ever queued. A burst
    /// that ends back at the already-applied value sends MelismaKit no
    /// new configuration at all.
    private func applyTranslationSetting() async {
        let desired = settings.showLyricsTranslation
        if appliedShowsTranslation == nil {
            appliedShowsTranslation = desired
            return
        }
        let remaining = translationApplyDeadline - CACurrentMediaTime()
        if remaining > 0 {
            let clamped = min(1.0, max(0, remaining))
            try? await Task.sleep(nanoseconds: UInt64(clamped * 1_000_000_000))
        }
        guard !Task.isCancelled else { return }
        // Read the live setting again: a newer tap may have won while the
        // sleep was pending; only that final value is allowed through.
        let latest = settings.showLyricsTranslation
        guard desired == latest else { return }
        guard appliedShowsTranslation != latest else { return }
        appliedShowsTranslation = latest
        translationApplyDeadline = CACurrentMediaTime() + 0.30
    }

    // MARK: - Clock

    /// One-shot foreground resync. `seek: true` wakes MelismaKit's render
    /// queue + display link and re-anchors highlight/follow-scroll to the
    /// current media time; `motion: .immediate` snaps the anchor instead
    /// of cascade-staggering rows in from their settled background
    /// positions. When playback is paused `playing` is false, so only a
    /// static frame renders and no lyric animation resumes. Consumed
    /// only in `.active` with the surface presented and a finite time —
    /// until then the flag stays set and the next `.active` transition,
    /// surface presentation or sample retries it, exactly once.
    private func foregroundResyncIfNeeded() {
        guard clockState.needsForegroundResync, surfacePresented, scenePhase == .active else { return }
        let time = player.livePlaybackTime + player.lyricsTimeOffset
        guard time.isFinite else { return }
        controller.synchronize(
            time: time,
            playing: player.lyricsClockIsAdvancing,
            rate: 1,
            seek: true,
            motion: .immediate
        )
        clockState.lastSyncedTime = time
        clockState.needsSeekOnNextSample = false
        clockState.needsForegroundResync = false
    }

    /// MelismaKit extrapolates between samples, so 10 Hz sampling of the
    /// live playback position is plenty and keeps SwiftUI out of the loop.
    private func sampleClock() async {
        while !Task.isCancelled {
            if NowPlayingScrubPreviewBus.shared.mediaTime != nil {
                try? await Task.sleep(nanoseconds: 100_000_000)
                continue
            }
            // Foreground-return fallback if the `.active` onChange ran
            // before this surface was presented: perform the single seek
            // re-anchor here instead of an ordinary sample, and never let
            // an ordinary sample consume it early at `.inactive`.
            if clockState.needsForegroundResync {
                foregroundResyncIfNeeded()
                if clockState.needsForegroundResync {
                    try? await Task.sleep(nanoseconds: 100_000_000)
                    continue
                }
            }
            let time = player.livePlaybackTime + player.lyricsTimeOffset
            // Only extrapolate while audio is really advancing. After an
            // external interruption `isPlaying` can stay true with the
            // engine stopped; extrapolating then and snapping back on
            // every sample is what made the lyrics twitch in place.
            let playing = player.lyricsClockIsAdvancing
            if let duration = mediaDuration, duration != clockState.lastMediaDuration {
                clockState.lastMediaDuration = duration
                controller.setMediaDuration(duration)
            }
            // A jump the extrapolation cannot explain is a seek (scrubber,
            // queue change); resync immediately instead of sweeping across.
            // During a tap cascade, only advance the clock without a seek:
            // a second `.immediate` seek here would cancel the cascade.
            let inTapCascade = CACurrentMediaTime() < clockState.tapSeekGuardUntil
            let jumped = !inTapCascade && (clockState.needsSeekOnNextSample
                || (clockState.lastSyncedTime.map { abs(time - $0) > 1.5 } ?? false))
            if jumped { clockState.needsSeekOnNextSample = false }
            controller.synchronize(
                time: time,
                playing: playing,
                rate: 1,
                seek: jumped,
                motion: .immediate
            )
            clockState.lastSyncedTime = time
            try? await Task.sleep(nanoseconds: 100_000_000)
        }
    }

    private func handleScrubPreview(_ mediaTime: TimeInterval?) {
        guard surfacePresented else { return }
        if let mediaTime {
            // MelismaKit `.preview` is the SDK's dedicated scrubbing path:
            // critically damped, bounce-free position springs that
            // temporarily clear row blur while the finger moves, instead of
            // `.immediate` re-anchoring (which snapped and restarted every
            // spring on each drag event). The progress bus already coalesces
            // per touch event, so no extra 60 Hz timer/Task is needed.
            clockState.tapSeekGuardUntil = 0
            controller.synchronize(time: mediaTime + player.lyricsTimeOffset,
                                   playing: false, rate: 1, seek: true, motion: .preview)
            clockState.lastSyncedTime = mediaTime + player.lyricsTimeOffset
            clockState.needsSeekOnNextSample = false
        } else {
            // Release: the bus clears in the same gesture callback as the
            // final player.seek(). Settle with the same bounce-free preview
            // motion and restore the live playing clock; the next 10 Hz
            // sample continues without another seek.
            let live = player.livePlaybackTime + player.lyricsTimeOffset
            controller.synchronize(time: live, playing: player.lyricsClockIsAdvancing,
                                   rate: 1, seek: true, motion: .preview)
            clockState.lastSyncedTime = live
            clockState.needsSeekOnNextSample = false
        }
    }

    private var mediaDuration: TimeInterval? {
        player.duration > 0 ? player.duration : nil
    }

    #if os(iOS)
    private func applyScrollControlsToggle() {
        guard let lyricsInterface else { return }
        if clockState.scrollAccumulation > 90, lyricsInterface.isVisible {
            lyricsInterface.onVisibilityChange(false)
            clockState.scrollAccumulation = 0
        } else if clockState.scrollAccumulation < -24, !lyricsInterface.isVisible {
            lyricsInterface.onVisibilityChange(true)
            clockState.scrollAccumulation = 0
        }
    }

    /// Preserve the portrait player's hide/show-controls-on-scroll
    /// behaviour that the native scroll view used to provide.
    private func handleUserScroll(_ event: LyricsScrollEvent) {
        guard let lyricsInterface else { return }
        switch event.phase {
        case .began:
            clockState.scrollAccumulation = 0
        case .changed:
            clockState.scrollAccumulation += event.delta
            // Finger swiping up (toward later lyrics) tucks the controls
            // away; a short downward swipe pops them straight back out —
            // no long drag needed to reach the playback bar again.
            // In the KTV overlay the toggle also resizes the MV card
            // and the lyric viewport, so firing it mid-drag fought
            // the gesture and made scrolling feel stuck; there it
            // waits for the finger to lift (see .ended).
            // Never toggle mid-drag (any style): controls appearing
            // resize the lyric viewport and interrupt the drag.
            // Applied on .ended below.
        case .ended:
            applyScrollControlsToggle()
            clockState.scrollAccumulation = 0
        @unknown default:
            break
        }
    }
    #endif

    // MARK: - Document mapping

    private func installIfNeeded() {
        guard installedLyrics != lyrics else { return }
        installedLyrics = lyrics
        clockState.lastMediaDuration = mediaDuration
        controller.install(
            document: Self.document(from: lyrics, title: player.currentTrack?.name,
                                    gapPolicy: Self.phoneLyricsPreEntryEnabled ? .phonePreEntry : .legacy),
            mediaDuration: mediaDuration,
            time: player.livePlaybackTime + player.lyricsTimeOffset,
            playing: player.lyricsClockIsAdvancing
        )
        clockState.lastSyncedTime = nil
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

    /// New pre-entry timing is an iPhone-only pass; iPad and Mac keep the
    /// build 230 `.legacy` gap policy so this patch does not change them.
    private static var phoneLyricsPreEntryEnabled: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    static func document(from lyrics: ParsedLyrics, title: String?,
                         gapPolicy: LyricsGapTiming.Policy = .phonePreEntry) -> LyricsDocument {
        let timeline = lyrics.synchronizedLines
        struct Entry {
            let line: TimedLyricLine
            let display: LyricLine?
        }
        // Build the displayed (non-empty) line list ONCE, then derive
        // previous/next from that list. Build 227 used raw `timeline[index - 1]`
        // while dropping empty lines with `compactMap`; a blank separator line
        // made `previousFinish` read the wrong line (its syllables/line.time),
        // which both mis-sized the gap and broke the first→second line case.
        let entries: [Entry] = timeline.enumerated().compactMap { index, line in
            guard !line.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return nil
            }
            let display = lyrics.lines.indices.contains(index) ? lyrics.lines[index] : nil
            return Entry(line: line, display: display)
        }
        let groups: [LyricGroup] = entries.enumerated().map { index, entry in
            let line = entry.line
            let next = entries.indices.contains(index + 1) ? entries[index + 1].line : nil
            let nextTime = next?.time
            // The TRUE cue of this line (first syllable start for AM / word
            // timing, line timestamp for plain LRC). AM's line-level
            // `line.time` can sit ~0.1–0.2 s before its first syllable, so
            // clamping the previous line's finish to `line.time` both shrank a
            // real pause to "no gap" and could jump before the previous
            // syllable actually finished.
            let currentCue = Self.firstCue(of: line)
            let previous: TimedLyricLine? = index > 0 ? entries[index - 1].line : nil
            // previousFinish is the PREVIOUS line's last syllable end (or
            // start + duration for plain LRC), clamped to THIS line's first
            // true cue so a stretched authored duration can never swallow a
            // real pause — and never before the previous syllable ends.
            let previousFinish = previous.map { Self.finishTime(of: $0, clampTo: currentCue) }
            let main = melismaLine(
                from: line,
                display: entry.display,
                nextLineTime: nextTime,
                previousFinish: previousFinish,
                gapPolicy: gapPolicy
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

    /// True first sung timestamp of a line: the first syllable's start when
    /// word timing exists (AM TTML / YRC / QRC), otherwise the line timestamp.
    /// Deliberately NOT `line.time` for word-timed lines (AM line.time is line
    /// level and can precede the first syllable).
    static func firstCue(of line: TimedLyricLine) -> TimeInterval {
        let start = max(0, line.time)
        if let first = line.syllables.first {
            return max(0, first.startTime)
        }
        return start
    }

    /// When a line is actually done being sung: the last syllable's end when
    /// word timing exists (authored line durations often stretch across the
    /// pause to the next cue), else `start + duration`. `clampTo` is the next
    /// line's TRUE first cue (never its earlier line-level `time`): malformed
    /// stretched durations are clamped there so they never fabricate overlap
    /// or swallow a real pause; the result is never before `start`.
    private static func finishTime(of line: TimedLyricLine, clampTo: TimeInterval? = nil) -> TimeInterval {
        let start = max(0, line.time)
        let rawEnd: TimeInterval
        if let syllableEnd = line.syllables.map(\.endTime).max() {
            rawEnd = max(start, syllableEnd)
        } else {
            rawEnd = start + max(0, line.duration ?? 0)
        }
        guard let clampTo, clampTo.isFinite else { return rawEnd }
        return max(start, min(rawEnd, clampTo))
    }

    private static func melismaLine(
        from line: TimedLyricLine,
        display: LyricLine?,
        nextLineTime: TimeInterval?,
        previousFinish: TimeInterval? = nil,
        gapPolicy: LyricsGapTiming.Policy = .phonePreEntry
    ) -> MelismaModel.LyricLine {
        let start = max(0, line.time)
        let syllableEnd = line.syllables.map(\.endTime).max()
        let authoredEnd = line.duration.map { start + max(0, $0) } ?? syllableEnd
        // With word timing the line finishes at its last syllable;
        // keeping a stretched authored end would hold focus (and the
        // highlight) through the pause instead of advancing.
        let end = syllableEnd ?? authoredEnd ?? nextLineTime ?? (start + 5)
        // Compute the TRUE first cue of this line (AM word timing: first syllable
        // start; plain LRC: line timestamp). Gap classification uses this cue,
        // never a stretched line end. Works identically for AM and LRC sources.
        let realWords = line.syllables.isEmpty
            ? [MelismaModel.LyricWord(text: sanitized(line.text),
                                      range: LyricRange(start, max(end, start)))]
            : words(from: line.syllables, furigana: display?.furigana)
        let firstCue = realWords.first?.range.start ?? start
        // AM-matched advance rule (LyricsGapTiming, build 227 → build 230 →
        // current pre-entry retune):
        // - ANY real pause after the previous line's last syllable
        //   (gap >= 0.25s, short pause or long interlude alike) -> insert the
        //   invisible space lead word so focus/scroll moves to this line and
        //   WAITS there. leadStart =
        //   max(prevFinish + 0.05, min(prevFinish + 0.12, firstCue - 0.50)),
        //   never before prevFinish + 0.05 and only when at least 0.15s of
        //   wait remains. Real words keep their exact authored timestamps, so
        //   the visible sweep still starts only at firstCue.
        //   gap 0.25–0.55 → prev+0.05 floor; 0.55–0.62 → firstCue-0.50;
        //   gap >= 0.62 → prev+0.12. Long interlude (>= 3.0s) waits through
        //   the whole pause. Gap < 0.25s / overlaps / plain line-timed LRC
        //   (inferred duration reaches the next cue, gap 0) → nil: switch
        //   exactly at firstCue.
        let leadStart = LyricsGapTiming.leadStart(firstCue: firstCue, previousFinish: previousFinish,
                                                   policy: gapPolicy)
        let rangeStart = leadStart ?? firstCue
        let range = LyricRange(rangeStart, max(end, firstCue))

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

        var mainWords = realWords
        if let leadStart, leadStart < firstCue {
            // Invisible lead word spanning ONLY the allowed waiting window.
            // Real syllable words keep exact ranges so per-character sweep
            // still starts on the sung syllable, never during the pause.
            mainWords.insert(
                MelismaModel.LyricWord(text: " ",
                                       range: LyricRange(leadStart, firstCue)),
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

// MARK: - Actual lyrics frame-rate probe (opt-in via diag.fpsOverlay)

/// Low-overhead, switchable measurement of the frames MelismaKit *actually*
/// renders (unlike `FPSOverlayView`, which only measures the main CADisplayLink
/// and cannot see GPU/drawable starvation). Attached only when
/// `DiagFlags.fpsOverlay` is on; logs one `[歌词帧率实测]` line per 10 s window.
/// A gap > 0.5 s (pause, page hidden, display-link stop) starts a fresh window
/// so stopped time is never counted as dropped frames.
final class LyricsFrameRateProbe {
    private let windowDuration: CFTimeInterval = 10
    private var windowStart: CFTimeInterval?
    private var lastFrameTime: CFTimeInterval?
    private var framesInWindow = 0
    private var intervalsMs: [Double] = []
    private var renderMs: [Double] = []
    private var gpuMs: [Double] = []
    private var drawCalls: [Double] = []

    func record(_ frame: LyricsFrame, scene: String, fpsCap: Int) {
        let now = CACurrentMediaTime()
        if let last = lastFrameTime {
            let delta = now - last
            if delta > 0.5 {
                // Not a slow frame: the surface paused/stopped. Drop the partial
                // window rather than diluting the next one with idle time.
                resetWindow()
            } else {
                intervalsMs.append(delta * 1000)
            }
        }
        lastFrameTime = now
        let isNewWindow = windowStart == nil
        if isNewWindow {
            windowStart = now
            framesInWindow = 0
            reserveWindowStorage()
        }
        framesInWindow += 1
        renderMs.append(max(0, frame.renderMilliseconds))
        if frame.gpuMilliseconds > 0 { gpuMs.append(frame.gpuMilliseconds) }
        if frame.drawCalls > 0 { drawCalls.append(Double(frame.drawCalls)) }
        guard let start = windowStart else { return }
        let elapsed = now - start
        guard elapsed >= windowDuration else { return }
        let span = max(elapsed, 0.001)
        let fps = Double(framesInWindow) / span
        let screenMax = Self.screenMaximumFPS
        let nativePeriod = 1000.0 / Double(max(60, screenMax))
        intervalsMs.sort()
        let p50 = Self.percentile(intervalsMs, 0.50)
        let p95 = Self.percentile(intervalsMs, 0.95)
        let p99 = Self.percentile(intervalsMs, 0.99)
        let slowNative = intervalsMs.filter { $0 > nativePeriod * 1.25 }.count
        let over833 = intervalsMs.filter { $0 > (1000.0 / 120.0 + 0.25) }.count
        let over1667 = intervalsMs.filter { $0 > (1000.0 / 60.0 + 0.5) }.count
        renderMs.sort()
        let renderP50 = Self.percentile(renderMs, 0.50)
        let renderP95 = Self.percentile(renderMs, 0.95)
        let renderMax = renderMs.last ?? 0
        let gpuAvg = gpuMs.isEmpty ? 0 : gpuMs.reduce(0, +) / Double(gpuMs.count)
        let gpuMax = gpuMs.max() ?? 0
        let drawAvg = drawCalls.isEmpty ? 0 : drawCalls.reduce(0, +) / Double(drawCalls.count)
        // Distinguish "system did not deliver display-link callbacks at 120"
        // from "callbacks arrived but our CPU/GPU frame work missed the budget".
        // Only a diagnostic hint; Instruments confirms the root cause.
        let renderOverBudget = renderP95 > 4.0 || renderMax > (1000.0 / 120.0)
        let gpuOverBudget = gpuAvg > 4.0 || gpuMax > (1000.0 / 120.0)
        let verdict: String
        if fps >= 118.0 {
            verdict = "达标"
        } else if renderOverBudget || gpuOverBudget {
            verdict = "自家渲染或GPU超预算(看render/gpu)"
        } else if p50 > 10.0 {
            verdict = "回调不足(系统降档/仲裁或其他主线程任务阻塞，查Instruments)"
        } else {
            verdict = "混合/需Instruments确认"
        }
        let line = String(
            format: "[歌词帧率实测] 场景=%@ 窗口=%.1fs 帧数=%d 实际FPS=%.1f 判定=%@ 帧间隔p50=%.2fms p95=%.2fms p99=%.2fms 超原生周期1.25倍=%d(%.1f%%) >8.33ms=%d(%.1f%%) >16.67ms=%d(%.1f%%) render p50=%.2fms p95=%.2fms max=%.2fms gpu均=%.2fms max=%.2fms drawCalls均=%.1f 屏幕最高刷新=%dHz 屏幕捕获=%@ fpsCap=%d（%@）",
            scene,
            span,
            framesInWindow,
            fps,
            verdict,
            p50, p95, p99,
            slowNative,
            Double(slowNative) / Double(max(1, intervalsMs.count)) * 100,
            over833,
            Double(over833) / Double(max(1, intervalsMs.count)) * 100,
            over1667,
            Double(over1667) / Double(max(1, intervalsMs.count)) * 100,
            renderP50, renderP95, renderMax,
            gpuAvg, gpuMax,
            drawAvg,
            screenMax,
            Self.isScreenCaptured ? "true" : "false",
            fpsCap,
            Self.rateDescription(fpsCap: fpsCap, screenMax: screenMax)
        )
        RunLog.info(.performance, line)
        // Keep `lastFrameTime` so the next frame's interval is measured across
        // the window boundary; only the window statistics restart.
        resetWindow()
        windowStart = now
        framesInWindow = 0
        reserveWindowStorage()
    }

    private func resetWindow() {
        windowStart = nil
        framesInWindow = 0
        intervalsMs.removeAll(keepingCapacity: true)
        renderMs.removeAll(keepingCapacity: true)
        gpuMs.removeAll(keepingCapacity: true)
        drawCalls.removeAll(keepingCapacity: true)
    }

    private func reserveWindowStorage() {
        if intervalsMs.capacity < 1300 { intervalsMs.reserveCapacity(1500) }
        if renderMs.capacity < 1300 { renderMs.reserveCapacity(1500) }
        if gpuMs.capacity < 1300 { gpuMs.reserveCapacity(1500) }
        if drawCalls.capacity < 1300 { drawCalls.reserveCapacity(1500) }
    }

    private static func percentile(_ sorted: [Double], _ fraction: Double) -> Double {
        guard !sorted.isEmpty else { return 0 }
        let index = min(sorted.count - 1, max(0, Int(Double(sorted.count - 1) * fraction)))
        return sorted[index]
    }

    private static var screenMaximumFPS: Int {
        #if os(iOS)
        return max(60, UIScreen.main.maximumFramesPerSecond)
        #else
        return 120
        #endif
    }

    private static var isScreenCaptured: Bool {
        #if os(iOS)
        return MainActor.assumeIsolated { ScreenCaptureMonitor.shared.isCaptured }
        #else
        return false
        #endif
    }

    private static func rateDescription(fpsCap: Int, screenMax: Int) -> String {
        if fpsCap > 0 {
            let rate = min(120, max(1, fpsCap))
            return "CAFrameRateRange \(1)...\(rate)，preferred=\(rate)"
        }
        return "CAFrameRateRange \(min(60, screenMax))...\(screenMax)，preferred=\(screenMax)"
    }
}
