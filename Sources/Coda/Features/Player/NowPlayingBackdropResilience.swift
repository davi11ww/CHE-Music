#if os(iOS)
import SwiftUI
import UIKit

/// Keeps the last rendered cover bitmap and its extracted palette alive across
/// `NowPlayingView` re-creation (tab/page switches, full-screen cover dismissal
/// and re-entry). One image + one small colour struct: no new cache, timer or
/// observer. `ImageCache` / `ArtworkPalette` still own their own caches and may
/// purge under memory pressure; this single resident copy is the immediate
/// fallback so a re-created player page never starts from a blank cover.
///
/// Parent wiring (NowPlayingView): call `remember` wherever artwork is
/// applied (`applyArtwork` / cache hit in `loadArtwork`), and consult
/// `image(for:)` / `colors(for:)` before falling back to `.fallback`.
@MainActor
final class NowPlayingBackdropResidency {
    static let shared = NowPlayingBackdropResidency()

    private var key: String?
    private var image: PlatformImage?
    private var colors: ArtworkColors = .fallback

    private init() {}

    func remember(url: URL?, image: PlatformImage, colors: ArtworkColors) {
        guard let url else { return }
        key = url.absoluteString
        self.image = image
        self.colors = colors
    }

    func image(for url: URL?) -> PlatformImage? {
        guard let url, key == url.absoluteString else { return nil }
        return image
    }

    func colors(for url: URL?) -> ArtworkColors? {
        guard let url, key == url.absoluteString else { return nil }
        return colors == .fallback ? nil : colors
    }
}

/// Non-black cover-colour gradient underlay for the player backdrop.
///
/// Parent wiring (NowPlayingView): place it above the black base and below
/// the fluid/KTV backdrop (and below the ambient glow field). If a renderer
/// has no drawable, lost its offscreen texture in the background, failed to
/// extract a palette, or is between re-creation frames, this gradient is
/// still painted: the page can never fall through to a pure black surface.
/// Uses the same `KTVFluidPalette` fallback aurora colours for neutral /
/// failed covers.
struct NowPlayingFallbackGradient: View {
    let colors: ArtworkColors

    var body: some View {
        let palette = KTVFluidPalette.make(from: colors)
        let glows = palette.glow
        LinearGradient(
            stops: [
                .init(color: Color(uiColor: glows[0]).opacity(0.92), location: 0.0),
                .init(color: Color(uiColor: glows[1]).opacity(0.82), location: 0.30),
                .init(color: Color(uiColor: glows[2]).opacity(0.78), location: 0.58),
                .init(color: Color(uiColor: glows[3 % glows.count]).opacity(0.84), location: 0.82),
                .init(color: Color(uiColor: glows[4 % glows.count]).opacity(0.90), location: 1.0),
            ],
            startPoint: .topLeading,
            endPoint: .bottomTrailing
        )
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}
#endif
