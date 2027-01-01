import Foundation

/// 冷启动首页「专属精选推荐」的磁盘快照：上次成功拿到的每日推荐、专属雷达、
/// 发现页歌单。LibraryPlaylistCache 的做法（启动异步读一次 → 内存字典只读 →
/// 保存串行合并写盘），让首屏先摆出上次真卡片，再让面板刷新原位替换。
///
/// 只缓存展示卡片需要的字段（不缓存搜索结果/播放 URL 等），键为
/// `provider:userID`：账号切换/登出后实时 browsingProviders 的 userID 变化，
/// 旧账号快照不会被用来冒充新账号数据。文件很小（每平台十几首歌 + 十几张歌单）。
struct CachedHomeFeatureSnapshot: Codable {
    struct Radar: Codable {
        let id: Int
        let title: String
        let subtitle: String?
        let coverURL: String?
    }
    /// 「新发现」板块的展示快照：只保存已经从平台接口真实拿到的歌/专辑/现场录音，
    /// 不含任何编造条目、播放 URL 或播放量。AlbumSummary 只实现 Decodable，
    /// 这里保存展示所需的最小字段并在读取时重建同一个 AlbumSummary。
    struct Discover: Codable {
        struct Album: Codable {
            let id: Int
            let name: String
            let picUrl: String?
            let artistName: String
            let publishTime: Int
            let size: Int
            let subType: String?
            let alias: [String]

            init(_ album: AlbumSummary) {
                id = album.id
                name = album.name
                picUrl = album.picUrl
                artistName = album.artistName
                publishTime = album.publishTime
                size = album.size
                subType = album.subType
                alias = album.alias
            }

            var summary: AlbumSummary {
                AlbumSummary(id: id, name: name, picUrl: picUrl, artistName: artistName,
                             publishTime: publishTime, size: size, subType: subType, alias: alias)
            }
        }
        var songs: [Track]
        var albums: [Album]
        var liveTracks: [Track]
        /// 以下为「新发现」主动接口补充字段；Optional 让旧快照解码不丢。
        var liveAlbums: [Album]? = nil
        var livePlaylists: [PlaylistSummary]? = nil
        var interviews: [PlaylistSummary]? = nil
        var savedAt: Date
    }
    var daily: [Track]
    var radars: [Radar]
    /// 歌单 slot 的 rawValue → 该 slot 的歌单（只存非空的 playlist slot）。
    var playlists: [String: [PlaylistSummary]]
    var savedAt: Date
    /// 旧版快照没有这个字段；Optional 让解码自动走 decodeIfPresent，旧缓存不丢。
    var discover: Discover? = nil
    /// 精选「专辑」分区快照（复用 Discover.Album 最小字段）；Optional 兼容旧缓存。
    var albums: [Discover.Album]? = nil

    init(daily: [Track], radars: [Radar], playlists: [String: [PlaylistSummary]],
         savedAt: Date, discover: Discover? = nil, albums: [Discover.Album]? = nil) {
        self.daily = daily
        self.radars = radars
        self.playlists = playlists
        self.savedAt = savedAt
        self.discover = discover
        self.albums = albums
    }

    /// 只保留首屏「专属精选卡」需要的字段，写独立的小文件。
    /// 全量快照里 discover/albums 携带的 Track/Album 数组更大，冷启动时不能
    /// 让首屏卡片等它们一起解码。
    var featuredOnly: CachedHomeFeatureSnapshot {
        CachedHomeFeatureSnapshot(daily: daily, radars: radars, playlists: playlists,
                                  savedAt: savedAt, discover: nil, albums: nil)
    }
}

enum HomeFeatureCache {
    private static let file = CodaPaths.applicationSupport
        .appendingPathComponent("home-feature-cache.json")
    /// 只含专属精选卡字段（daily/radars/playlists）的快速通道，和全量文件同目录。
    /// 旧版本升级后第一次启动没有它，会回退读全量文件并在后台补写。
    private static let featuredFile = CodaPaths.applicationSupport
        .appendingPathComponent("home-featured-cache.json")
    private static let lock = NSLock()
    private static var memory: [String: CachedHomeFeatureSnapshot]?
    private static var preloadStarted = false
    private static var pendingBatch: [String: CachedHomeFeatureSnapshot] = [:]
    private static var flushScheduled = false
    private static let saveQueue = DispatchQueue(label: "wow.caicai.coda.home-feature-cache", qos: .utility)
    private static let preloadQueue = DispatchQueue(label: "wow.caicai.coda.home-feature-cache.preload", qos: .userInitiated)

    private static func key(provider: MusicProvider, userID: String) -> String {
        "\(provider.rawValue):\(userID)"
    }

    private static func elapsedMilliseconds(since began: DispatchTime) -> Int {
        let elapsed = DispatchTime.now().uptimeNanoseconds - began.uptimeNanoseconds
        return Int(elapsed / 1_000_000)
    }

    private static func decodeSnapshots(at url: URL) -> (snapshots: [String: CachedHomeFeatureSnapshot], bytes: Int) {
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe) else { return ([:], 0) }
        let decoded = (try? JSONDecoder().decode([String: CachedHomeFeatureSnapshot].self, from: data)) ?? [:]
        return (decoded, data.count)
    }

    /// 启动异步读盘 + 解码；两段通知首页模型：
    /// 1. 先读 `home-featured-cache.json`（只有专属精选卡字段，体积/解码都远小于全量），
    ///    立即把首屏卡片播种上屏；
    /// 2. 再读全量文件补齐「新发现」/专辑分区，最后才置 `cachePreloadFinished`。
    /// 首帧不得调用同步 Data/JSON 路径；QoS 用 userInitiated，utility 队列在冷启动
    /// 会被插件激活等工作饿死。
    static func preload() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !preloadStarted, memory == nil else { return false }
            preloadStarted = true
            return true
        }
        guard shouldStart else { return }
        let preloadBegan = DispatchTime.now()
        DiagFlags.mark("home.cold.cache.start")
        preloadQueue.async {
            // ── 第一段：专属精选卡快速通道 ──────────────────────────────
            let featuredBegan = DispatchTime.now()
            let featured = decodeSnapshots(at: featuredFile)
            let featuredMs = HomeFeatureCache.elapsedMilliseconds(since: featuredBegan)
            let hasFeaturedSidecar = !featured.snapshots.isEmpty
            if hasFeaturedSidecar {
                lock.withLock {
                    var merged = memory ?? [:]
                    for (cacheKey, value) in featured.snapshots {
                        if let existing = merged[cacheKey], existing.savedAt > value.savedAt { continue }
                        merged[cacheKey] = value
                    }
                    memory = merged
                }
                DiagFlags.mark("home.cold.cache.featured ms=\(featuredMs) bytes=\(featured.bytes) snapshots=\(featured.snapshots.count)")
                // 网络/解码都放到后台队列里提前启动，主线程还在首帧布局时封面已开始解。
                prefetchFeaturedCovers(from: featured.snapshots)
                publishPreload(featuredOnly: true, count: featured.snapshots.count,
                               preloadBegan: preloadBegan, stageMs: featuredMs)
            } else {
                DiagFlags.mark("home.cold.cache.featured miss ms=\(featuredMs) bytes=\(featured.bytes)")
            }

            // ── 第二段：全量快照补齐其余分区 ────────────────────────────
            let fullBegan = DispatchTime.now()
            let full = decodeSnapshots(at: file)
            let fullMs = HomeFeatureCache.elapsedMilliseconds(since: fullBegan)
            if !full.snapshots.isEmpty {
                lock.withLock {
                    var merged = memory ?? [:]
                    for (cacheKey, value) in full.snapshots {
                        if let existing = merged[cacheKey] {
                            let fillsMissing = (existing.discover == nil && value.discover != nil)
                                || (existing.albums == nil && value.albums != nil)
                            if !fillsMissing && value.savedAt < existing.savedAt { continue }
                        }
                        merged[cacheKey] = value
                    }
                    memory = merged
                }
                if !hasFeaturedSidecar {
                    // 没有快速通道文件时，用全量里已解出的精选字段先预热封面。
                    prefetchFeaturedCovers(from: full.snapshots)
                }
                DiagFlags.mark("home.cold.cache.full ms=\(fullMs) bytes=\(full.bytes) snapshots=\(full.snapshots.count)")
            } else {
                lock.withLock { if memory == nil { memory = [:] } }
                DiagFlags.mark("home.cold.cache.full miss ms=\(fullMs) bytes=\(full.bytes)")
            }
            // 旧版本没有 home-featured-cache.json：本次全量解码完成后在后台补写，
            // 下一次冷启动就能走第一段快速通道。
            if !full.snapshots.isEmpty, !hasFeaturedSidecar || full.snapshots.count != featured.snapshots.count {
                writeFeaturedSidecar(full.snapshots)
            }
            publishPreload(featuredOnly: false, count: full.snapshots.count,
                           preloadBegan: preloadBegan, stageMs: fullMs)
        }
    }

    private static func publishPreload(featuredOnly: Bool, count: Int,
                                       preloadBegan: DispatchTime, stageMs: Int) {
        let queuedAt = DispatchTime.now()
        Task { @MainActor in
            let hopMs = HomeFeatureCache.elapsedMilliseconds(since: queuedAt)
            let totalMs = HomeFeatureCache.elapsedMilliseconds(since: preloadBegan)
            DiagFlags.mark("home.cold.cache.mainHop featuredOnly=\(featuredOnly) delay=\(hopMs)ms total=\(totalMs)ms snapshots=\(count)")
            AggregateHomeModel.shared.cachePreloadDidFinish(featuredOnly: featuredOnly)
        }
    }

    /// 在后台队列里把首屏前几张精选封面提前送进 ImageCache（urgent 优先级）。
    /// 这样主线程播种卡片时，ImageCache 内存里大概率已有解码结果；即使没有，
    /// urgent 请求也会排在装饰性封面墙（deferred）前面。
    ///
    /// 先每个账号/平台各取首张每日推荐封面（专属精选卡的第一张），再补雷达/
    /// 歌单封面。旧实现按 savedAt 顺序把某几个平台的 daily/雷达/歌单混着
    /// 取满 4 张，不保证每个平台的首卡封面都进预热队列（日志只对首张
    /// 打点：22:20:17.546 migu 用 35ms 成功，其余封面无单独日志）。
    /// 上限保持 5（与音乐平台数一致），不放大启动网络。
    private static func prefetchFeaturedCovers(from snapshots: [String: CachedHomeFeatureSnapshot]) {
        var urls: [URL] = []
        var seen = Set<String>()
        func append(_ url: URL?) {
            guard let url, urls.count < 5, seen.insert(url.absoluteString).inserted else { return }
            urls.append(url)
        }
        let ordered = snapshots.values.sorted { $0.savedAt > $1.savedAt }
        for snapshot in ordered {
            append(snapshot.daily.first?.album.picUrl?.resizedImageURL(512))
        }
        for snapshot in ordered {
            for radar in snapshot.radars.prefix(2) {
                append(radar.coverURL?.resizedImageURL(512))
            }
            for slot in snapshot.playlists.keys.sorted() {
                append(snapshot.playlists[slot]?.first?.coverURL?.resizedImageURL(512))
            }
            if urls.count >= 5 { break }
        }
        guard !urls.isEmpty else { return }
        Task.detached(priority: .userInitiated) {
            for url in urls {
                let began = DispatchTime.now()
                let image = await ImageCache.shared.image(for: url, priority: .urgent)
                DiagFlags.firstRequest(source: "冷启动精选封面",
                                       detail: "预取成功=\(image != nil) 耗时=\(HomeFeatureCache.elapsedMilliseconds(since: began))ms host=\(url.host ?? "-")")
            }
        }
    }

    private static func writeFeaturedSidecar(_ snapshots: [String: CachedHomeFeatureSnapshot]) {
        let sidecar = snapshots.mapValues { $0.featuredOnly }
        guard let data = try? JSONEncoder().encode(sidecar) else { return }
        try? FileManager.default.createDirectory(
            at: featuredFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: featuredFile, options: .atomic)
    }

    private static func readOnce() -> [String: CachedHomeFeatureSnapshot] {
        if let existing = lock.withLock({ memory }) { return existing }
        let decoded = decodeSnapshots(at: file).snapshots
        return lock.withLock {
            if let existing = memory { return existing }
            memory = decoded
            return decoded
        }
    }

    /// 预加载（磁盘读 + 解码）是否已经有结果；空文件也会把 memory 置为 `[:]`。
    static var isLoaded: Bool { lock.withLock { memory != nil } }

    /// 主线程只读内存；预加载完成前返回 nil（不会阻塞/读盘）。
    static func snapshot(provider: MusicProvider, userID: String) -> CachedHomeFeatureSnapshot? {
        lock.withLock { memory?[key(provider: provider, userID: userID)] }
    }

    /// 内存中已有快照的账号键（用于在实时账号/插件就绪前先把缓存卡片摆出来）。
    static func cachedAccounts() -> [(provider: MusicProvider, userID: String)] {
        let keys: [String] = lock.withLock { memory.map { Array($0.keys) } ?? [] }
        return keys.compactMap { raw in
            guard let separator = raw.firstIndex(of: ":") else { return nil }
            let providerRaw = String(raw[..<separator])
            let userID = String(raw[raw.index(after: separator)...])
            guard let provider = MusicProvider(rawValue: providerRaw), !userID.isEmpty else { return nil }
            return (provider, userID)
        }
    }

    /// 内存中已有「新发现」展示快照的账号键（实时数据就绪前先摆上次真实卡片）。
    static func discoverSlices() -> [(provider: MusicProvider, userID: String, discover: CachedHomeFeatureSnapshot.Discover)] {
        let entries: [(String, CachedHomeFeatureSnapshot)] = lock.withLock {
            (memory ?? [:]).map { ($0.key, $0.value) }
        }
        return entries.compactMap { raw, snapshot in
            guard let separator = raw.firstIndex(of: ":") else { return nil }
            let providerRaw = String(raw[..<separator])
            let userID = String(raw[raw.index(after: separator)...])
            guard let provider = MusicProvider(rawValue: providerRaw), !userID.isEmpty,
                  let discover = snapshot.discover else { return nil }
            return (provider, userID, discover)
        }
    }

    static func save(provider: MusicProvider, userID: String, daily: [Track],
                     radars: [CachedHomeFeatureSnapshot.Radar],
                     playlists: [String: [PlaylistSummary]],
                     albums: [CachedHomeFeatureSnapshot.Discover.Album]? = nil) {
        guard !daily.isEmpty || !radars.isEmpty || !playlists.isEmpty
                || albums?.isEmpty == false else { return }
        let cacheKey = key(provider: provider, userID: userID)
        // 首页快照和「新发现」快照共用同一个文件与账号键；写回首页字段时
        // 必须保留仍在 pending 或内存里的 discover，避免后写的一方抹掉对方。
        // 读 existing、组装、写入 pending 必须在同一次持锁内完成：分开持锁时
        // saveDiscover 可能在中间插入，随后这里用读到的旧 discover 覆盖掉它。
        lock.lock()
        let existingDiscover = pendingBatch[cacheKey]?.discover ?? memory?[cacheKey]?.discover
        let existingAlbums = pendingBatch[cacheKey]?.albums ?? memory?[cacheKey]?.albums
        let snapshot = CachedHomeFeatureSnapshot(
            daily: Array(daily.prefix(15)),
            radars: Array(radars.prefix(12)),
            playlists: playlists.mapValues { Array($0.prefix(15)) },
            savedAt: Date(),
            discover: existingDiscover,
            albums: albums ?? existingAlbums)
        pendingBatch[cacheKey] = snapshot
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        saveQueue.asyncAfter(deadline: .now() + 0.25) { flushPending() }
    }

    /// 「新发现」成功拿到真实数据后，沿用同一个异步节流写盘队列保存展示快照。
    static func saveDiscover(provider: MusicProvider, userID: String,
                             songs: [Track], albums: [AlbumSummary], liveTracks: [Track],
                             liveAlbums: [AlbumSummary] = [], livePlaylists: [PlaylistSummary] = [],
                             interviews: [PlaylistSummary] = []) {
        guard !songs.isEmpty || !albums.isEmpty || !liveTracks.isEmpty
                || !liveAlbums.isEmpty || !livePlaylists.isEmpty || !interviews.isEmpty else { return }
        // discover 只做冷启动首屏垫底，上限砍小：每类十来张足够首屏横滑，
        // 其余靠主动接口补齐，不把整页加载更多结果都塞进磁盘快照。
        let discover = CachedHomeFeatureSnapshot.Discover(
            songs: Array(songs.prefix(12)),
            albums: Array(albums.prefix(12).map { CachedHomeFeatureSnapshot.Discover.Album($0) }),
            liveTracks: Array(liveTracks.prefix(10)),
            liveAlbums: Array(liveAlbums.prefix(8).map { CachedHomeFeatureSnapshot.Discover.Album($0) }),
            livePlaylists: Array(livePlaylists.prefix(8)),
            interviews: Array(interviews.prefix(8)),
            savedAt: Date())
        let cacheKey = key(provider: provider, userID: userID)
        lock.lock()
        let existing = pendingBatch[cacheKey] ?? memory?[cacheKey]
        let snapshot = CachedHomeFeatureSnapshot(
            daily: existing?.daily ?? [],
            radars: existing?.radars ?? [],
            playlists: existing?.playlists ?? [:],
            savedAt: Date(),
            discover: discover,
            albums: existing?.albums)
        pendingBatch[cacheKey] = snapshot
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        saveQueue.asyncAfter(deadline: .now() + 0.25) { flushPending() }
    }

    private static func flushPending() {
        let batch = lock.withLock { () -> [String: CachedHomeFeatureSnapshot] in
            let current = pendingBatch
            pendingBatch.removeAll(keepingCapacity: true)
            flushScheduled = false
            return current
        }
        guard !batch.isEmpty else { return }
        var all = readOnce()
        for (cacheKey, value) in batch { all[cacheKey] = value }
        // 只保留最近 16 个账号/平台快照，防止长期多账号切换让文件无限增长。
        if all.count > 16 {
            let keep = all.sorted { $0.value.savedAt > $1.value.savedAt }.prefix(16)
            all = Dictionary(uniqueKeysWithValues: keep.map { ($0.key, $0.value) })
        }
        // flush 期间可能有更新的 save 落进 pendingBatch：内存里叠上 pending，
        // 避免 snapshot() 读到被这次 flush 回退的旧值（磁盘仍写本批，pending
        // 由下一轮 flush 落盘）。
        lock.withLock {
            var merged = all
            for (cacheKey, value) in pendingBatch { merged[cacheKey] = value }
            memory = merged
        }
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        if let data = try? JSONEncoder().encode(all) {
            try? data.write(to: file, options: .atomic)
        }
        if let featuredData = try? JSONEncoder().encode(all.mapValues { $0.featuredOnly }) {
            try? featuredData.write(to: featuredFile, options: .atomic)
        }
        let needsAnother: Bool = lock.withLock {
            guard !pendingBatch.isEmpty, !flushScheduled else { return false }
            flushScheduled = true
            return true
        }
        if needsAnother {
            saveQueue.asyncAfter(deadline: .now() + 0.2) { flushPending() }
        }
    }
}
