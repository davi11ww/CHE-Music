import Combine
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
    @State private var descriptionExpanded = false
    /// 专辑介绍补全：插件没返回 description 时，从网易云 / Apple Music
    /// 真实目录接口严格匹配后取回（见 AlbumNotesService）；无则隐藏。
    @State private var fetchedNotes: AlbumNotesService.Notes?
    @State private var albumQuality: AlbumQualitySnapshot?
    @State private var qualityReloadToken = 0
    @State private var showQualityDetails = false
    @State private var coverScrollProgress: CGFloat = 0
    @State private var isPageVisible = false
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

    var body: some View {
        Group {
            if let savedCollectionID, !downloads.network.connected || errorMessage != nil {
                DownloadedMusicView(collectionID: savedCollectionID)
            } else {
                onlineContent
                    .loadingCrossfade(album == nil && isLoading)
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
        #if os(iOS)
        .task(id: motionTaskKey) {
            await motionCover.load(motionLoadAllowed ? tracks.first : nil)
        }
        #endif
        .onAppear { isPageVisible = true }
        .onDisappear { isPageVisible = false }
        #if os(iOS)
        .onReceive(NotificationCenter.default.publisher(for: .NSProcessInfoPowerStateDidChange)) { _ in
            lowPowerMode = ProcessInfo.processInfo.isLowPowerModeEnabled
        }
        #endif
        .phoneCoverFlow(title: album?.name ?? "", tracks: displayedTracks, isLoading: isLoading && errorMessage == nil, cover: album?.picUrl, source: .album(albumID),
                        context: album.map { .album(id: albumID, name: $0.name) })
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
        .musicLibraryArtworkBackground(album?.picUrl, enabled: !usesDynamicHero)
        .background {
            if usesDynamicHero { Color.black.ignoresSafeArea() }
        }
        .preference(key: AppPageBackgroundKey.self, value: usesDynamicHero ? Color.black : nil)
        .preference(key: AppPageBleedKey.self, value: usesDynamicHero)
        .environment(\.colorScheme, usesDynamicHero ? .dark : colorScheme)
        .musicLibraryNavigationTitle(album.map(displayName) ?? String(localized: "专辑"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let album {
                ToolbarItem(placement: .primaryAction) {
                    albumTopCapsule(album)
                }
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

    private var usesDynamicHero: Bool { isCompact && motionArtworkURL != nil }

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

    /// 插件返回的介绍优先；没有才用目录接口补回的；都没有则不展示。
    private var resolvedDescription: (text: String, source: String?)? {
        if let text = cleaned(album?.description) { return (text, nil) }
        if let fetchedNotes { return (fetchedNotes.text, fetchedNotes.source) }
        return nil
    }

    @MainActor
    private func loadAlbumNotes() async {
        guard let album, album.id == albumID, cleaned(album.description) == nil else {
            fetchedNotes = nil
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
    }

    private var motionArtworkURL: URL? { motionArtwork?.url }
    private var motionBaseColor: Color? { motionArtwork?.base }
    #else
    private var motionArtworkURL: URL? { nil }
    private var motionBaseColor: Color? { nil }
    private var motionPlaying: Bool { false }
    #endif

    @ViewBuilder
    private var onlineContent: some View {
        if let album {
            albumPage(album)
        } else if isLoading {
            albumLoadingPage
        } else {
            albumErrorPage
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
            let description = resolvedDescription
            ScenePreservingScrollView {
                VStack(spacing: 0) {
                    albumHero(album, coverSide: side, columnWidth: columnWidth)
                    // AM 实际版式顺序：封面/标题 → 流派·年份·音质徽标单行
                    // → 随机/播放/加号按钮排 → 专辑介绍 → 曲目 → 发行信息 → 更多来自该艺人。
                    metadataQualityRow(album)
                    albumActionRow(album)
                    if let description {
                        descriptionSection(description.text, source: description.source)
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
            .modifier(AlbumScrollTopBleed(enabled: usesDynamicHero))
            #endif
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                let progress = min(max(offset / 190, 0), 1)
                if abs(progress - coverScrollProgress) > 0.002 {
                    coverScrollProgress = progress
                }
            }
        }
    }

    @ViewBuilder
    private func albumHero(_ album: AlbumDetail, coverSide: CGFloat, columnWidth: CGFloat) -> some View {
        let progress = min(max(coverScrollProgress, 0), 1)
        if usesDynamicHero {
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
        VStack(spacing: 4) {
            // 标题字号按 AM 专辑页实测：手机 22pt bold、宽屏/平板 26pt。
            // 标题不带 Explicit 后缀（见 displayName），显式标记在曲目行 E 标上。
            Text(displayName(album))
                .font(.system(size: isCompact ? 22 : 26, weight: .bold))
                .foregroundStyle(overArtwork ? Color.white : Color.primary)
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.7)
                .fixedSize(horizontal: false, vertical: true)
                .shadow(color: overArtwork ? .black.opacity(0.45) : .clear, radius: 8, y: 2)
                .accessibilityAddTraits(.isHeader)
                .appMainTitle()
            if let artist = album.artist, let name = cleaned(artist.name) {
                // AM 专辑页艺人名 17pt semibold；压在动态封面上为白色，
                // 静态封面下沿用强调色（背景随封面明暗适配，非目标版的纯黑底）。
                Group {
                    if artist.id != 0 {
                        NavigationLink(value: Destination.artist(artist.id)) {
                            Text(name)
                                .font(.system(size: 17, weight: .semibold))
                                .foregroundStyle(overArtwork ? Color.white.opacity(0.92) : Theme.accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                                .shadow(color: overArtwork ? .black.opacity(0.45) : .clear, radius: 6, y: 1)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看歌手：\(name)")
                    } else {
                        Text(name)
                            .font(.system(size: 17, weight: .semibold))
                            .foregroundStyle(overArtwork ? Color.white.opacity(0.92) : Theme.accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                            .shadow(color: overArtwork ? .black.opacity(0.45) : .clear, radius: 6, y: 1)
                    }
                }
            }
        }
        .padding(.horizontal, contentInset)
        .frame(maxWidth: .infinity)
    }

    private func topMetadata(_ album: AlbumDetail) -> String {
        var parts: [String] = []
        if let genre = cleaned(album.genre) { parts.append(genre) }
        if album.publishTime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
            parts.append(String(Calendar.current.component(.year, from: date)))
        }
        return parts.joined(separator: " · ")
    }

    /// 流派、年份与音质徽标只占同一行（AM 实测在按钮排上方、左对齐）；
    /// 放不下时由文本截断/缩小，不换行撑高。音质可点开详情。
    @ViewBuilder
    private func metadataQualityRow(_ album: AlbumDetail) -> some View {
        let meta = topMetadata(album)
        let badges = currentQuality?.badges ?? []
        if !meta.isEmpty || !badges.isEmpty {
            HStack(spacing: 8) {
                if !meta.isEmpty {
                    Text(meta)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .minimumScaleFactor(0.75)
                        .layoutPriority(1)
                }
                if let quality = currentQuality, !badges.isEmpty {
                    Button { showQualityDetails = true } label: {
                        HStack(spacing: 8) {
                            ForEach(badges) { badge in
                                HStack(spacing: 3) {
                                    Image(systemName: badge.symbol)
                                        .font(.system(size: 11, weight: .semibold))
                                    Text(badge.title)
                                        .font(.system(size: 12, weight: .semibold))
                                        .lineLimit(1)
                                        .minimumScaleFactor(0.75)
                                }
                            }
                            Image(systemName: "chevron.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(.tertiary)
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
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, contentInset)
            .padding(.top, 6)
        }
    }

    /// AM 标题区下方：左侧圆形随机、中间透明玻璃播放、右侧圆形加号（真实加入/已加入状态）。
    /// 三件直接浮在页面背景上，不垫整条背景条；尺寸按 AM 截图实测比例：圆钮 44×44、
    /// 播放键 140×44（AM 宽键 w:h≈3.2，44 高折算）。
    private func albumActionRow(_ album: AlbumDetail) -> some View {
        let songsAvailable = !displayedTracks.isEmpty
        let canCollect = provider.supports(.collectionAlbums)
        return HStack(spacing: 10) {
            Button { shuffleAll(album) } label: {
                Image(systemName: "shuffle")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(AlbumCircleActionButtonStyle(emphasized: false))
            .disabled(!songsAvailable)
            .accessibilityLabel("随机播放")
            .accessibilityIdentifier("albumShuffleAll")

            Button { playAll(album) } label: {
                Label("播放", systemImage: "play.fill")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 140, height: 44)
            }
            .buttonStyle(AlbumGlassPlayButtonStyle())
            .disabled(!songsAvailable)
            .accessibilityIdentifier("albumPlayAll")

            Button { toggleSubscribeFromPlus() } label: {
                Image(systemName: isSubscribed ? "checkmark" : "plus")
                    .font(.system(size: 16, weight: .semibold))
                    .frame(width: 44, height: 44)
            }
            .buttonStyle(AlbumCircleActionButtonStyle(emphasized: isSubscribed))
            .disabled(isSubscribing || isLoading || !canCollect)
            .accessibilityLabel(isSubscribed ? "已加入资料库，点按取消" : "加入资料库")
            .accessibilityValue(isSubscribed ? "已加入" : "未加入")
            .accessibilityIdentifier("albumSubscribe")
        }
        .frame(maxWidth: 430)
        .frame(maxWidth: .infinity)
        .padding(.horizontal, contentInset)
        .padding(.top, 20)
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
                MusicTrackPanel(tracks: displayedTracks,
                                scrollsHorizontally: false,
                                source: .album(albumID),
                                context: .album(id: albumID, name: album.name),
                                playbackQueue: tracks,
                                showsLikeButton: false,
                                showsRowSeparators: true,
                                style: .albumTrack,
                                albumArtistName: album.artist?.name,
                                forceSingleColumn: true)
            }
            if !tracks.isEmpty {
                PlaylistSearchBar(text: $filter, isFocused: $searchFocused,
                                  placeholder: String(localized: "在专辑中搜索"))
                    .padding(.horizontal, contentInset)
                    .aboveHorizontalScroller()
                    .padding(.top, 2)
            }
        }
        .padding(.top, 14)
    }

    // MARK: - Album note

    @ViewBuilder
    private func descriptionSection(_ description: String, source: String?) -> some View {
        let needsToggle = descriptionToggleNeeded(description)
        VStack(alignment: .leading, spacing: 6) {
            // “专辑介绍”与“更多/收起”同一行（AM），更多在行尾。
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("专辑介绍")
                    .font(Theme.Typography.sectionTitle.weight(.semibold))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if needsToggle {
                    Button {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                            descriptionExpanded.toggle()
                        }
                    } label: {
                        Text(descriptionExpanded ? "收起" : "更多")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Theme.accent)
                            .frame(minHeight: 28, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(descriptionExpanded ? "收起专辑介绍" : "展开完整专辑介绍")
                    .accessibilityIdentifier("albumDescriptionToggle")
                }
            }
            Text(description)
                .font(.system(size: 14, weight: .regular))
                .foregroundStyle(.primary.opacity(0.82))
                .lineLimit(descriptionExpanded ? nil : 3)
                .lineSpacing(2)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: descriptionExpanded)
            if let source {
                Text("来源：\(source)")
                    .font(.footnote)
                    .foregroundStyle(.tertiary)
            }
        }
        .padding(.horizontal, contentInset)
        .padding(.top, 14)
    }

    private func descriptionToggleNeeded(_ text: String) -> Bool {
        text.count > 110 || text.filter { $0 == "\n" }.count >= 4
    }

    // MARK: - Release metadata

    @ViewBuilder
    private func releaseInfoSection(_ album: AlbumDetail) -> some View {
        let lines = releaseInfoLines(album)
        if !lines.isEmpty {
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
        if album.publishTime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
            lines.append(date.formatted(date: .long, time: .omitted))
        }
        let count = tracks.isEmpty ? album.size : tracks.count
        var countParts: [String] = []
        if count > 0 { countParts.append("\(count) 首歌曲") }
        let totalMS = tracks.reduce(0) { $0 + max(0, $1.durationMS) }
        if totalMS > 0 { countParts.append(Formatters.longDuration(TimeInterval(totalMS) / 1000)) }
        if !countParts.isEmpty { lines.append(countParts.joined(separator: " · ")) }
        if let genre = cleaned(album.genre) {
            lines.append("流派：\(genre)")
        }
        if let subType = cleaned(album.subType) {
            lines.append("类型：\(subType)")
        }
        let copyright = cleaned(album.copyright)
        let company = cleaned(album.company)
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
                                      subtitle: Formatters.date(fromMS: item.publishTime))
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
            let isNewAlbum = album?.id != response.album.id
            album = response.album
            tracks = response.songs
            if isNewAlbum {
                descriptionExpanded = false
                coverScrollProgress = 0
                albumQuality = nil
                fetchedNotes = nil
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
        return trimmed.isEmpty ? nil : trimmed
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

    @ViewBuilder
    private func albumTopCapsule(_ album: AlbumDetail) -> some View {
        // 单层液态玻璃：只有胶囊本体一层玻璃，分享与更多两个图标直接压在同一层上，
        // 中间仅一条细分隔线；图标不自带阴影/描边/第二层玻璃，并用 borderless
        // 菜单样式禁止系统给三点再套按钮玻璃层。图标色用 .primary 随背景明暗适配
        // （当前版静态封面非纯黑底，不照目标版写死白色）。
        HStack(spacing: 0) {
            ShareLink(item: albumShareText(album)) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 42, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("分享专辑")
            .accessibilityIdentifier("albumShare")
            Rectangle()
                .fill(Color.primary.opacity(0.22))
                .frame(width: 0.5, height: 16)
                .allowsHitTesting(false)
            Menu {
                albumMenuItems(album)
            } label: {
                Image(systemName: "ellipsis")
                    .font(.system(size: 15, weight: .semibold))
                    .frame(width: 42, height: 36)
                    .contentShape(Rectangle())
            }
            .menuStyle(.borderlessButton)
            .buttonStyle(.plain)
            .accessibilityLabel("更多操作")
            .accessibilityIdentifier("albumMoreActions")
        }
        .foregroundStyle(.primary)
        .compatGlass(in: Capsule())
        .preparesPlatforms(of: page(album))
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

/// 专辑封面两种形态（照 Apple Music）：
/// - 有动态封面：全幅 header，贴边满宽、高约宽的 1.22 倍（AM 的
///   3:4 竖切），不框在方形卡片里，底部渐隐进封面底色再溶回页面；
///   视频首帧就绪前静态封面同尺寸垫底，不闪黑。
/// - 无动态封面：静态封面框起来——居中方形卡片，圆角、描边、阴影。
private struct AlbumDetailArtwork: View {
    let artworkURL: String?
    let side: CGFloat
    let columnWidth: CGFloat
    let motionURL: URL?
    let motionBase: Color?
    let motionPlaying: Bool
    var bleedsToTop = false
    @State private var motionReady = false

    private var fullBleedHeight: CGFloat { min(columnWidth * 1.22, 540) + (bleedsToTop ? 104 : 0) }

    var body: some View {
        Group {
            if motionURL != nil {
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

/// AM 风格透明液态玻璃播放键：字/图标直接压在单层玻璃胶囊上，不是实色大胶囊；
/// 尺寸按 AM 截图比例取 140×44（w:h≈3.2），点按区 ≥44pt。前景用 .primary：
/// 动态封面黑底时为白（同目标版），静态封面浅色背景时自动转深色保持可读。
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
    let emphasized: Bool
    @Environment(\.isEnabled) private var isEnabled
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(emphasized ? Theme.onAccent : Theme.accent)
            .background(emphasized ? Theme.accent : Theme.accent.opacity(0.16), in: Circle())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Circle())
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
