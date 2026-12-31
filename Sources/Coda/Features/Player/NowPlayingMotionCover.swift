#if os(iOS)
import AVFoundation
import SwiftUI

/// A motion cover on disk and the colour the page continues in below it.
struct MotionCover: Equatable {
    let url: URL
    let base: Color

    /// The video's bottom edge, darkened until white text reads on it.
    /// Never fails a valid remote stream merely because frame 0 could not be
    /// decoded within 1.5s (HLS network seek can exceed that or frame 0 is
    /// black): falls back to the still cover's average colour and lets
    /// `LoopingVideo` stream the URL immediately.
    static func load(_ url: URL, fallbackBase: Color = Color(white: 0.14)) async -> MotionCover? {
        let grabbed: CGImage? = await withTaskGroup(of: CGImage?.self) { group in
            group.addTask {
                let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
                generator.maximumSize = CGSize(width: 240, height: 320)
                return try? await generator.image(at: CMTime(seconds: 0.05, preferredTimescale: 600)).image
            }
            group.addTask {
                try? await Task.sleep(nanoseconds: 1_500_000_000)
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let frame = grabbed else {
                        return MotionCover(url: url, base: fallbackBase)
        }
        let strip = CGRect(x: 0, y: frame.height * 9 / 10, width: frame.width, height: max(1, frame.height / 10))
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let edge = frame.cropping(to: strip),
              let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else {
            return MotionCover(url: url, base: fallbackBase)
        }
        context.interpolationQuality = .medium
        context.draw(edge, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return MotionCover(url: url, base: readable(pixel.prefix(3).map { Double($0) / 255 }))
    }

    /// Average colour of the still artwork scaled to luminance 0.16 (white text safe).
    static func baseColor(from image: PlatformImage?, fallback: Color = Color(white: 0.14)) -> Color {
        guard let image, let cg = image.cgImage else { return fallback }
        var pixel = [UInt8](repeating: 0, count: 4)
        guard let context = CGContext(data: &pixel, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
                                      space: CGColorSpaceCreateDeviceRGB(),
                                      bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return fallback }
        context.draw(cg, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return readable(pixel.prefix(3).map { Double($0) / 255 })
    }

    /// Scales the colour down to a relative luminance of 0.16, where white
    /// text keeps a contrast of 5:1. Darker colours stay as they are.
    static func readable(_ rgb: [Double]) -> Color {
        let linear = rgb.map { pow($0, 2.2) }
        let luminance = 0.2126 * linear[0] + 0.7152 * linear[1] + 0.0722 * linear[2]
        let scale = luminance > 0.16 ? pow(0.16 / luminance, 1 / 2.2) : 1
        return Color(red: rgb[0] * scale, green: rgb[1] * scale, blue: rgb[2] * scale)
    }
}

/// The motion cover of the song that is playing: nil until it is matched and
/// saved, so the page starts with the still cover.
@MainActor
final class MotionCoverModel: ObservableObject {
    @Published private(set) var cover: MotionCover?
    @Published private var isReady = false
    private var album: AlbumRef?
    private let store: MotionCoverStore
    private var candidates: [URL] = []
    private var candidateIndex = 0
    private var fallbackBase: Color = Color(white: 0.14)

    init() { store = .shared }

    /// Runs inside the view's task; a track change cancels the wait, not the
    /// lookup itself. Uses streaming-first `playableCandidates` (no waiting for
    /// a full multi-MB download before showing video) and keeps fallback URLs
    /// for automatic failover when a stream errors out.
    func load(_ track: Track?) async {
        guard let track else { album = nil; candidates = []; return show(nil) }
        let saved = store.cached(for: track)
        album = track.album
        let artworkURL = track.album.picUrl.flatMap { URL(string: $0) }
        let base = MotionCover.baseColor(from: artworkURL.flatMap { ImageCache.shared.cachedImage(for: $0) })
        // Same album advancing to another cut: let player swap in place.
        if let saved, saved == cover?.url, candidates.contains(saved) { return }
        candidates = []
        candidateIndex = 0
        show(nil)
        if saved == nil {
            // Debounce skipping through songs without hammering catalogs.
            do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
        }
        let found = await store.playableCandidates(for: track)
        guard !Task.isCancelled, album == track.album, !found.isEmpty else { return }
        candidates = found
        candidateIndex = 0
        fallbackBase = base
        // Mount LoopingVideo immediately for streaming playback — never block
        // first video frame behind a serial 1.5s frame-extraction pass. Still
        // cover stays visible underneath until LoopingVideo's first frame is ready.
        show(MotionCover(url: found[0], base: base))
    }

    /// Called by `LoopingVideo` when the current stream fails to start or stalls.
    /// Advances to the next verified candidate URL at most once per stream.
    func advanceCandidate() {
        guard candidateIndex + 1 < candidates.count else {
            RunLog.warning(.playback, "动态封面全部候选播放失败，保留静态封面")
            return
        }
        candidateIndex += 1
        let next = candidates[candidateIndex]
        let base = fallbackBase
        show(MotionCover(url: next, base: base))
    }

    /// Whether the video can stand in for this song's cover right now; false
    /// for the moment between a track change and the lookup it starts.
    func isReady(for track: Track?) -> Bool {
        isReady && cover != nil && album != nil && album == track?.album
    }

    func markReady(_ cover: MotionCover) {
        if self.cover == cover { isReady = true }
    }

    /// Whether the loaded cover belongs to this track's album, ready or not.
    func isFor(_ track: Track?) -> Bool {
        cover != nil && album != nil && album == track?.album
    }

    private func show(_ cover: MotionCover?) {
        guard self.cover != cover else { return }
        isReady = false
        self.cover = cover
    }
}

/// Motion artwork across the top of the page, dissolving into its own colour
/// behind the song title and the controls.
struct NowPlayingMotionCover: View {
    let cover: MotionCover
    @State private var videoReady = false
    let playing: Bool
    /// KTV keeps the picture in the upper-middle of the page with the
    /// lyrics below it, instead of the artwork page's full 3:4 header.
    var heightFraction: CGFloat = 1
    let onReady: () -> Void
    var onFailure: () -> Void = {}

    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            // Apple's phone cut is 3:4; a square video is cropped to it.
            let height = min(width * 4 / 3, geometry.size.height * heightFraction)
            ZStack(alignment: .top) {
                // Full-height artwork page dissolves into the cover's own
                // colour. KTV (heightFraction < 1) sits over the page's
                // blurred ambient copy of the picture instead, so a solid
                // base here would cut the page into bands — leave it clear
                // and let the blurred continuation show through.
                if heightFraction >= 1 {
                    // Keep clear until the video's first frame renders so the
                    // still artwork underneath shows through with zero flash.
                    cover.base.opacity(videoReady ? 1 : 0)
                }
                LoopingVideo(url: cover.url, playing: playing,
                             onReady: { videoReady = true; onReady() }, onFailure: onFailure)
                    .frame(width: width, height: height)
                    .mask {
                        LinearGradient(stops: [.init(color: .black, location: 0.58),
                                               .init(color: .black.opacity(0.82), location: 0.70),
                                               .init(color: .black.opacity(0.28), location: 0.85),
                                               .init(color: .clear, location: 0.97)],
                                       startPoint: .top, endPoint: .bottom)
                    }
                // Status bar and grabber stay visible on a bright video.
                LinearGradient(colors: [.black.opacity(0.28), .clear], startPoint: .top, endPoint: .bottom)
                    .frame(height: 110)
            }
        }
        .ignoresSafeArea()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

/// The tall motion artwork filling the album header's artwork frame
/// (`AMDetailHeader` sizes it and lays the gradients and title over it).
/// Pauses with the app; leaving the page dismantles the player.
struct AlbumMotionCover: View {
    let cover: MotionCover
    @Environment(\.scenePhase) private var scenePhase
    @State private var ready = false

    var body: some View {
        ZStack {
            cover.base
            LoopingVideo(url: cover.url, playing: scenePhase == .active, onReady: { ready = true })
                .opacity(ready ? 1 : 0)
                .animation(.easeInOut(duration: 0.45), value: ready)
        }
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }
}

struct LoopingVideo: UIViewRepresentable {
    let url: URL
    let playing: Bool
    let onReady: () -> Void
    var onFailure: () -> Void = {}

    func makeUIView(context: Context) -> LoopingVideoView { LoopingVideoView(url: url) }

    func updateUIView(_ view: LoopingVideoView, context: Context) {
        view.onReady = onReady
        view.onFailure = onFailure
        view.updateURLIfNeeded(url)
        view.playing = playing
    }

    static func dismantleUIView(_ view: LoopingVideoView, coordinator: ()) { view.stop() }
}

/// A silent looping video that keeps out of the app's own playback: no sound,
/// no AirPlay video, and no hold on the screen's auto-lock.
final class LoopingVideoView: UIView {
    override static var layerClass: AnyClass { AVPlayerLayer.self }

    var onReady: () -> Void = {}
    var onFailure: () -> Void = {}
    var playing = false { didSet { if playing != oldValue { apply() } } }

    private let player = AVQueuePlayer()
    private var looper: AVPlayerLooper?
    private var readiness: NSKeyValueObservation?
    private var activation: NSObjectProtocol?
    private var failureTimer: Timer?
    private var currentURL: URL
    private var urlStartedAt = CACurrentMediaTime()
    private var reportedFailure = false
    private var reportedReadyForCurrentURL = false

    init(url: URL) {
        currentURL = url
        super.init(frame: .zero)
        player.isMuted = true
        player.allowsExternalPlayback = false
        player.preventsDisplaySleepDuringVideoPlayback = false
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        player.automaticallyWaitsToMinimizeStalling = true
        attach(url: url)
        let layer = layer as! AVPlayerLayer
        layer.videoGravity = .resizeAspectFill
        layer.player = player
        readiness = layer.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self] layer, _ in
            guard layer.isReadyForDisplay else { return }
            DispatchQueue.main.async {
                self?.reportedFailure = false
                self?.reportReadyOnce()
            }
        }
        activation = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification, object: nil, queue: .main) { [weak self] _ in
            self?.apply()
        }
    }

    /// The 1 Hz health check only needs to run while the video is actually
    /// requested to play. Starting it unconditionally left a main-run-loop
    /// timer waking once a second for every paused/backgrounded cover.
    private func startHealthTimer() {
        guard failureTimer == nil else { return }
        let timer = Timer(timeInterval: 1.0, repeats: true) { [weak self] _ in
            self?.checkHealth()
        }
        RunLoop.main.add(timer, forMode: .common)
        failureTimer = timer
    }

    private func stopHealthTimer() {
        failureTimer?.invalidate()
        failureTimer = nil
    }

@available(*, unavailable) required init?(coder: NSCoder) { fatalError() }

    deinit {
        failureTimer?.invalidate()
        if let activation { NotificationCenter.default.removeObserver(activation) }
    }

    private func attach(url: URL) {
        reportedReadyForCurrentURL = false
        looper?.disableLooping()
        player.removeAllItems()
        reportedFailure = false
        urlStartedAt = CACurrentMediaTime()
        let headers: [String: String] = ["User-Agent": "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15"]
        let asset = AVURLAsset(url: url, options: ["AVURLAssetHTTPHeaderFieldsKey": headers])
        looper = AVPlayerLooper(player: player, templateItem: AVPlayerItem(asset: asset))
    }

    func updateURLIfNeeded(_ url: URL) {
        guard url != currentURL else { return }
        currentURL = url
        attach(url: url)
        apply()
    }

    private func reportReadyOnce() {
        guard !reportedReadyForCurrentURL else { return }
        reportedReadyForCurrentURL = true
        onReady()
    }

    private func checkHealth() {
        guard playing, !reportedFailure else { return }
        if !reportedReadyForCurrentURL, (layer as? AVPlayerLayer)?.isReadyForDisplay == true {
            reportReadyOnce()
        }
        if player.currentItem?.status == .failed || player.error != nil {
            reportFailure()
            return
        }
        let layer = layer as! AVPlayerLayer
        if !layer.isReadyForDisplay, CACurrentMediaTime() - urlStartedAt > 10 {
            reportFailure()
        }
    }

    private func reportFailure() {
        reportedFailure = true
        let callback = onFailure
        DispatchQueue.main.async { callback() }
    }

    private func apply() {
        if playing {
            // playing flips at scenePhase (foregroundInactive) and the
            // didBecomeActive observer calls apply() again a moment later.
            // Only start from paused so the foreground return does not issue a
            // duplicate play() to the video pipeline.
            if player.timeControlStatus == .paused {
                player.play()
            }
            startHealthTimer()
        } else {
            player.pause()
            stopHealthTimer()
        }
    }

    func stop() {
        stopHealthTimer()
        looper?.disableLooping()
        player.pause()
        player.removeAllItems()
        (layer as? AVPlayerLayer)?.player = nil
    }
}
#endif
