#if os(iOS)
import AVFoundation
import UIKit

/// What the selfie-sing overlay showed while recording, captured at the
/// moment recording starts so the exported video can burn in the same
/// song info and synced lyrics the singer saw.
struct SingRecordingOverlayContext {
    let title: String
    let artist: String
    let coverURL: URL?
    /// (start, end, text, translation) on the song timeline.
    let lines: [(start: TimeInterval, end: TimeInterval, text: String, translation: String?)]
    /// Song position when recording started; lyric times shift by this.
    let startPosition: TimeInterval
}

/// Burns the sing-along overlay (song info + line-by-line highlighted
/// lyrics over a bottom gradient) into a recorded selfie video.
enum SingRecordingComposer {
    enum Outcome {
        case composed(URL)
        /// Export was cancelled (e.g. background time ran out); the
        /// caller keeps the job pending and retries in the foreground
        /// instead of saving the lyric-less original as the result.
        case cancelled
        case failed
    }

    static func compose(videoAt source: URL,
                        overlay: SingRecordingOverlayContext,
                        progress: @escaping @MainActor (Double) -> Void = { _ in }) async -> Outcome {
        let asset = AVURLAsset(url: source)
        do {
            let duration = try await asset.load(.duration)
            guard duration.seconds > 0.5,
                  let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
                return .failed
            }
            let naturalSize = try await videoTrack.load(.naturalSize)
            let transform = try await videoTrack.load(.preferredTransform)
            let renderSize = naturalSize.applying(transform)
            let size = CGSize(width: abs(renderSize.width), height: abs(renderSize.height))
            guard size.width > 0, size.height > 0 else { return .failed }

            let composition = AVMutableComposition()
            guard let compositionVideo = composition.addMutableTrack(
                withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { return .failed }
            try compositionVideo.insertTimeRange(
                CMTimeRange(start: .zero, duration: duration), of: videoTrack, at: .zero)
            compositionVideo.preferredTransform = transform
            if let audioTrack = try await asset.loadTracks(withMediaType: .audio).first,
               let compositionAudio = composition.addMutableTrack(
                withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                try compositionAudio.insertTimeRange(
                    CMTimeRange(start: .zero, duration: duration), of: audioTrack, at: .zero)
            }

            let cover = await coverImage(from: overlay.coverURL)
            let videoComposition = AVMutableVideoComposition()
            videoComposition.renderSize = size
            videoComposition.frameDuration = CMTime(value: 1, timescale: 30)
            let instruction = AVMutableVideoCompositionInstruction()
            instruction.timeRange = CMTimeRange(start: .zero, duration: duration)
            let layerInstruction = AVMutableVideoCompositionLayerInstruction(assetTrack: compositionVideo)
            layerInstruction.setTransform(transform, at: .zero)
            instruction.layerInstructions = [layerInstruction]
            videoComposition.instructions = [instruction]
            // The video layer MUST be a sublayer of the overlay
            // parent: AVVideoCompositionCoreAnimationTool renders
            // the parent tree and substitutes the video frames into
            // that layer. Passing a detached layer (the old code)
            // exported the overlay over black — lyrics and song
            // info on a black screen, no camera picture.
            let videoLayer = CALayer()
            videoLayer.frame = CGRect(origin: .zero, size: size)
            let parentLayer = overlayLayer(size: size, overlay: overlay,
                                           cover: cover, duration: duration.seconds)
            parentLayer.insertSublayer(videoLayer, at: 0)
            videoComposition.animationTool = AVVideoCompositionCoreAnimationTool(
                postProcessingAsVideoLayer: videoLayer,
                in: parentLayer)

            let output = FileManager.default.temporaryDirectory
                .appendingPathComponent("coda-sing-lyrics-\(Int(Date().timeIntervalSince1970)).mp4")
            // 1080p preset instead of HighestQuality: the source is
            // the .high capture preset, and the faster export is far
            // more likely to finish inside a background-task window.
            guard let export = AVAssetExportSession(
                asset: composition, presetName: AVAssetExportPreset1920x1080) else { return .failed }
            export.outputURL = output
            export.outputFileType = .mp4
            export.videoComposition = videoComposition
            export.shouldOptimizeForNetworkUse = true
            let progressTask = Task {
                while !Task.isCancelled {
                    let value = Double(export.progress)
                    await progress(value)
                    if export.status != .exporting && export.status != .waiting { break }
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
            await withTaskCancellationHandler {
                await export.export()
            } onCancel: {
                export.cancelExport()
            }
            progressTask.cancel()
            if export.status == .cancelled {
                try? FileManager.default.removeItem(at: output)
                return .cancelled
            }
            guard export.status == .completed,
                  FileManager.default.fileExists(atPath: output.path) else {
                try? FileManager.default.removeItem(at: output)
                return .failed
            }
            // Verify the export really carries a video track of the
            // right length before anyone saves it as the finished
            // product; a hollow file must fail loudly, not land in
            // Photos as a black clip.
            let exported = AVURLAsset(url: output)
            let exportedDuration = (try? await exported.load(.duration))?.seconds ?? 0
            let exportedVideo = (try? await exported.loadTracks(withMediaType: .video))?.first
            guard exportedVideo != nil,
                  exportedDuration > duration.seconds - 1.5 else {
                try? FileManager.default.removeItem(at: output)
                return .failed
            }
            await progress(1)
            return .composed(output)
        } catch {
            return .failed
        }
    }

    private static func coverImage(from url: URL?) async -> CGImage? {
        guard let url,
              let (data, _) = try? await URLSession.shared.data(from: url),
              let image = UIImage(data: data) else { return .failed }
        return image.cgImage
    }

    /// Top-left coordinates (geometry flipped), matching the on-screen
    /// overlay: gradient at the bottom, song info lower-left, the
    /// current lyric line large with its translation under it.
    private static func overlayLayer(size: CGSize,
                                     overlay: SingRecordingOverlayContext,
                                     cover: CGImage?,
                                     duration: TimeInterval) -> CALayer {
        let parent = CALayer()
        parent.frame = CGRect(origin: .zero, size: size)
        parent.isGeometryFlipped = true
        let scale = size.width / 390  // design points -> video pixels
        let margin = 20 * scale

        let gradient = CAGradientLayer()
        gradient.frame = CGRect(x: 0, y: size.height * 0.45,
                                width: size.width, height: size.height * 0.55)
        gradient.colors = [UIColor.clear.cgColor,
                           UIColor.black.withAlphaComponent(0.45).cgColor,
                           UIColor.black.withAlphaComponent(0.78).cgColor]
        gradient.locations = [0, 0.5, 1]
        parent.addSublayer(gradient)

        // Song info block, lower-left above the lyrics.
        let infoY = size.height - 300 * scale
        if let cover {
            let coverLayer = CALayer()
            coverLayer.frame = CGRect(x: margin, y: infoY, width: 56 * scale, height: 56 * scale)
            coverLayer.contents = cover
            coverLayer.contentsGravity = .resizeAspectFill
            coverLayer.masksToBounds = true
            coverLayer.cornerRadius = 8 * scale
            parent.addSublayer(coverLayer)
        }
        let textX = margin + (cover == nil ? 0 : 70 * scale)
        parent.addSublayer(textLayer(overlay.title, fontSize: 20 * scale, bold: true,
                                     color: .white,
                                     frame: CGRect(x: textX, y: infoY + 4 * scale,
                                                   width: size.width - textX - margin,
                                                   height: 26 * scale)))
        parent.addSublayer(textLayer(overlay.artist, fontSize: 15 * scale, bold: false,
                                     color: UIColor.white.withAlphaComponent(0.65),
                                     frame: CGRect(x: textX, y: infoY + 32 * scale,
                                                   width: size.width - textX - margin,
                                                   height: 20 * scale)))

        // Lyric lines, each fading in at its start and out as the next
        // line takes over — the burned-in twin of the live overlay.
        let lyricFrame = CGRect(x: margin, y: size.height - 228 * scale,
                                width: size.width - margin * 2, height: 150 * scale)
        for line in overlay.lines {
            let start = line.start - overlay.startPosition
            let end = line.end - overlay.startPosition
            guard end > 0, start < duration else { continue }
            let visibleStart = max(0, start)
            let visibleEnd = min(duration, max(end, visibleStart + 0.4))
            let layer = textLayer(line.text, fontSize: 30 * scale, bold: true,
                                  color: .white, frame: lyricFrame, wrapped: true)
            layer.opacity = 0
            layer.add(fadeAnimation(from: visibleStart, to: visibleEnd), forKey: "lyricFade")
            parent.addSublayer(layer)
            if let translation = line.translation, !translation.isEmpty {
                let sub = textLayer(translation, fontSize: 17 * scale, bold: false,
                                    color: UIColor.white.withAlphaComponent(0.7),
                                    frame: CGRect(x: margin, y: size.height - 92 * scale,
                                                  width: size.width - margin * 2,
                                                  height: 44 * scale),
                                    wrapped: true)
                sub.opacity = 0
                sub.add(fadeAnimation(from: visibleStart, to: visibleEnd), forKey: "lyricFade")
                parent.addSublayer(sub)
            }
        }
        return parent
    }

    private static func fadeAnimation(from start: TimeInterval,
                                      to end: TimeInterval) -> CAKeyframeAnimation {
        let fade = 0.25
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        let span = max(end - start, fade * 2)
        animation.values = [0, 1, 1, 0]
        animation.keyTimes = [0,
                              NSNumber(value: min(0.5, fade / span)),
                              NSNumber(value: max(0.5, 1 - fade / span)),
                              1]
        animation.beginTime = AVCoreAnimationBeginTimeAtZero + start
        animation.duration = span
        animation.calculationMode = .linear
        animation.fillMode = .both
        animation.isRemovedOnCompletion = false
        return animation
    }

    private static func textLayer(_ text: String, fontSize: CGFloat, bold: Bool,
                                  color: UIColor, frame: CGRect,
                                  wrapped: Bool = false) -> CATextLayer {
        let layer = CATextLayer()
        layer.frame = frame
        layer.string = text
        layer.font = (bold ? UIFont.boldSystemFont(ofSize: fontSize)
                           : UIFont.systemFont(ofSize: fontSize)) as CTFont
        layer.fontSize = fontSize
        layer.foregroundColor = color.cgColor
        layer.alignmentMode = .left
        layer.isWrapped = wrapped
        layer.truncationMode = .end
        layer.contentsScale = 2
        layer.shadowColor = UIColor.black.cgColor
        layer.shadowOpacity = 0.55
        layer.shadowRadius = 4
        layer.shadowOffset = CGSize(width: 0, height: 2)
        return layer
    }
}
#endif
