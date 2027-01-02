import Foundation
import SwiftUI

/// One artist's Apple Music motion background. Only produced from Apple's
/// own public artist page metadata; nothing is bundled or substituted for
/// artists whose page carries no motion artwork.
struct ArtistMotionBackdrop: Equatable, Sendable {
    let appleArtistID: String
    /// Phone-sized HLS variant (or the master playlist if variant selection
    /// could not be parsed) for the square `motionArtistSquare1x1` cut, or
    /// the wide cut as a fallback.
    let videoURL: URL
    /// Preview frame of the same artwork cut; reused for the seamless blurred
    /// page backdrop so the looping hero blends into its own palette.
    let previewImageURL: URL?
    /// Apple's sampled background colour (`previewFrame.bgColor`) for the cut.
    let backgroundColorHex: String?
}

enum ArtistMotionLookupResult: Sendable {
    case motion(ArtistMotionBackdrop)
    /// The artist page answered and carries no motion artwork.
    case none
    /// The page could not be reached or decoded; never cached as negative.
    case unavailable
}

/// Looks up and caches artist motion background metadata. Lookups are
/// single-flight per Apple artist id, cached on disk, and stay off the main
/// thread during networking/image work; the caller only receives a finished
/// value. No video file is downloaded here: playback streams the selected
/// phone-sized HLS rendition and loops it with `AVPlayerLooper`.
@MainActor
final class ArtistMotionBackdropStore {
    static let shared = ArtistMotionBackdropStore()

    private struct Entry: Codable {
        var videoURL: String?
        var previewURL: String?
        var backgroundColorHex: String?
        var matched: Bool
        var checkedAt: Date
    }

    private let directory: URL
    private let indexURL: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private var entries: [String: Entry]
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<ArtistMotionBackdrop?, Never>] = [:]

    private static let positiveLifetime: TimeInterval = 12 * 3_600
    private static let negativeLifetime: TimeInterval = 2 * 3_600
    private static let failureLifetime: TimeInterval = 5 * 60

    init(directory: URL = CodaPaths.motionCovers.appendingPathComponent("artists", isDirectory: true),
         fetcher: MotionCoverFetcher = .init(),
         now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.indexURL = directory.appendingPathComponent("index.json")
        self.fetcher = fetcher
        self.now = now
        self.entries = (try? JSONDecoder().decode([String: Entry].self,
                                                  from: Data(contentsOf: indexURL))) ?? [:]
    }

    func backdrop(appleArtistID: String) async -> ArtistMotionBackdrop? {
        let id = appleArtistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return nil }
        if let entry = entries[id] {
            let lifetime = entry.matched ? Self.positiveLifetime : Self.negativeLifetime
            if now().timeIntervalSince(entry.checkedAt) < lifetime {
                return entry.matched ? backdrop(from: entry, id: id) : nil
            }
        }
        if let failedAt = failures[id], now().timeIntervalSince(failedAt) < Self.failureLifetime {
            return nil
        }
        if let existing = inflight[id] { return await existing.value }
        let task = Task<ArtistMotionBackdrop?, Never> {
            let result = await self.fetcher.artistMotionLookup(appleArtistID: id)
            return self.finish(result, id: id)
        }
        inflight[id] = task
        defer { if inflight[id] == task { inflight[id] = nil } }
        return await task.value
    }

    private func finish(_ result: ArtistMotionLookupResult, id: String) -> ArtistMotionBackdrop? {
        switch result {
        case .motion(let backdrop):
            entries[id] = Entry(videoURL: backdrop.videoURL.absoluteString,
                                previewURL: backdrop.previewImageURL?.absoluteString,
                                backgroundColorHex: backdrop.backgroundColorHex,
                                matched: true, checkedAt: now())
            failures[id] = nil
            save()
            RunLog.info(.playback, "已匹配歌手动态背景（Apple Music 歌手 \(id)）")
            return backdrop
        case .none:
            entries[id] = Entry(videoURL: nil, previewURL: nil, backgroundColorHex: nil,
                                matched: false, checkedAt: now())
            failures[id] = nil
            save()
            return nil
        case .unavailable:
            failures[id] = now()
            return nil
        }
    }

    private func backdrop(from entry: Entry, id: String) -> ArtistMotionBackdrop? {
        guard let videoString = entry.videoURL,
              let videoURL = URL(string: videoString), videoURL.scheme == "https" else { return nil }
        let previewURL = entry.previewURL.flatMap { value -> URL? in
            guard let url = URL(string: value), url.scheme == "https" else { return nil }
            return url
        }
        return ArtistMotionBackdrop(appleArtistID: id,
                                    videoURL: videoURL,
                                    previewImageURL: previewURL,
                                    backgroundColorHex: entry.backgroundColorHex)
    }

    private func save() {
        // Keep positive entries much longer than negative ones; drop very old
        // rows so the small index cannot grow without bound.
        let cutoff = now().addingTimeInterval(-Self.positiveLifetime)
        entries = entries.filter { $0.value.checkedAt > cutoff }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: indexURL, options: .atomic)
    }
}

/// Per-page state for the artist motion background. The view owns lifecycle:
/// it asks the store once per Apple artist id, marks the first rendered video
/// frame ready, and falls back to the static artist artwork on any failure.
@MainActor
final class ArtistMotionBackdropModel: ObservableObject {
    @Published private(set) var backdrop: ArtistMotionBackdrop?
    @Published private(set) var videoReady = false
    @Published private(set) var didFail = false
    private var loadedArtistID: String?
    private let store: ArtistMotionBackdropStore

    init() { store = .shared }

    func load(appleArtistID: String) async {
        let id = appleArtistID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !id.isEmpty, id.allSatisfy(\.isNumber) else { return }
        guard loadedArtistID != id else { return }
        loadedArtistID = id
        didFail = false
        videoReady = false
        backdrop = nil
        let found = await store.backdrop(appleArtistID: id)
        guard !Task.isCancelled, loadedArtistID == id else { return }
        backdrop = found
    }

    func markVideoReady() {
        guard backdrop != nil, !didFail, !videoReady else { return }
        videoReady = true
    }

    /// Called when the page leaves the screen or the app backgrounds: the
    /// player is dismantled by the view, and the backdrop/toolbar revert to
    /// the static artwork until a remounted video renders its first frame
    /// again, so the preview backdrop is never shown without the video.
    func markVideoHidden() {
        if videoReady { videoReady = false }
    }

    /// Any decode/stream failure drops the motion layer; the page immediately
    /// restores the existing static artist artwork and blurred backdrop.
    func markFailed() {
        guard !didFail else { return }
        didFail = true
        videoReady = false
        backdrop = nil
    }

    func clear() {
        backdrop = nil
        videoReady = false
        didFail = false
        loadedArtistID = nil
    }
}
