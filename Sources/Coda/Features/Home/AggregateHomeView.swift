import SwiftUI

@MainActor
private final class HomeScrollBox: ObservableObject {
    @Published var offset: CGFloat = 0
}

/// Aurora + cover wall, observing scroll offset alone so scrolling
/// never invalidates the page body above it.
private struct HomeBackdropLayer: View {
    @ObservedObject var model: AggregateHomeModel
    @ObservedObject var scrollBox: HomeScrollBox

    var body: some View {
        ZStack(alignment: .top) {
            let urls = model.ambientCoverURLs
            AuroraBackdropView(coverURLs: urls)
            HomeCoverWall(coverURLs: urls, scrollOffset: scrollBox.offset)
        }
    }
}

/// Recommendations of every enabled platform on one page.
struct AggregateHomeView: View {
    private var phoneLayout = PhonePageLayout()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabVisibility) private var tabVisibility
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var model = AggregateHomeModel.shared
    @ObservedObject private var accounts = MusicAccountManager.shared
    @State private var tabVisible = true
    /// Scroll position for the ambient backdrop's parallax/fade only.
    /// Kept in a box observed solely by the backdrop: as @State on
    /// this view, every quantized step rebuilt the whole page
    /// (section list included) mid-scroll — 划快了就卡。
    @StateObject private var scrollBox = HomeScrollBox()
    /// Launch entrance: aurora and cover wall fade in, cards fly in.
    @State private var backdropShown = false


    private var providerKey: String {
        mode.browsingProviders.map { "\($0.rawValue):\(mode.userID(of: $0) ?? "")" }.joined(separator: "|")
    }

    /// The liked library arrives after the page; similar songs wait for it.
    private var likedKey: String {
        mode.browsingProviders.map { "\($0.rawValue):\(mode.likedIDs(of: $0).isEmpty)" }.joined(separator: "|")
    }

    var body: some View {
        let slots = DiagFlags.measure("home featureSlots") { model.featureSlots }
        let featured = Set(slots.compactMap { $0.feature?.playlistID })
        ScenePreservingScrollView {
            // The title stays outside the lazy stack: once unloaded it could no
            // longer report that it has scrolled away.
            VStack(alignment: .leading, spacing: HomeLayout.sectionSpacing) {
                AppTabRootTitleHeader(pageGapBelow: HomeLayout.sectionSpacing + 8)
                PageSectionStack(spacing: HomeLayout.sectionSpacing) {
                    if mode.browsingProviders.isEmpty {
                        emptyPage
                    } else {
                        AggregateFeaturedRow(slots: slots, resetKey: providerKey)
                            .equatable()
                            .pageSection(kind: "home-featured", estimatedHeight: 380)
                            .pageHeaderTopPadding(8)
                        // One flat list, one view per section: platforms that expand into a
                        // changing number of rows make the lazy stack lose track of its rows.
                        ForEach(AggregateSection.cachedAll(in: model.homes, featured: featured,
                                                           version: model.sectionRevision)) { section in
                            AggregateSectionView(section: section)
                                .equatable()
                                .pageSection(kind: section.kind, estimatedHeight: 260)
                        }
                    }
                    PlayerClearanceSpacer()
                }
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Read the real scroll offset from the enclosing ScrollView
            // (iOS 18+). A sentinel minY inside the LazyVStack reported
            // transient positions while estimated heights settled: one
            // upward spike baked into the baseline left the cover wall at
            // opacity 0 forever after launch ("闪一下就消失"). Distance is
            // 0 at rest regardless of safe areas or the title lift.
            .onScrollGeometryChange(for: CGFloat.self, of: { geometry in
                max(0, geometry.contentOffset.y + geometry.contentInsets.top)
            }) { _, distance in
                // 20pt step, observed only by HomeBackdropLayer (never
                // rebuilds the page body above).
                let quantized = -(distance / 20).rounded() * 20
                if quantized != scrollBox.offset { scrollBox.offset = quantized }
            }
        }
        .environment(\.denseTrackRows, true)
        .background {
            // Cover wall across the top, aurora behind everything below
            // it. The aurora lives in this page's own background: behind
            // the iOS 26 TabView it was covered by the opaque tab pages.
            HomeBackdropLayer(model: model, scrollBox: scrollBox)
                .opacity(backdropShown ? 1 : 0)
                .onAppear {
                    withAnimation(.easeOut(duration: 0.9)) { backdropShown = true }
                }
        }
        .onAppear { DiagFlags.mark("推荐页 appear") }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
        .appTabRootNavigationTitle(String(localized: "推荐"))
        .task(id: "\(likedKey)|visible:\(tabVisible)") {
            guard tabVisible else { return }
            for home in model.homes {
                if Task.isCancelled { return }
                await home.loadSuggestions(force: false)
            }
        }
        .onChange(of: mode.browsingProviders) { _ in model.sync() }
        .panelRefresh(key: "aggregate-home:\(providerKey)") { force in
            if force { model.unfreezeAmbientCoversForRefresh() }
            await model.load(force: force)
            if force { await mode.refresh(force: true) }
        }
    }

    private var emptyPage: some View {
        Text("无内容")
            .foregroundStyle(.secondary)
            .frame(maxWidth: .infinity, minHeight: 360)
    }
}

/// 「专属精选推荐」: one row of tall cards across all platforms.
private struct AggregateFeaturedRow: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.slots == rhs.slots && lhs.resetKey == rhs.resetKey
    }

    private let slots: [AggregateFeatureSlot]
    private let resetKey: String
    private var phoneLayout = PhonePageLayout()

    /// Before the first platform's page exists, the row is all placeholders.
    init(slots: [AggregateFeatureSlot], resetKey: String) {
        self.slots = slots.isEmpty ? (0..<5).map { .placeholder(id: "initial\($0)") } : slots
        self.resetKey = resetKey
    }

    var body: some View {
        VStack(alignment: .leading, spacing: Theme.Spacing.control) {
            Text("专属精选推荐")
                .font(Theme.Typography.sectionTitle.bold())
                .accessibilityAddTraits(.isHeader)
                .padding(.horizontal, phoneLayout.contentInset)
            LoopingFeaturedScroll(slots: slots, inset: phoneLayout.contentInset)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("aggregateFeaturedRow")
    }
}

/// 「专属精选推荐」横滑无缝循环：卡片序列复制三份，从中间一份起步，
/// 滑出中间区间就无感跳回等价位置——尾接头、头接尾，不回弹不重播。
private struct LoopingFeaturedScroll: View {
    let slots: [AggregateFeatureSlot]
    let inset: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @State private var position = ScrollPosition()
    @State private var centered = false
    @State private var entered = false
    /// Scroll bookkeeping lives outside @State: writing state on every
    /// geometry change rebuilt the whole home page twenty times a
    /// second (the auto-scroll tick), saturating the main thread until
    /// taps stopped landing — on every tab, since this tab stays
    /// mounted. The box never invalidates the view.
    @State private var scroll = ScrollBox()

    @MainActor private final class ScrollBox {
        var offset: CGFloat = 0
        var lastTouch = Date.distantPast
        var touching = false
        var visible = false
        var readyAt: Date?
    }

    private var pitch: CGFloat { FeaturedCard.width + Theme.Spacing.control }
    private var sequenceWidth: CGFloat { pitch * CGFloat(max(slots.count, 1)) }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            LazyHStack(spacing: Theme.Spacing.control) {
                ForEach(0..<3, id: \.self) { copy in
                    ForEach(Array(slots.enumerated()), id: \.element.id) { index, slot in
                        card(slot, animated: copy == 1 && index == 0)
                            .id("\(copy)-\(slot.id)")
                            // Launch entrance: cards fly in from the
                            // lower right, staggered, spring-settled.
                            .offset(x: entered ? 0 : 90, y: entered ? 0 : 46)
                            .opacity(entered ? 1 : 0)
                            .animation(.spring(response: 0.62, dampingFraction: 0.82)
                                .delay(Double(min(index, 4)) * 0.07), value: entered)
                    }
                }
            }
            .padding(.horizontal, inset)
            .frame(height: FeaturedCard.height)
            .scrollTargetLayout()
        }
        .scrollPosition($position)
        .compatScrollClipDisabled()
        .onAppear {
            scroll.visible = true
            guard !centered else { return }
            centered = true
            scroll.offset = sequenceWidth
            position.scrollTo(x: sequenceWidth)
            entered = true
        }
        .onDisappear { scroll.visible = false }
        .onScrollPhaseChange { _, phase in
            scroll.touching = phase != .idle
            if scroll.touching { scroll.lastTouch = Date() }
        }
        .task {
            // Slow auto-scroll, looping seamlessly; a touch pauses it
            // and it resumes after 3 s without interaction. Each tick
            // animates the scroll position linearly over the whole
            // interval, so the compositor moves it at display rate —
            // the old unanimated 4pt jump every 450ms read as ~2fps.
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(1000))
                guard centered, entered, scroll.visible, scenePhase == .active,
                      slots.count >= 3, slots.allSatisfy({ $0.feature != nil }),
                      !scroll.touching,
                      Date().timeIntervalSince(scroll.lastTouch) > 3 else { continue }
                // Let the data-arrival wave (covers, colours, wall)
                // settle before adding motion on top of it.
                if scroll.readyAt == nil { scroll.readyAt = Date() }
                guard Date().timeIntervalSince(scroll.readyAt ?? .distantPast) > 4 else { continue }
                withAnimation(.linear(duration: 1.0)) {
                    position.scrollTo(x: scroll.offset + 9)
                }
            }
        }
        .onChange(of: slots.count) { _, _ in
            position.scrollTo(x: sequenceWidth)
        }
        .onScrollGeometryChange(for: CGFloat.self) { geometry in
            geometry.contentOffset.x
        } action: { _, newOffset in
            scroll.offset = newOffset
            // Recenter by exactly one sequence: the visible cards are
            // identical, so the jump is invisible. Idle only — doing it
            // inside the geometry callback mid-fling feeds back into
            // itself, and with too few cards it ping-pongs.
            guard slots.count >= 3, !scroll.touching else { return }
            var jump = Transaction()
            jump.disablesAnimations = true
            if newOffset < sequenceWidth * 0.5 {
                withTransaction(jump) { position.scrollTo(x: newOffset + sequenceWidth) }
            } else if newOffset > sequenceWidth * 1.5 {
                withTransaction(jump) { position.scrollTo(x: newOffset - sequenceWidth) }
            }
        }
    }

    @ViewBuilder
    private func card(_ slot: AggregateFeatureSlot, animated: Bool = false) -> some View {
        if let feature = slot.feature {
            AggregateFeatureCard(feature: feature, animated: animated).equatable()
        } else {
            RoundedRectangle(cornerRadius: Theme.Radius.cover, style: .continuous)
                .fill(.quaternary.opacity(0.5))
                .overlay {
                    Image(systemName: "music.note")
                        .font(.system(size: 28))
                        .foregroundStyle(.secondary)
                }
                .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("正在加载推荐卡片")
        }
    }
}

private struct AggregateFeatureCard: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.feature == rhs.feature && lhs.animated == rhs.animated }

    let feature: AggregateFeature
    var animated = false
    @Environment(\.openDestination) private var openDestination
    @State private var isHovering = false
    @State private var hoverExit: Task<Void, Never>?
    private let player = PlayerService.shared

    init(feature: AggregateFeature, animated: Bool = false) {
        self.feature = feature
        self.animated = animated
    }

    var body: some View {
        Button(action: open) {
            FeaturedCard(provider: feature.provider, coverURL: feature.coverURL, headline: feature.headline,
                         caption: feature.caption, detail: feature.detail, hidesMark: isHovering,
                         animated: animated) // 动态封面同时只播 1 个（首批大卡）
                #if os(macOS)
                // Inside the label, so the button scales with its card.
                .overlay(alignment: .topTrailing) { playButton }
                #endif
        }
        // FeaturedCard already carries its own shared cached shadow.
        .buttonStyle(InteractiveCardStyle(showShadow: false))
        #if os(iOS)
        // On iOS a button inside another's label may lose its taps.
        .overlay(alignment: .topTrailing) { playButton }
        #endif
        .scrollAwareHover(perform: hover)
        .onDisappear {
            hoverExit?.cancel()
            isHovering = false
        }
        .contextMenu { Button("播放", systemImage: "play.fill", action: play) }
        .accessibilityAction(named: "播放", play)
    }

    @ViewBuilder
    private var playButton: some View {
        ZStack {
            if isHovering {
                FeaturedCardPlayButton(provider: feature.provider, visible: true, action: play)
                    .transition(.opacity.combined(with: .scale(scale: 0.7)))
            }
        }
        .animation(AppAnimation.spring, value: isHovering)
    }

    private func hover(_ hovering: Bool) {
        hoverExit?.cancel()
        #if os(iOS)
        // Pencil hovering ends as the tip touches down; the button must outlive
        // that tap instead of letting it fall through to the card.
        if !hovering {
            hoverExit = Task {
                try? await Task.sleep(nanoseconds: 400_000_000)
                if !Task.isCancelled { isHovering = false }
            }
            return
        }
        #endif
        isHovering = hovering
    }

    private func open() {
        if case .open(let destination) = feature.action { openDestination(destination) } else { play() }
    }

    private func play() {
        switch feature.action {
        case .fm(let provider): player.startFM(provider: provider)
        case .qqScene: player.startFM(provider: .qq, qqScene: .guessYouLike)
        case .qishuiScene: player.playQishuiScene(.defaultRecommendation)
        case .open:
            if !feature.tracks.isEmpty {
                player.play(tracks: feature.tracks, source: .none)
            } else if let id = feature.playlistID {
                player.play(context: .playlist(id: id, name: feature.headline))
            }
        }
    }
}

/// One section of one platform, as data.
private struct AggregateSection: Identifiable, Equatable {
    enum Content: Equatable {
        // Shallow: deep [Track] comparison (pluginData dictionaries)
        // on every publish was part of the arrival-wave freeze.
        static func == (lhs: Content, rhs: Content) -> Bool {
            switch (lhs, rhs) {
            case (.failure(let a, let b), .failure(let c, let d)): return a == c && b == d
            case (.loading(let a), .loading(let b)): return a == b
            case (.songs(let a, let t, _), .songs(let b, let u, _)):
                return t == u && a.count == b.count && a.first?.id == b.first?.id && a.last?.id == b.last?.id
            case (.scenes(let a, let x), .scenes(let b, let y)):
                return x == y && a.count == b.count && a.first?.id == b.first?.id
            case (.playlists(let a, let s, let x), .playlists(let b, let t, let y)):
                return s == t && x == y && a.count == b.count && a.first?.id == b.first?.id && a.last?.id == b.last?.id
            case (.albums(let a, let x), .albums(let b, let y)):
                return x == y && a.count == b.count && a.first?.id == b.first?.id && a.last?.id == b.last?.id
            case (.artists(let a), .artists(let b)):
                return a.count == b.count && a.first?.id == b.first?.id && a.last?.id == b.last?.id
            default: return false
            }
        }

        case failure(title: String, message: String)
        case loading(title: String)
        case songs([Track], title: String, page: AggregatePage)
        case scenes([QishuiListeningScene], isLoading: Bool)
        case playlists([PlaylistSummary], slot: HomeDiscoverySlot, longCards: Bool = false)
        case albums([AlbumSummary], longCards: Bool = false)
        case artists([ArtistSummary])
    }

    let id: String
    let home: AggregateProviderHome
    let content: Content

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.home === rhs.home && lhs.content == rhs.content
    }

    /// 一排专辑、一排歌曲交替往下；推荐歌手提前，不再沉底；靠后的
    /// 专辑/歌单排换成长卡片（QQ 音乐专属乐流式竖长大卡）。
    /// `featured` playlists already have a card in the first row.
    @MainActor
    static func all(in homes: [AggregateProviderHome], featured: Set<Int>) -> [AggregateSection] {
        let sections = homes.flatMap { modules(of: $0, featured: featured) }
            .filter { !$0.mentionsDataUsage }
        func pick(_ match: (Content) -> Bool) -> [AggregateSection] {
            sections.filter { match($0.content) }
        }
        var albums = pick { if case .albums = $0 { true } else { false } }
        var songs = pick { if case .songs = $0 { true } else { false } }
        var playlists = pick { if case .playlists = $0 { true } else { false } }
        var artists = pick { if case .artists = $0 { true } else { false } }
        let rest = pick {
            switch $0 {
            case .scenes, .failure, .loading: true
            default: false
            }
        }
        // Later album/playlist rows become long cards.
        albums = albums.enumerated().map { index, section in
            guard index >= 1, case .albums(let items, _) = section.content else { return section }
            return AggregateSection(id: section.id, home: section.home,
                                    content: .albums(items, longCards: true))
        }
        playlists = playlists.enumerated().map { index, section in
            guard index >= 1, case .playlists(let items, let slot, _) = section.content else { return section }
            return AggregateSection(id: section.id, home: section.home,
                                    content: .playlists(items, slot: slot, longCards: true))
        }
        var ordered: [AggregateSection] = []
        let scenes = rest.filter { if case .scenes = $0.content { true } else { false } }
        // 专辑 → 歌曲 → 歌手 → 歌单 → 歌曲 → 专辑 → 歌曲 → 歌单 …
        // 听歌模式整块下移：排在两轮内容之后。加载中其它分区还没到
        // 时它也沉在现有内容末尾，不顶到专属精选正下方。
        //
        // build 215 (`0b97af0`) 把 removeFirst() 换成下标时留下了死循环：
        // 条件含 `ri < artists.count`，而 `ri` 只在 `round == 0` 自增。
        // 只要有 2 个及以上平台的推荐歌手上架（artists.count >= 2），
        // 第一轮后 `ri` 永远停在 1，`while` 在主线程永不退出（不分配内存、
        // 不返回、不触发 measure 日志），触摸/心跳彻底卡死——真机日志里
        // 四段 build 218 均在 18~32s 平台陆续上架后死于这里。
        // 改为上界固定的 for 循环（轮数 <= 专辑/歌曲/歌单最大数量 + 1），
        // 结构上不可能死循环；首位歌手只放一次，其余歌手从剩余数组接续，
        // 不再重复输出 `artists[0]` 造成 ForEach 同 id 冲突。
        let maxRounds = max(albums.count, max(songs.count, playlists.count)) + 1
        var ai = 0, si = 0, pi = 0
        var appendedLeadArtist = false
        for _ in 0..<maxRounds {
            if ai >= albums.count && si >= songs.count && pi >= playlists.count { break }
            if ai < albums.count { ordered.append(albums[ai]); ai += 1 }
            if si < songs.count { ordered.append(songs[si]); si += 1 }
            if !appendedLeadArtist, !artists.isEmpty {
                ordered.append(artists[0])
                appendedLeadArtist = true
            }
            if pi < playlists.count { ordered.append(playlists[pi]); pi += 1 }
            if si < songs.count { ordered.append(songs[si]); si += 1 }
        }
        if !appendedLeadArtist, !artists.isEmpty { ordered.append(artists[0]) }
        ordered.insert(contentsOf: scenes, at: min(8, ordered.count))
        let artistsRemainderStart = appendedLeadArtist && !artists.isEmpty ? 1 : 0
        if artists.count > artistsRemainderStart {
            ordered.append(contentsOf: artists[artistsRemainderStart...])
        }
        ordered += rest.filter { if case .scenes = $0.content { false } else { true } }
        // 防御性去重：同 id 的 section 只保留第一次出现的位置，保证 ForEach id 唯一。
        var seenSectionIDs = Set<String>()
        return ordered.filter { seenSectionIDs.insert($0.id).inserted }
    }

    /// Sections of one kind are equally tall.
    var kind: String {
        switch content {
        case .failure: return "home-failure"
        case .loading, .songs: return "home-songs"
        case .scenes: return "home-scenes"
        case .playlists: return "home-playlists"
        case .albums: return "home-albums"
        case .artists: return "home-artists"
        }
    }

    /// 「播放所需流量」一类文案不进推荐页。
    var mentionsDataUsage: Bool {
        switch content {
        case .songs(_, let title, _), .loading(let title), .failure(let title, _):
            title.contains("流量")
        case .playlists, .albums, .artists, .scenes:
            false
        }
    }

    private var group: Int {
        switch content {
        case .scenes: return 0
        case .failure, .loading, .songs: return 1
        case .playlists: return 2
        case .albums: return 3
        case .artists: return 4
        }
    }

    @MainActor
    private static func modules(of home: AggregateProviderHome, featured: Set<Int>) -> [AggregateSection] {
        let discovery = home.discovery
        let songSlots = Set(home.songSlots)
        let shelves = Dictionary(home.playlistShelves(excluding: featured).map { ($0.slot, $0.playlists) },
                                 uniquingKeysWith: { first, _ in first })
        var result: [AggregateSection] = []
        // Daily songs live in their featured card; only a failure needs a row here.
        if home.daily.isEmpty, !home.isLoadingDaily, let error = home.dailyError {
            result.append(.init(id: "daily:\(home.id)", home: home,
                                content: .failure(title: home.dailyTitle, message: error)))
        }
        for module in home.provider.homeModules {
            let content: Content?
            switch module {
            case .similar:
                let tracks = home.suggestions.likedTracks
                content = tracks.isEmpty ? nil : .songs(tracks, title: String(localized: "根据你喜爱的歌曲推荐"),
                                                        page: .liked(home.provider))
            case .scenes:
                content = .scenes(home.scenes, isLoading: home.isLoadingScenes)
            case .albums:
                content = home.albums.isEmpty ? nil : .albums(home.albums)
            case .artists:
                content = home.artists.isEmpty ? nil : .artists(home.artists)
            case .discovery(let slot) where home.provider.showsSongRows(slot):
                if !songSlots.contains(slot) {
                    content = nil
                } else if case .songs(let tracks) = discovery.contents[slot], !tracks.isEmpty {
                    content = .songs(tracks, title: home.provider.homeTitle(for: slot), page: .discovery(home.provider, slot))
                } else {
                    content = discovery.loadingSlots.contains(slot) && discovery.isLoading ? .loading(title: home.provider.homeTitle(for: slot)) : nil
                }
            case .discovery(let slot):
                content = shelves[slot].map { .playlists($0, slot: slot) }
            }
            if let content { result.append(.init(id: "\(module.id):\(home.id)", home: home, content: content)) }
        }
        if !discovery.failedSlots.isEmpty, !discovery.isLoading, discovery.contents.isEmpty {
            result.append(.init(id: "failed:\(home.id)", home: home,
                                content: .failure(title: String(localized: "推荐"),
                                                  message: String(localized: "推荐加载失败，请重试"))))
        }
        return result
    }
}

@MainActor
private enum AggregateSectionCache {
    static var version = -1
    static var featured: Set<Int> = []
    static var homeIDs: [String] = []
    static var sections: [AggregateSection] = []
}

private extension AggregateSection {
    /// Memoized ordered list. `AggregateHomeView` also observes
    /// `AggregateMode` (library/loading publishes), which used to recompute
    /// all shelves' set intersections on every publish even when no home
    /// content changed.
    @MainActor static func cachedAll(in homes: [AggregateProviderHome], featured: Set<Int>,
                                     version: Int) -> [AggregateSection] {
        let ids = homes.map(\.id)
        if AggregateSectionCache.version == version, AggregateSectionCache.featured == featured,
           AggregateSectionCache.homeIDs == ids {
            return AggregateSectionCache.sections
        }
        DiagFlags.note("home:sections-build")
        let built = DiagFlags.measure("home sections rebuild") { all(in: homes, featured: featured) }
        DiagFlags.note("home:sections-done", trail: false)
        AggregateSectionCache.version = version
        AggregateSectionCache.featured = featured
        AggregateSectionCache.homeIDs = ids
        AggregateSectionCache.sections = built
        return built
    }
}

private struct AggregateSectionView: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.section == rhs.section }

    let section: AggregateSection
    @Environment(\.openDestination) private var openDestination

    private var home: AggregateProviderHome { section.home }
    private var provider: MusicProvider { home.provider }

    var body: some View {
        // The container keeps every section exactly one row of the lazy stack.
        VStack(alignment: .leading, spacing: 0) {
            switch section.content {
            case .scenes(let scenes, let isLoading): sceneShelf(scenes, isLoading: isLoading)
            case .failure(let title, let message): failure(title, message: message)
            case .loading(let title): loading(title)
            case .songs(let tracks, let title, let page): songs(tracks, title: title, page: page)
            case .playlists(let playlists, let slot, let longCards):
                if longCards { longCardShelf(playlists: playlists, slot: slot) }
                else { playlistShelf(playlists, slot: slot) }
            case .albums(let albums, let longCards):
                if longCards { longCardShelf(albums: albums) }
                else { albumShelf(albums) }
            case .artists(let artists): artistShelf(artists)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func sceneShelf(_ scenes: [QishuiListeningScene], isLoading: Bool) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "听歌模式"))
            QishuiScenesModule(scenes: scenes, isLoading: isLoading)
        }
    }

    private func playlistShelf(_ playlists: [PlaylistSummary], slot: HomeDiscoverySlot) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: provider.homeTitle(for: slot)) {
                openDestination(.aggregate(.discovery(provider, slot)))
            }
            HomeCoverShelf(items: playlists, cardWidth: HomeLayout.coverSize) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    PlaylistCoverCard(playlist: playlist,
                                      subtitle: slot == .radios ? playlist.copywriter ?? playlist.creator?.nickname : nil,
                                      size: HomeLayout.coverSize, cornerRadius: HomeLayout.coverCornerRadius)
                }
                .buttonStyle(.interactiveCard)
            }
        }
    }

    private func albumShelf(_ albums: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "新碟上架")) {
                openDestination(.aggregate(.albums(provider)))
            }
            HomeCoverShelf(items: albums, cardWidth: HomeLayout.coverSize) { album in
                NavigationLink(value: Destination.album(album.id)) {
                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name,
                                  subtitle: album.artistName, size: HomeLayout.coverSize,
                                  cornerRadius: HomeLayout.coverCornerRadius, reservesTitleSpace: true)
                }
                .buttonStyle(.interactiveCard)
            }
        }
    }


    /// 竖长大卡（QQ 音乐专属乐流式）：两列，封面在上、标题/副标题在下，
    /// 右下角播放钮，整卡可点进详情。
    private func longCardShelf(playlists: [PlaylistSummary], slot: HomeDiscoverySlot) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: provider.homeTitle(for: slot)) {
                openDestination(.aggregate(.discovery(provider, slot)))
            }
            // Plain rows, not LazyVGrid: a lazy grid inside the page's
            // LazyVStack mis-measures its height and the next section
            // overlaps the cards （录屏错位重叠）.
            VStack(spacing: Theme.Spacing.control) {
                ForEach(Array(stride(from: 0, to: min(4, playlists.count), by: 2)), id: \.self) { row in
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        ForEach(Array(playlists[row..<min(row + 2, playlists.count)])) { playlist in
                    NavigationLink(value: Destination.playlist(playlist.id)) {
                        HomeLongCard(coverURL: playlist.coverURL?.resizedImageURL(384),
                                     title: playlist.name,
                                     subtitle: playlist.copywriter ?? playlist.creator?.nickname
                                         ?? (playlist.trackCount > 0 ? "\(playlist.trackCount) 首" : nil))
                    }
                        .buttonStyle(.interactiveCard)
                        }
                        if row + 1 >= playlists.count { Color.clear.frame(maxWidth: .infinity) }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func longCardShelf(albums: [AlbumSummary]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "新碟上架")) {
                openDestination(.aggregate(.albums(provider)))
            }
            VStack(spacing: Theme.Spacing.control) {
                ForEach(Array(stride(from: 0, to: min(4, albums.count), by: 2)), id: \.self) { row in
                    HStack(alignment: .top, spacing: Theme.Spacing.control) {
                        ForEach(Array(albums[row..<min(row + 2, albums.count)])) { album in
                    NavigationLink(value: Destination.album(album.id)) {
                        HomeLongCard(coverURL: album.picUrl?.resizedImageURL(384),
                                     title: album.name, subtitle: album.artistName)
                    }
                        .buttonStyle(.interactiveCard)
                        }
                        if row + 1 >= albums.count { Color.clear.frame(maxWidth: .infinity) }
                    }
                }
            }
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }

    private func artistShelf(_ artists: [ArtistSummary]) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.headerSpacing) {
            AggregateSectionHeader(provider: provider, title: String(localized: "推荐歌手")) {
                openDestination(.aggregate(.artists(provider)))
            }
            ProfileDetailCoverShelf(itemCount: artists.count, resetKey: artists.first?.id,
                                    artistCards: true) { visibleCount in
                ForEach(artists.prefix(visibleCount)) { artist in
                    NavigationLink(value: Destination.artist(artist.id)) {
                        ProfileDetailArtistCardBody(artist: artist)
                    }
                    .buttonStyle(.interactiveCard)
                }
            }
            .compatScrollClipDisabled()
        }
    }

    private func songs(_ tracks: [Track], title: String, page: AggregatePage) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title) { openDestination(.aggregate(page)) }
            MusicTrackPanel(tracks: tracks, scrollsHorizontally: true,
                            horizontalRowLimit: 3, horizontalInset: Theme.Layout.trackListInset,
                            showsHorizontalPanel: false, showsRowSeparators: false)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    private func loading(_ title: String) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title)
            MusicLibraryLoadingView(rowsPerColumn: 3, scrollsHorizontally: true, showsHorizontalPanel: false,
                                    horizontalInset: Theme.Layout.trackListInset)
        }
    }

    private func failure(_ title: String, message: String) -> some View {
        VStack(alignment: .leading, spacing: HomeLayout.songHeaderSpacing) {
            AggregateSectionHeader(provider: provider, title: title)
            HStack(spacing: Theme.Spacing.control) {
                Text(message).foregroundStyle(.secondary).lineLimit(2)
                Button("重试") { Task { await home.load(force: true) } }
            }
            .font(Theme.Typography.secondary)
            .frame(maxWidth: .infinity, minHeight: 64)
            .padding(.horizontal, Theme.Layout.contentInset)
        }
    }
}

/// One long recommendation card: tall cover, title and subtitle below,
/// play glyph on the cover's corner.
struct HomeLongCard: View {
    let coverURL: URL?
    let title: String
    let subtitle: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            // Fixed 0.92 cover box via GeometryReader: the loaded image's
            // intrinsic aspect never pushes a card out of its 2-column slot.
            Color.clear
                .aspectRatio(0.92, contentMode: .fit)
                .overlay {
                    GeometryReader { geometry in
                        CachedAsyncImage(url: coverURL)
                            .frame(width: geometry.size.width, height: geometry.size.height)
                            .clipped()
                    }
                }
                .clipped()
                .overlay(alignment: .bottomTrailing) {
                    Image(systemName: "play.circle.fill")
                        .font(.system(size: 30))
                        .foregroundStyle(.white.opacity(0.92))
                        .shadow(color: .black.opacity(0.35), radius: 6, y: 2)
                        .padding(10)
                }
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)
                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 12.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, minHeight: 52, alignment: .topLeading)
            .padding(12)
        }
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
        .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
    }
}

/// The platform's mark before the usual section header.
struct AggregateSectionHeader: View {
    let provider: MusicProvider
    let title: String
    var action: (() -> Void)?

    var body: some View {
        HStack(spacing: Theme.Spacing.small) {
            PlatformMark(provider: provider, size: 24)
            SectionHeader(title: LocalizedStringKey(title), action: action)
        }
        .frame(maxWidth: .infinity, minHeight: HomeLayout.songHeaderHeight, alignment: .leading)
        .padding(.horizontal, Theme.Layout.contentInset)
        .aboveHorizontalScroller()
    }
}

enum AggregatePage: Hashable {
    case daily(MusicProvider), liked(MusicProvider)
    case discovery(MusicProvider, HomeDiscoverySlot)
    case albums(MusicProvider), artists(MusicProvider)

    var provider: MusicProvider {
        switch self {
        case .daily(let provider), .liked(let provider), .discovery(let provider, _),
             .albums(let provider), .artists(let provider): return provider
        }
    }

    var title: String {
        switch self {
        case .daily(let provider): return AggregateProviderHome.dailyTitle(of: provider)
        case .liked: return String(localized: "根据你喜爱的歌曲推荐")
        case .discovery(let provider, let slot): return provider.homeTitle(for: slot)
        case .albums: return String(localized: "新碟上架")
        case .artists: return String(localized: "推荐歌手")
        }
    }
}

/// The full content of one section of the aggregated home page: songs as a
/// playlist page, anything else as a grid.
struct AggregatePageView: View {
    let page: AggregatePage
    @ObservedObject private var model = AggregateHomeModel.shared

    private var home: AggregateProviderHome? { model.home(of: page.provider) }

    private var songs: [Track]? {
        switch page {
        case .daily: return home?.daily ?? []
        case .liked: return home?.suggestions.likedTracks ?? []
        case .discovery(let provider, let slot):
            guard provider.showsSongRows(slot) else { return nil }
            if case .songs(let tracks) = home?.discovery.contents[slot] { return tracks }
            return []
        case .albums, .artists: return nil
        }
    }

    var body: some View {
        Group {
            if let songs {
                AggregateSongsPage(page: page, home: home, tracks: songs)
            } else {
                grid
            }
        }
        .panelRefresh(key: "aggregate-page:\(page):\(home?.id ?? "")") { force in
            model.sync()
            await home?.load(force: force)
        }
    }

    private var grid: some View {
        ScenePreservingScrollView {
            VStack(alignment: .leading, spacing: Theme.Spacing.component) {
                HStack(spacing: Theme.Spacing.control) {
                    PlatformMark(provider: page.provider, size: 32)
                    Text(page.title).font(Theme.Typography.detailTitle).lineLimit(1)
                }
                CardGrid { cards }
                PlayerClearanceSpacer()
            }
            .padding(.horizontal, Theme.Layout.contentInset)
            .padding(.top, Theme.Layout.contentInset)
        }
        .navigationTitle(page.title)
    }

    @ViewBuilder
    private var cards: some View {
        switch page {
        case .albums:
            ForEach(home?.albums ?? []) { album in
                NavigationLink(value: Destination.album(album.id)) {
                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name, subtitle: album.artistName)
                }
                .buttonStyle(.cardPress)
            }
        case .artists:
            ForEach(home?.artists ?? []) { artist in
                NavigationLink(value: Destination.artist(artist.id)) { ProfileDetailArtistCardBody(artist: artist) }
                    .buttonStyle(.cardPress)
            }
        case .discovery(_, let slot):
            ForEach(home?.playlists(in: slot) ?? []) { playlist in
                NavigationLink(value: Destination.playlist(playlist.id)) {
                    PlaylistCoverCard(playlist: playlist, subtitle: playlist.copywriter ?? playlist.creator?.nickname)
                }
                .buttonStyle(.cardPress)
            }
        case .daily, .liked:
            EmptyView()
        }
    }
}

/// A recommended song list, laid out exactly like a playlist.
private struct AggregateSongsPage: View {
    let page: AggregatePage
    let home: AggregateProviderHome?
    let tracks: [Track]
    @State private var filter = ""
    @State private var sort: MusicLibrarySort = .original
    @State private var searchFocused = false
    private let player = PlayerService.shared

    init(page: AggregatePage, home: AggregateProviderHome?, tracks: [Track]) {
        self.page = page
        self.home = home
        self.tracks = tracks
    }

    private var isDaily: Bool { if case .daily = page { return true } else { return false } }

    private var isLoading: Bool {
        guard tracks.isEmpty, let home else { return false }
        switch page {
        case .daily: return home.isLoadingDaily
        case .liked: return home.suggestions.isLoading
        default: return home.discovery.isLoading
        }
    }

    private var error: String? {
        switch page {
        case .daily: return home?.dailyError
        case .liked: return home?.suggestions.likedError
        case .discovery(_, let slot):
            return home?.discovery.failedSlots.contains(slot) == true ? String(localized: "推荐加载失败，请重试") : nil
        case .albums, .artists: return nil
        }
    }

    var body: some View {
        let displayed = sort.tracks(tracks, matching: filter)
        SongCollectionSplitPage {
            if isLoading {
                MusicLibraryHeaderSkeleton(showsSaveButton: false)
            } else {
                header(displayed)
            }
        } content: {
            if isLoading {
                MusicLibraryLoadingView()
            } else if tracks.isEmpty, let error {
                ErrorStateView(message: error) { Task { await home?.load(force: true) } }
                    .frame(minHeight: 300)
            } else if tracks.isEmpty {
                EmptyStateView(icon: "music.note.list", title: "暂无推荐歌曲").frame(minHeight: 300)
            } else if displayed.isEmpty {
                EmptyStateView(icon: "magnifyingglass", title: "没有匹配的歌曲",
                               subtitle: "试试其他歌名、歌手或专辑")
                    .frame(minHeight: 180)
            } else {
                MusicTrackPanel(
                    tracks: displayed,
                    showsLikeButton: true,
                    recommendationContext: isDaily && page.provider.supports(.recommendationFeedback) ? .daily : nil,
                    onRecommendationReduced: { home?.replaceDaily($0, with: $1) }
                )
            }
        }
        .loadingCrossfade(isLoading)
        .phoneCoverFlow(title: page.title, tracks: tracks, isLoading: isLoading && error == nil, cover: nil, source: .none, context: nil)
        .modifier(DetailArtworkBackground(artworkURL: tracks.first?.album.picUrl))
        .musicLibraryNavigationTitle(page.title, enabled: true)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        .scrollDismissesKeyboard(.interactively)
        #endif
    }

    private func header(_ displayed: [Track]) -> some View {
        PlaylistHeader(
            artworkURL: tracks.first?.album.picUrl,
            title: page.title,
            subtitle: page.provider.name,
            avatarURL: nil,
            metadataText: [String(localized: "\(tracks.count) 首歌曲"), isDaily ? page.provider.descriptor.dailySongsRefreshNote : nil]
                .compactMap { $0 }.joined(separator: " · "),
            filter: $filter, searchFocused: $searchFocused,
            searchPlaceholder: String(localized: "在推荐中搜索")
        ) {
            PlaylistPrimaryActions(
                isSaved: false, canSave: false, canPlay: !displayed.isEmpty, isSaving: false,
                onToggleSaved: {},
                onPlayAll: { player.play(tracks: displayed, source: .none) },
                showsSaveButton: false
            ) {
                Menu {
                    Menu {
                        Picker("排序方式", selection: $sort) {
                            ForEach(MusicLibrarySort.allCases, id: \.self) { order in
                                Text(LocalizedStringKey(order.rawValue)).tag(order)
                            }
                        }
                        .pickerStyle(.inline)
                        .labelsHidden()
                    } label: { Label("排序方式", systemImage: "arrow.up.arrow.down") }
                    DownloadCollectionButton(tracks: tracks, owner: "aggregate:\(page):\(SidebarResources.dailyPeriod())",
                                             name: page.title, enabled: !tracks.isEmpty, menuPresentation: true)
                } label: { PlaylistMoreLabel() }
                .accessibilityLabel("更多操作")
            }
        }
    }
}
