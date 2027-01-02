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

@MainActor
final class HomeFeatureZoomCoordinator: ObservableObject {
    static let shared = HomeFeatureZoomCoordinator()

    @Published private(set) var session: HomeFeatureZoomSession?

    private var pendingOpen: (() -> Void)?
    private var openTimeout: Task<Void, Never>?
    private var finishTask: Task<Void, Never>?

    var hasActiveSession: Bool { session != nil }

    private init() {}

    /// Starts a shared-element open. The actual push runs from `proxyMounted`
    /// (after the source proxy is in the home root graph) so the system can
    /// match it; a short timeout falls back to a plain push if the proxy never
    /// appears.
    func begin(feature: AggregateFeature, destination: Destination, frame: CGRect,
               animated: Bool, hiddenView: UIView?, snapshotView: UIView?,
               open: @escaping () -> Void) -> Bool {
        guard session == nil else { return false }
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
            session = nil
            action()
            return
        }
        action()
    }

    /// Called whenever the home tab's navigation path changes.
    func homePathChanged(_ path: [Destination]) {
        guard let current = session, pendingOpen == nil else { return }
        if path.contains(current.destination) {
            finishTask?.cancel()
            finishTask = nil
        } else if finishTask == nil {
            let token = current.id
            finishTask = Task { [weak self] in
                // Keep the proxy alive through the pop zoom; restore the real
                // tile only after the system transition has settled.
                try? await Task.sleep(nanoseconds: 550_000_000)
                guard !Task.isCancelled else { return }
                self?.finishIfCurrent(token: token)
            }
        }
    }

    private func finishIfCurrent(token: UUID) {
        guard let current = session, current.id == token else { return }
        current.hiddenView?.alpha = 1
        session = nil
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
    @Environment(\.homeFeatureZoomNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .phone,
           let namespace {
            content.overlay {
                GeometryReader { proxy in
                    if let session = zoom.session {
                        let origin = proxy.frame(in: .global).origin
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
                        .frame(width: session.frame.width, height: session.frame.height)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
                        .matchedTransitionSource(id: session.sourceID, in: namespace) { source in
                            source.clipShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
                        }
                        .position(x: session.frame.midX - origin.x,
                                  y: session.frame.midY - origin.y)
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
