#if os(iOS)
import AVFoundation
import CoreImage
import Foundation
import QuartzCore
import SwiftUI
import UIKit

/// One KTV lyric-tap seek target for the music video. `id` increases on every
/// tap so a layer applies each request once, the latest tap wins while the MV
/// is still loading, and an old target is never re-applied on view rebuilds.
struct MusicVideoLyricSeekRequest: Equatable {
    let id: Int
    let target: TimeInterval
}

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
    /// Latest KTV lyric-tap request for the active MV layer. Cleared once the
    /// layer has performed (or deliberately skipped) the seek, and on track
    /// change / leaving KTV / background.
    @Published private(set) var lyricSeekRequest: MusicVideoLyricSeekRequest?
    private var lyricSeekSequence = 0
    @Published private(set) var candidates: [MVStreamCandidate] = []
    @Published private(set) var candidateIndex = 0
    @Published private(set) var isPreviewOnly = false
    @Published private(set) var qualityLabelText = ""
    @Published private(set) var sourceLabelText = ""
    /// Non-nil only when showing a short preview fallback (never a full MV).
    @Published private(set) var previewBadgeText: String?

    /// Timestamp of the most recent KTV entry (or track change while KTV is
    /// shown). Used for the end-to-end "enter KTV → first frame visible" log.
    private(set) var ktvEntryAt: CFTimeInterval = CACurrentMediaTime()

    struct CacheEntry {
        let candidates: [MVStreamCandidate]
        let fetchedAt: Date
    }

    private static let cacheTTL: TimeInterval = 20 * 60
    private var cache: [String: CacheEntry] = [:]
    private var currentTrack: Track?
    private var failedCandidateURLs: Set<URL> = []
    private var secondChanceInFlightFor: String?
    private var lastExhaustedReloadAt = Date.distantPast

    // Build 227 feedback #3 — streaming lookup state.
    /// One lookup task per track key (shared by prefetch + KTV load).
    private var lookupTasks: [String: Task<Void, Never>] = [:]
    private var lookupTokens: [String: UUID] = [:]
    private var secondChanceTasks: [String: Task<Void, Never>] = [:]
    /// Latest progressive result per key, so a `load` arriving mid-lookup can
    /// immediately show what prefetch already found.
    private var progressByKey: [String: MVLookupProgress] = [:]
    private var startedAtByKey: [String: CFTimeInterval] = [:]
    private var firstCandidateLoggedKeys: Set<String> = []

    private static func key(_ track: Track) -> String {
        "\(track.provider.rawValue)|\(track.name)|\(track.artistNames)"
    }

    /// Warm the MV lookup in the background while the user is on the normal
    /// player page (or while a track changes), so entering KTV is an instant
    /// cache/progress hit instead of paying the multi-source search there.
    /// Never touches the currently displayed MV / UI state.
    func prefetch(for track: Track?) {
        guard let track else { return }
        let k = Self.key(track)
        if let hit = cache[k], Date().timeIntervalSince(hit.fetchedAt) < Self.cacheTTL { return }
        guard lookupTasks[k] == nil else { return }
        startLookup(track: track, key: k, reason: "预取")
    }

    func load(for track: Track?) {
        guard let track else {
            currentTrack = nil
            candidates = []
            failedCandidateURLs = []
            clearLyricSeek()
            apply([], chosen: nil)
            lookupFinished = false
            return
        }
        let k = Self.key(track)
        if let existing = currentTrack, Self.key(existing) != k {
            // A real track change drops any pending tap from the old song.
            clearLyricSeek()
        }
        if currentTrack.map(Self.key) == k, lookupFinished || videoURL != nil {
            // Re-entering KTV on the same track: keep the already-loaded MV
            // (no refetch), only restart the end-to-end first-frame stopwatch.
            ktvEntryAt = CACurrentMediaTime()
            return
        }
        // KTV was just entered (or the track changed while in KTV): start the
        // end-to-end "KTV entry → first frame" stopwatch here.
        ktvEntryAt = CACurrentMediaTime()
        currentTrack = track
        failedCandidateURLs = []
        if let hit = cache[k], Date().timeIntervalSince(hit.fetchedAt) < Self.cacheTTL {
            candidateIndex = 0
            apply(hit.candidates, chosen: hit.candidates.first)
            lookupFinished = true
            let chosen = hit.candidates.first
            RunLog.info(.playback, String(format: "KTV MV 缓存命中 取流=0.00s 候选=%d 首选=%@ %@ %@",
                                          hit.candidates.count, chosen?.sourceName ?? "-",
                                          chosen?.qualityLabel ?? "-",
                                          chosen?.isPreview == true ? "[预览片段]" : "[全长]"))
            if isPreviewOnly { scheduleFullMVSecondChance(track: track, trackKey: k) }
            return
        }
        candidates = []
        apply([], chosen: nil)
        lookupFinished = false
        if startedAtByKey[k] == nil { startedAtByKey[k] = CACurrentMediaTime() }
        if let progress = progressByKey[k] {
            // Prefetch already produced something (maybe still running).
            absorb(progress, for: k, track: track)
        }
        if lookupTasks[k] == nil {
            startLookup(track: track, key: k, reason: "首轮多源并发流式")
        }
    }

    private func startLookup(track: Track, key: String, reason: String) {
        let started = CACurrentMediaTime()
        startedAtByKey[key] = started
        progressByKey[key] = nil
        RunLog.info(.playback, "KTV MV 取流开始(\(reason)) track=\(track.name)")
        let token = UUID()
        lookupTokens[key] = token
        lookupTasks[key] = Task { [weak self] in
            let final = await MusicVideoLookup.candidates(for: track) { [weak self] progress in
                guard let self, self.lookupTokens[key] == token else { return }
                self.absorb(progress, for: key, track: track)
            }
            // A background suspension cancels this task and clears its token;
            // a late partial/final result must never be cached or applied.
            guard let self, !Task.isCancelled, self.lookupTokens[key] == token else { return }
            self.lookupTokens[key] = nil
            self.lookupTasks[key] = nil
            self.finishLookup(final, for: key, track: track, started: started)
        }
    }

    /// Cancels multi-source MV searches and the delayed preview→full-MV
    /// second-chance lookup when the app leaves the foreground. Returning to
    /// the foreground re-runs `prefetch`/`load` from NowPlayingView's
    /// scenePhase-keyed tasks, so no lookup progress is required to survive.
    /// Already-resolved video URLs/caches are kept untouched.
    func suspendBackgroundLookups() {
        clearLyricSeek()
        let tasks = Array(lookupTasks.values) + Array(secondChanceTasks.values)
        lookupTasks.removeAll()
        lookupTokens.removeAll()
        secondChanceTasks.removeAll()
        secondChanceInFlightFor = nil
        for task in tasks { task.cancel() }
    }

    /// Applies a progressive lookup snapshot. Full-length candidates always
    /// precede previews (the lookup holds previews back until every full-MV
    /// source has finished), so the first candidate ever applied is full MV
    /// whenever one exists anywhere.
    private func absorb(_ progress: MVLookupProgress, for key: String, track: Track) {
        progressByKey[key] = progress
        guard currentTrack.map(Self.key) == key else { return }
        let list = progress.candidates
        let now = CACurrentMediaTime()
        let elapsed = now - (startedAtByKey[key] ?? now)

        if videoURL == nil {
            guard let chosen = list.first(where: { !failedCandidateURLs.contains($0.url) }) else { return }
            candidateIndex = list.firstIndex(where: { $0.url == chosen.url }) ?? 0
            apply(list, chosen: chosen)
            if firstCandidateLoggedKeys.insert(key).inserted {
                let fullCount = list.filter { !$0.isPreview }.count
                let previewCount = list.filter { $0.isPreview }.count
                RunLog.info(.playback, String(format: "KTV MV 流式首候选 取流耗时=%.2fs 候选=%d(全长%d/预览%d) 首选=%@ %@ %@",
                                              elapsed, list.count, fullCount, previewCount, chosen.sourceName,
                                              chosen.qualityLabel, chosen.isPreview ? "[预览片段]" : "[全长]"))
            }
            if chosen.isPreview {
                scheduleFullMVSecondChance(track: track, trackKey: key)
            }
            return
        }

        // Currently showing a labelled preview: upgrade the instant a full MV
        // streams in from a late source (e.g. YouTube fallback).
        if isPreviewOnly, let full = list.first(where: { !$0.isPreview && !failedCandidateURLs.contains($0.url) }) {
            candidateIndex = list.firstIndex(where: { $0.url == full.url }) ?? 0
            apply(list, chosen: full)
            RunLog.info(.playback, String(format: "KTV MV 流式升级为全长 MV 取流耗时=%.2fs 来源=%@ %@",
                                          elapsed, full.sourceName, full.qualityLabel))
            return
        }

        // Already playing a full MV: never swap the picture mid-play. Just
        // refresh the candidate order so late sources become fallbacks.
        guard let currentURL = videoURL else { return }
        if list != candidates {
            candidates = list
            if let idx = list.firstIndex(where: { $0.url == currentURL }) {
                candidateIndex = idx
            }
        }
    }

    private func finishLookup(_ final: [MVStreamCandidate], for key: String, track: Track, started: CFTimeInterval) {
        cache[key] = CacheEntry(candidates: final, fetchedAt: Date())
        let progress = MVLookupProgress(candidates: final, isFinal: true)
        progressByKey[key] = progress
        let elapsed = CACurrentMediaTime() - started
        guard currentTrack.map(Self.key) == key else {
            RunLog.info(.playback, String(format: "KTV MV 预取完成 耗时=%.2fs 候选=%d track=%@",
                                          elapsed, final.count, track.name))
            return
        }
        absorb(progress, for: key, track: track)
        if videoURL == nil {
            lookupFinished = true
            clearLyricSeek()
            RunLog.info(.playback, String(format: "KTV MV 取流完成 未匹配到可播地址 耗时=%.2fs track=%@",
                                          elapsed, track.name))
        } else if candidates.indices.contains(candidateIndex) {
            let chosen = candidates[candidateIndex]
            RunLog.info(.playback, String(format: "KTV MV 取流完成 耗时=%.2fs 候选=%d 当前=%@ %@ %@",
                                          elapsed, final.count, chosen.sourceName, chosen.qualityLabel,
                                          chosen.isPreview ? "[预览片段]" : "[全长]"))
        }
    }

    /// When only a preview clip (e.g. Apple Music 30s preview) is available,
    /// keep searching other sources in the background before settling on it.
    private func scheduleFullMVSecondChance(track: Track, trackKey: String) {
        guard secondChanceInFlightFor != trackKey else { return }
        secondChanceInFlightFor = trackKey
        secondChanceTasks[trackKey]?.cancel()
        secondChanceTasks[trackKey] = Task { [weak self] in
            // First immediate cross-source pass if first candidates were preview-only:
            // QQ mid lookup / NetEase gate might have finished late or rate-limited.
            try? await Task.sleep(nanoseconds: 8_000_000_000)
            guard let self, !Task.isCancelled,
                  self.currentTrack.map(Self.key) == trackKey,
                  self.isPreviewOnly else {
                if let self {
                    self.secondChanceTasks[trackKey] = nil
                    self.secondChanceInFlightFor = nil
                }
                return
            }
            let full = await MusicVideoLookup.fullLengthOnlyLookup(for: track)
            guard !Task.isCancelled else { return }
            self.secondChanceTasks[trackKey] = nil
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
        clearLyricSeek()
        let requestedKey = Self.key(track)
        cache[requestedKey] = nil
        progressByKey[requestedKey] = nil
        failedCandidateURLs.removeAll()
        lookupFinished = false
        lookupTasks[requestedKey]?.cancel()
        lookupTasks[requestedKey] = nil
        let token = UUID()
        lookupTokens[requestedKey] = token
        firstCandidateLoggedKeys.remove(requestedKey)
        // Drop the failed URL first so the first fresh candidate is applied
        // (otherwise `absorb` would only refresh the candidate list).
        apply([], chosen: nil)
        let started = CACurrentMediaTime()
        startedAtByKey[requestedKey] = started
        RunLog.info(.playback, "KTV MV 重新取流 track=\(track.name)")
        let list = await MusicVideoLookup.candidates(for: track) { [weak self] progress in
            guard let self, self.lookupTokens[requestedKey] == token else { return }
            self.absorb(progress, for: requestedKey, track: track)
        }
        guard !Task.isCancelled, lookupTokens[requestedKey] == token else { return }
        lookupTokens[requestedKey] = nil
        guard currentTrack.map(Self.key) == requestedKey else { return }
        finishLookup(list, for: requestedKey, track: track, started: started)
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
            clearLyricSeek()
            apply(candidates, chosen: nil)
            lookupFinished = true
        }
        return false
    }

    /// Replays the currently loaded stream from 0:00 via the shared AVPlayer
    /// (used by the explicit replay button on preview fallbacks).
    func replayCurrent() {
        guard let url = videoURL else { return }
        clearLyricSeek()
        SyncedMusicVideoView.PlayerLayerView.replaySharedPlayer(for: url)
    }

    // MARK: - KTV lyric-tap → MV seek

    /// Called from a KTV lyric tap right after the audio seek. `audioTime` is
    /// the song's media-time target; add the existing fixed MV `syncOffset`
    /// (0 today) and let the active MV layer clamp to the video duration,
    /// skip near-identical seeks (≤0.5 s) and hold the newest target until
    /// AVPlayerItem is ready. Approximate position is fine by design.
    func requestLyricSeek(audioTime: TimeInterval) {
        let safeAudio = audioTime.isFinite ? max(0, audioTime) : 0
        let target = max(0, safeAudio + syncOffset)
        lyricSeekSequence &+= 1
        lyricSeekRequest = MusicVideoLyricSeekRequest(id: lyricSeekSequence, target: target)
    }

    /// The active MV layer calls this (on the main queue) once it has issued
    /// the seek or decided the picture is already within 0.5 s. Ignore stale
    /// ids so a rapid second tap is never cleared by the first one.
    func markLyricSeekHandled(id: Int) {
        guard lyricSeekRequest?.id == id else { return }
        lyricSeekRequest = nil
    }

    /// Drop any pending KTV lyric-tap seek (leaving KTV, changing track,
    /// backgrounding, MV failure/exhaustion, replay).
    func clearLyricSeek() {
        if lyricSeekRequest != nil { lyricSeekRequest = nil }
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
    /// CACurrentMediaTime when KTV was entered / the track changed in KTV;
    /// used only for the end-to-end "enter KTV → first frame visible" log.
    var since: CFTimeInterval = CACurrentMediaTime()
    var onFailure: () -> Void = {}
    /// Latest lyric-tap MV seek from `MusicVideoModel` (nil when none).
    var lyricSeekRequest: MusicVideoLyricSeekRequest? = nil
    /// Called once the layer has applied or skipped a request (main queue).
    var onLyricSeekHandled: (Int) -> Void = { _ in }

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.positionProvider = position
        view.loops = loops
        view.aspectFill = aspectFill
        view.onFailure = onFailure
        view.onLyricSeekHandled = onLyricSeekHandled
        view.load(url: url, headers: headers, since: since)
        view.applyLyricSeek(lyricSeekRequest)
        view.playing = playing
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        view.positionProvider = position
        view.loops = loops
        view.aspectFill = aspectFill
        view.onFailure = onFailure
        view.onLyricSeekHandled = onLyricSeekHandled
        if view.loadedURL != url || view.loadedHeaders != headers {
            view.load(url: url, headers: headers, since: since)
        }
        view.applyLyricSeek(lyricSeekRequest)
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
        var onLyricSeekHandled: (Int) -> Void = { _ in }
        private var pendingLyricSeekTarget: TimeInterval?
        private var pendingLyricSeekID: Int?
        private var lastAppliedLyricSeekID: Int?
        private var ownsSharedPlayer = false
        private var endObserver: NSObjectProtocol?
        private var readyObservation: NSKeyValueObservation?
        private var firstFrameObservation: NSKeyValueObservation?
        private var healthTimer: Timer?
        private var urlStartedAt = CACurrentMediaTime()
        private var sinceRequest: CFTimeInterval = 0
        private var firstFrameLogged = false
        private var initialSeekDone = false
        private var lastDriftSeekAt: CFTimeInterval = 0
        private var reportedFailureForURL = false

        /// Fast first frame: only ask AVPlayer to prebuffer ~1.2 s before it is
        /// allowed to start (the old 12 s hint delayed first frame on every
        /// network). Once the item is ready we raise it to 12 s so long MVs
        /// still ride through brief network dips.
        private static let startupBufferSeconds: TimeInterval = 1.2
        private static let steadyBufferSeconds: TimeInterval = 12.0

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

        func load(url: URL, headers: [String: String] = [:], since: CFTimeInterval = 0) {
            releasePlayer()
            loadedURL = url
            loadedHeaders = headers
            applyGravity()
            urlStartedAt = CACurrentMediaTime()
            sinceRequest = since > 0 ? since : urlStartedAt
            firstFrameLogged = false
            initialSeekDone = false
            lastDriftSeekAt = 0
            reportedFailureForURL = false
            pendingLyricSeekTarget = nil
            pendingLyricSeekID = nil
            lastAppliedLyricSeekID = nil
            let entry: (player: AVPlayer, layers: Int)
            if let existing = Self.sharedPlayers[url] {
                entry = (existing.player, existing.layers + 1)
            } else {
                // Do NOT request precise duration/timing: it forces extra moov
                // parsing and delays `readyToPlay` on progressive MP4 MVs.
                var options: [String: Any] = [:]
                if !headers.isEmpty { options["AVURLAssetHTTPHeaderFieldsKey"] = headers }
                let asset = AVURLAsset(url: url, options: options.isEmpty ? nil : options)
                let item = AVPlayerItem(asset: asset)
                // Small startup buffer for a fast first frame; raised to 12 s
                // as soon as the item is ready (see readyObservation below).
                item.preferredForwardBufferDuration = Self.startupBufferSeconds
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
            if let item = player.currentItem {
                readyObservation = item.observe(\.status, options: [.new]) { [weak self] item, _ in
                    guard item.status == .readyToPlay else { return }
                    DispatchQueue.main.async { self?.handleItemReady(item) }
                }
                // If a shared (pre-warmed) player is already ready, apply the
                // steady buffer + initial sync seek right away.
                if item.status == .readyToPlay {
                    handleItemReady(item)
                }
            }
            // First-frame signal: AVPlayerLayer.isReadyForDisplay flips to true
            // when the first decoded video frame is on screen.
            firstFrameObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new]) { [weak self] layer, _ in
                guard layer.isReadyForDisplay else { return }
                DispatchQueue.main.async { self?.logFirstFrameIfNeeded() }
            }
            if playerLayer.isReadyForDisplay { logFirstFrameIfNeeded() }
            applyPlayback()
        }

        private func startHealthTimer() {
            guard healthTimer == nil else { return }
            let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
                self?.checkHealth()
            }
            RunLoop.main.add(timer, forMode: .common)
            healthTimer = timer
        }

        private func stopHealthTimer() {
            healthTimer?.invalidate()
            healthTimer = nil
        }

        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var playerRef: AVPlayer? { playerLayer.player }

        private func handleItemReady(_ item: AVPlayerItem) {
            guard item === playerRef?.currentItem else { return }
            if item.preferredForwardBufferDuration != Self.steadyBufferSeconds {
                item.preferredForwardBufferDuration = Self.steadyBufferSeconds
            }
            // A lyric tap may have arrived before AVPlayerItem was ready:
            // apply the newest pending target once, in place of the usual
            // initial position seek, then keep the existing play/pause state.
            if pendingLyricSeekTarget != nil {
                initialSeekDone = true
                performPendingLyricSeekIfPossible()
                if playing { playerRef?.play() }
                return
            }
            guard !initialSeekDone, !loops else { return }
            initialSeekDone = true
            let target = positionProvider()
            guard target > 1.5, target.isFinite else { return }
            let current = item.currentTime().seconds
            if !current.isFinite || abs(current - target) > 1.0 {
                let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
                playerRef?.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600),
                                toleranceBefore: tolerance, toleranceAfter: tolerance)
            }
            if playing { playerRef?.play() }
        }

        // MARK: KTV lyric-tap seek

        /// Applies a lyric-tap request from SwiftUI. If the item is not ready
        /// yet the target is remembered (latest tap wins) and flushed from
        /// `handleItemReady`; if it is ready the seek is performed now. Never
        /// calls play()/pause(): the MV keeps its existing play/pause state.
        func applyLyricSeek(_ request: MusicVideoLyricSeekRequest?) {
            guard let request else {
                pendingLyricSeekTarget = nil
                pendingLyricSeekID = nil
                return
            }
            if let last = lastAppliedLyricSeekID, request.id <= last { return }
            lastAppliedLyricSeekID = request.id
            let safe = request.target.isFinite ? max(0, request.target) : 0
            pendingLyricSeekTarget = safe
            pendingLyricSeekID = request.id
            performPendingLyricSeekIfPossible()
        }

        private func performPendingLyricSeekIfPossible() {
            guard let rawTarget = pendingLyricSeekTarget,
                  let requestID = pendingLyricSeekID,
                  let player = playerRef,
                  let item = player.currentItem,
                  item.status == .readyToPlay else { return }
            let target = clampedLyricSeekTarget(rawTarget, item: item)
            pendingLyricSeekTarget = nil
            pendingLyricSeekID = nil
            // Suppress the 1 Hz health check's immediate re-seek on the same
            // position; it resumes its normal 2.5 s grace afterwards.
            lastDriftSeekAt = CACurrentMediaTime()
            let current = item.currentTime().seconds
            if current.isFinite, abs(current - target) <= 0.5 {
                reportLyricSeekHandled(requestID)
                return
            }
            let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
            player.seek(to: CMTime(seconds: target, preferredTimescale: 600),
                        toleranceBefore: tolerance, toleranceAfter: tolerance)
            reportLyricSeekHandled(requestID)
        }

        private func clampedLyricSeekTarget(_ target: TimeInterval, item: AVPlayerItem) -> TimeInterval {
            let safe = target.isFinite ? max(0, target) : 0
            let itemSeconds = item.duration.seconds
            let assetSeconds = item.asset.duration.seconds
            let duration: TimeInterval
            if itemSeconds.isFinite, itemSeconds > 0 {
                duration = itemSeconds
            } else if assetSeconds.isFinite, assetSeconds > 0 {
                duration = assetSeconds
            } else {
                duration = 0
            }
            guard duration > 0 else { return safe }
            return min(safe, duration)
        }

        private func reportLyricSeekHandled(_ id: Int) {
            let callback = onLyricSeekHandled
            DispatchQueue.main.async { callback(id) }
        }

        private func logFirstFrameIfNeeded() {
            guard !firstFrameLogged, let url = loadedURL else { return }
            firstFrameLogged = true
            let now = CACurrentMediaTime()
            let boot = now - urlStartedAt
            let total = now - sinceRequest
            RunLog.info(.playback, String(format: "KTV MV 首帧可见 起播耗时=%.2fs 进KTV总耗时=%.2fs 画幅=%@ host=%@",
                                          boot, total, aspectFill ? "fill" : "aspect", url.host ?? "-"))
        }

        private func applyPlayback() {
            guard let player = playerRef else { return }
            if playing {
                let target = positionProvider()
                if target > 1.5, !loops, let item = player.currentItem, item.status == .readyToPlay {
                    let current = item.currentTime().seconds
                    if current.isFinite, abs(current - target) > 3.0 {
                        let tolerance = CMTime(seconds: 0.05, preferredTimescale: 600)
                        player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600),
                                    toleranceBefore: tolerance, toleranceAfter: tolerance)
                        // Give the foreground catch-up seek the same 2.5 s
                        // grace as the health timer's drift seek; otherwise the
                        // first 1 Hz tick would seek the same item again with a
                        // tighter tolerance and hitch right after returning.
                        lastDriftSeekAt = CACurrentMediaTime()
                    }
                }
                player.play()
                startHealthTimer()
            } else {
                player.pause()
                stopHealthTimer()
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
            stopHealthTimer()
            readyObservation?.invalidate()
            readyObservation = nil
            firstFrameObservation?.invalidate()
            firstFrameObservation = nil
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
            pendingLyricSeekTarget = nil
            pendingLyricSeekID = nil
            lastAppliedLyricSeekID = nil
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
///
/// Cadence is driven by an 8 Hz main-run-loop Timer, NOT a CADisplayLink: a
/// second display link declaring `4...10 preferred 8` fps participates in
/// ProMotion refresh arbitration and can pull the visible 120 fps lyrics link
/// down to ~30–40 fps on the KTV lyrics page.
final class KTVAmbientFrameSampler {
    private weak var targetImageView: UIImageView?
    private var tickTimer: Timer?
    private weak var weakPlayer: AVPlayer?
    private var observedItem: AVPlayerItem?
    private var output: AVPlayerItemVideoOutput?
    private var lastSampleTime: CFTimeInterval = 0
    private var startedAt: CFTimeInterval = 0
    private var sourceURL: URL?
    private let workQueue = DispatchQueue(label: "coda.ktv.mv.ambient.sample", qos: .utility)
    private let ciContext = CIContext(options: [.cacheIntermediates: false])
    private var sampling = false
    private var lastLoggedCapture: Bool?

    func start(url: URL, imageView: UIImageView) {
        stop()
        sourceURL = url
        targetImageView = imageView
        startedAt = CACurrentMediaTime()
        let timer = Timer(timeInterval: 1.0 / 8.0, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.tick() }
        }
        timer.tolerance = 0.012
        RunLoop.main.add(timer, forMode: .common)
        tickTimer = timer
        if DiagFlags.fpsOverlay {
            RunLog.info(.performance, "[歌词帧率调度] KTV氛围采样=8Hz主线程Timer(非CADisplayLink) 屏幕最高刷新=\(UIScreen.main.maximumFramesPerSecond)Hz 录屏降频=0.35s")
        }
    }

    var isStopped: Bool { tickTimer == nil }

    func stop() {
        tickTimer?.invalidate()
        tickTimer = nil
        if let observedItem, let output { observedItem.remove(output) }
        observedItem = nil
        output = nil
        weakPlayer = nil
        sourceURL = nil
    }

    deinit { tickTimer?.invalidate() }

    private func tick() {
        guard let url = sourceURL else { return }
        let now = CACurrentMediaTime()
        // Don't attach AVPlayerItemVideoOutput during the first ~0.6 s of MV
        // startup: it forces extra pixel-buffer copies on the critical path
        // while AVPlayer is still producing its first frames.
        guard now - startedAt >= 0.6 else { return }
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
        private var playing = false

        func update(url: URL, playing: Bool) {
            if currentURL == url, self.playing == playing { return }
            let urlChanged = currentURL != url
            currentURL = url
            self.playing = playing
            guard playing else {
                sampler.stop()
                return
            }
            guard let imageView else { return }
            // Re-starting on url change or on returning to the foreground
            // creates a fresh sampler/8 Hz main-run-loop timer; hiding or
            // backgrounding stops it completely (no 8 fps wakeups while invisible).
            if urlChanged || sampler.isStopped {
                sampler.start(url: url, imageView: imageView)
            }
        }
    }
}

/// One progressive snapshot of MV lookup results. `isFinal == false` means
/// some branch (e.g. YouTube fallback) is still running.
struct MVLookupProgress: Sendable {
    let candidates: [MVStreamCandidate]
    let isFinal: Bool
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

    static func candidates(for track: Track, knownVID: String? = nil, neteaseMVID: Int = 0,
                           onProgress: (@MainActor @Sendable (MVLookupProgress) -> Void)? = nil) async -> [MVStreamCandidate] {
        let mvid = neteaseMVID > 0 ? neteaseMVID : track.mvID
        return await candidates(title: track.name, artist: track.artistNames, duration: track.duration,
                                neteaseMVID: mvid, track: track, knownVID: knownVID, onProgress: onProgress)
    }

    static func candidates(forMVFeed item: MVFeedItem) async -> [MVStreamCandidate] {
        await candidates(title: item.title, artist: item.artist, duration: item.duration,
                         neteaseMVID: item.neteaseID ?? 0, track: nil, knownVID: item.vid, onProgress: nil)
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

    private enum LookupBranchKind: Sendable { case full, preview }

    private struct LookupBranchOutcome: Sendable {
        let kind: LookupBranchKind
        let source: String
        let list: [MVStreamCandidate]
        let elapsed: TimeInterval
    }

    static func candidates(title: String, artist: String, duration: TimeInterval,
                           neteaseMVID: Int, track: Track?, knownVID: String?,
                           onProgress: (@MainActor @Sendable (MVLookupProgress) -> Void)? = nil) async -> [MVStreamCandidate] {
        var fullList: [MVStreamCandidate] = []
        var previewList: [MVStreamCandidate] = []
        // QQ + NetEase are full-MV sources. Apple is preview-only.
        var fullPending = 2
        var appleDone = false
        var youtubeStarted = false
        var lastEmitted: [MVStreamCandidate] = []
        let startedAt = CACurrentMediaTime()

        func emitProgress(final: Bool) async {
            // Previews are surfaced only when:
            //  • lookup is fully finished, OR
            //  • Apple previews arrived, no full MV has arrived yet, and both
            //    QQ + NetEase have finished without one (at that point only
            //    a YouTube fallback may still be running — weak/rare tracks
            //    still start a clearly labelled preview instead of waiting on
            //    YouTube, and upgrade to full if YouTube returns one).
            // This guarantees a real full MV always wins the first frame when
            // any QQ/NetEase source has one — no preview flash while a full
            // source is still in flight.
            let onlyYouTubePending = fullPending == (youtubeStarted ? 1 : 0)
            let allowPreviews = final || (appleDone && fullList.isEmpty && onlyYouTubePending)
            let snapshot = rank(fullList, previews: allowPreviews ? previewList : [])
            if final || snapshot != lastEmitted {
                lastEmitted = snapshot
                await onProgress?(MVLookupProgress(candidates: snapshot, isFinal: final))
            }
        }

        await withTaskGroup(of: LookupBranchOutcome.self) { group in
            group.addTask {
                let t0 = CACurrentMediaTime()
                let list = await withTimeout(seconds: 5.0) {
                    await qqCandidates(title: title, artist: artist, duration: duration, track: track, knownVID: knownVID)
                } ?? []
                return LookupBranchOutcome(kind: .full, source: "qq", list: list, elapsed: CACurrentMediaTime() - t0)
            }
            group.addTask {
                let t0 = CACurrentMediaTime()
                let list: [MVStreamCandidate] = await withTimeout(seconds: 5.5) { () async -> [MVStreamCandidate] in
                    let fetcher = MotionCoverFetcher(session: MotionCoverFetcher.defaultSession)
                    return await fetcher.neteaseMVCandidates(title: title, artist: artist, duration: duration, mvid: neteaseMVID)
                } ?? []
                return LookupBranchOutcome(kind: .full, source: "netease", list: list, elapsed: CACurrentMediaTime() - t0)
            }
            group.addTask {
                let t0 = CACurrentMediaTime()
                let list: [MVStreamCandidate] = await withTimeout(seconds: 3.5) {
                    await appleMVPreviews(title: title, artist: artist)
                } ?? []
                return LookupBranchOutcome(kind: .preview, source: "apple", list: list, elapsed: CACurrentMediaTime() - t0)
            }

            // Results are consumed in COMPLETION order: the fastest source
            // starts playback without waiting for slower/timed-out branches.
            for await outcome in group {
                switch outcome.kind {
                case .full:
                    fullPending = max(0, fullPending - 1)
                    fullList.append(contentsOf: outcome.list)
                    let fullCount = outcome.list.filter { !$0.isPreview }.count
                    RunLog.info(.playback, String(format: "KTV MV 分支返回 来源=%@ 耗时=%.2fs 候选=%d 全长=%d",
                                                  outcome.source, outcome.elapsed, outcome.list.count, fullCount))
                    await emitProgress(final: false)
                    let hasValidFull = fullList.contains { !$0.isPreview && $0.hasAudio && !$0.isExpired() }
                    if fullPending == 0, !hasValidFull, !youtubeStarted {
                        youtubeStarted = true
                        fullPending += 1
                        group.addTask {
                            let t0 = CACurrentMediaTime()
                            let list = await youtubeFallback(title: title, artist: artist)
                            return LookupBranchOutcome(kind: .full, source: "youtube", list: list, elapsed: CACurrentMediaTime() - t0)
                        }
                    }
                case .preview:
                    appleDone = true
                    previewList = outcome.list
                    RunLog.info(.playback, String(format: "KTV MV 分支返回 来源=apple 耗时=%.2fs 候选=%d(预览)",
                                                  outcome.elapsed, outcome.list.count))
                    await emitProgress(final: false)
                }
            }
        }

        let finalList = rank(fullList, previews: previewList)
        await onProgress?(MVLookupProgress(candidates: finalList, isFinal: true))
        RunLog.info(.playback, String(format: "KTV MV 全部分支完成 总耗时=%.2fs 全长=%d 预览=%d",
                                      CACurrentMediaTime() - startedAt,
                                      finalList.filter { !$0.isPreview }.count,
                                      finalList.filter { $0.isPreview }.count))
        return finalList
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
            let searchStarted = CACurrentMediaTime()
            if mids.isEmpty, let searched = await qqPluginSearchMids(title: title, artist: artist, duration: duration) {
                for mid in searched { addMid(mid) }
            }
            let searchElapsed = CACurrentMediaTime() - searchStarted
            var uniqueMids: [String] = []
            for mid in mids where !uniqueMids.contains(mid) {
                uniqueMids.append(mid)
                if uniqueMids.count >= 2 { break }
            }
            RunLog.info(.playback, String(format: "KTV MV QQ 中点检索 耗时=%.2fs mid数=%d", searchElapsed, uniqueMids.count))
            if !uniqueMids.isEmpty {
                // Resolve up to 2 mids concurrently (get_song_detail + GetMvUrls
                // per mid); first non-empty stream list wins and cancels the other.
                let resolved = await withTaskGroup(of: [MVStreamCandidate].self) { group in
                    for mid in uniqueMids {
                        group.addTask {
                            guard let vid = await MusicVideoLookup.qqTrackMVID(songMid: mid, expectedTitle: title) else { return [] }
                            return await MusicVideoLookup.qqStreams(vid: vid)
                        }
                    }
                    var best: [MVStreamCandidate] = []
                    for await streams in group {
                        if !streams.isEmpty {
                            best = streams
                            group.cancelAll()
                            break
                        }
                    }
                    return best
                }
                out.append(contentsOf: resolved)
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
        // Serial through the shared amp-api gate, first hit wins: two
        // parallel storefront searches per song was part of the burst
        // shape tripping Apple's 429 for the AM plugin.
        for sf in storefronts {
            if Task.isCancelled { return [] }
            guard let json = await AppleCatalogClient.shared.get(
                path: "/v1/catalog/\(sf)/search",
                query: [
                    URLQueryItem(name: "term", value: "\(artist) \(title)"),
                    URLQueryItem(name: "types", value: "music-videos"),
                    URLQueryItem(name: "limit", value: "6"),
                ]
            ) else { continue }
            let found = MVStreamCatalog.parseAppleMVPreviews(json: json, title: title, artist: artist).map { c in
                MVStreamCandidate(url: c.url, isHLS: c.isHLS, source: c.source, qualityLabel: "官方预览片段",
                                  hasAudio: c.hasAudio, isPreview: true, referer: nil, expiresAt: c.expiresAt)
            }
            if !found.isEmpty { return found }
        }
        return []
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
