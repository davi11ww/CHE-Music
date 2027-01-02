import SwiftUI
import Foundation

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
    /// Apple Music catalog metadata for this artist (storefront top songs and
    /// latest release). Used only by the phone Apple Music layout; absent until
    /// the lookup succeeds, in which case the provider metadata below remains
    /// the fallback.
    @State private var amTopSongs: [AMArtistTopSong] = []
    @State private var amLatestRelease: AMArtistLatestRelease?
    @State private var featuredHydratedAlbum: AlbumSummary?
    /// Per-section failure text for the phone Apple Music layout. Kept apart
    /// from `errorMessage` (which replaces the whole page when no artist could
    /// be loaded) so a failed release/album request shows an inline retry card
    /// instead of silently dropping the card or leaving an empty gap.
    @State private var hotSongsError: String?
    @State private var albumSectionError: String?
    @State private var isRefreshing = false
    @State private var isManualRetry = false
    /// Dynamic toolbar appearance resolved from the hero artwork pixels behind
    /// the top bar; default dark/white ink matches the dark fallback backdrop.
    @State private var artistToolbarScheme: ColorScheme = .dark
    @State private var artistChromeProfile: ArtistBackdropChromeProfile = .empty

    /// Apple Music artist id resolved by `AMArtistCatalogLookup`; only the
    /// phone AM layout asks for the public artist page's motion background.
    @State private var appleArtistID: String?
    @StateObject private var artistMotion = ArtistMotionBackdropModel()
    @State private var isPageVisible = false
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservedObject private var settings = SettingsManager.shared

    private let player = PlayerService.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.replaceDestination) private var replaceDestination
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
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
                SongCollectionSplitPage(bleedsToTop: usesAMLayout, hidesTopScrollEdge: usesAMLayout) {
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
        .modifier(DetailArtworkBackground(artworkURL: artistBackdropArtworkURL,
                                          fallbackArtworkURL: artist?.picUrl,
                                          darkArtistBackdrop: usesAMLayout))
        .onPreferenceChange(ArtistBackdropChromeProfileKey.self) { profile in
            if profile != artistChromeProfile { artistChromeProfile = profile }
        }
        .task(id: artistMotionTaskKey) {
            guard artistMotionAllowed, let id = appleArtistID else {
                artistMotion.clear()
                return
            }
            await artistMotion.load(appleArtistID: id)
        }
        .onAppear { isPageVisible = true }
        .onDisappear {
            isPageVisible = false
            artistMotion.markVideoHidden()
        }
        .onChange(of: scenePhase) { phase in
            if phase != .active { artistMotion.markVideoHidden() }
        }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        #endif
        .modifier(ArtistAMChrome(active: usesAMLayout,
                                 scheme: artistToolbarScheme,
                                 ink: artistToolbarInk))
        .preference(key: AppPageBleedKey.self, value: usesAMLayout && artist != nil)
        .preference(key: AppPageTopScrollEdgeHiddenKey.self, value: usesAMLayout && artist != nil)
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
                        artistShareControl(artist, ink: artistToolbarInk)
                        artistMoreControl(artist, ink: artistToolbarInk)
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        artistTopCapsule(artist, ink: artistToolbarInk, scheme: artistToolbarScheme)
                    }
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    artistTopCapsule(artist, ink: artistToolbarInk, scheme: artistToolbarScheme)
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
            amFeaturedSection(artist)
            amTopSongsSection(artist)
            amShelves
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder
    private func amFeaturedSection(_ artist: ArtistSummary) -> some View {
        if let featured = amFeaturedContent {
            amFeaturedCard(featured, artist: artist)
                .padding(.horizontal, layout.contentInset)
                // Header layout ends at 501pt; the page stack's 20pt gap puts
                // this padding at the AM card's measured 525pt top edge.
                .padding(.top, 4)
        } else if isRefreshing || isLoading {
            amFeaturedLoadingCard
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 4)
        } else if let message = albumSectionError {
            amSectionStatusCard(icon: "exclamationmark.triangle",
                                title: String(localized: "最新发行加载失败"),
                                message: message,
                                identifier: "artistFeaturedError",
                                retryIdentifier: "artistFeaturedRetry")
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 4)
        } else {
            amSectionStatusCard(icon: "sparkles",
                                title: String(localized: "暂无最新发行"),
                                message: String(localized: "该歌手暂时没有可显示的专辑或单曲"),
                                identifier: "artistFeaturedEmpty",
                                retryIdentifier: "artistFeaturedRetry")
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 4)
        }
    }

    @ViewBuilder
    private func amTopSongsSection(_ artist: ArtistSummary) -> some View {
        amSectionHeader("歌曲排行") {
            openDestination(.artistSection(artistID, .songs))
        }
        .padding(.horizontal, layout.contentInset)
        .padding(.top, 22)

        if !hotSongs.isEmpty {
            amTopSongsPanel(artist)
                .padding(.top, 10)
        } else if isRefreshing || isLoading {
            amSongRowsLoading
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 10)
        } else if let message = hotSongsError ?? errorMessage {
            amSectionStatusCard(icon: "music.note.list",
                                title: String(localized: "歌曲加载失败"),
                                message: message,
                                identifier: "artistSongsError",
                                retryIdentifier: "artistSongsRetry")
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 10)
        } else {
            amSectionStatusCard(icon: "music.note",
                                title: String(localized: "暂无热门歌曲"),
                                message: String(localized: "该歌手暂时没有可显示的歌曲"),
                                identifier: "artistSongsEmpty",
                                retryIdentifier: "artistSongsRetry")
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 10)
        }
    }

    private func amTopSongsPanel(_ artist: ArtistSummary) -> some View {
        let visible = Array(orderedHotSongs.prefix(5))
        return MusicTrackPanel(tracks: visible,
                               scrollsHorizontally: false,
                               showsHorizontalPanel: false,
                               source: .artist(artistID),
                               context: .artist(id: artistID, name: artist.name),
                               playbackQueue: orderedHotSongs,
                               showsLikeButton: false,
                               showsRowSeparators: true,
                               style: .artistTop,
                               rowTitle: { artistTopTitle($0) },
                               rowSubtitle: { artistTopSubtitle($0) },
                               rowIsExplicit: { artistTopIsExplicit($0) },
                               forceSingleColumn: true,
                               showsVerticalPanelPadding: false)
            .accessibilityIdentifier("artistTopSongsPanel")
    }

    @ViewBuilder
    private var amShelves: some View {
        if let message = albumSectionError, amFeaturedContent != nil || !albumPages.items.isEmpty {
            amAlbumRefreshFailureStrip(message)
                .padding(.horizontal, layout.contentInset)
                .padding(.top, 12)
        }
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

    private var amFeaturedLoadingCard: some View {
        HStack(spacing: 12) {
            SkeletonView(cornerRadius: Theme.Radius.standard)
                .frame(width: 96, height: 96)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 8) {
                SkeletonView(cornerRadius: 4).frame(width: 96, height: 14)
                SkeletonView(cornerRadius: 4).frame(height: 18)
                SkeletonView(cornerRadius: 4).frame(width: 72, height: 13)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            ProgressView()
                .controlSize(.regular)
                .tint(.white)
        }
        .padding(12)
        .frame(maxWidth: .infinity, minHeight: 120, alignment: .leading)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 22, style: .continuous)
                .strokeBorder(Color.white.opacity(0.08), lineWidth: 0.5)
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载最新发行")
        .accessibilityIdentifier("artistFeaturedLoading")
    }

    private var amSongRowsLoading: some View {
        VStack(spacing: 0) {
            ForEach(0..<3, id: \.self) { _ in
                HStack(spacing: 12) {
                    SkeletonView(cornerRadius: Theme.Radius.small)
                        .frame(width: 48, height: 48)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonView(cornerRadius: 4).frame(height: 15).frame(maxWidth: 190, alignment: .leading)
                        SkeletonView(cornerRadius: 4).frame(height: 12).frame(maxWidth: 128, alignment: .leading)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.horizontal, Theme.Layout.trackRowHorizontalInset)
                .frame(height: 56)
            }
        }
        .allowsHitTesting(false)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("正在加载歌曲")
        .accessibilityIdentifier("artistSongsLoading")
    }

    private func amSectionStatusCard(icon: String,
                                     title: String,
                                     message: String?,
                                     identifier: String,
                                     retryIdentifier: String) -> some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white.opacity(0.92))
                .frame(width: 36, height: 36)
                .background(.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
                if let message, !message.isEmpty {
                    Text(message)
                        .font(.system(size: 13))
                        .foregroundStyle(.white.opacity(0.74))
                        .lineLimit(2)
                }
            }
            Spacer(minLength: 8)
            Button(action: manualRetry) {
                Text("重试")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .frame(height: 34)
                    .background(.white.opacity(0.16), in: Capsule())
                    .frame(minWidth: 64, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isManualRetry)
            .accessibilityLabel("重试加载")
            .accessibilityIdentifier(retryIdentifier)
        }
        .padding(14)
        .frame(maxWidth: .infinity, minHeight: 72, alignment: .leading)
        .background(Color.white.opacity(0.10), in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(identifier)
    }

    private func amAlbumRefreshFailureStrip(_ message: String) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.white.opacity(0.85))
                .accessibilityHidden(true)
            Text("专辑刷新失败：\(message)")
                .font(.system(size: 13))
                .foregroundStyle(.white.opacity(0.82))
                .lineLimit(1)
            Spacer(minLength: 8)
            Button(action: manualRetry) {
                Text("重试")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .background(.white.opacity(0.16), in: Capsule())
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(isManualRetry)
            .accessibilityIdentifier("artistAlbumsRetry")
        }
        .padding(.leading, 12)
        .padding(.trailing, 4)
        .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
        .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("artistAlbumsError")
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
    /// Provider order is kept when timestamps are missing instead of sorting a
    /// page of zero timestamps by local album id (which used to surface an
    /// older album such as Wicked Games as "latest").
    private var featuredRelease: AlbumSummary? {
        let items = albumPages.items
        guard !items.isEmpty else { return nil }
        if let dated = items.filter({ $0.publishTime > 0 }).max(by: { lhs, rhs in
            if lhs.publishTime != rhs.publishTime { return lhs.publishTime < rhs.publishTime }
            return lhs.id < rhs.id
        }) {
            return dated
        }
        return items.first
    }

    private struct ArtistFeaturedRelease {
        let title: String
        let dateText: String?
        let countText: String
        let artworkURL: URL?
        let albumID: Int?
    }

    private var amFeaturedContent: ArtistFeaturedRelease? {
        if let latest = amLatestRelease {
            let local = localAlbum(matching: latest)
            return ArtistFeaturedRelease(
                title: latest.name,
                dateText: AMArtistTopOrdering.chineseDate(fromAppleDate: latest.releaseDate)
                    ?? local.flatMap { releaseDateText($0) },
                countText: latest.countText,
                artworkURL: local?.picUrl?.resizedImageURL(640)
                    ?? latest.artworkURL.flatMap(URL.init(string:)),
                albumID: local?.id
            )
        }
        if let album = featuredHydratedAlbum ?? featuredRelease {
            return ArtistFeaturedRelease(
                title: album.name,
                dateText: releaseDateText(album),
                countText: releaseCountText(album),
                artworkURL: album.picUrl?.resizedImageURL(640),
                albumID: album.id
            )
        }
        return nil
    }

    private func localAlbum(matching latest: AMArtistLatestRelease) -> AlbumSummary? {
        let key = AMArtistTopOrdering.normalizedAlbum(latest.name)
        guard !key.isEmpty else { return nil }
        if let exact = albumPages.items.first(where: {
            AMArtistTopOrdering.normalizedAlbum($0.name) == key
        }) {
            return exact
        }
        // Apple's latest release often carries a bracketed soundtrack /
        // edition subtitle while the provider album title is only the base
        // name (or vice versa). Matching the normalized base title keeps the
        // card a real album link instead of silently degrading to a dead view.
        let base = AMArtistTopOrdering.normalizedAlbumBase(latest.name)
        guard base.count >= 2 else { return nil }
        return albumPages.items
            .filter { AMArtistTopOrdering.normalizedAlbumBase($0.name) == base }
            .max(by: { lhs, rhs in
                if lhs.publishTime != rhs.publishTime { return lhs.publishTime < rhs.publishTime }
                return lhs.id < rhs.id
            })
    }

    private func featuredSearchQuery(_ featured: ArtistFeaturedRelease, artist: ArtistSummary) -> String {
        let title = featured.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = artist.name.trimmingCharacters(in: .whitespacesAndNewlines)
        return [name, title].filter { !$0.isEmpty }.joined(separator: " ")
    }

    private func amFeaturedCard(_ featured: ArtistFeaturedRelease, artist: ArtistSummary) -> some View {
        let saved = featured.albumID.map { isFeaturedSaved($0) } ?? false
        let subscribing = featured.albumID == featuredSubscribingAlbumID
        let canCollect = provider.supports(.collectionAlbums)
        let mainContent = HStack(spacing: 12) {
            CachedAsyncImage(url: featured.artworkURL, animated: false)
                .frame(width: 96, height: 96)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                if let dateText = featured.dateText {
                    Text(dateText)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                }
                Text(featured.title)
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(2)
                    .truncationMode(.tail)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                Text(featured.countText)
                    .font(.system(size: 14))
                    .foregroundStyle(.white.opacity(0.88))
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)

        return HStack(spacing: 12) {
            Group {
                if let albumID = featured.albumID {
                    NavigationLink(value: Destination.album(albumID)) {
                        mainContent
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("打开专辑：\(featured.title)"))
                    .accessibilityIdentifier("artistFeaturedAlbumLink")
                } else {
                    // Catalog-only latest release (not present in the local
                    // provider): never leave the card dead. Tapping opens
                    // search for this artist + release so the user reaches
                    // real content instead of getting no response.
                    Button {
                        openDestination(.search(featuredSearchQuery(featured, artist: artist)))
                    } label: {
                        mainContent
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(Text("搜索专辑：\(featured.title)"))
                    .accessibilityIdentifier("artistFeaturedSearchLink")
                }
            }

            Button { toggleFeaturedAlbum(id: featured.albumID) } label: {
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
            .accessibilityIdentifier("artistFeaturedSubscribe-\(featured.albumID.map(String.init) ?? "catalog")")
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

    private func isFeaturedSaved(_ albumID: Int) -> Bool {
        if let override = featuredSavedOverrides[albumID] { return override }
        if provider == account.provider {
            return account.likedAlbums.contains { $0.id == albumID }
        }
        return AggregateCollections.shared.isCollected(album: albumID)
    }

    private func toggleFeaturedAlbum(id albumID: Int?) {
        guard let albumID else {
            ToastCenter.shared.show(String(localized: "当前平台暂未收录该专辑"))
            return
        }
        let owner = account.provider(for: albumID)
        guard owner.supports(.collectionAlbums) else {
            ToastCenter.shared.show(String(localized: "当前平台不支持收藏专辑"))
            return
        }
        guard account.isLoggedIn(on: owner) else {
            ToastCenter.shared.show(String(localized: "请先登录后再加入资料库"))
            return
        }
        guard featuredSubscribingAlbumID != albumID else { return }
        let target = !isFeaturedSaved(albumID)
        featuredSubscribingAlbumID = albumID
        let binding = MusicProviderContext.shared.authenticationKey
        Task {
            defer { if featuredSubscribingAlbumID == albumID { featuredSubscribingAlbumID = nil } }
            do {
                try await MusicLibrary.subscribeAlbum(id: albumID, subscribe: target)
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                featuredSavedOverrides[albumID] = target
                ToastCenter.shared.show(target ? String(localized: "已收藏专辑") : String(localized: "已取消收藏"))
                await account.refreshSublists()
            } catch {
                guard binding == MusicProviderContext.shared.authenticationKey else { return }
                ToastCenter.shared.show(error.localizedDescription)
            }
        }
    }

    // MARK: - Artist top-song ordering / subtitles (AM catalog + provider fallback)

    private var orderedHotSongs: [Track] {
        guard !amTopSongs.isEmpty else { return hotSongs }
        return AMArtistTopOrdering.order(hotSongs, following: amTopSongs)
    }

    private func matchedAMTopSong(for track: Track) -> AMArtistTopSong? {
        guard !amTopSongs.isEmpty else { return nil }
        return amTopSongs.first { AMArtistTopOrdering.matches(song: $0, track: track) }
    }

    private func artistTopTitle(_ track: Track) -> String {
        let raw = matchedAMTopSong(for: track)?.name ?? track.name
        let cleaned = AMArtistTopOrdering.strippingExplicitSuffix(raw)
        return cleaned.isEmpty ? track.name : cleaned
    }

    private func artistTopIsExplicit(_ track: Track) -> Bool {
        if track.isExplicit { return true }
        guard let rating = matchedAMTopSong(for: track)?.contentRating?.lowercased() else { return false }
        return rating == "explicit"
    }

    /// Apple Music 歌手页歌曲排行副标题：专辑名 · 年份。
    private func artistTopSubtitle(_ track: Track) -> String {
        if let song = matchedAMTopSong(for: track) {
            let albumName = AMArtistTopOrdering.strippingExplicitSuffix(song.albumName)
            let year = song.yearText ?? localReleaseYear(track)
            if albumName.isEmpty {
                return year.isEmpty ? track.artistNames : year
            }
            return year.isEmpty ? albumName : "\(albumName) · \(year)"
        }
        let albumName = AMArtistTopOrdering.strippingExplicitSuffix(track.album.name)
        let year = localReleaseYear(track)
        if albumName.isEmpty {
            return year.isEmpty ? track.artistNames : year
        }
        return year.isEmpty ? albumName : "\(albumName) · \(year)"
    }

    private func localReleaseYear(_ track: Track) -> String {
        let album = albumPages.items.first { $0.id == track.album.id }
            ?? (featuredHydratedAlbum?.id == track.album.id ? featuredHydratedAlbum : nil)
        guard let year = album?.publishYear, !year.isEmpty else { return "" }
        return year.hasSuffix("年") ? year : "\(year)年"
    }

    // MARK: - Top-right share / more capsule (AM proportions)

    private var artistToolbarInk: Color {
        artistToolbarScheme == .dark ? .white : .black
    }

    private func artistShareText(_ artist: ArtistSummary) -> String {
        var lines = [artist.name]
        if provider == .netease, artistID > 0 {
            lines.append("https://music.163.com/#/artist?id=\(artistID)")
        }
        return lines.joined(separator: "\n")
    }

    /// Mirrors AlbumDetailView's measured toolbar glyph contract: a 22×22
    /// equal canvas on iOS 26 so ShareLink and Menu labels get the same system
    /// hit cell inside the shared glass capsule (a nested 44×44 frame would
    /// double the system padding), and a real 44×44 cell in the legacy
    /// custom capsule. The share symbol's square box sits visually ~1pt lower
    /// than the dots, so both go through this helper with the same optical
    /// alignment rule.
    private func artistToolbarGlyph(_ systemName: String,
                                    ink: Color,
                                    legacyHitTarget: Bool,
                                    opticalOffsetY: CGFloat = 0) -> some View {
        Image(systemName: systemName)
            .font(.system(size: 17, weight: .semibold))
            .foregroundStyle(ink)
            .frame(width: 22, height: 22)
            .offset(y: opticalOffsetY)
            .frame(width: legacyHitTarget ? 44 : 22,
                   height: legacyHitTarget ? 44 : 22)
            .contentShape(Rectangle())
    }

    private func artistShareGlyph(legacyHitTarget: Bool, ink: Color) -> some View {
        artistToolbarGlyph("square.and.arrow.up",
                           ink: ink,
                           legacyHitTarget: legacyHitTarget,
                           opticalOffsetY: -1)
    }

    private func artistMoreGlyph(legacyHitTarget: Bool, ink: Color) -> some View {
        artistToolbarGlyph("ellipsis",
                           ink: ink,
                           legacyHitTarget: legacyHitTarget)
    }

    @ViewBuilder
    private func artistShareControl(_ artist: ArtistSummary,
                                    legacyHitTarget: Bool = false,
                                    ink: Color) -> some View {
        ShareLink(item: artistShareText(artist)) {
            artistShareGlyph(legacyHitTarget: legacyHitTarget, ink: ink)
        }
        .accessibilityLabel("分享歌手")
        .accessibilityIdentifier("artistShare")
    }

    @ViewBuilder
    private func artistMoreControl(_ artist: ArtistSummary,
                                   legacyHitTarget: Bool = false,
                                   ink: Color) -> some View {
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
            artistMoreGlyph(legacyHitTarget: legacyHitTarget, ink: ink)
        }
        .preparesPlatforms(of: page(artist))
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("artistMoreActions")
    }

    @ViewBuilder
    private func artistTopCapsule(_ artist: ArtistSummary,
                                  ink: Color,
                                  scheme: ColorScheme) -> some View {
        HStack(spacing: 0) {
            artistShareControl(artist, legacyHitTarget: true, ink: ink)
            artistMoreControl(artist, legacyHitTarget: true, ink: ink)
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .foregroundStyle(ink)
        .modifier(ArtistToolbarColorSchemeModifier(scheme: scheme))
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
                    .font(.system(size: 20, weight: .semibold))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.16), radius: 1.2, y: 0.5)
                    .frame(width: 48, height: 48)
                    .compatClearGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("歌手简介")
            .accessibilityIdentifier("artistInfo")

            Button {
                player.play(tracks: orderedHotSongs, source: .artist(artistID),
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
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.16), radius: 1.2, y: 0.5)
                    .frame(width: 48, height: 48)
                    .compatClearGlass(interactive: true, in: Circle())
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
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

    private func manualRetry() {
        guard !isManualRetry, !isRefreshing else { return }
        isManualRetry = true
        Task { @MainActor in
            defer { isManualRetry = false }
            await load(force: true)
        }
    }

    private func load(force: Bool = true) async {
        guard !isUpdatingFollow else { return }
        let binding = MusicProviderContext.shared.authenticationKey
        if authentication != binding {
            authentication = binding; isFollowed = false; similar = []
            featuredSavedOverrides = [:]
            amTopSongs = []
            amLatestRelease = nil
            featuredHydratedAlbum = nil
            hotSongs = []
            hotSongsError = nil
            albumSectionError = nil
            albumPages.replace([], hasMore: false)
        }
        let key = "\(artistID):\(binding ?? "guest"):\(account.libraryRevision)"
        guard let ticket = refreshGate.begin(key: key, lifetime: 300, force: force) else { return }
        var success = false
        var albumsSucceeded = true
        albumPages.invalidate()
        if artist == nil {
            isLoading = true
        } else {
            isRefreshing = true
        }
        isLoadingFollow = true
        errorMessage = nil
        hotSongsError = nil
        albumSectionError = nil
        defer {
            if refreshGate.isCurrent(ticket) {
                isLoading = false
                isLoadingFollow = false
                isRefreshing = false
            }
            refreshGate.finish(ticket, success: success)
        }
        do {
            let response = try await MusicLibrary.artist(id: artistID)
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            artist = response.artist
            hotSongs = response.hotSongs
            if hotSongs.isEmpty { hotSongsError = nil }
            isFollowed = response.artist.followed || account.likedArtists.contains { $0.id == artistID }
            isLoading = false
            let artistName = response.artist.name
            // Only the phone AM artist page consumes Apple catalog metadata; iPad,
            // Mac and legacy layouts make no additional catalog request.
            let catalogTask: Task<AMArtistOverview?, Never>? = usesAMLayout
                ? Task { await AMArtistCatalogLookup.overview(artistName: artistName) }
                : nil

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
                albumSectionError = nil
            } catch {
                guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                // Keep any previously loaded shelves visible while surfacing
                // a dedicated inline retry; the main artist page stays usable.
                albumsSucceeded = false
                if !Task.isCancelled {
                    albumSectionError = error.localizedDescription
                }
            }
            if account.isLoggedIn(on: provider) && provider.supports(.similarArtists) {
                if let result = try? await MusicLibrary.similarArtists(id: artistID) {
                    guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                    similar = result
                }
            } else { similar = [] }

            let overview = await catalogTask?.value
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            if usesAMLayout {
                appleArtistID = overview?.artistID
                amTopSongs = overview?.topSongs ?? []
                amLatestRelease = overview?.latestRelease
                featuredHydratedAlbum = nil
                if overview?.latestRelease == nil, let base = featuredRelease,
                   base.publishTime == 0 || base.size == 0 {
                    if let detailResponse = try? await MusicLibrary.album(id: base.id) {
                        guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
                        let detail = detailResponse.album
                        let count = detail.size > 0 ? detail.size
                            : (detailResponse.songs.isEmpty ? base.size : detailResponse.songs.count)
                        let date = detail.publishTime > 0 ? detail.publishTime : base.publishTime
                        if date > 0 || count > 0 {
                            featuredHydratedAlbum = AlbumSummary(
                                id: base.id,
                                name: base.name,
                                picUrl: base.picUrl ?? detail.picUrl,
                                artistName: base.artistName,
                                publishTime: date,
                                size: count,
                                subType: base.subType ?? detail.subType,
                                alias: base.alias
                            )
                        }
                    }
                }
            } else {
                appleArtistID = nil
                amTopSongs = []
                amLatestRelease = nil
                featuredHydratedAlbum = nil
            }
            success = refreshGate.accepts(ticket)
                && binding == MusicProviderContext.shared.authenticationKey
                && albumsSucceeded
        } catch {
            guard refreshGate.accepts(ticket), binding == MusicProviderContext.shared.authenticationKey else { return }
            isLoading = false
            if artist != nil {
                hotSongsError = error.localizedDescription
            }
            errorMessage = error.localizedDescription
        }
    }

    /// Motion background is phone-only and shares the existing dynamic-cover
    /// preference, Reduce Motion and Low Power Mode guards. When disallowed
    /// the page never requests video metadata and stays on the static artwork.
    private var artistMotionAllowed: Bool {
        #if os(iOS)
        usesAMLayout && settings.motionCoverEnabled && !reduceMotion && !lowPowerMode
        #else
        false
        #endif
    }

    private var artistMotionTaskKey: String {
        "\(artistID)|\(appleArtistID ?? "-")|\(artistMotionAllowed)"
    }

    /// Resolved video while the first frame is still loading: the header mounts
    /// its looping player from this, then reports ready/failure back.
    private var candidateArtistMotion: ArtistMotionBackdrop? {
        #if os(iOS)
        guard artistMotionAllowed, !artistMotion.didFail, let backdrop = artistMotion.backdrop else { return nil }
        return backdrop
        #else
        return nil
        #endif
    }

    /// Only once the video has actually produced its first frame do the page
    /// backdrop, toolbar appearance and readability switch over together, so
    /// the hero video and the seamless blurred backdrop share one palette.
    private var activeArtistMotion: ArtistMotionBackdrop? {
        guard let candidate = candidateArtistMotion, artistMotion.videoReady else { return nil }
        return candidate
    }

    private var artistBackdropArtworkURL: String? {
        activeArtistMotion?.previewImageURL?.absoluteString ?? artist?.picUrl
    }

    @ViewBuilder
    private func profileHeader(_ artist: ArtistSummary) -> some View {
        if usesAMLayout {
            // Apple Music 歌手页实机：1:1 方形头图从屏幕顶部铺满，底部溶入暗紫灰底色；
            // 34pt 居中大标题压在头图底缘，无歌曲/专辑数量行；下方 48/72/48 三圆按钮，
            // 再下依次为最新发行玻璃卡与「歌曲排行」竖排列表。
            AMArtistHeader(title: artist.name,
                           chromeProfile: activeArtistMotion == nil ? artistChromeProfile : .empty,
                           onChromeSchemeChange: { scheme in
                               if scheme != artistToolbarScheme {
                                   artistToolbarScheme = scheme
                               }
                           },
                           motionURL: candidateArtistMotion?.videoURL,
                           motionPlaying: artistMotionAllowed && isPageVisible && scenePhase == .active,
                           motionMounted: artistMotionAllowed && isPageVisible && scenePhase == .active,
                           onMotionReady: { artistMotion.markVideoReady() },
                           onMotionFailure: { artistMotion.markFailed() }) {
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
                subtitle: album.publishYear,
                albumZoomID: album.id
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
                                                  title: album.name, subtitle: album.publishYear,
                                                  albumZoomID: album.id)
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

/// Apple Music 歌手页头图：430pt 宽设备上 1:1 方形头图贴屏幕顶，照片在底部
/// 渐隐到整页共用的模糊底图（头图下方的模糊延续与底色过渡由
/// DetailArtworkBackground 统一绘制，接缝无灰色块）；34pt 粗体居中标题压在
/// 头图底缘（底 padding 16pt），下方直接接 48/72/48 三圆按钮。
private struct AMArtistHeader<Artwork: View, Actions: View>: View {
    let title: String
    let chromeProfile: ArtistBackdropChromeProfile
    let onChromeSchemeChange: (ColorScheme) -> Void
    var motionURL: URL? = nil
    var motionPlaying: Bool = false
    var motionMounted: Bool = false
    var onMotionReady: () -> Void = {}
    var onMotionFailure: () -> Void = {}
    @ViewBuilder var artwork: () -> Artwork
    @ViewBuilder var actions: () -> Actions

    @State private var availableWidth: CGFloat = 430
    @State private var overscroll: CGFloat = 0
    @State private var chromeState = HeaderChromeState()
    @State private var motionVideoReady = false
    @State private var isHeroVisible = true

    private final class HeaderChromeState {
        var lastMinY: CGFloat = 0
        var lastScheme: ColorScheme?
        /// False until real edge-luminance bands arrive, so the first
        /// artwork-derived decision uses the neutral 0.50 threshold instead of
        /// being biased by the placeholder dark scheme's hysteresis.
        var hasProfile = false
    }

    private var artworkHeight: CGFloat { availableWidth }
    private var artworkZoom: CGFloat {
        (artworkHeight + overscroll) / max(1, artworkHeight)
    }

    /// AM 实拍：上部 0–50% 原图完全清晰（头发边缘不被雾化）；约 55% 起照片
    /// 渐隐入同一构图的模糊延续层，到底边接缝完全交给底色层继续向下溶入。
    private var photoMaskStops: [Gradient.Stop] { [
        .init(color: .black, location: 0.00),
        .init(color: .black, location: 0.50),
        .init(color: .black.opacity(0.98), location: 0.58),
        .init(color: .black.opacity(0.86), location: 0.68),
        .init(color: .black.opacity(0.62), location: 0.78),
        .init(color: .black.opacity(0.34), location: 0.87),
        .init(color: .black.opacity(0.12), location: 0.94),
        .init(color: .clear, location: 1.00)
    ] }

    var body: some View {
        VStack(spacing: 0) {
            ZStack(alignment: .bottom) {
                artwork()
                    .frame(width: availableWidth, height: artworkHeight)
                    .clipped()
                    .mask(LinearGradient(stops: photoMaskStops,
                                         startPoint: .top, endPoint: .bottom))
                    .scaleEffect(artworkZoom, anchor: .bottom)

                #if os(iOS)
                if let motionURL, motionMounted {
                    LoopingVideo(url: motionURL,
                                 playing: motionPlaying && isHeroVisible,
                                 onReady: {
                                     if !motionVideoReady { motionVideoReady = true }
                                     onMotionReady()
                                 },
                                 onFailure: {
                                     motionVideoReady = false
                                     onMotionFailure()
                                 })
                        .frame(width: availableWidth, height: artworkHeight)
                        .clipped()
                        .mask(LinearGradient(stops: photoMaskStops,
                                             startPoint: .top, endPoint: .bottom))
                        .scaleEffect(artworkZoom, anchor: .bottom)
                        .opacity(motionVideoReady ? 1 : 0)
                        .animation(.easeInOut(duration: 0.35), value: motionVideoReady)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                    // The toolbar keeps white ink over the motion page (as on
                    // AM); a soft top-only scrim keeps status/back/share/more
                    // readable across bright and dark video frames.
                    if motionVideoReady {
                        LinearGradient(colors: [.black.opacity(0.28), .black.opacity(0.08), .clear],
                                       startPoint: .top, endPoint: .bottom)
                            .frame(height: min(150, artworkHeight * 0.4))
                            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                #endif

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
                    .onAppear {
                        availableWidth = geometry.size.width
                        resolveChrome(minY: chromeState.lastMinY)
                    }
                    .onChange(of: geometry.size.width) { width in
                        availableWidth = width
                        resolveChrome(minY: chromeState.lastMinY)
                    }
            }
        }
        .onGeometryChange(for: CGFloat.self) { geometry in
            geometry.frame(in: .global).minY
        } action: { minY in
            let pull = max(0, minY)
            if abs(pull - overscroll) > 0.5 { overscroll = pull }
            let heroVisible = minY > -artworkHeight * 0.99
            if heroVisible != isHeroVisible { isHeroVisible = heroVisible }
            chromeState.lastMinY = minY
            resolveChrome(minY: minY)
        }
        .onChange(of: chromeProfile) { _ in
            resolveChrome(minY: chromeState.lastMinY)
        }
        .onChange(of: motionURL) { _ in
            motionVideoReady = false
        }
        .onChange(of: motionMounted) { mounted in
            if !mounted { motionVideoReady = false }
        }
    }

    /// Resolves ink from the edge luminance band currently sitting behind
    /// the top bar. The callback only fires when the resolved scheme flips
    /// (with hysteresis), so scrolling does not re-render the whole artist
    /// page or its song rows on every frame.
    private func resolveChrome(minY: CGFloat) {
        let offset = max(0, -minY)
        let hasProfile = !chromeProfile.edgeBandLuminances.isEmpty
        let previous = hasProfile && chromeState.hasProfile ? chromeState.lastScheme : nil
        let scheme = chromeProfile.toolbarScheme(
            scrollOffset: offset,
            artworkSide: max(1, availableWidth),
            barHeight: 112,
            previous: previous
        )
        if hasProfile { chromeState.hasProfile = true }
        guard scheme != chromeState.lastScheme else { return }
        chromeState.lastScheme = scheme
        onChromeSchemeChange(scheme)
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

// MARK: - Phone artist chrome / Apple Music catalog lookup

/// Phone-only Apple Music artist navigation chrome. The page resolves the
/// colour scheme from the pixels actually behind the bar (see
/// `ArtistBackdropChromeProfile`): a light hero top gets dark glyphs and
/// `.light` bar appearance, a dark hero top or scrolled page base gets white
/// glyphs and `.dark`. No fixed white tint or forced clear toolbar background
/// is applied on iOS 26 so Liquid Glass keeps its single shared capsule.
private struct ArtistAMChrome: ViewModifier {
    let active: Bool
    let scheme: ColorScheme
    let ink: Color

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if active {
            content
                .tint(ink)
                .modifier(ArtistAMNavigationBarScheme(scheme: scheme))
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if os(iOS)
private struct ArtistAMNavigationBarScheme: ViewModifier {
    let scheme: ColorScheme

    @ViewBuilder
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            // iOS 26: scheme drives status bar / back chevron contrast while
            // the system owns the Liquid Glass capsule and its material.
            content
                .toolbarColorScheme(scheme, for: .navigationBar)
        } else {
            content
                .toolbarBackground(Color.clear, for: .navigationBar)
                .toolbarBackground(.visible, for: .navigationBar)
                .toolbarColorScheme(scheme, for: .navigationBar)
        }
    }
}
#endif

/// Applies the resolved scheme only to the legacy custom capsule; the system
/// toolbar path resolves its own controls from `toolbarColorScheme`.
private struct ArtistToolbarColorSchemeModifier: ViewModifier {
    let scheme: ColorScheme

    func body(content: Content) -> some View {
        content.environment(\.colorScheme, scheme)
    }
}

private struct AMArtistTopSong: Sendable {
    let name: String
    let albumName: String
    let releaseDate: String?
    let contentRating: String?
    let artworkURL: String?

    var yearText: String? {
        AMArtistTopOrdering.yearText(fromAppleDate: releaseDate)
    }
}

private struct AMArtistLatestRelease: Sendable {
    let name: String
    let releaseDate: String?
    let trackCount: Int
    let artworkURL: String?
    let isSingle: Bool

    var countText: String {
        if trackCount > 0 { return String(localized: "\(trackCount) 首歌曲") }
        let lower = name.lowercased()
        if isSingle || lower.hasSuffix("- single") || lower.hasSuffix(" - ep") {
            return String(localized: "单曲")
        }
        return String(localized: "专辑")
    }
}

private struct AMArtistOverview: Sendable {
    let artistID: String
    let topSongs: [AMArtistTopSong]
    let latestRelease: AMArtistLatestRelease?
}

/// Storefront catalog lookup through the existing rate-limited
/// `AppleCatalogClient` (shared WebPlayKid token, serial ≥800ms, cached).
/// One artist search resolves the exact Apple artist id, then one
/// `views=top-songs,latest-release` request returns both the AM ordered top
/// songs (with album name, release date and content rating) and the latest
/// release card metadata. No example data is hardcoded: if the lookup fails or
/// no exact artist match exists, callers keep the provider metadata fallback.
private enum AMArtistCatalogLookup {
    static func overview(artistName: String) async -> AMArtistOverview? {
        let name = artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let storefront = preferredStorefront()
        guard let search = await AppleCatalogClient.shared.get(
            path: "/v1/catalog/\(storefront)/search",
            query: [
                URLQueryItem(name: "term", value: name),
                URLQueryItem(name: "types", value: "artists"),
                URLQueryItem(name: "limit", value: "5")
            ]
        ), let artistID = artistID(inSearch: search, artistName: name) else { return nil }

        guard let detail = await AppleCatalogClient.shared.get(
            path: "/v1/catalog/\(storefront)/artists/\(artistID)",
            query: [URLQueryItem(name: "views", value: "top-songs,latest-release")]
        ) else { return nil }
        return parse(detail: detail, artistID: artistID)
    }

    private static func preferredStorefront() -> String {
        let region = Locale.current.region?.identifier.uppercased() ?? ""
        if region.count == 2, region.allSatisfy(\.isLetter) { return region.lowercased() }
        if Locale.preferredLanguages.first?.hasPrefix("zh") == true { return "cn" }
        return "us"
    }

    private static func artistID(inSearch json: [String: Any], artistName: String) -> String? {
        guard let results = json["results"] as? [String: Any],
              let artists = results["artists"] as? [String: Any],
              let data = artists["data"] as? [[String: Any]] else { return nil }
        let candidates: [(id: String, name: String)] = data.compactMap { item in
            guard let attributes = item["attributes"] as? [String: Any],
                  let name = attributes["name"] as? String,
                  let id = stringValue(item["id"]), !id.isEmpty,
                  id.allSatisfy(\.isNumber) else { return nil }
            return (id, name)
        }
        if let exact = candidates.first(where: { $0.name == artistName }) { return exact.id }
        let target = AMArtistTopOrdering.foldedKey(artistName)
        return candidates.first { AMArtistTopOrdering.foldedKey($0.name) == target }?.id
    }

    private static func parse(detail json: [String: Any], artistID: String) -> AMArtistOverview? {
        guard let data = json["data"] as? [[String: Any]],
              let first = data.first,
              let views = first["views"] as? [String: Any] else { return nil }

        let topSongs: [AMArtistTopSong] = {
            guard let view = views["top-songs"] as? [String: Any],
                  let list = view["data"] as? [[String: Any]] else { return [] }
            return list.compactMap { item in
                guard let attributes = item["attributes"] as? [String: Any],
                      let name = stringValue(attributes["name"])?
                        .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
                return AMArtistTopSong(
                    name: name,
                    albumName: stringValue(attributes["albumName"]) ?? "",
                    releaseDate: stringValue(attributes["releaseDate"]),
                    contentRating: stringValue(attributes["contentRating"]),
                    artworkURL: artworkURLString(attributes["artwork"])
                )
            }
        }()

        let latestRelease: AMArtistLatestRelease? = {
            guard let view = views["latest-release"] as? [String: Any],
                  let list = view["data"] as? [[String: Any]],
                  let item = list.first,
                  let attributes = item["attributes"] as? [String: Any],
                  let name = stringValue(attributes["name"])?
                    .trimmingCharacters(in: .whitespacesAndNewlines), !name.isEmpty else { return nil }
            let nameLower = name.lowercased()
            return AMArtistLatestRelease(
                name: name,
                releaseDate: stringValue(attributes["releaseDate"]),
                trackCount: intValue(attributes["trackCount"]) ?? 0,
                artworkURL: artworkURLString(attributes["artwork"]),
                isSingle: (attributes["isSingle"] as? Bool) == true || nameLower.hasSuffix("- single")
            )
        }()

        guard !topSongs.isEmpty || latestRelease != nil else { return nil }
        return AMArtistOverview(artistID: artistID, topSongs: topSongs, latestRelease: latestRelease)
    }

    private static func artworkURLString(_ any: Any?) -> String? {
        guard let artwork = any as? [String: Any],
              var url = artwork["url"] as? String, !url.isEmpty else { return nil }
        url = url.replacingOccurrences(of: "{w}", with: "300")
            .replacingOccurrences(of: "{h}", with: "300")
        return url
    }

    private static func stringValue(_ any: Any?) -> String? {
        if let string = any as? String { return string }
        if let number = any as? NSNumber { return number.stringValue }
        return nil
    }

    private static func intValue(_ any: Any?) -> Int? {
        if let number = any as? NSNumber { return number.intValue }
        if let int = any as? Int { return int }
        if let string = any as? String { return Int(string) }
        return nil
    }
}

/// Text/identity helpers for matching provider tracks and albums to the
/// Apple Music artist catalog. Matching is only used to order/annotate real
/// provider rows; unmatched rows fall back to provider data without invented
/// years, ratings or links.
private enum AMArtistTopOrdering {
    static func order(_ tracks: [Track], following songs: [AMArtistTopSong]) -> [Track] {
        var remaining = tracks
        var ordered: [Track] = []
        ordered.reserveCapacity(tracks.count)
        for song in songs {
            guard let index = bestMatchIndex(of: song, in: remaining) else { continue }
            ordered.append(remaining.remove(at: index))
        }
        ordered.append(contentsOf: remaining)
        return ordered
    }

    static func bestMatchIndex(of song: AMArtistTopSong, in tracks: [Track]) -> Int? {
        let key = normalizedTitle(song.name)
        guard !key.isEmpty else { return nil }
        let albumKey = normalizedAlbum(song.albumName)
        var fallback: Int?
        for (index, track) in tracks.enumerated() where normalizedTitle(track.name) == key {
            if !albumKey.isEmpty, normalizedAlbum(track.album.name) == albumKey { return index }
            if fallback == nil { fallback = index }
        }
        return fallback
    }

    static func matches(song: AMArtistTopSong, track: Track) -> Bool {
        let key = normalizedTitle(song.name)
        guard !key.isEmpty else { return false }
        return normalizedTitle(track.name) == key
    }

    static func strippingExplicitSuffix(_ raw: String) -> String {
        var value = raw
        let patterns = [
            #"\s*[\(\[]\s*explicit\s*[\)\]]\s*$"#,
            #"\s*-\s*explicit\s*$"#,
            #"\s+explicit\s*$"#
        ]
        for pattern in patterns {
            value = value.replacingOccurrences(of: pattern, with: "",
                                               options: [.regularExpression, .caseInsensitive])
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func normalizedTitle(_ raw: String) -> String {
        var value = strippingExplicitSuffix(raw)
        let featPattern = #"\s*[\(\[]\s*(?:feat\.?|ft\.?|featuring|with)\b[^\)\]]*[\)\]]"#
        value = value.replacingOccurrences(of: featPattern, with: "",
                                           options: [.regularExpression, .caseInsensitive])
        return foldedKey(value)
    }

    static func normalizedAlbum(_ raw: String) -> String {
        var value = strippingExplicitSuffix(raw)
        let suffixPattern = #"\s*-\s*(?:single|ep|album)\s*$"#
        value = value.replacingOccurrences(of: suffixPattern, with: "",
                                           options: [.regularExpression, .caseInsensitive])
        return foldedKey(value)
    }

    /// Album title with any bracketed subtitle removed: Apple Music's
    /// "My Only Vice [From GTAVI: Original Score]" and a provider entry titled
    /// only "My Only Vice" both normalize to the same base key.
    static func normalizedAlbumBase(_ raw: String) -> String {
        var value = strippingExplicitSuffix(raw)
        if let range = value.range(of: #"\s*[\(\[].*$"#, options: .regularExpression) {
            value = String(value[..<range.lowerBound])
        }
        let suffixPattern = #"\s*-\s*(?:single|ep|album)\s*$"#
        value = value.replacingOccurrences(of: suffixPattern, with: "",
                                           options: [.regularExpression, .caseInsensitive])
        return foldedKey(value)
    }

    static func foldedKey(_ raw: String) -> String {
        let latin = raw.applyingTransform(.toLatin, reverse: false) ?? raw
        let folded = latin.folding(options: [.diacriticInsensitive, .caseInsensitive, .widthInsensitive],
                                   locale: Locale(identifier: "zh_CN"))
        return String(folded.filter { $0.isLetter || $0.isNumber })
    }

    static func chineseDate(fromAppleDate raw: String?) -> String? {
        guard let raw else { return nil }
        let prefix = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(10))
        let parts = prefix.split(separator: "-")
        guard parts.count == 3,
              let year = Int(parts[0]), let month = Int(parts[1]), let day = Int(parts[2]),
              year > 0, (1...12).contains(month), (1...31).contains(day) else { return nil }
        return "\(year)年\(month)月\(day)日"
    }

    static func yearText(fromAppleDate raw: String?) -> String? {
        guard let raw else { return nil }
        let prefix = String(raw.trimmingCharacters(in: .whitespacesAndNewlines).prefix(4))
        guard prefix.count == 4, prefix.allSatisfy(\.isNumber), let year = Int(prefix), year > 0 else { return nil }
        return "\(year)年"
    }
}
