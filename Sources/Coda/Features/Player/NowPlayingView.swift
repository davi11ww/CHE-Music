import MelismaBackground
#if os(iOS)
import MelismaControls
#endif
import Combine
import SwiftUI

#if os(iOS)
// SPDX-License-Identifier: GPL-3.0-only
// Motion adapted from youshen2/MeloX at 09713edb847a0f0a3515a34f779cc630d4fe5985:
// NowPlayingMotionSpec.swift and the shared overlay in NowPlayingView.swift.
// See ThirdPartyNotices/MeloX.md for iOS 16 and renderer adaptations.
private enum PortraitPageMotion {
    static func artwork(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .spring(response: 0.48, dampingFraction: 0.86)
    }

    static func lyricsSpatial(reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return .interpolatingSpring(mass: 1, stiffness: 350, damping: 40, initialVelocity: 0)
    }

    static func opacity(reduced: Bool) -> Animation? {
        reduced ? nil : .timingCurve(0.42, 0, 0.58, 1, duration: 0.18)
    }

    static func header(presented: Bool, reduced: Bool) -> Animation? {
        guard !reduced else { return nil }
        return smooth(duration: presented ? 0.40 : 0.24).delay(presented ? 0.08 : 0)
    }

    static func smooth(duration: Double) -> Animation {
        if #available(iOS 17, *) { return .smooth(duration: duration) }
        // No-bounce spring fallback for the physical iPad on iPadOS 16.
        return .spring(response: duration, dampingFraction: 1)
    }
}
#endif

/// Immersive full-window now-playing page: artwork-driven flowing backdrop,
/// large artwork on the left, big synced lyrics on the right.
struct NowPlayingView: View {
    let onOpenDestination: (Destination) -> Void
    let backgroundColorScheme: ColorScheme

    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @EnvironmentObject private var settings: SettingsManager
    #if os(macOS)
    @EnvironmentObject private var artworkStore: NowPlayingArtworkStore
    #endif
    #if os(iOS)
    @Environment(\.dismissNowPlayingAction) private var dismissNowPlayingAction
    @Environment(\.dismissNowPlayingThenAction) private var dismissNowPlayingThenAction
    @Environment(\.scenePhase) private var scenePhase
    #endif

    @Environment(\.accessibilityReduceMotion) private var reducePlayerMotion
    @ScaledMetric(relativeTo: .title3) private var iPadMetadataHeight: CGFloat = 56
    #if os(iOS)
    // Restore the last explicit lyric/artwork choice across presentations and launches.
    @AppStorage("player.singleColumnLyricsVisible") private var showsSingleColumnLyrics = true
    @AppStorage("diag.fpsOverlay") private var fpsOverlayEnabled = false
    @State private var loadedArtwork = CachedImageState()
    @State private var loadedArtworkColors: ArtworkColors = .fallback
    @StateObject private var motionCover = MotionCoverModel()
    @StateObject private var musicVideo = MusicVideoModel()
    @State private var portraitLyricsEntrancePresented = true
    @State private var portraitLyricsEntranceStartedAt: ContinuousClock.Instant?
    @State private var portraitLyricsExitStartedAt: ContinuousClock.Instant?
    @State private var portraitPreparedLyricsTrackID: Int?
    @State private var portraitArtworkPageFrame: CGRect = .zero
    /// Drag feedback for the KTV MV card: the whole card follows the
    /// finger a little and springs back, like the system player.
    @State private var ktvDragOffset: CGSize = .zero
    @State private var portraitControlsCollapsed = false
    @State private var portraitControlsHeight: CGFloat = 320
    @State private var portraitControlsActivityGeneration = 0
    @State private var portraitControlsInteractionActive = false
    /// The page kept behind the large artwork. Closing a panel to the artwork
    /// keeps that panel until its exit finishes; only then do the lyrics load
    /// behind the artwork, so no switch ever passes through them.
    @State private var portraitPageBehindArtwork: NowPlayingContentPage = .lyrics
    /// The artwork state before the current update; onChange refreshes it
    /// after the render, so a switch away from the artwork still reads true.
    @State private var portraitArtworkWasShown = false
    @Environment(\.accessibilityVoiceOverEnabled) private var playerVoiceOverEnabled
    @State private var showSelfieSing = false
    @State private var showVocalCapsule = false
    @State private var showTranslationMenu = false
    @State private var vocalInteractionResetToken = 0
    @State private var ktvRailShown = false
    /// iPhone landscape (regular layout): AM three-key presentation.
    @State private var isPhoneLandscape = false
    @State private var ambientDrift = false
    #endif
    @State private var showLyricsOnMobile = false
    private enum IPadPanel { case lyrics, queue, comments }
    @State private var iPadPanel: IPadPanel = .lyrics
    @State private var iPadComments: SongCommentsStore?
    @State private var playlistTrack: Track?

    var body: some View {
        GeometryReader { geo in
            ZStack {
                // Opaque base past both safe areas: without it the
                // strip below the sheet showed the page underneath
                // as a stray coloured band.
                Color.black
                    .ignoresSafeArea()
                #if os(iOS)
                // The full-screen UIKit shield exists for the iPad split-view
                // overlay gap. On iPhone the fullScreenCover already isolates
                // touches; mounting a hit-testable UIKit view above the
                // player also stole taps from SwiftUI's UIKit-backed Menu
                // triggers (KTV top-right 更多 menu).
                if UIDevice.current.userInterfaceIdiom == .pad {
                    NowPlayingTouchShield()
                        .ignoresSafeArea()
                }
                #endif
                backdrop(size: geo.size)

                #if os(iOS)
                if usesPortraitLayout(size: geo.size) {
                    portraitLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #else
                if geo.size.width < WindowLayout.singleColumnPlayerWidth {
                    compactLayout(size: geo.size)
                } else {
                    regularLayout(size: geo.size)
                }
                #endif
            }
            // Pin to the screen width so an intrinsically-wide child can never
            // stretch the ZStack and push the corner overlays off-screen.
            .frame(width: geo.size.width)
            #if os(iOS)
            .onAppear { isPhoneLandscape = isPhoneLandscapeLayout(size: geo.size) }
            .onChange(of: isPhoneLandscapeLayout(size: geo.size)) { isPhoneLandscape = $0 }
            #endif
            .environment(\.playlistPanelSelected, playlistTrack != nil)
            #if os(macOS)
            .overlay(alignment: .top) {
                DesktopPlayerHandle(close: close)
                    .padding(.top, NowPlayingSplitGeometry.verticalInset(height: geo.size.height))
            }
            #endif

        }
        #if os(iOS)
        // The iPad player is an overlay. A preferredColorScheme would escape
        // to the app window, then flip the browsing page when this view exits.
        .environment(\.colorScheme, .dark)
        .preferredColorScheme(UIDevice.current.userInterfaceIdiom == .pad ? nil : .dark)
        #else
        .environment(\.colorScheme, .dark)
        #endif
        #if os(iOS)
        .modifier(OfflinePlaybackAlert(player: player, onDownloads: { openTrackDestination(.downloaded) },
            enabled: player.showNowPlaying))
        .modifier(MeteredDownloadAlert(enabled: player.showNowPlaying))
        #endif
        .overlay(alignment: .topTrailing) {
            #if os(iOS)
            if fpsOverlayEnabled {
                FPSOverlayView(scene: showsKTVLyrics ? "KTV伴唱" : "播放页",
                               active: player.showNowPlaying && scenePhase != .background)
                    .padding(.top, 52)
                    .padding(.trailing, 10)
            }
            #endif
        }
        #if os(iOS)
        // Every player-page side load (artwork decode, lyrics fetch, motion
        // cover lookup, MV prefetch/load) is keyed by scenePhase too: while
        // the app is backgrounded with audio playing, auto-advance must not
        // wake the network/decoder for a UI page nobody can see. On returning
        // foreground the key flips back, the task restarts for the now-current
        // track, and in-flight work that was cancelled simply retries.
        .task(id: ForegroundTaskID(key: currentArtworkURL?.absoluteString, foreground: scenePhase != .background)) {
            guard scenePhase != .background else { return }
            await loadArtwork()
        }
        .task(id: ForegroundTaskID(key: player.currentTrack?.id, foreground: scenePhase != .background)) {
            guard scenePhase != .background else { return }
            if player.isReturningFromBackground {
                try? await Task.sleep(for: .milliseconds(150))
                guard !Task.isCancelled, scenePhase != .background else { return }
            }
            await player.loadCurrentLyricsIfNeeded()
        }
        .task(id: ForegroundTaskID(
            key: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: motionCoverEnabled,
                                    presented: player.showNowPlaying),
            foreground: scenePhase != .background
        )) {
            // Browsing never triggers a lookup, and the cover stays in place
            // while the closing page animates away. On a background return
            // the already-saved cover stays mounted; only a missing cover
            // lookup is staggered behind the first foreground frames.
            guard player.showNowPlaying, scenePhase != .background else { return }
            if player.isReturningFromBackground {
                try? await Task.sleep(for: .milliseconds(300))
                guard !Task.isCancelled, player.showNowPlaying, scenePhase != .background else { return }
            }
            await motionCover.load(motionCoverEnabled ? player.currentTrack : nil)
        }
        .task(id: ForegroundTaskID(
            key: MotionCoverRequest(trackID: player.currentTrack?.id, enabled: isKTVLyrics,
                                    presented: player.showNowPlaying),
            foreground: scenePhase != .background
        )) {
            // KTV looks up a real MV for the song; no MV keeps the
            // motion cover as the picture.
            guard player.showNowPlaying, scenePhase != .background else { return }
            let returning = player.isReturningFromBackground
            if isKTVLyrics {
                // KTV is the visible surface: restore the picture first, but
                // still behind the first frame so the lyric/video resume is
                // not competing with a multi-source lookup in the same turn.
                if returning {
                    try? await Task.sleep(for: .milliseconds(100))
                    guard !Task.isCancelled, player.showNowPlaying,
                          scenePhase != .background, isKTVLyrics else { return }
                }
                musicVideo.prefetch(for: player.currentTrack)
                musicVideo.load(for: player.currentTrack)
            } else {
                // Build 227 feedback #3: prefetch the MV lookup while the user
                // is still on the normal player page (and on every track
                // change), so entering KTV is a cache hit (URL ready in ~0 ms)
                // instead of starting the multi-source search at KTV entry.
                // Backgrounding cancels the lookup (suspendBackgroundLookups);
                // on foreground return defer its restart so it does not join
                // the artwork / prefetch / sync burst in the first frames.
                if returning {
                    try? await Task.sleep(for: .milliseconds(1400))
                    guard !Task.isCancelled, player.showNowPlaying,
                          scenePhase != .background, !isKTVLyrics else { return }
                }
                musicVideo.prefetch(for: player.currentTrack)
            }
        }
        .onChange(of: scenePhase) { newPhase in
            if newPhase == .background {
                musicVideo.suspendBackgroundLookups()
                showTranslationMenu = false
            }
        }
        #endif
        .onChange(of: player.currentTrack?.id) { _ in
            if playlistTrack != nil { playlistTrack = player.currentTrack }
            iPadComments = iPadPanel == .comments
                ? player.currentTrack.map { SongCommentsStore(track: $0) } : nil
            #if os(iOS)
            musicVideo.clearLyricSeek()
            #endif
        }
        #if os(iOS)
        .onChange(of: player.showNowPlaying) { shown in
            if !shown { musicVideo.clearLyricSeek() }
        }
        .onChange(of: isKTVLyrics) { _ in
            musicVideo.clearLyricSeek()
        }
        #endif
        #if os(macOS)
        .onExitCommand {
            close()
        }
        #endif
    }

    private var hasLyricsColumn: Bool {
        if let lyrics = player.lyrics, !lyrics.isEmpty { return true }
        return player.lyrics == nil // still loading — keep layout stable
    }

    private func close() {
        #if os(iOS)
        if let dismissNowPlayingAction {
            dismissNowPlayingAction()
        } else {
            withAnimation(NowPlayingPresentationMetrics.presentationAnimation) {
                player.showNowPlaying = false
            }
        }
        #else
        player.showNowPlaying = false
        #endif
    }

    private func openTrackDestination(_ destination: Destination) {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .pad,
           player.showNowPlaying,
           let dismissThen = dismissNowPlayingThenAction {
            dismissThen.perform { onOpenDestination(destination) }
            return
        }
        #endif
        onOpenDestination(destination)
    }

    // MARK: - Backdrop

    private var artworkImage: PlatformImage? {
        #if os(macOS)
        artworkStore.artwork
        #else
        loadedArtwork.image(for: currentArtworkURL)
        #endif
    }

    private var colors: ArtworkColors {
        #if os(macOS)
        artworkStore.colors
        #else
        artworkImage == nil ? .fallback : loadedArtworkColors
        #endif
    }

    private func backdrop(size: CGSize) -> some View {
        #if os(iOS)
        let immersive = showsMotionCover(size: size)
        // Landscape presents plain lyrics even in KTV style (MV loading
        // continues for the portrait return); derive from size so a
        // rotation never flashes the KTV backdrop.
        let ktvDisplay = isKTVLyrics && !isPhoneLandscapeLayout(size: size)
        #else
        let immersive = false
        let ktvDisplay = false
        #endif
        // Apple Music-style fluid backdrop from MelismaBackground: colours
        // drawn from the cover, slowly flowing, crossfading on track change.
        // Slight AM-style audio reactivity: gentle breathing with the music, never kneading.
        // It rests while the motion cover hides it.
        // The platform-image initializer keeps artwork identity stable
        // across body passes, so crossfades fire only on real cover changes.
        // A full-screen NowPlaying modal keeps the presenting view controller
        // mounted; without the scene gate this second full-screen Metal view
        // kept drawing at 30 fps while the app was in the background.
        #if os(iOS)
        let backdropPlaying = player.isPlaying && player.showNowPlaying && scenePhase != .background && !immersive && !ktvDisplay
        // Let the renderer's pause-relax exhale finish only while this is the
        // visible foreground lyrics page; other hidden/background states stop
        // the backdrop timer immediately (zero per-frame wakeups).
        let backdropSettleOnPause = player.showNowPlaying && scenePhase != .background && !immersive && !ktvDisplay
        // iOS uses the on-demand wrapper so the backdrop's 30 fps cadence is
        // driven by a main-run-loop Timer instead of a second MTKView/CADisplayLink
        // declaring 30 fps to Core Animation's refresh arbitration. Same
        // MelismaBackground renderer and visuals.
        let backdropArtwork: LyricFluidBackdropView
        if let artworkImage {
            backdropArtwork = LyricFluidBackdropView(
                artwork: artworkImage, configuration: backdropConfiguration,
                isPlaying: backdropPlaying, foreground: player.showNowPlaying && scenePhase != .background,
                fallbackColors: colors, settleOnPause: backdropSettleOnPause)
        } else {
            backdropArtwork = LyricFluidBackdropView(
                artwork: nil, configuration: backdropConfiguration,
                isPlaying: backdropPlaying, foreground: player.showNowPlaying && scenePhase != .background,
                fallbackColors: colors, settleOnPause: backdropSettleOnPause)
        }
        #else
        let backdropPlaying = player.isPlaying && !immersive && !ktvDisplay
        let backdropArtwork: MelismaBackdropView
        if let artworkImage {
            backdropArtwork = MelismaBackdropView(artwork: artworkImage, configuration: backdropConfiguration,
                                                  isPlaying: backdropPlaying)
        } else {
            backdropArtwork = MelismaBackdropView(artwork: nil, configuration: backdropConfiguration,
                                                  isPlaying: backdropPlaying)
        }
        #endif
        // 极光开关（iOS 专属设置，macOS 无此开关恒开）：关闭时流体律动层
        // 整层不挂载（无 Metal/Timer 占用），只留封面色渐变兜底并提到
        // 与 KTV 分支相同的 0.88，绝不黑底。门控只看开关本身，不看
        // scenePhase/showNowPlaying：进 app 切换器（inactive）或打开
        // 播放页都不会卸载极光，层内只冻结不隐藏（见
        // LyricFluidBackdropView / KTVFluidBackdrop）。
        #if os(iOS)
        let auroraEnabled = true // 冻结规格：无背景切换入口，极光常驻
        #else
        let auroraEnabled = true
        #endif
        return Group {
            if ktvDisplay {
                // KTV: never mount the hidden MelismaBackdrop Metal pipeline;
                // the shared-player blurred ambient layer + veil is sufficient.
                NowPlayingFallbackGradient(colors: colors).opacity(0.88)
            } else {
                ZStack {
                    // 小尺寸静态封面只栅格化一次，放大后作为真正的模糊封面
                    // 兜底；极光开启时它只提供底色，关闭时仍清晰可辨，绝不黑屏。
                    if let artworkImage {
                        Image(platformImage: artworkImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                            .frame(width: 160, height: 160)
                            .clipped()
                            .blur(radius: 18)
                            .drawingGroup()
                            .scaleEffect(max(size.width, size.height) / 144)
                            .frame(width: size.width, height: size.height)
                            .opacity(auroraEnabled ? 0.30 : 0.68)
                            .allowsHitTesting(false)
                    }
                    NowPlayingFallbackGradient(colors: colors)
                        .opacity(auroraEnabled ? 0.38 : 0.88)
                    if auroraEnabled {
                        backdropArtwork
                            .transition(.opacity)
                    }
                }
                .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.45),
                           value: auroraEnabled)
            }
        }
            .ignoresSafeArea()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .environment(\.colorScheme, backgroundColorScheme)
            #if os(iOS)
            .overlay {
                // One full-bleed picture layer, edge to edge: the sharp
                // MV / motion cover / still cover sits in the upper half
                // and dissolves into a blurred copy of the same picture
                // that fills the whole screen behind it — status-bar area
                // and home-indicator area included — so the page is a
                // single continuous backdrop with no solid bands and no
                // hard gradient seams. The lyrics and controls live on
                // that same blurred continuation below.
                GeometryReader { full in
                    ZStack(alignment: .top) {
                        ktvAmbientBackdrop(size: full.size, immersive: immersive, showsKTV: ktvDisplay)
                        if let cover = motionCover.cover, usesPortraitLayout(size: size),
                           !ktvDisplay {
                            NowPlayingMotionCover(cover: cover, playing: immersive && player.isPlaying && player.showNowPlaying && scenePhase != .background,
                                                  heightFraction: 1,
                                                  onReady: { motionCover.markReady(cover) },
                                                  onFailure: { Task { @MainActor in motionCover.advanceCandidate() } })
                                .opacity(immersive ? 1 : 0)
                                .animation(.easeInOut(duration: 0.45), value: immersive)
                                .id(cover.url)
                                .transition(.opacity)
                        }
                    }
                    .frame(width: full.size.width, height: full.size.height)
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
            .animation(.easeInOut(duration: 0.45), value: motionCover.cover)
            .animation(.easeInOut(duration: 0.45), value: musicVideo.videoURL)
            #endif
    }

    #if os(iOS)
    /// KTV's ambient layer: an AM-style **fluid gradient** backdrop (cover
    /// colours → five slowly drifting soft glows + depth gradient, see
    /// `KTVFluidBackdrop`) with the playing picture as a blurred, semi-opaque
    /// continuation on top — never just one static Gaussian-blurred bitmap.
    /// Everything is Core Animation on the render server: zero per-frame main
    /// thread drawing, and the lyrics Metal renderer keeps its 120 Hz budget.
    @ViewBuilder
    private func ktvAmbientBackdrop(size: CGSize, immersive: Bool, showsKTV: Bool) -> some View {
        if showsKTV {
            // The picture is laid out 320pt larger than the screen on
            // every side (centred, then clipped): a blur fades to
            // transparent at its layer's bounds, so a screen-sized
            // layer left a visible boundary where the blur ran out.
            ZStack {
                NowPlayingFallbackGradient(colors: colors).opacity(0.88)
                // 1) Fluid gradient base: cover-derived 5-colour glow field
                //    that drifts slowly (CA keyframes), crossfades on song /
                //    cover change, and freezes under screen capture / Reduce
                //    Motion without being removed. 极光开关关闭时整层不挂载，
                //    仅剩上方封面色渐变兜底 + 下方模糊画面延续，绝不黑底；
                //    开关只驱动一次性 opacity 过渡，无常驻 Timer。门控不看
                //    scenePhase：进 app 切换器只冻结（foreground=false），
                //    极光不消失、快照不黑。
                Group {
                    if true { // 极光常驻，无切换入口
                        KTVFluidBackdrop(
                            colors: colors,
                            artworkKey: currentArtworkURL?.absoluteString,
                            active: player.showNowPlaying,
                            playing: player.isPlaying,
                            foreground: scenePhase == .active,
                            reduceMotion: reducePlayerMotion
                        )
                        .frame(width: size.width, height: size.height)
                        .transition(.opacity)
                    }
                }
                .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.45),
                           value: true)
                // 2) Blurred picture continuation on top at partial opacity so
                //    the fluid glow shows through and the page reads as one
                //    moving colour wash instead of a flat blur.
                if let mvURL = musicVideo.videoURL {
                    // Rendered small, scaled up, then blurred: the
                    // blur pass costs a fraction of the full-screen
                    // one and looks identical under an 85pt-equivalent
                    // blur. Shares the card's decoder (see MusicVideo).
                    KTVAmbientMVBackdrop(url: mvURL,
                                         playing: player.isPlaying && player.showNowPlaying && scenePhase != .background)
                        .frame(width: 144, height: 256)
                        .scaleEffect(max(size.width / 144, size.height / 256) * 1.35)
                        .opacity(0.56)
                        .animation(.easeInOut(duration: 0.6), value: mvURL)
                } else if let cover = motionCover.cover {
                    LoopingVideo(url: cover.url,
                                 playing: player.isPlaying && player.showNowPlaying && scenePhase != .background,
                                 onReady: {},
                                 onFailure: { Task { @MainActor in motionCover.advanceCandidate() } })
                        .frame(width: 160, height: 213)
                        .blur(radius: 16)
                        .drawingGroup()
                        .scaleEffect(max(size.width / 160, size.height / 213) * 1.35)
                        .opacity(0.42)
                        .animation(.easeInOut(duration: 0.6), value: cover.url)
                } else if let artworkImage {
                    Image(platformImage: artworkImage)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: 160, height: 213)
                        .blur(radius: 16)
                        .drawingGroup()
                        .scaleEffect(max(size.width / 160, size.height / 213) * 1.35)
                        .opacity(0.42)
                }
                // 3) One readability veil over the whole fluid + blurred
                // picture, deepening toward the lyrics and controls. It spans
                // the full height so there is no seam where it starts or ends.
                // Lighter than build 227's pure-blur veil because the depth
                // gradient now lives in the fluid layer itself.
                LinearGradient(stops: [.init(color: .black.opacity(0.24), location: 0),
                                       .init(color: .black.opacity(0.30), location: 0.45),
                                       .init(color: .black.opacity(0.62), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                RadialGradient(colors: [.clear, .black.opacity(0.22)],
                               center: .center, startRadius: size.height * 0.32,
                               endRadius: size.height * 0.78)
            }
            .frame(width: size.width, height: size.height)
            .clipped()
            // Slow breathing drift so the blurred backdrop visibly
            // flows instead of sitting static — gentle, never beat-led.
            // Scale only, no offset: translating the layer uncovered
            // a strip at the opposite edge.
            // Pause decay: the breathing drift eases back to rest over
            // ~2.4 s instead of snapping or drifting on while paused;
            // resuming restarts the slow repeat-forever breathing.
            .scaleEffect(ambientDrift && player.isPlaying && !reducePlayerMotion ? 1.06 : 1)
            .animation(reducePlayerMotion ? nil
                : player.isPlaying
                    ? .easeInOut(duration: 9).repeatForever(autoreverses: true)
                    : .easeOut(duration: 2.4),
                       value: ambientDrift && player.isPlaying)
            .onAppear { ambientDrift = true }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .transition(.opacity)
        }
    }
    #endif

    #if os(iOS)
    /// The KTV MV card, laid out inside the lyrics panel itself (see
    /// lyricsColumn) so the card, the lyric viewport and the right
    /// rail are all positioned by one set of geometry in one
    /// coordinate space. It used to live in the backdrop overlay,
    /// positioned with .offset, while the panel anchored below a
    /// PreferenceKey-reported global Y — but a background
    /// GeometryReader reports the pre-offset layout frame, so the
    /// reported bottom edge missed the whole offset and the lyrics
    /// landed on top of the MV.
    @ViewBuilder
    private func ktvMVCard(width: CGFloat, height: CGFloat) -> some View {
        Group {
            if let mvURL = musicVideo.videoURL {
                SyncedMusicVideoView(url: mvURL,
                                     playing: player.isPlaying && player.showNowPlaying && scenePhase != .background,
                                     position: { player.livePlaybackTime + musicVideo.syncOffset },
                                     loops: false,
                                     aspectFill: false,
                                     headers: musicVideo.videoHeaders,
                                     since: musicVideo.ktvEntryAt,
                                     onFailure: { Task { @MainActor in musicVideo.advanceCandidate() } },
                                     lyricSeekRequest: musicVideo.lyricSeekRequest,
                                     onLyricSeekHandled: { id in
                                         Task { @MainActor in musicVideo.markLyricSeekHandled(id: id) }
                                     })
                    .transition(.opacity)
            } else {
                // No MV: cover base with an explicit
                // 无 MV note — the motion cover does
                // not pose as an MV here.
                ZStack {
                    if let artworkImage {
                        Image(platformImage: artworkImage)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    }
                    Color.black.opacity(0.35)
                    if musicVideo.lookupFinished {
                        VStack(spacing: 8) {
                            Image(systemName: "film")
                                .font(.system(size: 30, weight: .light))
                            Text("无 MV")
                                .font(.headline)
                        }
                        .foregroundStyle(.white.opacity(0.85))
                        .shadow(color: .black.opacity(0.5), radius: 8, y: 2)
                    } else {
                        VStack(spacing: 8) {
                            ProgressView()
                                .controlSize(.regular)
                                .tint(.white)
                            Text("正在查找全长 MV…")
                                .font(.footnote.weight(.medium))
                                .foregroundStyle(.white.opacity(0.88))
                        }
                        .padding(.horizontal, 14).padding(.vertical, 10)
                        .background(.black.opacity(0.45), in: Capsule())
                    }
                }
                .transition(.opacity)
            }
        }
        .frame(width: width, height: height)
        .overlay(alignment: .bottomLeading) {
            // Honest provenance label: full MV shows source + quality; a preview
            // fallback is explicitly labelled "非完整 MV" with full-MV search.
            if musicVideo.videoURL != nil {
                HStack(spacing: 6) {
                    Text(musicVideo.isPreviewOnly
                         ? (musicVideo.previewBadgeText ?? "预览片段 · 非完整 MV")
                         : "全长 MV · \(musicVideo.sourceLabelText) · \(musicVideo.qualityLabelText)")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8).padding(.vertical, 4)
                        .background(musicVideo.isPreviewOnly ? Color.orange.opacity(0.88) : Color.black.opacity(0.55),
                                    in: Capsule())
                    if musicVideo.isPreviewOnly {
                        Button("重播") { Task { @MainActor in musicVideo.replayCurrent() } }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(.white.opacity(0.24), in: Capsule())
                            .foregroundStyle(.white)
                        Button("重找全长") { Task { await musicVideo.retryLookup() } }
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 7).padding(.vertical, 4)
                            .background(.white.opacity(0.24), in: Capsule())
                            .foregroundStyle(.white)
                    }
                }
                .padding(.leading, 10)
                .padding(.bottom, 8)
            }
        }
        // AM music-video card: rounded corners, a hairline highlight
        // stroke and a soft shadow lift it off the blurred backdrop,
        // which still flows behind it with no gaps.
        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .strokeBorder(
                    LinearGradient(colors: [.white.opacity(0.35),
                                            .white.opacity(0.10),
                                            .white.opacity(0.22)],
                                   startPoint: .top, endPoint: .bottom),
                    lineWidth: 0.8)
        }
        .background {
            RoundedRectangle(cornerRadius: 14, style: .continuous)
                .fill(.black.opacity(0.45))
                .shadow(color: .black.opacity(0.45), radius: 18, y: 10)
        }
        .offset(ktvDragOffset)
        .gesture(
            DragGesture(minimumDistance: 4)
                .onChanged { value in
                    // The whole card follows the finger a little
                    // (30%, capped) so it doesn't feel nailed down;
                    // it springs back on release, never relocates.
                    func follow(_ v: CGFloat) -> CGFloat {
                        max(-14, min(14, v * 0.3))
                    }
                    ktvDragOffset = CGSize(width: follow(value.translation.width),
                                           height: follow(value.translation.height))
                }
                .onEnded { _ in
                    withAnimation(.spring(response: 0.45, dampingFraction: 0.72)) {
                        ktvDragOffset = .zero
                    }
                }
        )
    }
    #endif

    private var backdropConfiguration: BackdropConfiguration {
        BackdropConfiguration(
            saturation: 1.60, dimAmount: 0.38, shadowLift: 0.06,
            brightness: 0.95, blurScale: 0.90, foldIntensity: 0.78,
            flowSpeed: reducePlayerMotion ? 0 : 1.35,
            audioReactivity: reducePlayerMotion ? 0 : 0.32, crossfadeDuration: 1.0,
            preferredFramesPerSecond: 30, pauseWhenIdle: true)
    }

    #if os(iOS)
    private struct MotionCoverRequest: Equatable, Hashable {
        let trackID: Int?
        let enabled: Bool
        let presented: Bool
    }

    /// Re-keys a player-page `.task` on both its data key and whether the app
    /// is in the foreground, so backgrounding cancels the work and returning
    /// foreground reruns it for the current track.
    private struct ForegroundTaskID<Key: Hashable>: Hashable {
        let key: Key
        let foreground: Bool
    }

    private var motionCoverEnabled: Bool {
        UIDevice.current.userInterfaceIdiom == .phone && settings.motionCoverEnabled && !reducePlayerMotion
    }

    /// KTV lyrics style on the phone lyrics page: the animated artwork
    /// fills the screen like an MV, transparent lyrics overlay it.
    private var isKTVLyrics: Bool {
        settings.lyricsStyle == .ktv && showsSingleColumnLyrics
            && iPadPanel == .lyrics && playlistTrack == nil
            && UIDevice.current.userInterfaceIdiom == .phone
    }

    /// KTV as actually presented. Landscape switches the display layer to
    /// plain lyrics, but `isKTVLyrics` (and therefore MV prefetch/load)
    /// stays on, so rotating back to portrait finds the MV ready.
    private var showsKTVLyrics: Bool { isKTVLyrics && !isPhoneLandscape }

    private func isPhoneLandscapeLayout(size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .phone && !usesPortraitLayout(size: size)
    }

    /// The artwork page is filled by the motion cover. Until its first frame
    /// is ready the still cover stays. KTV lyrics keep it full-screen too.
    private func showsMotionCover(size: CGSize) -> Bool {
        motionCover.isFor(player.currentTrack)
            && portraitShowsArtwork && usesPortraitLayout(size: size)
    }

    private var currentArtworkURL: URL? {
        player.currentTrack?.album.picUrl?.resizedImageURL(1536)
    }

    private func loadArtwork() async {
        guard let urlString = player.currentTrack?.album.picUrl,
              let url = currentArtworkURL else {
            loadedArtworkColors = .fallback
            loadedArtwork = CachedImageState()
            return
        }
        // Foreground return restarts this scenePhase-keyed task. Keep the
        // already-displayed image/colors when it is still for this URL, and
        // adopt a memory-cache hit synchronously: re-setting fallback here
        // used to flash the backdrop and force an extra body rebuild on every
        // return from background.
        if loadedArtwork.image(for: url) != nil { return }
        if let cached = ImageCache.shared.cachedImage(for: url) {
            loadedArtwork = CachedImageState(url: url, image: cached)
            loadedArtworkColors = ArtworkPalette.extract(from: cached, cacheKey: urlString)
            return
        }
        loadedArtworkColors = .fallback
        loadedArtwork = CachedImageState(url: url)
        let image = await ImageCache.shared.image(for: url) { preview in
            applyArtwork(preview, for: url, cacheKey: urlString)
        }
        if let image { applyArtwork(image, for: url, cacheKey: urlString) }
    }

    private func applyArtwork(_ image: PlatformImage, for url: URL, cacheKey: String) {
        guard !Task.isCancelled, currentArtworkURL == url else { return }
        loadedArtwork.finish(image, for: url)
        loadedArtworkColors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
    }
    #endif

    // MARK: - Layouts

    /// Slider dimensions shared across devices; the iPhone also uses this spacing rhythm.
    private struct ControlMetrics {
        let scale: CGFloat
        init(width: CGFloat) { scale = min(1.15, max(0.95, width / 356)) }
        init(scale: CGFloat) { self.scale = scale }
        var progressHeight: CGFloat { 52 * scale }
        var progressGap: CGFloat { 24 * scale }
        var transportHeight: CGFloat { 82 * scale }
        var transportGap: CGFloat { 36 * scale }
        var volumeHeight: CGFloat { 32 * scale }
        var utilityGap: CGFloat { 4 * scale }
        var utilityHeight: CGFloat { 50 * scale }
        var trackHeight: CGFloat { 7 * scale }
        var totalHeight: CGFloat { 280 * scale }
    }

    private func playbackControls<Utility: View>(width: CGFloat, animated: Bool = false,
                                                 metrics: ControlMetrics? = nil,
                                                 showsTransport: Bool = true,
                                                 @ViewBuilder utility: () -> Utility) -> some View {
        let metrics = metrics ?? ControlMetrics(width: width)
        return VStack(spacing: 0) {
            controlLayer(animated: animated, offset: 180, showDelay: 0.025, hideDelay: 0.075) {
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                                   trackHeight: metrics.trackHeight,
                                   qualityGlowColor: colors.accent)
            }
            Color.clear.frame(height: metrics.progressGap)
            // KTV moves transport to the right-hand rail; the bottom
            // block keeps only progress, volume and the utility bar.
            if showsTransport {
                controlLayer(animated: animated, offset: 165, showDelay: 0.05, hideDelay: 0.05) {
                    PlayerTransportControls(width: width, height: metrics.transportHeight)
                }
                Color.clear.frame(height: metrics.transportGap)
            }
            controlLayer(animated: animated, offset: 148, showDelay: 0.075, hideDelay: 0.025) {
                #if os(iOS)
                volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight,
                              controlsVisible: !animated || !portraitControlsCollapsed)
                #else
                volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
                #endif
            }
            Color.clear.frame(height: metrics.utilityGap)
            controlLayer(animated: animated, offset: 128, showDelay: 0.10, hideDelay: 0) {
                utility().frame(height: metrics.utilityHeight)
            }
        }
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
    }

    @ViewBuilder
    private func controlLayer<Content: View>(animated: Bool, offset: CGFloat,
                                             showDelay: Double, hideDelay: Double,
                                             @ViewBuilder content: () -> Content) -> some View {
        #if os(iOS)
        if animated {
            portraitControlLayer(offset: offset, showDelay: showDelay, hideDelay: hideDelay, content: content)
        } else {
            content()
        }
        #else
        content()
        #endif
    }

    @ViewBuilder
    private func regularLayout(size: CGSize) -> some View {
        #if os(iOS)
        if UIDevice.current.userInterfaceIdiom == .phone {
            phoneRegularLayout(size: size)
        } else {
            iPadRegularLayout(size: size)
        }
        #else
        desktopRegularLayout(size: size)
        #endif
    }

    private func usesPortraitLayout(size: CGSize) -> Bool {
        #if os(iOS)
        return size.width < 600 || size.height > size.width
        #else
        return false
        #endif
    }

    private func singleColumnTrackHeader(width: CGFloat) -> some View {
        #if os(iOS)
        // 极光按钮 + 收藏 + 更多：三件 44pt 命中区 + 间距。
        let actionReserve = player.currentTrack == nil ? 0 : 132 + 3 * Theme.Spacing.small
        #else
        let actionReserve = player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
        #endif
        return HStack(spacing: 12) {
            #if os(iOS)
            portraitArtworkLink(size: 72, expanded: false)
            #else
            artworkView(size: 72, cornerRadius: 12)
            #endif
            NowPlayingTrackInfoRow(
                onOpenDestination: openTrackDestination,
                largeMetadata: true,
                usesPortraitHeaderSizing: true,
                movesMoreToDeviceRow: true,
                showsMoreBesideFavorite: true,
                metadataWidth: max(0, width - 72 - 12 - actionReserve),
                onAddToPlaylist: togglePlaylistPanel
            )
            .frame(maxWidth: .infinity)
        }
        .frame(width: width)
        .frame(minHeight: max(72, iPadMetadataHeight))
        .fixedSize(horizontal: false, vertical: true)
    }

    #if os(iOS)
    /// Shared vertical composition for iPad portrait and iPhone. The viewport
    /// reuses the landscape panels while the controls keep their own space.
    private func portraitLayout(size: CGSize) -> some View {
        portraitControlsAutoHide(portraitLayoutContent(size: size), showsArtwork: portraitShowsArtwork)
    }

    private var portraitShowsArtwork: Bool {
        !showsSingleColumnLyrics && iPadPanel == .lyrics && playlistTrack == nil
    }

    /// The playback controls float over the lyrics and fade out after 3s of
    /// inactivity while playing. Shared by iPhone portrait and landscape.
    private func portraitControlsAutoHide<Content: View>(_ content: Content, showsArtwork: Bool) -> some View {
        content
            .onPreferenceChange(PortraitControlsHeightKey.self) { height in
                if height > 0 { portraitControlsHeight = height }
            }
            // Rotation swaps the layout subtree; keep the remembered collapse
            // state and only restart the idle timer. Artwork mode always shows them.
            .onAppear {
                if showsArtwork { registerPortraitControlsActivity() } else { restartPortraitControlsIdleTimer() }
            }
            .onChange(of: player.showNowPlaying) { shown in
                if shown { registerPortraitControlsActivity() }
            }
            .onChange(of: iPadPanel) { _ in registerPortraitControlsActivity() }
            .onChange(of: isPhoneLandscape) { _ in restartPortraitControlsIdleTimer() }
            .onChange(of: playlistTrack?.id) { _ in registerPortraitControlsActivity() }
            .onChange(of: usesPortraitLyricsInterface) { usesLyrics in
                // A track change clears lyrics while the next ones load; keep
                // collapsed controls hidden then. Reveal only for a song without lyrics.
                if usesLyrics || player.lyrics == nil {
                    restartPortraitControlsIdleTimer()
                } else {
                    registerPortraitControlsActivity()
                }
            }
            .onChange(of: player.currentTrack?.id) { _ in restartPortraitControlsIdleTimer() }
            .onChange(of: player.isPlaying) { _ in registerPortraitControlsActivity() }
            .onChange(of: playerVoiceOverEnabled) { _ in registerPortraitControlsActivity() }
            .task(id: portraitControlsActivityGeneration) {
                guard !showsArtwork, player.isPlaying, usesPortraitLyricsInterface, !portraitControlsCollapsed,
                      !playerVoiceOverEnabled, !portraitControlsInteractionActive else { return }
                do { try await Task.sleep(for: .seconds(5)) }
                catch { return }
                guard !Task.isCancelled, usesPortraitLyricsInterface, scenePhase != .background else { return }
                setPortraitControlsVisible(false)
            }
    }

    private func portraitLayoutContent(size: CGSize) -> some View {
        let isNarrow = size.width < 600
        let inset: CGFloat = isNarrow ? 24 : min(72, size.width * 0.06)
        let width = max(0, min(size.width - inset * 2, 960))
        // The header and panels share the progress bar's width, as on Mac.
        let contentWidth = portraitControlsWidth(availableWidth: width)
        let showsFullControls = iPadPanel == .lyrics && playlistTrack == nil
        let showsArtwork = !showsSingleColumnLyrics && showsFullControls
        let lyricsVisible = !showsArtwork && portraitLyricsEntrancePresented
        // Lyrics, comments, queue and playlist are independent pages: the
        // artwork switches straight to a panel and back, never via the lyrics.
        let contentPage = currentContentPage
        let displayedPage = showsArtwork ? portraitPageBehindArtwork : contentPage
        let trackID = player.currentTrack?.id
        let lyricsPrepared = !showsFullControls || player.lyrics?.isEmpty != false
            || portraitPreparedLyricsTrackID == trackID
        return ZStack(alignment: .bottom) {
            // Keep the lyric viewport alive across artwork toggles. Recreating
            // its native text hosts during the transition stalls the first frames.
            VStack(spacing: isNarrow ? Theme.Spacing.small : Theme.Spacing.component) {
                singleColumnTrackHeader(width: contentWidth)
                .offset(y: showsArtwork && !reducePlayerMotion ? 40 : 0)
                .opacity(showsArtwork ? 0 : 1)
                .animation(PortraitPageMotion.header(presented: !showsArtwork, reduced: reducePlayerMotion),
                           value: showsArtwork)

                // Pages crossfade only while the panel is on screen; a page
                // chosen from the artwork is in place before the panel appears.
                playbackContentPanel(page: displayedPage,
                                     animated: !showsArtwork && !portraitArtworkWasShown,
                                     showsKTV: showsKTVLyrics)
                    .environment(\.nowPlayingLyricsPresented, !showsArtwork && scenePhase != .background)
                    .environment(\.nowPlayingLyricsInitialFocusPrepared, {
                        guard player.currentTrack?.id == trackID else { return }
                        portraitPreparedLyricsTrackID = trackID
                    })
                    .environment(\.nowPlayingLyricsInterface, usesPortraitLyricsInterface ? NowPlayingLyricsInterface(
                        isVisible: !portraitControlsCollapsed,
                        bottomOverlayHeight: portraitControlsHeight,
                        onVisibilityChange: { setPortraitControlsVisible($0) },
                        onInteraction: togglePortraitControlsFromTap
                    ) : nil)
                    // Apple Music keeps lyrics out from under the
                    // playback controls: while they show, the lyric
                    // viewport ends above them (rows fade out at its
                    // bottom edge) instead of running sharp underneath
                    // the progress bar and transport. Hiding the
                    // controls hands the full height back. KTV keeps
                    // its own geometry, where lyrics extend under the
                    // rail by design.
                    .padding(.bottom, lyricsControlsReserve)
                    .animation(portraitInterfaceAnimation(duration: 0.24),
                               value: portraitControlsCollapsed)
                    // As on Mac, lyrics, comments, queue and playlist panels
                    // start at the header's leading edge with no own gutter.
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .layoutPriority(-1)
                    .scaleEffect(!lyricsVisible && !reducePlayerMotion ? 0.90 : 1)
                    .animation(PortraitPageMotion.lyricsSpatial(reduced: reducePlayerMotion), value: lyricsVisible)
                    .opacity(lyricsVisible ? 1 : 0)
                    .animation(PortraitPageMotion.opacity(reduced: reducePlayerMotion), value: lyricsVisible)
            }
            .frame(width: contentWidth)
            .allowsHitTesting(!showsArtwork)
            .accessibilityHidden(showsArtwork)

            portraitArtworkContent(width: width)
                .offset(y: showsArtwork || reducePlayerMotion ? 0 : -300)
                .opacity(showsArtwork ? 1 : 0)
                .allowsHitTesting(showsArtwork)
                .accessibilityHidden(!showsArtwork)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(
                    duration: showsArtwork ? 0.22 : 0.24).delay(showsArtwork ? 0.07 : 0), value: showsArtwork)

            // One controls tree remains in place for both content presentations.
            Group {
                if showsFullControls {
                    portraitPlaybackControls(width: width, allowsArtwork: true)
                } else {
                    portraitUtilityBar(allowsArtwork: true)
                        .frame(width: portraitControlsWidth(availableWidth: width),
                               height: ControlMetrics(width: portraitControlsWidth(availableWidth: width)).utilityHeight)
                }
            }
            .background {
                GeometryReader { controls in
                    Color.clear.preference(key: PortraitControlsHeightKey.self, value: controls.size.height)
                }
            }
            .allowsHitTesting(!showsFullControls || !portraitControlsCollapsed)
            .accessibilityHidden(showsFullControls && portraitControlsCollapsed)

            // Annotation floaters (伴唱 / 罗马音 / 翻译) live above the
            // controls layer, raised clear of its frosted backdrop — as a
            // panel overlay they were drawn under the frost and the
            // gradient swallowed the lower buttons.
            if iPadPanel == .lyrics && playlistTrack == nil && !showsKTVLyrics {
                // The floaters belong to the lyrics layer: opening the
                // full-screen artwork page fades/slides them out with
                // it (they used to linger over the artwork), and they
                // spring back on return to the lyrics.
                let floatersHidden = portraitControlsCollapsed || showsArtwork
                if showTranslationMenu && !floatersHidden {
                    // AM: tapping anywhere outside the glass menu closes it.
                    Color.clear
                        .contentShape(Rectangle())
                        .onTapGesture { closeTranslationMenu() }
                        .accessibilityHidden(true)
                }
                // Translation circle, bottom-left above the progress
                // bar, mirroring the mic stack on the right.
                lyricsTranslationCircleButton
                    .padding(.leading, max(0, (width - contentWidth) / 2))
                    .padding(.bottom, portraitControlsHeight + 18)
                    .offset(x: showsArtwork && !reducePlayerMotion ? -56 : 0,
                            y: portraitControlsCollapsed ? 64 : 0)
                    .scaleEffect(floatersHidden ? 0.82 : 1)
                    .blur(radius: floatersHidden && !reducePlayerMotion ? 6 : 0)
                    .opacity(floatersHidden ? 0 : 1)
                    .allowsHitTesting(!floatersHidden)
                    .accessibilityHidden(floatersHidden)
                    .animation(portraitInterfaceAnimation(duration: 0.24,
                        delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    .animation(reducePlayerMotion ? nil
                        : .spring(response: 0.45, dampingFraction: 0.85), value: showsArtwork)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                    .zIndex(2)
                iPadLyricsAnnotationButtons
                    .padding(.trailing, max(0, (width - contentWidth) / 2))
                    .padding(.bottom, portraitControlsHeight + 18)
                    .offset(x: showsArtwork && !reducePlayerMotion ? 56 : 0,
                            y: portraitControlsCollapsed ? 64 : 0)
                    .scaleEffect(floatersHidden ? 0.82 : 1)
                    .blur(radius: floatersHidden && !reducePlayerMotion ? 6 : 0)
                    .opacity(floatersHidden ? 0 : 1)
                    .allowsHitTesting(!floatersHidden)
                    .accessibilityHidden(floatersHidden)
                    .animation(portraitInterfaceAnimation(duration: 0.24,
                        delay: portraitControlsCollapsed ? 0.10 : 0), value: portraitControlsCollapsed)
                    .animation(reducePlayerMotion ? nil
                        : .spring(response: 0.45, dampingFraction: 0.85), value: showsArtwork)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                    .zIndex(3)
            }
        }
        .frame(width: width)
        .background {
            portraitArtworkContent(width: width, measuresArtwork: true)
                .hidden()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .overlay {
            portraitSharedArtwork(expanded: showsArtwork, headerLeading: (width - contentWidth) / 2)
        }
        .coordinateSpace(name: "NowPlayingPortraitArtwork")
        .onPreferenceChange(PortraitArtworkFrameKey.self) { frame in
            guard frame.width > 0, frame.height > 0,
                  frame.minX.isFinite, frame.minY.isFinite,
                  frame.width.isFinite, frame.height.isFinite else { return }
            if abs(frame.minX - portraitArtworkPageFrame.minX) > 0.5
                || abs(frame.minY - portraitArtworkPageFrame.minY) > 0.5
                || abs(frame.width - portraitArtworkPageFrame.width) > 0.5
                || abs(frame.height - portraitArtworkPageFrame.height) > 0.5 {
                portraitArtworkPageFrame = frame
            }
        }
        .padding(.top, UIDevice.current.userInterfaceIdiom == .pad ? 64 : 34)
        .padding(.bottom, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .clipped()
        .onChange(of: contentPage) { page in
            if !showsArtwork { portraitPageBehindArtwork = page }
        }
        .onAppear { portraitArtworkWasShown = showsArtwork }
        .onChange(of: showsArtwork) { expanded in
            if expanded {
                vocalInteractionResetToken &+= 1
                showVocalCapsule = false
                showTranslationMenu = false
            }
            portraitArtworkWasShown = expanded
            registerPortraitControlsActivity()
            if !expanded { portraitPageBehindArtwork = contentPage }
            if expanded {
                portraitLyricsExitStartedAt = .now
                portraitLyricsEntrancePresented = false
                portraitLyricsEntranceStartedAt = nil
            } else {
                // Reversing an unfinished exit continues immediately.
                let reversesExit = portraitLyricsExitStartedAt.map {
                    $0.duration(to: .now) < .seconds(0.18)
                } ?? false
                portraitLyricsEntrancePresented = reversesExit || reducePlayerMotion
                portraitLyricsEntranceStartedAt = .now
            }
        }
        .task(id: showsArtwork) {
            guard showsArtwork, portraitPageBehindArtwork != .lyrics else { return }
            do { try await Task.sleep(for: .seconds(0.6)) } catch { return }
            guard showsArtwork else { return }
            portraitPageBehindArtwork = .lyrics
        }
        .task(id: PortraitLyricsEntranceID(expanded: showsArtwork, trackID: trackID, prepared: lyricsPrepared)) {
            guard !showsArtwork, !portraitLyricsEntrancePresented else { return }
            await Task.yield()
            let start = portraitLyricsEntranceStartedAt ?? .now
            let deadline = start.advanced(by: .seconds(reducePlayerMotion ? 0 : lyricsPrepared ? 0.07 : 0.35))
            do {
                let remaining = ContinuousClock.now.duration(to: deadline)
                if remaining > .zero { try await Task.sleep(for: remaining) }
                try Task.checkCancellation()
            } catch { return }
            portraitLyricsEntrancePresented = true
        }
        .accessibilityIdentifier("portraitNowPlaying")
    }

    /// Artwork occupies the space above metadata and the same playback controls.
    /// Its size follows the available height so small phones keep every control reachable.
    private func portraitArtworkContent(width: CGFloat, measuresArtwork: Bool = false) -> some View {
        GeometryReader { available in
            let controlsWidth = portraitControlsWidth(availableWidth: width)
            let metrics = ControlMetrics(width: controlsWidth)
            let controlsHeight = metrics.progressHeight + metrics.progressGap
                + metrics.transportHeight + metrics.transportGap
                + metrics.volumeHeight + metrics.utilityGap + metrics.utilityHeight
            let coverSize = max(0, min(width,
                available.size.height - controlsHeight - iPadMetadataHeight - 32))
            VStack(spacing: 0) {
                portraitArtworkLink(size: coverSize, expanded: true)
                    .background {
                        if measuresArtwork {
                            GeometryReader { geometry in
                                Color.clear.preference(key: PortraitArtworkFrameKey.self,
                                    value: geometry.frame(in: .named("NowPlayingPortraitArtwork")))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                NowPlayingTrackInfoRow(
                    onOpenDestination: openTrackDestination,
                    largeMetadata: true,
                    usesPortraitHeaderSizing: true,
                    movesMoreToDeviceRow: true,
                    showsMoreBesideFavorite: true,
                    metadataWidth: max(0, controlsWidth - portraitMetadataActionsWidth),
                    onAddToPlaylist: togglePlaylistPanel
                )
                .frame(width: controlsWidth, alignment: .leading)
                .frame(minHeight: iPadMetadataHeight)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 20)
                .padding(.bottom, 12)
                Color.clear.frame(height: controlsHeight)
                    .accessibilityHidden(true)
            }
            .frame(width: width, height: available.size.height)
        }
    }

    /// One overlay travels between the stationary artwork-page measurement and
    /// the 72pt song header; page details animate independently underneath it.
    @ViewBuilder
    private func portraitSharedArtwork(expanded: Bool, headerLeading: CGFloat) -> some View {
        if portraitArtworkPageFrame.width > 0 {
            let frame = expanded ? portraitArtworkPageFrame : CGRect(x: headerLeading, y: 0, width: 72, height: 72)
            let pausedInset = expanded && !player.isPlaying ? frame.width * (1 - 0.74) / 2 : 0
            let displayedFrame = frame.insetBy(dx: pausedInset, dy: pausedInset)
            let motionReady = motionCover.isReady(for: player.currentTrack)
            NowPlayingPortraitArtwork(image: artworkImage, artworkID: player.currentTrack?.album.picUrl,
                                      isArtworkPage: expanded, isPlaying: player.isPlaying)
                .frame(width: displayedFrame.width, height: displayedFrame.height)
                .position(x: displayedFrame.midX, y: displayedFrame.midY)
                .animation(PortraitPageMotion.artwork(reduced: reducePlayerMotion), value: expanded)
                .animation(reducePlayerMotion ? nil : PortraitPageMotion.smooth(duration: 0.48),
                           value: player.isPlaying)
                // The motion cover takes over the page; the still cover comes
                // back as it travels to the lyrics header.
                .opacity(expanded && motionReady ? 0 : 1)
                .animation(.easeInOut(duration: 0.35), value: expanded && motionReady)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
    }

    /// Tapping the header thumbnail morphs it into the full-screen
    /// artwork page and closes the lyrics; tapping the large artwork
    /// (or swiping down on it) morphs back. The shared-artwork overlay
    /// carries the cover between the two frames, so the switch is one
    /// continuous spring instead of a hard cut.
    @ViewBuilder
    private func portraitArtworkLink(size: CGFloat, expanded: Bool) -> some View {
        Button {
            withAnimation(PortraitPageMotion.artwork(reduced: reducePlayerMotion)) {
                showsSingleColumnLyrics = expanded
                if !expanded { iPadPanel = .lyrics; playlistTrack = nil }
            }
            registerPortraitControlsActivity()
        } label: {
            Color.clear
                .frame(width: size, height: size)
                .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .noFocusRing()
        .simultaneousGesture(
            DragGesture(minimumDistance: 24)
                .onEnded { value in
                    guard expanded, value.translation.height > 60 else { return }
                    withAnimation(PortraitPageMotion.artwork(reduced: reducePlayerMotion)) {
                        showsSingleColumnLyrics = true
                    }
                    registerPortraitControlsActivity()
                }
        )
        .accessibilityLabel(expanded ? "返回歌词" : "全屏显示专辑封面")
        .accessibilityIdentifier(expanded ? "portraitLargeArtwork" : "portraitSmallArtwork")
    }

    private var portraitMetadataActionsWidth: CGFloat {
        player.currentTrack == nil ? 0 : 88 + 2 * Theme.Spacing.small
    }

    private var usesPortraitLyricsInterface: Bool {
        // Landscape forces the lyrics panel without mutating iPadPanel /
        // playlistTrack, so its auto-hide and blank-tap toggle stay live
        // even when portrait left another panel selected (and even with
        // no lyrics to show).
        isPhoneLandscape
            || (iPadPanel == .lyrics && playlistTrack == nil && player.lyrics?.isEmpty == false)
    }

    /// Height the content panel yields to the floating playback
    /// controls. Lyrics stop above the controls while they show
    /// (Apple Music behaviour); once they collapse the lyrics take
    /// the full height again.
    private var lyricsControlsReserve: CGFloat {
        if usesPortraitLyricsInterface {
            return portraitControlsCollapsed || showsKTVLyrics ? 0 : portraitControlsHeight
        }
        return portraitControlsHeight
    }

    private func portraitControlsWidth(availableWidth: CGFloat) -> CGFloat {
        UIDevice.current.userInterfaceIdiom == .pad
            ? max(0, availableWidth) : max(0, min(availableWidth - 16, 420))
    }

    private func portraitPlaybackControls(width: CGFloat, allowsArtwork: Bool,
                                          metrics: ControlMetrics? = nil) -> some View {
        let controlsWidth = portraitControlsWidth(availableWidth: width)
        return playbackControls(width: controlsWidth, animated: true, metrics: metrics,
                                showsTransport: !showsKTVLyrics) {
            portraitUtilityBar(allowsArtwork: allowsArtwork)
        }
        // No backdrop slab behind the controls on any portrait page
        // (KTV, plain lyrics, full-screen artwork): the page
        // background is already one full-screen blurred picture, and
        // every material/gradient slab tried here — tinted or plain
        // ultraThinMaterial — read as a grey band with a hard top
        // edge against it. Controls float directly on the backdrop
        // and keep contrast from its darkening veil.
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}
        }
        .background {
            NowPlayingControlsTouchObserver(isEnabled: !portraitControlsCollapsed) { active in
                portraitControlsInteractionActive = active
            }
        }
        .onChange(of: portraitControlsInteractionActive) { _ in
            // Cancel the pending hide on touch-down; start a fresh idle interval
            // on release (including gesture cancellation), even after a long hold.
            registerPortraitControlsActivity()
        }
    }

    private func portraitControlLayer<Content: View>(
        offset: CGFloat, showDelay: Double, hideDelay: Double,
        @ViewBuilder content: () -> Content
    ) -> some View {
        content()
            .offset(y: portraitControlsCollapsed && !reducePlayerMotion ? offset : 0)
            .opacity(portraitControlsCollapsed ? 0 : 1)
            .animation(portraitInterfaceAnimation(duration: 0.24,
                delay: portraitControlsCollapsed ? hideDelay : showDelay), value: portraitControlsCollapsed)
    }

    private func portraitInterfaceAnimation(duration: Double, delay: Double = 0) -> Animation? {
        guard !reducePlayerMotion else { return nil }
        // Springy slide+fade for the playback bar: it settles with a hint
        // of overshoot instead of a flat timed fade, staggered per layer.
        return .spring(response: max(duration, 0.42), dampingFraction: 0.86).delay(delay)
    }

    private func registerPortraitControlsActivity() {
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = false
        }
    }

    /// Restarts the 3s idle interval without revealing collapsed controls.
    private func restartPortraitControlsIdleTimer() {
        portraitControlsActivityGeneration &+= 1
    }

    /// A tap on blank lyric space toggles the controls. Hiding by hand also
    /// works while paused; VoiceOver keeps them visible.
    private func togglePortraitControlsFromTap() {
        guard !portraitControlsCollapsed, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
              !portraitControlsInteractionActive else {
            registerPortraitControlsActivity()
            return
        }
        portraitControlsActivityGeneration &+= 1
        withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
            portraitControlsCollapsed = true
        }
    }

    private func setPortraitControlsVisible(_ visible: Bool) {
        if visible {
            registerPortraitControlsActivity()
        } else {
            guard player.isPlaying, usesPortraitLyricsInterface, !playerVoiceOverEnabled,
                  !portraitControlsCollapsed, !portraitControlsInteractionActive else { return }
            portraitControlsActivityGeneration &+= 1
            withAnimation(portraitInterfaceAnimation(duration: 0.34)) {
                portraitControlsCollapsed = true
            }
        }
    }

    private func portraitUtilityBar(allowsArtwork: Bool) -> some View {
        HStack(spacing: 0) {
            CurrentPlaybackDeviceButton()
                .layoutPriority(-1)
            Spacer(minLength: 12)
            HStack(spacing: Theme.Spacing.small) {
                // No selfie-sing shortcut here: it lives only in the …
                // menu. The cover stays attached to the bar so the menu
                // entry can present it.
                Color.clear.frame(width: 0, height: 0)
                    .fullScreenCover(isPresented: $showSelfieSing) {
                        SelfieSingView()
                            .environmentObject(player)
                    }
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                iPadPanelButton("list.bullet", label: "待播清单", selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                iPadPanelButton("quote.bubble", label: "歌词",
                                selected: iPadPanel == .lyrics && playlistTrack == nil
                                    && (!allowsArtwork || showsSingleColumnLyrics)) {
                    // Only the resident page layers animate. Do not propagate
                    // a layout animation into the lyric glyphs or volume slider.
                    var transaction = Transaction(animation: nil)
                    transaction.disablesAnimations = true
                    withTransaction(transaction) {
                        portraitControlsCollapsed = false
                    }
                    if allowsArtwork {
                        showsSingleColumnLyrics = iPadPanel == .lyrics && playlistTrack == nil
                            ? !showsSingleColumnLyrics : true
                    }
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
                .accessibilityValue(iPadPanel == .lyrics && playlistTrack == nil
                    && (!allowsArtwork || showsSingleColumnLyrics) ? "已显示" : "已收起")
                .accessibilityHint(allowsArtwork ? "切换歌词与大封面" : "显示歌词")
                .accessibilityIdentifier("portraitLyricsToggle")
            }
            .fixedSize(horizontal: true, vertical: false)
        }
    }

    #endif

    private var currentContentPage: NowPlayingContentPage {
        if let playlistTrack { return .playlist(playlistTrack) }
        switch iPadPanel {
        case .lyrics: return .lyrics
        case .queue: return .queue
        case .comments: return .comments
        }
    }

    private var playbackContentPanel: some View {
        playbackContentPanel(page: currentContentPage, animated: true)
    }

    /// Shows exactly one page. Only the outgoing and incoming pages take part
    /// in a switch; nothing else is mounted underneath.
    private func playbackContentPanel(page: NowPlayingContentPage, animated: Bool,
                                      showsKTV: Bool? = nil) -> some View {
        ZStack {
            switch page {
            case .playlist(let track):
                NowPlayingAddToPlaylistColumn(track: track) { playlistTrack = nil }
                    .id(track.id)
                    .transition(.opacity)
            case .comments:
                if let track = player.currentTrack, let comments = iPadComments,
                   comments.trackID == track.id {
                    SongCommentsColumn(track: track, model: comments)
                        .id(track.id)
                        .transition(.opacity)
                }
            case .queue:
                IOSInlinePlaybackQueueView()
                    .transition(.opacity)
            case .lyrics:
                lyricsPanelContent(showsKTV: showsKTV)
                    .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(animated ? .easeInOut(duration: 0.24) : nil, value: page)
    }

    @ViewBuilder
    private func lyricsPanelContent(showsKTV: Bool? = nil) -> some View {
        #if os(iOS)
        let ktvDisplay = showsKTV ?? isKTVLyrics
        #else
        let ktvDisplay = false
        #endif
        if hasLyricsColumn || player.lyrics?.isInstrumental == true {
            lyricsColumn(showsKTV: ktvDisplay)
                // KTV on/off crossfades like the system player.
                .animation(reducePlayerMotion ? nil
                           : .spring(response: 0.55, dampingFraction: 0.88),
                           value: ktvDisplay)
        } else {
            VStack(spacing: Theme.Spacing.control) {
                Image(systemName: "quote.bubble")
                    .font(.system(size: 32, weight: .light))
                Text("暂无歌词")
                    .font(.subheadline)
            }
            .foregroundStyle(.white.opacity(0.5))
        }
    }

    private func iPadRegularLayout(size: CGSize) -> some View {
        #if os(macOS)
        let allowsHidingVolume = true
        #else
        let allowsHidingVolume = false
        #endif
        // Cover, controls and gaps are solved together so tall viewports
        // scale and center the column instead of leaving a hole above the footer.
        let plan = NowPlayingSplitColumnPlan(size: size, metadataHeight: iPadMetadataHeight,
                                             allowsHidingVolume: allowsHidingVolume)
        let layout = plan.geometry
        let footerHeight = plan.footerHeight
        return HStack(spacing: 0) {
            playbackControlColumn(plan: plan, columnWidth: layout.halfWidth,
                                  onAddToPlaylist: togglePlaylistPanel)
                .frame(height: layout.contentHeight, alignment: .top)
            VStack(spacing: Theme.Spacing.small) {
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                HStack {
                    Spacer(minLength: 0)
                    splitLyricsAnnotationButtons
                }
                .frame(height: footerHeight, alignment: .bottom)
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("splitPlayerRightFooter")
            }
            .frame(width: layout.panelWidth, height: layout.contentHeight)
            .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: layout.contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    #if os(iOS)
    /// iPhone landscape, AM-style: dynamic artwork and title/artist on the
    /// left; forced lyrics with only previous / play-pause / next on the
    /// right, auto-hiding after inactivity like portrait.
    private func phoneRegularLayout(size: CGSize) -> some View {
        // Same split rules as iPad and Mac: the halves meet at the centered
        // handle, and the cover keeps equal margins on both sides.
        let metadataSpacing: CGFloat = 14
        func geometry(reserving reserved: CGFloat) -> NowPlayingSplitGeometry {
            NowPlayingSplitGeometry(size: size, reservedLeftHeight: reserved,
                                    handleWidth: NowPlayingPresentationMetrics.indicatorWidth,
                                    handleToContentSpacing: 16,
                                    preferredHorizontalInset: 20)
        }
        // Content height does not depend on the reserved height.
        let contentHeight = geometry(reserving: 0).contentHeight
        // Landscape height is scarce; size the controls by height so the
        // lyrics keep a usable band while the controls are showing.
        let metrics = ControlMetrics(scale: min(1, max(0.72, contentHeight * 0.62 / 280)))
        // Keep the build-250 left-column geometry: the song row's centre
        // line and the cover size are unchanged by the three-key right
        // column. A taller row may reach into the bottom inset rather
        // than shrink the cover.
        let rowBottomInset = max(-geometry(reserving: 0).verticalInset,
                                 (metrics.utilityHeight - iPadMetadataHeight) / 2)
        let rowHeight = iPadMetadataHeight + metadataSpacing + rowBottomInset
        let layout = geometry(reserving: rowHeight)
        let leftWidth = layout.halfWidth
        let rightWidth = layout.panelWidth
        let coverSize = max(0, min(layout.playerWidth, contentHeight - rowHeight))
        let content = HStack(spacing: 0) {
            VStack(spacing: 0) {
                // AM landscape: dynamic artwork loads into the same left
                // square (song row below, three keys right). KTV style
                // presents the same way here — plain lyrics, no MV card —
                // while the MV keeps loading for the portrait return.
                // Still cover stays underneath until the video's first
                // frame; pause shrinks both.
                ZStack {
                    artworkView(size: coverSize, swipesTracks: true)
                    if let cover = motionCover.cover,
                       motionCover.isFor(player.currentTrack) {
                        LoopingVideo(
                            url: cover.url,
                            playing: player.isPlaying && player.showNowPlaying
                                && scenePhase != .background,
                            onReady: { motionCover.markReady(cover) },
                            onFailure: { Task { @MainActor in
                                motionCover.advanceCandidate() } })
                            .frame(width: coverSize, height: coverSize)
                            .clipShape(RoundedRectangle(
                                cornerRadius: min(18, max(6, coverSize * 18 / 340)),
                                style: .continuous))
                            .scaleEffect(player.isPlaying ? 1 : 0.95)
                            .animation(AppAnimation.bouncy, value: player.isPlaying)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                            .id(cover.url)
                            .transition(.opacity)
                    }
                }
                .accessibilityIdentifier("landscapePlayerArtwork")
                .frame(width: coverSize, height: coverSize)
                Spacer(minLength: metadataSpacing)
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true, showsActions: false,
                                       onAddToPlaylist: togglePlaylistPanel)
                    .frame(width: coverSize, height: iPadMetadataHeight)
                    .offset(y: -rowBottomInset)
            }
            .frame(width: leftWidth, height: contentHeight)

            landscapeLyricsColumn(width: rightWidth, metrics: metrics)
                .frame(width: rightWidth, height: contentHeight)
                .padding(.trailing, layout.horizontalInset)
        }
        .frame(width: size.width, height: contentHeight, alignment: .top)
        .padding(.top, layout.top)
        .padding(.bottom, layout.verticalInset)
        .frame(width: size.width, height: size.height, alignment: .top)
        .background {
            // All blank page space, including the margins and safe-area
            // edges, toggles the controls like blank lyric space. The
            // artwork, buttons and lyric lines keep their own taps.
            Color.clear
                .contentShape(Rectangle())
                .onTapGesture { togglePortraitControlsFromTap() }
                .ignoresSafeArea()
                .accessibilityHidden(true)
        }
        .accessibilityIdentifier("landscapeNowPlaying")
        return portraitControlsAutoHide(content, showsArtwork: false)
    }

    /// iPhone landscape, AM-style: the lyrics panel is forced (iPadPanel /
    /// playlistTrack are never mutated, so portrait restores its panel)
    /// and the only controls are previous / play-pause / next — no
    /// scrubber, volume, shuffle/repeat, utility bar, translation or
    /// sing-along floaters. portraitControlsAutoHide collapses the keys.
    private func landscapeLyricsColumn(width: CGFloat, metrics: ControlMetrics) -> some View {
        let controlsWidth = width
        return ZStack(alignment: .bottom) {
            playbackContentPanel(page: .lyrics, animated: true, showsKTV: false)
                .environment(\.nowPlayingLyricsInterface, NowPlayingLyricsInterface(
                    isVisible: !portraitControlsCollapsed,
                    bottomOverlayHeight: metrics.transportHeight,
                    onVisibilityChange: { setPortraitControlsVisible($0) },
                    onInteraction: togglePortraitControlsFromTap
                ))
                .padding(.bottom, portraitControlsCollapsed ? 0 : metrics.transportHeight)
                .animation(portraitInterfaceAnimation(duration: 0.24),
                           value: portraitControlsCollapsed)
                .environment(\.nowPlayingFlushPanelEdges, true)

            landscapeTransportControls(width: controlsWidth, metrics: metrics)
                .background {
                    GeometryReader { controls in
                        Color.clear.preference(key: PortraitControlsHeightKey.self,
                                               value: controls.size.height)
                    }
                }
                .allowsHitTesting(!portraitControlsCollapsed)
                .accessibilityHidden(portraitControlsCollapsed)
        }
    }

    /// The landscape three keys on MelismaControls, same glyph sizes and
    /// loading/FM semantics as PlayerTransportControls: previous is
    /// disabled in FM, play/pause gives way to a spinner while loading.
    private func landscapeTransportControls(width: CGFloat, metrics: ControlMetrics) -> some View {
        let glyphScale = min(1, width / 280)
        let config = MelismaControls.ControlConfiguration.cheMusic(
            hitSize: min(width / 3, metrics.transportHeight),
            playSymbolSize: 38 * glyphScale,
            skipSymbolSize: 52 * glyphScale)
        return HStack(spacing: 0) {
            MelismaControls.SkipButton(direction: .previous,
                                       isEnabled: !player.isFMMode,
                                       configuration: config) {
                registerPortraitControlsActivity()
                player.previous()
            }
            .frame(maxWidth: .infinity)
            .frame(height: metrics.transportHeight)
            ZStack {
                MelismaControls.PlayPauseButton(isPlaying: player.isPlaying,
                                                configuration: config) {
                    registerPortraitControlsActivity()
                    player.togglePlayPause()
                }
                .opacity(player.showsPlaybackLoading ? 0 : 1)
                if player.showsPlaybackLoading {
                    ProgressView().tint(.white)
                }
            }
            .frame(maxWidth: .infinity)
            .frame(height: metrics.transportHeight)
            .accessibilityIdentifier("landscapePlayPauseButton")
            MelismaControls.SkipButton(direction: .next,
                                       configuration: config) {
                registerPortraitControlsActivity()
                player.next()
            }
            .frame(maxWidth: .infinity)
            .frame(height: metrics.transportHeight)
        }
        .frame(width: width)
        .offset(y: portraitControlsCollapsed && !reducePlayerMotion ? 64 : 0)
        .opacity(portraitControlsCollapsed ? 0 : 1)
        .animation(portraitInterfaceAnimation(duration: 0.24),
                   value: portraitControlsCollapsed)
        // Taps on the keys must not fall through to the blank-space toggle,
        // and touching them cancels the pending auto-hide (as in portrait).
        .background {
            Color.clear.contentShape(Rectangle()).onTapGesture {}
        }
        .background {
            NowPlayingControlsTouchObserver(isEnabled: !portraitControlsCollapsed) { active in
                portraitControlsInteractionActive = active
            }
        }
        .onChange(of: portraitControlsInteractionActive) { _ in
            registerPortraitControlsActivity()
        }
    }
    #endif

    private func lyricsPanelSelected(singleColumn: Bool) -> Bool {
        #if os(macOS)
        return iPadPanel == .lyrics && playlistTrack == nil
            && (!singleColumn || showLyricsOnMobile)
        #else
        return iPadPanel == .lyrics && playlistTrack == nil
        #endif
    }

    private func playbackPanelButtons(singleColumn: Bool = false) -> some View {
        HStack(spacing: Theme.Spacing.small) {
                iPadPanelButton("text.bubble", label: "歌曲评论", selected: iPadPanel == .comments && playlistTrack == nil) {
                    if let track = player.currentTrack, iPadComments?.trackID != track.id {
                        iPadComments = SongCommentsStore(track: track)
                    }
                    iPadPanel = iPadPanel == .comments && playlistTrack == nil ? .lyrics : .comments
                    playlistTrack = nil
                }
                .disabled(player.currentTrack == nil)
                iPadPanelButton("list.bullet", label: "播放队列", selected: iPadPanel == .queue && playlistTrack == nil) {
                    iPadPanel = iPadPanel == .queue && playlistTrack == nil ? .lyrics : .queue
                    playlistTrack = nil
                }
                iPadPanelButton("quote.bubble", label: "歌词", selected: lyricsPanelSelected(singleColumn: singleColumn)) {
                    #if os(macOS)
                    // A second tap returns the single-column player to its large artwork.
                    showLyricsOnMobile = singleColumn ? !lyricsPanelSelected(singleColumn: true) : true
                    #else
                    showLyricsOnMobile = true
                    #endif
                    playlistTrack = nil
                    iPadPanel = .lyrics
                }
        }
    }

    private var splitLyricsAnnotationButtons: some View {
        HStack(spacing: Theme.Spacing.small) {
            if iPadPanel == .lyrics && playlistTrack == nil {
                lyricsAnnotationButtonContents
            }
        }
        .frame(height: 44)
        .accessibilityIdentifier("splitLyricsAnnotationControls")
    }

    private func togglePlaylistPanel() {
        playlistTrack = playlistTrack == nil ? player.currentTrack : nil
    }

    private var iPadLyricsAnnotationButtons: some View {
        VStack(spacing: Theme.Spacing.small) {
            #if os(iOS)
            // 伴唱 entry floating with the annotation buttons: tap the mic
            // and the AM vocal capsule springs out above it; same state as
            // the … menu's 降低人声. KTV already carries its own capsule.
            if hasLyricsVocal {
                // AM Sing: single tap toggles the capsule, long press
                // enlarges it for adjustment (LyricsVocalControl).
                LyricsVocalControl(isOpen: $showVocalCapsule,
                                   resetToken: vocalInteractionResetToken,
                                   isSingingActive: player.vocalLevel < 0.999,
                                   onAdjustingChange: { adjusting in
                                       portraitControlsInteractionActive = adjusting
                                       if !adjusting { registerPortraitControlsActivity() }
                                   }) {
                    showTranslationMenu = false
                    registerPortraitControlsActivity()
                }
                .environmentObject(player)
            }
            #endif
            // Translation lives in its own bottom-left circle, as in
            // Apple Music; the right stack keeps mic and romaji.
            if hasLyricsRomaji {
                iPadPanelButton("", label: "罗马音",
                                selected: settings.lyricsAnnotation == .romaji,
                                customIcon: Image("LyricsRomaji").renderingMode(.template)) {
                    settings.lyricsAnnotation = settings.lyricsAnnotation == .romaji ? .off : .romaji
                }
                .accessibilityValue(settings.lyricsAnnotation == .romaji ? "已显示" : "已隐藏")
                .accessibilityHint("切换罗马音的显示")
                .accessibilityIdentifier("iPadLyricsRomajiButton")
            }
        }
        #if os(iOS)
        .onChange(of: portraitControlsCollapsed) { collapsed in
            if collapsed {
                vocalInteractionResetToken &+= 1
                showTranslationMenu = false
            }
            if collapsed, showVocalCapsule {
                withAnimation(reducePlayerMotion ? nil
                    : .spring(response: 0.38, dampingFraction: 0.85)) {
                    showVocalCapsule = false
                }
            }
        }
        #endif
    }

    #if os(iOS)
    /// KTV's right-hand rail: transport buttons stacked vertically over
    /// the vocal capsule, clear of the lyrics, progress bar and the
    /// bottom utility bar.
    /// How far the rail sinks when the bottom controls hide, so its
    /// effective bottom lands 28pt above the panel bottom; each item
    /// animates this with its own stagger delay.
    private var ktvRailSinkOffset: CGFloat {
        portraitControlsCollapsed ? max(0, portraitControlsHeight - 18) : 0
    }

    private var ktvRightRail: some View {
        // Natural height 290 (3×52 discs + 104 capsule + 3×10 gaps);
        // the KTV layout scales this down when space under the MV is
        // tight so the top disc never touches the card.
        VStack(spacing: 10) {
            ktvRailButton(direction: .previous,
                          disabled: player.isFMMode, action: player.previous)
                .modifier(KTVRailEntrance(index: 0, shown: ktvRailShown,
                                          reduced: reducePlayerMotion,
                                          sinkOffset: ktvRailSinkOffset))
            ktvPlayPauseButton
                .modifier(KTVRailEntrance(index: 1, shown: ktvRailShown,
                                          reduced: reducePlayerMotion,
                                          sinkOffset: ktvRailSinkOffset))
            ktvRailButton(direction: .next,
                          action: player.next)
                .modifier(KTVRailEntrance(index: 2, shown: ktvRailShown,
                                          reduced: reducePlayerMotion,
                                          sinkOffset: ktvRailSinkOffset))
            VocalLevelCapsule(height: 104)
                .environmentObject(player)
                .modifier(KTVRailEntrance(index: 3, shown: ktvRailShown,
                                          reduced: reducePlayerMotion,
                                          sinkOffset: ktvRailSinkOffset))
        }
        .onAppear {
            // Entering KTV: the rail slides in from the right, staggered.
            ktvRailShown = false
            withAnimation(reducePlayerMotion ? nil
                : .spring(response: 0.5, dampingFraction: 0.82)) {
                ktvRailShown = true
            }
        }
        .onDisappear { ktvRailShown = false }
    }

    /// KTV rail transport on MelismaControls: the skip buttons run
    /// the library's three-arrow relay and the play/pause button its
    /// symbol morph, over the same frosted disc as before.
    private var ktvMelismaConfig: MelismaControls.ControlConfiguration {
        .cheMusic(hitSize: 52, playSymbolSize: 30, skipSymbolSize: 46)
    }

    private func ktvRailButton(direction: MelismaControls.SkipDirection,
                               disabled: Bool = false,
                               action: @escaping () -> Void) -> some View {
        MelismaControls.SkipButton(direction: direction,
                                   isEnabled: !disabled,
                                   configuration: ktvMelismaConfig,
                                   action: action)
            .frame(width: 52, height: 52)
            .background(.white.opacity(0.14), in: Circle())
    }

    private var ktvPlayPauseButton: some View {
        ZStack {
            MelismaControls.PlayPauseButton(isPlaying: player.isPlaying,
                                            configuration: ktvMelismaConfig,
                                            action: player.togglePlayPause)
                .opacity(player.showsPlaybackLoading ? 0 : 1)
            if player.showsPlaybackLoading {
                ProgressView().tint(.white)
            }
        }
        .frame(width: 52, height: 52)
        .background(.white.opacity(0.14), in: Circle())
        .accessibilityIdentifier("ktvPlayPauseButton")
    }
    #endif

    @ViewBuilder
    private var lyricsAnnotationButtonContents: some View {
        if hasLyricsRomaji {
            iPadPanelButton("", label: "罗马音",
                            selected: settings.lyricsAnnotation == .romaji,
                            customIcon: Image("LyricsRomaji").renderingMode(.template)) {
                settings.lyricsAnnotation = settings.lyricsAnnotation == .romaji ? .off : .romaji
            }
            .accessibilityValue(settings.lyricsAnnotation == .romaji ? "已显示" : "已隐藏")
            .accessibilityHint("切换罗马音的显示")
            .accessibilityIdentifier("iPadLyricsRomajiButton")
        }
        if hasLyricsTranslation {
            Button {
                showTranslationMenu = true
            } label: {
                AMTranslationGlyph(ink: .white.opacity(settings.showLyricsTranslation ? 1 : 0.72))
                    .frame(width: 26, height: 24)
                    .frame(width: 44, height: 44)
                    .background {
                        // 单层原生液态玻璃（iOS 26 原生 glassEffect、旧系统
                        // LegacyGlassSurface 回退），不再自绘半透明白底；
                        // 开/关状态由字形不透明度区分。
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(.clear)
                            .padding(3)
                            .compatGlass(in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                    }
                    .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel("歌词翻译")
            .accessibilityValue(settings.showLyricsTranslation ? "已显示" : "已隐藏")
            .accessibilityHint("切换歌词翻译的显示")
            .accessibilityIdentifier("iPadLyricsTranslationButton")
        }
    }

    /// Apple Music's translation control: the bottom-left A/文 circle
    /// morphs into the secondary glass menu (anchored bottom-left,
    /// growing up and right, circle gone while open) and shrinks back
    /// on close. Choosing a row toggles pronunciation/translation and
    /// MelismaKit's contentToggle reflow animates the lyric rows.
    /// Hidden when the song has no translation.
    @ViewBuilder
    private var lyricsTranslationCircleButton: some View {
        if hasLyricsTranslation || hasLyricsRomaji {
            AMTranslationControl(
                isMenuOpen: $showTranslationMenu,
                hasTranslation: hasLyricsTranslation,
                translationOn: settings.showLyricsTranslation,
                hasPronunciation: hasLyricsRomaji,
                pronunciationOn: settings.lyricsAnnotation == .romaji,
                onTogglePronunciation: {
                    settings.lyricsAnnotation =
                        settings.lyricsAnnotation == .romaji ? .off : .romaji
                },
                onToggleTranslation: { settings.showLyricsTranslation.toggle() },
                onInteraction: { registerPortraitControlsActivity() })
        }
    }

    private func closeTranslationMenu() {
        withAnimation(reducePlayerMotion ? nil
            : .spring(response: 0.36, dampingFraction: 0.86)) {
            showTranslationMenu = false
        }
        registerPortraitControlsActivity()
    }

    #if os(iOS)
    /// AM's "no empty button" rule for Sing: only with a real track and
    /// non-instrumental lyrics, and never in KTV (its rail has a capsule).
    private var hasLyricsVocal: Bool {
        !isKTVLyrics && player.currentTrack != nil
            && player.lyrics?.isEmpty == false
            && player.lyrics?.isInstrumental != true
    }
    #endif

    private var hasLyricsRomaji: Bool {
        // Annotations may exist only on the synchronized timeline
        // (TTML/AMLL feeds), not on the display lines; checking the
        // display lines alone hid the toggles while the annotations
        // themselves rendered.
        if player.lyrics?.lines.contains(where: {
            !($0.romaji ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) == true { return true }
        return player.lyrics?.synchronizedLines.contains {
            !($0.romanization ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !$0.romanizationSyllables.isEmpty
        } == true
    }

    private var hasLyricsTranslation: Bool {
        if player.lyrics?.lines.contains(where: {
            !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }) == true { return true }
        return player.lyrics?.synchronizedLines.contains {
            !($0.translation ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                || !($0.backgroundVocal?.translation ?? "")
                    .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        } == true
    }

    private func iPadPanelButton(_ icon: String, label: String, selected: Bool,
                                 customIcon: Image? = nil,
                                 action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Group {
                if let customIcon {
                    customIcon.resizable()
                        .scaledToFit()
                        .frame(width: 28, height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 20, weight: .medium))
                }
            }
                .foregroundStyle(.white.opacity(selected ? 1 : 0.65))
                .frame(width: 44, height: 44)
                .background {
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(.white.opacity(selected ? 0.16 : 0))
                        .padding(3)
                }
                .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .animation(reducePlayerMotion ? nil : .easeInOut(duration: 0.2), value: selected)
        .accessibilityLabel(label)
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }

    private func playbackControlColumn(plan: NowPlayingSplitColumnPlan, columnWidth: CGFloat,
                                       onAddToPlaylist: (() -> Void)? = nil) -> some View {
        let controlsWidth = plan.controlsWidth
        let trackHeight = 7 * min(1.1, plan.scale)
        return VStack(spacing: 0) {
            Color.clear.frame(height: plan.topPadding)
            artworkView(size: plan.coverSize, swipesTracks: true)
                .accessibilityIdentifier("splitPlayerArtwork")
                .padding(.bottom, plan.artworkGap)
            VStack(spacing: 0) {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, movesMoreToDeviceRow: true,
                                       showsMoreBesideFavorite: true,
                                       metadataScale: plan.scale * iPadMetadataHeight
                                           / NowPlayingSplitColumnPlan.baseMetadataHeight,
                                       onAddToPlaylist: onAddToPlaylist)
                    .frame(height: plan.metadataHeight)
                    .padding(.bottom, plan.metadataGap)
                NowPlayingScrubber(showsRemainingTime: true, rowHeight: plan.progressHeight,
                                   trackHeight: trackHeight,
                                   qualityGlowColor: colors.accent)
                    .padding(.bottom, plan.progressGap)
                PlayerTransportControls(width: controlsWidth, height: plan.transportHeight,
                                        maxGlyphScale: plan.scale)
                if plan.showsVolume {
                    volumeControl(rowHeight: plan.volumeHeight, trackHeight: trackHeight)
                        .padding(.top, plan.transportGap)
                }
            }
            .fixedSize(horizontal: false, vertical: true)
            .frame(width: controlsWidth)
            Spacer(minLength: NowPlayingSplitColumnPlan.minimumFooterGap)
            HStack {
                CurrentPlaybackDeviceButton()
                    .layoutPriority(-1)
                Spacer(minLength: 0)
                playbackPanelButtons()
            }
            .frame(width: controlsWidth, height: 44)
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("splitPlayerLeftFooter")
        }
        .frame(width: columnWidth)
    }

    private func volumeControl(rowHeight: CGFloat,
                               trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight,
                               controlsVisible: Bool = true) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            Image(systemName: "speaker.fill").font(.system(size: 13))
            #if os(iOS) && !targetEnvironment(simulator)
            IOSSystemVolumeSlider(trackHeight: trackHeight, showsLevelIcon: true, controlsVisible: controlsVisible).frame(height: rowHeight)
            #else
            // The simulator has no system volume route (MPVolumeView shows
            // "No Volume Available"), so drive the in-app gain there instead.
            PlayerSlider(fraction: Double(player.volume), trackHeight: trackHeight,
                         onChanged: { player.volume = Float($0) },
                         onEnded: { player.volume = Float($0) })
                .frame(height: rowHeight)
            PlayerVolumeIcon(volume: Double(player.volume))
            #endif
        }
        .foregroundStyle(.white.opacity(0.6))
        .frame(height: rowHeight)
    }

    private func desktopRegularLayout(size: CGSize) -> some View {
        iPadRegularLayout(size: size)
    }

    private func compactLayout(size: CGSize) -> some View {
        let width = max(0, min(size.width - 64, 420))
        let artworkDim = max(0, min(width, size.height - 420))
        let metrics = ControlMetrics(width: width)
        let showsContentPanel = showLyricsOnMobile || playlistTrack != nil || iPadPanel != .lyrics
        return VStack(spacing: Theme.Spacing.small) {
            if showsContentPanel {
                singleColumnTrackHeader(width: width)
                playbackContentPanel
                    .environment(\.nowPlayingFlushPanelEdges, true)
                    .frame(maxHeight: .infinity)
            } else {
                artworkView(size: artworkDim)
                    .frame(maxHeight: .infinity)
            }
            if !showsContentPanel {
                NowPlayingTrackInfoRow(onOpenDestination: openTrackDestination,
                                       largeMetadata: true, usesPortraitHeaderSizing: true,
                                       movesMoreToDeviceRow: true, showsMoreBesideFavorite: true,
                                       onAddToPlaylist: togglePlaylistPanel)
            }
            NowPlayingScrubber(showsRemainingTime: true, rowHeight: metrics.progressHeight,
                               trackHeight: metrics.trackHeight,
                               qualityGlowColor: colors.accent)
                .frame(width: width)
            PlayerTransportControls(width: width)
            volumeControl(rowHeight: metrics.volumeHeight, trackHeight: metrics.trackHeight)
            HStack {
                CurrentPlaybackDeviceButton(showsName: false)
                Spacer()
                playbackPanelButtons(singleColumn: true)
            }
        }
        .frame(width: width)
        .padding(.top, 34)
        .padding(.bottom, 16)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Views

    private func artworkView(size: CGFloat, cornerRadius: CGFloat? = nil,
                             swipesTracks: Bool = false) -> some View {
        Group {
            #if os(iOS)
            if swipesTracks, player.currentTrack != nil {
                swipeableArtwork(size: size, cornerRadius: cornerRadius)
            } else {
                tappableArtwork(size: size, cornerRadius: cornerRadius)
            }
            #else
            tappableArtwork(size: size, cornerRadius: cornerRadius)
            #endif
        }
    }

    #if os(iOS)
    /// Landscape artwork: swipe left/right to skip, tap to open the album.
    private func swipeableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        let album = player.currentTrack?.album
        let opensAlbum = album.map { $0.id != 0 && !$0.name.isEmpty } ?? false
        let canGoPrevious = PlaybackAdvancePlan.previousIndex(
            queueCount: player.activeQueue.count, currentIndex: player.currentIndex,
            isFM: player.isFMMode, repeatMode: player.repeatMode) != nil
        return NowPlayingArtworkSwipe(
            cardWidth: size,
            canGoPrevious: canGoPrevious,
            onOpen: opensAlbum ? { if let id = album?.id { openTrackDestination(.album(id)) } } : nil,
            onPrevious: { player.previous() },
            onNext: { player.next() }
        ) {
            artworkSurface(size: size, cornerRadius: cornerRadius)
        }
        .accessibilityLabel(opensAlbum ? "打开专辑：\(album?.name ?? "")" : "专辑封面")
        .accessibilityHint("左右滑动切换上一首或下一首")
    }
    #endif

    @ViewBuilder
    private func tappableArtwork(size: CGFloat, cornerRadius: CGFloat?) -> some View {
        Group {
            if let album = player.currentTrack?.album, album.id != 0, !album.name.isEmpty {
                Button {
                    openTrackDestination(.album(album.id))
                } label: {
                    artworkSurface(size: size, cornerRadius: cornerRadius)
                }
                .buttonStyle(.plain)
                .noFocusRing()
                .accessibilityLabel("打开专辑：\(album.name)")
            } else {
                artworkSurface(size: size, cornerRadius: cornerRadius)
            }
        }
    }

    private func artworkSurface(size: CGFloat, cornerRadius: CGFloat? = nil) -> some View {
        ZStack {
            Rectangle()
                .fill(.white.opacity(0.06))
                .overlay(
                    Image(systemName: "music.note")
                        .font(.system(size: 48, weight: .light))
                        .foregroundStyle(.white.opacity(0.3))
                )
            if let artworkImage {
                // Track-change morph: the incoming cover springs in from a
                // slightly larger, softer state while the outgoing one
                // shrinks and fades, so a skip reads as one cover morphing
                // into the next instead of a hard swap.
                Image(platformImage: artworkImage)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
                    .id(player.currentTrack?.album.picUrl ?? "no-artwork")
                    .transition(.asymmetric(
                        insertion: .scale(scale: 1.07).combined(with: .opacity),
                        removal: .scale(scale: 0.94).combined(with: .opacity)))
            }
        }
        .modifier(PlayerArtworkFrame(size: size, style: .detail, cornerRadius: cornerRadius))
        .shadow(color: .black.opacity(0.45), radius: 36, y: 18)
        .animation(reducePlayerMotion ? nil
                   : .spring(response: 0.55, dampingFraction: 0.82),
                   value: player.currentTrack?.album.picUrl)
        .animation(.easeIn(duration: 0.25), value: artworkImage != nil)
        .scaleEffect(player.isPlaying ? 1 : 0.95)
        .animation(AppAnimation.bouncy, value: player.isPlaying)
    }

    // MARK: - Lyrics column

    @ViewBuilder
    private func lyricsColumn(showsKTV: Bool) -> some View {
        if let lyrics = player.lyrics, !lyrics.isEmpty {
            #if os(iOS)
            if showsKTV {
                // KTV style: the MV / motion cover is the big picture in
                // the middle (the song name lives only over it, in the
                // page header), lyrics sit below it, and the transport
                // buttons move to a right-hand rail above the vocal
                // capsule. The lyric band ends above the bottom controls
                // and the rail clears the utility bar, so nothing overlaps.
                GeometryReader { panel in
                    // Deterministic layout in ONE coordinate space:
                    // the MV card, lyric viewport and right rail are
                    // all derived from the panel size here — no
                    // measured global frames, no offsets. Relations:
                    //   mvTop = 12
                    //   mvHeight = (panel.width + 32) * 9/16
                    //              (x1.28 while controls collapsed,
                    //               capped so lyrics keep >= 150)
                    //   lyricsTop = mvTop + mvHeight + 16
                    //   lyricsBottom = panel.height - bottomReserve
                    //     bottomReserve = controlsHeight + 14 shown,
                    //                     20 collapsed
                    //   railBottom = controlsHeight + 10 shown,
                    //                28 collapsed (sinks with them)
                    //   rail scaled so railTop >= lyricsTop always.
                    // The card is 32pt wider than the panel (16pt
                    // screen margins) and centred, overflowing the
                    // panel's side margins symmetrically.
                    let mvTop: CGFloat = 12
                    let gap: CGFloat = 16
                    let bottomReserve = portraitControlsCollapsed
                        ? 20 : portraitControlsHeight + 14
                    let mvWidth = panel.size.width + 32
                    let mvNatural = mvWidth * 9 / 16
                        * (portraitControlsCollapsed ? 1.28 : 1)
                    let mvHeight = max(80, min(mvNatural,
                        panel.size.height - mvTop - gap - bottomReserve - 150))
                    let lyricsHeight = max(120, panel.size.height
                        - mvTop - mvHeight - gap - bottomReserve)
                    // Rail padding is fixed; it sinks by offset
                    // (staggered per item) when controls hide, so
                    // its effective bottom is 28 collapsed,
                    // controlsHeight + 10 shown.
                    let railBottom = portraitControlsHeight + 10
                    let railEffectiveBottom = portraitControlsCollapsed
                        ? 28 : railBottom
                    let railAvailable = panel.size.height
                        - (mvTop + mvHeight + gap) - railEffectiveBottom
                    let railScale = min(1, max(0.55, railAvailable / 290))
                    // Landscape: the MV card moves to the left column
                    // (where the cover sits in plain-lyrics mode) and
                    // this panel is lyrics + rail only, shifted right
                    // clear of the rail. Panel aspect decides, so
                    // rotation crossfades between the two arrangements.
                    let landscapePanel = panel.size.width > panel.size.height * 0.85
                    if landscapePanel {
                        let landscapeLyricsHeight = max(120, panel.size.height - bottomReserve)
                        let landscapeRailScale = min(1, max(0.55,
                            (panel.size.height - railEffectiveBottom) / 290))
                        ZStack(alignment: .bottomTrailing) {
                            SingOverlayLyrics(lyricsHeight: landscapeLyricsHeight,
                                              showsTrackHeader: false,
                                              nativeEdgeFadeOnly: true)
                                .environment(\.ktvMusicVideo, musicVideo)
                                .clipped()
                                .padding(.trailing, 76)
                                .id(player.currentTrack?.id)
                                .frame(maxWidth: .infinity, maxHeight: .infinity,
                                       alignment: .topLeading)
                            ktvRightRail
                                .scaleEffect(landscapeRailScale, anchor: .bottomTrailing)
                                .padding(.trailing, 10)
                                .padding(.bottom, railBottom)
                        }
                        .animation(reducePlayerMotion ? nil : .spring(response: 0.55, dampingFraction: 0.85), value: portraitControlsCollapsed)
                        .transition(.opacity)
                    } else {
                    ZStack(alignment: .bottomTrailing) {
                        VStack(spacing: 0) {
                            ktvMVCard(width: mvWidth, height: mvHeight)
                                .frame(width: panel.size.width)
                                .padding(.top, mvTop)
                            // Edge fade is rendered natively inside MelismaKit's
                            // Metal pass (edgeFadeCompact); no outer SwiftUI mask.
                            SingOverlayLyrics(lyricsHeight: lyricsHeight, showsTrackHeader: false,
                                              nativeEdgeFadeOnly: true)
                                .environment(\.ktvMusicVideo, musicVideo)
                                .clipped()
                                .padding(.top, gap)
                                .padding(.trailing, 76)
                                .id(player.currentTrack?.id)
                            Spacer(minLength: 0)
                        }
                        // The rail itself is not keyed to the track, so it
                        // stays put across songs and animates its state
                        // changes instead of being recreated hard-cut.
                        ktvRightRail
                            .scaleEffect(railScale, anchor: .bottomTrailing)
                            .padding(.trailing, 10)
                            .padding(.bottom, railBottom)
                    }
                    .animation(reducePlayerMotion ? nil : .spring(response: 0.55, dampingFraction: 0.85), value: portraitControlsCollapsed)
                    .transition(.opacity)
                    }
                }
                .transition(.opacity.combined(with: .scale(scale: 0.97)))
            } else {
                MelismaLyricsColumn(lyrics: lyrics)
                    .id(player.currentTrack?.id)
                    .transition(.opacity.combined(with: .scale(scale: 0.97)))
            }
            #else
            // MelismaKit renders the Apple Music-style lyric animation
            // (word sweep, long-tone glow, background vocals, duets).
            MelismaLyricsColumn(lyrics: lyrics)
                .id(player.currentTrack?.id)
            #endif
        } else if player.lyrics?.isInstrumental == true {
            VStack(spacing: 10) {
                Image(systemName: "music.quarternote.3")
                    .font(.system(size: 36, weight: .light))
                    .foregroundStyle(.white.opacity(0.4))
                Text("纯音乐，请欣赏")
                    .font(.system(size: 15))
                    .foregroundStyle(.white.opacity(0.6))
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if player.lyrics != nil {
            Text("暂无歌词")
                .foregroundStyle(.white.opacity(0.6))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            VStack(spacing: Theme.Spacing.control) {
                #if os(iOS)
                if player.lyricsLoadFailed {
                    Text("歌词加载失败")
                        .foregroundStyle(.white.opacity(0.6))
                    Button("重新加载") {
                        Task { await player.loadCurrentLyricsIfNeeded() }
                    }
                    .buttonStyle(.bordered)
                    .tint(.white)
                } else {
                    ProgressView().controlSize(.small).tint(.white)
                }
                #else
                ProgressView().controlSize(.small).tint(.white)
                #endif
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }


}


/// The main lyric line. Renders karaoke-style per-character highlighting from
/// verbatim (`yrc`) timings, driven live by the player, when the line is active
/// and verbatim data exists; otherwise a plain line.
///
/// Whether the line carries furigana is `LyricText`'s decision; the wipe is
/// handed down as per-character opacity so it reads the same either way.
struct LyricMainText: View {
    let line: LyricLine
    let isActive: Bool
    let size: CGFloat
    let weight: Font.Weight
    let verbatim: Bool
    var inactiveOpacity: Double = 0.45

    var body: some View {
        let words = line.words ?? []
        let wordTimed = verbatim && !words.isEmpty
        let karaoke = isActive && wordTimed
        // The same static Core Text typesetting owns row geometry in both
        // modes: SwiftUI's Text may wrap elsewhere, so the line would rewrap
        // when it activates. The resting ink also keeps one color; brightening
        // it while it fades out would flash the unsung words.
        LyricText(
            line: line, size: size, weight: weight,
            color: .white.opacity(isActive && !wordTimed ? 1 : (verbatim ? min(inactiveOpacity, 0.25) : inactiveOpacity)),
            coreTextLayout: wordTimed
        )
        .opacity(karaoke ? 0 : 1)
        .overlay(alignment: .topLeading) {
            if karaoke {
                ActiveKaraokeLyricText(line: line, words: words, size: size, weight: weight)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .accessibilityRepresentation { Text(line.text.isEmpty ? "♪" : line.text) }
    }

    /// One opacity per character of `line.text`: sung characters are bright,
    /// the current one fades in, unsung stay dim.
    static func alphas(for line: LyricLine, words: [LyricWord], at time: TimeInterval) -> [Double] {
        let syllables = words.map {
            LyricSyllable(text: $0.text, startTime: $0.start, endTime: $0.end)
        }
        let timing = TimedLyricTextBuilder.attributes(from: syllables)
        let alphas = timing.map {
            let progress = LyricHighlightRevealProgress.progress(
                playbackTime: time, timing: $0, detectionMode: .character,
                durationThreshold: 0.95)
            return 0.28 + 0.72 * progress
        }
        let joined = words.map(\.text).joined()
        guard joined.count != line.text.count else { return alphas }
        let leading = joined.count - joined.drop(while: \.isWhitespace).count
        return Array(alphas.dropFirst(leading).prefix(line.text.count))
    }
}

private struct ActiveKaraokeLyricText: View {
    let line: LyricLine
    let words: [LyricWord]
    let size: CGFloat
    let weight: Font.Weight
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var cursor = PlayerService.shared.lyricsCursor
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.nowPlayingLyricsPresented) private var lyricsPresented

    private var allowsAnimation: Bool {
        #if os(iOS)
        // KaraokeLineView suspends on didEnterBackground and resumes on
        // didBecomeActive itself. On iPadOS 16 the scenePhase environment
        // inside the equatable lyric row stays `.background` after returning,
        // which froze the active line's wipe.
        return true
        #else
        // A visible Mac window keeps singing when another app takes focus.
        return scenePhase != .background
        #endif
    }

    var body: some View {
        // Native display-link drawing on iOS too: SwiftUI never receives a
        // playback tick or re-lays out LazyVStack during a karaoke wipe.
        KaraokeLyricLine(
            line: line, words: words, size: size, weight: weight,
            revision: cursor.seekRevision,
            playing: lyricsPresented && player.isPlaying && windowVisibility.isVisible && allowsAnimation
        )
        .padding(-8) // Native drawing reserves room for glow and lifted ascenders.
    }
}

// MARK: - Track info row

private struct NowPlayingTrackInfoRow: View {
    @EnvironmentObject private var player: PlayerService
    @EnvironmentObject private var account: AccountStore
    @Environment(\.playlistPanelSelected) private var playlistPanelSelected
    @State private var showAddToPlaylist = false
    let onOpenDestination: (Destination) -> Void
    var metadataOnly = false
    var actionsOnly = false
    var largeMetadata = false
    var usesPortraitHeaderSizing = false
    var movesMoreToDeviceRow = false
    var showsMoreBesideFavorite = false
    /// Landscape hides favourite/more, keeping title and artist only.
    var showsActions = true
    var metadataWidth: CGFloat? = nil
    /// Split player: metadata text follows the cover scale (Dynamic Type included).
    var metadataScale: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil

    private var titleFont: Font {
        if let metadataScale { return .system(size: 17 * metadataScale, weight: .semibold) }
        return usesPortraitHeaderSizing ? .title3.weight(.semibold) : (largeMetadata ? Theme.Typography.cardTitle : Theme.Typography.trackTitle)
    }

    private var subtitleFont: Font {
        if let metadataScale { return .system(size: 15 * metadataScale) }
        return usesPortraitHeaderSizing ? .title3 : Theme.Typography.secondary
    }

    var body: some View {
        Group {
            if metadataOnly {
                metadata(alignment: .center, textAlignment: .center)
                    .padding(.horizontal, 48)
            } else if actionsOnly {
                if let track = player.currentTrack {
                    HStack {
                        favoriteButton(for: track)
                        Spacer()
                        NowPlayingTrackMoreMenu(track: track, onOpenDestination: onOpenDestination)
                    }
                }
            } else {
                HStack(spacing: Theme.Spacing.small) {
                    metadata(alignment: .leading, textAlignment: .leading)
                        .frame(width: metadataWidth, alignment: .leading)
                        .clipped()
                        .frame(maxWidth: .infinity, alignment: .leading)

                    if showsActions, let track = player.currentTrack {
                        favoriteButton(for: track)
                        if !movesMoreToDeviceRow || showsMoreBesideFavorite {
                            NowPlayingTrackMoreMenu(track: track, onOpenDestination: onOpenDestination)
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showAddToPlaylist) {
            if let track = player.currentTrack {
                AddToPlaylistSheet(track: track)
            }
        }
    }

    private func metadata(
        alignment: HorizontalAlignment,
        textAlignment: TextAlignment
    ) -> some View {
        VStack(alignment: alignment, spacing: usesPortraitHeaderSizing ? 2 : Theme.Spacing.tight) {
            HStack(spacing: 6) {
                Text(player.currentTrack?.name ?? "")
                    .font(titleFont)
                    .foregroundStyle(.white)
                    .lineLimit(1)
            }
            if let track = player.currentTrack {
                NowPlayingTrackDestinationLinks(
                    track: track,
                    font: subtitleFont,
                    color: .white.opacity(0.62),
                    onOpenDestination: onOpenDestination
                )
            }
        }
        .multilineTextAlignment(textAlignment)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("immersiveTrackMetadata")
    }

    /// 「收藏」 replaces the separate heart and add-to-playlist buttons; it
    /// opens every playlist of the user's, 「我喜欢」 included.
    private func favoriteButton(for track: Track) -> some View {
        PlayerFavoriteButton(
            track: track, size: 22, side: 44, tint: .white,
            isSelected: playlistPanelSelected || showAddToPlaylist,
            onOpen: { if let onAddToPlaylist { onAddToPlaylist() } else { showAddToPlaylist = true } }
        )
        .accessibilityIdentifier("iPadAddToPlaylistButton")
    }
}

#if os(iOS)
/// `PressableButtonStyle` is a `PrimitiveButtonStyle`: it replaces a control's
/// trigger with PulsePressButton's own Button and forwards via
/// `configuration.trigger()`. Applied to a `Menu`, that wrapper can swallow
/// the native menu presentation (KTV header 更多 button did nothing). A plain
/// `ButtonStyle` only styles the label and keeps Menu's native trigger action.
private struct PlayerPhoneMenuTriggerStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.9 : 1)
            .opacity(configuration.isPressed ? 0.72 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
    }
}

/// Phone-only adoption: iPad keeps its existing PressableButtonStyle path.
private struct PhoneMenuTriggerStyleModifier: ViewModifier {
    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.buttonStyle(PlayerPhoneMenuTriggerStyle())
        } else {
            content.buttonStyle(.pressable)
        }
    }
}
#endif

struct NowPlayingTrackMoreMenu: View {
    @EnvironmentObject private var player: PlayerService
    let track: Track
    var tint: Color = .white
    var accessibilityID = "immersiveMoreMenu"
    var showsLyricsAdjustment = true
    var showsPlaybackControls = false
    var showsPlaybackPanels = false
    var usesPortraitStyle = true
    var compactButtonSize: CGFloat? = nil
    var onAddToPlaylist: (() -> Void)? = nil
    var onOpenDestination: ((Destination) -> Void)? = nil
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var settings = SettingsManager.shared

    #if os(macOS)
    @State private var showsMorePopover = false
    #endif
    @State private var showSelfieSing = false
    @State private var showVocalSlider = false

    var body: some View {
        menu
            #if os(iOS)
            .fullScreenCover(isPresented: $showSelfieSing) {
                SelfieSingView()
                    .environmentObject(player)
            }
            #endif
            .sheet(isPresented: $showVocalSlider) {
                VocalLevelSheet()
                    .environmentObject(player)
            }
    }

    @ViewBuilder
    private var menu: some View {
        #if os(macOS)
        Button { showsMorePopover.toggle() } label: {
            moreButtonLabel
        }
        .buttonStyle(.pressable)
        .popover(isPresented: $showsMorePopover, arrowEdge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                if showsPlaybackPanels {
                    Button {
                        player.activePanel = player.activePanel == .lyrics ? nil : .lyrics
                        showsMorePopover = false
                    } label: { Label("歌词", systemImage: "quote.bubble") }
                    Button {
                        settings.showDesktopLyrics.toggle()
                        showsMorePopover = false
                    } label: { Label("桌面歌词", systemImage: "inset.filled.bottomthird.square") }
                    Button {
                        player.activePanel = player.activePanel == .queue ? nil : .queue
                        showsMorePopover = false
                    } label: { Label("播放列表", systemImage: "list.bullet") }
                    .disabled(player.isFMMode)
                    Divider()
                }
                menuContents
            }
            .padding(12)
            .frame(width: 286)
            .buttonStyle(LyricsMoreMenuRowStyle())
            // Submenus reuse the row button style so they match the other rows.
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .labelStyle(.titleAndIcon)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #else
        Menu {
            menuContents
        } label: {
            moreButtonLabel
        }
        .menuOrder(.fixed)
        .tint(.white)
        .preferredColorScheme(.dark)
        .modifier(PhoneMenuTriggerStyleModifier())
        .frame(width: 44, height: 44)
        .contentShape(Rectangle())
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier(accessibilityID)
        #endif
    }

    @ViewBuilder
    private var moreButtonLabel: some View {
        #if os(iOS)
        let phonePortrait = UIDevice.current.userInterfaceIdiom == .phone
        #else
        let phonePortrait = false
        #endif
        let side = compactButtonSize ?? (usesPortraitStyle ? (phonePortrait ? 44 : 40) : 44)
        let label = Image(systemName: "ellipsis")
            .font(compactButtonSize != nil
                  ? .system(size: 16.5, weight: .semibold)
                  : (usesPortraitStyle ? .title3.weight(.semibold) : .system(size: 22, weight: .medium)))
            .foregroundStyle(tint)
            .frame(width: side, height: side)
        #if os(iOS)
        if phonePortrait && compactButtonSize == nil {
            // Portrait phone owns the whole 44pt cell (matches the 44pt
            // action column reserved by NowPlayingTrackInfoRow), so a tap
            // anywhere in the visible cell lands on the Menu trigger.
            label.contentShape(Rectangle())
        } else {
            label.contentShape(Circle())
        }
        #else
        label.contentShape(Circle())
        #endif
    }

    @ViewBuilder
    private var menuContents: some View {
        if usesPortraitStyle {
            portraitMenuContents
        } else {
            standardMenuContents
        }
    }

    @ViewBuilder
    private var portraitMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        // Sing entries above 翻译, top to bottom: KTV 样式, 自拍自唱,
        // 降低人声, then 翻译 and the rest.
        #if os(iOS)
        Button {
            settings.lyricsStyle = settings.lyricsStyle == .ktv ? .standard : .ktv
        } label: {
            Label(settings.lyricsStyle == .ktv ? "KTV 样式（开）" : "KTV 样式",
                  systemImage: settings.lyricsStyle == .ktv ? "checkmark" : "tv")
        }
        Button { showSelfieSing = true } label: {
            Label("自拍自唱", systemImage: "camera")
        }
        .disabled(player.currentTrack == nil)
        #endif
        Button { settings.showLyricsTranslation.toggle() } label: {
            Label(settings.showLyricsTranslation ? "翻译（开）" : "翻译",
                  systemImage: settings.showLyricsTranslation ? "checkmark" : "translate")
        }
        Divider()
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
            lyricsFontSizeMenu
            lyricsWidthMenu
        }
        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #endif
        Divider()
        if track.album.id != 0 {
            let album = track.album
            Button { onOpenDestination?(.album(album.id)) } label: {
                Label("前往专辑：" + album.name, systemImage: "music.note.list")
            }
        }
        Menu {
            ForEach(track.artists.filter { $0.id != 0 }) { artist in
                Button(artist.name) { onOpenDestination?(.artist(artist.id)) }
            }
        } label: { Label("前往歌手", systemImage: "music.mic") }
        Divider()
        if let url = track.musicShareURL {
            ShareLink(item: url) { Label("分享", systemImage: "square.and.arrow.up") }
        }
        TrackDownloadActions(track: track, showsIcons: true)
    }

    @ViewBuilder
    private var standardMenuContents: some View {
        if showsPlaybackControls {
            playbackControls
            Divider()
        }
        Button {
            Platform.copyToPasteboard(string: track.musicShareURL?.absoluteString ?? "")
            ToastCenter.shared.show(String(localized: "链接已复制"))
            #if os(macOS)
            showsMorePopover = false
            #endif
        } label: {
            Label("复制链接", systemImage: "link")
        }

        #if os(iOS)
        Divider()
        SleepTimerMenu(player: player)
        #endif

        Divider()
        LyricsSourceMenu()
        if showsLyricsAdjustment {
            lyricsTimingControls
            lyricsFontSizeMenu
            lyricsWidthMenu
        }

        Divider()
        TrackDownloadActions(track: track, showsIcons: true)
    }

    @ViewBuilder
    private var playbackControls: some View {
        if player.isFMMode {
            Button { player.fmTrash() } label: {
                Label("不喜欢，换一首", systemImage: "trash")
            }
        } else {
            #if os(macOS)
            Button { player.cycleQueueOrder() } label: {
                Label(player.queueOrder.controlHelp, systemImage: player.queueOrder.symbolName)
            }
            #else
            Toggle(isOn: Binding(get: { player.shuffleEnabled }, set: { _ in player.toggleShuffle() })) {
                Label("随机播放", systemImage: "shuffle")
            }
            #endif
            Button { player.cycleRepeatMode() } label: {
                Label(player.repeatMode == .one ? "单曲循环" : (player.repeatMode == .off ? "循环关闭" : "列表循环"),
                      systemImage: player.repeatMode == .one ? "repeat.1" : "repeat")
            }
        }
        #if os(iOS)
        Button {
            player.activePanel = player.activePanel == .queue ? nil : .queue
        } label: {
            Label("播放列表", systemImage: "list.bullet")
        }
        .disabled(player.isFMMode)
        #endif
    }

    /// Lyric size steps; takes effect immediately and persists.
    private var lyricsFontSizeMenu: some View {
        Menu {
            ForEach(LyricsFontSize.allCases) { size in
                Button {
                    settings.lyricsFontSize = size
                    #if os(macOS)
                    showsMorePopover = false
                    #endif
                } label: {
                    if settings.lyricsFontSize == size {
                        Label(size.displayName, systemImage: "checkmark")
                    } else {
                        Text(size.displayName)
                    }
                }
            }
        } label: {
            Label("歌词大小：\(settings.lyricsFontSize.displayName)", systemImage: "textformat.size")
        }
    }

    /// Lyric width slider: 0 touches the screen edge, 48 insets well
    /// inside. Applies immediately and persists.
    private var lyricsWidthMenu: some View {
        Menu {
            Slider(value: $settings.lyricsHorizontalPadding, in: 0...48, step: 2) {
                Text("歌词宽度")
            } minimumValueLabel: {
                Image(systemName: "arrow.left.and.right")
            } maximumValueLabel: {
                Image(systemName: "arrow.right.and.line.vertical.and.arrow.left")
            }
            Button("贴边（0）") { settings.lyricsHorizontalPadding = 0 }
            Button("标准（12）") { settings.lyricsHorizontalPadding = 12 }
            Button("内缩（32）") { settings.lyricsHorizontalPadding = 32 }
        } label: {
            Label("歌词宽度：边距 \(Int(settings.lyricsHorizontalPadding.rounded()))",
                  systemImage: "arrow.left.and.right")
        }
    }

    @ViewBuilder
    private var lyricsTimingControls: some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            lyricsTimingButtons.menuActionDismissBehavior(.disabled)
        } else {
            lyricsTimingButtons
        }
        #else
        VStack(alignment: .leading, spacing: 10) {
            Text("歌词时间调节")
                .font(.caption)
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                timingButton("-0.2s", symbol: "arrow.left") {
                    player.adjustLyricsTiming(by: -2)
                }
                timingButton("还原", symbol: "arrow.counterclockwise") {
                    player.setLyricsTiming(steps: 0)
                }
                timingButton("+0.2s", symbol: "arrow.right") {
                    player.adjustLyricsTiming(by: 2)
                }
            }
        }
        .padding(.vertical, 4)
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
        #endif
    }

    #if os(macOS)
    private func timingButton(_ title: LocalizedStringKey, symbol: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            VStack(spacing: 7) {
                Image(systemName: symbol)
                    .font(.system(size: 21, weight: .medium))
                    .frame(height: 25)
                Text(title)
                    .font(.system(size: 11))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity)
            .padding(.vertical, 10)
            .contentShape(RoundedRectangle(cornerRadius: 8))
        }
        .buttonStyle(.plain)
        .background(.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
        .accessibilityLabel(title)
    }
    #endif

    #if os(iOS)
    private var lyricsTimingButtons: some View {
        ControlGroup {
            Button {
                player.adjustLyricsTiming(by: -2)
            } label: {
                lyricsTimingLabel("-0.2s", image: "LyricsTimingEarlier")
            }
            .accessibilityLabel("歌词快了，延后零点二秒")

            Button {
                player.setLyricsTiming(steps: 0)
            } label: {
                lyricsTimingLabel("还原", image: "LyricsTimingReset")
            }
            .accessibilityLabel("还原歌词时间")

            Button {
                player.adjustLyricsTiming(by: 2)
            } label: {
                lyricsTimingLabel("+0.2s", image: "LyricsTimingLater")
            }
            .accessibilityLabel("歌词慢了，提前零点二秒")
        }
        .disabled(player.lyrics?.isEmpty != false || player.currentTrack?.id != track.id)
    }

    private func lyricsTimingLabel(_ title: String, image: String) -> some View {
        Label {
            Text(title)
                .font(.system(size: 12))
        } icon: {
            Image(image)
                .renderingMode(.template)
                .resizable()
                .scaledToFit()
                .frame(width: 20, height: 20)
                .foregroundStyle(.white)
        }
    }
    #endif

}


#if os(macOS)
struct LyricsMoreMenuRowStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .contentShape(RoundedRectangle(cornerRadius: 6))
            .background(configuration.isPressed ? Color.primary.opacity(0.1) : .clear,
                        in: RoundedRectangle(cornerRadius: 6))
    }
}
#endif

/// Gesture-driven scrub preview: lyrics follow the progress finger
/// reversibly; release seeks once, then clears. No timer/polling.
final class NowPlayingScrubPreviewBus: ObservableObject {
    static let shared = NowPlayingScrubPreviewBus()
    @Published private(set) var mediaTime: TimeInterval?
    private init() {}
    var publisher: AnyPublisher<TimeInterval?, Never> { $mediaTime.eraseToAnyPublisher() }
    func update(mediaTime time: TimeInterval) {
        guard time.isFinite else { return }
        // DragGesture delivers on the main thread. Publish in the same
        // runloop turn as the finger event so the lyric `.preview` target
        // follows the scrubber without an extra frame of latency; ignore
        // sub-half-millisecond repeats only.
        if let current = mediaTime, abs(current - time) < 0.0005 { return }
        if Thread.isMainThread {
            mediaTime = time
        } else {
            DispatchQueue.main.async { [weak self] in
                guard let self, self.mediaTime != time else { return }
                self.mediaTime = time
            }
        }
    }
    func clear() {
        guard mediaTime != nil else { return }
        if Thread.isMainThread {
            mediaTime = nil
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.mediaTime = nil
            }
        }
    }
}

// MARK: - Scrubber (white-on-dark variant)

/// What the scrubber's refresh task depends on; a change restarts it.
private struct ScrubberTick: Equatable {
    var interval: TimeInterval
    var running: Bool
}

struct NowPlayingScrubber: View {
    var showsRemainingTime = false
    var rowHeight: CGFloat = 44
    var trackHeight: CGFloat = NowPlayingSliderStyle.trackHeight
    /// Artwork accent for the quality badge's glow (desaturated there).
    var qualityGlowColor: Color? = nil
    var tint: Color = .white
    var showsQualityControl = true
    var alignsWithTrackSummary = false
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var clock = PlayerService.shared.clock
    @ObservedObject private var windowVisibility = MainWindowVisibility.shared
    @Environment(\.scenePhase) private var scenePhase

    @State private var isDragging = false
    @State private var dragProgress: Double = 0
    @State private var dragDuration: TimeInterval = 0
    @State private var dragTrackID: Int?
    @State private var cancelledDuringGesture = false
    @State private var sliderResetToken = 0
    @State private var tick: UInt = 0
    /// The quality badge's drawn capsule in the row; `.null` when hidden.
    @State private var qualityBadgeFrame: CGRect = .null

    private var isSeekable: Bool {
        player.duration.isFinite && player.duration > 0
    }

    private var updatesContinuously: Bool {
        player.isPlaying && !player.isBuffering && !isDragging
            && windowVisibility.isVisible && scenePhase == .active
    }

    var body: some View {
        // Read the engine clock without publishing per-frame playback updates
        // to the rest of the player; see `refreshInterval(width:)` for the rate.
        // No TimelineView: on macOS a running one, whatever its schedule, kept
        // the hosting view re-laying out the whole window on every display
        // frame for as long as music played. A sleeping task bumps `tick`, and
        // reading it here re-runs this body, which samples the live clock.
        let _ = tick
        GeometryReader { geo in
            let interval = refreshInterval(width: geo.size.width)
            let duration = isDragging ? dragDuration : player.duration
            let position = isDragging ? dragProgress : player.livePlaybackTime
            let elapsed = position.isFinite ? max(position, 0) : clock.progress
            let fraction = duration.isFinite && duration > 0 ? min(elapsed / duration, 1) : 0
            scrubber(fraction: fraction, elapsed: elapsed, size: geo.size)
                #if os(iOS)
                // iOS 16: a finger's ~30pt contact radius on the quality badge
                // reaches the seek bar right above it, so the touch lands on
                // the slider (which ignores touches starting outside it) and
                // the badge's Button never fires; a Pencil tap still works.
                // This row is not on the badge's hit path, so when the badge
                // takes the tap itself (Pencil, iOS 17+) this does not run.
                // Only a tap whose point is on the drawn badge counts.
                .contentShape(Rectangle())
                .simultaneousGesture(SpatialTapGesture(coordinateSpace: .named(NowPlayingQualityControl.rowSpace)).onEnded { value in
                    guard showsQualityControl, qualityBadgeFrame.contains(value.location) else { return }
                    NowPlayingQualityControl.open(player: player)
                })
                #endif
                .task(id: ScrubberTick(interval: interval, running: updatesContinuously)) {
                    guard updatesContinuously else { return }
                    while !Task.isCancelled {
                        try? await Task.sleep(for: .seconds(interval))
                        guard !Task.isCancelled else { return }
                        self.tick &+= 1
                    }
                }
        }
        .frame(height: rowHeight)
        // Keep quality controls outside the seek gesture's subtree.
        .overlay(alignment: .bottom) {
            if showsQualityControl {
                NowPlayingQualityControl(glowColor: qualityGlowColor ?? .white,
                                         visibleFrame: $qualityBadgeFrame)
                    .frame(width: NowPlayingQualityControl.slotSize.width,
                           height: NowPlayingQualityControl.slotSize.height)
            }
        }
        .coordinateSpace(name: NowPlayingQualityControl.rowSpace)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("nowPlayingProgress")
        .onChange(of: player.currentTrack?.id) { _ in
            if isDragging || cancelledDuringGesture {
                cancelledDuringGesture = true
                cancelScrubbing()
            }
            sliderResetToken &+= 1
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { cancelScrubbing() }
        }
        .onChange(of: player.isPlaying) { _ in
            if isDragging || cancelledDuringGesture { cancelScrubbing() }
        }
        .onChange(of: isSeekable) { seekable in
            if !seekable { cancelScrubbing() }
        }
        .onDisappear { cancelScrubbing() }
    }

    private func scrubber(fraction: Double, elapsed: TimeInterval, size: CGSize) -> some View {
        VStack(spacing: 5) {
            PlayerSlider(fraction: fraction, fillColor: tint,
                         trackColor: tint.opacity(NowPlayingSliderStyle.trackOpacity),
                         trackHeight: trackHeight,
                         allowsScrubbing: isSeekable,
                         resetToken: sliderResetToken, onChanged: { value in
                guard !cancelledDuringGesture else { return }
                if !isDragging {
                    guard player.duration.isFinite, player.duration > 0 else { return }
                    dragDuration = player.duration
                    dragTrackID = player.currentTrack?.id
                    isDragging = true
                    player.isScrubbing = true
                }
                guard dragTrackID == player.currentTrack?.id else {
                    cancelledDuringGesture = true
                    cancelScrubbing()
                    return
                }
                dragProgress = value * dragDuration
                NowPlayingScrubPreviewBus.shared.update(mediaTime: dragProgress)
            }, onEnded: { value in
                if isDragging, dragTrackID == player.currentTrack?.id {
                    player.seek(to: value * dragDuration)
                }
                cancelScrubbing()
                cancelledDuringGesture = false
            }, onCancelled: {
                cancelScrubbing()
                cancelledDuringGesture = false
            })
            .frame(height: 24)
            // The dock title is centered 9.5pt above the summary's midpoint.
            .offset(y: alignsWithTrackSummary ? -(16 + 3) / 2 : 0)

            if !alignsWithTrackSummary {
                timeLabels(elapsed: elapsed)
            }
        }
        .frame(width: size.width, height: size.height)
        .overlay {
            if alignsWithTrackSummary {
                // Match the dock's 18pt title + 3pt gap above its 16pt artist line.
                timeLabels(elapsed: elapsed).offset(y: (18 + 3) / 2)
            }
        }
    }

    /// Steps the fill about half a point (a pixel on Retina) at a time: a
    /// four-minute song on a 400 pt bar moves under 2 pt a second, so a fixed
    /// 30 Hz spent most ticks re-rendering and re-laying out the window for no
    /// visible change. Never slower than the time labels need, never faster
    /// than 30 Hz.
    private func refreshInterval(width: CGFloat) -> TimeInterval {
        let duration = player.duration
        guard duration.isFinite, duration > 0, width > 0 else { return 1.0 / 30 }
        return min(max(duration / Double(width) * 0.5, 1.0 / 30), 0.25)
    }

    private func timeLabels(elapsed: TimeInterval) -> some View {
        HStack {
            Text(Formatters.duration(elapsed))
                .accessibilityIdentifier("nowPlayingElapsedTime")
            Spacer()
            if showsRemainingTime {
                Text("−" + Formatters.duration(max(0, player.duration - elapsed)))
                    .accessibilityIdentifier("nowPlayingRemainingTime")
            } else {
                Text(Formatters.duration(player.duration))
            }
        }
        .font(Theme.Typography.caption.monospacedDigit().weight(isDragging ? .semibold : .regular))
        .foregroundStyle(tint.opacity(isDragging ? 0.95 : 0.55))
        .animation(.spring(response: 0.26, dampingFraction: 0.76), value: isDragging)
    }

    private func cancelScrubbing() {
        NowPlayingScrubPreviewBus.shared.clear()
        guard isDragging else { return }
        isDragging = false
        dragTrackID = nil
        dragDuration = 0
        player.isScrubbing = false
    }


}

// MARK: - Mini lyrics (compact now-playing)


/// Shared by the iPad/iPhone detail controls and the desktop detail menu.
private struct LyricsSourceMenu: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var plugins = PluginManager.shared

    private var selectedSourceTitle: String {
        let mode = LyricsSource.saved(for: player.currentTrack?.id ?? 0)
        if mode == .automatic && player.lyricsSourceLoading { return "自动优选中…" }
        guard let source = player.resolvedLyricsSource else { return "" }
        let wordTimed = player.lyrics?.lines.contains { ($0.words?.count ?? 0) > 1 } == true
        let format = player.lyrics?.isInstrumental == true ? "纯音乐" : (wordTimed ? "逐字歌词" : "逐行歌词")
        return "当前：\(source.title) · \(format)"
    }

    private var sources: [LyricsSource] {
        _ = plugins.lyricProviders
        return LyricsSource.menuSources(including: [player.lyricsSource, player.resolvedLyricsSource].compactMap { $0 })
    }

    var body: some View {
        Menu {
            ForEach(sources) { source in
                Button {
                    Task { await player.selectLyricsSource(source) }
                } label: {
                    if source == player.lyricsSource {
                        Label(source.title, systemImage: "checkmark")
                    } else {
                        Text(source.title)
                    }
                }
                .disabled(player.lyricsSourcesWithoutLyrics.contains(source))
            }
            if !selectedSourceTitle.isEmpty {
                Divider()
                Text(selectedSourceTitle)
            }
        } label: {
            Label(player.lyricsSourceLoading ? "歌词来源（加载中…）" : "歌词来源", systemImage: "quote.bubble")
        }
        .disabled(player.currentTrack == nil)
        .accessibilityIdentifier("lyricsSourceMenu")
    }
}

#if os(iOS)
private struct PortraitControlsHeightKey: PreferenceKey {
    static let defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}
#endif

enum NowPlayingContentPage: Equatable {
    case lyrics, queue, comments
    case playlist(Track)
}

private struct PlaylistPanelSelectedKey: EnvironmentKey {
    static let defaultValue = false
}

private extension EnvironmentValues {
    var playlistPanelSelected: Bool {
        get { self[PlaylistPanelSelectedKey.self] }
        set { self[PlaylistPanelSelectedKey.self] = newValue }
    }
}

#if os(macOS)
/// The player's top handle: click to close, or drag down to pull the player
/// away and release past the threshold to close it.
private struct DesktopPlayerHandle: View {
    let close: () -> Void
    @Environment(\.desktopNowPlayingDrag) private var drag
    @State private var isDragging = false
    @State private var isHovering = false

    var body: some View {
        Capsule().fill(.white.opacity(isDragging || isHovering ? 0.6 : 0.38))
            .frame(width: 44, height: NowPlayingSplitGeometry.handleHeight)
            .frame(width: 120, height: 24, alignment: .top)
            .contentShape(Rectangle())
            .animation(.easeOut(duration: 0.15), value: isDragging || isHovering)
            .onHover { isHovering = $0 }
            .gesture(
                // Global space: the surface moves under the pointer while dragging.
                DragGesture(minimumDistance: 0, coordinateSpace: .global)
                    .onChanged { value in
                        let moved = abs(value.translation.height) > 3 || abs(value.translation.width) > 3
                        guard isDragging || moved else { return }
                        isDragging = true
                        drag?.changed(value.translation.height)
                    }
                    .onEnded { value in
                        guard isDragging else {
                            close()
                            return
                        }
                        isDragging = false
                        let shouldClose = drag?.ended(value.translation.height,
                                                      value.predictedEndTranslation.height) ?? false
                        if shouldClose { close() }
                    }
            )
            .accessibilityElement()
            .accessibilityLabel("收起播放页")
            .accessibilityHint("向下拖动或点按以收起")
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { close() }
    }
}
#endif

#if os(iOS)
/// Staggered slide-and-fade entrance for one item of the KTV right rail.
private struct KTVRailEntrance: ViewModifier {
    let index: Int
    let shown: Bool
    let reduced: Bool
    var sinkOffset: CGFloat = 0
    func body(content: Content) -> some View {
        content
            .opacity(shown ? 1 : 0)
            .offset(x: shown || reduced ? 0 : 34,
                    y: reduced ? 0 : sinkOffset)
            .scaleEffect(shown || reduced ? 1 : 0.8)
            .animation(reduced ? nil
                : .spring(response: 0.55, dampingFraction: 0.85)
                    .delay(Double(index) * 0.045),
                       value: shown)
            .animation(reduced ? nil
                : .spring(response: 0.55, dampingFraction: 0.85)
                    .delay(Double(index) * 0.045),
                       value: sinkOffset)
    }
}

#endif
