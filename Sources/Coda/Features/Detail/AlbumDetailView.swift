import SwiftUI

struct AlbumDetailView: View {
    let albumID: Int

    @State private var album: AlbumDetail?
    @State private var tracks: [Track] = []
    @StateObject private var otherAlbumPages = HorizontalPageSource<AlbumSummary>(pageSize: 12)
    @State private var otherAlbumArtistID: Int?
    private var otherAlbums: [AlbumSummary] { otherAlbumPages.items.filter { $0.id != albumID } }
    @State private var isSubscribed = false
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var showFullDescription = false
    @State private var refreshGate = PanelRefreshGate()
    @State private var authentication: String?
    @State private var filter = ""
    @State private var searchFocused = false
    @State private var isSubscribing = false
    @ObservedObject private var downloads = DownloadManager.shared
    #if os(iOS)
    @StateObject private var motionCover = MotionCoverModel()
    @ObservedObject private var settings = SettingsManager.shared
    #endif

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.replaceDestination) private var replaceDestination

    private var isCompact: Bool { phoneLayout.isEnabled }

    var phoneLayout = PhonePageLayout()
    private var usesPlaylistStyle: Bool { phoneLayout.isEnabled }

    private var displayedTracks: [Track] {
        let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
        return tracks.filter {
            query.isEmpty || $0.name.localizedCaseInsensitiveContains(query)
                || $0.artistNames.localizedCaseInsensitiveContains(query)
                || $0.album.name.localizedCaseInsensitiveContains(query)
        }
    }

    /// Only a collection with songs to show may replace the online page,
    /// otherwise an empty list would hide the error and its retry button.
    private var savedCollectionID: String? {
        let id = "album:\(albumID)"
        return downloads.downloadedSongs(in: id).isEmpty ? nil : id
    }

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else { onlineContent }
        }
        .panelRefresh(key: "album:\(albumID):\(account.libraryRevision):\(MusicProviderContext.shared.authenticationKey ?? "guest")") { force in
            if downloads.network.connected || savedCollectionID == nil { await load(force: force) }
        }
        #if os(iOS)
        .task(id: "\(albumID)-\(tracks.first?.id ?? 0)-\(settings.motionCoverEnabled)") {
            // The first song stands for the album; no motion artwork, no
            // banner, and the still header stays as it was.
            await motionCover.load(settings.motionCoverEnabled ? tracks.first : nil)
        }
        #endif
        .phoneCoverFlow(title: album?.name ?? "", tracks: displayedTracks, isLoading: isLoading && errorMessage == nil, cover: album?.picUrl, source: .album(albumID),
                        context: album.map { .album(id: albumID, name: $0.name) })
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: album == nil || savedCollectionID != nil ? nil : errorMessage) {
                Task { await load() }
            }
        }
        .toolbar {
            if errorMessage != nil, downloads.network.connected, album != nil || savedCollectionID != nil {
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await load() } } label: { Image(systemName: "arrow.clockwise") }
                        .accessibilityLabel("重试")
                        .help("重试")
                }
            }
        }
    }

    private var otherAlbumLoading: HorizontalPageLoading {
        otherAlbumPages.loading { limit, offset in
            guard let id = otherAlbumArtistID else { return .init(items: [], hasMore: false) }
            let result = try await MusicLibrary.artistAlbums(id: id, limit: limit, offset: offset)
            return .init(items: result.hotAlbums, hasMore: result.more ?? (result.hotAlbums.count == limit))
        }
    }

    private var onlineContent: some View {
        Group {
            if let album {
                SongCollectionSplitPage {
                    albumHeader(album)
                } content: {
                    if !tracks.isEmpty {
                        if displayedTracks.isEmpty && !filter.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                                           subtitle: "试试其他歌名、歌手或专辑")
                                .frame(minHeight: 180)
                        } else if !displayedTracks.isEmpty {
                            MusicTrackPanel(tracks: displayedTracks,
                                            scrollsHorizontally: false,
                                            source: .album(albumID),
                                            context: .album(id: albumID, name: album.name))
                        }
                    }
                    if !otherAlbums.isEmpty {
                        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                            SectionHeader(title: "该歌手的其他专辑")
                                .padding(.horizontal, Theme.Layout.contentInset)
                                .padding(.top, Theme.Spacing.control)

                            ProfileDetailCoverShelf(itemCount: otherAlbums.count, resetKey: albumID, loading: otherAlbumLoading) { visibleCount in
                                ForEach(otherAlbums.prefix(visibleCount)) { item in
                                    NavigationLink(value: Destination.album(item.id)) {
                                        CoverCardBody(coverURL: item.picUrl?.resizedImageURL(384),
                                                      title: item.name,
                                                      subtitle: Formatters.date(fromMS: item.publishTime))
                                    }
                                    .buttonStyle(.interactiveCard)
                                }
                            }
                        }
                    }
                }
            } else if isLoading {
                SongCollectionSplitPage {
                    loadingHeader
                } content: {
                    MusicLibraryLoadingView(rowsPerColumn: 6, scrollsHorizontally: false)
                }
            } else {
                ScenePreservingScrollView {
                    VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                        if let errorMessage {
                            ErrorStateView(message: errorMessage) { Task { await load() } }
                                .frame(minHeight: 400)
                        }
                        PlayerClearanceSpacer()
                    }
                }
            }
        }
        .loadingCrossfade(album == nil && isLoading)
        .musicLibraryArtworkBackground(album?.picUrl)
        .musicLibraryNavigationTitle(album?.name ?? String(localized: "专辑"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    private var provider: MusicProvider { account.provider(for: albumID) }

    private var isCollected: Bool {
        guard provider == account.provider else { return AggregateCollections.shared.isCollected(album: albumID) }
        return account.likedAlbums.contains { $0.id == albumID }
    }

    private func refreshCollection(force: Bool) async {
        guard provider == account.provider else { await AggregateCollections.shared.load(provider, force: force); return }
        await account.refreshSublists(force: force)
    }

    private func load(force: Bool = true) async {
        guard !isSubscribing else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        if authentication != binding {
            authentication = binding; isSubscribed = false
            otherAlbumPages.replace([], hasMore: false)
            otherAlbumArtistID = nil
        }
        let key = "\(albumID):\(binding ?? "guest"):\(account.libraryRevision):\(downloads.network.connected)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        var success = false
        otherAlbumPages.invalidate()
        isLoading = album == nil
        errorMessage = nil
        defer {
            if refreshGate.isCurrent(ticket) { isLoading = false }
            refreshGate.finish(ticket, success: success)
        }
        do {
            let response = try await MusicLibrary.album(id: albumID)
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            album = response.album
            tracks = response.songs
            isLoading = false
            if provider.supports(.collectionAlbums), account.isLoggedIn(on: provider) {
                // The saved list answers at once; the album's own state, where
                // the platform reports one, wins, and otherwise the list is refreshed.
                isSubscribed = isCollected
                if let dynamic = try? await MusicLibrary.albumDynamic(id: albumID) {
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    isSubscribed = dynamic.isSub ?? false
                } else {
                    await refreshCollection(force: force)
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    isSubscribed = isCollected
                }
            }
            isLoading = false
            if let artistID = response.album.artist?.id,
               let albums = try? await MusicLibrary.artistAlbums(id: artistID, limit: 12) {
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                otherAlbumArtistID = artistID
                otherAlbumPages.replace(albums.hotAlbums, hasMore: albums.more ?? (albums.hotAlbums.count == 12))
            }
            success = refreshGate.accepts(ticket) && binding == MusicProviderContext.shared.authenticationKey
        } catch {
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            errorMessage = error.localizedDescription
        }
    }

    private func page(_ album: AlbumDetail) -> PlatformPage {
        .album(album, id: albumID, tracks: tracks, provider: provider)
    }

    @ViewBuilder
    private func albumHeader(_ album: AlbumDetail) -> some View {
        Group {
            #if os(iOS)
            if isCompact, settings.motionCoverEnabled, let cover = motionCover.cover,
               motionCover.isFor(tracks.first) {
                // The motion artwork replaces the still header outright,
                // Apple Music style: no separate banner above a duplicated
                // square cover.
                motionAlbumHeader(album, cover: cover)
                    .id(cover.url)
                    .transition(.opacity)
            } else {
                playlistHeader(album)
            }
            #else
            playlistHeader(album)
            #endif
        }
        .animation(.easeInOut(duration: 0.45), value: motionCoverURL)
        .sheet(isPresented: $showFullDescription) {
            NavigationStack {
                ScenePreservingScrollView {
                    Text(album.description ?? "").padding(Theme.Spacing.phonePage)
                }
                .navigationTitle("专辑简介")
                #if os(iOS)
                .navigationBarTitleDisplayMode(.inline)
                #endif
                .toolbar {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("完成") { showFullDescription = false }
                    }
                }
            }
        }
    }

    #if os(iOS)
    /// Album header when tall motion artwork exists: the video is the
    /// header artwork, full-bleed to the top, with title and artist over
    /// its dissolving bottom edge; actions and search follow below on the
    /// artwork's own colour, fading into the page background.
    private func motionAlbumHeader(_ album: AlbumDetail, cover: MotionCover) -> some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottomLeading) {
                AlbumMotionCover(cover: cover)
                VStack(alignment: .leading, spacing: Theme.Spacing.small) {
                    Text(album.name)
                        .font(Theme.Typography.detailTitle)
                        .lineLimit(2)
                        .accessibilityAddTraits(.isHeader)
                    HStack(spacing: Theme.Spacing.small) {
                        if let avatarURL = album.artist?.picUrl {
                            CachedAsyncImage(url: avatarURL.resizedImageURL(80), animated: false) {
                                Image(systemName: "person.crop.circle.fill")
                                    .resizable()
                                    .foregroundStyle(.secondary)
                            }
                            .frame(width: 24, height: 24)
                            .clipShape(Circle())
                            .accessibilityHidden(true)
                        }
                        Text(album.artist?.name ?? String(localized: "专辑"))
                            .font(Theme.Typography.secondary)
                            .lineLimit(1)
                    }
                    Text(album.publishTime > 0 ? "\(tracks.count) 首歌曲 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))" : "\(tracks.count) 首歌曲 · \(totalDuration)")
                        .font(Theme.Typography.secondary.weight(.medium))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(.white)
                .padding(.horizontal, phoneLayout.contentInset)
                .padding(.bottom, Theme.Spacing.section)
            }

            VStack(spacing: Theme.Spacing.component) {
                albumActions(album)
                PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                  placeholder: String(localized: "在专辑中搜索"))
                    .padding(.horizontal, phoneLayout.contentInset)
            }
            .padding(.top, Theme.Spacing.component)
            .padding(.bottom, Theme.Spacing.small)
            .background {
                LinearGradient(colors: [cover.base, cover.base.opacity(0)],
                               startPoint: .top, endPoint: .bottom)
            }
        }
        .environment(\.colorScheme, .dark)
    }
    #endif

    @ViewBuilder
    private func albumActions(_ album: AlbumDetail) -> some View {
        PlaylistPrimaryActions(
            isSaved: isSubscribed, canSave: provider.supports(.collectionAlbums) && account.isLoggedIn(on: provider) && !isLoading,
            canPlay: !displayedTracks.isEmpty, isSaving: isSubscribing,
            onToggleSaved: toggleSubscribe,
            onPlayAll: {
                player.play(tracks: displayedTracks, source: .album(albumID),
                            context: .album(id: albumID, name: album.name))
            },
            saveAccessibilityLabel: isSubscribed ? String(localized: "取消收藏专辑") : String(localized: "收藏专辑"),
            saveAccessibilityIdentifier: "albumSubscribe"
        ) {
            Menu {
                if let artist = album.artist {
                    NavigationLink(value: Destination.artist(artist.id)) {
                        Label("查看歌手", systemImage: "person.fill")
                    }
                }
                if let description = album.description, !description.isEmpty {
                    Button { showFullDescription = true } label: {
                        Label("专辑简介", systemImage: "text.alignleft")
                    }
                }
                PlatformPageMenu(page: page(album), replace: replaceDestination)
                DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)",
                                         name: album.name, menuPresentation: true)
            } label: { PlaylistMoreLabel() }
            .preparesPlatforms(of: page(album))
            .accessibilityLabel("更多操作")
            .accessibilityIdentifier("albumMoreActions")
        }
    }

    private var motionCoverURL: URL? {
        #if os(iOS)
        motionCover.cover?.url
        #else
        nil
        #endif
    }

    @ViewBuilder
    private func playlistHeader(_ album: AlbumDetail) -> some View {
        PlaylistHeader(
            artworkURL: album.picUrl, title: album.name,
            subtitle: album.artist?.name ?? String(localized: "专辑"),
            avatarURL: album.artist?.picUrl,
            metadataText: album.publishTime > 0 ? "\(tracks.count) 首歌曲 · \(totalDuration) · \(Formatters.date(fromMS: album.publishTime))" : "\(tracks.count) 首歌曲 · \(totalDuration)",
            filter: $filter, searchFocused: $searchFocused,
            searchPlaceholder: String(localized: "在专辑中搜索")
        ) {
            albumActions(album)
        }
    }

    private var totalDuration: String {
        let totalMS = tracks.reduce(into: 0) { $0 += $1.durationMS }
        return Formatters.longDuration(TimeInterval(totalMS) / 1000)
    }

    private func toggleSubscribe() {
        guard !isSubscribing else { return }
        refreshGate.invalidate()
        isSubscribing = true
        let binding = MusicProviderContext.shared.authenticationKey
        let target = !isSubscribed
        Task {
            defer { isSubscribing = false }
            do {
                try await MusicLibrary.subscribeAlbum(id: albumID, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                isSubscribed = target
                ToastCenter.shared.show(isSubscribed ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
                await refreshCollection(force: true)
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        MusicLibraryHeaderSkeleton()
    }
}
