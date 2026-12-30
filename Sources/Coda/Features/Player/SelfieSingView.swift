#if os(iOS)
import AVFoundation
import Photos
import SwiftUI
import UIKit

/// Apple Music Sing / 自拍自唱, Coda's version: the front camera fills
/// the screen, song info sits lower-left, transparent lyrics overlay the
/// bottom, with a red record button and the vocal level capsule.
/// Recording captures camera + mic (the song reaches the mic through the
/// speaker, karaoke-style; with headphones only the voice is recorded)
/// and saves to Photos. Nothing is uploaded; leaving releases the camera.
struct SelfieSingView: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = SingCameraModel()
    @State private var recordingStartedAt: Date?
    @State private var recordPulse = false
    @State private var countdown: Int?
    @State private var countdownTask: Task<Void, Never>?

    var body: some View {
        ZStack(alignment: .top) {
            cameraPreview
            // Readability gradient only; the lyrics themselves are
            // transparent over the picture.
            LinearGradient(stops: [.init(color: .clear, location: 0.45),
                                   .init(color: .black.opacity(0.45), location: 0.72),
                                   .init(color: .black.opacity(0.78), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .ignoresSafeArea()
                .allowsHitTesting(false)
            VStack(spacing: 0) {
                Spacer()
                SingOverlayLyrics()
                bottomBar
            }
            closeButton
            if camera.isComposing {
                VStack(spacing: 14) {
                    ProgressView(value: camera.composeProgress)
                        .progressViewStyle(.linear)
                        .tint(.white)
                        .frame(width: 220)
                    Text("正在合成歌词 \(Int(camera.composeProgress * 100))%\n合成完自动保存到相册")
                        .font(.subheadline.weight(.semibold))
                        .multilineTextAlignment(.center)
                        .foregroundStyle(.white)
                }
                .padding(24)
                .background(.black.opacity(0.55), in: RoundedRectangle(cornerRadius: 20, style: .continuous))
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .transition(.opacity)
            }
            if let countdown {
                // 3-2-1 before recording starts; tapping the record
                // button again (or closing) cancels it.
                Text("\(countdown)")
                    .font(.system(size: 120, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                    .shadow(color: .black.opacity(0.45), radius: 18, y: 6)
                    .id(countdown)
                    .transition(.scale(scale: 1.6).combined(with: .opacity))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .allowsHitTesting(false)
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .task {
            // Entering selfie-sing pauses the song where it is; it only
            // plays again once recording actually starts.
            if player.isPlaying { player.togglePlayPause() }
            await camera.start()
        }
        .onDisappear {
            countdownTask?.cancel()
            countdownTask = nil
            countdown = nil
            camera.stop()
        }
        .onChange(of: camera.isRecording) { recording in
            recordingStartedAt = recording ? Date() : nil
            if recording {
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                    recordPulse = true
                }
            } else {
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    recordPulse = false
                }
            }
        }
    }

    @ViewBuilder
    private var cameraPreview: some View {
        ZStack {
            Color.black
            if camera.permissionDenied {
                VStack(spacing: 10) {
                    Image(systemName: "video.slash")
                        .font(.system(size: 34, weight: .light))
                    Text("需要相机和麦克风权限才能自拍自唱")
                        .font(.subheadline)
                    Text("在系统设置中允许 Coda 使用相机与麦克风")
                        .font(.caption)
                        .foregroundStyle(.white.opacity(0.6))
                }
                .foregroundStyle(.white.opacity(0.85))
                .padding(.bottom, 220)
            } else {
                SingCameraPreview(session: camera.session)
            }
        }
        .ignoresSafeArea()
    }

    private var closeButton: some View {
        HStack {
            Button { dismiss() } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .background(.white.opacity(0.16), in: Circle())
                    .contentShape(Circle())
            }
            .accessibilityLabel("关闭自拍自唱")
            Spacer()
            if camera.isRecording, let recordingStartedAt {
                TimelineView(.periodic(from: recordingStartedAt, by: 1)) { context in
                    Text(Self.elapsed(from: recordingStartedAt, to: context.date))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 7)
                        .background(.red.opacity(0.85), in: Capsule())
                }
                .transition(.move(edge: .top).combined(with: .opacity)
                    .combined(with: .scale(scale: 0.8, anchor: .topTrailing)))
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 64)
        .animation(.spring(response: 0.45, dampingFraction: 0.82), value: camera.isRecording)
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
    }

    private var bottomBar: some View {
        ZStack {
            recordButton
            HStack(alignment: .bottom) {
                if let recording = camera.lastRecording {
                    ShareLink(item: recording) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.system(size: 19, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: 52, height: 52)
                            .background(.white.opacity(0.16), in: Circle())
                            .contentShape(Circle())
                    }
                    .accessibilityLabel("分享录制的视频")
                }
                Spacer()
                vocalCapsule
            }
        }
        .padding(.horizontal, 24)
        .padding(.bottom, 36)
        .padding(.top, 8)
    }

    private var recordButton: some View {
        Button {
            if camera.isRecording {
                // Stop: pause the song again where it is; the finished
                // video (with lyrics burned in) saves to Photos.
                camera.stopRecording()
                if player.isPlaying { player.togglePlayPause() }
            } else if countdown != nil {
                countdownTask?.cancel()
                countdownTask = nil
                withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                    countdown = nil
                }
            } else {
                // 3-second countdown, then recording and playback start
                // together from the paused position.
                countdownTask?.cancel()
                countdownTask = Task { @MainActor in
                    for value in [3, 2, 1] {
                        withAnimation(.spring(response: 0.45, dampingFraction: 0.7)) {
                            countdown = value
                        }
                        try? await Task.sleep(for: .seconds(1))
                        if Task.isCancelled { return }
                    }
                    withAnimation(.spring(response: 0.4, dampingFraction: 0.8)) {
                        countdown = nil
                    }
                    camera.startRecording(overlay: recordingOverlayContext)
                    if !player.isPlaying { player.togglePlayPause() }
                }
            }
        } label: {
            ZStack {
                // Breathing halo while recording, like the iOS camera.
                Circle()
                    .stroke(.red.opacity(camera.isRecording ? 0.55 : 0), lineWidth: 3)
                    .frame(width: 92, height: 92)
                    .scaleEffect(camera.isRecording ? (recordPulse ? 1.16 : 1.02) : 0.92)
                    .opacity(camera.isRecording ? 1 : 0)
                Circle()
                    .stroke(.white.opacity(0.45), lineWidth: 5)
                    .frame(width: 78, height: 78)
                // One shape morphs circle -> rounded square with a spring,
                // instead of swapping two unrelated glyphs.
                RoundedRectangle(cornerRadius: camera.isRecording ? 9 : 32, style: .continuous)
                    .fill(.red)
                    .frame(width: camera.isRecording ? 34 : 64,
                           height: camera.isRecording ? 34 : 64)
                    .shadow(color: .red.opacity(camera.isRecording ? 0.55 : 0.25),
                            radius: camera.isRecording ? 14 : 6, y: 2)
            }
            .frame(width: 96, height: 96)
            .contentShape(Circle())
            .animation(.spring(response: 0.42, dampingFraction: 0.72), value: camera.isRecording)
        }
        .buttonStyle(RecordButtonStyle())
        .disabled(camera.permissionDenied || camera.isComposing)
        .accessibilityLabel(camera.isRecording ? "停止录制" : "开始录制")
    }

    private var vocalCapsule: some View {
        VocalLevelCapsule()
            .environmentObject(player)
    }

    /// The overlay as it stands when recording starts, so the exported
    /// video burns in the same song info and synced lyrics.
    private var recordingOverlayContext: SingRecordingOverlayContext? {
        guard let track = player.currentTrack else { return nil }
        let timeline = player.lyrics?.synchronizedLines ?? []
        let lines: [(start: TimeInterval, end: TimeInterval, text: String, translation: String?)] =
            timeline.enumerated().compactMap { index, line in
                let text = line.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !text.isEmpty else { return nil }
                let next = timeline.indices.contains(index + 1) ? timeline[index + 1].time : nil
                let end = line.duration.map { line.time + $0 } ?? next ?? (line.time + 5)
                return (start: line.time, end: max(end, line.time + 0.4),
                        text: text, translation: line.translation)
            }
        return SingRecordingOverlayContext(
            title: track.name,
            artist: track.artistNames,
            coverURL: track.album.picUrl?.resizedImageURL(192),
            lines: lines,
            startPosition: player.livePlaybackTime + player.lyricsTimeOffset)
    }
}


/// The shared overlay layout of Selfie Sing and the KTV lyrics style:
/// cover + title lower-left, transparent synced lyrics over the picture
/// (text shadow, no panel), current line highlighted. Font size follows
/// the … menu's lyric size step.
struct SingOverlayLyrics: View {
    @EnvironmentObject private var player: PlayerService
    @ObservedObject private var settings = SettingsManager.shared
    var lyricsHeight: CGFloat = 240
    /// KTV already shows the song over the big picture at the top, so it
    /// hides this second copy; Selfie Sing keeps it.
    var showsTrackHeader = true
    /// KTV mode: drop the extra SwiftUI shadow compositor pass over the Metal
    /// lyric surface and rely on MelismaKit's built-in Metal edge fades instead
    /// of an outer SwiftUI `.mask`. Word highlight, row spring/blur and backdrop
    /// effects are all preserved. Selfie Sing keeps its original look (false).
    var nativeEdgeFadeOnly: Bool = false

    var body: some View {
        Group {
            if nativeEdgeFadeOnly {
                column
            } else {
                column.shadow(color: .black.opacity(0.55), radius: 8, y: 2)
            }
        }
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 10) {
            if showsTrackHeader { trackHeader }
            lyrics
        }
    }

    private var trackHeader: some View {
        HStack(spacing: 14) {
            CachedAsyncImage(url: player.currentTrack?.album.picUrl?.resizedImageURL(192), animated: false)
                .frame(width: 56, height: 56)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 3) {
                Text(player.currentTrack?.name ?? "")
                    .font(.title3.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                Text(player.currentTrack?.artistNames ?? "")
                    .font(.subheadline)
                    .foregroundStyle(.white.opacity(0.65))
                    .lineLimit(1)
            }
            Spacer()
        }
        .padding(.horizontal, max(20, settings.lyricsHorizontalPadding))
    }

    private var lyrics: some View {
        // Same MelismaKit rendering as the main lyrics page — word sweep,
        // row blur/scale/spring transitions — in its transparent overlay
        // variant, so sing-along lyrics move exactly like the outside ones.
        Group {
            if let lyrics = player.lyrics, !lyrics.isEmpty {
                MelismaLyricsColumn(lyrics: lyrics, overlayStyle: true, edgeFadeCompact: nativeEdgeFadeOnly)
                    .id(player.currentTrack?.id)
            } else {
                Text("暂无歌词")
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.white.opacity(0.5))
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    .padding(.horizontal, settings.lyricsHorizontalPadding)
                    .padding(.top, 18)
            }
        }
        .frame(height: lyricsHeight)
        .transition(.opacity)
    }

}

/// Press feedback for the record button: quick squash, springy release.
private struct RecordButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.88 : 1)
            .animation(.spring(response: 0.32, dampingFraction: 0.62),
                       value: configuration.isPressed)
    }
}

/// Front camera + mic capture for Selfie Sing. The session runs only
/// while the page is on screen; recording switches the audio session to
/// play-and-record and restores playback-only afterwards.
@MainActor
final class SingCameraModel: NSObject, ObservableObject {
    @Published private(set) var permissionDenied = false
    @Published private(set) var isRecording = false
    @Published private(set) var lastRecording: URL?
    /// Lyric burn-in in flight; the view shows progress and the
    /// record button stays disabled until the composed video (or a
    /// loud failure) lands. Nothing is saved to Photos before this
    /// finishes, so a lyric-less original can never pose as the
    /// finished product.
    @Published private(set) var isComposing = false
    @Published private(set) var composeProgress: Double = 0
    private var composeTask: Task<Void, Never>?
    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    /// A composition interrupted by background-time expiry; retried
    /// when the app returns to the foreground.
    private var pendingComposition: (source: URL, overlay: SingRecordingOverlayContext)?
    private var foregroundObserver: NSObjectProtocol?

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "coda.selfie-sing.camera")
    private let movieOutput = AVCaptureMovieFileOutput()
    private var configured = false
    private var sessionCategoryChanged = false
    private var overlayContext: SingRecordingOverlayContext?

    func start() async {
        let cameraOK = await Self.request(.video)
        let micOK = await Self.request(.audio)
        guard cameraOK, micOK else {
            permissionDenied = true
            return
        }
        permissionDenied = false
        // Own the audio session explicitly: playAndRecord routed to the
        // speaker, set up once when the page opens (the song is paused
        // then), so neither the preview nor recording start has to
        // switch categories mid-playback and interrupt the song.
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .default,
                                         options: [.defaultToSpeaker, .allowBluetoothA2DP])
            try audioSession.setActive(true)
            sessionCategoryChanged = true
        } catch {
            ToastCenter.shared.show("无法开启麦克风录制")
        }
        queue.async { [self] in
            if !configured { configure() }
            if !session.isRunning { session.startRunning() }
        }
    }

    func stop() {
        if isRecording { movieOutput.stopRecording() }
        queue.async { [self] in
            if session.isRunning { session.stopRunning() }
        }
        restoreAudioSession()
    }

    func stopRecording() {
        if isRecording { movieOutput.stopRecording() }
    }

    func startRecording(overlay: SingRecordingOverlayContext?) {
        guard configured, !isRecording else { return }
        overlayContext = overlay
        // The audio session was configured when the page opened; starting
        // the movie output must not reconfigure it and interrupt playback.
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("coda-sing-\(Int(Date().timeIntervalSince1970)).mov")
        if let connection = movieOutput.connection(with: .video) {
            if connection.isVideoMirroringSupported { connection.isVideoMirrored = true }
            if #available(iOS 17.0, *), connection.isVideoRotationAngleSupported(90) {
                connection.videoRotationAngle = 90
            } else if connection.isVideoOrientationSupported {
                connection.videoOrientation = .portrait
            }
        }
        movieOutput.startRecording(to: url, recordingDelegate: self)
    }

    private func restoreAudioSession() {
        guard sessionCategoryChanged else { return }
        sessionCategoryChanged = false
        let mixing = SettingsManager.shared.mixWithOtherApps
        try? AVAudioSession.sharedInstance().setCategory(
            .playback, mode: .default,
            policy: mixing ? .default : .longFormAudio,
            options: mixing ? .mixWithOthers : [])
        try? AVAudioSession.sharedInstance().setActive(true)
    }

    private static func request(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }

    private func configure() {
        // Otherwise starting capture reconfigures the app audio session
        // on its own and interrupts/ducks the song.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        session.sessionPreset = .high
        if let camera = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front),
           let input = try? AVCaptureDeviceInput(device: camera),
           session.canAddInput(input) {
            session.addInput(input)
        }
        if let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic),
           session.canAddInput(input) {
            session.addInput(input)
        }
        if session.canAddOutput(movieOutput) {
            session.addOutput(movieOutput)
        }
        session.commitConfiguration()
        configured = true
    }


    private func composeAndSave(source: URL, overlay: SingRecordingOverlayContext) {
        isComposing = true
        composeProgress = 0
        ToastCenter.shared.show("正在合成歌词，合成完自动保存到相册…")
        // Switching to Photos right after stopping used to suspend
        // the export; it then failed and the lyric-less original got
        // saved. A background task buys the export time to finish;
        // if even that expires, cancel and keep the job pending.
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(
            withName: "coda-sing-compose") { [weak self] in
            Task { @MainActor in self?.composeTask?.cancel() }
        }
        composeTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await SingRecordingComposer.compose(
                videoAt: source, overlay: overlay) { [weak self] value in
                self?.composeProgress = value
            }
            self.isComposing = false
            if self.backgroundTaskID != .invalid {
                UIApplication.shared.endBackgroundTask(self.backgroundTaskID)
                self.backgroundTaskID = .invalid
            }
            switch outcome {
            case .composed(let url):
                self.pendingComposition = nil
                self.lastRecording = url
                self.saveToPhotos(url)
            case .cancelled:
                self.pendingComposition = (source, overlay)
                self.lastRecording = source
                ToastCenter.shared.show("合成被系统暂停，回到 CHE Music 后继续合成")
                self.observeForegroundForPendingComposition()
            case .failed:
                self.pendingComposition = nil
                self.lastRecording = source
                ToastCenter.shared.show("歌词合成失败，已保存无歌词原视频")
                self.saveToPhotos(source)
            }
        }
    }

    private func observeForegroundForPendingComposition() {
        guard foregroundObserver == nil else { return }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil, queue: .main) { [weak self] _ in
            Task { @MainActor in
                guard let self, let pending = self.pendingComposition,
                      !self.isComposing else { return }
                self.pendingComposition = nil
                self.composeAndSave(source: pending.source, overlay: pending.overlay)
            }
        }
    }

    private func saveToPhotos(_ url: URL) {
        PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
            guard status == .authorized || status == .limited else {
                Task { @MainActor in ToastCenter.shared.show("没有相册权限，视频未保存，可用分享按钮导出") }
                return
            }
            PHPhotoLibrary.shared().performChanges {
                PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            } completionHandler: { success, _ in
                Task { @MainActor in
                    ToastCenter.shared.show(success ? "已保存到相册" : "保存到相册失败，可用分享按钮导出")
                }
            }
        }
    }
}

extension SingCameraModel: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didStartRecordingTo fileURL: URL,
                                from connections: [AVCaptureConnection]) {
        Task { @MainActor in self.isRecording = true }
    }

    nonisolated func fileOutput(_ output: AVCaptureFileOutput, didFinishRecordingTo outputFileURL: URL,
                                from connections: [AVCaptureConnection], error: Error?) {
        Task { @MainActor in
            self.isRecording = false
            guard error == nil else {
                ToastCenter.shared.show("录制失败")
                return
            }
            // Burn the lyrics overlay in, then save. The original is
            // only saved on an outright composition failure (with a
            // clear toast); if background time runs out mid-export
            // the job stays pending and resumes in the foreground
            // instead of saving the lyric-less take.
            let overlay = self.overlayContext
            self.overlayContext = nil
            if let overlay, !overlay.lines.isEmpty {
                self.composeAndSave(source: outputFileURL, overlay: overlay)
            } else {
                self.lastRecording = outputFileURL
                self.saveToPhotos(outputFileURL)
            }
        }
    }
}

private struct SingCameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context: Context) -> PreviewView {
        let view = PreviewView()
        view.previewLayer.session = session
        view.previewLayer.videoGravity = .resizeAspectFill
        if let connection = view.previewLayer.connection, connection.isVideoMirroringSupported {
            connection.automaticallyAdjustsVideoMirroring = false
            connection.isVideoMirrored = true
        }
        return view
    }

    func updateUIView(_ view: PreviewView, context: Context) {}

    final class PreviewView: UIView {
        override static var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
    }
}
#endif
