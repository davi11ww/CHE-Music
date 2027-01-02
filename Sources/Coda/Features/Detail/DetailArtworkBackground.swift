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
    /// Side-weighted (left 24% + right 24% of width) mean sRGB luminance for
    /// 8 vertical bands, ordered top -> bottom. Used by the artist page's
    /// floating toolbar so its ink follows the pixels actually behind the
    /// bar at the current scroll offset instead of a fixed white/black tint.
    let edgeBandLuminances: [Double]
    /// Low-resolution, heavily blurred copy for the full-page artist backdrop.
    /// Upscaling this tiny image stays soft at any screen height without a
    /// runtime blur pass or a stretched single-row color seam.
    let backdropImage: CGImage?
    let topEdgeIsDark: Bool

    init(red: Double, green: Double, blue: Double, isDark: Bool, blurredImage: CGImage?,
         sourceRed: Double? = nil, sourceGreen: Double? = nil, sourceBlue: Double? = nil,
         edgeBandLuminances: [Double] = [], backdropImage: CGImage? = nil) {
        self.red = red
        self.green = green
        self.blue = blue
        self.sourceRed = sourceRed ?? red
        self.sourceGreen = sourceGreen ?? green
        self.sourceBlue = sourceBlue ?? blue
        self.isDark = isDark
        self.blurredImage = blurredImage
        self.edgeBandLuminances = edgeBandLuminances
        self.backdropImage = backdropImage
        let topBands = edgeBandLuminances.prefix(2)
        if topBands.isEmpty {
            self.topEdgeIsDark = isDark
        } else {
            self.topEdgeIsDark = topBands.reduce(0, +) / Double(topBands.count) < 0.5
        }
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

    static let albumPageFallback = Color(.sRGB, red: 0.180, green: 0.140, blue: 0.105, opacity: 1)
    static let albumHeaderFallback = Color(.sRGB, red: 0.255, green: 0.205, blue: 0.155, opacity: 1)

    /// Album page base: the cover's raw mean colour normalised to a dark
    /// target luminance (AM's sampled page tone: warm cover -> rgb(53,36,18),
    /// cool sky cover -> rgb(36,38,38), deep red cover -> rgb(37,24,29)).
    /// Unlike `readableBase`, dark source colours are also lifted toward the
    /// target so a nearly-black cover never yields a pure-black page; unlike
    /// `artistReadableBase`, no blue/mauve colour bias is added.
    func albumToneBase(targetLuminance: Double = 0.019) -> Color {
        let rgb = [max(0, sourceRed), max(0, sourceGreen), max(0, sourceBlue)]
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        guard luminance > 0.000_000_5 else {
            return Color(.sRGB, red: 0.160, green: 0.155, blue: 0.150, opacity: 1)
        }
        let scale = pow(max(0.000_1, targetLuminance) / luminance, 1 / 2.2)
        let scaled = rgb.map { min(1, max(0, $0 * scale)) }
        // AM's page tones are slightly muted rather than fully saturated
        // cover hues; a small desaturation keeps vivid artwork from turning
        // the whole page into a neon colour while preserving its hue family.
        let desaturation = 0.16
        let luma = 0.2126 * scaled[0] + 0.7152 * scaled[1] + 0.0722 * scaled[2]
        let tinted = scaled.map { $0 * (1 - desaturation) + luma * desaturation }
        return Color(.sRGB, red: tinted[0], green: tinted[1], blue: tinted[2], opacity: 1)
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
        let backdrop = makeBackdropImage(from: image)
        let edgeBands = edgeBandLuminances(of: image)
        let assets = DetailArtworkAssets(red: red * sourceWeight + neutral,
                                         green: green * sourceWeight + neutral,
                                         blue: blue * sourceWeight + neutral,
                                         isDark: isDark, blurredImage: blurred,
                                         sourceRed: red, sourceGreen: green, sourceBlue: blue,
                                         edgeBandLuminances: edgeBands, backdropImage: backdrop)
        var cost = blurred.map { $0.width * $0.height * 4 } ?? 0
        if let backdrop { cost += backdrop.width * backdrop.height * 4 }
        cache.setObject(Box(assets), forKey: url as NSURL, cost: cost)
        return assets
    }

    /// Builds a 48px-max heavily blurred copy for the artist page backdrop.
    /// Kept separate from the 160px seam-aligned `blurredImage`; both are
    /// cached, so scrolling never runs a live Gaussian blur.
    private func makeBackdropImage(from image: CIImage) -> CGImage? {
        let extent = image.extent
        let dimension = max(extent.width, extent.height)
        guard dimension > 1 else { return nil }
        let strongBlur = CIFilter.gaussianBlur()
        strongBlur.inputImage = image.clampedToExtent()
        strongBlur.radius = 26
        guard let blurred = strongBlur.outputImage else { return nil }
        // `clampedToExtent()` leaves an infinite extent; crop back to the
        // source bounds before downscaling so the Lanczos output has finite,
        // predictable bounds and no runtime edge-extension border.
        let sourceRect = image.extent.integral
        let scale = CIFilter.lanczosScaleTransform()
        scale.inputImage = blurred.cropped(to: sourceRect)
        scale.scale = Float(48 / dimension)
        scale.aspectRatio = 1
        guard let scaled = scale.outputImage else { return nil }
        let outputExtent = scaled.extent.integral
        guard outputExtent.width.isFinite, outputExtent.height.isFinite,
              outputExtent.width >= 1, outputExtent.height >= 1 else { return nil }
        let normalized = scaled.transformed(by: CGAffineTransform(
            translationX: -outputExtent.minX, y: -outputExtent.minY))
        let normalizedRect = CGRect(origin: .zero, size: outputExtent.size)
        return context.createCGImage(normalized.cropped(to: normalizedRect), from: normalizedRect,
                                     format: .RGBA8, colorSpace: colorSpace)
    }

    /// Samples the left and right edges (where the floating back / share /
    /// more controls sit) across 8 vertical bands. Core Image coordinates are
    /// bottom-left origin, so band 0 is cropped from the top of the image.
    private func edgeBandLuminances(of image: CIImage) -> [Double] {
        let extent = image.extent
        let width = extent.width
        let height = extent.height
        guard width > 1, height > 1, width.isFinite, height.isFinite else { return [] }
        let bandCount = 8
        let bandHeight = height / CGFloat(bandCount)
        let sideWidth = width * 0.24
        var bands: [Double] = []
        bands.reserveCapacity(bandCount)
        for band in 0..<bandCount {
            let bandTop = extent.maxY - CGFloat(band) * bandHeight
            let y = max(extent.minY, bandTop - bandHeight)
            let left = CGRect(x: extent.minX, y: y, width: sideWidth, height: bandHeight)
            let right = CGRect(x: extent.maxX - sideWidth, y: y, width: sideWidth, height: bandHeight)
            let values = [left, right].compactMap { areaLuminance(of: image, in: $0) }
            let average = values.isEmpty ? 0.5 : values.reduce(0, +) / Double(values.count)
            bands.append(average)
        }
        return bands
    }

    private func areaLuminance(of image: CIImage, in rect: CGRect) -> Double? {
        guard rect.width > 0, rect.height > 0 else { return nil }
        let average = CIFilter.areaAverage()
        average.inputImage = image
        average.extent = rect
        guard let output = average.outputImage else { return nil }
        var pixel = [UInt8](repeating: 0, count: 4)
        context.render(output, toBitmap: &pixel, rowBytes: 4,
                       bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                       format: .RGBA8, colorSpace: colorSpace)
        let r = Double(pixel[0]) / 255
        let g = Double(pixel[1]) / 255
        let b = Double(pixel[2]) / 255
        return 0.2126 * r + 0.7152 * g + 0.0722 * b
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

/// Luminance profile of the hero artwork's left/right edges, emitted only by
/// the Apple Music artist page. `ArtistDetailView` hands it to the header,
/// which resolves the floating toolbar's light/dark scheme from the band
/// currently behind the bar. Keeping the decision in the header means scroll
/// geometry updates never re-render the whole artist page on every frame.
struct ArtistBackdropChromeProfile: Equatable {
    let edgeBandLuminances: [Double]

    static let empty = ArtistBackdropChromeProfile(edgeBandLuminances: [])

    /// Effective luminance behind a top bar covering `barHeight` points,
    /// starting at `scrollOffset` points into the square hero artwork.
    /// Returns nil when there is no sampled artwork or the bar is over the
    /// dark page base (caller falls back to white-ink dark scheme).
    func toolbarLuminance(scrollOffset: CGFloat,
                          artworkSide: CGFloat,
                          barHeight: CGFloat = 112) -> Double? {
        guard artworkSide > 1, !edgeBandLuminances.isEmpty else { return nil }
        let side = Double(artworkSide)
        let offset = Double(max(0, scrollOffset))
        let bar = Double(max(1, barHeight))
        let start = min(1, offset / side)
        let end = (offset + bar) / side
        guard end > start else { return nil }
        if start >= 0.999 { return nil }

        let clampedEnd = min(1, end)
        let imageSpan = max(0, clampedEnd - start)
        let pageSpan = max(0, end - 1)
        let totalSpan = imageSpan + pageSpan
        guard totalSpan > 0 else { return nil }

        let count = edgeBandLuminances.count
        var weighted = 0.0
        if imageSpan > 0 {
            for index in 0..<count {
                let lower = Double(index) / Double(count)
                let upper = Double(index + 1) / Double(count)
                let overlap = max(0, min(clampedEnd, upper) - max(start, lower))
                if overlap > 0 {
                    weighted += edgeBandLuminances[index] * (overlap / totalSpan)
                }
            }
        }
        // The page base below the hero is dark; blend it in for the portion
        // of the bar that has scrolled past the square artwork.
        let pageBaseLuminance = 0.135
        weighted += pageBaseLuminance * (pageSpan / totalSpan)

        // Approximate the hero photo mask + dark seam scrim near the bottom:
        // the sharp photo starts fading into the blurred/dark base around the
        // halfway point and is heavily darkened by the time it reaches the seam.
        let mid = (start + clampedEnd) / 2
        let scrim = max(0, min(1, (mid - 0.45) / 0.40)) * 0.28
        let fadeToPage = max(0, min(1, (mid - 0.66) / 0.34))
        let fadeMix = fadeToPage * 0.5
        let effective = (weighted * (1 - scrim)) * (1 - fadeMix) + pageBaseLuminance * fadeMix
        return max(0, min(1, effective))
    }

    /// Resolves the bar appearance with hysteresis so a scroll position
    /// hovering around the luminance threshold cannot flicker black/white.
    func toolbarScheme(scrollOffset: CGFloat,
                       artworkSide: CGFloat,
                       barHeight: CGFloat = 112,
                       previous: ColorScheme?) -> ColorScheme {
        guard let luminance = toolbarLuminance(scrollOffset: scrollOffset,
                                               artworkSide: artworkSide,
                                               barHeight: barHeight) else {
            return .dark
        }
        if let previous {
            if previous == .light {
                return luminance < 0.42 ? .dark : .light
            }
            return luminance > 0.58 ? .light : .dark
        }
        return luminance >= 0.50 ? .light : .dark
    }
}

struct ArtistBackdropChromeProfileKey: PreferenceKey {
    static var defaultValue: ArtistBackdropChromeProfile = .empty
    static func reduce(value: inout ArtistBackdropChromeProfile,
                       nextValue: () -> ArtistBackdropChromeProfile) {
        value = nextValue()
    }
}

struct DetailArtworkBackground: ViewModifier {
    let artworkURL: String?
    /// Optional second choice when `artworkURL` cannot be decoded. The artist
    /// page uses this for the motion-artwork preview frame: if that preview
    /// fails it falls back to the provider's still artist portrait, never to a
    /// blank or stale background.
    var fallbackArtworkURL: String? = nil
    var enabled = true
    /// Stay transparent instead of painting the page background (shared aurora behind).
    var transparentWhenDisabled = false
    /// Apple Music artist page: full-page dark blurred artwork base derived from
    /// the hero colour (header base → page base), always white content. Other
    /// pages keep their existing light/dark artwork background unchanged.
    var darkArtistBackdrop = false
    /// Phone album page: a single cover-toned page base (cover mean colour
    /// normalised to a readable dark tone) applied from the hero through the
    /// last track and release section. No blurred-image seam or black base;
    /// the cover's own bottom fade ends on exactly the same page colour.
    var albumToneBackdrop = false
    /// Tone sampled from the shared-card snapshot at push time, shown until
    /// the full artwork assets resolve so the hand-off never flashes the
    /// warm fallback colour before the cover-derived tone appears.
    var albumToneSeed: Color? = nil
    var seedImage: PlatformImage? = nil
    @Environment(\.colorScheme) private var systemScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var assets: DetailArtworkAssets?
    @State private var backgroundID = 0
    @State private var foregroundScheme: ColorScheme?

    private var palette: DetailArtworkAssets {
        assets ?? .fallback(dark: systemScheme == .dark)
    }

    /// Pre-asset / failed-image fallback: a dark neutral mauve pair with
    /// enough contrast for white titles, controls and toolbar glyphs. The
    /// previous medium-gray fallback sat too close to white ink on a small
    /// glass capsule over a light failure state.
    private static let artistHeaderFallback = Color(.sRGB, red: 0.285, green: 0.272, blue: 0.300, opacity: 1)
    private static let artistPageFallback = Color(.sRGB, red: 0.150, green: 0.143, blue: 0.165, opacity: 1)

    private var artistHeaderBase: Color {
        assets?.artistReadableBase(targetLuminance: 0.18) ?? Self.artistHeaderFallback
    }

    private var artistPageBase: Color {
        assets?.artistReadableBase(targetLuminance: 0.122) ?? Self.artistPageFallback
    }

    private var albumHeaderBase: Color {
        if let assets { return assets.albumToneBase(targetLuminance: 0.038) }
        if let albumToneSeed { return albumToneSeed }
        return DetailArtworkAssets.albumHeaderFallback
    }

    private var albumPageBase: Color {
        if let assets { return assets.albumToneBase(targetLuminance: 0.019) }
        if let albumToneSeed { return albumToneSeed }
        return DetailArtworkAssets.albumPageFallback
    }

    private var forcedDarkBackdrop: Bool {
        darkArtistBackdrop || albumToneBackdrop
    }

    private var pageBackgroundColor: Color {
        if albumToneBackdrop { return albumPageBase }
        if darkArtistBackdrop { return artistPageBase }
        return palette.background
    }

    var phoneLayout = PhonePageLayout()
    private var usesArtworkBackground: Bool {
        enabled && phoneLayout.isEnabled
    }
    private var foregroundSchemeValue: ColorScheme {
        usesArtworkBackground ? (forcedDarkBackdrop ? .dark : (foregroundScheme ?? systemScheme)) : systemScheme
    }

    func body(content: Content) -> some View {
        content
            .background {
                if usesArtworkBackground {
                    GeometryReader { geometry in
                        ZStack {
                            if albumToneBackdrop {
                                albumBackdropLayer(size: geometry.size)
                            } else if darkArtistBackdrop {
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
                        value: usesArtworkBackground ? pageBackgroundColor : nil)
            .preference(key: DetailArtworkForegroundSchemeKey.self,
                        value: usesArtworkBackground ? foregroundSchemeValue : nil)
            .preference(key: ArtistBackdropChromeProfileKey.self,
                        value: darkArtistBackdrop && usesArtworkBackground
                            ? ArtistBackdropChromeProfile(edgeBandLuminances: assets?.edgeBandLuminances ?? [])
                            : .empty)
            .environment(\.colorScheme, usesArtworkBackground
                         ? (forcedDarkBackdrop ? .dark : (foregroundScheme ?? systemScheme))
                         : systemScheme)
            #if os(iOS)
            .modifier(LegacyBarColorScheme(
                navigationScheme: forcedDarkBackdrop ? nil : foregroundSchemeValue,
                // Phone album page must leave the bottom tab/mini-player bar
                // untouched; only the artist page (and legacy artwork pages)
                // keep tinting the tab bar with the page scheme.
                tabBarScheme: albumToneBackdrop ? nil : foregroundSchemeValue))
            #endif
            .task(id: "\(artworkURL ?? "")|\(fallbackArtworkURL ?? "")|\(usesArtworkBackground)|\(darkArtistBackdrop)|\(albumToneBackdrop)") {
                guard usesArtworkBackground else { return }
                guard let loaded = await loadArtworkAssets(primary: artworkURL,
                                                          fallback: fallbackArtworkURL),
                      !Task.isCancelled else { return }
                if let current = assets, current === loaded.assets { return }
                // A cache hit on first presentation needs no delayed reveal.
                let duration = assets == nil ? 0.4 : 0.55
                let animation: Animation? = reduceMotion || (assets == nil && loaded.cached)
                    // Gentle onset followed by a longer settling phase, without
                    // the pronounced middle acceleration of the standard easeInOut.
                    ? nil : .timingCurve(0.25, 0, 0.2, 1, duration: duration)
                withAnimation(animation) {
                    assets = loaded.assets
                    backgroundID += 1
                }
                var transaction = Transaction(animation: nil)
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    foregroundScheme = forcedDarkBackdrop ? .dark : (loaded.assets.isDark ? .dark : .light)
                }
            }
    }

    /// Tries the preferred artwork first, then the still fallback. Cache hits
    /// avoid another decode and keep the first-presentation reveal immediate.
    private func loadArtworkAssets(primary: String?,
                                   fallback: String?) async -> (assets: DetailArtworkAssets, cached: Bool)? {
        let provider = DetailArtworkProvider.shared
        var seen = Set<String>()
        for candidate in [primary, fallback] {
            guard let candidate, !candidate.isEmpty, seen.insert(candidate).inserted,
                  let url = URL(string: candidate) else { continue }
            if let cached = await provider.cachedAssets(for: url) {
                return (cached, true)
            }
            if let loaded = await provider.assets(for: url) {
                return (loaded, false)
            }
        }
        return nil
    }

    /// Phone album backdrop: one cover-toned page colour from top to bottom.
    /// The slightly lighter `albumHeaderBase` only tints the area behind the
    /// hero/status bar and dissolves into `albumPageBase` before the hero
    /// artwork's bottom fade ends, so the hero, pills, tracks, release info
    /// and the bottom safe area all sit on the exact same page colour. There
    /// is no second image, no mirrored strip and no black base.
    private func albumBackdropLayer(size: CGSize) -> some View {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let headerReach = min(0.48, max(0.30, 430 / height))
        let texture = palette.backdropImage ?? palette.blurredImage
        return ZStack(alignment: .top) {
            albumPageBase
            LinearGradient(stops: [
                .init(color: albumHeaderBase, location: 0),
                .init(color: albumHeaderBase.opacity(0.72), location: headerReach * 0.42),
                .init(color: albumHeaderBase.opacity(0.28), location: headerReach * 0.76),
                .init(color: albumPageBase, location: headerReach)
            ], startPoint: .top, endPoint: .bottom)
            if let image = texture {
                // A trace of the baked 48px blur keeps the tone from feeling
                // flat; it is capped below 9% alpha and masked continuously to
                // clear before the page base, so it can never form a band.
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: width, height: height)
                    .opacity(0.085)
                    .mask(LinearGradient(stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black.opacity(0.55), location: headerReach * 0.6),
                        .init(color: .clear, location: min(1, headerReach * 1.25))
                    ], startPoint: .top, endPoint: .bottom))
            }
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    /// AM artist page backdrop: ONE full-page baked blurred artwork layer,
    /// masked with a single continuous vertical gradient so there is no
    /// horizontal boundary between the square hero area and the content
    /// below. The previous implementation joined two separate images (the top
    /// square + a 180°-rotated continuation) at exactly `artworkHeight`:
    ///  - `rotationEffect(.degrees(180))` flipped BOTH axes, so the left and
    ///    right pixels swapped across the seam, producing an abrupt horizontal
    ///    brightness step on asymmetric artwork (confirmed on the Zhou /
    ///    The Weeknd device screenshots at y = 430pt);
    ///  - two separately clipped / rotated image layers meeting at one exact
    ///    point can anti-alias to a 1px gap exposing the brighter gradient
    ///    underneath.
    /// Stretching the same 48px heavily blurred bitmap over the whole page and
    /// fading it through one mask removes both failure modes structurally:
    /// there is no second image layer, no mirror fold and no splice line to
    /// hide. Its fade terminates on `artistPageBase`, the exact page colour
    /// emitted through `AppPageBackgroundKey`, so the bottom of the backdrop
    /// and the content background are the same colour.
    private func artistBackdropLayer(size: CGSize) -> some View {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let artworkHeight = min(height, width)
        let headerEnd = min(1, artworkHeight / height)
        let fadeDistance = min(max(180, artworkHeight * 0.48), max(1, height - artworkHeight))
        let fadeEnd = min(1, (artworkHeight + fadeDistance) / height)
        let hasFadeTail = fadeEnd > headerEnd + 0.0001
        let backdrop = palette.backdropImage ?? palette.blurredImage
        return ZStack(alignment: .top) {
            // Single source of truth for the page colour below the artwork.
            artistPageBase
            if let image = backdrop {
                artistBlurredBackdrop(image, size: size,
                                      headerEnd: headerEnd, fadeEnd: fadeEnd,
                                      hasFadeTail: hasFadeTail)
            } else {
                artistFallbackBackdrop(size: size,
                                       headerEnd: headerEnd, fadeEnd: fadeEnd,
                                       hasFadeTail: hasFadeTail)
            }
            // Keep white page copy, cards and song rows readable over the
            // brightest artist photos without flattening the hero photo.
            // All stops are strictly ordered and the gradient is black-only
            // (never a white/light veil that could show as a bright line).
            artistReadabilityGradient(headerEnd: headerEnd)
        }
        .frame(width: size.width, height: size.height)
    }

    private func artistBlurredBackdrop(_ image: CGImage, size: CGSize,
                                       headerEnd: CGFloat, fadeEnd: CGFloat,
                                       hasFadeTail: Bool) -> some View {
        let width = max(1, size.width)
        let height = max(1, size.height)
        let tail = max(0, fadeEnd - headerEnd)
        // One image layer, one continuous alpha ramp. The image stays fully
        // opaque through the visible hero, is ~80% at the square's lower edge
        // (matching the old seam brightness over the dark page base), then
        // dissolves smoothly to exactly 0 by `fadeEnd` without a second image
        // or any horizontal joint.
        var maskStops: [Gradient.Stop] = []
        if hasFadeTail {
            maskStops = [
                .init(color: .black, location: 0),
                .init(color: .black, location: min(1, headerEnd * 0.50)),
                .init(color: .black.opacity(0.95), location: min(1, headerEnd * 0.72)),
                .init(color: .black.opacity(0.80), location: headerEnd),
                .init(color: .black.opacity(0.50), location: headerEnd + tail * 0.36),
                .init(color: .black.opacity(0.18), location: headerEnd + tail * 0.70),
                .init(color: .clear, location: fadeEnd)
            ]
        } else {
            maskStops = [
                .init(color: .black, location: 0),
                .init(color: .black, location: 1)
            ]
        }
        // Darkening scrim over the photo's lower fade + button band (warm,
        // dimmed artwork blur, as on AM); fades out to clear with the image
        // tail, so it never creates an edge of its own.
        var scrimStops: [Gradient.Stop] = [
            .init(color: .clear, location: 0),
            .init(color: .clear, location: min(1, headerEnd * 0.42)),
            .init(color: .black.opacity(0.06), location: min(1, headerEnd * 0.60)),
            .init(color: .black.opacity(0.15), location: min(1, headerEnd * 0.80)),
            .init(color: .black.opacity(0.24), location: headerEnd)
        ]
        if hasFadeTail {
            scrimStops.append(.init(color: .black.opacity(0.18), location: headerEnd + tail * 0.22))
            scrimStops.append(.init(color: .black.opacity(0.07), location: headerEnd + tail * 0.52))
            scrimStops.append(.init(color: .clear, location: fadeEnd))
        }
        return ZStack(alignment: .top) {
            Image(decorative: image, scale: 1)
                .resizable()
                .interpolation(.high)
                .frame(width: width, height: height)
                .mask(LinearGradient(stops: maskStops, startPoint: .top, endPoint: .bottom))
            LinearGradient(stops: scrimStops, startPoint: .top, endPoint: .bottom)
        }
        .frame(width: size.width, height: size.height, alignment: .top)
    }

    private func artistFallbackBackdrop(size: CGSize,
                                        headerEnd: CGFloat, fadeEnd: CGFloat,
                                        hasFadeTail: Bool) -> some View {
        let stops: [Gradient.Stop]
        if hasFadeTail {
            stops = [
                .init(color: artistHeaderBase, location: 0),
                .init(color: artistHeaderBase.opacity(0.94), location: max(0, headerEnd * 0.72)),
                .init(color: artistHeaderBase.opacity(0.62), location: headerEnd),
                .init(color: artistPageBase, location: fadeEnd)
            ]
        } else {
            stops = [
                .init(color: artistHeaderBase, location: 0),
                .init(color: artistPageBase, location: 1)
            ]
        }
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
            .frame(width: size.width, height: size.height)
    }

    private func artistReadabilityGradient(headerEnd: CGFloat) -> some View {
        let start = max(0, min(0.95, headerEnd - 0.02))
        var stops: [Gradient.Stop] = [
            .init(color: .clear, location: 0),
            .init(color: .clear, location: start)
        ]
        let mid = headerEnd + 0.12
        if mid < 1 {
            stops.append(.init(color: .black.opacity(0.08), location: mid))
        }
        stops.append(.init(color: .black.opacity(0.16), location: 1))
        return LinearGradient(stops: stops, startPoint: .top, endPoint: .bottom)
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
    /// nil leaves the navigation bar to the page's own dynamic toolbar modifier
    /// (the artist page resolves its nav bar per scroll position).
    let navigationScheme: ColorScheme?
    /// nil leaves the bottom tab bar untouched (phone album page).
    let tabBarScheme: ColorScheme?

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            content
        } else if let navigationScheme, let tabBarScheme {
            content
                .toolbarColorScheme(navigationScheme, for: .navigationBar)
                .toolbarColorScheme(tabBarScheme, for: .tabBar)
        } else if let navigationScheme {
            content
                .toolbarColorScheme(navigationScheme, for: .navigationBar)
        } else if let tabBarScheme {
            content
                .toolbarColorScheme(tabBarScheme, for: .tabBar)
        } else {
            content
        }
    }
}
#endif
