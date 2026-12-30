import Combine
import Foundation
import os.log

/// Songs played on this device, from every platform, newest first. Independent of
/// the platforms' own histories: it needs no account and no network.
@MainActor
final class LocalPlaybackHistory: ObservableObject {
    static let shared = LocalPlaybackHistory(file: CodaPaths.applicationSupport.appendingPathComponent("playback-history.json"))
    nonisolated static let limit = 500

    private struct Entry: Codable {
        let track: Track
        let playedAt: Date
    }

    private enum Operation {
        case play(RecentSongPlayRecord)
        case clear
    }

    private nonisolated static let log = Logger(subsystem: "wow.caicai.coda", category: "local-history")

    @Published private(set) var records: [RecentSongPlayRecord] = []
    @Published private(set) var isLoaded = false
    private let file: URL
    /// Changes made before the saved history could be read.
    private var pending: [Operation] = []
    private var loading: Task<Void, Never>?
    private var writing: Task<Void, Never>?

    init(file: URL) { self.file = file }

    var tracks: [Track] { records.map(\.song) }

    /// A file that exists but cannot be read yet (a locked device) is retried later,
    /// never replaced.
    func load() async {
        if isLoaded { return }
        if let loading { return await loading.value }
        let task = Task { [file] in
            let saved = await Task.detached(priority: .userInitiated) { Self.read(file) }.value
            guard let saved else { return }
            for (index, entry) in saved.enumerated() {
                PlatformCatalogStore.shared.restore(entry.song)
                if index % 100 == 99 { await Task.yield() }
            }
            var result = saved
            for operation in pending {
                switch operation {
                case .play(let record): result = Self.inserting(record, into: result)
                case .clear: result = []
                }
            }
            // Normalize legacy archives too (merge duplicate songs, sort newest first).
            result = Self.mergeRecords([], into: result, limit: Self.limit)
            let changed = !pending.isEmpty
            pending = []
            records = result
            isLoaded = true
            if changed { save() }
        }
        loading = task
        await task.value
        loading = nil
    }

    func record(_ track: Track, at date: Date = .now) {
        let record = RecentSongPlayRecord(song: track, playedAt: date)
        if isLoaded {
            records = Self.inserting(record, into: records)
            save()
        } else {
            pending.append(.play(record))
            Task { await load() }
        }
    }

    func clear() {
        if isLoaded {
            records = []
            save()
        } else {
            pending = [.clear]
            Task { await load() }
        }
    }

    func waitForPendingWrites() async { await writing?.value }

    /// Stable same-song identity across platforms and repeated plays.
    /// Never trusts bare `Track.id` alone without its platform namespace, and
    /// never uses album id (which collapsed 14 songs from one album into 1).
    nonisolated static func songKey(providerRaw: String, handle: String, numericID: Int,
                                    name: String, artist: String, duration: TimeInterval) -> String {
        let cleanHandle = handle.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanHandle.isEmpty, cleanHandle != "0" {
            return "h:\(providerRaw):\(cleanHandle)"
        }
        if numericID != 0 {
            return "i:\(providerRaw):\(numericID)"
        }
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanArtist = artist.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "f:\(cleanName)|\(cleanArtist)|\(Int(duration.rounded()))"
    }

    nonisolated static func songKey(_ track: Track) -> String {
        songKey(providerRaw: track.provider.rawValue, handle: track.platformSong?.platformHandle ?? "",
                numericID: track.id, name: track.name, artist: track.artistNames, duration: track.duration)
    }

    /// Pure merge rule shared by live plays, pending operations and disk load:
    /// keep the latest `playedAt` per `songKey`, sort strictly newest-first
    /// (deterministic tie-break for identical timestamps), cap at `limit`.
    nonisolated static func mergeRecords(_ incoming: [RecentSongPlayRecord], into existing: [RecentSongPlayRecord],
                                         limit: Int) -> [RecentSongPlayRecord] {
        let combined = incoming + existing
        var best: [String: (record: RecentSongPlayRecord, order: Int)] = [:]
        for (offset, record) in combined.enumerated() {
            let key = songKey(record.song)
            let ts = record.playedAt.timeIntervalSince1970
            if let current = best[key] {
                let currentTS = current.record.playedAt.timeIntervalSince1970
                if ts > currentTS || (ts == currentTS && offset < current.order) {
                    best[key] = (record, offset)
                }
            } else {
                best[key] = (record, offset)
            }
        }
        let sorted = best.values.sorted { a, b in
            let ta = a.record.playedAt.timeIntervalSince1970
            let tb = b.record.playedAt.timeIntervalSince1970
            return ta == tb ? a.order < b.order : ta > tb
        }
        return Array(sorted.prefix(limit).map(\.record))
    }

    nonisolated static func inserting(_ record: RecentSongPlayRecord, into records: [RecentSongPlayRecord]) -> [RecentSongPlayRecord] {
        mergeRecords([record], into: records, limit: limit)
    }

    private nonisolated static func read(_ file: URL) -> [RecentSongPlayRecord]? {
        let data: Data
        do { data = try Data(contentsOf: file) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        catch { return nil }
        guard let entries = try? JSONDecoder().decode([Entry].self, from: data) else {
            log.error("The saved local history is damaged; starting over")
            return []
        }
        return entries.map { RecentSongPlayRecord(song: $0.track, playedAt: $0.playedAt) }
    }

    private func save() {
        let entries = records.map { Entry(track: $0.song, playedAt: $0.playedAt) }
        let previous = writing
        writing = Task.detached(priority: .utility) { [file] in
            await previous?.value
            do {
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
                try JSONEncoder().encode(entries).write(to: file, options: .atomic)
                try DownloadFileProtection.protect(file)
            } catch {
                Self.log.error("Local history was not saved: \(error.localizedDescription, privacy: .public)")
            }
        }
    }
}

/// Adds a song to the local history once the engine has played audible audio,
/// whichever platform, account or source it came from, and logs how long each
/// play was heard for the listening report.
@MainActor
final class LocalHistoryRecorder {
    /// Listening logged while a song plays, so a killed app loses little.
    static let logInterval: TimeInterval = 30

    private let history: LocalPlaybackHistory
    private let log: ListeningLog
    private let clock: () -> TimeInterval
    private let now: () -> Date
    private var track: Track?
    private var listening = PlaybackListeningAccumulator()
    private var recorded = false
    private var event: ListeningEvent?
    private var loggedSeconds: TimeInterval = 0

    init(history: LocalPlaybackHistory? = nil, log: ListeningLog? = nil,
         clock: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
         now: @escaping () -> Date = { .now }) {
        self.history = history ?? .shared
        self.log = log ?? .shared
        self.clock = clock
        self.now = now
    }

    func begin(_ track: Track) {
        guard self.track.map({ LocalPlaybackHistory.songKey($0) }) != LocalPlaybackHistory.songKey(track) else { return }
        finish()
        self.track = track
        listening = PlaybackListeningAccumulator()
        recorded = false
        event = nil
        loggedSeconds = 0
    }

    func sample(position: TimeInterval, advancing: Bool) {
        guard let track else { return }
        listening.sample(position: position, advancing: advancing, uptime: clock())
        guard listening.seconds >= 0.25 else { return }
        if event == nil {
            event = ListeningEvent(id: UUID(), trackID: track.id, startedAt: now(), seconds: 0, duration: track.duration)
        }
        if !recorded {
            recorded = true
            history.record(track)
        }
        if listening.seconds - loggedSeconds >= Self.logInterval { logListening() }
    }

    func discontinuity() { listening.discontinuity() }

    /// Saves the listening so far without ending the play, before the app may be suspended.
    func checkpoint() { logListening() }

    func finish() {
        logListening()
        track = nil
        event = nil
    }

    private func logListening() {
        guard let track, var event, listening.seconds > loggedSeconds else { return }
        event.seconds = listening.seconds
        self.event = event
        loggedSeconds = listening.seconds
        log.record(event, track: track)
    }
}
