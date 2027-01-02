import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Shared-element zoom transition between phone cards and their destination
/// pages (album / playlist). Mirrors the existing Now Playing zoom plumbing:
/// the window owns one `Namespace.ID`, cards are `matchedTransitionSource`s and
/// the destination opts into `.navigationTransition(.zoom(...))` only on
/// iPhone. iPad / Mac and routes opened without a visible card keep the
/// ordinary NavigationStack push.
struct AlbumTransitionID: Hashable {
    let albumID: Int
}

struct CardZoomTransitionID: Hashable {
    let destination: Destination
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

/// Counts visible card sources so a destination opened from a real card
/// requests the zoom transition, while a route opened from a track row or
/// context menu without a card on screen stays a plain push.
final class CardZoomSourceRegistry {
    static let shared = CardZoomSourceRegistry()
    private var counts: [Destination: Int] = [:]
    /// Destinations currently opened through the home featured carousel's
    /// own proxy zoom. While one is in flight, a coincidentally visible album
    /// / playlist card for the same destination must not also attach a second
    /// `.navigationTransition(.zoom)` to the destination page.
    private var featuredClaims: [Destination: Int] = [:]

    private init() {}

    func register(_ destination: Destination) {
        counts[destination, default: 0] += 1
    }

    func unregister(_ destination: Destination) {
        guard let count = counts[destination] else { return }
        if count <= 1 { counts[destination] = nil } else { counts[destination] = count - 1 }
    }

    func hasSource(_ destination: Destination) -> Bool {
        (featuredClaims[destination] ?? 0) == 0 && (counts[destination] ?? 0) > 0
    }

    func claimFeatured(_ destination: Destination) {
        featuredClaims[destination, default: 0] += 1
    }

    func releaseFeatured(_ destination: Destination) {
        guard let count = featuredClaims[destination] else { return }
        if count <= 1 { featuredClaims[destination] = nil } else { featuredClaims[destination] = count - 1 }
    }
}

/// Album-id compatibility facade kept for existing call sites.
final class AlbumCardZoomRegistry {
    static let shared = AlbumCardZoomRegistry()

    func register(_ albumID: Int) {
        CardZoomSourceRegistry.shared.register(.album(albumID))
    }

    func unregister(_ albumID: Int) {
        CardZoomSourceRegistry.shared.unregister(.album(albumID))
    }

    func hasSource(_ albumID: Int) -> Bool {
        CardZoomSourceRegistry.shared.hasSource(.album(albumID))
    }
}

/// Remembers the artwork URL of the last album card the user could tap so the
/// phone album page can render its landing hero from the already-decoded
/// thumbnail (and a sampled page tone) instead of flashing a skeleton. This is
/// only a hand-off seed; the page still loads the real detail and cover.
final class AlbumTransitionSeedStore {
    static let shared = AlbumTransitionSeedStore()
    private let lock = NSLock()
    private var urls: [Int: URL] = [:]

    private init() {}

    func register(albumID: Int, artworkURL: URL?) {
        guard let artworkURL else { return }
        lock.lock()
        urls[albumID] = artworkURL
        lock.unlock()
    }

    func artworkURL(for albumID: Int) -> URL? {
        lock.lock()
        defer { lock.unlock() }
        return urls[albumID]
    }

    /// Synchronous in-memory seed lookup. Never touches the network or disk.
    static func cachedSeed(albumID: Int, fallbackCover: String? = nil) -> (image: PlatformImage, tone: Color)? {
        var candidates: [URL] = []
        if let registered = shared.artworkURL(for: albumID) {
            candidates.append(registered)
            if let resized = registered.absoluteString.resizedImageURL(384), resized != registered {
                candidates.append(resized)
            }
        }
        if let fallbackCover {
            for size in [384, 192, 512] {
                if let url = fallbackCover.resizedImageURL(size) {
                    candidates.append(url)
                }
            }
        }
        var seen = Set<String>()
        for url in candidates where seen.insert(url.absoluteString).inserted {
            guard let image = ImageCache.shared.cachedImage(for: url) else { continue }
            let tone = Self.tone(for: image) ?? Color(.sRGB, red: 0.180, green: 0.140, blue: 0.105, opacity: 1)
            return (image, tone)
        }
        return nil
    }

    /// Cheap 8×8 downsample + mean sRGB used only to pick the first-frame page
    /// tone before `DetailArtworkProvider` finishes its full asset pass.
    private static func tone(for image: PlatformImage) -> Color? {
        guard let cgImage = image.cgImageRef else { return nil }
        let width = 8
        let height = 8
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(data: &pixels, width: width, height: height,
                                      bitsPerComponent: 8, bytesPerRow: width * 4,
                                      space: colorSpace,
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return nil
        }
        context.interpolationQuality = .low
        context.draw(cgImage, in: CGRect(x: 0, y: 0, width: width, height: height))
        var red = 0.0, green = 0.0, blue = 0.0, samples = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            let alpha = Double(pixels[index + 3]) / 255
            guard alpha > 0.01 else { continue }
            red += min(1, Double(pixels[index]) / 255 / alpha)
            green += min(1, Double(pixels[index + 1]) / 255 / alpha)
            blue += min(1, Double(pixels[index + 2]) / 255 / alpha)
            samples += 1
        }
        guard samples > 0 else { return nil }
        red /= samples; green /= samples; blue /= samples
        let linearLuma = 0.2126 * pow(red, 2.2) + 0.7152 * pow(green, 2.2) + 0.0722 * pow(blue, 2.2)
        let assets = DetailArtworkAssets(red: red, green: green, blue: blue,
                                         isDark: linearLuma < 0.52, blurredImage: nil,
                                         sourceRed: red, sourceGreen: green, sourceBlue: blue)
        return assets.albumToneBase(targetLuminance: 0.019)
    }
}

/// Marks a phone card as the zoom source for a destination. No-op off iPhone
/// or without a namespace.
private struct CardZoomSourceModifier: ViewModifier {
    let destination: Destination?
    let cornerRadius: CGFloat
    let artworkURL: URL?

    @Environment(\.albumCardTransitionNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *),
           UIDevice.current.userInterfaceIdiom == .phone,
           let destination, let namespace {
            content
                .matchedTransitionSource(id: CardZoomTransitionID(destination: destination),
                                         in: namespace) { source in
                    source.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                }
                .onAppear {
                    CardZoomSourceRegistry.shared.register(destination)
                    if case .album(let albumID) = destination {
                        AlbumTransitionSeedStore.shared.register(albumID: albumID, artworkURL: artworkURL)
                    }
                }
                .onDisappear { CardZoomSourceRegistry.shared.unregister(destination) }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Applied to a destination page. `requested` is captured when the destination
/// view is first created, so the source card unregistering during the push
/// cannot flip the transition off mid-flight.
struct AlbumZoomDestinationModifier: ViewModifier {
    let albumID: Int
    let requested: Bool

    func body(content: Content) -> some View {
        content.modifier(CardZoomDestinationModifier(destination: .album(albumID), requested: requested))
    }
}

struct CardZoomDestinationModifier: ViewModifier {
    let destination: Destination
    let requested: Bool

    @Environment(\.albumCardTransitionNamespace) private var namespace

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if #available(iOS 18.0, *),
           UIDevice.current.userInterfaceIdiom == .phone,
           requested, let namespace {
            content.navigationTransition(
                .zoom(sourceID: CardZoomTransitionID(destination: destination), in: namespace)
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
    /// Attach to a card that navigates to `Destination.album(id)` / `.playlist(id)`.
    func cardZoomSource(destination: Destination?, cornerRadius: CGFloat = Theme.Radius.cover,
                        artworkURL: URL? = nil) -> some View {
        modifier(CardZoomSourceModifier(destination: destination, cornerRadius: cornerRadius,
                                        artworkURL: artworkURL))
    }

    /// Attach to a card that navigates to `Destination.album(id)`.
    func albumCardZoomSource(albumID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                             artworkURL: URL? = nil) -> some View {
        cardZoomSource(destination: albumID.map { .album($0) }, cornerRadius: cornerRadius,
                       artworkURL: artworkURL)
    }

    /// Attach to a card that navigates to `Destination.playlist(id)`.
    func playlistCardZoomSource(playlistID: Int?, cornerRadius: CGFloat = Theme.Radius.cover,
                                artworkURL: URL? = nil) -> some View {
        cardZoomSource(destination: playlistID.map { .playlist($0) }, cornerRadius: cornerRadius,
                       artworkURL: artworkURL)
    }

    func cardZoomDestination(_ destination: Destination, requested: Bool) -> some View {
        modifier(CardZoomDestinationModifier(destination: destination, requested: requested))
    }
}
