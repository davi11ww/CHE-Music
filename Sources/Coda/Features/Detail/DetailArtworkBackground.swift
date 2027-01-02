// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX ArtworkAccentColorProvider.swift and PlaylistDetailContent.swift
// at 9c2f87b57b54ddbab76a4a53736f4840719a0947 (GPL-3.0-only).
// Copyright MeloX contributors. See ThirdPartyNotices/MeloX.md.
import SwiftUI
import CoreImage
import CoreImage.CIFilterBuiltins

// Keep async results reference-backed and scalar-aligned. SIMD3<Double> in
// the SwiftUI task result triggers a task-allocation abort on device runtimes.
final class DetailArtworkAssets: @unchecked Sendable {
    let red: Double
    let green: Double
    let blue: Double
    /// Un-blended artwork mean RGB. Existing pages keep using the neutralised
    /// `red/green/blue` palette; the AM artist page derives its tinted dark
    /// base from these source values so its mauve hue is not flattened to gray.
    let sourceRed: Double
    let sourceGreen: Double
    let sourceBlue: Double
    let isDark: Bool
    let blurredImage: CGImage?

    init(red: Double, green: Double, blue: Double, isDark: Bool, blurredImage: CGImage?,
         sourceRed: Double? = nil, sourceGreen: Double? = nil, sourceBlue: Double? = nil) {
        self.red = red
        self.green = green
        self.blue = blue
        self.sourceRed = sourceRed ?? red
        self.sourceGreen = sourceGreen ?? green
        self.sourceBlue = sourceBlue ?? blue
        self.isDark = isDark
        self.blurredImage = blurredImage
    }

    static func fallback(dark: Bool) -> DetailArtworkAssets {
        let value = dark ? 0.16 : 0.88
        return DetailArtworkAssets(red: value, green: value, blue: value,
                                       isDark: dark, blurredImage: nil)
    }

    var background: Color { Color(.sRGB, red: red, green: green, blue: blue, opacity: 1) }

    /// The artwork colour, scaled down to a target relative luminance so white
    /// text keeps a predictable contrast. Used by the Apple Music artist page,
    /// whose hero and full-page backdrop share one dark derived base instead
    /// of the light washed background used by playlist/album detail pages.
    func readableBase(targetLuminance: Double = 0.16) -> Color {
        let rgb = [max(0, red), max(0, green), max(0, blue)]
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > targetLuminance
            ? pow(targetLuminance / luminance, 1 / 2.2) : 1
        return Color(.sRGB, red: rgb[0] * scale, green: rgb[1] * scale,
                     blue: rgb[2] * scale, opacity: 1)
    }

    /// Artist-page base: preserve the artwork's own hue from the raw mean and
    /// only nudge it toward the slight cool mauve sampled on AM
    /// (page ≈ rgb(98,95,102), header ≈ rgb(117,114,121) for The Weeknd).
    /// Previously the neutral blend in `computeAssets` made the whole page
    /// flat gray. Other pages continue to use `readableBase`/`background`.
    func artistReadableBase(targetLuminance: Double = 0.18) -> Color {
        let rgb = [max(0, sourceRed), max(0, sourceGreen), max(0, sourceBlue)]
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > targetLuminance
            ? pow(targetLuminance / luminance, 1 / 2.2) : 1
        let tinted = [
            min(1, max(0, rgb[0] * scale * 0.97)),
            min(1, max(0, rgb[1] * scale * 0.985)),
            min(1, max(0, rgb[2] * scale * 1.04))
        ]
        return Color(.sRGB, red: tinted[0], green: tinted[1], blue: tinted[2], opacity: 1)
    }
}

actor DetailArtworkProvider {
    static let shared = DetailArtworkProvider()
    private let context = CIContext(options: [.cacheIntermediates: false])
    private let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
    private final class Box: NSObject {
        let assets: DetailArtworkAssets
        init(_ assets: DetailArtworkAssets) { self.assets = assets }
    }
    private let cache: NSCache<NSURL, Box> = {
        let cache = NSCache<NSURL, Box>()
        cache.countLimit = 80
        cache.totalCostLimit = 12 * 1_024 * 1_024
        return cache
    }()

    private var inflight: [URL: Task<DetailArtworkAssets?, Never>] = [:]

    func cachedAssets(for url: URL) -> DetailArtworkAssets? {
        cache.object(forKey: url as NSURL)?.assets
    }

    /// Memory-warning relief: blurred cover backgrounds are fully rebuildable
    /// from ImageCache/network; drop only this 12 MB decoded-asset cache.
    func trimMemory() {
        cache.removeAllObjects()
    }

    func assets(for url: URL) async -> DetailArtworkAssets? {
        if let cached = cache.object(forKey: url as NSURL) { return cached.assets }
        if let existing = inflight[url] { return await existing.value }
        let task = Task<DetailArtworkAssets?, Never> {
            await computeAssets(for: url)
        }
        inflight[url] = task
        let result = await task.value
        inflight[url] = nil
        return result
    }

    private func computeAssets(for url: URL) async -> DetailArtworkAssets? {
        let requestURL = url.absoluteString.resizedImageURL(160) ?? url
        guard let platformImage = await ImageCache.shared.image(for: requestURL),
              !Task.isCancelled,
              let cgImage = platformImage.cgImageRef else {
            return nil
        }
        var image = CIImage(cgImage: cgImage)
        let dimension = max(image.extent.width, image.extent.height)
        if dimension > 160 {
            let scale = CIFilter.lanczosScaleTransform()
            scale.inputImage = image
            scale.scale = Float(160 / dimension)
            scale.aspectRatio = 1
            image = scale.outputImage ?? image
        }
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = image.extent
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let averageImage = average.outputImage else { return nil }
        context.render(averageImage, toBitmap: &pixel, rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: colorSpace)
        let red = Double(pixel[0]) / 255
        let green = Double(pixel[1]) / 255
        let blue = Double(pixel[2]) / 255
        let isDark = red * 0.2126 + green * 0.7152 + blue * 0.0722 < 0.52
        let sourceWeight = isDark ? 0.38 : 0.30
        let neutral = isDark ? 0.055 * 0.62 : 0.94 * 0.70
        let blur = CIFilter.gaussianBlur()
        blur.inputImage = image.clampedToExtent()
        blur.radius = 18
        let blurred = blur.outputImage.flatMap {
            context.createCGImage($0.cropped(to: image.extent.integral), from: image.extent.integral,
                                  format: .RGBA8, colorSpace: colorSpace)
        }
        let assets = DetailArtworkAssets(red: red * sourceWeight + neutral,
                                         green: green * sourceWeight + neutral,
                                         blue: blue * sourceWeight + neutral,
                                         isDark: isDark, blurredImage: blurred,
                                         sourceRed: red, sourceGreen: green, sourceBlue: blue)
        cache.setObject(Box(assets), forKey: url as NSURL,
                        cost: blurred.map { $0.width * $0.height * 4 } ?? 0)
        return assets
    }
}

/// The artwork-derived light/dark verdict used by the page foreground. Pages
/// whose custom navigation items sit outside `DetailArtworkBackground`'s own
/// environment (the album toolbar) read this so their ink follows the actual
/// page background instead of the device appearance.
struct DetailArtworkForegroundSchemeKey: PreferenceKey {
    static var defaultValue: ColorScheme?
    static func reduce(value: inout ColorScheme?, nextValue: () -> ColorScheme?) {
        value = nextValue() ?? value
    }
}

struct DetailArtworkBackground: ViewModifier {
    let artworkURL: String?
    var enabled = true
    /// Stay transparent instead of painting the page background (shared aurora behind).
    var transparentWhenDisabled = false
    /// Apple Music artist page: full-page dark blurred artwork base derived from
    /// the hero colour (header base → page base), always white content. Other
    /// pages keep their existing light/dark artwork background unchanged.
    var darkArtistBackdrop = false
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assets: DetailArtworkAssets?
    @State private var backgroundID = 0
    @State private var foregroundScheme: ColorScheme?

    private var palette: DetailArtworkAssets {
        assets ?? .fallback(dark: systemScheme == .dark)
    }

    /// Pre-asset fallback matching the sampled AM artist page (430×932 @3x):
    /// header base ≈ rgb(117,114,121), page base ≈ rgb(98,95,102).
    private static let artistHeaderFallback = Color(.sRGB, red: 0.46, green: 0.447, blue: 0.475, opacity: 1)
    private static let artistPageFallback = Color(.sRGB, red: 0.384, green: 0.373, blue: 0.4, opacity: 1)

    private var artistHeaderBase: Color {
        assets?.artistReadableBase(targetLuminance: 0.18) ?? Self.artistHeaderFallback
    }

    private var artistPageBase: Color {
        assets?.artistReadableBase(targetLuminance: 0.122) ?? Self.artistPageFallback
    }

    var phoneLayout = PhonePageLayout()
    private var usesArtworkBackground: Bool {
        enabled && phoneLayout.isEnabled
    }
    private var foregroundSchemeValue: ColorScheme {
        usesArtworkBackground ? (darkArtistBackdrop ? .dark : (foregroundScheme ?? systemScheme)) : systemScheme
    }

    func body(content: Content) -> some View {
        content
            .background {
                if usesArtworkBackground {
                    GeometryReader { geometry in
                        ZStack {
                            if darkArtistBackdrop {
                                artistBackdropLayer(size: geometry.size)
                            } else {
                                // Keep the base opaque while complete background layers dissolve.
                                DetailArtworkAssets.fallback(dark: systemScheme == .dark).background
                                artworkLayer(palette, size: geometry.size)
                                    .id(backgroundID)
                                    // Keep outgoing layers opaque until the incoming layer
                                    // covers them, avoiding a gray dip halfway through a dissolve.
                                    .transition(reduceMotion ? .identity : .asymmetric(
                                        insertion: .opacity,
                                        removal: .opacity.animation(.linear(duration: 0.001).delay(0.55))))
                                    .zIndex(Double(backgroundID))
                            }
                        }
                        .frame(width: geometry.size.width, height: geometry.size.height)
                        .clipped()
                    }
                    .ignoresSafeArea().accessibilityHidden(true)
                } else if transparentWhenDisabled {
                    Color.clear
                } else {
                    Theme.LikedMusic.background(systemScheme)
                }
            }
            .preference(key: AppPageBackgroundKey.self,
                        value: usesArtworkBackground
                            ? (darkArtistBackdrop ? artistPageBase : palette.background) : nil)
            .preference(key: DetailArtworkForegroundSchemeKey.self,
                        value: usesArtworkBackground ? foregroundSchemeValue : nil)
            .environment(\.colorScheme, usesArtworkBackground
                         ? (darkArtistBackdrop ? .dark : (foregroundScheme ?? systemScheme))
                         : systemScheme)
            #if os(iOS)
            .modifier(LegacyBarColorScheme(
                navigationScheme: darkArtistBackdrop ? .light : foregroundSchemeValue,
                tabBarScheme: foregroundSchemeValue))
            #endif
            .task(id: "\(artworkURL ?? ""):\(usesArtworkBackground):\(darkArtistBackdrop)") {
                guard usesArtworkBackground,
                      let url = artworkURL.flatMap(URL.init(string:)) else { return }
                let provider = DetailArtworkProvider.shared
                let cached = await provider.cachedAssets(for: url)
                let loaded: DetailArtworkAssets?
                if let cached { loaded = cached }
                else { loaded = await provider.assets(for: url) }
                guard !Task.isCancelled, let loaded else { return }
                // A cache hit on first presentation needs no delayed reveal.
                let duration = assets == nil ? 0.4 : 0.55
                let animation: Animation? = reduceMotion || (assets == nil && cached != nil)
                    // Gentle onset followed by a longer settling phase, without
                    // the pronounced middle acceleration of the standard easeInOut.
                    ? nil : .timingCurve(0.25, 0, 0.2, 1, duration: duration)
                withAnimation(animation) {
                    assets = loaded
                    backgroundID += 1
                }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    foregroundScheme = darkArtistBackdrop ? .dark : (loaded.isDark ? .dark : .light)
                }
            }
    }

    /// AM artist page backdrop: the sharp hero photo fades into a blurred copy
    /// of the same artwork, which continues below the square seam using the
    /// artwork's bottom edge colours and dissolves into the tinted mauve page
    /// base over 120pt. This removes the flat gray band between the header and
    /// the featured card while keeping the area behind the title/buttons dark
    /// enough for white controls. Only pages with `darkArtistBackdrop` use it.
    private func artistBackdropLayer(size: CGSize) -> some View {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let artworkHeight = min(height, width)
        let headerEnd = min(1, artworkHeight / height)
        let fadeDistance: CGFloat = 120
        let fadeEnd = min(1, (artworkHeight + fadeDistance) / height)
        return ZStack(alignment: .top) {
            artistPageBase
            if let image = palette.blurredImage {
                artistBlurredBackdrop(image, size: size, artworkHeight: artworkHeight,
                                      headerEnd: headerEnd, fadeEnd: fadeEnd)
            } else {
                LinearGradient(stops: [
                    .init(color: artistHeaderBase, location: 0),
                    .init(color: artistHeaderBase, location: headerEnd),
                    .init(color: artistPageBase, location: fadeEnd),
                    .init(color: artistPageBase, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            }
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }

    private func artistBlurredBackdrop(_ image: CGImage, size: CGSize,
                                       artworkHeight: CGFloat, headerEnd: CGFloat,
                                       fadeEnd: CGFloat) -> some View {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let sliceHeight = max(1, image.height / 20)
        let sliceRect = CGRect(x: 0, y: max(0, image.height - sliceHeight),
                               width: image.width, height: min(sliceHeight, image.height))
        let slice = image.cropping(to: sliceRect) ?? image
        let extensionHeight = max(0, height - artworkHeight)

        func loc(_ extra: CGFloat) -> CGFloat {
            min(fadeEnd, min(1, (artworkHeight + extra) / height))
        }
        let fadeMaskStops: [Gradient.Stop] = [
            .init(color: .black, location: 0),
            .init(color: .black, location: headerEnd),
            .init(color: .black.opacity(0.94), location: loc(12)),
            .init(color: .black.opacity(0.72), location: loc(48)),
            .init(color: .black.opacity(0.40), location: loc(82)),
            .init(color: .black.opacity(0.14), location: loc(104)),
            .init(color: .clear, location: fadeEnd)
        ]
        // Darkening scrim shared across the photo seam and the blurred
        // continuation (AM button band is a warm, dimmed artwork blur, not a
        // flat grey panel); it fades out together with the blur mask.
        let scrimStops: [Gradient.Stop] = [
            .init(color: .black.opacity(0), location: 0),
            .init(color: .black.opacity(0), location: headerEnd * 0.45),
            .init(color: .black.opacity(0.05), location: headerEnd * 0.58),
            .init(color: .black.opacity(0.13), location: headerEnd * 0.72),
            .init(color: .black.opacity(0.22), location: headerEnd * 0.86),
            .init(color: .black.opacity(0.27), location: headerEnd),
            .init(color: .black.opacity(0.24), location: loc(40)),
            .init(color: .black.opacity(0.12), location: loc(80)),
            .init(color: .black.opacity(0), location: fadeEnd)
        ]
        return ZStack(alignment: .top) {
            VStack(spacing: 0) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.medium)
                    .frame(width: width, height: artworkHeight)
                if extensionHeight > 0 {
                    Image(decorative: slice, scale: 1)
                        .resizable()
                        .interpolation(.medium)
                        .frame(width: width, height: extensionHeight)
                }
            }
            .frame(width: width, height: height, alignment: .top)
            LinearGradient(stops: scrimStops, startPoint: .top, endPoint: .bottom)
        }
        .mask(LinearGradient(stops: fadeMaskStops, startPoint: .top, endPoint: .bottom))
        .frame(width: size.width, height: size.height, alignment: .top)
        .clipped()
    }

    private func artworkLayer(_ palette: DetailArtworkAssets, size: CGSize) -> some View {
        ZStack {
            palette.background
            if let image = palette.blurredImage {
                Image(decorative: image, scale: 1)
                    .resizable().scaledToFill()
                    .frame(width: size.width, height: size.height)
                    .opacity(0.22)
            }
            LinearGradient(colors: palette.isDark
                ? [.black.opacity(0.08), .black.opacity(0.24), .black.opacity(0.40)]
                : [.white.opacity(0.06), .white.opacity(0.16), .white.opacity(0.30)],
                startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height)
        .clipped()
    }
}

#if os(iOS)
/// Before iOS 26 the bars follow the artwork's light/dark verdict. From iOS 26
/// on they are Liquid Glass, which picks light or dark from what is actually
/// beneath it; a fixed scheme stops that, and leaves the tab bar at odds with
/// the mini player above it.
private struct LegacyBarColorScheme: ViewModifier {
    let navigationScheme: ColorScheme
    let tabBarScheme: ColorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else {
            content
                .toolbarColorScheme(navigationScheme, for: .navigationBar)
                .toolbarColorScheme(tabBarScheme, for: .tabBar)
        }
    }
}
#endif
