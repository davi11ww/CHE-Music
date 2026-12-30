import Combine
import SwiftUI

extension AggregateHomeModel {
    /// Covers lending their colours/artwork to the ambient backdrop: featured
    /// cards first, then daily songs, playlists, radars and new albums.
    var ambientCoverURLs: [URL] {
        // Memoized with the feature slots: this getter runs inside view
        // bodies, and recomputing it (plus its UserDefaults cache
        // check) on every pass was part of the launch freeze.
        // 极光与封面墙是正式功能，不受诊断开关影响。
        if let cachedAmbientCoverURLs { return cachedAmbientCoverURLs }
        var seen = Set<String>()
        var urls: [URL] = []
        func add(_ url: URL?) {
            guard let url, seen.insert(url.absoluteString).inserted, urls.count < 36 else { return }
            urls.append(url)
        }
        for slot in featureSlots { add(slot.feature?.coverURL) }
        for home in homes {
            for track in home.daily.prefix(12) { add(track.album.picUrl?.resizedImageURL(256)) }
            for track in home.suggestions.likedTracks.prefix(12) {
                add(track.album.picUrl?.resizedImageURL(256))
            }
            for playlist in home.featuredPlaylists { add(playlist.coverURL?.resizedImageURL(256)) }
            for radar in home.radars { add(radar.coverURL?.resizedImageURL(256)) }
            for album in home.albums { add(album.picUrl?.resizedImageURL(256)) }
            // 发现模块与资料库歌单补齐数据源：早期只有基准平台时
            // 墙上只有几个专辑来回重复，看着像没铺满。
            for content in home.discovery.contents.values {
                switch content {
                case .playlists(let playlists):
                    for playlist in playlists.prefix(12) { add(playlist.coverURL?.resizedImageURL(256)) }
                case .songs(let tracks):
                    for track in tracks.prefix(8) { add(track.album.picUrl?.resizedImageURL(256)) }
                }
            }
            for playlist in AggregateMode.shared.playlists(of: home.provider).prefix(16) {
                add(playlist.coverURL?.resizedImageURL(256))
            }
        }
        // Fill a thin early set from last session's covers so the wall
        // shows on the first frame; once a real set of four or more
        // lands it is frozen for the session. Recomputing (and
        // clearing) this on every data wave restarted the aurora
        // colour tasks and re-tiled the whole cover wall several
        // times a second right after launch — the one-second freeze.
        let realCount = urls.count
        // 不足 12 张用上次缓存补齐到墙满；真实封面凑齐 12 张才冻结，
        // 否则早期 4 张就冻结、后面平台到达也不再补，墙一直稀疏。
        if urls.count < 12 {
            for url in (UserDefaults.standard.stringArray(forKey: Self.ambientCoverCacheKey) ?? [])
                .compactMap(URL.init(string:)) {
                add(url)
                if urls.count >= 24 { break }
            }
        }
        // A set padded from last session's cache must not freeze or
        // overwrite the cache: stale signed URLs would pin the wall
        // and aurora to dead artwork for the whole session.
        guard realCount >= 12 else {
            // 填充结果也缓存（不写回 UserDefaults 缓存）；真实数据
            // 到达时 merged 发布会清掉未冻结的缓存重算。重算结果
            // 比上一份还少时保留上一份，封面墙加载后不消失。
            if urls.count >= 4 { lastAmbientCoverURLs = urls }
            let kept = urls.count >= lastAmbientCoverURLs.count ? urls : lastAmbientCoverURLs
            cachedAmbientCoverURLs = kept
            return kept
        }
        let strings = urls.map(\.absoluteString)
        if UserDefaults.standard.stringArray(forKey: Self.ambientCoverCacheKey) != strings {
            UserDefaults.standard.set(strings, forKey: Self.ambientCoverCacheKey)
        }
        cachedAmbientCoverURLs = urls
        lastAmbientCoverURLs = urls
        ambientCoverFrozen = true
        return urls
    }

    private static let ambientCoverCacheKey = "ambientCoverURLsCache"
}

/// Scheme 1: a slowly flowing fluid aurora tinted by the user's own covers,
/// behind each of the three tab roots （推荐 / 探索 / 音乐库）.
///
/// It lives inside each page's own background, not behind the TabView:
/// on iOS 26 the native tab controller's pages are opaque, so an aurora
/// placed behind the whole TabView is covered everywhere and never seen.
/// Each page carries the same aurora (same cover colours, same drift), so
/// switching tabs still reads as one continuous backdrop.
///
/// The blobs are radial gradients moved by a Core Animation transform —
/// no per-frame SwiftUI rebuild and no full-screen blur pass, which is
/// what made the previous TimelineView + blur(70) version both faint
/// (heavy dimming veil) and expensive.
struct AuroraBackdropView: View {
    let coverURLs: [URL]
    /// 精选页专属：切进来时极光快速渐变成更鲜活的配色，切走即恢复
    /// （每页各有自己的极光实例，离开精选页看到的还是原来的颜色）。
    var vivid = false

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @State private var colors: [Color] = AuroraBackdropView.fallbackPalette
    @State private var drifting = false
    @State private var tabVisible = true

    private var base: Color { Theme.LikedMusic.background(colorScheme) }
    private var isDark: Bool { colorScheme == .dark }

    /// Visible even before any cover colours arrive (or with an empty
    /// library): deep violet / blue / teal / magenta, Apple-Music-ish.
    private static let vividPalette: [Color] = [
        Color(red: 0.92, green: 0.25, blue: 0.55),
        Color(red: 0.98, green: 0.55, blue: 0.15),
        Color(red: 0.10, green: 0.75, blue: 0.85),
        Color(red: 0.55, green: 0.30, blue: 0.95),
    ]

    private static let fallbackPalette: [Color] = [
        Color(red: 0.36, green: 0.20, blue: 0.78),
        Color(red: 0.10, green: 0.35, blue: 0.85),
        Color(red: 0.05, green: 0.62, blue: 0.62),
        Color(red: 0.78, green: 0.25, blue: 0.55),
    ]

    var body: some View {
        ZStack {
            base
            GeometryReader { geometry in
                let size = geometry.size
                ZStack {
                    ForEach(0..<4, id: \.self) { index in
                        blob(index: index, size: size)
                    }
                }
                .frame(width: size.width, height: size.height)
            }
            // A light veil only: enough to keep text readable, not so
            // much that the aurora disappears (the old 0.52 veil over
            // 0.55-opacity blobs left ~26% colour and read as plain black).
            base.opacity(isDark ? 0.18 : 0.30)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            if vivid {
                // Fast gradient into the picks palette on entry.
                colors = Self.fallbackPalette
                withAnimation(.easeInOut(duration: 0.7)) { colors = Self.vividPalette }
            }
            startDrift()
        }
        .onDisappear { drifting = false }
        .onChange(of: scenePhase) { startDrift() }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            guard tabVisible != visible else { startDrift(); return }
            tabVisible = visible
            startDrift()
        }
        .task(id: coverURLs.prefix(12).map(\.absoluteString)) {
            if !vivid { await loadCoverColors() }
        }
    }

    /// Four tabs each carry an aurora; only the visible one may drift.
    /// Sixteen repeat-forever layers compositing off-screen is fill
    /// rate the visible page pays for.
    private func startDrift() {
        guard !Platform.isReduceMotionEnabled, tabVisible, scenePhase == .active else {
            if !tabVisible || scenePhase != .active { drifting = false }
            return
        }
        guard !drifting else { return }
        withAnimation(.easeInOut(duration: vivid ? 9 : 17).repeatForever(autoreverses: true)) {
            drifting = true
        }
    }

    private func blob(index: Int, size: CGSize) -> some View {
        let color = colors[index % colors.count]
        // Capped: four near-full-screen gradient layers per tab page,
        // all drifting forever, is fill-rate the phone feels as jank.
        let diameter = min(max(size.width, size.height) * 0.95, 620)
        // Resting centres spread over the page; the drift moves each blob
        // a good fraction of the screen so the flow is plainly visible.
        let centers: [(CGFloat, CGFloat)] = [(0.18, 0.14), (0.85, 0.32), (0.25, 0.72), (0.80, 0.88)]
        let drifts: [(CGFloat, CGFloat)] = [(0.34, 0.20), (-0.38, 0.26), (0.40, -0.18), (-0.30, -0.24)]
        let center = centers[index]
        let drift = drifts[index]
        // Offset, not position: position is a layout property, and
        // animating it repeat-forever re-lays-out the page every frame
        // on every mounted tab — a main-thread tax that never stops.
        // Offset + scale are render transforms the compositor owns.
        return Circle()
            .fill(RadialGradient(
                colors: [color.opacity(vivid ? (isDark ? 0.78 : 0.55) : (isDark ? 0.62 : 0.42)), color.opacity(0)],
                center: .center, startRadius: 0, endRadius: diameter / 2))
            .frame(width: diameter, height: diameter)
            .offset(x: size.width * (center.0 - 0.5 + (drifting ? drift.0 : 0)),
                    y: size.height * (center.1 - 0.5 + (drifting ? drift.1 : 0)))
            .scaleEffect(drifting ? 1.18 : 0.92)
    }

    /// Tint the blobs from the user's covers (average colour, un-weighted
    /// back to full strength). Falls back to the palette per missing slot.
    private func loadCoverColors() async {
        let picks = [0, 3, 6, 9].compactMap { coverURLs.indices.contains($0) ? coverURLs[$0] : nil }
        guard !picks.isEmpty else { return }
        var loaded: [Color] = []
        for url in picks {
            if let assets = await DetailArtworkProvider.shared.assets(for: url) {
                loaded.append(Self.boostedColor(assets))
            }
        }
        guard !loaded.isEmpty, !Task.isCancelled else { return }
        // Fill any missing slots from the palette so all four blobs glow.
        while loaded.count < 4 {
            loaded.append(Self.fallbackPalette[loaded.count])
        }
        withAnimation(.easeInOut(duration: 1.2)) { colors = loaded }
    }

    private static func boostedColor(_ assets: DetailArtworkAssets) -> Color {
        // DetailArtworkProvider mixes the average toward a neutral base;
        // invert that mix to recover the cover's own colour.
        let weight = assets.isDark ? 0.38 : 0.30
        let neutral = assets.isDark ? 0.055 * 0.62 : 0.94 * 0.70
        func channel(_ value: Double) -> Double {
            min(1, max(0, (value - neutral) / weight))
        }
        return Color(red: channel(assets.red),
                     green: channel(assets.green),
                     blue: channel(assets.blue))
    }
}

/// Scheme 2, home only: tilted rows of cover tiles drifting like a conveyor
/// across the top third, under a soft veil dissolving into the aurora
/// below. Parallax-lags and fades out as the page scrolls. With too few
/// covers it stays away and the aurora carries the page alone.
///
/// Seamless loop: each row is one sequence of tiles duplicated back to
/// back, translated by exactly one sequence width with a linear
/// repeat-forever transform animation. At the wrap the second copy sits
/// where the first started, so the wall never jumps back to the beginning
/// or replays. The motion is a layer transform only — no TimelineView
/// rebuilding rows every frame, and no backdrop material re-blurring the
/// moving wall (that pair was the jank).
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
            VStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { row in
                    CoverWallRow(
                        urls: rowURLs(row: row, width: width),
                        speed: row.isMultiple(of: 2) ? 11 : -8,
                        entranceDelay: Double(row) * 0.12
                    )
                }
            }
            .rotationEffect(.degrees(-7))
            .scaleEffect(1.15)
            .frame(width: width, height: 300, alignment: .center)
            .clipped()
            .overlay {
                // The wash itself thins out toward the bottom; it must
                // never end in solid base colour, or the wall's lower
                // edge reads as a hard horizontal line against the
                // aurora underneath.
                LinearGradient(
                    stops: [
                        .init(color: base.opacity(0.35), location: 0),
                        .init(color: base.opacity(0.12), location: 0.35),
                        .init(color: base.opacity(0.28), location: 0.70),
                        .init(color: base.opacity(0), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            // Dissolve the whole wall (tiles + veils) into the aurora:
            // fully present through the upper half, then a long alpha
            // ramp to nothing at the lower edge — 渐隐渐显, no seam
            // where the wall's frame ends.
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.25),
                        .init(color: .black.opacity(0.45), location: 0.55),
                        .init(color: .clear, location: 0.85),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
        }
        .frame(height: 300)
    }

    /// One row's tile sequence: enough tiles to cover the (tilted, scaled)
    /// width, covers repeating with a row offset so a short library still
    /// fills the wall. The sequence is what gets duplicated for the loop.
    private func rowURLs(row: Int, width: CGFloat) -> [URL] {
        let count = min(7, Int(width / (CoverWallRow.pitch * 1.15)) + 3) // 全墙瓦片 ≤60
        return (0..<count).map { index in
            let url = coverURLs[(row * 5 + index) % coverURLs.count]
            return url.absoluteString.resizedImageURL(160) ?? url
        }
    }
}

/// One conveyor row: the tile sequence twice, sliding by one sequence
/// width forever. Transform-only animation, so it stays at display rate
/// regardless of what the page above it is doing.
private struct CoverWallRow: View {
    let urls: [URL]
    /// Points per second; sign is direction.
    let speed: Double
    var entranceDelay: Double = 0
    @State private var entered = false
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @State private var tabVisible = true
    @State private var running = false

    static let tile: CGFloat = 52
    static let pitch: CGFloat = tile + 8

    @State private var shifted = false
    @State private var entranceTask: Task<Void, Never>?
    @State private var loopTask: Task<Void, Never>?

    private var sequenceWidth: CGFloat { CGFloat(urls.count) * Self.pitch }

    var body: some View {
        HStack(spacing: 8) {
            sequence
            sequence
        }
        .offset(x: shifted ? -sequenceWidth : 0)
        .frame(width: sequenceWidth, alignment: .leading)
        // Entrance displacement on its own layer: sharing one offset
        // let the repeat-forever loop hijack the spring mid-flight.
        .offset(x: entered ? 0 : 520)
        .onAppear {
            // Entrance and loop displacement are independent and
            // additive: rows spring in from the right, staggered,
            // once; the conveyor loop stays frozen until the
            // entrance settles, then starts.
            if !entered {
                withAnimation(.spring(response: 0.85, dampingFraction: 0.86)
                    .delay(0.15 + entranceDelay)) { entered = true }
                entranceTask?.cancel()
                entranceTask = Task { @MainActor in
                    try? await Task.sleep(for: .seconds(1.15 + entranceDelay))
                    guard !Task.isCancelled else { return }
                    startLoop()
                }
            } else {
                startLoop()
            }
        }
        .onDisappear { stopLoop() }
        .onChange(of: scenePhase) { startLoop() }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            guard tabVisible != visible else { startLoop(); return }
            tabVisible = visible
            startLoop()
        }
    }

    /// Actually end the repeat-forever animation; merely flipping
    /// `running` left it compositing off-screen forever.
    private func stopLoop() {
        running = false
        loopTask?.cancel()
        loopTask = nil
        entranceTask?.cancel()
        entranceTask = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) { shifted = speed < 0 }
    }

    private func startLoop() {
        guard tabVisible, scenePhase == .active else { stopLoop(); return }
        guard entered, !running, !Platform.isReduceMotionEnabled, speed != 0 else { return }
        running = true
        let duration = Double(sequenceWidth) / abs(speed)
        if speed < 0 {
            // Commit the left-shifted start without animation on its own
            // render pass first. Mutating shifted = true and then toggling
            // it back inside one synchronous block coalesces to false -> false
            // in SwiftUI, so negative rows never looped and jumped on wake.
            var reset = Transaction()
            reset.disablesAnimations = true
            withTransaction(reset) { shifted = true }
            loopTask?.cancel()
            loopTask = Task { @MainActor in
                try? await Task.sleep(for: .milliseconds(60))
                guard !Task.isCancelled, running, tabVisible, scenePhase == .active else { return }
                withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                    shifted = false
                }
            }
        } else {
            loopTask?.cancel()
            withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                shifted = true
            }
        }
    }

    private var sequence: some View {
        HStack(spacing: 8) {
            ForEach(Array(urls.enumerated()), id: \.offset) { _, url in
                // Tile size is decided by layout alone, never by the
                // image's pixel size: fixed frame both axes + clipped.
                CachedAsyncImage(url: url, animated: false) { Color.secondary.opacity(0.25) }
                    .frame(width: Self.tile, height: Self.tile)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }
}
