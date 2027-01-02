import SwiftUI

/// Shared-element zoom transition between phone album cards and the album page.
/// Mirrors the existing Now Playing zoom plumbing: the window owns one
/// `Namespace.ID`, cards become `matchedTransitionSource`s and the album
/// destination opts into `.navigationTransition(.zoom(...))` only on iPhone.
/// iPad / Mac and non-card entry points keep the ordinary NavigationStack push.
struct AlbumTransitionID: Hashable {
    let albumID: Int
}

private struct AlbumCardTransitionNamespaceKey: EnvironmentKey {
    static let defaultValue: Namespace.ID? = nil
}

extension EnvironmentValues {
    var albumCardTransitionNamespace: Namespace.ID? {
        get { self[AlbumCardTransitionNamespaceKey.self] }
        set { self[AlbumCardTransitionNamespaceKey.self] = newValue }
    }
}

/// Counts visible album-card sources so a destination opened from a real card
/// requests the zoom transition, while a route opened from a track row or
/// context menu without a card on screen stays a plain push.
final class AlbumCardZoomRegistry {
    static let shared = AlbumCardZoomRegistry()
    private var counts: [Int: Int] = [:]

    private init() {}

    func register(_ albumID: Int) {
        counts[albumID, default: 0] += 1
    }

    func unregister(_ albumID: Int) {
        guard let count = counts[albumID] else { return }
        if count <= 1 { counts[albumID] = nil } else { counts[albumID] = count - 1 }
    }

    func hasSource(_ albumID: Int) -> Bool {
        (counts[albumID] ?? 0) > 0
    }
}

/// Marks a phone album card (the whole cover + title + subtitle card) as the
/// zoom source for its album id. No-op off iPhone or without a namespace.
private struct AlbumCardZoomSourceModifier: ViewModifier {
    let albumID: Int?
    let cornerRadius: CGFloat

    @Environment(\.albumCardTransitionNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *),
           UIDevice.current.userInterfaceIdiom == .phone,
           let albumID, let namespace {
            content
                .matchedTransitionSource(id: AlbumTransitionID(albumID: albumID), in: namespace) { source in
                    source.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
                .onAppear { AlbumCardZoomRegistry.shared.register(albumID) }
                .onDisappear { AlbumCardZoomRegistry.shared.unregister(albumID) }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Applied to the album page destination. `requested` is captured when the
/// destination view is first created, so the source card unregistering during
/// the push cannot flip the transition off mid-flight.
struct AlbumZoomDestinationModifier: ViewModifier {
    let albumID: Int
    let requested: Bool

    @Environment(\.albumCardTransitionNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *),
           UIDevice.current.userInterfaceIdiom == .phone,
           requested, let namespace {
            content.navigationTransition(
                .zoom(sourceID: AlbumTransitionID(albumID: albumID), in: namespace)
            )
        } else {
            content
        }
        #else
        content
        #endif
    }
}

extension View {
    /// Attach to a card that navigates to `Destination.album(id)`.
    func albumCardZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover) -> some View {
        modifier(AlbumCardZoomSourceModifier(albumID: albumID, cornerRadius: cornerRadius))
    }
}
