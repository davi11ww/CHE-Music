import SwiftUI
import Combine

enum TrackRowStyle {
    /// Artwork + album column (playlists, search, daily).
    case full
    /// Track number, no artwork (album pages).
    case albumTrack
    /// Compact with artwork, no album column (artist hot songs, panels).
    case compact
    /// Spacious rows in the iPad liked music panel.
    case likedMusic
    /// Apple Music artist "歌曲排行": 48pt artwork, song name over
    /// album · year, trailing ellipsis menu, 56pt row.
    case artistTop

    var desktopRowHeight: CGFloat { Theme.Layout.trackRowHeight }
}

enum RecommendationContext {
    case daily
    case radar
}

/// Song rows need playback identity and indicator state, never the playback clock.
@MainActor
private final class TrackRowPlaybackState: ObservableObject {
    struct Snapshot: Equatable {
        var trackID: Int?
        var isPlaying: Bool
        var showNowPlaying: Bool
    }

    static let shared = TrackRowPlaybackState()
    @Published private(set) var snapshot: Snapshot
    private var subscription: AnyCancellable?

    private init() {
        let player = PlayerService.shared
        snapshot = Snapshot(trackID: player.currentTrack?.id, isPlaying: player.isPlaying,
                            showNowPlaying: player.showNowPlaying)
        subscription = Publishers.CombineLatest3(
            player.$currentTrack.map { $0?.id }.removeDuplicates(),
            player.$isPlaying.removeDuplicates(),
            player.$showNowPlaying.removeDuplicates()
        )
        .map { Snapshot(trackID: $0.0, isPlaying: $0.1, showNowPlaying: $0.2) }
        .removeDuplicates()
        .sink { [weak self] in self?.snapshot = $0 }
    }
}

// MARK: - Row

private struct DenseTrackRowsKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    /// Song rows use the compact home metrics.
    var denseTrackRows: Bool {
        get { self[DenseTrackRowsKey.self] }
        set { self[DenseTrackRowsKey.self] = newValue }
    }
}

private struct TrackVersionsKey: EnvironmentKey {
    static let defaultValue: [Int: [AggregateSearch.Hit<Track>]] = [:]
}
extension EnvironmentValues {
    /// The platforms offering each listed song, the listed one first.
    var trackVersions: [Int: [AggregateSearch.Hit<Track>]] {
        get { self[TrackVersionsKey.self] }
        set { self[TrackVersionsKey.self] = newValue }
    }
}

private struct ShowsTrackPlatformMarksKey: EnvironmentKey {
    static let defaultValue = true
}
extension EnvironmentValues {
    /// Whether rows mark the platforms in `trackVersions`; the versions still
    /// drive the playing state and the version menu when hidden.
    var showsTrackPlatformMarks: Bool {
        get { self[ShowsTrackPlatformMarksKey.self] }
        set { self[ShowsTrackPlatformMarksKey.self] = newValue }
    }
}

struct TrackRow: View {
    /// Shared with the home chart header to keep its disclosure on the rank centerline.
    static let chartRankColumnWidth: CGFloat = 52
    /// Fixed so download and favorite icons never move between rows.
    static let durationColumnWidth: CGFloat = 36

    let track: Track
    let index: Int
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var highlightsTopRanks = false
    var chartRank: Int?
    var chartGrowthRatio: Double?
    var previousChartRank: Int?
    var showsDuration = true
    var showsTrailingActions = true
    var showsAlbumSubtitle = false
    /// 专辑内页的主艺人名：仅用于判断某曲目是否需要展开艺人行
    /// （合唱 / featuring 或与主艺人不同时才显示）。
    var albumArtistName: String?
    /// Apple Music 歌手页热门歌曲行的标题/副标题与 E 来源（AM catalog 匹配结果）。
    var artistTopTitle: String?
    var artistTopSubtitle: String?
    var artistTopExplicit: Bool?
    var playability: TrackPlayability = .playable
    /// Extra trailing text (e.g. play count for recents).
    var trailingText: String?
    /// Set when the row lives inside a user's own playlist (enables 删除).
    var removableFromPlaylistID: Int?
    var onRemoved: (() -> Void)?
    var onRecommendationReduced: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    let onPlay: () -> Void

    private let player = PlayerService.shared
    @ObservedObject private var playback = TrackRowPlaybackState.shared
    @Environment(\.openDestination) private var openDestination
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .body) private var compactArtworkSize: CGFloat = Theme.Layout.trackArtworkSize
    @ScaledMetric(relativeTo: .body) private var compactRowHeight: CGFloat = Theme.Layout.trackRowHeight
    @ScaledMetric(relativeTo: .body) private var denseArtworkSize: CGFloat = Theme.Layout.denseTrackArtworkSize
    @ScaledMetric(relativeTo: .body) private var denseRowHeight: CGFloat = Theme.Layout.denseTrackRowHeight
    @Environment(\.denseTrackRows) private var denseRows
    @Environment(\.trackVersions) private var trackVersions
    @Environment(\.showsTrackPlatformMarks) private var showsPlatformMarks
    @ScaledMetric(relativeTo: .body) private var compactAlbumRowHeight: CGFloat = 56
    /// Phone album track rows: AM uses a roomier 60pt rhythm; iPad/Mac and
    /// every other row style keep the existing 56pt metric.
    @ScaledMetric(relativeTo: .body) private var phoneAlbumRowHeight: CGFloat = 60
    // Native cells retain this view graph when rebound to another song. Scope
    // transient state and asynchronous completions to the song they belong to.
    @State private var hoveredTrackID: Int?
    #if os(iOS)
    /// The song whose row is showing the tap highlight (cell-reuse safe).
    @State private var tapHighlightTrackID: Int?
    @State private var tapHighlightTask: Task<Void, Never>?
    #endif
    @State private var reducingRecommendationIDs: Set<Int> = []
    /// Only this track's download state, so another row's transfer cannot
    /// re-evaluate this body four times a second.
    @ObservedObject private var downloadState: TrackDownloadState

    init(track: Track, index: Int, style: TrackRowStyle = .full, playability: TrackPlayability = .playable,
         highlightsTopRanks: Bool = false, showsDuration: Bool = true, showsTrailingActions: Bool = true, showsLikeButton: Bool = true, showsAlbumSubtitle: Bool = false,
         albumArtistName: String? = nil,
         artistTopTitle: String? = nil,
         artistTopSubtitle: String? = nil,
         artistTopExplicit: Bool? = nil,
         chartRank: Int? = nil, previousChartRank: Int? = nil, chartGrowthRatio: Double? = nil,
         trailingText: String? = nil, removableFromPlaylistID: Int? = nil, onRemoved: (() -> Void)? = nil,
         onRecommendationReduced: ((Track) -> Void)? = nil, onDeleteFromCloud: ((Track) -> Void)? = nil, onPlay: @escaping () -> Void) {
        self.chartGrowthRatio = chartGrowthRatio
        self.chartRank = chartRank
        self.previousChartRank = previousChartRank
        self.onDeleteFromCloud = onDeleteFromCloud
        self.track = track
        self.index = index
        self.style = style
        self.showsTrailingActions = showsTrailingActions
        self.showsDuration = showsDuration
        self.highlightsTopRanks = highlightsTopRanks
        self.showsLikeButton = showsLikeButton
        self.showsAlbumSubtitle = showsAlbumSubtitle
        self.albumArtistName = albumArtistName
        self.artistTopTitle = artistTopTitle
        self.artistTopSubtitle = artistTopSubtitle
        self.artistTopExplicit = artistTopExplicit
        self.playability = playability
        self.trailingText = trailingText
        self.removableFromPlaylistID = removableFromPlaylistID
        self.onRemoved = onRemoved
        self.onRecommendationReduced = onRecommendationReduced
        self.onPlay = onPlay
        _downloadState = ObservedObject(wrappedValue: DownloadManager.shared.trackState(for: track.id))
    }

    private var versions: [AggregateSearch.Hit<Track>] { trackVersions[track.id] ?? [] }
    private var isCurrent: Bool {
        guard let playing = playback.snapshot.trackID else { return false }
        return playing == track.id || versions.contains { $0.item.id == playing }
    }
    private var isHovering: Bool { hoveredTrackID == track.id }
    private var isReducingRecommendation: Bool { reducingRecommendationIDs.contains(track.id) }
    private var isOffline: Bool { downloadState.isOffline }
    private var isPlayable: Bool { playability == .playable || isOffline }
    private var needsNetwork: Bool { downloadState.needsNetwork }
    private var showsArtwork: Bool {
        // Apple Music 专辑内页：曲目行只显示曲序/歌名/艺人（合唱时）/时长，
        // 不重复放封面；其他行样式保持原有平台差异。
        if style == .albumTrack { return false }
        #if os(iOS)
        return true
        #else
        return style != .albumTrack
        #endif
    }

    private var hidesLeadingIndex: Bool {
        if chartRank != nil { return true }
        if style == .albumTrack { return false }
        #if os(iOS)
        return !highlightsTopRanks
        #else
        return !highlightsTopRanks
        #endif
    }

    /// 专辑内页的艺人行：仅合唱 / featuring 或与专辑主艺人不同的曲目显示。
    private var showsAlbumTrackArtistLine: Bool {
        if style != .albumTrack { return true }
        guard !track.artists.isEmpty else { return false }
        if track.artists.count > 1 { return true }
        if let albumArtistName {
            let primary = albumArtistName.trimmingCharacters(in: .whitespacesAndNewlines)
            if !primary.isEmpty, track.artistNames != primary { return true }
        }
        return false
    }

    private var isCompact: Bool { true }

    var body: some View {
        HStack(spacing: phoneAlbumTrackRow ? 6 : Theme.Spacing.control) {
            if !hidesLeadingIndex {
                leadingIndicator
            }

            if showsArtwork {
                artwork
            }

            VStack(alignment: .leading,
                   spacing: style == .artistTop ? 1 : (denseRows ? Theme.Spacing.micro : Theme.Spacing.tight)) {
                HStack(spacing: style == .artistTop ? 6 : 5) {
                    songTitle
                        .lineLimit(phoneAlbumTrackRow ? 2 : 1)
                        .lineSpacing(phoneAlbumTrackRow ? 2 : 0)
                        .truncationMode(.tail)
                    if style == .artistTop {
                        if showsArtistTopExplicit {
                            ArtistTopExplicitBadge()
                                .offset(y: -1.5)
                        }
                    } else if style == .albumTrack, track.isExplicit {
                        ExplicitTrackBadge()
                    }
                }
                if showsAlbumTrackArtistLine {
                    HStack(spacing: Theme.Spacing.tight + 2) {
                        if style != .albumTrack, style != .artistTop, showsPlatformMarks {
                            PlatformMarkRow(providers: versions.map(\.provider), size: 14)
                        }
                        if style == .artistTop {
                            Text(artistTopSubtitle ?? track.artistNames)
                                .font(.system(size: 13))
                                .foregroundStyle(.primary.opacity(0.92))
                                .lineLimit(1)
                        } else if showsAlbumSubtitle, style != .albumTrack, !track.album.name.isEmpty {
                            Text("\(track.artistNames)\(!isCompact && style == .likedMusic ? " · " : " - ")\(track.album.name)")
                                .font(Theme.Typography.secondary)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        } else {
                            artistLinks
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            if style == .full && !isCompact {
                if track.album.id != 0, !track.album.name.isEmpty {
                    Button {
                        openDestination(.album(track.album.id))
                    } label: {
                        Text(track.album.name)
                            .font(.system(size: 12))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("打开专辑：\(track.album.name)")
                    .frame(maxWidth: 220, alignment: .leading)
                } else {
                    Text(track.album.name)
                        .font(.system(size: 12))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(maxWidth: 220, alignment: .leading)
                }
            }

            if let reason = playability.reason, !isOffline {
                Text(reason)
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 2)
                    .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 4))
            }

            if let trailingText {
                Text(trailingText)
                    .font(Theme.Typography.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }

            if showsTrailingActions {
                likeAndDuration
                    .padding(.leading, Theme.Spacing.control)
            }
        }
        .padding(.leading, phoneAlbumTrackRow ? 15 : Theme.Layout.trackRowHorizontalInset)
        .padding(.trailing, phoneAlbumTrackRow ? 10 : Theme.Layout.trackRowHorizontalInset)
        .padding(.vertical, phoneAlbumTrackRow ? 6 : (denseRows ? Theme.Spacing.tight : Theme.Spacing.small))
        // Keep the row and its virtual scroll extent in agreement (#3).
        .modifier(TrackRowHeightFrame(phoneAlbumTrackRow: phoneAlbumTrackRow, fixedHeight: rowHeight))
        .opacity(isPlayable && !needsNetwork ? 1 : 0.45)
        #if os(iOS)
        .background(
            RoundedRectangle(cornerRadius: Theme.Radius.standard, style: .continuous)
                .fill(.primary.opacity(tapHighlightTrackID == track.id ? 0.08 : 0))
        )
        #endif
        .contentShape(Rectangle())
        .scrollAwareHover { hovering in
            // Scrolling moves many rows beneath the pointer. Avoid starting a
            // new implicit animation for every row crossed during a scroll.
            hoveredTrackID = hovering ? track.id : nil
        }
        #if os(macOS)
        .onTapGesture(count: 2) {
            playSelectedTrack()
        }
        #else
        .onTapGesture {
            flashTapHighlight()
            playSelectedTrack()
        }
        #endif
        .contextMenu { contextMenuItems }
        .onChange(of: track.id) { _ in
            hoveredTrackID = nil
            #if os(iOS)
            tapHighlightTask?.cancel()
            tapHighlightTask = nil
            tapHighlightTrackID = nil
            #endif
        }
    }

    #if os(iOS)
    /// Table-cell style select-then-fade, since the row is a tap gesture and
    /// has no pressed state of its own.
    private func flashTapHighlight() {
        let id = track.id
        tapHighlightTask?.cancel()
        var instant = Transaction()
        instant.disablesAnimations = true
        withTransaction(instant) { tapHighlightTrackID = id }
        tapHighlightTask = Task { @MainActor in
            do { try await Task.sleep(for: .milliseconds(120)) } catch { return }
            withAnimation(.easeOut(duration: 0.4)) {
                if tapHighlightTrackID == id { tapHighlightTrackID = nil }
            }
        }
    }
    #endif

    private func playSelectedTrack() {
        if needsNetwork { ToastCenter.shared.show(String(localized: "此歌曲需要联网播放")) }
        else if isPlayable { onPlay() }
    }

    @ViewBuilder
    private var artwork: some View {
        #if os(iOS)
        Button(action: onPlay) {
            artworkImage
        }
        .buttonStyle(PressableButtonStyle(pressScale: 0.92))
        .disabled(!isPlayable)
        .accessibilityLabel("播放：\(track.name)")
        #else
        if track.album.id != 0, !track.album.name.isEmpty {
            Button {
                openDestination(.album(track.album.id))
            } label: {
                artworkImage
            }
            .buttonStyle(.plain)
            .accessibilityLabel("打开专辑：\(track.album.name)")
        } else {
            artworkImage
        }
        #endif
    }

    @ViewBuilder
    private var artworkImage: some View {
        if isCompact {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(160), animated: false)
                .frame(width: artworkSize, height: artworkSize)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        } else {
            CachedAsyncImage(url: track.album.picUrl?.resizedImageURL(96), animated: false)
                .frame(width: style == .likedMusic ? 48 : 42, height: style == .likedMusic ? 48 : 42)
                .clipShape(RoundedRectangle(cornerRadius: Theme.Radius.small, style: .continuous))
        }
    }

    @ViewBuilder
    private var artistLinks: some View {
        #if os(iOS)
        Text(track.artistNames)
            .font(style == .albumTrack ? .system(size: 14) : Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        #else
        if track.artists.count == 1, let artist = track.artists.first, artist.id != 0, !artist.name.isEmpty {
            Button {
                openDestination(.artist(artist.id))
            } label: {
                Text(artist.name)
            }
            .buttonStyle(.plain)
            .font(Theme.Typography.secondary)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityLabel("打开歌手：\(artist.name)")
        } else {
            let artists = track.artists.filter { $0.id != 0 && !$0.name.isEmpty }
            if artists.isEmpty {
                Text(track.artistNames)
                    .font(Theme.Typography.secondary)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            } else {
                HStack(spacing: 0) {
                    ForEach(Array(artists.enumerated()), id: \.offset) { index, artist in
                        if index > 0 {
                            Text(" / ")
                        }
                        Button {
                            openDestination(.artist(artist.id))
                        } label: {
                            Text(artist.name)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("打开歌手：\(artist.name)")
                    }
                }
                .font(Theme.Typography.secondary)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            }
        }
        #endif
    }

    private var phoneAlbumTrackRow: Bool {
        #if os(iOS)
        return style == .albumTrack && UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    private var artworkSize: CGFloat { denseRows ? denseArtworkSize : compactArtworkSize }

    private var rowHeight: CGFloat {
        if denseRows { return denseRowHeight }
        if style == .artistTop { return compactAlbumRowHeight }
        if style == .albumTrack {
            #if os(iOS)
            if UIDevice.current.userInterfaceIdiom == .phone { return phoneAlbumRowHeight }
            #endif
            return compactAlbumRowHeight
        }
        if isCompact { return compactRowHeight }
        if style == .likedMusic { return 64 }
        return isCompact ? compactRowHeight : style.desktopRowHeight
    }

    @ViewBuilder
    private var leadingIndicator: some View {
        if phoneAlbumTrackRow {
            phoneAlbumLeadingIndex
        } else {
        ZStack {
            if isCurrent && !highlightsTopRanks {
                PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                    .foregroundStyle(style == .albumTrack ? AnyShapeStyle(Theme.accent) : AnyShapeStyle(.primary))
            } else if isHovering, isPlayable, !highlightsTopRanks {
                Button(action: onPlay) {
                    Image(systemName: "play.fill")
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                }
                .buttonStyle(.pressable)
            } else {
                Text(String(index))
                    .font(.system(size: style == .albumTrack ? 16 : 12).monospacedDigit())
                    .foregroundStyle(highlightsTopRanks && index <= 3 ? AnyShapeStyle(Color.red) : (style == .likedMusic || style == .albumTrack ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tertiary)))
            }
        }
        .frame(width: 28)
        }
    }

    private var showsArtistTopExplicit: Bool {
        artistTopExplicit ?? track.isExplicit
    }

    private var artistTopDisplayTitle: String {
        if let artistTopTitle, !artistTopTitle.isEmpty { return artistTopTitle }
        let patterns = [
            #"\s*[\(\[]\s*explicit\s*[\)\]]\s*$"#,
            #"\s*-\s*explicit\s*$"#,
            #"\s+explicit\s*$"#
        ]
        var value = track.name
        for pattern in patterns {
            value = value.replacingOccurrences(of: pattern, with: "",
                                               options: [.regularExpression, .caseInsensitive])
        }
        return value.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var phoneAlbumLeadingIndex: some View {
        ZStack {
            Text(String(index))
                .font(.system(size: 14).monospacedDigit())
                .foregroundStyle(Color.white.opacity(isCurrent ? 0.88 : 0.52))
        }
        .frame(width: 28, height: 22)
        .overlay(alignment: .leading) {
            if isCurrent {
                Circle()
                    .fill(Color.white.opacity(0.9))
                    .frame(width: 4.5, height: 4.5)
                    .offset(x: -9)
            }
        }
    }

    private var songTitle: Text {
        let titleFont: Font
        switch style {
        case .albumTrack: titleFont = phoneAlbumTrackRow ? .system(size: 16) : Theme.Typography.body
        case .artistTop: titleFont = .system(size: 16, weight: .medium)
        default: titleFont = Theme.Typography.trackTitle
        }
        let title = Text(style == .artistTop ? artistTopDisplayTitle : track.name)
            .font(titleFont)
            .foregroundColor(isCurrent && !phoneAlbumTrackRow ? (!isCompact && style == .likedMusic ? Theme.LikedMusic.accent(colorScheme) : Theme.accent) : .primary)
        guard style != .artistTop,
              let subtitle = track.subtitle, !subtitle.isEmpty, !isCompact else { return title }
        // One text run truncates once, after giving the main title its full width.
        return title + Text("  (\(subtitle))")
            .font(.system(size: 12))
            .foregroundColor(Color.secondary.opacity(0.6))
    }

    private var likeAndDuration: some View {
        HStack(spacing: 8) {
            if style == .albumTrack || style == .artistTop {
                // AM 专辑曲目行/歌手歌曲排行不显示时长，行尾是三点菜单（复用长按菜单）。
                Menu {
                    contextMenuItems
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 16, weight: .semibold))
                        .foregroundStyle(style == .artistTop ? Color.primary.opacity(0.9) : Color.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("更多操作：\(track.name)")
            } else {
            #if os(macOS)
            // A saved track already keeps the button visible through its own state.
            TrackDownloadButton(track: track, state: downloadState, isVisible: isHovering)
                // Keep download confirmation and in-flight button state bound
                // to their original song without replacing the whole row.
                .id(track.id)
            #else
            TrackDownloadButton(track: track, state: downloadState, isVisible: false)
            #endif
            if showsLikeButton {
                TrackRowFavoriteIcon(track: track)
            }

            if let chartRank {
                ZStack(alignment: .center) {
                    if isCurrent {
                        PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
                    } else {
                        VStack(alignment: .center, spacing: 3) {
                            Text(String(chartRank))
                                .font(.system(size: 13, weight: .medium).monospacedDigit())
                                .foregroundStyle(chartRank <= 3 ? Color.red : Color.secondary)
                            chartMovement(rank: chartRank)
                        }
                    }
                }
                .frame(width: Self.chartRankColumnWidth, alignment: .center)
            } else if showsDuration {
                // End the duration and its playback replacement on the row's
                // trailing inset, mirroring the artwork on the leading inset,
                // so both columns of a two-column list look the same width.
                ZStack(alignment: .trailing) {
                    Text(Formatters.duration(track.duration))
                        .font(Theme.Typography.caption.monospacedDigit())
                        .foregroundStyle(!isCompact && style == .likedMusic ? .secondary : .tertiary)
                        .opacity(isCompact && isCurrent ? 0 : 1)
                        .accessibilityHidden(isCompact && isCurrent)
                    if isCompact && isCurrent {
                        PlayingIndicator(animating: playback.snapshot.isPlaying && !playback.snapshot.showNowPlaying)
                            .foregroundStyle(Theme.accent)
                            .accessibilityLabel(playback.snapshot.isPlaying ? "正在播放" : "已暂停")
                    }
                }
                .frame(width: Self.durationColumnWidth, alignment: .trailing)
            }
            }
        }
    }

    @ViewBuilder
    private func chartMovement(rank: Int) -> some View {
        if let ratio = chartGrowthRatio, ratio.isFinite {
            HStack(spacing: 2) {
                if ratio != 0 {
                    Image(systemName: ratio > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                        .font(.system(size: 7))
                }
                Text("\(abs(ratio).formatted(.number.precision(.fractionLength(0...1))))%")
                    .font(.system(size: 10).monospacedDigit())
            }
            .foregroundStyle(ratio > 0 ? Color.red : ratio < 0 ? Color.green : Color.secondary)
            .accessibilityLabel("涨跌幅 \(ratio.formatted())%")
        } else if let previousChartRank {
            if previousChartRank <= 0 {
                Text("NEW")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(Theme.accent)
                    .accessibilityLabel("新上榜")
            } else {
                let change = previousChartRank - rank
                HStack(spacing: 2) {
                    if change != 0 {
                        Image(systemName: change > 0 ? "arrowtriangle.up.fill" : "arrowtriangle.down.fill")
                            .font(.system(size: 7))
                    }
                    Text(change == 0 ? "—" : String(abs(change)))
                        .font(.system(size: 10).monospacedDigit())
                }
                .foregroundStyle(change > 0 ? Color.red : change < 0 ? Color.green : Color.secondary)
                .accessibilityLabel(change == 0 ? "排名不变" : "\(change > 0 ? "上升" : "下降") \(abs(change)) 名")
            }
        } else {
            Text("—")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
                .accessibilityLabel("暂无排名变化数据")
        }
    }

    @ViewBuilder
    private var contextMenuItems: some View {
        let account = AccountStore.shared
        Button("播放") { onPlay() }
        if style == .albumTrack || style == .artistTop, account.provider(for: track).supportsFavoriteChanges {
            let liked = account.isLiked(track.id)
            Button(liked ? String(localized: "取消喜欢") : String(localized: "加入资料库")) {
                Task { await account.toggleLike(trackID: track.id) }
            }
        }
        TrackDownloadActions(track: track)
        Button("下一首播放") {
            player.addToPlayNext(track)
        }
        Divider()
        if account.provider(for: track).descriptor.offersSongRelatedPage {
            Button("歌曲相关内容") { openDestination(.qqBrowse(.songRelated(track.id))) }
        }
        let trackProvider = account.provider(for: track)
        if trackProvider.supportsFavoriteChanges || trackProvider.supports(.playlistTrackAddition) {
        Button("收藏…") {
            AddToPlaylistPresenter.shared.track = track
        }
        }
        if let onDeleteFromCloud {
            Button("从云盘中删除", role: .destructive) { onDeleteFromCloud(track) }
        }
        if let pid = removableFromPlaylistID {
            Button("从歌单中删除", role: .destructive) {
                Task {
                    do {
                        try await MusicLibrary.playlistTracks(op: "del", playlistID: pid, trackIDs: [track.id])
                        onRemoved?()
                        ToastCenter.shared.show(String(localized: "已从歌单中删除"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
        }
        #if os(macOS)
        if !account.isLiked(track.id), let onRecommendationReduced {
            Button(String(localized: "减少推荐"), role: .destructive) {
                guard !isReducingRecommendation else { return }
                let trackID = track.id
                reducingRecommendationIDs.insert(trackID)
                Task {
                    defer { reducingRecommendationIDs.remove(trackID) }
                    do {
                        let replacement = try await MusicLibrary.dislikeRecommendedSong(id: track.id)
                        onRecommendationReduced(replacement)
                        ToastCenter.shared.show(String(localized: "已减少推荐"))
                    } catch {
                        ToastCenter.shared.show(error.localizedDescription)
                    }
                }
            }
            .disabled(isReducingRecommendation)
        }
        #endif
        Divider()
        if track.album.id != 0 {
            Button("查看专辑") {
                openDestination(.album(track.album.id))
            }
        }
        ForEach(track.artists.filter { $0.id != 0 && !$0.name.isEmpty }.prefix(3)) { artist in
            Button("查看歌手：\(artist.name)") {
                openDestination(.artist(artist.id))
            }
        }
        Divider()
        Button("复制链接") {
            Platform.copyToPasteboard(string: "https://music.163.com/#/song?id=\(track.id)")
            ToastCenter.shared.show(String(localized: "链接已复制"))
        }
        if let url = track.musicShareURL {
            ShareLink(item: url) {
                Text("分享")
            }
        }
    }
}

private struct ExplicitTrackBadge: View {
    var body: some View {
        Text("E")
            .font(.system(size: 8, weight: .bold))
            .foregroundStyle(.secondary)
            .frame(width: 10, height: 11)
            .background(Color.secondary.opacity(0.18), in: RoundedRectangle(cornerRadius: 2, style: .continuous))
            .accessibilityLabel("显式内容")
    }
}

/// AM 实拍歌手页排行 E 标：约 12×12pt，白 0.92 圆角底，字母以镂空透出页面底色
/// （与播放三角相同的 destinationOut 处理），只用于 `.artistTop`，不改专辑页。
private struct ArtistTopExplicitBadge: View {
    var body: some View {
        ZStack {
            RoundedRectangle(cornerRadius: 3.5, style: .continuous)
                .fill(Color.white.opacity(0.92))
            Text("E")
                .font(.system(size: 9, weight: .heavy))
                .foregroundStyle(.black)
                .blendMode(.destinationOut)
        }
        .frame(width: 12, height: 12)
        .compositingGroup()
        .accessibilityLabel("显式内容")
    }
}

/// Observes `AccountStore` only for rows that actually display the favorite icon,
/// so shelves with `showsLikeButton == false` never rebuild on library refreshes.
private struct TrackRowFavoriteIcon: View {
    let track: Track
    @EnvironmentObject private var account: AccountStore

    var body: some View {
        if account.provider(for: track).supportsFavoriteChanges {
            let liked = account.isLiked(track.id)
            PlayerFavoriteIcon(liked: liked, size: 16, tint: Theme.accent)
                .frame(width: 24, height: 24)
                .opacity(liked ? 1 : 0)
                .allowsHitTesting(false)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("已收藏")
                .accessibilityHidden(!liked)
        }
    }
}

// MARK: - Playing indicator

/// The four bars beside the row that's playing.
///
/// Deliberately not a SwiftUI animation. Driving these from `TimelineView` —
/// as this did for a long time — makes SwiftUI re-evaluate and re-lay-out the
/// enclosing tree on every tick, and with the now-playing page presented as an
/// overlay that tree is the entire window. Profiling put the cost at roughly
/// 30% of a core, for four 14pt bars.
///
/// Scaling plain `CALayer`s instead is a compositing change: no `draw`, no
/// layout invalidation, nothing above it in the tree ever learns a frame
/// happened.
struct PlayingIndicator: View {
    var animating: Bool
    var color: Color = Theme.accent
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @ObservedObject private var chrome = PlayerChromeState.shared
    @State private var tabVisible = true

    /// The pager keeps hidden tab roots mounted; a hidden tab's playing
    /// indicator must not keep its 30 Hz spectrum timer alive behind the page.
    /// The full-screen player cover also keeps the presenting list mounted:
    /// stop the timer and the spectrum FFT demand while the player is up or
    /// the scene is inactive.
    var body: some View {
        SpectrumBars(animating: animating && tabVisible && !chrome.showNowPlaying && scenePhase == .active,
                     color: color)
            .frame(width: SpectrumBarsView.width, height: SpectrumBarsView.maxHeight)
            .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
    }
}

#if os(macOS)
private struct SpectrumBars: NSViewRepresentable {
    var animating: Bool
    let color: Color
    func makeNSView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateNSView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleNSView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#else
private struct SpectrumBars: UIViewRepresentable {
    var animating: Bool
    let color: Color
    func makeUIView(context: Context) -> SpectrumBarsView { SpectrumBarsView(color: color) }
    func updateUIView(_ view: SpectrumBarsView, context: Context) {
        view.animating = animating
    }
    static func dismantleUIView(_ view: SpectrumBarsView, coordinator: ()) {
        view.animating = false
    }
}
#endif

final class SpectrumBarsView: PlatformView {
    static let minHeight: CGFloat = 3
    static let maxHeight: CGFloat = 14
    static let barWidth: CGFloat = 2.5
    static let spacing: CGFloat = 2
    static let width =
        CGFloat(AudioSpectrum.bandCount) * barWidth
        + CGFloat(AudioSpectrum.bandCount - 1) * spacing

    private var bars: [CALayer] = []
    private var timer: Timer?
    private var startedAt = CACurrentMediaTime()
    private var holdsSpectrumDemand = false
    #if os(macOS)
    private var visibilityObserver: AnyCancellable?
    #else
    private var backgroundObservers: [NSObjectProtocol] = []
    #endif

    var animating = false {
        didSet {
            guard animating != oldValue else { return }
            syncTimerState()
        }
    }

    init(color: Color = Theme.accent) {
        super.init(frame: CGRect(x: 0, y: 0, width: Self.width, height: Self.maxHeight))
        #if os(macOS)
        wantsLayer = true
        visibilityObserver = MainWindowVisibility.shared.$isVisible
            .removeDuplicates()
            .sink { [weak self] _ in self?.syncTimerState() }
        #else
        let center = NotificationCenter.default
        backgroundObservers = [
            center.addObserver(forName: UIApplication.willResignActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
            center.addObserver(forName: UIApplication.didEnterBackgroundNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
            center.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.syncTimerState() }
            },
        ]
        #endif
        buildBars(color: color)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    deinit {
        timer?.invalidate()
        releaseSpectrumDemandIfNeeded()
        #if os(iOS)
        let center = NotificationCenter.default
        for observer in backgroundObservers { center.removeObserver(observer) }
        #endif
    }

    #if os(macOS)
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        syncTimerState()
    }
    #else
    override func didMoveToWindow() {
        super.didMoveToWindow()
        syncTimerState()
    }
    #endif

    private func syncTimerState() {
        #if os(macOS)
        let visible = window != nil && MainWindowVisibility.shared.isVisible
        #else
        let visible = window != nil && UIApplication.shared.applicationState == .active
        #endif
        if animating && visible {
            start()
        } else {
            stop()
        }
    }

    private func acquireSpectrumDemandIfNeeded() {
        guard !holdsSpectrumDemand else { return }
        holdsSpectrumDemand = true
        AudioSpectrum.acquireVisualizerDemand()
    }

    private func releaseSpectrumDemandIfNeeded() {
        guard holdsSpectrumDemand else { return }
        holdsSpectrumDemand = false
        AudioSpectrum.releaseVisualizerDemand()
    }

    /// `NSView.layer` is optional; `UIView.layer` is not.
    private var hostLayer: CALayer? { layer }

    private func buildBars(color: Color) {
        guard let host = hostLayer else { return }
        let color = PlatformColor(color).cgColor
        for _ in 0..<AudioSpectrum.bandCount {
            let bar = CALayer()
            bar.backgroundColor = color
            bar.cornerRadius = 1
            // Centered anchor so a scale grows the bar symmetrically.
            bar.anchorPoint = CGPoint(x: 0.5, y: 0.5)
            bar.bounds = CGRect(x: 0, y: 0, width: Self.barWidth, height: Self.maxHeight)
            host.addSublayer(bar)
            bars.append(bar)
        }
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    #if os(macOS)
    override func layout() {
        super.layout()
        positionBars()
    }
    #else
    override func layoutSubviews() {
        super.layoutSubviews()
        positionBars()
    }
    #endif

    private func positionBars() {
        for (i, bar) in bars.enumerated() {
            bar.position = CGPoint(
                x: CGFloat(i) * (Self.barWidth + Self.spacing) + Self.barWidth / 2,
                y: bounds.midY)
        }
    }

    private func start() {
        guard timer == nil else { return }
        acquireSpectrumDemandIfNeeded()
        startedAt = CACurrentMediaTime()
        // Common mode so the bars keep moving while a list is being scrolled.
        let timer = Timer(timeInterval: 1.0 / 30, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    private func stop() {
        timer?.invalidate()
        timer = nil
        releaseSpectrumDemandIfNeeded()
        apply(scaleForAll: Self.minHeight / Self.maxHeight)
    }

    @MainActor
    private func tick() {
        let spectrum = AudioSpectrum.shared
        let live: Bool
        switch spectrum.tapState {
        case .tapped:
            // Samples may still be a few hundred milliseconds out while the
            // source buffers. Hold still through that rather than animating,
            // which reads as a glitch right as a song starts.
            live = spectrum.isLive
            guard live else {
                apply(scaleForAll: Self.minHeight / Self.maxHeight)
                return
            }
        case .untappable:
            live = false
        case .idle, .preparing:
            // Not yet known whether this source can be tapped.
            apply(scaleForAll: Self.minHeight / Self.maxHeight)
            return
        }

        let elapsed = CACurrentMediaTime() - startedAt
        let span = Self.maxHeight - Self.minHeight

        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, bar) in bars.enumerated() {
            // Real band levels when the tap is feeding us; otherwise the old
            // decorative sine, so untappable sources still look alive.
            let level = live
                ? CGFloat(spectrum.level(at: i))
                : CGFloat(abs(sin(elapsed * 2.4 + Double(i) * 0.9)))
            let height = Self.minHeight + span * level
            bar.transform = CATransform3DMakeScale(1, height / Self.maxHeight, 1)
        }
        CATransaction.commit()
    }

    private func apply(scaleForAll scale: CGFloat) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bar in bars {
            bar.transform = CATransform3DMakeScale(1, scale, 1)
        }
        CATransaction.commit()
    }
}

// MARK: - Track list

struct TrackListView: View {
    struct HorizontalLayout {
        let rows: Int
        let columnWidth: CGFloat
        let rowHeight: CGFloat
    }

    enum Layout {
        case stack
        #if os(macOS)
        /// One reusable native table cell, retaining the complete playback queue.
        case singleRow(Int)
        #endif
    }

    /// Phone album rows breathe a little more than the dense defaults; all
    /// other lists (artist top songs, library, iPad, Mac) are untouched.
    private var isPhoneAlbumTrack: Bool {
        #if os(iOS)
        return style == .albumTrack && UIDevice.current.userInterfaceIdiom == .phone
        #else
        return false
        #endif
    }

    private var rowSpacing: CGFloat {
        if style == .artistTop { return 0 }
        if isPhoneAlbumTrack { return 0 }
        return 1
    }

    let tracks: [Track]
    var displayLimit: Int?
    /// History can contain the same song more than once; retain each record's identity.
    var rowIDs: [String]? = nil
    var style: TrackRowStyle = .full
    var showsLikeButton = true
    var showsAlbumSubtitle = false
    var albumArtistName: String?
    /// Optional per-track title/subtitle/E used by the AM artist top-song rows.
    var rowTitle: ((Track) -> String?)?
    var rowSubtitle: ((Track) -> String?)?
    var rowIsExplicit: ((Track) -> Bool)?
    var columns = 1
    /// Defaults to the shared iPad library style, including horizontal song shelves.
    var showsRowSeparators: Bool? = nil
    var source: PlaySource = .none
    /// The place this list belongs to, for the Dock menu's recents.
    var context: PlayContext?
    /// Queue started by tapping a row; defaults to the displayed tracks, so a
    /// filtered list can still play its whole collection.
    var playbackQueue: [Track]?
    var removableFromPlaylistID: Int?
    var onRemoved: ((Track) -> Void)?
    var onDeleteFromCloud: ((Track) -> Void)?
    var recommendationContext: RecommendationContext?
    var onRecommendationReduced: ((Track, Track) -> Void)?
    var trailingText: ((Track) -> String?)?
    var onLastTrackAppear: (() -> Void)?
    var selection: Binding<Set<Int>>?
    var layout: Layout = .stack
    var horizontalLayout: HorizontalLayout?

    // Playback state belongs to TrackRow; the list only starts playback.
    private let player = PlayerService.shared
    var libraryLayout = MusicLibraryTrackLayout()

    private var showsColumnSeparator: Bool {
        libraryLayout.usesPanel && style == .likedMusic && columns == 2 && tracks.count > 1
    }

    @ViewBuilder
    var body: some View {
        if let horizontalLayout {
            let rows = max(1, horizontalLayout.rows)
            let count = min(tracks.count, displayLimit ?? tracks.count)
            let columns = (count + rows - 1) / rows
            LazyHStack(alignment: .top, spacing: Theme.Spacing.group) {
                ForEach(0..<columns, id: \.self) { column in
                    let start = column * rows
                    let end = min(start + rows, count)
                    VStack(alignment: .leading, spacing: rowSpacing) {
                        ForEach(start..<end, id: \.self) { index in
                            row(at: index)
                        }
                    }
                    .frame(width: horizontalLayout.columnWidth, alignment: .topLeading)
                }
            }
        } else {
            switch layout {
            case .stack:
                if columns > 1 {
                    // One column geometry for every multi-column song list and
                    // its loading skeleton, whatever the track count.
                    LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: MusicLibraryTrackLayout.dividedColumnSpacing), count: columns),
                              alignment: .leading, spacing: rowSpacing) {
                        rows(in: tracks.indices)
                    }
                    .overlay {
                        if showsColumnSeparator {
                            // Keep the divider inside the scrolling song grid, away from the header.
                            // Rows are symmetric, so the gap's center is also the visual center.
                            Rectangle()
                                .fill(Color.primary.opacity(0.05))
                                .frame(width: 0.5)
                                .allowsHitTesting(false)
                                .accessibilityHidden(true)
                        }
                    }
                } else {
                    LazyVStack(spacing: rowSpacing) { rows(in: tracks.indices) }
                }
            #if os(macOS)
            case .singleRow(let index):
                // The native table already provides one reusable cell. A keyed
                // ForEach here would discard the entire row graph on every reuse.
                row(at: index)
            #endif
            }
        }
    }

    private func rows(in range: Range<Int>) -> some View {
        ForEach(range.map { (index: $0, id: rowIDs?[$0] ?? String(tracks[$0].id)) }, id: \.id) { index, _ in
            row(at: index)
        }
    }

    private func row(at index: Int) -> some View {
        let track = tracks[index]
        let recommendationHandler = onRecommendationReduced
        let row = TrackRow(
            track: track,
            index: style == .albumTrack ? (track.trackNo > 0 ? track.trackNo : index + 1) : index + 1,
            style: style,
            showsLikeButton: showsLikeButton,
            showsAlbumSubtitle: showsAlbumSubtitle,
            albumArtistName: style == .albumTrack ? albumArtistName : nil,
            artistTopTitle: style == .artistTop ? rowTitle?(track) : nil,
            artistTopSubtitle: style == .artistTop ? rowSubtitle?(track) : nil,
            artistTopExplicit: style == .artistTop ? rowIsExplicit?(track) : nil,
            trailingText: trailingText?(track),
            removableFromPlaylistID: removableFromPlaylistID,
            onRemoved: { onRemoved?(track) },
            onRecommendationReduced: recommendationContext == nil || recommendationHandler == nil
                ? nil
                : { replacement in recommendationHandler?(track, replacement) },
            onDeleteFromCloud: onDeleteFromCloud
        ) {
            player.play(tracks: playbackQueue ?? tracks, source: source, startAt: track,
                        context: context)
        }
        return VStack(spacing: 0) {
            if let selection {
                let selected = selection.wrappedValue.contains(track.id)
                Button {
                    if selected { selection.wrappedValue.remove(track.id) }
                    else { selection.wrappedValue.insert(track.id) }
                } label: {
                    HStack(spacing: 0) {
                        Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                            .font(.system(size: 20))
                            .foregroundStyle(selected ? Theme.accent : Color.secondary)
                            .frame(width: 32)
                        row.disabled(true).allowsHitTesting(false).accessibilityHidden(true)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(Text("\(track.name), \(track.artistNames)"))
                .accessibilityValue(selected ? Text("已选择") : Text("未选择"))
                .accessibilityIdentifier("select-download-\(track.id)")
            } else { row }
        }
        .onAppear {
            if index == tracks.count - 1 { onLastTrackAppear?() }
        }
        .overlay(alignment: .bottom) {
            if (showsRowSeparators ?? (libraryLayout.usesPanel && style == .likedMusic)),
               hasFollowingRow(at: index) {
                MusicLibrarySeparator(
                    leadingInset: separatorLeadingInset + (selection == nil ? 0 : 32),
                    trailingInset: isPhoneAlbumTrack ? 18.5 : Theme.Layout.trackRowHorizontalInset,
                    color: style == .artistTop
                        ? Color.primary.opacity(0.32)
                        : (isPhoneAlbumTrack ? Color.white.opacity(0.16) : nil))
            }
        }
    }

    private var separatorLeadingInset: CGFloat {
        if style == .artistTop {
            // 歌手页热门歌曲：分隔线与歌名起点对齐（封面 48 + 行内间距）。
            return Theme.Layout.trackRowHorizontalInset + Theme.Layout.trackArtworkSize + Theme.Spacing.control
        }
        if style == .albumTrack {
            if isPhoneAlbumTrack { return 49 }
            // 专辑内页分隔线与歌名起点对齐（曲序号列 + 行内间距）。
            return Theme.Layout.trackRowHorizontalInset + 28 + Theme.Spacing.control
        }
        #if os(iOS)
        return Theme.Layout.trackRowHorizontalInset + Theme.Layout.trackArtworkSize * UIFontMetrics(forTextStyle: .body).scaledValue(for: 1) + Theme.Spacing.control
        #else
        return 10 + 48 + 12
        #endif
    }

    private func hasFollowingRow(at index: Int) -> Bool {
        if let horizontalLayout {
            // A horizontal grid fills each column from top to bottom.
            let rows = max(1, horizontalLayout.rows)
            return index % rows < rows - 1 && index + 1 < tracks.count
        }
        return index + max(1, columns) < tracks.count
    }

}

// MARK: - Add to playlist

/// One window-level sheet for every song row. A `.sheet` on each row gives
/// dozens of on-screen rows their own presentation host.
@MainActor
final class AddToPlaylistPresenter: ObservableObject {
    static let shared = AddToPlaylistPresenter()
    @Published var track: Track?
}

struct AddToPlaylistPresentation: ViewModifier {
    @ObservedObject private var presenter = AddToPlaylistPresenter.shared

    func body(content: Content) -> some View {
        content.sheet(item: $presenter.track) { track in
            AddToPlaylistSheet(track: track)
        }
    }
}

struct AddToPlaylistSheet: View {
    let track: Track
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        sheetContent
            #if os(iOS)
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
            #endif
    }

    @ViewBuilder
    private var sheetContent: some View {
        #if os(iOS)
        if #available(iOS 16.4, *) {
            content.presentationBackground(Theme.barMaterial)
        } else {
            content.background(Theme.barMaterial)
        }
        #else
        content.background(Theme.barMaterial)
        #endif
    }

    private var content: some View {
        AddToPlaylistContent(track: track) { dismiss() }
            #if os(iOS)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            #else
            .frame(width: 440, height: 540)
            #endif
    }
}


private struct TrackRowHeightFrame: ViewModifier {
    let phoneAlbumTrackRow: Bool
    let fixedHeight: CGFloat

    func body(content: Content) -> some View {
        if phoneAlbumTrackRow {
            content.frame(minHeight: 49)
        } else {
            content.frame(height: fixedHeight)
        }
    }
}
