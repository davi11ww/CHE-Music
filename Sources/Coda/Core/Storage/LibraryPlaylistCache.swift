import Foundation

/// Last known playlists per platform account, on disk. The library page
/// shows these on the first frame of a cold start instead of zeros and
/// 「暂无歌单」 while eight plugin platforms answer one by one; the live
/// refresh replaces them as soon as it lands.
///
/// The file is read and decoded once into memory and shared: every
/// platform asking synchronously on the main actor used to re-read and
/// re-decode the whole cache per platform during cold start. Saves are
/// serialized on one queue so concurrent platform replies cannot race
/// the read-modify-write.
enum LibraryPlaylistCache {
    private static let file = CodaPaths.applicationSupport
        .appendingPathComponent("library-playlists-cache.json")
    private static let lock = NSLock()
    private static var memory: [String: [PlaylistSummary]]?
    /// Pending per-key updates coalesced on `saveQueue` so a wave of platform
    /// replies writes the whole multi-platform JSON once instead of encoding
    /// tens of megabytes per platform on its own pass.
    private static var pendingBatch: [String: [PlaylistSummary]] = [:]
    private static var flushScheduled = false
    private static let saveQueue = DispatchQueue(label: "wow.caicai.coda.library-playlist-cache", qos: .utility)

    private static func key(provider: MusicProvider, userID: String) -> String {
        "\(provider.rawValue):\(userID)"
    }

    /// Kick the one-time disk read+decode off the main actor at
    /// launch. Decoding never runs while holding `lock`: callers on
    /// the main actor only lock to read the `memory` reference.
    static func preload() {
        saveQueue.async {
            _ = readOnce()
            Task { @MainActor in AggregateMode.shared.seedCachedLibraries() }
        }
    }

    private static func readOnce() -> [String: [PlaylistSummary]] {
        if let existing = lock.withLock({ memory }) { return existing }
        // I/O and decode happen with no lock held.
        let decoded = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: $0)
        } ?? [:]
        return lock.withLock {
            if let existing = memory { return existing }
            memory = decoded
            return decoded
        }
    }

    static func playlists(provider: MusicProvider, userID: String) -> [PlaylistSummary] {
        // Memory only: never decode (or wait on the decode lock) on
        // the caller's thread. Before preload lands this returns
        // empty and the live refresh fills in as before.
        let cached = lock.withLock { memory }
        guard let cached else {
            preload()
            return []
        }
        return cached[key(provider: provider, userID: userID)] ?? []
    }

    static func save(_ playlists: [PlaylistSummary], provider: MusicProvider, userID: String) {
        guard !playlists.isEmpty else { return }
        let cacheKey = key(provider: provider, userID: userID)
        lock.lock()
        pendingBatch[cacheKey] = playlists
        let shouldSchedule = !flushScheduled
        flushScheduled = true
        lock.unlock()
        guard shouldSchedule else { return }
        saveQueue.asyncAfter(deadline: .now() + 0.8) { flushPending() }
    }

    private static func flushPending() {
        let batch = lock.withLock { () -> [String: [PlaylistSummary]] in
            let current = pendingBatch
            pendingBatch.removeAll(keepingCapacity: true)
            flushScheduled = false
            return current
        }
        guard !batch.isEmpty else { return }
        var all = readOnce()
        for (key, value) in batch { all[key] = value }
        lock.lock()
        memory = all
        lock.unlock()
        try? FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? JSONEncoder().encode(all).write(to: file, options: .atomic)
        // A save that arrived while encoding is already in `pendingBatch`;
        // schedule one more pass for it rather than dropping it.
        let needsAnother: Bool = lock.withLock {
            guard !pendingBatch.isEmpty, !flushScheduled else { return false }
            flushScheduled = true
            return true
        }
        if needsAnother {
            saveQueue.asyncAfter(deadline: .now() + 0.3) { flushPending() }
        }
    }
}
