import Foundation

/// Motion covers on disk, and what is known about the albums that have none.
/// Lookups run in the background; until one succeeds the still cover shows.
@MainActor
final class MotionCoverStore {
    static let shared = MotionCoverStore()

    struct Entry: Codable, Equatable {
        /// File name of the tall (3:4) video; nil when the album has no
        /// motion artwork or was not found (`matched`). Entries saved
        /// before the square cut was kept hold whichever cut existed.
        var file: String?
        /// File name of the square (1:1) video the lock screen asks for.
        var squareFile: String?
        /// Both cuts have been looked for; older entries lack this and
        /// are looked up once more so the square cut can be filled in.
        var variantsChecked: Bool?
        var matched: Bool
        var checkedAt: Date
    }

    /// The cuts of one album's motion artwork on disk.
    struct Videos: Equatable {
        var tall: URL?
        var square: URL?
        var isEmpty: Bool { tall == nil && square == nil }
    }

    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge }

    nonisolated static let maximumBytes: Int64 = 300 * 1024 * 1024
    nonisolated static let maximumFileBytes: Int64 = 120 * 1024 * 1024
    private static let noVideoLifetime: TimeInterval = 2 * 3_600
    private static let unmatchedLifetime: TimeInterval = 30 * 60
    private static let failureLifetime: TimeInterval = 5 * 60

    private let directory: URL
    private let fetcher: MotionCoverFetcher
    private let now: () -> Date
    private var entries: [String: Entry]
    /// Network failures are only held for a while, and never saved.
    private var failures: [String: Date] = [:]
    private var inflight: [String: Task<Videos, Error>] = [:]
    private var generation = 0

    init(directory: URL = CodaPaths.motionCovers, fetcher: MotionCoverFetcher = .init(), now: @escaping () -> Date = Date.init) {
        self.directory = directory
        self.fetcher = fetcher
        self.now = now
        var loaded = (try? JSONDecoder().decode([String: Entry].self, from: Data(contentsOf: Self.index(in: directory)))) ?? [:]
        // One-time migration: older builds cached transient failures / broken-token
        // responses as 7-day "no motion cover" negatives. Drop only negative
        // placeholders (never downloaded video files).
        let purgeKey = "motionCover.negativeCachePurged.v2"
        if !UserDefaults.standard.bool(forKey: purgeKey) {
            let before = loaded.count
            loaded = loaded.filter { $0.value.file != nil || $0.value.squareFile != nil }
            UserDefaults.standard.set(true, forKey: purgeKey)
            if before != loaded.count {
                RunLog.info(.playback, "动态封面负缓存迁移：清除 \(before - loaded.count) 条历史无封面占位记录")
            }
        }
        entries = loaded
    }

    private static func index(in directory: URL) -> URL { directory.appendingPathComponent("index.json") }

    /// One key for every song of an album; nil when the album is unknown.
    static func albumKey(_ track: Track) -> String? {
        let album = RecordingMatcher.normalized(track.album.name)
        guard !album.isEmpty, let artist = track.artists.first.map({ RecordingArtistName.key($0.name) }), !artist.isEmpty else { return nil }
        return "\(artist)|\(album)"
    }

    /// A song that was not found says nothing about the rest of its album.
    private static func songKey(_ track: Track, album: String) -> String {
        "\(album)|\(RecordingMatcher.normalized(track.name))"
    }

    /// The saved video, without waiting.
    func cached(for track: Track) -> URL? {
        cachedVideos(for: track).tall ?? cachedVideos(for: track).square
    }

    /// Both saved cuts, without waiting; a cut whose file is gone reads nil.
    func cachedVideos(for track: Track) -> Videos {
        guard let key = Self.albumKey(track), let entry = entries[key] else { return Videos() }
        func existing(_ file: String?) -> URL? {
            guard let file else { return nil }
            let url = directory.appendingPathComponent(file)
            return FileManager.default.fileExists(atPath: url.path) ? url : nil
        }
        return Videos(tall: existing(entry.file), square: existing(entry.squareFile))
    }

    /// The video for the song's album, matched and downloaded when needed.
    func video(for track: Track) async -> URL? {
        let videos = await videos(for: track)
        return videos.tall ?? videos.square
    }

    /// Both cuts for the song's album, matched and downloaded when needed.
    /// The in-app headers play the tall cut; the lock screen's animated
    /// artwork asks for the square one, so they are fetched together.
    func videos(for track: Track) async -> Videos {
        guard let album = Self.albumKey(track) else { return Videos() }
        let saved = cachedVideos(for: track)
        if !saved.isEmpty, entries[album]?.variantsChecked == true {
            for url in [saved.tall, saved.square].compactMap({ $0 }) {
                try? FileManager.default.setAttributes([.modificationDate: now()], ofItemAtPath: url.path)
            }
            return saved
        }
        let song = Self.songKey(track, album: album)
        if isCurrent(entries[album]) || isCurrent(entries[song]) { return saved }
        if let failed = failures[song], now().timeIntervalSince(failed) < Self.failureLifetime { return saved }

        // Not tied to the caller: skipping on quickly must not throw away a
        // lookup that the next song of the album would start again.
        let task = inflight[song] ?? Task { try await self.load(track, album: album, song: song) }
        inflight[song] = task
        defer { if inflight[song] == task { inflight[song] = nil } }
        do {
            return try await task.value
        } catch {
            failures[song] = now()
            RunLog.warning(.playback, "动态封面查找失败：\(RunLog.describe(error))")
            return saved
        }
    }

    private func load(_ track: Track, album: String, song: String) async throws -> Videos {
        let started = generation
        switch try await fetcher.find(track) {
        case .video(let albumID, let tall, let square):
            // The tall cut keeps the plain file name older entries use.
            var names: [String] = []
            var videos = Videos()
            if let tall {
                let name = "\(albumID).mp4"
                videos.tall = try? await download(tall, named: name)
                if videos.tall != nil { names.append(name) }
            }
            if let square {
                let name = "\(albumID)-square.mp4"
                videos.square = try? await download(square, named: name)
                if videos.square != nil { names.append(name) }
            }
            guard videos.tall != nil || videos.square != nil else {
                throw MotionCoverStore.Failure.unusablePlaylist
            }
            // Cleared meanwhile: leave nothing behind.
            guard generation == started else {
                for url in [videos.tall, videos.square].compactMap({ $0 }) {
                    try? FileManager.default.removeItem(at: url)
                }
                return Videos()
            }
            entries[album] = Entry(file: videos.tall?.lastPathComponent,
                                   squareFile: videos.square?.lastPathComponent,
                                   variantsChecked: true, matched: true, checkedAt: now())
            trim(keeping: Set(names))
            save()
            RunLog.info(.playback, "已匹配动态封面（Apple Music 专辑 \(albumID)）")
            return videos
        case .noVideo:
            guard generation == started else { return Videos() }
            entries[album] = Entry(file: nil, variantsChecked: true, matched: true, checkedAt: now())
        case .unmatched:
            guard generation == started else { return Videos() }
            entries[song] = Entry(file: nil, matched: false, checkedAt: now())
        }
        save()
        return Videos()
    }

    private func download(_ playlist: URL, named name: String) async throws -> URL {
        let url = directory.appendingPathComponent(name)
        if !FileManager.default.fileExists(atPath: url.path) {
            try await fetcher.download(playlist, to: url)
        }
        return url
    }

    private func isCurrent(_ entry: Entry?) -> Bool {
        guard let entry, entry.file == nil, entry.squareFile == nil else { return false }
        return now().timeIntervalSince(entry.checkedAt) < (entry.matched ? Self.noVideoLifetime : Self.unmatchedLifetime)
    }

    /// Fast streaming-first candidates for the in-app player: a local file if
    /// already downloaded, otherwise remote URLs that pass a live probe (HLS
    /// `#EXTM3U` or MP4 byte-range 200/206). Playback starts on the remote URL
    /// immediately; a background task also persists the local cuts for lock
    /// screen and next launch. Never returns a negative-cached "none" quickly
    /// without asking the live catalog.
    func playableCandidates(for track: Track, excluding excluded: Set<URL> = []) async -> [URL] {
        let local = cached(for: track)
        if let local, !excluded.contains(local) { return [local] }
        let album = Self.albumKey(track)
        let remote = await fetcher.remoteVideoURLs(for: track)
        let filtered = remote.filter { !excluded.contains($0) }
        guard !filtered.isEmpty else {
            if let local { return [local] }
            return []
        }
        let verified = await fetcher.probeVideoURLs(Array(filtered.prefix(6)))
        if !verified.isEmpty {
            RunLog.info(.playback, "动态封面在线流式候选就绪 \(verified.count) 个（首候选 \(verified[0].host ?? "")）")
            // Persist local files in the background for lock screen & next cold start.
            if album != nil {
                let store = self
                Task { @MainActor in
                    _ = await store.videos(for: track)
                }
            }
            return verified
        }
        if let local { return [local] }
        // Probe failed for every URL (e.g. flaky network): still give AVPlayer the
        // first Apple/m8tec remote URLs to try directly — AVPlayer's own HLS stack
        // is often more resilient than a short probe.
        return Array(filtered.prefix(2))
    }

    func clear() {
        generation += 1
        entries = [:]
        failures = [:]
        try? FileManager.default.removeItem(at: directory)
    }

    private func save() {
        entries = entries.filter { $0.value.file != nil || $0.value.squareFile != nil || isCurrent($0.value) }
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? JSONEncoder().encode(entries).write(to: Self.index(in: directory), options: .atomic)
    }

    /// Drops the videos unused for longest once the folder outgrows its limit.
    private func trim(keeping current: Set<String>) {
        let keys: Set<URLResourceKey> = [.fileSizeKey, .contentModificationDateKey]
        let files = ((try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))) ?? [])
            .filter { $0.pathExtension == "mp4" }
            .compactMap { url in (try? url.resourceValues(forKeys: keys)).map {
                (url: url, size: Int64($0.fileSize ?? 0), used: $0.contentModificationDate ?? .distantPast)
            } }
        var total = files.reduce(0) { $0 + $1.size }
        for file in files.sorted(by: { $0.used < $1.used }) where total > Self.maximumBytes && !current.contains(file.url.lastPathComponent) {
            try? FileManager.default.removeItem(at: file.url)
            // An entry that loses one cut keeps the other; losing both
            // drops it so the album is looked up again when next played.
            for key in entries.keys {
                if entries[key]?.file == file.url.lastPathComponent { entries[key]?.file = nil }
                if entries[key]?.squareFile == file.url.lastPathComponent { entries[key]?.squareFile = nil }
            }
            entries = entries.filter { $0.value.file != nil || $0.value.squareFile != nil || isCurrent($0.value) }
            total -= file.size
        }
    }
}

/// The network side of motion covers.
struct MotionCoverFetcher: Sendable {
    /// Apple answers a desktop browser with the full page.
    private static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"
    private static let storefront = Storefront()

    /// Apple redirects other regions' pages to the visitor's own storefront,
    /// dropping the search; the redirect tells which one to ask instead.
    actor Storefront {
        private(set) var code = "cn"
        func learn(_ code: String) { self.code = code }
    }

    let session: URLSession

    init(session: URLSession = MotionCoverFetcher.defaultSession) { self.session = session }

    static let defaultSession: URLSession = {
        // Pages are parsed once and the result is kept, so nothing is cached
        // here; no cookies either, the pages are public.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 15
        configuration.timeoutIntervalForResource = 120
        configuration.allowsConstrainedNetworkAccess = true
        configuration.httpAdditionalHeaders = ["User-Agent": userAgent]
        return URLSession(configuration: configuration)
    }()

    func find(_ track: Track) async throws -> MotionCoverMatcher.Outcome {
        // Race all sources concurrently instead of waiting for a slow web HTML
        // scrape (up to 15s) before trying amp-api. First `.video` wins.
        let first = await raceVideoOutcomes(track)
        if let first { return first }
        return .unmatched
    }

    func remoteVideoURLs(for track: Track) async -> [URL] {
        async let apple = try? appleAmpArtwork(track)
        async let m8 = try? m8tecArtwork(track)
        async let ne = try? neteaseDynamicCover(track)
        var ordered: [URL] = []
        var seen = Set<URL>()
        for outcome in await [apple, m8, ne] {
            guard case .video(_, let tall, let square) = outcome else { continue }
            for url in [tall, square].compactMap({ $0 }) where seen.insert(url).inserted {
                ordered.append(url)
            }
        }
        return ordered
    }

    func probeVideoURLs(_ urls: [URL]) async -> [URL] {
        await withTaskGroup(of: (Int, URL?).self) { group in
            for (index, url) in urls.enumerated() {
                group.addTask { (index, await self.probeVideoURL(url) ? url : nil) }
            }
            var results: [(Int, URL)] = []
            for await (index, url) in group {
                if let url { results.append((index, url)) }
            }
            return results.sorted { $0.0 < $1.0 }.map(\.1)
        }
    }

    private func probeVideoURL(_ url: URL) async -> Bool {
        var request = URLRequest(url: url, timeoutInterval: 4.0)
        request.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15", forHTTPHeaderField: "User-Agent")
        if url.pathExtension.lowercased() == "m3u8" || url.absoluteString.contains(".m3u8") {
            guard let (data, response) = try? await session.data(for: request),
                  (response as? HTTPURLResponse)?.statusCode == 200 else { return false }
            return String(decoding: data.prefix(65_536), as: UTF8.self).contains("#EXTM3U")
        }
        request.setValue("bytes=0-1023", forHTTPHeaderField: "Range")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse,
              http.statusCode == 200 || http.statusCode == 206,
              !data.isEmpty else { return false }
        let type = (http.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        return !type.contains("text/html")
    }

    private func raceVideoOutcomes(_ track: Track) async -> MotionCoverMatcher.Outcome? {
        await withTaskGroup(of: MotionCoverMatcher.Outcome?.self) { group in
            group.addTask { try? await self.appleAmpArtwork(track) }
            group.addTask { try? await self.m8tecArtwork(track) }
            group.addTask { try? await self.neteaseDynamicCover(track) }
            group.addTask {
                let matcher = MotionCoverMatcher(
                    searchPage: { term in try await self.page("search", query: [URLQueryItem(name: "term", value: term)]) },
                    albumPage: { id in try await self.page("album/\(id)") }
                )
                return try? await matcher.find(track)
            }
            var fallback: MotionCoverMatcher.Outcome?
            for await outcome in group {
                guard let outcome else { continue }
                if case .video = outcome {
                    group.cancelAll()
                    return outcome
                }
                if fallback == nil { fallback = outcome }
            }
            return fallback
        }
    }

    /// the caller then keeps the still cover.
    private func m8tecArtwork(_ track: Track) async throws -> MotionCoverMatcher.Outcome? {
        guard let artist = track.artists.first?.name, !artist.isEmpty, !track.album.name.isEmpty else { return nil }
        // Its server fuzzy-matches and negative-caches: the base album
        // name (no Deluxe/Single suffix) hits far more often.
        let baseAlbum = track.album.name.replacingOccurrences(
            of: #"(?i)\s*[-–(\[]\s*(deluxe|single|ep|remaster(ed)?|explicit).*$"#,
            with: "", options: .regularExpression)
        for albumName in [baseAlbum, track.album.name] where !albumName.isEmpty {
            if let found = try? await m8tecSearch(artist: artist, album: albumName, track: track) {
                return found
            }
            if albumName == track.album.name { break }
        }
        return nil
    }

    private struct M8tecResponse: Decodable {
        let url: String?
        let url_tall: String?
        let artist: String?
        let album: String?
    }

    private func m8tecSearch(artist: String, album: String, track: Track) async throws -> MotionCoverMatcher.Outcome? {
        var address = URLComponents(string: "https://artwork.m8tec.top/api/v1/artwork/search")!
        address.queryItems = [
            URLQueryItem(name: "artist", value: artist),
            URLQueryItem(name: "album", value: album),
        ]
        let (data, response) = try await session.data(from: address.url!)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              let decoded = try? JSONDecoder().decode(M8tecResponse.self, from: data),
              Self.sameName(decoded.album ?? "", track.album.name),
              Self.sameName(decoded.artist ?? "", artist) else { return nil }
        func playlist(_ value: String?) -> URL? {
            guard let url = value.flatMap(URL.init(string:)), url.scheme == "https" else { return nil }
            return url
        }
        let tall = playlist(decoded.url_tall)
        let square = playlist(decoded.url)
        guard tall != nil || square != nil else { return nil }
        // The outcome's id becomes the cached file name, so it must be a
        // stable, filesystem-safe stand-in for the album.
        var hash: UInt64 = 0xcbf2_9ce4_8422_2325
        for byte in "\(artist)|\(track.album.name)".utf8 {
            hash = (hash ^ UInt64(byte)) &* 0x0000_0100_0000_01b3
        }
        return .video(albumID: "m8tec-\(String(hash, radix: 16))", tall: tall, square: square)
    }

    /// The API fuzzy-matches editions ("Deluxe", "Remastered"), so accept a
    /// name that contains or is contained by the wanted one, nothing looser.
    private static func sameName(_ found: String, _ wanted: String) -> Bool {
        func plain(_ text: String) -> String {
            var value = RecordingMatcher.normalized(text)
            // Edition suffixes and featuring credits do not change which
            // release's artwork this is.
            for suffix in ["deluxe", "deluxeedition", "remastered", "remaster",
                           "anniversaryedition", "expandededition", "specialedition",
                           "single", "ep"] where value.hasSuffix(suffix) {
                value = String(value.dropLast(suffix.count))
            }
            return value
        }
        let lhs = plain(found), rhs = plain(wanted)
        if !lhs.isEmpty, !rhs.isEmpty, lhs.contains(rhs) || rhs.contains(lhs) { return true }
        // Artist alias / co-credit: the first credited name matching is
        // enough alongside an album match checked by the caller.
        let foundFirst = RecordingMatcher.credits(in: found).first.map(RecordingMatcher.normalized) ?? ""
        let wantedFirst = RecordingMatcher.credits(in: wanted).first.map(RecordingMatcher.normalized) ?? ""
        return !foundFirst.isEmpty && foundFirst == wantedFirst
    }

    private func page(_ path: String, query: [URLQueryItem] = []) async throws -> String {
        for _ in 0..<2 {
            let code = await Self.storefront.code
            var address = URLComponents(string: "https://music.apple.com/\(code)/\(path)")!
            if !query.isEmpty { address.queryItems = query }
            let (data, response) = try await session.data(from: address.url!)
            guard let http = response as? HTTPURLResponse else { throw MotionCoverStore.Failure.badResponse }
            if http.statusCode == 404 { return "" }
            guard (200..<300).contains(http.statusCode) else { throw MotionCoverStore.Failure.badResponse }
            if let landed = Self.storefrontCode(in: http.url), landed != code {
                await Self.storefront.learn(landed)
                continue
            }
            return String(decoding: data, as: UTF8.self)
        }
        throw MotionCoverStore.Failure.badResponse
    }

    static func storefrontCode(in url: URL?) -> String? {
        guard let code = url?.pathComponents.dropFirst().first, code.count == 2,
              code.allSatisfy({ $0.isASCII && $0.isLowercase }) else { return nil }
        return code
    }

    func download(_ master: URL, to destination: URL) async throws {
        if master.pathExtension.lowercased() == "mp4" {
            // A plain video file (NetEase dynamic cover), not an HLS
            // playlist: download it as-is, size-capped.
            let (file, response) = try await session.download(from: master)
            defer { try? FileManager.default.removeItem(at: file) }
            let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value ?? 0
            guard (response as? HTTPURLResponse)?.statusCode == 200,
                  size > 0, size <= MotionCoverStore.maximumFileBytes else {
                throw MotionCoverStore.Failure.badResponse
            }
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(),
                                                    withIntermediateDirectories: true)
            try? FileManager.default.removeItem(at: destination)
            try FileManager.default.moveItem(at: file, to: destination)
            return
        }
        guard let variant = MotionCoverPlaylist.variant(in: try await text(master), at: master),
              let media = MotionCoverPlaylist.mediaFile(in: try await text(variant), at: variant) else {
            throw MotionCoverStore.Failure.unusablePlaylist
        }
        guard media.length <= MotionCoverStore.maximumFileBytes else { throw MotionCoverStore.Failure.tooLarge }
        let (file, response) = try await session.download(from: media.url)
        defer { try? FileManager.default.removeItem(at: file) }
        let size = (try? FileManager.default.attributesOfItem(atPath: file.path)[.size] as? NSNumber)?.int64Value
        guard (response as? HTTPURLResponse)?.statusCode == 200, size == media.length else { throw MotionCoverStore.Failure.badResponse }
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? FileManager.default.removeItem(at: destination)
        try FileManager.default.moveItem(at: file, to: destination)
    }

    private func text(_ url: URL) async throws -> String {
        let (data, response) = try await session.data(from: url)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw MotionCoverStore.Failure.badResponse }
        return String(decoding: data, as: UTF8.self)
    }
}

// MARK: - Apple amp-api editorialVideo (direct)

extension MotionCoverFetcher {
    private static let ampTokenCache = AmpTokenCache()

    actor AmpTokenCache {
        var token: String?
        var expiry = Date.distantPast
        func get() -> String? { expiry > Date() ? token : nil }
        func set(_ value: String, expiry: Date) { token = value; self.expiry = expiry }
    }

    /// iTunes Search (multi-storefront) finds album IDs, then the web
    /// catalog API returns editorialVideo with only the anonymous web
    /// token. Far higher hit rate than scraping album pages: editions
    /// and other storefronts' releases are all candidates.
    func appleAmpArtwork(_ track: Track) async throws -> MotionCoverMatcher.Outcome? {
        guard let artist = track.artists.first?.name, !artist.isEmpty,
              !track.album.name.isEmpty, let token = await ampWebToken() else { return nil }
        let baseAlbum = track.album.name.replacingOccurrences(
            of: #"(?i)\s*[-–(\[]\s*(deluxe|single|ep|remaster(ed)?|explicit).*$"#,
            with: "", options: .regularExpression)

        // Round 1: album search across 4 storefronts concurrently (not 6 serial round-trips).
        var candidates: [(id: Int, storefront: String)] = []
        var seen = Set<String>()
        func add(_ id: Int, _ country: String) {
            let code = country.lowercased()
            if seen.insert("\(code)-\(id)").inserted { candidates.append((id, code)) }
        }
        await withTaskGroup(of: (String, [[String: Any]]).self) { group in
            for country in ["CN", "US", "HK", "TW"] {
                group.addTask { (country, await self.itunesSearch(term: "\(artist) \(track.album.name)", entity: "album", country: country)) }
            }
            for await (country, items) in group {
                for item in items {
                    guard let id = (item["collectionId"] as? NSNumber)?.intValue,
                          Self.sameName(item["collectionName"] as? String ?? "", track.album.name),
                          Self.sameName(item["artistName"] as? String ?? "", artist)
                    else { continue }
                    add(id, country)
                }
            }
        }

        // Round 2 (single/EP editions): reverse lookup via song in parallel.
        if candidates.isEmpty {
            await withTaskGroup(of: (String, [[String: Any]]).self) { group in
                for (country, albumTerm) in [("CN", track.album.name), ("US", track.album.name), ("HK", baseAlbum), ("TW", baseAlbum)] {
                    group.addTask { (country, await self.itunesSearch(term: "\(artist) \(albumTerm)", entity: "song", country: country)) }
                }
                for await (country, items) in group {
                    for item in items {
                        guard let id = (item["collectionId"] as? NSNumber)?.intValue,
                              Self.sameName(item["trackName"] as? String ?? "", track.name),
                              Self.sameName(item["artistName"] as? String ?? "", artist)
                        else { continue }
                        add(id, country)
                    }
                }
            }
        }
        guard !candidates.isEmpty else { return nil }

        // Fetch editorialVideo for up to 8 album/storefront pairs concurrently; first hit wins.
        let slice = Array(candidates.prefix(8))
        return await withTaskGroup(of: MotionCoverMatcher.Outcome?.self) { group in
            for candidate in slice {
                group.addTask {
                    guard let url = URL(string: "https://amp-api.music.apple.com/v1/catalog/\(candidate.storefront)/albums/\(candidate.id)?extend=editorialVideo")
                    else { return nil }
                    var request = URLRequest(url: url, timeoutInterval: 7)
                    request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
                    request.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
                    request.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
                    guard let (data, response) = try? await self.session.data(for: request),
                          (response as? HTTPURLResponse)?.statusCode == 200,
                          let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let first = (json["data"] as? [[String: Any]])?.first,
                          let attributes = first["attributes"] as? [String: Any],
                          let editorial = attributes["editorialVideo"] as? [String: Any]
                    else { return nil }
                    func video(_ keys: [String]) -> URL? {
                        for key in keys {
                            if let text = (editorial[key] as? [String: Any])?["video"] as? String,
                               let url = URL(string: text), url.scheme == "https" { return url }
                        }
                        return nil
                    }
                    var tall = video(["motionTallVideo3x4", "motionDetailTall"])
                    var square = video(["motionSquareVideo1x1", "motionDetailSquare"])
                    if tall == nil && square == nil {
                        for (key, value) in editorial {
                            guard let text = (value as? [String: Any])?["video"] as? String,
                                  let url = URL(string: text), url.scheme == "https" else { continue }
                            if key.lowercased().contains("tall") { tall = tall ?? url }
                            else { square = square ?? url }
                        }
                    }
                    guard tall != nil || square != nil else { return nil }
                    return .video(albumID: "\(candidate.id)", tall: tall, square: square) as MotionCoverMatcher.Outcome
                }
            }
            for await outcome in group {
                if case .video = outcome {
                    group.cancelAll()
                    return outcome
                }
            }
            return nil
        }
    }

    private func itunesSearch(term: String, entity: String, country: String) async -> [[String: Any]] {
        var address = URLComponents(string: "https://itunes.apple.com/search")!
        address.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "10"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = address.url else { return [] }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return await parseItunes(req)
    }

    private func parseItunes(_ req: URLRequest) async -> [[String: Any]] {
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return [] }
        return json["results"] as? [[String: Any]] ?? []
    }

    private func ampWebToken() async -> String? {
        if let cached = await Self.ampTokenCache.get() { return cached }
        guard let pageURL = URL(string: "https://music.apple.com/us/browse"),
              let (pageData, _) = try? await session.data(from: pageURL),
              let page = String(data: pageData, encoding: .utf8),
              let scriptPath = Self.firstRegexMatch(in: page, pattern: "/assets/index~[^\"']+\\.js"),
              let scriptURL = URL(string: "https://music.apple.com" + scriptPath),
              let (scriptData, _) = try? await session.data(from: scriptURL),
              let script = String(data: scriptData, encoding: .utf8)
        else { return nil }
        for token in Self.allRegexMatches(in: script,
                                          pattern: "eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+") {
            let parts = token.split(separator: ".")
            guard parts.count == 3,
                  let header = Self.decodeJWTSegment(String(parts[0])),
                  header["kid"] as? String == "WebPlayKid" else { continue }
            var expiry = Date().addingTimeInterval(3600)
            if let payload = Self.decodeJWTSegment(String(parts[1])),
               let exp = payload["exp"] as? TimeInterval {
                expiry = Date(timeIntervalSince1970: exp - 3600)
            }
            await Self.ampTokenCache.set(token, expiry: expiry)
            return token
        }
        return nil
    }

    private static func firstRegexMatch(in text: String, pattern: String) -> String? {
        allRegexMatches(in: text, pattern: pattern).first
    }

    private static func allRegexMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private static func decodeJWTSegment(_ part: String) -> [String: Any]? {
        var base64 = part.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
