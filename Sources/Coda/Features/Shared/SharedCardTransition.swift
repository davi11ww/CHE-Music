import SwiftUI
import Combine

#if os(iOS)
import UIKit
import QuartzCore
import CoreImage
import CoreImage.CIFilterBuiltins

/// Registry of the cover/card currently visible on screen for each destination.
/// The shared-element transition snapshots the source view's actual window
/// frame at tap time, so scrolling carousels and lazy grids never hold a stale
/// SwiftUI layout frame.
final class SharedCardSourceRegistry {
    struct Entry {
        weak var anchor: UIView?
        let token: String
        let destination: Destination
        let cornerRadius: CGFloat
        /// Artwork URL already decoded by the source tile; when its bitmap is
        /// still in `ImageCache`, it gives the transition a badge-free, text-
        /// free cover for both the moving layer and the destination seed.
        let artworkURL: URL?
    }

    static let shared = SharedCardSourceRegistry()
    private var entries: [String: Entry] = [:]

    private init() {}

    func register(token: String, destination: Destination, anchor: UIView,
                  cornerRadius: CGFloat, artworkURL: URL?) {
        entries[token] = Entry(anchor: anchor, token: token, destination: destination,
                               cornerRadius: cornerRadius, artworkURL: artworkURL)
    }

    func unregister(token: String) {
        entries[token] = nil
    }

    func entry(token: String) -> Entry? {
        entries[token]
    }

    /// Picks the source card whose visible area on screen is largest. This
    /// keeps the transition attached to the tile the finger actually sees even
    /// when the same album/playlist appears in more than one shelf.
    func bestCandidate(for destination: Destination, in window: UIWindow) -> Entry? {
        let screen = window.bounds
        var best: (entry: Entry, score: CGFloat)?
        for entry in entries.values where entry.destination == destination {
            guard let anchor = entry.anchor, anchor.window === window else { continue }
            let frame = anchor.convert(anchor.bounds, to: nil)
            guard frame.width > 2, frame.height > 2 else { continue }
            let visible = frame.intersection(screen)
            guard !visible.isNull, visible.width > 4, visible.height > 4 else { continue }
            let score = visible.width * visible.height
            if score > (best?.score ?? 0) {
                best = (entry, score)
            }
        }
        return best?.entry
    }
}

/// Login-free, non-blocking destination cover anchor. Album / playlist headers
/// report their real artwork frame so the expanding cover lands on the page's
/// own cover position instead of a guessed rectangle.
final class SharedCardDestinationRegistry {
    private final class Box {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    static let shared = SharedCardDestinationRegistry()
    private var boxes: [Destination: Box] = [:]

    private init() {}

    func register(_ destination: Destination, view: UIView) {
        boxes[destination] = Box(view)
    }

    func unregister(_ destination: Destination, view: UIView) {
        if boxes[destination]?.view === view {
            boxes[destination] = nil
        }
    }

    func windowFrame(for destination: Destination) -> CGRect? {
        guard let view = boxes[destination]?.view, view.window != nil else { return nil }
        let frame = view.convert(view.bounds, to: nil)
        return frame.width > 2 && frame.height > 2 ? frame : nil
    }
}

final class SharedCardSourceAnchorView: UIView {
    var token: String = ""
    var destination: Destination?
    var cornerRadius: CGFloat = 0
    var artworkURL: URL?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func registerIfPossible() {
        guard let destination, !token.isEmpty else { return }
        SharedCardSourceRegistry.shared.register(token: token, destination: destination,
                                                 anchor: self, cornerRadius: cornerRadius,
                                                 artworkURL: artworkURL)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            registerIfPossible()
        } else if !token.isEmpty {
            SharedCardSourceRegistry.shared.unregister(token: token)
        }
    }
}

final class SharedCardDestinationAnchorView: UIView {
    var destination: Destination?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func registerIfPossible() {
        guard let destination, window != nil else { return }
        SharedCardDestinationRegistry.shared.register(destination, view: self)
    }

    func unregisterIfPossible() {
        guard let destination else { return }
        SharedCardDestinationRegistry.shared.unregister(destination, view: self)
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            registerIfPossible()
        } else {
            unregisterIfPossible()
        }
    }
}

private struct SharedCardSourceAnchor: UIViewRepresentable {
    let token: String
    let destination: Destination
    let cornerRadius: CGFloat
    let artworkURL: URL?

    func makeUIView(context: Context) -> SharedCardSourceAnchorView {
        let view = SharedCardSourceAnchorView()
        view.token = token
        view.destination = destination
        view.cornerRadius = cornerRadius
        view.artworkURL = artworkURL
        view.registerIfPossible()
        return view
    }

    func updateUIView(_ uiView: SharedCardSourceAnchorView, context: Context) {
        uiView.token = token
        uiView.destination = destination
        uiView.cornerRadius = cornerRadius
        uiView.artworkURL = artworkURL
        uiView.registerIfPossible()
    }

    static func dismantleUIView(_ uiView: SharedCardSourceAnchorView, coordinator: Void) {
        if !uiView.token.isEmpty {
            SharedCardSourceRegistry.shared.unregister(token: uiView.token)
        }
    }
}

struct SharedCardDestinationAnchor: UIViewRepresentable {
    let destination: Destination

    func makeUIView(context: Context) -> SharedCardDestinationAnchorView {
        let view = SharedCardDestinationAnchorView()
        view.destination = destination
        view.registerIfPossible()
        return view
    }

    func updateUIView(_ uiView: SharedCardDestinationAnchorView, context: Context) {
        uiView.destination = destination
        uiView.registerIfPossible()
    }

    static func dismantleUIView(_ uiView: SharedCardDestinationAnchorView, coordinator: Void) {
        uiView.unregisterIfPossible()
    }
}

/// Per-token visibility box so hiding one shared element invalidates only
/// that card, not every card observing the coordinator.
final class SharedCardSourceVisibility: ObservableObject {
    @Published var isHidden = false
}

private struct SharedCardSourceContent<Content: View>: View {
    let content: Content
    let token: String
    let destination: Destination
    let cornerRadius: CGFloat
    let artworkURL: URL?
    @ObservedObject var visibility: SharedCardSourceVisibility

    var body: some View {
        content
            .opacity(visibility.isHidden ? 0 : 1)
            .background {
                SharedCardSourceAnchor(token: token, destination: destination,
                                       cornerRadius: cornerRadius, artworkURL: artworkURL)
                    .allowsHitTesting(false)
            }
    }
}

private struct SharedCardSourceContainer<Content: View>: View {
    let content: Content
    let destination: Destination?
    let cornerRadius: CGFloat
    let artworkURL: URL?
    @State private var token = UUID().uuidString

    var body: some View {
        if UIDevice.current.userInterfaceIdiom == .phone, let destination {
            SharedCardSourceContent(content: content, token: token,
                                    destination: destination, cornerRadius: cornerRadius,
                                    artworkURL: artworkURL,
                                    visibility: SharedCardTransitionCoordinator.shared.visibility(for: token))
        } else {
            content
        }
    }
}

final class SharedCardTransitionView: UIView {
    let backdropImageView = UIImageView()
    let pageImageView = UIImageView()
    let cardImageView = UIImageView()

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
        clipsToBounds = true
        for imageView in [backdropImageView, pageImageView, cardImageView] {
            imageView.contentMode = .scaleAspectFill
            imageView.clipsToBounds = true
            imageView.isUserInteractionEnabled = false
            imageView.layer.masksToBounds = true
            imageView.layer.cornerCurve = .continuous
            addSubview(imageView)
        }
        clearLayers()
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        nil
    }

    func clearLayers() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for imageView in [backdropImageView, pageImageView, cardImageView] {
            imageView.image = nil
            imageView.isHidden = true
            imageView.alpha = 0
            imageView.layer.cornerRadius = 0
        }
        CATransaction.commit()
        isHidden = true
    }

    func prepareDisplay() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        isHidden = false
        CATransaction.commit()
    }
}

private struct SharedCardTransitionOverlayRepresentable: UIViewRepresentable {
    let tab: IOSTab

    func makeUIView(context: Context) -> SharedCardTransitionView {
        let view = SharedCardTransitionView()
        SharedCardTransitionCoordinator.shared.registerOverlay(view, tab: tab)
        return view
    }

    func updateUIView(_ uiView: SharedCardTransitionView, context: Context) {
        SharedCardTransitionCoordinator.shared.registerOverlay(uiView, tab: tab)
    }

    static func dismantleUIView(_ uiView: SharedCardTransitionView, coordinator: Void) {
        SharedCardTransitionCoordinator.shared.unregisterOverlay(uiView)
    }
}

/// Non-blocking 2D shared-element transition. The navigation path changes
/// without a UIKit/SwiftUI transition animation, so the pushed page (or popped
/// source page) is live and receives scroll gestures on the first frame. The
/// visual hand-off runs in a hit-test-transparent overlay above the tab's
/// NavigationStack but below the floating tab bar/mini player, using only
/// frame, corner radius, aspect-fill cropping and opacity (no 3D transform).
@MainActor
final class SharedCardTransitionCoordinator: NSObject, ObservableObject {
    static let shared = SharedCardTransitionCoordinator()

    private var hiddenToken: String?
    @Published private(set) var isPresenting = false

    struct Seed {
        /// Opaque cover-only snapshot when the source tile is the artwork
        /// itself (album covers). Editorial cards that carry overlaid titles
        /// return nil here so their text is never stamped into the album hero
        /// as a fake cover; they still get the sampled page tone.
        let image: UIImage?
        let tone: Color?
    }

    private struct Session {
        let id: UUID
        let tab: IOSTab
        let sourceToken: String
        let destination: Destination
        /// Opaque center-cropped artwork used as the destination page's
        /// first hero frame and for tone sampling.
        let cardImage: UIImage
        /// Exact card-size capture clipped to the original rounded silhouette
        /// (transparent corners) for the moving overlay layer, so the hand-off
        /// never zooms or shows page-background corner wedges.
        let overlayImage: UIImage
        let seedTone: Color?
        let cardFrame: CGRect
        let cornerRadius: CGFloat
        weak var window: UIWindow?
        weak var anchorView: UIView?
    }

    private enum MotionKind {
        case opening
        case closing
    }

    private struct AnimationState {
        let kind: MotionKind
        let sessionID: UUID
        let startTime: CFTimeInterval
        let duration: CFTimeInterval
        let startLocalRect: CGRect
        let fallbackTargetLocal: CGRect
        weak var window: UIWindow?
    }

    private final class WeakOverlay {
        weak var view: SharedCardTransitionView?
        init(_ view: SharedCardTransitionView) { self.view = view }
    }

    private var session: Session?
    private var animation: AnimationState?
    private var link: CADisplayLink?
    private var overlays: [IOSTab: WeakOverlay] = [:]
    private var visibilityByToken: [String: SharedCardSourceVisibility] = [:]

    func visibility(for token: String) -> SharedCardSourceVisibility {
        if let existing = visibilityByToken[token] { return existing }
        let box = SharedCardSourceVisibility()
        visibilityByToken[token] = box
        return box
    }

    private func applyHiddenToken(_ token: String?) {
        if hiddenToken == token {
            if let token { visibility(for: token).isHidden = true }
            return
        }
        if let old = hiddenToken {
            visibilityByToken[old]?.isHidden = false
        }
        hiddenToken = token
        if let token {
            visibility(for: token).isHidden = true
        }
    }

    var activeDestination: Destination? { session?.destination }

    private override init() {
        super.init()
    }

    func registerOverlay(_ view: SharedCardTransitionView, tab: IOSTab) {
        overlays[tab] = WeakOverlay(view)
    }

    func unregisterOverlay(_ view: SharedCardTransitionView) {
        for (tab, box) in overlays where box.view === view {
            overlays[tab] = nil
        }
    }

    private func overlayView(for tab: IOSTab) -> SharedCardTransitionView? {
        overlays[tab]?.view
    }

    // MARK: Interception

    /// Snapshot + sampled tone for the destination page opened by the active
    /// shared-card push. The album page uses it as its first hero image/tone so
    /// the last frame of the expanding card and the first frame of the live
    /// page are pixel-identical (no blank flash, no tone pop).
    func activeSeed(for destination: Destination) -> Seed? {
        guard let session, session.destination == destination else { return nil }
        if let animation, animation.kind == .closing { return nil }
        let ratio = session.cardFrame.width / max(session.cardFrame.height, 1)
        let artworkOnly = abs(ratio - 1) < 0.16
        return Seed(image: artworkOnly ? session.cardImage : nil, tone: session.seedTone)
    }

    /// destination page becomes live behind a hit-test-transparent overlay;
    /// the navigation stack itself is mutated without an implicit animation.
    @discardableResult
    func beginPush(tab: IOSTab, destination: Destination, from oldPath: [Destination],
                   commit: @escaping () -> Void) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone else { return false }
        guard let window = keyWindow(),
              let overlay = overlayView(for: tab), overlay.window === window,
              let source = SharedCardSourceRegistry.shared.bestCandidate(for: destination, in: window),
              let anchor = source.anchor else { return false }
        let cardFrame = anchor.convert(anchor.bounds, to: nil)
        guard cardFrame.width > 2, cardFrame.height > 2 else { return false }
        guard let fullImage = captureWindow(window, afterScreenUpdates: false) else { return false }
        let screenshotSeed = croppedCardImage(from: fullImage, windowFrame: cardFrame,
                                              cornerRadius: source.cornerRadius,
                                              windowBounds: window.bounds)
        let screenshotOverlay = roundedCardSnapshot(from: fullImage, windowFrame: cardFrame,
                                                    cornerRadius: source.cornerRadius,
                                                    windowBounds: window.bounds)
        // Prefer the decoded source artwork itself when it is still in memory:
        // it has no platform badge / play overlay / caption baked in, so both
        // the moving card and the destination's first hero frame stay clean.
        var cardImage: UIImage? = nil
        var overlayImage: UIImage? = nil
        if let artworkURL = source.artworkURL,
           let cached = ImageCache.shared.cachedImage(for: artworkURL) {
            cardImage = cached
            overlayImage = roundedArtworkSnapshot(from: cached, size: cardFrame.size,
                                                  cornerRadius: source.cornerRadius)
                ?? screenshotOverlay
        }
        if cardImage == nil { cardImage = screenshotSeed }
        if overlayImage == nil { overlayImage = screenshotOverlay }
        guard let cardImage, let overlayImage else { return false }

        // A previous closing/opening animation (if any) is finished first so
        // rapid tap -> back -> tap sequences never stack overlays or hide two
        // cards at once.
        if animation != nil || session != nil {
            cancelActiveTransition()
        }

        let next = Session(id: UUID(), tab: tab, sourceToken: source.token,
                           destination: destination, cardImage: cardImage,
                           overlayImage: overlayImage,
                           seedTone: sampledAlbumTone(from: cardImage),
                           cardFrame: cardFrame, cornerRadius: source.cornerRadius,
                           window: window, anchorView: anchor)
        session = next
        applyHiddenToken(source.token)
        isPresenting = true

        overlay.prepareDisplay()
        let localFull = overlay.convert(window.bounds, from: nil)
        let localCard = overlay.convert(cardFrame, from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.backdropImageView.image = fullImage
        overlay.backdropImageView.frame = localFull
        overlay.backdropImageView.layer.cornerRadius = 0
        overlay.backdropImageView.alpha = 1
        overlay.backdropImageView.isHidden = false
        overlay.pageImageView.image = nil
        overlay.pageImageView.isHidden = true
        overlay.pageImageView.alpha = 0
        overlay.cardImageView.image = overlayImage
        overlay.cardImageView.frame = localCard
        overlay.cardImageView.layer.cornerRadius = source.cornerRadius
        overlay.cardImageView.alpha = 1
        overlay.cardImageView.isHidden = false
        CATransaction.commit()

        let sessionID = next.id
        // One display frame for SwiftUI to apply hiddenToken, then recapture
        // the source page without the card so the backdrop can never contain a
        // second copy of the shared element while the card expands away.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.03) { [weak self, weak window, weak overlay] in
            guard let self, let window, let overlay, self.session?.id == sessionID else { return }
            // Hide the transition overlay while taking the clean source
            // snapshot: the overlay lives inside the window hierarchy, so a
            // normal window capture would include the old backdrop (and its
            // source card), leaving a duplicate card behind the expanding one.
            let wasHidden = overlay.isHidden
            overlay.isHidden = true
            let clean = self.captureWindow(window, afterScreenUpdates: false)
            overlay.isHidden = wasHidden
            if let clean {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                overlay.backdropImageView.image = clean
                CATransaction.commit()
            }
            // Keep the source card snapshot aligned with the actual source
            // rect in case a late layout pass moved the card — or the user
            // already started scrolling the source page during these 30 ms.
            // The open animation then starts from this live frame too, so it
            // never jumps back to the tap-time rectangle.
            let liveFrame: CGRect
            if let liveAnchor = next.anchorView
                ?? SharedCardSourceRegistry.shared.entry(token: next.sourceToken)?.anchor,
               liveAnchor.window === window {
                let frame = liveAnchor.convert(liveAnchor.bounds, to: nil)
                liveFrame = frame.width > 2 && frame.height > 2 ? frame : cardFrame
            } else {
                liveFrame = cardFrame
            }
            let localFull = overlay.convert(window.bounds, from: nil)
            let localCard = overlay.convert(liveFrame, from: nil)
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            overlay.backdropImageView.frame = localFull
            overlay.cardImageView.frame = localCard
            CATransaction.commit()
            commit()
            self.startOpenAnimation(session: next, startFrame: liveFrame, overlay: overlay, window: window)
        }
        return true
    }

    /// Returns true when this pop is the reverse of an active shared-element
    /// open. Captures the live destination page before popping, restores the
    /// source page underneath immediately, and shrinks the page snapshot back
    /// into the source cover while following the source card if it scrolls.
    @discardableResult
    func beginPop(tab: IOSTab, destination: Destination, commit: @escaping () -> Void) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone,
              let current = session, current.tab == tab,
              current.destination == destination,
              let window = current.window ?? keyWindow(),
              let overlay = overlayView(for: tab), overlay.window === window else { return false }

        stopDisplayLink()
        animation = nil
        // If the user backs out mid-open, finish the hand-off instantly before
        // reading the destination page.
        overlay.clearLayers()
        applyHiddenToken(nil)
        window.layoutIfNeeded()
        guard let pageImage = captureWindow(window, afterScreenUpdates: true) else {
            cancelActiveTransition()
            return false
        }

        let localFull = overlay.convert(window.bounds, from: nil)
        overlay.prepareDisplay()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.backdropImageView.image = nil
        overlay.backdropImageView.isHidden = true
        overlay.pageImageView.image = pageImage
        overlay.pageImageView.frame = localFull
        overlay.pageImageView.layer.cornerRadius = 0
        overlay.pageImageView.alpha = 1
        overlay.pageImageView.isHidden = false
        overlay.cardImageView.image = current.overlayImage
        overlay.cardImageView.frame = localFull
        overlay.cardImageView.layer.cornerRadius = 0
        overlay.cardImageView.alpha = 0
        overlay.cardImageView.isHidden = false
        CATransaction.commit()

        applyHiddenToken(current.sourceToken)
        isPresenting = true

        let fallbackWindow = sourceWindowFrame(for: current) ?? current.cardFrame
        let fallbackLocal = overlay.convert(fallbackWindow, from: nil)
        commit()

        let startLocal = overlay.convert(window.bounds, from: nil)
        let state = AnimationState(kind: .closing, sessionID: current.id,
                                   startTime: CACurrentMediaTime(),
                                   duration: UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.38,
                                   startLocalRect: startLocal,
                                   fallbackTargetLocal: fallbackLocal,
                                   window: window)
        animation = state
        startDisplayLink()
        return true
    }

    /// Explicit cancellation for tab switching, account switch, pop-to-root,
    /// or a new shared transition taking over. Restores all hidden sources.
    func cancelActiveTransition() {
        stopDisplayLink()
        animation = nil
        session = nil
        applyHiddenToken(nil)
        for box in overlays.values {
            box.view?.clearLayers()
        }
        isPresenting = false
    }

    // MARK: Animation

    private func startOpenAnimation(session: Session, startFrame: CGRect,
                                    overlay: SharedCardTransitionView, window: UIWindow) {
        let startLocal = overlay.convert(startFrame, from: nil)
        let fallbackWindow = fallbackTargetWindowFrame(for: session.destination, window: window)
        let fallbackLocal = overlay.convert(fallbackWindow, from: nil)
        let state = AnimationState(kind: .opening, sessionID: session.id,
                                   startTime: CACurrentMediaTime(),
                                   duration: UIAccessibility.isReduceMotionEnabled ? 0.18 : 0.42,
                                   startLocalRect: startLocal,
                                   fallbackTargetLocal: fallbackLocal,
                                   window: window)
        animation = state
        startDisplayLink()
    }

    private func startDisplayLink() {
        stopDisplayLink()
        let link = CADisplayLink(target: self, selector: #selector(displayTick(_:)))
        let maxFPS = Float(min(120, UIScreen.main.maximumFramesPerSecond))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(60, maxFPS)),
                                                         maximum: maxFPS, preferred: maxFPS)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    private func stopDisplayLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func displayTick(_ link: CADisplayLink) {
        guard let state = animation, let current = session, state.sessionID == current.id,
              let window = state.window ?? current.window,
              let overlay = overlayView(for: current.tab) else {
            // Never leave a source token hidden or the presenting flag stuck if
            // the overlay/window disappeared mid-flight (tab teardown, rotation
            // rebuild, scene disconnect): fully reset so the page stays usable.
            cancelActiveTransition()
            return
        }
        let elapsed = max(0, CACurrentMediaTime() - state.startTime)
        let p = CGFloat(min(max(elapsed / state.duration, 0), 1))

        switch state.kind {
        case .opening:
            tickOpen(p: p, state: state, session: current, overlay: overlay, window: window)
        case .closing:
            tickClose(p: p, state: state, session: current, overlay: overlay, window: window)
        }
    }

    private func tickOpen(p: CGFloat, state: AnimationState,
                          session: Session, overlay: SharedCardTransitionView, window: UIWindow) {
        let eased = 1 - pow(1 - p, 3)

        var targetLocal = state.fallbackTargetLocal
        if let exact = SharedCardDestinationRegistry.shared.windowFrame(for: session.destination) {
            let local = overlay.convert(exact, from: nil)
            if local.width > 2, local.height > 2 { targetLocal = local }
        }
        let rect = lerpRect(state.startLocalRect, targetLocal, eased)
        let corner = session.cornerRadius * (1 - smoothstep(0, 0.72, p))

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.cardImageView.frame = rect
        overlay.cardImageView.layer.cornerRadius = corner
        // The destination page already shows the same snapshot/tone from
        // `activeSeed`, so this short end fade reveals the live title/bottom
        // dissolve without any double-image ghost, skeleton or tone flash.
        overlay.cardImageView.alpha = 1 - smoothstep(0.80, 1.0, p)
        // Keep the clean source-page backdrop opaque until the expanding card
        // has essentially reached the destination cover rect (eased ≈ 0.98
        // at p = 0.72). Only then dissolve to the live destination page: the
        // moving card covers the destination hero exactly, so there is never
        // a second copy of the cover visible behind it. The destination page
        // is still live and receives scroll gestures from the first frame.
        overlay.backdropImageView.alpha = 1 - smoothstep(0.70, 0.90, p)
        CATransaction.commit()

        guard p >= 1 else { return }
        finishOpen(session: session, overlay: overlay)
    }

    private func finishOpen(session: Session, overlay: SharedCardTransitionView) {
        stopDisplayLink()
        animation = nil
        overlay.clearLayers()
        if hiddenToken == session.sourceToken { applyHiddenToken(nil) }
        // The session stays alive until the destination pops; isPresenting
        // remains true so the home carousel's automatic drift stays parked
        // behind the pushed page and resumes as soon as the close finishes.
    }

    private func tickClose(p: CGFloat, state: AnimationState,
                           session: Session, overlay: SharedCardTransitionView, window: UIWindow) {
        let eased: CGFloat = p < 0.5 ? 4 * p * p * p : 1 - pow(-2 * p + 2, 3) / 2

        var targetLocal = state.fallbackTargetLocal
        if let anchor = session.anchorView ?? SharedCardSourceRegistry.shared.entry(token: session.sourceToken)?.anchor,
           anchor.window != nil {
            let frame = anchor.convert(anchor.bounds, to: nil)
            if frame.width > 2, frame.height > 2 {
                let local = overlay.convert(frame, from: nil)
                if local.width > 2, local.height > 2 { targetLocal = local }
            }
        }
        let rect = lerpRect(state.startLocalRect, targetLocal, eased)
        let corner = session.cornerRadius * smoothstep(0.15, 1, eased)

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.pageImageView.frame = rect
        overlay.cardImageView.frame = rect
        overlay.pageImageView.layer.cornerRadius = corner
        overlay.cardImageView.layer.cornerRadius = corner
        overlay.pageImageView.alpha = 1 - smoothstep(0.58, 0.88, p)
        overlay.cardImageView.alpha = smoothstep(0.56, 0.86, p)
        CATransaction.commit()

        guard p >= 1 else { return }
        finishClose(session: session, overlay: overlay, targetLocal: targetLocal, corner: session.cornerRadius)
    }

    private func finishClose(session: Session, overlay: SharedCardTransitionView,
                             targetLocal: CGRect, corner: CGFloat) {
        stopDisplayLink()
        animation = nil
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        overlay.pageImageView.alpha = 0
        overlay.cardImageView.alpha = 1
        overlay.cardImageView.frame = targetLocal
        overlay.cardImageView.layer.cornerRadius = corner
        CATransaction.commit()

        // Unhide the real source first; the identical snapshot stays on top
        // for one display frame so there is no blank flash at the hand-off.
        if hiddenToken == session.sourceToken { applyHiddenToken(nil) }
        let id = session.id
        // Keep the identical overlay card up for one rendered frame after
        // SwiftUI commits the real card's opacity back to 1, so the hand-off
        // can never expose a one-frame empty hole.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.032) { [weak self] in
            guard let self, self.session?.id == id else { return }
            self.overlayView(for: session.tab)?.clearLayers()
            self.session = nil
            self.isPresenting = false
        }
    }

    // MARK: Snapshot helpers

    private static let seedToneContext = CIContext(options: [.cacheIntermediates: false])
    private static let seedToneColorSpace = CGColorSpace(name: CGColorSpace.sRGB)!

    /// Area-average tone of the captured card artwork, normalised through the
    /// exact same `albumToneBase` recipe used by the album page, so the page
    /// can start on its final colour before its own image loader resolves.
    private func sampledAlbumTone(from image: UIImage) -> Color? {
        guard let cg = image.cgImage else { return nil }
        let source = CIImage(cgImage: cg)
        let average = CIFilter.areaAverage()
        average.inputImage = source
        average.extent = source.extent
        guard let output = average.outputImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        Self.seedToneContext.render(output, toBitmap: &pixel, rowBytes: 4,
                                    bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                                    format: .RGBA8, colorSpace: Self.seedToneColorSpace)
        let assets = DetailArtworkAssets(red: 0, green: 0, blue: 0, isDark: false,
                                         blurredImage: nil,
                                         sourceRed: Double(pixel[0]) / 255,
                                         sourceGreen: Double(pixel[1]) / 255,
                                         sourceBlue: Double(pixel[2]) / 255)
        return assets.albumToneBase(targetLuminance: 0.019)
    }

    private func keyWindow() -> UIWindow? {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
            .first(where: \.isKeyWindow)
    }

    private func fallbackTargetWindowFrame(for destination: Destination, window: UIWindow) -> CGRect {
        let bounds = window.bounds
        switch destination {
        case .album(_):
            let height = AlbumHeroMetrics.fullBleedHeight(for: bounds.width)
            return CGRect(x: bounds.minX, y: bounds.minY, width: bounds.width, height: height)
        case .playlist(_), .radarPlaylist(_), .daily, .aggregate(_):
            let side = min(bounds.width * 0.68, 300)
            let top = window.safeAreaInsets.top + 62
            return CGRect(x: bounds.midX - side / 2, y: bounds.minY + top, width: side, height: side)
        default:
            let side = min(bounds.width * 0.68, 300)
            let top = window.safeAreaInsets.top + 62
            return CGRect(x: bounds.midX - side / 2, y: bounds.minY + top, width: side, height: side)
        }
    }

    private func sourceWindowFrame(for session: Session) -> CGRect? {
        guard let anchor = session.anchorView ?? SharedCardSourceRegistry.shared.entry(token: session.sourceToken)?.anchor,
              anchor.window != nil else { return nil }
        let frame = anchor.convert(anchor.bounds, to: nil)
        return frame.width > 2 && frame.height > 2 ? frame : nil
    }

    private func captureWindow(_ window: UIWindow, afterScreenUpdates: Bool) -> UIImage? {
        let bounds = window.bounds
        guard bounds.width > 1, bounds.height > 1 else { return nil }
        let format = UIGraphicsImageRendererFormat.preferred()
        format.scale = min(window.screen.scale, 2)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(bounds: bounds, format: format)
        return renderer.image { context in
            let drewHierarchy = window.drawHierarchy(in: bounds, afterScreenUpdates: afterScreenUpdates)
            if !drewHierarchy {
                window.layer.render(in: context.cgContext)
            }
        }
    }

    /// Crops the card snapshot from the window image. The crop is inset a
    /// fraction of the corner radius so the opaque crop never contains page
    /// background from the rounded corners: scaling that background up during
    /// expansion would otherwise produce dark corner wedges / a perspective-
    /// like distortion. The crop remains fully inside the artwork, and the
    /// animated layer's own rounded mask supplies the original silhouette.
    private func croppedCardImage(from full: UIImage, windowFrame: CGRect,
                                  cornerRadius: CGFloat, windowBounds: CGRect) -> UIImage? {
        guard let cg = full.cgImage else { return nil }
        let scaleX = CGFloat(cg.width) / max(windowBounds.width, 1)
        let scaleY = CGFloat(cg.height) / max(windowBounds.height, 1)
        let inset = min(min(windowFrame.width, windowFrame.height) * 0.22, max(0, cornerRadius) * 0.34)
        let inner = windowFrame.insetBy(dx: inset, dy: inset)
        guard inner.width > 1, inner.height > 1 else { return nil }
        var rect = CGRect(x: (inner.minX - windowBounds.minX) * scaleX,
                          y: (inner.minY - windowBounds.minY) * scaleY,
                          width: inner.width * scaleX,
                          height: inner.height * scaleY).integral
        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(cg.height))
        rect = rect.intersection(imageBounds)
        guard rect.width > 2, rect.height > 2, let cropped = cg.cropping(to: rect) else { return nil }
        return UIImage(cgImage: cropped, scale: full.scale, orientation: .up)
    }

    /// Crops the exact source card rectangle from the window capture and
    /// clips it to the card's rounded silhouette on a transparent background.
    /// The overlay layer therefore shows the card with its original framing
    /// (no inner zoom) and without any page-background corner wedge that
    /// could look like a perspective distortion while it expands.
    private func roundedCardSnapshot(from full: UIImage, windowFrame: CGRect,
                                     cornerRadius: CGFloat, windowBounds: CGRect) -> UIImage? {
        guard let cg = full.cgImage else { return nil }
        let scaleX = CGFloat(cg.width) / max(windowBounds.width, 1)
        let scaleY = CGFloat(cg.height) / max(windowBounds.height, 1)
        let local = windowFrame.offsetBy(dx: -windowBounds.minX, dy: -windowBounds.minY)
        var rect = CGRect(x: local.minX * scaleX, y: local.minY * scaleY,
                          width: local.width * scaleX, height: local.height * scaleY).integral
        let imageBounds = CGRect(x: 0, y: 0, width: CGFloat(cg.width), height: CGFloat(cg.height))
        rect = rect.intersection(imageBounds)
        guard rect.width > 2, rect.height > 2,
              let cropped = cg.cropping(to: rect) else { return nil }
        let croppedImage = UIImage(cgImage: cropped, scale: full.scale, orientation: .up)
        guard cornerRadius > 0.25 else { return croppedImage }
        let size = croppedImage.size
        let format = UIGraphicsImageRendererFormat()
        format.scale = croppedImage.scale
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let path = UIBezierPath(roundedRect: CGRect(origin: .zero, size: size),
                                    cornerRadius: cornerRadius)
            context.cgContext.addPath(path.cgPath)
            context.cgContext.clip()
            croppedImage.draw(in: CGRect(origin: .zero, size: size))
        }
    }

    /// Draws the source's real decoded artwork into the source card's exact
    /// rectangle with aspect-fill + the same rounded silhouette. No page
    /// pixels, no overlay badges, and no inner zoom offset.
    private func roundedArtworkSnapshot(from image: UIImage, size: CGSize,
                                        cornerRadius: CGFloat) -> UIImage? {
        guard size.width > 2, size.height > 2, image.size.width > 0, image.size.height > 0 else {
            return nil
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = min(UIScreen.main.scale, 2)
        format.opaque = false
        let renderer = UIGraphicsImageRenderer(size: size, format: format)
        return renderer.image { context in
            let rect = CGRect(origin: .zero, size: size)
            if cornerRadius > 0.25 {
                let path = UIBezierPath(roundedRect: rect, cornerRadius: cornerRadius)
                context.cgContext.addPath(path.cgPath)
                context.cgContext.clip()
            }
            let scale = max(size.width / image.size.width, size.height / image.size.height)
            let drawSize = CGSize(width: image.size.width * scale, height: image.size.height * scale)
            image.draw(in: CGRect(x: (size.width - drawSize.width) / 2,
                                  y: (size.height - drawSize.height) / 2,
                                  width: drawSize.width, height: drawSize.height))
        }
    }

    private func lerpRect(_ a: CGRect, _ b: CGRect, _ t: CGFloat) -> CGRect {
        let x = a.minX + (b.minX - a.minX) * t
        let y = a.minY + (b.minY - a.minY) * t
        let w = a.width + (b.width - a.width) * t
        let h = a.height + (b.height - a.height) * t
        return CGRect(x: x, y: y, width: max(w, 1), height: max(h, 1))
    }

    private func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ value: CGFloat) -> CGFloat {
        albumSmoothstep(edge0, edge1, value)
    }
}

extension View {
    /// Marks a card / cover as the shared-element source for a destination.
    /// The modifier is inert off iPhone.
    func sharedCardSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil) -> some View {
        SharedCardSourceContainer(content: self, destination: destination, cornerRadius: cornerRadius,
                                  artworkURL: artworkURL)
    }

    /// Attaches an opaque clear anchor that reports the destination page's
    /// actual cover frame for the expanding transition.
    func sharedCardDestinationAnchor(_ destination: Destination?) -> some View {
        Group {
            if let destination, UIDevice.current.userInterfaceIdiom == .phone {
                background {
                    SharedCardDestinationAnchor(destination: destination)
                        .allowsHitTesting(false)
                }
            } else {
                self
            }
        }
    }

    /// Installed on each phone tab's NavigationStack. The overlay is inside
    /// the tab page, below the floating tab bar / mini player, so the bottom
    /// chrome is never moved, redrawn or covered by the card transition.
    func sharedCardTransitionOverlay(tab: IOSTab) -> some View {
        overlay {
            SharedCardTransitionOverlayRepresentable(tab: tab)
                .ignoresSafeArea()
                .allowsHitTesting(false)
        }
    }
}

#else

extension View {
    func sharedCardSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil) -> some View { self }
    func sharedCardDestinationAnchor(_ destination: Destination?) -> some View { self }
    func sharedCardTransitionOverlay(tab: IOSTab) -> some View { self }
}

#endif
