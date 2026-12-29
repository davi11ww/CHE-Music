import SwiftUI

/// True when a shared aurora already sits behind the page (the three tab
/// roots), so the page itself must stay transparent above it.
private struct AmbientBackdropActiveKey: EnvironmentKey {
    static let defaultValue = false
}

extension EnvironmentValues {
    var ambientBackdropActive: Bool {
        get { self[AmbientBackdropActiveKey.self] }
        set { self[AmbientBackdropActiveKey.self] = newValue }
    }
}

extension AggregateHomeModel {
    /// Covers lending their colours/artwork to the ambient backdrop: featured
    /// cards first, then daily songs, playlists, radars and new albums.
    var ambientCoverURLs: [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        func add(_ url: URL?) {
            guard let url, seen.insert(url.absoluteString).inserted, urls.count < 36 else { return }
            urls.append(url)
        }
        for slot in featureSlots { add(slot.feature?.coverURL) }
        for home in homes {
            for track in home.daily.prefix(12) { add(track.album.picUrl?.resizedImageURL(256)) }
            for playlist in home.featuredPlaylists { add(playlist.coverURL?.resizedImageURL(256)) }
            for radar in home.radars { add(radar.coverURL?.resizedImageURL(256)) }
            for album in home.albums { add(album.picUrl?.resizedImageURL(256)) }
        }
        return urls
    }
}

/// Scheme 1: a slowly flowing fluid aurora tinted by the user's own covers,
/// shared behind all three tab roots （主页 / 探索 / 音乐库） so switching tabs
/// never makes it jump. Same cover-coloured fluid language as the
/// now-playing backdrop, kept faint so the black-and-white theme holds.
struct AuroraBackdropView: View {
    let coverURLs: [URL]

    @Environment(\.colorScheme) private var colorScheme
    private var base: Color { Theme.LikedMusic.background(colorScheme) }
    private var isDark: Bool { colorScheme == .dark }

    var body: some View {
        ZStack {
            base
            GeometryReader { geometry in
                let size = geometry.size
                TimelineView(.animation(minimumInterval: 1.0 / 20.0,
                                        paused: Platform.isReduceMotionEnabled)) { timeline in
                    let t = Platform.isReduceMotionEnabled
                        ? 0.0
                        : timeline.date.timeIntervalSinceReferenceDate
                    ZStack {
                        ForEach(0..<3, id: \.self) { index in
                            blob(index: index, time: t, size: size)
                        }
                    }
                }
                .overlay(base.opacity(isDark ? 0.52 : 0.62))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    @ViewBuilder
    private func blob(index: Int, time: Double, size: CGSize) -> some View {
        let phase = Double(index) * 2.1
        let x = size.width * (0.22 + 0.28 * Double(index))
            + CGFloat(sin(time / 17 + phase)) * size.width * 0.16
        let y = size.height * (0.16 + 0.24 * Double(index))
            + CGFloat(cos(time / 23 + phase * 1.3)) * size.height * 0.10
        let diameter = max(size.width, size.height) * 0.85
        Group {
            if coverURLs.indices.contains(index * 3) {
                CachedAsyncImage(url: coverURLs[index * 3], animated: false)
            } else {
                Circle().fill(isDark
                    ? Color(red: 0.16, green: 0.16, blue: 0.22)
                    : Color(red: 0.82, green: 0.84, blue: 0.90))
            }
        }
        .frame(width: diameter, height: diameter)
        .clipShape(Circle())
        .blur(radius: 70)
        .saturation(1.35)
        .opacity(isDark ? 0.55 : 0.45)
        .position(x: x, y: y)
    }
}

/// Scheme 2, home only: tilted rows of cover tiles drifting like a conveyor
/// across the top third, under frosted glass and a gradient dissolving into
/// the aurora. Parallax-lags and fades out as the page scrolls. With too
/// few covers it stays away and the aurora carries the page alone.
struct HomeCoverWall: View {
    let coverURLs: [URL]
    /// Vertical scroll offset of the home list (0 at rest, negative scrolled up).
    let scrollOffset: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    private var base: Color { Theme.LikedMusic.background(colorScheme) }
    private var isDark: Bool { colorScheme == .dark }

    private var wallOpacity: Double {
        Double(min(max(1 + scrollOffset / 300, 0), 1))
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if coverURLs.count >= 4 {
                wall
                    .opacity(wallOpacity)
                    .offset(y: min(max(-scrollOffset * 0.35, 0), 120))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(.easeInOut(duration: 0.6), value: coverURLs.count >= 4)
    }

    private var wall: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            TimelineView(.animation(minimumInterval: 1.0 / 20.0,
                                    paused: Platform.isReduceMotionEnabled)) { timeline in
                let t = Platform.isReduceMotionEnabled
                    ? 0.0
                    : timeline.date.timeIntervalSinceReferenceDate
                VStack(spacing: 10) {
                    ForEach(0..<4, id: \.self) { row in
                        wallRow(row: row, time: t, width: width)
                    }
                }
                .rotationEffect(.degrees(-7))
                .scaleEffect(1.25)
                .frame(width: width, height: 330, alignment: .center)
            }
            .frame(width: width, height: 330)
            .clipped()
            .overlay {
                Rectangle()
                    .fill(.ultraThinMaterial)
                    .opacity(0.55)
            }
            .overlay {
                LinearGradient(
                    stops: [
                        .init(color: base.opacity(isDark ? 0.30 : 0.35), location: 0),
                        .init(color: base.opacity(0.05), location: 0.35),
                        .init(color: base.opacity(0.75), location: 0.78),
                        .init(color: base, location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
        .frame(height: 330)
    }

    private func wallRow(row: Int, time: Double, width: CGFloat) -> some View {
        let tile: CGFloat = 74
        let pitch = tile + 10
        let count = Int(width / pitch) + 4
        // Alternate drift direction per row; wrap by one tile pitch so the
        // conveyor never shows a seam. Covers repeat with a row offset so a
        // short library still fills the wall without obvious tiling.
        let speed = row.isMultiple(of: 2) ? 7.0 : -5.0
        let drift = CGFloat((time * speed).truncatingRemainder(dividingBy: Double(pitch)))
        return HStack(spacing: 10) {
            ForEach(0..<count, id: \.self) { column in
                let url = coverURLs[(row * 5 + column) % coverURLs.count]
                CachedAsyncImage(url: url, animated: false)
                    .frame(width: tile, height: tile)
                    .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
        .offset(x: drift - pitch)
        .frame(width: width, alignment: .leading)
    }
}
