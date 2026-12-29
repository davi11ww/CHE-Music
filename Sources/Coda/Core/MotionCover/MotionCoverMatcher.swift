import Foundation

/// Finds the Apple Music release a song belongs to. Motion artwork is made for
/// one release, so the release has to match, not just the song: the wrong
/// moving cover is worse than the right still one.
struct MotionCoverMatcher: Sendable {
    enum Outcome: Equatable, Sendable {
        /// Both cuts Apple publishes: the tall 3:4 for phone headers and
        /// the square 1:1 the lock screen asks for. Either may be absent.
        case video(albumID: String, tall: URL?, square: URL?)
        /// The release was found and has no motion artwork.
        case noVideo
        case unmatched
    }

    /// Album pages opened per song at most.
    static let pageLimit = 4

    /// The search page for a term, and the page of an album. Both throw when
    /// the network fails, which must not be remembered as "no such album".
    let searchPage: @Sendable (String) async throws -> String
    let albumPage: @Sendable (String) async throws -> String

    func find(_ track: Track) async throws -> Outcome {
        let target = RecordingTarget(track: track)
        guard !target.album.isEmpty, let artist = track.artists.first?.name, !artist.isEmpty else { return .unmatched }
        var opened = Set<String>()
        var matched = false

        func open(_ ids: [String]) async throws -> Outcome? {
            for id in ids where opened.count < Self.pageLimit && opened.insert(id).inserted {
                try Task.checkCancellation()
                guard let album = AppleMusicPage.album(try await albumPage(id)),
                      Self.accepts(album, track: track, target: target) else { continue }
                matched = true
                if album.tallVideo != nil || album.squareVideo != nil {
                    return .video(albumID: album.id, tall: album.tallVideo, square: album.squareVideo)
                }
            }
            return nil
        }

        // By album first: its own page settles both questions at once.
        if let hits = AppleMusicPage.search(try await searchPage("\(track.album.name) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name) && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            // "Midnights" before "Midnights (3am Edition)", whose cover differs.
            let exact = albums.filter { Self.exactTitle($0.title, track.album.name) }
            if let found = try await open((exact.isEmpty ? albums : exact).map(\.id)) { return found }
        }
        if matched { return .noVideo }
        // Name variants: Traditional/Simplified and alias spellings often
        // file the release under a different search term than the bare
        // album + artist pair.
        let simplifiedAlbum = track.album.name.applyingTransform(
            StringTransform("Traditional-Simplified"), reverse: false) ?? track.album.name
        if simplifiedAlbum != track.album.name,
           let hits = AppleMusicPage.search(try await searchPage("\(simplifiedAlbum) \(artist)")) {
            let albums = hits.albums.filter {
                Self.sameRelease($0.title, track.album.name)
                    && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            if let found = try await open(albums.map(\.id)) { return found }
            if matched { return .noVideo }
        }
        // Compilations and albums filed under another artist: by the song.
        if let hits = AppleMusicPage.search(try await searchPage(RecordingTitle.searchKeyword(for: track))) {
            let songs = hits.songs.filter {
                RecordingMatcher.titleMatch($0.title, target: target) != nil
                    && RecordingMatcher.creditsMainArtist($0.artists, target: target)
            }
            if let found = try await open(songs.map(\.albumID)) { return found }
        }
        return matched ? .noVideo : .unmatched
    }

    /// The same release, and the song is on it at the same length.
    static func accepts(_ album: AppleMusicPage.Album, track: Track, target: RecordingTarget) -> Bool {
        guard sameRelease(album.title, track.album.name) else { return false }
        return album.tracks.contains {
            RecordingMatcher.score(title: $0.title, artists: [$0.artist] + album.artists, album: album.title,
                                   duration: $0.duration, target: target, policy: .playback) != nil
        }
    }

    static func sameRelease(_ lhs: String, _ rhs: String) -> Bool {
        let lhs = RecordingTitle(plainAlbum(lhs)), rhs = RecordingTitle(plainAlbum(rhs))
        guard !lhs.base.isEmpty, lhs.base == rhs.base else { return false }
        if lhs.versions == rhs.versions { return true }
        // Edition tags (Deluxe / Remastered / Anniversary …) usually share
        // the same motion artwork; a version tag on only one side, or
        // edition-only tags on both, still counts as the same release.
        // Performance tags (Live, Remix, 伴奏) never do.
        let performance: Set<String> = ["live", "remix", "伴奏", "instrumental", "cover", "翻唱"]
        return lhs.versions.isDisjoint(with: performance)
            && rhs.versions.isDisjoint(with: performance)
    }

    private static func exactTitle(_ lhs: String, _ rhs: String) -> Bool {
        RecordingMatcher.normalized(plainAlbum(lhs)) == RecordingMatcher.normalized(plainAlbum(rhs))
    }

    /// Apple files singles as "稻香 - Single"; other catalogs use the bare title.
    private static func plainAlbum(_ title: String) -> String {
        title.replacingOccurrences(of: #"\s+-\s+(single|ep)$"#, with: "", options: [.regularExpression, .caseInsensitive])
    }
}
