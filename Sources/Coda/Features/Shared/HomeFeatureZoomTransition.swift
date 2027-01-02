import SwiftUI

#if os(iOS)
import UIKit

/// The home 「专属精选推荐」 row is rendered in a UIKit carousel whose tiles are
/// separate `UIHostingController`s. SwiftUI's zoom transition needs its
/// `matchedTransitionSource` and `navigationTransition(.zoom)` in the same
/// graph as the destination, so tapping a card lifts a pixel-identical proxy
/// of that tile into the home NavigationStack root (same graph as every
/// destination), uses the system zoom transition from that proxy, and keeps
/// the original tile hidden and the carousel paused until the pop finishes.
struct HomeFeatureZoomTransitionID: Hashable {
    let raw: UUID
}

private struct HomeFeatureZoomNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var homeFeatureZoomNamespace: Namespace.ID? {
        get { self[HomeFeatureZoomNamespaceKey.self] }
        set { self[HomeFeatureZoomNamespaceKey.self] = newValue }
    }
}

@MainActor
final class HomeFeatureZoomSession: Identifiable {
    let id = UUID()
    let sourceID: HomeFeatureZoomTransitionID
    let destination: Destination
    let feature: AggregateFeature
    let frame: CGRect
    let animated: Bool
    let snapshotView: UIView?
    weak var hiddenView: UIView?
    var proxyReady = false
    /// Set once the home path leaves this destination (pop started). Kept
    /// non-published so the popping destination is not re-diffed mid-flight;
    /// a newly built destination reads it to avoid reusing the stale session.
    var didStartPop = false
    var releasedFeaturedClaim = false

    init(sourceID: HomeFeatureZoomTransitionID, destination: Destination,
         feature: AggregateFeature, frame: CGRect, animated: Bool,
         snapshotView: UIView?, hiddenView: UIView?) {
        self.sourceID = sourceID
        self.destination = destination
        self.feature = feature
        self.frame = frame
        self.animated = animated
        self.snapshotView = snapshotView
        self.hiddenView = hiddenView
    }
}

/// Tiny observable that follows the lifted proxy's live window frame. Kept
/// separate from `HomeFeatureZoomCoordinator` so sync updates during a manual
/// carousel scroll only re-layout the one proxy overlay, never every
/// destination's `.navigationTransition` modifier.
@MainActor
final class HomeFeatureZoomProxyModel: ObservableObject {
    static let shared = HomeFeatureZoomProxyModel()
    @Published fileprivate(set) var frame: CGRect = .zero

    private init() {}

    fileprivate func setFrame(_ frame: CGRect) {
        guard abs(frame.minX - self.frame.minX) > 0.2
            || abs(frame.minY - self.frame.minY) > 0.2
            || abs(frame.width - self.frame.width) > 0.2
            || abs(frame.height - self.frame.height) > 0.2 else { return }
        self.frame = frame
    }
}

@MainActor
final class HomeFeatureZoomCoordinator: ObservableObject {
    static let shared = HomeFeatureZoomCoordinator()

    @Published private(set) var session: HomeFeatureZoomSession?

    private var pendingOpen: (() -> Void)?
    private var openTimeout: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?

    var hasActiveSession: Bool { session != nil }
    /// True only while a new tap is waiting for its proxy to mount. A session
    /// left over from a previous pop is NOT an opening and must never swallow
    /// the next card tap.
    var isOpening: Bool { pendingOpen != nil }

    private init() {}

    /// Called before a fresh navigation push: if the previous page already
    /// started popping, drop that hand-off session immediately so it can never
    /// be read as the new destination's zoom source.
    func cancelPopHandoffIfNeeded() {
        guard let current = session, current.didStartPop else { return }
        finishIfCurrent(token: current.id)
    }

    /// Starts a shared-element open. The actual push runs from `proxyMounted`
    /// (after the source proxy is in the home root graph) so the system can
    /// match it; a short timeout falls back to a plain push if the proxy never
    /// appears.
    func begin(feature: AggregateFeature, destination: Destination, frame: CGRect,
               animated: Bool, hiddenView: UIView?, snapshotView: UIView?,
               open: @escaping () -> Void) -> Bool {
        // A pop hand-off session is allowed to live a few hundred ms after the
        // path empties so the system pop can finish. If the user taps another
        // card in that window, finish the stale hand-off synchronously instead
        // of returning false / swallowing the tap.
        if let current = session {
            finishIfCurrent(token: current.id)
        }
        let next = HomeFeatureZoomSession(
            sourceID: HomeFeatureZoomTransitionID(raw: UUID()),
            destination: destination,
            feature: feature,
            frame: frame,
            animated: animated,
            snapshotView: snapshotView,
            hiddenView: hiddenView
        )
        finishTask?.cancel()
        finishTask = nil
        HomeFeatureZoomProxyModel.shared.frame = frame
        CardZoomSourceRegistry.shared.claimFeatured(destination)
        session = next
        pendingOpen = open
        openTimeout?.cancel()
        openTimeout = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 250_000_000)
            guard !Task.isCancelled else { return }
            self?.fireOpenFromProxy(token: next.id, proxyReady: false)
        }
        return true
    }

    func proxyMounted(token: UUID) {
        guard let current = session, current.id == token else { return }
        current.proxyReady = true
        // Hide the UIKit tile inside the same commit that inserts the proxy,
        // so no frame shows both copies (or a blank gap) during handoff.
        current.hiddenView?.alpha = 0
        DispatchQueue.main.async { [weak self] in
            self?.fireOpenFromProxy(token: token, proxyReady: true)
        }
    }

    private func fireOpenFromProxy(token: UUID, proxyReady: Bool) {
        guard let current = session, current.id == token, let action = pendingOpen else { return }
        pendingOpen = nil
        openTimeout?.cancel()
        openTimeout = nil
        guard proxyReady || current.proxyReady else {
            // Proxy did not mount: restore the tile and push normally.
            current.hiddenView?.alpha = 1
            releaseClaimIfNeeded(current)
            session = nil
            HomeFeatureZoomProxyModel.shared.frame = .zero
            action()
            return
        }
        action()
    }

    /// Called whenever the home tab's navigation path changes.
    func homePathChanged(_ path: [Destination]) {
        guard let current = session, pendingOpen == nil else { return }
        if path.contains(current.destination) {
            if current.didStartPop {
                // A brand-new push arrived during the old pop hand-off. Drop
                // the stale session immediately so it cannot drive the new
                // page's transition or keep the featured claim alive.
                finishIfCurrent(token: current.id)
            } else {
                finishTask?.cancel()
                finishTask = nil
            }
        } else if !current.didStartPop {
            // Pop started. Reveal the real carousel tile immediately: the home
            // page must be visible/interactive from the first frame of the pop
            // instead of staying blank + touch-dead behind the proxy. The proxy
            // stays as the system zoom source until the transition settles and
            // is frame-synced by `carouselScrolled()` if the user scrolls.
            current.didStartPop = true
            // The destination is leaving; release its featured claim now so a
            // card-opened page for the same destination during the hand-off can
            // still capture its own zoom source in init().
            releaseClaimIfNeeded(current)
            current.hiddenView?.alpha = 1
            carouselScrolled()
            let token = current.id
            finishTask = Task { [weak self] in
                try? await Task.sleep(nanoseconds: 600_000_000)
                guard !Task.isCancelled else { return }
                self?.finishIfCurrent(token: token)
            }
        }
    }

    private func releaseClaimIfNeeded(_ current: HomeFeatureZoomSession) {
        guard !current.releasedFeaturedClaim else { return }
        current.releasedFeaturedClaim = true
        CardZoomSourceRegistry.shared.releaseFeatured(current.destination)
    }

    /// Keeps the proxy overlay visually glued to the real carousel tile while
    /// a transition session is alive. Cheap no-op when no session is active.
    func carouselScrolled() {
        guard let current = session,
              let hidden = current.hiddenView, hidden.window != nil else { return }
        let live = hidden.convert(hidden.bounds, to: nil)
        guard live.width > 1, live.height > 1 else { return }
        HomeFeatureZoomProxyModel.shared.setFrame(live)
    }

    private func finishIfCurrent(token: UUID) {
        guard let current = session, current.id == token else { return }
        current.hiddenView?.alpha = 1
        releaseClaimIfNeeded(current)
        HomeFeatureZoomProxyModel.shared.frame = .zero
        session = nil
        finishTask?.cancel()
        finishTask = nil
        pendingOpen = nil
        openTimeout?.cancel()
        openTimeout = nil
    }
}

/// Captures the UIKit tile's actual window frame on demand. Carousel scrolling
/// moves the hosting view without a SwiftUI layout pass, so storing a frame in
/// SwiftUI state would go stale; converting the anchor view at tap time is
/// always current.
@MainActor
final class HomeFeatureCardFrameReporter {
    weak var view: UIView?

    func windowFrame() -> CGRect? {
        guard let view, view.window != nil else { return nil }
        return view.convert(view.bounds, to: nil)
    }

    /// Walks up to the `UIHostingController.view` added directly to the
    /// carousel's `UIScrollView`.
    func hostingCardView() -> UIView? {
        guard let view else { return nil }
        var node: UIView = view
        while let parent = node.superview {
            if parent is UIScrollView { return node }
            node = parent
        }
        return nil
    }
}

struct HomeFeatureCardAnchor: UIViewRepresentable {
    let reporter: HomeFeatureCardFrameReporter

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        reporter.view = view
        return view
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        reporter.view = uiView
    }

}

private struct HomeFeatureZoomSnapshotRepresentable: UIViewRepresentable {
    let snapshotView: UIView

    func makeUIView(context: Context) -> UIView {
        let container = UIView()
        container.backgroundColor = .clear
        container.clipsToBounds = true
        snapshotView.frame = container.bounds
        snapshotView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        container.addSubview(snapshotView)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        if snapshotView.superview !== uiView {
            snapshotView.frame = uiView.bounds
            snapshotView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            uiView.addSubview(snapshotView)
        }
    }
}

/// Installed on the home tab's NavigationStack root. The proxy lives in the
/// same SwiftUI graph as the destinations and sits under the pushed page.
private struct HomeFeatureZoomSourceHost: ViewModifier {
    @ObservedObject private var zoom = HomeFeatureZoomCoordinator.shared
    @ObservedObject private var proxyModel = HomeFeatureZoomProxyModel.shared
    @Environment(\.homeFeatureZoomNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .phone,
           let namespace {
            content.overlay {
                GeometryReader { proxy in
                    if let session = zoom.session {
                        let origin = proxy.frame(in: .global).origin
                        let liveFrame = proxyModel.frame.width > 1 ? proxyModel.frame : session.frame
                        Group {
                            if let snapshot = session.snapshotView {
                                HomeFeatureZoomSnapshotRepresentable(snapshotView: snapshot)
                            } else {
                                FeaturedCard(provider: session.feature.provider,
                                             coverURL: session.feature.coverURL,
                                             headline: session.feature.headline,
                                             caption: session.feature.caption,
                                             detail: session.feature.detail,
                                             animated: false)
                            }
                        }
                        .frame(width: liveFrame.width, height: liveFrame.height)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
                        .matchedTransitionSource(id: session.sourceID, in: namespace) { source in
                            source.clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
                        }
                        .position(x: liveFrame.midX - origin.x,
                                  y: liveFrame.midY - origin.y)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                        .onAppear { zoom.proxyMounted(token: session.id) }
                    }
                }
                .ignoresSafeArea()
                .allowsHitTesting(false)
            }
        } else {
            content
        }
    }
}

/// Applied to every pushed destination; only the destination opened from a
/// home feature card opts into `.zoom` while that session is active.
struct HomeFeatureZoomDestinationModifier: ViewModifier {
    let destination: Destination

    @ObservedObject private var zoom = HomeFeatureZoomCoordinator.shared
    @Environment(\.homeFeatureZoomNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .phone,
           let namespace, let session = zoom.session,
           session.destination == destination {
            content.navigationTransition(
                .zoom(sourceID: session.sourceID, in: namespace)
            )
        } else {
            content
        }
    }
}

extension View {
    /// Attach to the home tab's NavigationStack root content.
    func homeFeatureZoomSourceHost() -> some View {
        modifier(HomeFeatureZoomSourceHost())
    }
}
#endif
