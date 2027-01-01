#if os(iOS)
import CoreGraphics
import MelismaBackground
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

/// iOS-only drop-in replacement for `MelismaBackdropView` that keeps the exact
/// same `MelismaBackground.FluidBackdropView` renderer, artwork crossfade and
/// configuration, while removing its embedded `MTKView` from Core Animation's
/// display-refresh arbitration.
///
/// Why: `FluidBackdropView` creates its own `MTKView` and drives it with
/// `preferredFramesPerSecond = 30` (from `NowPlayingView.backdropConfiguration`).
/// On a ProMotion phone that 30 fps display loop coexists with MelismaKit's
/// 120 fps lyrics `CADisplayLink`; Core Animation adjusts the lyrics callback
/// rate to align with the other animation source, so the lyrics page can settle
/// around 30–40 fps even though the lyrics renderer itself is fast.
///
/// This wrapper puts the internal `MTKView` into event-driven mode
/// (`enableSetNeedsDisplay = true`, `isPaused = true`) and requests a frame with
/// `setNeedsDisplay()` from a 30 Hz main-run-loop `Timer`. As a result:
/// - no second `CADisplayLink` / `preferredFramesPerSecond = 30` is registered;
/// - the fluid renderer still advances at the same 30 Hz cadence with the same
///   `drawFrame` / dt-based simulation / crossfades (pixel-identical visuals);
/// - no per-frame work runs while hidden, backgrounded or settled paused; a
///   foreground pause gets only the renderer's own short `pauseRelax` exhale.
///
/// Resilience (never black): `foreground` is decoupled from playback/page
/// visibility. Backgrounding stops the timer but keeps the view, its GPU
/// resources and its last frame mounted and visible — nothing is hidden or
/// cleared — and returning to foreground requests one redraw immediately.
/// The same single-frame request fires on artwork change, bounds/drawable
/// size change (e.g. the control layer expanding) and window re-attach,
/// which are exactly the moments a stopped timer would otherwise leave a
/// cleared, near-black drawable on screen. Under the Metal surface sits a
/// cover-colour gradient (see `NowPlayingFallbackGradient`'s palette) and
/// the MTKView is non-opaque with a cover-derived clear colour, so even a
/// missing drawable shows cover colour, never black.
///
/// Dependency note: relies on `FluidBackdropView` hosting an `MTKView` subview
/// (MelismaBackground 1.x: `addSubview(metalView)` in `commonInit`). If that
/// subview is absent the wrapper leaves the original 30 fps configuration
/// untouched and falls back to the old behaviour without crashing.
@MainActor
struct LyricFluidBackdropView: UIViewRepresentable {
    var artwork: UIImage?
    var configuration: BackdropConfiguration
    var isPlaying: Bool
    /// False while the app is backgrounded. Keeps GPU resources alive and
    /// the timer stopped; returning foreground requests one redraw
    /// immediately so the first foreground frame is never empty/black.
    /// Defaults true; the internal `scenePhase` gate applies either way.
    var foreground: Bool = true
    /// Cover colours for the non-black fallback gradient/clear colour.
    /// Nil derives them from `artwork` (cached extraction) or the aurora
    /// fallback palette, so existing call sites are covered unchanged.
    var fallbackColors: ArtworkColors? = nil
    @Environment(\.scenePhase) private var scenePhase
    private var effectiveForeground: Bool { foreground && scenePhase != .background }
    /// True only while this backdrop is the visible foreground lyrics surface.
    /// Allows the renderer's pause-relax exhale to finish; background, KTV and
    /// artwork pages stop immediately with zero wakeups.
    var settleOnPause: Bool

    /// Same cadence as `NowPlayingView.backdropConfiguration.preferredFramesPerSecond`
    /// (30 fps) and `FluidBackdropView`'s original MTKView setting.
    private static let visualFPS: Double = 30
    /// Covers `FluidBackdropState`'s 0.45 s deceleration down to its 0.001
    /// settle threshold so the final paused frame is drawn, then stops.
    private static let pauseSettleGrace: CFTimeInterval = 3.6

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> FluidBackdropView {
        let view = FluidBackdropView(frame: .zero)
        let coordinator = context.coordinator
        coordinator.backdropView = view
        coordinator.attachMetalViewIfNeeded(to: view)
        // Enter event-driven mode before apply() can trigger configuration /
        // isPlaying property observers that call updateRenderLoopState().
        coordinator.enforceOnDemand(on: view)
        coordinator.apply(artwork: artwork, configuration: configuration,
                          isPlaying: isPlaying, settleOnPause: settleOnPause,
                          foreground: effectiveForeground, fallbackColors: fallbackColors)
        return view
    }

    func updateUIView(_ uiView: FluidBackdropView, context: Context) {
        let coordinator = context.coordinator
        coordinator.backdropView = uiView
        coordinator.attachMetalViewIfNeeded(to: uiView)
        coordinator.apply(artwork: artwork, configuration: configuration,
                          isPlaying: isPlaying, settleOnPause: settleOnPause,
                          foreground: effectiveForeground, fallbackColors: fallbackColors)
    }

    static func dismantleUIView(_ uiView: FluidBackdropView, coordinator: Coordinator) {
        coordinator.stopTimerForTeardown()
        coordinator.backdropView = nil
        coordinator.metalView = nil
        uiView.releaseRenderingResources()
    }

    @MainActor
    final class Coordinator {
        weak var backdropView: FluidBackdropView?
        weak var metalView: MTKView?
        private var timer: Timer?
        private var isPlaying = false
        private var foreground = true
        private var settleOnPause = false
        private let fallbackGradient = CAGradientLayer()
        private var fallbackPaletteKey = ""
        private var lastBoundsSize: CGSize = .zero
        private var lastHadWindow = false
        private var becomeActiveObserver: NSObjectProtocol?
        private var resignActiveObserver: NSObjectProtocol?
        private var enterBackgroundObserver: NSObjectProtocol?
        /// Static image of the current aurora frame shown only while the app
        /// is inactive/backgrounded. iOS app-switcher snapshots drop or clear
        /// the Metal drawable; this UIImageView sits above it so the switcher
        /// card keeps the aurora instead of falling back to blurred cover.
        private var switcherSnapshotView: UIImageView?
        private var hasSwitcherSnapshot = false
        private var pauseCycleStarted = false
        private var pauseDeadline: CFTimeInterval?
        private var screenMaxFPS = 120
        private var lastArtwork: CGImage?
        private var hasAppliedInitialArtwork = false
        private var lastScheduleSignature: String?
        private var lastStopReason: String?

        init() {
            // Foreground return must repaint even if the SwiftUI update
            // lands a turn later; resigning active freezes the timer
            // without hiding or clearing the last frame.
            let center = NotificationCenter.default
            becomeActiveObserver = center.addObserver(
                forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.sceneDidBecomeActive() }
            }
            resignActiveObserver = center.addObserver(
                forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.captureSwitcherSnapshot()
                    self?.stopTimer(reason: "后台冻结")
                }
            }
            enterBackgroundObserver = center.addObserver(
                forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated {
                    self?.captureSwitcherSnapshot()
                    self?.stopTimer(reason: "后台冻结")
                }
            }
        }

        deinit {
            timer?.invalidate()
            if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
            if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
            if let enterBackgroundObserver { NotificationCenter.default.removeObserver(enterBackgroundObserver) }
        }

        private func sceneDidBecomeActive() {
            guard let view = backdropView else { return }
            attachMetalViewIfNeeded(to: view)
            hideSwitcherSnapshot()
            requestSingleFrame()
            syncTimer(for: view)
        }

        /// Render one small offscreen frame at resign-active and place it in a
        /// UIImageView above the MTKView. The offscreen renderer uses the exact
        /// same artwork/simulation state as the live Metal frame; at ~320 pt
        /// wide it takes a fraction of a full-res frame and is only produced
        /// once per scene deactivation. Active rendering never shows it.
        private func captureSwitcherSnapshot() {
            guard let view = backdropView, view.window != nil else { return }
            let bounds = view.bounds
            guard bounds.width > 1, bounds.height > 1 else { return }
            let width = min(bounds.width, 320)
            let size = CGSize(width: width, height: width * bounds.height / bounds.width)
            guard let image = view.renderSnapshot(size: size) else { return }
            let imageView: UIImageView
            if let existing = switcherSnapshotView {
                imageView = existing
            } else {
                let created = UIImageView()
                created.contentMode = .scaleAspectFill
                created.clipsToBounds = true
                created.isUserInteractionEnabled = false
                created.isAccessibilityElement = false
                created.accessibilityElementsHidden = true
                view.addSubview(created)
                switcherSnapshotView = created
                imageView = created
            }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            imageView.frame = bounds
            CATransaction.commit()
            imageView.image = UIImage(cgImage: image)
            imageView.isHidden = false
            view.bringSubviewToFront(imageView)
            hasSwitcherSnapshot = true
        }

        private func hideSwitcherSnapshot() {
            guard let imageView = switcherSnapshotView, !imageView.isHidden else { return }
            imageView.isHidden = true
        }

        /// One explicit redraw, right now. The MTKView may have lost its
        /// drawable while backgrounded / resized / detached; this recreates
        /// it without touching the simulation phase. No-op in background.
        func requestSingleFrame() {
            guard let view = backdropView, let metal = metalView,
                  view.window != nil,
                  UIApplication.shared.applicationState != .background else { return }
            enforceOnDemand(on: view)
            metal.setNeedsDisplay()
        }

        func attachMetalViewIfNeeded(to view: FluidBackdropView) {
            if metalView == nil {
                metalView = view.subviews.compactMap { $0 as? MTKView }.first
            }
            if let window = view.window {
                screenMaxFPS = max(60, min(120, window.screen.maximumFramesPerSecond))
            } else {
                screenMaxFPS = max(60, min(120, UIScreen.main.maximumFramesPerSecond))
            }
        }

        func enforceOnDemand(on view: FluidBackdropView) {
            if metalView == nil {
                metalView = view.subviews.compactMap { $0 as? MTKView }.first
            }
            guard let metal = metalView else { return }
            // Non-opaque Metal surface over the cover-colour gradient: a
            // missing/cleared drawable shows cover colour, never black.
            if metal.isOpaque { metal.isOpaque = false }
            if metal.backgroundColor != .clear { metal.backgroundColor = .clear }
            if metal.layer.isOpaque { metal.layer.isOpaque = false }
            if fallbackGradient.superlayer == nil {
                fallbackGradient.startPoint = CGPoint(x: 0, y: 0)
                fallbackGradient.endPoint = CGPoint(x: 1, y: 1)
                fallbackGradient.locations = [0, 0.35, 0.7, 1]
                view.layer.insertSublayer(fallbackGradient, at: 0)
            }
            if fallbackGradient.frame != view.bounds {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                fallbackGradient.frame = view.bounds
                CATransaction.commit()
            }
            // Event-driven MTKView: UIKit calls draw(_:) on display pass after
            // setNeedsDisplay(); MTKView's own CADisplayLink stays disabled.
            if !metal.enableSetNeedsDisplay {
                metal.enableSetNeedsDisplay = true
            }
            // The aurora is a very soft, low-frequency colour wash; rendering
            // its drawable at <=1.5x instead of the 3x native drawable cuts
            // fragment work by ~4x with no perceptible visual difference.
            // The CAMetalLayer scales the drawable to the view bounds.
            if metal.autoResizeDrawable { metal.autoResizeDrawable = false }
            let nativeScale = view.window?.screen.scale ?? UIScreen.main.scale
            let scale = min(max(1.0, nativeScale), 1.5)
            let bounds = view.bounds
            if bounds.width > 1, bounds.height > 1 {
                let desired = CGSize(width: (bounds.width * scale).rounded(),
                                     height: (bounds.height * scale).rounded())
                if abs(metal.drawableSize.width - desired.width) > 0.5
                    || abs(metal.drawableSize.height - desired.height) > 0.5 {
                    metal.drawableSize = desired
                }
            }
            if !metal.isPaused {
                metal.isPaused = true
            }
            // Defensive: if a future FluidBackdropView update briefly flips
            // isPaused back to false, this prevents a 30 fps declaration.
            if metal.preferredFramesPerSecond != screenMaxFPS {
                metal.preferredFramesPerSecond = screenMaxFPS
            }
        }

        func apply(artwork: UIImage?,
                   configuration: BackdropConfiguration,
                   isPlaying: Bool,
                   settleOnPause: Bool,
                   foreground: Bool,
                   fallbackColors: ArtworkColors?) {
            guard let view = backdropView else { return }
            let previousPlaying = self.isPlaying
            let previousSettleAllowed = self.settleOnPause
            let wasForeground = self.foreground
            self.isPlaying = isPlaying
            self.settleOnPause = settleOnPause
            self.foreground = foreground

            let onDemand = metalView != nil
            var effective = configuration
            if onDemand {
                // FluidBackdropView.configuration.didSet copies this into
                // mtkView.preferredFramesPerSecond; keep it high so even a
                // transient unpause never declares 30 fps.
                effective.preferredFramesPerSecond = screenMaxFPS
            }
            if view.configuration != effective {
                view.configuration = effective
            }
            if view.isPlaying != isPlaying {
                view.isPlaying = isPlaying
            }
            let cgImage = artwork?.cgImage
            let artworkChanged = !hasAppliedInitialArtwork || lastArtwork !== cgImage
            if artworkChanged {
                let animated = hasAppliedInitialArtwork
                hasAppliedInitialArtwork = true
                lastArtwork = cgImage
                view.setArtwork(cgImage, animated: animated)
            }
            updateFallback(colors: fallbackColors, artwork: artwork,
                           artworkChanged: artworkChanged, view: view)

            if onDemand {
                enforceOnDemand(on: view)
                // didMoveToWindow / layout / setArtwork may re-enter
                // updateRenderLoopState() after this call; enforce again on the
                // next main-queue turn once SwiftUI has attached the window.
                DispatchQueue.main.async { [weak self, weak view] in
                    MainActor.assumeIsolated {
                        guard let self, let view else { return }
                        self.attachMetalViewIfNeeded(to: view)
                        self.enforceOnDemand(on: view)
                        if view.bounds.size != self.lastBoundsSize {
                            self.lastBoundsSize = view.bounds.size
                            if self.foreground { self.requestSingleFrame() }
                        }
                        self.syncTimer(for: view)
                    }
                }
            }
            updatePauseDeadline(previousPlaying: previousPlaying,
                                previousSettleAllowed: previousSettleAllowed)
            // Single-frame repaint at every moment a stopped timer could
            // leave a cleared drawable: foreground return, new artwork,
            // bounds/drawable resize (control layer expanding), window
            // re-attach. The cover-colour gradient covers the gap until
            // this frame lands.
            let sizeChanged = view.bounds.size != lastBoundsSize
            lastBoundsSize = view.bounds.size
            let hasWindow = view.window != nil
            let windowReattached = hasWindow && !lastHadWindow
            lastHadWindow = hasWindow
            if foreground && UIApplication.shared.applicationState == .active {
                hideSwitcherSnapshot()
            } else if !foreground && hasSwitcherSnapshot, view.window != nil {
                switcherSnapshotView?.frame = view.bounds
                switcherSnapshotView?.isHidden = false
            }
            if foreground && (!wasForeground || artworkChanged || sizeChanged || windowReattached) {
                requestSingleFrame()
            }
            syncTimer(for: view)
            noteScheduleIfNeeded()
        }

        private func updateFallback(colors: ArtworkColors?, artwork: UIImage?,
                                    artworkChanged: Bool, view: FluidBackdropView) {
            guard colors != nil || artworkChanged || fallbackPaletteKey.isEmpty else { return }
            let resolved: ArtworkColors
            if let colors {
                resolved = colors
            } else if let artwork {
                // Cached extraction; only re-derived on artwork change
                // because the palette key below short-circuits repeats.
                let key = artwork.cgImage.map {
                    "lyric-fluid-fallback-\(Unmanaged.passUnretained($0).toOpaque())"
                } ?? "lyric-fluid-fallback"
                resolved = ArtworkPalette.extract(from: artwork, cacheKey: key)
            } else {
                resolved = .fallback
            }
            let palette = KTVFluidPalette.make(from: resolved)
            guard palette.key != fallbackPaletteKey else { return }
            fallbackPaletteKey = palette.key
            let glows = palette.glow
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            fallbackGradient.colors = [
                palette.depthTop.cgColor,
                glows[0].withAlphaComponent(0.65).cgColor,
                glows[3 % glows.count].withAlphaComponent(0.50).cgColor,
                palette.depthBottom.cgColor,
            ]
            view.backgroundColor = palette.depthBottom
            CATransaction.commit()
            // Even a cleared draw lands on cover colour, not near-black.
            if let metal = metalView {
                var r: CGFloat = 0, g: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
                if palette.depthBottom.getRed(&r, green: &g, blue: &b, alpha: &a) {
                    metal.clearColor = MTLClearColor(red: Double(r), green: Double(g),
                                                     blue: Double(b), alpha: 1)
                }
            }
        }

        private func updatePauseDeadline(previousPlaying: Bool,
                                         previousSettleAllowed: Bool) {
            let now = CACurrentMediaTime()
            if isPlaying {
                pauseCycleStarted = false
                pauseDeadline = nil
            } else if settleOnPause {
                if previousPlaying || !previousSettleAllowed || (!pauseCycleStarted && pauseDeadline == nil) {
                    pauseCycleStarted = true
                    pauseDeadline = now + LyricFluidBackdropView.pauseSettleGrace
                }
            } else {
                pauseCycleStarted = true
                pauseDeadline = nil
            }
        }

        private func syncTimer(for view: FluidBackdropView) {
            guard metalView != nil else {
                stopTimer(reason: "未找到MTKView-回退")
                return
            }
            guard view.window != nil else {
                // Keep a pending pause deadline: the async attach call will
                // start the timer once the window exists.
                stopTimer(reason: "无窗口")
                return
            }
            guard foreground, UIApplication.shared.applicationState != .background else {
                // Freeze, don't hide/clear: last frame + fallback gradient
                // stay mounted for the switcher snapshot and return.
                stopTimer(reason: "后台冻结")
                return
            }
            if isPlaying {
                pauseDeadline = nil
                startTimerIfNeeded(reason: "播放")
                return
            }
            guard settleOnPause, let deadline = pauseDeadline else {
                stopTimer(reason: settleOnPause ? "暂停已静止" : "不可见或后台")
                return
            }
            guard CACurrentMediaTime() < deadline else {
                pauseDeadline = nil
                stopTimer(reason: "暂停收尾完成")
                return
            }
            startTimerIfNeeded(reason: "暂停收尾")
        }

        private func startTimerIfNeeded(reason: String) {
            guard timer == nil, metalView != nil else { return }
            let newTimer = Timer(timeInterval: 1.0 / LyricFluidBackdropView.visualFPS, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.timerFired() }
            }
            newTimer.tolerance = 0.002
            RunLoop.main.add(newTimer, forMode: .common)
            timer = newTimer
            lastStopReason = nil
            noteScheduleIfNeeded()
        }

        private func stopTimer(reason: String?) {
            guard timer != nil else {
                if let reason, lastStopReason != reason {
                    lastStopReason = reason
                    noteScheduleIfNeeded()
                }
                return
            }
            timer?.invalidate()
            timer = nil
            if let reason { lastStopReason = reason }
            noteScheduleIfNeeded()
        }

        func stopTimerForTeardown() {
            stopTimer(reason: "视图销毁")
            fallbackGradient.removeFromSuperlayer()
            switcherSnapshotView?.removeFromSuperview()
            switcherSnapshotView = nil
            if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
            if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
            if let enterBackgroundObserver { NotificationCenter.default.removeObserver(enterBackgroundObserver) }
            becomeActiveObserver = nil
            resignActiveObserver = nil
            enterBackgroundObserver = nil
        }

        private func timerFired() {
            guard let view = backdropView, let metal = metalView else {
                stopTimer(reason: "失去视图")
                return
            }
            guard view.window != nil else {
                stopTimer(reason: "无窗口")
                return
            }
            guard foreground, UIApplication.shared.applicationState != .background else {
                // Freeze, don't hide/clear: last frame + fallback gradient
                // stay mounted for the switcher snapshot and return.
                stopTimer(reason: "后台冻结")
                return
            }
            if !isPlaying {
                guard let deadline = pauseDeadline else {
                    stopTimer(reason: "暂停已静止")
                    return
                }
                guard CACurrentMediaTime() < deadline else {
                    pauseDeadline = nil
                    stopTimer(reason: "暂停收尾完成")
                    return
                }
            }
            enforceOnDemand(on: view)
            metal.setNeedsDisplay()
        }

        private func noteScheduleIfNeeded() {
            guard DiagFlags.fpsOverlay else { return }
            let mode: String
            if metalView == nil {
                mode = "回退=未找到MTKView(保持FluidBackdropView自带30fps)"
            } else if timer != nil {
                let purpose = isPlaying ? "播放" : "暂停收尾"
                mode = "按需30HzTimer(\(purpose)) MTKView=事件驱动 preferred=\(screenMaxFPS) 无CADisplayLink声明"
            } else {
                mode = "Timer已停(\(lastStopReason ?? "idle")) MTKView=事件驱动 preferred=\(screenMaxFPS) 无CADisplayLink声明"
            }
            guard mode != lastScheduleSignature else { return }
            lastScheduleSignature = mode
            RunLog.info(.performance, "[歌词帧率调度] 流体背景 \(mode)")
        }
    }
}
#endif
