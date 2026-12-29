import Foundation

/// Last known playlists per platform account, on disk. The library page
/// shows these on the first frame of a cold start instead of zeros and
/// 「暂无歌单」 while eight plugin platforms answer one by one; the live
/// refresh replaces them as soon as it lands.
enum LibraryPlaylistCache {
    private static let file = CodaPaths.applicationSupport
        .appendingPathComponent("library-playlists-cache.json")

    private static func key(provider: MusicProvider, userID: String) -> String {
        "\(provider.rawValue):\(userID)"
    }

    static func playlists(provider: MusicProvider, userID: String) -> [PlaylistSummary] {
        guard let data = try? Data(contentsOf: file),
              let all = try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: data)
        else { return [] }
        return all[key(provider: provider, userID: userID)] ?? []
    }

    static func save(_ playlists: [PlaylistSummary], provider: MusicProvider, userID: String) {
        guard !playlists.isEmpty else { return }
        let cacheKey = key(provider: provider, userID: userID)
        Task.detached(priority: .utility) {
            var all: [String: [PlaylistSummary]] = [:]
            if let data = try? Data(contentsOf: file),
               let decoded = try? JSONDecoder().decode([String: [PlaylistSummary]].self, from: data) {
                all = decoded
            }
            all[cacheKey] = playlists
            try? FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? JSONEncoder().encode(all).write(to: file, options: .atomic)
        }
    }
}
