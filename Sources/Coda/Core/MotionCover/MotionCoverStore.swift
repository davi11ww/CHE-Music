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

    /// `unavailable`: no dynamic-cover source could answer (offline, no
    /// login, WAF/rate-limit, token failure). Never a negative cache entry.
    enum Failure: Error { case badResponse, unusablePlaylist, tooLarge, unavailable }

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
    /// screen and next launch. Confirmed negatives and failure cooldowns are
    /// honoured here too, so a song with no motion cover does not hit every
    /// catalog again on every track change — but an unavailable lookup
    /// (offline / no login / rate-limited) is only cooled down in memory,
    /// never written as a "no motion cover" negative.
    func playableCandidates(for track: Track, excluding excluded: Set<URL> = []) async -> [URL] {
        let local = cached(for: track)
        if let local, !excluded.contains(local) { return [local] }
        guard let album = Self.albumKey(track) else { return [] }
        let song = Self.songKey(track, album: album)
        if isCurrent(entries[album]) || isCurrent(entries[song]) { return [] }
        if let failed = failures[song], now().timeIntervalSince(failed) < Self.failureLifetime { return [] }

        let lookup = await fetcher.remoteLookup(for: track, excluding: excluded)
        guard let albumID = lookup.albumID else {
            switch lookup.negative {
            case .noVideo:
                // A matched release definitively has no motion artwork.
                if entries[album]?.file == nil, entries[album]?.squareFile == nil {
                    entries[album] = Entry(file: nil, variantsChecked: true,
                                           matched: true, checkedAt: now())
                    save()
                }
            case .unmatched:
                // Catalogs answered; no release matched this song.
                if entries[song]?.file == nil, entries[song]?.squareFile == nil {
                    entries[song] = Entry(file: nil, matched: false, checkedAt: now())
                    save()
                }
            default:
                // No negative classification: either every found URL was
                // excluded by the caller (nothing to remember) or no
                // source was reachable (unavailable: cool down briefly,
                // in memory only, so being offline is never cached as
                // "no cover").
                if lookup.negative == nil, !lookup.sawExcludedVideo {
                    failures[song] = now()
                }
            }
            return []
        }
        // Tall first for the in-app header, square as its fallback; the
        // identity of each cut is kept alongside for the local persist.
        let urls = [lookup.tall, lookup.square].compactMap { $0 }
            .filter { !excluded.contains($0) }
        guard !urls.isEmpty else { return [] }
        let verified = await fetcher.probeVideoURLs(Array(urls.prefix(6)))
        if !verified.isEmpty {
            RunLog.info(.playback, "动态封面在线流式候选就绪 \(verified.count) 个（首候选 \(verified[0].host ?? "")）")
            failures[song] = nil
            // Persist the already-found streams locally in the background;
            // do not run a second catalog search through videos(for:).
            // Only probe-verified cuts are persisted, each under its own
            // tall/square identity — never by position in `verified`,
            // whose first element is the square cut when the tall probe
            // failed.
            let verifiedSet = Set(verified)
            let tall = lookup.tall.flatMap { url -> URL? in
                verifiedSet.contains(url) && !excluded.contains(url) ? url : nil
            }
            let square = lookup.square.flatMap { url -> URL? in
                verifiedSet.contains(url) && !excluded.contains(url) ? url : nil
            }
            let store = self
            Task { @MainActor in
                await store.persistStreamingVideos(album: album, albumID: albumID,
                                                   tall: tall, square: square)
            }
            return verified
        }
        // Probe failed for every URL (e.g. flaky network): still give AVPlayer the
        // first remote URLs to try directly — AVPlayer's own HLS stack
        // is often more resilient than a short probe. Nothing is persisted
        // or negative-cached on a probe failure.
        return Array(urls.prefix(2))
    }

    /// Downloads the streaming cuts that were already found and verified,
    /// labelled by the cut each URL actually is. A cut that fails to
    /// download leaves `variantsChecked` unset so a later lookup can fill
    /// it in, and never starts a failure cooldown: the stream itself
    /// worked, so the next play must be allowed to stream again.
    private func persistStreamingVideos(album: String, albumID: String,
                                        tall: URL?, square: URL?) async {
        let started = generation
        var names: [String] = []
        var tallFile: String?
        var squareFile: String?
        if let tall {
            let name = "\(albumID).mp4"
            if let saved = try? await download(tall, named: name) {
                tallFile = saved.lastPathComponent
                names.append(name)
            }
        }
        if let square {
            let name = "\(albumID)-square.mp4"
            if let saved = try? await download(square, named: name) {
                squareFile = saved.lastPathComponent
                names.append(name)
            }
        }
        guard tallFile != nil || squareFile != nil else {
            RunLog.warning(.playback, "动态封面流式回写失败，保留在线播放")
            return
        }
        // Cleared meanwhile: leave nothing behind.
        guard generation == started else {
            for name in names {
                try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
            }
            return
        }
        // Keep a cut downloaded earlier that this lookup did not replace.
        let existing = entries[album]
        func kept(_ file: String?) -> String? {
            guard let file,
                  FileManager.default.fileExists(atPath: directory.appendingPathComponent(file).path)
            else { return nil }
            return file
        }
        let mergedTall = tallFile ?? kept(existing?.file)
        let mergedSquare = squareFile ?? kept(existing?.squareFile)
        let everyKnownCutSaved = (tall == nil || tallFile != nil)
            && (square == nil || squareFile != nil)
        entries[album] = Entry(file: mergedTall, squareFile: mergedSquare,
                               variantsChecked: existing?.variantsChecked == true || everyKnownCutSaved,
                               matched: true, checkedAt: now())
        trim(keeping: Set(names + [mergedTall, mergedSquare].compactMap { $0 }))
        save()
        RunLog.info(.playback, "动态封面已缓存到本地（流式回写）")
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

    /// The classified result of asking every dynamic-cover source.
    /// Exactly one of these holds:
    /// - `albumID != nil`: a verified video, with its tall/square cuts
    ///   identified (either may be absent, never both);
    /// - `negative == .noVideo`: a matched release has no motion artwork;
    /// - `negative == .unmatched`: sources answered, no release matched;
    /// - all nil: unavailable — no source could answer (offline, missing
    ///   login, WAF, token/rate-limit failure). This must never be cached
    ///   as a negative; callers only cool down briefly in memory.
    /// `sawExcludedVideo` separates "found, but the caller excluded every
    /// URL" from unavailable, so it starts no cooldown either.
    struct RemoteLookup: Sendable {
        var albumID: String?
        var tall: URL?
        var square: URL?
        var negative: MotionCoverMatcher.Outcome?
        var sawExcludedVideo = false

        var urls: [URL] { [tall, square].compactMap { $0 } }
    }

    func find(_ track: Track) async throws -> MotionCoverMatcher.Outcome {
        let lookup = await remoteLookup(for: track)
        if let albumID = lookup.albumID {
            return .video(albumID: albumID, tall: lookup.tall, square: lookup.square)
        }
        if let negative = lookup.negative { return negative }
        // All sources returned nil: unavailable, not a confirmed miss.
        throw MotionCoverStore.Failure.unavailable
    }

    /// Races all sources; first usable `.video` wins and cancels the rest.
    /// Without a video, the strongest classification wins: `.noVideo`
    /// (a matched release proved there is no artwork) over `.unmatched`
    /// (sources answered, nothing matched) over unavailable (every source
    /// returned nil/threw — e.g. NetEase without a login cookie, Apple
    /// cooling down after a 429, or the network being down).
    func remoteLookup(for track: Track, excluding excluded: Set<URL> = []) async -> RemoteLookup {
        await withTaskGroup(of: MotionCoverMatcher.Outcome?.self,
                            returning: RemoteLookup.self) { group in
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
            var noVideo = false
            var unmatched = false
            var sawExcludedVideo = false
            for await outcome in group {
                guard let outcome else { continue }
                switch outcome {
                case .video(let albumID, let tall, let square):
                    let usable = [tall, square].compactMap { $0 }
                        .contains { !excluded.contains($0) }
                    guard usable else {
                        sawExcludedVideo = true
                        continue
                    }
                    group.cancelAll()
                    return RemoteLookup(albumID: albumID, tall: tall, square: square)
                case .noVideo:
                    noVideo = true
                case .unmatched:
                    unmatched = true
                }
            }
            if noVideo { return RemoteLookup(negative: .noVideo, sawExcludedVideo: sawExcludedVideo) }
            if unmatched { return RemoteLookup(negative: .unmatched, sawExcludedVideo: sawExcludedVideo) }
            return RemoteLookup(sawExcludedVideo: sawExcludedVideo)
        }
    }

    /// URL-only helper over the classified lookup.
    func remoteVideoURLs(for track: Track) async -> [URL] {
        await remoteLookup(for: track).urls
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
    /// iTunes Search finds song/album candidates across storefronts; every
    /// hit is strictly verified before its album's `editorialVideo` is
    /// fetched: song hits on title + artist + album + duration with the
    /// shared `RecordingMatcher`, album hits by proving the recording is
    /// on the release's track list at the right length. Loose name
    /// similarity (`sameName`) is not enough here — the wrong release's
    /// motion cover is worse than none.
    ///
    /// Everything is serial with early stops, never a concurrent fan-out:
    /// storefront searches run one at a time and stop once two storefronts
    /// yielded candidates, and `editorialVideo` fetches go one at a time
    /// through `AppleCatalogClient`'s shared gate (strictly serial, at
    /// least 800ms apart), skipping entirely while it is cooling down
    /// after a 429. Parallel searches plus parallel amp-api fetches was
    /// exactly the burst shape that trips Apple's per-account limit and
    /// starves the AM plugin sharing the quota.
    ///
    /// Classification: verified release without artwork is `.noVideo`;
    /// searches that answered but matched nothing are `.unmatched`;
    /// unreachable searches, a cooling-down/failed amp-api call, or album
    /// candidates whose track list could not prove the recording are nil
    /// (unavailable), never a negative.
    func appleAmpArtwork(_ track: Track) async throws -> MotionCoverMatcher.Outcome? {
        guard let artist = track.artists.first?.name, !artist.isEmpty,
              !track.album.name.isEmpty else { return nil }
        // Optional lookup: never add to an amp-api rate-limit pile-up.
        if await AppleCatalogClient.shared.isCoolingDown { return nil }
        let target = RecordingTarget(track: track)

        struct Candidate {
            let id: Int
            let storefront: String
            let score: Double
            let verifiedBySong: Bool
            let albumName: String
        }
        var candidates: [Candidate] = []
        var seenIDs = Set<String>()
        var anySearchSucceeded = false

        func add(_ id: Int, _ country: String, score: Double,
                 verifiedBySong: Bool, albumName: String) {
            let storefront = country.lowercased()
            let key = "\(storefront)-\(id)"
            if let existing = candidates.firstIndex(where: { "\($0.storefront)-\($0.id)" == key }) {
                if score > candidates[existing].score
                    || (verifiedBySong && !candidates[existing].verifiedBySong) {
                    candidates[existing] = Candidate(id: id, storefront: storefront, score: score,
                                                     verifiedBySong: verifiedBySong, albumName: albumName)
                }
            } else if seenIDs.insert(key).inserted {
                candidates.append(Candidate(id: id, storefront: storefront, score: score,
                                            verifiedBySong: verifiedBySong, albumName: albumName))
            }
        }

        // Pass 1: song search, serially per storefront with an early stop.
        // Supplies trackName, artistName, collectionName and
        // trackTimeMillis, so the recording itself is verified before any
        // editorialVideo request.
        var storefrontsWithCandidates = 0
        for country in ["CN", "US", "HK", "TW"] {
            if Task.isCancelled || storefrontsWithCandidates >= 2 { break }
            let before = candidates.count
            guard let items = await itunesSearch(term: "\(track.name) \(artist)",
                                                 entity: "song", country: country, limit: 25)
            else { continue }
            anySearchSucceeded = true
            for item in items {
                guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                      let album = item["collectionName"] as? String,
                      MotionCoverMatcher.sameRelease(album, track.album.name),
                      let title = item["trackName"] as? String else { continue }
                let credits = RecordingMatcher.credits(in: item["artistName"] as? String ?? "")
                let millis = (item["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0
                let seconds = millis > 0 ? millis / 1000 : 0
                guard let score = RecordingMatcher.score(
                    title: title, artists: credits, album: album, duration: seconds,
                    target: target, policy: .playback) else { continue }
                add(id, country, score: score, verifiedBySong: true, albumName: album)
            }
            if candidates.count > before { storefrontsWithCandidates += 1 }
        }

        // Pass 2: album search only when the song lookup found nothing
        // usable, again serially with the same early stop. These
        // candidates are verified by the album's track list below before
        // being accepted.
        if candidates.isEmpty {
            storefrontsWithCandidates = 0
            for country in ["CN", "US", "HK", "TW"] {
                if Task.isCancelled || storefrontsWithCandidates >= 2 { break }
                let before = candidates.count
                guard let items = await itunesSearch(term: "\(artist) \(track.album.name)",
                                                     entity: "album", country: country, limit: 20)
                else { continue }
                anySearchSucceeded = true
                for item in items {
                    guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                          let album = item["collectionName"] as? String,
                          MotionCoverMatcher.sameRelease(album, track.album.name),
                          let artistName = item["artistName"] as? String,
                          RecordingMatcher.creditsMainArtist(
                            RecordingMatcher.credits(in: artistName), target: target)
                    else { continue }
                    add(id, country, score: 1, verifiedBySong: false, albumName: album)
                }
                if candidates.count > before { storefrontsWithCandidates += 1 }
            }
        }
        guard !candidates.isEmpty else { return anySearchSucceeded ? .unmatched : nil }

        // Serial through the shared amp-api gate, first hit wins — never
        // concurrent editorialVideo fetches. Song-verified candidates
        // first, then by match score.
        let ranked = candidates.sorted {
            if $0.verifiedBySong != $1.verifiedBySong { return $0.verifiedBySong }
            return $0.score > $1.score
        }
        var sawNoVideo = false
        for candidate in ranked.prefix(6) {
            if Task.isCancelled { return nil }
            // A 429 cooldown may have started meanwhile (host or plugin
            // traffic): stop instead of queueing more amp-api work.
            if await AppleCatalogClient.shared.isCoolingDown { break }
            var query = [URLQueryItem(name: "extend", value: "editorialVideo")]
            if !candidate.verifiedBySong {
                query.append(URLQueryItem(name: "include", value: "tracks"))
            }
            guard let json = await AppleCatalogClient.shared.get(
                path: "/v1/catalog/\(candidate.storefront)/albums/\(candidate.id)",
                query: query),
                  let first = (json["data"] as? [[String: Any]])?.first,
                  let attributes = first["attributes"] as? [String: Any]
            else { continue }
            // Album-search candidates must prove the recording is on the
            // release at the right length; song-search candidates already
            // passed the same RecordingMatcher check. An unproven
            // candidate is discarded, not counted as `.noVideo`.
            if !candidate.verifiedBySong {
                let tracks = ((first["relationships"] as? [String: Any])?["tracks"] as? [String: Any])?["data"] as? [[String: Any]] ?? []
                let matched = tracks.contains { item in
                    guard let attrs = item["attributes"] as? [String: Any],
                          let title = attrs["name"] as? String else { return false }
                    let artists = RecordingMatcher.credits(in: attrs["artistName"] as? String ?? "")
                    let seconds = ((attrs["durationInMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000
                    return RecordingMatcher.score(
                        title: title,
                        artists: artists.isEmpty ? [artist] : artists,
                        album: candidate.albumName, duration: seconds,
                        target: target, policy: .playback) != nil
                }
                guard matched else { continue }
            }
            let editorial = attributes["editorialVideo"] as? [String: Any] ?? [:]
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
                // Unknown editorial keys are ignored rather than guessed
                // into a cut: only a key naming its shape may fill it.
                for (key, value) in editorial {
                    guard let text = (value as? [String: Any])?["video"] as? String,
                          let url = URL(string: text), url.scheme == "https" else { continue }
                    if key.lowercased().contains("tall") { tall = tall ?? url }
                    else if key.lowercased().contains("square") { square = square ?? url }
                }
            }
            if tall != nil || square != nil {
                return .video(albumID: "\(candidate.id)", tall: tall, square: square)
            }
            // Verified release, amp-api answered, no motion artwork.
            sawNoVideo = true
        }
        return sawNoVideo ? .noVideo : nil
    }

    /// Nil when the search could not be answered (network failure,
    /// non-200, undecodable body) so callers can tell unavailable from a
    /// search that answered with no matching release.
    private func itunesSearch(term: String, entity: String, country: String,
                              limit: Int = 10) async -> [[String: Any]]? {
        var address = URLComponents(string: "https://itunes.apple.com/search")!
        address.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "\(limit)"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = address.url else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 6)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return await parseItunes(req)
    }

    private func parseItunes(_ req: URLRequest) async -> [[String: Any]]? {
        guard let (data, response) = try? await session.data(for: req),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json["results"] as? [[String: Any]] ?? []
    }
}

// MARK: - Artist page motion backdrop

/// One artist's Apple Music motion background, resolved from the public
/// artist page (`ArtistDetailHeader.videoArtwork` / `wideVideoArtwork`).
/// The page is fetched through the same storefront-aware path as motion
/// covers; the square cut is preferred on phones, with the wide cut as a
/// fallback. A variant URL is chosen locally so playback stays within the
/// same phone-sized bitrate ceiling as album motion covers.
extension MotionCoverFetcher {
    func artistMotionLookup(appleArtistID: String) async -> ArtistMotionLookupResult {
        guard !appleArtistID.isEmpty, appleArtistID.allSatisfy(\.isNumber) else { return .none }
        let html: String
        do {
            html = try await page("artist/\(appleArtistID)")
        } catch {
            return .unavailable
        }
        guard !html.isEmpty, let motion = AppleMusicPage.artistMotion(html) else { return .none }
        guard let master = motion.squareVideo ?? motion.wideVideo else { return .none }
        var stream = master
        if let masterText = try? await text(master),
           let variant = MotionCoverPlaylist.variant(in: masterText, at: master,
                                                     widthLimit: 1100,
                                                     bandwidthLimit: 3_000_000) {
            stream = variant
        }
        return .motion(ArtistMotionBackdrop(
            appleArtistID: appleArtistID,
            videoURL: stream,
            previewImageURL: motion.squarePreview ?? motion.widePreview,
            backgroundColorHex: motion.backgroundColor
        ))
    }
}
