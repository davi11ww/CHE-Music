import Combine
import SwiftUI

struct AlbumDetailView: View {
    let albumID: Int

    init(albumID: Int) {
        self.albumID = albumID
        #if os(iOS)
        // Seed the landing hero synchronously for the phone page so the very
        // first frame built for the zoom destination already has the album
        // summary and decoded thumbnail/tone — no skeleton frame can flash
        // before `.onAppear` runs.
        if UIDevice.current.userInterfaceIdiom == .phone {
            var landing: AlbumDetail?
            if let item = PlatformCatalogStore.shared.catalog.albums[albumID] {
                let trimmedArtist = item.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
                let artist = trimmedArtist.isEmpty ? nil : ArtistSummary(id: 0, name: trimmedArtist, picUrl: nil)
                landing = AlbumDetail(id: albumID, name: item.name,
                                      picUrl: item.coverURL?.absoluteString,
                                      artist: artist,
                                      publishTime: item.releaseDateMS ?? 0,
                                      description: nil, company: nil,
                                      size: item.trackCount ?? 0,
                                      subType: item.releaseType,
                                      genre: nil, copyright: nil)
            }
            let seed = AlbumTransitionSeedStore.cachedSeed(albumID: albumID,
                                                           fallbackCover: landing?.picUrl)
            _landingAlbum = State(initialValue: landing)
            _transitionSeedImage = State(initialValue: seed?.image)
            _transitionSeedTone = State(initialValue: seed?.tone)
            _albumTone = State(initialValue: seed?.tone)
            _didPrepareLanding = State(initialValue: landing != nil || seed != nil)
        }
        #endif
    }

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
    @State private var descriptionExpanded = false
    /// 专辑介绍补全：插件没返回 description 时，从网易云 / Apple Music
    /// 真实目录接口严格匹配后取回（见 AlbumNotesService）；无则隐藏。
    @State private var fetchedNotes: AlbumNotesService.Notes?
    /// Phone album metadata (genre / editorial notes / release date / label)
    /// fetched from the verified Apple Music catalog; every field is optional
    /// and missing fields are omitted instead of showing placeholders.
    @State private var fetchedMetadata: AlbumNotesService.Metadata?
    /// Lightweight album summary from the local platform catalog, used only
    /// while the phone page is loading so the hero/title keep the exact same
    /// geometry as the card transition destination (no skeleton flash).
    @State private var landingAlbum: AlbumDetail?
    /// Snapshot handed over by the shared-card transition; shown in the hero
    /// until the full-resolution artwork finishes loading.
    @State private var transitionSeedImage: PlatformImage?
    @State private var transitionSeedTone: Color?
    @State private var didPrepareLanding = false
    @State private var albumQuality: AlbumQualitySnapshot?
    @State private var qualityReloadToken = 0
    @State private var showQualityDetails = false
    /// Cover-derived page tone (albumToneBase), shared by the hero's bottom
    /// fade and its fallback base so the dissolve always ends on page colour.
    @State private var albumTone: Color?
    @State private var albumToneSource: String?
    @State private var scrollFX = AlbumScrollFX()
    /// Legacy only (non-phone full-bleed motion layout); phone uses scrollFX.
    @State private var coverScrollProgress: CGFloat = 0
    @State private var isPageVisible = false
    /// Resolved light/dark scheme of the artwork background. The toolbar is
    /// rendered outside `DetailArtworkBackground`'s own environment, so its
    /// glyph ink is resolved from this preference (full-bleed pages force
    /// dark) instead of a hard-coded white or the device appearance.
    @State private var artworkForegroundScheme: ColorScheme?
    @State private var lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
    @ObservedObject private var downloads = DownloadManager.shared
    #if os(iOS)
    @StateObject private var motionCover = MotionCoverModel()
    @ObservedObject private var settings = SettingsManager.shared
    #endif

    private let player = PlayerService.shared
    @EnvironmentObject private var account: AccountStore
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.replaceDestination) private var replaceDestination
    @Environment(\.dismiss) private var dismiss
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase

    var phoneLayout = PhonePageLayout()
    private var isCompact: Bool { phoneLayout.isEnabled }
    private var contentInset: CGFloat { phoneLayout.contentInset }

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

    /// Album data available to the navigation chrome while the phone page is
    /// still loading: the live detail wins, otherwise the local catalog seed
    /// keeps the toolbar/share/title stable through the card transition.
    private var toolbarAlbum: AlbumDetail? {
        if let album { return album }
        guard phoneAlbumChrome, isLoading else { return nil }
        return landingAlbum
    }

    /// Prepares the phone landing state on first appearance: a lightweight
    /// in-memory thumbnail/tone seed from the tapped album card keeps the hero
    /// pixel-identical during the zoom hand-off, and a local catalog summary
    /// renders the same hero geometry immediately so there is no skeleton ->
    /// content flash. Both are synchronous in-memory lookups only.
    @MainActor
    private func prepareLandingContentIfNeeded() {
        guard !didPrepareLanding else { return }
        didPrepareLanding = true
        guard phoneAlbumChrome, album == nil else { return }
        if let item = PlatformCatalogStore.shared.catalog.albums[albumID] {
            let trimmedArtist = item.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
            let artist = trimmedArtist.isEmpty ? nil : ArtistSummary(id: 0, name: trimmedArtist, picUrl: nil)
            landingAlbum = AlbumDetail(id: albumID, name: item.name,
                                       picUrl: item.coverURL?.absoluteString,
                                       artist: artist,
                                       publishTime: item.releaseDateMS ?? 0,
                                       description: nil, company: nil,
                                       size: item.trackCount ?? 0,
                                       subType: item.releaseType,
                                       genre: nil, copyright: nil)
        }
        #if os(iOS)
        if let seed = AlbumTransitionSeedStore.cachedSeed(albumID: albumID,
                                                           fallbackCover: landingAlbum?.picUrl) {
            transitionSeedImage = seed.image
            transitionSeedTone = seed.tone
            if albumTone == nil { albumTone = seed.tone }
        }
        #endif
    }

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else {
                onlineContent
                    .loadingCrossfade(album == nil && isLoading && !phoneAlbumChrome)
            }
        }
        .panelRefresh(key: "album:\(albumID):\(account.libraryRevision):\(MusicProviderContext.shared.authenticationKey ?? "guest")") { force in
            if downloads.network.connected || savedCollectionID == nil { await load(force: force) }
        }
        .task(id: qualityTaskKey) {
            await loadAlbumQuality()
        }
        .task(id: notesTaskKey) {
            await loadAlbumNotes()
        }
        .task(id: albumToneTaskKey) {
            await loadAlbumTone()
        }
        #if os(iOS)
        .task(id: motionTaskKey) {
            await motionCover.load(motionLoadAllowed ? tracks.first : nil)
        }
        #endif
        .onAppear {
            isPageVisible = true
            Task { @MainActor in prepareLandingContentIfNeeded() }
        }
        .onDisappear { isPageVisible = false }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        #endif
        .phoneCoverFlow(title: toolbarAlbum?.name ?? "", tracks: displayedTracks, isLoading: isLoading && errorMessage == nil, cover: toolbarAlbum?.picUrl, source: .album(albumID),
                        context: toolbarAlbum.map { .album(id: albumID, name: $0.name) })
        .safeAreaInset(edge: .top) {
            PanelRefreshFailure(message: album == nil || savedCollectionID != nil ? nil : errorMessage) {
                Task { await load() }
            }
        }
        .sheet(isPresented: $showFullDescription) { descriptionSheet }
        .sheet(isPresented: $showQualityDetails) {
            if let quality = currentQuality {
                AlbumQualityDetailSheet(snapshot: quality)
            }
        }
        .modifier(DetailArtworkBackground(
            artworkURL: toolbarAlbum?.picUrl,
            enabled: phoneAlbumChrome || !usesFullBleedHero,
            transparentWhenDisabled: !phoneAlbumChrome && usesFullBleedHero,
            albumToneBackdrop: phoneAlbumChrome,
            albumToneSeed: phoneAlbumChrome ? (albumTone ?? transitionSeedTone) : nil))
        .onPreferenceChange(DetailArtworkForegroundSchemeKey.self) { artworkForegroundScheme = $0 }
        .background {
            if !phoneAlbumChrome && usesFullBleedHero { Color.black.ignoresSafeArea() }
        }
        .preference(key: AppPageBackgroundKey.self,
                    value: phoneAlbumChrome
                        ? heroToneColor
                        : (usesFullBleedHero ? Color.black : nil))
        .preference(key: AppPageBleedKey.self, value: usesFullBleedHero)
        .environment(\.colorScheme, usesFullBleedHero ? .dark : colorScheme)
        .musicLibraryNavigationTitle(toolbarAlbum.map(displayName) ?? String(localized: "专辑"),
                                     enabled: !phoneAlbumChrome)
        .modifier(AlbumPhoneEmptyNavTitle(enabled: phoneAlbumChrome))
        .modifier(AlbumNavigationBackChrome(phoneAlbumChrome: phoneAlbumChrome))
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let album = toolbarAlbum {
                #if os(iOS)
                if phoneAlbumChrome {
                    // AM 同款紧凑导航：滚动后居中淡入小标题，与页内大标题
                    // 交叠淡出（ghosting）；iOS 26 继续由系统提供返回/分享/
                    // 更多共享 Liquid Glass，旧系统用同一只自绘玻璃圆钮/胶囊。
                    ToolbarItem(placement: .principal) {
                        AlbumCompactNavTitle(title: displayName(album), fx: scrollFX)
                    }
                    if #available(iOS 26.0, *) {
                        ToolbarItemGroup(placement: .topBarTrailing) {
                            albumShareControl(album, ink: toolbarInk)
                            albumMoreControl(album, ink: toolbarInk)
                        }
                    } else {
                        ToolbarItem(placement: .topBarLeading) {
                            albumGlassBackButton()
                        }
                        ToolbarItem(placement: .primaryAction) {
                            albumTopCapsule(album)
                        }
                    }
                } else if #available(iOS 26.0, *) {
                    // iOS 26 让系统 ToolbarItemGroup 提供唯一的共享玻璃背景。
                    // 旧实现又在这个系统容器里放了一只 compatGlass 胶囊，
                    // ShareLink / Menu 也按工具栏控件渲染，实际会出现多层。
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        albumShareControl(album, ink: toolbarInk)
                        albumMoreControl(album, ink: toolbarInk)
                    }
                } else {
                    ToolbarItem(placement: .primaryAction) {
                        albumTopCapsule(album)
                    }
                }
                #else
                ToolbarItem(placement: .primaryAction) {
                    albumTopCapsule(album)
                }
                #endif
            }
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

    private var provider: MusicProvider { account.provider(for: albumID) }

    /// AM 标题不带 Explicit 后缀（显式标记在曲目行 E 标上）。
    private func displayName(_ album: AlbumDetail) -> String {
        var name = album.name.trimmingCharacters(in: .whitespacesAndNewlines)
        for suffix in [" (Explicit)", " [Explicit]", " - Explicit", "(Explicit)", "[Explicit]"] {
            if name.lowercased().hasSuffix(suffix.lowercased()) {
                name = String(name.dropLast(suffix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                break
            }
        }
        return name.isEmpty ? album.name : name
    }

    /// 手机端：整页照 AM 全幅铺封面（无论静态或动态），底端渐隐到封面
    /// 色调页面背景，不再退回方框。iPad/Mac 保留原先“有动态才全幅”的
    /// 冻结逻辑，不受本轮改动影响。
    private var usesFullBleedHero: Bool {
        phoneAlbumChrome || (isCompact && motionArtworkURL != nil)
    }

    private var phoneAlbumChrome: Bool {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .phone
        #else
        false
        #endif
    }

    /// Toolbar ink must follow the page that is actually behind the bar:
    /// full-bleed hero is always dark; otherwise the artwork-derived scheme
    /// reported by `DetailArtworkBackground`. This keeps light covers from
    /// pairing white glyphs with a light scroll-edge glass and dark covers
    /// from pairing dark glyphs with a dark bar, in both scroll-edge and
    /// scrolled (material) states. iPad/Mac keep the previous white glyphs.
    private var toolbarColorScheme: ColorScheme {
        usesFullBleedHero ? .dark : (artworkForegroundScheme ?? colorScheme)
    }

    private var toolbarInk: Color {
        guard phoneAlbumChrome else { return .white }
        return toolbarColorScheme == .dark ? .white : .black
    }

    private var isCollected: Bool {
        guard provider == account.provider else { return AggregateCollections.shared.isCollected(album: albumID) }
        return account.likedAlbums.contains { $0.id == albumID }
    }

    private var qualityTaskKey: String {
        "\(albumID)-\(album?.id ?? 0)-\(tracks.count)-\(tracks.first?.id ?? 0)-\(provider.rawValue)-\(qualityReloadToken)"
    }

    private var currentQuality: AlbumQualitySnapshot? {
        guard let albumQuality, albumQuality.albumID == albumID else { return nil }
        return albumQuality
    }

    private var notesTaskKey: String {
        "\(albumID)-\(album?.id ?? 0)-\(tracks.first?.id ?? 0)-\(provider.rawValue)"
    }

    private var albumToneTaskKey: String {
        "\(album?.picUrl ?? "")|\(phoneAlbumChrome)"
    }

    /// The exact page base colour also used by `DetailArtworkBackground`'s
    /// album mode; the hero bottom fade targets it so there is no seam where
    /// the cover dissolves into the page (static or scrolling).
    private var heroToneColor: Color {
        albumTone ?? transitionSeedTone ?? DetailArtworkAssets.albumPageFallback
    }

    @MainActor
    private func loadAlbumTone() async {
        guard phoneAlbumChrome else { return }
        let source = album?.picUrl
        if albumToneSource != source {
            // Keep any transition-seeded / previously resolved tone on screen
            // until the new value is ready; clearing it here was the brown
            // fallback flash between the card hand-off and the cover tone.
            albumToneSource = source
        }
        guard let source, let url = URL(string: source) else { return }
        if let cached = await DetailArtworkProvider.shared.cachedAssets(for: url) {
            guard !Task.isCancelled, albumToneSource == source else { return }
            let next = cached.albumToneBase(targetLuminance: 0.019)
            if albumTone != next {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { albumTone = next }
            }
            return
        }
        if let loaded = await DetailArtworkProvider.shared.assets(for: url) {
            guard !Task.isCancelled, albumToneSource == source else { return }
            let next = loaded.albumToneBase(targetLuminance: 0.019)
            if albumTone != next {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.28)) { albumTone = next }
            }
        }
    }

    /// 插件返回的真实介绍优先；没有才用目录接口补回的；都没有则整块隐藏，
    /// 不画任何「暂无」占位。
    private var resolvedDescription: (text: String, source: String?)? {
        if phoneAlbumChrome {
            if let metadata = fetchedMetadata, let text = cleanedMetadata(metadata.notes) {
                return (text, metadata.source)
            }
            if let text = cleaned(album?.description) { return (text, nil) }
            return nil
        }
        if let text = cleaned(album?.description) { return (text, nil) }
        if let fetchedNotes { return (fetchedNotes.text, fetchedNotes.source) }
        return nil
    }

    /// Resolved phone metadata values. Apple Music fields fill the gaps; any
    /// field that is still empty stays nil and is omitted from the UI.
    private func resolvedGenre(_ album: AlbumDetail?) -> String? {
        if phoneAlbumChrome {
            return cleanedMetadata(fetchedMetadata?.genre) ?? cleanedMetadata(album?.genre)
        }
        return cleanedMetadata(album?.genre)
    }

    private func metadataReleaseDate() -> Date? {
        guard phoneAlbumChrome, let raw = fetchedMetadata?.releaseDate else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.date(from: raw)
    }

    private func resolvedReleaseDate(_ album: AlbumDetail?) -> Date? {
        if phoneAlbumChrome {
            if let date = metadataReleaseDate() { return date }
        }
        if let publishTime = album?.publishTime, publishTime > 0 {
            return Date(timeIntervalSince1970: TimeInterval(publishTime) / 1000)
        }
        return phoneAlbumChrome ? nil : metadataReleaseDate()
    }

    private func resolvedYear(_ album: AlbumDetail?) -> Int? {
        if phoneAlbumChrome, let year = fetchedMetadata?.year { return year }
        if let date = resolvedReleaseDate(album) {
            return Calendar.current.component(.year, from: date)
        }
        return fetchedMetadata?.year
    }

    @MainActor
    private func loadAlbumNotes() async {
        guard let album, album.id == albumID else {
            fetchedNotes = nil
            fetchedMetadata = nil
            return
        }
        let first = tracks.first
        let request = AlbumNotesService.Request(
            albumID: albumID, provider: provider,
            nativeAlbumID: PlatformCatalogStore.shared.catalog.albums[albumID]?.id,
            albumName: album.name,
            artistName: album.artist?.name ?? first?.artists.first?.name ?? "",
            trackName: first?.name,
            trackArtists: first?.artists.map(\.name) ?? [],
            trackDuration: first?.duration ?? 0,
            trackAliases: (first?.alias ?? []) + (first?.transNames ?? []))

        if phoneAlbumChrome {
            let metadata = await AlbumNotesService.shared.metadata(for: request)
            guard !Task.isCancelled, self.album?.id == albumID else { return }
            if let metadata, fetchedMetadata != metadata {
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.24)) {
                    fetchedMetadata = metadata
                }
            } else if metadata == nil {
                fetchedMetadata = nil
            }
            return
        }

        guard cleaned(album.description) == nil else {
            fetchedNotes = nil
            return
        }
        let notes = await AlbumNotesService.shared.notes(for: request)
        guard !Task.isCancelled, self.album?.id == albumID else { return }
        if let notes, fetchedNotes != notes {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.3)) {
                fetchedNotes = notes
            }
        }
    }

    #if os(iOS)
    /// 只决定取不取动态封面。页面可见性 / 前后台不进这个条件：
    /// 否则切后台会把已取到的动态封面清掉、全幅布局跳回方框；
    /// 暂停播放由 `motionPlaying` 控制。
    private var motionLoadAllowed: Bool {
        settings.motionCoverEnabled && !reduceMotion && !lowPowerMode
    }

    private var motionTaskKey: String {
        "\(albumID)-\(tracks.first?.id ?? 0)-\(settings.motionCoverEnabled)-\(motionLoadAllowed)"
    }

    /// 有动态封面就全幅展示：布局只看“有没有”，不看页面是否可见 /
    /// 是否在前台，否则切后台回来封面会在全幅与方框之间跳。播放与否
    /// 由 `motionPlaying` 单独控制。减动效 / 低电量时不取动态封面，
    /// 静态封面框起来展示。
    private var motionArtwork: MotionCover? {
        guard settings.motionCoverEnabled, !reduceMotion, !lowPowerMode,
              motionCover.isFor(tracks.first) else { return nil }
        return motionCover.cover
    }

    private var motionPlaying: Bool {
        motionArtwork != nil && isPageVisible && scenePhase == .active
            && !lowPowerMode && !reduceMotion
    }

    private var motionArtworkURL: URL? { motionArtwork?.url }
    private var motionBaseColor: Color? { motionArtwork?.base }
    /// True only while the page is visible, foreground-active and motion is
    /// permitted; when it flips false the hero unmounts LoopingVideo so its
    /// AVQueuePlayer is released (covered page / background / low power).
    private var motionRuntimeActive: Bool {
        motionLoadAllowed && isPageVisible && scenePhase == .active
    }
    #else
    private var motionArtworkURL: URL? { nil }
    private var motionBaseColor: Color? { nil }
    private var motionPlaying: Bool { false }
    private var motionRuntimeActive: Bool { false }
    #endif

    @ViewBuilder
    private var onlineContent: some View {
        if let album {
            albumPage(album)
        } else if isLoading, let landingAlbum {
            albumPage(landingAlbum)
        } else if isLoading, phoneAlbumChrome, transitionSeedImage != nil {
            albumLandingCoverPage
        } else if isLoading {
            albumLoadingPage
        } else {
            albumErrorPage
        }
    }

    /// Minimal phone-only landing while the album detail request is in
    /// flight and no catalog summary exists: the hero cover is already the
    /// shared-card snapshot at the exact destination frame, so the expanding
    /// card hands off to identical pixels instead of a skeleton/blank hero.
    private var albumLandingCoverPage: some View {
        GeometryReader { geometry in
            let columnWidth = pageColumnWidth(for: geometry.size.width)
            let heroHeight = AlbumHeroMetrics.fullBleedHeight(for: columnWidth)
            ScenePreservingScrollView {
                VStack(spacing: 0) {
                    AlbumPhoneHeroCover(albumID: albumID,
                                        artworkURL: nil,
                                        columnWidth: columnWidth,
                                        height: heroHeight,
                                        motionURL: nil,
                                        motionPlaying: false,
                                        motionPageActive: false,
                                        toneColor: heroToneColor,
                                        fx: scrollFX,
                                        seedImage: transitionSeedImage)
                    Spacer(minLength: 0)
                }
                .frame(maxWidth: columnWidth)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func pageColumnWidth(for width: CGFloat) -> CGFloat {
        isCompact ? width : min(width, 760)
    }

    private func coverSide(for columnWidth: CGFloat) -> CGFloat {
        let available = max(120, columnWidth - contentInset * 2)
        return min(available, isCompact ? 360 : 340)
    }

    // MARK: - Apple Music-style album page

    private func albumPage(_ album: AlbumDetail) -> some View {
        GeometryReader { geometry in
            let columnWidth = pageColumnWidth(for: geometry.size.width)
            let side = coverSide(for: columnWidth)
            let heroHeight = AlbumHeroMetrics.fullBleedHeight(for: columnWidth)
            let description = resolvedDescription
            ZStack(alignment: .top) {
            ScenePreservingScrollView {
                VStack(spacing: 0) {
                    albumHero(album, coverSide: side, columnWidth: columnWidth)
                    // AM 实际版式顺序：封面/标题 → 流派·年份·音质胶囊单行
                    // → 随机/播放/加号按钮排 → 专辑介绍 → 曲目 → 发行信息 → 更多来自该艺人。
                    if phoneAlbumChrome {
                        phoneMetadataRow(album)
                        phoneAlbumActionRow(album)
                    } else {
                        metadataQualityRow(album)
                        albumActionRow(album)
                    }
                    if let description {
                        if phoneAlbumChrome {
                            phoneDescriptionSection(description.text, source: description.source)
                        } else {
                            descriptionSection(description.text, source: description.source)
                        }
                    } else if !phoneAlbumChrome {
                        // Non-phone keeps the frozen legacy placeholder; the
                        // phone page omits the whole section when no real
                        // introduction is available (never shows 「暂无」).
                        Text("专辑介绍暂无")
                            .font(.system(size: 17, weight: .regular))
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                            .padding(.horizontal, contentInset)
                            .padding(.top, 18)
                    }
                    if !tracks.isEmpty {
                        albumTrackSection(album)
                    }
                    releaseInfoSection(album)
                    if !otherAlbums.isEmpty {
                        otherAlbumsSection(album)
                    }
                    PlayerClearanceSpacer()
                }
                .frame(maxWidth: columnWidth)
                .frame(maxWidth: .infinity)
            }
            #if os(iOS)
            .scrollDismissesKeyboard(.interactively)
            .modifier(AlbumScrollTopBleed(enabled: usesFullBleedHero))
            #endif
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                if phoneAlbumChrome {
                    scrollFX.update(offset: offset, heroHeight: heroHeight)
                } else {
                    let progress = min(max(offset / 190, 0), 1)
                    if abs(progress - coverScrollProgress) > 0.002 {
                        coverScrollProgress = progress
                    }
                }
            }
            #if os(iOS)
            if phoneAlbumChrome {
                // Independent frosted region over the top of the page: the
                // cover artwork underneath is never blurred itself, pulling
                // down (overscroll) leaves collapse at 0 so nothing frosts,
                // and scrolling up eases the frost in smoothly. The gradient
                // mask fades to fully clear before its bottom edge, so no
                // horizontal seam can appear.
                AlbumArtworkTopFrost(fx: scrollFX)
                    .frame(height: 148)
                    .frame(maxWidth: .infinity, alignment: .top)
                    .ignoresSafeArea(.container, edges: .top)
                    .allowsHitTesting(false)
            }
            #endif
            }
        }
    }

    @ViewBuilder
    private func albumHero(_ album: AlbumDetail, coverSide: CGFloat, columnWidth: CGFloat) -> some View {
        if phoneAlbumChrome {
            let heroHeight = AlbumHeroMetrics.fullBleedHeight(for: columnWidth)
            ZStack(alignment: .bottom) {
                AlbumPhoneHeroCover(albumID: albumID,
                                    artworkURL: album.picUrl,
                                    columnWidth: columnWidth,
                                    height: heroHeight,
                                    motionURL: motionArtworkURL,
                                    motionPlaying: motionPlaying,
                                    motionPageActive: motionRuntimeActive,
                                    toneColor: heroToneColor,
                                    fx: scrollFX,
                                    seedImage: transitionSeedImage)
                AlbumPhoneHeroTitleBlock(title: displayName(album),
                                         artistName: cleaned(album.artist?.name),
                                         artistID: album.artist?.id ?? 0,
                                         fx: scrollFX)
                    .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.35), value: motionArtworkURL)
        } else if usesFullBleedHero {
            let progress = min(max(coverScrollProgress, 0), 1)
            // AM: dynamic artwork bleeds to the very top (under status bar),
            // title/artist sit over its dissolving bottom edge into black.
            ZStack(alignment: .bottom) {
                AlbumDetailArtwork(artworkURL: album.picUrl, side: coverSide, columnWidth: columnWidth,
                                   motionURL: motionArtworkURL, motionBase: motionBaseColor,
                                   motionPlaying: motionPlaying, bleedsToTop: true)
                albumTitleBlock(album, overArtwork: true)
                    .opacity(1 - Double(progress))
                    .padding(.bottom, 8)
            }
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: motionArtworkURL)
        } else {
            let progress = min(max(coverScrollProgress, 0), 1)
            let still = reduceMotion || lowPowerMode
            let scale: CGFloat = still ? 1 : 1 - 0.08 * progress
            let opacity: Double = still ? 1 - 0.35 * Double(progress) : 1 - 0.62 * Double(progress)
            VStack(spacing: 0) {
                AlbumDetailArtwork(artworkURL: album.picUrl, side: coverSide, columnWidth: columnWidth,
                                   motionURL: motionArtworkURL, motionBase: motionBaseColor,
                                   motionPlaying: motionPlaying)
                    .scaleEffect(scale, anchor: .top)
                    .opacity(opacity)
                    .padding(.top, motionArtworkURL != nil ? 0 : (isCompact ? 10 : 24))
                albumTitleBlock(album, overArtwork: motionArtworkURL != nil)
                    .padding(.top, motionArtworkURL != nil ? -54 : 12)
            }
            .frame(maxWidth: .infinity)
            .animation(reduceMotion ? nil : .easeInOut(duration: 0.45), value: motionArtworkURL)
        }
    }

    @ViewBuilder
    private func albumTitleBlock(_ album: AlbumDetail, overArtwork: Bool) -> some View {
        VStack(alignment: (overArtwork || isCompact) ? .center : .leading, spacing: overArtwork ? 2 : 6) {
            // 图1为 3× 截图：标题字形约 50px、艺人约 45px。这里采用
            // 24pt Bold / 22pt Regular 的候选映射；最终文字基线仍需真机复核。
            Text(displayName(album))
                .font(.system(size: overArtwork ? 24 : (isCompact ? 22 : 26), weight: .bold))
                .foregroundStyle(overArtwork ? Color.white : Color.primary)
                .multilineTextAlignment((overArtwork || isCompact) ? .center : .leading)
                .lineLimit(2)
                .minimumScaleFactor(0.85)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .appMainTitle()
            if let artist = album.artist, let name = cleaned(artist.name) {
                Group {
                    if artist.id != 0 {
                        NavigationLink(value: Destination.artist(artist.id)) {
                            Text(name)
                        }
                        .accessibilityLabel("查看歌手：\(name)")
                    } else {
                        Text(name)
                    }
                }
                .font(.system(size: overArtwork ? 22 : 17, weight: .regular))
                .foregroundStyle(overArtwork ? Color.white : Theme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.85)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, contentInset)
        .frame(maxWidth: .infinity, alignment: (overArtwork || isCompact) ? .center : .leading)
    }

    private func topMetadata(_ album: AlbumDetail) -> String {
        var parts: [String] = []
        if let genre = cleaned(album.genre) { parts.append(genre) }
        if album.publishTime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
            parts.append("\(Calendar.current.component(.year, from: date))年")
        }
        return parts.joined(separator: " · ")
    }

    /// 流派、年份与真实音质徽标保持同一行；紧凑全幅页照图1居中。
    /// 不显示自加的 chevron，不补平台没有返回的字段，不换行撑高。
    @ViewBuilder
    private func metadataQualityRow(_ album: AlbumDetail) -> some View {
        let meta = topMetadata(album)
        let badges = currentQuality?.badges ?? []
        // 冻结规格：发布时间/音质无数据占位保留，不整块消失、不塌陷。
        HStack(spacing: 8) {
                Text(meta.isEmpty ? "发布时间暂无" : meta)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(1)
                Text("·")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.secondary)
                if badges.isEmpty {
                    Text("音质暂无")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                if let quality = currentQuality, !badges.isEmpty {
                    Button { showQualityDetails = true } label: {
                        HStack(spacing: 8) {
                            ForEach(Array(badges.enumerated()), id: \.element.id) { index, badge in
                                if index > 0 {
                                    Text("·")
                                        .font(.system(size: 14, weight: .semibold))
                                }
                                HStack(spacing: 3) {
                                    Image(systemName: badge.symbol)
                                        .font(.system(size: 12, weight: .semibold))
                                    Text(badge.title)
                                        .font(.system(size: 14, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                }
                            }
                        }
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .layoutPriority(2)
                    .accessibilityLabel(quality.badgeAccessibilityLabel)
                    .accessibilityHint("查看专辑音质详情")
                    .accessibilityIdentifier("albumQualityBadges")
                }
            }
            .lineLimit(1)
            .frame(maxWidth: .infinity, alignment: isCompact ? .center : .leading)
            .padding(.horizontal, contentInset)
            .padding(.top, usesFullBleedHero ? 0 : 8)
    }

    /// 图1的 3× 像素直接换算：圆钮 48×48、播放键 160×48、间距约 14。
    /// 三个控件直接位于黑色页面背景上，不垫整条背景条。
    private func albumActionRow(_ album: AlbumDetail) -> some View {
        let songsAvailable = !displayedTracks.isEmpty
        let canCollect = provider.supports(.collectionAlbums)
        return HStack(spacing: 14) {
            Button { shuffleAll(album) } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(AlbumCircleActionButtonStyle())
            .disabled(!songsAvailable)
            .accessibilityLabel("随机播放")
            .accessibilityIdentifier("albumShuffleAll")

            Button { playAll(album) } label: {
                Label("播放", systemImage: "play.fill")
                    .font(.system(size: 17, weight: .semibold))
                    .frame(width: 160, height: 48)
            }
            .buttonStyle(AlbumGlassPlayButtonStyle())
            .disabled(!songsAvailable)
            .accessibilityIdentifier("albumPlayAll")

            Button { toggleSubscribeFromPlus() } label: {
                Image(systemName: isSubscribed ? "checkmark" : "plus")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(AlbumCircleActionButtonStyle())
            .disabled(isSubscribing || isLoading || !canCollect)
            .accessibilityLabel(isSubscribed ? "已加入资料库，点按取消" : "加入资料库")
            .accessibilityValue(isSubscribed ? "已加入" : "未加入")
            .accessibilityIdentifier("albumSubscribe")
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, contentInset)
        .padding(.top, usesFullBleedHero ? 8 : 16)
    }

    // MARK: - Phone AM metadata / actions

    /// AM 同款纯文字元信息行：仅渲染真实拿到的流派 / 年份 / 音质。
    /// 缺失项直接省略（不显示任何「暂无」占位），分隔圆点只出现在两个
    /// 实际存在的项目之间；三项都为空时整行不占位。
    @ViewBuilder
    private func phoneMetadataRow(_ album: AlbumDetail) -> some View {
        let genre = resolvedGenre(album)
        let year = resolvedYear(album).map { "\($0)年" }
        let badges = currentQuality?.badges ?? []
        let hasQuality = currentQuality != nil && !badges.isEmpty
        if genre != nil || year != nil || hasQuality {
            HStack(spacing: 6) {
                if let genre {
                    Text(genre)
                    if year != nil || hasQuality {
                        Text("·")
                            .foregroundStyle(Color.white.opacity(0.46))
                    }
                }
                if let year {
                    Text(year)
                    if hasQuality {
                        Text("·")
                            .foregroundStyle(Color.white.opacity(0.46))
                    }
                }
                if let quality = currentQuality, !badges.isEmpty {
                    Button { showQualityDetails = true } label: {
                        Text(badges.map(\.title).joined(separator: " · "))
                            .foregroundStyle(Color.white.opacity(0.72))
                            .lineLimit(1)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(quality.badgeAccessibilityLabel)
                    .accessibilityHint("查看专辑音质详情")
                    .accessibilityIdentifier("albumQualityBadges")
                }
            }
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(Color.white.opacity(0.72))
            .lineLimit(1)
            .minimumScaleFactor(0.72)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, contentInset)
            .padding(.top, 6)
        }
    }

    /// AM 同款按钮排：随机（玻璃圆钮，48）/ 纯白播放胶囊（160×48，黑图标
    /// 黑字，不带任何色调染色）/ 收藏（玻璃圆钮，48）。播放键阴影比两侧
    /// 圆钮更明显，形成主要按钮浮起、其余同排按钮次一级的层级。
    private func phoneAlbumActionRow(_ album: AlbumDetail) -> some View {
        let songsAvailable = !displayedTracks.isEmpty
        let canCollect = provider.supports(.collectionAlbums)
        return HStack(spacing: 14) {
            Button { shuffleAll(album) } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 20, weight: .semibold))
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(AlbumPhoneCircleButtonStyle())
            .disabled(!songsAvailable)
            .accessibilityLabel("随机播放")
            .accessibilityIdentifier("albumShuffleAll")

            Button { playAll(album) } label: {
                HStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 16, weight: .bold))
                    Text("播放")
                        .font(.system(size: 18, weight: .bold))
                }
                .frame(width: 160, height: 48)
            }
            .buttonStyle(AlbumPhonePlayButtonStyle())
            .disabled(!songsAvailable)
            .accessibilityLabel("播放")
            .accessibilityIdentifier("albumPlayAll")

            Button { toggleSubscribeFromPlus() } label: {
                Image(systemName: isSubscribed ? "checkmark" : "plus")
                    .font(.system(size: 21, weight: .semibold))
                    .frame(width: 48, height: 48)
            }
            .buttonStyle(AlbumPhoneCircleButtonStyle())
            .disabled(isSubscribing || isLoading || !canCollect)
            .accessibilityLabel(isSubscribed ? "已加入资料库，点按取消" : "加入资料库")
            .accessibilityValue(isSubscribed ? "已加入" : "未加入")
            .accessibilityIdentifier("albumSubscribe")
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, contentInset)
        .padding(.top, 12)
    }

    private func toggleSubscribeFromPlus() {
        guard provider.supports(.collectionAlbums) else {
            ToastCenter.shared.show(String(localized: "当前平台不支持收藏专辑"))
            return
        }
        guard account.isLoggedIn(on: provider) else {
            ToastCenter.shared.show(String(localized: "请先登录后再加入资料库"))
            return
        }
        toggleSubscribe()
    }

    private func playAll(_ album: AlbumDetail) {
        let songs = displayedTracks
        guard !songs.isEmpty else { return }
        player.play(tracks: songs, source: .album(albumID),
                    context: .album(id: albumID, name: album.name))
    }

    private func shuffleAll(_ album: AlbumDetail) {
        let songs = displayedTracks
        guard !songs.isEmpty else { return }
        player.playShuffled(tracks: songs, source: .album(albumID),
                            context: .album(id: albumID, name: album.name))
    }

    // MARK: - Track list

    @ViewBuilder
    private func albumTrackSection(_ album: AlbumDetail) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            let query = filter.trimmingCharacters(in: .whitespacesAndNewlines)
            if displayedTracks.isEmpty && !query.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
                    .padding(.horizontal, contentInset)
            } else if !displayedTracks.isEmpty {
                // Phone: the top rule aligns with the track-title column
                // (page inset + number column + HStack gap) and shares the
                // row separators' slightly stronger 10% rule.
                let separatorLeading = phoneAlbumChrome
                    ? contentInset + 28 + Theme.Spacing.control
                    : contentInset + 28
                MusicLibrarySeparator(leadingInset: separatorLeading,
                                      trailingInset: contentInset,
                                      color: phoneAlbumChrome ? Color.white.opacity(0.10) : nil)
                MusicTrackPanel(tracks: displayedTracks,
                                scrollsHorizontally: false,
                                source: .album(albumID),
                                context: .album(id: albumID, name: album.name),
                                playbackQueue: tracks,
                                showsLikeButton: false,
                                showsRowSeparators: true,
                                style: .albumTrack,
                                albumArtistName: album.artist?.name,
                                forceSingleColumn: true,
                                showsVerticalPanelPadding: !phoneAlbumChrome)
            }
            if !tracks.isEmpty {
                PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                  placeholder: String(localized: "在专辑中搜索"))
                    .padding(.horizontal, contentInset)
                    .aboveHorizontalScroller()
                    .padding(.top, 2)
            }
        }
        .padding(.top, phoneAlbumChrome ? 20 : 18)
    }

    // MARK: - Album note

    /// Phone AM description: two lines by default with a small grey
    /// Simplified-Chinese “更多” at the end; tapping expands the whole text
    /// with a small grey “收起”. Body copy is 15pt with relaxed line spacing.
    @ViewBuilder
    private func phoneDescriptionSection(_ description: String, source: String?) -> some View {
        // 15pt body fits roughly 26 CJK glyphs per line on a 430pt phone
        // (390pt text width), so require >50 CJK-equivalent units before
        // offering 更多 — avoids a pointless control on two-line-short copy.
        let needsToggle = descriptionToggleNeeded(description, displayUnitThreshold: 100)
        VStack(alignment: .leading, spacing: 4) {
            if descriptionExpanded {
                Text(description)
                    .font(.system(size: 15, weight: .regular))
                    .foregroundStyle(Color.white.opacity(0.82))
                    .lineSpacing(4)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if needsToggle {
                    phoneDescriptionToggle(expanded: true)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(description)
                        .font(.system(size: 15, weight: .regular))
                        .foregroundStyle(Color.white.opacity(0.82))
                        .lineLimit(2)
                        .lineSpacing(4)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    if needsToggle {
                        phoneDescriptionToggle(expanded: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, contentInset)
        .padding(.top, 18)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: descriptionExpanded)
    }

    private func phoneDescriptionToggle(expanded: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                descriptionExpanded.toggle()
            }
        } label: {
            // Text(verbatim:) keeps the control Simplified Chinese regardless
            // of system language/localization fallbacks.
            Text(verbatim: expanded ? "收起" : "更多")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.58))
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "收起专辑介绍" : "展开完整专辑介绍")
        .accessibilityIdentifier("albumDescriptionToggle")
    }

    @ViewBuilder
    private func descriptionSection(_ description: String, source: String?) -> some View {
        let needsToggle = descriptionToggleNeeded(description)
        // 图1没有“专辑介绍”标题或来源行：默认两行正文，更多与第二行
        // 同基线；来源仍保留在数据模型中，但不自造一条可见来源文案。
        VStack(alignment: .leading, spacing: 4) {
            if descriptionExpanded {
                Text(description)
                    .font(.system(size: 17, weight: usesFullBleedHero ? .semibold : .regular))
                    .foregroundStyle(.primary.opacity(0.72))
                    .lineSpacing(0)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
                if needsToggle {
                    descriptionToggleButton(expanded: true)
                        .frame(maxWidth: .infinity, alignment: .trailing)
                }
            } else {
                HStack(alignment: .lastTextBaseline, spacing: 6) {
                    Text(description)
                        .font(.system(size: 17, weight: usesFullBleedHero ? .semibold : .regular))
                        .foregroundStyle(.primary.opacity(0.72))
                        .lineLimit(2)
                        .lineSpacing(0)
                        .multilineTextAlignment(.leading)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                    if needsToggle {
                        descriptionToggleButton(expanded: false)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .padding(.horizontal, contentInset)
        .padding(.top, 18)
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: descriptionExpanded)
    }

    private func descriptionToggleButton(expanded: Bool) -> some View {
        Button {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                descriptionExpanded.toggle()
            }
        } label: {
            Text(expanded ? "收起" : "更多")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.primary)
                .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(expanded ? "收起专辑介绍" : "展开完整专辑介绍")
        .accessibilityIdentifier("albumDescriptionToggle")
    }

    private func descriptionToggleNeeded(_ text: String, displayUnitThreshold: Int = 84) -> Bool {
        // 旧 110-character 阈值漏掉图1这种约两行、以中文为主的介绍。
        // CJK 按约两个拉丁字符宽度计入；只是决定是否提供展开入口，
        // 不伪造正文或音质字段。实际截断位置仍由 Text(lineLimit: 2) 决定。
        let displayUnits = text.unicodeScalars.reduce(into: 0) { partial, scalar in
            switch scalar.value {
            case 0x2E80...0xA4CF, 0xAC00...0xD7AF, 0xF900...0xFAFF, 0xFE30...0xFE4F, 0xFF00...0xFF60:
                partial += 2
            default:
                partial += 1
            }
        }
        return displayUnits > displayUnitThreshold || text.filter { $0 == "\n" }.count >= 2
    }

    // MARK: - Release metadata

    @ViewBuilder
    private func releaseInfoSection(_ album: AlbumDetail) -> some View {
        let lines = releaseInfoLines(album)
        if lines.isEmpty {
            if !phoneAlbumChrome {
                VStack(alignment: .leading, spacing: 8) {
                    SectionHeader(title: "发行信息")
                    Text("发布时间暂无")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, contentInset)
                .padding(.top, 18)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                SectionHeader(title: "发行信息")
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(lines.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }
                }
            }
            .padding(.horizontal, contentInset)
            .padding(.top, 18)
        }
    }

    private func releaseInfoLines(_ album: AlbumDetail) -> [String] {
        var lines: [String] = []
        if let date = resolvedReleaseDate(album) {
            lines.append(date.formatted(date: .long, time: .omitted))
        }
        let count = tracks.isEmpty ? album.size : tracks.count
        var countParts: [String] = []
        if count > 0 { countParts.append("\(count) 首歌曲") }
        let totalMS = tracks.reduce(0) { $0 + max(0, $1.durationMS) }
        if totalMS > 0 { countParts.append(Formatters.longDuration(TimeInterval(totalMS) / 1000)) }
        if !countParts.isEmpty { lines.append(countParts.joined(separator: " · ")) }
        let genre = phoneAlbumChrome ? resolvedGenre(album) : cleaned(album.genre)
        if let genre {
            lines.append("流派：\(genre)")
        }
        if let subType = cleaned(album.subType) {
            lines.append("类型：\(subType)")
        }
        let copyright = phoneAlbumChrome
            ? (cleanedMetadata(fetchedMetadata?.copyright) ?? cleaned(album.copyright))
            : cleaned(album.copyright)
        let company = phoneAlbumChrome
            ? (cleanedMetadata(fetchedMetadata?.recordLabel) ?? cleaned(album.company))
            : cleaned(album.company)
        if let copyright { lines.append(copyright) }
        if let company, company != copyright {
            if company.contains("℗") || company.contains("©") || company.contains("(P)") || company.contains("(C)") {
                lines.append(company)
            } else {
                lines.append("唱片公司：\(company)")
            }
        }
        return lines
    }

    // MARK: - More by artist

    @ViewBuilder
    private func otherAlbumsSection(_ album: AlbumDetail) -> some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.section) {
            SectionHeader(title: otherAlbumsTitle(album))
                .padding(.horizontal, contentInset)
                .padding(.top, Theme.Spacing.control)

            ProfileDetailCoverShelf(itemCount: otherAlbums.count, resetKey: albumID, loading: otherAlbumLoading) { visibleCount in
                ForEach(otherAlbums.prefix(visibleCount)) { item in
                    NavigationLink(value: Destination.album(item.id)) {
                        CoverCardBody(coverURL: item.picUrl?.resizedImageURL(384),
                                      title: item.name,
                                      subtitle: Formatters.date(fromMS: item.publishTime),
                                      albumZoomID: item.id)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
    }

    private func otherAlbumsTitle(_ album: AlbumDetail) -> LocalizedStringKey {
        if let name = cleaned(album.artist?.name) {
            return "更多来自 \(name)"
        }
        return "更多来自此艺人"
    }

    // MARK: - Loading / error

    private var albumLoadingPage: some View {
        GeometryReader { geometry in
            let columnWidth = pageColumnWidth(for: geometry.size.width)
            let side = coverSide(for: columnWidth)
            ScenePreservingScrollView {
                VStack(spacing: 0) {
                    SkeletonView(cornerRadius: 10)
                        .frame(width: side, height: side)
                        .padding(.top, isCompact ? 10 : 24)
                    SkeletonView(cornerRadius: 6)
                        .frame(width: min(columnWidth * 0.55, 220), height: 26)
                        .padding(.top, 18)
                    SkeletonView(cornerRadius: 5)
                        .frame(width: 110, height: 16)
                        .padding(.top, 8)
                    // 骨架与真实页同构同序：元信息单行（左对齐）→ 按钮排 → 介绍 → 曲目。
                    SkeletonView(cornerRadius: 5)
                        .frame(width: 180, height: 14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, contentInset)
                        .padding(.top, 6)
                    HStack(spacing: 10) {
                        SkeletonView(cornerRadius: 22).frame(width: 44, height: 44)
                        SkeletonView(cornerRadius: 22).frame(width: 140, height: 44)
                        SkeletonView(cornerRadius: 22).frame(width: 44, height: 44)
                    }
                    .frame(maxWidth: 430)
                    .frame(maxWidth: .infinity)
                    .padding(.horizontal, contentInset)
                    .padding(.top, 20)
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonView(cornerRadius: 5).frame(width: 82, height: 18)
                        SkeletonView(cornerRadius: 5).frame(maxWidth: .infinity).frame(height: 34)
                        SkeletonView(cornerRadius: 5).frame(maxWidth: .infinity).frame(height: 16)
                    }
                    .padding(.horizontal, contentInset)
                    .padding(.top, 14)
                    MusicLibraryLoadingView(rowsPerColumn: 6, scrollsHorizontally: false, forceSingleColumn: true)
                        .padding(.top, 14)
                    PlayerClearanceSpacer()
                }
                .frame(maxWidth: columnWidth)
                .frame(maxWidth: .infinity)
            }
        }
    }

    private var albumErrorPage: some View {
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

    private var descriptionSheet: some View {
        NavigationStack {
            ScenePreservingScrollView {
                Text(resolvedDescription?.text ?? "")
                    .padding(Theme.Spacing.phonePage)
                    .frame(maxWidth: .infinity, alignment: .leading)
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

    // MARK: - Data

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
            let hadAlbum = album != nil
            let hadLanding = landingAlbum != nil || transitionSeedImage != nil
            let isNewAlbum = album?.id != response.album.id
            album = response.album
            landingAlbum = nil
            tracks = response.songs
            if isNewAlbum {
                descriptionExpanded = false
                coverScrollProgress = 0
                // A page that landed on the transition-seeded hero may
                // already be scrolled by the time the request finishes; keep
                // its live scroll FX instead of snapping the hero back.
                if !hadLanding { scrollFX.reset() }
                // On a first load seeded from the card transition keep the
                // sampled page tone until the real cover assets resolve; it
                // is then eased to the final value instead of flashing the
                // fallback colour.
                if hadAlbum || transitionSeedTone == nil {
                    albumTone = nil
                    albumToneSource = nil
                }
                albumQuality = nil
                fetchedNotes = nil
                fetchedMetadata = nil
            }
            qualityReloadToken &+= 1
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

    /// 平台只对曲目返回播放音质档位；选中专辑中第一首可解析平台曲目作为
    /// 代表曲目异步探测，不阻塞专辑详情、封面与播放按钮，也不写死任何档位。
    @MainActor
    private func loadAlbumQuality() async {
        guard album != nil, album?.id == albumID, !tracks.isEmpty else { return }
        let probe = tracks.first(where: { $0.platformSong != nil }) ?? tracks[0]
        let probeProvider = probe.provider
        // 同一张专辑刷新时保留已显示徽标，等新结果到位后替换，避免闪隐。
        if albumQuality?.albumID != albumID || albumQuality?.trackID != probe.id {
            albumQuality = nil
        }
        var options: [AudioQualityOption] = []
        do {
            options = try await MusicLibrary.songAudioQualityOptions(id: probe.id)
        } catch {
            options = []
        }
        guard !Task.isCancelled else { return }
        if options.isEmpty {
            options = Self.kugouMetadataQualities(for: probe)
        }
        guard !Task.isCancelled, !options.isEmpty else { return }
        let snapshot = AlbumQualitySnapshot(albumID: albumID, trackID: probe.id, trackName: probe.name,
                                            provider: probeProvider, options: options)
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.2)) {
            albumQuality = snapshot
        }
    }

    private static func kugouMetadataQualities(for track: Track) -> [AudioQualityOption] {
        guard let kugou = track.platformSong?.kugou,
              let hashes = kugou.qualityHashes, !hashes.isEmpty else { return [] }
        let order: [AudioQuality] = [.standard, .higher, .exhigh, .lossless, .hires]
        return order.compactMap { quality in
            var hash = hashes[quality.rawValue] ?? ""
            if hash.isEmpty, quality == .standard { hash = kugou.hash ?? "" }
            guard !hash.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
            return AudioQualityOption(quality: quality,
                                      title: AudioQualityOption.unifiedTitle(quality: quality, provider: .kugou))
        }
    }

    private func page(_ album: AlbumDetail) -> PlatformPage {
        .album(album, id: albumID, tracks: tracks, provider: provider)
    }

    private func cleaned(_ value: String?) -> String? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let placeholders: Set<String> = [
            "暂无", "暂无简介", "暂无介绍", "暂无描述", "暂无评语", "无简介", "无介绍",
            "暂无流派", "流派暂无", "暂无年份", "年份暂无", "音质暂无", "专辑介绍暂无",
            "no description", "none", "null", "-", "n/a"
        ]
        let core = trimmed.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters))
        if placeholders.contains(trimmed.lowercased()) || placeholders.contains(core.lowercased()) {
            return nil
        }
        return trimmed
    }

    /// Metadata strings come from catalog HTML/plain text; strip light HTML and
    /// treat known placeholder strings as absent so they are never rendered.
    private func cleanedMetadata(_ value: String?) -> String? {
        guard let value else { return nil }
        if let cleaned = AlbumNotesService.cleaned(value) { return cleaned }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 2 else { return nil }
        return cleaned(trimmed)
    }

    // MARK: - Top capsule (share + more)

    private func albumShareText(_ album: AlbumDetail) -> String {
        var lines = [displayName(album)]
        if let artist = cleaned(album.artist?.name) { lines.append(artist) }
        if provider == .netease, albumID > 0 {
            lines.append("https://music.163.com/#/album?id=\(albumID)")
        }
        return lines.joined(separator: "\n")
    }

    /// iOS 26 的 ToolbarItemGroup 自己给每个按钮 44pt 命中区。如果图标标签里
    /// 再套一个 44×44 的 frame，系统会把它当成「一个 44pt 宽的普通内容」再套
    /// 一层玻璃按钮内边距：实测整只胶囊从 AM 的 104pt 涨到 140pt（图标中心
    /// 距约 56pt→74pt；图标本体和点间距几乎一致）。
    /// 因此系统工具栏路径只给 22×22 的同尺寸图标画布（远小于 44 命中格，
    /// 不会触发二次内边距），由系统给两个按钮相同的命中格；旧系统自绘胶囊
    /// 仍保留 44×44 命中区和 8pt 水平内边距（总宽同样是 44+44+16=104pt）。
    /// `square.and.arrow.up` 的方形盒体在视觉上比点阵低约 1pt，统一画布后
    /// 再上移 1pt 做光学对齐；两个 glyph 必须走同一 helper，避免 ShareLink
    /// 与 Menu 标签尺寸不一致导致胶囊内左右间距不等。
    @ViewBuilder
    private func albumToolbarGlyph(_ systemName: String,
                                   ink: Color,
                                   legacyHitTarget: Bool,
                                   opticalOffsetY: CGFloat = 0) -> some View {
        if phoneAlbumChrome {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(ink)
                .frame(width: 22, height: 22)
                .offset(y: opticalOffsetY)
                .frame(width: legacyHitTarget ? 44 : 22,
                       height: legacyHitTarget ? 44 : 22)
                .contentShape(Rectangle())
        } else {
            // iPad/Mac: keep the pre-existing raw-symbol layout untouched.
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: legacyHitTarget ? 44 : nil,
                       height: legacyHitTarget ? 44 : nil)
                .contentShape(Rectangle())
        }
    }

    private func albumShareGlyph(legacyHitTarget: Bool, ink: Color) -> some View {
        albumToolbarGlyph("square.and.arrow.up",
                          ink: ink,
                          legacyHitTarget: legacyHitTarget,
                          opticalOffsetY: -1)
    }

    private func albumMoreGlyph(legacyHitTarget: Bool, ink: Color) -> some View {
        albumToolbarGlyph("ellipsis",
                          ink: ink,
                          legacyHitTarget: legacyHitTarget)
    }

    @ViewBuilder
    private func albumShareControl(_ album: AlbumDetail,
                                   legacyHitTarget: Bool = false,
                                   ink: Color) -> some View {
        ShareLink(item: albumShareText(album)) {
            albumShareGlyph(legacyHitTarget: legacyHitTarget, ink: ink)
        }
        .accessibilityLabel("分享专辑")
        .accessibilityIdentifier("albumShare")
    }

    @ViewBuilder
    private func albumMoreControl(_ album: AlbumDetail,
                                  legacyHitTarget: Bool = false,
                                  ink: Color) -> some View {
        Menu {
            albumMenuItems(album)
        } label: {
            albumMoreGlyph(legacyHitTarget: legacyHitTarget, ink: ink)
        }
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("albumMoreActions")
    }

    @ViewBuilder
    private func albumTopCapsule(_ album: AlbumDetail) -> some View {
        // iOS 26 在 .toolbar 中直接使用 ToolbarItemGroup（见上），系统只生成
        // 一个共享玻璃胶囊。这里仅是旧系统的单层材料回退，内部动作不再带
        // 背景、描边、阴影或第二条玻璃；图1没有分隔线，因此不再自添分隔线。
        // 旧系统的 `.ultraThinMaterial` 需要与页面相同的明暗环境，否则深色
        // 封面上会得到一层亮材质 + 白字的低对比组合。
        let buttons = HStack(spacing: 0) {
            albumShareControl(album, legacyHitTarget: true, ink: phoneAlbumChrome ? .white : toolbarInk)
            albumMoreControl(album, legacyHitTarget: true, ink: phoneAlbumChrome ? .white : toolbarInk)
        }
        .buttonStyle(.plain)
        .menuStyle(.borderlessButton)
        .foregroundStyle(phoneAlbumChrome ? Color.white : toolbarInk)
        .modifier(PhoneToolbarColorSchemeModifier(scheme: phoneAlbumChrome ? toolbarColorScheme : nil))
        .padding(.horizontal, 8)
        .frame(height: 44)
        if phoneAlbumChrome {
            // Same frosted material + rim highlight + shadow recipe as the
            // legacy back circle, so 返回 / 分享 / 更多 read as one family and
            // stay legible on both bright and dark artwork.
            buttons
                .albumChromeGlass(Capsule())
                .preparesPlatforms(of: page(album))
        } else {
            buttons
                .compatSingleGlass(in: Capsule())
                .preparesPlatforms(of: page(album))
        }
    }

    @ViewBuilder
    private func albumGlassBackButton() -> some View {
        Button { dismiss() } label: {
            Image(systemName: "chevron.backward")
                .font(.system(size: 17, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 44, height: 44)
                .contentShape(Circle())
                .albumChromeGlass(Circle())
        }
        .buttonStyle(.plain)
        .environment(\.colorScheme, .dark)
        .accessibilityLabel("返回")
        .accessibilityIdentifier("albumBackGlass")
    }

    @ViewBuilder
    private func albumMenuItems(_ album: AlbumDetail) -> some View {
        if provider.supports(.collectionAlbums), account.isLoggedIn(on: provider) {
            Button { toggleSubscribe() } label: {
                Label(isSubscribed ? "取消收藏专辑" : "收藏专辑",
                      systemImage: isSubscribed ? "star.slash" : "star")
            }
            .disabled(isSubscribing || isLoading)
        }
        if let artist = album.artist, artist.id != 0, let name = cleaned(artist.name) {
            NavigationLink(value: Destination.artist(artist.id)) {
                Label("查看歌手：\(name)", systemImage: "person.fill")
            }
        }
        if resolvedDescription != nil {
            Button { showFullDescription = true } label: {
                Label("专辑简介", systemImage: "text.alignleft")
            }
        }
        ShareLink(item: albumShareText(album)) {
            Label("分享专辑", systemImage: "square.and.arrow.up")
        }
        PlatformPageMenu(page: page(album), replace: replaceDestination)
        DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)",
                                 name: album.name, menuPresentation: true)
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
}

// MARK: - Album artwork (still + optional silent motion)

/// 紧凑专辑页：静态封面始终全幅铺顶，动态视频就绪后在同一几何位置覆盖；
/// 没有动态资源不再退回圆角卡片。宽屏/桌面仍保留既有 framed 布局。
private struct AlbumDetailArtwork: View {
    let artworkURL: String?
    let side: CGFloat
    let columnWidth: CGFloat
    let motionURL: URL?
    let motionBase: Color?
    let motionPlaying: Bool
    var bleedsToTop = false
    @State private var motionReady = false

    /// 直接按用户提供的 1290×2796、3× AM 实机图换算：430pt 宽时，
    /// 标题字形顶约 452pt。24/22pt 候选字体映射、行距与底部间距合计后，
    /// 全幅 header 取约 510pt；元信息不再额外下移，按钮排仅留 8pt 间距。
    /// 这是对本张实机图的几何标定，不冒充 Apple 官方字体度量；其它宽度平滑收缩。
    private var fullBleedHeight: CGFloat {
        guard bleedsToTop else { return min(columnWidth * 1.22, 540) }
        return min(max(columnWidth + 80, 460), 560)
    }

    var body: some View {
        Group {
            if bleedsToTop || motionURL != nil {
                fullBleed
            } else {
                framed
            }
        }
        .accessibilityHidden(true)
        .onChange(of: motionURL) { _ in motionReady = false }
    }

    private var framed: some View {
        CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
            .frame(width: side, height: side)
            .clipped()
            .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.14), lineWidth: 1)
            }
            .shadow(color: .black.opacity(0.28), radius: 18, y: 8)
    }

    private var fullBleed: some View {
        VStack(spacing: 0) {
            ZStack {
                CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
                    .frame(width: columnWidth, height: fullBleedHeight)
                    .clipped()
                #if os(iOS)
                if let motionURL {
                    LoopingVideo(url: motionURL, playing: motionPlaying,
                                 onReady: { motionReady = true })
                        .frame(width: columnWidth, height: fullBleedHeight)
                        .opacity(motionReady ? 1 : 0)
                        .animation(.easeInOut(duration: 0.35), value: motionReady)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
                // 底部渐隐进封面底色，与下方溶回页面的色带接成一片。
                LinearGradient(stops: [.init(color: .clear, location: 0.48),
                                       .init(color: (bleedsToTop ? Color.black : (motionBase ?? .black)).opacity(0.82), location: 0.82),
                                       .init(color: bleedsToTop ? Color.black : (motionBase ?? .black), location: 1)],
                               startPoint: .top, endPoint: .bottom)
                    .allowsHitTesting(false)
            }
            .frame(width: columnWidth, height: fullBleedHeight)
            .clipped()
            LinearGradient(colors: [bleedsToTop ? Color.black : (motionBase ?? .black),
                                    (bleedsToTop ? Color.black : (motionBase ?? .black)).opacity(0)],
                           startPoint: .top, endPoint: .bottom)
                .frame(width: columnWidth, height: bleedsToTop ? 0 : 44)
                .allowsHitTesting(false)
        }
    }
}

/// 图1中的 AM 播放键是实色白底黑字，不再沿用更早“透明玻璃播放键”的推测。
/// 标签已给定 160×48 的实机换算尺寸，这里只负责颜色与轻量按压反馈。
private struct AlbumGlassPlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        // AM 实拍：深色下白胶囊黑字、浅色下黑胶囊白字（非透明玻璃）。
        configuration.label
            .foregroundStyle(colorScheme == .dark ? Color.black : Color.white)
            .background(colorScheme == .dark ? Color.white : Color.black, in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

private struct AlbumCircleActionButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme
    func makeBody(configuration: Configuration) -> some View {
        let foreground = colorScheme == .dark ? Color.white : Theme.accent
        let fill = colorScheme == .dark ? Color.white.opacity(0.16) : Theme.accent.opacity(0.12)
        configuration.label
            .foregroundStyle(foreground)
            .background(fill, in: Circle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

// MARK: - Phone album AM components

/// Full-bleed phone hero artwork: static cover underneath, silent looping
/// motion cover fading in above it (including the motion asset's own baked-in
/// title lettering), then a lower gradient that dissolves into the exact
/// cover-tone page colour. The cover layer carries the scroll parallax,
/// overscroll enlarge + blur, and the motion player is paused/released with
/// page visibility, app phase, low-power/reduce-motion and off-screen state.
private struct AlbumPhoneHeroCover: View {
    let albumID: Int
    let artworkURL: String?
    let columnWidth: CGFloat
    let height: CGFloat
    let motionURL: URL?
    let motionPlaying: Bool
    let motionPageActive: Bool
    let toneColor: Color
    @ObservedObject var fx: AlbumScrollFX
    let seedImage: PlatformImage?

    @State private var motionReady = false
    @State private var motionFailed = false

    var body: some View {
        let collapse = min(max(fx.collapse, 0), 1)
        let overscroll = max(fx.overscroll, 0)
        let heroHeight = max(height, 1)
        // The complete 1:1 cover stays full width and uncropped at rest. Only
        // the artwork layers move/scale (never the fixed gradients or page
        // tone), so scrolling keeps the layered drag feel instead of moving a
        // single blurred block. No blur is applied to the artwork itself; the
        // independent frost layer above the page supplies that.
        let artSide = min(columnWidth, heroHeight)
        let topBleed = min(overscroll, 24)
        // Pull-down enlarges the artwork; scrolling up lets it drift with a
        // gentle parallax. Width stays full-bleed because it never scales below 1.
        let artScale = 1.0 + (overscroll + topBleed) / max(artSide, 1)
        let artOffsetY = collapse * heroHeight * 0.16 - overscroll - topBleed
        let videoMounted = fx.heroVideoMounted && motionPageActive
        let videoPlaying = motionPlaying && fx.heroNearScreen && videoMounted

        ZStack(alignment: .top) {
            toneColor

            // Artwork stack: the only layer that scales/offsets while
            // scrolling. The square fades smoothly into the page tone before
            // its bottom edge, so no artwork edge or horizontal seam can show.
            ZStack {
                // Clear placeholder: the exact tone colour is already beneath, so
                // a loading/failed still never flashes grey or leaves a blank box.
                CachedAsyncImage(url: artworkURL?.resizedImageURL(1536),
                                 animated: false,
                                 seedImage: seedImage) {
                    Color.clear
                }
                .frame(width: artSide, height: artSide)
                #if os(iOS)
                if let motionURL, !motionFailed, videoMounted {
                    LoopingVideo(url: motionURL, playing: videoPlaying,
                                 onReady: { motionReady = true },
                                 onFailure: { motionFailed = true; motionReady = false })
                        .frame(width: artSide, height: artSide)
                        .opacity(motionReady ? 1 : 0)
                        .animation(.easeInOut(duration: 0.35), value: motionReady)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
            }
            .frame(width: artSide, height: artSide, alignment: .top)
            .clipped()
            .mask(
                LinearGradient(stops: [
                    .init(color: .black, location: 0),
                    .init(color: .black, location: 0.72),
                    .init(color: .black.opacity(0.55), location: 0.86),
                    .init(color: .clear, location: 1)
                ], startPoint: .top, endPoint: .bottom)
            )
            // Hide only the cover artwork during the shared-element hand-off;
            // the floating cover occupies this exact square until then.
            .sharedZoomDestinationHidesContent(destination: .album(albumID))
            .scaleEffect(artScale, anchor: .top)
            .offset(y: artOffsetY)

            // Fixed dissolve into the exact page base tone.
            LinearGradient(stops: [
                .init(color: .clear, location: 0),
                .init(color: .clear, location: 0.56),
                .init(color: toneColor.opacity(0.46), location: 0.76),
                .init(color: toneColor.opacity(0.88), location: 0.90),
                .init(color: toneColor, location: 1)
            ], startPoint: .top, endPoint: .bottom)
                .frame(width: columnWidth, height: heroHeight)
                .allowsHitTesting(false)

            // Subtle top scrim so white status bar / toolbar glyphs and glass
            // chrome stay legible over bright covers; kept short and light so
            // it never washes out the motion artwork's own baked-in lettering.
            LinearGradient(stops: [
                .init(color: .black.opacity(0.22), location: 0),
                .init(color: .black.opacity(0.07), location: 0.55),
                .init(color: .clear, location: 1)
            ], startPoint: .top, endPoint: .bottom)
                .frame(height: 96)
                .frame(maxHeight: .infinity, alignment: .top)
                .allowsHitTesting(false)
        }
        .frame(width: columnWidth, height: heroHeight, alignment: .top)
        // Live morph target uses the untransformed square (independent of the
        // scroll parallax/scale), matching the full 1:1 cover frame.
        .overlay(alignment: .top) {
            Color.clear
                .frame(width: artSide, height: artSide)
                .sharedZoomDestinationAnchor(destination: .album(albumID), cornerRadius: 0)
                .allowsHitTesting(false)
        }
        .onChange(of: motionURL) { _ in
            motionReady = false
            motionFailed = false
        }
        .onChange(of: videoMounted) { mounted in
            if !mounted { motionReady = false }
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

#if os(iOS)
/// Independent blur region pinned over the top of the album page. It never
/// blurs the artwork view itself: the artwork stays a sharp, complete square
/// underneath and this separate layer fades a material blur in only as the
/// page scrolls up. Pulling down keeps `collapse` at zero, so no blur appears.
private struct AlbumArtworkTopFrost: View {
    @ObservedObject var fx: AlbumScrollFX

    var body: some View {
        let collapse = min(max(fx.collapse, 0), 1)
        let frost = albumSmoothstep(0.02, 0.55, collapse)
        ZStack(alignment: .top) {
            if frost > 0.004 {
                AlbumTopFrostMaterial()
                    .opacity(Double(frost))
                    .mask(
                        LinearGradient(stops: [
                            .init(color: .black, location: 0),
                            .init(color: .black, location: 0.52),
                            .init(color: .clear, location: 1)
                        ], startPoint: .top, endPoint: .bottom)
                    )
            }
        }
    }
}

private struct AlbumTopFrostMaterial: UIViewRepresentable {
    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: .systemUltraThinMaterialDark))
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}
#endif

/// Phone hero title block. Observes `AlbumScrollFX` directly so its opacity /
/// ghosting cross-fade updates never re-render the whole album page.
private struct AlbumPhoneHeroTitleBlock: View {
    let title: String
    let artistName: String?
    let artistID: Int
    @ObservedObject var fx: AlbumScrollFX

    var body: some View {
        let collapse = min(max(fx.collapse, 0), 1)
        let opacity = 1 - albumSmoothstep(0.26, 0.88, collapse)
        let drift = -collapse * 12

        VStack(spacing: 4) {
            Text(title)
                .font(.system(size: 30, weight: .bold))
                .foregroundStyle(Color.white)
                .multilineTextAlignment(.center)
                .lineLimit(2)
                .minimumScaleFactor(0.8)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: .black.opacity(0.34), radius: 8, x: 0, y: 2)
                .accessibilityAddTraits(.isHeader)
                .appMainTitle()
            if let artistName, !artistName.isEmpty {
                Group {
                    if artistID != 0 {
                        NavigationLink(value: Destination.artist(artistID)) {
                            Text(artistName)
                        }
                        .accessibilityLabel("查看歌手：\(artistName)")
                    } else {
                        Text(artistName)
                    }
                }
                .font(.system(size: 24, weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.68))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 20)
        .frame(maxWidth: .infinity, alignment: .center)
        .opacity(Double(opacity))
        .offset(y: drift)
        .allowsHitTesting(collapse < 0.30)
        .accessibilityHidden(collapse > 0.9)
    }
}

/// Compact navigation title that cross-fades in while the big hero title is
/// still fading out. The deliberate overlap (0.26…0.70 collapse) produces the
/// ghosting hand-off; there is no hard on/off step and scrolling back to the
/// top reverses it continuously.
private struct AlbumCompactNavTitle: View {
    let title: String
    @ObservedObject var fx: AlbumScrollFX

    var body: some View {
        let appear = albumSmoothstep(0.10, 0.70, min(max(fx.collapse, 0), 1))
        Text(title)
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(Color.white)
            .lineLimit(1)
            .minimumScaleFactor(0.75)
            .frame(maxWidth: 190)
            .opacity(Double(appear))
            .offset(y: (1 - appear) * 6)
            .accessibilityHidden(appear < 0.35)
            .accessibilityAddTraits(.isHeader)
    }
}

/// AM play pill: always pure white with black glyph/text on the phone album
/// page (never tinted), lifted by a soft two-stage shadow.
private struct AlbumPhonePlayButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.black)
            .background(Color.white, in: Capsule())
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.65), lineWidth: 0.5))
            .compositingGroup()
            .shadow(color: .black.opacity(0.32), radius: 14, x: 0, y: 8)
            .shadow(color: .black.opacity(0.18), radius: 2.5, x: 0, y: 1)
            .opacity(isEnabled ? (configuration.isPressed ? 0.88 : 1) : 0.42)
            .scaleEffect(configuration.isPressed ? 0.975 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Capsule())
    }
}

/// Secondary action circle: dark frosted material matching the AM dark
/// translucent circles, same 48pt geometry as before, soft lower shadow so
/// the row has hierarchy beneath the brighter play pill.
private struct AlbumPhoneCircleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Color.white)
            .background {
                Circle().fill(.ultraThinMaterial)
                Circle().fill(Color.black.opacity(colorScheme == .dark ? 0.20 : 0.28))
                Circle().strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.22), Color.white.opacity(0.08)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.6)
            }
            .shadow(color: .black.opacity(0.26), radius: 10, x: 0, y: 5)
            .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.42)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Circle())
    }
}

/// Legacy (pre-iOS 26) glass recipe shared by the back circle and the
/// trailing share+more capsule: same frosted material, dark tint, rim
/// highlight and drop shadow so all top-bar controls read as one family on
/// bright or dark artwork.
private extension View {
    func albumChromeGlass<S: InsettableShape>(_ shape: S) -> some View {
        self
            .background {
                ZStack {
                    shape.fill(.ultraThinMaterial)
                    shape.fill(Color.black.opacity(0.18))
                }
            }
            .overlay {
                shape.strokeBorder(
                    LinearGradient(colors: [Color.white.opacity(0.40), Color.white.opacity(0.15)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    lineWidth: 0.7)
            }
            .shadow(color: .black.opacity(0.26), radius: 10, x: 0, y: 4)
    }
}

/// Hides the default back button on iOS 18–25 where we draw the matching
/// glass back circle; on iOS 26 the system Liquid Glass back circle is kept
/// and trimmed to the chevron only (`minimal`), matching AM.
private struct AlbumNavigationBackChrome: ViewModifier {
    let phoneAlbumChrome: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if phoneAlbumChrome {
            if #available(iOS 26.0, *) {
                content.navigationBarBackButtonHidden(true).background(EdgeSwipePopEnabler())
            } else {
                // Keep UIKit's left-edge swipe-to-pop working even though the
                // system back button is replaced by our glass circle.
                content
                    .navigationBarBackButtonHidden(true)
                    .background(EdgeSwipePopEnabler())
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Suppresses the system navigation title on the phone album page; the
/// compact title is drawn by our own `ToolbarItem(placement: .principal)`
/// that observes the scroll FX for the ghosting cross-fade.
private struct AlbumPhoneEmptyNavTitle: ViewModifier {
    let enabled: Bool

    @ViewBuilder
    func body(content: Content) -> some View {
        #if os(iOS)
        if enabled {
            content.navigationTitle("")
        } else {
            content
        }
        #else
        content
        #endif
    }
}

private struct AlbumScrollTopBleed: ViewModifier {
    let enabled: Bool
    @ViewBuilder func body(content: Content) -> some View {
        #if os(iOS)
        if enabled { content.ignoresSafeArea(.container, edges: .top) } else { content }
        #else
        content
        #endif
    }
}

// MARK: - Album quality

private struct AlbumQualityBadge: Identifiable, Equatable {
    let id: String
    let title: String
    let symbol: String
}

private struct AlbumQualitySnapshot: Equatable {
    let albumID: Int
    let trackID: Int
    let trackName: String
    let provider: MusicProvider
    let options: [AudioQualityOption]

    private static func rank(_ quality: AudioQuality) -> Int {
        AudioQuality.allCases.firstIndex(of: quality) ?? 0
    }

    static func namesDolbyAtmos(_ title: String) -> Bool {
        let lower = title.lowercased()
        return lower.contains("dolby atmos") || lower.contains("dolbyatmos") || title.contains("杜比全景声")
    }

    static func displayTitle(for option: AudioQualityOption, provider: MusicProvider) -> String? {
        let raw = option.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = option.effectiveQuality
        if option.actual == nil, namesDolbyAtmos(raw) { return "Dolby Atmos" }
        switch effective {
        case .lossless:
            return String(localized: "无损")
        case .hires:
            return String(localized: "Hi-Res 无损")
        case .jymaster:
            return String(localized: "母带")
        case .sky:
            if option.actual != nil {
                return AudioQualityOption.unifiedTitle(quality: effective, provider: provider)
            }
            let lower = raw.lowercased()
            if lower.contains("spatial") || raw.contains("空间") { return String(localized: "空间音频") }
            if !raw.isEmpty { return AudioQualityOption.unifiedTitle(quality: .sky, provider: provider) }
            return String(localized: "全景声")
        case .jyeffect:
            return String(localized: "高清臻音")
        case .standard, .higher, .exhigh:
            return nil
        }
    }

    static func symbol(for option: AudioQualityOption) -> String {
        let effective = option.effectiveQuality
        if (option.actual == nil && namesDolbyAtmos(option.title)) || effective == .sky || effective == .jyeffect {
            return "speaker.wave.3.fill"
        }
        return "waveform"
    }

    /// 保留 AM 的克制信息层级：至多显示最高无损档 + 空间/全景档。
    /// 仅标准/较高/极高这类有损档位不作为专辑徽标展示，详情里仍如实列出。
    /// 判定用 `effectiveQuality`：平台标称高但校验发现实际更低时，不按标称夸大。
    var badges: [AlbumQualityBadge] {
        let playable = options.filter(\.isPlayable)
        var result: [AlbumQualityBadge] = []
        let losslessOptions = playable.filter {
            [.lossless, .hires, .jymaster].contains($0.effectiveQuality)
        }
        if let best = losslessOptions.max(by: { Self.rank($0.effectiveQuality) < Self.rank($1.effectiveQuality) }),
           let title = Self.displayTitle(for: best, provider: provider) {
            result.append(AlbumQualityBadge(id: "lossless-\(best.effectiveQuality.rawValue)-\(title)",
                                            title: title, symbol: "waveform"))
        }
        if let spatial = playable.first(where: {
            let effective = $0.effectiveQuality
            return effective == .sky || effective == .jyeffect
                || ($0.actual == nil && Self.namesDolbyAtmos($0.title))
        }), let title = Self.displayTitle(for: spatial, provider: provider),
           !result.contains(where: { $0.title == title }) {
            result.append(AlbumQualityBadge(id: "spatial-\(spatial.effectiveQuality.rawValue)-\(title)",
                                            title: title, symbol: Self.symbol(for: spatial)))
        }
        return Array(result.prefix(3))
    }

    var badgeAccessibilityLabel: String {
        let titles = badges.map(\.title)
        return titles.isEmpty ? "音质" : "音质：" + titles.joined(separator: "、")
    }
}

private struct AlbumQualityDetailSheet: View {
    let snapshot: AlbumQualitySnapshot
    @Environment(\.dismiss) private var dismiss

    private var sortedOptions: [AudioQualityOption] {
        snapshot.options.sorted {
            let left = AudioQuality.allCases.firstIndex(of: $0.quality) ?? 0
            let right = AudioQuality.allCases.firstIndex(of: $1.quality) ?? 0
            if left == right { return $0.title < $1.title }
            return left > right
        }
    }

    var body: some View {
        NavigationStack {
            ScenePreservingScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("专辑音质")
                            .font(.title2.bold())
                        Text("来源：曲目《\(snapshot.trackName)》 · \(snapshot.provider.name)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    VStack(spacing: 0) {
                        ForEach(Array(sortedOptions.enumerated()), id: \.offset) { index, option in
                            optionRow(option)
                            if index < sortedOptions.count - 1 {
                                MusicLibrarySeparator()
                            }
                        }
                    }
                    Text("仅显示平台实际返回的音质档位与限制；平台未返回的采样率、位深等参数不展示，也不会猜测补全。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, Theme.Layout.contentInset)
                .padding(.vertical, 16)
                .frame(maxWidth: 640)
                .frame(maxWidth: .infinity)
            }
            .navigationTitle("音质详情")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
        #if os(iOS)
        .presentationDetents([.medium, .large])
        #endif
    }

    @ViewBuilder
    private func optionRow(_ option: AudioQualityOption) -> some View {
        let raw = option.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = raw.isEmpty
            ? AudioQualityOption.unifiedTitle(quality: option.quality, provider: snapshot.provider)
            : raw
        HStack(alignment: .top, spacing: 12) {
            Image(systemName: AlbumQualitySnapshot.symbol(for: option))
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(option.isPlayable ? Theme.accent : .secondary)
                .frame(width: 24)
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                    .font(.body.weight(.medium))
                    .foregroundStyle(option.isPlayable ? .primary : .secondary)
                if let restriction = option.restriction, !restriction.isEmpty {
                    Label(restriction, systemImage: "lock.fill")
                        .font(.footnote)
                        .foregroundStyle(.red)
                } else if let warning = option.warning, !warning.isEmpty {
                    Text(warning)
                        .font(.footnote)
                        .foregroundStyle(.orange)
                }
            }
            Spacer(minLength: 0)
            if !option.isPlayable {
                Text("不可用")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 12)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)\(option.isPlayable ? "" : "，不可用")")
    }
}

/// Applies a resolved color scheme only when a phone override is supplied;
/// iPad/Mac (and the default path) keep the original environment untouched.
private struct PhoneToolbarColorSchemeModifier: ViewModifier {
    let scheme: ColorScheme?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let scheme {
            content.environment(\.colorScheme, scheme)
        } else {
            content
        }
    }
}
