import Foundation
import Combine

@MainActor
final class HomeDiscoveryModel: ObservableObject {
    static let shared = HomeDiscoveryModel()
    typealias Content = HomeDiscoveryContent
    typealias Slot = HomeDiscoverySlot

    @Published private(set) var contents: [Slot: Content] = [:]
    @Published private(set) var failedSlots: Set<Slot> = []
    @Published private(set) var isLoading = false
    @Published private(set) var loadingSlots = Set(MusicProvider.allCases.flatMap(\.homeDiscoverySlots))
    /// 冷启动缓存播种：账号绑定首次建立时 `contents` 会被清空重填，
    /// 这里保留播种内容，避免清空刚显示的上一轮卡片。
    private var seededContents: [Slot: Content] = [:]
    /// 首页模型在内容变化时用于尽早刷新「专属精选推荐」卡片（不等 600ms 节流）。
    var onContentsChanged: (() -> Void)?
    private var authentication: String?
    private var request: UUID?
    private var fetchedAt: Date?
    private let fetchHome: (Bool) async throws -> [Slot: Content]
    private let fetchPlaylists: (Bool) async throws -> [PlaylistSummary]
    private let availableSlots: () -> [Slot]
    private let fetchSongs: (Int) async throws -> [Track]

    init(fetchHome: @escaping (Bool) async throws -> [Slot: Content] = { try await MusicLibrary.homeDiscovery(refresh: $0) },
         fetchPlaylists: @escaping (Bool) async throws -> [PlaylistSummary] = { loggedIn in
             async let general = MusicLibrary.personalizedPlaylists(limit: 30)
             let daily = loggedIn ? try? await MusicLibrary.recommendResource() : nil
             let common = try? await general
             guard daily != nil || common != nil else { throw URLError(.cannotLoadFromNetwork) }
             var seen = Set<Int>()
             return ((daily ?? []) + (common ?? [])).filter { seen.insert($0.id).inserted }
         },
         fetchSongs: @escaping (Int) async throws -> [Track] = { try await MusicLibrary.homeTopSongs(areaID: $0) },
         availableSlots: @escaping () -> [Slot] = { MusicProviderContext.shared.current.homeDiscoverySlots }) {
        self.fetchHome = fetchHome
        self.fetchPlaylists = fetchPlaylists
        self.fetchSongs = fetchSongs
        self.availableSlots = availableSlots
    }

    /// 冷启动先摆缓存：只填充仍然为空的 playlist slot，不标记 fresh、
    /// 不改 loadingSlots，随后的网络 load 会照常请求并原位替换。
    @discardableResult
    func seedCachedPlaylists(_ cached: [Slot: [PlaylistSummary]]) -> Bool {
        var changed = false
        for (slot, items) in cached where !items.isEmpty {
            let content = Content.playlists(Array(items.prefix(15)))
            if seededContents[slot] == nil { seededContents[slot] = content }
            if contents[slot] == nil {
                contents[slot] = content
                changed = true
            }
        }
        if changed { onContentsChanged?() }
        return changed
    }

    func load(loggedIn: Bool, force: Bool = false, now: Date = Date()) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            // 保留冷启动播种的上一轮快照，网络返回后再逐 slot 替换。
            contents = seededContents; failedSlots = []; fetchedAt = nil; request = nil
        }
        if !force {
            guard request == nil else { return }
            if failedSlots.isEmpty, let fetchedAt, now.timeIntervalSince(fetchedAt) >= 0,
               now.timeIntervalSince(fetchedAt) < 900 { return }
        }
        let token = UUID()
        request = token
        isLoading = true
        loadingSlots = Set(availableSlots())
        failedSlots = []
        defer {
            if request == token { request = nil; isLoading = false; loadingSlots = [] }
        }
        let slots = availableSlots()
        let server = (try? await fetchHome(force)) ?? [:]
        guard !Task.isCancelled, request == token, binding == MusicProviderContext.shared.authenticationKey else { return }
        // Make server modules visible before any slower fallback completes.
        var merged = contents
        var stillLoading = loadingSlots
        for slot in slots {
            if let fresh = server[slot] {
                merged[slot] = fresh.firstBatch
                stillLoading.remove(slot)
            }
        }
        contents = merged
        loadingSlots = stillLoading
        onContentsChanged?()
        let provider = MusicProviderContext.shared.current
        // Fallback slots one at a time: parallel fallbacks (regional
        // alone fanned out to four requests) stacked their replies'
        // conversion/registration on the main actor in one burst.
        var failures = Set<Slot>()
        // 专属精选只依赖 playlists slot：fallback 时它排第一，不等
        // trending/regional 等歌曲模块串行跑完（每块还有 150ms 让位）。
        let fallbackOrder = slots.filter { $0 == .playlists } + slots.filter { $0 != .playlists }
        for slot in fallbackOrder where server[slot] == nil {
            guard !Task.isCancelled, request == token,
                  binding == MusicProviderContext.shared.authenticationKey else { return }
            let content: Content?
            switch slot {
            case .playlists: content = await fallbackPlaylists(needed: true, loggedIn: loggedIn)
            case .trending: content = await fallbackSongs(needed: true)
            case .regional: content = await fallbackRegional(needed: true)
            default:
                // A platform that lists its blocks per account left this one out: it is empty.
                if let block = provider.homeFeedBlock(slot), block.isOptional {
                    content = block.layout == .songs ? .songs([]) : .playlists([])
                } else {
                    content = nil
                }
            }
            if let content {
                contents[slot] = content.firstBatch
                onContentsChanged?()
            } else { failures.insert(slot) }
            loadingSlots.remove(slot)
            // Yield between modules so touches/scrolling interleave.
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard !Task.isCancelled, request == token,
              binding == MusicProviderContext.shared.authenticationKey else { return }
        failedSlots = failures
        guard !Task.isCancelled, request == token, binding == MusicProviderContext.shared.authenticationKey else { return }
        // 下一轮账号绑定变化时保留的是最近一次成功内容，而不是启动时的旧快照。
        seededContents = contents
        fetchedAt = now
    }

    private func fallbackPlaylists(needed: Bool, loggedIn: Bool) async -> Content? {
        guard needed else { return nil }
        guard let playlists = try? await fetchPlaylists(loggedIn) else { return nil }
        return .playlists(Array(playlists.prefix(15)))
    }

    private func fallbackSongs(needed: Bool) async -> Content? {
        guard needed else { return nil }
        guard let songs = try? await fetchSongs(0) else { return nil }
        return .songs(Self.mergeSongs([songs], limit: 60))
    }

    private func fallbackRegional(needed: Bool) async -> Content? {
        guard needed else { return nil }
        let fetch = fetchSongs
        var batches: [Int: [Track]] = [:]
        for (index, area) in [7, 96, 8, 16].enumerated() {
            if Task.isCancelled { break }
            if let songs = try? await fetch(area) { batches[index] = songs }
        }
        guard !batches.isEmpty else { return nil }
        return .songs(Self.mergeSongs((0..<4).compactMap { batches[$0] }, limit: 60))
    }

    /// Interleave regions so a full first page represents every available region.
    static func mergeSongs(_ groups: [[Track]], limit: Int) -> [Track] {
        HomeSongSuggestionSelection.select(groups, excluding: [], limit: limit)
    }
}

extension HomeDiscoveryContent {
    /// 首批上限：每模块先发布前 24 个歌单 / 30 首歌，渲染与转换
    /// 不被整包拖住；更多内容进对应分区页按需加载。
    var firstBatch: HomeDiscoveryContent {
        switch self {
        case .playlists(let values): return .playlists(Array(values.prefix(15)))
        case .songs(let values): return .songs(Array(values.prefix(15)))
        }
    }
}
