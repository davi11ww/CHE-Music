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
}

enum HomeFeatureCache {
    private static let file = CodaPaths.applicationSupport
        .appendingPathComponent("home-feature-cache.json")
    private static let lock = NSLock()
    private static var memory: [String: CachedHomeFeatureSnapshot]?
    private static var preloadStarted = false
    private static var pendingBatch: [String: CachedHomeFeatureSnapshot] = [:]
    private static var flushScheduled = false
    private static let saveQueue = DispatchQueue(label: "wow.caicai.coda.home-feature-cache", qos: .utility)

    private static func key(provider: MusicProvider, userID: String) -> String {
        "\(provider.rawValue):\(userID)"
    }

    /// 冷启动同步读盘（首帧渲染用）：快照文件有界（≤16 个账号、每账号
    /// daily 15 + 雷达 12 + 每 slot 歌单 15），正常只有几十到几百 KB，
    /// 一次读 + 解码在主线程是毫秒级。旧路径只在 utility 队列异步预加载，
    /// 冷启动与插件激活/账号恢复抢调度，首帧 `snapshot()` 恒为 nil，
    /// 首页先画「无内容」/占位卡，等异步回调才把真卡片补上——这就是
    /// 「专属精选冷启动慢」的第一段。文件异常膨胀（>1.5MB）时不阻塞
    /// 首帧，退回异步预加载。只读一次，之后全走内存。
    @discardableResult
    static func loadSynchronouslyIfNeeded() -> Int {
        if let existing = lock.withLock({ memory }) { return existing.count }
        let attributes = try? FileManager.default.attributesOfItem(atPath: file.path)
        let size = (attributes?[.size] as? NSNumber)?.intValue ?? 0
        guard size <= 1_500_000 else {
            preload()
            return 0
        }
        lock.withLock { preloadStarted = true }
        let loaded = readOnce()
        DiagFlags.mark("home.cache.syncLoad snapshots=\(loaded.count) bytes=\(size)")
        return loaded.count
    }

    /// 启动异步读盘 + 解码；完成后在主线程通知首页模型把快照播种进已有/新建的
    /// 平台 home。同步首帧路径已读过时直接返回。QoS 用 userInitiated：
    /// utility 队列在冷启动会被插件激活等工作饿死，快照迟迟不上屏。
    static func preload() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !preloadStarted, memory == nil else { return false }
            preloadStarted = true
            return true
        }
        guard shouldStart else { return }
        DispatchQueue.global(qos: .userInitiated).async {
            let loaded = readOnce()
            let count = loaded.count
            Task { @MainActor in
                DiagFlags.mark("home.cache.preload snapshots=\(count)")
                AggregateHomeModel.shared.cachePreloadDidFinish()
            }
        }
    }

    private static func readOnce() -> [String: CachedHomeFeatureSnapshot] {
        if let existing = lock.withLock({ memory }) { return existing }
        let decoded = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode([String: CachedHomeFeatureSnapshot].self, from: $0)
        } ?? [:]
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
