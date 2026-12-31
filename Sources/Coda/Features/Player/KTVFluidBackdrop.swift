#if os(iOS)
import QuartzCore
import SwiftUI
import UIKit

/// AM-style fluid gradient backdrop for KTV (build 227 feedback #4).
///
/// Replaces the old "one static blurred cover/MV bitmap" KTV background with:
/// 1. **Cover-derived colour palette** — `ArtworkColors.primary/.secondary`
///    (already extracted from the artwork by `ArtworkPalette`) are expanded to
///    5 HSB-related glow colours (dominant, secondary, complementary, two
///    analogous tints); a neutral/grey fallback cover gets the classic
///    purple/blue/teal/pink aurora palette.
/// 2. **Multi-colour slow-drifting glows** — five soft radial-gradient blob
///    layers (24-stop `(1-r)^2.2` falloff, 256px textures, zero blur pass)
///    orbit/breathe with independent Core Animation keyframes (23–34 s orbit,
///    14–20 s breathe). CA runs on the render server: **zero per-frame main
///    thread work**, no Metal pipeline competing with the lyrics renderer.
/// 3. **Depth gradient** — a CAGradientLayer from a dark tint of the cover's
///    dominant hue at the top to near-black at the bottom, plus the existing
///    readability veil/vignette in `NowPlayingView`.
/// 4. **Smooth song/artwork transition** — palette changes crossfade all blob
///    textures and the depth gradient over 0.9 s (`CATransition.fade`).
/// 5. **Resilience (never black)** — `active` is page visibility only and is
///    decoupled from `scenePhase`: going inactive/background (control layer,
///    app switcher, another app) freezes the glow field in place
///    (`speed = 0`) instead of hiding it, so the switcher snapshot and the
///    first foreground frame always show the aurora, never the black base.
///    The depth gradient bottom is a cover-derived dark tint (never pure
///    black) and doubles as the view background colour, so even a missing
///    blob texture cannot fall through to black. Returning to foreground
///    restores any missing contents and flushes one frame immediately.
/// 6. **Performance / capture** — when the page is not visible the animations
///    are paused in place (`speed = 0`); Reduce Motion freezes them too; under
///    screen capture (`ScreenCaptureMonitor.isCaptured`) the glows freeze
///    (`speed = 0`) and a `[录屏降级] 已生效 组件=KTV流体背景` log line is
///    emitted. Nothing is drawn per frame on the main thread in any state.
struct KTVFluidBackdrop: View {
    let colors: ArtworkColors
    let artworkKey: String?
    let active: Bool
    /// Playback state drives the pause decay: pausing eases the glow drift
    /// to rest over ~2 s instead of freezing mid-orbit or drifting on.
    var playing: Bool = true
    /// Foreground = the scene may animate. False (inactive/background)
    /// freezes the layer in place, still visible. Defaults true; the
    /// internal `scenePhase` gate below applies either way, so callers
    /// that still fold scenePhase into `active` are also covered: the
    /// layer view remembers it was presented and refuses to hide merely
    /// because the scene left `.active`.
    var foreground: Bool = true
    let reduceMotion: Bool
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var capture = ScreenCaptureMonitor.shared

    var body: some View {
        let palette = KTVFluidPalette.make(from: colors)
        KTVFluidLayerRepresentable(
            palette: palette,
            active: active,
            foreground: foreground && scenePhase == .active,
            playing: playing,
            captureActive: capture.isCaptured,
            reduceMotion: reduceMotion
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

// MARK: - Palette

struct KTVFluidPalette {
    let glow: [UIColor]
    let depthTop: UIColor
    let depthBottom: UIColor
    let key: String

    static func make(from colors: ArtworkColors) -> KTVFluidPalette {
        var h: CGFloat = 0
        var s: CGFloat = 0
        var b: CGFloat = 0
        var a: CGFloat = 0
        let primary = UIColor(colors.primary)
        let ok = primary.getHue(&h, saturation: &s, brightness: &b, alpha: &a)

        if !ok || s < 0.08 || !h.isFinite || !s.isFinite || !b.isFinite {
            // Neutral/grey artwork: use the classic aurora palette so the
            // backdrop still glows gently instead of turning into grey blobs.
            let fallback: [(CGFloat, CGFloat, CGFloat)] = [
                (0.72, 0.42, 0.95), (0.25, 0.55, 0.98), (0.18, 0.78, 0.80),
                (0.95, 0.42, 0.68), (0.52, 0.38, 0.96),
            ]
            let glow = fallback.map { UIColor(hue: $0.0, saturation: $0.1, brightness: $0.2, alpha: 1) }
            let top = UIColor(hue: 0.70, saturation: 0.55, brightness: 0.20, alpha: 1)
            // Never pure black: deep indigo bottom keeps a non-black
            // cover-coloured fallback even if every glow blob is missing.
            let bottom = UIColor(hue: 0.68, saturation: 0.58, brightness: 0.10, alpha: 1)
            return KTVFluidPalette(glow: glow, depthTop: top, depthBottom: bottom,
                                   key: "fallback|\(glowKey(glow))|\(colorKey(bottom))")
        }

        func wrap(_ value: CGFloat) -> CGFloat {
            var v = value.truncatingRemainder(dividingBy: 1)
            if v < 0 { v += 1 }
            return v
        }
        let sat = min(max(s, 0), 1)
        let bri = min(max(b, 0), 1)
        let specs: [(CGFloat, CGFloat, CGFloat)] = [
            (wrap(h),                  min(1, sat * 1.02 + 0.10), min(0.72, max(0.52, bri * 1.25 + 0.18))),
            (wrap(h + 0.06),           min(1, sat * 1.08 + 0.08), min(0.64, max(0.44, bri * 1.12 + 0.10))),
            (wrap(h + 0.50),           min(1, sat * 0.78 + 0.06), min(0.56, max(0.40, bri * 0.95 + 0.08))),
            (wrap(h - 0.10),           min(1, sat * 0.92 + 0.06), min(0.62, max(0.42, bri * 1.02 + 0.10))),
            (wrap(h + 0.28),           min(1, sat * 0.66 + 0.06), min(0.55, max(0.38, bri * 0.90 + 0.06))),
        ]
        let glow = specs.map { UIColor(hue: $0.0, saturation: $0.1, brightness: $0.2, alpha: 1) }
        let depthTop = UIColor(hue: wrap(h), saturation: min(1, sat * 0.85),
                               brightness: max(0.14, min(0.24, bri * 0.42)), alpha: 1)
        let depthBottom = UIColor(hue: wrap(h), saturation: min(1, sat * 0.70),
                                  brightness: 0.085, alpha: 1)
        return KTVFluidPalette(glow: glow, depthTop: depthTop, depthBottom: depthBottom,
                               key: "\(glowKey(glow))|\(colorKey(depthTop))|\(colorKey(depthBottom))")
    }

    private static func colorKey(_ color: UIColor) -> String {
        var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
        guard color.getHue(&h, saturation: &s, brightness: &b, alpha: &a) else { return "?" }
        return String(format: "%.3f,%.3f,%.3f", Double(h), Double(s), Double(b))
    }

    private static func glowKey(_ colors: [UIColor]) -> String {
        colors.map(colorKey).joined(separator: ";")
    }
}

// MARK: - UIKit layer host

private struct KTVFluidLayerRepresentable: UIViewRepresentable {
    let palette: KTVFluidPalette
    let active: Bool
    let foreground: Bool
    let playing: Bool
    let captureActive: Bool
    let reduceMotion: Bool

    func makeUIView(context: Context) -> KTVFluidLayerView {
        let view = KTVFluidLayerView()
        view.apply(palette: palette, active: active, foreground: foreground, playing: playing,
                   captureActive: captureActive, reduceMotion: reduceMotion)
        return view
    }

    func updateUIView(_ uiView: KTVFluidLayerView, context: Context) {
        uiView.apply(palette: palette, active: active, foreground: foreground, playing: playing,
                     captureActive: captureActive, reduceMotion: reduceMotion)
    }

    static func dismantleUIView(_ uiView: KTVFluidLayerView, coordinator: ()) {
        uiView.teardown()
    }
}

private final class KTVFluidLayerView: UIView {
    private let blobCount = 5
    private let blobs: [CALayer] = (0..<5).map { _ in CALayer() }
    private let depthLayer = CAGradientLayer()
    private var currentPaletteKey = ""
    private var lastCaptureApplied: Bool?
    private var lastInstalledSize: CGSize = .zero
    private var lastActive: Bool?
    private var lastPalette: KTVFluidPalette?
    private var lastActiveFlag = false
    private var lastForegroundFlag = true
    /// True once the page has actually been presented. While presented, a
    /// scene leaving `.active` (which legacy callers fold into
    /// `active == false`) must freeze, not hide; only an explicit
    /// not-presented apply in the active scene hides the layer.
    private var hasBeenPresented = false
    /// Set only by a not-presented apply in the active scene (page really
    /// closed); backgrounding afterwards must not resurrect the layer.
    private var dismissed = false
    private var presented: Bool {
        !dismissed && (lastActiveFlag || (hasBeenPresented && !lastForegroundFlag))
    }
    private var resignObserver: NSObjectProtocol?
    private var becomeActiveObserver: NSObjectProtocol?
    private var lastPlayingFlag = true
    private var lastCaptureFlag = false
    /// Current drift speed (0...1) and its decay/ramp driver. The timer
    /// exists only during the ~2 s pause exhale or ~1 s resume ramp.
    private var driftSpeed: Float = 1
    private var driftTimer: Timer?
    private var driftTarget: Float = 1
    private var lastDriftTick: CFTimeInterval = 0
    private var lastReduceMotionFlag = false
    private var needsAnimationRebuild = false

    /// Normalised base centres of the five glows across the screen.
    private let centres: [(CGFloat, CGFloat)] = [
        (0.18, 0.20), (0.82, 0.16), (0.26, 0.52), (0.78, 0.55), (0.52, 0.86),
    ]
    private let opacities: [Float] = [0.62, 0.56, 0.52, 0.58, 0.50]

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        // Cover-colour fallback base from the very first frame: even before
        // the first palette apply / blob texture, the surface is the aurora
        // palette's dark indigo, never clear-over-black.
        let fallback = KTVFluidPalette.make(from: .fallback)
        backgroundColor = fallback.depthBottom
        layer.backgroundColor = fallback.depthBottom.cgColor
        layer.masksToBounds = true
        layer.isOpaque = true

        depthLayer.startPoint = CGPoint(x: 0.5, y: 0)
        depthLayer.colors = [fallback.depthTop.cgColor, fallback.depthBottom.cgColor]
        depthLayer.endPoint = CGPoint(x: 0.5, y: 1)
        depthLayer.locations = [0, 1]
        layer.addSublayer(depthLayer)

        for (i, blob) in blobs.enumerated() {
            blob.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            blob.contentsGravity = .resize
            blob.masksToBounds = false
            blob.opacity = opacities[i]
            layer.addSublayer(blob)
        }

        // Freeze in place the moment the scene resigns active (control
        // layer / app switcher / background) without hiding, and put one
        // frame back on screen immediately when it becomes active again,
        // even if the SwiftUI update lands a turn later.
        let center = NotificationCenter.default
        resignObserver = center.addObserver(
            forName: UIApplication.willResignActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sceneWillResignActive() }
        }
        becomeActiveObserver = center.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.sceneDidBecomeActive() }
        }
    }

    deinit {
        if let resignObserver { NotificationCenter.default.removeObserver(resignObserver) }
        if let becomeActiveObserver { NotificationCenter.default.removeObserver(becomeActiveObserver) }
    }

    private func sceneWillResignActive() {
        guard presented else { return }
        isHidden = false
        stopDriftTimer()
        driftSpeed = 0
        driftTarget = 0
        for blob in blobs { CALayerPhaseSpeed.setSpeed(0, on: blob) }
    }

    private func sceneDidBecomeActive() {
        guard presented else { return }
        isHidden = false
        restoreMissingContents()
        setNeedsLayout()
        layoutIfNeeded()
        layer.setNeedsDisplay()
        CATransaction.flush()
    }

    /// Re-install any blob texture / depth colours the system dropped
    /// while backgrounded, so the first foreground frame is complete.
    private func restoreMissingContents() {
        guard let palette = lastPalette else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if depthLayer.colors == nil {
            depthLayer.colors = [palette.depthTop.cgColor, palette.depthBottom.cgColor]
        }
        for (i, blob) in blobs.enumerated() where blob.contents == nil {
            blob.contents = Self.blobTexture(color: palette.glow[i % palette.glow.count])
        }
        CATransaction.commit()
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        guard size != lastInstalledSize else { return }
        let hadSize = lastInstalledSize != .zero
        lastInstalledSize = size
        if hadSize { needsAnimationRebuild = true }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        depthLayer.frame = bounds
        let diameter = max(size.width, size.height) * 1.42
        for (i, blob) in blobs.enumerated() {
            blob.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            let c = centres[i]
            blob.position = CGPoint(x: size.width * c.0, y: size.height * c.1)
        }
        CATransaction.commit()
        // First SwiftUI layout pass: `makeUIView` → `apply` ran while bounds
        // were still zero, so apply the pending palette and install the CA
        // animations now that real geometry exists. Subsequent size changes
        // (rotation) rebuild the orbit paths around the new centres.
        if lastPalette != nil {
            applyCurrentState()
        }
    }

    // MARK: Soft glow texture (same falloff as the home aurora)

    private static let textureLock = NSLock()
    nonisolated(unsafe) private static var textureCache: [String: CGImage] = [:]

    fileprivate static func trimTextureCache() {
        textureLock.lock()
        textureCache.removeAll(keepingCapacity: false)
        textureLock.unlock()
    }

    private static func blobTexture(color: UIColor) -> CGImage? {
        let key: String = {
            var h: CGFloat = 0, s: CGFloat = 0, b: CGFloat = 0, a: CGFloat = 0
            guard color.getHue(&h, saturation: &s, brightness: &b, alpha: &a) else {
                return String(describing: color.cgColor)
            }
            return String(format: "%.3f,%.3f,%.3f", Double(h), Double(s), Double(b))
        }()
        textureLock.lock()
        if let cached = textureCache[key] {
            textureLock.unlock()
            return cached
        }
        textureLock.unlock()

        let side = 256
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8,
                                  bytesPerRow: side * 4, space: space,
                                  bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        let stops = 24
        for i in 0..<stops {
            let r = CGFloat(i) / CGFloat(stops - 1)
            let alpha = pow(max(0, 1 - r), 2.2)
            colors.append(color.withAlphaComponent(alpha).cgColor)
            locations.append(r)
        }
        guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: &locations) else {
            return nil
        }
        let center = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                               endCenter: center, endRadius: CGFloat(side) / 2, options: [])
        guard let image = ctx.makeImage() else { return nil }
        textureLock.lock()
        if textureCache.count > 40 { textureCache.removeAll() }
        textureCache[key] = image
        textureLock.unlock()
        return image
    }

    // MARK: Apply

    func apply(palette: KTVFluidPalette, active: Bool, foreground: Bool, playing: Bool,
               captureActive: Bool, reduceMotion: Bool) {
        let wasForeground = lastForegroundFlag
        lastPalette = palette
        lastActiveFlag = active
        lastForegroundFlag = foreground
        lastPlayingFlag = playing
        lastCaptureFlag = captureActive
        lastReduceMotionFlag = reduceMotion
        if active {
            hasBeenPresented = true
            dismissed = false
        } else if foreground {
            dismissed = true
        }
        // Decoupled from scenePhase: inactive/background freezes (below)
        // but never hides a presented page.
        isHidden = !presented
        layoutIfNeeded()
        applyCurrentState()
        if foreground && !wasForeground && presented {
            // Foreground return: one complete frame immediately, before
            // the drift ramp resumes.
            restoreMissingContents()
            layer.setNeedsDisplay()
            CATransaction.flush()
        }
    }

    private func applyCurrentState() {
        guard let palette = lastPalette else { return }
        let active = presented
        let captureActive = lastCaptureFlag
        let reduceMotion = lastReduceMotionFlag
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }

        if palette.key != currentPaletteKey {
            let firstTime = currentPaletteKey.isEmpty
            currentPaletteKey = palette.key
            let fade = CATransition()
            fade.type = .fade
            fade.duration = firstTime ? 0.01 : 0.9
            fade.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            backgroundColor = palette.depthBottom
            layer.backgroundColor = palette.depthBottom.cgColor
            depthLayer.colors = [palette.depthTop.cgColor, palette.depthBottom.cgColor]
            if !firstTime { depthLayer.add(fade, forKey: "ktv.fluid.depthFade") }
            for (i, blob) in blobs.enumerated() {
                let color = palette.glow[i % palette.glow.count]
                if let texture = Self.blobTexture(color: color) {
                    if !firstTime { blob.add(fade, forKey: "ktv.fluid.colorFade") }
                    blob.contents = texture
                }
            }
            CATransaction.commit()
        }

        isHidden = !active
        if active && (needsAnimationRebuild || blobs[0].animation(forKey: "ktv.fluid.orbit") == nil) {
            installAnimations()
            needsAnimationRebuild = false
        }

        // Freeze (not delete) when capture is active or Reduce Motion is on;
        // this keeps the glow composition visible but stops all CA motion.
        // A plain pause instead decays: drift speed eases exponentially to
        // rest (tau 0.7 s, settled in ~2 s) and ramps back on resume, so
        // the background exhales with the music rather than snapping.
        // Background/inactive is a hard freeze, not a hide: composition
        // stays on screen at speed 0 (zero wakeups) for the switcher
        // snapshot and the first foreground frame.
        let hardStop = !active || !lastForegroundFlag || reduceMotion || captureActive
        let target: Float = hardStop ? 0 : (lastPlayingFlag ? 1 : 0)
        if hardStop {
            stopDriftTimer()
            driftSpeed = 0
            driftTarget = 0
            for blob in blobs {
                CALayerPhaseSpeed.setSpeed(0, on: blob)
            }
        } else if abs(driftSpeed - target) > 0.001 || driftTarget != target {
            driftTarget = target
            startDriftTimer()
        }

        if lastCaptureApplied != captureActive {
            lastCaptureApplied = captureActive
            let detail = captureActive
                ? "5色光晕 CA 层冻结 speed=0（渐变构图保留，主线程0逐帧、GPU0持续合成）"
                : "5色光晕 CA 层正常缓慢流动（orbit 23–34s / breathe 14–20s，渲染服务器执行）"
            Task { @MainActor in
                ScreenCaptureMonitor.shared.noteApplied("KTV流体背景", detail)
            }
        }
        lastActive = active
    }

    private func installAnimations() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        // The KTV lyrics Metal surface runs at 120 fps on ProMotion phones;
        // declare the same high range on these slow ambient CA animations so
        // they do not offer a lower refresh preference. Duration/timing are
        // unchanged (visual motion stays time-based and identical).
        let maxFPS = Float(min(120, max(60, UIScreen.main.maximumFramesPerSecond)))
        let animationRange = CAFrameRateRange(minimum: min(60, maxFPS), maximum: maxFPS, preferred: maxFPS)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, blob) in blobs.enumerated() {
            blob.removeAnimation(forKey: "ktv.fluid.orbit")
            blob.removeAnimation(forKey: "ktv.fluid.breathe")
            let c = centres[i]
            let baseCenter = CGPoint(x: size.width * c.0, y: size.height * c.1)
            let ampX = size.width * (i.isMultiple(of: 2) ? 0.14 : -0.12)
            let ampY = size.height * 0.085
            var values: [NSValue] = []
            for k in 0...16 {
                let theta = CGFloat(k) / 16.0 * 2 * .pi
                let dx = cos(theta + CGFloat(i) * 0.8) * ampX
                let dy = sin(theta + CGFloat(i) * 1.15) * ampY
                values.append(NSValue(cgPoint: CGPoint(x: baseCenter.x + dx, y: baseCenter.y + dy)))
            }
            let orbit = CAKeyframeAnimation(keyPath: "position")
            orbit.values = values
            orbit.duration = CFTimeInterval([27, 33, 24, 35, 30][i])
            orbit.repeatCount = .infinity
            orbit.calculationMode = .paced
            orbit.isRemovedOnCompletion = false
            orbit.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            orbit.preferredFrameRateRange = animationRange

            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.90
            breathe.toValue = 1.10
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.duration = CFTimeInterval([15, 18, 13, 20, 16][i])
            breathe.isRemovedOnCompletion = false
            breathe.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            breathe.preferredFrameRateRange = animationRange

            blob.add(orbit, forKey: "ktv.fluid.orbit")
            blob.add(breathe, forKey: "ktv.fluid.breathe")
        }
        CATransaction.commit()
    }

    private func startDriftTimer() {
        guard driftTimer == nil else { return }
        lastDriftTick = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 30.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.driftTick() }
        }
        timer.tolerance = 0.004
        RunLoop.main.add(timer, forMode: .common)
        driftTimer = timer
    }

    private func stopDriftTimer() {
        driftTimer?.invalidate()
        driftTimer = nil
    }

    private func driftTick() {
        let now = CACurrentMediaTime()
        let dt = min(max(now - lastDriftTick, 0), 0.1)
        lastDriftTick = now
        // Pause: exponential decay (tau 0.7 s). Resume: faster ease-in
        // (tau 0.35 s) so the backdrop feels awake with the first beat.
        let tau = driftTarget > driftSpeed ? 0.35 : 0.7
        let blend = Float(1 - exp(-dt / tau))
        driftSpeed += (driftTarget - driftSpeed) * blend
        if abs(driftSpeed - driftTarget) < 0.01 {
            driftSpeed = driftTarget
            stopDriftTimer()
        }
        for blob in blobs {
            CALayerPhaseSpeed.setSpeed(driftSpeed, on: blob)
        }
    }

    func teardown() {
        stopDriftTimer()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for blob in blobs {
            blob.removeAllAnimations()
            blob.speed = 1
            blob.timeOffset = 0
            blob.beginTime = 0
        }
        layer.removeAllAnimations()
        CATransaction.commit()
    }
}

/// Phase-preserving CA layer speed change (same formula as the home aurora:
/// localTime = (parentTime - beginTime) * speed + timeOffset stays invariant).
private enum CALayerPhaseSpeed {
    static func setSpeed(_ newSpeed: Float, on layer: CALayer) {
        guard abs(layer.speed - newSpeed) > 0.0001 else { return }
        let now = CACurrentMediaTime()
        let localTime = layer.convertTime(now, from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if newSpeed == 0 {
            layer.speed = 0
            layer.timeOffset = localTime
            layer.beginTime = 0
        } else {
            layer.timeOffset = 0
            layer.speed = newSpeed
            layer.beginTime = now - localTime / Double(newSpeed)
        }
        CATransaction.commit()
    }
}
func trimKTVFluidTextureCache() {
    KTVFluidLayerView.trimTextureCache()
}

#endif
