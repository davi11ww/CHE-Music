import Combine
import Foundation
import QuartzCore
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Only CDNs whose image size pipeline we know accept these size rewrites.
private func isSizeSafeCoverHost(_ url: URL) -> Bool {
    guard let host = url.host?.lowercased() else { return false }
    return host.contains("music.126.net") || host.contains("netease")
        || host.contains("qpic.cn") || host.contains("gtimg.cn")
        || host.contains("kugou.com")
        || host.contains("douyinpic.com") || host.contains("byteimg.com")
}

private func normalizedWallPoolURL(_ raw: String) -> URL? {
    guard let original = URL(string: raw) else { return nil }
    if isSizeSafeCoverHost(original) { return original.absoluteString.resizedImageURL(256) ?? original }
    return original
}

/// Ordered candidate URLs for a pool entry: try the crisp 256 tier FIRST
/// (a single request succeeds instead of serially queueing 160 then 256),
/// falling back to 160 only if 256 genuinely fails. Unknown hosts go direct.
private func wallTileLoadURLs(for poolURL: URL) -> [URL] {
    var result: [URL] = []
    var seen = Set<String>()
    func push(_ candidate: URL?) {
        guard let candidate, seen.insert(candidate.absoluteString).inserted else { return }
        result.append(candidate)
    }
    push(poolURL)
    if isSizeSafeCoverHost(poolURL), let small = poolURL.absoluteString.resizedImageURL(160) {
        push(small)
    }
    return result
}

extension AggregateHomeModel {
    /// 极光与封面墙用的封面集：视图只读模型存好的快照（O(1)），主线程不逐次扫描。
    var ambientCoverURLs: [URL] { ambientCoverSnapshot }

    /// 数据到达后防抖 200ms 重算封面池。凑满足够唯一封面后冻结，不再每 600ms 重算。
    func scheduleAmbientCoverRebuild() {
        guard !ambientCoverFrozen else { return }
        ambientCoverRebuild?.cancel()
        ambientCoverRebuild = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled, let self else { return }
            self.rebuildAmbientCoverPool()
        }
    }

    /// Append-only pool: existing entries keep their positions, newly arriving
    /// covers only join the tail. Pool target raised to 96 so a 5×12 wall gets
    /// unique covers per slot; never permanently freezes a thin 28-cover pool.
    func rebuildAmbientCoverPool() {
        if ambientCoverFrozen, ambientCoverSnapshot.count >= 72 { return }
        ambientCoverRebuilds += 1
        var seen = Set<String>()
        var fresh: [URL] = []
        func addString(_ raw: String?) {
            guard let raw, !raw.isEmpty, fresh.count < 140 else { return }
            let normalized = normalizedWallPoolURL(raw)
            guard let normalized, seen.insert(normalized.absoluteString).inserted else { return }
            fresh.append(normalized)
        }
        func addURL(_ url: URL?) {
            if let url { addString(url.absoluteString) }
        }

        for slot in featureSlots { addURL(slot.feature?.coverURL) }
        for home in homes {
            for track in home.daily.prefix(16) { addString(track.album.picUrl) }
            for track in home.suggestions.likedTracks.prefix(16) { addString(track.album.picUrl) }
            for playlist in home.featuredPlaylists.prefix(24) { addString(playlist.coverURL) }
            for radar in home.radars.prefix(16) { addString(radar.coverURL) }
            for album in home.albums.prefix(24) { addString(album.picUrl) }
            let keys = home.discovery.contents.keys.sorted { "\($0.rawValue)" < "\($1.rawValue)" }
            for key in keys {
                guard let content = home.discovery.contents[key] else { continue }
                switch content {
                case .playlists(let playlists):
                    for playlist in playlists.prefix(12) { addString(playlist.coverURL) }
                case .songs(let tracks):
                    for track in tracks.prefix(10) { addString(track.album.picUrl) }
                }
            }
            for playlist in AggregateMode.shared.playlists(of: home.provider).prefix(24) {
                addString(playlist.coverURL)
            }
        }

        var pool: [URL] = []
        var inPool = Set<String>()
        for url in lastAmbientCoverURLs where inPool.insert(url.absoluteString).inserted {
            pool.append(url)
        }
        for url in fresh {
            if pool.count >= 96 { break }
            if inPool.insert(url.absoluteString).inserted { pool.append(url) }
        }
        if pool.count < 24 {
            for raw in UserDefaults.standard.stringArray(forKey: Self.ambientCoverCacheKey) ?? [] {
                guard let url = URL(string: raw), !inPool.contains(url.absoluteString) else { continue }
                inPool.insert(url.absoluteString)
                pool.append(url)
                if pool.count >= 72 { break }
            }
        }
        lastAmbientCoverURLs = pool
        if pool != ambientCoverSnapshot { ambientCoverSnapshot = pool }
        // Freeze only once enough covers exist to fill 5×12 slots without repetition
        // (72 unique >= 60 slots), or after a stable small-library rebuild streak.
        if !ambientCoverFrozen, pool.count >= 72 || (pool.count >= 12 && ambientCoverRebuilds >= 6) {
            ambientCoverFrozen = true
            RunLog.info(.performance, "环境封面集就绪 数量=\(pool.count) 轮次=\(ambientCoverRebuilds)")
        }
    }

    private static let ambientCoverCacheKey = "ambientCoverURLsCache"
}

// MARK: - Core Animation timing helper (exact phase-preserving speed changes)

private enum CALayerSpeedControl {
    /// Changes a layer's speed without jumping its local time:
    /// localTime = (parentTime - beginTime) * speed + timeOffset is invariant
    /// across the change. Works for pause (0), slow-motion and full-speed (1).
    static func setSpeed(_ newSpeed: Float, on layer: CALayer) {
        guard abs(Double(layer.speed) - Double(newSpeed)) > 0.0001 else { return }
        let now = CACurrentMediaTime()
        let localTime = layer.convertTime(now, from: nil)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        if newSpeed == 0 {
            layer.speed = 0
            layer.timeOffset = localTime
            layer.beginTime = 0
        } else {
            layer.timeOffset = 0
            layer.speed = newSpeed
            layer.beginTime = now - localTime / Double(newSpeed)
        }
        CATransaction.commit()
    }
}

// MARK: - #10 Aurora (soft, overlapping CA layers; persistent static floor, freeze not hide)

struct AuroraBackdropView: View {
    let coverURLs: [URL]
    var vivid = false
    /// 诊断标签：推荐 / 新发现 / 精选 / 探索 / 音乐库。
    var module: String = "背景"

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.tabRootActive) private var tabRootActive
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var colors: [PlatformColor] = AuroraBackdropView.platformFallbackColors
    @State private var tabVisible = true
    @ObservedObject private var capture = ScreenCaptureMonitor.shared

    private var base: Color { Theme.LikedMusic.background(colorScheme) }
    private var isDark: Bool { colorScheme == .dark }
    /// 只由「当前 tab 可见 + scenePhase 活跃」决定是否流动。页面被播放页盖住、
    /// 切到后台或切走 tab 时只冻结 CA 动画（speed=0），绝不销毁/隐藏极光层；
    /// 返回或关闭播放页时由 SwiftUI 状态更新/窗口挂载回调自动恢复 speed。
    private var auroraActive: Bool { tabVisible && tabRootActive && scenePhase == .active }

    private func diag(_ message: String) {
        RunLog.info(.performance, "[极光诊断][模块:\(module)] \(message)")
    }

    private static let vividRGB: [(CGFloat, CGFloat, CGFloat)] = [
        (0.92, 0.30, 0.56), (0.98, 0.56, 0.20), (0.14, 0.72, 0.84), (0.56, 0.34, 0.92),
    ]
    private static let fallbackRGB: [(CGFloat, CGFloat, CGFloat)] = [
        (0.40, 0.26, 0.80), (0.14, 0.40, 0.86), (0.10, 0.64, 0.64), (0.78, 0.30, 0.58),
    ]

    private static var platformFallbackColors: [PlatformColor] {
        fallbackRGB.map { PlatformColor(red: $0.0, green: $0.1, blue: $0.2, alpha: 1) }
    }

    private static var platformVividColors: [PlatformColor] {
        vividRGB.map { PlatformColor(red: $0.0, green: $0.1, blue: $0.2, alpha: 1) }
    }

    var body: some View {
        ZStack {
            // 不透明底色兜底永远在最底层；它与 AuroraBackingView 的四层 CA 静态
            // 光团同时存在，任何状态下都不会出现全透明/纯黑背景。
            base
            AuroraPlatformRepresentable(
                module: module,
                colors: colors,
                isDark: isDark,
                vivid: vivid,
                active: auroraActive,
                captureActive: capture.isCaptured,
                reduceMotion: reduceMotion,
                context: "tabVisible=\(tabVisible) scene=\(scenePhase) lowPower=\(ProcessInfo.processInfo.isLowPowerModeEnabled) thermal=\(ProcessInfo.processInfo.thermalState.rawValue)"
            )
            .allowsHitTesting(false)
            // Same light readability veil as before: aurora stays clearly visible.
            base.opacity(isDark ? 0.16 : 0.28).allowsHitTesting(false)
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            // 不再用 appeared 做永久门控：fullScreenCover / TabView 切换可能只触发
            // onDisappear 而不补 onAppear，旧实现因此把极光永久挡在 active 之外。
            let visible = tabVisibility?.isVisible.value ?? tabVisible
            tabVisible = visible
            if vivid { colors = Self.platformVividColors }
            diag("SwiftUI出现 tabVisible=\(visible) scene=\(scenePhase) reduceMotion=\(reduceMotion) capture=\(capture.isCaptured)")
        }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            guard tabVisible != visible else { return }
            tabVisible = visible
            diag("tabVisibility=\(visible) scene=\(scenePhase) 动作=\(visible ? "恢复动效" : "冻结不隐藏")")
        }
        .onChange(of: auroraActive) { active in
            diag("SwiftUI要求 active=\(active) 动作=\(active ? "恢复流动" : "仅冻结speed=0不隐藏") tabVisible=\(tabVisible) scene=\(scenePhase) capture=\(capture.isCaptured)")
        }
        .task(id: "\(coverURLs.prefix(12).map(\.absoluteString).joined(separator: "|"))|\(vivid)|\(scenePhase == .active)") {
            guard scenePhase == .active else { return }
            if vivid {
                colors = Self.platformVividColors
                diag("取色 结果=固定鲜色 数量=\(colors.count)")
            } else {
                await loadCoverColors()
            }
        }
    }

    private func loadCoverColors() async {
        let picks = [0, 3, 6, 9].compactMap { coverURLs.indices.contains($0) ? coverURLs[$0] : nil }
        guard !picks.isEmpty else {
            colors = Self.platformFallbackColors
            diag("取色 结果=无封面候选 使用回退色 数量=4")
            return
        }
        var loaded: [PlatformColor] = []
        for url in picks {
            if Task.isCancelled {
                diag("取色 结果=任务取消 保留旧色 已取=\(loaded.count)/\(picks.count)")
                return
            }
            if let assets = await DetailArtworkProvider.shared.assets(for: url) {
                // Keep cover's natural hue (no extreme inverse-saturation math
                // that created harsh posterised patches). Gentle lift for glow.
                let lift: (CGFloat) -> CGFloat = { v in
                    let c = CGFloat(min(1, max(0, v)))
                    return c * 0.88 + 0.10
                }
                loaded.append(PlatformColor(red: lift(assets.red), green: lift(assets.green), blue: lift(assets.blue), alpha: 1))
            }
        }
        if Task.isCancelled {
            diag("取色 结果=任务取消 保留旧色 已取=\(loaded.count)/\(picks.count)")
            return
        }
        guard !loaded.isEmpty else {
            diag("取色 结果=全部失败 保留旧色 候选=\(picks.count)")
            return
        }
        let realCount = loaded.count
        while loaded.count < 4 {
            loaded.append(Self.platformFallbackColors[loaded.count])
        }
        colors = loaded
        diag("取色 结果=已就绪 有效封面=\(realCount)/\(picks.count) 总色=\(loaded.count)")
    }
}

private struct AuroraPlatformRepresentable: PlatformViewRepresentable {
    let module: String
    let colors: [PlatformColor]
    let isDark: Bool
    let vivid: Bool
    let active: Bool
    let captureActive: Bool
    let reduceMotion: Bool
    let context: String

    #if os(iOS)
    func makeUIView(context: Context) -> AuroraBackingView {
        let view = AuroraBackingView()
        view.configure(module: module)
        return view
    }
    func updateUIView(_ view: AuroraBackingView, context: Context) {
        view.apply(module: module, colors: colors, isDark: isDark, vivid: vivid, active: active,
                   captureActive: captureActive, reduceMotion: reduceMotion, context: self.context)
    }
    static func dismantleUIView(_ view: AuroraBackingView, coordinator: ()) {
        view.tearDownForRemoval()
    }
    #elseif os(macOS)
    func makeNSView(context: Context) -> AuroraBackingView {
        let view = AuroraBackingView()
        view.configure(module: module)
        return view
    }
    func updateNSView(_ view: AuroraBackingView, context: Context) {
        view.apply(module: module, colors: colors, isDark: isDark, vivid: vivid, active: active,
                   captureActive: captureActive, reduceMotion: reduceMotion, context: self.context)
    }
    static func dismantleNSView(_ view: AuroraBackingView, coordinator: ()) {
        view.tearDownForRemoval()
    }
    #endif
}

private final class AuroraBackingView: PlatformView {
    /// iOS `layer` is non-optional, macOS `layer` is optional; normalize once.
    private var backingLayer: CALayer? { layer }
    private let blobLayers: [CALayer] = (0..<4).map { _ in CALayer() }
    private var currentDiameter: CGFloat = 0
    private var currentColorKeys = ""
    private var currentModule = "背景"
    private var didLogInstall = false
    private var didLogFirstFrame = false
    private var lastLoggedBounds: CGSize = .zero
    private var lastAnimationSize: CGSize = .zero
    private var lastEffectiveActive: Bool?
    private var lastCaptureApplied: Bool?
    private var lastDegradeSignature = ""

    // 最近一次 SwiftUI 传入的期望状态。窗口挂载/布局/被系统隐藏后都以此自愈重装。
    private var desiredColors: [PlatformColor] = []
    private var desiredDark = false
    private var desiredVivid = false
    private var desiredActive = false
    private var desiredCapture = false
    private var desiredReduceMotion = false
    private var desiredContext = ""

    override init(frame: CGRect) {
        super.init(frame: frame)
        #if os(macOS)
        wantsLayer = true
        if layer == nil { layer = CALayer() }
        #elseif os(iOS)
        isUserInteractionEnabled = false
        backgroundColor = .clear
        #endif
        isHidden = false
        backingLayer?.isHidden = false
        backingLayer?.backgroundColor = nil
        if let rootLayer = backingLayer {
            rootLayer.masksToBounds = true
            for blob in blobLayers {
                blob.anchorPoint = CGPoint(x: 0.5, y: 0.5)
                blob.contentsGravity = .resize
                blob.masksToBounds = false
                rootLayer.addSublayer(blob)
            }
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    private func diag(_ message: String) {
        RunLog.info(.performance, "[极光诊断][模块:\(currentModule)] \(message)")
    }

    private func boundsText() -> String {
        "\(Int(bounds.width.rounded()))x\(Int(bounds.height.rounded()))"
    }

    private func hostStateText() -> String {
        let attached = window != nil ? "已挂载" : "未挂载"
        let hidden = isHidden ? "true" : "false"
        let layerHidden = (backingLayer?.isHidden ?? true) ? "true" : "false"
        let contents = blobLayers.filter { $0.contents != nil }.count
        let animated = blobLayers.filter {
            $0.animation(forKey: "aurora.orbit") != nil && $0.animation(forKey: "aurora.breathe") != nil
        }.count
        let speed = blobLayers.first?.speed ?? 0
        return "window=\(attached) bounds=\(boundsText()) alpha=\(String(format: "%.2f", alpha)) hidden=\(hidden) layerHidden=\(layerHidden) contents=\(contents)/4 anim=\(animated)/4 speed=\(String(format: "%.2f", speed))"
    }

    func configure(module: String) {
        let changed = currentModule != module
        currentModule = module
        guard !didLogInstall || changed else { return }
        didLogInstall = true
        diag("安装 宿主=AuroraBackingView 静态兜底=四层CA光团常驻 \(hostStateText())")
    }

    #if os(iOS)
    override func layoutSubviews() {
        super.layoutSubviews()
        updateLayoutFrames()
        handleLayoutChange()
    }
    override func didMoveToWindow() {
        super.didMoveToWindow()
        handleWindowChange()
    }
    #elseif os(macOS)
    override func layout() {
        super.layout()
        updateLayoutFrames()
        handleLayoutChange()
    }
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        handleWindowChange()
    }
    #endif

    private func handleLayoutChange() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        if abs(size.width - lastLoggedBounds.width) > 0.5 || abs(size.height - lastLoggedBounds.height) > 0.5 {
            lastLoggedBounds = size
            diag("宿主 bounds=\(boundsText()) window=\(window != nil ? "已挂载" : "未挂载") 要求active=\(desiredActive) 静态层=\(blobLayers.filter { $0.contents != nil }.count)/4")
        }
        guard !desiredColors.isEmpty else { return }
        reconcile(reason: "layout")
    }

    private func handleWindowChange() {
        if window != nil {
            diag("宿主挂载 window=已挂载 bounds=\(boundsText()) 要求active=\(desiredActive) 颜色已存=\(desiredColors.isEmpty ? "否" : "是")")
        } else {
            diag("宿主卸载 window=nil 动作=冻结speed=0并保留静态层(不隐藏) contents=\(blobLayers.filter { $0.contents != nil }.count)/4")
        }
        guard !desiredColors.isEmpty else { return }
        reconcile(reason: window != nil ? "window挂载" : "window卸载")
    }

    private func updateLayoutFrames() {
        let size = bounds.size
        guard size.width > 1, size.height > 1 else { return }
        // Large overlapping soft curtains (~1.45x screen max dimension) instead
        // of small 460pt islands that separated into 4 harsh colour patches.
        let diameter = max(size.width, size.height) * 1.45
        let centers: [(CGFloat, CGFloat)] = [(0.24, 0.26), (0.78, 0.28), (0.25, 0.75), (0.76, 0.74)]
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for (i, blob) in blobLayers.enumerated() {
            if abs(blob.frame.width - diameter) > 0.5 {
                blob.bounds = CGRect(x: 0, y: 0, width: diameter, height: diameter)
                let c = centers[i]
                blob.position = CGPoint(x: size.width * c.0, y: size.height * c.1)
            }
        }
        currentDiameter = diameter
        CATransaction.commit()
    }

    private static let textureCacheLock = NSLock()
    nonisolated(unsafe) private static var textureCache: [String: CGImage] = [:]

    fileprivate static func trimTextureCache() {
        textureCacheLock.lock()
        textureCache.removeAll(keepingCapacity: false)
        textureCacheLock.unlock()
    }

    /// Gaussian-like smooth radial falloff `(1 - r)^2.2` sampled at 24 stops:
    /// reaches alpha 0 at the outer edge with zero slope discontinuity — no
    /// hard circle rim, no colour banding, soft aurora blending.
    private static func blobTexture(color: PlatformColor) -> CGImage? {
        let key = String(describing: color.cgColor)
        textureCacheLock.lock()
        if let cached = textureCache[key] {
            textureCacheLock.unlock()
            return cached
        }
        textureCacheLock.unlock()

        let side = 256
        let space = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(data: nil, width: side, height: side, bitsPerComponent: 8, bytesPerRow: side * 4,
                                  space: space, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        var colors: [CGColor] = []
        var locations: [CGFloat] = []
        let stops = 24
        for i in 0..<stops {
            let r = CGFloat(i) / CGFloat(stops - 1)
            let alpha = pow(max(0, 1 - r), 2.2)
            colors.append(color.withAlphaComponent(alpha).cgColor)
            locations.append(r)
        }
        guard let gradient = CGGradient(colorsSpace: space, colors: colors as CFArray, locations: &locations) else { return nil }
        let center = CGPoint(x: CGFloat(side) / 2, y: CGFloat(side) / 2)
        ctx.drawRadialGradient(gradient, startCenter: center, startRadius: 0,
                               endCenter: center, endRadius: CGFloat(side) / 2, options: [])
        guard let image = ctx.makeImage() else { return nil }
        textureCacheLock.lock()
        if textureCache.count > 24 { textureCache.removeAll() }
        textureCache[key] = image
        textureCacheLock.unlock()
        return image
    }

    func apply(module: String, colors: [PlatformColor], isDark: Bool, vivid: Bool, active: Bool,
               captureActive: Bool, reduceMotion: Bool, context: String) {
        configure(module: module)
        guard !colors.isEmpty, layer != nil else { return }
        desiredColors = colors
        desiredDark = isDark
        desiredVivid = vivid
        desiredActive = active
        desiredCapture = captureActive
        desiredReduceMotion = reduceMotion
        desiredContext = context
        reconcile(reason: "apply")
    }

    private func reconcile(reason: String) {
        guard layer != nil, !desiredColors.isEmpty else { return }
        updateLayoutFrames()

        let opacity: Float = Float(desiredDark ? (desiredVivid ? 0.62 : 0.56) : (desiredVivid ? 0.46 : 0.40))
        let colorKey = desiredColors.map { c in
            c.cgColor.components?.map { String(format: "%.2f", $0) }.joined(separator: ",") ?? "0"
        }.joined(separator: "|") + "|\(opacity)"

        // 1) 配色/静态层：无论 active 与否都保持安装，且永不设置 hidden。
        //    内存警告只清静态纹理缓存，已挂载的 blob.contents 仍被 CALayer 持有；
        //    若 contents 意外为空则在这里立即重装，绝不留下全透明层。
        let missingContents = blobLayers.contains { $0.contents == nil }
        if colorKey != currentColorKeys || missingContents {
            let firstInstall = currentColorKeys.isEmpty
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            isHidden = false
            backingLayer?.isHidden = false
            for (i, blob) in blobLayers.enumerated() {
                let targetColor = desiredColors[i % desiredColors.count]
                blob.opacity = opacity
                if let image = Self.blobTexture(color: targetColor) {
                    if firstInstall || missingContents || blob.contents == nil {
                        blob.removeAnimation(forKey: "aurora.colorFade")
                        blob.contents = image
                    } else {
                        CATransaction.begin()
                        CATransaction.setDisableActions(false)
                        let fade = CATransition()
                        fade.type = .fade
                        fade.duration = 0.8
                        blob.add(fade, forKey: "aurora.colorFade")
                        blob.contents = image
                        CATransaction.commit()
                    }
                }
            }
            CATransaction.commit()
            currentColorKeys = colorKey
            diag("配色更新 色数=\(desiredColors.count) 不透明度=\(String(format: "%.2f", opacity)) contents=\(blobLayers.filter { $0.contents != nil }.count)/4")
        }

        // 2) 自愈：若宿主被系统/SwiftUI 意外隐藏，立即恢复可见并记日志。
        var healedHidden = false
        if isHidden { isHidden = false; healedHidden = true }
        if backingLayer?.isHidden == true { backingLayer?.isHidden = false; healedHidden = true }
        if healedHidden {
            diag("自愈重装 原因=宿主hidden意外为true 已恢复可见 \(hostStateText()) 来源=\(reason)")
        }

        let size = bounds.size
        guard size.width > 1, size.height > 1 else {
            // 还没有有效 bounds：保留静态层和期望状态，layoutSubviews 会再次唤醒。
            return
        }

        // 3) 常驻 CA 动效：缺失即补装（首次安装或从异常中自愈）；旋转/分屏导致
        //    bounds 变化时按新几何重装轨迹，避免旧轨迹把光团移出裁剪区。
        let sizeChanged = lastAnimationSize != .zero
            && (abs(size.width - lastAnimationSize.width) > 0.5 || abs(size.height - lastAnimationSize.height) > 0.5)
        if sizeChanged {
            for blob in blobLayers {
                blob.removeAnimation(forKey: "aurora.orbit")
                blob.removeAnimation(forKey: "aurora.breathe")
            }
        }
        if lastAnimationSize == .zero || sizeChanged {
            lastAnimationSize = size
        }
        let animatedBefore = blobLayers.filter {
            $0.animation(forKey: "aurora.orbit") != nil && $0.animation(forKey: "aurora.breathe") != nil
        }.count
        if animatedBefore < blobLayers.count {
            installMissingAnimations(size: size)
        }
        let animatedAfter = blobLayers.filter {
            $0.animation(forKey: "aurora.orbit") != nil && $0.animation(forKey: "aurora.breathe") != nil
        }.count
        if animatedAfter > animatedBefore {
            if !didLogFirstFrame {
                didLogFirstFrame = true
                diag("首帧 静态极光+CA动效已安装 \(hostStateText()) 动作=\(desiredActive && window != nil ? "将运行" : "冻结待可见")")
            } else {
                diag("自愈重装 原因=\(sizeChanged ? "尺寸变化重建CA轨迹" : "CA动画缺失") 补装=\(animatedAfter - animatedBefore) \(hostStateText()) 来源=\(reason)")
            }
        }

        // 4) 速度：只有可见且前台且当前 tab 才流动；暂停/降级一律 speed=0 或 0.2，
        //    绝不移除层、绝不设 hidden。CALayerSpeedControl 保留当前相位，恢复不跳。
        let effectiveActive = desiredActive && window != nil
        let degradeSignature: String
        let runningSpeed: Float
        let degradeAction: String
        if desiredReduceMotion && desiredCapture {
            degradeSignature = "ReduceMotion+录屏"
            runningSpeed = 0
            degradeAction = "CA静止speed=0(保留可见)"
        } else if desiredReduceMotion {
            degradeSignature = "ReduceMotion"
            runningSpeed = 0
            degradeAction = "CA静止speed=0(保留可见)"
        } else if desiredCapture {
            degradeSignature = "录屏"
            runningSpeed = 0.2
            degradeAction = "CA降速0.2(保留可见)"
        } else {
            degradeSignature = "无"
            runningSpeed = 1.0
            degradeAction = ""
        }
        let targetSpeed: Float = effectiveActive ? runningSpeed : 0
        for blob in blobLayers {
            CALayerSpeedControl.setSpeed(targetSpeed, on: blob)
        }

        if lastDegradeSignature != degradeSignature {
            let previous = lastDegradeSignature
            lastDegradeSignature = degradeSignature
            if degradeSignature != "无" {
                diag("降级进入 原因=\(degradeSignature) 动作=\(degradeAction) 当前=\(effectiveActive ? "生效" : "已冻结待恢复") \(hostStateText()) 低电量=\(ProcessInfo.processInfo.isLowPowerModeEnabled) 过热=\(ProcessInfo.processInfo.thermalState.rawValue)")
            } else if !previous.isEmpty {
                diag("降级退出 原因=\(previous) 恢复=\(effectiveActive ? "speed=1.0" : "保持冻结待可见") \(hostStateText())")
            }
        }

        if let previousActive = lastEffectiveActive, previousActive != effectiveActive {
            if effectiveActive {
                let action = desiredReduceMotion ? "静止speed=0" : (desiredCapture ? "降速0.2" : "流动1.0")
                diag("恢复 动作=\(action) \(hostStateText()) 来源=\(desiredContext)")
            } else {
                let why = !desiredActive ? "SwiftUI要求active=false(播放页打开/切走/后台)" : "window=nil"
                diag("暂停 原因=\(why) 动作=CA冻结speed=0(静态极光保留可见,绝不隐藏) \(hostStateText()) 来源=\(desiredContext)")
            }
        }
        lastEffectiveActive = effectiveActive

        if effectiveActive, lastCaptureApplied != desiredCapture {
            lastCaptureApplied = desiredCapture
            ScreenCaptureMonitor.shared.noteApplied("背景极光", desiredCapture
                ? "CA层平滑降速 speed=0.2（渲染服务器执行，主线程零每帧更新，极光保留）"
                : "CA层正常速度 speed=1.0")
        }
    }

    private func installMissingAnimations(size: CGSize) {
        let positions: [(CGFloat, CGFloat)] = [(0.24, 0.26), (0.78, 0.28), (0.25, 0.75), (0.76, 0.74)]
        for (i, blob) in blobLayers.enumerated() {
            let hasOrbit = blob.animation(forKey: "aurora.orbit") != nil
            let hasBreathe = blob.animation(forKey: "aurora.breathe") != nil
            guard !hasOrbit || !hasBreathe else { continue }
            let c = positions[i]
            let baseCenter = CGPoint(x: size.width * c.0, y: size.height * c.1)
            let ampX = size.width * (i.isMultiple(of: 2) ? 0.13 : -0.13)
            let ampY = size.height * 0.10
            var values: [NSValue] = []
            for k in 0...12 {
                let theta = CGFloat(k) / 12.0 * 2 * .pi
                let dx = cos(theta + CGFloat(i) * 0.7) * ampX
                let dy = sin(theta + CGFloat(i) * 1.1) * ampY
                values.append(platformPointValue(CGPoint(x: baseCenter.x + dx, y: baseCenter.y + dy)))
            }
            let orbit = CAKeyframeAnimation(keyPath: "position")
            orbit.values = values
            orbit.duration = CFTimeInterval(26 + i * 4)
            orbit.repeatCount = .infinity
            orbit.calculationMode = .linear
            orbit.isRemovedOnCompletion = false

            let breathe = CABasicAnimation(keyPath: "transform.scale")
            breathe.fromValue = 0.94
            breathe.toValue = 1.08
            breathe.autoreverses = true
            breathe.repeatCount = .infinity
            breathe.duration = CFTimeInterval(14 + i * 2)
            breathe.isRemovedOnCompletion = false

            CATransaction.begin()
            CATransaction.setDisableActions(true)
            blob.add(orbit, forKey: "aurora.orbit")
            blob.add(breathe, forKey: "aurora.breathe")
            CATransaction.commit()
        }
    }

    /// SwiftUI dismantle 时调用：只停止相位并清理动画，不把节点改成 hidden/透明，
    /// 避免切换器抓图或视图回收瞬间出现空白块。
    func tearDownForRemoval() {
        diag("移除 原因=SwiftUI dismantle 保留静态层contents=\(blobLayers.filter { $0.contents != nil }.count)/4")
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for blob in blobLayers {
            CALayerSpeedControl.setSpeed(0, on: blob)
            blob.removeAllAnimations()
        }
        backingLayer?.removeAllAnimations()
        CATransaction.commit()
        desiredActive = false
        lastEffectiveActive = false
        lastCaptureApplied = nil
    }

    private func platformPointValue(_ point: CGPoint) -> NSValue {
        #if os(iOS)
        return NSValue(cgPoint: point)
        #else
        return NSValue(point: point)
        #endif
    }
}

// MARK: - #2 / #9 Cover Wall: 5×12 row-major slots, stable URLs, UIKit CA conveyor

private enum CoverWallLoader {
    static func fetch(_ poolURL: URL) async -> PlatformImage? {
        // Try crisp poolURL (256) first; fall back to 160 only on genuine failure.
        // No artificial 8s cancel-and-requeue — that starved ImageCache permits and
        // abandoned slow-but-valid covers before they finished.
        for target in wallTileLoadURLs(for: poolURL) {
            if Task.isCancelled { return nil }
            if let cached = ImageCache.shared.cachedImage(for: target) { return cached }
            // 装饰性封面墙让位于首屏专属精选卡：同时候选时只填剩余名额。
            if let image = await ImageCache.shared.image(for: target, priority: .deferred) { return image }
        }
        return nil
    }
}

@MainActor
private final class CoverWallImageHub: ObservableObject {
    static let shared = CoverWallImageHub()
    static let rowCount = 5
    static let slotsPerRow = 12
    static let slotCount = rowCount * slotsPerRow // 60 slots
    private static let cacheKey = "ambientCoverURLsCache"
    /// Row-major order: fill row 0 left-to-right, then row 1, ... so first
    /// rendered covers appear as complete horizontal rows instead of a
    /// single vertical stripe with a sparse right side.
    static let fillOrder: [Int] = Array(0..<slotCount)
    private static let maxConcurrent = 4

    @Published private(set) var slots: [URL?] = Array(repeating: nil, count: CoverWallImageHub.slotCount)
    @Published private(set) var images: [String: PlatformImage] = [:]

    private var candidates: [URL] = []
    private var candidateSignature = ""
    private var failedUntil: [String: Date] = [:]
    private var failAttempts: [String: Int] = [:]
    private var inFlight = Set<String>()
    private var loadTasks: [String: Task<Void, Never>] = [:]
    private var loadTokens: [String: UUID] = [:]
    private var visible = false
    private var retryTask: Task<Void, Never>?
    private var successCount = 0
    private var failCount = 0
    private var lastLogAt = Date.distantPast

    var rows: [[URL?]] {
        (0..<Self.rowCount).map { row in
            let start = row * Self.slotsPerRow
            return Array(slots[start..<(start + Self.slotsPerRow)])
        }
    }

    func setVisible(_ value: Bool) {
        let changed = visible != value
        visible = value
        if value {
            enqueueMissing()
            startRetryLoopIfNeeded()
        } else {
            retryTask?.cancel()
            retryTask = nil
            // Hidden tab / background / capture: stop pending cover downloads
            // too, otherwise up to 4 image fetches/decodes keep running for a
            // wall nobody sees. Completed images and slots are kept; showing
            // again re-enqueues only the missing ones.
            cancelLoads()
        }
    }

    private func cancelLoads() {
        let tasks = Array(loadTasks.values)
        loadTasks.removeAll()
        loadTokens.removeAll()
        inFlight.removeAll()
        for task in tasks { task.cancel() }
    }

    /// Memory warning relief: drop only decoded cover-wall bitmaps and retry
    /// bookkeeping. Slot URLs, persisted candidates and favorites/downloads/
    /// history are untouched; if visible the wall reloads from ImageCache/disk.
    func handleMemoryWarning() {
        cancelLoads()
        if !images.isEmpty { images.removeAll(keepingCapacity: false) }
        failedUntil.removeAll()
        failAttempts.removeAll()
        if visible {
            enqueueMissing()
            startRetryLoopIfNeeded()
        }
        logSummary(force: true)
    }

    func setCandidates(_ urls: [URL]) {
        var seen = Set<String>()
        var unique = urls.filter { seen.insert($0.absoluteString).inserted }
        if unique.isEmpty, candidates.isEmpty {
            unique = (UserDefaults.standard.stringArray(forKey: Self.cacheKey) ?? [])
                .compactMap(URL.init(string:))
                .filter { seen.insert($0.absoluteString).inserted }
        }
        // Append-only candidates: never drop covers that already work.
        if !unique.isEmpty {
            var merged = candidates
            var inMerged = Set(merged.map(\.absoluteString))
            for url in unique where inMerged.insert(url.absoluteString).inserted {
                merged.append(url)
            }
            candidates = Array(merged.prefix(96))
        }
        fillSlots()
        enqueueMissing()
        let signature = candidates.map(\.absoluteString).joined(separator: "|")
        if signature != candidateSignature {
            candidateSignature = signature
            logSummary(force: true)
        }
        if visible { startRetryLoopIfNeeded() }
    }

    /// Slots are sticky: once a slot has a URL it KEEPS that URL (no
    /// `swapFailedSlots` churn). New covers only fill nil slots in row-major
    /// order, preferring URLs not already on the wall; cycle only if pool < 60.
    private func fillSlots() {
        guard !candidates.isEmpty else { return }
        var next = slots
        var used = Set(next.compactMap { $0?.absoluteString })
        var freshCursor = 0
        let fresh = candidates.filter { !used.contains($0.absoluteString) }
        func takeFresh() -> URL? {
            while freshCursor < fresh.count {
                let u = fresh[freshCursor]
                freshCursor += 1
                if !used.contains(u.absoluteString) { used.insert(u.absoluteString); return u }
            }
            return nil
        }
        for index in Self.fillOrder where next[index] == nil {
            if let f = takeFresh() { next[index] = f }
        }
        var cycle = 0
        for index in Self.fillOrder where next[index] == nil {
            next[index] = candidates[cycle % candidates.count]
            cycle += 1
        }
        if next != slots { slots = next }
    }

    private func allows(_ url: URL) -> Bool {
        guard let until = failedUntil[url.absoluteString] else { return true }
        return Date() >= until
    }

    private func enqueueMissing() {
        guard visible else { return }
        var queued = Set<String>()
        for index in Self.fillOrder {
            guard inFlight.count < Self.maxConcurrent else { break }
            guard let url = slots[index] else { continue }
            let key = url.absoluteString
            guard images[key] == nil else { continue }
            guard !inFlight.contains(key), queued.insert(key).inserted else { continue }
            guard allows(url) else { continue }
            inFlight.insert(key)
            startLoad(url, key: key)
        }
    }

    private func startLoad(_ url: URL, key: String) {
        let token = UUID()
        loadTokens[key] = token
        loadTasks[key] = Task { @MainActor [weak self] in
            let image = await CoverWallLoader.fetch(url)
            guard let self else { return }
            // A cancelled/replaced load must not clear a newer request's token
            // or record a failure backoff for an intentional cancellation.
            guard self.loadTokens[key] == token else { return }
            self.loadTokens[key] = nil
            self.loadTasks[key] = nil
            self.inFlight.remove(key)
            guard !Task.isCancelled else { return }
            self.complete(key: key, image: image)
            self.enqueueMissing()
        }
    }

    private func complete(key: String, image: PlatformImage?) {
        if let image {
            // Never overwrite a valid image with nil; covers never disappear.
            images[key] = image
            failedUntil[key] = nil
            failAttempts[key] = nil
            successCount += 1
            if images.count == 1 {
                RunLog.info(.performance, "封面墙首张真实封面出图成功 槽位总数=\(Self.slotCount)")
            }
        } else {
            failCount += 1
            let attempt = min(5, (failAttempts[key] ?? 0) + 1)
            failAttempts[key] = attempt
            // Short per-URL in-place backoff (2/4/8/16/32s), slot URL unchanged.
            failedUntil[key] = Date().addingTimeInterval(min(32, pow(2.0, Double(attempt))))
        }
        persistVerified()
        logSummary(force: image != nil && images.count <= 3)
    }

    private func startRetryLoopIfNeeded() {
        guard visible, retryTask == nil else { return }
        retryTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(5))
                guard let self, !Task.isCancelled else { return }
                guard self.visible else { return }
                self.fillSlots()
                self.enqueueMissing()
                self.logSummary()
            }
        }
    }

    private func persistVerified() {
        var ordered: [String] = []
        var seen = Set<String>()
        for url in candidates + slots.compactMap({ $0 }) {
            let key = url.absoluteString
            if images[key] != nil, seen.insert(key).inserted {
                ordered.append(key)
                if ordered.count >= 96 { break }
            }
        }
        guard !ordered.isEmpty else { return }
        if UserDefaults.standard.stringArray(forKey: Self.cacheKey) != ordered {
            UserDefaults.standard.set(ordered, forKey: Self.cacheKey)
        }
    }

    private func logSummary(force: Bool = false) {
        let now = Date()
        guard force || now.timeIntervalSince(lastLogAt) >= 4 else { return }
        lastLogAt = now
        let distinct = Set(slots.compactMap { $0?.absoluteString }).count
        let cooling = failedUntil.values.filter { Date() < $0 }.count
        RunLog.info(.performance, "封面墙进度 槽位=\(slots.count) 候选=\(candidates.count) 去重URL=\(distinct) 已出图=\(images.count) 在途=\(inFlight.count) 累计成功=\(successCount) 累计失败=\(failCount) 退避中=\(cooling)")
    }
}

/// Top cover wall — a **feathered backdrop fused behind the home page**, not
/// its own hard-edged block (build 227 feedback):
/// - `AggregateHomeView` mounts it with `.background(alignment: .top)` behind
///   the title + 「专属精选推荐」 row at 320pt height, so the wall scrolls with
///   the page content as part of the backdrop (no scroll-offset parallax, no
///   drawingGroup, no double transform — the build 224 scroll ghosting fix is
///   kept).
/// - A two-axis soft alpha mask dissolves top/bottom/left/right edges into
///   the page background; there is no visible rectangle boundary.
/// - `.allowsHitTesting(false)` here plus `isUserInteractionEnabled = false`
///   on every `ConveyorTrackView` means the wall can never steal touches from
///   the featured `UIScrollView` / horizontal swipe gestures, and the CA
///   conveyor stays on the render server (zero per-frame main-thread work).
/// `scrollOffset` is accepted for source compatibility and intentionally
/// ignored (it must never be added to the conveyor translation — that was the
/// old double-offset ghosting bug).
struct HomeCoverWall: View {
    let coverURLs: [URL]
    var scrollOffset: CGFloat = 0
    /// Height of the feathered backdrop area. The 5×12 crossed rows over-scan
    /// it: at 393pt width the rotated content bounding box is ~608×388pt.
    var height: CGFloat = 320

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabVisibility) private var tabVisibility
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.tabRootActive) private var tabRootActive
    @ObservedObject private var hub = CoverWallImageHub.shared
    @ObservedObject private var capture = ScreenCaptureMonitor.shared
    @State private var tabVisible = true
    @State private var inHierarchy = false

    private var base: Color { Theme.LikedMusic.background(colorScheme) }

    var body: some View {
        let resolvedHeight = max(height, 230)
        GeometryReader { geometry in
            let width = max(geometry.size.width, 320)
            ZStack {
                base.opacity(0.35)
                // Five rows × 12 slots. Each row is 1.45× container width and
                // the stack is 312pt tall; after -8° rotation the content
                // bounding box exceeds the (width × resolvedHeight) box on
                // every edge, so the tilted top row never exposes a slanted
                // bare wedge or looks sparse — the top is fully covered.
                VStack(spacing: 8) {
                    ForEach(0..<CoverWallImageHub.rowCount, id: \.self) { row in
                        WallConveyorRow(
                            urls: row < hub.rows.count ? hub.rows[row] : [],
                            images: hub.images,
                            speed: row.isMultiple(of: 2) ? -16 : 13,
                            active: inHierarchy && tabVisible && tabRootActive && scenePhase == .active,
                            captureActive: capture.isCaptured
                        )
                        .frame(width: width * 1.45, height: 56)
                    }
                }
                .frame(width: width * 1.45, height: 312)
                .rotationEffect(.degrees(-8))
                .frame(width: width, height: resolvedHeight, alignment: .center)
            }
            .frame(width: width, height: resolvedHeight)
            .clipped()
        }
        .frame(height: resolvedHeight)
        // Feather every edge into the page background. Two chained static
        // alpha masks (vertical × horizontal): no blur pass, no drawingGroup,
        // and the masked CA conveyor keeps animating on the render server.
        .mask(WallVerticalFeather())
        .mask(WallHorizontalFeather())
        .opacity(colorScheme == .dark ? 0.92 : 0.84)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear {
            inHierarchy = true
            tabVisible = tabVisibility?.isVisible.value ?? true
            hub.setCandidates(coverURLs)
            hub.setVisible(inHierarchy && tabVisible && tabRootActive && scenePhase == .active)
        }
        .onDisappear {
            inHierarchy = false
            hub.setVisible(false)
        }
        .task(id: coverURLs) { hub.setCandidates(coverURLs) }
        .onChange(of: coverURLs) { _, new in hub.setCandidates(new) }
        .onChange(of: scenePhase) { _, newPhase in
            hub.setVisible(inHierarchy && tabVisible && tabRootActive && newPhase == .active)
        }
        .onChange(of: tabRootActive) { _, newValue in
            hub.setVisible(inHierarchy && tabVisible && newValue && scenePhase == .active)
        }
        .onReceive(tabVisibility?.isVisible ?? TabVisibility.alwaysVisible.isVisible) { visible in
            tabVisible = visible
            hub.setVisible(inHierarchy && visible && tabRootActive && scenePhase == .active)
        }
    }
}

/// Vertical feather: 0 at the top edge → fully visible by ~22pt → hold →
/// dissolve to 0 over the bottom ~165pt so the wall melts into the sections
/// below instead of ending on a hard horizontal cut.
private struct WallVerticalFeather: View {
    var body: some View {
        Rectangle().fill(LinearGradient(
            stops: [
                .init(color: .white.opacity(0), location: 0.00),
                .init(color: .white, location: 0.07),
                .init(color: .white, location: 0.46),
                .init(color: .white.opacity(0.72), location: 0.72),
                .init(color: .white.opacity(0), location: 1.00),
            ],
            startPoint: .top, endPoint: .bottom
        ))
    }
}

/// Horizontal feather: soft left/right edges (~8% of width) so the tilted
/// rows never meet the screen edge as a hard rectangle corner.
private struct WallHorizontalFeather: View {
    var body: some View {
        Rectangle().fill(LinearGradient(
            stops: [
                .init(color: .white.opacity(0), location: 0.00),
                .init(color: .white, location: 0.08),
                .init(color: .white, location: 0.92),
                .init(color: .white.opacity(0), location: 1.00),
            ],
            startPoint: .leading, endPoint: .trailing
        ))
    }
}

#if os(iOS)
/// Fixed-frame UIKit row of two equal tile sequences, translated forever by a
/// Core Animation `transform.translation.x` animation on the render server.
/// Pausing uses layer speed=0 in place (never resets translation, never removes
/// the animation, never runs SwiftUI `withAnimation` state flips).
private struct WallConveyorRow: UIViewRepresentable {
    let urls: [URL?]
    let images: [String: PlatformImage]
    let speed: Double
    let active: Bool
    let captureActive: Bool

    func makeUIView(context: Context) -> ConveyorTrackView {
        ConveyorTrackView()
    }

    func updateUIView(_ view: ConveyorTrackView, context: Context) {
        view.configure(urls: urls, images: images, speed: speed, active: active, captureActive: captureActive)
    }

    static func dismantleUIView(_ view: ConveyorTrackView, coordinator: ()) {
        view.pauseInPlace()
    }
}

private final class ConveyorTrackView: UIView {
    private static let tile: CGFloat = 56
    private static let spacing: CGFloat = 10
    private static let pitch: CGFloat = tile + spacing // 66
    private static let tilesPerSequence = 16
    // Single sequence width = 16 * 66 = 1056pt > row visible width (~620pt):
    // shifting by one sequenceWidth across two concatenated copies never
    // exposes either end.
    private static let sequenceWidth: CGFloat = CGFloat(tilesPerSequence) * pitch

    private let track = UIView()
    private var tileContainers: [UIView] = []
    private var imageViews: [UIImageView] = []
    private var lastRenderedKey: [String?] = []
    private var lastRowSignature = ""
    private var currentSpeed = 0.0
    private var isConfigured = false

    override init(frame: CGRect) {
        super.init(frame: frame)
        clipsToBounds = false
        isUserInteractionEnabled = false
        backgroundColor = .clear
        track.isUserInteractionEnabled = false
        addSubview(track)
        let count = Self.tilesPerSequence * 2
        for _ in 0..<count {
            let tileView = UIView(frame: CGRect(x: 0, y: 0, width: Self.tile, height: Self.tile))
            tileView.backgroundColor = UIColor.label.withAlphaComponent(0.13)
            tileView.layer.cornerRadius = 9
            tileView.layer.cornerCurve = .continuous
            tileView.layer.borderWidth = 0.5
            tileView.layer.borderColor = UIColor.label.withAlphaComponent(0.10).cgColor
            tileView.layer.masksToBounds = true
            let iv = UIImageView(frame: tileView.bounds)
            iv.contentMode = .scaleAspectFill
            iv.clipsToBounds = true
            iv.autoresizingMask = [.flexibleWidth, .flexibleHeight]
            iv.isUserInteractionEnabled = false
            tileView.addSubview(iv)
            track.addSubview(tileView)
            tileContainers.append(tileView)
            imageViews.append(iv)
            lastRenderedKey.append(nil)
        }
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func layoutSubviews() {
        super.layoutSubviews()
        track.frame = CGRect(x: 0, y: 0, width: Self.sequenceWidth * 2, height: Self.tile)
        for (i, view) in tileContainers.enumerated() {
            let f = CGRect(x: CGFloat(i) * Self.pitch, y: 0, width: Self.tile, height: Self.tile)
            if view.frame != f { view.frame = f }
        }
    }

    private func sequenceKeys(for urls: [URL?]) -> [String?] {
        var result: [String?] = []
        result.reserveCapacity(Self.tilesPerSequence)
        if urls.isEmpty {
            for _ in 0..<Self.tilesPerSequence { result.append(nil) }
        } else {
            for i in 0..<Self.tilesPerSequence {
                result.append(urls[i % urls.count]?.absoluteString)
            }
        }
        return result
    }

    func configure(urls: [URL?], images: [String: PlatformImage], speed: Double, active: Bool, captureActive: Bool) {
        layoutIfNeeded()
        let keys = sequenceKeys(for: urls)
        let signature = keys.map { $0 ?? "-" }.joined(separator: "|") + "|\(speed)"
        CATransaction.begin()
        CATransaction.setDisableActions(true)

        // Update images per tile WITHOUT touching frames, transforms or layer
        // animation. Only crossfade when a pixel image first becomes available.
        for slot in 0..<Self.tilesPerSequence {
            let key = keys[slot]
            for copy in 0..<2 {
                let idx = copy * Self.tilesPerSequence + slot
                let cachedHasImage = key.flatMap { images[$0] != nil } ?? false
                let needsAssign = lastRenderedKey[idx] != key || (cachedHasImage && imageViews[idx].image == nil)
                if needsAssign {
                    lastRenderedKey[idx] = key
                    let img = key.flatMap { images[$0] }
                    if img != nil {
                        let view = imageViews[idx]
                        UIView.transition(with: view, duration: 0.2, options: [.transitionCrossDissolve, .beginFromCurrentState]) {
                            view.image = img
                        }
                    } else {
                        imageViews[idx].image = nil
                    }
                }
            }
        }

        if signature != lastRowSignature {
            lastRowSignature = signature
            currentSpeed = speed
            ensureLoopAnimation(speed: speed)
            isConfigured = true
        }

        let shouldRun = active && !captureActive && !Platform.isReduceMotionEnabled && currentSpeed != 0
        if shouldRun {
            track.layer.isHidden = false
            resumeLayerInPlace()
        } else {
            pauseLayerSpeedOnly()
        }
        CATransaction.commit()

        if captureActive {
            ScreenCaptureMonitor.shared.noteApplied("封面墙传送带", "已平滑冻结传送带 speed=0（格子不减、位移不归零，录屏0额外运动）")
        } else if active {
            ScreenCaptureMonitor.shared.noteApplied("封面墙传送带", "正常运行 speed=1 CA线性传送带（单份宽1056pt过扫描铺满）")
        }
        _ = isConfigured
    }

    private func ensureLoopAnimation(speed: Double) {
        let magnitude = max(1, abs(speed))
        if let existing = track.layer.animation(forKey: "wall.conveyor") as? CABasicAnimation,
           abs(existing.duration - Double(Self.sequenceWidth) / magnitude) < 0.5 {
            return
        }
        // Re-create only when row speed magnitude changed.
        track.layer.speed = 1
        track.layer.timeOffset = 0
        track.layer.beginTime = 0
        track.layer.removeAnimation(forKey: "wall.conveyor")
        let anim = CABasicAnimation(keyPath: "transform.translation.x")
        // speed < 0 moves left: 0 -> -W; speed > 0 moves right: -W -> 0.
        anim.fromValue = speed < 0 ? 0 : -Self.sequenceWidth
        anim.toValue = speed < 0 ? -Self.sequenceWidth : 0
        anim.duration = Double(Self.sequenceWidth) / magnitude
        anim.repeatCount = .infinity
        anim.isRemovedOnCompletion = false
        anim.timingFunction = CAMediaTimingFunction(name: .linear)
        track.layer.add(anim, forKey: "wall.conveyor")
    }

    private func pauseLayerSpeedOnly() {
        let layer = track.layer
        guard layer.speed != 0 else { return }
        guard layer.animation(forKey: "wall.conveyor") != nil else {
            layer.speed = 0
            return
        }
        let pausedTime = layer.convertTime(CACurrentMediaTime(), from: nil)
        layer.speed = 0
        layer.timeOffset = pausedTime
        layer.beginTime = 0
    }

    private func resumeLayerInPlace() {
        let layer = track.layer
        guard layer.animation(forKey: "wall.conveyor") != nil else { return }
        guard layer.speed == 0 else { return }
        let pausedTime = layer.timeOffset
        layer.speed = 1
        layer.timeOffset = 0
        layer.beginTime = 0
        let timeSincePause = layer.convertTime(CACurrentMediaTime(), from: nil) - pausedTime
        layer.beginTime = timeSincePause
    }

    func pauseInPlace() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        pauseLayerSpeedOnly()
        CATransaction.commit()
    }
}
#else
/// macOS helper fallback: static 5×12 tilted grid (no UIKit dependency).
private struct WallConveyorRow: View {
    let urls: [URL?]
    let images: [String: PlatformImage]
    let speed: Double
    let active: Bool
    let captureActive: Bool

    var body: some View {
        HStack(spacing: 10) {
            ForEach(0..<16, id: \.self) { i in
                let url = urls.isEmpty ? nil : urls[i % urls.count]
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(Color.primary.opacity(0.12))
                    .overlay {
                        if let url, let image = images[url.absoluteString] {
                            Image(platformImage: image).resizable().aspectRatio(contentMode: .fill)
                        }
                    }
                    .clipShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                    .frame(width: 56, height: 56)
            }
        }
    }
}
#endif

/// Memory-warning relief entry points used by MemoryPressureRelief. Only
/// rebuildable decoded textures are dropped; view/slot state is untouched.
@MainActor
func trimHomeAmbientImageCaches() {
    CoverWallImageHub.shared.handleMemoryWarning()
    AuroraBackingView.trimTextureCache()
    RunLog.info(.performance, "[极光诊断] 内存警告 仅清理Aurora静态纹理缓存 已挂载layer.contents保留=是 不隐藏极光=是")
}
