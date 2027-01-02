import Combine
import Dispatch
import SwiftUI

/// A tall editorial card: a cover whose lower edge melts into a text area.
struct FeaturedCard: View {
    static let width: CGFloat = 250
    static let height: CGFloat = 334

    let provider: MusicProvider
    let coverURL: URL?
    let headline: String
    let caption: String
    let detail: String
    /// The hover play button takes the mark's corner.
    var hidesMark = false
    /// Some big cards move: slow cover zoom plus flowing palette shapes,
    /// Apple Music editorial-card style. The rest stay still.
    var animated = false
    /// Shared-element cover visibility: hides only the cover artwork (not the
    /// card's text/gradient surface) while the lifted cover is on screen.
    var zoomVisibility: SharedZoomVisibility? = nil
    @State private var flowing = false
    @State private var tabVisible = true
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.tabRootActive) private var tabRootActive

    var body: some View {
        ZStack(alignment: .bottomLeading) {
            FeaturedCoverArtwork(url: coverURL, fallbackColor: provider.palette[2],
                                 animated: animated, visibility: zoomVisibility)
                .scaleEffect(animated && flowing ? 1.09 : 1.0)
            if animated { flowShapes }
            labels
        }
        .frame(width: Self.width, height: Self.height)
        .modifier(FeaturedCardSurface(animated: animated))
        .onAppear { syncFlowing() }
        .onDisappear { stopFlowing() }
        .onChange(of: scenePhase) { _ in syncFlowing() }
        .onChange(of: tabRootActive) { _ in syncFlowing() }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            guard tabVisible != visible else { return }
            tabVisible = visible
            syncFlowing()
        }
        // Kept outside the flattened card surface so hover fade never re-rasterizes the card bitmap.
        .overlay(alignment: .topTrailing) {
            mark
                .foregroundStyle(.white)
                .opacity(hidesMark ? 0 : 1)
                .animation(AppAnimation.spring, value: hidesMark)
        }
        .background {
            if let shadow = FeaturedCardShadow.image {
                shadow
                    .frame(width: Self.width + FeaturedCardShadow.margin * 2,
                           height: Self.height + FeaturedCardShadow.margin * 2)
                    .allowsHitTesting(false)
            }
        }
        .contentShape(RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous))
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("\(provider.name)，\(headline)，\(detail)")
    }

    private func syncFlowing() {
        if animated, !reduceMotion, tabVisible, tabRootActive, scenePhase == .active {
            startFlowing()
        } else {
            stopFlowing()
        }
    }

    private func startFlowing() {
        guard animated, !reduceMotion, tabVisible, tabRootActive,
              scenePhase == .active, !flowing else { return }
        // 延迟 800ms 再播：入场/滚动初期不叠动态封面开销。
        Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(800))
            guard animated, !reduceMotion, tabVisible, tabRootActive,
                  scenePhase == .active, !flowing else { return }
            withAnimation(.easeInOut(duration: 9).repeatForever(autoreverses: true)) {
                flowing = true
            }
        }
    }

    /// Actually end the repeat-forever animation: resetting the state
    /// inside a no-animation transaction removes the layer animation
    /// instead of leaving it running on a mounted-but-hidden tab.
    private func stopFlowing() {
        guard flowing else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { flowing = false }
    }

    private var flowShapes: some View {
        // Radial gradients instead of live blur filters: blurred shapes
        // re-blur on every animation frame, and with several animated
        // cards on screen that alone can pin the GPU.
        ZStack {
            Circle()
                .fill(RadialGradient(colors: [provider.palette[1].opacity(0.45), provider.palette[1].opacity(0)],
                                     center: .center, startRadius: 0, endRadius: 130))
                .frame(width: 260, height: 260)
                .offset(x: flowing ? 86 : 30, y: flowing ? -118 : -158)
            Capsule()
                .fill(RadialGradient(colors: [provider.palette[3].opacity(0.40), provider.palette[3].opacity(0)],
                                     center: .center, startRadius: 0, endRadius: 150))
                .frame(width: 300, height: 160)
                .rotationEffect(.degrees(flowing ? -18 : -34))
                .offset(x: flowing ? -52 : -96, y: 118)
        }
        .frame(width: Self.width, height: Self.height)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private var labels: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.micro) {
            Text(caption)
                .font(.system(size: 13))
                .opacity(0.9)
                .lineLimit(1)
            Text(headline)
                .font(.system(size: 17, weight: .semibold))
                .lineLimit(1)
            Text(detail)
                .font(.system(size: 14))
                .opacity(0.95)
                .lineLimit(1)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, Theme.Spacing.component)
        .padding(.bottom, Theme.Spacing.component)
        .foregroundStyle(.white)
    }

    private var mark: some View {
        HStack(spacing: 6) {
            PlatformMark(provider: provider, size: 20)
            Text(provider.shortName).font(.system(size: 14, weight: .bold, design: .rounded))
        }
        .shadow(color: .black.opacity(0.45), radius: 4)
        .padding(.top, 17)
        .padding(.trailing, Theme.Spacing.component)
    }

}

/// Loads the featured cover once and shares the decoded image between the
/// sharp upper square and the blurred mirrored reflection underneath.
private struct FeaturedCoverArtwork: View {
    let url: URL?
    let fallbackColor: Color
    var animated = false
    var visibility: SharedZoomVisibility? = nil
    @State private var imageState: CachedImageState

    init(url: URL?, fallbackColor: Color, animated: Bool = false,
         visibility: SharedZoomVisibility? = nil) {
        self.url = url
        self.fallbackColor = fallbackColor
        self.animated = animated
        self.visibility = visibility
        let seeded = url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        _imageState = State(initialValue: CachedImageState(url: url, image: seeded))
    }

    var body: some View {
        let side = FeaturedCard.width
        let image = imageState.image(for: url) ?? url.flatMap { ImageCache.shared.cachedImage(for: $0) }
        ZStack(alignment: .top) {
            fallbackColor
            Group {
                if let image {
                    // Animated cards skip the mirrored blur layer: it
                    // re-blurs under the moving shapes every frame.
                    if !animated {
                    // The mirrored cover continues the artwork's own colors below its edge.
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side / 2, height: side / 2)
                        .clipped()
                        .blur(radius: 10, opaque: true)
                        .drawingGroup()
                        .scaleEffect(x: 2.3, y: -2.3)
                        .frame(width: side, height: side)
                        // Starts under the still opaque part of the cover, so its edge never shows.
                        .offset(y: side * 0.66)
                    }
                    Image(platformImage: image)
                        .resizable()
                        .aspectRatio(contentMode: .fill)
                        .frame(width: side, height: side)
                        .clipped()
                        .mask {
                            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78),
                                                   .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                } else {
                    DefaultCachedImagePlaceholder()
                        .frame(width: side, height: side)
                        .mask {
                            LinearGradient(stops: [.init(color: .black, location: 0), .init(color: .black, location: 0.78),
                                                   .init(color: .clear, location: 1)],
                                           startPoint: .top, endPoint: .bottom)
                        }
                }
            }
            .modifier(SharedZoomOptionalVisibility(visibility: visibility) { $0 })
            LinearGradient(stops: [.init(color: .clear, location: 0.55), .init(color: .black.opacity(0.42), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .frame(width: FeaturedCard.width, height: FeaturedCard.height, alignment: .top)
        .task(id: url) {
            guard let url else {
                imageState = CachedImageState()
                return
            }
            let memoryHit = ImageCache.shared.cachedImage(for: url)
            if imageState.url != url || memoryHit != nil {
                imageState = CachedImageState(url: url, image: memoryHit)
            }
            guard memoryHit == nil else { return }
            let loadBegan = DispatchTime.now()
            let cached = await ImageCache.shared.image(for: url, priority: .urgent) { preview in
                guard !Task.isCancelled else { return }
                imageState.finish(preview, for: url)
            }
            if let cached {
                let ms = (DispatchTime.now().uptimeNanoseconds - loadBegan.uptimeNanoseconds) / 1_000_000
                DiagFlags.firstRequest(source: "首页精选卡封面",
                                       detail: "首个可见封面就绪 耗时=\(ms)ms host=\(url.host ?? "-")")
            }
            guard !Task.isCancelled, let cached else { return }
            imageState.finish(cached, for: url)
        }
    }
}

/// One pre-rendered drop shadow shared by every featured card. All featured
/// cards have identical geometry, so a single cached bitmap replaces dozens
/// of live Core Animation shadow passes during scrolling.
@MainActor
private enum FeaturedCardShadow {
    static let margin: CGFloat = 26
    static let image: Image? = {
        let shape = RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
        let renderer = ImageRenderer(content:
            ZStack {
                shape.fill(.black)
                    .padding(1)
                    .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                    .shadow(color: .black.opacity(0.14), radius: 10, y: 5)
                shape.fill(.black)
                    .padding(1)
                    .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .padding(margin)
        )
        renderer.scale = 1
        return renderer.cgImage.map { Image(decorative: $0, scale: 1) }
    }()
}

/// Appears in a featured card's top trailing corner under a pointer or Apple Pencil.
struct FeaturedCardPlayButton: View {
    let provider: MusicProvider
    let visible: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: "play.fill")
                .font(.system(size: 14, weight: .bold))
                .foregroundStyle(provider.palette[2])
                .offset(x: 1)
                .frame(width: 36, height: 36)
                .background(.white, in: Circle())
                .shadow(color: .black.opacity(0.2), radius: 6, y: 2)
                .contentShape(Circle())
        }
        .buttonStyle(.pressable)
        .opacity(visible ? 1 : 0)
        .scaleEffect(visible ? 1 : 0.7)
        .animation(AppAnimation.spring, value: visible)
        // Opacity alone leaves it clickable while invisible.
        .allowsHitTesting(visible)
        .help("播放")
        // The card itself offers playing as an accessibility action.
        .accessibilityHidden(true)
        .padding(9)
    }
}

/// Rounds the card and draws its hairline edge.
///
/// A clipped stack is a masked offscreen pass the compositor repeats on every
/// frame the card moves, so the whole card is flattened into one bitmap.
private struct FeaturedCardSurface: ViewModifier {
    var animated = false

    private var shape: RoundedRectangle {
        RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
    }

    func body(content: Content) -> some View {
        // Animated cards skip the flattening bitmap so their motion lives.
        if animated {
            content.clipShape(shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
        } else {
            content.clipShape(shape)
                .overlay { shape.strokeBorder(.primary.opacity(0.08), lineWidth: 0.5) }
                .drawingGroup()
        }
    }
}
