#if os(iOS)
import AVFoundation
import Photos
import SwiftUI

/// Apple Music Sing / 自拍自唱, Coda's version: front-camera preview over
/// the top half, synced lyrics below, a red record button, and the vocal
/// level capsule at the bottom right. Recording captures camera + mic
/// (the song reaches the mic through the speaker, karaoke-style; with
/// headphones only the voice is recorded) and saves to Photos. Nothing
/// is uploaded; leaving the page releases the camera.
struct SelfieSingView: View {
    @EnvironmentObject private var player: PlayerService
    @Environment(\.dismiss) private var dismiss
    @StateObject private var camera = SingCameraModel()
    @State private var recordingStartedAt: Date?

    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .top) {
                background
                cameraPreview(height: geometry.size.height * 0.52)
                VStack(spacing: 0) {
                    Spacer()
                        .frame(height: geometry.size.height * 0.50)
                    trackHeader
                    lyrics
                    bottomBar
                }
                closeButton
            }
        }
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        .task { await camera.start() }
        .onDisappear { camera.stop() }
        .onChange(of: camera.isRecording) { recording in
            recordingStartedAt = recording ? Date() : nil
        }
    }

    private var background: some View {
        ZStack {
            Color.black
            if let url = player.currentTrack?.album.picUrl?.resizedImageURL(768) {
                CachedAsyncImage(url: url, animated: false)
                    .blur(radius: 60)
                    .opacity(0.55)
            }
            LinearGradient(stops: [.init(color: .clear, location: 0.42),
                                   .init(color: .black.opacity(0.55), location: 0.62),
                                   .init(color: .black.opacity(0.88), location: 1)],
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func cameraPreview(height: CGFloat) -> some View {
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
                .padding(.top, 60)
            } else {
                SingCameraPreview(session: camera.session)
            }
            // Dissolve the preview's bottom edge into the lyrics area.
            LinearGradient(stops: [.init(color: .clear, location: 0.72),
                                   .init(color: .black.opacity(0.85), location: 1)],
                           startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipped()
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
            }
        }
        .padding(.horizontal, 20)
        .padding(.top, 64)
    }

    private static func elapsed(from start: Date, to now: Date) -> String {
        let seconds = max(0, Int(now.timeIntervalSince(start)))
        return String(format: "%d:%02d", seconds / 60, seconds % 60)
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
        .padding(.horizontal, 24)
    }

    private var lyrics: some View {
        let lines = (player.lyrics?.synchronizedLines ?? []).filter {
            !$0.text.trimmingCharacters(in: .whitespaces).isEmpty
        }
        return TimelineView(.periodic(from: .now, by: 0.25)) { _ in
            let time = player.livePlaybackTime
            let current = lines.lastIndex(where: { $0.time <= time }) ?? -1
            ScrollViewReader { proxy in
                ScrollView(showsIndicators: false) {
                    VStack(alignment: .leading, spacing: 14) {
                        ForEach(Array(lines.enumerated()), id: \.element.id) { index, line in
                            Text(line.text)
                                .font(.system(size: index == current ? 30 : 26, weight: .bold))
                                .foregroundStyle(.white.opacity(index == current ? 1 : 0.38))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .id(line.id)
                                .onTapGesture { player.seek(to: line.time) }
                        }
                        if lines.isEmpty {
                            Text("暂无歌词")
                                .font(.title3.weight(.semibold))
                                .foregroundStyle(.white.opacity(0.5))
                        }
                    }
                    .padding(.horizontal, 24)
                    .padding(.vertical, 18)
                }
                .onChange(of: current) { index in
                    guard lines.indices.contains(index) else { return }
                    withAnimation(.easeInOut(duration: 0.35)) {
                        proxy.scrollTo(lines[index].id, anchor: .center)
                    }
                }
            }
        }
        .frame(maxHeight: .infinity)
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
            camera.toggleRecording(wasPlaying: player.isPlaying) { [weak player] in
                // Switching the audio session for the mic can pause the
                // engine; bring the song back if it was playing.
                if let player, !player.isPlaying { player.togglePlayPause() }
            }
        } label: {
            ZStack {
                Circle()
                    .stroke(.white.opacity(0.45), lineWidth: 5)
                    .frame(width: 78, height: 78)
                if camera.isRecording {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(.red)
                        .frame(width: 34, height: 34)
                } else {
                    Circle()
                        .fill(.red)
                        .frame(width: 64, height: 64)
                }
            }
            .contentShape(Circle())
        }
        .disabled(camera.permissionDenied)
        .accessibilityLabel(camera.isRecording ? "停止录制" : "开始录制")
    }

    /// The vertical vocal capsule from the Apple Music layout: drag to
    /// set how much of the original singer stays in the mix.
    private var vocalCapsule: some View {
        let height: CGFloat = 116
        return VStack(spacing: 6) {
            Text("\(Int((player.vocalLevel * 100).rounded()))%")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white.opacity(0.85))
            ZStack(alignment: .bottom) {
                Capsule()
                    .fill(.white.opacity(0.28))
                Capsule()
                    .fill(.white)
                    .frame(height: max(52, height * CGFloat(player.vocalLevel)))
                Image(systemName: "music.mic")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(player.vocalLevel > 0.12 ? .black.opacity(0.65) : .white.opacity(0.85))
                    .padding(.bottom, 13)
            }
            .frame(width: 54, height: height)
            .contentShape(Capsule())
            .gesture(
                DragGesture(minimumDistance: 0)
                    .onChanged { value in
                        let level = 1 - value.location.y / height
                        player.vocalLevel = Float(min(1, max(0, level)))
                    }
            )
            .accessibilityLabel("原唱人声大小")
            .accessibilityValue("\(Int((player.vocalLevel * 100).rounded()))%")
        }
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

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "coda.selfie-sing.camera")
    private let movieOutput = AVCaptureMovieFileOutput()
    private var configured = false
    private var sessionCategoryChanged = false
    private var resumePlayback: (() -> Void)?

    func start() async {
        let cameraOK = await Self.request(.video)
        let micOK = await Self.request(.audio)
        guard cameraOK, micOK else {
            permissionDenied = true
            return
        }
        permissionDenied = false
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

    func toggleRecording(wasPlaying: Bool, resumePlayback: @escaping () -> Void) {
        if isRecording {
            movieOutput.stopRecording()
            return
        }
        guard configured else { return }
        self.resumePlayback = wasPlaying ? resumePlayback : nil
        do {
            let audioSession = AVAudioSession.sharedInstance()
            try audioSession.setCategory(.playAndRecord, mode: .videoRecording,
                                         options: [.defaultToSpeaker, .allowBluetooth])
            try audioSession.setActive(true)
            sessionCategoryChanged = true
        } catch {
            ToastCenter.shared.show("无法开启麦克风录制")
            return
        }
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
        // Give the category switch a beat, then restart the song if the
        // switch paused it.
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(350))
            self?.resumePlayback?()
        }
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
        resumePlayback?()
        resumePlayback = nil
    }

    private static func request(_ type: AVMediaType) async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: type) {
        case .authorized: return true
        case .notDetermined: return await AVCaptureDevice.requestAccess(for: type)
        default: return false
        }
    }

    private func configure() {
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
            self.restoreAudioSession()
            guard error == nil else {
                ToastCenter.shared.show("录制失败")
                return
            }
            self.lastRecording = outputFileURL
            self.saveToPhotos(outputFileURL)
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
