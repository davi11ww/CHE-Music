#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// KTV music-video model: full-length MVs always come first, in native aspect
/// ratio, locked to the song's playback clock. Preview clips (e.g. Apple Music
/// ~30s `previews`) are ONLY a last-resort fallback, never looped as if they
/// were the full MV, and are labelled explicitly in the UI and the run log.
@MainActor
final class MusicVideoModel: ObservableObject {
    @Published private(set) var videoURL: URL?
    @Published private(set) var videoHeaders: [String: String] = [:]
    @Published private(set) var lookupFinished = false
    /// Kept false for the main KTV card: neither full MVs nor preview fallbacks
    /// silently loop to pose as a complete MV. (`replayCurrent()` replays.)
    @Published private(set) var loopsPreview = false
    @Published private(set) var syncOffset: TimeInterval = 0
    @Published private(set) var candidates: [MVStreamCandidate] = []
    @Published private(set) var candidateIndex = 0
    @Published private(set) var isPreviewOnly = false
    @Published private(set) var qualityLabelText = ""
    @Published private(set) var sourceLabelText = ""
    /// Non-nil only when showing a short preview fallback (never a full MV).
    @Published private(set) var previewBadgeText: String?

    private struct CacheEntry {
        let candidates: [MVStreamCandidate]
        let fetchedAt: Date
    }

    private static let cacheTTL: TimeInterval = 20 * 60
    private var cache: [String: CacheEntry] = [:]
    private var currentTrack: Track?
    private var failedCandidateURLs: Set<URL> = []
    private var secondChanceInFlightFor: String?
    private var lastExhaustedReloadAt = Date.distantPast

    private static func key(_ track: Track) -> String {
        "\(track.provider.rawValue)|\(track.name)|\(track.artistNames)"
    }

    func load(for track: Track?) {
        guard let track else {
            currentTrack = nil
            candidates = []
            failedCandidateURLs = []
            apply([], chosen: nil)
            lookupFinished = false
            return
        }
        let k = Self.key(track)
        if currentTrack.map(Self.key) == k, lookupFinished || videoURL != nil { return }
        currentTrack = track
        failedCandidateURLs = []
        if let hit = cache[k], Date().timeIntervalSince(hit.fetchedAt) < Self.cacheTTL {
            candidateIndex = 0
            apply(hit.candidates, chosen: hit.candidates.first)
            if isPreviewOnly { scheduleFullMVSecondChance(track: track, trackKey: k) }
            return
        }
        candidates = []
        apply([], chosen: nil)
        lookupFinished = false
        runLookup(track: track, requestedKey: k, cacheResult: true, reason: "首轮多源并发")
    }

    private func runLookup(track: Track, requestedKey: String, cacheResult: Bool, reason: String) {
        Task { [weak self] in
            let list = await MusicVideoLookup.candidates(for: track)
            guard let self, self.currentTrack.map(Self.key) == requestedKey else { return }
            if cacheResult {
                self.cache[requestedKey] = CacheEntry(candidates: list, fetchedAt: Date())
            }
            // When re-running for full MV, keep previously working candidates as tail fallback.
            let merged = list + self.candidates.filter { old in !list.contains(where: { $0.url == old.url }) }
            let chosen = merged.first(where: { !self.failedCandidateURLs.contains($0.url) })
            self.candidateIndex = chosen.flatMap { c in merged.firstIndex(where: { $0.url == c.url }) } ?? 0
            self.apply(merged, chosen: chosen)
            let fullCount = merged.filter { !$0.isPreview }.count
            let previewCount = merged.filter { $0.isPreview }.count
            if let chosen {
                RunLog.info(.playback, "KTV MV \(reason) 命中：\(chosen.isPreview ? "仅预览片段" : "全长MV") 共\(merged.count)候选(全长\(fullCount)/预览\(previewCount)) 首选=\(chosen.sourceName) \(chosen.qualityLabel) HLS=\(chosen.isHLS) url=\(chosen.url.host ?? "")")
            } else {
                RunLog.info(.playback, "KTV MV \(reason) 未匹配到可播地址 track=\(track.name)")
            }
            if chosen?.isPreview == true {
                self.scheduleFullMVSecondChance(track: track, trackKey: requestedKey)
            }
        }
    }

    /// When only a preview clip (e.g. Apple Music 30s preview) is available,
    /// keep searching other sources in the background before settling on it.
    private func scheduleFullMVSecondChance(track: Track, trackKey: String) {
        guard secondChanceInFlightFor != trackKey else { return }
        secondChanceInFlightFor = trackKey
        Task { [weak self] in
            // First immediate cross-source pass if first candidates were preview-only:
            // QQ mid lookup / NetEase gate might have finished late or rate-limited.
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled,
                  self.currentTrack.map(Self.key) == trackKey,
                  self.isPreviewOnly else {
                await MainActor.run { self?.secondChanceInFlightFor = nil }
                return
            }
            let full = await MusicVideoLookup.fullLengthOnlyLookup(for: track)
            self.secondChanceInFlightFor = nil
            guard self.currentTrack.map(Self.key) == trackKey else { return }
            if let bestFull = full.first(where: { !$0.isPreview && !$0.isExpired() && $0.hasAudio }) {
                let previews = self.candidates.filter { $0.isPreview }
                let merged = MVStreamCatalog.deduplicated(full + self.candidates.filter { !$0.isPreview } + previews)
                let pickIndex = merged.firstIndex(where: { $0.url == bestFull.url }) ?? 0
                self.apply(merged, chosen: bestFull)
                self.candidateIndex = pickIndex
                self.cache[trackKey] = CacheEntry(candidates: merged, fetchedAt: Date())
                RunLog.info(.playback, "KTV MV 二次全长检索成功，已从预览片段升级为全长 MV：\(bestFull.sourceName) \(bestFull.qualityLabel) track=\(track.name)")
            } else {
                RunLog.info(.playback, "KTV MV 二次全长检索未找到全长 MV，继续使用明确标注的预览片段兜底 track=\(track.name)")
            }
        }
    }

    func retryLookup() async {
        guard let track = currentTrack else { return }
        let requestedKey = Self.key(track)
        cache[requestedKey] = nil
        failedCandidateURLs.removeAll()
        lookupFinished = false
        let list = await MusicVideoLookup.candidates(for: track)
        guard currentTrack.map(Self.key) == requestedKey else { return }
        cache[requestedKey] = CacheEntry(candidates: list, fetchedAt: Date())
        candidateIndex = 0
        apply(list, chosen: list.first)
        if isPreviewOnly { scheduleFullMVSecondChance(track: track, trackKey: requestedKey) }
    }

    /// Switches `videoURL` to the next non-expired candidate when the player
    /// reports decode/network failure or stalls. Full-length candidates are
    /// always tried before preview fallbacks.
    @discardableResult
    func advanceCandidate() -> Bool {
        if let current = candidates.indices.contains(candidateIndex) ? candidates[candidateIndex] : nil {
            failedCandidateURLs.insert(current.url)
        }
        let remaining = candidates.enumerated().filter { index, c in
            index != candidateIndex && !c.isExpired() && !failedCandidateURLs.contains(c.url)
        }.map(\.element)
        let next = remaining.first(where: { !$0.isPreview && $0.hasAudio }) ?? remaining.first
        if let next, let idx = candidates.firstIndex(where: { $0.url == next.url }) {
            candidateIndex = idx
            apply(candidates, chosen: next)
            RunLog.info(.playback, "KTV MV 切换备用源 \(idx + 1)/\(candidates.count) -> \(next.sourceName) \(next.qualityLabel) \(next.isPreview ? "[预览片段]" : "[全长]")")
            return true
        }
        // All candidates failed: allow one fresh URL refresh per 60s (expired signatures)
        // rather than pretending static artwork is an MV.
        let now = Date()
        if now.timeIntervalSince(lastExhaustedReloadAt) > 60, let track = currentTrack {
            lastExhaustedReloadAt = now
            RunLog.warning(.playback, "KTV MV 现有候选全部播放失败，尝试重新取流刷新签名 URL track=\(track.name)")
            Task { [weak self] in await self?.retryLookup() }
        } else {
            RunLog.warning(.playback, "KTV MV 无更多可播候选，显示明确无 MV 提示（不以静态/动态封面冒充 MV）")
            apply(candidates, chosen: nil)
            lookupFinished = true
        }
        return false
    }

    /// Replays the currently loaded stream from 0:00 via the shared AVPlayer
    /// (used by the explicit replay button on preview fallbacks).
    func replayCurrent() {
        guard let url = videoURL else { return }
        SyncedMusicVideoView.PlayerLayerView.replaySharedPlayer(for: url)
    }

    private func apply(_ list: [MVStreamCandidate], chosen: MVStreamCandidate?) {
        candidates = list
        videoURL = chosen?.url
        videoHeaders = chosen?.assetHTTPHeaders ?? [:]
        loopsPreview = false
        isPreviewOnly = chosen?.isPreview ?? false
        qualityLabelText = chosen?.qualityLabel ?? ""
        sourceLabelText = chosen?.sourceName ?? ""
        previewBadgeText = (chosen?.isPreview == true) ? "\(chosen?.qualityLabel ?? "预览片段") · 非完整 MV" : nil
        // MV picture follows the song clock (syncOffset fine-tunes any fixed header gap).
        syncOffset = 0
        if chosen != nil { lookupFinished = true }
    }
}

struct SyncedMusicVideoView: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let position: () -> TimeInterval
    var loops = false
    /// `true` = fill & crop; `false` = native aspect ratio letterbox (KTV full MV).
    var aspectFill = true
    var headers: [String: String] = [:]
    var onFailure: () -> Void = {}

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.positionProvider = position
        view.loops = loops
        view.aspectFill = aspectFill
        view.onFailure = onFailure
        view.load(url: url, headers: headers)
        view.playing = playing
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        view.positionProvider = position
        view.loops = loops
        view.aspectFill = aspectFill
        view.onFailure = onFailure
        if view.loadedURL != url || view.loadedHeaders != headers {
            view.load(url: url, headers: headers)
        }
        view.playing = playing
    }

    static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
        view.stop()
    }

    final class PlayerLayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }

        static var sharedPlayers: [URL: (player: AVPlayer, layers: Int)] = [:]

        private(set) var loadedURL: URL?
        private(set) var loadedHeaders: [String: String] = [:]
        var playing = false { didSet { if playing != oldValue { applyPlayback() } } }
        var loops = false
        var aspectFill = true { didSet { applyGravity() } }
        var positionProvider: () -> TimeInterval = { 0 }
        var onFailure: () -> Void = {}
        private var ownsSharedPlayer = false
        private var endObserver: NSObjectProtocol?
        private var healthTimer: Timer?
        private var urlStartedAt = CACurrentMediaTime()
        private var lastDriftSeekAt: CFTimeInterval = 0
        private var reportedFailureForURL = false

        override init(frame: CGRect) {
            super.init(frame: frame)
            backgroundColor = .black
            playerLayer.videoGravity = .resizeAspectFill
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        deinit { stop() }

        private func applyGravity() {
            playerLayer.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
        }

        func load(url: URL, headers: [String: String] = [:]) {
            releasePlayer()
            loadedURL = url
            loadedHeaders = headers
            applyGravity()
            urlStartedAt = CACurrentMediaTime()
            lastDriftSeekAt = 0
            reportedFailureForURL = false
            let entry: (player: AVPlayer, layers: Int)
            if let existing = Self.sharedPlayers[url] {
                entry = (existing.player, existing.layers + 1)
            } else {
                var options: [String: Any] = ["AVURLAssetPreferPreciseDurationAndTimingKey": true]
                if !headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = headers }
                let asset = AVURLAsset(url: url, options: options)
                let item = AVPlayerItem(asset: asset)
                // Prebuffer ~12 s ahead: long MVs do not stall on brief network dips.
                item.preferredForwardBufferDuration = 12
                entry = (AVPlayer(playerItem: item), 1)
            }
            Self.sharedPlayers[url] = entry
            ownsSharedPlayer = true
            let player = entry.player
            playerLayer.player = player
            playerLayer.videoGravity = aspectFill ? .resizeAspectFill : .resizeAspect
            // Song vocal is the master audio in KTV sing-along; MV layer stays muted
            // and follows the song clock so vocals never double and lyrics stay in sync.
            player.isMuted = true
            player.allowsExternalPlayback = false
            // On weak networks, buffer briefly rather than chop frames.
            player.automaticallyWaitsToMinimizeStalling = true
            endObserver = NotificationCenter.default.addObserver(
                forName: AVPlayerItem.didPlayToEndTimeNotification,
                object: player.currentItem, queue: .main
            ) { [weak self] _ in
                guard let self, self.loops else { return }
                self.playerRef?.seek(to: .zero)
                self.applyPlayback()
            }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.checkHealth()
            }
            RunLoop.main.add(timer, forMode: .common)
            healthTimer = timer
            applyPlayback()
        }

        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var playerRef: AVPlayer? { playerLayer.player }

        private func applyPlayback() {
            guard let player = playerRef else { return }
            if playing {
                let target = positionProvider()
                if target > 1.5, !loops, let item = player.currentItem, item.status == .readyToPlay {
                    let current = item.currentTime().seconds
                    if current.isFinite, abs(current - target) > 3.0 {
                        player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600))
                    }
                }
                player.play()
            } else {
                player.pause()
            }
        }

        private func checkHealth() {
            guard playing, let player = playerRef, let item = player.currentItem else { return }
            // 1 Hz A/V sync lock: keep MV picture aligned with the song clock and
            // word-by-word lyric sweep (uses tight 0.05s tolerance, throttled to
            // once per 2.5s so the hardware decoder never thrashes).
            if !loops, item.status == .readyToPlay {
                let target = positionProvider()
                let current = item.currentTime().seconds
                let now = CACurrentMediaTime()
                if target.isFinite, target >= 0, current.isFinite,
                   abs(current - target) > 0.45, now - lastDriftSeekAt > 2.5 {
                    lastDriftSeekAt = now
                    let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
                    player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600),
                                toleranceBefore: tolerance, toleranceAfter: tolerance)
                }
            }
            guard !reportedFailureForURL else { return }
            let failed = item.status == .failed || item.error != nil || player.error != nil
            let stalled = !playerLayer.isReadyForDisplay
                && item.status != .readyToPlay
                && CACurrentMediaTime() - urlStartedAt > 14
            if failed || stalled {
                reportedFailureForURL = true
                onFailure()
            }
        }

        private func releasePlayer() {
            healthTimer?.invalidate()
            healthTimer = nil
            if let endObserver { NotificationCenter.default.removeObserver(endObserver) }
            endObserver = nil
            playerLayer.player = nil
            guard ownsSharedPlayer, let url = loadedURL else { return }
            ownsSharedPlayer = false
            if var entry = Self.sharedPlayers[url] {
                entry.layers -= 1
                if entry.layers <= 0 {
                    entry.player.pause()
                    Self.sharedPlayers[url] = nil
                } else {
                    Self.sharedPlayers[url] = entry
                }
            }
        }

        func stop() {
            releasePlayer()
            loadedURL = nil
            loadedHeaders = [:]
        }

        static func sharedPlayer(for url: URL) -> AVPlayer? { sharedPlayers[url]?.player }

        static func replaySharedPlayer(for url: URL) {
            guard let player = sharedPlayers[url]?.player else { return }
            player.seek(to: .zero, toleranceBefore: .zero, toleranceAfter: .zero) { _ in
                player.play()
            }
        }
    }
}

/// Low-FPS blurred MV ambient sampler: reads pixels from the foreground card's
/// existing `AVPlayer` via `AVPlayerItemVideoOutput` at ~8 fps, downscales to
/// <=64 px and blurs ONCE in Core Image on a background queue.
/// Never creates a second AVPlayer / AVPlayerLayer, never suppresses the
/// foreground layer (`suppressesPlayerRendering = false`), and never touches
/// SwiftUI state per frame. Pre-blurred small bitmaps upscale softly without
/// any full-screen SwiftUI `.blur` compositor pass.
final class KTVAmbientFrameSampler {
    private weak var targetImageView: UIImageView?
    private var displayLink: CADisplayLink?
    private weak var weakPlayer: AVPlayer?
    private var observedItem: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var lastSampleTime: CFTimeInterval = 0
    private var sourceURL: URL?
    private let workQueue = DispatchQueue(label: "coda.ktv.mv.ambient.sample", qos: .utility)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var sampling = false
    private var lastLoggedCapture: Bool?

    func start(url: URL, imageView: UIImageView) {
        stop()
        sourceURL = url
        targetImageView = imageView
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 4, maximum: 10, preferred: 8)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    func stop() {
        displayLink?.invalidate()
        displayLink = nil
        if let observedItem, let output { observedItem.remove(output) }
        observedItem = nil
        output = nil
        weakPlayer = nil
        sourceURL = nil
    }

    deinit { displayLink?.invalidate() }

    @objc private func tick(_ link: CADisplayLink) {
        guard let url = sourceURL else { return }
        // Reuse ONLY the foreground card's shared player (no second decoder).
        guard let player = SyncedMusicVideoView.PlayerLayerView.sharedPlayer(for: url) else { return }
        weakPlayer = player
        let capturedNow = UIScreen.main.isCaptured
        if lastLoggedCapture != capturedNow {
            lastLoggedCapture = capturedNow
            let detail = capturedNow
                ? "已降频至约3fps 64px缩略预模糊（共享主MV解码器，0额外AVPlayer）"
                : "正常8fps 64px缩略预模糊（共享主MV解码器，0额外AVPlayerLayer）"
            Task { @MainActor in ScreenCaptureMonitor.shared.noteApplied("MV氛围底采样", detail) }
        }
        let interval: CFTimeInterval = capturedNow ? 0.35 : (1.0 / 8.0)
        let now = CACurrentMediaTime()
        guard now - lastSampleTime >= interval, !sampling,
              let item = player.currentItem, item.status == .readyToPlay else { return }
        lastSampleTime = now
        if observedItem !== item {
            if let previousItem = observedItem, let previousOutput = output {
                previousItem.remove(previousOutput)
            }
            let out = AVPlayerItemVideoOutput(pixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            ])
            out.suppressesPlayerRendering = false
            item.add(out)
            observedItem = item
            output = out
        }
        guard let output, output.hasNewPixelBuffer(forItemTime: item.currentTime()),
              let buffer = output.copyPixelBuffer(forItemTime: item.currentTime(), itemTimeForDisplay: nil) else { return }
        sampling = true
        workQueue.async { [weak self] in
            guard let self else { return }
            defer { DispatchQueue.main.async { self.sampling = false } }
            let ci = CIImage(cvPixelBuffer: buffer)
            let scale = min(64.0 / max(ci.extent.width, 1), 64.0 / max(ci.extent.height, 1))
            let scaledRect = CGRect(x: 0, y: 0,
                                    width: (ci.extent.width * scale).rounded(.up),
                                    height: (ci.extent.height * scale).rounded(.up))
            let small = ci.transformed(by: CGAffineTransform(scaleX: scale, y: scale)).cropped(to: scaledRect)
            let blurred = small.applyingGaussianBlur(sigma: 7)
                .cropped(to: scaledRect.insetBy(dx: 2, dy: 2))
            guard let cg = self.ciContext.createCGImage(blurred, from: blurred.extent) else { return }
            let image = UIImage(cgImage: cg)
            DispatchQueue.main.async { [weak self] in
                self?.targetImageView?.image = image
            }
        }
    }
}

/// Blurred ambient MV continuation using the shared-player sampler (zero extra
/// AVPlayer, zero AVPlayerLayer, zero SwiftUI blur pass).
struct KTVAmbientMVBackdrop: UIViewRepresentable {
    let url: URL
    let playing: Bool

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UIView {
        let container = UIView(frame: .zero)
        container.backgroundColor = .clear
        container.clipsToBounds = true
        let imageView = UIImageView(frame: container.bounds)
        imageView.contentMode = .scaleAspectFill
        imageView.clipsToBounds = true
        imageView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        imageView.backgroundColor = .black
        container.addSubview(imageView)
        context.coordinator.imageView = imageView
        context.coordinator.update(url: url, playing: playing)
        return container
    }

    func updateUIView(_ uiView: UIView, context: Context) {
        context.coordinator.update(url: url, playing: playing)
    }

    static func dismantleUIView(_ uiView: UIView, coordinator: Coordinator) {
        coordinator.sampler.stop()
    }

    final class Coordinator {
        var sampler = KTVAmbientFrameSampler()
        weak var imageView: UIImageView?
        private var currentURL: URL?

        func update(url: URL, playing: Bool) {
            guard currentURL != url else { return }
            currentURL = url
            if let imageView {
                sampler.start(url: url, imageView: imageView)
            }
        }
    }
}

enum MusicVideoLookup {
    struct Result {
        let url: URL
        let loopsPreview: Bool
        let syncOffset: TimeInterval
        var qualityLabel: String = "高清"
        var sourceName: String = ""
    }

    static func find(title: String, artist: String, duration: TimeInterval, neteaseMVID: Int) async -> Result? {
        let list = await candidates(title: title, artist: artist, duration: duration, neteaseMVID: neteaseMVID, track: nil, knownVID: nil)
        guard let first = list.first else { return nil }
        return Result(url: first.url, loopsPreview: first.isPreview, syncOffset: 0,
                      qualityLabel: first.qualityLabel, sourceName: first.sourceName)
    }

    static func candidates(for track: Track, knownVID: String? = nil, neteaseMVID: Int = 0) async -> [MVStreamCandidate] {
        let mvid = neteaseMVID > 0 ? neteaseMVID : track.mvID
        return await candidates(title: track.name, artist: track.artistNames, duration: track.duration,
                                neteaseMVID: mvid, track: track, knownVID: knownVID)
    }

    static func candidates(forMVFeed item: MVFeedItem) async -> [MVStreamCandidate] {
        await candidates(title: item.title, artist: item.artist, duration: item.duration,
                         neteaseMVID: item.neteaseID ?? 0, track: nil, knownVID: item.vid)
    }

    /// Bounded timeout helper using its OWN local task group (never captures an
    /// outer task group's `inout` `next()` from an escaping `@Sendable` closure).
    static func withTimeout<T: Sendable>(seconds: Double,
                                         operation: @escaping @Sendable () async -> T) async -> T? {
        await withTaskGroup(of: T?.self) { group in
            group.addTask { await operation() }
            group.addTask {
                let ns = UInt64(max(0.05, seconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: ns)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
    }

    static func candidates(title: String, artist: String, duration: TimeInterval,
                           neteaseMVID: Int, track: Track?, knownVID: String?) async -> [MVStreamCandidate] {
        var fullList: [MVStreamCandidate] = []
        var previewList: [MVStreamCandidate] = []

        await withTaskGroup(of: (Bool, [MVStreamCandidate]).self, returning: Void.self) { group in
            group.addTask {
                let list = await self.withTimeout(seconds: 6.5) {
                    await self.qqCandidates(title: title, artist: artist, duration: duration, track: track, knownVID: knownVID)
                } ?? []
                return (false, list)
            }
            group.addTask {
                let list = await self.withTimeout(seconds: 6.5) {
                    let fetcher = MotionCoverFetcher(session: MotionCoverFetcher.defaultSession)
                    return await fetcher.neteaseMVCandidates(title: title, artist: artist, duration: duration, mvid: neteaseMVID)
                } ?? []
                return (false, list)
            }
            group.addTask {
                let list = await self.withTimeout(seconds: 4.5) {
                    await self.appleMVPreviews(title: title, artist: artist)
                } ?? []
                return (true, list)
            }
            // Every branch carries its own timeout above; simple iteration never
            // touches `group.next()` from an escaping closure.
            for await (isPreview, list) in group {
                if isPreview { previewList.append(contentsOf: list) } else { fullList.append(contentsOf: list) }
            }
        }

        var result = Self.rank(fullList, previews: previewList)
        if !result.contains(where: { !$0.isPreview && $0.hasAudio }) {
            let yt = await youtubeFallback(title: title, artist: artist)
            result.append(contentsOf: yt)
        }
        return result
    }

    /// Full-length MVs ALWAYS outrank preview clips. Among full MVs, QQ CDN is
    /// fastest to start; 720P is preferred first for weak-network resilience
    /// (sharp at phone card size, easy hardware decode, low bitrate), then 1080P,
    /// then other bitrates, then NetEase, then YouTube progressive. Only when no
    /// full MV exists do clearly-labelled preview clips appear at the tail.
    private static func rank(_ full: [MVStreamCandidate], previews: [MVStreamCandidate]) -> [MVStreamCandidate] {
        let now = Date().timeIntervalSince1970
        let validFull = MVStreamCatalog.deduplicated(full.filter { !$0.isPreview && !$0.isExpired(now: now) && $0.hasAudio })
        func sourceRank(_ c: MVStreamCandidate) -> Int {
            switch c.source {
            case "qq": return 0
            case "netease": return 1
            case "youtube": return 2
            default: return 3
            }
        }
        func qualityTier(_ c: MVStreamCandidate) -> Int {
            let l = c.qualityLabel
            if l.contains("720") { return 0 }
            if l.contains("1080") || l.contains("超清") || l.contains("蓝光") { return 1 }
            if l.contains("480") || l.contains("标清") { return 3 }
            return 2
        }
        let orderedFull = validFull.enumerated().sorted { a, b in
            let sa = sourceRank(a.element), sb = sourceRank(b.element)
            if sa != sb { return sa < sb }
            let qa = qualityTier(a.element), qb = qualityTier(b.element)
            if qa != qb { return qa < qb }
            return a.offset < b.offset
        }.map(\.element)
        let validPreviews = MVStreamCatalog.deduplicated((previews + full.filter(\.isPreview)).filter { !$0.isExpired(now: now) })
            .map { c in
                MVStreamCandidate(url: c.url, isHLS: c.isHLS, source: c.source,
                                  qualityLabel: c.qualityLabel.contains("片段") ? c.qualityLabel : "\(c.qualityLabel)（片段）",
                                  hasAudio: c.hasAudio, isPreview: true, referer: c.referer, expiresAt: c.expiresAt)
            }
        return orderedFull + validPreviews
    }

    /// Full-length-only search used for the KTV second-chance upgrade pass
    /// (skips Apple ~30s previews so they never crowd out full MVs).
    static func fullLengthOnlyLookup(for track: Track) async -> [MVStreamCandidate] {
        await withTaskGroup(of: [MVStreamCandidate].self) { group in
            group.addTask {
                await withTimeout(seconds: 6.0) {
                    await self.qqCandidates(title: track.name, artist: track.artistNames, duration: track.duration, track: track, knownVID: nil)
                } ?? []
            }
            group.addTask {
                await withTimeout(seconds: 6.0) {
                    let fetcher = MotionCoverFetcher(session: MotionCoverFetcher.defaultSession)
                    return await fetcher.neteaseMVCandidates(title: track.name, artist: track.artistNames, duration: track.duration, mvid: track.mvID)
                } ?? []
            }
            var out: [MVStreamCandidate] = []
            for await batch in group {
                for c in batch where !c.isPreview && c.hasAudio { out.append(c) }
            }
            return rank(out, previews: [])
        }
    }

    // MARK: - QQ full MV chain (live-verified parameters)

    static func qqStreams(vid: String) async -> [MVStreamCandidate] {
        let trimmed = vid.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed != "0" else { return [] }
        let uuidHex = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let body: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "format": "json", "platform": "yqq.json"],
            "req_0": [
                "module": "music.stream.MvUrlProxy",
                "method": "GetMvUrls",
                "param": [
                    "vids": [trimmed],
                    "request_type": 10003,
                    "addrtype": 3,
                    "format": 264,
                    "guid": uuidHex,
                ] as [String: Any],
            ],
        ]
        guard let root = await postJSON("https://u.y.qq.com/cgi-bin/musicu.fcg", body: body,
                                       headers: ["Referer": "https://y.qq.com/"], timeout: 8) else { return [] }
        return MVStreamCatalog.parseQQMVUrls(root: root, vid: trimmed)
    }

    private static func qqCandidates(title: String, artist: String, duration: TimeInterval,
                                     track: Track?, knownVID: String?) async -> [MVStreamCandidate] {
        var vids: [String] = []
        var mids: [String] = []
        func addVid(_ value: String?) {
            guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.count >= 9, raw.count <= 20, raw != "0",
                  raw.allSatisfy({ $0.isLetter || $0.isNumber }), !raw.allSatisfy({ $0.isNumber }) else { return }
            if !vids.contains(raw) { vids.append(raw) }
        }
        func addMid(_ value: String?) {
            guard let raw = value?.trimmingCharacters(in: .whitespacesAndNewlines),
                  raw.count >= 10, raw.count <= 20,
                  raw.allSatisfy({ $0.isLetter || $0.isNumber }), !raw.allSatisfy({ $0.isNumber }) else { return }
            if !mids.contains(raw) { mids.append(raw) }
        }

        if let knownVID, !knownVID.isEmpty { vids.append(knownVID) }
        if let track, let ps = track.platformSong {
            let plugin = PluginModels.data(of: ps)
            for key in ["vid", "mvVid", "mv_vid", "mvVideoId"] { addVid(plugin[key]?.string) }
            for key in ["songmid", "songMid", "mid", "qqMid"] { addMid(plugin[key]?.string) }
            if case .qq(let qq) = ps.reference { addMid(qq.mid) }
            addMid(ps.platformHandle)
        }

        var out: [MVStreamCandidate] = []
        for vid in vids.prefix(3) {
            let streams = await qqStreams(vid: vid)
            if !streams.isEmpty { out.append(contentsOf: streams); break }
        }

        if out.isEmpty {
            if mids.isEmpty, let searched = await qqPluginSearchMids(title: title, artist: artist, duration: duration) {
                for mid in searched { addMid(mid) }
            }
            for mid in mids.prefix(3) {
                if let vid = await qqTrackMVID(songMid: mid, expectedTitle: title) {
                    let streams = await qqStreams(vid: vid)
                    if !streams.isEmpty { out.append(contentsOf: streams); break }
                }
            }
        }

        if out.isEmpty, let searched = await qqPluginSearchMids(title: title, artist: artist, duration: duration) {
            for mid in searched.prefix(2) {
                if let vid = await qqTrackMVID(songMid: mid, expectedTitle: title) {
                    let streams = await qqStreams(vid: vid)
                    if !streams.isEmpty { out.append(contentsOf: streams); break }
                }
            }
        }
        return MVStreamCatalog.deduplicated(out)
    }

    @MainActor
    private static func qqPluginSearchMids(title: String, artist: String, duration: TimeInterval) async -> [String]? {
        guard let searcher = MusicProvider.qq.platform as? any PlatformSearching else { return nil }
        let query = "\(artist) \(title)".trimmingCharacters(in: .whitespaces)
        guard let page = try? await searcher.search(query, kind: .songs, limit: 8, offset: 0),
              let songs = page.songs, !songs.isEmpty else { return nil }
        let wantT = MVStreamCatalog.normalized(title)
        let wantA = MVStreamCatalog.normalized(artist)
        var matched: [String] = []
        for song in songs {
            let gotT = MVStreamCatalog.normalized(song.name)
            let okTitle = gotT == wantT || (wantT.count >= 2 && gotT.contains(wantT)) || (gotT.count >= 2 && wantT.contains(gotT))
            let firstArtist = artist.components(separatedBy: CharacterSet(charactersIn: "、,/& /")).first ?? artist
            let okArtist = wantA.isEmpty || MVStreamCatalog.matches(candidateTitle: song.name, candidateArtist: song.artistNames, title: title, artist: firstArtist)
            let durDiff = duration > 10 && song.duration > 10 ? abs(song.duration - duration) : 0
            guard okTitle, okArtist || song.artistNames.isEmpty, durDiff < 15 else { continue }
            if let ps = song.platformSong {
                if case .qq(let qq) = ps.reference, let mid = qq.mid, mid.count >= 10, !matched.contains(mid) {
                    matched.append(mid)
                } else {
                    let data = PluginModels.data(of: ps)
                    if let mid = data["songmid"]?.string ?? data["mid"]?.string, mid.count >= 10, !mid.allSatisfy(\.isNumber), !matched.contains(mid) {
                        matched.append(mid)
                    } else if ps.platformHandle.count >= 10, !ps.platformHandle.allSatisfy(\.isNumber), !matched.contains(ps.platformHandle) {
                        matched.append(ps.platformHandle)
                    }
                }
            }
            if matched.count >= 2 { break }
        }
        return matched.isEmpty ? nil : matched
    }

    private static func qqTrackMVID(songMid: String, expectedTitle: String) async -> String? {
        let body: [String: Any] = [
            "comm": ["ct": 24, "cv": 4747474, "format": "json", "platform": "yqq.json"],
            "req_0": [
                "module": "music.pf_song_detail_svr",
                "method": "get_song_detail_yqq",
                "param": ["song_type": 0, "song_mid": songMid],
            ],
        ]
        guard let root = await postJSON("https://u.y.qq.com/cgi-bin/musicu.fcg", body: body,
                                       headers: ["Referer": "https://y.qq.com/"], timeout: 7),
              let vid = MVStreamCatalog.parseQQTrackMVID(json: root) else { return nil }
        let data = (root["req_0"] as? [String: Any])?["data"] as? [String: Any] ?? root["data"] as? [String: Any] ?? [:]
        let info = (data["track_info"] as? [String: Any]) ?? [:]
        if let name = info["name"] as? String, !name.isEmpty {
            let n1 = MVStreamCatalog.normalized(name)
            let n2 = MVStreamCatalog.normalized(expectedTitle)
            guard n1 == n2 || n1.contains(n2) || n2.contains(n1) else { return nil }
        }
        return vid
    }

    // MARK: - Apple official MV previews (clearly labeled preview clips)

    static func appleMVPreviews(title: String, artist: String) async -> [MVStreamCandidate] {
        let asciiRatio = Double(artist.unicodeScalars.filter { $0.isASCII }.count) / Double(max(artist.unicodeScalars.count, 1))
        let storefronts = asciiRatio > 0.9 ? ["us", "cn"] : ["cn", "us"]
        return await withTaskGroup(of: [MVStreamCandidate].self) { group in
            for sf in storefronts {
                group.addTask {
                    guard let json = await AppleCatalogClient.shared.get(
                        path: "/v1/catalog/\(sf)/search",
                        query: [
                            URLQueryItem(name: "term", value: "\(artist) \(title)"),
                            URLQueryItem(name: "types", value: "music-videos"),
                            URLQueryItem(name: "limit", value: "6"),
                        ]
                    ) else { return [] }
                    return MVStreamCatalog.parseAppleMVPreviews(json: json, title: title, artist: artist).map { c in
                        MVStreamCandidate(url: c.url, isHLS: c.isHLS, source: c.source, qualityLabel: "官方预览片段",
                                          hasAudio: c.hasAudio, isPreview: true, referer: nil, expiresAt: c.expiresAt)
                    }
                }
            }
            var out: [MVStreamCandidate] = []
            for await part in group {
                for c in part where !out.contains(where: { $0.url == c.url }) { out.append(c) }
            }
            return out
        }
    }

    // MARK: - YouTube best-effort fallback (5s budget, only when no full MV found)

    private static func youtubeFallback(title: String, artist: String) async -> [MVStreamCandidate] {
        await withTaskGroup(of: [MVStreamCandidate].self) { group in
            group.addTask { await self.youtubeLookup(title: title, artist: artist) }
            group.addTask {
                try? await Task.sleep(nanoseconds: 5_000_000_000)
                return []
            }
            let first = await group.next() ?? []
            group.cancelAll()
            return first
        }
    }

    private static func youtubeLookup(title: String, artist: String) async -> [MVStreamCandidate] {
        let context: [String: Any] = ["client": ["clientName": "ANDROID", "clientVersion": "19.09.37", "androidSdkVersion": 30, "hl": "zh-CN", "gl": "US"]]
        guard let searchRoot = await postJSON("https://www.youtube.com/youtubei/v1/search?prettyPrint=false", body: [
            "context": context,
            "query": "\(artist) \(title) MV",
            "params": "EgIQAQ%3D%3D",
        ], headers: [:], timeout: 5) else { return [] }

        func findVideoIDs(_ any: Any, into result: inout [String]) {
            if let dict = any as? [String: Any] {
                if let vr = dict["videoRenderer"] as? [String: Any], let vid = vr["videoId"] as? String, !vid.isEmpty, !result.contains(vid) {
                    result.append(vid)
                }
                for v in dict.values { findVideoIDs(v, into: &result) }
            } else if let arr = any as? [Any] {
                for v in arr { findVideoIDs(v, into: &result) }
            }
        }
        var ids: [String] = []
        findVideoIDs(searchRoot, into: &ids)
        guard let vid = ids.first else { return [] }

        guard let player = await postJSON("https://www.youtube.com/youtubei/v1/player?prettyPrint=false", body: [
            "context": context, "videoId": vid,
        ], headers: [:], timeout: 5),
        let streaming = player["streamingData"] as? [String: Any] else { return [] }
        return MVStreamCatalog.parseYouTubeStreams(json: ["streamingData": streaming], allowVideoOnly: false)
    }

    // MARK: - HTTP helper

    nonisolated static func postJSON(_ urlString: String, body: [String: Any],
                                     headers: [String: String], timeout: TimeInterval) async -> [String: Any]? {
        guard let url = URL(string: urlString),
              let payload = try? JSONSerialization.data(withJSONObject: body) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = payload
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(AppleCatalogClient.userAgent, forHTTPHeaderField: "User-Agent")
        for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse).map({ $0.statusCode == 200 }) ?? true,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        return json
    }
}
#endif
