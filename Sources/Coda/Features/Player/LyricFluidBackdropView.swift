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
/// Dependency note: relies on `FluidBackdropView` hosting an `MTKView` subview
/// (MelismaBackground 1.x: `addSubview(metalView)` in `commonInit`). If that
/// subview is absent the wrapper leaves the original 30 fps configuration
/// untouched and falls back to the old behaviour without crashing.
@MainActor
struct LyricFluidBackdropView: UIViewRepresentable {
    var artwork: UIImage?
    var configuration: BackdropConfiguration
    var isPlaying: Bool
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
                          isPlaying: isPlaying, settleOnPause: settleOnPause)
        return view
    }

    func updateUIView(_ uiView: FluidBackdropView, context: Context) {
        let coordinator = context.coordinator
        coordinator.backdropView = uiView
        coordinator.attachMetalViewIfNeeded(to: uiView)
        coordinator.apply(artwork: artwork, configuration: configuration,
                          isPlaying: isPlaying, settleOnPause: settleOnPause)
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
        private var settleOnPause = false
        private var pauseCycleStarted = false
        private var pauseDeadline: CFTimeInterval?
        private var screenMaxFPS = 120
        private var lastArtwork: CGImage?
        private var hasAppliedInitialArtwork = false
        private var lastScheduleSignature: String?
        private var lastStopReason: String?

        deinit { timer?.invalidate() }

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
            // Event-driven MTKView: UIKit calls draw(_:) on display pass after
            // setNeedsDisplay(); MTKView's own CADisplayLink stays disabled.
            if !metal.enableSetNeedsDisplay {
                metal.enableSetNeedsDisplay = true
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
                   settleOnPause: Bool) {
            guard let view = backdropView else { return }
            let previousPlaying = self.isPlaying
            let previousSettleAllowed = self.settleOnPause
            self.isPlaying = isPlaying
            self.settleOnPause = settleOnPause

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
            if !hasAppliedInitialArtwork || lastArtwork !== cgImage {
                let animated = hasAppliedInitialArtwork
                hasAppliedInitialArtwork = true
                lastArtwork = cgImage
                view.setArtwork(cgImage, animated: animated)
            }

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
                        self.syncTimer(for: view)
                    }
                }
            }
            updatePauseDeadline(previousPlaying: previousPlaying,
                                previousSettleAllowed: previousSettleAllowed)
            syncTimer(for: view)
            noteScheduleIfNeeded()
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
            guard UIApplication.shared.applicationState != .background else {
                stopTimer(reason: "后台")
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
            guard UIApplication.shared.applicationState != .background else {
                stopTimer(reason: "后台")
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
