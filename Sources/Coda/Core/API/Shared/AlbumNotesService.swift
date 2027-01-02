import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Album introduction （专辑介绍） fetched from a real catalog when the
/// platform plugin returned none.
///
/// Order: the plugin's own `description` always wins (the album page only
/// calls this when it is empty). Next, the album's own platform by its
/// native id — NetEase `weapi/v1/album/{id}` (`album.description`), or
/// Apple Music `amp-api` `editorialNotes` for an Apple Music album. Last,
/// a cross-catalog lookup: NetEase album search, then Apple Music via
/// iTunes Search + `amp-api`. Every cross-catalog hit is strictly
/// verified before its notes are shown — same release title, main artist
/// credited, and the album's first recording present on the candidate's
/// track list at the right length (`RecordingMatcher`, playback policy).
/// No verified notes, no section: nothing is invented or borrowed from a
/// same-named album by someone else.
///
/// Rate-limit discipline: NetEase goes through `WeAPI`'s serial gate;
/// Apple goes through `AppleCatalogClient`'s shared serial gate (800ms
/// spacing, cache, 429 cooldown) and is skipped entirely while that
/// client is cooling down, so this never adds to an amp-api pile-up.
/// Results are cached on disk (hits 30 days, answered misses 3 days);
/// a lookup that could not be answered is not remembered as "no notes".
actor AlbumNotesService {
    static let shared = AlbumNotesService()

    struct Request: Sendable {
        /// Host album id + provider: the cache key.
        let albumID: Int
        let provider: MusicProvider
        /// The album's id on its own platform, when the catalog knows it.
        let nativeAlbumID: String?
        let albumName: String
        let artistName: String
        /// First track, for proving a cross-catalog candidate is this release.
        let trackName: String?
        let trackArtists: [String]
        let trackDuration: TimeInterval
        let trackAliases: [String]
    }

    struct Notes: Sendable, Equatable {
        let text: String
        /// Where the text came from, shown as a caption under it.
        let source: String
    }

    /// Real catalog metadata fetched for the phone album page: editorial
    /// notes, primary genre, release date, label and copyright. Every field is
    /// optional and only populated from a verified Apple Music album response
    /// (or a verified NetEase editorial note fallback); the page hides any
    /// field that stays nil instead of rendering a placeholder.
    struct Metadata: Sendable, Equatable {
        let notes: String?
        let genre: String?
        let releaseDate: String?
        let recordLabel: String?
        let copyright: String?
        let source: String

        /// Four-digit release year parsed from Apple's `YYYY-MM-DD` value.
        var year: Int? {
            guard let releaseDate, releaseDate.count >= 4 else { return nil }
            let prefix = releaseDate.prefix(4)
            guard prefix.allSatisfy(\.isNumber) else { return nil }
            return Int(prefix)
        }
    }

    private enum Outcome {
        case found(Notes)
        /// A catalog answered and this release has no notes there.
        case answeredNone
        /// Nothing could be answered (network, WAF, 429 cooldown).
        case unavailable
    }

    private enum MetadataOutcome {
        case found(Metadata)
        case answeredNone
        case unavailable
    }

    private struct Entry: Codable {
        var text: String?
        var source: String?
        var genre: String? = nil
        var releaseDate: String? = nil
        var recordLabel: String? = nil
        var copyright: String? = nil
        var expiresAt: Date

        func metadata() -> Metadata? {
            let hasValue = text != nil || genre != nil || releaseDate != nil
                || recordLabel != nil || copyright != nil
            guard hasValue else { return nil }
            return Metadata(notes: text, genre: genre, releaseDate: releaseDate,
                            recordLabel: recordLabel, copyright: copyright,
                            source: source ?? "Apple Music")
        }
    }

    private var memory: [String: Entry] = [:]
    private var diskLoaded = false
    private var inflight: [String: Task<Notes?, Never>] = [:]
    private var metadataInflight: [String: Task<Metadata?, Never>] = [:]
    private let session: URLSession

    private static let hitLifetime: TimeInterval = 30 * 24 * 3600
    private static let missLifetime: TimeInterval = 3 * 24 * 3600
    /// Unanswered lookups retry on a later visit, but not on every
    /// re-render of this one.
    private static let unavailableLifetime: TimeInterval = 600

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.ephemeral
            config.timeoutIntervalForRequest = 8
            config.timeoutIntervalForResource = 16
            self.session = URLSession(configuration: config)
        }
    }

    func notes(for request: Request) async -> Notes? {
        let key = "\(request.provider.rawValue):\(request.albumID)"
        loadDiskIfNeeded()
        if let entry = memory[key], entry.expiresAt > Date() {
            guard let text = entry.text, let source = entry.source else { return nil }
            return Notes(text: text, source: source)
        }
        if let existing = inflight[key] { return await existing.value }
        let task = Task { await self.fetch(request, key: key) }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    private func fetch(_ request: Request, key: String) async -> Notes? {
        let outcome = await lookup(request)
        switch outcome {
        case .found(let notes):
            store(Entry(text: notes.text, source: notes.source,
                        expiresAt: Date().addingTimeInterval(Self.hitLifetime)), key: key, persist: true)
            return notes
        case .answeredNone:
            store(Entry(text: nil, source: nil,
                        expiresAt: Date().addingTimeInterval(Self.missLifetime)), key: key, persist: true)
            return nil
        case .unavailable:
            memory[key] = Entry(text: nil, source: nil,
                                expiresAt: Date().addingTimeInterval(Self.unavailableLifetime))
            return nil
        }
    }

    /// Phone album page metadata: Apple Music is queried first for genre,
    /// editorial notes, release date, record label and copyright using the
    /// same strict release-identity verification as the notes lookup. If
    /// Apple has no notes for this release, a verified NetEase editorial note
    /// may still fill the introduction; genre/release metadata stays nil
    /// rather than inventing or showing a placeholder.
    /// When `appleOnly` is true (phone album page), only verified Apple Music
    /// fields are returned — never a NetEase editorial fallback or cache entry.
    func metadata(for request: Request, appleOnly: Bool = false) async -> Metadata? {
        let namespace = appleOnly ? "meta.am.v2" : "meta"
        let key = "\(namespace):\(request.provider.rawValue):\(request.albumID)"
        loadDiskIfNeeded()
        if let entry = memory[key], entry.expiresAt > Date() {
            return entry.metadata()
        }
        if let existing = metadataInflight[key] { return await existing.value }
        let task = Task { await self.fetchMetadata(request, key: key, appleOnly: appleOnly) }
        metadataInflight[key] = task
        let result = await task.value
        metadataInflight[key] = nil
        return result
    }

    private func fetchMetadata(_ request: Request, key: String, appleOnly: Bool) async -> Metadata? {
        let outcome = await lookupMetadata(request, appleOnly: appleOnly)
        switch outcome {
        case .found(let metadata):
            store(Entry(text: metadata.notes, source: metadata.source,
                        genre: metadata.genre, releaseDate: metadata.releaseDate,
                        recordLabel: metadata.recordLabel, copyright: metadata.copyright,
                        expiresAt: Date().addingTimeInterval(Self.hitLifetime)),
                  key: key, persist: true)
            return metadata
        case .answeredNone:
            store(Entry(text: nil, source: nil,
                        expiresAt: Date().addingTimeInterval(Self.missLifetime)),
                  key: key, persist: true)
            return nil
        case .unavailable:
            memory[key] = Entry(text: nil, source: nil,
                                expiresAt: Date().addingTimeInterval(Self.unavailableLifetime))
            return nil
        }
    }

    private func lookupMetadata(_ request: Request, appleOnly: Bool = false) async -> MetadataOutcome {
        let albumName = request.albumName.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistName = request.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !albumName.isEmpty, !artistName.isEmpty else { return .answeredNone }
        let target = RecordingTarget(
            title: request.trackName ?? albumName,
            artists: request.trackArtists.isEmpty ? [artistName] : request.trackArtists,
            album: albumName, duration: request.trackDuration, aliases: request.trackAliases)

        var appleMetadata: Metadata?
        var appleAnswered = false
        let appleOutcome: MetadataOutcome
        if request.provider.rawValue.contains("apple"),
           let native = request.nativeAlbumID, let appleID = Int(native), appleID > 0 {
            appleOutcome = await appleAlbumMetadata(id: appleID, storefronts: ["cn", "us"],
                                                    request: request, target: target, verifyTracks: false)
        } else {
            appleOutcome = await appleSearchMetadata(request: request, target: target)
        }
        switch appleOutcome {
        case .found(let metadata):
            appleMetadata = metadata
            appleAnswered = true
        case .answeredNone:
            appleAnswered = true
        case .unavailable:
            break
        }

        // Preserve a real editorial fallback only when Apple had no notes for
        // this verified release; genre and release metadata remain Apple-only.
        var fallbackNotes: String?
        if !appleOnly, appleMetadata?.notes == nil {
            if request.provider == .netease, request.albumID > 0 {
                let fallback = await neteaseAlbum(
                    id: request.albumID, request: request, target: target, direct: true)
                if case .found(let notes) = fallback { fallbackNotes = notes.text }
            } else {
                let fallback = await neteaseSearch(request: request, target: target)
                if case .found(let notes) = fallback { fallbackNotes = notes.text }
            }
        }

        if let appleMetadata {
            if appleMetadata.notes == nil, let fallbackNotes {
                return .found(Metadata(notes: fallbackNotes, genre: appleMetadata.genre,
                                       releaseDate: appleMetadata.releaseDate,
                                       recordLabel: appleMetadata.recordLabel,
                                       copyright: appleMetadata.copyright,
                                       source: appleMetadata.source))
            }
            return .found(appleMetadata)
        }
        if let fallbackNotes {
            return .found(Metadata(notes: fallbackNotes, genre: nil, releaseDate: nil,
                                   recordLabel: nil, copyright: nil, source: "网易云音乐"))
        }
        return appleAnswered ? .answeredNone : .unavailable
    }

    private func lookup(_ request: Request) async -> Outcome {
        let albumName = request.albumName.trimmingCharacters(in: .whitespacesAndNewlines)
        let artistName = request.artistName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !albumName.isEmpty, !artistName.isEmpty else { return .answeredNone }
        let target = RecordingTarget(
            title: request.trackName ?? albumName,
            artists: request.trackArtists.isEmpty ? [artistName] : request.trackArtists,
            album: albumName, duration: request.trackDuration, aliases: request.trackAliases)

        var answered = false

        // The album's own platform, by native id: identity is exact, no
        // search and no matching heuristics.
        if request.provider == .netease, request.albumID > 0 {
            switch await neteaseAlbum(id: request.albumID, request: request, target: target, direct: true) {
            case .found(let notes): return .found(notes)
            case .answeredNone: answered = true
            case .unavailable: break
            }
        } else if request.provider.rawValue.contains("apple"),
                  let native = request.nativeAlbumID, let appleID = Int(native), appleID > 0 {
            switch await appleAlbum(id: appleID, storefronts: ["cn", "us"],
                                    request: request, target: target, verifyTracks: false) {
            case .found(let notes): return .found(notes)
            case .answeredNone: answered = true
            case .unavailable: break
            }
        }

        // Cross-catalog: NetEase first (Chinese notes for most of this
        // library, and its gate is separate from Apple's quota), Apple
        // Music editorial notes only when NetEase had none.
        if request.provider != .netease {
            switch await neteaseSearch(request: request, target: target) {
            case .found(let notes): return .found(notes)
            case .answeredNone: answered = true
            case .unavailable: break
            }
        }
        switch await appleSearch(request: request, target: target) {
        case .found(let notes): return .found(notes)
        case .answeredNone: answered = true
        case .unavailable: break
        }
        return answered ? .answeredNone : .unavailable
    }

    // MARK: - NetEase

    private func neteaseSearch(request: Request, target: RecordingTarget) async -> Outcome {
        let keyword = "\(request.albumName) \(request.artistName)"
        var answered = false
        var candidateIDs: [Int] = []
        for path in ["cloudsearch/pc", "search/get"] {
            guard candidateIDs.isEmpty else { break }
            guard let json = try? await WeAPI.call(path, [
                "s": keyword, "type": "10", "offset": "0", "total": true, "limit": "8",
            ]), (json["code"] as? NSNumber)?.intValue == 200 else { continue }
            answered = true
            let albums = ((json["result"] as? [String: Any])?["albums"] as? [[String: Any]]) ?? []
            for album in albums {
                guard let id = (album["id"] as? NSNumber)?.intValue, id > 0,
                      let name = album["name"] as? String,
                      MotionCoverMatcher.sameRelease(name, request.albumName) else { continue }
                var credits: [String] = []
                if let artist = album["artist"] as? [String: Any], let name = artist["name"] as? String {
                    credits.append(name)
                }
                for artist in (album["artists"] as? [[String: Any]]) ?? [] {
                    if let name = artist["name"] as? String { credits.append(name) }
                }
                guard RecordingMatcher.creditsMainArtist(credits, target: target),
                      !candidateIDs.contains(id) else { continue }
                candidateIDs.append(id)
            }
        }
        for id in candidateIDs.prefix(3) {
            if Task.isCancelled { return .unavailable }
            switch await neteaseAlbum(id: id, request: request, target: target, direct: false) {
            case .found(let notes): return .found(notes)
            case .answeredNone: answered = true
            case .unavailable: break
            }
        }
        return answered ? .answeredNone : .unavailable
    }

    private func neteaseAlbum(id: Int, request: Request, target: RecordingTarget, direct: Bool) async -> Outcome {
        guard let json = try? await WeAPI.call("v1/album/\(id)", ["id": id]),
              (json["code"] as? NSNumber)?.intValue == 200 else { return .unavailable }
        let root = (json["data"] as? [String: Any]) ?? json
        guard let album = (root["album"] as? [String: Any])
                ?? (root["description"] != nil ? root : nil) else { return .unavailable }
        if direct {
            // The id we asked for must be the album we got back.
            if let returned = (album["id"] as? NSNumber)?.intValue, returned != id {
                return .unavailable
            }
        } else {
            guard let name = album["name"] as? String,
                  MotionCoverMatcher.sameRelease(name, request.albumName) else { return .answeredNone }
            var credits: [String] = []
            if let artist = album["artist"] as? [String: Any], let name = artist["name"] as? String {
                credits.append(name)
            }
            for artist in (album["artists"] as? [[String: Any]]) ?? [] {
                if let name = artist["name"] as? String { credits.append(name) }
            }
            guard RecordingMatcher.creditsMainArtist(credits, target: target) else { return .answeredNone }
            // Prove the recording is on this release at the right length.
            let songs = (root["songs"] as? [[String: Any]]) ?? []
            let proven = songs.contains { song in
                guard let title = song["name"] as? String else { return false }
                let artists = ((song["ar"] as? [[String: Any]]) ?? (song["artists"] as? [[String: Any]]) ?? [])
                    .compactMap { $0["name"] as? String }
                let seconds = ((song["dt"] as? NSNumber)?.doubleValue
                    ?? (song["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
                return RecordingMatcher.score(
                    title: title, artists: artists.isEmpty ? credits : artists,
                    album: request.albumName, duration: seconds,
                    target: target, policy: .playback) != nil
            }
            guard proven else { return .answeredNone }
        }
        let text = Self.cleaned(album["description"] as? String)
            ?? Self.cleaned(album["briefDesc"] as? String)
        guard let text, text != request.albumName else { return .answeredNone }
        return .found(Notes(text: text, source: "网易云音乐"))
    }

    // MARK: - Apple Music metadata (genre / notes / release info)

    private func appleSearchMetadata(request: Request, target: RecordingTarget) async -> MetadataOutcome {
        if await AppleCatalogClient.shared.isCoolingDown { return .unavailable }
        var answered = false

        // Album search first: one iTunes query usually resolves the release,
        // then amp-api returns verified attributes (with tracks for identity).
        for country in ["CN", "US"] {
            if Task.isCancelled { return .unavailable }
            guard let items = await itunesSearch(
                term: "\(request.artistName) \(request.albumName)", entity: "album", country: country)
            else { continue }
            answered = true
            for item in items.prefix(6) {
                guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                      let album = item["collectionName"] as? String,
                      MotionCoverMatcher.sameRelease(album, request.albumName),
                      RecordingMatcher.creditsMainArtist(
                        RecordingMatcher.credits(in: item["artistName"] as? String ?? ""), target: target)
                else { continue }
                switch await appleAlbumMetadata(id: id, storefronts: [country.lowercased()],
                                                request: request, target: target, verifyTracks: true) {
                case .found(let metadata): return .found(metadata)
                case .answeredNone: continue
                case .unavailable: return answered ? .answeredNone : .unavailable
                }
            }
        }

        // By the recording fallback: a verified song hit names its album.
        if let trackName = request.trackName, !trackName.isEmpty {
            for country in ["CN", "US", "HK", "TW"] {
                if Task.isCancelled { return .unavailable }
                guard let items = await itunesSearch(
                    term: "\(trackName) \(request.artistName)", entity: "song", country: country)
                else { continue }
                answered = true
                for item in items {
                    guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                          let album = item["collectionName"] as? String,
                          MotionCoverMatcher.sameRelease(album, request.albumName),
                          let title = item["trackName"] as? String else { continue }
                    let credits = RecordingMatcher.credits(in: item["artistName"] as? String ?? "")
                    let seconds = ((item["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000
                    guard RecordingMatcher.score(
                        title: title, artists: credits, album: album, duration: seconds,
                        target: target, policy: .playback) != nil else { continue }
                    switch await appleAlbumMetadata(id: id, storefronts: [country.lowercased()],
                                                    request: request, target: target, verifyTracks: false) {
                    case .found(let metadata): return .found(metadata)
                    case .answeredNone: continue
                    case .unavailable: return answered ? .answeredNone : .unavailable
                    }
                }
            }
        }
        return answered ? .answeredNone : .unavailable
    }

    private func preferredAMLanguage() -> String {
        let raw = (Locale.preferredLanguages.first ?? "zh-Hans").lowercased()
        return raw.hasPrefix("zh") ? "zh-Hans" : "en"
    }

    private func appleAlbumMetadata(id: Int, storefronts: [String], request: Request,
                                    target: RecordingTarget, verifyTracks: Bool) async -> MetadataOutcome {
        var answered = false
        for storefront in storefronts {
            if Task.isCancelled { return .unavailable }
            if await AppleCatalogClient.shared.isCoolingDown { return .unavailable }
            var query: [URLQueryItem] = []
            if verifyTracks { query.append(URLQueryItem(name: "include", value: "tracks")) }
            query.append(URLQueryItem(name: "l", value: preferredAMLanguage()))
            guard let json = await AppleCatalogClient.shared.get(
                path: "/v1/catalog/\(storefront)/albums/\(id)", query: query),
                  let first = (json["data"] as? [[String: Any]])?.first,
                  let attributes = first["attributes"] as? [String: Any]
            else { continue }
            answered = true
            guard let name = attributes["name"] as? String,
                  MotionCoverMatcher.sameRelease(name, request.albumName),
                  RecordingMatcher.creditsMainArtist(
                    RecordingMatcher.credits(in: attributes["artistName"] as? String ?? ""), target: target)
            else { return .answeredNone }
            if verifyTracks {
                let tracks = ((first["relationships"] as? [String: Any])?["tracks"] as? [String: Any])?["data"]
                    as? [[String: Any]] ?? []
                let proven = tracks.contains { item in
                    guard let attrs = item["attributes"] as? [String: Any],
                          let title = attrs["name"] as? String else { return false }
                    let artists = RecordingMatcher.credits(in: attrs["artistName"] as? String ?? "")
                    let seconds = ((attrs["durationInMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000
                    return RecordingMatcher.score(
                        title: title, artists: artists.isEmpty ? [request.artistName] : artists,
                        album: name, duration: seconds, target: target, policy: .playback) != nil
                }
                guard proven else { return .answeredNone }
            }
            if let metadata = Self.parsedMetadata(from: attributes) {
                return .found(metadata)
            }
        }
        return answered ? .answeredNone : .unavailable
    }

    private static func parsedMetadata(from attributes: [String: Any]) -> Metadata? {
        let ignoredGenres: Set<String> = ["music", "音乐", "musique", "música", "musik"]
        let genreNames = attributes["genreNames"] as? [String] ?? []
        let genre = genreNames.compactMap { cleaned($0) }
            .first { !ignoredGenres.contains($0.lowercased()) }

        let editorial = attributes["editorialNotes"] as? [String: Any] ?? [:]
        let notes = cleaned(editorial["standard"] as? String)
            ?? cleaned(editorial["short"] as? String)

        var releaseDate: String?
        if let raw = attributes["releaseDate"] as? String {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let pattern = "^\\d{4}-\\d{2}-\\d{2}"
            if trimmed.range(of: pattern, options: .regularExpression) != nil {
                releaseDate = String(trimmed.prefix(10))
            }
        }
        let recordLabel = cleaned(attributes["recordLabel"] as? String)
        let copyright = cleaned(attributes["copyright"] as? String)
        guard notes != nil || genre != nil || releaseDate != nil
                || recordLabel != nil || copyright != nil else { return nil }
        return Metadata(notes: notes, genre: genre, releaseDate: releaseDate,
                        recordLabel: recordLabel, copyright: copyright, source: "Apple Music")
    }

    private func appleSearch(request: Request, target: RecordingTarget) async -> Outcome {
        // Optional lookup: never add to an amp-api rate-limit pile-up.
        if await AppleCatalogClient.shared.isCoolingDown { return .unavailable }
        var answered = false

        // By the recording first: a verified song hit names its album.
        if let trackName = request.trackName, !trackName.isEmpty {
            for country in ["CN", "US", "HK", "TW"] {
                if Task.isCancelled { return .unavailable }
                guard let items = await itunesSearch(
                    term: "\(trackName) \(request.artistName)", entity: "song", country: country)
                else { continue }
                answered = true
                for item in items {
                    guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                          let album = item["collectionName"] as? String,
                          MotionCoverMatcher.sameRelease(album, request.albumName),
                          let title = item["trackName"] as? String else { continue }
                    let credits = RecordingMatcher.credits(in: item["artistName"] as? String ?? "")
                    let seconds = ((item["trackTimeMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000
                    guard RecordingMatcher.score(
                        title: title, artists: credits, album: album, duration: seconds,
                        target: target, policy: .playback) != nil else { continue }
                    switch await appleAlbum(id: id, storefronts: [country.lowercased()],
                                            request: request, target: target, verifyTracks: false) {
                    case .found(let notes): return .found(notes)
                    case .answeredNone: return .answeredNone
                    case .unavailable: return answered ? .answeredNone : .unavailable
                    }
                }
            }
        }

        // By the album, verified against its track list in amp-api.
        for country in ["CN", "US"] {
            if Task.isCancelled { return .unavailable }
            guard let items = await itunesSearch(
                term: "\(request.artistName) \(request.albumName)", entity: "album", country: country)
            else { continue }
            answered = true
            for item in items.prefix(6) {
                guard let id = (item["collectionId"] as? NSNumber)?.intValue, id > 0,
                      let album = item["collectionName"] as? String,
                      MotionCoverMatcher.sameRelease(album, request.albumName),
                      RecordingMatcher.creditsMainArtist(
                        RecordingMatcher.credits(in: item["artistName"] as? String ?? ""), target: target)
                else { continue }
                switch await appleAlbum(id: id, storefronts: [country.lowercased()],
                                        request: request, target: target, verifyTracks: true) {
                case .found(let notes): return .found(notes)
                case .answeredNone: continue
                case .unavailable: return answered ? .answeredNone : .unavailable
                }
            }
        }
        return answered ? .answeredNone : .unavailable
    }

    private func appleAlbum(id: Int, storefronts: [String], request: Request,
                            target: RecordingTarget, verifyTracks: Bool) async -> Outcome {
        var answered = false
        for storefront in storefronts {
            if Task.isCancelled { return .unavailable }
            if await AppleCatalogClient.shared.isCoolingDown { return .unavailable }
            var query: [URLQueryItem] = []
            if verifyTracks { query.append(URLQueryItem(name: "include", value: "tracks")) }
            query.append(URLQueryItem(name: "l", value: preferredAMLanguage()))
            guard let json = await AppleCatalogClient.shared.get(
                path: "/v1/catalog/\(storefront)/albums/\(id)", query: query),
                  let first = (json["data"] as? [[String: Any]])?.first,
                  let attributes = first["attributes"] as? [String: Any]
            else { continue }
            answered = true
            // Identity check even for a native id: a same-id album in
            // another storefront is the same release, but a mismatched
            // name/artist means the id was not an Apple catalog id at all.
            guard let name = attributes["name"] as? String,
                  MotionCoverMatcher.sameRelease(name, request.albumName),
                  RecordingMatcher.creditsMainArtist(
                    RecordingMatcher.credits(in: attributes["artistName"] as? String ?? ""), target: target)
            else { return .answeredNone }
            if verifyTracks {
                let tracks = ((first["relationships"] as? [String: Any])?["tracks"] as? [String: Any])?["data"]
                    as? [[String: Any]] ?? []
                let proven = tracks.contains { item in
                    guard let attrs = item["attributes"] as? [String: Any],
                          let title = attrs["name"] as? String else { return false }
                    let artists = RecordingMatcher.credits(in: attrs["artistName"] as? String ?? "")
                    let seconds = ((attrs["durationInMillis"] as? NSNumber)?.doubleValue ?? 0) / 1000
                    return RecordingMatcher.score(
                        title: title, artists: artists.isEmpty ? [request.artistName] : artists,
                        album: name, duration: seconds, target: target, policy: .playback) != nil
                }
                guard proven else { return .answeredNone }
            }
            let editorial = attributes["editorialNotes"] as? [String: Any] ?? [:]
            let text = Self.cleaned(editorial["standard"] as? String)
                ?? Self.cleaned(editorial["short"] as? String)
            guard let text, text != request.albumName else { return .answeredNone }
            return .found(Notes(text: text, source: "Apple Music"))
        }
        return answered ? .answeredNone : .unavailable
    }

    private func itunesSearch(term: String, entity: String, country: String) async -> [[String: Any]]? {
        var address = URLComponents(string: "https://itunes.apple.com/search")!
        address.queryItems = [
            URLQueryItem(name: "term", value: term),
            URLQueryItem(name: "media", value: "music"),
            URLQueryItem(name: "entity", value: entity),
            URLQueryItem(name: "limit", value: "20"),
            URLQueryItem(name: "country", value: country),
        ]
        guard let url = address.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.setValue(AppleCatalogClient.userAgent, forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let results = json["results"] as? [[String: Any]] else { return nil }
        return results
    }

    // MARK: - Text

    /// Plain text only: editorial notes carry light HTML (`<i>`, `<br>`);
    /// placeholders a catalog writes for "nothing here" count as nothing.
    nonisolated static func cleaned(_ raw: String?) -> String? {
        guard var text = raw else { return nil }
        text = text.replacingOccurrences(of: #"(?i)<br\s*/?>"#, with: "\n", options: .regularExpression)
        text = text.replacingOccurrences(of: #"(?i)</p\s*>"#, with: "\n\n", options: .regularExpression)
        text = text.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression)
        for (entity, value) in [("&nbsp;", " "), ("&quot;", "\""), ("&#39;", "'"),
                                ("&apos;", "'"), ("&lt;", "<"), ("&gt;", ">"), ("&amp;", "&")] {
            text = text.replacingOccurrences(of: entity, with: value)
        }
        let lines = text.split(separator: "\n", omittingEmptySubsequences: false)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        var kept: [String] = []
        for line in lines {
            if line.isEmpty, kept.last?.isEmpty ?? true { continue }
            kept.append(line)
        }
        while kept.last?.isEmpty == true { kept.removeLast() }
        let result = kept.joined(separator: "\n")
        let placeholders: Set<String> = [
            "暂无", "暂无简介", "暂无介绍", "暂无描述", "暂无评语", "无简介", "无介绍",
            "暂无流派", "流派暂无", "暂无年份", "年份暂无", "音质暂无", "专辑介绍暂无",
            "no description", "none", "null", "-", "n/a"
        ]
        let core = result.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines
            .union(.punctuationCharacters))
        guard result.count >= 2,
              !placeholders.contains(result.lowercased()),
              !placeholders.contains(core.lowercased()) else { return nil }
        return result
    }

    // MARK: - Cache

    private var cacheURL: URL {
        CodaPaths.applicationSupport.appendingPathComponent("album-notes.json")
    }

    private func loadDiskIfNeeded() {
        guard !diskLoaded else { return }
        diskLoaded = true
        guard let data = try? Data(contentsOf: cacheURL),
              let saved = try? JSONDecoder().decode([String: Entry].self, from: data) else { return }
        let now = Date()
        for (key, entry) in saved where entry.expiresAt > now && memory[key] == nil {
            memory[key] = entry
        }
    }

    private func store(_ entry: Entry, key: String, persist: Bool) {
        memory[key] = entry
        guard persist else { return }
        let now = Date()
        memory = memory.filter { $0.value.expiresAt > now }
        if memory.count > 512 {
            // Keep the longest-lived entries; notes are small but unbounded
            // growth on disk is not.
            memory = Dictionary(uniqueKeysWithValues: memory
                .sorted { $0.value.expiresAt > $1.value.expiresAt }.prefix(512)
                .map { ($0.key, $0.value) })
        }
        let snapshot = memory
        let url = cacheURL
        Task.detached(priority: .utility) {
            guard let data = try? JSONEncoder().encode(snapshot) else { return }
            try? FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: url, options: .atomic)
        }
    }
}
