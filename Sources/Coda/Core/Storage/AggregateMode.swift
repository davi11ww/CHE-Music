import Combine
import Foundation

/// Uses every enabled account at once, in the user's platform order. The first
/// enabled account backs the app's default request context; every page shows
/// all platforms, so no account is singled out to the user.
@MainActor
final class AggregateMode: ObservableObject {
    static let shared = AggregateMode()

    struct Library {
        let userID: String
        var playlists: [PlaylistSummary] = []
        var likedIDs: Set<Int> = []
        var error: String?
    }

    /// Platforms whose accounts are signed in but switched off.
    @Published private(set) var disabledProviders: Set<MusicProvider>
    /// Platforms switched on without an account: browsed as a guest.
    @Published private(set) var guestProviders: Set<MusicProvider>
    /// Libraries of the platforms other than the active one, which `AccountStore` owns.
    @Published private(set) var libraries: [MusicProvider: Library] = [:]
    @Published private(set) var loadingProviders: Set<MusicProvider> = []
    /// Every platform, in the order chosen in account management. It ranks the
    /// platforms for playback, home shelves, the library and search results.
    @Published private(set) var order: [MusicProvider]
    private var gates: [MusicProvider: PanelRefreshGate] = [:]
    private var refreshTask: Task<Void, Never>?
    private var refreshTaskIsForce = false
    private var refreshGeneration = 0
    private var pendingLikes: Set<Int> = []
    private var account: AccountStore { .shared }
    private var manager: MusicAccountManager { .shared }

    private static let disabledKey = "music.aggregate.disabledProviders"
    private static let orderKey = "music.aggregate.providerOrder"
    private static let guestKey = "music.aggregate.guestProviders"
    private let defaults = UserDefaults.standard

    private init() {
        disabledProviders = Set((defaults.stringArray(forKey: Self.disabledKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        guestProviders = Set((defaults.stringArray(forKey: Self.guestKey) ?? []).compactMap(MusicProvider.init(rawValue:)))
        order = Self.normalized(defaults.stringArray(forKey: Self.orderKey) ?? [])
        registryObserver = NotificationCenter.default.addObserver(forName: PlatformRegistry.didChange, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                let shared = AggregateMode.shared
                let next = Self.normalized(shared.defaults.stringArray(forKey: Self.orderKey) ?? shared.order.map(\.rawValue))
                if next != shared.order { shared.order = next }
            }
        }
    }

    private var registryObserver: NSObjectProtocol?

    /// Saved order first; platforms added later go to the end. Platforms no
    /// plugin serves now are left out (their place is kept in the saved order).
    nonisolated static func normalized(_ saved: [String]) -> [MusicProvider] {
        var result: [MusicProvider] = []
        for provider in saved.compactMap(MusicProvider.init(rawValue:)) where !result.contains(provider) && provider.isAvailable {
            result.append(provider)
        }
        return result + MusicProvider.allCases.filter { !result.contains($0) }
    }

    /// Moves platforms in the order, as List's onMove reports it.
    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        var next = order
        let moving = source.sorted().map { next[$0] }
        for index in source.sorted(by: >) { next.remove(at: index) }
        let target = destination - source.filter { $0 < destination }.count
        next.insert(contentsOf: moving, at: min(max(target, 0), next.count))
        setOrder(next)
        Task { await adoptBase() }
    }

    /// Saves a new order. The default request context follows it on the next
    /// `adoptBase()`, so a drag does not switch sessions at every step.
    func setOrder(_ providers: [MusicProvider]) {
        let next = Self.normalized(providers.map(\.rawValue))
        guard next != order else { return }
        order = next
        // Platforms not served now keep their saved place at the end.
        let absent = (defaults.stringArray(forKey: Self.orderKey) ?? []).filter { raw in !next.contains { $0.rawValue == raw } }
        defaults.set(next.map(\.rawValue) + absent, forKey: Self.orderKey)
        account.objectWillChange.send()
    }

    /// Sorts platforms by the user's order.
    func sorted(_ providers: some Sequence<MusicProvider>) -> [MusicProvider] {
        let set = Set(providers)
        return order.filter(set.contains)
    }

    /// Signed-in and enabled platforms, in the user's order.
    var providers: [MusicProvider] {
        order.filter { isEnabled($0) && userID(of: $0) != nil }
    }

    /// 资料库首屏分组列表：不等插件错峰激活就先把基准平台与所有已启用、
    /// 有保存账号的平台摆出来（先摆本地歌单缓存，实时数据到后原地替换）。
    /// 避免真机进音乐库前 4~20s 只看到部分平台或空列表。
    var libraryDisplayProviders: [MusicProvider] {
        var result: [MusicProvider] = []
        var seen = Set<MusicProvider>()
        func append(_ provider: MusicProvider) {
            guard !seen.contains(provider) else { return }
            seen.insert(provider)
            result.append(provider)
        }
        if account.isLoggedIn { append(account.provider) }
        for provider in order {
            if isEnabled(provider),
               MusicAccountManager.shared.accounts.contains(where: { $0.provider == provider }) {
                append(provider)
            }
        }
        for provider in providers { append(provider) }
        return result
    }

    /// 缓存读取用的账号 ID：插件尚未激活时 `liveUserID` 可能为空，
    /// 退回该平台的最后保存账号 ID 以便命中本地歌单缓存键。
    func cacheUserID(of provider: MusicProvider) -> String? {
        if let live = userID(of: provider), !live.isEmpty { return live }
        if provider == account.provider { return account.isLoggedIn ? account.displayUserID : nil }
        return MusicAccountManager.shared.accounts.last(where: { $0.provider == provider })?.userID
    }

    /// 进音乐库时主动重试一次缓存播种（磁盘缓存晚于首次 seed 完成时立即补齐）。
    func refreshCachedSeed() {
        seedCachedLibraries()
    }

    /// 首页专属精选缓存可用的账号（按平台顺序）：实时登录优先，插件/账号
    /// 尚未恢复时退回已保存账号，用于冷启动先摆上一轮缓存卡片。游客平台
    /// 不借用同平台另一个已保存账号的缓存。
    ///
    /// 冷启动根因（22:20:17 日志）：`MusicProvider.allCases` 取自动态
    /// `PlatformRegistry.providers`，插件未注册时为空；`order` 在 init 时按
    /// `normalized` 过滤后也是空数组，旧实现 `for provider in order` 于是
    /// 直接返回 0 个账号，即使缓存已在 +13ms 解出 5 条快照也播种不了。
    /// 快照键本身就是 `provider:userID`，用户已保存账号在音乐账号管理器
    /// （钥匙串）里；这里不再等插件注册，直接用保存账号拼出候选，实时
    /// 账号到位后仍优先 live ID。未保存过账号的平台/游客不会凭缓存冒充。
    func homeCacheAccounts() -> [(provider: MusicProvider, userID: String)] {
        let savedAccounts = manager.accounts
        // 平台顺序：先当前实时 order，再用户上次保存的顺序（即使插件尚未
        // 注册也能保持卡片排序不跳），最后补保存账号里出现的平台。
        var providers: [MusicProvider] = []
        func appendProvider(_ provider: MusicProvider) {
            guard !providers.contains(provider) else { return }
            providers.append(provider)
        }
        order.forEach(appendProvider)
        (defaults.stringArray(forKey: Self.orderKey) ?? [])
            .compactMap(MusicProvider.init(rawValue:))
            .forEach(appendProvider)
        savedAccounts.forEach { appendProvider($0.provider) }

        var result: [(provider: MusicProvider, userID: String)] = []
        var seen = Set<String>()
        for provider in providers where isEnabled(provider) {
            let userID: String?
            if let live = self.userID(of: provider), !live.isEmpty {
                userID = live
            } else if provider == account.provider, account.isLoggedIn {
                userID = account.displayUserID
            } else if !guestProviders.contains(provider) {
                userID = savedAccounts.last(where: { $0.provider == provider && !$0.userID.isEmpty })?.userID
            } else {
                userID = nil
            }
            guard let userID, !userID.isEmpty else { continue }
            let cacheKey = "\(provider.rawValue):\(userID)"
            guard seen.insert(cacheKey).inserted else { continue }
            result.append((provider, userID))
        }
        return result
    }

    /// Enabled platforms whose recommendations and charts are aggregated:
    /// the signed-in ones plus those switched on as a guest.
    var browsingProviders: [MusicProvider] {
        order.filter { isEnabled($0) && (userID(of: $0) != nil || guestProviders.contains($0)) }
    }

    /// Search needs no account: every platform, in the user's order.
    var searchProviders: [MusicProvider] { order }

    /// Whether a platform is browsed without signing in.
    func isGuest(_ provider: MusicProvider) -> Bool { userID(of: provider) == nil }

    /// Whether any signed-in, enabled platform has a music cloud drive.
    var hasCloud: Bool { providers.contains { $0.supports(.cloud) } }

    /// The account each platform is used with.
    func account(of provider: MusicProvider) -> MusicAccount? {
        guard let userID = userID(of: provider) else { return nil }
        return manager.accounts.first { $0.provider == provider && $0.userID == userID }
    }

    func userID(of provider: MusicProvider) -> String? {
        if provider == account.provider { return account.isLoggedIn ? account.displayUserID : nil }
        guard let live = manager.liveUserID(of: provider),
              manager.accounts.contains(where: { $0.provider == provider && $0.userID == live }) else { return nil }
        return live
    }

    // MARK: - Enabling

    func isEnabled(_ provider: MusicProvider) -> Bool { !disabledProviders.contains(provider) }

    /// Whether any account is signed in and enabled.
    var hasLibrary: Bool { !providers.isEmpty }

    /// Whether this account's playlists and recommendations are shown.
    func isUsing(_ item: MusicAccount) -> Bool {
        isEnabled(item.provider) && (manager.currentID == item.id || manager.liveUserID(of: item.provider) == item.userID)
    }

    /// A platform uses one account at a time: enabling a second one replaces the first.
    func toggle(_ item: MusicAccount) async throws {
        if isUsing(item) {
            setEnabled(false, provider: item.provider)
            await adoptBase()
        } else {
            // 懒加载下该平台插件可能未激活，先按需激活再恢复会话。
            await PluginManager.shared.activate(provider: item.provider, reason: "启用账号")
            if item.provider == account.provider {
                try await manager.makeBase(item)
            } else {
                try manager.useSession(of: item)
            }
            setEnabled(true, provider: item.provider)
            await adoptBase()
            await refresh(force: true)
        }
        account.objectWillChange.send()
    }

    /// Whether a platform without an account is switched on.
    func isUsingGuest(_ provider: MusicProvider) -> Bool { isEnabled(provider) && guestProviders.contains(provider) }

    /// Switches a platform without an account on or off; its content is browsed as a guest.
    func toggleGuest(_ provider: MusicProvider) {
        let enable = !isUsingGuest(provider)
        if enable { guestProviders.insert(provider) } else { guestProviders.remove(provider) }
        defaults.set(guestProviders.map(\.rawValue).sorted(), forKey: Self.guestKey)
        if enable { setEnabled(true, provider: provider) }
        account.objectWillChange.send()
    }

    func setEnabled(_ enabled: Bool, provider: MusicProvider) {
        guard enabled != isEnabled(provider) else { return }
        if enabled { disabledProviders.remove(provider) } else { disabledProviders.insert(provider) }
        defaults.set(disabledProviders.map(\.rawValue).sorted(), forKey: Self.disabledKey)
        gates[provider]?.invalidate()
        if !enabled {
            libraries[provider] = nil
            loadingProviders.remove(provider)
        }
        account.objectWillChange.send()
    }

    // MARK: - Default request context

    /// Keeps the app's default request context on the first enabled account in
    /// the user's order. True when another account was adopted.
    @discardableResult
    func adoptBase() async -> Bool {
        guard !manager.isSwitching else { return false }
        let saved = Set(manager.accounts.map(\.provider))
        let candidates = order.filter {
            isEnabled($0) && (saved.contains($0) || ($0 == account.provider && account.hasAuthCookie))
        }
        guard let target = Self.base(order: order, candidates: candidates) else { return false }
        guard target != account.provider || !account.hasAuthCookie else { return false }
        let owned = manager.accounts.filter { $0.provider == target }
        let live = manager.liveUserID(of: target)
        guard let item = owned.first(where: { $0.userID == live }) ?? owned.last else { return false }
        do { try await manager.makeBase(item) } catch { return false }
        return true
    }

    nonisolated static func base(order: [MusicProvider], candidates: [MusicProvider]) -> MusicProvider? {
        order.first(where: candidates.contains)
    }

    // MARK: - Library

    func invalidate() { gates.values.forEach { $0.invalidate() } }

    /// Whether a platform's playlists are still on their way, the base
    /// platform included (its load lives on `AccountStore`).
    func isLoadingLibrary(_ provider: MusicProvider) -> Bool {
        provider == account.provider ? account.isRefreshingLibrary
                                     : loadingProviders.contains(provider)
    }

    /// Loads the other platforms a few at a time; a slow one never holds
    /// back the rest. Plugin platforms run their JavaScript on the main
    /// actor, so firing all eight at once saturates the main thread and
    /// the whole page freezes while they answer.
    /// Coalesced like the home load: plain joins in-flight, force
    /// joins an in-flight force and cancels a plain one.
    /// 进音乐库时把首批截断的歌单从缓存展开为全量（无网络请求）。
    func expandLibraries() {
        // One assignment, one publish: per-provider assignments
        // invalidated every observing tab once per platform.
        var next = libraries
        var changed = false
        for (provider, library) in libraries {
            let full = LibraryPlaylistCache.playlists(provider: provider, userID: library.userID)
            guard full.count > library.playlists.count else { continue }
            var expanded = library
            expanded.playlists = provider == .netease ? full
                : full.map(PlatformCatalogStore.shared.applyingLikedCover)
            next[provider] = expanded
            changed = true
        }
        if changed { libraries = next }
    }

    /// 缓存先行：进音乐库立刻把各平台上次的歌单摆出来（无请求），
    /// 网络随后逐个刷新替换，不等激活/加载才有内容。
    func seedCachedLibraries() {
        var next = libraries
        var changed = false
        for provider in libraryDisplayProviders where provider != account.provider {
            guard let userID = cacheUserID(of: provider) else { continue }
            guard next[provider]?.userID != userID || next[provider]?.playlists.isEmpty == true else { continue }
            let cached = Array(LibraryPlaylistCache.playlists(provider: provider, userID: userID).prefix(60))
            guard !cached.isEmpty else { continue }
            var library = next[provider] ?? Library(userID: userID)
            library.playlists = provider == .netease ? cached
                : cached.map(PlatformCatalogStore.shared.applyingLikedCover)
            next[provider] = library
            changed = true
        }
        if changed { libraries = next }
    }

    /// 只加载一个平台的歌单/喜欢：平台错峰到达时渐进补齐用。
    func refreshOne(_ provider: MusicProvider, force: Bool = false) async {
        guard provider != account.provider, isEnabled(provider), userID(of: provider) != nil else { return }
        DiagFlags.mark("聚合音乐库单平台加载 \(provider.rawValue) force=\(force)")
        await load(provider, force: force)
    }

    func refresh(force: Bool = false) async {
        // 手动刷新是明确需要其他平台的信号：把错峰排程提前（仍逐个）。
        if force {
            PluginManager.shared.kickStaggeredActivation(reason: "手动刷新", initialDelay: 1, interval: 4)
        }
        if let refreshTask {
            if !force || refreshTaskIsForce { await refreshTask.value; return }
            refreshTask.cancel()
            await refreshTask.value
        }
        refreshGeneration += 1
        let generation = refreshGeneration
        let task = Task { await performRefresh(force: force) }
        refreshTask = task
        refreshTaskIsForce = force
        await task.value
        if refreshGeneration == generation { refreshTask = nil; refreshTaskIsForce = false }
    }

    private func performRefresh(force: Bool) async {
        manager.restoreInactiveSessions()
        let active = providers.filter { $0 != account.provider }
        DiagFlags.mark("聚合音乐库加载 平台=\(active.map(\.rawValue)) force=\(force)")
        for provider in libraries.keys where !active.contains(provider) { libraries[provider] = nil }
        // Sliding window of three; a slow platform never holds back
        // the ones behind it.
        await withTaskGroup(of: Void.self) { group in
            var index = 0
            while index < min(2, active.count) {
                let provider = active[index]; index += 1
                group.addTask {
                    await PlatformTimeout.run(seconds: 25, label: "\(provider.rawValue) 音乐库") {
                        await self.load(provider, force: force)
                    }
                }
            }
            while await group.next() != nil {
                guard index < active.count, !Task.isCancelled else { continue }
                let provider = active[index]; index += 1
                group.addTask {
                    await PlatformTimeout.run(seconds: 25, label: "\(provider.rawValue) 音乐库") {
                        await self.load(provider, force: force)
                    }
                }
            }
        }
    }

    /// 全局加载预算（1 平台+冷却）：与首页/收藏/到达补齐共用一道闸。
    /// 失败且仍无歌单时隔 2 秒重试一次（force 绕过失败 TTL），
    /// 慢/挂平台不至于整页缺席到下次手动刷新。
    private func load(_ provider: MusicProvider, force: Bool) async {
        await PlatformLoadGate.shared.withSlot(timeout: 22, label: "音乐库:\(provider.rawValue)") {
            guard !Task.isCancelled else { return }
            await self.loadUngated(provider, force: force)
        }
        guard provider.isAvailable, libraries[provider]?.playlists.isEmpty != false,
              libraries[provider]?.error != nil, !Task.isCancelled else { return }
        try? await Task.sleep(for: .seconds(2))
        guard !Task.isCancelled else { return }
        DiagFlags.mark("\(provider.rawValue) 音乐库失败重试")
        await PlatformLoadGate.shared.withSlot(timeout: 22, label: "音乐库重试:\(provider.rawValue)") {
            guard !Task.isCancelled else { return }
            await self.loadUngated(provider, force: true)
        }
    }

    private func loadUngated(_ provider: MusicProvider, force: Bool) async {
        guard let userID = userID(of: provider) else { return }
        // 插件还没激活：只摆缓存，不发请求、不吃刷新闸门、不记失败
        // （否则失败 TTL 会把激活后的到达补齐也挡住，歌单出不来）。
        guard provider.isAvailable else {
            seedCachedLibraries()
            return
        }
        if libraries[provider]?.userID != userID {
            // Cache first: last session's playlists show at once instead
            // of 「0 个歌单」 while the platform answers.
            var library = Library(userID: userID)
            library.playlists = Array(LibraryPlaylistCache.playlists(provider: provider, userID: userID).prefix(60))
            libraries[provider] = library
        }
        let gate = gates[provider] ?? PanelRefreshGate()
        gates[provider] = gate
        guard let ticket = gate.begin(key: "\(userID):\(MusicProviderContext.shared.ticket)", lifetime: 300, force: force) else { return }
        loadingProviders.insert(provider)
        var success = false
        defer {
            if gate.isCurrent(ticket) { loadingProviders.remove(provider) }
            gate.finish(ticket, success: success)
        }
        do {
            try await MusicProviderContext.scope(provider) {
                try Task.checkCancellation()
                let before = provider.platform.sessionCredentials
                await provider.platform.prepareSession()
                try Task.checkCancellation()
                if provider.platform.sessionCredentials != before {
                    manager.syncLiveSession(of: provider)
                }
                let uid = Int(userID) ?? 0
                let playlists = try await MusicLibrary.userPlaylists(uid: uid)
                guard accepts(ticket, gate, provider, userID) else { return }
                LibraryPlaylistCache.save(playlists, provider: provider, userID: userID)
                let liked: [Int]
                if provider == .netease || provider == .qq {
                    liked = try await MusicLibrary.likedTrackIDs(uid: uid)
                } else if let list = playlists.first(where: \.isLikedSongsList) {
                    liked = try await MusicLibrary.playlistDetail(id: list.id).playlist.tracks.map(\.id)
                } else { liked = [] }
                guard accepts(ticket, gate, provider, userID) else { return }
                // One assignment, one publish: mutating playlists,
                // likedIDs, covers and error separately (plus manual
                // sends) invalidated every observing tab ~9 times per
                // platform as data arrived — the launch freeze.
                var library = libraries[provider] ?? Library(userID: userID)
                // 首批上限：聚合面先发布前 60 个歌单，全量已存缓存，
                // 进音乐库时 expandLibraries() 从缓存展开，不再请求。
                let firstBatch = Array(playlists.prefix(60))
                if playlists.count > firstBatch.count {
                    DiagFlags.mark("\(provider.rawValue) 歌单首批截断 \(playlists.count) → \(firstBatch.count)（全量在缓存）")
                }
                library.playlists = provider == .netease ? firstBatch
                    : firstBatch.map(PlatformCatalogStore.shared.applyingLikedCover)
                if pendingLikes.isEmpty { library.likedIDs = Set(liked) }
                library.error = nil
                libraries[provider] = library
                success = true
            }
        } catch is CancellationError { return }
        catch {
            guard accepts(ticket, gate, provider, userID) else { return }
            if libraries[provider]?.error != error.localizedDescription {
                libraries[provider]?.error = error.localizedDescription
            }
        }
    }

    private func accepts(_ ticket: PanelRefreshGate.Ticket, _ gate: PanelRefreshGate,
                         _ provider: MusicProvider, _ userID: String) -> Bool {
        !Task.isCancelled && isEnabled(provider) && gate.accepts(ticket) && libraries[provider]?.userID == userID
    }

    /// A platform's whole library: 「我喜欢」 first, then created, then saved playlists.
    func playlists(of provider: MusicProvider) -> [PlaylistSummary] {
        var all = provider == account.provider ? account.userPlaylists : libraries[provider]?.playlists ?? []
        if all.isEmpty, let uid = cacheUserID(of: provider) {
            // 首屏缓存兜底（纯内存字典 O(1) 查询，主线程不做磁盘解码）：
            // 网络资料库尚未返回时先显示上次真实缓存的歌单。
            let cached = LibraryPlaylistCache.playlists(provider: provider, userID: uid)
            if !cached.isEmpty { all = cached }
        }
        let liked = provider == account.provider ? account.likedSongsPlaylist?.id : all.first(where: \.isLikedSongsList)?.id
        // Created IDs once: isCreated per playlist rebuilt the
        // created list and linear-scanned it — O(n²) per body pass.
        let createdIDs: Set<Int>? = provider == account.provider
            ? Set(account.createdPlaylists.map(\.id)) : nil
        func created(_ playlist: PlaylistSummary) -> Bool {
            if let createdIDs {
                return playlist.id == liked || createdIDs.contains(playlist.id)
            }
            return isCreated(playlist, on: provider)
        }
        return all.filter { $0.id == liked }
            + all.filter { $0.id != liked && created($0) }
            + all.filter { $0.id != liked && !created($0) }
    }

    func isCreated(_ playlist: PlaylistSummary, on provider: MusicProvider) -> Bool {
        if provider == account.provider {
            return playlist.id == account.likedSongsPlaylist?.id || account.createdPlaylists.contains { $0.id == playlist.id }
        }
        if playlist.isLikedSongsList { return true }
        if playlist.subscribed { return false }
        return provider == .qishui || owns(creatorID: playlist.creator?.userId, on: provider)
    }

    /// NetEase reports its own user IDs; the other platforms' lists carry their account in use.
    func owns(creatorID: Int?, on provider: MusicProvider) -> Bool {
        guard let creatorID else { return false }
        if provider == .netease, provider != account.provider { return String(creatorID) == libraries[.netease]?.userID }
        return creatorID == PlatformCatalogStore.account(on: provider)?.userId
    }

    // MARK: - Favorites

    func isLiked(_ trackID: Int) -> Bool { libraries.values.contains { $0.likedIDs.contains(trackID) } }

    func likedIDs(of provider: MusicProvider) -> Set<Int> {
        provider == account.provider ? account.likedTrackIDs : libraries[provider]?.likedIDs ?? []
    }

    func toggleLike(trackID: Int, on provider: MusicProvider) async {
        guard provider.supportsFavoriteChanges else { return }
        guard libraries[provider] != nil else {
            ToastCenter.shared.show(String(localized: "启用\(provider.name)账号后即可收藏歌曲"))
            return
        }
        guard pendingLikes.insert(trackID).inserted else { return }
        defer {
            pendingLikes.remove(trackID)
            gates[provider]?.invalidate()
        }
        gates[provider]?.invalidate()
        let like = !isLiked(trackID)
        let userID = libraries[provider]?.userID
        set(trackID, liked: like, on: provider)
        do {
            try await MusicProviderContext.scope(provider) { try await MusicLibrary.likeTrack(id: trackID, like: like) }
        } catch {
            guard libraries[provider]?.userID == userID else { return }
            set(trackID, liked: !like, on: provider)
            ToastCenter.shared.show(error.localizedDescription)
        }
        NowPlayingManager.shared.refreshLikeState()
    }

    private func set(_ trackID: Int, liked: Bool, on provider: MusicProvider) {
        if liked { libraries[provider]?.likedIDs.insert(trackID) } else { libraries[provider]?.likedIDs.remove(trackID) }
        account.objectWillChange.send()
    }

    // MARK: - Playlist edits

    func insert(_ playlist: PlaylistSummary, on provider: MusicProvider) {
        guard libraries[provider] != nil else { return }
        libraries[provider]?.playlists.removeAll { $0.id == playlist.id }
        libraries[provider]?.playlists.insert(playlist, at: 0)
        gates[provider]?.invalidate()
    }

    func rename(playlistID: Int, name: String, on provider: MusicProvider) {
        guard let index = libraries[provider]?.playlists.firstIndex(where: { $0.id == playlistID }) else { return }
        libraries[provider]?.playlists[index].name = name
        gates[provider]?.invalidate()
    }

    func remove(playlistID: Int, on provider: MusicProvider) {
        libraries[provider]?.playlists.removeAll { $0.id == playlistID }
        gates[provider]?.invalidate()
    }
}
