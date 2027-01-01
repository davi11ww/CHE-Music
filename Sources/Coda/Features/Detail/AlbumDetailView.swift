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
        .musicLibraryArtworkBackground(album?.picUrl)
        .preference(key: AppPageBleedKey.self, value: false)
        .musicLibraryNavigationTitle(album?.name ?? String(localized: "专辑"), enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .toolbar {
            if let album {
                ToolbarItem(placement: .primaryAction) {
                    albumMoreMenu(album)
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

    #if os(iOS)
    private var motionLoadAllowed: Bool {
        isPageVisible && scenePhase == .active && settings.motionCoverEnabled && !reduceMotion && !lowPowerMode
    }

    private var motionTaskKey: String {
        "\(albumID)-\(tracks.first?.id ?? 0)-\(settings.motionCoverEnabled)-\(motionLoadAllowed)"
    }

    private var currentMotionURL: URL? {
        guard motionLoadAllowed, motionCover.isFor(tracks.first) else { return nil }
        return motionCover.cover?.url
    }
    #else
    private var currentMotionURL: URL? { nil }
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
            let description = cleaned(album.description)
            ScenePreservingScrollView {
                VStack(spacing: 0) {
                    albumHero(album, coverSide: side)
                    if !tracks.isEmpty {
                        albumTrackSection(album)
                    }
                    if let description {
                        descriptionSection(description)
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
    private func albumHero(_ album: AlbumDetail, coverSide: CGFloat) -> some View {
        let progress = min(max(coverScrollProgress, 0), 1)
        let still = reduceMotion || lowPowerMode
        let scale: CGFloat = still ? 1 : 1 - 0.08 * progress
        let opacity: Double = still ? 1 - 0.35 * Double(progress) : 1 - 0.62 * Double(progress)
        VStack(spacing: 0) {
            AlbumDetailArtwork(artworkURL: album.picUrl, side: coverSide,
                               motionURL: currentMotionURL, motionPlaying: currentMotionURL != nil)
                .scaleEffect(scale, anchor: .top)
                .opacity(opacity)
                .padding(.top, isCompact ? 10 : 24)

            Text(album.name)
                .font(.system(size: isCompact ? 24 : 28, weight: .bold))
                .multilineTextAlignment(.center)
                .lineLimit(3)
                .minimumScaleFactor(0.75)
                .fixedSize(horizontal: false, vertical: true)
                .accessibilityAddTraits(.isHeader)
                .appMainTitle()
                .padding(.top, 18)
                .padding(.horizontal, contentInset)

            if let artist = album.artist, let name = cleaned(artist.name) {
                Group {
                    if artist.id != 0 {
                        NavigationLink(value: Destination.artist(artist.id)) {
                            Text(name)
                                .font(.system(size: isCompact ? 18 : 20, weight: .semibold))
                                .foregroundStyle(Theme.accent)
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("查看歌手：\(name)")
                    } else {
                        Text(name)
                            .font(.system(size: isCompact ? 18 : 20, weight: .semibold))
                            .foregroundStyle(Theme.accent)
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                }
                .padding(.top, 4)
                .padding(.horizontal, contentInset)
            }

            let meta = topMetadata(album)
            if !meta.isEmpty {
                Text(meta)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .padding(.top, 6)
                    .padding(.horizontal, contentInset)
            }

            if let quality = currentQuality, !quality.badges.isEmpty {
                qualityRow(quality)
            }

            playShuffleButtons(album)
                .padding(.top, 16)
                .padding(.horizontal, contentInset)
        }
        .frame(maxWidth: .infinity)
    }

    private func topMetadata(_ album: AlbumDetail) -> String {
        var parts: [String] = []
        if let genre = cleaned(album.genre) {
            parts.append(genre)
        }
        if album.publishTime > 0 {
            let date = Date(timeIntervalSince1970: TimeInterval(album.publishTime) / 1000)
            parts.append(String(Calendar.current.component(.year, from: date)))
        }
        return parts.joined(separator: " · ")
    }

    private func qualityRow(_ snapshot: AlbumQualitySnapshot) -> some View {
        Button {
            showQualityDetails = true
        } label: {
            HStack(spacing: 10) {
                ForEach(snapshot.badges) { badge in
                    HStack(spacing: 4) {
                        Image(systemName: badge.symbol)
                            .font(.system(size: 11, weight: .semibold))
                        Text(badge.title)
                            .font(.system(size: 12, weight: .semibold))
                            .lineLimit(1)
                    }
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.tertiary)
            }
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .background(Color.primary.opacity(0.06), in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.badgeAccessibilityLabel)
        .accessibilityHint("查看专辑音质详情")
        .accessibilityIdentifier("albumQualityBadges")
        .padding(.top, 8)
        .padding(.horizontal, contentInset)
    }

    private func playShuffleButtons(_ album: AlbumDetail) -> some View {
        HStack(spacing: 12) {
            Button {
                playAll(album)
            } label: {
                Label("播放", systemImage: "play.fill")
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(AlbumPlayButtonStyle(primary: true))
            .disabled(displayedTracks.isEmpty)
            .accessibilityIdentifier("albumPlayAll")

            Button {
                shuffleAll(album)
            } label: {
                Label("随机播放", systemImage: "shuffle")
                    .frame(maxWidth: .infinity)
                    .frame(height: 48)
            }
            .buttonStyle(AlbumPlayButtonStyle(primary: false))
            .disabled(displayedTracks.isEmpty)
            .accessibilityIdentifier("albumShuffleAll")
        }
        .frame(maxWidth: 430)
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
    private func descriptionSection(_ description: String) -> some View {
        let needsToggle = descriptionToggleNeeded(description)
        VStack(alignment: .leading, spacing: 8) {
            SectionHeader(title: "专辑介绍")
            Text(description)
                .font(.body)
                .foregroundStyle(.primary.opacity(0.82))
                .lineLimit(descriptionExpanded ? nil : 4)
                .multilineTextAlignment(.leading)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: descriptionExpanded)
            if needsToggle {
                Button {
                    withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.22)) {
                        descriptionExpanded.toggle()
                    }
                } label: {
                    Text(descriptionExpanded ? "收起" : "展开")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(Theme.accent)
                        .frame(minHeight: 32, alignment: .leading)
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("albumDescriptionToggle")
            }
        }
        .padding(.horizontal, contentInset)
        .padding(.top, 18)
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
                    SkeletonView(cornerRadius: 5)
                        .frame(width: 150, height: 12)
                        .padding(.top, 8)
                    HStack(spacing: 12) {
                        SkeletonView(cornerRadius: 24).frame(height: 48)
                        SkeletonView(cornerRadius: 24).frame(height: 48)
                    }
                    .frame(maxWidth: 430)
                    .padding(.horizontal, contentInset)
                    .padding(.top, 18)
                    MusicLibraryLoadingView(rowsPerColumn: 6, scrollsHorizontally: false, forceSingleColumn: true)
                        .padding(.top, 18)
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
                Text(album?.description ?? "")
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

    // MARK: - More menu

    @ViewBuilder
    private func albumMoreMenu(_ album: AlbumDetail) -> some View {
        Menu {
            if provider.supports(.collectionAlbums), account.isLoggedIn(on: provider) {
                Button {
                    toggleSubscribe()
                } label: {
                    Label(isSubscribed ? "取消收藏专辑" : "收藏专辑",
                          systemImage: isSubscribed ? "star.slash" : "star")
                }
                .disabled(isSubscribing || isLoading)
                .accessibilityIdentifier("albumSubscribe")
            }
            if let artist = album.artist, artist.id != 0, let name = cleaned(artist.name) {
                NavigationLink(value: Destination.artist(artist.id)) {
                    Label("查看歌手：\(name)", systemImage: "person.fill")
                }
            }
            if cleaned(album.description) != nil {
                Button {
                    showFullDescription = true
                } label: {
                    Label("专辑简介", systemImage: "text.alignleft")
                }
            }
            PlatformPageMenu(page: page(album), replace: replaceDestination)
            DownloadCollectionButton(tracks: tracks, owner: "album:\(albumID)",
                                     name: album.name, menuPresentation: true)
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 17, weight: .semibold))
        }
        .preparesPlatforms(of: page(album))
        .accessibilityLabel("更多操作")
        .accessibilityIdentifier("albumMoreActions")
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

private struct AlbumDetailArtwork: View {
    let artworkURL: String?
    let side: CGFloat
    let motionURL: URL?
    let motionPlaying: Bool
    @State private var motionReady = false

    var body: some View {
        ZStack {
            CachedAsyncImage(url: artworkURL?.resizedImageURL(1536), animated: false)
                .frame(width: side, height: side)
                .clipped()
            #if os(iOS)
            if let motionURL, motionPlaying {
                LoopingVideo(url: motionURL, playing: motionPlaying, onReady: { motionReady = true })
                    .opacity(motionReady ? 1 : 0)
                    .animation(.easeInOut(duration: 0.35), value: motionReady)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            #endif
        }
        .frame(width: side, height: side)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .accessibilityHidden(true)
        .onChange(of: motionURL) { _ in motionReady = false }
    }
}

private struct AlbumPlayButtonStyle: ButtonStyle {
    let primary: Bool
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.system(size: 16, weight: .semibold))
            .foregroundStyle(primary ? Color.white : Theme.accent)
            .background(primary ? Theme.accent : Theme.accent.opacity(0.14), in: Capsule())
            .opacity(isEnabled ? (configuration.isPressed ? 0.82 : 1) : 0.45)
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(.easeOut(duration: 0.12), value: configuration.isPressed)
            .contentShape(Capsule())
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
