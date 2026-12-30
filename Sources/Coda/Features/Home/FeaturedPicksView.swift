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
    private var phoneLayout = PhonePageLayout()
    #if os(iOS)
    @State private var mvPlayback: MVPlayback?
    @State private var resolvingMV: String?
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
                if result.count >= 8 { return result }
            }
        }
        return result
    }

    var body: some View {
        if !DiagFlags.picks {
            Text("精选已关闭（诊断）").foregroundStyle(.secondary)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .onAppear { DiagFlags.mark("picks 关闭占位") }
        } else {
        picksBody
        }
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

    private var picksBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                if !hasAnyContent {
                    // 明确的加载中/空状态，不空白。
                    VStack(spacing: 12) {
                        if isLoadingPicks {
                            ProgressView()
                            Text("正在逐个连接各平台、加载精选…")
                        } else if model.homes.isEmpty {
                            Text("连接音乐软件后，这里会展示各平台为你精选的歌曲、专辑与 MV")
                        } else {
                            Text("暂无精选内容，下拉刷新试试")
                        }
                    }
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, minHeight: 240)
                    .padding(.horizontal, phoneLayout.contentInset)
                } else {
                    // 歌曲 → 专辑 → MV → 歌单混合，每区标注来源平台；
                    // 每平台分区独立观察自己的 home，只重建自己区块。
                    ForEach(model.homes) { home in
                        PicksSongsSection(home: home).equatable()
                    }
                    ForEach(model.homes) { home in
                        PicksAlbumsSection(home: home).equatable()
                    }
                    #if os(iOS)
                    if !mvTracks.isEmpty { mvSection }
                    #endif
                    ForEach(model.homes) { home in
                        PicksPlaylistsSection(home: home).equatable()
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
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .background {
            if phoneLayout.isEnabled {
                AuroraBackdropView(coverURLs: model.ambientCoverURLs, vivid: true)
            }
        }
        .onAppear { DiagFlags.mark("精选页 appear 开关=\(DiagFlags.picks)") }
        .appTabRootNavigationTitle(String(localized: "精选"))
        // 本页自己的加载触发（之前没有，只靠首页加载，首页开关关时
        // 只剩 MV）：只加载已激活平台，错峰到达的平台渐进补齐；
        // 全局限并发 2 在 AggregateProviderHome.load 内。
        // 注意：自定义 pager 里四页同挂，本 panelRefresh 启动即跑，
        // 所以这里不 kick 错峰激活（进入精选的提前由 tab 切换负责）；
        // 加载只含已激活的基准平台且与首页加载合并，不拖启动。
        .panelRefresh(key: "featured-picks:\(model.homes.map(\.id).joined(separator: "|"))") { force in
            model.sync()
            await model.load(force: force, forPicks: true)
        }
        #if os(iOS)
        .fullScreenCover(item: $mvPlayback) { playback in
            SystemVideoPlayer(url: playback.url)
                .ignoresSafeArea()
        }
        .alert("没有找到这首歌的完整 MV", isPresented: $mvFailed) {
            Button("好", role: .cancel) {}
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
            LazyVGrid(columns: [GridItem(.flexible(), spacing: Theme.Spacing.control),
                                GridItem(.flexible(), spacing: Theme.Spacing.control)],
                      spacing: Theme.Spacing.control) {
                ForEach(mvTracks, id: \.id) { track in
                    Button { playMV(track) } label: {
                        VStack(alignment: .leading, spacing: 6) {
                            ZStack {
                                CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(512))
                                    .aspectRatio(16 / 9, contentMode: .fill)
                                    .frame(maxWidth: .infinity)
                                    .clipped()
                                Color.black.opacity(0.18)
                                MVCardShine()
                                if resolvingMV == mvKey(track) {
                                    ProgressView().tint(.white)
                                } else {
                                    Image(systemName: "play.circle.fill")
                                        .font(.system(size: 34))
                                        .foregroundStyle(.white.opacity(0.92))
                                        .shadow(color: .black.opacity(0.4), radius: 6, y: 2)
                                }
                            }
                            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                            Text(track.name)
                                .font(.system(size: 14, weight: .semibold))
                                .lineLimit(1)
                            Text("\(track.artistNames) · \(track.provider.shortName)")
                                .font(.system(size: 12))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func mvKey(_ track: Track) -> String {
        "\(track.artistNames)|\(track.name)".lowercased()
    }

    private func playMV(_ track: Track) {
        guard resolvingMV == nil else { return }
        resolvingMV = mvKey(track)
        Task {
            let result = await MusicVideoLookup.find(
                title: track.name, artist: track.artistNames,
                duration: track.duration, neteaseMVID: track.mvID)
            resolvingMV = nil
            // Only a full MV goes to the system player; a 30-second
            // preview loop is not what MV 推荐 promises.
            if let result, !result.loopsPreview {
                mvPlayback = MVPlayback(url: result.url)
            } else {
                mvFailed = true
            }
        }
    }
    #endif

    // MARK: - Per-provider picks（分区视图在文件末尾，独立观察各自 home）

}

#if os(iOS)
private struct MVPlayback: Identifiable {
    let url: URL
    var id: String { url.absoluteString }
}

/// The system video player (AVPlayerViewController): full-screen,
/// native controls, picture-in-picture and AirPlay included.
private struct SystemVideoPlayer: UIViewControllerRepresentable {
    let url: URL

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let player = AVPlayer(url: url)
        player.automaticallyWaitsToMinimizeStalling = true
        let controller = AVPlayerViewController()
        controller.player = player
        controller.allowsPictureInPicturePlayback = true
        try? AVAudioSession.sharedInstance().setCategory(.playback, mode: .moviePlayback)
        try? AVAudioSession.sharedInstance().setActive(true)
        player.play()
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {}

    static func dismantleUIViewController(_ controller: AVPlayerViewController,
                                          coordinator: ()) {
        controller.player?.pause()
        controller.player = nil
    }
}
#endif


/// Slow light sweep across MV cards so the picks page feels alive.
private struct MVCardShine: View {
    @State private var swept = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        LinearGradient(colors: [.clear, .white.opacity(0.16), .clear],
                       startPoint: .topLeading, endPoint: .bottomTrailing)
            .offset(x: swept ? 220 : -220)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 4.5).repeatForever(autoreverses: true)) {
                    swept = true
                }
            }
    }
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
                MusicTrackPanel(tracks: Array(tracks.prefix(18)), scrollsHorizontally: true,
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
                HomeCoverShelf(items: Array(home.albums.prefix(12)),
                               cardWidth: HomeLayout.coverSize) { album in
                    NavigationLink(value: Destination.album(album.id)) {
                        CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name,
                                      subtitle: album.artistName, size: HomeLayout.coverSize,
                                      cornerRadius: HomeLayout.coverCornerRadius, reservesTitleSpace: true)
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
                HomeCoverShelf(items: Array(home.featuredPlaylists.prefix(12)),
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
