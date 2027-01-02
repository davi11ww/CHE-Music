import SwiftUI

#if os(iOS)
import UIKit
import QuartzCore

// MARK: - State shared with SwiftUI views

/// Per-source visibility used to hide only the tapped card's cover artwork
/// while the lifted cover is on screen. Kept separate per card so toggling it
/// re-renders one cover instead of the whole list or page.
@MainActor
final class SharedZoomVisibility: ObservableObject {
    @Published var hidden = false
}

/// Phase-only transition state (start / end changes). Per-frame values live in
/// `SharedZoomRevealModel` so destination pages and cards are not invalidated
/// sixty times a second by progress updates.
@MainActor
final class SharedZoomTransitionState: ObservableObject {
    static let shared = SharedZoomTransitionState()
    /// Destination artwork hidden while the floating cover layer occupies its
    /// exact frame (prevents a duplicate/ghost cover during open and close).
    @Published var hiddenDestination: Destination?

    private init() {}
}

/// Per-frame opacity of the detail page. Only the tiny reveal wrapper observes
/// this model; the page body, card sources and destination anchors do not.
@MainActor
final class SharedZoomRevealModel: ObservableObject {
    static let shared = SharedZoomRevealModel()
    @Published private(set) var reveal: Double = 1
    private var lastValue: Double = 1

    private init() {}

    func set(_ value: Double, force: Bool = false) {
        let clamped = min(max(value, 0), 1)
        guard force || abs(clamped - lastValue) >= 0.002 else { return }
        lastValue = clamped
        reveal = clamped
    }
}

// MARK: - Registries

@MainActor
final class SharedZoomSourceRegistry {
    static let shared = SharedZoomSourceRegistry()

    final class Entry {
        weak var anchor: UIView?
        let destination: Destination
        let visibility: SharedZoomVisibility
        let cornerRadius: CGFloat
        let artworkURL: URL?

        init(anchor: UIView?, destination: Destination, visibility: SharedZoomVisibility,
             cornerRadius: CGFloat, artworkURL: URL?) {
            self.anchor = anchor
            self.destination = destination
            self.visibility = visibility
            self.cornerRadius = cornerRadius
            self.artworkURL = artworkURL
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    private init() {}

    func register(view: UIView, destination: Destination, visibility: SharedZoomVisibility,
                  cornerRadius: CGFloat, artworkURL: URL?) {
        let entry = Entry(anchor: view, destination: destination, visibility: visibility,
                          cornerRadius: cornerRadius, artworkURL: artworkURL)
        entries[ObjectIdentifier(view)] = entry
        if case .album(let id) = destination {
            // Hand the cover URL to the album page's anti-flash seed store.
            AlbumTransitionSeedStore.shared.register(albumID: id, artworkURL: artworkURL)
        }
    }

    func unregister(view: UIView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
    }

    /// Visible source with the largest on-screen area. Hidden sources are
    /// skipped when opening, but allowed when closing (the tapped card stays
    /// hidden for the whole detail presentation).
    func bestSource(for destination: Destination, allowingHidden: Bool = false) -> Entry? {
        let screen = UIScreen.main.bounds
        var best: Entry?
        var bestArea: CGFloat = 0
        var staleKeys: [ObjectIdentifier] = []
        for (key, entry) in entries {
            guard let anchor = entry.anchor else {
                staleKeys.append(key)
                continue
            }
            guard entry.destination == destination, anchor.window != nil else { continue }
            if !allowingHidden && entry.visibility.hidden { continue }
            let frame = anchor.convert(anchor.bounds, to: nil)
            guard frame.width > 2, frame.height > 2 else { continue }
            let visible = frame.intersection(screen)
            guard !visible.isNull, visible.width > 2, visible.height > 2 else { continue }
            let area = visible.width * visible.height
            if area > bestArea {
                bestArea = area
                best = entry
            }
        }
        for key in staleKeys { entries.removeValue(forKey: key) }
        return best
    }
}

@MainActor
final class SharedZoomDestinationRegistry {
    static let shared = SharedZoomDestinationRegistry()

    final class Entry {
        weak var anchor: UIView?
        let destination: Destination
        let cornerRadius: CGFloat

        init(anchor: UIView?, destination: Destination, cornerRadius: CGFloat) {
            self.anchor = anchor
            self.destination = destination
            self.cornerRadius = cornerRadius
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]

    private init() {}

    func register(view: UIView, destination: Destination, cornerRadius: CGFloat) {
        entries[ObjectIdentifier(view)] = Entry(anchor: view, destination: destination,
                                                cornerRadius: cornerRadius)
    }

    func unregister(view: UIView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
    }

    func frame(for destination: Destination, in overlay: UIView) -> (rect: CGRect, cornerRadius: CGFloat)? {
        var best: (CGRect, CGFloat)?
        var bestArea: CGFloat = 0
        var staleKeys: [ObjectIdentifier] = []
        for (key, entry) in entries {
            guard let anchor = entry.anchor else {
                staleKeys.append(key)
                continue
            }
            guard entry.destination == destination, anchor.window != nil else { continue }
            let rect = anchor.convert(anchor.bounds, to: overlay)
            guard rect.width > 2, rect.height > 2 else { continue }
            let area = rect.width * rect.height
            if area > bestArea {
                bestArea = area
                best = (rect, entry.cornerRadius)
            }
        }
        for key in staleKeys { entries.removeValue(forKey: key) }
        return best
    }
}

// MARK: - SwiftUI modifiers

struct SharedZoomVisibilityObserver<Content: View>: View {
    @ObservedObject var visibility: SharedZoomVisibility
    let content: Content

    init(visibility: SharedZoomVisibility, @ViewBuilder content: () -> Content) {
        self.visibility = visibility
        self.content = content()
    }

    var body: some View {
        content
            .opacity(visibility.hidden ? 0 : 1)
            .transaction { $0.disablesAnimations = true }
    }
}

struct SharedZoomOptionalVisibility<Content: View>: ViewModifier {
    let visibility: SharedZoomVisibility?
    @ViewBuilder let content: (Content) -> Content

    init(visibility: SharedZoomVisibility?, @ViewBuilder content: @escaping (Content) -> Content) {
        self.visibility = visibility
        self.content = content
    }

    func body(content base: Content) -> some View {
        if let visibility {
            SharedZoomVisibilityObserver(visibility: visibility) { content(base) }
        } else {
            content(base)
        }
    }
}

/// The UIKit anchor view registers itself so the window frame is read live
/// (carousel scrolling / tab moves never leave a stale cached rect).
@MainActor
final class SharedZoomSourceAnchorUIView: UIView {
    var destination: Destination?
    var visibility: SharedZoomVisibility?
    var cornerRadius: CGFloat = Theme.Radius.cover
    var artworkURL: URL?
    private var registered = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            registerIfNeeded()
        } else {
            unregister()
        }
    }

    func update(destination: Destination?, visibility: SharedZoomVisibility?,
                cornerRadius: CGFloat, artworkURL: URL?) {
        let changed = self.destination != destination
            || self.visibility !== visibility
            || self.cornerRadius != cornerRadius
            || self.artworkURL != artworkURL
        self.destination = destination
        self.visibility = visibility
        self.cornerRadius = cornerRadius
        self.artworkURL = artworkURL
        if window == nil { return }
        if changed {
            unregister()
            registerIfNeeded()
        } else if destination != nil {
            registerIfNeeded()
        }
    }

    private func registerIfNeeded() {
        guard !registered, let destination, let visibility else { return }
        SharedZoomSourceRegistry.shared.register(view: self, destination: destination,
                                                visibility: visibility, cornerRadius: cornerRadius,
                                                artworkURL: artworkURL)
        registered = true
    }

    private func unregister() {
        guard registered else { return }
        SharedZoomSourceRegistry.shared.unregister(view: self)
        registered = false
    }
}

struct SharedZoomSourceAnchorView: UIViewRepresentable {
    let destination: Destination?
    let visibility: SharedZoomVisibility
    let cornerRadius: CGFloat
    let artworkURL: URL?

    func makeUIView(context: Context) -> SharedZoomSourceAnchorUIView {
        let view = SharedZoomSourceAnchorUIView()
        view.update(destination: destination, visibility: visibility,
                    cornerRadius: cornerRadius, artworkURL: artworkURL)
        return view
    }

    func updateUIView(_ uiView: SharedZoomSourceAnchorUIView, context: Context) {
        uiView.update(destination: destination, visibility: visibility,
                      cornerRadius: cornerRadius, artworkURL: artworkURL)
    }

    static func dismantleUIView(_ uiView: SharedZoomSourceAnchorUIView, coordinator: ()) {
        uiView.update(destination: nil, visibility: nil, cornerRadius: 0, artworkURL: nil)
    }
}

@MainActor
final class SharedZoomDestinationAnchorUIView: UIView {
    var destination: Destination?
    var cornerRadius: CGFloat = 0
    private var registered = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        isUserInteractionEnabled = false
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil {
            registerIfNeeded()
        } else {
            unregister()
        }
    }

    func update(destination: Destination?, cornerRadius: CGFloat) {
        let changed = self.destination != destination || self.cornerRadius != cornerRadius
        self.destination = destination
        self.cornerRadius = cornerRadius
        if window == nil { return }
        if changed {
            unregister()
            registerIfNeeded()
        } else if destination != nil {
            registerIfNeeded()
        }
    }

    private func registerIfNeeded() {
        guard !registered, let destination else { return }
        SharedZoomDestinationRegistry.shared.register(view: self, destination: destination,
                                                      cornerRadius: cornerRadius)
        registered = true
    }

    private func unregister() {
        guard registered else { return }
        SharedZoomDestinationRegistry.shared.unregister(view: self)
        registered = false
    }
}

struct SharedZoomDestinationAnchorView: UIViewRepresentable {
    let destination: Destination
    let cornerRadius: CGFloat

    func makeUIView(context: Context) -> SharedZoomDestinationAnchorUIView {
        let view = SharedZoomDestinationAnchorUIView()
        view.update(destination: destination, cornerRadius: cornerRadius)
        return view
    }

    func updateUIView(_ uiView: SharedZoomDestinationAnchorUIView, context: Context) {
        uiView.update(destination: destination, cornerRadius: cornerRadius)
    }

    static func dismantleUIView(_ uiView: SharedZoomDestinationAnchorUIView, coordinator: ()) {
        uiView.update(destination: nil, cornerRadius: 0)
    }
}

private struct SharedZoomDestinationVisibilityModifier: ViewModifier {
    let destination: Destination
    @ObservedObject private var state = SharedZoomTransitionState.shared

    func body(content: Content) -> some View {
        content
            .opacity(state.hiddenDestination == destination ? 0 : 1)
            .transaction { $0.disablesAnimations = true }
    }
}

private struct SharedZoomSourceModifier: ViewModifier {
    let destination: Destination?
    let cornerRadius: CGFloat
    let artworkURL: URL?
    let externalVisibility: SharedZoomVisibility?

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone, let destination {
            SharedZoomSourceHost(content: content, destination: destination,
                                 cornerRadius: cornerRadius, artworkURL: artworkURL,
                                 externalVisibility: externalVisibility)
        } else {
            content
        }
    }
}

private struct SharedZoomSourceHost<Content: View>: View {
    let content: Content
    let destination: Destination
    let cornerRadius: CGFloat
    let artworkURL: URL?
    let externalVisibility: SharedZoomVisibility?
    @StateObject private var localVisibility = SharedZoomVisibility()

    var body: some View {
        let visibility = externalVisibility ?? localVisibility
        SharedZoomVisibilityObserver(visibility: visibility) { content }
            .background {
                SharedZoomSourceAnchorView(destination: destination,
                                           visibility: visibility,
                                           cornerRadius: cornerRadius,
                                           artworkURL: artworkURL)
                    .allowsHitTesting(false)
            }
    }
}

private struct SharedZoomDestinationModifier: ViewModifier {
    let destination: Destination
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content
                .modifier(SharedZoomDestinationVisibilityModifier(destination: destination))
                .background {
                    SharedZoomDestinationAnchorView(destination: destination,
                                                    cornerRadius: cornerRadius)
                        .allowsHitTesting(false)
                }
        } else {
            content
        }
    }
}

private struct SharedZoomDestinationHideModifier: ViewModifier {
    let destination: Destination

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.modifier(SharedZoomDestinationVisibilityModifier(destination: destination))
        } else {
            content
        }
    }
}

private struct SharedZoomDestinationAnchorModifier: ViewModifier {
    let destination: Destination
    let cornerRadius: CGFloat

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            content.background {
                SharedZoomDestinationAnchorView(destination: destination,
                                                cornerRadius: cornerRadius)
                    .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

extension View {
    /// Marks the card's cover artwork as the shared-element source. Only the
    /// cover is hidden; the card's title/subtitle stay in place underneath the
    /// expanding page, so no duplicate card or label flash appears.
    func sharedZoomSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        modifier(SharedZoomSourceModifier(destination: destination, cornerRadius: cornerRadius,
                                          artworkURL: artworkURL, externalVisibility: visibility))
    }

    func sharedZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        sharedZoomSource(destination: albumID.map { .album($0) }, cornerRadius: cornerRadius,
                         artworkURL: artworkURL, visibility: visibility)
    }

    func sharedZoomSource(playlistID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        sharedZoomSource(destination: playlistID.map { .playlist($0) }, cornerRadius: cornerRadius,
                         artworkURL: artworkURL, visibility: visibility)
    }

    /// Marks the destination page's cover artwork: hides it during the
    /// transition (the floating cover occupies the exact same square) and
    /// registers its live frame as the morph target.
    func sharedZoomDestination(destination: Destination, cornerRadius: CGFloat) -> some View {
        modifier(SharedZoomDestinationModifier(destination: destination, cornerRadius: cornerRadius))
    }

    func sharedZoomDestinationHidesContent(destination: Destination) -> some View {
        modifier(SharedZoomDestinationHideModifier(destination: destination))
    }

    func sharedZoomDestinationAnchor(destination: Destination, cornerRadius: CGFloat) -> some View {
        modifier(SharedZoomDestinationAnchorModifier(destination: destination,
                                                     cornerRadius: cornerRadius))
    }
}

// MARK: - Per-frame reveal wrapper

struct SharedZoomRevealContainer<Content: View>: View {
    let content: Content
    @ObservedObject private var revealModel = SharedZoomRevealModel.shared

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .opacity(revealModel.reveal)
            .transaction { $0.disablesAnimations = true }
    }
}

// MARK: - Floating cover overlay

@MainActor
final class SharedZoomOverlayView: UIView, UIGestureRecognizerDelegate {
    let tab: IOSTab
    private let morphView = UIView()
    private let imageView = UIImageView()
    private let bottomFadeMask = CAGradientLayer()
    private var pan: UIPanGestureRecognizer!
    private var bottomFade: CGFloat = 0
    private(set) var transitionToken: UUID?

    init(tab: IOSTab) {
        self.tab = tab
        super.init(frame: .zero)
        backgroundColor = .clear
        isOpaque = false
        clipsToBounds = false
        isUserInteractionEnabled = false

        morphView.clipsToBounds = true
        morphView.isUserInteractionEnabled = false
        morphView.layer.cornerCurve = .continuous
        morphView.backgroundColor = UIColor(white: 0.12, alpha: 1)
        addSubview(morphView)

        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.backgroundColor = .clear
        bottomFadeMask.colors = [UIColor.black.cgColor, UIColor.black.cgColor, UIColor.clear.cgColor]
        bottomFadeMask.startPoint = CGPoint(x: 0.5, y: 0)
        bottomFadeMask.endPoint = CGPoint(x: 0.5, y: 1)
        imageView.layer.mask = bottomFadeMask
        morphView.addSubview(imageView)

        pan = UIPanGestureRecognizer(target: self, action: #selector(handlePan(_:)))
        pan.maximumNumberOfTouches = 1
        pan.cancelsTouchesInView = true
        pan.delegate = self
        addGestureRecognizer(pan)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard isUserInteractionEnabled, !isHidden, alpha > 0.01 else { return nil }
        return super.hitTest(point, with: event)
    }

    func begin(token: UUID, frame: CGRect, cornerRadius: CGFloat, image: PlatformImage?,
               bottomFade: CGFloat = 0) {
        transitionToken = token
        morphView.isHidden = false
        imageView.image = image
        morphView.backgroundColor = image == nil ? UIColor(white: 0.12, alpha: 1) : .clear
        self.bottomFade = bottomFade
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        morphView.frame = frame
        morphView.layer.cornerRadius = cornerRadius
        imageView.frame = morphView.bounds
        applyBottomFadeMask()
        CATransaction.commit()
        isUserInteractionEnabled = true
    }

    func update(frame: CGRect, cornerRadius: CGFloat, bottomFade: CGFloat = 0) {
        self.bottomFade = bottomFade
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        morphView.frame = frame
        morphView.layer.cornerRadius = cornerRadius
        imageView.frame = morphView.bounds
        applyBottomFadeMask()
        CATransaction.commit()
    }

    private func applyBottomFadeMask() {
        let fade = min(max(bottomFade, 0), 1)
        bottomFadeMask.frame = imageView.bounds
        let start = min(0.998, max(0.72, 1 - 0.28 * fade))
        bottomFadeMask.locations = [NSNumber(value: 0), NSNumber(value: Double(start)), NSNumber(value: 1)]
    }

    func setImage(_ image: PlatformImage) {
        imageView.image = image
        morphView.backgroundColor = .clear
    }

    func clear(ifToken token: UUID? = nil) {
        if let token, transitionToken != token { return }
        transitionToken = nil
        isUserInteractionEnabled = false
        morphView.isHidden = true
        imageView.image = nil
    }

    @objc private func handlePan(_ recognizer: UIPanGestureRecognizer) {
        guard let token = transitionToken else { return }
        SharedZoomCoordinator.shared.handlePan(recognizer, token: token, in: self)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        transitionToken != nil
    }
}

struct SharedZoomOverlayHost: UIViewRepresentable {
    let tab: IOSTab

    func makeUIView(context: Context) -> SharedZoomOverlayView {
        let view = SharedZoomOverlayView(tab: tab)
        SharedZoomCoordinator.shared.registerOverlay(view, for: tab)
        return view
    }

    func updateUIView(_ uiView: SharedZoomOverlayView, context: Context) {
        SharedZoomCoordinator.shared.registerOverlay(uiView, for: tab)
    }
}

// MARK: - Coordinator

@MainActor
final class SharedZoomCoordinator {
    static let shared = SharedZoomCoordinator()

    private final class WeakOverlay {
        weak var view: SharedZoomOverlayView?
    }

    private final class ActiveTransition {
        let token = UUID()
        let tab: IOSTab
        let destination: Destination
        let source: SharedZoomSourceRegistry.Entry
        let previousPath: [Destination]
        let commit: ([Destination], Bool) -> Void
        var target: CGFloat
        var progress: CGFloat
        var velocity: CGFloat = 0
        var isScrubbing = false
        var panStartProgress: CGFloat = 0
        var panLastTranslation: CGPoint = .zero
        var displayLink: CADisplayLink?
        var lastTick: CFTimeInterval = 0
        var ready = false
        var waitFrames = 0
        var sourceRectLocal: CGRect = .zero
        var targetRectLocal: CGRect = .zero
        var targetCornerRadius: CGFloat = 0
        var imageTask: Task<Void, Never>?

        init(tab: IOSTab, destination: Destination,
             source: SharedZoomSourceRegistry.Entry,
             previousPath: [Destination],
             commit: @escaping ([Destination], Bool) -> Void) {
            self.tab = tab
            self.destination = destination
            self.source = source
            self.previousPath = previousPath
            self.commit = commit
            self.target = 1
            self.progress = 0
        }
    }

    private struct Presented {
        let tab: IOSTab
        let destination: Destination
        let source: SharedZoomSourceRegistry.Entry
    }

    private var overlays: [IOSTab: WeakOverlay] = [:]
    private var active: ActiveTransition?
    private var presented: Presented?
    /// Path value the coordinator is about to commit on behalf of a zoom
    /// transition. PhoneTabStack consumes this marker so it swaps its detail
    /// stack without a system push/pop animation, while ordinary navigation
    /// keeps the standard animated push/pop.
    private var zoomCommittedPaths: [IOSTab: [Destination]] = [:]
    private let transitionState = SharedZoomTransitionState.shared
    private let revealModel = SharedZoomRevealModel.shared

    private init() {}

    func registerOverlay(_ view: SharedZoomOverlayView, for tab: IOSTab) {
        let box = WeakOverlay()
        box.view = view
        overlays[tab] = box
    }

    private func overlay(for tab: IOSTab) -> SharedZoomOverlayView? {
        overlays[tab]?.view
    }

    // MARK: Path changes

    /// Every phone tab path change flows through here. Plain pushes/pops (and
    /// all non-phone platforms) pass straight through. A push from a visible
    /// cover and a pop from a zoom-opened destination start the interactive
    /// shared-element transition instead.
    func requestPathChange(tab: IOSTab, from oldPath: [Destination], to newPath: [Destination],
                           commit: @escaping ([Destination], Bool) -> Void) {
        // Back/dismiss requested while the opening zoom is still in flight:
        // reverse the same spring from its current progress instead of
        // snapping open and then closing.
        if let active, active.tab == tab, active.destination == oldPath.first,
           newPath == active.previousPath {
            active.target = newPath.isEmpty ? 0 : 1
            active.isScrubbing = false
            active.lastTick = CACurrentMediaTime()
            return
        }
        if active != nil {
            finishActiveImmediately()
        }
        guard UIDevice.current.userInterfaceIdiom == .phone,
              !UIAccessibility.isReduceMotionEnabled else {
            commit(newPath, true)
            return
        }
        if oldPath.isEmpty, newPath.count == 1,
           let source = SharedZoomSourceRegistry.shared.bestSource(for: newPath[0]) {
            startOpen(tab: tab, destination: newPath[0], source: source,
                      previousPath: oldPath, commit: commit)
            return
        }
        if oldPath.count == 1, newPath.isEmpty,
           let current = presented, current.tab == tab, current.destination == oldPath[0] {
            let source = SharedZoomSourceRegistry.shared.bestSource(for: current.destination,
                                                                    allowingHidden: true) ?? current.source
            startClose(tab: tab, destination: current.destination, source: source,
                       previousPath: newPath, commit: commit)
            return
        }
        // Plain navigation: make sure a previous zoom hand-off cannot leave the
        // destination opacity at 0 for the next normally pushed page.
        transitionState.hiddenDestination = nil
        revealModel.set(1, force: true)
        commit(newPath, true)
    }

    func cancelForSessionReset() {
        if let active {
            active.displayLink?.invalidate()
            active.displayLink = nil
            active.imageTask?.cancel()
            active.imageTask = nil
            active.source.visibility.hidden = false
            overlay(for: active.tab)?.clear(ifToken: active.token)
        }
        if let presented {
            presented.source.visibility.hidden = false
        }
        active = nil
        presented = nil
        zoomCommittedPaths.removeAll()
        transitionState.hiddenDestination = nil
        revealModel.set(1, force: true)
        for tab in overlays.keys { overlay(for: tab)?.clear() }
    }

    /// True while this tab/destination is owned by the shared-element
    /// transition (opening, open, or closing). Used by the detail navigation
    /// binding so a back/dismiss action is routed into the zoom close instead
    /// of popping the stack directly.
    func ownsPresentation(tab: IOSTab, destination: Destination) -> Bool {
        if let active {
            return active.tab == tab && active.destination == destination
        }
        return presented?.tab == tab && presented?.destination == destination
    }

    /// Consumed by PhoneTabStack right after the raw path state changes.
    func consumeZoomPath(tab: IOSTab, path: [Destination]) -> Bool {
        guard let pending = zoomCommittedPaths[tab] else { return false }
        zoomCommittedPaths.removeValue(forKey: tab)
        return pending == path
    }

    // MARK: Start

    private func startOpen(tab: IOSTab, destination: Destination,
                           source: SharedZoomSourceRegistry.Entry,
                           previousPath: [Destination],
                           commit: @escaping ([Destination], Bool) -> Void) {
        guard let overlay = overlay(for: tab), let sourceRect = sourceRect(for: source, in: overlay) else {
            transitionState.hiddenDestination = nil
            revealModel.set(1, force: true)
            commit([destination], true)
            return
        }
        let active = ActiveTransition(tab: tab, destination: destination, source: source,
                                      previousPath: previousPath, commit: commit)
        self.active = active
        active.target = 1
        active.progress = 0
        active.sourceRectLocal = sourceRect
        source.visibility.hidden = true
        transitionState.hiddenDestination = destination
        revealModel.set(0, force: true)

        let cachedImage = bestCachedImage(for: source.artworkURL)
        overlay.begin(token: active.token, frame: sourceRect,
                      cornerRadius: source.cornerRadius, image: cachedImage)
        loadHigherResolutionImageIfNeeded(for: active, source: source)
        zoomCommittedPaths[tab] = [destination]
        commit([destination], false)

        startDisplayLink(for: active, readyImmediately: false)
    }

    private func startClose(tab: IOSTab, destination: Destination,
                            source: SharedZoomSourceRegistry.Entry,
                            previousPath: [Destination],
                            commit: @escaping ([Destination], Bool) -> Void) {
        guard let overlay = overlay(for: tab) else {
            if let source = SharedZoomSourceRegistry.shared.bestSource(for: destination, allowingHidden: true) {
                source.visibility.hidden = false
            }
            presented = nil
            transitionState.hiddenDestination = nil
            revealModel.set(1, force: true)
            commit(previousPath, true)
            return
        }
        let targetFrame = SharedZoomDestinationRegistry.shared.frame(for: destination, in: overlay)
        let target: (rect: CGRect, cornerRadius: CGFloat)
        if let targetFrame {
            target = targetFrame
        } else {
            let fallback = fallbackTargetRect(for: destination, in: overlay)
            target = (fallback.0, fallback.1)
        }
        let active = ActiveTransition(tab: tab, destination: destination, source: source,
                                      previousPath: previousPath, commit: commit)
        self.active = active
        active.target = 0
        active.progress = 1
        active.sourceRectLocal = sourceRect(for: source, in: overlay) ?? target.rect
        active.targetRectLocal = target.rect
        active.targetCornerRadius = target.cornerRadius
        active.ready = true
        transitionState.hiddenDestination = destination

        let cachedImage = bestCachedImage(for: source.artworkURL)
        let initialFade: CGFloat = {
            if case .album = destination { return 1 }
            return 0
        }()
        overlay.begin(token: active.token, frame: target.rect,
                      cornerRadius: target.cornerRadius, image: cachedImage,
                      bottomFade: initialFade)
        loadHigherResolutionImageIfNeeded(for: active, source: source)

        startDisplayLink(for: active, readyImmediately: true)
    }

    private func startDisplayLink(for active: ActiveTransition, readyImmediately: Bool) {
        active.ready = readyImmediately
        active.waitFrames = 0
        active.lastTick = CACurrentMediaTime()
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.add(to: .main, forMode: .common)
        active.displayLink = link
    }

    private func loadHigherResolutionImageIfNeeded(for active: ActiveTransition,
                                                   source: SharedZoomSourceRegistry.Entry) {
        guard let url = source.artworkURL else { return }
        // Do not fetch an extra resolution when any cached cover candidate is
        // available: the destination page loads its own hero image, and the
        // morph only needs a sharp-enough cached bitmap for its ~0.4s flight.
        if bestCachedImage(for: url) != nil { return }
        let hiURL = url.absoluteString.resizedImageURL(768) ?? url
        let token = active.token
        active.imageTask = Task { @MainActor [weak self] in
            guard !Task.isCancelled else { return }
            guard let image = await ImageCache.shared.image(for: hiURL, priority: .normal) else { return }
            guard let self, let current = self.active, current.token == token else { return }
            self.overlay(for: current.tab)?.setImage(image)
        }
    }

    // MARK: Geometry / images

    private func sourceRect(for source: SharedZoomSourceRegistry.Entry,
                            in overlay: UIView) -> CGRect? {
        guard let anchor = source.anchor, anchor.window != nil else { return nil }
        let rect = anchor.convert(anchor.bounds, to: overlay)
        guard rect.width > 2, rect.height > 2 else { return nil }
        return rect
    }

    private func fallbackTargetRect(for destination: Destination, in overlay: UIView) -> (CGRect, CGFloat) {
        let bounds = overlay.bounds.width > 1 ? overlay.bounds : UIScreen.main.bounds
        let side = bounds.width
        if case .playlist = destination {
            let cover = min(bounds.width * 0.68, 300)
            let rect = CGRect(x: (bounds.width - cover) / 2,
                              y: max(overlay.safeAreaInsets.top + 92, 110),
                              width: cover, height: cover)
            return (rect, 12)
        }
        return (CGRect(x: 0, y: 0, width: side, height: side), 0)
    }

    private func bestCachedImage(for url: URL?) -> PlatformImage? {
        guard let url else { return nil }
        var candidates: [URL] = []
        for size in [1536, 1024, 768, 512, 384] {
            if let candidate = url.absoluteString.resizedImageURL(size) {
                candidates.append(candidate)
            }
        }
        candidates.append(url)
        var seen = Set<String>()
        for candidate in candidates where seen.insert(candidate.absoluteString).inserted {
            if let image = ImageCache.shared.cachedImage(for: candidate) {
                return image
            }
        }
        return nil
    }

    // MARK: Per-frame update

    @objc private func tick(_ link: CADisplayLink) {
        guard let active, active.displayLink === link else {
            link.invalidate()
            return
        }
        guard let overlay = overlay(for: active.tab) else {
            finishActiveImmediately()
            return
        }
        let now = CACurrentMediaTime()
        let dt = min(max(now - active.lastTick, 1.0 / 240.0), 1.0 / 30.0)
        active.lastTick = now

        if let sourceRect = sourceRect(for: active.source, in: overlay) {
            active.sourceRectLocal = sourceRect
        }
        if !active.ready {
            if let target = SharedZoomDestinationRegistry.shared.frame(for: active.destination, in: overlay) {
                active.targetRectLocal = target.rect
                active.targetCornerRadius = target.cornerRadius
                active.ready = true
            } else if active.waitFrames >= 8 {
                let fallback = fallbackTargetRect(for: active.destination, in: overlay)
                active.targetRectLocal = fallback.0
                active.targetCornerRadius = fallback.1
                active.ready = true
            } else {
                active.waitFrames += 1
                applyVisual(active, overlay: overlay)
                return
            }
        } else if let target = SharedZoomDestinationRegistry.shared.frame(for: active.destination, in: overlay) {
            active.targetRectLocal = target.rect
            active.targetCornerRadius = target.cornerRadius
        }

        guard active.ready else {
            applyVisual(active, overlay: overlay)
            return
        }

        if active.isScrubbing {
            applyVisual(active, overlay: overlay)
            return
        }

        integrateSpring(&active.progress, velocity: &active.velocity,
                        target: active.target, dt: dt)
        if abs(active.progress - active.target) < 0.002 && abs(active.velocity) < 0.03 {
            active.progress = active.target
            active.velocity = 0
            applyVisual(active, overlay: overlay)
            finishActive(active, opened: active.target >= 0.5)
            return
        }
        applyVisual(active, overlay: overlay)
    }

    private func integrateSpring(_ value: inout CGFloat, velocity: inout CGFloat,
                                 target: CGFloat, dt: CFTimeInterval) {
        // Critically-ish damped spring: reproduces the fluid AM zoom timing
        // while allowing velocity-preserving interruption/retargeting.
        let stiffness: CGFloat = 240
        let damping: CGFloat = 28
        let steps = max(1, Int(ceil(dt / (1.0 / 240.0))))
        let h = CGFloat(dt) / CGFloat(steps)
        for _ in 0..<steps {
            let acceleration = -stiffness * (value - target) - damping * velocity
            velocity += acceleration * h
            value += velocity * h
        }
        if value < -0.03 { value = -0.03; if velocity < 0 { velocity = 0 } }
        if value > 1.03 { value = 1.03; if velocity > 0 { velocity = 0 } }
    }

    private func applyVisual(_ active: ActiveTransition, overlay: SharedZoomOverlayView) {
        let p = active.progress
        let src = active.sourceRectLocal
        let dst = active.targetRectLocal
        let frame = CGRect(
            x: src.minX + (dst.minX - src.minX) * p,
            y: src.minY + (dst.minY - src.minY) * p,
            width: src.width + (dst.width - src.width) * p,
            height: src.height + (dst.height - src.height) * p
        )
        let corner = active.source.cornerRadius
            + (active.targetCornerRadius - active.source.cornerRadius) * p
        var bottomFade: CGFloat = 0
        if case .album = active.destination {
            bottomFade = min(max(p, 0), 1)
        }
        overlay.update(frame: frame, cornerRadius: corner, bottomFade: bottomFade)
        // Detail page fades in only after the cover has begun expanding and is
        // fully opaque before the cover arrives; the destination's own cover
        // artwork stays hidden until the floating cover hands off.
        revealModel.set(Double(albumSmoothstep(0.04, 0.82, p)))
    }

    // MARK: Pan / scrub

    func handlePan(_ recognizer: UIPanGestureRecognizer, token: UUID,
                   in overlay: SharedZoomOverlayView) {
        guard let active, active.token == token else { return }
        switch recognizer.state {
        case .began:
            active.isScrubbing = true
            active.panStartProgress = active.progress
            active.velocity = 0
            active.panLastTranslation = .zero
        case .changed:
            guard active.isScrubbing else { return }
            let translation = recognizer.translation(in: overlay)
            let direction = panDirection(for: active)
            let travel = panTravel(for: active)
            let projection = translation.x * direction.dx + translation.y * direction.dy
            let progress = active.panStartProgress + projection / travel
            active.progress = min(max(progress, 0), 1)
            active.panLastTranslation = translation
            applyVisual(active, overlay: overlay)
        case .ended, .cancelled, .failed:
            guard active.isScrubbing else { return }
            active.isScrubbing = false
            let velocityVector = recognizer.velocity(in: overlay)
            let direction = panDirection(for: active)
            let travel = panTravel(for: active)
            let projectedVelocity = (velocityVector.x * direction.dx + velocityVector.y * direction.dy) / travel
            let translation = recognizer.translation(in: overlay)
            if recognizer.state == .cancelled || recognizer.state == .failed {
                active.velocity = 0
                active.lastTick = CACurrentMediaTime()
                return
            }
            // A tap during the animation should not flip the transition's
            // direction; resume the current spring target.
            if hypot(translation.x, translation.y) < 8 && abs(projectedVelocity) < 0.05 {
                active.velocity = 0
                active.lastTick = CACurrentMediaTime()
                return
            }
            let projectedProgress = active.progress + projectedVelocity * 0.08
            var target: CGFloat = projectedProgress >= 0.5 ? 1 : 0
            if abs(projectedVelocity) > 0.8 {
                target = projectedVelocity > 0 ? 1 : 0
            }
            if active.progress > 0.86 { target = 1 }
            if active.progress < 0.14 { target = 0 }
            active.target = target
            active.velocity = max(-6, min(6, projectedVelocity))
            active.lastTick = CACurrentMediaTime()
        default:
            break
        }
    }

    private func panDirection(for active: ActiveTransition) -> CGVector {
        let src = active.sourceRectLocal
        let dst = active.targetRectLocal
        let dx = dst.midX - src.midX
        let dy = dst.midY - src.midY
        let length = sqrt(dx * dx + dy * dy)
        if length > 24 {
            return CGVector(dx: dx / length, dy: dy / length)
        }
        return CGVector(dx: 0, dy: -1)
    }

    private func panTravel(for active: ActiveTransition) -> CGFloat {
        let src = active.sourceRectLocal
        let dst = active.targetRectLocal
        let distance = hypot(dst.midX - src.midX, dst.midY - src.midY)
        return max(140, min(320, distance * 0.85))
    }

    // MARK: Finish / cancel

    private func finishActive(_ active: ActiveTransition, opened: Bool) {
        guard self.active === active else { return }
        active.displayLink?.invalidate()
        active.displayLink = nil
        active.imageTask?.cancel()
        active.imageTask = nil
        let overlay = overlay(for: active.tab)
        overlay?.isUserInteractionEnabled = false

        let token = active.token
        let tab = active.tab
        if opened {
            transitionState.hiddenDestination = nil
            revealModel.set(1, force: true)
            presented = Presented(tab: tab, destination: active.destination, source: active.source)
            self.active = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.04) { [weak self] in
                guard let self, self.active == nil, self.presented?.destination == active.destination else { return }
                self.overlay(for: tab)?.clear(ifToken: token)
            }
        } else {
            active.source.visibility.hidden = false
            revealModel.set(0, force: true)
            transitionState.hiddenDestination = nil
            zoomCommittedPaths[active.tab] = active.previousPath
            active.commit(active.previousPath, false)
            self.active = nil
            presented = nil
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self, self.active == nil else { return }
                self.overlay(for: tab)?.clear(ifToken: token)
                self.revealModel.set(1, force: true)
            }
        }
    }

    private func finishActiveImmediately() {
        guard let active else { return }
        let opened = active.target >= 0.5
        active.progress = active.target
        if let overlay = overlay(for: active.tab) {
            applyVisual(active, overlay: overlay)
        }
        finishActive(active, opened: opened)
    }
}

// MARK: - Phone double-stack navigation host

/// iPhone navigation keeps the root page mounted in its own stack and shows
/// destinations in a second stack above it. That gives the transition a live
/// root page underneath (no full-screen snapshots), lets the destination fade
/// with real opacity, and lets a closing transition be cancelled without
/// tearing down or resetting the page behind it.
struct PhoneTabStack<Content: View>: View {
    let tab: IOSTab
    let path: Binding<[Destination]>
    let content: Content

    /// Path currently shown by the detail NavigationStack. Zoom transitions
    /// swap this without animation; ordinary top-level pushes/pops animate the
    /// NavigationStack normally.
    @State private var navPath: [Destination] = []
    @State private var hasAppeared = false

    init(tab: IOSTab, path: Binding<[Destination]>, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.path = path
        self.content = content()
    }

    var body: some View {
        let rawPath = path.wrappedValue
        let atRoot = rawPath.isEmpty
        ZStack {
            NavigationStack(path: rootPathBinding) {
                content
                    .appDestinations()
            }
            .environment(\.tabRootActive, atRoot)
            .allowsHitTesting(atRoot)
            .accessibilityHidden(!atRoot)

            // Detail stack stays mounted so ordinary pushes animate like a
            // regular NavigationStack; its root is transparent and ignores
            // touches while empty.
            SharedZoomRevealContainer {
                NavigationStack(path: detailPathBinding) {
                    Color.clear
                        .toolbar(.hidden, for: .navigationBar)
                        .appDestinations()
                }
            }
            .environment(\.tabRootActive, false)
            .allowsHitTesting(!navPath.isEmpty)
            .accessibilityHidden(navPath.isEmpty)

            SharedZoomOverlayHost(tab: tab)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .ignoresSafeArea()
        }
        .onAppear {
            if !hasAppeared {
                hasAppeared = true
                if navPath != rawPath {
                    var transaction = Transaction()
                    transaction.disablesAnimations = true
                    withTransaction(transaction) { navPath = rawPath }
                }
            }
        }
        .onChange(of: path.wrappedValue) { newPath in
            syncNavPath(to: newPath)
        }
    }

    private func syncNavPath(to newPath: [Destination]) {
        guard navPath != newPath else { return }
        if SharedZoomCoordinator.shared.consumeZoomPath(tab: tab, path: newPath) {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { navPath = newPath }
            return
        }
        if newPath.isEmpty || navPath.isEmpty {
            // Ordinary top-level push or pop: animate inside the detail stack,
            // which slides over the root page just like a normal push.
            withAnimation(.easeInOut(duration: 0.32)) {
                navPath = newPath
            }
        } else {
            // Nested navigation write that reached us before the detail
            // binding updated; keep the stack in sync without adding motion.
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { navPath = newPath }
        }
    }

    /// The root stack always stays at its root. NavigationLink taps write the
    /// pushed path into the shared binding, where the coordinator intercepts
    /// it; destinations are rendered by the detail stack above.
    private var rootPathBinding: Binding<[Destination]> {
        Binding(get: { [] }, set: { newValue in
            guard newValue != path.wrappedValue else { return }
            path.wrappedValue = newValue
        })
    }

    private var detailPathBinding: Binding<[Destination]> {
        Binding(get: { navPath }, set: { newValue in
            let old = navPath
            guard newValue != old else { return }
            // A zoom-owned destination asks to pop (back button / dismiss):
            // hand it to the coordinator so the cover shrinks back to its card
            // instead of the detail stack popping on its own.
            if old.count == 1, newValue.isEmpty,
               SharedZoomCoordinator.shared.ownsPresentation(tab: tab, destination: old[0]) {
                path.wrappedValue = []
                return
            }
            navPath = newValue
            if path.wrappedValue != newValue {
                path.wrappedValue = newValue
            }
        })
    }
}

#else
// Cross-platform stubs: shared views compile on macOS/iPad builds too; the
// interactive phone transition only exists on iOS.
@MainActor
final class SharedZoomVisibility: ObservableObject {
    @Published var hidden = false
}

struct SharedZoomVisibilityObserver<Content: View>: View {
    @ObservedObject var visibility: SharedZoomVisibility
    let content: Content

    init(visibility: SharedZoomVisibility, @ViewBuilder content: () -> Content) {
        self.visibility = visibility
        self.content = content()
    }

    var body: some View {
        content.opacity(visibility.hidden ? 0 : 1)
    }
}

struct SharedZoomOptionalVisibility<Content: View>: ViewModifier {
    let visibility: SharedZoomVisibility?
    @ViewBuilder let content: (Content) -> Content

    init(visibility: SharedZoomVisibility?, @ViewBuilder content: @escaping (Content) -> Content) {
        self.visibility = visibility
        self.content = content
    }

    func body(content base: Content) -> some View {
        if let visibility {
            SharedZoomVisibilityObserver(visibility: visibility) { content(base) }
        } else {
            content(base)
        }
    }
}

extension View {
    func sharedZoomSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }
    func sharedZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }
    func sharedZoomSource(playlistID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }
    func sharedZoomDestination(destination: Destination, cornerRadius: CGFloat) -> some View { self }
    func sharedZoomDestinationHidesContent(destination: Destination) -> some View { self }
    func sharedZoomDestinationAnchor(destination: Destination, cornerRadius: CGFloat) -> some View { self }
}
#endif
