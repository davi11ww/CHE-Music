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

    func load(loggedIn: Bool, force: Bool = false, now: Date = Date()) async {
        let binding = MusicProviderContext.shared.authenticationKey
        if binding != authentication {
            authentication = binding
            contents = [:]; failedSlots = []; fetchedAt = nil; request = nil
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
        let provider = MusicProviderContext.shared.current
        // Fallback slots one at a time: parallel fallbacks (regional
        // alone fanned out to four requests) stacked their replies'
        // conversion/registration on the main actor in one burst.
        var failures = Set<Slot>()
        for slot in slots where server[slot] == nil {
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
            if let content { contents[slot] = content.firstBatch }
            else { failures.insert(slot) }
            loadingSlots.remove(slot)
            // Yield between modules so touches/scrolling interleave.
            try? await Task.sleep(for: .milliseconds(150))
        }
        guard !Task.isCancelled, request == token,
              binding == MusicProviderContext.shared.authenticationKey else { return }
        failedSlots = failures
        guard !Task.isCancelled, request == token, binding == MusicProviderContext.shared.authenticationKey else { return }
        fetchedAt = now
    }

    private func fallbackPlaylists(needed: Bool, loggedIn: Bool) async -> Content? {
        guard needed else { return nil }
        guard let playlists = try? await fetchPlaylists(loggedIn) else { return nil }
        return .playlists(Array(playlists.prefix(24)))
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
        case .playlists(let values): return .playlists(Array(values.prefix(24)))
        case .songs(let values): return .songs(Array(values.prefix(30)))
        }
    }
}
