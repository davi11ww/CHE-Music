import Foundation

/// Reads the data Apple Music's public web pages embed for their own rendering
/// (`serialized-server-data`). No account or developer token is involved. The
/// shape is undocumented, so everything here is optional: a page that no longer
/// parses just means no motion artwork.
enum AppleMusicPage {
    struct AlbumHit: Equatable, Sendable {
        let id: String
        let title: String
        let artists: [String]
    }

    struct SongHit: Equatable, Sendable {
        let albumID: String
        let title: String
        let artists: [String]
    }

    struct AlbumTrack: Equatable, Sendable {
        let title: String
        let artist: String
        /// Seconds.
        let duration: TimeInterval
    }

    struct Album: Equatable, Sendable {
        let id: String
        let title: String
        let artists: [String]
        let tracks: [AlbumTrack]
        /// HLS master playlists: the 3:4 cut made for phones, and the square one.
        let tallVideo: URL?
        let squareVideo: URL?
    }

    private typealias Object = [String: Any]

    private static func sections(in html: String) -> [Object]? {
        guard let marker = html.range(of: "id=\"serialized-server-data\""),
              let open = html.range(of: ">", range: marker.upperBound..<html.endIndex),
              let close = html.range(of: "</script>", range: open.upperBound..<html.endIndex),
              let root = try? JSONSerialization.jsonObject(with: Data(html[open.upperBound..<close.lowerBound].utf8)) else { return nil }
        let pages = root as? [Object] ?? (root as? Object)?["data"] as? [Object]
        return (pages?.first?["data"] as? Object)?["sections"] as? [Object]
    }

    private static func items(_ section: Object) -> [Object] { section["items"] as? [Object] ?? [] }

    private static func titles(_ links: Any?) -> [String] {
        (links as? [Object] ?? []).compactMap { $0["title"] as? String }.filter { !$0.isEmpty }
    }

    private static func descriptor(_ item: Object) -> (kind: String, id: String, url: String)? {
        guard let value = item["contentDescriptor"] as? Object, let kind = value["kind"] as? String,
              let id = (value["identifiers"] as? Object)?["storeAdamID"] as? String else { return nil }
        return (kind, id, value["url"] as? String ?? "")
    }

    /// Nil when the page carries no data at all, as opposed to no results.
    static func search(_ html: String) -> (albums: [AlbumHit], songs: [SongHit])? {
        guard let sections = sections(in: html) else { return nil }
        var albums: [AlbumHit] = [], songs: [SongHit] = []
        var seenAlbums = Set<String>(), seenSongs = Set<String>()
        for item in sections.flatMap(items) {
            guard let found = descriptor(item) else { continue }
            let title = item["title"] as? String ?? titles(item["titleLinks"]).first ?? ""
            // The mixed "top" section labels its rows ("专辑 · 周杰伦") instead of
            // linking the artist; the typed sections list the same hits again.
            let artists = titles(item["subtitleLinks"])
            guard !title.isEmpty, !artists.isEmpty else { continue }
            switch found.kind {
            case "album":
                if seenAlbums.insert(found.id).inserted { albums.append(.init(id: found.id, title: title, artists: artists)) }
            case "song":
                // …/album/<slug>/<album id>?i=<song id>
                guard let parts = URLComponents(string: found.url), parts.path.contains("/album/"),
                      let album = parts.path.split(separator: "/").last.map(String.init), Int(album) != nil,
                      seenSongs.insert(found.id).inserted else { continue }
                songs.append(.init(albumID: album, title: title, artists: artists))
            default: continue
            }
        }
        return (albums, songs)
    }

    static func album(_ html: String) -> Album? {
        guard let sections = sections(in: html),
              let header = sections.first(where: { ($0["id"] as? String)?.hasPrefix("album-detail-header") == true })
                .flatMap({ items($0).first }),
              let id = descriptor(header)?.id, let title = header["title"] as? String else { return nil }
        let artists = titles(header["subtitleLinks"])
        let tracks = sections.filter { ($0["id"] as? String)?.hasPrefix("track-list - ") == true }.flatMap(items)
            .compactMap { item -> AlbumTrack? in
                guard let title = item["title"] as? String else { return nil }
                return AlbumTrack(title: title, artist: item["artistName"] as? String ?? artists.first ?? "",
                                  duration: (item["duration"] as? Double ?? 0) / 1000)
            }
        return Album(id: id, title: title, artists: artists, tracks: tracks,
                     tallVideo: video(header["tallVideoArtwork"], "motionDetailTall"),
                     squareVideo: video(header["videoArtwork"], "motionDetailSquare"))
    }

    private static func video(_ artwork: Any?, _ key: String) -> URL? {
        let crops = (artwork as? Object)?["dictionary"] as? Object
        guard let address = (crops?[key] as? Object)?["video"] as? String,
              let url = URL(string: address), url.scheme == "https" else { return nil }
        return url
    }

    /// Motion artist artwork embedded in the artist page header. Apple Music's
    /// web player exposes two cuts: a square (used by the phone artist header)
    /// and a wide/fullscreen cut. Both are optional and artist-dependent; a
    /// page whose header carries `videoArtwork: null` simply has no motion
    /// background and keeps the still artwork.
    struct ArtistMotion: Equatable, Sendable {
        let squareVideo: URL?
        let wideVideo: URL?
        let squarePreview: URL?
        let widePreview: URL?
        let backgroundColor: String?
    }

    /// Parses the `ArtistDetailHeader` item of an Apple Music artist page.
    /// Returns nil when the page has no header or no artist motion artwork;
    /// callers treat that as a normal static-artist page.
    static func artistMotion(_ html: String) -> ArtistMotion? {
        guard let sections = sections(in: html) else { return nil }
        let header = sections
            .filter { section in
                let id = (section["id"] as? String ?? "").lowercased()
                return id.contains("artistdetailheader") || id.contains("artist-detail-header")
            }
            .flatMap(items)
            .first
        guard let header else { return nil }
        let square = motionCut(header["videoArtwork"], keys: ["motionArtistSquare1x1"], fallbackContains: "square")
        let wide = motionCut(header["wideVideoArtwork"],
                             keys: ["motionArtistFullscreen16x9", "motionArtistWide16x9"],
                             fallbackContains: "wide")
            ?? motionCut(header["wideVideoArtwork"], keys: [], fallbackContains: "fullscreen")
        guard square?.video != nil || wide?.video != nil else { return nil }
        let color = square?.color ?? wide?.color
        return ArtistMotion(squareVideo: square?.video,
                            wideVideo: wide?.video,
                            squarePreview: square?.preview,
                            widePreview: wide?.preview,
                            backgroundColor: color)
    }

    private struct MotionCut {
        let video: URL?
        let preview: URL?
        let color: String?
    }

    private static func motionCut(_ artwork: Any?, keys: [String],
                                  fallbackContains: String) -> MotionCut? {
        guard let dictionary = (artwork as? Object)?["dictionary"] as? Object else { return nil }
        var entry: Object?
        for key in keys {
            if let value = dictionary[key] as? Object { entry = value; break }
        }
        if entry == nil {
            entry = dictionary.first(where: { pair in
                pair.key.lowercased().contains(fallbackContains) && pair.value is Object
            })?.value as? Object
        }
        guard let entry else { return nil }
        let video = httpsURL(entry["video"])
        guard video != nil else { return nil }
        let frame = entry["previewFrame"] as? Object
        let preview = normalizedPreviewURL(frame?["url"])
        let color = validHexColor(frame?["bgColor"])
        return MotionCut(video: video, preview: preview, color: color)
    }

    private static func httpsURL(_ any: Any?) -> URL? {
        guard let value = any as? String, let url = URL(string: value), url.scheme == "https" else { return nil }
        return url
    }

    /// Apple's preview-frame URL is a template (`{w}x{h}{c}.{f}`). Request a
    /// moderately sized square bitmap; the backdrop pipeline downsamples it to
    /// 160px before analyzing colours and building its 48px blur.
    private static func normalizedPreviewURL(_ any: Any?) -> URL? {
        guard var value = any as? String, !value.isEmpty else { return nil }
        value = value.replacingOccurrences(of: "{w}", with: "600")
            .replacingOccurrences(of: "{h}", with: "600")
            .replacingOccurrences(of: "{c}", with: "bb")
            .replacingOccurrences(of: "{f}", with: "png")
        return httpsURL(value)
    }

    private static func validHexColor(_ any: Any?) -> String? {
        guard let raw = any as? String else { return nil }
        let value = raw.trimmingCharacters(in: CharacterSet(charactersIn: "#"))
        guard value.count == 6, value.allSatisfy(\.isHexDigit) else { return nil }
        return value.lowercased()
    }
}

/// The two HLS playlists behind a motion cover. Each variant is one fragmented
/// MP4 addressed by byte ranges, so the whole file can be saved and played
/// locally: no re-download on every loop, and no seam from segment loading.
enum MotionCoverPlaylist {
    static let maximumWidth = 1100
    static let maximumBandwidth = 5_000_000

    /// The sharpest SDR HEVC rendition up to a phone's width; H.264 otherwise.
    /// Optional limits let callers pick a lighter rendition (artist motion
    /// backgrounds stream while scrolling, so they cap at ~3 Mbps).
    static func variant(in master: String, at base: URL,
                        widthLimit: Int = maximumWidth,
                        bandwidthLimit: Int = maximumBandwidth) -> URL? {
        struct Variant { let url: URL; let width: Int; let bandwidth: Int; let hevc: Bool }
        let lines = master.split(whereSeparator: \.isNewline).map(String.init)
        let variants = zip(lines, lines.dropFirst()).compactMap { line, address -> Variant? in
            guard line.hasPrefix("#EXT-X-STREAM-INF:"), !address.hasPrefix("#"),
                  attribute("VIDEO-RANGE", in: line) ?? "SDR" == "SDR",
                  let codecs = attribute("CODECS", in: line), codecs.hasPrefix("hvc1") || codecs.hasPrefix("avc1"),
                  let width = attribute("RESOLUTION", in: line)?.split(separator: "x").first.flatMap({ Int($0) }),
                  let bandwidth = (attribute("AVERAGE-BANDWIDTH", in: line) ?? attribute("BANDWIDTH", in: line)).flatMap(Int.init),
                  width <= widthLimit, bandwidth <= bandwidthLimit,
                  let url = URL(string: address, relativeTo: base)?.absoluteURL else { return nil }
            return Variant(url: url, width: width, bandwidth: bandwidth, hevc: codecs.hasPrefix("hvc1"))
        }
        // 1078 and 1080 are the same picture; the bitrate decides between them.
        return variants.max { ($0.width / 50, $0.hevc ? 1 : 0, $0.bandwidth) < ($1.width / 50, $1.hevc ? 1 : 0, $1.bandwidth) }?.url
    }

    /// The single media file behind a rendition and its exact length; nil when
    /// the playlist is cut into several files or leaves part of the file out.
    static func mediaFile(in playlist: String, at base: URL) -> (url: URL, length: Int64)? {
        var name: String?, end: Int64 = 0
        func take(_ range: String) -> Bool {
            let parts = range.split(separator: "@").compactMap { Int64($0) }
            guard let length = parts.first, length > 0, parts.count == 1 || parts[1] == end else { return false }
            end += length
            return true
        }
        var pending: String?
        for line in playlist.split(whereSeparator: \.isNewline).map(String.init) {
            if line.hasPrefix("#EXT-X-MAP:") {
                guard name == nil, let uri = attribute("URI", in: line), let range = attribute("BYTERANGE", in: line),
                      take(range) else { return nil }
                name = uri
            } else if line.hasPrefix("#EXT-X-BYTERANGE:") {
                pending = String(line.dropFirst("#EXT-X-BYTERANGE:".count))
            } else if !line.hasPrefix("#"), !line.trimmingCharacters(in: .whitespaces).isEmpty {
                guard line == name, let range = pending, take(range) else { return nil }
                pending = nil
            }
        }
        guard let name, let url = URL(string: name, relativeTo: base)?.absoluteURL else { return nil }
        return (url, end)
    }

    static func attribute(_ name: String, in line: String) -> String? {
        guard let match = line.range(of: "(?<=[:,])\(name)=(\"[^\"]*\"|[^,]*)", options: .regularExpression) else { return nil }
        return line[match].dropFirst(name.count + 1).trimmingCharacters(in: CharacterSet(charactersIn: "\""))
    }
}
