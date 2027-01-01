import SwiftUI

struct ArtistDetailView: View {
    let artistID: Int

    @State private var artist: ArtistSummary?
    @State private var hotSongs: [Track] = []
    @StateObject private var albumPages = HorizontalPageSource<AlbumSummary>(pageSize: 60)
    private var albums: [AlbumSummary] { albumPages.items.filter { !$0.isEPOrSingle } }
    private var epsAndSingles: [AlbumSummary] { albumPages.items.filter { $0.isEPOrSingle } }
    @State private var similar: [ArtistSummary] = []
    @State private var isFollowed = false
    @State private var isUpdatingFollow = false
    @State private var isLoadingFollow = true
    @State private var isLoading = true
    @State private var errorMessage: String?
    @State private var refreshGate = PanelRefreshGate()
    @State private var authentication: String?
    @State private var showBio = false
    @State private var featuredSavedOverrides: [Int: Bool] = [:]
    @State private var featuredSubscribingAlbumID: Int?

    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.replaceDestination) private var replaceDestination
    @EnvironmentObject private var account: AccountStore
    private var layout = ProfileDetailLayout()

    private var isCompact: Bool { layout.isCompact }

    var phoneLayout = PhonePageLayout()
    private var usesPhoneHeader: Bool { phoneLayout.isEnabled }

    /// The Apple Music-style bleeding header is a phone layout; a compact
    /// Mac window keeps the sidebar header.
    private var usesAMLayout: Bool {
        #if os(iOS)
        usesPhoneHeader
        #else
        false
        #endif
    }

    init(artistID: Int) {
        self.artistID = artistID
    }

    var body: some View {
        Group {
            if let artist {
                SongCollectionSplitPage(bleedsToTop: usesAMLayout) {
                    profileHeader(artist)
                } content: {
                    if usesAMLayout {
                        amContent(artist)
                    } else {
                        legacyContent
                    }
                }
            } else if isLoading {
                SongCollectionSplitPage {
                    loadingHeader
                } content: {
                    SkeletonView(cornerRadius: 4)
                        .frame(width: 100, height: 22)
                        .padding(.horizontal, layout.contentInset)
                        .padding(.top, usesPhoneHeader ? 0 : Theme.Spacing.small)
                        .accessibilityHidden(true)
                    MusicLibraryLoadingView(rowsPerColumn: 7,
                                            scrollsHorizontally: true,
                                            showsHorizontalPanel: false)
                }
            } else {
                ScenePreservingScrollView {
                    VStack(alignment: .leading, spacing: layout.sectionSpacing) {
                        if let errorMessage {
                            ErrorStateView(message: errorMessage) { Task { await load() } }
                                .frame(minHeight: 400)
                        }
                        PlayerClearanceSpacer()
                    }
                }
            }
        }
        .modifier(DetailArtworkBackground(artworkURL: artist?.picUrl,
                                          darkArtistBackdrop: usesAMLayout))
        .preference(key: AppPageBleedKey.self, value: usesAMLayout && artist != nil)
        .loadingCrossfade(artist == nil && isLoading)
        .musicLibraryNavigationTitle(artist?.name ?? String(localized: "歌手"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if usesAMLayout, let artist {
                #if os(iOS)
                if #available(iOS 26.0, *) {
                    // 与 AM 专辑页一致：iOS 26 交给系统 ToolbarItemGroup 生成单只共享玻璃胶囊。
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        artistShareControl(artist)
                        artistMoreControl(artist)
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        artistTopCapsule(artist)
                    }
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    artistTopCapsule(artist)
                }
                #endif
            }
        }
        .sheet(isPresented: $showBio) { artistBioSheet }
        .panelRefresh(key: "artist:\(artistID):\(account.libraryRevision):\(MusicProviderContext.shared.authenticationKey ?? "guest")") {
            await load(force: $0)
        }
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: artist == nil ? nil : errorMessage) { Task { await load() } }
        }
    }

    @ViewBuilder
    private var legacyContent: some View {
        if !hotSongs.isEmpty {
            SectionHeader(title: "热门单曲", action: {
                openDestination(.artistSection(artistID, .songs))
            })
            .padding(.horizontal, layout.contentInset)
            .padding(.top, usesPhoneHeader ? 0 : Theme.Spacing.small)
            hotSongsShelf
        }
        shelves
    }

    /// Album, single, and similar-artist shelves below the hot songs.
    @ViewBuilder
    private var shelves: some View {
        if !albums.isEmpty {
            SectionHeader(title: "专辑", action: {
                openDestination(.artistSection(artistID, .albums))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: albums.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(albums.prefix(visibleCount)) { album in albumCard(album) }
            }
        }
        if !epsAndSingles.isEmpty {
            SectionHeader(title: "EP 与单曲", action: {
                openDestination(.artistSection(artistID, .singles))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: epsAndSingles.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(epsAndSingles.prefix(visibleCount)) { album in albumCard(album) }
            }
        }
        if !similar.isEmpty {
            SectionHeader(title: "相似歌手", action: {
                openDestination(.artistSection(artistID, .similar))
            })
                .padding(.horizontal, layout.contentInset)
            ProfileDetailCoverShelf(itemCount: similar.count, resetKey: similar.first?.id) { visibleCount in
                ForEach(similar.prefix(visibleCount)) { sim in
                    NavigationLink(value: Destination.artist(sim.id)) {
                        ProfileDetailArtistCardBody(artist: sim)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
    }

    // MARK: - Apple Music artist page (phone)

    @ViewBuilder
    private func amContent(_ artist: ArtistSummary) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let featured = featuredRelease
            if let featured {
                amFeaturedCard(featured)
                    .padding(.horizontal, layout.contentInset)
                    // Header layout ends at 501pt; the page stack's 20pt gap puts
                    // this padding at the AM card's measured 525pt top edge.
                    .padding(.top, 4)
            }
            if !hotSongs.isEmpty {
                amSectionHeader("歌曲排行") {
                    openDestination(.artistSection(artistID, .songs))
                }
                .padding(.horizontal, layout.contentInset)
                .padding(.top, featured == nil ? 8 : 22)
                amTopSongsPanel(artist)
                    .padding(.top, 6)
            }
            amShelves
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func amTopSongsPanel(_ artist: ArtistSummary) -> some View {
        MusicTrackPanel(tracks: Array(hotSongs.prefix(5)),
                        scrollsHorizontally: false,
                        showsHorizontalPanel: false,
                        source: .artist(artistID),
                        context: .artist(id: artistID, name: artist.name),
                        playbackQueue: hotSongs,
                        showsLikeButton: false,
                        showsRowSeparators: true,
                        style: .artistTop,
                        rowSubtitle: { artistTopSubtitle($0) },
                        forceSingleColumn: true,
                        showsVerticalPanelPadding: false)
    }

    @ViewBuilder
    private var amShelves: some View {
        if !albums.isEmpty {
            amSectionHeader("专辑") {
                openDestination(.artistSection(artistID, .albums))
            }
            .padding(.horizontal, layout.contentInset)
            .padding(.top, 28)
            ProfileDetailCoverShelf(itemCount: albums.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(albums.prefix(visibleCount)) { album in albumCard(album) }
            }
            .padding(.top, 14)
        }
        if !epsAndSingles.isEmpty {
            amSectionHeader("EP 与单曲") {
                openDestination(.artistSection(artistID, .singles))
            }
            .padding(.horizontal, layout.contentInset)
            .padding(.top, 28)
            ProfileDetailCoverShelf(itemCount: epsAndSingles.count, resetKey: artistID, loading: albumLoading) { visibleCount in
                ForEach(epsAndSingles.prefix(visibleCount)) { album in albumCard(album) }
            }
            .padding(.top, 14)
        }
        if !similar.isEmpty {
            amSectionHeader("相似歌手") {
                openDestination(.artistSection(artistID, .similar))
            }
            .padding(.horizontal, layout.contentInset)
            .padding(.top, 28)
            ProfileDetailCoverShelf(itemCount: similar.count, resetKey: similar.first?.id) { visibleCount in
                ForEach(similar.prefix(visibleCount)) { sim in
                    NavigationLink(value: Destination.artist(sim.id)) {
                        ProfileDetailArtistCardBody(artist: sim)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.top, 14)
        }
    }

    private func amSectionHeader(_ title: LocalizedStringKey, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)
                Image(systemName: "chevron.right")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.88))
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
    }

    /// The artist's newest release, mirroring Apple Music's featured card.
    private var featuredRelease: AlbumSummary? {
        let items = albumPages.items
        guard !items.isEmpty else { return nil }
        return items.max { lhs, rhs in
            if lhs.publishTime != rhs.publishTime { return lhs.publishTime < rhs.publishTime }
            return lhs.id < rhs.id
        }
    }

    private func amFeaturedCard(_ album: AlbumSummary) -> some View {
        let dateText = releaseDateText(album)
        let saved = isFeaturedSaved(album)
        let subscribing = featuredSubscribingAlbumID == album.id
        let canCollect = provider.supports(.collectionAlbums)
        return HStack(spacing: 12) {
            NavigationLink(value: Destination.album(album.id)) {
                HStack(spacing: 12) {
                    CachedAsyncImage(url: album.picUrl?.resizedImageURL(640), animated: false)
                        .frame(width: 96, height: 96)
                        .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                        .accessibilityHidden(true)
                    VStack(alignment: .leading, spacing: 0) {
                        if let dateText {
                            Text(dateText)
                                .font(.system(size: 14, weight: .semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                        }
                        Text(album.name)
                            .font(.system(size: 20, weight: .bold))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                        Text(releaseCountText(album))
                            .font(.system(size: 14))
                            .foregroundStyle(.white.opacity(0.88))
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button { toggleFeaturedAlbum(album) } label: {
                Image(systemName: saved ? "checkmark" : "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(.white.opacity(0.18), in: Circle())
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(subscribing || !canCollect)
            .opacity(canCollect ? 1 : 0.55)
            .accessibilityLabel(saved ? String(localized: "已加入资料库，点按取消") : String(localized: "加入资料库"))
            .accessibilityValue(saved ? String(localized: "已加入") : String(localized: "未加入"))
            .accessibilityIdentifier("artistFeaturedSubscribe-\(album.id)")
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
        .background(Color.white.opacity(0.12),
                    in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
        }
    }

    private func releaseDateText(_ album: AlbumSummary) -> String? {
        guard album.publishTime > 0 else { return nil }
        let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "zh_CN")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.dateFormat = "yyyy年M月d日"
        return formatter.string(from: date)
    }

    private func releaseCountText(_ album: AlbumSummary) -> String {
        if album.size > 0 { return String(localized: "\(album.size) 首歌曲") }
        return album.isEPOrSingle ? String(localized: "单曲") : String(localized: "专辑")
    }

    private func isFeaturedSaved(_ album: AlbumSummary) -> Bool {
        if let override = featuredSavedOverrides[album.id] { return override }
        if provider == account.provider {
            return account.likedAlbums.contains { $0.id == album.id }
        }
        return AggregateCollections.shared.isCollected(album: album.id)
    }

    private func toggleFeaturedAlbum(_ album: AlbumSummary) {
        let owner = account.provider(for: album.id)
        guard owner.supports(.collectionAlbums) else {
            ToastCenter.shared.show(String(localized: "当前平台不支持收藏专辑"))
            return
        }
        guard account.isLoggedIn(on: owner) else {
            ToastCenter.shared.show(String(localized: "请先登录后再加入资料库"))
            return
        }
        guard featuredSubscribingAlbumID != album.id else { return }
        let target = !isFeaturedSaved(album)
        featuredSubscribingAlbumID = album.id
        let binding = MusicProviderContext.shared.authenticationKey
        Task {
            defer { if featuredSubscribingAlbumID == album.id { featuredSubscribingAlbumID = nil } }
            do {
                try await MusicLibrary.subscribeAlbum(id: album.id, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                featuredSavedOverrides[album.id] = target
                ToastCenter.shared.show(target ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
                await account.refreshSublists()
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    /// Apple Music 歌手页歌曲排行副标题：专辑名 · 年份。
    private func artistTopSubtitle(_ track: Track) -> String {
        let albumName = track.album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let year = albumPages.items.first { $0.id == track.album.id }?.publishYear ?? ""
        if albumName.isEmpty {
            return year.isEmpty ? track.artistNames : year
        }
        return year.isEmpty ? albumName : "\(albumName) · \(year)"
    }

    // MARK: - Top-right share / more capsule (AM proportions)

    private func artistShareText(_ artist: ArtistSummary) -> String {
        var lines = [artist.name]
        if provider == .netease, artistID > 0 {
            lines.append("https://music.163.com/#/artist?id=\(artistID)")
        }
        return lines.joined(separator: "\n")
    }

    private func artistShareGlyph(legacyHitTarget: Bool) -> some View {
        Image(systemName: "square.and.arrow.up")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: legacyHitTarget ? 44 : nil, height: legacyHitTarget ? 44 : nil)
            .contentShape(Rectangle())
    }

    private func artistMoreGlyph(legacyHitTarget: Bool) -> some View {
        Image(systemName: "ellipsis")
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: legacyHitTarget ? 44 : nil, height: legacyHitTarget ? 44 : nil)
            .contentShape(Rectangle())
    }

    @ViewBuilder
    private func artistShareControl(_ artist: ArtistSummary, legacyHitTarget: Bool = false) -> some View {
        ShareLink(item: artistShareText(artist)) {
            artistShareGlyph(legacyHitTarget: legacyHitTarget)
        }
        .accessibilityLabel("分享歌手")
        .accessibilityIdentifier("artistShare")
    }

    @ViewBuilder
    private func artistMoreControl(_ artist: ArtistSummary, legacyHitTarget: Bool = false) -> some View {
        Menu {
            if !bioText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                Button { showBio = true } label: {
                    Label("歌手简介", systemImage: "info.circle")
                }
            }
            PlatformPageMenu(page: page(artist), replace: replaceDestination)
            ShareLink(item: artistShareText(artist)) {
                Label("分享歌手", systemImage: "square.and.arrow.up")
            }
            DownloadCollectionButton(tracks: hotSongs, owner: "artist:\(artistID)",
                                     name: "\(artist.name) · 热门单曲", menuPresentation: true)
        } label: {
            artistMoreGlyph(legacyHitTarget: legacyHitTarget)
        }
        .preparesPlatforms(of: page(artist))
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("artistMoreActions")
    }

    @ViewBuilder
    private func artistTopCapsule(_ artist: ArtistSummary) -> some View {
        HStack(spacing: 0) {
            artistShareControl(artist, legacyHitTarget: true)
            artistMoreControl(artist, legacyHitTarget: true)
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .foregroundStyle(.white)
        .padding(.horizontal, 8)
        .frame(height: 44)
        .compatSingleGlass(in: Capsule())
    }

    private var bioText: String {
        artist?.briefDesc?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }

    private var artistBioSheet: some View {
        NavigationStack {
            ScenePreservingScrollView {
                Text(bioText.isEmpty ? String(localized: "暂无歌手简介") : bioText)
                    .font(.body)
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(Theme.Spacing.phonePage)
            }
            .navigationTitle(bioText.isEmpty ? String(localized: "歌手简介") : (artist?.name ?? String(localized: "歌手简介")))
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { showBio = false }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
        #endif
    }

    private func amArtistActions(_ artist: ArtistSummary) -> some View {
        let canSave = provider.supports(.collectionArtists) && account.isLoggedIn(on: provider) && !isLoadingFollow
        return HStack(spacing: 24) {
            Button { showBio = true } label: {
                Image(systemName: "info")
                    .font(.system(size: 22, weight: .semibold))
                    .frame(width: 48, height: 48)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .accessibilityLabel("歌手简介")
            .accessibilityIdentifier("artistInfo")

            Button {
                player.play(tracks: hotSongs, source: .artist(artistID),
                            context: .artist(id: artistID, name: artist.name))
            } label: {
                AMArtistPlayGlyph()
                    .frame(width: 72, height: 72)
            }
            .buttonStyle(AMArtistPlayButtonStyle())
            .disabled(hotSongs.isEmpty)
            .accessibilityLabel("播放")
            .accessibilityIdentifier("artistPlayAll")

            Button(action: toggleFollow) {
                Image(systemName: isFollowed ? "star.fill" : "star")
                    .font(.system(size: 23, weight: .medium))
                    .frame(width: 48, height: 48)
                    .compatGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(.white)
            .disabled(!canSave || isUpdatingFollow)
            .opacity(canSave ? 1 : 0.55)
            .accessibilityLabel(isFollowed ? String(localized: "取消关注歌手") : String(localized: "关注歌手"))
            .accessibilityIdentifier("artistFollow")
        }
        .frame(maxWidth: .infinity)
    }

    private var albumLoading: HorizontalPageLoading {
        albumPages.loading { limit, offset in
            let result = try await MusicLibrary.artistAlbums(id: artistID, limit: limit, offset: offset)
            return HorizontalRemotePage(items: result.hotAlbums,
                                        hasMore: result.more ?? (result.hotAlbums.count == limit))
        }
    }

    private var hotSongsShelf: some View {
        // A paged horizontal shelf on every width, like the album shelves below.
        MusicTrackPanel(tracks: hotSongs, scrollsHorizontally: true,
                        showsHorizontalPanel: false, source: .artist(artistID),
                                  context: artist.map { .artist(id: artistID, name: $0.name) })
    }

    private var provider: MusicProvider { account.provider(for: artistID) }

    private func load(force: Bool = true) async {
        guard !isUpdatingFollow else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        if authentication != binding {
            authentication = binding; isFollowed = false; similar = []
            featuredSavedOverrides = [:]
            albumPages.replace([], hasMore: false)
        }
        let key = "\(artistID):\(binding ?? "guest"):\(account.libraryRevision)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        var success = false
        albumPages.invalidate()
        isLoading = artist == nil
        isLoadingFollow = true
        defer {
            if refreshGate.isCurrent(ticket) { isLoading = false; isLoadingFollow = false }
            refreshGate.finish(ticket, success: success)
        }
        errorMessage = nil
        do {
            let response = try await MusicLibrary.artist(id: artistID)
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            artist = response.artist
            hotSongs = response.hotSongs
            isFollowed = response.artist.followed || account.likedArtists.contains { $0.id == artistID }
            isLoading = false

            if let following = provider.platform as? any PlatformArtistFollowState, account.isLoggedIn(on: provider) {
                let followed = try? await MusicProviderContext.scope(provider) { try await following.isArtistFollowed(id: artistID) }
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                if let followed { isFollowed = followed }
            } else if provider == account.provider, account.isLoggedIn {
                await account.refreshSublists(force: force)
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                isFollowed = account.likedArtists.contains {
                    $0.id == artistID || (provider.descriptor.followsArtistsByName && $0.name == response.artist.name)
                } || response.artist.followed
            }
            isLoadingFollow = false

            do {
                let result = try await MusicLibrary.artistAlbums(id: artistID, limit: 60)
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                albumPages.replace(result.hotAlbums, hasMore: result.more ?? (result.hotAlbums.count == 60))
            }
            catch { errorMessage = error.localizedDescription }
            if account.isLoggedIn(on: provider) && provider.supports(.similarArtists) {
                if let result = try? await MusicLibrary.similarArtists(id: artistID) {
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    similar = result
                }
            } else { similar = [] }
            success = refreshGate.accepts(ticket) && binding == MusicProviderContext.shared.authenticationKey
        } catch {
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            isLoading = false
            errorMessage = error.localizedDescription
        }
    }

    @ViewBuilder
    private func profileHeader(_ artist: ArtistSummary) -> some View {
        if usesAMLayout {
            // Apple Music 歌手页实机：1:1 方形头图从屏幕顶部铺满，底部溶入暗紫灰底色；
            // 34pt 居中大标题压在头图底缘，无歌曲/专辑数量行；下方 48/72/48 三圆按钮，
            // 再下依次为最新发行玻璃卡与「歌曲排行」竖排列表。
            AMArtistHeader(artworkURL: artist.picUrl, title: artist.name) {
                CachedAsyncImage(url: artist.picUrl?.resizedImageURL(1536), animated: false)
                    .accessibilityHidden(true)
            } actions: {
                amArtistActions(artist)
            }
        } else {
            detailHeader(artist)
        }
    }

    private func detailHeader(_ artist: ArtistSummary) -> some View {
        PlaylistDetailHero(
            artworkURL: artist.picUrl,
            title: artist.name,
            subtitle: String(localized: "歌手"),
            avatarURL: nil,
            metadataText: catalogText(artist),
            showsAvatar: false
        ) {
            detailActions(artist)
        }
    }

    /// The artist's whole catalog where the platform counts it, else the songs shown here.
    private func catalogText(_ artist: ArtistSummary) -> String {
        if artist.musicSize > 0, artist.albumSize > 0 {
            return String(localized: "\(artist.musicSize) 首歌曲 · \(artist.albumSize) 张专辑")
        }
        if artist.musicSize > 0 { return String(localized: "\(artist.musicSize) 首歌曲") }
        return String(localized: "\(hotSongs.count) 首热门歌曲")
    }

    private func page(_ artist: ArtistSummary) -> PlatformPage {
        .artist(artist, id: artistID, provider: provider)
    }

    private func detailActions(_ artist: ArtistSummary, horizontalPadding: CGFloat? = nil) -> some View {
        PlaylistPrimaryActions(
            isSaved: isFollowed,
            canSave: provider.supports(.collectionArtists) && account.isLoggedIn(on: provider) && !isLoadingFollow,
            canPlay: !hotSongs.isEmpty,
            isSaving: isUpdatingFollow,
            onToggleSaved: toggleFollow,
            onPlayAll: {
                player.play(tracks: hotSongs, source: .artist(artistID),
                            context: .artist(id: artistID, name: artist.name))
            },
            saveAccessibilityLabel: isFollowed ? String(localized: "取消关注歌手") : String(localized: "关注歌手"),
            saveAccessibilityIdentifier: "artistFollow",
            horizontalPadding: horizontalPadding
        ) {
            Menu {
                PlatformPageMenu(page: page(artist), replace: replaceDestination)
                DownloadCollectionButton(tracks: hotSongs, owner: "artist:\(artistID)",
                                         name: "\(artist.name) · 热门单曲", menuPresentation: true)
            } label: { PlaylistMoreLabel() }
            .preparesPlatforms(of: page(artist))
            .accessibilityLabel("更多操作")
            .accessibilityIdentifier("artistMoreActions")
        }
    }
    private func albumCard(_ album: AlbumSummary) -> some View {
        NavigationLink(value: Destination.album(album.id)) {
            CoverCardBody(
                coverURL: album.picUrl?.resizedImageURL(384),
                title: album.name,
                subtitle: album.publishYear
            )
        }
        .buttonStyle(.interactiveCard)
    }

    private func toggleFollow() {
        guard !isUpdatingFollow, !isLoadingFollow, account.isLoggedIn(on: provider) else { return }
        refreshGate.invalidate()
        isUpdatingFollow = true
        let target = !isFollowed
        let binding = MusicProviderContext.shared.authenticationKey
        Task {
            defer { isUpdatingFollow = false }
            do {
                try await MusicLibrary.subscribeArtist(id: artistID, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                isFollowed = target
                ToastCenter.shared.show(isFollowed ? String(localized: "已关注歌手") : String(localized: "已取消关注"))
                await account.refreshSublists()
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    private var loadingHeader: some View {
        MusicLibraryHeaderSkeleton(artistHero: true)
    }
}


enum ArtistSection: String, Hashable {
    case songs, albums, singles, similar

    var title: String {
        switch self {
        case .songs: return String(localized: "热门单曲")
        case .albums: return String(localized: "专辑")
        case .singles: return String(localized: "EP 与单曲")
        case .similar: return String(localized: "相似歌手")
        }
    }
}

struct ArtistSectionView: View {
    let artistID: Int
    let section: ArtistSection
    @State private var artistName: String?
    @State private var songs: [Track] = []
    @State private var albums: [AlbumSummary] = []
    @State private var artists: [ArtistSummary] = []
    @State private var offset = 0
    @State private var hasMore = true
    @State private var isLoading = false
    @State private var didLoad = false
    @State private var error: String?

    var body: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.section) {
                if section == .songs {
                    MusicTrackPanel(tracks: songs, source: .artist(artistID),
                                    context: artistName.map { .artist(id: artistID, name: $0) })
                } else {
                    CardGrid {
                        if section == .similar {
                            ForEach(artists) { artist in
                                NavigationLink(value: Destination.artist(artist.id)) {
                                    ProfileDetailArtistCardBody(artist: artist)
                                }.buttonStyle(.interactiveCard)
                            }
                        } else {
                            ForEach(albums) { album in
                                NavigationLink(value: Destination.album(album.id)) {
                                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384),
                                                  title: album.name, subtitle: album.publishYear)
                                }.buttonStyle(.interactiveCard)
                            }
                        }
                    }.padding(.horizontal, Theme.Layout.contentInset)
                }
                if isLoading {
                    if section == .songs {
                        MusicLibraryLoadingView(rowsPerColumn: songs.isEmpty ? 6 : 2)
                    } else {
                        MusicLibraryCardLoadingView()
                    }
                } else if let error {
                    ErrorStateView(message: error) { Task { await loadMore() } }
                } else if hasMore {
                    Button("加载更多") { Task { await loadMore() } }
                        .frame(maxWidth: .infinity, minHeight: 44)
                } else if songs.isEmpty && albums.isEmpty && artists.isEmpty {
                    Text("暂无内容").foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity)
                }
                PlayerClearanceSpacer()
            }.padding(.top, Theme.Spacing.component)
        }
        .navigationTitle(section.title)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task { if !didLoad { await loadMore() } }
    }

    @MainActor
    private func loadMore() async {
        guard !isLoading else { return }
        isLoading = true
        error = nil
        defer { isLoading = false }
        do {
            switch section {
            case .songs:
                let owner = AccountStore.shared.provider(for: artistID)
                if let catalog = owner.platform as? any PlatformArtistTracks {
                    let page = try await MusicProviderContext.scope(owner) {
                        try await catalog.artistTracks(id: artistID, limit: 50, offset: offset)
                    }
                    try Task.checkCancellation()
                    artistName = page.name
                    songs += page.tracks
                    offset += page.tracks.count
                    hasMore = page.hasMore && !page.tracks.isEmpty
                } else {
                    let result = try await MusicLibrary.artist(id: artistID)
                    try Task.checkCancellation()
                    artistName = result.artist.name
                    songs = result.hotSongs
                    hasMore = false
                }
            case .similar:
                let result = try await MusicLibrary.similarArtists(id: artistID)
                try Task.checkCancellation()
                artists = result
                hasMore = false
            case .albums, .singles:
                let result = try await MusicLibrary.artistAlbums(id: artistID, limit: 60, offset: offset)
                try Task.checkCancellation()
                let existing = Set(albums.map(\.id))
                albums += result.hotAlbums.filter {
                    !existing.contains($0.id) && (section == .albums ? !$0.isEPOrSingle : $0.isEPOrSingle)
                }
                offset += result.hotAlbums.count
                hasMore = !result.hotAlbums.isEmpty && (result.more ?? (result.hotAlbums.count == 60))
            }
            didLoad = true
        } catch {
            if !Task.isCancelled { self.error = error.localizedDescription }
        }
    }
}


// MARK: - Apple Music artist header / play glyph

/// Apple Music 歌手页头图：430pt 宽设备上 1:1 方形头图贴屏幕顶，底部溶入
/// 深色取色底；34pt 粗体居中标题压到头图底缘（底 padding 16pt），下方直接
/// 接 48/72/48 三圆按钮（无元信息行、无顶部暗角、无 72pt 色带尾巴）。
private struct AMArtistHeader<Artwork: View, Actions: View>: View {
    var artworkURL: String? = nil
    let title: String
    @ViewBuilder var artwork: () -> Artwork
    @ViewBuilder var actions: () -> Actions

    @State private var availableWidth: CGFloat = 430
    @State private var derivedBase: Color?
    @State private var overscroll: CGFloat = 0

    /// Matches DetailArtworkBackground.artistHeaderFallback (sampled AM header base).
    private static var fallbackBase: Color {
        Color(.sRGB, red: 0.46, green: 0.447, blue: 0.475, opacity: 1)
    }
    private var base: Color { derivedBase ?? Self.fallbackBase }
    private var artworkHeight: CGFloat { availableWidth }
    private var artworkZoom: CGFloat {
        (artworkHeight + overscroll) / max(1, artworkHeight)
    }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                artwork()
                    .frame(width: availableWidth, height: artworkHeight)
                    .clipped()
                    .scaleEffect(artworkZoom, anchor: .bottom)

                // Photo dissolves into the dark derived base; sampled edges stay
                // visible behind the title (~15% photo at 0.9 height) and reach
                // the solid base exactly at the artwork bottom seam.
                LinearGradient(stops: [
                    .init(color: .clear, location: 0.0),
                    .init(color: .clear, location: 0.30),
                    .init(color: base.opacity(0.32), location: 0.56),
                    .init(color: base.opacity(0.70), location: 0.78),
                    .init(color: base.opacity(0.92), location: 0.92),
                    .init(color: base, location: 1.0)
                ], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)

                Text(title)
                    .font(.system(size: 34, weight: .bold))
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)
                    .accessibilityAddTraits(.isHeader)
                    .appMainTitle()
                    .padding(.horizontal, 20)
                    .padding(.bottom, 16)
                    .frame(maxWidth: .infinity)
            }
            .frame(width: availableWidth, height: artworkHeight)

            // Side circles 48pt / play 72pt centers 24pt apart; measured AM
            // centers sit 1.2pt above the artwork seam at 430pt width.
            actions()
                .padding(.top, -1)
                .frame(maxWidth: .infinity)
        }
        .frame(maxWidth: .infinity)
        .foregroundStyle(.white)
        .environment(\.colorScheme, .dark)
        .background {
            GeometryReader { geometry in
                Color.clear
                    .onAppear { availableWidth = geometry.size.width }
                    .onChange(of: geometry.size.width) { availableWidth = $0 }
            }
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.frame(in: .global).minY
        } action: { minY in
            let pull = max(0, minY)
            if abs(pull - overscroll) > 0.5 { overscroll = pull }
        }
        .task(id: artworkURL) {
            guard let artworkURL, let url = URL(string: artworkURL),
                  let assets = await DetailArtworkProvider.shared.assets(for: url),
                  !Task.isCancelled else { return }
            withAnimation(.easeInOut(duration: 0.45)) {
                derivedBase = assets.readableBase(targetLuminance: 0.18)
            }
        }
    }
}

/// AM 实拍：白色圆底上的播放三角是透出页面底色的镂空，而非纯黑图标。
private struct AMArtistPlayGlyph: View {
    var body: some View {
        ZStack {
            Circle().fill(.white)
            Image(systemName: "play.fill")
                .font(.system(size: 30, weight: .semibold))
                .foregroundStyle(.black)
                .blendMode(.destinationOut)
        }
        .compositingGroup()
        .accessibilityHidden(true)
    }
}

private struct AMArtistPlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Circle())
    }
}
