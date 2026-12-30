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
    /// 极光与封面墙用的封面集：视图只读模型存好的快照（O(1)），
    /// 扫描/去重只在模型里由 `scheduleAmbientCoverRebuild()` 防抖后做，凑满一池后冻结。
    var ambientCoverURLs: [URL] { ambientCoverSnapshot }

    /// 数据到达后防抖 200ms 重算封面池。冻结后直接返回，主线程零成本。
    func scheduleAmbientCoverRebuild() {
        guard !ambientCoverFrozen else { return }
        ambientCoverRebuild?.cancel()
        ambientCoverRebuild = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(200))
            guard !Task.isCancelled, let self else { return }
            self.rebuildAmbientCoverPool()
        }
    }

    /// Covers lending their colours/artwork to the ambient backdrop: featured
    /// cards first, then daily songs, playlists, radars and new albums.
    ///
    /// Append-only pool: existing entries keep their positions, newly
    /// arriving covers only join the tail. 不发 `hub.allows` 过滤：失败只是
    /// 封面墙该格冷却重试，不该让整池/整份快照来回变。
    func rebuildAmbientCoverPool() {
        if ambientCoverFrozen, !ambientCoverSnapshot.isEmpty { return }
        ambientCoverRebuilds += 1
        var seen = Set<String>()
        var fresh: [URL] = []
        func addString(_ raw: String?) {
            guard let raw, !raw.isEmpty, fresh.count < 96 else { return }
            // Resize known size-safe CDNs BEFORE deduplicating so one cover
            // does not enter twice under unscaled and ?param=256y256 URLs;
            // unknown/signed hosts keep their byte-exact URL.
            let normalized = normalizedWallPoolURL(raw)
            guard let normalized, seen.insert(normalized.absoluteString).inserted else { return }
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
        for url in lastAmbientCoverURLs where inPool.insert(url.absoluteString).inserted {
            pool.append(url)
        }
        for url in fresh {
            if pool.count >= 36 { break }
            if inPool.insert(url.absoluteString).inserted { pool.append(url) }
        }
        // Cold-start bridge while live sources are thin: last session's
        // VERIFIED covers sit at the tail only (never ahead of real covers).
        if pool.count < 12 {
            for raw in UserDefaults.standard.stringArray(forKey: Self.ambientCoverCacheKey) ?? [] {
                guard let url = URL(string: raw), !inPool.contains(url.absoluteString) else { continue }
                inPool.insert(url.absoluteString)
                pool.append(url)
                if pool.count >= 24 { break }
            }
        }
        lastAmbientCoverURLs = pool
        if pool != ambientCoverSnapshot { ambientCoverSnapshot = pool }
        // 冻结：池满 28 张（4×7 墙全唯一），或小曲库重算 6 轮后数据已稳定。
        if !ambientCoverFrozen, pool.count >= 28 || (pool.count >= 8 && ambientCoverRebuilds >= 6) {
            ambientCoverFrozen = true
            DiagFlags.mark("环境封面集冻结 数量=\(pool.count) 轮次=\(ambientCoverRebuilds)")
        }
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

/// 封面墙固定 4×7 槽位 + 自己的解码图仓库。
///
/// 硬约束（build 218 起）：
/// - **占位永不消失**：`slots` 恒为 28 格（`nil` 表示该格暂无候选，只画占位砖）。
///   候选为空/加载失败/超时/冷却/账号切换都不会清空槽位，整墙也不再因为任何
///   加载状态条件挂载或淡出。
/// - **失败只冷却、只单格替换**：失败的 URL 记 45s 冷却后留在原格显示占位；候选池
///   里还有没在屏上的可用候选时把这一格换成它，否则原地等冷却到点重试。
/// - **与 ImageCache 完全解耦**：自己的 ephemeral URLSession + ImageIO 缩略图解码
///   （后台线程，8s 请求超时），不占 ImageCache 的 4 个共享名额，不和音乐库/
///   首页封面互相拖死。
/// - **不在首页时停跑**：`setVisible(false)` 后不再发请求、不再发布，停留在
///   音乐库/其他 tab 时封面墙零主线程工作。
/// - **发布合并**：0.15s 内的多张解码合并成一次 `images` 发布，避免整墙反复重排。
@MainActor
private final class CoverWallImageHub: ObservableObject {
    static let shared = CoverWallImageHub()
    static let slotCount = 28
    static let slotsPerRow = 7
    private static let cacheKey = "ambientCoverURLsCache"
    /// Slot visitation order that spreads early covers evenly across all 4
    /// rows (col 0 of rows 0..3, then col 1 of rows 0..3, ...).
    static let fillOrder: [Int] = (0..<slotsPerRow).flatMap { col in
        (0..<4).map { row in row * slotsPerRow + col }
    }
    private static let maxConcurrent = 3
    private static let failCooldown: TimeInterval = 45

    /// 固定 28 格；nil 只代表"这格暂时没有候选 URL"（画占位砖）。一旦有过候选
    /// 就只增不减。
    @Published private(set) var slots: [URL?] = Array(repeating: nil, count: CoverWallImageHub.slotCount)
    /// 已解码的封面（160px 缩略图），按 URL 常驻。
    @Published private(set) var images: [String: PlatformImage] = [:]

    private var candidates: [URL] = []
    private var failedUntil: [String: Date] = [:]
    private var inflight = Set<String>()
    private var loading = 0
    private var visible = true
    private var hasCovers = false
    private var pendingPublish: [String: PlatformImage] = [:]
    private var publishTask: Task<Void, Never>?
    private var retryTask: Task<Void, Never>?
    private var lastLogAt = Date.distantPast

    var rows: [[URL?]] {
        (0..<4).map { row in
            let start = row * Self.slotsPerRow
            return Array(slots[start..<(start + Self.slotsPerRow)])
        }
    }

    func allows(_ url: URL) -> Bool {
        guard let until = failedUntil[url.absoluteString] else { return true }
        return Date() >= until
    }

    /// 首页在台前才跑。不在首页时整个封面墙停跑：不发请求、不发布。
    func setVisible(_ value: Bool) {
        guard visible != value else { return }
        visible = value
        if value { enqueueMissing() }
    }

    func setCandidates(_ urls: [URL]) {
        candidates = urls
        if !urls.isEmpty { hasCovers = true }
        fillSlots()
        enqueueMissing()
        logSummary()
    }

    /// 槽位只补不撤：先把重复占用的格/空格升级为尚未用过的候选，候选不足 28
    /// 时用候选池循环铺满；候选为空时原样保留（占位仍在）。
    private func fillSlots() {
        guard !candidates.isEmpty else { return }
        var next = slots
        var used = Set<String>()
        var duplicateSlots: [Int] = []
        for index in Self.fillOrder {
            guard let url = next[index] else { continue }
            if used.insert(url.absoluteString).inserted { continue }
            duplicateSlots.append(index)
        }
        var fresh: [URL] = []
        var freshKeys = Set<String>()
        for url in candidates {
            let key = url.absoluteString
            if !used.contains(key), freshKeys.insert(key).inserted { fresh.append(url) }
        }
        var cursor = 0
        func takeFresh() -> URL? {
            while cursor < fresh.count {
                let url = fresh[cursor]
                cursor += 1
                if used.insert(url.absoluteString).inserted { return url }
            }
            return nil
        }
        for index in Self.fillOrder where next[index] == nil {
            if let url = takeFresh() { next[index] = url }
        }
        for index in duplicateSlots {
            if let url = takeFresh() { next[index] = url }
        }
        var cycle = 0
        for index in Self.fillOrder where next[index] == nil {
            next[index] = candidates[cycle % candidates.count]
            cycle += 1
        }
        if next != slots { slots = next }
    }

    private func enqueueMissing() {
        guard visible, hasCovers else { return }
        var seen = Set<String>()
        for index in Self.fillOrder {
            guard loading < Self.maxConcurrent else { break }
            guard let url = slots[index] else { continue }
            let key = url.absoluteString
            guard seen.insert(key).inserted else { continue }
            guard images[key] == nil, !inflight.contains(key), allows(url) else { continue }
            inflight.insert(key)
            loading += 1
            startLoad(url)
        }
    }

    private func startLoad(_ url: URL) {
        let key = url.absoluteString
        let targets = wallTileLoadURLs(for: url)
        Task.detached(priority: .utility) { [weak self] in
            let image = await CoverWallLoader.fetch(targets)
            await MainActor.run { self?.complete(key: key, image: image) }
        }
    }

    private func complete(key: String, image: PlatformImage?) {
        inflight.remove(key)
        loading = max(0, loading - 1)
        if let image {
            pendingPublish[key] = image
            schedulePublish()
        } else {
            failedUntil[key] = Date().addingTimeInterval(Self.failCooldown)
            swapFailedSlots(key)
            scheduleRetry()
        }
        enqueueMissing()
        logSummary()
    }

    /// 失败的 URL 留在格上（占位）；只有候选中还有没在屏上的可用项时才把
    /// 这一格的 URL 换成它。任何情况下都不会把格子清空。
    private func swapFailedSlots(_ key: String) {
        let onScreen = Set(slots.compactMap { $0?.absoluteString })
        guard let replacement = candidates.first(where: { candidate in
            let value = candidate.absoluteString
            return value != key && !onScreen.contains(value) && allows(candidate)
        }) else { return }
        var next = slots
        var changed = false
        for index in Self.fillOrder where next[index]?.absoluteString == key {
            next[index] = replacement
            changed = true
        }
        if changed { slots = next }
    }

    private func schedulePublish() {
        guard publishTask == nil else { return }
        publishTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(150))
            guard let self else { return }
            self.publishTask = nil
            self.flushPublish()
        }
    }

    private func flushPublish() {
        guard !pendingPublish.isEmpty else { return }
        var next = images
        for (key, image) in pendingPublish { next[key] = image }
        pendingPublish.removeAll()
        if next.count > 96 {
            let onScreen = Set(slots.compactMap { $0?.absoluteString })
            for old in Array(next.keys) where !onScreen.contains(old) {
                next.removeValue(forKey: old)
                if next.count <= 96 { break }
            }
        }
        images = next
        persistVerified()
    }

    private func scheduleRetry() {
        guard retryTask == nil else { return }
        retryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self else { return }
            self.retryTask = nil
            self.enqueueMissing()
        }
    }

    private func persistVerified() {
        var ordered: [String] = []
        var seen = Set<String>()
        for url in candidates + slots.compactMap({ $0 }) {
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
        let distinct = Set(slots.compactMap { $0?.absoluteString }).count
        DiagFlags.mark("封面墙 槽位=\(slots.count) 去重=\(distinct) 已出图=\(images.count) 冷却中=\(failedUntil.count) 并发=\(loading)")
    }
}

/// 封面墙自己的取图：独立 ephemeral 会话（8s 请求 / 10s 资源超时）+ ImageIO
/// 160px 缩略图解码，全程后台线程；不经过 ImageCache、不占它的 4 个网络名额。
private enum CoverWallLoader {
    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = URLCache(memoryCapacity: 8 * 1024 * 1024, diskCapacity: 0, directory: nil)
        config.requestCachePolicy = .returnCacheDataElseLoad
        config.timeoutIntervalForRequest = 8
        config.timeoutIntervalForResource = 10
        config.httpMaximumConnectionsPerHost = 3
        config.waitsForConnectivity = false
        return URLSession(configuration: config)
    }()

    static func fetch(_ targets: [URL]) async -> PlatformImage? {
        for target in targets {
            if Task.isCancelled { return nil }
            var request = URLRequest(url: target, timeoutInterval: 8)
            request.cachePolicy = .returnCacheDataElseLoad
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse).map({ (200..<300).contains($0.statusCode) }) ?? true,
                  let image = ImageCache.wallThumbnail(from: data, url: target) else { continue }
            return image
        }
        return nil
    }
}

/// Scheme 2, home only: tilted rows of cover tiles drifting like a conveyor
/// across the top third, under a soft veil dissolving into the aurora
/// below. Parallax-lags and fades out as the page scrolls.
struct HomeCoverWall: View {
    let coverURLs: [URL]
    /// Vertical scroll offset of the home list (0 at rest, negative scrolled up).
    let scrollOffset: CGFloat

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabVisibility) private var tabVisibility
    @ObservedObject private var hub = CoverWallImageHub.shared
    private var base: Color { Theme.LikedMusic.background(colorScheme) }

    private var wallOpacity: Double {
        Double(min(max(1 + scrollOffset / 300, 0), 1))
    }

    var body: some View {
        ZStack(alignment: .top) {
            Color.clear
            // 始终挂着：28 格占位砖从第一帧起就在屏上，封面逐格盖上占位块。
            // 不再有 `if hub.showsWall` 和它的 0.6s 淡入淡出——加载失败/超时/
            // 候选变化都不会让整墙消失或闪烁。
            wall
                .opacity(wallOpacity)
                .offset(y: min(max(-scrollOffset * 0.35, 0), 120))
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            hub.setCandidates(coverURLs)
            hub.setVisible(tabVisibility?.isVisible.value ?? TabVisibility.alwaysVisible.isVisible.value)
        }
        .onChange(of: coverURLs) { _, new in hub.setCandidates(new) }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            hub.setVisible(visible)
        }
    }

    private var wall: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let rows = hub.rows
            let images = hub.images
            VStack(spacing: 10) {
                ForEach(0..<4, id: \.self) { row in
                    CoverWallRow(
                        urls: row < rows.count ? rows[row] : [],
                        images: images,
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
                // 轻罩只压一点点底：不再在顶部盖 35% 底色——那是"瓦片看不清、
                // 只剩顶部零星几张"的一半原因。
                LinearGradient(
                    stops: [
                        .init(color: base.opacity(0.10), location: 0),
                        .init(color: base.opacity(0.03), location: 0.6),
                        .init(color: base.opacity(0.18), location: 0.84),
                        .init(color: base.opacity(0), location: 1),
                    ],
                    startPoint: .top, endPoint: .bottom
                )
            }
            // 渐隐只放在最后一段：四行网格整屏清晰可见，底缘柔和融进极光。
            .mask {
                LinearGradient(
                    stops: [
                        .init(color: .black, location: 0),
                        .init(color: .black, location: 0.74),
                        .init(color: .black.opacity(0.6), location: 0.9),
                        .init(color: .clear, location: 1),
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
    let urls: [URL?]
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

    /// Repeat the row's 7 slots enough times that one sequence covers the full
    /// tilted+scaled screen width (~540pt > 430pt screen after -7° rotation),
    /// so shifting by one sequence width never exposes an empty right edge.
    /// nil 槽位 = 占位砖（没有候选 URL 时也照样铺满）。
    private var displayURLs: [URL?] {
        guard !urls.isEmpty else { return Array(repeating: nil, count: 9) }
        var result: [URL?] = []
        var index = 0
        while result.count < 9 {
            result.append(urls[index % urls.count])
            index += 1
        }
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
                CoverWallTile(image: url.flatMap { images[$0.absoluteString] })
            }
        }
    }
}

/// 一格：圆角占位砖（暗/亮主题都清晰可见）+ 命中时盖上的封面。
/// 图片没到/失败/URL 变化都只退回占位砖，这一格永远不会消失。
private struct CoverWallTile: View {
    let image: PlatformImage?

    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.primary.opacity(0.13))
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
            if let image {
                Image(platformImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fill)
            } else {
                Image(systemName: "music.note")
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary.opacity(0.32))
            }
        }
        .frame(width: CoverWallRow.tile, height: CoverWallRow.tile)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}
