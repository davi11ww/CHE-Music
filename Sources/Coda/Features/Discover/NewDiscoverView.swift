import Combine
import Foundation
import SwiftUI

/// 「新发现」板块：Apple Music「New」式的大标题 + 分区标题 + 横滑封面行。
///
/// 四类内容：
/// - 新歌：只认平台地区新歌（`coda.home@1.getHomeSongs` 7/96/8/16，区域 0 是
///   热门榜不取），不用每日/推荐歌曲兜底；点卡片播放、可长按进专辑/艺人；区头有
///   「播放全部」「随机播放」，随机走 `PlayerService.playShuffled`，首曲由系统
///   随机源从整个列表抽取。
/// - 动态：只认新碟上架（`getNewAlbums(limit,offset)`），不拿关注艺人热门专辑
///   冒充；点卡片进真实专辑页，支持加载更多。
/// - 访谈与电台：能力表没有专门访谈接口，主动搜索平台真实歌单（`searchPlaylists("访谈")`）
///   并只保留标题/简介明确含访谈类关键词的结果（不靠创建者昵称、不统一打徽章）；
///   点开进对应歌单，无命中隐藏。
/// - 现场与 MV：主动搜索真实歌曲/专辑/歌单（`search*("演唱会")` 现场标签过滤），
///   加已加载歌曲里的现场录音与 iOS 上 `MVFeedModel` 的真实 MV 榜单；点录音播放、
///   专辑/歌单进对应详情页、点 MV 进真实 MV 播放器。现场搜索不在首屏立即拉，
///   等该分区被滚动揭示后才发起。
///
/// 本页不展示任何播放量 / M 单位；不新增 Timer、display link 或轮询；
/// 冷启动复用 `HomeFeatureCache`、`AggregateHomeModel` 与 `PicksLoadingSkeleton`。
struct NewDiscoverView: View {
    @StateObject private var model = NewDiscoverModel.shared
    @StateObject private var home = AggregateHomeModel.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.tabVisibility) private var tabVisibility
    private let player = PlayerService.shared
    private var phoneLayout = PhonePageLayout()
    @State private var revealedSections = 2
    @State private var didExtendLoad = false
    @State private var isTabVisible = false
    #if os(iOS)
    @ObservedObject private var mvFeed = MVFeedModel.shared
    @State private var mvPresentation: MVPlayerPresentation?
    @State private var resolvingMVIDs: Set<String> = []
    @State private var mvFailed = false
    #endif

    private enum DiscoverSection: Int, Identifiable, CaseIterable {
        case newSongs, updates, interviews, concerts
        var id: Int { rawValue }
    }

    private var boardReduced: Bool {
        reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled
    }

    private var contentAnimation: Animation {
        boardReduced ? AppAnimation.Board.contentReducedAnimation : AppAnimation.Board.contentAnimation
    }

    private var contentTransition: AnyTransition {
        boardReduced ? .opacity : AppAnimation.Board.contentTransition
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                PageSectionStack(spacing: HomeLayout.sectionSpacing) {
                    if !hasAnyContent {
                        if isLoadingContent {
                            PicksLoadingSkeleton()
                                .transition(contentTransition)
                        } else {
                            emptyState
                        }
                    } else {
                        let sections = availableSections
                        ForEach(Array(sections.prefix(revealedSections))) { section in
                            sectionView(section)
                                .pageSection(kind: "new-discover-\(section.rawValue)",
                                             estimatedHeight: estimatedHeight(for: section))
                                .transition(contentTransition)
                        }
                        if revealedSections < sections.count {
                            Color.clear
                                .frame(height: 1)
                                .onAppear {
                                    withAnimation(contentAnimation) {
                                        revealedSections = min(sections.count, revealedSections + 1)
                                    }
                                    extendLoadIfNeeded()
                                }
                        }
                        if model.concertsLoading && revealedSections < availableSections.count {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("正在补充现场内容…")
                                    .font(.footnote)
                                    .foregroundStyle(.secondary)
                            }
                            .padding(.horizontal, phoneLayout.contentInset)
                        }
                    }
                    PlayerClearanceSpacer()
                }
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background {
            if phoneLayout.isEnabled {
                AuroraBackdropView(coverURLs: model.coverURLs, vivid: true, module: "新发现")
            }
        }
        .contentCrossfade(on: hasAnyContent)
        .animation(contentAnimation, value: revealedSections)
        .animation(contentAnimation, value: model.revision)
        .onAppear {
            DiagFlags.mark("新发现 appear")
            isTabVisible = tabVisibility?.isVisible.value ?? true
            model.refreshFromAggregate()
            home.sync()
            model.refreshFromAggregate()
            triggerActiveLoadIfVisible()
        }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            isTabVisible = visible
            guard visible else { return }
            model.refreshFromAggregate()
            home.sync()
            triggerActiveLoadIfVisible()
        }
        .onChange(of: home.homes.map(\.id)) { _ in
            didExtendLoad = false
            model.refreshFromAggregate()
            triggerActiveLoadIfVisible()
            // HomeView 始终是启动首屏并负责首页聚合加载；本页只观察同一份
            // 聚合模型，且只有本页真正可见时才主动请求四类内容，避免 pager
            // 预挂载时抢跑冷启动。
        }
        .appTabRootNavigationTitle(String(localized: "新发现"))
        // 下拉刷新强制重取首页聚合与四类主动接口；普通出现先展示缓存/骨架，
        // 过期时才在全局加载闸门里后台原位替换。
        .panelRefresh(key: "new-discover") { force in
            model.refreshFromAggregate()
            home.sync()
            model.refreshFromAggregate()
            guard force else { return }
            model.setHomeLoading(true)
            await home.load(force: true, forPicks: false)
            model.setHomeLoading(false)
            model.refreshFromAggregate()
            await model.loadActiveIfNeeded(force: true)
            model.markInitialLoadFinished()
            Task { @MainActor in await model.loadConcertsIfNeeded(force: true) }
        }
        #if os(iOS)
        .fullScreenCover(item: $mvPresentation) { presentation in
            MVPlayerSheetView(presentation: presentation)
        }
        .alert("MV 暂不可用", isPresented: $mvFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("这支 MV 暂时没有抓到可播的流（部分内容需登录或受地区版权限制），可稍后重试。")
        }
        #endif
    }

    // MARK: - States

    private var hasAnyContent: Bool {
        if !model.newSongs.isEmpty || !model.updates.isEmpty || !model.interviews.isEmpty
            || !model.liveTracks.isEmpty || !model.liveAlbums.isEmpty || !model.livePlaylists.isEmpty { return true }
        #if os(iOS)
        if !mvFeed.items.isEmpty { return true }
        #endif
        return false
    }

    private var isLoadingContent: Bool {
        if hasAnyContent { return false }
        if !home.cachePreloadFinished { return true }
        if home.homes.isEmpty { return false }
        // 只有磁盘缓存摆出的 home（当前没有可实时浏览的平台）不会发起首屏
        // 加载，直接交给空态/缓存内容，不能一直骨架。
        let liveHomes = home.homes.filter(\.isLiveBrowsingHome)
        if liveHomes.isEmpty { return false }
        if model.homeLoading || model.activeLoading
            || model.newSongsLoading || model.updatesLoading || model.interviewsLoading { return true }
        // 本页主动接口刚开始/还没跑完且没有任何卡片时保持骨架，不先闪空态。
        if !model.activeSettled { return true }
        if model.initialLoadFinished { return false }
        // 实时 home 已在、首屏聚合加载仍在途：至少等到任一平台 daily/radars
        // 给出第一次答案（成功或失败都会写 settledParts），避免先闪空态再蹦内容。
        let settled = liveHomes.contains {
            $0.settledParts.contains(.daily) || $0.settledParts.contains(.radars)
        }
        return !settled
    }

    private var showsConcerts: Bool {
        if !model.liveTracks.isEmpty || !model.liveAlbums.isEmpty || !model.livePlaylists.isEmpty { return true }
        #if os(iOS)
        // MV 还没加载（items 空、未在加载）不能让分区凭空出现：只有真实 MV
        // 条目或 MV 正在加载时才算数，不用 !lastLoadFailed 冒充「有内容」。
        if !mvFeed.items.isEmpty || mvFeed.isLoading { return true }
        #endif
        let liveHomes = home.homes.filter(\.isLiveBrowsingHome)
        if home.cachePreloadFinished && liveHomes.isEmpty { return false }
        if model.concertsLoading || !model.concertsSettled { return true }
        return false
    }

    /// 平台集合/登录状态/本页可见性变化时重跑现场搜索任务。
    private var concertsTaskKey: String {
        let live = home.homes.map { "\($0.provider.rawValue):\($0.isLiveBrowsingHome)" }
            .joined(separator: ",")
        return "\(isTabVisible)|\(model.providerKey)|\(live)"
    }

    private var availableSections: [DiscoverSection] {
        var result: [DiscoverSection] = []
        if !model.newSongs.isEmpty || model.newSongsLoading || (model.activeLoading && !model.newSongsSettled) {
            result.append(.newSongs)
        }
        if !model.updates.isEmpty || model.updatesLoading || (model.activeLoading && !model.updatesSettled) {
            result.append(.updates)
        }
        if !model.interviews.isEmpty || model.interviewsLoading || (model.activeLoading && !model.interviewsSettled) {
            result.append(.interviews)
        }
        if showsConcerts { result.append(.concerts) }
        return result
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "sparkle")
                .font(.system(size: 30, weight: .regular))
                .foregroundStyle(.tertiary)
            Text(home.homes.isEmpty
                 ? String(localized: "连接音乐软件后，这里会展示新歌、新碟动态、访谈与电台、现场与 MV")
                 : String(localized: "暂无新发现内容，下拉刷新试试"))
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, minHeight: 240)
        .padding(.horizontal, phoneLayout.contentInset)
        .transition(contentTransition)
    }

    private func estimatedHeight(for section: DiscoverSection) -> CGFloat {
        switch section {
        case .newSongs, .updates, .interviews: return 280
        case .concerts: return 720
        }
    }

    @ViewBuilder
    private func sectionView(_ section: DiscoverSection) -> some View {
        switch section {
        case .newSongs: newSongsSection
        case .updates: updatesSection
        case .interviews: interviewsSection
        case .concerts: concertsSection
        }
    }

    // MARK: - 新歌

    private var newSongsSection: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSectionHeader(String(localized: "新歌")) {
                if !model.newSongs.isEmpty {
                    HStack(spacing: Theme.Spacing.component) {
                        Button(String(localized: "播放全部")) { playAllNewSongs() }
                        Button(String(localized: "随机播放")) { shuffleNewSongs() }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                }
            }
            if model.newSongs.isEmpty {
                loadingSquareRow()
            } else {
                HomeCoverShelf(items: Array(model.newSongs.prefix(NewDiscoverModel.newSongsCap)), cardWidth: 168, rows: 1) { card in
                    Button { playNewSong(card) } label: {
                        DiscoverSquareCard(coverURL: coverURL(card.track.album.picUrl),
                                           title: card.track.name,
                                           subtitle: songSubtitle(card.track),
                                           width: 168,
                                           cornerRadius: 12,
                                           badge: nil)
                    }
                    .buttonStyle(.interactiveCard)
                    .contextMenu { trackMenu(for: card, tracks: model.newSongs.map(\.track)) }
                    .accessibilityLabel(Text("\(card.track.name)，\(songSubtitle(card.track))"))
                }
            }
        }
    }

    private func songSubtitle(_ track: Track) -> String {
        track.artistNames.isEmpty ? track.album.name : track.artistNames
    }

    private func playNewSong(_ card: NewDiscoverModel.TrackCard) {
        let tracks = model.newSongs.map(\.track)
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none, startAt: card.track)
    }

    private func playAllNewSongs() {
        let tracks = model.newSongs.map(\.track)
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none)
    }

    private func shuffleNewSongs() {
        let tracks = model.newSongs.map(\.track)
        guard !tracks.isEmpty else { return }
        player.playShuffled(tracks: tracks, source: .none)
    }

    // MARK: - 动态（只认新碟上架）

    private var updatesSection: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSectionHeader(String(localized: "动态"))
            if model.updates.isEmpty {
                loadingSquareRow()
            } else {
                HomeCoverShelf(items: Array(model.updates.prefix(NewDiscoverModel.updatesCap)), cardWidth: 168, rows: 1) { card in
                    NavigationLink(value: Destination.album(card.album.id)) {
                        DiscoverSquareCard(coverURL: coverURL(card.album.picUrl),
                                           title: card.album.name,
                                           subtitle: albumSubtitle(card.album),
                                           width: 168,
                                           cornerRadius: 12,
                                           badge: nil)
                    }
                    .buttonStyle(.interactiveCard)
                    .accessibilityLabel(Text("查看专辑，\(card.album.name)，\(card.album.artistName)"))
                }
            }
            if model.updatesHasMore {
                DiscoverLoadMoreButton(title: String(localized: "加载更多动态"),
                                       loading: model.updatesLoading) {
                    Task { await model.loadMoreUpdates() }
                }
            }
        }
    }

    private func albumSubtitle(_ album: AlbumSummary) -> String {
        if let year = releaseYear(album.publishTime) {
            return album.artistName.isEmpty ? year : "\(album.artistName) · \(year)"
        }
        return album.artistName
    }

    private func releaseYear(_ publishTime: Int) -> String? {
        guard publishTime > 0 else { return nil }
        let seconds = publishTime > 10_000_000_000 ? Double(publishTime) / 1000 : Double(publishTime)
        let year = Calendar.current.component(.year, from: Date(timeIntervalSince1970: seconds))
        guard year >= 1900 else { return nil }
        return String(year)
    }

    // MARK: - 访谈与电台（真实平台访谈/电台歌单，不统一打徽章）

    private var interviewsSection: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSectionHeader(String(localized: "访谈与电台"))
            if model.interviews.isEmpty {
                loadingSquareRow()
            } else {
                HomeCoverShelf(items: Array(model.interviews.prefix(NewDiscoverModel.interviewsCap)), cardWidth: 168, rows: 1) { card in
                    NavigationLink(value: Destination.playlist(card.playlist.id)) {
                        DiscoverSquareCard(coverURL: coverURL(card.playlist.coverURL),
                                           title: card.playlist.name,
                                           subtitle: playlistSubtitle(card.playlist),
                                           width: 168,
                                           cornerRadius: 12,
                                           badge: nil)
                    }
                    .buttonStyle(.interactiveCard)
                    .accessibilityLabel(Text("查看歌单，\(card.playlist.name)，\(playlistSubtitle(card.playlist))"))
                }
            }
            if model.interviewsHasMore {
                DiscoverLoadMoreButton(title: String(localized: "加载更多访谈与电台"),
                                       loading: model.interviewsLoading) {
                    Task { await model.loadMoreInterviews() }
                }
            }
        }
    }

    private func playlistSubtitle(_ playlist: PlaylistSummary) -> String {
        if let creator = playlist.creator?.nickname, !creator.isEmpty { return creator }
        return String(localized: "平台歌单")
    }

    // MARK: - 现场与 MV（真实现场录音 / 专辑 / 歌单 + iOS 真实 MV）

    private var concertsSection: some View {
        VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
            DiscoverSectionHeader(String(localized: "现场与MV")) {
                if !model.liveTracks.isEmpty {
                    HStack(spacing: Theme.Spacing.component) {
                        Button(String(localized: "播放全部")) { playAllLive() }
                        Button(String(localized: "随机播放")) { shuffleLive() }
                    }
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .buttonStyle(.plain)
                }
            }
            #if os(iOS)
            mvConcertRow
            #endif
            if !model.liveTracks.isEmpty { liveTracksRow }
            if !model.liveAlbums.isEmpty { liveAlbumsRow }
            if !model.livePlaylists.isEmpty { livePlaylistsRow }
            let hasLive = !model.liveTracks.isEmpty || !model.liveAlbums.isEmpty || !model.livePlaylists.isEmpty
            if !hasLive && (model.concertsLoading || !model.concertsSettled) {
                liveTracksLoadingRow
            }
            if model.concertsHasMore {
                DiscoverLoadMoreButton(title: String(localized: "加载更多现场"),
                                       loading: model.concertsLoading) {
                    Task { await model.loadMoreConcerts() }
                }
            }
        }
        // 现场搜索只在页面真正可见/该分区进入视口后发起，且经 PlatformLoadGate
        // 与首页/精选加载排队，不在冷启动抢网络。
        .task(id: concertsTaskKey) {
            guard isTabVisible else { return }
            await model.loadConcertsIfNeeded()
        }
        #if os(iOS)
        .task(id: "mv-\(isTabVisible)-\(model.providerKey)") {
            guard isTabVisible else { return }
            await mvFeed.loadIfNeeded()
        }
        #endif
    }

    private var liveTracksRow: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSubHeader(title: String(localized: "现场录音"))
            HomeCoverShelf(items: Array(model.liveTracks.prefix(NewDiscoverModel.liveTracksCap)), cardWidth: 168, rows: 1) { card in
                Button { playLiveTrack(card) } label: {
                    DiscoverSquareCard(coverURL: coverURL(card.track.album.picUrl),
                                       title: card.track.name,
                                       subtitle: songSubtitle(card.track),
                                       width: 168,
                                       cornerRadius: 12,
                                       badge: String(localized: "现场"))
                }
                .buttonStyle(.interactiveCard)
                .contextMenu { trackMenu(for: card, tracks: model.liveTracks.map(\.track)) }
                .accessibilityLabel(Text("现场录音，\(card.track.name)，\(songSubtitle(card.track))"))
            }
        }
    }

    private var liveAlbumsRow: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSubHeader(title: String(localized: "现场专辑"))
            HomeCoverShelf(items: Array(model.liveAlbums.prefix(NewDiscoverModel.liveAlbumsCap)), cardWidth: 168, rows: 1) { card in
                NavigationLink(value: Destination.album(card.album.id)) {
                    DiscoverSquareCard(coverURL: coverURL(card.album.picUrl),
                                       title: card.album.name,
                                       subtitle: albumSubtitle(card.album),
                                       width: 168,
                                       cornerRadius: 12,
                                       badge: String(localized: "现场"))
                }
                .buttonStyle(.interactiveCard)
                .accessibilityLabel(Text("查看现场专辑，\(card.album.name)，\(card.album.artistName)"))
            }
        }
    }

    private var livePlaylistsRow: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSubHeader(title: String(localized: "现场歌单"))
            HomeCoverShelf(items: Array(model.livePlaylists.prefix(NewDiscoverModel.livePlaylistsCap)), cardWidth: 168, rows: 1) { card in
                NavigationLink(value: Destination.playlist(card.playlist.id)) {
                    DiscoverSquareCard(coverURL: coverURL(card.playlist.coverURL),
                                       title: card.playlist.name,
                                       subtitle: playlistSubtitle(card.playlist),
                                       width: 168,
                                       cornerRadius: 12,
                                       badge: String(localized: "现场"))
                }
                .buttonStyle(.interactiveCard)
                .accessibilityLabel(Text("查看现场歌单，\(card.playlist.name)，\(playlistSubtitle(card.playlist))"))
            }
        }
    }

    private var liveTracksLoadingRow: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            DiscoverSubHeader(title: String(localized: "现场录音"))
            loadingSquareRow()
        }
    }

    private func playLiveTrack(_ card: NewDiscoverModel.TrackCard) {
        let tracks = model.liveTracks.map(\.track)
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none, startAt: card.track)
    }

    private func playAllLive() {
        let tracks = model.liveTracks.map(\.track)
        guard !tracks.isEmpty else { return }
        player.play(tracks: tracks, source: .none)
    }

    private func shuffleLive() {
        let tracks = model.liveTracks.map(\.track)
        guard !tracks.isEmpty else { return }
        player.playShuffled(tracks: tracks, source: .none)
    }

    #if os(iOS)
    @ViewBuilder
    private var mvConcertRow: some View {
        if !mvFeed.items.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                DiscoverSubHeader(title: String(localized: "音乐视频"))
                HomeCoverShelf(items: Array(mvFeed.items.prefix(10)), cardWidth: 280, rows: 1) { item in
                    mvCard(item)
                }
            }
        } else if mvFeed.isLoading {
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                DiscoverSubHeader(title: String(localized: "音乐视频"))
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: Theme.Spacing.component) {
                        ForEach(0..<2, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonView(cornerRadius: 12)
                                    .frame(width: 280, height: 158)
                                SkeletonView(cornerRadius: 4)
                                    .frame(width: 180, height: 12)
                                SkeletonView(cornerRadius: 4)
                                    .frame(width: 110, height: 10)
                            }
                        }
                    }
                    .padding(.horizontal, Theme.Layout.contentInset)
                }
                .accessibilityHidden(true)
            }
        }
    }

    private func mvCard(_ item: MVFeedItem) -> some View {
        Button { playMVFeedItem(item) } label: {
            VStack(alignment: .leading, spacing: 6) {
                Color.clear
                    .aspectRatio(16.0 / 9.0, contentMode: .fit)
                    .overlay {
                        GeometryReader { geometry in
                            ZStack {
                                CachedAsyncImage(url: item.coverURL?.absoluteString.resizedImageURL(640), animated: false)
                                    .frame(width: geometry.size.width, height: geometry.size.height)
                                    .clipped()
                                Color.black.opacity(0.16)
                                if resolvingMVIDs.contains(item.id) {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "play.circle.fill")
                                        .font(.system(size: 34))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .shadow(color: .black.opacity(0.4), radius: 4, y: 1)
                                }
                                VStack {
                                    HStack {
                                        Spacer()
                                        Text(item.sourceName)
                                            .font(.system(size: 10, weight: .semibold))
                                            .foregroundStyle(.white)
                                            .padding(.horizontal, 6).padding(.vertical, 2)
                                            .background(.black.opacity(0.45), in: Capsule())
                                    }
                                    Spacer()
                                    HStack {
                                        Spacer()
                                        if item.duration > 0 {
                                            Text(Self.formatDuration(item.duration))
                                                .font(.system(size: 10, weight: .medium))
                                                .foregroundStyle(.white)
                                                .padding(.horizontal, 5).padding(.vertical, 1)
                                                .background(.black.opacity(0.45), in: RoundedRectangle(cornerRadius: 4))
                                        }
                                    }
                                }
                                .padding(6)
                            }
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                Text(item.title)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1, reservesSpace: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(item.artist.isEmpty ? item.sourceName : "\(item.artist) · \(item.sourceName)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(width: 280, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .disabled(resolvingMVIDs.contains(item.id))
        .accessibilityLabel(Text("播放 MV，\(item.title)，\(item.artist)"))
    }

    private static func formatDuration(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds.rounded()))
        return String(format: "%d:%02d", total / 60, total % 60)
    }

    private func playMVFeedItem(_ item: MVFeedItem) {
        guard !resolvingMVIDs.contains(item.id) else { return }
        resolvingMVIDs.insert(item.id)
        Task {
            let list = await mvFeed.resolveCandidates(for: item)
            resolvingMVIDs.remove(item.id)
            if !list.isEmpty {
                mvPresentation = MVPlayerPresentation(
                    title: item.title, artist: item.artist, coverURL: item.coverURL,
                    initialCandidates: list,
                    reloadCandidates: { await MVFeedModel.shared.resolveCandidates(for: item) }
                )
            } else {
                mvFailed = true
            }
        }
    }
    #endif

    // MARK: - Shared pieces

    private func loadingSquareRow(count: Int = 3) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: Theme.Spacing.component) {
                ForEach(0..<count, id: \.self) { _ in
                    VStack(alignment: .leading, spacing: 8) {
                        SkeletonView(cornerRadius: 12)
                            .frame(width: 168, height: 168)
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 120, height: 12)
                        SkeletonView(cornerRadius: 4)
                            .frame(width: 76, height: 10)
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
        .accessibilityHidden(true)
    }

    private func triggerActiveLoadIfVisible() {
        guard isTabVisible else { return }
        // 首屏只拉新歌/动态/访谈与电台；现场搜索不在首屏立即拉，等「现场与MV」
        // 分区被滚动揭示后由其 .task 发起（下拉刷新强制重取除外）。
        Task { @MainActor in
            await model.loadActiveIfNeeded()
        }
    }

    private func coverURL(_ raw: String?) -> URL? {
        guard let raw, !raw.isEmpty else { return nil }
        return raw.resizedImageURL(512) ?? URL(string: raw)
    }

    @ViewBuilder
    private func trackMenu(for card: NewDiscoverModel.TrackCard, tracks: [Track]) -> some View {
        Button {
            player.play(tracks: tracks, source: .none, startAt: card.track)
        } label: {
            Label(String(localized: "播放"), systemImage: "play.fill")
        }
        if card.track.album.id != 0 {
            Button {
                openDestination(.album(card.track.album.id))
            } label: {
                Label(String(localized: "查看专辑"), systemImage: "square.stack")
            }
        }
        if let artist = card.track.artists.first, artist.id != 0 {
            Button {
                openDestination(.artist(artist.id))
            } label: {
                Label(String(localized: "查看艺人"), systemImage: "person.crop.circle")
            }
        }
    }

    private func extendLoadIfNeeded() {
        guard !didExtendLoad else { return }
        didExtendLoad = true
        model.markInitialLoadFinished()
    }
}

// MARK: - Section headers & cards

private struct DiscoverSectionHeader<Trailing: View>: View {
    let title: String
    let trailing: () -> Trailing
    private var phoneLayout = PhonePageLayout()

    init(_ title: String, @ViewBuilder trailing: @escaping () -> Trailing) {
        self.title = title
        self.trailing = trailing
    }

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: Theme.Spacing.control) {
            Text(title)
                .font(Theme.Typography.sectionTitle)
                .foregroundStyle(.primary)
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .padding(.horizontal, phoneLayout.contentInset)
    }
}

private extension DiscoverSectionHeader where Trailing == EmptyView {
    init(_ title: String) {
        self.init(title) { EmptyView() }
    }
}

struct DiscoverSubHeader: View {
    let title: String
    var phoneLayout = PhonePageLayout()

    var body: some View {
        Text(title)
            .font(.system(size: 14, weight: .semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, phoneLayout.contentInset)
    }
}

struct DiscoverLoadMoreButton: View {
    let title: String
    let loading: Bool
    let action: () -> Void
    var phoneLayout = PhonePageLayout()

    var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if loading {
                    ProgressView().controlSize(.small)
                }
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
            }
            .foregroundStyle(Theme.accent)
            .frame(maxWidth: .infinity)
            .padding(.vertical, 6)
        }
        .buttonStyle(.plain)
        .disabled(loading)
        .padding(.horizontal, phoneLayout.contentInset)
        .accessibilityLabel(Text(loading ? "\(title)，加载中" : title))
    }
}

private struct DiscoverSquareCard: View {
    let coverURL: URL?
    let title: String
    let subtitle: String
    let width: CGFloat
    let cornerRadius: CGFloat
    var badge: String? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Color.clear
                .frame(width: width, height: width)
                .overlay {
                    ZStack(alignment: .bottomLeading) {
                        CachedAsyncImage(url: coverURL, animated: false)
                            .frame(width: width, height: width)
                            .clipped()
                        if let badge {
                            Text(badge)
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 3)
                                .background(.black.opacity(0.55), in: Capsule())
                                .padding(8)
                        }
                    }
                    .frame(width: width, height: width)
                    .clipped()
                }
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            Text(title)
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(.primary)
                .lineLimit(1, reservesSpace: true)
                .frame(width: width, alignment: .leading)
            Text(subtitle)
                .font(.system(size: 13))
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .frame(width: width, alignment: .leading)
        }
        .frame(width: width, alignment: .leading)
        .contentShape(Rectangle())
    }
}
