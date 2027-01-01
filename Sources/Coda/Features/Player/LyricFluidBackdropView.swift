#if os(iOS)
import CoreGraphics
import MelismaBackground
import MetalKit
import QuartzCore
import SwiftUI
import UIKit

/// `UIViewRepresentable.makeUIView` runs while a full-screen player sheet is
/// still being assembled, often before the hosting view is attached to a
/// window. The old coordinator only called `syncTimer` from `makeUIView` /
/// `updateUIView` / `didBecomeActive`; the one async main-queue retry could
/// still see `view.window == nil`, stop with "无窗口", and never run again
/// when the sheet later attached. Meanwhile `enableSetNeedsDisplay = true`
/// had already paused MTKView's internal display link, so no timer and no
/// internal loop meant zero live frames while the static fallback stayed on
/// screen. This tiny clear subview receives `didMoveToWindow` / layout
/// callbacks at exactly the missing moments and re-arms the event-driven
/// renderer from the coordinator.
@MainActor
private final class BackdropHostObserver: UIView {
    var onWindowChange: (() -> Void)?
    var onLayout: (() -> Void)?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        onWindowChange?()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        onLayout?()
    }
}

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
/// App-switcher resilience: under the Metal surface sits a **persistent**
/// procedural static aurora image. It is created on every palette change and
/// lives in the UIKit hierarchy permanently, so SpringBoard's switcher snapshot
/// includes it even when the CAMetalLayer drawable is dropped or cleared.
/// It deliberately does NOT call `renderSnapshot` / `renderOffscreen` on the
/// main actor: that path ends in `waitUntilCompleted()` and was measured in
/// the 22:23 run log as a 538–1082 ms install→upgrade gap on every player open
/// (450 ms sleep + synchronous GPU wait). The live MTKView now paints the
/// real aurora; the procedural layer is only the switcher/empty-drawable floor.
///
/// Resilience (never black): `foreground` is decoupled from playback/page
/// visibility. Backgrounding stops the timer but keeps the view, its GPU
/// resources and its last frame mounted and visible — nothing is hidden or
/// cleared — and returning to foreground requests one redraw immediately.
/// The same single-frame request fires on artwork change, bounds/drawable
/// size change (e.g. the control layer expanding) and window re-attach,
/// which are exactly the moments a stopped timer would otherwise leave a
/// cleared, near-black drawable on screen. Under the Metal surface sits a
/// cover-colour gradient + static aurora (see `NowPlayingFallbackGradient`'s
/// palette) and the MTKView is non-opaque with a cover-derived clear colour,
/// so even a missing drawable shows cover colour, never black.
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
        /// Persistent static aurora under the MTKView. It exists before any
        /// scene deactivation, so the app-switcher snapshot never depends on
        /// work done inside `willResignActive` / `didEnterBackground`.
        private var staticAuroraView: UIImageView?
        private weak var hostObserver: BackdropHostObserver?
        private var didLogAuroraFallback = false
        private var didLogLiveAuroraTimer = false
        private var didLogLiveAuroraFrame = false
        private var pauseCycleStarted = false
        private var pauseDeadline: CFTimeInterval?
        private var screenMaxFPS = 120
        private var lastArtwork: CGImage?
        private var hasAppliedInitialArtwork = false
        private var lastScheduleSignature: String?
        private var lastStopReason: String?

        init() {
            // Foreground return must repaint even if the SwiftUI update
            // lands a turn later; resigning active only freezes the timer.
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
                    self?.stopTimer(reason: "非活跃冻结")
                }
            }
        }

        deinit {
            timer?.invalidate()
            if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
            if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
        }

        private func sceneDidBecomeActive() {
            guard let view = backdropView else { return }
            attachMetalViewIfNeeded(to: view)
            layoutStaticAurora(in: view)
            requestSingleFrame()
            syncTimer(for: view)
        }

        /// Manual event-driven redraw. With `enableSetNeedsDisplay = true`
        /// MTKView's own CADisplayLink is disabled so it cannot declare a
        /// second 30 fps source; calling `draw()` directly (documented for
        /// paused/manual MTKView use) guarantees the delegate is invoked
        /// immediately even if the runloop display pass coalesces or skips
        /// `setNeedsDisplay()` during a sheet transition.
        func requestSingleFrame() {
            drawFrameNow()
        }

        private func drawFrameNow() {
            guard let view = backdropView, let metal = metalView,
                  view.window != nil, foreground,
                  UIApplication.shared.applicationState == .active else { return }
            enforceOnDemand(on: view)
            metal.draw()
            if !didLogLiveAuroraFrame {
                didLogLiveAuroraFrame = true
                RunLog.info(.performance,
                    "[歌词帧率调度] 流体背景 首帧请求 drawable=\(Int(metal.drawableSize.width))x\(Int(metal.drawableSize.height)) bounds=\(Int(view.bounds.width))x\(Int(view.bounds.height)) paused=\(metal.isPaused) eventDriven=\(metal.enableSetNeedsDisplay)")
            }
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
            installHostObserverIfNeeded(on: view)
        }

        private func installHostObserverIfNeeded(on view: FluidBackdropView) {
            guard hostObserver == nil else { return }
            let observer = BackdropHostObserver(frame: view.bounds)
            observer.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            observer.backgroundColor = .clear
            observer.isOpaque = false
            observer.isUserInteractionEnabled = false
            observer.isAccessibilityElement = false
            observer.accessibilityElementsHidden = true
            observer.onWindowChange = { [weak self, weak view] in
                guard let self, let view else { return }
                self.hostDidChangeWindow(view)
            }
            observer.onLayout = { [weak self, weak view] in
                guard let self, let view else { return }
                self.hostDidLayout(view)
            }
            // Keep it behind the Metal view / static aurora so it never alters
            // pixels; UIKit still calls didMoveToWindow on every hierarchy move.
            view.insertSubview(observer, at: 0)
            hostObserver = observer
        }

        private func hostDidChangeWindow(_ view: FluidBackdropView) {
            attachMetalViewIfNeeded(to: view)
            guard view.window != nil else { return }
            if let window = view.window {
                screenMaxFPS = max(60, min(120, window.screen.maximumFramesPerSecond))
            }
            enforceOnDemand(on: view)
            layoutStaticAurora(in: view)
            requestSingleFrame()
            syncTimer(for: view)
        }

        private func hostDidLayout(_ view: FluidBackdropView) {
            guard view.bounds.width > 1, view.bounds.height > 1 else { return }
            enforceOnDemand(on: view)
            layoutStaticAurora(in: view)
            if foreground, view.window != nil {
                requestSingleFrame()
            }
            syncTimer(for: view)
        }

        func enforceOnDemand(on view: FluidBackdropView) {
            if metalView == nil {
                metalView = view.subviews.compactMap { $0 as? MTKView }.first
            }
            guard let metal = metalView else { return }
            // Non-opaque Metal surface over the cover-colour gradient/static
            // aurora: a missing/cleared drawable shows cover colour, never black.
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
            layoutStaticAurora(in: view)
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
            // re-attach. The cover-colour gradient + static aurora cover the gap
            // until this frame lands.
            let sizeChanged = view.bounds.size != lastBoundsSize
            lastBoundsSize = view.bounds.size
            let hasWindow = view.window != nil
            let windowReattached = hasWindow && !lastHadWindow
            lastHadWindow = hasWindow
            layoutStaticAurora(in: view)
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
            fallbackGradient.frame = view.bounds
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
            // 1) 立即放一张纯 CoreGraphics 渲染的静态极光（不依赖 Metal 命令缓冲），
            //    歌曲/配色一变就同步换新；它在切换器抓图前早已在视图树里。
            if let staticImage = Self.makeStaticAuroraImage(palette: palette) {
                installStaticAuroraImage(staticImage, in: view)
            }
        }

        /// 常驻静态极光层：始终位于 MTKView 下方、fallbackGradient 上方。
        /// 实时前台时被不透明 Metal 帧盖住；切换器快照丢失 CAMetalLayer 内容时
        /// 由这层顶上来，因此不依赖抓图时机。
        private func installStaticAuroraImage(_ image: UIImage, in view: FluidBackdropView) {
            let imageView: UIImageView
            if let existing = staticAuroraView, existing.superview === view {
                imageView = existing
            } else {
                let created = UIImageView()
                created.contentMode = .scaleAspectFill
                created.clipsToBounds = true
                created.isUserInteractionEnabled = false
                created.isAccessibilityElement = false
                created.accessibilityElementsHidden = true
                created.backgroundColor = .clear
                created.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                if let metal = metalView, metal.superview === view {
                    view.insertSubview(created, belowSubview: metal)
                } else {
                    view.insertSubview(created, at: 0)
                }
                staticAuroraView = created
                imageView = created
            }
            if imageView.frame != view.bounds { imageView.frame = view.bounds }
            imageView.image = image
            imageView.isHidden = false
            if !didLogAuroraFallback {
                didLogAuroraFallback = true
                DiagFlags.mark("播放页极光常驻兜底 已安装 procedural=\(Int(image.size.width))x\(Int(image.size.height))")
            }
        }

        private func layoutStaticAurora(in view: FluidBackdropView) {
            guard let imageView = staticAuroraView, imageView.superview === view else { return }
            if imageView.frame != view.bounds { imageView.frame = view.bounds }
        }

        /// 纯 CoreGraphics 静态极光：depth 渐变 + 5 个 screen 混合的径向 glow。
        /// 尺寸只要 180×390，切换专辑时几毫秒完成，不触发 GPU 等待。
        private static func makeStaticAuroraImage(palette: KTVFluidPalette) -> UIImage? {
            let width = 180
            let height = 390
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let context = CGContext(data: nil, width: width, height: height,
                                          bitsPerComponent: 8, bytesPerRow: width * 4,
                                          space: space,
                                          bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
                return nil
            }
            let size = CGSize(width: CGFloat(width), height: CGFloat(height))
            let depthColors = [palette.depthTop.cgColor, palette.depthBottom.cgColor] as CFArray
            if let gradient = CGGradient(colorsSpace: space, colors: depthColors, locations: [0, 1]) {
                context.drawLinearGradient(gradient,
                                           start: CGPoint(x: 0, y: size.height),
                                           end: CGPoint(x: 0, y: 0),
                                           options: [])
            }
            let glows = palette.glow
            // (x, yFromTop, radiusFactor)；与 KTV 极光的五团色光位置对应。
            let blobs: [(CGFloat, CGFloat, CGFloat)] = [
                (0.18, 0.16, 0.95), (0.84, 0.24, 0.88), (0.22, 0.72, 0.92),
                (0.80, 0.68, 0.85), (0.50, 0.44, 0.78),
            ]
            context.saveGState()
            context.setBlendMode(.screen)
            if !glows.isEmpty {
                for (index, blob) in blobs.enumerated() {
                    let color = glows[index % glows.count]
                    let center = CGPoint(x: size.width * blob.0, y: size.height * (1 - blob.1))
                    let radius = size.width * blob.2
                    let colors = [color.withAlphaComponent(0.72).cgColor,
                                  color.withAlphaComponent(0.0).cgColor] as CFArray
                    if let gradient = CGGradient(colorsSpace: space, colors: colors, locations: [0, 1]) {
                        context.drawRadialGradient(gradient,
                                                   startCenter: center, startRadius: 0,
                                                   endCenter: center, endRadius: radius,
                                                   options: [])
                    }
                }
            }
            context.restoreGState()
            guard let cgImage = context.makeImage() else { return nil }
            return UIImage(cgImage: cgImage, scale: 1, orientation: .up)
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
            guard foreground, UIApplication.shared.applicationState == .active else {
                // Freeze, don't hide/clear: last frame + fallback gradient
                // + persistent static aurora stay mounted for the switcher
                // snapshot and return. App switcher (inactive) also stops the
                // timer so no 30 Hz work burns behind the switcher.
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
            if !didLogLiveAuroraTimer {
                didLogLiveAuroraTimer = true
                RunLog.info(.performance,
                    "[歌词帧率调度] 流体背景 实时定时器启动 fps=30 窗口=已挂载 事件驱动=是")
            }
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
            hostObserver?.removeFromSuperview()
            hostObserver = nil
            fallbackGradient.removeFromSuperlayer()
            staticAuroraView?.removeFromSuperview()
            staticAuroraView = nil
            if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
            if let resignActiveObserver { NotificationCenter.default.removeObserver(resignActiveObserver) }
            becomeActiveObserver = nil
            resignActiveObserver = nil
        }

        private func timerFired() {
            guard let view = backdropView, metalView != nil else {
                stopTimer(reason: "失去视图")
                return
            }
            guard view.window != nil else {
                stopTimer(reason: "无窗口")
                return
            }
            guard foreground, UIApplication.shared.applicationState == .active else {
                // Freeze, don't hide/clear: last frame + fallback gradient
                // + persistent static aurora stay mounted for the switcher
                // snapshot and return.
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
            drawFrameNow()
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
