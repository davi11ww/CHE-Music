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
    private static let saveQueue = DispatchQueue(label: "wow.caicai.coda.library-playlist-cache", qos: .utility)

    private static func key(provider: MusicProvider, userID: String) -> String {
        "\(provider.rawValue):\(userID)"
    }

    /// Kick the one-time disk read+decode off the main actor at
    /// launch. `playlists()` is called from main-actor library code;
    /// decoding the whole multi-platform cache synchronously there
    /// was a cold-start main-thread stall.
    static func preload() {
        saveQueue.async { _ = loaded() }
    }

    private static func loaded() -> [String: [PlaylistSummary]] {
        lock.lock()
        defer { lock.unlock() }
        if let memory { return memory }
        let all = (try? Data(contentsOf: file)).flatMap {
            try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: $0)
        } ?? [:]
        memory = all
        return all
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
        saveQueue.async {
            var all = loaded()
            all[cacheKey] = playlists
            lock.lock()
            memory = all
            lock.unlock()
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(all).write(to: file, options: .atomic)
        }
    }
}
