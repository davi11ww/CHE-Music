import SwiftUI

private struct SharedZoomCloseActionKey: EnvironmentKey {
    static let defaultValue: (() -> Void)? = nil
}

extension EnvironmentValues {
    var sharedZoomCloseAction: (() -> Void)? {
        get { self[SharedZoomCloseActionKey.self] }
        set { self[SharedZoomCloseActionKey.self] = newValue }
    }
}

#if os(iOS)
import UIKit
import QuartzCore

private struct SharedZoomTabKey: EnvironmentKey {
    static let defaultValue: IOSTab? = nil
}

extension EnvironmentValues {
    fileprivate var sharedZoomTab: IOSTab? {
        get { self[SharedZoomTabKey.self] }
        set { self[SharedZoomTabKey.self] = newValue }
    }
}

// MARK: - State shared with SwiftUI views

/// Source cards are never hidden by the engine; kept for card API compatibility.
final class SharedZoomVisibility: ObservableObject {
    @Published var hidden = false
}

/// Binary hand-off flag: destination hero artwork hidden only while flying.
final class SharedZoomTransitionState: ObservableObject {
    static let shared = SharedZoomTransitionState()
    @Published var hiddenDestination: Destination?
    private init() {}
}

/// Per-frame detail chrome alpha (one Equatable struct -> one emission/frame).
final class SharedZoomChromeModel: ObservableObject {
    static let shared = SharedZoomChromeModel()
    struct State: Equatable {
        var destination: Destination?
        var alpha: Double = 1
    }
    @Published private(set) var state = State()
    private init() {}

    func set(destination: Destination?, alpha: Double, force: Bool = false) {
        let clamped = min(max(alpha, 0), 1)
        guard force || state.destination != destination || abs(state.alpha - clamped) >= 0.002 else { return }
        state = State(destination: destination, alpha: clamped)
    }

    func reset() {
        if state.destination != nil || state.alpha != 1 {
            state = State(destination: nil, alpha: 1)
        }
    }
}

// MARK: - Source / destination registries

final class SharedZoomSourceRegistry {
    static let shared = SharedZoomSourceRegistry()

    final class Entry {
        weak var anchor: UIView?
        let destination: Destination
        let tab: IOSTab?
        let visibility: SharedZoomVisibility
        let cornerRadius: CGFloat
        let artworkURL: URL?

        init(anchor: UIView?, destination: Destination, tab: IOSTab?,
             visibility: SharedZoomVisibility, cornerRadius: CGFloat, artworkURL: URL?) {
            self.anchor = anchor
            self.destination = destination
            self.tab = tab
            self.visibility = visibility
            self.cornerRadius = cornerRadius
            self.artworkURL = artworkURL
        }
    }

    private var entries: [ObjectIdentifier: Entry] = [:]
    private init() {}

    func register(view: UIView, destination: Destination, visibility: SharedZoomVisibility,
                  cornerRadius: CGFloat, artworkURL: URL?, tab: IOSTab?) {
        entries[ObjectIdentifier(view)] = Entry(
            anchor: view, destination: destination, tab: tab, visibility: visibility,
            cornerRadius: cornerRadius, artworkURL: artworkURL)
        if case .album(let id) = destination {
            AlbumTransitionSeedStore.shared.register(albumID: id, artworkURL: artworkURL)
        }
    }

    func unregister(view: UIView) {
        entries.removeValue(forKey: ObjectIdentifier(view))
    }

    private func isVisibleInHierarchy(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let v = current {
            if v.isHidden || v.alpha < 0.05 { return false }
            if v is UIWindow { break }
            current = v.superview
        }
        return true
    }

    func frame(of entry: Entry, in overlay: UIView) -> CGRect? {
        guard let anchor = entry.anchor, anchor.window != nil, isVisibleInHierarchy(anchor) else { return nil }
        let rect = anchor.convert(anchor.bounds, to: overlay)
        guard rect.width > 2, rect.height > 2, rect.width.isFinite, rect.height.isFinite else { return nil }
        return rect
    }

    func bestEntry(for destination: Destination, tab: IOSTab?,
                   allowingHidden: Bool, in overlay: UIView) -> Entry? {
        let screen = UIScreen.main.bounds
        var best: Entry?
        var bestArea: CGFloat = 0
        var fallback: Entry?
        var fallbackArea: CGFloat = 0
        var staleKeys: [ObjectIdentifier] = []

        for (key, entry) in entries {
            guard entry.anchor != nil else {
                staleKeys.append(key)
                continue
            }
            guard entry.destination == destination else { continue }
            guard allowingHidden || !entry.visibility.hidden else { continue }
            guard let rect = frame(of: entry, in: overlay) else { continue }
            let visible = rect.intersection(screen)
            guard !visible.isNull, visible.width > 2, visible.height > 2 else { continue }
            let area = visible.width * visible.height
            if entry.tab == nil || entry.tab == tab {
                if area > bestArea {
                    bestArea = area
                    best = entry
                }
            } else if area > fallbackArea {
                fallbackArea = area
                fallback = entry
            }
        }
        for key in staleKeys { entries.removeValue(forKey: key) }
        return best ?? fallback
    }
}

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
        entries[ObjectIdentifier(view)] = Entry(
            anchor: view, destination: destination, cornerRadius: cornerRadius)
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
            guard rect.width > 2, rect.height > 2, rect.width.isFinite, rect.height.isFinite else { continue }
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

// MARK: - Source / destination views & modifiers

final class SharedZoomSourceAnchorUIView: UIView {
    var destination: Destination?
    var visibility: SharedZoomVisibility?
    var tab: IOSTab?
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
        if window != nil { registerIfNeeded() } else { unregister() }
    }

    func update(destination: Destination?, visibility: SharedZoomVisibility?,
                cornerRadius: CGFloat, artworkURL: URL?, tab: IOSTab?) {
        let changed = self.destination != destination
            || self.visibility !== visibility
            || self.tab != tab
            || self.cornerRadius != cornerRadius
            || self.artworkURL != artworkURL
        self.destination = destination
        self.visibility = visibility
        self.tab = tab
        self.cornerRadius = cornerRadius
        self.artworkURL = artworkURL
        guard window != nil else { return }
        if changed {
            unregister()
            registerIfNeeded()
        } else if destination != nil {
            registerIfNeeded()
        }
    }

    private func registerIfNeeded() {
        guard !registered, let destination, let visibility else { return }
        SharedZoomSourceRegistry.shared.register(
            view: self, destination: destination, visibility: visibility,
            cornerRadius: cornerRadius, artworkURL: artworkURL, tab: tab)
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
    @Environment(\.sharedZoomTab) private var environmentTab

    func makeUIView(context: Context) -> SharedZoomSourceAnchorUIView {
        let view = SharedZoomSourceAnchorUIView()
        view.update(destination: destination, visibility: visibility,
                    cornerRadius: cornerRadius, artworkURL: artworkURL, tab: environmentTab)
        return view
    }

    func updateUIView(_ uiView: SharedZoomSourceAnchorUIView, context: Context) {
        uiView.update(destination: destination, visibility: visibility,
                      cornerRadius: cornerRadius, artworkURL: artworkURL, tab: environmentTab)
    }

    static func dismantleUIView(_ uiView: SharedZoomSourceAnchorUIView, coordinator: ()) {
        uiView.update(destination: nil, visibility: nil, cornerRadius: 0, artworkURL: nil, tab: nil)
    }
}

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
        if window != nil { registerIfNeeded() } else { unregister() }
    }

    func update(destination: Destination?, cornerRadius: CGFloat) {
        let changed = self.destination != destination || self.cornerRadius != cornerRadius
        self.destination = destination
        self.cornerRadius = cornerRadius
        guard window != nil else { return }
        if changed {
            unregister()
            registerIfNeeded()
        } else if destination != nil {
            registerIfNeeded()
        }
    }

    private func registerIfNeeded() {
        guard !registered, let destination else { return }
        SharedZoomDestinationRegistry.shared.register(
            view: self, destination: destination, cornerRadius: cornerRadius)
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
    let visibility: SharedZoomVisibility?
    @StateObject private var fallbackVisibility = SharedZoomVisibility()

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone, let destination {
            content
                .background {
                    SharedZoomSourceAnchorView(
                        destination: destination,
                        visibility: visibility ?? fallbackVisibility,
                        cornerRadius: cornerRadius,
                        artworkURL: artworkURL)
                    .allowsHitTesting(false)
                }
        } else {
            content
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

private struct SharedZoomPageChromeModifier: ViewModifier {
    let destination: Destination
    @ObservedObject private var model = SharedZoomChromeModel.shared

    @ViewBuilder
    func body(content: Content) -> some View {
        if UIDevice.current.userInterfaceIdiom == .phone {
            let alpha = (model.state.destination == destination) ? model.state.alpha : 1.0
            content
                .opacity(alpha)
                .transaction { $0.disablesAnimations = true }
        } else {
            content
        }
    }
}

extension View {
    func sharedZoomSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        modifier(SharedZoomSourceModifier(destination: destination, cornerRadius: cornerRadius,
                                          artworkURL: artworkURL, visibility: visibility))
    }

    func sharedZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        sharedZoomSource(destination: albumID.map { .album($0) }, cornerRadius: cornerRadius,
                         artworkURL: artworkURL, visibility: visibility)
    }

    func sharedZoomSource(playlistID: Int?, cornerRadius: CGFloat = 14,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View {
        sharedZoomSource(destination: playlistID.map { .playlist($0) }, cornerRadius: cornerRadius,
                         artworkURL: artworkURL, visibility: visibility)
    }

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

    func sharedZoomPageChrome(destination: Destination) -> some View {
        modifier(SharedZoomPageChromeModifier(destination: destination))
    }
}


// MARK: - Window-level non-interactive overlay (single flying cover)

enum SharedZoomOverlayWindow {
    private static weak var currentOverlay: UIView?
    private static weak var currentMorph: UIView?

    static var morphView: UIView? { currentMorph }

    static func overlayView(createIfNeeded: Bool = true) -> UIView? {
        if let existing = currentOverlay {
            if existing.superview == nil, createIfNeeded, let window = keyWindow() {
                existing.frame = window.bounds
                window.addSubview(existing)
            }
            return existing
        }
        guard createIfNeeded, let window = keyWindow() else { return nil }
        let overlay = UIView(frame: window.bounds)
        overlay.backgroundColor = .clear
        overlay.isOpaque = false
        overlay.isUserInteractionEnabled = false
        overlay.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        window.addSubview(overlay)
        currentOverlay = overlay
        return overlay
    }

    static func bringToFront() {
        guard let overlay = overlayView() else { return }
        overlay.superview?.bringSubviewToFront(overlay)
        overlay.isHidden = false
    }

    static func ensureMorph() -> UIView {
        guard let overlay = SharedZoomOverlayWindow.overlayView() else { return UIView(frame: .zero) }
        overlay.isHidden = false
        overlay.superview?.bringSubviewToFront(overlay)
        if let existing = currentMorph, existing.superview === overlay {
            overlay.bringSubviewToFront(existing)
            return existing
        }
        let view = UIView(frame: .zero)
        view.isUserInteractionEnabled = false
        view.clipsToBounds = true
        view.layer.cornerCurve = .continuous
        view.layer.masksToBounds = true
        view.layer.shadowOpacity = 0
        view.backgroundColor = .clear
        let imageView = UIImageView(frame: view.bounds)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.isUserInteractionEnabled = false
        view.addSubview(imageView)
        overlay.addSubview(view)
        currentMorph = view
        return view
    }

    static func clearOverlay() {
        if let morph = currentMorph {
            morph.removeFromSuperview()
            currentMorph = nil
        }
        currentOverlay?.isHidden = true
    }

    private static func keyWindow() -> UIWindow? {
        let scenes = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
        for scene in scenes {
            if let key = scene.windows.first(where: { $0.isKeyWindow }) { return key }
            if let main = scene.windows.first(where: { !$0.isHidden }) { return main }
        }
        return nil
    }
}

// MARK: - SharedZoomCoordinator

final class SharedZoomCoordinator: NSObject {
    static let shared = SharedZoomCoordinator()

    final class TabBridge {
        var currentStack: () -> [Destination] = { [] }
        var applyStack: (_ path: [Destination], _ animated: Bool) -> Void = { _, _ in }
    }

    enum GestureMode { case edge, screen }

    private enum ScrubOwner { case none, edge, screen }

    private struct ActiveZoom {
        let id: UUID
        let tab: IOSTab
        let destination: Destination
        var progress: CGFloat
        var velocity: CGFloat
        var target: CGFloat
        var animating: Bool
        var sourceRect: CGRect
        var sourceRadius: CGFloat
        var destRect: CGRect
        var destRadius: CGFloat
        var elapsed: TimeInterval
        var lastTimestamp: CFTimeInterval
        var hasHighResImage: Bool
    }

    private var bridges: [IOSTab: TabBridge] = [:]
    private var active: ActiveZoom?
    private var displayLink: CADisplayLink?
    private var scrubOwner: ScrubOwner = .none
    private var scrubStartProgress: CGFloat = 1
    private var smoothScrubVelocity: CGFloat = 0
    private var isFinishing = false

    private let springStiffness: CGFloat = 270
    private let springDamping: CGFloat = 33

    private override init() { super.init() }

    func registerBridge(for tab: IOSTab, bridge: TabBridge) {
        bridges[tab] = bridge
    }

    func unregisterBridge(for tab: IOSTab, bridge: TabBridge) {
        if bridges[tab] === bridge {
            if active?.tab == tab { finishImmediately(tab: tab) }
            bridges[tab] = nil
        }
    }

    func cancelForSessionReset() {
        stopDisplayLink()
        active = nil
        scrubOwner = .none
        smoothScrubVelocity = 0
        SharedZoomTransitionState.shared.hiddenDestination = nil
        SharedZoomChromeModel.shared.reset()
        SharedZoomOverlayWindow.clearOverlay()
    }

    private func isZoomableDestination(_ dest: Destination) -> Bool {
        switch dest {
        case .album, .playlist: return true
        default: return false
        }
    }

    func ownsPresentation(tab: IOSTab, destination: Destination) -> Bool {
        guard let stack = bridgeStack(tab: tab), stack.count == 1, stack.first == destination else { return false }
        return isZoomableDestination(destination)
    }

    func hasActiveTransition(for tab: IOSTab) -> Bool {
        active?.tab == tab
    }

    func canBeginInteractiveEdgeClose(for tab: IOSTab) -> Bool {
        if active != nil { return false }
        guard let stack = bridges[tab]?.currentStack(),
              stack.count == 1, let top = stack.first else { return false }
        return ownsPresentation(tab: tab, destination: top)
    }

    func requestPathChange(tab: IOSTab, from oldValue: [Destination], to newValue: [Destination],
                           commit: @escaping ([Destination], Bool) -> Void) {
        guard oldValue != newValue else { return }
        guard bridges[tab] != nil else {
            commit(newValue, true)
            return
        }
        if oldValue.isEmpty, newValue.count == 1, let dest = newValue.first,
           isZoomableDestination(dest), canStartZoomOpen(for: dest, tab: tab) {
            beginOpen(destination: dest, tab: tab)
            return
        }
        if newValue.isEmpty, oldValue.count == 1, let top = oldValue.first,
           ownsPresentation(tab: tab, destination: top) {
            beginClose(tab: tab, destination: top, commitFallback: { commit([], false) })
            return
        }
        commit(newValue, true)
        bridges[tab]?.applyStack(newValue, true)
    }

    func handleStackBindingChange(tab: IOSTab, proposed newValue: [Destination],
                                  current oldValue: [Destination],
                                  apply: @escaping ([Destination], Bool) -> Void) {
        guard newValue != oldValue else { return }
        if newValue.isEmpty, oldValue.count == 1, let top = oldValue.first, isZoomableDestination(top) {
            if active?.tab == tab {
                // Reaching a second close trigger while already closing: ignore.
                return
            }
            beginClose(tab: tab, destination: top, commitFallback: { apply([], false) })
            return
        }
        if oldValue.isEmpty, newValue.count == 1, let dest = newValue.first,
           isZoomableDestination(dest), canStartZoomOpen(for: dest, tab: tab) {
            beginOpen(destination: dest, tab: tab)
            return
        }
        applyStackFromCoordinator(tab: tab, path: newValue, animated: true)
    }

    func applyStackFromCoordinator(tab: IOSTab, path newValue: [Destination], animated: Bool) {
        bridges[tab]?.applyStack(newValue, animated)
    }

    func handleExternalRawPathChange(tab: IOSTab, newValue: [Destination]) {
        guard let current = bridges[tab]?.currentStack(), current != newValue else { return }
        if active?.tab == tab { finishImmediately(tab: tab) }
        if current.isEmpty, newValue.count == 1, let dest = newValue.first,
           isZoomableDestination(dest), canStartZoomOpen(for: dest, tab: tab) {
            beginOpen(destination: dest, tab: tab)
            return
        }
        if bridges[tab]?.currentStack() != newValue {
            bridges[tab]?.applyStack(newValue, false)
        }
    }

    func closeRequested(tab: IOSTab, destination: Destination?) {
        if let current = active, current.tab == tab {
            retargetClose()
            return
        }
        guard let target = destination ?? bridges[tab]?.currentStack().last else { return }
        beginClose(tab: tab, destination: target, commitFallback: { [weak self] in
            guard let self else { return }
            let stack = self.bridges[tab]?.currentStack() ?? []
            self.bridges[tab]?.applyStack(stack.isEmpty ? [] : Array(stack.dropLast()), false)
        })
    }

    // MARK: Lifecycle: open & close

    private func canStartZoomOpen(for destination: Destination, tab: IOSTab) -> Bool {
        guard UIDevice.current.userInterfaceIdiom == .phone, bridges[tab] != nil else { return false }
        guard let overlay = SharedZoomOverlayWindow.overlayView() else { return false }
        return SharedZoomSourceRegistry.shared.bestEntry(
            for: destination, tab: tab, allowingHidden: true, in: overlay) != nil
    }

    private func defaultDestinationFrame(in overlay: UIView, for destination: Destination) -> (CGRect, CGFloat) {
        let bounds = overlay.bounds
        switch destination {
        case .album:
            let side = bounds.width
            return (CGRect(x: 0, y: 0, width: side, height: side), 0)
        default:
            let side = min(bounds.width * 0.68, 300)
            return (CGRect(x: (bounds.width - side) / 2, y: 160, width: side, height: side), 12)
        }
    }

    private func cachedArtworkImage(url: URL?) -> UIImage? {
        if let url, let cached = ImageCache.shared.cachedImage(for: url) { return cached }
        guard let raw = url?.absoluteString else { return nil }
        for size in [1024, 768, 512, 384, 192] {
            if let candidate = raw.resizedImageURL(size),
               let cached = ImageCache.shared.cachedImage(for: candidate) {
                return cached
            }
        }
        return nil
    }

    private func preferredArtworkURL(for destination: Destination, fallback: URL?) -> URL? {
        switch destination {
        case .album(let id):
            if let item = PlatformCatalogStore.shared.catalog.albums[id], let cover = item.coverURL {
                return cover
            }
            return AlbumTransitionSeedStore.shared.artworkURL(for: id) ?? fallback
        default:
            return fallback
        }
    }

    private func beginOpen(destination: Destination, tab: IOSTab) {
        guard let bridge = bridges[tab] else { return }
        if active != nil { finishImmediately(tab: tab) }
        guard let overlay = SharedZoomOverlayWindow.overlayView() else {
            bridge.applyStack([destination], true)
            return
        }
        let screen = UIScreen.main.bounds
        var sourceRect = CGRect(x: screen.width * 0.5 - 70, y: screen.height * 0.3, width: 140, height: 140)
        var sourceRadius: CGFloat = Theme.Radius.cover
        var artworkURL: URL?
        var sourceImage: UIImage?

        if let entry = SharedZoomSourceRegistry.shared.bestEntry(
            for: destination, tab: tab, allowingHidden: true, in: overlay),
           let rect = SharedZoomSourceRegistry.shared.frame(of: entry, in: overlay) {
            sourceRect = rect
            sourceRadius = entry.cornerRadius
            artworkURL = entry.artworkURL
            sourceImage = cachedArtworkImage(url: entry.artworkURL)
        }
        if sourceImage == nil, case .album(let id) = destination {
            sourceImage = AlbumTransitionSeedStore.cachedSeed(albumID: id)?.image
        }

        let destInfo = SharedZoomDestinationRegistry.shared.frame(for: destination, in: overlay)
        let destFrame = destInfo?.rect ?? defaultDestinationFrame(in: overlay, for: destination).0
        let destRadius = (destInfo?.cornerRadius) ?? defaultDestinationFrame(in: overlay, for: destination).1
        let hiURL = preferredArtworkURL(for: destination, fallback: artworkURL)

        bridge.applyStack([destination], false)
        SharedZoomOverlayWindow.bringToFront()
        SharedZoomTransitionState.shared.hiddenDestination = destination
        SharedZoomChromeModel.shared.set(destination: destination, alpha: chromeAlpha(at: 0), force: true)

        let token = UUID()
        active = ActiveZoom(
            id: token, tab: tab, destination: destination,
            progress: 0, velocity: 0, target: 1, animating: true,
            sourceRect: sourceRect, sourceRadius: sourceRadius,
            destRect: destFrame, destRadius: destRadius,
            elapsed: 0, lastTimestamp: 0, hasHighResImage: false)
        loadMorphArtwork(hiURL: hiURL, fallback: sourceImage, token: token)
        applyVisuals(progress: 0)
        startDisplayLink()
    }

    private func beginClose(tab: IOSTab, destination: Destination, commitFallback: (() -> Void)? = nil) {
        guard let bridge = bridges[tab] else {
            commitFallback?()
            return
        }
        if var current = active, current.tab == tab, current.destination == destination {
            current.target = 0
            current.animating = true
            active = current
            startDisplayLink()
            return
        }
        if active != nil { finishImmediately() }

        let stack = bridge.currentStack()
        guard stack.last == destination else {
            bridge.applyStack([], false)
            return
        }
        guard let overlay = SharedZoomOverlayWindow.overlayView() else {
            commitFallback?()
            return
        }
        SharedZoomOverlayWindow.bringToFront()

        var sourceRect: CGRect?
        var sourceRadius: CGFloat = Theme.Radius.cover
        var artworkURL: URL?
        if let entry = SharedZoomSourceRegistry.shared.bestEntry(
            for: destination, tab: tab, allowingHidden: true, in: overlay),
           let rect = SharedZoomSourceRegistry.shared.frame(of: entry, in: overlay) {
            sourceRect = rect
            sourceRadius = entry.cornerRadius
            artworkURL = entry.artworkURL
        }
        if sourceRect == nil {
            let screen = UIScreen.main.bounds
            sourceRect = CGRect(x: screen.width * 0.5 - 60, y: screen.height * 0.28, width: 120, height: 120)
        }

        let destInfo = SharedZoomDestinationRegistry.shared.frame(for: destination, in: overlay)
        let destFrame = destInfo?.rect ?? defaultDestinationFrame(in: overlay, for: destination).0
        let destRadius = (destInfo?.cornerRadius) ?? defaultDestinationFrame(in: overlay, for: destination).1
        let hiURL = preferredArtworkURL(for: destination, fallback: artworkURL)
        let startImage = highResDetailImage(for: destination, hiURL: hiURL)

        SharedZoomTransitionState.shared.hiddenDestination = destination
        SharedZoomChromeModel.shared.set(destination: destination, alpha: chromeAlpha(at: 1), force: true)

        let token = UUID()
        active = ActiveZoom(
            id: token, tab: tab, destination: destination,
            progress: 1, velocity: 0, target: 0, animating: true,
            sourceRect: sourceRect!, sourceRadius: sourceRadius,
            destRect: destFrame, destRadius: destRadius,
            elapsed: 0, lastTimestamp: 0, hasHighResImage: startImage != nil)
        scrubOwner = .none
        loadMorphArtwork(hiURL: hiURL, fallback: startImage, token: token)
        applyVisuals(progress: 1)
        startDisplayLink()
    }

    private func highResDetailImage(for destination: Destination, hiURL: URL?) -> UIImage? {
        if let raw = hiURL?.absoluteString {
            for size in [1536, 1024, 512] {
                if let url = raw.resizedImageURL(size),
                   let img = ImageCache.shared.cachedImage(for: url) {
                    return img
                }
            }
        }
        if case .album(let id) = destination {
            return AlbumTransitionSeedStore.cachedSeed(albumID: id)?.image
        }
        return nil
    }

    private func loadMorphArtwork(hiURL: URL?, fallback: UIImage?, token: UUID) {
        let morph = SharedZoomOverlayWindow.ensureMorph()
        guard let imageView = morph.subviews.compactMap({ $0 as? UIImageView }).first else { return }
        imageView.image = fallback
        guard let hiURL else { return }
        if let cached = ImageCache.shared.cachedImage(for: hiURL) {
            imageView.image = cached
            if var current = active, current.id == token {
                current.hasHighResImage = true
                active = current
            }
            return
        }
        Task { @MainActor [weak self] in
            let fetched = await ImageCache.shared.image(for: hiURL, priority: .urgent)
            guard let self, let image = fetched, var current = self.active,
                  current.id == token, !current.hasHighResImage,
                  let morph = SharedZoomOverlayWindow.morphView,
                  let view = morph.subviews.compactMap({ $0 as? UIImageView }).first else { return }
            UIView.transition(with: view, duration: 0.12,
                              options: [.transitionCrossDissolve, .allowUserInteraction, .beginFromCurrentState]) {
                view.image = image
            }
            current.hasHighResImage = true
            self.active = current
        }
    }

    // MARK: Gesture scrubbing (interruptible from any point)

    func beginEdgeInteractiveClose(tab: IOSTab) -> Bool {
        guard canBeginInteractiveEdgeClose(for: tab),
              let top = bridges[tab]?.currentStack().first else { return false }
        beginClose(tab: tab, destination: top)
        guard var current = active, current.tab == tab else { return false }
        current.animating = false
        current.velocity = 0
        active = current
        scrubOwner = .edge
        scrubStartProgress = current.progress
        smoothScrubVelocity = 0
        return true
    }

    func beginScreenScrub() {
        guard active != nil, scrubOwner == .none else { return }
        startScrub(withOwner: .screen)
    }

    func updateScrub(translation: CGPoint, velocity: CGPoint, mode: GestureMode) {
        guard active != nil else { return }
        switch mode {
        case .edge where scrubOwner != .edge:
            if scrubOwner == .screen { return }
            startScrub(withOwner: .edge)
        case .screen where scrubOwner != .screen:
            if scrubOwner == .edge { return }
            startScrub(withOwner: .screen)
        default:
            break
        }
        guard var current = active else { return }
        let travel = max(220, UIScreen.main.bounds.width * 0.72)
        let delta = -(translation.x + translation.y) / travel
        let nextP = min(max(scrubStartProgress + delta, 0), 1)
        guard nextP.isFinite else { return }
        smoothScrubVelocity = 0.65 * smoothScrubVelocity + 0.35 * (-(velocity.x + velocity.y) / travel)
        current.progress = nextP
        current.velocity = smoothScrubVelocity
        active = current
        applyVisuals(progress: nextP)
    }

    func endInteractiveScrub(velocity: CGPoint) {
        guard var current = active else { return }
        let travel = max(220, UIScreen.main.bounds.width * 0.72)
        let pVelocity = -(velocity.x + velocity.y) / travel
        let projected = current.progress + pVelocity * 0.18
        current.target = projected >= 0.5 ? 1 : 0
        current.animating = true
        current.velocity = min(max(pVelocity, -8), 8)
        active = current
        scrubOwner = .none
        smoothScrubVelocity = 0
        startDisplayLink()
    }

    private func startScrub(withOwner owner: ScrubOwner) {
        guard var current = active else { return }
        current.animating = false
        current.velocity = 0
        active = current
        scrubOwner = owner
        scrubStartProgress = current.progress
        smoothScrubVelocity = 0
    }

    private func retargetClose() {
        guard var current = active else { return }
        current.target = 0
        current.animating = true
        active = current
        scrubOwner = .none
        startDisplayLink()
    }

    // MARK: Display link & rendering

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(displayLinkStep(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func displayLinkStep(_ link: CADisplayLink) {
        guard var current = active else {
            stopDisplayLink()
            return
        }
        let now = link.timestamp
        let dt = current.lastTimestamp > 0 ? min(max(now - current.lastTimestamp, 0), 0.05) : (1.0 / 60.0)
        current.lastTimestamp = now
        current.elapsed += dt

        if current.animating {
            let subDt = dt / 4
            for _ in 0..<4 {
                let acceleration = springStiffness * (current.target - current.progress) - springDamping * current.velocity
                current.velocity += acceleration * subDt
                current.progress += current.velocity * subDt
            }
            current.progress = min(max(current.progress, 0), 1)
        }

        active = current
        applyVisuals(progress: current.progress)

        let settled = abs(current.progress - current.target) < 0.0015 && abs(current.velocity) < 0.03
        if current.animating && (settled || current.elapsed > 1.5) {
            finishTarget(current.target > 0.5 ? 1 : 0, current: current)
        }
    }

    private func chromeAlpha(at progress: CGFloat) -> Double {
        Double(albumSmoothstep(0.10, 0.86, progress))
    }

    private func applyVisuals(progress: CGFloat) {
        guard let current = active, let overlay = SharedZoomOverlayWindow.overlayView() else { return }
        var working = current
        if let liveDest = SharedZoomDestinationRegistry.shared.frame(for: current.destination, in: overlay),
           liveDest.rect.width > 10, liveDest.rect.height > 10 {
            working.destRect = liveDest.rect
            working.destRadius = liveDest.cornerRadius
            active = working
        }
        if let liveSource = SharedZoomSourceRegistry.shared.bestEntry(
            for: current.destination, tab: current.tab, allowingHidden: true, in: overlay),
           let liveSourceRect = SharedZoomSourceRegistry.shared.frame(of: liveSource, in: overlay) {
            working.sourceRect = liveSourceRect
            active = working
        }
        let p = min(max(progress, 0), 1)
        let s = working.sourceRect
        let d = working.destRect
        let rect = CGRect(
            x: s.origin.x + (d.origin.x - s.origin.x) * p,
            y: s.origin.y + (d.origin.y - s.origin.y) * p,
            width: s.width + (d.width - s.width) * p,
            height: s.height + (d.height - s.height) * p)
        let radius = working.sourceRadius + (working.destRadius - working.sourceRadius) * p

        let morph = SharedZoomOverlayWindow.ensureMorph()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        morph.isHidden = false
        morph.frame = rect
        morph.layer.cornerRadius = radius
        CATransaction.commit()

        SharedZoomChromeModel.shared.set(destination: working.destination, alpha: chromeAlpha(at: p))
    }

    private func finishTarget(_ target: CGFloat, current: ActiveZoom) {
        guard !isFinishing else { return }
        isFinishing = true
        defer { isFinishing = false }

        let tab = current.tab
        let destination = current.destination

        if target >= 0.5 {
            if let stack = bridgeStack(tab: tab), stack.last != destination {
                bridges[tab]?.applyStack([destination], false)
            }
            active = nil
            stopDisplayLink()
            resetScrubState()
            SharedZoomTransitionState.shared.hiddenDestination = nil
            SharedZoomChromeModel.shared.reset()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.active == nil else { return }
                SharedZoomOverlayWindow.clearOverlay()
            }
            return
        }

        stopDisplayLink()
        resetScrubState()
        active = nil
        if let stack = bridgeStack(tab: tab) {
            bridges[tab]?.applyStack(stack.last == destination ? Array(stack.dropLast()) : [], false)
        }
        SharedZoomChromeModel.shared.set(destination: destination, alpha: 0, force: true)

        DispatchQueue.main.async { [weak self] in
            guard let self, self.active == nil else { return }
            SharedZoomTransitionState.shared.hiddenDestination = nil
            SharedZoomChromeModel.shared.reset()
            SharedZoomOverlayWindow.clearOverlay()
        }
    }

    private func bridgeStack(tab: IOSTab) -> [Destination]? {
        bridges[tab]?.currentStack()
    }

    private func resetScrubState() {
        scrubOwner = .none
        smoothScrubVelocity = 0
    }

    private func sharedHandOffClear() {
        SharedZoomTransitionState.shared.hiddenDestination = nil
        SharedZoomChromeModel.shared.reset()
        SharedZoomOverlayWindow.clearOverlay()
    }

    func finishImmediately(tab: IOSTab? = nil) {
        guard let current = active, (tab == nil || current.tab == tab) else { return }
        finishTarget(current.target > 0.5 ? 1 : 0, current: current)
    }
}

// MARK: - Per-tab gesture host

final class PhoneGestureHost: NSObject, UIGestureRecognizerDelegate {
    let tab: IOSTab
    weak var nav: UINavigationController?
    private weak var probeView: UIView?
    private var gEdge: UIScreenEdgePanGestureRecognizer?
    private var gScrub: UIPanGestureRecognizer?
    var stack: () -> [Destination] = { [] }

    init(tab: IOSTab) {
        self.tab = tab
        super.init()
    }

    func ensureInstalled() {
        guard let probe = probeView else { return }
        install(from: probe)
    }

    func suspendForTabSwitch() {
        nav?.interactivePopGestureRecognizer?.isEnabled = true
    }

    func install(from probe: UIView) {
        probeView = probe
        var r: UIResponder? = probe.next
        var found: UINavigationController?
        while let cur = r {
            if let n = cur as? UINavigationController { found = n; break }
            if cur is UITabBarController { break }
            r = cur.next
        }
        guard let nav = found, let hostView = nav.viewIfLoaded else { return }
        if self.nav === nav, gEdge != nil, gScrub != nil {
            syncPop()
            return
        }
        detach()
        self.nav = nav

        let e = UIScreenEdgePanGestureRecognizer(target: self, action: #selector(handleEdge(_:)))
        e.edges = .left
        e.cancelsTouchesInView = false
        e.delaysTouchesBegan = false
        e.delaysTouchesEnded = false
        e.delegate = self
        hostView.addGestureRecognizer(e)
        gEdge = e

        let p = UIPanGestureRecognizer(target: self, action: #selector(handleScrub(_:)))
        p.maximumNumberOfTouches = 1
        p.cancelsTouchesInView = false
        p.delaysTouchesBegan = false
        p.delaysTouchesEnded = false
        p.delegate = self
        hostView.addGestureRecognizer(p)
        gScrub = p
        syncPop()
    }

    func detach() {
        if let e = gEdge { e.view?.removeGestureRecognizer(e) }
        if let p = gScrub { p.view?.removeGestureRecognizer(p) }
        gEdge = nil
        gScrub = nil
        nav?.interactivePopGestureRecognizer?.isEnabled = true
        nav = nil
    }

    func syncPop() {
        guard let nav, let pop = nav.interactivePopGestureRecognizer else { return }
        let list = stack()
        let isZoom = list.count == 1 && Self.isZoomDest(list[0])
        let want = !isZoom
        if pop.isEnabled != want { pop.isEnabled = want }
    }

    private static func isZoomDest(_ d: Destination) -> Bool {
        switch d {
        case .album, .playlist: return true
        default: return false
        }
    }

    override func gestureRecognizerShouldBegin(_ g: UIGestureRecognizer) -> Bool {
        let c = SharedZoomCoordinator.shared
        if g === gEdge { return c.canBeginInteractiveEdgeClose(for: tab) }
        if g === gScrub {
            guard c.hasActiveTransition(for: tab) else { return false }
            let st = gEdge?.state ?? .possible
            return st != .began && st != .changed
        }
        return false
    }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer) -> Bool { true }

    func gestureRecognizer(_ g: UIGestureRecognizer,
                           shouldRequireFailureOf other: UIGestureRecognizer) -> Bool { false }

    @objc private func handleEdge(_ sender: UIScreenEdgePanGestureRecognizer) {
        guard let v = sender.view else { return }
        let t = sender.translation(in: v)
        let vel = sender.velocity(in: v)
        let c = SharedZoomCoordinator.shared
        switch sender.state {
        case .began:
            if c.beginEdgeInteractiveClose(tab: tab) {
                c.updateScrub(translation: t, velocity: vel, mode: .edge)
            }
        case .changed:
            c.updateScrub(translation: t, velocity: vel, mode: .edge)
        case .ended:
            c.endInteractiveScrub(velocity: vel)
        case .cancelled, .failed:
            c.endInteractiveScrub(velocity: .zero)
        default:
            break
        }
    }

    @objc private func handleScrub(_ sender: UIPanGestureRecognizer) {
        guard let v = sender.view else { return }
        let t = sender.translation(in: v)
        let vel = sender.velocity(in: v)
        let c = SharedZoomCoordinator.shared
        switch sender.state {
        case .began:
            c.beginScreenScrub()
            c.updateScrub(translation: t, velocity: vel, mode: .screen)
        case .changed:
            c.updateScrub(translation: t, velocity: vel, mode: .screen)
        case .ended:
            c.endInteractiveScrub(velocity: vel)
        case .cancelled, .failed:
            c.endInteractiveScrub(velocity: .zero)
        default:
            break
        }
    }
}

// Source cards are never hidden by the zoom engine; modifier passes content through.
struct SharedZoomOptionalVisibility<Content: View>: ViewModifier {
    let visibility: SharedZoomVisibility?
    let transform: (Content) -> Content

    init(visibility: SharedZoomVisibility?, @ViewBuilder content: @escaping (Content) -> Content) {
        self.visibility = visibility
        self.transform = content
    }

    func body(content: Content) -> some View {
        transform(content)
    }
}

// MARK: - Phone gesture probe & single NavigationStack container

private final class PhoneZoomProbeUIView: UIView {
    weak var host: PhoneGestureHost?

    override func didMoveToWindow() {
        super.didMoveToWindow()
        if window != nil, let host {
            DispatchQueue.main.async { [weak self] in
                guard let self else { return }
                host.install(from: self)
            }
        }
    }
}

private struct PhoneZoomGestureProbe: UIViewRepresentable {
    let host: PhoneGestureHost
    let stackProvider: () -> [Destination]

    func makeUIView(context: Context) -> PhoneZoomProbeUIView {
        host.stack = stackProvider
        let view = PhoneZoomProbeUIView(frame: .zero)
        view.host = host
        view.isUserInteractionEnabled = false
        view.backgroundColor = .clear
        DispatchQueue.main.async { [weak view] in
            guard let view else { return }
            host.install(from: view)
        }
        return view
    }

    func updateUIView(_ uiView: PhoneZoomProbeUIView, context: Context) {
        uiView.host = host
        host.stack = stackProvider
        host.install(from: uiView)
    }

    static func dismantleUIView(_ uiView: PhoneZoomProbeUIView, coordinator: ()) {
        uiView.host = nil
    }
}

final class PhoneStackStore: ObservableObject {
    @Published var stack: [Destination] = []
}

struct PhoneTabStack<Content: View>: View {
    let tab: IOSTab
    let path: Binding<[Destination]>
    let content: Content

    @StateObject private var store = PhoneStackStore()
    @StateObject private var host: PhoneGestureHost
    @State private var bridge = SharedZoomCoordinator.TabBridge()
    @Environment(\.scenePhase) private var scenePhase

    init(tab: IOSTab, path: Binding<[Destination]>, @ViewBuilder content: () -> Content) {
        self.tab = tab
        self.path = path
        self.content = content()
        _host = StateObject(wrappedValue: PhoneGestureHost(tab: tab))
    }

    private var stackBinding: Binding<[Destination]> {
        Binding(get: { store.stack }, set: { propose($0) })
    }

    private var closeAction: (() -> Void)? {
        { [store, tab] in
            SharedZoomCoordinator.shared.closeRequested(tab: tab, destination: store.stack.last)
        }
    }

    var body: some View {
        NavigationStack(path: stackBinding) {
            content
                .appDestinations()
        }
        .environment(\.tabRootActive, store.stack.isEmpty)
        .environment(\.sharedZoomTab, tab)
        .environment(\.sharedZoomCloseAction, closeAction)
        .background {
            PhoneZoomGestureProbe(host: host, stackProvider: { store.stack })
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .onAppear {
            bindBridge()
            SharedZoomCoordinator.shared.registerBridge(for: tab, bridge: bridge)
            if store.stack.isEmpty, !path.wrappedValue.isEmpty {
                apply(path.wrappedValue, animated: false)
            }
            host.stack = { [store] in store.stack }
            host.ensureInstalled()
            host.syncPop()
        }
        .onDisappear {
            SharedZoomCoordinator.shared.unregisterBridge(for: tab, bridge: bridge)
            if SharedZoomCoordinator.shared.hasActiveTransition(for: tab) {
                SharedZoomCoordinator.shared.finishImmediately(tab: tab)
            }
            host.suspendForTabSwitch()
        }
        .onChange(of: path.wrappedValue) { newValue in
            guard newValue != store.stack else { return }
            SharedZoomCoordinator.shared.handleExternalRawPathChange(tab: tab, newValue: newValue)
        }
        .onChange(of: store.stack) { newStack in
            host.stack = { [store] in store.stack }
            host.syncPop()
            if path.wrappedValue != newStack {
                var t = Transaction()
                t.disablesAnimations = true
                withTransaction(t) { path.wrappedValue = newStack }
            }
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active, SharedZoomCoordinator.shared.hasActiveTransition(for: tab) {
                SharedZoomCoordinator.shared.finishImmediately(tab: tab)
            }
        }
    }

    private func bindBridge() {
        bridge.currentStack = { [store] in store.stack }
        bridge.applyStack = { [self] newPath, animated in
            apply(newPath, animated: animated)
        }
        host.stack = { [store] in store.stack }
    }

    private func apply(_ newValue: [Destination], animated: Bool) {
        if animated {
            withAnimation(.easeInOut(duration: 0.32)) {
                store.stack = newValue
            }
        } else {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { store.stack = newValue }
        }
        if path.wrappedValue != newValue {
            var t = Transaction()
            t.disablesAnimations = true
            withTransaction(t) { path.wrappedValue = newValue }
        }
        host.syncPop()
    }

    private func propose(_ newValue: [Destination]) {
        bindBridge()
        let current = store.stack
        guard newValue != current else { return }
        SharedZoomCoordinator.shared.handleStackBindingChange(
            tab: tab, proposed: newValue, current: current,
            apply: { proposed, animated in
                apply(proposed, animated: animated)
            })
    }
}
#endif

#if !os(iOS)
final class SharedZoomVisibility: ObservableObject {
    @Published var hidden = false
}

struct SharedZoomOptionalVisibility<Content: View>: ViewModifier {
    let visibility: SharedZoomVisibility?
    let transform: (Content) -> Content

    init(visibility: SharedZoomVisibility?, @ViewBuilder content: @escaping (Content) -> Content) {
        self.visibility = visibility
        self.transform = content
    }

    func body(content: Content) -> some View {
        transform(content)
    }
}

struct SharedZoomSourceAnchorView: View {
    let destination: Destination?
    let visibility: SharedZoomVisibility
    let cornerRadius: CGFloat
    let artworkURL: URL?

    var body: some View { EmptyView() }
}

extension View {
    func sharedZoomSource(destination: Destination?, cornerRadius: CGFloat = 12,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }

    func sharedZoomSource(albumID: Int?, cornerRadius: CGFloat = 12,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }

    func sharedZoomSource(playlistID: Int?, cornerRadius: CGFloat = 14,
                          artworkURL: URL? = nil,
                          visibility: SharedZoomVisibility? = nil) -> some View { self }

    func sharedZoomDestination(destination: Destination, cornerRadius: CGFloat) -> some View { self }

    func sharedZoomDestinationHidesContent(destination: Destination) -> some View { self }

    func sharedZoomDestinationAnchor(destination: Destination, cornerRadius: CGFloat) -> some View { self }

    func sharedZoomPageChrome(destination: Destination) -> some View { self }
}

struct PhoneTabStack<Content: View>: View {
    let content: Content

    init(tab: IOSTab, path: Binding<[Destination]>, @ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View { content }
}
#endif
