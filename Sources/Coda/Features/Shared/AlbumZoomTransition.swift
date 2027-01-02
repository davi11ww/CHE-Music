import SwiftUI

#if os(iOS)
import UIKit
#endif

/// Remembers the artwork URL of the last album card the user could tap so the
/// phone album page can render its landing hero from the already-decoded
/// thumbnail (and a sampled page tone) instead of flashing a skeleton. This is
/// only a hand-off seed; the page still loads the real detail and cover.
final class AlbumTransitionSeedStore {
    static let shared = AlbumTransitionSeedStore()
    private let lock = NSLock()
    private var urls: [Int: URL] = [:]
    private var seeds: [Int: (image: PlatformImage, tone: Color)] = [:]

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
    /// Remembered per album id: repeated page constructions (platform switch,
    /// pop/push re-creation) do not repeat the 8x8 CoreGraphics pass.
    static func cachedSeed(albumID: Int, fallbackCover: String? = nil) -> (image: PlatformImage, tone: Color)? {
        shared.lock.lock()
        if let cached = shared.seeds[albumID] {
            shared.lock.unlock()
            return cached
        }
        let registered = shared.urls[albumID]
        shared.lock.unlock()

        var candidates: [URL] = []
        if let registered {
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
            let seed = (image, tone)
            shared.lock.lock()
            shared.seeds[albumID] = seed
            shared.lock.unlock()
            return seed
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
