import Combine
import SwiftUI

/// Only CDNs whose image size pipeline we know accept these size rewrites.
/// NetEase's `param=` appended to arbitrary hosts (signed URLs, special CDNs)
/// causes 400/403 and leaves wall slots with nothing to draw.
private func isSizeSafeCoverHost(_ url: URL) -> Bool {
    guard let host = url.host?.lowercased() else { return false }
    return host.contains("music.126.net") || host.contains("netease")
        || host.contains("qpic.cn") || host.contains("gtimg.cn")
        || host.contains("kugou.com")
        || host.contains("douyinpic.com") || host.contains("byteimg.com")
}

private func normalizedWallPoolURL(_ raw: String) -> URL? {
    guard let original = URL(string: raw) else { return nil }
    if isSizeSafeCoverHost(original) { return original.absoluteString.resizedImageURL(256) ?? original }
    return original
}

/// Ordered candidate URLs for a pool entry: size-safe hosts try the 160 tier
/// first then the pool URL; other hosts go straight to their original URL.
private func wallTileLoadURLs(for poolURL: URL) -> [URL] {
    var result: [URL] = []
    var seen = Set<String>()
    func push(_ candidate: URL?) {
        guard let candidate, seen.insert(candidate.absoluteString).inserted else { return }
        result.append(candidate)
    }
    if isSizeSafeCoverHost(poolURL) {
        push(poolURL.absoluteString.resizedImageURL(160))
        push(poolURL)
    } else {
        push(poolURL)
    }
    return result
}

extension AggregateHomeModel {
    /// Covers lending their colours/artwork to the ambient backdrop: featured
    /// cards first, then daily songs, playlists, radars and new albums.
    ///
    /// Append-only pool: existing entries keep their positions, newly
    /// arriving covers only join the tail. The previous getter re-sorted
    /// from unordered `Dictionary.values` and prepending modules on every
    /// invalidation, permuting URLs at existing wall tile indices; and it
    /// froze forever once 12 URLs (including failed ones) arrived.
    var ambientCoverURLs: [URL] {
        // 极光与封面墙是正式功能，不受诊断开关影响。
        if let cachedAmbientCoverURLs { return cachedAmbientCoverURLs }
        let hub = CoverWallImageHub.shared
        var seen = Set<String>()
        var fresh: [URL] = []
        func addString(_ raw: String?) {
            guard let raw, !raw.isEmpty, fresh.count < 96 else { return }
            // Resize known size-safe CDNs BEFORE deduplicating so one cover
            // does not enter twice under unscaled and ?param=256y256 URLs;
            // unknown/signed hosts keep their byte-exact URL.
            let normalized = normalizedWallPoolURL(raw)
            guard let normalized, hub.allows(normalized),
                  seen.insert(normalized.absoluteString).inserted else { return }
            fresh.append(normalized)
        }
        func addURL(_ url: URL?) {
            if let url { addString(url.absoluteString) }
        }

        for slot in featureSlots { addURL(slot.feature?.coverURL) }
        for home in homes {
            for track in home.daily.prefix(16) { addString(track.album.picUrl) }
            for track in home.suggestions.likedTracks.prefix(16) { addString(track.album.picUrl) }
            for playlist in home.featuredPlaylists.prefix(24) { addString(playlist.coverURL) }
            for radar in home.radars.prefix(16) { addString(radar.coverURL) }
            for album in home.albums.prefix(24) { addString(album.picUrl) }
            // Sort slot keys: Dictionary.values order changes as slots arrive.
            let keys = home.discovery.contents.keys.sorted {
                "\($0.rawValue)" < "\($1.rawValue)"
            }
            for key in keys {
                guard let content = home.discovery.contents[key] else { continue }
                switch content {
                case .playlists(let playlists):
                    for playlist in playlists.prefix(12) { addString(playlist.coverURL) }
                case .songs(let tracks):
                    for track in tracks.prefix(10) { addString(track.album.picUrl) }
                }
            }
            for playlist in AggregateMode.shared.playlists(of: home.provider).prefix(24) {
                addString(playlist.coverURL)
            }
        }

        var pool: [URL] = []
        var inPool = Set<String>()
        for url in lastAmbientCoverURLs where hub.allows(url) && inPool.insert(url.absoluteString).inserted {
            pool.append(url)
        }
        for url in fresh where !inPool.contains(url.absoluteString) {
            if pool.count >= 36 { break }
            inPool.insert(url.absoluteString)
            pool.append(url)
        }
        // Cold-start bridge while live sources are thin: last session's
        // VERIFIED covers sit at the tail only (never ahead of real covers),
        // and the hub evicts any of them that fail to load.
        if pool.count < 12 {
            for raw in UserDefaults.standard.stringArray(forKey: Self.ambientCoverCacheKey) ?? [] {
                guard let url = URL(string: raw), hub.allows(url),
                      !inPool.contains(url.absoluteString) else { continue }
                inPool.insert(url.absoluteString)
                pool.append(url)
                if pool.count >= 24 { break }
            }
        }
        lastAmbientCoverURLs = pool
        cachedAmbientCoverURLs = pool
        return pool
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
/// Fixed 28-slot grid and decoded-image store for the cover wall.
///
/// Why the wall flashed once and looked sparse even after scroll-offset fixes:
/// `HomeCoverWall` mapped `coverURLs` straight onto tile indices while
/// `coverURLs` was recomputed every ~600ms from growing home modules and
/// unordered dictionary order. Any reorder gave an existing tile a new URL,
/// so `CachedAsyncImage` dropped its shown image and went back to its faint
/// 25%-opacity placeholder while re-queuing behind 4 global image permits.
/// Unverified URLs also counted toward the "12 covers" freeze and dead ones
/// never got replaced.
///
/// This hub keeps 28 slot positions stable (existing URLs never move; new
/// covers only fill empty slots or slots holding duplicate URLs), keeps
/// decoded images resident for the session, evicts failed/22s-timeout URLs
/// and swaps another candidate into that exact slot, and only persists URLs
/// that actually produced pixels. Loads at most 3 concurrently so home cards
/// always keep at least one of the app's 4 image-cache permits.
@MainActor
private final class CoverWallImageHub: ObservableObject {
    static let shared = CoverWallImageHub()
    static let slotCount = 28
    static let slotsPerRow = 7
    private static let cacheKey = "ambientCoverURLsCache"
    /// Slot visitation order that spreads early covers evenly across all 4
    /// rows (col 0 of rows 0..3, then col 1 of rows 0..3, ...). Sequential
    /// slot order put the first 3–6 loaded covers all into the top row —
    /// combined with the bottom mask that looked like "only sparse tilted
    /// tiles at the top, the rest disappeared".
    static let fillOrder: [Int] = (0..<slotsPerRow).flatMap { col in
        (0..<4).map { row in row * slotsPerRow + col }
    }

    @Published private(set) var slots: [URL] = []
    @Published private(set) var images: [String: PlatformImage] = [:]

    private var candidates: [URL] = []
    private var failedUntil: [String: Date] = [:]
    private var inflight: [String: Task<Void, Never>] = [:]
    private var timers: [String: Task<Void, Never>] = [:]
    private var queue: [URL] = []
    private var running = 0
    private var lastLogAt = Date.distantPast

    var showsWall: Bool {
        Set(slots.map(\.absoluteString)).count >= 4
    }

    var rows: [[URL]] {
        (0..<4).map { row in
            let start = row * Self.slotsPerRow
            guard start < slots.count else { return [] }
            return Array(slots[start..<min(start + Self.slotsPerRow, slots.count)])
        }
    }

    func allows(_ url: URL) -> Bool {
        guard let until = failedUntil[url.absoluteString] else { return true }
        return Date() >= until
    }

    func setCandidates(_ urls: [URL]) {
        candidates = urls
        refillSlots()
        enqueueMissing()
        logSummary()
    }

    private func refillSlots() {
        let now = Date()
        failedUntil = failedUntil.filter { $0.value > now }
        let usable = candidates.filter { allows($0) }
        guard !usable.isEmpty else {
            if !slots.isEmpty { slots = [] }
            return
        }

        var next: [URL?] = Array(repeating: nil, count: Self.slotCount)
        var used = Set<String>()
        // Pass 1: pin existing unique URLs to their current slots.
        for i in 0..<Self.slotCount where i < slots.count {
            let url = slots[i]
            if allows(url), used.insert(url.absoluteString).inserted {
                next[i] = url
            }
        }
        var cursor = 0
        func takeUnused() -> URL? {
            while cursor < usable.count {
                let candidate = usable[cursor]
                cursor += 1
                if used.insert(candidate.absoluteString).inserted { return candidate }
            }
            return nil
        }
        // Pass 2: fill open slots with new unique candidates first, visiting
        // in row-interleaved order so partial candidate pools cover all 4 rows.
        for slotIndex in Self.fillOrder where next[slotIndex] == nil {
            if let url = takeUnused() { next[slotIndex] = url }
        }
        // Pass 3: fewer than 28 unique covers so far — fill the rest by
        // cycling candidates in the same interleaved order so every row is
        // full and repeated slots upgrade to unique covers as they arrive.
        if !usable.isEmpty {
            var cycle = 0
            for slotIndex in Self.fillOrder where next[slotIndex] == nil {
                next[slotIndex] = usable[cycle % usable.count]
                cycle += 1
            }
        }
        let resolved = next.compactMap { $0 }
        if resolved != slots { slots = resolved }
    }

    private func enqueueMissing() {
        for index in Self.fillOrder where index < slots.count {
            let url = slots[index]
            let key = url.absoluteString
            guard images[key] == nil, inflight[key] == nil, allows(url),
                  !queue.contains(where: { $0.absoluteString == key }) else { continue }
            queue.append(url)
        }
        pump()
    }

    private func pump() {
        while running < 3, !queue.isEmpty {
            let url = queue.removeFirst()
            let key = url.absoluteString
            if images[key] != nil || inflight[key] != nil || !allows(url) { continue }
            running += 1
            startLoad(url)
        }
    }

    private func startLoad(_ url: URL) {
        let key = url.absoluteString
        let targets = wallTileLoadURLs(for: url)
        let gate = OneShotGate()
        let work = Task { @MainActor [weak self] in
            var loaded: PlatformImage? = nil
            for target in targets {
                if Task.isCancelled { break }
                loaded = await ImageCache.shared.image(for: target)
                if loaded != nil { break }
            }
            guard gate.testAndSet() else { return }
            self?.complete(key: key, image: loaded)
        }
        // 15s 单次总预算；ImageCache 内部 HTTP 空闲超时 12s，work.cancel()
        // 也会沿新加的取消传导取消内层请求，立即释放 4 个全局图片名额之一。
        let timer = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(15))
            guard !Task.isCancelled, gate.testAndSet() else { return }
            work.cancel()
            self?.complete(key: key, image: nil)
        }
        inflight[key] = work
        timers[key] = timer
    }

    private func complete(key: String, image: PlatformImage?) {
        inflight.removeValue(forKey: key)
        timers.removeValue(forKey: key)?.cancel()
        running = max(0, running - 1)
        if let image {
            images[key] = image
            if images.count > 72 {
                let onScreen = Set(slots.map(\.absoluteString))
                for old in Array(images.keys) where !onScreen.contains(old) {
                    images.removeValue(forKey: old)
                    if images.count <= 72 { break }
                }
            }
            persistVerified()
        } else {
            failedUntil[key] = Date().addingTimeInterval(180)
            refillSlots()
        }
        enqueueMissing()
        logSummary()
    }

    private func persistVerified() {
        var ordered: [String] = []
        var seen = Set<String>()
        for url in candidates + slots {
            let key = url.absoluteString
            if images[key] != nil, seen.insert(key).inserted {
                ordered.append(key)
                if ordered.count >= 36 { break }
            }
        }
        guard !ordered.isEmpty else { return }
        if UserDefaults.standard.stringArray(forKey: Self.cacheKey) != ordered {
            UserDefaults.standard.set(ordered, forKey: Self.cacheKey)
        }
    }

    private func logSummary() {
        let now = Date()
        guard now.timeIntervalSince(lastLogAt) >= 4 else { return }
        lastLogAt = now
        let distinct = Set(slots.map(\.absoluteString)).count
        let hosts = Set(failedUntil.keys.compactMap { URL(string: $0)?.host }).sorted()
            .prefix(3).joined(separator: ",")
        let extra = hosts.isEmpty ? "" : " 失败域=\(hosts)"
        DiagFlags.mark("封面墙 槽位=\(slots.count) 去重=\(distinct) 已出图=\(images.count) 冷却中=\(failedUntil.count)\(extra)")
    }
}

private final class OneShotGate: @unchecked Sendable {
    private let lock = NSLock()
    private var fired = false
    func testAndSet() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if fired { return false }
        fired = true
        return true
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
    @ObservedObject private var hub = CoverWallImageHub.shared
    private var base: Color { Theme.LikedMusic.background(colorScheme) }
    private var isDark: Bool { colorScheme == .dark }

    private var wallOpacity: Double {
        Double(min(max(1 + scrollOffset / 300, 0), 1))
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            if hub.showsWall {
                wall
                    .opacity(wallOpacity)
                    .offset(y: min(max(-scrollOffset * 0.35, 0), 120))
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .animation(.easeInOut(duration: 0.6), value: hub.showsWall)
        .onAppear { hub.setCandidates(coverURLs) }
        .onChange(of: coverURLs) { _, new in hub.setCandidates(new) }
    }

    private var wall: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let rows = hub.rows
            VStack(spacing: 8) {
                ForEach(0..<4, id: \.self) { row in
                    CoverWallRow(
                        urls: row < rows.count ? rows[row] : [],
                        images: hub.images,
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
}

/// One conveyor row: the tile sequence twice, sliding by one sequence
/// width forever. Transform-only animation, so it stays at display rate
/// regardless of what the page above it is doing.
private struct CoverWallRow: View {
    let urls: [URL]
    let images: [String: PlatformImage]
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

    /// Repeat the 7-slot row enough times that one sequence covers the full
    /// tilted+scaled screen width (~540pt > 430pt screen after -7° rotation),
    /// so shifting by one sequence width never exposes an empty right edge.
    private var displayURLs: [URL] {
        guard !urls.isEmpty else { return [] }
        var result: [URL] = []
        var index = 0
        while result.count < 9 { result.append(urls[index % urls.count]); index += 1 }
        return result
    }

    private var sequenceWidth: CGFloat { CGFloat(max(displayURLs.count, 1)) * Self.pitch }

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
            // render pass first, then animate on a later pass.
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
            ForEach(Array(displayURLs.enumerated()), id: \.offset) { _, url in
                // Render straight from the hub's resident decoded images:
                // once a tile has artwork it never reverts to a placeholder
                // during pool refills. Until the first cover arrives, show a
                // legible dim tile so the wall grid itself never looks missing.
                Group {
                    if let image = images[url.absoluteString] {
                        Image(platformImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fill)
                    } else {
                        ZStack {
                            Color.secondary.opacity(0.26)
                            Image(systemName: "music.note")
                                .font(.system(size: 14))
                                .foregroundStyle(.secondary.opacity(0.5))
                        }
                    }
                }
                .frame(width: Self.tile, height: Self.tile)
                .clipped()
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            }
        }
    }
}
