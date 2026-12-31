import Combine
import Foundation
import MediaPlayer
import SwiftUI
#if os(iOS)
import AVFoundation
import Darwin
import UIKit
#endif

/// System Now Playing integration: media keys, Control Center, lock-screen metadata.
@MainActor
final class NowPlayingManager {
    static let shared = NowPlayingManager()

    private weak var player: PlayerService?
    private var artworkTask: Task<Void, Never>?
    private var animatedArtworkTask: Task<Void, Never>?
    private var playbackStateCancellables: Set<AnyCancellable> = []
    private var info: [String: Any] = [:]
    #if os(iOS)
    /// Still cover kept so the lock-screen ambient frame can be re-rendered
    /// bright while playing and dim while paused (see `framedArtwork`).
    private var lockArtworkImage: UIImage?
    private var lockArtworkKey: String?
    private var lockArtworkPlaying: Bool?
    #endif

    private init() {}

    func attach(to player: PlayerService) {
        self.player = player
        playbackStateCancellables.removeAll()
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote play playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if !player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.pauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote pause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            if player.isPlaying { player.togglePlayPause() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak player] _ in
            PlaybackDiagnostics.note("remote togglePlayPause playing=\(player?.isPlaying == true)")
            guard let player, player.hasCurrentTrack else { return .noActionableNowPlayingItem }
            player.togglePlayPause()
            return .success
        }
        center.nextTrackCommand.addTarget { [weak player] _ in
            player?.next()
            return .success
        }
        center.previousTrackCommand.addTarget { [weak player] _ in
            player?.previous()
            return .success
        }
        center.changePlaybackPositionCommand.addTarget { [weak player] event in
            guard let event = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            player?.seek(to: event.positionTime)
            return .success
        }

        // Like feedback (Control Center long-press / CarPlay; isActive = hearted)
        center.likeCommand.isEnabled = true
        center.likeCommand.localizedTitle = String(localized: "喜欢")
        center.likeCommand.localizedShortTitle = String(localized: "喜欢")
        center.likeCommand.addTarget { [weak player] _ in
            guard let track = player?.currentTrack else { return .noActionableNowPlayingItem }
            Task { @MainActor in
                await AccountStore.shared.toggleLike(trackID: track.id)
                NowPlayingManager.shared.refreshLikeState()
            }
            return .success
        }

        // NB: we deliberately do NOT register skipForward/skipBackward (±15s).
        // Enabling those commands makes iOS show "back 15s / forward 15s" on the
        // lock screen and Dynamic Island *instead of* previous/next track — a
        // podcast-style layout that's wrong for a music player and hid the
        // skip-track buttons (#83, #87). Previous/next above stay the system
        // media buttons everywhere, including CarPlay.

        // Shuffle / Repeat — backs the shuffle and repeat buttons on the CarPlay Now Playing screen.
        center.changeShuffleModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeShuffleModeCommandEvent else { return .commandFailed }
            let wantOn = event.shuffleType != .off
            if player.shuffleEnabled != wantOn { player.toggleShuffle() }
            return .success
        }
        center.changeRepeatModeCommand.addTarget { [weak player] event in
            guard let player,
                  let event = event as? MPChangeRepeatModeCommandEvent else { return .commandFailed }
            // MPRepeatType: .off / .one / .all → RepeatMode: .off / .one / .all
            let target: RepeatMode? = switch event.repeatType {
                case .off:  .off
                case .one:  .one
                case .all:  .all
                default:    nil
            }
            if let target, player.repeatMode != target { player.repeatMode = target }
            return .success
        }

        #if os(macOS)
        // Shuffle is one of the queue orders on macOS (`shuffleEnabled` is
        // derived), so observe the order and map it back to on/off.
        player.$queueOrder
            .map { $0 == .shuffled }
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #else
        player.$shuffleEnabled
            .removeDuplicates()
            .sink { enabled in
                center.changeShuffleModeCommand.currentShuffleType = enabled ? .items : .off
            }
            .store(in: &playbackStateCancellables)
        #endif

        player.$repeatMode
            .removeDuplicates()
            .sink { mode in
                center.changeRepeatModeCommand.currentRepeatType = switch mode {
                case .off: .off
                case .one: .one
                case .all: .all
                }
            }
            .store(in: &playbackStateCancellables)
    }

    /// Reflects the current track's hearted state on the like command.
    func refreshLikeState() {
        guard let track = player?.currentTrack else {
            MPRemoteCommandCenter.shared().likeCommand.isActive = false
            return
        }
        MPRemoteCommandCenter.shared().likeCommand.isActive =
            AccountStore.shared.isLiked(track.id)
    }

    func updateMetadata(for track: Track, duration: TimeInterval) {
        info = [
            MPMediaItemPropertyTitle: track.name,
            MPMediaItemPropertyArtist: track.artistNames,
            MPMediaItemPropertyAlbumTitle: track.album.name,
            MPMediaItemPropertyPlaybackDuration: duration,
            MPNowPlayingInfoPropertyElapsedPlaybackTime: 0.0,
            MPNowPlayingInfoPropertyPlaybackRate: 1.0,
            // Declare the session as audio so system surfaces treat it as a
            // complete now-playing app (best-effort hardening for #36/#40).
            MPNowPlayingInfoPropertyMediaType: MPNowPlayingInfoMediaType.audio.rawValue,
        ]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = .playing
        NowPlayingParentFix.apply()
        // The local origin may only exist once the system has taken the
        // published info; point it at this app again on the next runloop.
        DispatchQueue.main.async { NowPlayingParentFix.apply() }
        refreshLikeState()

        artworkTask?.cancel()
        // 1024px: the lock screen's tap-to-fullscreen artwork presentation
        // needs high-resolution art to engage.
        let url = track.album.picUrl?.resizedImageURL(1024)
        #if os(iOS)
        lockArtworkImage = nil
        lockArtworkKey = track.album.picUrl
        lockArtworkPlaying = nil
        #endif
        if let url {
            artworkTask = Task { [weak self] in
                let apply: ImageCache.CachedImageHandler = { [weak self] image in
                    guard let self, !Task.isCancelled else { return }
                    #if os(iOS)
                    self.lockArtworkImage = image
                    let playing = self.player?.isPlaying ?? true
                    self.lockArtworkPlaying = playing
                    let framed = Self.framedArtwork(image, playing: playing,
                                                    cacheKey: track.album.picUrl ?? url.absoluteString)
                    let artwork = MPMediaItemArtwork(boundsSize: framed.size) { _ in framed }
                    #else
                    let artwork = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
                    #endif
                    self.info[MPMediaItemPropertyArtwork] = artwork
                    MPNowPlayingInfoCenter.default().nowPlayingInfo = self.info
                    NowPlayingParentFix.apply()
                }
                if let image = await ImageCache.shared.image(for: url, onCachedImage: apply) {
                    apply(image)
                }
            }
        }
        loadAnimatedArtwork(for: track, artworkURL: url)
    }

    /// Lock-screen animated artwork (iOS 26): the same editorial video
    /// the in-app headers play, handed to the system as local files.
    /// Albums without motion artwork, older systems, and the setting
    /// being off all keep the still artwork above.
    private func loadAnimatedArtwork(for track: Track, artworkURL: URL?) {
        animatedArtworkTask?.cancel()
        #if os(iOS)
        guard SettingsManager.shared.motionCoverEnabled else { return }
        if #available(iOS 26.0, *) {
            animatedArtworkTask = Task { [weak self] in
                await self?.applyAnimatedArtwork(for: track, artworkURL: artworkURL)
            }
        }
        #endif
    }

    #if os(iOS)
    @available(iOS 26.0, *)
    private func applyAnimatedArtwork(for track: Track, artworkURL: URL?) async {
        let supported = MPNowPlayingInfoCenter.supportedAnimatedArtworkKeys
        guard supported.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork)
                || supported.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork) else { return }
        let videos = await MotionCoverStore.shared.videos(for: track)
        guard !Task.isCancelled, player?.currentTrack?.id == track.id, !videos.isEmpty else { return }

        // Assign each file to the key its real aspect ratio matches: a
        // legacy cache entry may hold the square cut under the tall name,
        // and the system rejects artwork whose ratio diverges.
        var squareFile: URL?
        var tallFile: URL?
        for candidate in [videos.square, videos.tall].compactMap({ $0 }) {
            guard let aspect = await Self.videoAspect(candidate) else { continue }
            if abs(aspect - 1) < 0.08, squareFile == nil { squareFile = candidate }
            else if abs(aspect - 0.75) < 0.08, tallFile == nil { tallFile = candidate }
        }
        guard !Task.isCancelled, player?.currentTrack?.id == track.id else { return }

        // One artworkID per album and cut, so skipping within the album
        // does not make the system re-request the same video.
        let albumKey = MotionCoverStore.albumKey(track) ?? "album-\(track.album.id)"
        var changed = false
        if supported.contains(MPNowPlayingInfoProperty1x1AnimatedArtwork), let squareFile {
            info[MPNowPlayingInfoProperty1x1AnimatedArtwork] = Self.animatedArtwork(
                id: "\(albumKey)|1x1", file: squareFile, artworkURL: artworkURL, aspect: 1)
            changed = true
        }
        if supported.contains(MPNowPlayingInfoProperty3x4AnimatedArtwork), let tallFile {
            info[MPNowPlayingInfoProperty3x4AnimatedArtwork] = Self.animatedArtwork(
                id: "\(albumKey)|3x4", file: tallFile, artworkURL: artworkURL, aspect: 0.75)
            changed = true
        }
        guard changed else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        NowPlayingParentFix.apply()
        RunLog.info(.playback, "锁屏动态封面已提供（方形 \(squareFile != nil)、竖版 \(tallFile != nil)）")
    }

    @available(iOS 26.0, *)
    private nonisolated static func animatedArtwork(id: String, file: URL,
                                                    artworkURL: URL?, aspect: CGFloat) -> MPMediaItemAnimatedArtwork {
        MPMediaItemAnimatedArtwork(
            artworkID: id,
            previewImageRequestHandler: { _ in
                // The still cover, centre-cropped to the cut's ratio,
                // stands in until the video loads; the video's own first
                // frame is the fallback when there is no still cover.
                if let artworkURL, let image = await ImageCache.shared.image(for: artworkURL) {
                    return cropped(image, aspect: aspect)
                }
                return await firstFrame(of: file)
            },
            videoAssetFileURLRequestHandler: { _ in file })
    }

    private nonisolated static func videoAspect(_ url: URL) async -> CGFloat? {
        let asset = AVURLAsset(url: url)
        guard let track = try? await asset.loadTracks(withMediaType: .video).first,
              let size = try? await track.load(.naturalSize),
              let transform = try? await track.load(.preferredTransform) else { return nil }
        let oriented = size.applying(transform)
        guard oriented.height != 0 else { return nil }
        return abs(oriented.width / oriented.height)
    }

    private nonisolated static func firstFrame(of url: URL) async -> UIImage? {
        let generator = AVAssetImageGenerator(asset: AVURLAsset(url: url))
        generator.maximumSize = CGSize(width: 1024, height: 1024)
        guard let frame = try? await generator.image(at: .zero).image else { return nil }
        return UIImage(cgImage: frame)
    }

    private nonisolated static func cropped(_ image: UIImage, aspect: CGFloat) -> UIImage {
        guard let cgImage = image.cgImage else { return image }
        let width = CGFloat(cgImage.width), height = CGFloat(cgImage.height)
        guard width > 0, height > 0 else { return image }
        let cropWidth = min(width, height * aspect)
        let cropHeight = cropWidth / aspect
        let rect = CGRect(x: (width - cropWidth) / 2, y: (height - cropHeight) / 2,
                          width: cropWidth, height: cropHeight)
        guard let cropped = cgImage.cropping(to: rect) else { return image }
        return UIImage(cgImage: cropped, scale: image.scale, orientation: image.imageOrientation)
    }
    #endif

    func updateElapsed(_ elapsed: TimeInterval, rate: Double) {
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = elapsed
        info[MPNowPlayingInfoPropertyPlaybackRate] = rate
        #if os(iOS)
        // Ambient frame follows playback: bright while playing, dim while
        // paused. Re-render only on an actual play/pause flip.
        let playing = rate > 0
        if lockArtworkPlaying != playing, let image = lockArtworkImage {
            lockArtworkPlaying = playing
            let framed = Self.framedArtwork(image, playing: playing,
                                            cacheKey: lockArtworkKey ?? "lock-artwork")
            info[MPMediaItemPropertyArtwork] =
                MPMediaItemArtwork(boundsSize: framed.size) { _ in framed }
        } else if lockArtworkPlaying == nil {
            lockArtworkPlaying = playing
        }
        #endif
        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
        MPNowPlayingInfoCenter.default().playbackState = rate > 0 ? .playing : .paused
        NowPlayingParentFix.apply()
    }

    #if os(iOS)
    /// Lock-screen ambient frame baked into the still artwork: the cover
    /// sits inset over a darkened full-bleed copy of itself, ringed by a
    /// cover-coloured gradient border with a soft glow. Playing renders
    /// the ring bright; paused dims the whole frame. (iOS 26 animated
    /// artwork, when present, still takes over the lock screen.)
    @MainActor
    private static func framedArtwork(_ image: UIImage, playing: Bool,
                                      cacheKey: String) -> UIImage {
        let side = min(max(image.size.width, image.size.height), 1024)
        guard side > 64 else { return image }
        let size = CGSize(width: side, height: side)
        let colors = ArtworkPalette.extract(from: image, cacheKey: cacheKey)
        let accent = UIColor(colors.accent)
        let accent2 = UIColor(colors.accentSecondary)
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        format.opaque = true
        return UIGraphicsImageRenderer(size: size, format: format).image { renderer in
            let ctx = renderer.cgContext
            // Full-bleed darkened cover as the ambient field.
            image.draw(in: aspectFillRect(imageSize: image.size, in: CGRect(origin: .zero, size: size)))
            UIColor.black.withAlphaComponent(playing ? 0.30 : 0.58).setFill()
            ctx.fill(CGRect(origin: .zero, size: size))
            // Inset cover card.
            let inset = side * 0.045
            let card = CGRect(x: inset, y: inset,
                              width: side - inset * 2, height: side - inset * 2)
            let radius = side * 0.07
            let path = UIBezierPath(roundedRect: card, cornerRadius: radius)
            ctx.saveGState()
            path.addClip()
            image.draw(in: aspectFillRect(imageSize: image.size, in: card))
            if !playing {
                UIColor.black.withAlphaComponent(0.28).setFill()
                ctx.fill(card)
            }
            ctx.restoreGState()
            // Gradient ambient border with glow (bright playing, dim paused).
            ctx.saveGState()
            ctx.setShadow(offset: .zero, blur: side * (playing ? 0.035 : 0.015),
                          color: accent.withAlphaComponent(playing ? 0.85 : 0.30).cgColor)
            let lineWidth = max(2, side * 0.012)
            ctx.addPath(path.cgPath)
            ctx.setLineWidth(lineWidth)
            ctx.replacePathWithStrokedPath()
            ctx.clip()
            let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(),
                                      colors: [accent.withAlphaComponent(playing ? 1 : 0.42).cgColor,
                                               accent2.withAlphaComponent(playing ? 1 : 0.42).cgColor] as CFArray,
                                      locations: [0, 1])
            if let gradient {
                ctx.drawLinearGradient(gradient,
                                       start: CGPoint(x: card.minX, y: card.minY),
                                       end: CGPoint(x: card.maxX, y: card.maxY),
                                       options: [])
            }
            ctx.restoreGState()
        }
    }

    private nonisolated static func aspectFillRect(imageSize: CGSize, in rect: CGRect) -> CGRect {
        guard imageSize.width > 0, imageSize.height > 0 else { return rect }
        let scale = max(rect.width / imageSize.width, rect.height / imageSize.height)
        let w = imageSize.width * scale
        let h = imageSize.height * scale
        return CGRect(x: rect.midX - w / 2, y: rect.midY - h / 2, width: w, height: h)
    }
    #endif

    func clear() {
        #if os(iOS)
        lockArtworkImage = nil
        lockArtworkKey = nil
        lockArtworkPlaying = nil
        #endif
        artworkTask?.cancel()
        artworkTask = nil
        animatedArtworkTask?.cancel()
        animatedArtworkTask = nil
        info = [:]
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        MPNowPlayingInfoCenter.default().playbackState = .stopped
        MPRemoteCommandCenter.shared().likeCommand.isActive = false
    }
}

/// Tapping the song in the Dynamic Island, Control Center, or on the lock
/// screen opens the app MediaRemote holds as the now-playing origin's
/// parent application. That parent comes from the signing provisioning
/// profile's App ID, so on a self-signed install whose bundle ID was kept
/// as-is while the certificate carries a different App ID, the tap opens
/// the signing tool — or nothing (upstream Coda #45/#49/#65/#117). Point
/// the parent at the bundle ID actually installed on disk.
///
/// There is no public API for this; the two MediaRemote functions are
/// resolved dynamically and every step fails silently, leaving stock
/// behaviour untouched where they are unavailable. Same approach as
/// YTMACE's fix for sideloaded installs.
enum NowPlayingParentFix {
    #if os(iOS)
    private typealias GetLocalOrigin = @convention(c) () -> UnsafeMutableRawPointer?
    private typealias SetParentApplication = @convention(c) (UnsafeMutableRawPointer, CFString) -> Void

    /// The bundle ID in the installed Info.plist — signing tools may have
    /// rewritten it after build time, so read the file, not the bundle.
    private static let installedBundleID: String? = {
        let plist = Bundle.main.bundlePath + "/Info.plist"
        if let id = NSDictionary(contentsOfFile: plist)?["CFBundleIdentifier"] as? String,
           !id.isEmpty {
            return id
        }
        return Bundle.main.bundleIdentifier
    }()

    private static let mediaRemote: UnsafeMutableRawPointer? =
        dlopen("/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_LAZY)

    private static let getLocalOrigin: GetLocalOrigin? = {
        guard let mediaRemote, let symbol = dlsym(mediaRemote, "MRMediaRemoteGetLocalOrigin")
        else { return nil }
        return unsafeBitCast(symbol, to: GetLocalOrigin.self)
    }()

    private static let setParentApplication: SetParentApplication? = {
        guard let mediaRemote, let symbol = dlsym(mediaRemote, "MRMediaRemoteSetParentApplication")
        else { return nil }
        return unsafeBitCast(symbol, to: SetParentApplication.self)
    }()
    #endif

    static func apply() {
        #if os(iOS)
        guard let installedBundleID, let getLocalOrigin, let setParentApplication,
              let origin = getLocalOrigin() else { return }
        setParentApplication(origin, installedBundleID as CFString)
        #endif
    }
}
