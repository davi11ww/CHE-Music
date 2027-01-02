import SwiftUI

/// Legacy identifiers kept for source compatibility. The phone transition is
/// now the non-blocking 2D shared-element implementation in
/// `SharedCardTransition.swift`; album cards only opt in through
/// `albumCardZoomSource(albumID:cornerRadius:)` below.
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

/// Retained so existing call sites that read `hasSource` keep compiling.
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

/// Kept as a no-op modifier: navigation transitions no longer use SwiftUI's
/// system zoom (which locks touches for the whole push/pop animation).
struct AlbumZoomDestinationModifier: ViewModifier {
    let albumID: Int
    let requested: Bool

    func body(content: Content) -> some View {
        content
    }
}

extension View {
    /// Attach to an album card's cover artwork that pushes `Destination.album(id)`.
    func albumCardZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                             artworkURL: URL? = nil) -> some View {
        sharedCardSource(destination: albumID.map { Destination.album($0) }, cornerRadius: cornerRadius,
                         artworkURL: artworkURL)
    }
}
