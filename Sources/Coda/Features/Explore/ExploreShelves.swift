import SwiftUI

/// 探索页：热门向，和推荐页同一套版式（一排封面、一排歌曲交替，
/// 靠后长卡片），但内容是榜单/热门，不是为你推荐——那是精选页的事。
struct ExploreShelves: View {
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @StateObject private var homeModel = AggregateHomeModel.shared

    var body: some View {
        PageSectionStack(spacing: HomeLayout.sectionSpacing) {
            if aggregate.browsingProviders.contains(where: { $0.supports(.toplists) }) {
                ExploreToplists(providers: aggregate.browsingProviders)
                    .pageSection(kind: "explore-toplists", estimatedHeight: 620)
            }
            // 一排歌单 → 一排热门歌曲 → 一排新碟 → 其余分类（长卡片）
            ForEach(Array(catalog.categories.enumerated()), id: \.element.id) { index, category in
                if index == 1 {
                    ExploreHotSongs()
                        .pageSection(kind: "explore-hot-songs", estimatedHeight: 300)
                }
                if index == 2 {
                    ExploreNewAlbums(homes: homeModel.homes)
                        .pageSection(kind: "explore-new-albums", estimatedHeight: 300)
                }
                ExploreCategoryShelf(category: category, longCards: index >= 3)
                    .pageSection(kind: "explore-category", estimatedHeight: index >= 3 ? 640 : 480)
            }
            if catalog.categories.count < 2 {
                ExploreHotSongs()
                    .pageSection(kind: "explore-hot-songs", estimatedHeight: 300)
            }
        }
        // 分类/榜单分批到达时淡入，不让整页在异步回包那一帧重组蹦出。
        .contentCrossfade(on: catalog.categories.map(\.id))
        .task(id: ExploreCatalog.providers) { await catalog.load() }
    }
}

/// 热门歌曲：榜单第一名的歌，一排三行横滑。
private struct ExploreHotSongs: View {
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    private var tracks: [Track] {
        guard let first = model.toplists.first else { return [] }
        return model.toplistTracks[first.id] ?? []
    }

    var body: some View {
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                SectionHeader(title: "热门歌曲")
                    .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
                    .padding(.horizontal, Theme.Layout.contentInset)
                MusicTrackPanel(tracks: tracks, scrollsHorizontally: true,
                                horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset,
                                showsHorizontalPanel: false, showsRowSeparators: false)
            }
            .environment(\.denseTrackRows, true)
        }
    }
}

/// 新碟上架：一排专辑（目录向，非个性化）。
private struct ExploreNewAlbums: View {
    let homes: [AggregateProviderHome]

    var body: some View {
        ForEach(homes.filter { !$0.albums.isEmpty }) { home in
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                AggregateSectionHeader(provider: home.provider,
                                       title: String(localized: "新碟上架"))
                HomeCoverShelf(items: Array(home.albums.prefix(12)),
                               cardWidth: HomeLayout.coverSize) { album in
                    NavigationLink(value: Destination.album(album.id)) {
                        CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name,
                                      subtitle: album.artistName, size: HomeLayout.coverSize,
                                      cornerRadius: HomeLayout.coverCornerRadius, reservesTitleSpace: true,
                                      albumZoomID: album.id)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
    }
}

/// The charts of every aggregated platform in one shelf.
private struct ExploreToplists: View {
    let providers: [MusicProvider]
    private var phoneLayout = PhonePageLayout()
    @ObservedObject private var model = HomeViewModel.aggregateToplists

    init(providers: [MusicProvider]) { self.providers = providers }

    var body: some View {
        // The container keeps the shelf exactly one row of the lazy stack.
        VStack(alignment: .leading, spacing: 0) {
            HomeToplistsSection(model: model, contentInset: phoneLayout.contentInset)
            if model.toplists.isEmpty, !model.loadingModules.contains(.toplists) {
                HStack(spacing: Theme.Spacing.control) {
                    Text("暂无内容").foregroundStyle(.secondary)
                    Button("重试") { Task { await model.loadToplists(of: providers, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
            }
        }
        .environment(\.denseTrackRows, true)
        .accessibilityIdentifier("exploreToplists")
        .task(id: providers) { await model.loadToplists(of: providers) }
    }
}

private struct ExploreCategoryShelf: View {
    let category: ExploreCategory
    var longCards = false
    private var phoneLayout = PhonePageLayout()
    @Environment(\.openDestination) private var openDestination
    @ObservedObject private var model: ExploreCategoryModel

    init(category: ExploreCategory, longCards: Bool = false) {
        self.category = category
        self.longCards = longCards
        model = .shared(category.title)
    }

    /// Same cover size as the home shelves and radar cards.
    private var cardWidth: CGFloat { HomeLayout.coverSize }

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            SectionHeader(title: LocalizedStringKey(category.title), action: {
                openDestination(.exploreCategory(category.title))
            })
                .frame(maxWidth: .infinity, minHeight: HomeLayout.headerHeight, alignment: .leading)
                .padding(.horizontal, phoneLayout.contentInset)

            if model.items.isEmpty, let error = model.errorMessage {
                HStack(spacing: Theme.Spacing.control) {
                    Text(error).foregroundStyle(.secondary).lineLimit(2)
                    Button("重试") { Task { await model.refresh(category, force: true) } }
                }
                .font(Theme.Typography.secondary)
                .frame(maxWidth: .infinity, minHeight: 64)
                .padding(.horizontal, phoneLayout.contentInset)
            } else if model.items.isEmpty, !model.isLoading, model.isSettled {
                Text("暂无歌单")
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 120)
            } else if longCards {
                LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Spacing.control),
                                    GridItem(.flexible(), spacing: Theme.Spacing.control)],
                          spacing: Theme.Spacing.control) {
                    ForEach(Array(model.items.prefix(6))) { item in
                        NavigationLink(value: Destination.playlist(item.playlist.id)) {
                            HomeLongCard(coverURL: item.playlist.coverURL?.resizedImageURL(512),
                                         title: item.playlist.name,
                                         subtitle: item.playlist.copywriter
                                             ?? item.playlist.creator?.nickname)
                        }
                        .buttonStyle(.interactiveCard)
                    }
                }
                .padding(.horizontal, phoneLayout.contentInset)
            } else {
                HomeCoverShelf(items: model.items, loading: pageLoading, cardWidth: cardWidth) { item in
                    NavigationLink(value: Destination.playlist(item.playlist.id)) {
                        PlaylistCoverCard(playlist: item.playlist, size: cardWidth,
                                          cornerRadius: HomeLayout.coverCornerRadius, badge: item.provider) {
                            Task { await ExplorePlayback.play(item.playlist) }
                        }
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
        .accessibilityIdentifier("exploreShelf-\(category.title)")
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
    }

    private var pageLoading: HorizontalPageLoading {
        .init(hasMore: model.hasMore, isLoading: model.isLoading, error: model.errorMessage,
              loadMore: { await model.loadMore() }, revision: model.revision)
    }
}

/// The full playlist list of one 精选 category, opened from its shelf header.
struct ExploreCategoryView: View {
    let title: String
    private var phoneLayout = PhonePageLayout()
    @EnvironmentObject private var account: AccountStore
    @ObservedObject private var aggregate = AggregateMode.shared
    @ObservedObject private var catalog = ExploreCatalog.shared
    @ObservedObject private var model: ExploreCategoryModel

    init(category: String) {
        title = category
        model = .shared(category)
    }

    var body: some View {
        let category = catalog.category(titled: title) ?? ExploreCategory(title: title, sources: [])
        ScenePreservingScrollView {
            LazyVStack(alignment: .leading, spacing: Theme.Spacing.section) {
                CardGrid {
                    ForEach(Array(model.items.enumerated()), id: \.element.id) { index, item in
                        NavigationLink(value: Destination.playlist(item.playlist.id)) {
                            PlaylistCoverCard(playlist: item.playlist, badge: item.provider) {
                                Task { await ExplorePlayback.play(item.playlist) }
                            }
                        }
                        .buttonStyle(.cardPress)
                        .staggeredAppearance(index: index % 10, id: "explore-category-\(item.id)")
                    }
                }
                .padding(.horizontal, phoneLayout.contentInset)
                .pageHeaderTopPadding(8)

                if model.isLoading {
                    ProgressView().controlSize(.small)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, Theme.Spacing.phonePage)
                } else if let error = model.errorMessage {
                    ErrorStateView(message: error) { Task { await model.loadMore() } }
                } else if model.hasMore {
                    Color.clear.frame(height: 1)
                        .onAppear { Task { await model.loadMore() } }
                } else if model.items.isEmpty, model.isSettled {
                    EmptyStateView(icon: "music.note.list", title: "暂无歌单")
                        .padding(.vertical, Theme.Spacing.section)
                }

                PlayerClearanceSpacer()
            }
        }
        .navigationTitle(LocalizedStringKey(title))
        .task { await catalog.load() }
        .task(id: ExploreCategoryModel.refreshKey(of: category)) { await model.refresh(category) }
    }
}

private enum ExplorePlayback {
    @MainActor
    static func play(_ playlist: PlaylistSummary) async {
        do {
            let detail = try await MusicLibrary.playlistDetail(id: playlist.id)
            var tracks = detail.playlist.tracks
            if tracks.isEmpty {
                tracks = try await MusicLibrary.songDetails(ids: Array(detail.playlist.trackIds.prefix(500).map(\.id))).songs
            }
            guard !Task.isCancelled else { return }
            PlayerService.shared.play(tracks: tracks, source: .playlist(playlist.id),
                                      context: .playlist(id: playlist.id, name: playlist.name))
        } catch {
            ToastCenter.shared.show(error.localizedDescription)
        }
    }
}
