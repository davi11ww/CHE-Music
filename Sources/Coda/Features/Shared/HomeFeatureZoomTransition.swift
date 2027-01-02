import SwiftUI

/// Legacy hooks kept for source compatibility. The home featured cards now
/// register themselves as ordinary `sharedCardSource` tiles and the window's
/// path binding drives the same non-blocking overlay transition used by
/// albums and library playlists.
struct HomeFeatureZoomDestinationModifier: ViewModifier {
    let destination: Destination

    func body(content: Content) -> some View {
        content
    }
}

extension View {
    func homeFeatureZoomSourceHost() -> some View {
        self
    }
}
