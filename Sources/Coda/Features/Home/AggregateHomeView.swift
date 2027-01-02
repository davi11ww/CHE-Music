import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#endif

/// Page background is now ONLY the CA aurora. The cover wall sits in the
/// content flow above 「专属精选推荐」 so it never overlaps featured cards,
/// never rides ScrollView.background parallax and never gets clipped into
/// a slanted sliver.
private struct HomeBackdropLayer: View {
    @ObservedObject var model: AggregateHomeModel

    var body: some View {
        AuroraBackdropView(coverURLs: model.ambientCoverURLs, module: "推荐")
    }
}

/// Recommendations of every enabled platform on one page.
struct AggregateHomeView: View {
    private var phoneLayout = PhonePageLayout()
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabRootActive) private var tabRootActive
    @ObservedObject private var mode = AggregateMode.shared
    @StateObject private var model = AggregateHomeModel.shared
    @ObservedObject private var accounts = MusicAccountManager.shared
    @State private var tabVisible = true
    @AppStorage("diag.fpsOverlay") private var fpsOverlayEnabled = false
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
                    // build 230：不再只看 browsingProviders——缓存 home 会在
                    // 插件/账号恢复前先摆出上一轮卡片，model.homes 为空才是真无内容。
                    if model.homes.isEmpty {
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
                .contentCrossfade(on: model.homes.isEmpty)
            }
            .pageHeaderTopPadding(phoneLayout.contentInset - 8)
            .appTabRootTitleLift(pageTopPadding: phoneLayout.contentInset - 8)
            .padding(.bottom, phoneLayout.contentInset - 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            // Build 227 feedback: the cover wall is NO LONGER a separate
            // hard-edged 230pt block between the title and 「专属精选推荐」.
            // It is a feathered backdrop fused BEHIND the top of the page
            // (title + featured row), in normal scroll-content coordinates:
            // - .background is laid out behind the content, never participates
            //   in the content flow, never overlaps hit-testing of the
            //   featured scroll view;
            // - HomeCoverWall itself is fully non-interactive
            //   (.allowsHitTesting(false) + ConveyorTrackView
            //   isUserInteractionEnabled = false) so featured horizontal pans
            //   and taps pass straight through;
            // - no scroll-offset parallax / drawingGroup / entrance animation
            //   on the wall, so scrolling cannot re-trigger or double-offset
            //   the conveyor (build 224 ghosting regression stays fixed).
            .background(alignment: .top) {
                if !model.homes.isEmpty {
                    HomeCoverWall(coverURLs: model.ambientCoverURLs)
                        .frame(maxWidth: .infinity)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
            }

        }
        .environment(\.denseTrackRows, true)
        .background {
            HomeBackdropLayer(model: model)
                .opacity(backdropShown ? 1 : 0)
                .onAppear {
                    withAnimation(.easeOut(duration: 0.9)) { backdropShown = true }
                }
        }
        .overlay(alignment: .topTrailing) {
            #if os(iOS)
            if fpsOverlayEnabled {
                FPSOverlayView(scene: "推荐首页", active: tabVisible && scenePhase == .active && tabRootActive)
                    .padding(.top, 104)
                    .padding(.trailing, 10)
            }
            #endif
        }
        .onAppear {
            DiagFlags.mark("推荐页 appear")
            DiagFlags.mark("home.cold.view.appear homes=\(model.homes.count) cacheLoaded=\(HomeFeatureCache.isLoaded) finished=\(model.cachePreloadFinished)")
            model.sync()
        }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
        .appTabRootNavigationTitle(String(localized: "推荐"))
        .task(id: "\(likedKey)|visible:\(tabVisible)|root:\(tabRootActive)|active:\(scenePhase == .active)") {
            guard tabVisible, tabRootActive, scenePhase == .active else { return }
            for home in model.homes {
                if Task.isCancelled { return }
                await home.loadSuggestions(force: false)
            }
        }
        .onChange(of: mode.browsingProviders) { _ in model.sync() }
        // 插件注册后 order 先于账号/浏览集合就绪：此时也要 sync 一次，
        // 让磁盘缓存 home 在登录资料刷新完成前就能上屏。
        .onChange(of: mode.order) { _ in model.sync() }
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

/// 「专属精选推荐」横滑无缝循环（#5 帧率 + #12 匀速连续）：
/// - iOS 用原生 `UIScrollView` + `CADisplayLink` 匀速积分 `contentOffset`（线速度恒定 20pt/s），
///   渲染由滚动图层合成，不触发 SwiftUI body 重算、不用 `LazyHStack` 重建、不反复解码封面。
/// - 只读 UIKit 真实触摸标志 `isTracking / isDragging / isDecelerating` 判断手指让位：
///   程序性 `setContentOffset` 绝不会把这些标志置真，彻底消灭旧版 `onScrollPhaseChange`
///   把每秒一次的程序性滚动误判为“用户正在触摸”导致「滑 1 秒 → 停 3 秒」的根因。
/// - 移除 3 秒冷却、4 秒 readyAt 延迟、回卷跳变阈值区；手指松手且惯性结束即无缝恢复匀速。
/// - 三份完全同构副本，偏移始终收在 `[sequenceWidth, 2*sequenceWidth)`，回卷映射到像素完全相同的位置。
private struct LoopingFeaturedScroll: View {
    let slots: [AggregateFeatureSlot]
    let inset: CGFloat
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.tabRootActive) private var tabRootActive
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openDestination) private var openDestination
    @State private var tabVisible = true
    @State private var appeared = false
    @ObservedObject private var capture = ScreenCaptureMonitor.shared
    #if os(iOS)
    @ObservedObject private var featureZoom = HomeFeatureZoomCoordinator.shared
    #endif

    private var activeNow: Bool {
        #if os(iOS)
        // Keep ticking through the pop hand-off so the lifted proxy can track
        // a manual scroll; tick() skips auto-advance while a session is alive.
        appeared && tabVisible && tabRootActive && scenePhase == .active && !featureZoom.isOpening
        #else
        appeared && tabVisible && scenePhase == .active
        #endif
    }

    var body: some View {
        Group {
            #if os(iOS)
            LoopingFeaturedCarousel(
                slots: slots,
                inset: inset,
                active: activeNow,
                captureActive: capture.isCaptured,
                cardContent: { slot, animated in
                    AnyView(
                        card(slot, animated: animated)
                            .environment(\.openDestination, openDestination)
                            .environment(\.colorScheme, colorScheme)
                            .environment(\.tabVisibility, tabVisibility)
                            .frame(width: FeaturedCard.width, height: FeaturedCard.height)
                    )
                }
            )
            .frame(height: FeaturedCard.height + 12)
            .padding(.vertical, 6)
            #else
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: Theme.Spacing.control) {
                    ForEach(Array(slots.prefix(12).enumerated()), id: \.element.id) { _, slot in
                        card(slot, animated: false)
                    }
                }
                .padding(.horizontal, inset)
            }
            .frame(height: FeaturedCard.height)
            #endif
        }
        .onAppear {
            appeared = true
            tabVisible = tabVisibility?.isVisible.value ?? true
        }
        .onDisappear { appeared = false }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { tabVisible = $0 }
        // Structured `.task` (not detached) so hiding the tab, covering the
        // page with Now Playing, or backgrounding cancels the cover prefetch.
        // It restarts on return and skips everything already in ImageCache.
        .task(id: "\(slots.compactMap { $0.feature?.coverURL?.absoluteString }.joined(separator: "|"))|\(appeared)|\(tabVisible)|\(tabRootActive)|\(scenePhase == .active)") {
            guard appeared, tabVisible, tabRootActive, scenePhase == .active else { return }
            await preloadCovers()
        }
    }

    /// Pre-decode upcoming cover images into ImageCache memory before they enter
    /// the viewport so card bodies never decode images mid-scroll. Runs only
    /// while the card row is actually visible in the foreground.
    private func preloadCovers() async {
        // 去重 + 上限 12（首屏约 2 张 + 循环邻近几张足够）：旧版 18 张
        // 4 并发与可见卡片、封面墙、极光共抢 ImageCache 的 4 个解码名额，
        // 首屏封面反而排在屏外预取后面。首批 4 张（可见区）全速，
        // 其余 2 并发 + 60ms 错峰，不堵首屏解码与数据加载。
        var seen = Set<String>()
        let urls = Array(slots.compactMap { $0.feature?.coverURL }
            .filter { seen.insert($0.absoluteString).inserted }
            .prefix(12))
        guard !urls.isEmpty else { return }
        var index = 0
        while index < urls.count {
            if Task.isCancelled { return }
            let batchSize = index == 0 ? 4 : 2
            let batch = Array(urls[index..<min(index + batchSize, urls.count)])
            index += batch.count
            await withTaskGroup(of: Void.self) { group in
                for url in batch where ImageCache.shared.cachedImage(for: url) == nil {
                    group.addTask { _ = await ImageCache.shared.image(for: url, priority: .urgent) }
                }
            }
            if index < urls.count {
                try? await Task.sleep(for: .milliseconds(60))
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

#if os(iOS)
private struct LoopingFeaturedCarousel: UIViewRepresentable {
    let slots: [AggregateFeatureSlot]
    let inset: CGFloat
    let active: Bool
    let captureActive: Bool
    let cardContent: (AggregateFeatureSlot, Bool) -> AnyView

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> CarouselContainerView {
        let view = CarouselContainerView()
        view.scrollView.showsHorizontalScrollIndicator = false
        view.scrollView.showsVerticalScrollIndicator = false
        view.scrollView.bounces = true
        view.scrollView.alwaysBounceHorizontal = true
        view.scrollView.delaysContentTouches = false
        view.scrollView.clipsToBounds = true
        view.scrollView.contentInsetAdjustmentBehavior = .never
        context.coordinator.attach(to: view)
        return view
    }

    func updateUIView(_ view: CarouselContainerView, context: Context) {
        let shown = slots.isEmpty ? (0..<5).map { AggregateFeatureSlot.placeholder(id: "initial\($0)") } : Array(slots.prefix(12))
        context.coordinator.update(
            slots: shown,
            inset: inset,
            active: active,
            captureActive: captureActive,
            cardContent: cardContent,
            parentController: view.codaParentViewController
        )
    }

    static func dismantleUIView(_ view: CarouselContainerView, coordinator: Coordinator) {
        coordinator.tearDown()
    }

    final class CarouselContainerView: UIView {
        let scrollView = UIScrollView(frame: .zero)
        override init(frame: CGRect) {
            super.init(frame: frame)
            clipsToBounds = true
            addSubview(scrollView)
        }
        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }
        var onWindowOrBoundsChange: (@MainActor () -> Void)?
        override func layoutSubviews() {
            super.layoutSubviews()
            if scrollView.frame != bounds { scrollView.frame = bounds }
            onWindowOrBoundsChange?()
        }
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window == nil { isHidden = false } // stays composited when reattached, tick gates on window != nil
            onWindowOrBoundsChange?()
        }
    }

    @MainActor
    final class Coordinator: NSObject {
        private weak var container: CarouselContainerView?
        private weak var parentVC: UIViewController?
        private var controllers: [UIHostingController<AnyView>] = []
        private var displayLink: CADisplayLink?
        private var lastTimestamp: CFTimeInterval = 0
        private var slotCountInControllers = -1
        private var didCenterInitial = false
        private var currentSequenceWidth: CGFloat = 0
        private var activeNow = false
        private var captureActiveNow = false
        private var allReady = false
        private var lastSlotContentKey = ""
        /// 每槽位上次渲染的内容签名：平台逐个到达时只重绘变化槽位的
        /// 三份副本，不再整排 36 个 hosting controller 一起换 rootView
        /// （每次换 root 都触发卡片 body + 封面任务重建，堵首屏帧）。
        private var lastTileKeys: [String] = []
        private var lastInset: CGFloat = -1
        private var lastLoggedCapture: Bool?
        private var fadePlayed = false
        private var enteredIndices: Set<Int> = []
        private var didLogInteractive = false

        /// Constant linear speed (points per second): fast enough to read clearly,
        /// slow enough to look editorial; continuous 30s+ with zero stops.
        private let velocity: CGFloat = 20

        func attach(to view: CarouselContainerView) {
            container = view
            view.onWindowOrBoundsChange = { [weak self] in self?.refreshDisplayLinkState() }
            let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
            let maxFPS = Float(min(120, UIScreen.main.maximumFramesPerSecond))
            link.preferredFrameRateRange = CAFrameRateRange(minimum: Float(min(60, maxFPS)), maximum: maxFPS, preferred: maxFPS)
            link.isPaused = true
            link.add(to: .main, forMode: .common)
            displayLink = link
            refreshDisplayLinkState()
        }

        /// The display link must exist only while the carousel can actually
        /// move: visible tab, foreground, ready cards, in a window, not under
        /// screen capture. Pausing it (`isPaused = true`) removes the 120 Hz
        /// wakeups completely — it is NOT an empty tick returning early.
        private var shouldTick: Bool {
            guard let container else { return false }
            return activeNow && allReady && !captureActiveNow
                && container.window != nil && container.bounds.width > 0 && currentSequenceWidth > 0
        }

        private func refreshDisplayLinkState() {
            guard let link = displayLink else { return }
            if shouldTick {
                if link.isPaused {
                    lastTimestamp = CACurrentMediaTime()
                    link.isPaused = false
                }
            } else if !link.isPaused {
                link.isPaused = true
            }
        }

        func update(slots: [AggregateFeatureSlot], inset: CGFloat, active: Bool, captureActive: Bool,
                    cardContent: @escaping (AggregateFeatureSlot, Bool) -> AnyView,
                    parentController: UIViewController?) {
            guard let container else { return }
            activeNow = active
            captureActiveNow = captureActive
            parentVC = parentVC ?? parentController
            container.backgroundColor = .clear

            let n = max(slots.count, 1)
            let perSequence = max(n, 6) // at least 6 tiles per sequence so sequenceWidth >> viewport width
            let pitch = FeaturedCard.width + Theme.Spacing.control
            let sequenceWidth = CGFloat(perSequence) * pitch
            currentSequenceWidth = sequenceWidth
            let realCount = slots.filter { $0.feature != nil }.count
            allReady = realCount >= 3
            if !didLogInteractive, realCount > 0, container.window != nil {
                didLogInteractive = true
                DiagFlags.mark("home.cold.row.interactive real=\(realCount) total=\(slots.count)")
            }

            // Only rebuild hosting controllers when tile count changes.
            if slotCountInControllers != perSequence * 3 {
                tearDownControllers()
                enteredIndices = []
                lastTileKeys = []
                lastSlotContentKey = ""
                slotCountInControllers = perSequence * 3
                didCenterInitial = false
                guard let parent = parentVC ?? container.codaParentViewController else { return }
                parentVC = parent
                for _ in 0..<(perSequence * 3) {
                    let hc = UIHostingController<AnyView>(rootView: AnyView(EmptyView()))
                    hc.view.backgroundColor = .clear
                    hc.view.autoresizingMask = []
                    parent.addChild(hc)
                    container.scrollView.addSubview(hc.view)
                    hc.didMove(toParent: parent)
                    controllers.append(hc)
                }
            }

            // Re-render SwiftUI card roots ONLY for tiles whose signature
            // changed, never on CADisplayLink ticks or contentOffset
            // changes. 冷启动平台逐个到达时，旧版任一卡变化就整排
            // 3×perSequence 个 rootView 全换；现在只换变化槽位的三份副本。
            let tileKeys = (0..<perSequence).map { i -> String in
                guard !slots.isEmpty else { return "empty" }
                let slot = slots[i % slots.count]
                if let f = slot.feature { return "\(slot.id)#\(f.coverURL?.absoluteString ?? "")#\(f.headline)" }
                return "\(slot.id)#placeholder"
            }
            let contentKey = tileKeys.joined(separator: "|") + "|\(String(describing: slotCountInControllers))"
            if contentKey != lastSlotContentKey {
                lastSlotContentKey = contentKey
                let changedTiles = (0..<perSequence).filter {
                    !lastTileKeys.indices.contains($0) || lastTileKeys[$0] != tileKeys[$0]
                }
                lastTileKeys = tileKeys
                for copy in 0..<3 {
                    for i in changedTiles {
                        let index = copy * perSequence + i
                        guard controllers.indices.contains(index), !slots.isEmpty else { continue }
                        let slot = slots[i % slots.count]
                        let animated = (copy == 1 && i == 0) // at most one animated cover on screen
                        controllers[index].rootView = cardContent(slot, animated)
                    }
                }
                // Cards fly in from the right, staggered by position,
                // the first time each slot turns real. All three loop
                // copies animate identically so the wrap stays seamless.
                let fresh = (0..<perSequence).filter { i in
                    !slots.isEmpty && slots[i % slots.count].feature != nil
                        && !enteredIndices.contains(i)
                }
                if !fresh.isEmpty {
                    enteredIndices.formUnion(fresh)
                    for i in fresh {
                        for copy in 0..<3 {
                            let index = copy * perSequence + i
                            guard controllers.indices.contains(index) else { continue }
                            let view = controllers[index].view!
                            view.alpha = 0
                            view.transform = CGAffineTransform(translationX: 72, y: 0)
                            // 错峰封顶：旧版第 12 张延迟 0.77s 才开始入场，
                            // 缓存卡明明已就绪也显得「加载慢」。最多错 4 档。
                            UIView.animate(withDuration: 0.45,
                                           delay: Double(min(i, 4)) * 0.05,
                                           usingSpringWithDamping: 0.82,
                                           initialSpringVelocity: 0.4,
                                           options: [.allowUserInteraction, .beginFromCurrentState]) {
                                view.alpha = 1
                                view.transform = .identity
                            }
                        }
                    }
                }
            }

            // Fixed frames: 3 identical copies of perSequence slots at uniform pitch.
            let totalWidth = inset * 2 + sequenceWidth * 3
            let height = FeaturedCard.height
            container.scrollView.contentSize = CGSize(width: totalWidth, height: height)
            for copy in 0..<3 {
                for i in 0..<perSequence {
                    let index = copy * perSequence + i
                    guard controllers.indices.contains(index) else { continue }
                    let frame = CGRect(
                        x: inset + CGFloat(copy) * sequenceWidth + CGFloat(i) * pitch,
                        y: 0,
                        width: FeaturedCard.width,
                        height: height
                    )
                    let view = controllers[index].view!
                    if view.frame != frame { view.frame = frame }
                }
            }
            lastInset = inset

            if !didCenterInitial, totalWidth > container.bounds.width, sequenceWidth > 0 {
                didCenterInitial = true
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                container.scrollView.setContentOffset(CGPoint(x: sequenceWidth, y: 0), animated: false)
                CATransaction.commit()
            }

            if lastLoggedCapture != captureActive {
                lastLoggedCapture = captureActive
                ScreenCaptureMonitor.shared.noteApplied("精选自动滑动", captureActive
                    ? "已暂停 CADisplayLink 匀速积分（保留手动横滑）"
                    : "匀速自动积分运行中 speed=\(Int(velocity))pt/s，无冷却/无误判触摸")
            }
            lastTimestamp = CACurrentMediaTime()
            refreshDisplayLinkState()
        }

        @objc private func tick(_ link: CADisplayLink) {
            guard shouldTick else {
                if !link.isPaused { link.isPaused = true }
                return
            }
            let now = CACurrentMediaTime()
            let dt = min(max(now - lastTimestamp, 0), 0.05)
            lastTimestamp = now
            guard let container else { return }
            // A transition session is a post-pop hand-off window: keep the
            // proxy overlay glued to the live tile during any manual scroll,
            // but do not auto-advance the carousel until the 0.6s hand-off ends.
            if HomeFeatureZoomCoordinator.shared.hasActiveSession {
                HomeFeatureZoomCoordinator.shared.carouselScrolled()
                return
            }
            let scrollView = container.scrollView
            // UIKit touch flags are true ONLY for real finger touch / momentum —
            // never for programmatic setContentOffset. Touch yields instantly.
            guard !scrollView.isTracking, !scrollView.isDragging, !scrollView.isDecelerating else { return }
            guard !ScreenCaptureMonitor.shared.isCaptured else {
                captureActiveNow = true
                link.isPaused = true
                return
            }

            let sw = currentSequenceWidth
            var nextX = scrollView.contentOffset.x + velocity * CGFloat(dt)
            while nextX >= 2 * sw { nextX -= sw }
            while nextX < sw { nextX += sw }
            guard abs(nextX - scrollView.contentOffset.x) > 0.0005 else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            scrollView.setContentOffset(CGPoint(x: nextX, y: 0), animated: false)
            CATransaction.commit()
            _ = fadePlayed
        }

        private func tearDownControllers() {
            for hc in controllers {
                hc.willMove(toParent: nil)
                hc.view.removeFromSuperview()
                hc.removeFromParent()
            }
            controllers.removeAll()
        }

        func tearDown() {
            displayLink?.invalidate()
            displayLink = nil
            container?.onWindowOrBoundsChange = nil
            tearDownControllers()
            container = nil
        }
    }
}

private extension UIView {
    var codaParentViewController: UIViewController? {
        var responder: UIResponder? = self.next
        while let current = responder {
            if let vc = current as? UIViewController { return vc }
            responder = current.next
        }
        return nil
    }
}
#endif

private struct AggregateFeatureCard: View, Equatable {
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.feature == rhs.feature && lhs.animated == rhs.animated }

    let feature: AggregateFeature
    var animated = false
    @Environment(\.openDestination) private var openDestination
    @State private var isHovering = false
    @State private var hoverExit: Task<Void, Never>?
    #if os(iOS)
    @State private var frameReporter = HomeFeatureCardFrameReporter()
    #endif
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
        .background {
            HomeFeatureCardAnchor(reporter: frameReporter)
                .allowsHitTesting(false)
        }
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
        if case .open(let destination) = feature.action {
            #if os(iOS)
            if beginSharedElementOpen(destination) { return }
            #endif
            openDestination(destination)
        } else {
            play()
        }
    }

    #if os(iOS)
    /// Lifts a snapshot proxy of this carousel tile into the home navigation
    /// graph and lets the system zoom transition expand it into the page.
    /// Returns true when the coordinator owns this tap (including an already
    /// active transition, which swallows duplicate taps).
    private func beginSharedElementOpen(_ destination: Destination) -> Bool {
        guard #available(iOS 18.0, *), UIDevice.current.userInterfaceIdiom == .phone else { return false }
        let zoom = HomeFeatureZoomCoordinator.shared
        // Only a tap that is still waiting for its proxy may be coalesced.
        // A post-pop hand-off session left over from the previous page must
        // never swallow a new card tap.
        guard !zoom.isOpening else { return true }
        guard let anchor = frameReporter.view, anchor.window != nil,
              let host = frameReporter.hostingCardView(),
              let frame = frameReporter.windowFrame(),
              frame.width > 1, frame.height > 1 else { return false }
        if case .album(let albumID) = destination {
            AlbumTransitionSeedStore.shared.register(albumID: albumID, artworkURL: feature.coverURL)
        }
        let snapshot = host.snapshotView(afterScreenUpdates: false)
        let open = openDestination
        let started = zoom.begin(feature: feature, destination: destination, frame: frame,
                                 animated: animated, hiddenView: host, snapshotView: snapshot) {
            open(destination)
        }
        return started
    }
    #endif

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
                                  cornerRadius: HomeLayout.coverCornerRadius, reservesTitleSpace: true,
                                  albumZoomID: album.id)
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
                    CoverCardBody(coverURL: album.picUrl?.resizedImageURL(384), title: album.name,
                                  subtitle: album.artistName, albumZoomID: album.id)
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
