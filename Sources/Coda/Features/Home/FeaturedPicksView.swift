import SwiftUI
#if os(iOS)
import AVFoundation
import AVKit
#endif

/// 「精选」页：关联的每个音乐软件为用户精选的内容，多源分区、标注来源，
/// 顶部是 MV 推荐（完整版 MV，系统播放器全屏播放）。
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
                if result.count >= 12 { return result }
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

    private var picksBody: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                if model.homes.isEmpty {
                    Text("连接音乐软件后，这里会展示各平台为你精选的内容")
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, minHeight: 240)
                        .padding(.horizontal, phoneLayout.contentInset)
                } else {
                    #if os(iOS)
                    if !mvTracks.isEmpty { mvSection }
                    #endif
                    ForEach(model.homes) { home in
                        providerSections(home)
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
                            Text(track.artistNames)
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

    // MARK: - Per-provider picks

    @ViewBuilder
    private func providerSections(_ home: AggregateProviderHome) -> some View {
        if !home.daily.isEmpty {
            VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
                AggregateSectionHeader(provider: home.provider, title: home.dailyTitle)
                MusicTrackPanel(tracks: home.daily, scrollsHorizontally: true,
                                horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset,
                                showsHorizontalPanel: false, showsRowSeparators: false)
            }
        }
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
