import Combine
import Foundation

/// 「新发现」板块的数据模型（Apple Music「New」式分区：新歌、动态、访谈、演唱会）。
///
/// 数据由本模型按类主动通过仓库已有的平台能力请求（不等待首页聚合模型先加载）：
/// - 新歌：只认地区新歌。主动请求 `PlatformHomeFeed.homeSongs(areaID:)`（插件
///   `coda.home@1.getHomeSongs`，区域 7/96/8/16 欧美/日本/韩国/全部；区域 0 是
///   热门榜不是新歌，不取），聚合层只取首页 `.newSongs` 槽。不用每日推荐/
///   推荐歌曲/喜欢歌曲兜底冒充新歌，没有就隐藏分区。
/// - 动态：只认 `PlatformNewAlbums.newAlbums(limit:offset:)`（`coda.browse@1.getNewAlbums`）
///   的新碟上架，按 `publishTime` 倒序，支持翻页。不拿关注艺人的热门专辑
///   （`hotAlbums` 是热门不是新发）冒充动态。
/// - 访谈与电台：仓库能力表/插件 SDK/归档接口清单都没有专门的访谈或专栏接口；这里用
///   平台真实 `searchPlaylists`（`MusicLibrary.search("访谈", .playlists)`）并由
///   `isInterviewPlaylist` 只保留标题/简介明确含访谈、专访、对话、播客、电台的
///   真实歌单（不靠创建者昵称判定），点开进对应歌单；没有任何命中就隐藏分区，
///   不造标题或出处，也不给每张卡统一打「访谈」徽章。
/// - 演唱会：`searchSongs/searchAlbums/searchPlaylists("演唱会")` 的真实结果按现场
///   标签过滤，加上已加载歌曲里的现场录音；iOS 视图另接 `MVFeedModel` 真实 MV 榜。
///
/// 缓存复用首页同一份 `HomeFeatureCache` 文件与异步节流写盘队列（键
/// `provider:userID`），15 分钟 TTL：只展示/只写入当前 live 账号的缓存，且只缓存
/// 本页主动接口的真实结果（不缓存聚合兜底）；失败不写成功 TTL，只记短重试间隔；
/// 访谈与电台为空不算拉取成功。下拉刷新强制重取；所有网络请求经
/// `PlatformLoadGate` 顺序排队，单次短间隔让主线程喘息，不新增任何常驻
/// Timer / display link / 轮询。演唱会搜索不在首屏立即拉，等分区被滚动揭示。
@MainActor
final class NewDiscoverModel: ObservableObject {
    static let shared = NewDiscoverModel()

    /// 缓存有效期：15 分钟。期间自动进入只展示缓存，不重复发请求；下拉刷新强制重取。
    static let cacheTTL: TimeInterval = 15 * 60
    private static let albumPageSize = 15
    private static let searchPageSize = 12
    /// 失败/空结果的短重试间隔：不写 15 分钟成功 TTL，下次进页满 60 秒即可重试。
    private static let failureRetryInterval: TimeInterval = 60
    /// 各分区展示上限：模型合并、跨平台交错与视图 `prefix` 必须用同一数字，
    /// 否则「加载更多」拉回来的卡片永远排在展示上限之外看不见。
    static let newSongsCap = 20
    static let updatesCap = 60
    static let interviewsCap = 36
    static let liveTracksCap = 36
    static let liveAlbumsCap = 36
    static let livePlaylistsCap = 36

    struct TrackCard: Identifiable, Equatable {
        let provider: MusicProvider
        let track: Track
        var id: String { "\(provider.rawValue):\(track.id)" }
    }

    struct AlbumCard: Identifiable, Equatable {
        let provider: MusicProvider
        let album: AlbumSummary
        var id: String { "\(provider.rawValue):\(album.id)" }
    }

    struct PlaylistCard: Identifiable, Equatable {
        let provider: MusicProvider
        let playlist: PlaylistSummary
        var id: String { "\(provider.rawValue):\(playlist.id)" }
    }

    @Published private(set) var newSongs: [TrackCard] = []
    @Published private(set) var updates: [AlbumCard] = []
    @Published private(set) var interviews: [PlaylistCard] = []
    @Published private(set) var liveTracks: [TrackCard] = []
    @Published private(set) var liveAlbums: [AlbumCard] = []
    @Published private(set) var livePlaylists: [PlaylistCard] = []
    /// 内容版本号：只在真实卡片数组发生变化时递增，供视图做克制的交叉淡入。
    @Published private(set) var revision = 0

    @Published private(set) var newSongsLoading = false
    @Published private(set) var newSongsSettled = false
    @Published private(set) var updatesLoading = false
    @Published private(set) var updatesSettled = false
    @Published private(set) var interviewsLoading = false
    @Published private(set) var interviewsSettled = false
    @Published private(set) var concertsLoading = false
    @Published private(set) var concertsSettled = false
    @Published private(set) var activeLoading = false
    @Published private(set) var activeSettled = false

    @Published private(set) var updatesHasMore = false
    @Published private(set) var interviewsHasMore = false
    @Published private(set) var concertsHasMore = false

    /// 首次 `panelRefresh` 的首页聚合加载已经跑完（无论成功/失败），用于把
    /// 永久骨架收敛到明确的空态；不影响缓存/增量数据继续原位填充。
    @Published private(set) var initialLoadFinished = false
    /// 当前是否有本页触发的聚合加载仍在进行（用于无内容时保持骨架，不闪空态）。
    @Published private(set) var homeLoading = false
    /// 当前 home 上下文键（provider:userID）；变化时视图重新触发主动加载。
    @Published private(set) var providerKey = ""

    private var cachedSlices: [String: CachedHomeFeatureSnapshot.Discover] = [:]
    private var liveSongsByProvider: [MusicProvider: [TrackCard]] = [:]
    private var liveAlbumsByProvider: [MusicProvider: [AlbumCard]] = [:]
    private var derivedLiveByProvider: [MusicProvider: [TrackCard]] = [:]
    private var searchedLiveByProvider: [MusicProvider: [TrackCard]] = [:]
    private var activeSongsByProvider: [MusicProvider: [TrackCard]] = [:]
    private var activeAlbumsByProvider: [MusicProvider: [AlbumCard]] = [:]
    private var activeInterviewsByProvider: [MusicProvider: [PlaylistCard]] = [:]
    private var activeLiveAlbumsByProvider: [MusicProvider: [AlbumCard]] = [:]
    private var activeLivePlaylistsByProvider: [MusicProvider: [PlaylistCard]] = [:]
    private var lastUserByProvider: [MusicProvider: String] = [:]
    private var lastSavedSignatures: [String: String] = [:]

    /// 各 home 上次成功主动拉取（或缓存写入）的时间；键为 `provider:userID`。
    private var activeLoadedAt: [String: Date] = [:]
    /// 各平台上次成功拉取现场搜索内容的时间。
    private var concertsLoadedAtByProvider: [MusicProvider: Date] = [:]
    private var newAlbumsOffsetByProvider: [MusicProvider: Int] = [:]
    private var newAlbumsHasMoreByProvider: [MusicProvider: Bool] = [:]
    private var interviewSearchOffsetByProvider: [MusicProvider: Int] = [:]
    private var interviewsHasMoreByProvider: [MusicProvider: Bool] = [:]
    private var concertSearchOffsetByProvider: [MusicProvider: Int] = [:]
    private var concertsHasMoreByProvider: [MusicProvider: Bool] = [:]

    private var observations: Set<AnyCancellable> = []

    private init() {
        HomeFeatureCache.preload()
        if HomeFeatureCache.isLoaded { seedCacheIfNeeded() }
        let home = AggregateHomeModel.shared
        home.$cachePreloadFinished
            .receive(on: RunLoop.main)
            .sink { [weak self] finished in
                guard let self, finished else { return }
                self.seedCacheIfNeeded()
                self.refreshFromAggregate()
            }
            .store(in: &observations)
        // AggregateHomeModel 已把所有平台的发布合并节流到 600ms 并转发到自己的
        // objectWillChange；这里再切到主队列下一轮，读到的是更新后的属性值。
        home.objectWillChange
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in self?.refreshFromAggregate() }
            .store(in: &observations)
    }

    // MARK: - Public refresh

    /// 合并聚合首页已经真实取到的内容与缓存，但不覆盖主动接口结果。
    func refreshFromAggregate() {
        let homes = AggregateHomeModel.shared.homes
        let nextProviderKey = homes.map { "\($0.provider.rawValue):\($0.userID)" }.joined(separator: "|")
        if nextProviderKey != providerKey {
            providerKey = nextProviderKey
            if !homes.isEmpty {
                activeSettled = false
                newSongsSettled = false
                updatesSettled = false
                interviewsSettled = false
                concertsSettled = false
            }
            searchedLiveByProvider.removeAll()
            activeLiveAlbumsByProvider.removeAll()
            activeLivePlaylistsByProvider.removeAll()
            concertsLoadedAtByProvider.removeAll()
            concertSearchOffsetByProvider.removeAll()
            concertsHasMoreByProvider.removeAll()
        }

        var nextSongs: [MusicProvider: [TrackCard]] = [:]
        var nextAlbums: [MusicProvider: [AlbumCard]] = [:]
        var nextDerivedLive: [MusicProvider: [TrackCard]] = [:]
        var activeProviders = Set<MusicProvider>()

        for home in homes {
            let provider = home.provider
            activeProviders.insert(provider)
            if lastUserByProvider[provider] != home.userID {
                lastUserByProvider[provider] = home.userID
                liveSongsByProvider[provider] = nil
                liveAlbumsByProvider[provider] = nil
                derivedLiveByProvider[provider] = nil
                activeSongsByProvider[provider] = nil
                activeAlbumsByProvider[provider] = nil
                activeInterviewsByProvider[provider] = nil
                activeLiveAlbumsByProvider[provider] = nil
                activeLivePlaylistsByProvider[provider] = nil
                searchedLiveByProvider[provider] = nil
                newAlbumsOffsetByProvider[provider] = nil
                newAlbumsHasMoreByProvider[provider] = nil
                interviewSearchOffsetByProvider[provider] = nil
                interviewsHasMoreByProvider[provider] = nil
                concertSearchOffsetByProvider[provider] = nil
                concertsHasMoreByProvider[provider] = nil
                activeLoadedAt.removeValue(forKey: home.id)
                concertsLoadedAtByProvider[provider] = nil
                lastSavedSignatures = lastSavedSignatures.filter { !$0.key.hasPrefix("\(provider.rawValue):") }
            }

            // 新歌的聚合层：只取真实 `.newSongs` 槽，不用每日/推荐/喜欢兜底。
            // 主动接口结果在 rebuildPublished 里优先于这一层。
            let freshSongs = Self.newSongTracks(in: home)
            if !freshSongs.isEmpty {
                nextSongs[provider] = Self.dedupeTracks(freshSongs, provider: provider, limit: Self.newSongsCap)
            } else if let previous = liveSongsByProvider[provider] {
                nextSongs[provider] = previous
            }

            // 动态的聚合兜底：真实新碟上架。
            if !home.albums.isEmpty {
                var seenAlbums = Set<Int>()
                let cards = home.albums.compactMap { album -> AlbumCard? in
                    guard seenAlbums.insert(album.id).inserted else { return nil }
                    return AlbumCard(provider: provider, album: album)
                }
                nextAlbums[provider] = Array(cards.prefix(15))
            } else if let previous = liveAlbumsByProvider[provider] {
                nextAlbums[provider] = previous
            }

            // 演唱会聚合兜底：从已加载的真实歌曲中筛出现场/演唱会录音。
            let loaded = Self.loadedTracks(in: home)
            let live = loaded.filter(Self.isConcertRecording)
            if !live.isEmpty {
                nextDerivedLive[provider] = Self.dedupeTracks(live, provider: provider, limit: Self.liveTracksCap)
            } else if let previous = derivedLiveByProvider[provider] {
                nextDerivedLive[provider] = previous
            }
        }

        liveSongsByProvider = nextSongs.filter { activeProviders.contains($0.key) }
        liveAlbumsByProvider = nextAlbums.filter { activeProviders.contains($0.key) }
        derivedLiveByProvider = nextDerivedLive.filter { activeProviders.contains($0.key) }
        if !activeProviders.isEmpty {
            activeSongsByProvider = activeSongsByProvider.filter { activeProviders.contains($0.key) }
            activeAlbumsByProvider = activeAlbumsByProvider.filter { activeProviders.contains($0.key) }
            activeInterviewsByProvider = activeInterviewsByProvider.filter { activeProviders.contains($0.key) }
            activeLiveAlbumsByProvider = activeLiveAlbumsByProvider.filter { activeProviders.contains($0.key) }
            activeLivePlaylistsByProvider = activeLivePlaylistsByProvider.filter { activeProviders.contains($0.key) }
            searchedLiveByProvider = searchedLiveByProvider.filter { activeProviders.contains($0.key) }
            newAlbumsOffsetByProvider = newAlbumsOffsetByProvider.filter { activeProviders.contains($0.key) }
            newAlbumsHasMoreByProvider = newAlbumsHasMoreByProvider.filter { activeProviders.contains($0.key) }
            interviewSearchOffsetByProvider = interviewSearchOffsetByProvider.filter { activeProviders.contains($0.key) }
            interviewsHasMoreByProvider = interviewsHasMoreByProvider.filter { activeProviders.contains($0.key) }
            concertSearchOffsetByProvider = concertSearchOffsetByProvider.filter { activeProviders.contains($0.key) }
            concertsHasMoreByProvider = concertsHasMoreByProvider.filter { activeProviders.contains($0.key) }
            let raws = Set(activeProviders.map(\.rawValue))
            activeLoadedAt = Dictionary(uniqueKeysWithValues: activeLoadedAt.filter { key, _ in
                guard let raw = key.split(separator: ":", maxSplits: 1).first else { return false }
                return raws.contains(String(raw))
            })
        }

        if HomeFeatureCache.isLoaded { seedCacheIfNeeded() }
        rebuildPublished()
    }

    func markInitialLoadFinished() {
        if !initialLoadFinished { initialLoadFinished = true }
    }

    func setHomeLoading(_ loading: Bool) {
        if homeLoading != loading { homeLoading = loading }
    }

    // MARK: - Active platform loading

    /// 页面可见时触发：主动请求新歌、动态、访谈三类真实内容。
    /// 每个 home 在 TTL 内成功拉取过就跳过；下拉刷新传 `force: true` 强制重取。
    func loadActiveIfNeeded(force: Bool = false) async {
        let homes = liveHomes()
        guard !homes.isEmpty else { return }
        let now = Date()
        let targets = force ? homes : homes.filter { home in
            guard let seen = activeLoadedAt[home.id] else { return true }
            return now.timeIntervalSince(seen) >= Self.cacheTTL
        }
        guard !targets.isEmpty else {
            markActiveSettledIfNeeded()
            return
        }
        guard !activeLoading else { return }
        activeLoading = true
        activeSettled = false
        let supportsNew = targets.contains { Self.supportsNewSongs($0.provider) }
        let supportsUpdates = targets.contains { Self.supportsUpdates($0.provider) }
        let supportsInterviews = targets.contains { Self.supportsInterviews($0.provider) }
        newSongsLoading = supportsNew
        newSongsSettled = !supportsNew
        updatesLoading = supportsUpdates
        updatesSettled = !supportsUpdates
        interviewsLoading = supportsInterviews
        interviewsSettled = !supportsInterviews
        defer {
            activeLoading = false
            newSongsLoading = false
            updatesLoading = false
            interviewsLoading = false
        }

        await PlatformLoadGate.shared.withSlot(timeout: 28, label: "新发现:接口") {
            for home in targets {
                if Task.isCancelled { break }
                guard self.isStillLive(home) else { continue }
                let provider = home.provider

                var succeeded = true
                if Self.supportsNewSongs(provider) {
                    succeeded = await self.loadNewSongs(provider: provider) && succeeded
                    if Task.isCancelled { break }
                    self.rebuildPublished()
                }
                if Self.supportsUpdates(provider) {
                    succeeded = await self.loadUpdates(provider: provider) && succeeded
                    if Task.isCancelled { break }
                    self.rebuildPublished()
                }
                if Self.supportsInterviews(provider) {
                    let interviewsOK = await self.loadInterviews(provider: provider, offset: 0, replace: true)
                    // 访谈与电台为空不算拉取成功：不写成功 TTL，走短重试。
                    let interviewsEmpty = (self.activeInterviewsByProvider[provider] ?? []).isEmpty
                    succeeded = interviewsOK && !interviewsEmpty && succeeded
                    if Task.isCancelled { break }
                    self.rebuildPublished()
                }
                if !Task.isCancelled {
                    // 全部成功才记成功时间（15 分钟 TTL）；任一失败/空结果只记
                    // 「TTL 减短重试间隔」前的时刻，满 60 秒后下次进页可重试，
                    // 不把失败冒充成功锁死一刻钟。
                    self.activeLoadedAt[home.id] = succeeded
                        ? Date()
                        : Date().addingTimeInterval(-(Self.cacheTTL - Self.failureRetryInterval))
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
        }

        guard !Task.isCancelled else { return }
        if supportsNew { newSongsSettled = true }
        if supportsUpdates { updatesSettled = true }
        if supportsInterviews { interviewsSettled = true }
        activeSettled = true
        DiagFlags.mark("新发现: 主动接口完成 new=\(newSongs.count) updates=\(updates.count) interviews=\(interviews.count)")
    }

    private func markActiveSettledIfNeeded() {
        newSongsSettled = true
        updatesSettled = true
        interviewsSettled = true
        activeSettled = true
        newSongsLoading = false
        updatesLoading = false
        interviewsLoading = false
    }

    private func liveHomes() -> [AggregateProviderHome] {
        AggregateHomeModel.shared.homes.filter(\.isLiveBrowsingHome)
    }

    private func isStillLive(_ home: AggregateProviderHome) -> Bool {
        AggregateHomeModel.shared.homes.contains { $0.id == home.id && $0.isLiveBrowsingHome }
    }

    private static func supportsNewSongs(_ provider: MusicProvider) -> Bool {
        provider.supports(.regionalSongs)
    }

    private static func supportsUpdates(_ provider: MusicProvider) -> Bool {
        provider.supports(.newAlbums)
    }

    private static func supportsInterviews(_ provider: MusicProvider) -> Bool {
        provider.supports(.searchPlaylists)
    }

    /// 新歌：按地区调用 `PlatformHomeFeed.homeSongs`，每个区域一页；接口没有分页参数，
    /// 刷新通过重新请求（或下拉强制刷新）完成。区域 0 是热门榜，不取；地区新歌
    /// 为空就为空，不退回每日/推荐歌曲冒充新歌。任一区域请求成功（哪怕返回空）
    /// 即算拉取成功；全部区域都失败返回 false，调用方走短重试不写成功 TTL。
    @discardableResult
    private func loadNewSongs(provider: MusicProvider) async -> Bool {
        var groups: [[Track]] = []
        var anySucceeded = false
        for area in [7, 96, 8, 16] {
            if Task.isCancelled { break }
            let tracks: [Track]? = await MusicProviderContext.scope(provider) {
                try? await MusicLibrary.homeTopSongs(areaID: area)
            }
            if let tracks {
                anySucceeded = true
                if !tracks.isEmpty {
                    groups.append(tracks)
                    let partial = Self.interleaveTrackArrays(groups, limit: Self.newSongsCap)
                    if !partial.isEmpty {
                        activeSongsByProvider[provider] = Self.dedupeTracks(partial, provider: provider, limit: Self.newSongsCap)
                        rebuildPublished()
                    }
                }
            }
            try? await Task.sleep(for: .milliseconds(70))
        }
        guard anySucceeded, !Task.isCancelled else { return anySucceeded }
        let merged = Self.interleaveTrackArrays(groups, limit: Self.newSongsCap)
        // 成功但为空也写入空数组：区分「拉过且没有」与「还没拉」，缓存层据此清旧值。
        activeSongsByProvider[provider] = Self.dedupeTracks(merged, provider: provider, limit: Self.newSongsCap)
        rebuildPublished()
        return true
    }

    /// 动态：只认新碟上架（`newAlbums`），按发行时间倒序，支持 offset 翻页。
    /// 不再把关注艺人的 `hotAlbums`（热门专辑，未必新发）合并进来冒充动态。
    /// 请求成功（哪怕返回空）返回 true；失败返回 false 走短重试。
    @discardableResult
    private func loadUpdates(provider: MusicProvider) async -> Bool {
        let page: [AlbumSummary]? = await MusicProviderContext.scope(provider) {
            try? await MusicLibrary.newAlbums(limit: Self.albumPageSize, offset: 0)
        }
        guard let page else {
            newAlbumsHasMoreByProvider[provider] = false
            return false
        }
        newAlbumsOffsetByProvider[provider] = page.count
        let cards = Self.mergeAlbums(page, provider: provider, limit: Self.updatesCap)
        activeAlbumsByProvider[provider] = cards
        // hasMore 按过滤/去重后的实际新增与展示上限判定，不只看原始页长。
        newAlbumsHasMoreByProvider[provider] = page.count >= Self.albumPageSize
            && !cards.isEmpty && cards.count < Self.updatesCap
        rebuildPublished()
        return true
    }

    /// 访谈与电台：现有能力表没有访谈/专栏接口，这里用真实平台歌单搜索并按明确的
    /// 访谈类关键词过滤标题/简介（不靠创建者昵称）；没有命中就为空，由视图隐藏分区。
    /// 支持 offset 加载更多。请求成功返回 true，失败返回 false。
    @discardableResult
    private func loadInterviews(provider: MusicProvider, offset: Int, replace: Bool) async -> Bool {
        let page: SearchPage? = await MusicProviderContext.scope(provider) {
            try? await MusicLibrary.search("访谈", type: .playlists, limit: Self.searchPageSize, offset: offset)
        }
        guard let page else {
            if replace { interviewsHasMoreByProvider[provider] = false }
            return false
        }
        let raw = page.playlists ?? []
        let filtered = raw.filter(Self.isInterviewPlaylist)
        let before = replace ? 0 : (activeInterviewsByProvider[provider]?.count ?? 0)
        if replace {
            activeInterviewsByProvider[provider] = Self.dedupePlaylists(filtered, provider: provider, limit: Self.interviewsCap)
        } else if !filtered.isEmpty {
            let existing = activeInterviewsByProvider[provider]?.map(\.playlist) ?? []
            activeInterviewsByProvider[provider] = Self.dedupePlaylists(existing + filtered, provider: provider, limit: Self.interviewsCap)
        }
        let after = activeInterviewsByProvider[provider]?.count ?? 0
        let nextOffset = offset + raw.count
        interviewSearchOffsetByProvider[provider] = nextOffset
        let total = page.playlistCount ?? 0
        // hasMore 按过滤后实际新增判定：整页原始结果若过滤/去重后一张新卡都没
        // 增加，继续翻页只会让「加载更多」空转，直接停。到达展示上限也停。
        let addedNew = after > before
        interviewsHasMoreByProvider[provider] = addedNew && after < Self.interviewsCap
            && (raw.count >= Self.searchPageSize || (total > nextOffset && raw.count > 0))
        return true
    }

    // MARK: - Concerts

    /// 现场内容：主动搜索真实歌曲/专辑/歌单，按现场/演唱会标签过滤；走全局
    /// `PlatformLoadGate`，每个平台在 TTL 内只成功拉取一次，失败保留缓存/上一批。
    func loadConcertsIfNeeded(force: Bool = false) async {
        guard !concertsLoading else { return }
        let homes = liveHomes()
        guard !homes.isEmpty else { return }
        let now = Date()
        let targets = force ? homes : homes.filter { home in
            guard let seen = concertsLoadedAtByProvider[home.provider] else { return true }
            return now.timeIntervalSince(seen) >= Self.cacheTTL
        }
        guard !targets.isEmpty else {
            if !concertsSettled { concertsSettled = true }
            return
        }
        concertsLoading = true
        concertsSettled = false
        defer { concertsLoading = false }
        await PlatformLoadGate.shared.withSlot(timeout: 22, label: "新发现:演唱会") {
            for home in targets {
                if Task.isCancelled { break }
                guard self.isStillLive(home) else { continue }
                let provider = home.provider
                let songsResult = await self.searchConcertSongs(provider: provider, offset: 0)
                let albumsResult = await self.searchConcertAlbums(provider: provider, offset: 0)
                let playlistsResult = await self.searchConcertPlaylists(provider: provider, offset: 0)
                if let songsResult {
                    self.searchedLiveByProvider[provider] = Self.dedupeTracks(songsResult.tracks, provider: provider, limit: Self.liveTracksCap)
                }
                if let albumsResult {
                    self.activeLiveAlbumsByProvider[provider] = Self.dedupeAlbums(albumsResult.albums, provider: provider, limit: Self.liveAlbumsCap)
                }
                if let playlistsResult {
                    self.activeLivePlaylistsByProvider[provider] = Self.dedupePlaylists(playlistsResult.playlists, provider: provider, limit: Self.livePlaylistsCap)
                }
                let counts = [songsResult?.rawCount, albumsResult?.rawCount, playlistsResult?.rawCount].compactMap { $0 }
                let anySuccess = songsResult != nil || albumsResult != nil || playlistsResult != nil
                // hasMore 按过滤后的实际命中判定：原始整页若过滤后一张都没有，
                // 不给「加载更多」空转的机会。
                let filteredAny = !(songsResult?.tracks.isEmpty ?? true)
                    || !(albumsResult?.albums.isEmpty ?? true)
                    || !(playlistsResult?.playlists.isEmpty ?? true)
                let more = filteredAny && counts.contains { $0 >= Self.searchPageSize }
                self.concertsHasMoreByProvider[provider] = more
                self.concertSearchOffsetByProvider[provider] = more ? Self.searchPageSize : 0
                if !Task.isCancelled {
                    // 成功才写成功 TTL；全部失败只记短重试时刻，满 60 秒后
                    // 下次进页可重试，不把失败锁死 15 分钟。下拉刷新强制重取。
                    self.concertsLoadedAtByProvider[provider] = anySuccess
                        ? Date()
                        : Date().addingTimeInterval(-(Self.cacheTTL - Self.failureRetryInterval))
                }
                self.rebuildPublished()
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        if !Task.isCancelled { concertsSettled = true }
        DiagFlags.mark("新发现: 演唱会完成 tracks=\(liveTracks.count) albums=\(liveAlbums.count) playlists=\(livePlaylists.count)")
    }

    func loadMoreConcerts() async {
        guard !concertsLoading, concertsHasMore else { return }
        concertsLoading = true
        defer { concertsLoading = false }
        let homes = liveHomes()
        guard !homes.isEmpty else { return }
        await PlatformLoadGate.shared.withSlot(timeout: 20, label: "新发现:现场更多") {
            for home in homes {
                if Task.isCancelled { break }
                guard self.isStillLive(home) else { continue }
                let provider = home.provider
                guard self.concertsHasMoreByProvider[provider] ?? false else { continue }
                let offset = self.concertSearchOffsetByProvider[provider] ?? Self.searchPageSize
                let songsResult = await self.searchConcertSongs(provider: provider, offset: offset)
                let albumsResult = await self.searchConcertAlbums(provider: provider, offset: offset)
                let playlistsResult = await self.searchConcertPlaylists(provider: provider, offset: offset)
                let beforeCounts = (self.searchedLiveByProvider[provider]?.count ?? 0)
                    + (self.activeLiveAlbumsByProvider[provider]?.count ?? 0)
                    + (self.activeLivePlaylistsByProvider[provider]?.count ?? 0)
                if let songsResult, !songsResult.tracks.isEmpty {
                    let existing = self.searchedLiveByProvider[provider]?.map(\.track) ?? []
                    self.searchedLiveByProvider[provider] = Self.dedupeTracks(existing + songsResult.tracks, provider: provider, limit: Self.liveTracksCap)
                }
                if let albumsResult, !albumsResult.albums.isEmpty {
                    let existing = self.activeLiveAlbumsByProvider[provider]?.map(\.album) ?? []
                    self.activeLiveAlbumsByProvider[provider] = Self.dedupeAlbums(existing + albumsResult.albums, provider: provider, limit: Self.liveAlbumsCap)
                }
                if let playlistsResult, !playlistsResult.playlists.isEmpty {
                    let existing = self.activeLivePlaylistsByProvider[provider]?.map(\.playlist) ?? []
                    self.activeLivePlaylistsByProvider[provider] = Self.dedupePlaylists(existing + playlistsResult.playlists, provider: provider, limit: Self.livePlaylistsCap)
                }
                let afterCounts = (self.searchedLiveByProvider[provider]?.count ?? 0)
                    + (self.activeLiveAlbumsByProvider[provider]?.count ?? 0)
                    + (self.activeLivePlaylistsByProvider[provider]?.count ?? 0)
                let counts = [songsResult?.rawCount, albumsResult?.rawCount, playlistsResult?.rawCount].compactMap { $0 }
                let anySuccess = songsResult != nil || albumsResult != nil || playlistsResult != nil
                guard anySuccess else {
                    self.concertsHasMoreByProvider[provider] = false
                    continue
                }
                // 过滤/去重/上限截断后没有实际新增就停，不让按钮空转。
                let more = afterCounts > beforeCounts && counts.contains { $0 >= Self.searchPageSize }
                self.concertsHasMoreByProvider[provider] = more
                self.concertSearchOffsetByProvider[provider] = more ? offset + Self.searchPageSize : offset
                self.rebuildPublished()
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        rebuildPublished()
    }

    private func searchConcertSongs(provider: MusicProvider, offset: Int) async -> (tracks: [Track], rawCount: Int)? {
        guard provider.supports(.searchSongs) else { return nil }
        let page: SearchPage? = await MusicProviderContext.scope(provider) {
            try? await MusicLibrary.search("演唱会", type: .songs, limit: Self.searchPageSize, offset: offset)
        }
        guard let page else { return nil }
        let raw = page.songs ?? []
        return (raw.filter(Self.isConcertRecording), raw.count)
    }

    private func searchConcertAlbums(provider: MusicProvider, offset: Int) async -> (albums: [AlbumSummary], rawCount: Int)? {
        guard provider.supports(.searchAlbums) else { return nil }
        let page: SearchPage? = await MusicProviderContext.scope(provider) {
            try? await MusicLibrary.search("演唱会", type: .albums, limit: Self.searchPageSize, offset: offset)
        }
        guard let page else { return nil }
        let raw = page.albums ?? []
        return (raw.filter { Self.isConcertTitle("\($0.name) \($0.artistName)") }, raw.count)
    }

    private func searchConcertPlaylists(provider: MusicProvider, offset: Int) async -> (playlists: [PlaylistSummary], rawCount: Int)? {
        guard provider.supports(.searchPlaylists) else { return nil }
        let page: SearchPage? = await MusicProviderContext.scope(provider) {
            try? await MusicLibrary.search("演唱会", type: .playlists, limit: Self.searchPageSize, offset: offset)
        }
        guard let page else { return nil }
        let raw = page.playlists ?? []
        return (raw.filter { Self.isConcertTitle($0.name) }, raw.count)
    }

    // MARK: - Load more

    /// 动态的「加载更多」：只对支持 `newAlbums(limit:offset:)` 的平台按 offset 翻页。
    func loadMoreUpdates() async {
        guard !updatesLoading, updatesHasMore else { return }
        updatesLoading = true
        defer { updatesLoading = false }
        let homes = liveHomes()
        guard !homes.isEmpty else { return }
        await PlatformLoadGate.shared.withSlot(timeout: 20, label: "新发现:动态更多") {
            for home in homes {
                if Task.isCancelled { break }
                guard self.isStillLive(home) else { continue }
                let provider = home.provider
                guard provider.supports(.newAlbums), self.newAlbumsHasMoreByProvider[provider] ?? false else { continue }
                let offset = self.newAlbumsOffsetByProvider[provider] ?? 0
                let page: [AlbumSummary]? = await MusicProviderContext.scope(provider) {
                    try? await MusicLibrary.newAlbums(limit: Self.albumPageSize, offset: offset)
                }
                guard let page else {
                    self.newAlbumsHasMoreByProvider[provider] = false
                    continue
                }
                if page.isEmpty {
                    self.newAlbumsHasMoreByProvider[provider] = false
                    continue
                }
                let existing = self.activeAlbumsByProvider[provider]?.map(\.album) ?? []
                let merged = Self.mergeAlbums(existing + page, provider: provider, limit: Self.updatesCap)
                self.activeAlbumsByProvider[provider] = merged
                self.newAlbumsOffsetByProvider[provider] = offset + page.count
                // 整页都是已展示的重复专辑、或已到展示上限，就不再给加载更多。
                self.newAlbumsHasMoreByProvider[provider] = page.count >= Self.albumPageSize
                    && merged.count > existing.count && merged.count < Self.updatesCap
                self.rebuildPublished()
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        rebuildPublished()
    }

    /// 访谈的「加载更多」：沿同一搜索词增加 offset。
    func loadMoreInterviews() async {
        guard !interviewsLoading, interviewsHasMore else { return }
        interviewsLoading = true
        defer { interviewsLoading = false }
        let homes = liveHomes()
        guard !homes.isEmpty else { return }
        await PlatformLoadGate.shared.withSlot(timeout: 20, label: "新发现:访谈更多") {
            for home in homes {
                if Task.isCancelled { break }
                guard self.isStillLive(home) else { continue }
                let provider = home.provider
                guard Self.supportsInterviews(provider), self.interviewsHasMoreByProvider[provider] ?? false else { continue }
                let offset = self.interviewSearchOffsetByProvider[provider] ?? Self.searchPageSize
                await self.loadInterviews(provider: provider, offset: offset, replace: false)
                self.rebuildPublished()
                try? await Task.sleep(for: .milliseconds(90))
            }
        }
        rebuildPublished()
    }

    /// 极光背景的封面集：只取真实卡片的封面；为空时 `AuroraBackdropView` 用自带
    /// 兜底色，不会让背景变黑或消失。
    var coverURLs: [URL] {
        var seen = Set<String>()
        var urls: [URL] = []
        func append(_ raw: String?) {
            guard urls.count < 12, let raw, !raw.isEmpty, seen.insert(raw).inserted else { return }
            if let url = raw.resizedImageURL(512) ?? URL(string: raw) { urls.append(url) }
        }
        for card in updates { append(card.album.picUrl) }
        for card in newSongs { append(card.track.album.picUrl) }
        for card in interviews { append(card.playlist.coverURL) }
        for card in liveTracks { append(card.track.album.picUrl) }
        for card in liveAlbums { append(card.album.picUrl) }
        for card in livePlaylists { append(card.playlist.coverURL) }
        return urls
    }

    // MARK: - Cache seed

    private func seedCacheIfNeeded() {
        guard HomeFeatureCache.isLoaded else { return }
        let slices = HomeFeatureCache.discoverSlices()
        guard !slices.isEmpty else { return }
        for slice in slices {
            let key = "\(slice.provider.rawValue):\(slice.userID)"
            cachedSlices[key] = slice.discover
            // 旧版缓存没有访谈/现场专辑/现场歌单字段（nil），不算完成过一次
            // 主动拉取：先展示旧缓存，同时允许本轮立即补齐新分类。访谈与电台
            // 为空同样不算拉取成功，不用它把本轮主动请求挡在 TTL 外。
            let hasActiveSchema = !(slice.discover.interviews?.isEmpty ?? true)
                && slice.discover.liveAlbums != nil
                && slice.discover.livePlaylists != nil
            if activeLoadedAt[key] == nil && hasActiveSchema {
                activeLoadedAt[key] = slice.discover.savedAt
            }
            if concertsLoadedAtByProvider[slice.provider] == nil,
               !slice.discover.liveTracks.isEmpty
                || !(slice.discover.liveAlbums?.isEmpty ?? true)
                || !(slice.discover.livePlaylists?.isEmpty ?? true) {
                concertsLoadedAtByProvider[slice.provider] = slice.discover.savedAt
            }
        }
        rebuildPublished()
    }

    // MARK: - Assemble

    private func combinedLive(for provider: MusicProvider) -> [TrackCard] {
        var seen = Set<Int>()
        var result: [TrackCard] = []
        for card in (derivedLiveByProvider[provider] ?? []) + (searchedLiveByProvider[provider] ?? []) {
            guard seen.insert(card.track.id).inserted else { continue }
            result.append(card)
            if result.count >= Self.liveTracksCap { break }
        }
        return result
    }

    private func selectedSongs(for provider: MusicProvider) -> [TrackCard] {
        let active = activeSongsByProvider[provider] ?? []
        let aggregate = liveSongsByProvider[provider] ?? []
        return Self.mergeTrackCards(active, aggregate, limit: Self.newSongsCap)
    }

    private func selectedUpdates(for provider: MusicProvider) -> [AlbumCard] {
        let active = activeAlbumsByProvider[provider] ?? []
        let aggregate = liveAlbumsByProvider[provider] ?? []
        if active.isEmpty && aggregate.isEmpty { return [] }
        let albums = active.map(\.album) + aggregate.map(\.album)
        return Self.mergeAlbums(albums, provider: provider, limit: Self.updatesCap)
    }

    private func selectedLiveAlbums(for provider: MusicProvider) -> [AlbumCard] {
        activeLiveAlbumsByProvider[provider] ?? []
    }

    private func selectedLivePlaylists(for provider: MusicProvider) -> [PlaylistCard] {
        activeLivePlaylistsByProvider[provider] ?? []
    }

    private func rebuildPublished() {
        // 只展示当前 live 账号：缓存 home / 上一个账号的快照不摆出来冒充当前
        // 账号内容；live home 未就位时分区为空，等账号恢复后原位填充。
        var contexts: [(provider: MusicProvider, userID: String)] = []
        var seen = Set<MusicProvider>()
        for home in liveHomes() where seen.insert(home.provider).inserted {
            contexts.append((home.provider, home.userID))
        }

        var songGroups: [[TrackCard]] = []
        var albumGroups: [[AlbumCard]] = []
        var interviewGroups: [[PlaylistCard]] = []
        var concertGroups: [[TrackCard]] = []
        var liveAlbumGroups: [[AlbumCard]] = []
        var livePlaylistGroups: [[PlaylistCard]] = []
        for context in contexts {
            let cacheKey = "\(context.provider.rawValue):\(context.userID)"
            let cached = cachedSlices[cacheKey]

            let activeSongs = selectedSongs(for: context.provider)
            let songs = !activeSongs.isEmpty
                ? activeSongs
                : (cached?.songs.map { TrackCard(provider: context.provider, track: $0) } ?? [])
            let activeAlbums = selectedUpdates(for: context.provider)
            let albums = !activeAlbums.isEmpty
                ? activeAlbums
                : (cached?.albums.map { AlbumCard(provider: context.provider, album: $0.summary) } ?? [])
            let activeInterviews = activeInterviewsByProvider[context.provider]
            let interviewCards: [PlaylistCard]
            if let activeInterviews {
                interviewCards = activeInterviews
            } else {
                interviewCards = cached?.interviews?.map {
                    PlaylistCard(provider: context.provider, playlist: $0)
                } ?? []
            }
            let live = combinedLive(for: context.provider)
            let cachedLive = cached?.liveTracks.map { TrackCard(provider: context.provider, track: $0) } ?? []
            let concerts = !live.isEmpty ? live : cachedLive
            let activeLiveAlbumCards = selectedLiveAlbums(for: context.provider)
            let liveAlbumCards: [AlbumCard]
            if activeLiveAlbumsByProvider[context.provider] != nil {
                liveAlbumCards = activeLiveAlbumCards
            } else {
                liveAlbumCards = cached?.liveAlbums?.map {
                    AlbumCard(provider: context.provider, album: $0.summary)
                } ?? []
            }
            let activeLivePlaylistCards = selectedLivePlaylists(for: context.provider)
            let livePlaylistCards: [PlaylistCard]
            if activeLivePlaylistsByProvider[context.provider] != nil {
                livePlaylistCards = activeLivePlaylistCards
            } else {
                livePlaylistCards = cached?.livePlaylists?.map {
                    PlaylistCard(provider: context.provider, playlist: $0)
                } ?? []
            }

            if !songs.isEmpty { songGroups.append(songs) }
            if !albums.isEmpty { albumGroups.append(albums) }
            if !interviewCards.isEmpty { interviewGroups.append(interviewCards) }
            if !concerts.isEmpty { concertGroups.append(concerts) }
            if !liveAlbumCards.isEmpty { liveAlbumGroups.append(liveAlbumCards) }
            if !livePlaylistCards.isEmpty { livePlaylistGroups.append(livePlaylistCards) }
        }

        let nextSongs = Self.interleave(songGroups, limit: Self.newSongsCap)
        let nextAlbums = Self.interleave(albumGroups, limit: Self.updatesCap)
        let nextInterviews = Self.interleave(interviewGroups, limit: Self.interviewsCap)
        let nextLive = Self.interleave(concertGroups, limit: Self.liveTracksCap)
        let nextLiveAlbums = Self.interleave(liveAlbumGroups, limit: Self.liveAlbumsCap)
        let nextLivePlaylists = Self.interleave(livePlaylistGroups, limit: Self.livePlaylistsCap)
        var changed = false
        if nextSongs != newSongs { newSongs = nextSongs; changed = true }
        if nextAlbums != updates { updates = nextAlbums; changed = true }
        if nextInterviews != interviews { interviews = nextInterviews; changed = true }
        if nextLive != liveTracks { liveTracks = nextLive; changed = true }
        if nextLiveAlbums != liveAlbums { liveAlbums = nextLiveAlbums; changed = true }
        if nextLivePlaylists != livePlaylists { livePlaylists = nextLivePlaylists; changed = true }
        refreshHasMoreFlags()
        if changed { revision &+= 1 }
        persistLiveSlicesIfNeeded()
    }

    private func refreshHasMoreFlags() {
        let updatesNext = newAlbumsHasMoreByProvider.values.contains(true)
        if updatesHasMore != updatesNext { updatesHasMore = updatesNext }
        let interviewsNext = interviewsHasMoreByProvider.values.contains(true)
        if interviewsHasMore != interviewsNext { interviewsHasMore = interviewsNext }
        let concertsNext = concertsHasMoreByProvider.values.contains(true)
        if concertsHasMore != concertsNext { concertsHasMore = concertsNext }
    }

    /// 只缓存当前 live 账号、且只缓存本页主动接口的真实结果：聚合兜底
    /// （`.newSongs` 槽、首页新碟、已加载歌曲里筛的现场录音）不写进 discover
    /// 缓存，避免把兜底内容固化成「主动拉取成功」的快照。某类还没主动拉过
    /// （字典里无键）时保留旧缓存该类；主动拉过且为空则写空，清掉旧值。
    /// 签名只按主动结果计算：没有新的主动结果就不重写、不刷新 savedAt，
    /// 不把旧缓存的 TTL 续命。
    private func persistLiveSlicesIfNeeded() {
        for home in liveHomes() {
            let provider = home.provider
            let cacheKey = "\(provider.rawValue):\(home.userID)"
            let cached = cachedSlices[cacheKey]
            let activeSongs = activeSongsByProvider[provider]
            let activeAlbums = activeAlbumsByProvider[provider]
            let searchedLive = searchedLiveByProvider[provider]
            let activeLiveAlbums = activeLiveAlbumsByProvider[provider]
            let activeLivePlaylists = activeLivePlaylistsByProvider[provider]
            let activeInterviews = activeInterviewsByProvider[provider]
            guard activeSongs != nil || activeAlbums != nil || searchedLive != nil
                || activeLiveAlbums != nil || activeLivePlaylists != nil
                || activeInterviews != nil else { continue }
            let songs = activeSongs?.map(\.track) ?? cached?.songs ?? []
            let albums = activeAlbums?.map(\.album) ?? cached.map { slice in slice.albums.map { album in album.summary } } ?? []
            let tracks = searchedLive?.map(\.track) ?? cached?.liveTracks ?? []
            let liveAlbumList = activeLiveAlbums?.map(\.album)
                ?? cached.flatMap { slice in slice.liveAlbums?.map { album in album.summary } } ?? []
            let livePlaylists = activeLivePlaylists?.map(\.playlist) ?? cached?.livePlaylists ?? []
            let interviews = activeInterviews?.map(\.playlist) ?? cached?.interviews ?? []
            guard !songs.isEmpty || !albums.isEmpty || !tracks.isEmpty
                || !liveAlbumList.isEmpty || !livePlaylists.isEmpty || !interviews.isEmpty else { continue }
            func part<T>(_ cards: [T]?, _ id: (T) -> Int) -> String {
                cards.map { $0.map { String(id($0)) }.joined(separator: ",") } ?? "-"
            }
            let signature = [
                part(activeSongs) { $0.track.id },
                part(activeAlbums) { $0.album.id },
                part(searchedLive) { $0.track.id },
                part(activeLiveAlbums) { $0.album.id },
                part(activeLivePlaylists) { $0.playlist.id },
                part(activeInterviews) { $0.playlist.id },
            ].joined(separator: "|")
            guard lastSavedSignatures[cacheKey] != signature else { continue }
            lastSavedSignatures[cacheKey] = signature
            HomeFeatureCache.saveDiscover(
                provider: provider, userID: home.userID,
                songs: songs, albums: albums,
                liveTracks: tracks,
                liveAlbums: liveAlbumList,
                livePlaylists: livePlaylists,
                interviews: interviews)
        }
    }

    // MARK: - Track classification

    /// 聚合层新歌只认 `.newSongs` 槽：每日推荐/推荐歌曲/喜欢歌曲不是新歌，
    /// 不合并兜底；槽为空就返回空，由主动地区新歌接口或隐藏分区处理。
    private static func newSongTracks(in home: AggregateProviderHome) -> [Track] {
        if let content = home.discovery.contents[.newSongs],
           case .songs(let tracks) = content {
            return tracks
        }
        return []
    }

    private static func loadedTracks(in home: AggregateProviderHome) -> [Track] {
        var tracks: [Track] = []
        tracks.append(contentsOf: home.daily)
        tracks.append(contentsOf: home.suggestions.songTracks)
        tracks.append(contentsOf: home.suggestions.likedTracks)
        for (_, content) in home.discovery.contents {
            if case .songs(let rows) = content { tracks.append(contentsOf: rows) }
        }
        return tracks
    }

    static func isConcertTitle(_ title: String) -> Bool {
        title.range(of: #"演唱会|演唱會|现场|現場|\blive\b|unplugged|音乐会|音樂會"#,
                    options: [.regularExpression, .caseInsensitive]) != nil
    }

    static func isConcertRecording(_ track: Track) -> Bool {
        if RecordingTitle(track.name).versions.contains("live") { return true }
        return isConcertTitle("\(track.name) \(track.album.name)")
    }

    /// 只看歌单自身的标题/简介，不靠创建者昵称判定（昵称含「电台」不代表
    /// 这张歌单是访谈/电台内容）。
    static func isInterviewPlaylist(_ playlist: PlaylistSummary) -> Bool {
        let text = [playlist.name, playlist.copywriter ?? ""].joined(separator: " ")
        return text.range(of: #"访谈|訪談|专访|專訪|对谈|對談|对话|對話|播客|电台|電台|访谈录|訪談錄"#,
                          options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func dedupeTracks(_ tracks: [Track], provider: MusicProvider, limit: Int) -> [TrackCard] {
        var seen = Set<Int>()
        var result: [TrackCard] = []
        for track in tracks where seen.insert(track.id).inserted {
            result.append(TrackCard(provider: provider, track: track))
            if result.count >= limit { break }
        }
        return result
    }

    private static func mergeTrackCards(_ first: [TrackCard], _ second: [TrackCard], limit: Int) -> [TrackCard] {
        var seen = Set<Int>()
        var result: [TrackCard] = []
        for card in first + second where seen.insert(card.track.id).inserted {
            result.append(card)
            if result.count >= limit { break }
        }
        return result
    }

    private static func interleaveTrackArrays(_ groups: [[Track]], limit: Int) -> [Track] {
        guard !groups.isEmpty, limit > 0 else { return [] }
        var seen = Set<Int>()
        var result: [Track] = []
        var index = 0
        let maxCount = groups.map(\.count).max() ?? 0
        while result.count < limit && index < maxCount {
            for group in groups where index < group.count {
                let track = group[index]
                if seen.insert(track.id).inserted { result.append(track) }
                if result.count >= limit { break }
            }
            index += 1
        }
        return result
    }

    private static func dedupeAlbums(_ albums: [AlbumSummary], provider: MusicProvider, limit: Int) -> [AlbumCard] {
        var seen = Set<Int>()
        var cards: [AlbumCard] = []
        for album in albums where seen.insert(album.id).inserted {
            cards.append(AlbumCard(provider: provider, album: album))
            if cards.count >= limit { break }
        }
        return cards
    }

    private static func mergeAlbums(_ albums: [AlbumSummary], provider: MusicProvider, limit: Int) -> [AlbumCard] {
        var seen = Set<Int>()
        var cards: [AlbumCard] = []
        for album in albums where seen.insert(album.id).inserted {
            cards.append(AlbumCard(provider: provider, album: album))
            if cards.count >= limit { break }
        }
        return sortedAlbums(cards, limit: limit)
    }

    private static func sortedAlbums(_ cards: [AlbumCard], limit: Int) -> [AlbumCard] {
        let sorted = cards.enumerated().sorted { lhs, rhs in
            if lhs.element.album.publishTime != rhs.element.album.publishTime {
                return lhs.element.album.publishTime > rhs.element.album.publishTime
            }
            return lhs.offset < rhs.offset
        }.map(\.element)
        return Array(sorted.prefix(limit))
    }

    private static func dedupePlaylists(_ playlists: [PlaylistSummary], provider: MusicProvider, limit: Int) -> [PlaylistCard] {
        var seen = Set<Int>()
        var cards: [PlaylistCard] = []
        for playlist in playlists where seen.insert(playlist.id).inserted {
            cards.append(PlaylistCard(provider: provider, playlist: playlist))
            if cards.count >= limit { break }
        }
        return cards
    }

    private static func interleave<T>(_ groups: [[T]], limit: Int) -> [T] {
        guard !groups.isEmpty, limit > 0 else { return [] }
        var result: [T] = []
        var index = 0
        let maxCount = groups.map(\.count).max() ?? 0
        while result.count < limit && index < maxCount {
            for group in groups where index < group.count {
                result.append(group[index])
                if result.count >= limit { break }
            }
            index += 1
        }
        return result
    }
}
