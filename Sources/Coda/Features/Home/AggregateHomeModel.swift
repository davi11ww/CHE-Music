import Combine
import Foundation
import os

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

    init(provider: MusicProvider, userID: String) {
        self.provider = provider
        self.userID = userID
        id = "\(provider.rawValue):\(userID)"
        let saved = provider.homeModules.contains(.scenes) ? QishuiSceneCache.load(userID: userID) : []
        scenes = saved
        isLoadingScenes = saved.isEmpty
    }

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
    func load(force: Bool, forPicks: Bool = false) async {
        DiagFlags.mark("home.load 开始 \(provider.rawValue) force=\(force) picksOnly=\(forPicks)")
        // 全局加载预算（1 平台 + 冷却，与音乐库/收藏共用），单平台
        // 内部模块顺序加载。精选触发只跑精选需要的模块。
        // 22s 闸门内硬超时：即使某模块插件调用忽略取消，也不能永久占住
        // 全局唯一加载名额让所有平台一直转菊花。
        await PlatformLoadGate.shared.withSlot(timeout: 22, label: "首页:\(provider.rawValue)") {
            guard !Task.isCancelled else { return }
            await self.loadUngated(force: force, picksOnly: forPicks)
        }
    }

    private func loadUngated(force: Bool, picksOnly: Bool = false) async {
        // Every request below reads this platform as the current one.
        // No unstructured wrapper: a force refresh cancels the in-flight
        // load for real, and the gates keep cancelled work from
        // committing or marking itself fresh. Cancellation between
        // stages matters: without these checks a timed-out or superseded
        // wave kept firing every remaining module while holding the
        // single global load slot for minutes.
        await MusicProviderContext.scope(provider) {
            await loadDaily(force: force)
            guard !Task.isCancelled else { return }
            await discovery.load(loggedIn: isSignedIn, force: force)
            guard !Task.isCancelled else { return }
            // 精选页只要歌曲/专辑/歌单：雷达与听歌模式是首页模块，
            // 打开精选不顺带全量加载（首页加载时再补，闸门独立）。
            if !picksOnly { await loadRadars(force: force) }
            guard !Task.isCancelled else { return }
            await loadCatalog(force: force)
            guard !Task.isCancelled else { return }
            if !picksOnly { await loadScenes(force: force) }
            guard !Task.isCancelled else { return }
            await loadSuggestions(force: force)
        }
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
            let tracks = try await MusicLibrary.dailyRecommendSongs()
            guard !Task.isCancelled, dailyGate.accepts(ticket) else { return }
            daily = Array(tracks.prefix(15)) // 首批上限
            dailyError = nil
            success = true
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
        guard let fresh = try? await MusicLibrary.radarPlaylists(), !Task.isCancelled, radarGate.accepts(ticket) else { return }
        radars = Array(fresh.prefix(12))
        success = true
    }

    func loadSuggestions(force: Bool) async {
        guard isSignedIn, provider.supports(.personalizedSuggestions) else { return }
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
    private var loadTaskIsForce = false
    private var loadGeneration = 0

    private init() {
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
    func sync() {
        let mode = AggregateMode.shared
        let next = mode.browsingProviders.map { provider -> AggregateProviderHome in
            let userID = mode.userID(of: provider) ?? AggregateProviderHome.guestID
            return homes.first { $0.provider == provider && $0.userID == userID }
                ?? AggregateProviderHome(provider: provider, userID: userID)
        }
        guard next.map(\.id) != homes.map(\.id) else { return }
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
        if let loadTask {
            if !force || loadTaskIsForce { await loadTask.value; return }
            loadTask.cancel()
            await loadTask.value
        }
        loadGeneration += 1
        let generation = loadGeneration
        let task = Task { await performLoad(force: force, forPicks: forPicks, platformLimit: platformLimit) }
        loadTask = task
        loadTaskIsForce = force
        await task.value
        if loadGeneration == generation { loadTask = nil; loadTaskIsForce = false }
    }

    private func performLoad(force: Bool, forPicks: Bool = false, platformLimit: Int? = nil) async {
        let signpost = OSSignposter(subsystem: "wow.caicai.coda", category: "home-load")
        let interval = signpost.beginInterval("aggregate-home-load")
        defer { signpost.endInterval("aggregate-home-load", interval) }
        sync()
        if force {
            PluginManager.shared.kickStaggeredActivation(reason: "首页手动刷新", initialDelay: 1, interval: 4)
        }
        // One platform at a time (global budget in PlatformLoadGate
        // enforces it across paths too); arrivals never stack.
        let homes = platformLimit.map { Array(self.homes.prefix($0)) } ?? self.homes
        DiagFlags.mark("首页聚合加载 平台=\(homes.map(\.provider.rawValue)) force=\(force)")
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            while index < min(1, homes.count) {
                let home = homes[index]; index += 1
                group.addTask {
                    await PlatformTimeout.run(seconds: 40, label: "\(home.provider.rawValue) 首页") {
                        await home.load(force: force, forPicks: forPicks)
                    }
                }
            }
            while await group.next() != nil {
                guard index < homes.count, !Task.isCancelled else { continue }
                let home = homes[index]; index += 1
                group.addTask {
                    await PlatformTimeout.run(seconds: 40, label: "\(home.provider.rawValue) 首页") {
                        await home.load(force: force, forPicks: forPicks)
                    }
                }
            }
        }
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
        return slots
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
        // Radars come before playlists: until they answer, no cover has a settled place.
        var coverSlots = home.awaitsRadars ? [] : covers.map(AggregateFeatureSlot.card)
        if home.awaitsRadars || home.awaitsFeaturedPlaylists {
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
