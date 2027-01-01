import Combine
import Foundation
import os

/// 首页/精选平台加载的两段式阶段：冷启动先跑全部平台的精选模块
/// （daily/discovery/radars 或精选的 daily/discovery），首屏卡片早几轮闸门
/// 票出现，再补尾模块（catalog/scenes/suggestions）；force 刷新仍走 full
/// 一段式，保证“整页一次刷干净”的可预期行为。
enum AggregateHomeLoadPhase: String {
    case featured
    case tail
    case full
}

/// One enabled platform's recommendations on the aggregated home page.
@MainActor
final class AggregateProviderHome: ObservableObject, Identifiable {
    /// The user ID of a platform browsed without an account.
    nonisolated static let guestID = "guest"
    let provider: MusicProvider
    let userID: String
    /// Personal modules (daily songs, radars) need an account.
    var isSignedIn: Bool { userID != Self.guestID }
    nonisolated let id: String
    let discovery = HomeDiscoveryModel()
    let suggestions = HomeSongSuggestionsModel()
    @Published private(set) var daily: [Track] = []
    @Published private(set) var radars: [RadarPlaylist] = []
    @Published private(set) var isLoadingDaily = false
    /// Parts of the featured row that have answered once, successfully or not.
    @Published private(set) var settledParts: Set<FeaturedPart> = []
    enum FeaturedPart { case daily, radars }
    @Published private(set) var dailyError: String?
    private let dailyGate = PanelRefreshGate()
    private let radarGate = PanelRefreshGate()
    @Published private(set) var albums: [AlbumSummary] = []
    @Published private(set) var artists: [ArtistSummary] = []
    private let catalogGate = PanelRefreshGate()
    @Published private(set) var scenes: [QishuiListeningScene] = []
    /// Until the first answer, successful or not. The last known modes show meanwhile.
    @Published private(set) var isLoadingScenes: Bool
    private let scenesGate = PanelRefreshGate()

    /// 仅供首页模型观察：精选卡片依赖的数据（daily / radars / 发现页歌单）
    /// 一变化就尝试立即刷新卡片，不等 600ms 合并节流（仅占位阶段）。
    var onFeatureDataChanged: (() -> Void)?

    init(provider: MusicProvider, userID: String) {
        self.provider = provider
        self.userID = userID
        id = "\(provider.rawValue):\(userID)"
        let saved = provider.homeModules.contains(.scenes) ? QishuiSceneCache.load(userID: userID) : []
        scenes = saved
        isLoadingScenes = saved.isEmpty
        seedCachedFeatureDataIfNeeded()
    }

    /// 实时首页集合（已登录/游客）才发起网络请求；仅靠磁盘快照摆出来的
    /// 缓存 home 在插件激活/账号恢复前不占全局加载名额、不记失败 TTL。
    var isLiveBrowsingHome: Bool {
        let mode = AggregateMode.shared
        guard provider.isAvailable else { return false }
        if let live = mode.userID(of: provider) { return live == userID }
        return mode.guestProviders.contains(provider) && userID == Self.guestID
    }

    /// 把上次成功的每日推荐/雷达/发现页歌单播种进空字段。只补空，不覆盖
    /// 已经到达的实时数据；不写 settledParts / gate 成功态，网络刷新照常执行。
    @discardableResult
    func seedCachedFeatureDataIfNeeded() -> Bool {
        // 不再用一次性 `didAttemptCacheSeed`：冷启动先到的是只含精选卡的快速通道，
        // 全量快照稍后补齐 albums/discover；两段都必须能往空字段里补。
        guard let snapshot = HomeFeatureCache.snapshot(provider: provider, userID: userID) else { return false }
        var parts: [String] = []
        if daily.isEmpty, !snapshot.daily.isEmpty {
            daily = Array(snapshot.daily.prefix(15))
            parts.append("daily=\(daily.count)")
        }
        if radars.isEmpty, !snapshot.radars.isEmpty {
            radars = snapshot.radars.prefix(12).map {
                RadarPlaylist(id: $0.id, title: $0.title, subtitle: $0.subtitle, coverURL: $0.coverURL)
            }
            parts.append("radars=\(radars.count)")
        }
        if albums.isEmpty, let cachedAlbums = snapshot.albums, !cachedAlbums.isEmpty {
            albums = Array(cachedAlbums.prefix(15)).map(\.summary)
            parts.append("albums=\(albums.count)")
        }
        var cachedPlaylists: [HomeDiscoverySlot: [PlaylistSummary]] = [:]
        for (slotRaw, items) in snapshot.playlists where !items.isEmpty {
            cachedPlaylists[HomeDiscoverySlot(rawValue: slotRaw)] = items
        }
        if discovery.seedCachedPlaylists(cachedPlaylists) {
            parts.append("playlists=\(cachedPlaylists.values.reduce(0) { $0 + $1.count })")
        }
        guard !parts.isEmpty else { return false }
        let age = max(0, Int(Date().timeIntervalSince(snapshot.savedAt)))
        DiagFlags.mark("home.cache.seed \(provider.rawValue) user=\(userID) \(parts.joined(separator: " ")) age=\(age)s")
        return true
    }

    /// 成功数据到达后合并写盘（异步节流，不阻塞主线程）。
    private func saveFeatureCache() {
        guard !Task.isCancelled else { return }
        var playlistMap: [String: [PlaylistSummary]] = [:]
        for (slot, content) in discovery.contents {
            if case .playlists(let items) = content, !items.isEmpty {
                playlistMap[slot.rawValue] = Array(items.prefix(15))
            }
        }
        let radarValues = radars.map {
            CachedHomeFeatureSnapshot.Radar(id: $0.id, title: $0.title, subtitle: $0.subtitle, coverURL: $0.coverURL)
        }
        let albumValues = albums.prefix(15).map { CachedHomeFeatureSnapshot.Discover.Album($0) }
        guard !daily.isEmpty || !radarValues.isEmpty || !playlistMap.isEmpty || !albumValues.isEmpty else { return }
        HomeFeatureCache.save(provider: provider, userID: userID, daily: daily,
                              radars: radarValues, playlists: playlistMap,
                              albums: albumValues.isEmpty ? nil : albumValues)
    }

    /// The Apple Music plugin shares Apple's per-account amp-api quota
    /// with the host's own lookups; its home modules must never burst.
    var isAppleMusic: Bool { provider.rawValue == "applemusic" }

    var dailyTitle: String { Self.dailyTitle(of: provider) }

    /// Bodian calls its daily songs 「潮趣日推」.
    nonisolated static func dailyTitle(of provider: MusicProvider) -> String {
        provider.homeDailyTitle
    }

    /// A module's playlists, without the one the daily card already plays.
    func playlists(in slot: HomeDiscoverySlot) -> [PlaylistSummary] {
        guard case .playlists(let items) = discovery.contents[slot] else { return [] }
        let feed = provider.platform as? any PlatformHomeFeed
        return items.filter { feed?.isDailyPlaylist($0.id) != true }
    }

    /// The platform's playlist shelves, personal ones first.
    var featuredPlaylists: [PlaylistSummary] { featuredSlots.flatMap(playlists) }

    private var featuredSlots: [HomeDiscoverySlot] {
        provider.homeDiscoverySlots.filter { !provider.showsSongRows($0) && $0 != .radios }
    }

    /// 首页与精选数据加载是正式功能，不受诊断开关影响。
    /// 两段式（豆包本轮 phase 语义 + build 263 已有调度合并）：
    /// - `.featured`：只跑专属精选依赖的 daily/discovery/radars
    ///   （picksOnly 时 daily/discovery）就释放全局闸门，让下一个
    ///   平台的卡片先上；聚合模型对全部平台跑完 featured 后再错峰
    ///   补 `.tail`，比只先跑前 3 个平台更早出齐全部精选卡。
    /// - `.tail`：catalog/scenes/suggestions（picksOnly 时不含
    ///   scenes）非首屏模块，精选上屏后才跑，不与首屏抢名额。
    /// - `.full`：featured + tail 一段式，force 手动刷新与单平台
    ///   重试走这条，保证“整页一次刷干净”的可预期行为。
    /// 旧单段路径把非首屏模块也串在闸门里（AM 还含
    /// 2×900ms+2×1200ms 睡眠），后面平台的精选卡要等前面平台的
    /// 专辑/歌手/场景全部结束。
    func load(force: Bool, forPicks: Bool = false,
              phase: AggregateHomeLoadPhase = .full) async {
        // 缓存 home：实时账号/插件就绪前只展示快照，不发请求、不占全局名额。
        guard isLiveBrowsingHome else { return }
        DiagFlags.mark("home.load 开始 \(provider.rawValue) force=\(force) picksOnly=\(forPicks) phase=\(phase.rawValue)")
        // featured 首卡阶段不再进入整段全局单槽；平台间由 runWave
        // 有界并行，平台内 freshness gate 负责请求去重。
        // tail / full 仍使用原 22s 全局闸门：即使某模块插件调用忽略取消，
        // 也不能永久占住非首屏全局唯一加载名额让所有平台一直转菊花。
        let label = phase == .tail ? "首页补齐:\(provider.rawValue)" : "首页:\(provider.rawValue)"
        if phase == .featured {
            // 首卡网络不能再被“整段 load 的全局单槽”串行化。平台间由
            // runWave 做最多 3 路有界并行，平台内仍由 daily/discovery/radar
            // freshness gate 去重；响应转换与主线程发布继续走 ArrivalBudget。
            // tail / 音乐库 / 收藏仍使用原全局闸门，不放大非首屏资源占用。
            await self.loadUngated(force: force, picksOnly: forPicks, phase: phase)
        } else {
            await PlatformLoadGate.shared.withSlot(timeout: 22, label: label) {
                guard !Task.isCancelled else { return }
                await self.loadUngated(force: force, picksOnly: forPicks, phase: phase)
            }
        }
    }

    private func loadUngated(force: Bool, picksOnly: Bool = false,
                             phase: AggregateHomeLoadPhase = .full) async {
        // Every request below reads this platform as the current one.
        // No unstructured wrapper: a force refresh cancels the in-flight
        // load for real, and the gates keep cancelled work from
        // committing or marking itself fresh. Cancellation between
        // stages matters: without these checks a timed-out or superseded
        // wave kept firing every remaining module while holding the
        // single global load slot for minutes.
        let totalBegan = ContinuousClock.now
        await MusicProviderContext.scope(provider) {
            switch phase {
            case .featured:
                await loadFeaturedModules(force: force, picksOnly: picksOnly)
                guard !Task.isCancelled else { return }
                saveFeatureCache()
                DiagFlags.mark("home.featured.loaded \(provider.rawValue) elapsed=\(Self.milliseconds(since: totalBegan))ms daily=\(daily.count) radars=\(radars.count) playlists=\(featuredPlaylists.count)")
            case .tail:
                await loadTailModules(force: force, picksOnly: picksOnly)
                guard !Task.isCancelled else { return }
                // 新碟分区此时已到（或保持缓存播种值），连同首页字段
                // 一起写盘，下次冷启动专辑分区同样先出缓存再刷新。
                saveFeatureCache()
                DiagFlags.mark("home.load.finished \(provider.rawValue) total=\(Self.milliseconds(since: totalBegan))ms picksOnly=\(picksOnly) phase=tail")
            case .full:
                await loadFeaturedModules(force: force, picksOnly: picksOnly)
                guard !Task.isCancelled else { return }
                saveFeatureCache()
                DiagFlags.mark("home.featured.loaded \(provider.rawValue) elapsed=\(Self.milliseconds(since: totalBegan))ms daily=\(daily.count) radars=\(radars.count) playlists=\(featuredPlaylists.count)")
                await loadTailModules(force: force, picksOnly: picksOnly)
                guard !Task.isCancelled else { return }
                saveFeatureCache()
                DiagFlags.mark("home.load.finished \(provider.rawValue) total=\(Self.milliseconds(since: totalBegan))ms picksOnly=\(picksOnly)")
            }
        }
    }

    /// 精选卡片三块（picksOnly 时为 daily/discovery 两块）：非 AM 平台
    /// 并行、谁先回谁先通过 @Published + onContentsChanged 上屏，
    /// 单平台内最多 3 个请求（不是回到 8 平台齐发），取消时子任务
    /// 一起取消。build 230 前它们严格串行，卡片要等前一块（含
    /// discovery 里 150ms 让位 + 多轮 fallback）全部结束才开始下一块。
    private func loadFeaturedModules(force: Bool, picksOnly: Bool) async {
        let signedIn = isSignedIn
        let discoveryModel = discovery
        if isAppleMusic {
            // AM: strictly serial with breathing room. Daily +
            // discovery shelves + radars in parallel (on top of
            // the plugin's own explore fan-out and the host's
            // amp-api lookups) is what kept eating Apple's 429
            // and showing 限流冷却. Cache seeds already put cards
            // on screen, so serial costs nothing visible.
            await loadDaily(force: force)
            guard !Task.isCancelled else { return }
            try? await Task.sleep(for: .milliseconds(900))
            await discoveryModel.load(loggedIn: signedIn, force: force)
            guard !Task.isCancelled, !picksOnly else { return }
            try? await Task.sleep(for: .milliseconds(900))
            await loadRadars(force: force)
        } else {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.loadDaily(force: force) }
                group.addTask { await discoveryModel.load(loggedIn: signedIn, force: force) }
                if !picksOnly {
                    group.addTask { await self.loadRadars(force: force) }
                }
                await group.waitForAll()
            }
        }
    }

    /// 目录（新碟/艺人）、场景（仅首页）、个人推荐互不依赖：非 AM
    /// 并行收尾（单平台 ≤3，跨平台依旧由 PlatformLoadGate 排队）；
    /// AM 串行 + 间隔保 amp-api 配额。各模块自带 freshness gate，
    /// 重复调用不会重复请求。
    private func loadTailModules(force: Bool, picksOnly: Bool) async {
        if isAppleMusic {
            try? await Task.sleep(for: .milliseconds(1200))
            await loadCatalog(force: force)
            guard !Task.isCancelled else { return }
            if !picksOnly {
                await loadScenes(force: force)
                guard !Task.isCancelled else { return }
            }
            try? await Task.sleep(for: .milliseconds(1200))
            await loadSuggestions(force: force)
        } else {
            await withTaskGroup(of: Void.self) { group in
                group.addTask { await self.loadCatalog(force: force) }
                if !picksOnly {
                    group.addTask { await self.loadScenes(force: force) }
                }
                group.addTask { await self.loadSuggestions(force: force) }
                await group.waitForAll()
            }
        }
    }

    nonisolated private static func milliseconds(since began: ContinuousClock.Instant) -> Int {
        let elapsed = began.duration(to: .now)
        return Int(elapsed.components.seconds * 1000 + elapsed.components.attoseconds / 1_000_000_000_000_000)
    }

    var awaitsDaily: Bool {
        isSignedIn && provider.supports(.dailySongs) && daily.isEmpty && !settledParts.contains(.daily)
    }
    var awaitsRadars: Bool {
        isSignedIn && provider.supports(.radarPlaylists) && radars.isEmpty && !settledParts.contains(.radars)
    }
    /// Whether playlists for the featured row may still arrive.
    var awaitsFeaturedPlaylists: Bool {
        featuredSlots.contains { discovery.contents[$0] == nil && discovery.loadingSlots.contains($0) }
    }

    /// A featured placeholder must never outlive its request by much:
    /// a plugin call that hangs (or a gate that turned the load away)
    /// left a blank card in the row forever. After the deadline the
    /// part counts as settled and the placeholder leaves; if the data
    /// still arrives later, the card simply appears.
    private func settleWatchdog(_ part: FeaturedPart) {
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(9))
            guard let self, !Task.isCancelled else { return }
            settledParts.insert(part)
        }
    }

    private func loadDaily(force: Bool) async {
        guard isSignedIn, provider.supports(.dailySongs) else { return }
        let key = "\(MusicProviderContext.shared.authenticationKey ?? ""):\(SidebarResources.dailyPeriod())"
        guard let ticket = dailyGate.begin(key: key, lifetime: 1800, force: force) else {
            if !dailyGate.isBusy { settledParts.insert(.daily) }
            return
        }
        settleWatchdog(.daily)
        isLoadingDaily = true
        var success = false
        defer {
            if dailyGate.isCurrent(ticket) { isLoadingDaily = false; settledParts.insert(.daily) }
            dailyGate.finish(ticket, success: success)
        }
        do {
            let began = ContinuousClock.now
            let tracks = try await MusicLibrary.dailyRecommendSongs()
            guard !Task.isCancelled, dailyGate.accepts(ticket) else { return }
            daily = Array(tracks.prefix(15)) // 首批上限
            dailyError = nil
            success = true
            DiagFlags.mark("home.module.daily \(provider.rawValue) \(Self.milliseconds(since: began))ms count=\(daily.count)")
            onFeatureDataChanged?()
            saveFeatureCache()
        } catch {
            guard !Task.isCancelled, dailyGate.accepts(ticket) else { return }
            dailyError = error.localizedDescription
        }
    }

    private func loadCatalog(force: Bool) async {
        guard provider.supports(.newAlbums) || provider.supports(.topArtists),
              let ticket = catalogGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 1800, force: force) else { return }
        var success = false
        defer { catalogGate.finish(ticket, success: success) }
        // Sequential instead of `async let`: one platform firing album +
        // artist requests together doubles its peak arrival burst, and a
        // cancelled wave must stop after the first one.
        let freshAlbums: [AlbumSummary]? = provider.supports(.newAlbums) ? try? await MusicLibrary.newAlbums(limit: 30) : []
        guard !Task.isCancelled, catalogGate.accepts(ticket) else { return }
        if let freshAlbums { albums = Array(freshAlbums.prefix(15)) }
        let freshArtists: [ArtistSummary]? = provider.supports(.topArtists) ? try? await MusicLibrary.topArtists(limit: 60) : []
        guard !Task.isCancelled, catalogGate.accepts(ticket) else { return }
        if let freshArtists { artists = Array(freshArtists.prefix(15)) }
        success = freshAlbums != nil || freshArtists != nil
    }

    private func loadScenes(force: Bool) async {
        guard provider.homeModules.contains(.scenes),
              let feed = provider.platform as? any PlatformQishuiFeed,
              let ticket = scenesGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 900, force: force) else {
            if provider.homeModules.contains(.scenes) { isLoadingScenes = false }
            return
        }
        isLoadingScenes = scenes.isEmpty
        var success = false
        defer {
            if scenesGate.isCurrent(ticket) { isLoadingScenes = false }
            scenesGate.finish(ticket, success: success)
        }
        guard let fresh = try? await feed.listeningScenes(), !Task.isCancelled, scenesGate.accepts(ticket) else { return }
        if !fresh.isEmpty && fresh != scenes {
            scenes = fresh
            QishuiSceneCache.save(fresh, userID: userID)
        }
        success = !fresh.isEmpty
    }

    func replaceDaily(_ rejected: Track, with replacement: Track) {
        daily.replaceRecommendation(rejected, with: replacement)
        onFeatureDataChanged?()
        saveFeatureCache()
    }

    /// Song modules the featured row does not already cover.
    var songSlots: [HomeDiscoverySlot] {
        var shown = [Set(daily.map(\.id))]
        return provider.homeDiscoverySlots.filter { slot in
            // A block that is not a home module of its own (QQ's trending feed is its 「猜你喜欢」 card).
            guard provider.showsSongRows(slot), provider.homeModules.contains(.discovery(slot)) else { return false }
            guard case .songs(let tracks) = discovery.contents[slot] else { return true }
            let ids = Set(tracks.map(\.id))
            guard !Self.repeats(ids, of: shown) else { return false }
            shown.append(ids)
            return true
        }
    }

    /// Whether at least half of a module was already offered by one before it.
    nonisolated static func repeats(_ ids: Set<Int>, of shown: [Set<Int>]) -> Bool {
        !ids.isEmpty && shown.contains { $0.intersection(ids).count * 2 >= ids.count }
    }

    /// Playlist shelves without the cards in the featured row or an earlier shelf.
    func playlistShelves(excluding featured: Set<Int>) -> [(slot: HomeDiscoverySlot, playlists: [PlaylistSummary])] {
        var seen = featured
        return provider.homeDiscoverySlots.compactMap { slot in
            guard !provider.showsSongRows(slot) else { return nil }
            let fresh = playlists(in: slot).filter { seen.insert($0.id).inserted }
            return fresh.isEmpty ? nil : (slot, fresh)
        }
    }

    private func loadRadars(force: Bool) async {
        guard isSignedIn, provider.supports(.radarPlaylists),
              let ticket = radarGate.begin(key: MusicProviderContext.shared.authenticationKey ?? "", lifetime: 900, force: force) else {
            if isSignedIn, provider.supports(.radarPlaylists), !radarGate.isBusy {
                settledParts.insert(.radars)
            }
            return
        }
        settleWatchdog(.radars)
        var success = false
        defer {
            if radarGate.isCurrent(ticket) { settledParts.insert(.radars) }
            radarGate.finish(ticket, success: success)
        }
        let began = ContinuousClock.now
        guard let fresh = try? await MusicLibrary.radarPlaylists(), !Task.isCancelled, radarGate.accepts(ticket) else { return }
        radars = Array(fresh.prefix(12))
        success = true
        DiagFlags.mark("home.module.radars \(provider.rawValue) \(Self.milliseconds(since: began))ms count=\(radars.count)")
        onFeatureDataChanged?()
        saveFeatureCache()
    }

    func loadSuggestions(force: Bool) async {
        guard isLiveBrowsingHome, isSignedIn, provider.supports(.personalizedSuggestions) else { return }
        let liked = AggregateMode.shared.likedIDs(of: provider)
        guard !liked.isEmpty else { return }
        let context = HomeSongSuggestionsModel.Context(accountKey: id, uid: Int(userID), likedIDs: liked.sorted())
        let current = PlayerService.shared.currentTrack.flatMap { $0.provider == provider ? $0 : nil }
        await MusicProviderContext.scope(provider) {
            if force { await suggestions.load(context: context, currentTrack: current) }
            else { await suggestions.loadIfNeeded(context: context, currentTrack: current) }
        }
    }
}

/// What a featured card opens.
enum AggregateFeatureAction: Hashable {
    case open(Destination)
    case fm(MusicProvider)
    case qqScene
    case qishuiScene
}

struct AggregateFeature: Identifiable, Equatable {
    let id: String
    let provider: MusicProvider
    let coverURL: URL?
    let headline: String
    let caption: String
    let detail: String
    let action: AggregateFeatureAction
    /// Songs behind the card, when they are already loaded.
    var tracks: [Track] = []

    var playlistID: Int? {
        switch action {
        case .open(.playlist(let id)), .open(.radarPlaylist(let id)): return id
        default: return nil
        }
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.provider == rhs.provider && lhs.coverURL == rhs.coverURL
            && lhs.headline == rhs.headline && lhs.caption == rhs.caption && lhs.detail == rhs.detail
            && lhs.action == rhs.action && lhs.tracks.map(\.id) == rhs.tracks.map(\.id)
    }
}

/// A place in the featured row: its card, or where one is about to arrive.
enum AggregateFeatureSlot: Identifiable, Equatable {
    case card(AggregateFeature)
    case placeholder(id: String)

    var id: String {
        switch self {
        case .card(let feature): return feature.id
        case .placeholder(let id): return "placeholder:" + id
        }
    }

    var feature: AggregateFeature? { if case .card(let feature) = self { return feature } else { return nil } }
}

@MainActor
final class AggregateHomeModel: ObservableObject {
    static let shared = AggregateHomeModel()
    @Published private(set) var homes: [AggregateProviderHome] = []
    /// 首页磁盘快照（HomeFeatureCache）是否已完成一次异步读盘/解码（无论有没有命中）。
    /// 首页骨架在它为 false 时继续摆占位，不闪「无内容」。
    @Published private(set) var cachePreloadFinished = false
    /// Monotonic version bumped whenever home content or covers change, so
    /// the home section list can memoize instead of recomputing on every
    /// `AggregateMode` publish.
    private(set) var sectionRevision = 0
    private var observations: [String: AnyCancellable] = [:]
    private var cachedFeatureSlots: [AggregateFeatureSlot]?
    /// 环境封面集（极光配色 + 封面墙）：由模型在后台防抖后算一次再发布，
    /// 视图 body 只读这份存好的数组（O(1)）。上一版把它做成计算属性：
    /// `ambientCoverFrozen` 从没有人置 true，于是每 600ms 首页一发布缓存作废，
    /// 音乐库/探索/精选/首页每个 body 一读就在主线程把全部平台首页与
    /// `AggregateMode.playlists(of:)` 重扫一遍，永远不停。
    /// 只由 `rebuildAmbientCoverPool()`（HomeAmbientBackdrop.swift 的扩展）写入。
    @Published var ambientCoverSnapshot: [URL] = []
    /// 上一份可用封面集：数据波重算变少/为空时保留，墙不消失。
    var lastAmbientCoverURLs: [URL] = []
    /// 真实封面集已冻结：之后不再重算，只在账号/平台集合变化时解冻。
    var ambientCoverFrozen = false
    /// 冻结前的重算次数：小曲库（凑不满 28 张）也能在几轮之后停下来。
    var ambientCoverRebuilds = 0
    /// 只在 `scheduleAmbientCoverRebuild()`（HomeAmbientBackdrop.swift 扩展）里读写。
    var ambientCoverRebuild: Task<Void, Never>?
    private var libraryObservation: AnyCancellable?
    private var loadTask: Task<Void, Never>?
    /// 非首屏模块补齐任务：不阻塞 loadTask（新平台到达时精选补载不等它），
    /// 新一轮 performLoad 开始时取消让路，靠各模块 freshness gate 续跑不重发。
    private var restModulesTask: Task<Void, Never>?
    private var loadTaskIsForce = false
    private var loadGeneration = 0
    /// 已完整跑过一轮加载的 home id（用于平台集合变化/加载合并后补载新 home）。
    private var loadedHomeIDs = Set<String>()
    private var didLogFirstFeatureCard = false
    private var didLogAllFeatureCards = false
    private var didLogColdSync = false
    private var didLogColdCachedSync = false

    private init() {
        // 首帧只做内存状态建立。磁盘属性读取、Data(contentsOf:) 和 JSON
        // 解码全部在 userInitiated 后台预载；首帧先显示既有骨架/空态，
        // cachePreloadDidFinish() 到位后播种上次的真实缓存卡片。
        DiagFlags.mark("home.cold.model.init")
        HomeFeatureCache.preload()
        sync()
        // A card may borrow its cover from the account's playlists, which arrive after the page.
        libraryObservation = AggregateMode.shared.$libraries.dropFirst()
            .map { $0.mapValues { $0.playlists.lazy.compactMap(\.coverURL).first } }
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self else { return }
                // 资料库歌单到达只影响专属精选借用封面，不改首页分区列表；
                // 不再 bump `sectionRevision`（否则每次音乐库发布都会让
                // `AggregateSection.cachedAll` 缓存失效并在主线程全量重建分区）。
                self.cachedFeatureSlots = nil
                self.scheduleAmbientCoverRebuild()
                self.objectWillChange.send()
            }
    }

    /// Keeps each platform's loaded page; a changed account starts over.
    /// build 230 冷启动：实时 browsingProviders 还没就绪时，先把有磁盘快照的
    /// 已保存/基准账号 home 摆出来（缓存卡片先上屏，网络随后原位替换）。
    func sync() {
        let mode = AggregateMode.shared
        let syncBegan = DispatchTime.now()
        var next = mode.browsingProviders.map { provider -> AggregateProviderHome in
            let userID = mode.userID(of: provider) ?? AggregateProviderHome.guestID
            return homes.first { $0.provider == provider && $0.userID == userID }
                ?? AggregateProviderHome(provider: provider, userID: userID)
        }
        let liveCount = next.count
        var cachedCandidateCount = 0
        for account in mode.homeCacheAccounts() {
            guard !next.contains(where: { $0.provider == account.provider }) else { continue }
            guard HomeFeatureCache.snapshot(provider: account.provider, userID: account.userID) != nil else { continue }
            cachedCandidateCount += 1
            let cached = homes.first { $0.provider == account.provider && $0.userID == account.userID }
                ?? AggregateProviderHome(provider: account.provider, userID: account.userID)
            next.append(cached)
        }
        if !didLogColdSync {
            didLogColdSync = true
            let ms = Int((DispatchTime.now().uptimeNanoseconds - syncBegan.uptimeNanoseconds) / 1_000_000)
            DiagFlags.mark("home.cold.sync live=\(liveCount) cached=\(cachedCandidateCount) total=\(next.count) cacheLoaded=\(HomeFeatureCache.isLoaded) ms=\(ms)")
        } else if !didLogColdCachedSync, cachedCandidateCount > 0 {
            didLogColdCachedSync = true
            DiagFlags.mark("home.cold.syncCached live=\(liveCount) cached=\(cachedCandidateCount) total=\(next.count)")
        }
        if next.count > 1, !mode.order.isEmpty {
            let rank = Dictionary(uniqueKeysWithValues: mode.order.enumerated().map { ($0.element, $0.offset) })
            // 冷启动时 order 先只有基准平台，其余平台随错峰注册逐步补齐；
            // 用原始下标兜底，避免 rank 相同的项被不稳定排序打乱造成卡片跳位。
            next = next.enumerated().sorted { lhs, rhs in
                let leftRank = rank[lhs.element.provider] ?? Int.max
                let rightRank = rank[rhs.element.provider] ?? Int.max
                if leftRank != rightRank { return leftRank < rightRank }
                return lhs.offset < rhs.offset
            }.map(\.element)
        }
        guard next.map(\.id) != homes.map(\.id) else {
            // 集合没变也要补播种：home 可能在快照读完前就建好（空字段），
            // 旧逻辑直接 return 后只能等异步预加载回调；同步读/晚到时
            // 这里立刻把缓存卡片摆上。seed 只补空字段，重复 sync 无副作用。
            var seeded = false
            for home in homes where home.seedCachedFeatureDataIfNeeded() { seeded = true }
            if seeded {
                cachedFeatureSlots = nil
                sectionRevision &+= 1
                scheduleAmbientCoverRebuild()
                objectWillChange.send()
            }
            return
        }
        loadedHomeIDs.formIntersection(Set(next.map(\.id)))
        cachedFeatureSlots = nil
        sectionRevision &+= 1
        // A frozen cover set is never cleared by a provider/account
        // sync: clearing it let the wall flash in from cache, vanish
        // while platforms reloaded, then return. The frozen set
        // stays until a new real set freezes over it; with no
        // providers left there is nothing to show it over.
        if next.isEmpty {
            ambientCoverFrozen = false
            ambientCoverRebuilds = 0
            lastAmbientCoverURLs = []
            if !ambientCoverSnapshot.isEmpty { ambientCoverSnapshot = [] }
        } else {
            // 平台错峰激活时 `browsingProviders` 每加一个平台就变一次；
            // 若在每次集合变化都解冻，冻结形同虚设（真机日志里同一池 36 张
            // 在 +2s/+12s/+16s/+20s 反复解冻再冻结）。已冻结的非空快照保持
            // 冻结，只在用户手动刷新（force）时显式解冻一次补新封面。
            if ambientCoverSnapshot.isEmpty {
                ambientCoverFrozen = false
                ambientCoverRebuilds = 0
            }
        }
        homes = next
        for home in next {
            // 晚于 cachePreloadDidFinish 才创建/切换出来的 home 也要立刻补空字段；
            // 快照未加载时是 no-op，已加载时让缓存卡片不必等下一次网络返回。
            home.seedCachedFeatureDataIfNeeded()
            home.onFeatureDataChanged = { [weak self] in self?.publishFeatureSlotsIfIncomplete() }
            home.discovery.onContentsChanged = { [weak self] in self?.publishFeatureSlotsIfIncomplete() }
        }
        // One merged, globally throttled invalidation for all platforms:
        // per-platform throttles still allowed ~66 page rebuilds a
        // second with eight platforms, each clearing the slot/section
        // caches and recomputing the whole page.
        observations = [:]
        let publishers = next.flatMap { [$0.objectWillChange, $0.discovery.objectWillChange,
                                         $0.suggestions.objectWillChange] }
        observations["merged"] = Publishers.MergeMany(publishers)
            .throttle(for: .milliseconds(600), scheduler: DispatchQueue.main, latest: true)
            .sink { [weak self] _ in
                self?.cachedFeatureSlots = nil
                self?.sectionRevision &+= 1
                self?.scheduleAmbientCoverRebuild()
                self?.objectWillChange.send()
            }
        scheduleAmbientCoverRebuild()
    }

    func home(of provider: MusicProvider) -> AggregateProviderHome? { homes.first { $0.provider == provider } }

    /// Coalesced: a plain load joins the one in flight, a force load
    /// joins an in-flight force load and cancels a plain one. Without
    /// this, pull-to-refresh during the launch load doubled every
    /// platform request.
    func load(force: Bool, forPicks: Bool = false, platformLimit: Int? = nil) async {
        sync()
        if let loadTask {
            if !force || loadTaskIsForce {
                await loadTask.value
                // build 230：平台集合在加载途中变化（插件错峰到达/账号刚恢复）
                // 或上一轮被面板上下文取消时，旧 loadTask 里没有新 home 的加载；
                // 旧逻辑 await 后直接 return，新平台/基准卡片要等 60s 自动刷新
                // 才出现。这里补一轮只加载尚未跑过且已实时的 home。
                if !force, !forPicks, !Task.isCancelled {
                    sync()
                    let missing = homes.filter { !loadedHomeIDs.contains($0.id) && $0.isLiveBrowsingHome }
                    if !missing.isEmpty {
                        DiagFlags.mark("首页聚合补载 平台=\(missing.map(\.provider.rawValue))")
                        await startLoad(force: false, forPicks: false, platformLimit: nil, homes: missing)
                    }
                }
                return
            }
            loadTask.cancel()
            await loadTask.value
        }
        await startLoad(force: force, forPicks: forPicks, platformLimit: platformLimit, homes: nil)
    }

    private func startLoad(force: Bool, forPicks: Bool, platformLimit: Int?,
                           homes: [AggregateProviderHome]?) async {
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task { await performLoad(force: force, forPicks: forPicks, platformLimit: platformLimit,
                                            homesOverride: homes) }
        loadTask = task
        loadTaskIsForce = force
        await task.value
        if loadGeneration == generation { loadTask = nil; loadTaskIsForce = false }
    }

    private func performLoad(force: Bool, forPicks: Bool = false, platformLimit: Int? = nil,
                             homesOverride: [AggregateProviderHome]? = nil) async {
        let signpost = OSSignposter(subsystem: "wow.caicai.coda", category: "home-load")
        let interval = signpost.beginInterval("aggregate-home-load")
        defer { signpost.endInterval("aggregate-home-load", interval) }
        sync()
        if force {
            PluginManager.shared.kickStaggeredActivation(reason: "首页手动刷新", initialDelay: 1, interval: 4)
        }
        // One platform at a time (global budget in PlatformLoadGate
        // enforces it across paths too); arrivals never stack. Cached-only
        // homes (no live session yet) are skipped, they never hold the slot.
        let liveHomes: [AggregateProviderHome]
        if let homesOverride {
            liveHomes = homesOverride.filter { $0.isLiveBrowsingHome }
        } else {
            let candidates = self.homes.filter { $0.isLiveBrowsingHome }
            // Apple Music last: other platforms' cards land first, and
            // AM's quota-sensitive load runs after the launch burst.
            let ordered = candidates.filter { !$0.isAppleMusic } + candidates.filter(\.isAppleMusic)
            liveHomes = platformLimit.map { Array(ordered.prefix($0)) } ?? ordered
        }
        guard !liveHomes.isEmpty else { return }
        DiagFlags.mark("首页聚合加载 平台=\(liveHomes.map(\.provider.rawValue)) force=\(force) selected=\(liveHomes.count) total=\(self.homes.count)")
        // 新一轮加载先让上一轮的 tail 补齐让路：它占着全局闸门会堵住
        // 本轮精选首卡。被取消的 tail 模块没跑完就不算 fresh，下轮
        // 首页/精选加载会靠 freshness gate 补跑，不会丢数据。
        restModulesTask?.cancel()
        restModulesTask = nil
        if force {
            // force 手动刷新走 full 一段式（豆包本轮语义）：单平台
            // 精选 + 非首屏一次刷干净再轮下一个，整页刷新结果可预期；
            // 平台内三模块仍并行（AM 串行保配额，排最后）。
            await runWave(liveHomes, phase: .full, forPicks: forPicks, force: true)
        } else {
            // 冷启动两段式：第一阶段逐平台只跑专属精选模块，全部平台
            // （不止前 3 个，build 263 已有调度）的卡片先上屏；平台间
            // 仍串行走全局闸门，不回到多平台齐发，单平台也不再把
            // catalog/scenes/suggestions 串在闸门里堵后面平台的卡片。
            // 精选页（forPicks）同样两段式：旧路径单平台跑完
            // catalog/suggestions 才轮下一个平台的精选卡。
            await runWave(liveHomes, phase: .featured, forPicks: forPicks, force: false)
            if !Task.isCancelled {
                loadedHomeIDs.formUnion(liveHomes.map(\.id))
            }
            // 第二阶段（非首屏）：全部平台精选上屏后错峰补齐专辑/
            // 歌手/场景/猜你喜欢。独立任务不阻塞 loadTask——插件
            // 错峰到达的新平台精选补载不必等它；新一轮 performLoad
            // 会取消它让路（见上）。
            guard !Task.isCancelled else { return }
            let restHomes = liveHomes
            restModulesTask = Task { @MainActor in
                await self.runWave(restHomes, phase: .tail, forPicks: forPicks, force: false)
            }
            return
        }
        if !Task.isCancelled {
            loadedHomeIDs.formUnion(liveHomes.map(\.id))
        }
    }

    /// 首卡按平台有界并行：网络等待不再一个平台挡住另一个平台；
    /// 每个平台仍有 40s 隔离超时，tail 继续逐平台走原全局预算。
    /// 不在主线程做批量解码/发布，谁先返回谁先通过既有合并路径上屏。
    private func runWave(_ homes: [AggregateProviderHome], phase: AggregateHomeLoadPhase,
                         forPicks: Bool, force: Bool) async {
        if phase == .featured, homes.count > 1 {
            var nextIndex = 0
            await withTaskGroup(of: Void.self) { group in
                for home in homes.prefix(3) {
                    nextIndex += 1
                    group.addTask { @MainActor in
                        guard !Task.isCancelled else { return }
                        await PlatformTimeout.run(seconds: 40, label: "\(home.provider.rawValue) 首页:\(phase.rawValue)") {
                            await home.load(force: force, forPicks: forPicks, phase: phase)
                        }
                    }
                }
                while await group.next() != nil {
                    guard !Task.isCancelled else { group.cancelAll(); break }
                    guard nextIndex < homes.count else { continue }
                    let home = homes[nextIndex]
                    nextIndex += 1
                    group.addTask { @MainActor in
                        guard !Task.isCancelled else { return }
                        await PlatformTimeout.run(seconds: 40, label: "\(home.provider.rawValue) 首页:\(phase.rawValue)") {
                            await home.load(force: force, forPicks: forPicks, phase: phase)
                        }
                    }
                }
            }
            return
        }
        for home in homes {
            guard !Task.isCancelled else { return }
            await PlatformTimeout.run(seconds: 40, label: "\(home.provider.rawValue) 首页:\(phase.rawValue)") {
                await home.load(force: force, forPicks: forPicks, phase: phase)
            }
        }
    }

    /// 占位还在时，精选卡片依赖的数据一到就立即发布一次，不等 600ms
    /// 合并节流（build 230 冷启动首卡出现时间）；全部真卡片后交回节流。
    private func publishFeatureSlotsIfIncomplete() {
        if let cached = cachedFeatureSlots, cached.allSatisfy({ $0.feature != nil }) { return }
        cachedFeatureSlots = nil
        sectionRevision &+= 1
        scheduleAmbientCoverRebuild()
        objectWillChange.send()
    }

    /// HomeFeatureCache 异步预加载完成后调用：先标记“预加载已结束”，再补建缓存 home /
    /// 把快照补种进空字段。即使一条快照都没有，Published 变化也会让首页从骨架切到空态。
    /// `featuredOnly` 为 true 时只代表精选卡快速通道已到，不能把全量预加载标记为结束
    /// （「新发现」页还等全量 discover 快照）。
    func cachePreloadDidFinish(featuredOnly: Bool = false) {
        let began = DispatchTime.now()
        if !featuredOnly, !cachePreloadFinished { cachePreloadFinished = true }
        refreshCachedFeatureSeeds()
        let ms = Int((DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds) / 1_000_000)
        DiagFlags.mark("home.cold.seed featuredOnly=\(featuredOnly) homes=\(homes.count) ms=\(ms)")
    }

    /// HomeFeatureCache 异步预加载完成后调用：补建缓存 home / 把快照补种进空字段。
    func refreshCachedFeatureSeeds() {
        sync()
        var changed = false
        for home in homes where home.seedCachedFeatureDataIfNeeded() {
            changed = true
        }
        guard changed else { return }
        cachedFeatureSlots = nil
        sectionRevision &+= 1
        scheduleAmbientCoverRebuild()
        objectWillChange.send()
    }

    /// Cards take turns by platform, so every platform appears near the start of the row.
    /// Cards still loading keep their place, so nothing moves as they arrive.
    var featureSlots: [AggregateFeatureSlot] {
        if let cachedFeatureSlots { return cachedFeatureSlots }
        let groups = homes.map(featureSlots)
        let slots = (0..<(groups.map(\.count).max() ?? 0)).flatMap { index in
            groups.compactMap { $0.indices.contains(index) ? $0[index] : nil }
        }
        cachedFeatureSlots = slots
        logFeatureCardReadiness(slots)
        return slots
    }

    private func logFeatureCardReadiness(_ slots: [AggregateFeatureSlot]) {
        guard !slots.isEmpty else { return }
        let real = slots.filter { $0.feature != nil }.count
        if !didLogFirstFeatureCard, real > 0 {
            didLogFirstFeatureCard = true
            DiagFlags.mark("home.firstCard real=\(real) total=\(slots.count)")
            DiagFlags.mark("home.cold.firstCard real=\(real) total=\(slots.count)")
        }
        if !didLogAllFeatureCards, real == slots.count {
            didLogAllFeatureCards = true
            DiagFlags.mark("home.cards.ready real=\(real)")
        }
    }

    private func featureSlots(of home: AggregateProviderHome) -> [AggregateFeatureSlot] {
        let provider = home.provider
        var mixes: [AggregateFeature] = []
        // Neither card has artwork of its own: the daily songs lend theirs, and the
        // continuous mix takes another album's, so the two never look alike.
        var seenCovers = Set<String>()
        let dailyCovers = home.daily.compactMap(\.album.picUrl).filter { !$0.isEmpty && seenCovers.insert($0).inserted }
        let dailyCover = dailyCovers.first?.resizedImageURL(512)
        // Playlists past the fourth have no card of their own in this row.
        let continuousCover = (dailyCovers.dropFirst().first ?? home.featuredPlaylists.dropFirst(4).first?.coverURL
            ?? dailyCovers.first ?? home.featuredPlaylists.first?.coverURL
            // Qishui recommends neither songs nor playlists here; use the account's own.
            ?? AggregateMode.shared.playlists(of: provider).lazy.compactMap(\.coverURL).first)?.resizedImageURL(512)
        if !home.daily.isEmpty {
            mixes.append(.init(id: "daily:\(home.id)", provider: provider, coverURL: dailyCover,
                               headline: home.dailyTitle, caption: String(localized: "专属推荐"),
                               detail: Self.artists(in: home.daily),
                               action: .open(.aggregate(.daily(provider))), tracks: home.daily))
        }
        // Continuous recommendations follow the account's taste.
        switch home.isSignedIn ? provider.homeContinuousMix : nil {
        case .scenes:
            mixes.append(.init(id: "scene:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "汽水推荐"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .qishuiScene))
        case .guessYouLike:
            mixes.append(.init(id: "fm:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "猜你喜欢"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .qqScene))
        case .personalFM:
            mixes.append(.init(id: "fm:\(home.id)", provider: provider, coverURL: continuousCover,
                               headline: String(localized: "私人漫游"), caption: String(localized: "连续推荐"),
                               detail: String(localized: "根据你的口味，一首接一首"), action: .fm(provider)))
        case nil: break
        }
        var covers = home.radars.prefix(3).map { radar in
            AggregateFeature(id: "radar:\(radar.id)", provider: provider,
                             coverURL: radar.coverURL?.resizedImageURL(512), headline: radar.title,
                             caption: String(localized: "专属雷达"),
                             detail: radar.subtitle ?? String(localized: "为你推荐的专属雷达"),
                             action: .open(.radarPlaylist(radar.id)))
        }
        let known = Set(home.radars.map(\.id))
        covers += home.featuredPlaylists.filter { !known.contains($0.id) }.prefix(max(0, 4 - covers.count)).map { playlist in
            AggregateFeature(id: "playlist:\(playlist.id)", provider: provider,
                             coverURL: playlist.coverURL?.resizedImageURL(512), headline: playlist.name,
                             caption: String(localized: "推荐歌单"),
                             detail: playlist.copywriter ?? playlist.creator?.nickname ?? provider.name,
                             action: .open(.playlist(playlist.id)))
        }
        var mixSlots = mixes.map(AggregateFeatureSlot.card)
        if home.awaitsDaily { mixSlots.insert(.placeholder(id: "daily:\(home.id)"), at: 0) }
        // Show playlist covers as soon as they exist instead of holding
        // the whole row hostage to the radar answer; when radars land
        // they take the front slots and the row re-flies in. Waiting
        // for every source was the "精选卡加载慢" feel.
        var coverSlots = covers.map(AggregateFeatureSlot.card)
        if coverSlots.isEmpty && (home.awaitsRadars || home.awaitsFeaturedPlaylists) {
            for index in coverSlots.count..<max(coverSlots.count, 4) {
                coverSlots.append(.placeholder(id: "cover\(index):\(home.id)"))
            }
        }
        // Recommended songs, playlist, recommended songs, playlist…
        var result: [AggregateFeatureSlot] = []
        for index in 0..<max(mixSlots.count, coverSlots.count) {
            if mixSlots.indices.contains(index) { result.append(mixSlots[index]) }
            if coverSlots.indices.contains(index) { result.append(coverSlots[index]) }
        }
        return result
    }

    static func artists(in tracks: [Track], limit: Int = 6) -> String {
        var seen = Set<String>()
        let names = tracks.flatMap { $0.artists.map(\.name) }
            .flatMap { $0.components(separatedBy: " / ") }
            .filter { !$0.isEmpty && seen.insert($0).inserted }
        guard names.count > limit else { return names.joined(separator: "、") }
        return String(localized: "\(names.prefix(limit).joined(separator: "、"))以及其他")
    }
}

extension AggregateHomeModel {
    /// 仅在用户主动下拉刷新（force）时解冻一次封面池：追加新封面，不清空旧快照。
    @MainActor
    func unfreezeAmbientCoversForRefresh() {
        ambientCoverFrozen = false
        ambientCoverRebuilds = 0
        scheduleAmbientCoverRebuild()
    }
}
