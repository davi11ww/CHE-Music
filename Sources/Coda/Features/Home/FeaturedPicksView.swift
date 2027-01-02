import SwiftUI
#if os(iOS)
import AVFoundation
import AVKit
#endif

/// 「精选」页：多平台个性化歌曲分区 + 专辑分区（标注来源平台）+
/// MV 推荐区 + 精选歌单混合。加载走懒加载/限并发：本页 panelRefresh
/// 只驱动已激活平台（基准先行、其他错峰到达后渐进补齐），不拖启动。
struct FeaturedPicksView: View {
    @StateObject private var model = AggregateHomeModel.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private var phoneLayout = PhonePageLayout()
    /// 首屏只揭示 3 个分区，其余滚到附近再逐个揭示（错峰 120ms），
    /// 打开精选不一次性构建全部平台的 cell 与图片任务。
    @State private var revealedSections = 3
    @State private var loadedRestPlatforms = false
    @State private var didColdRefresh = false
    #if os(iOS)
    @ObservedObject private var mvFeed = MVFeedModel.shared
    @State private var mvPresentation: MVPlayerPresentation?
    @State private var resolvingMVIDs: Set<String> = []
    @State private var mvFailed = false
    #endif

    private var mvTracks: [Track] {
        var seen = Set<String>()
        var result: [Track] = []
        for home in model.homes {
            for track in home.daily + home.suggestions.likedTracks {
                let key = "\(track.artistNames)|\(track.name)".lowercased()
                guard seen.insert(key).inserted else { continue }
                result.append(track)
                if result.count >= 6 { return result }
            }
        }
        return result
    }

    var body: some View {
        picksBody
    }

    /// 任一平台还在加载（或平台还没逐个到达）时显示加载中而非空白。
    private var isLoadingPicks: Bool {
        model.homes.isEmpty || model.homes.contains {
            $0.isLoadingDaily || $0.discovery.isLoading || $0.suggestions.isLoading
                || $0.awaitsDaily || $0.awaitsFeaturedPlaylists
        }
    }

    private var hasAnyContent: Bool {
        !mvTracks.isEmpty || model.homes.contains {
            !$0.daily.isEmpty || !$0.suggestions.likedTracks.isEmpty
                || !$0.albums.isEmpty || !$0.featuredPlaylists.isEmpty
        }
    }

    private enum PicksSection: Identifiable {
        case songs(AggregateProviderHome)
        case albums(AggregateProviderHome)
        case mv
        case playlists(AggregateProviderHome)
        var id: String {
            switch self {
            case .songs(let home): return "songs:\(home.id)"
            case .albums(let home): return "albums:\(home.id)"
            case .mv: return "mv"
            case .playlists(let home): return "playlists:\(home.id)"
            }
        }
    }

    private var picksSections: [PicksSection] {
        var result: [PicksSection] = []
        for home in model.homes where !home.daily.isEmpty || !home.suggestions.likedTracks.isEmpty {
            result.append(.songs(home))
        }
        for home in model.homes where !home.albums.isEmpty { result.append(.albums(home)) }
        #if os(iOS)
        if !mvTracks.isEmpty { result.append(.mv) }
        #endif
        for home in model.homes where !home.featuredPlaylists.isEmpty {
            result.append(.playlists(home))
        }
        return result
    }

    @ViewBuilder
    private func picksSectionView(_ section: PicksSection) -> some View {
        switch section {
        case .songs(let home):
            PicksSongsSection(home: home).equatable()
                .pageSection(kind: "picks-songs", estimatedHeight: 260)
        case .albums(let home):
            PicksAlbumsSection(home: home).equatable()
                .pageSection(kind: "picks-albums", estimatedHeight: 260)
        case .mv:
            #if os(iOS)
            mvSection.pageSection(kind: "picks-mv", estimatedHeight: 260)
            #else
            EmptyView()
            #endif
        case .playlists(let home):
            PicksPlaylistsSection(home: home).equatable()
                .pageSection(kind: "picks-playlists", estimatedHeight: 260)
        }
    }

    private func revealMoreSections(total: Int) {
        guard revealedSections < total else { return }
        // 滚到附近才揭示下一批，逐个错峰 120ms；同时补加载其余
        // 平台（打开时请求 ≤3 个平台，滚下去才加载剩下的）。
        if !loadedRestPlatforms {
            loadedRestPlatforms = true
            Task { await model.load(force: false, forPicks: true) }
        }
        Task { @MainActor in
            for _ in 0..<3 where revealedSections < total {
                try? await Task.sleep(for: .milliseconds(120))
                revealedSections += 1
            }
        }
    }

    private var picksBody: some View {
        ScrollView {
            // Lazy sections: a plain VStack built every platform's
            // songs/albums/playlists/MV cells (and image tasks) the
            // moment the page opened — 打开精选就卡。Sections now
            // build as they approach the viewport.
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                PageSectionStack(spacing: HomeLayout.sectionSpacing) {
                if !hasAnyContent {
                    // 与首页「专属精选」共用同一份 HomeFeatureCache / 模型快照：
                    // 首帧先摆出标题 + 骨架（不白屏、不先空后蹦），缓存或网络到达后
                    // 原位渐显成真实分区；其余平台仍由 revealedSections 增量揭示。
                    if isLoadingPicks {
                        PicksLoadingSkeleton()
                    } else if model.homes.isEmpty {
                        Text("连接音乐软件后，这里会展示各平台为你精选的歌曲、专辑与 MV")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.horizontal, phoneLayout.contentInset)
                    } else {
                        Text("暂无精选内容，下拉刷新试试")
                            .foregroundStyle(.secondary)
                            .frame(maxWidth: .infinity, minHeight: 240)
                            .padding(.horizontal, phoneLayout.contentInset)
                    }
                } else {
                    // 歌曲 → 专辑 → MV → 歌单混合，每区标注来源平台；
                    // 首屏只揭示 3 区，哨兵滚到附近（约 1.5 屏内由
                    // 懒栈预构建触发）再逐个揭示其余分区。
                    let sections = picksSections
                    ForEach(Array(sections.prefix(revealedSections))) { section in
                        picksSectionView(section)
                            .transition((reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled) ? .opacity : AppAnimation.Board.contentTransition)
                    }
                    if revealedSections < sections.count {
                        Color.clear.frame(height: 1)
                            .onAppear { revealMoreSections(total: sections.count) }
                    }
                    if isLoadingPicks {
                        HStack(spacing: 8) {
                            ProgressView().controlSize(.small)
                            Text("其他平台正在逐个到达…")
                                .font(.footnote).foregroundStyle(.secondary)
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
                AuroraBackdropView(coverURLs: model.ambientCoverURLs, vivid: true, module: "精选")
            }
        }
        .contentCrossfade(on: hasAnyContent)
        .animation((reduceMotion || ProcessInfo.processInfo.isLowPowerModeEnabled)
                        ? AppAnimation.Board.contentReducedAnimation
                        : AppAnimation.Board.contentAnimation,
                   value: revealedSections)
        .onAppear { DiagFlags.mark("精选页 appear") }
        .appTabRootNavigationTitle(String(localized: "精选"))
        // 本页自己的加载触发（之前没有，只靠首页加载，首页开关关时
        // 只剩 MV）：只加载已激活平台，错峰到达的平台渐进补齐；
        // 全局限并发 2 在 AggregateProviderHome.load 内。
        // 注意：自定义 pager 里四页同挂，本 panelRefresh 启动即跑，
        // 所以这里不 kick 错峰激活（进入精选的提前由 tab 切换负责）；
        // 加载只含已激活的基准平台且与首页加载合并，不拖启动。
        .panelRefresh(key: "featured-picks") { force in
            // 打开精选不触发全平台加载：已有内容就直接展示，平台
            // 到达后分区渐进补齐；只有没内容或下拉刷新才轻量加载
            // 已激活平台（key 稳定，平台到达不再重跑整页加载）。
            model.sync()
            // 冷启动缓存/骨架先上屏，首现补一次后台刷新原位替换；之后有内容不重复触发。
            if force || !hasAnyContent || !didColdRefresh {
                didColdRefresh = true
                await model.load(force: force, forPicks: true, platformLimit: force ? nil : 3)
            }
        }
        #if os(iOS)
        .fullScreenCover(item: $mvPresentation) { presentation in
            MVPlayerSheetView(presentation: presentation)
        }
        .alert("MV 暂不可用", isPresented: $mvFailed) {
            Button("好", role: .cancel) {}
        } message: {
            Text("这首歌暂时没有抓到可播的 MV 流（部分 MV 需登录或受地区版权限制），可稍后重试。")
        }
        #endif
    }

    // MARK: - MV 推荐

    #if os(iOS)
    private var mvSection: some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            HStack(spacing: Theme.Spacing.small) {
                Image(systemName: "play.rectangle.fill")
                    .foregroundStyle(.secondary)
                SectionHeader(title: "MV 推荐")
            }
            .padding(.horizontal, Theme.Layout.contentInset)

            if !mvFeed.items.isEmpty {
                let columns = [GridItem(.flexible(), spacing: Theme.Spacing.control),
                               GridItem(.flexible(), spacing: Theme.Spacing.control)]
                LazyVGrid(columns: columns, spacing: Theme.Spacing.control) {
                    ForEach(Array(mvFeed.items.prefix(8))) { item in
                        mvFeedCard(item)
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else if mvFeed.isLoading || !mvFeed.lastLoadFailed {
                VStack(spacing: 12) {
                    HStack(spacing: 8) {
                        ProgressView().controlSize(.small)
                        Text("正在加载 MV 推荐…").font(.footnote).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    let columns = [GridItem(.flexible(), spacing: Theme.Spacing.control),
                                   GridItem(.flexible(), spacing: Theme.Spacing.control)]
                    LazyVGrid(columns: columns, spacing: Theme.Spacing.control) {
                        ForEach(0..<4, id: \.self) { _ in
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(Color.secondary.opacity(0.12))
                                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            } else {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("MV 榜单暂未连上，可直接搜歌曲 MV").font(.footnote).foregroundStyle(.secondary)
                        Spacer()
                        Button("重试") { Task { await mvFeed.load() } }
                            .font(.footnote.weight(.semibold))
                    }
                    // Explicitly labeled song-to-MV search (never disguised as an MV feed entry).
                    let columns = [GridItem(.flexible(), spacing: Theme.Spacing.control),
                                   GridItem(.flexible(), spacing: Theme.Spacing.control)]
                    LazyVGrid(columns: columns, spacing: Theme.Spacing.control) {
                        ForEach(mvTracks, id: \.id) { track in
                            Button { playMVTrackSearch(track) } label: {
                                VStack(alignment: .leading, spacing: 6) {
                                    Color.clear
                                        .aspectRatio(16.0 / 9.0, contentMode: .fit)
                                        .overlay {
                                            ZStack {
                                                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(640), animated: false)
                                                    .scaledToFill()
                                                Color.black.opacity(0.28)
                                                if resolvingMVIDs.contains("track-\(track.id)") {
                                                    ProgressView().tint(.white)
                                                } else {
                                                    VStack(spacing: 4) {
                                                        Image(systemName: "magnifyingglass.circle.fill")
                                                            .font(.system(size: 30))
                                                            .foregroundStyle(.white.opacity(0.92))
                                                        Text("搜索 MV").font(.caption2.weight(.semibold)).foregroundStyle(.white)
                                                    }
                                                }
                                            }
                                            .clipped()
                                        }
                                        .clipped()
                                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                                    Text(track.name).font(.system(size: 14, weight: .semibold)).lineLimit(1)
                                    Text(track.artistNames).font(.system(size: 12)).foregroundStyle(.secondary).lineLimit(1)
                                }
                            }
                            .buttonStyle(.interactiveCard)
                        }
                    }
                }
                .padding(.horizontal, Theme.Layout.contentInset)
            }
        }
        // 非首屏工作：MV feed 请求移到 MV 区真正进入懒加载视口时才发起，
        // 打开精选页首帧不再与歌曲/专辑/歌单抢网络与解码。
        .task { await mvFeed.loadIfNeeded() }
    }

    private func mvFeedCard(_ item: MVFeedItem) -> some View {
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
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(item.artist.isEmpty ? item.sourceName : "\(item.artist) · \(item.sourceName)")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.interactiveCard)
        .disabled(resolvingMVIDs.contains(item.id))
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

    private func playMVTrackSearch(_ track: Track) {
        let key = "track-\(track.id)"
        guard !resolvingMVIDs.contains(key) else { return }
        resolvingMVIDs.insert(key)
        Task {
            let list = await MusicVideoLookup.candidates(for: track)
            resolvingMVIDs.remove(key)
            if !list.isEmpty {
                mvPresentation = MVPlayerPresentation(
                    title: track.name, artist: track.artistNames,
                    coverURL: track.album.picUrl.flatMap(URL.init(string:)),
                    initialCandidates: list,
                    reloadCandidates: { await MusicVideoLookup.candidates(for: track) }
                )
            } else {
                mvFailed = true
            }
        }
    }
    #endif

    // MARK: - Per-provider picks（分区视图在文件末尾，独立观察各自 home）

}

// MARK: - 精选分区（每平台独立观察，只发布自己区块）

/// 个性化歌曲分区：日推优先，没有日推时用猜你喜欢。
private struct PicksSongsSection: View, Equatable {
    @ObservedObject var home: AggregateProviderHome

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.home.id == rhs.home.id
            && lhs.home.daily.map(\.id) == rhs.home.daily.map(\.id)
            && lhs.home.suggestions.likedTracks.map(\.id) == rhs.home.suggestions.likedTracks.map(\.id)
    }

    var body: some View {
        let tracks = home.daily.isEmpty ? home.suggestions.likedTracks : home.daily
        if !tracks.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                AggregateSectionHeader(provider: home.provider,
                                       title: home.daily.isEmpty ? String(localized: "猜你喜欢") : home.dailyTitle)
                MusicTrackPanel(tracks: Array(tracks.prefix(10)), scrollsHorizontally: true,
                                horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset,
                                showsHorizontalPanel: false, showsRowSeparators: false)
            }
        }
    }
}

/// 专辑分区：新碟上架，标注来源平台。
private struct PicksAlbumsSection: View, Equatable {
    @ObservedObject var home: AggregateProviderHome

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.home.id == rhs.home.id && lhs.home.albums.map(\.id) == rhs.home.albums.map(\.id)
    }

    var body: some View {
        if !home.albums.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                AggregateSectionHeader(provider: home.provider,
                                       title: String(localized: "新碟上架"))
                HomeCoverShelf(items: Array(home.albums.prefix(8)),
                               cardWidth: HomeLayout.coverSize) { album in
                    NavigationLink(value: Destination.album(album.id)) {
                        CoverCardBody(coverURL: album.picUrl?.resizedImageURL(256), title: album.name,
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

/// 精选歌单分区，标注来源平台。
private struct PicksPlaylistsSection: View, Equatable {
    @ObservedObject var home: AggregateProviderHome

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.home.id == rhs.home.id
            && lhs.home.featuredPlaylists.map(\.id) == rhs.home.featuredPlaylists.map(\.id)
    }

    var body: some View {
        if !home.featuredPlaylists.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                AggregateSectionHeader(provider: home.provider,
                                       title: String(localized: "为你精选的歌单"))
                HomeCoverShelf(items: Array(home.featuredPlaylists.prefix(8)),
                               cardWidth: HomeLayout.coverSize) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id)) {
                        PlaylistCoverCard(playlist: playlist, size: HomeLayout.coverSize,
                                          cornerRadius: HomeLayout.coverCornerRadius)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
        }
    }
}


/// 精选页首帧骨架：仅作为缓存/首包到达前的内容占位，不另建缓存层；
/// 复用首页同一份 `AggregateHomeModel` / `HomeFeatureCache` 预加载结果。
/// 「新发现」板块冷启动复用同一个骨架组件，保证两页首帧观感一致。
struct PicksLoadingSkeleton: View {
    private var phoneLayout = PhonePageLayout()

    var body: some View {
        VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
            ForEach(0..<2, id: \.self) { _ in
                VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
                    SkeletonView(cornerRadius: 4)
                        .frame(width: 108, height: 20)
                        .padding(.horizontal, phoneLayout.contentInset)
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        ForEach(0..<3, id: \.self) { _ in
                            VStack(alignment: .leading, spacing: 8) {
                                SkeletonView(cornerRadius: HomeLayout.coverCornerRadius)
                                    .aspectRatio(1, contentMode: .fit)
                                SkeletonView(cornerRadius: 4)
                                    .frame(height: 12)
                                SkeletonView(cornerRadius: 4)
                                    .frame(width: 72, height: 10)
                            }
                            .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                    .padding(.horizontal, phoneLayout.contentInset)
                }
            }
        }
        .accessibilityHidden(true)
    }
}
