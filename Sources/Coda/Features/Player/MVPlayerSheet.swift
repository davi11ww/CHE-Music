#if os(iOS)
import AVFoundation
import AVKit
import Foundation
import SwiftUI
import UIKit

// MARK: - Featured MV feed (real MV entries, not song covers)

@MainActor
final class MVFeedModel: ObservableObject {
    static let shared = MVFeedModel()

    @Published private(set) var items: [MVFeedItem] = []
    @Published private(set) var isLoading = false
    @Published private(set) var lastLoadFailed = false

    private var lastLoadedAt: Date?

    private init() {}

    func loadIfNeeded() async {
        if let lastLoadedAt, Date().timeIntervalSince(lastLoadedAt) < 10 * 60, !items.isEmpty { return }
        await load()
    }

    func load() async {
        guard !isLoading else { return }
        isLoading = true
        lastLoadFailed = false
        defer { isLoading = false }

        // QQ GetAllocMvInfo areas 16 and 17 verified live with `size` param.
        // Publish QQ shelf as soon as it arrives so the user never waits on NetEase WAF gates.
        let qqTask = Task.detached(priority: .userInitiated) { () -> [MVFeedItem] in
            let comm: [String: Any] = ["ct": 24, "cv": 4747474, "format": "json", "platform": "yqq.json"]
            var out: [MVFeedItem] = []
            await withTaskGroup(of: [MVFeedItem].self) { group in
                for area in [16, 17] {
                    group.addTask {
                        let body: [String: Any] = [
                            "comm": comm,
                            "req_0": [
                                "module": "MvService.MvInfoProServer",
                                "method": "GetAllocMvInfo",
                                "param": ["version_id": 8, "area_id": area, "start": 0, "size": 12] as [String: Any],
                            ],
                        ]
                        guard let root = await MusicVideoLookup.postJSON("https://u.y.qq.com/cgi-bin/musicu.fcg", body: body,
                                                                          headers: ["Referer": "https://y.qq.com/"], timeout: 8) else { return [] }
                        return MVStreamCatalog.parseQQMVList(root: root)
                    }
                }
                for await batch in group {
                    for item in batch where !out.contains(where: { $0.id == item.id }) { out.append(item) }
                }
            }
            return out
        }

        let neTask = Task.detached(priority: .utility) { () -> [MVFeedItem] in
            let fetcher = MotionCoverFetcher(session: MotionCoverFetcher.defaultSession)
            return await fetcher.neteaseMVFeed()
        }

        let qq = await qqTask.value
        if !qq.isEmpty {
            items = qq
            RunLog.info(.playback, "精选 MV feed：QQ 音乐首批 \(qq.count) 条已上架")
        }
        // Give NetEase up to 4.5s to join the shelf (WeAPI gate may be spacing calls).
        let neList: [MVFeedItem] = await MusicVideoLookup.withTimeout(seconds: 4.5) {
            await neTask.value
        } ?? []
        if !neList.isEmpty {
            var merged = items.isEmpty ? qq : items
            for item in neList where !merged.contains(where: { $0.id == item.id }) { merged.append(item) }
            items = merged
        }
        lastLoadedAt = Date()
        lastLoadFailed = items.isEmpty
        RunLog.info(.playback, "精选 MV feed 加载完成 共\(items.count)条（QQ \(qq.count)，网易新增 \(max(0, items.count - qq.count))）")
    }

    /// Resolves playable candidates for a tapped MV shelf item.
    func resolveCandidates(for item: MVFeedItem) async -> [MVStreamCandidate] {
        // Known QQ vid -> direct GetMvUrls immediately (~0.5s); still merge Apple
        // preview and NetEase fallback in parallel for cross-source failover.
        var fastFull: [MVStreamCandidate] = []
        if let vid = item.vid, !vid.isEmpty {
            fastFull = await MusicVideoLookup.qqStreams(vid: vid)
            if !fastFull.isEmpty {
                let extra = await withTaskGroup(of: [MVStreamCandidate]?.self) { group in
                    group.addTask { () -> [MVStreamCandidate]? in await MusicVideoLookup.appleMVPreviews(title: item.title, artist: item.artist) }
                    group.addTask { () -> [MVStreamCandidate]? in
                        let fetcher = MotionCoverFetcher(session: MotionCoverFetcher.defaultSession)
                        return await fetcher.neteaseMVCandidates(title: item.title, artist: item.artist,
                                                                 duration: item.duration, mvid: item.neteaseID ?? 0)
                    }
                    group.addTask {
                        try? await Task.sleep(nanoseconds: 4_000_000_000)
                        return nil
                    }
                    var merged: [MVStreamCandidate] = []
                    while let optional = await group.next() {
                        guard let list = optional else { break }
                        merged.append(contentsOf: list)
                    }
                    group.cancelAll()
                    return merged
                }
                let full = fastFull.filter { !$0.isExpired() }
                let preview = MVStreamCatalog.deduplicated(extra).filter { $0.isPreview }
                return full + MVStreamCatalog.deduplicated(extra.filter { !$0.isPreview && $0.source != "qq" }) + preview
            }
        }
        return await MusicVideoLookup.candidates(forMVFeed: item)
    }
}

// MARK: - Full-screen MV player with automatic multi-source failover

struct MVPlayerPresentation: Identifiable {
    let id = UUID()
    let title: String
    let artist: String
    let coverURL: URL?
    let initialCandidates: [MVStreamCandidate]
    var reloadCandidates: (() async -> [MVStreamCandidate])? = nil
}

struct MVPlayerSheetView: View {
    let presentation: MVPlayerPresentation
    @Environment(\.dismiss) private var dismiss
    @StateObject private var model: MVSheetPlayerModel

    init(presentation: MVPlayerPresentation) {
        self.presentation = presentation
        _model = StateObject(wrappedValue: MVSheetPlayerModel(presentation: presentation))
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()
            MVPlayerViewControllerRepresentable(player: model.player)
                .ignoresSafeArea()
            VStack {
                HStack(alignment: .top, spacing: 12) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(presentation.title)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                        Text(model.statusText)
                            .font(.caption)
                            .foregroundStyle(.white.opacity(0.78))
                    }
                    Spacer()
                    Button("换源") { model.nextManual() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 12).padding(.vertical, 7)
                        .background(.white.opacity(0.2), in: Capsule())
                        .foregroundStyle(.white)
                        .disabled(model.candidates.count <= 1)
                    Button("关闭") { dismiss() }
                        .font(.subheadline.weight(.semibold))
                        .padding(.horizontal, 14).padding(.vertical, 7)
                        .background(.white.opacity(0.24), in: Capsule())
                        .foregroundStyle(.white)
                }
                .padding(.horizontal, 18)
                .padding(.top, 16)
                Spacer()
                if model.exhausted {
                    VStack(spacing: 12) {
                        Text("当前源暂时无法播放（可能链接过期、防盗链拦截或网络受限）")
                            .font(.footnote)
                            .multilineTextAlignment(.center)
                            .foregroundStyle(.white.opacity(0.85))
                        Button("重新抓取并换源重试") {
                            Task { await model.reload() }
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(.white)
                        .foregroundStyle(.black)
                    }
                    .padding(.bottom, 56)
                    .padding(.horizontal, 24)
                }
            }
        }
        .statusBarHidden(true)
        .task { model.startIfNeeded() }
        .onDisappear { model.stopAndRelease() }
    }
}

private struct MVPlayerViewControllerRepresentable: UIViewControllerRepresentable {
    let player: AVPlayer

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = player
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.allowsPictureInPicturePlayback = false
        controller.canStartPictureInPictureAutomaticallyFromInline = false
        return controller
    }

    func updateUIViewController(_ controller: AVPlayerViewController, context: Context) {
        if controller.player !== player { controller.player = player }
    }
}

@MainActor
private final class MVSheetPlayerModel: ObservableObject {
    @Published private(set) var player = AVPlayer()
    @Published private(set) var candidates: [MVStreamCandidate]
    @Published private(set) var index = 0
    @Published private(set) var statusText = "正在连接 MV 源…"
    @Published private(set) var exhausted = false

    private let presentation: MVPlayerPresentation
    private var statusObservation: NSKeyValueObservation?
    private var timeControlObservation: NSKeyValueObservation?
    private var endObserver: NSObjectProtocol?
    private var failureObserver: NSObjectProtocol?
    private var healthTimer: Timer?
    private var started = false
    private var itemStartedAt = CACurrentMediaTime()
    private var lastAdvanceAt = CACurrentMediaTime()
    private var resumedMusic = false

    init(presentation: MVPlayerPresentation) {
        self.presentation = presentation
        self.candidates = presentation.initialCandidates.filter { !$0.isExpired() }
    }

    func startIfNeeded() {
        guard !started else { return }
        started = true
        configureAudioSession()
        // Pause app music so MV audio never doubles with song playback.
        PlayerService.shared.pause()
        installFailureObservers()
        healthTimer = Timer.scheduledTimer(withTimeInterval: 1.0, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.checkHealth() }
        }
        if candidates.isEmpty {
            exhausted = true
            statusText = "暂未取到可用流地址"
            Task { await reload() }
        } else {
            loadCurrent()
        }
    }

    func stopAndRelease() {
        healthTimer?.invalidate()
        healthTimer = nil
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
        if let failureObserver { NotificationCenter.default.removeObserver(failureObserver) }
        endObserver = nil
        failureObserver = nil
        player.pause()
        player.replaceCurrentItem(with: nil)
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .default, policy: .longFormAudio, options: [])
        try? session.setActive(true)
        resumedMusic = true
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, policy: .default, options: [])
        try? session.setActive(true)
    }

    private func installFailureObservers() {
        endObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.didPlayToEndTimeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                if self.candidates.indices.contains(self.index), self.candidates[self.index].isPreview {
                    self.player.seek(to: .zero)
                    self.player.play()
                }
            }
        }
        failureObserver = NotificationCenter.default.addObserver(
            forName: AVPlayerItem.failedToPlayToEndTimeNotification,
            object: nil, queue: .main
        ) { [weak self] note in
            Task { @MainActor in
                guard let self, let item = note.object as? AVPlayerItem, item === self.player.currentItem else { return }
                self.handleFailure("播放中断")
            }
        }
    }

    private func loadCurrent() {
        guard candidates.indices.contains(index) else { exhausted = true; return }
        let c = candidates[index]
        statusObservation?.invalidate()
        timeControlObservation?.invalidate()
        exhausted = false
        statusText = "\(c.sourceName) · \(c.qualityLabel)\(c.isPreview ? "（片段）" : "") · 源 \(index + 1)/\(candidates.count)"

        var assetOptions: [String: Any] = [:]
        let headers = c.assetHTTPHeaders
        if !headers.isEmpty { assetOptions["AVURLAssetHTTPHeaderFieldsKey"] = headers }
        let asset = AVURLAsset(url: c.url, options: assetOptions.isEmpty ? nil : assetOptions)
        let item = AVPlayerItem(asset: asset)
        item.preferredForwardBufferDuration = 10
        itemStartedAt = CACurrentMediaTime()
        player.replaceCurrentItem(with: item)

        statusObservation = item.observe(\.status, options: [.new, .initial]) { [weak self] observed, _ in
            Task { @MainActor in
                guard let self else { return }
                switch observed.status {
                case .readyToPlay:
                    self.exhausted = false
                    self.statusText = "\(c.sourceName) · \(c.qualityLabel)\(c.isPreview ? "（官方预览片段）" : "") · 源 \(self.index + 1)/\(self.candidates.count)"
                    self.player.play()
                case .failed:
                    self.handleFailure("加载失败")
                default:
                    break
                }
            }
        }
        timeControlObservation = player.observe(\.timeControlStatus, options: [.new]) { [weak self] p, _ in
            Task { @MainActor in
                guard let self, p.timeControlStatus == .playing else { return }
                self.exhausted = false
            }
        }
        player.play()
    }

    private func handleFailure(_ reason: String) {
        // Throttle cascade of KVO + end-time notifications for the same dead item.
        guard CACurrentMediaTime() - lastAdvanceAt > 0.8 else { return }
        lastAdvanceAt = CACurrentMediaTime()
        RunLog.warning(.playback, "精选 MV 源播放失败（\(reason)），尝试下一源 index=\(index)")
        tryNext()
    }

    private func tryNext() {
        var nextIdx = index + 1
        while nextIdx < candidates.count {
            if !candidates[nextIdx].isExpired() {
                index = nextIdx
                loadCurrent()
                return
            }
            nextIdx += 1
        }
        exhausted = true
        statusText = "候选源暂时全部不可用"
        // If a signed URL expired during playback, silently refresh URLs once and retry.
        if let reloadCandidates = presentation.reloadCandidates {
            Task {
                let refreshed = await reloadCandidates()
                if !refreshed.isEmpty {
                    candidates = refreshed
                    index = 0
                    exhausted = false
                    loadCurrent()
                }
            }
        }
    }

    private func checkHealth() {
        guard !candidates.isEmpty, !exhausted else { return }
        guard let item = player.currentItem else { return }
        if item.status == .failed {
            handleFailure("AVPlayerItem failed")
            return
        }
        // Never started rendering after 18s with zero playback progress -> switch source.
        if player.timeControlStatus != .playing, CACurrentMediaTime() - itemStartedAt > 18 {
            handleFailure("缓冲超时")
        }
    }

    func nextManual() {
        guard candidates.count > 1 else { return }
        lastAdvanceAt = CACurrentMediaTime()
        index = (index + 1) % candidates.count
        loadCurrent()
    }

    func reload() async {
        statusText = "正在重新抓取可用源…"
        exhausted = false
        var fresh: [MVStreamCandidate] = []
        if let loader = presentation.reloadCandidates {
            fresh = await loader()
        }
        guard !fresh.isEmpty else {
            if candidates.isEmpty {
                exhausted = true
                statusText = "仍未取到可播地址"
            }
            return
        }
        candidates = fresh.filter { !$0.isExpired() }
        if candidates.isEmpty { candidates = fresh }
        index = 0
        lastAdvanceAt = CACurrentMediaTime()
        loadCurrent()
    }
}
#endif
