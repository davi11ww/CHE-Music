import SwiftUI

extension AggregateMode {
    /// 「我喜欢」 leads, then the lists the user made, then the saved ones.
    func orderedPlaylists(of provider: MusicProvider, likedID: Int?) -> [PlaylistSummary] {
        let all = playlists(of: provider)
        let isLiked = { (playlist: PlaylistSummary) in playlist.isLikedSongsList || playlist.id == likedID }
        let rest = all.filter { !isLiked($0) }
        return all.filter(isLiked) + rest.filter { isCreated($0, on: provider) } + rest.filter { !isCreated($0, on: provider) }
    }
}

/// The order the user dragged the library's playlists into, kept on this device.
enum LibraryPlaylistOrder {
    static let storageKey = "libraryPlaylistOrder"

    static func decode(_ stored: String) -> [String] {
        stored.split(separator: "\n").map(String.init)
    }

    static func encode(_ ids: [String]) -> String { ids.joined(separator: "\n") }

    /// Lists the user has not placed yet (new ones, or a platform signed in later)
    /// lead in the default order; the rest follow the saved order.
    static func apply(_ stored: [String], to entries: [LibraryPlaylistEntry]) -> [LibraryPlaylistEntry] {
        guard !stored.isEmpty else { return entries }
        let rank = Dictionary(stored.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unplaced = entries.filter { rank[$0.id] == nil }
        let placed = entries.filter { rank[$0.id] != nil }.sorted { rank[$0.id]! < rank[$1.id]! }
        return unplaced + placed
    }
}

/// How the library lays out its playlists; the user picks it on the page.
enum LibraryPlaylistLayout: String, CaseIterable, Identifiable {
    /// Every platform's lists in one grid.
    case merged
    /// One foldable group per platform.
    case byPlatform

    static let storageKey = "libraryPlaylistLayout"

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .merged: "合并显示"
        case .byPlatform: "按平台分组"
        }
    }

    var systemImage: String {
        switch self {
        case .merged: "square.grid.2x2"
        case .byPlatform: "rectangle.grid.1x2"
        }
    }
}

/// Every playlist of one platform, as a grid.
struct PlatformPlaylistsView: View {
    let provider: MusicProvider
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""

    var body: some View {
        let likedID = provider == account.provider ? account.likedSongsPlaylist?.id : nil
        let entries = mode.orderedPlaylists(of: provider, likedID: likedID)
            .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        // The order the user set on the library page, within this platform.
        let playlists = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder), to: entries).map(\.playlist)
        ScenePreservingScrollView {
            VStack(spacing: Theme.Spacing.section) {
                if playlists.isEmpty && (!mode.providers.contains(provider) || mode.loadingProviders.contains(provider) || mode.libraries[provider] == nil) {
                    MusicLibraryCardLoadingView()
                } else if let error = mode.libraries[provider]?.error, playlists.isEmpty {
                    ErrorStateView(message: error) { Task { await mode.refresh(force: true) } }
                } else if playlists.isEmpty {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .frame(maxWidth: .infinity, minHeight: 300)
                } else {
                    CardGrid {
                        ForEach(playlists) { playlist in
                            NavigationLink(value: Destination.playlist(playlist.id)) {
                                PlaylistCoverCard(playlist: playlist, badge: provider,
                                                  badgeLabel: String(localized: "\(playlist.trackCount) 首"))
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                PlayerClearanceSpacer()
            }
            .padding(.top, Theme.Spacing.component)
        }
        .loadingCrossfade(playlists.isEmpty && mode.loadingProviders.contains(provider))
        .navigationTitle(provider.name)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }
}

/// One playlist of the merged library, with the platform it comes from.
struct LibraryPlaylistEntry: Identifiable {
    let playlist: PlaylistSummary
    let provider: MusicProvider
    var id: String { "\(provider.rawValue):\(playlist.id)" }
}

/// Every signed-in platform's playlists, in one grid or one shelf per platform as the
/// user chooses, under a row that reorders them and creates a new one on a chosen platform.
struct AggregateLibrarySections: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var mode = AggregateMode.shared
    @ObservedObject private var collections = AggregateCollections.shared
    @ObservedObject private var history = LocalPlaybackHistory.shared
    @Environment(\.openDestination) private var openDestination
    var sectionSpacing: CGFloat = Theme.Spacing.control
    /// The enclosing List already insets its section contents.
    var insetsHeaders = true
    @AppStorage(LibraryPlaylistOrder.storageKey) private var storedOrder = ""
    @AppStorage(LibraryPlaylistLayout.storageKey) private var layout = LibraryPlaylistLayout.byPlatform
    /// Folded platform groups, persisted; unset means "only the first
    /// platform open" so a multi-platform library starts tidy.
    @AppStorage("libraryCollapsedPlatforms") private var storedCollapsed = "\u{1}unset"
    @State private var isReordering = false
    @State private var renaming: LibraryPlaylistEntry?
    @State private var renameText = ""
    @State private var removing: LibraryPlaylistEntry?
    @State private var creatingFor: MusicProvider?
    @State private var newPlaylistName = ""

    private var inset: CGFloat { insetsHeaders ? Theme.Layout.contentInset : 0 }

    var body: some View {
        if !recentPlayItems.isEmpty { recentAlbumsSection }
        playlistSection
        if !collections.albums.isEmpty { albumSection }
    }

    // MARK: - Playlists

    private var playlistSection: some View {
        let entries = LibraryPlaylistOrder.apply(LibraryPlaylistOrder.decode(storedOrder), to: defaultEntries)
        return VStack(alignment: .leading, spacing: sectionSpacing) {
            controls(count: entries.count)
                .padding(.horizontal, inset)
            Group {
                if layout == .byPlatform {
                    platformShelves(entries)
                } else if entries.isEmpty {
                    emptyState
                } else {
                    LazyVStack(spacing: 2) {
                        ForEach(entries) { entry in
                            Button { openDestination(.playlist(entry.playlist.id)) } label: {
                                playlistRow(entry)
                            }
                            .buttonStyle(.pressable)
                            .contextMenu { playlistMenu(entry) }
                        }
                    }
                    .padding(.horizontal, inset)
                }
            }
            // 平台分组 / 全部混合 / 紧凑列表切换：同一滚动区里淡入，不整块硬跳。
            .contentCrossfade(on: layout)
            .alert("重命名歌单", isPresented: Binding(get: { renaming != nil },
                                                 set: { if !$0 { renaming = nil } })) {
                TextField("歌单名称", text: $renameText)
                Button("保存") { if let entry = renaming { rename(entry) } }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(removing.map { removalTitle($0) } ?? "",
                                isPresented: Binding(get: { removing != nil },
                                                     set: { if !$0 { removing = nil } }),
                                titleVisibility: .visible,
                                presenting: removing) { entry in
                Button(isOwn(entry) ? "删除歌单" : "取消收藏", role: .destructive) { remove(entry) }
                Button("取消", role: .cancel) {}
            } message: { entry in
                Text(isOwn(entry) ? "「\(entry.playlist.name)」将从\(entry.provider.name)账号中删除。"
                                  : "「\(entry.playlist.name)」将从\(entry.provider.name)的收藏中移除。")
            }
            // Each platform's shelf says its own failure.
            if layout == .merged { failures }
        }
        .accessibilityElement(children: .contain)
        .alert("新建歌单", isPresented: Binding(get: { creatingFor != nil },
                                             set: { if !$0 { creatingFor = nil } })) {
            TextField("歌单名称", text: $newPlaylistName)
            Button("创建") { if let provider = creatingFor { createPlaylist(on: provider) } }
            Button("取消", role: .cancel) { newPlaylistName = "" }
        } message: {
            Text(creatingFor?.name ?? "")
        }
        .sheet(isPresented: $isReordering) {
            LibraryPlaylistOrderSheet(entries: entries, showsPlatform: showsPlatformBadges) { ordered in
                storedOrder = ordered.map { LibraryPlaylistOrder.encode($0.map(\.id)) } ?? ""
            }
        }
    }


    /// One playlist as a QQ-Music-style list row: small cover, name, and
    /// "N首 · creator" underneath.
    private func playlistRow(_ entry: LibraryPlaylistEntry) -> some View {
        HStack(spacing: 12) {
            CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(192))
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                .playlistCardZoomSource(playlistID: entry.playlist.id, cornerRadius: 8,
                                        artworkURL: entry.playlist.coverURL?.resizedImageURL(192))
            VStack(alignment: .leading, spacing: 3) {
                Text(entry.playlist.name)
                    .font(.system(size: 16, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text(playlistSubtitle(entry))
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if showsPlatformBadges {
                PlatformMark(provider: entry.provider, size: 16)
            }
        }
        .padding(.vertical, 6)
        .contentShape(Rectangle())
    }

    private func playlistSubtitle(_ entry: LibraryPlaylistEntry) -> String {
        var parts = [String(localized: "\(entry.playlist.trackCount) 首")]
        if let creator = entry.playlist.creator?.nickname, !creator.isEmpty {
            parts.append(creator)
        }
        return parts.joined(separator: " · ")
    }

    // MARK: - Recent albums

    private struct RecentPlayItem: Identifiable {
        let song: Track
        let key: String
        var id: String { key }
        var title: String { song.name.isEmpty ? song.album.name : song.name }
        var artist: String { song.artistNames.isEmpty ? song.album.name : song.artistNames }
        var coverURL: URL? { song.album.picUrl?.resizedImageURL(256) }
    }

    private let player = PlayerService.shared

    /// Song-level recently played shelf, newest `playedAt` first, merged only
    /// for the SAME song (never by album). 14 different songs -> 14 cards.
    private var recentPlayItems: [RecentPlayItem] {
        var seen = Set<String>()
        var result: [RecentPlayItem] = []
        for record in history.records.sorted(by: { $0.playedAt > $1.playedAt }) {
            let key = LocalPlaybackHistory.songKey(record.song)
            guard seen.insert(key).inserted else { continue }
            result.append(RecentPlayItem(song: record.song, key: key))
            if result.count >= 24 { break }
        }
        return result
    }

    private var recentPlayTracks: [Track] { recentPlayItems.map(\.song) }

    private var recentAlbumsSection: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            SectionHeader(title: "最近播放") { openDestination(.recents) }
                .padding(.horizontal, inset)
            HomeCoverShelf(items: recentPlayItems, cardWidth: 84, rows: 1) { item in
                CoverCard(coverURL: item.coverURL,
                          title: item.title, subtitle: item.artist, size: 84) {
                    // Play the tapped song directly from the recent queue instead of
                    // opening an album page whose id may be 0 / meaningless for plugins.
                    player.play(tracks: recentPlayTracks, source: .none, startAt: item.song, context: .recents)
                }
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - By platform

    private var collapsedProviders: Set<String> {
        if storedCollapsed == "\u{1}unset" {
            // 默认全部展开：用户进音乐库第一屏就能直接看到真实歌单，
            // 不再只看到一排折叠分组头（点开后才出歌单）。
            return Set<String>()
        }
        return Set(storedCollapsed.split(separator: ",").map(String.init))
    }

    private func toggleCollapsed(_ provider: MusicProvider) {
        var collapsed = collapsedProviders
        if collapsed.contains(provider.rawValue) {
            collapsed.remove(provider.rawValue)
        } else {
            collapsed.insert(provider.rawValue)
        }
        withAnimation(.spring(response: 0.42, dampingFraction: 0.86)) {
            storedCollapsed = collapsed.sorted().joined(separator: ",")
        }
    }

    /// Playlists grouped by platform, each group foldable — with several
    /// platforms signed in the merged list reads as clutter.
    private func platformShelves(_ entries: [LibraryPlaylistEntry]) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.small) {
            ForEach(mode.libraryDisplayProviders) { provider in
                platformGroup(provider, entries: entries.filter { $0.provider == provider })
            }
        }
        .padding(.horizontal, inset)
        .task {
            mode.refreshCachedSeed()
        }
    }

    private func platformGroup(_ provider: MusicProvider, entries: [LibraryPlaylistEntry]) -> some View {
        let collapsed = collapsedProviders.contains(provider.rawValue)
        let error = mode.libraries[provider]?.error
        // 尚未轮到错峰激活的平台也算加载中：展示明确「平台接入中 / 正在加载」态，
        // 不闪一下「暂无歌单」空白再突然冒出歌单。
        let activating = !mode.providers.contains(provider)
        let loading = entries.isEmpty && (activating || mode.isLoadingLibrary(provider) || mode.libraries[provider] == nil)
        return VStack(alignment: .leading, spacing: 2) {
            Button { toggleCollapsed(provider) } label: {
                HStack(spacing: Theme.Spacing.small) {
                    // Platform logo leading the group title, on a
                    // subtle tile so it stays legible in both themes.
                    PlatformMark(provider: provider, size: 22)
                        .frame(width: 34, height: 34)
                        .background(.primary.opacity(0.07),
                                    in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Text(provider.name)
                        .font(Theme.Typography.sectionTitle.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(loading ? "加载中…" : "\(entries.count) 个歌单")
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.down")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .rotationEffect(.degrees(collapsed ? -90 : 0))
                        .frame(width: 32, height: 32)
                        .libraryGlass(in: Circle(), interactive: true)
                }
                .padding(.vertical, 6)
                .contentShape(Rectangle())
            }
            .buttonStyle(.pressable)
            .accessibilityLabel(provider.name)
            .accessibilityValue(collapsed ? "已折叠，\(entries.count) 个歌单" : "已展开，\(entries.count) 个歌单")
            .accessibilityHint(collapsed ? "轻点展开" : "轻点折叠")
            if !collapsed {
                Group {
                    if entries.isEmpty {
                        Group {
                            if loading {
                                HStack(spacing: Theme.Spacing.small) {
                                    ProgressView()
                                    Text("正在加载歌单…")
                                }
                            } else if let error {
                                HStack(spacing: Theme.Spacing.small) {
                                    Text(error).lineLimit(2)
                                    Button("重试") { Task { await mode.refresh(force: true) } }
                                }
                            } else {
                                Text(activating ? "平台接入中…" : "暂无歌单")
                            }
                        }
                        .font(Theme.Typography.secondary)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 72)
                    } else {
                        PlatformGroupPlaylists(entries: entries,
                                               open: { entry in
                                                   DiagFlags.note("ui:open-playlist:\(entry.provider.rawValue)", trail: true)
                                                   openDestination(.playlist(entry.playlist.id))
                                               },
                                               menu: { playlistMenu($0) })
                        if let error {
                            HStack(spacing: Theme.Spacing.small) {
                                Text(error).lineLimit(2).foregroundStyle(.secondary)
                                Button("重试") { Task { await mode.refresh(force: true) } }
                            }
                            .font(Theme.Typography.secondary)
                        }
                    }
                }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
            Divider().overlay(.primary.opacity(0.10))
                .padding(.top, 4)
        }
        .accessibilityElement(children: .contain)
    }

    /// Marks tell the platforms apart only once there is more than one.
    private var showsPlatformBadges: Bool { mode.libraryDisplayProviders.count > 1 }

    /// Every platform's 「我喜欢」, then the lists the user made, then the saved ones.
    private var defaultEntries: [LibraryPlaylistEntry] {
        let all = mode.libraryDisplayProviders.flatMap { provider in
            mode.orderedPlaylists(of: provider, likedID: likedID(of: provider))
                .map { LibraryPlaylistEntry(playlist: $0, provider: provider) }
        }
        func rank(_ entry: LibraryPlaylistEntry) -> Int {
            if entry.playlist.isLikedSongsList || entry.playlist.id == likedID(of: entry.provider) { return 0 }
            return mode.isCreated(entry.playlist, on: entry.provider) ? 1 : 2
        }
        let ranked = all.map { (entry: $0, rank: rank($0)) }
        return (0...2).flatMap { value in ranked.filter { $0.rank == value }.map(\.entry) }
    }

    private func likedID(of provider: MusicProvider) -> Int? {
        provider == account.provider ? account.likedSongsPlaylist?.id : nil
    }

    // MARK: - Long press

    private func isLiked(_ entry: LibraryPlaylistEntry) -> Bool {
        entry.playlist.isLikedSongsList || entry.playlist.id == likedID(of: entry.provider)
    }

    private func isOwn(_ entry: LibraryPlaylistEntry) -> Bool {
        mode.isCreated(entry.playlist, on: entry.provider)
    }

    private func canRename(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supportsPlaylistRename
    }

    private func canDelete(_ entry: LibraryPlaylistEntry) -> Bool {
        isOwn(entry) && !isLiked(entry) && entry.provider.supports(.playlistDeletion)
    }

    private func canUnsubscribe(_ entry: LibraryPlaylistEntry) -> Bool {
        !isOwn(entry) && entry.provider.supports(.playlistSubscriptions)
    }

    private func removalTitle(_ entry: LibraryPlaylistEntry) -> String {
        isOwn(entry) ? String(localized: "删除歌单？") : String(localized: "取消收藏歌单？")
    }

    @ViewBuilder
    private func playlistMenu(_ entry: LibraryPlaylistEntry) -> some View {
        Button {
            CoverFlowPlayback.shared.play(.playlist(entry.playlist.id, name: entry.playlist.name))
        } label: { Label("播放", systemImage: "play") }
        Button { openDestination(.playlist(entry.playlist.id)) } label: {
            Label("打开歌单", systemImage: "music.note.list")
        }
        if canRename(entry) || canDelete(entry) || canUnsubscribe(entry) { Divider() }
        if canRename(entry) {
            Button {
                renameText = entry.playlist.name
                renaming = entry
            } label: { Label("重命名", systemImage: "pencil") }
        }
        if canDelete(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("删除歌单", systemImage: "trash")
            }
        } else if canUnsubscribe(entry) {
            Button(role: .destructive) { removing = entry } label: {
                Label("取消收藏", systemImage: "star.slash")
            }
        }
    }

    private func rename(_ entry: LibraryPlaylistEntry) {
        let name = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty, name != entry.playlist.name else { return }
        Task {
            do {
                // The platform API updates the library list itself.
                _ = try await MusicProviderContext.scope(entry.provider) {
                    try await PlatformCatalogStore.shared.renamePlaylist(id: entry.playlist.id, name: name)
                }
                ToastCenter.shared.show(String(localized: "歌单已重命名"))
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private func remove(_ entry: LibraryPlaylistEntry) {
        let deleting = isOwn(entry)
        Task {
            do {
                try await MusicProviderContext.scope(entry.provider) {
                    if deleting {
                        try await MusicLibrary.deletePlaylist(id: entry.playlist.id)
                    } else {
                        try await MusicLibrary.subscribePlaylist(id: entry.playlist.id, subscribe: false)
                    }
                }
                ToastCenter.shared.show(deleting ? String(localized: "歌单已删除") : String(localized: "已取消收藏"))
                await reloadLibrary(of: entry.provider)
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// The current platform's lists live on the account; the others on the aggregate.
    private func reloadLibrary(of provider: MusicProvider) async {
        if provider == account.provider {
            await account.refreshLibrary(force: true)
        } else {
            await mode.refresh(force: true)
        }
    }

    // MARK: - Controls

    /// Signed-in platforms a playlist can be created on, in the user's order.
    private var creatableProviders: [MusicProvider] {
        mode.providers.filter { $0.supports(.playlistCreation) }
    }

    private func controls(count: Int) -> some View {
        HStack(spacing: Theme.Spacing.small) {
            sortMenu(count: count)

            Text(count == 0 && mode.providers.contains(where: mode.isLoadingLibrary)
                 ? "加载中…" : "\(count) 个歌单")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .accessibilityHidden(true)

            Spacer(minLength: 0)

            if !creatableProviders.isEmpty {
                Menu {
                    Section("新建歌单") {
                        ForEach(creatableProviders) { provider in
                            Button(provider.name) {
                                newPlaylistName = ""
                                creatingFor = provider
                            }
                        }
                    }
                } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 17, weight: .semibold))
                        .foregroundStyle(.primary)
                        .frame(width: 36, height: 36)
                        .libraryGlass(in: Circle(), interactive: true)
                }
                .modifier(BorderlessMenu())
                .help("新建歌单")
                .accessibilityLabel("新建歌单")
            }
        }
        .aboveHorizontalScroller()
    }

    /// The order of the playlists, and whether they show as one grid or one shelf per platform.
    private func sortMenu(count: Int) -> some View {
        Menu {
            Picker("显示方式", selection: $layout) {
                ForEach(LibraryPlaylistLayout.allCases) { option in
                    Label(option.title, systemImage: option.systemImage).tag(option)
                }
            }
            .pickerStyle(.inline)
            Divider()
            Button { isReordering = true } label: {
                Label("调整歌单顺序…", systemImage: "arrow.up.arrow.down")
            }
            .disabled(count < 2)
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 14, weight: .semibold))
                Text("排序")
                    .font(Theme.Typography.secondary.weight(.semibold))
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 14)
            .frame(height: 36)
            .libraryGlass(in: Capsule())
        }
        .modifier(BorderlessMenu())
        .help("排序与显示方式")
        .accessibilityLabel("排序与显示方式")
        .accessibilityValue(Text(layout.title))
    }

    // MARK: - States

    @ViewBuilder
    private var emptyState: some View {
        Group {
            if !mode.loadingProviders.isEmpty || mode.providers.contains(where: { mode.libraries[$0] == nil }) {
                ProgressView()
            } else if mode.providers.contains(where: { mode.libraries[$0]?.error != nil }) {
                EmptyView()
            } else {
                Text("暂无歌单")
            }
        }
        .font(Theme.Typography.secondary)
        .foregroundStyle(.secondary)
        .frame(maxWidth: .infinity, minHeight: 120)
    }

    /// A platform that failed to load says so under the grid, keeping the others' lists.
    @ViewBuilder
    private var failures: some View {
        let failed = mode.providers.filter { mode.libraries[$0]?.error != nil }
        if !failed.isEmpty {
            VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                ForEach(failed) { provider in
                    HStack(spacing: Theme.Spacing.small) {
                        PlatformMark(provider: provider, size: 16)
                        Text(mode.libraries[provider]?.error ?? "").lineLimit(2).foregroundStyle(.secondary)
                        Button("重试") { Task { await mode.refresh(force: true) } }
                    }
                }
            }
            .font(Theme.Typography.secondary)
            .padding(.horizontal, inset)
        }
    }

    // MARK: - Albums

    /// The latest saves; the header opens the whole wall.
    private var albumSection: some View {
        VStack(alignment: .leading, spacing: sectionSpacing) {
            SectionHeader(title: "收藏的专辑", subtitle: "\(collections.albums.count)") { openDestination(.collections) }
                .padding(.horizontal, inset)
            HomeCoverShelf(items: Array(collections.albums.prefix(24)), cardWidth: Theme.Layout.cardSize, rows: 1) { album in
                Button { openDestination(.album(album.shown.id)) } label: {
                    AlbumWallCard(album: album.shown, providers: album.providers)
                }
                .buttonStyle(.interactiveCard)
            }
        }
        .accessibilityElement(children: .contain)
    }

    // MARK: - Actions

    private func createPlaylist(on provider: MusicProvider) {
        let name = newPlaylistName.trimmingCharacters(in: .whitespacesAndNewlines)
        newPlaylistName = ""
        guard !name.isEmpty else { return }
        Task {
            do {
                _ = try await MusicProviderContext.scope(provider) {
                    try await MusicLibrary.createPlaylist(name: name, isPrivate: false)
                }
                ToastCenter.shared.show(String(localized: "歌单已创建"))
                await reloadLibrary(of: provider)
            } catch is CancellationError {
            } catch {
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }
}

/// A platform's name opening its playlists, nudging its chevron on hover like `SectionHeader`.
private struct PlatformSectionHeader: View {
    let provider: MusicProvider
    let count: Int
    let action: () -> Void
    @State private var isHovering = false

    var body: some View {
        HStack(alignment: .center, spacing: Theme.Spacing.small) {
            Button(action: action) {
                HStack(alignment: .center, spacing: Theme.Spacing.small) {
                    PlatformMark(provider: provider, size: 20)
                    HStack(spacing: Theme.Spacing.tight) {
                        Text(provider.name)
                            .font(Theme.Typography.sectionTitle.weight(.semibold))
                            .foregroundStyle(.primary)
                        DisclosureChevron()
                            .offset(x: isHovering ? 2 : 0)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.headerPress)
            .scrollAwareHover { hovering in
                withAnimation(AppAnimation.quick) { isHovering = hovering }
            }
            .accessibilityLabel(provider.name)
            .accessibilityValue(String(localized: "\(count) 个歌单"))
            Text("\(count)")
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .accessibilityHidden(true)
            Spacer()
        }
        // iOS 16: the shelf below widens its hit area over this row.
        .aboveHorizontalScroller()
    }
}

/// A menu drawn as its own label, without the platform's button chrome.
private struct BorderlessMenu: ViewModifier {
    func body(content: Content) -> some View {
        content
            .buttonStyle(.plain)
            #if os(macOS)
            .menuStyle(.button)
            .menuIndicator(.hidden)
            .fixedSize()
            #endif
    }
}

/// Drag the library's playlists into the order the page shows them in.
private struct LibraryPlaylistOrderSheet: View {
    let showsPlatform: Bool
    /// The new order, or nil to go back to the default one.
    let onSave: ([LibraryPlaylistEntry]?) -> Void
    @State private var entries: [LibraryPlaylistEntry]
    @Environment(\.dismiss) private var dismiss

    init(entries: [LibraryPlaylistEntry], showsPlatform: Bool, onSave: @escaping ([LibraryPlaylistEntry]?) -> Void) {
        _entries = State(initialValue: entries)
        self.showsPlatform = showsPlatform
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(entries) { row($0) }
                        .onMove { entries.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    Text("拖动歌单调整在音乐库中的顺序，新歌单会排在最前。")
                }
                Section {
                    Button("恢复默认顺序") {
                        onSave(nil)
                        dismiss()
                    }
                }
            }
            #if os(iOS)
            .environment(\.editMode, .constant(.active))
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationTitle("调整歌单顺序")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSave(entries)
                        dismiss()
                    }
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 520)
        #endif
    }

    private func row(_ entry: LibraryPlaylistEntry) -> some View {
        HStack(spacing: Theme.Spacing.control) {
            CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(128))
                .frame(width: 44, height: 44)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.playlist.name)
                    .font(Theme.Typography.cardTitle)
                    .lineLimit(1)
                Text(showsPlatform ? "\(entry.provider.name) · \(String(localized: "\(entry.playlist.trackCount) 首歌曲"))"
                                   : String(localized: "\(entry.playlist.trackCount) 首歌曲"))
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            #if os(macOS)
            Image(systemName: "line.3.horizontal")
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
            #endif
        }
        .accessibilityElement(children: .combine)
    }
}


/// One platform's playlists: the main list （我的喜欢） big on the left,
/// the rest as horizontal cards on the right, swipeable. A platform
/// with a single playlist shows that playlist's songs on the right.
private struct PlatformGroupPlaylists<Menu: View>: View {
    let entries: [LibraryPlaylistEntry]
    let open: (LibraryPlaylistEntry) -> Void
    @ViewBuilder let menu: (LibraryPlaylistEntry) -> Menu

    var body: some View {
        if let main = entries.first {
            HStack(alignment: .top, spacing: 12) {
                mainCard(main)
                if entries.count > 1 {
                    ScrollView(.horizontal, showsIndicators: false) {
                        LazyHGrid(rows: [GridItem(.fixed(68), spacing: 10),
                                         GridItem(.fixed(68), spacing: 10)],
                                  spacing: 10) {
                            ForEach(Array(entries.dropFirst())) { entry in
                                wideCard(entry)
                            }
                        }
                        .padding(.trailing, 2)
                    }
                    .frame(height: 146)
                } else {
                    singleInfoCard(main)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .clipped()
        }
    }

    private func mainCard(_ entry: LibraryPlaylistEntry) -> some View {
        Button { open(entry) } label: {
            VStack(alignment: .leading, spacing: 8) {
                CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(384))
                    .frame(width: 132, height: 132)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
                        .strokeBorder(.primary.opacity(0.08), lineWidth: 0.5))
                    .playlistCardZoomSource(playlistID: entry.playlist.id, cornerRadius: 14,
                                            artworkURL: entry.playlist.coverURL?.resizedImageURL(384))
                Text(entry.playlist.name)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Text("\(entry.playlist.trackCount) 首")
                    .font(.system(size: 13))
                    .foregroundStyle(.secondary)
            }
            .frame(width: 132, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .contextMenu { menu(entry) }
    }

    private func wideCard(_ entry: LibraryPlaylistEntry) -> some View {
        Button { open(entry) } label: {
            HStack(spacing: 10) {
                CachedAsyncImage(url: entry.playlist.coverURL?.resizedImageURL(192))
                    .frame(width: 52, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .playlistCardZoomSource(playlistID: entry.playlist.id, cornerRadius: 9,
                                            artworkURL: entry.playlist.coverURL?.resizedImageURL(192))
                VStack(alignment: .leading, spacing: 3) {
                    Text(entry.playlist.name)
                        .font(.system(size: 15, weight: .medium))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                    Text("\(entry.playlist.trackCount) 首")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 0)
            }
            .padding(8)
            .frame(width: 216, height: 68, alignment: .leading)
            .background(.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.pressable)
        .contextMenu { menu(entry) }
    }

    /// 只有一个歌单的平台（如 AM 当前只返回 1 个歌单）右侧不再在视图
    /// 出现时私自发一条不受平台闸门约束的 `playlistDetail` 网络请求（旧版
    /// `.task` 会随分组出现/重建反复拉详情并回写 @State 触发重排，点分组
    /// 时叠加在主线程上放大卡顿）。改为纯静态信息卡，点击走同一个 `open`
    /// 进入歌单详情页按需加载。
    private func singleInfoCard(_ entry: LibraryPlaylistEntry) -> some View {
        Button { open(entry) } label: {
            VStack(alignment: .leading, spacing: 8) {
                Image(systemName: "music.note.list")
                    .font(.system(size: 22, weight: .regular))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                Text(entry.playlist.name)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                Spacer(minLength: 0)
                HStack(spacing: 4) {
                    Text("\(entry.playlist.trackCount) 首")
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 0)
                    Image(systemName: "chevron.right")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
            }
            .padding(10)
            .frame(width: 180, height: 146, alignment: .leading)
            .background(.primary.opacity(0.05),
                        in: RoundedRectangle(cornerRadius: 14, style: .continuous))
            .contentShape(Rectangle())
            .playlistCardZoomSource(playlistID: entry.playlist.id, cornerRadius: 14,
                                    artworkURL: entry.playlist.coverURL?.resizedImageURL(384))
        }
        .buttonStyle(.pressable)
        .contextMenu { menu(entry) }
    }
}
