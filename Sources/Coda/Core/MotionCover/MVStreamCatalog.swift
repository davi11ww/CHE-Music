import Foundation

/// A candidate video stream for MV playback or ambient background playback.
/// Pure value type so lookup, ordering and expiry checks stay testable.
struct MVStreamCandidate: Equatable, Sendable {
    let url: URL
    /// HLS playlist (`.m3u8`) vs progressive MP4 / M4V.
    let isHLS: Bool
    /// Stable machine tag: `qq`, `netease`, `applePreview`, `youtube`.
    let source: String
    let qualityLabel: String
    /// True when the stream itself carries audio (full-screen playback
    /// must never pick a video-only `adaptiveFormats` track).
    let hasAudio: Bool
    /// True for short official preview clips (Apple Music `previews`), false
    /// for full-length MVs. Never pass a preview off as a full MV.
    let isPreview: Bool
    let referer: String?
    let expiresAt: TimeInterval?

    var sourceName: String {
        switch source {
        case "qq": return "QQ 音乐"
        case "netease": return "网易云音乐"
        case "applePreview": return "Apple Music 预览"
        case "youtube": return "YouTube"
        default: return source
        }
    }

    func isExpired(now: TimeInterval = Date().timeIntervalSince1970) -> Bool {
        guard let expiresAt else { return false }
        // Treat URLs within 4 minutes of their signature expiry as stale.
        return now + 240 >= expiresAt
    }

    /// Headers for `AVURLAssetHTTPHeaderFieldsKey`. Do not force a custom
    /// `User-Agent` here: iOS AVPlayer manages its own media UA, while
    /// `Referer` is honoured on cross-origin CDN checks.
    var assetHTTPHeaders: [String: String] {
        var headers: [String: String] = [:]
        if let referer, !referer.isEmpty { headers["Referer"] = referer }
        return headers
    }
}

/// One genuine MV entry in the featured MV shelf (not a song pretending to be an MV).
struct MVFeedItem: Identifiable, Equatable, Sendable {
    let id: String
    let title: String
    let artist: String
    let coverURL: URL?
    let duration: TimeInterval
    let source: String
    /// Known QQ MV `vid`, if this is a QQ MV.
    let vid: String?
    /// Known NetEase MV id, if this is a NetEase MV.
    let neteaseID: Int?

    var sourceName: String { source == "qq" ? "QQ 音乐" : "网易云音乐" }
}

enum MVStreamCatalog {
    static func uniqued(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.absoluteString).inserted }
    }

    // MARK: - URL & expiry helpers

    static func upgradeHTTPS(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let upgraded: String
        if trimmed.hasPrefix("http://") {
            upgraded = "https://" + trimmed.dropFirst("http://".count)
        } else if trimmed.hasPrefix("https://") {
            upgraded = trimmed
        } else {
            return nil
        }
        guard let url = URL(string: upgraded), let host = url.host, !host.isEmpty else { return nil }
        return upgraded
    }

    static func httpURL(_ text: String) -> URL? {
        upgradeHTTPS(text).flatMap(URL.init(string:))
    }

    /// Reads common CDN expiry query parameters (`wsTime`, `expi`, `expire`, `expires`).
    /// Signed NetEase / QQ URLs commonly expire in ~1 hour; when unknown we assume a
    /// conservative 1-hour lifetime rather than caching forever.
    static func expiryTimestamp(from url: URL, now: TimeInterval = Date().timeIntervalSince1970,
                                fallbackSeconds: TimeInterval = 3600) -> TimeInterval? {
        guard let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems else {
            return now + fallbackSeconds
        }
        func epoch(_ raw: String) -> TimeInterval? {
            if let value = Double(raw) {
                // Millisecond timestamps are >= 1e11.
                return value > 1e11 ? value / 1000 : value
            }
            // Some CDNs use hex unix seconds for wsTime.
            let cleaned = raw.hasPrefix("0x") ? String(raw.dropFirst(2)) : raw
            if !cleaned.isEmpty, cleaned.allSatisfy({ $0.isHexDigit }), let hex = Int(cleaned, radix: 16) {
                return TimeInterval(hex)
            }
            return nil
        }
        var candidates: [TimeInterval] = []
        for item in items {
            let key = item.name.lowercased()
            guard let value = item.value, let ts = epoch(value) else { continue }
            if key == "expi" {
                // `expi` can be TTL seconds (3600) or an absolute epoch.
                candidates.append(ts < 10_000_000 ? now + ts : ts)
            } else if ["wstime", "expire", "expires", "exp"].contains(key) {
                // Heuristic: small numbers are TTLs, large ones epochs.
                candidates.append(ts < 10_000_000 ? now + ts : ts)
            }
        }
        if let earliest = candidates.min(), earliest > now - 86_400 {
            return earliest
        }
        return now + fallbackSeconds
    }

    // MARK: - Matching helpers

    static func normalized(_ text: String) -> String {
        var value = text.lowercased()
        for marker in ["feat.", "ft.", "（", "(", "[", "【"] {
            if let range = value.range(of: marker) {
                value = String(value[..<range.lowerBound])
            }
        }
        return value.unicodeScalars
            .filter { CharacterSet.alphanumerics.contains($0) }
            .map(String.init).joined()
    }

    static func matches(candidateTitle: String, candidateArtist: String,
                        title: String, artist: String) -> Bool {
        let wantTitle = normalized(title)
        let wantArtist = normalized(artist)
        guard !wantTitle.isEmpty else { return false }
        let gotTitle = normalized(candidateTitle)
        let gotArtist = normalized(candidateArtist)
        guard gotTitle.contains(wantTitle) || wantTitle.contains(gotTitle) else { return false }
        guard !wantArtist.isEmpty, !gotArtist.isEmpty else { return true }
        // Multi-artist strings: either primary artist is enough.
        let artistParts = artist.components(separatedBy: CharacterSet(charactersIn: ",/&、/ ")).map(normalized).filter { !$0.isEmpty }
        if gotArtist.contains(wantArtist) || wantArtist.contains(gotArtist) { return true }
        return artistParts.contains { gotArtist.contains($0) }
    }

    static func deduplicated(_ list: [MVStreamCandidate]) -> [MVStreamCandidate] {
        var seen = Set<String>()
        var out: [MVStreamCandidate] = []
        for item in list where seen.insert(item.url.absoluteString).inserted {
            out.append(item)
        }
        return out
    }

    /// Full-screen playback order: full-length streams that have audio first
    /// (already ordered by source preference), preview clips last. Video-only
    /// tracks are excluded from full-screen playback so users never get silent video.
    static func orderingForFullPlayback(_ list: [MVStreamCandidate]) -> [MVStreamCandidate] {
        let deduped = deduplicated(list).filter { $0.hasAudio }
        let full = deduped.filter { !$0.isPreview }
        let previews = deduped.filter { $0.isPreview }
        return full + previews
    }

    /// Ambient background order: full-length video-only streams are allowed
    /// because ambient players are muted; preview loops also acceptable.
    static func orderingForAmbient(_ list: [MVStreamCandidate]) -> [MVStreamCandidate] {
        deduplicated(list)
    }

    // MARK: - QQ Music

    /// Parses `music.stream.MvUrlProxy` `GetMvUrls` response.
    /// Verified shape (`data` is a dict keyed by vid):
    /// `{"code":0,"req_0":{"code":0,"data":{"<vid>":{"mp4":[{"fileSize":..., "freeflow_url":[...], "url":[...], "urlPath":""}], "hls":[...]}}}}`
    static func parseQQMVUrls(root: Any, vid: String) -> [MVStreamCandidate] {
        guard let rootDict = root as? [String: Any] else { return [] }
        var info: [String: Any]?
        func searchDict(_ dict: [String: Any]) {
            if info != nil { return }
            if let direct = dict[vid] as? [String: Any] { info = direct; return }
            if dict["mp4"] != nil || dict["hls"] != nil { info = dict }
        }
        if let d = rootDict["data"] as? [String: Any] {
            searchDict(d)
            if info == nil, let mvData = d["mvData"] as? [String: Any] { searchDict(mvData) }
        }
        if info == nil, let req = rootDict["req_0"] as? [String: Any], let d = req["data"] as? [String: Any] {
            searchDict(d)
        }
        if info == nil { searchDict(rootDict) }
        guard let entry = info else { return [] }

        // Collect progressive MP4 tiers with their file sizes so quality labels and
        // ordering stay truthful even though QQ does not return height in this response.
        struct Tier {
            let size: Int64
            let urls: [URL]
            let ttl: TimeInterval?
        }
        var tiers: [Tier] = []
        for item in (entry["mp4"] as? [[String: Any]]) ?? [] {
            let code = (item["code"] as? NSNumber)?.intValue ?? 0
            if code != 0 && code != 200 { continue }
            var urls: [URL] = []
            // 1) Complete URLs in `freeflow_url` (verified working, 206 video/mp4).
            for raw in (item["freeflow_url"] as? [Any]) ?? [] {
                if let text = raw as? String, let url = httpURL(text) { urls.append(url) }
            }
            // 2) `url` entries may be complete URLs or bare CDN prefixes + `urlPath`.
            let prefixes = (item["url"] as? [Any])?.compactMap { $0 as? String } ?? []
            let urlPath = (item["urlPath"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            for text in prefixes {
                let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard trimmed.hasPrefix("http") else { continue }
                // Bare domain like https://mv6.music.tc.qq.com/ has no path beyond "/".
                if let parsed = URL(string: trimmed), (parsed.path.isEmpty || parsed.path == "/") {
                    if !urlPath.isEmpty, let combined = httpURL(trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + urlPath.drop(while: { $0 == "/" })) {
                        urls.append(combined)
                    }
                } else if let url = httpURL(trimmed) {
                    urls.append(url)
                }
            }
            if urlPath.hasPrefix("http"), let url = httpURL(urlPath) {
                urls.append(url)
            }
            // 3) Prefix + `cn` filename + `?vkey=` (verified live: 206 video/mp4;
            // bare prefix+cn WITHOUT vkey returns 403, so vkey is required).
            let vkey = (item["vkey"] as? String) ?? ""
            let cn = (item["cn"] as? String) ?? ""
            let fileTail = !urlPath.isEmpty ? urlPath : cn
            if !vkey.isEmpty, !fileTail.isEmpty, !fileTail.hasPrefix("http") {
                let tail = fileTail.drop(while: { $0 == "/" })
                for prefix in prefixes {
                    let trimmed = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard trimmed.hasPrefix("http"), let base = URL(string: trimmed),
                          base.path.isEmpty || base.path == "/" else { continue }
                    let combined = trimmed.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                        + "/" + tail + "?vkey=" + vkey
                    if let u = httpURL(combined) { urls.append(u) }
                }
            }
            urls = Self.uniqued(urls)
            guard !urls.isEmpty else { continue }
            let size = (item["fileSize"] as? NSNumber)?.int64Value ?? Int64(urls.count) * 0
            // Drop placeholder entries (QQ puts `fileSize: 0` stubs at index 0).
            if size == 0, item["fileSize"] != nil { continue }
            let rawExpire = (item["expire"] as? NSNumber)?.doubleValue ?? Double(item["expire"] as? String ?? "")
            let ttl: TimeInterval? = (rawExpire != nil && rawExpire! > 0 && rawExpire! < 86_400) ? rawExpire! : nil
            tiers.append(Tier(size: size > 0 ? size : 1, urls: urls, ttl: ttl))
        }

        // Sort tiers smallest → largest, dedupe identical URL sets.
        var seenTierURLs = Set<String>()
        tiers = tiers.sorted { $0.size < $1.size }.filter { tier in
            let key = tier.urls.map(\.absoluteString).joined(separator: "|")
            return seenTierURLs.insert(key).inserted
        }

        var candidates: [MVStreamCandidate] = []
        // Present highest quality first (1080p before 720p), with lower tiers and
        // alternate CDN mirrors right behind for automatic fallback.
        let labels: [Int: String] = [1: "高清", 2: "高清 720P"]
        for index in stride(from: tiers.count - 1, through: 0, by: -1) {
            let tier = tiers[index]
            let label: String
            if tiers.count >= 3, index == tiers.count - 1 { label = "超清 1080P" }
            else if tiers.count >= 3, index == tiers.count - 2 { label = "高清 720P" }
            else { label = labels[index + 1] ?? (index == tiers.count - 1 ? "高清" : "标清") }
            for url in tier.urls {
                let exp: TimeInterval? = tier.ttl.map { Date().addingTimeInterval(max(60, $0 - 300)).timeIntervalSince1970 }
                    ?? expiryTimestamp(from: url)
                candidates.append(MVStreamCandidate(
                    url: url, isHLS: false, source: "qq", qualityLabel: label,
                    hasAudio: true, isPreview: false, referer: "https://y.qq.com/",
                    expiresAt: exp
                ))
            }
        }

        // HLS fallbacks when present and non-empty.
        for item in (entry["hls"] as? [[String: Any]]) ?? [] {
            let code = (item["code"] as? NSNumber)?.intValue ?? 0
            if code != 0 && code != 200 { continue }
            var hlsURLs: [URL] = []
            if let m3u8 = item["m3u8"] as? String, let url = httpURL(m3u8), m3u8.contains("m3u8") {
                hlsURLs.append(url)
            }
            for raw in (item["freeflow_url"] as? [Any]) ?? [] {
                if let text = raw as? String, text.contains("m3u8"), let url = httpURL(text) {
                    hlsURLs.append(url)
                }
            }
            for url in hlsURLs {
                candidates.append(MVStreamCandidate(
                    url: url, isHLS: true, source: "qq", qualityLabel: "自适应 HLS",
                    hasAudio: true, isPreview: false, referer: "https://y.qq.com/",
                    expiresAt: expiryTimestamp(from: url)
                ))
            }
        }
        return deduplicated(candidates)
    }

    /// `music.pf_song_detail_svr/get_song_detail_yqq` → `track_info.mv.vid`.
    static func parseQQTrackMVID(json: Any) -> String? {
        guard let root = json as? [String: Any] else { return nil }
        let containers: [[String: Any]] = [
            root,
            (root["req_0"] as? [String: Any]) ?? [:],
        ]
        for container in containers {
            let data = (container["data"] as? [String: Any]) ?? container
            let trackInfo = (data["track_info"] as? [String: Any]) ?? (data["trackInfo"] as? [String: Any]) ?? [:]
            if let mv = trackInfo["mv"] as? [String: Any] {
                if let vid = mv["vid"] as? String, !vid.isEmpty, vid != "0" { return vid }
            }
            if let mv = trackInfo["mv"] as? String, !mv.isEmpty, mv != "0" { return mv }
        }
        return nil
    }

    /// `MvService.MvInfoProServer` `GetAllocMvInfo` → `mv_list.data.list`.
    static func parseQQMVList(root: Any) -> [MVFeedItem] {
        guard let dict = root as? [String: Any] else { return [] }
        var list: [[String: Any]] = []
        for container in candidateContainers(dict) {
            if let l = container["list"] as? [[String: Any]], !l.isEmpty { list.append(contentsOf: l) }
            if let l = container["mv_list"] as? [[String: Any]], !l.isEmpty { list.append(contentsOf: l) }
            if let l = container["mv"] as? [[String: Any]], !l.isEmpty { list.append(contentsOf: l) }
        }
        var items: [MVFeedItem] = []
        for row in list {
            guard let vid = row["vid"] as? String, !vid.isEmpty else { continue }
            let title = (row["title"] as? String ?? row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            let singers = (row["singers"] as? [[String: Any]])?.compactMap { $0["name"] as? String } ?? []
            let artist = singers.isEmpty ? (row["singername"] as? String ?? "") : singers.joined(separator: " / ")
            var cover: URL? = nil
            if let pic = row["picurl"] as? String, let url = httpURL(pic) {
                // QQ picurl often ends in `R640x360M...jpg` — keep the true 16:9 asset.
                cover = url
            }
            let rawDuration = (row["duration"] as? NSNumber)?.doubleValue ?? 0
            let seconds = rawDuration > 10_000 ? rawDuration / 1000 : rawDuration
            // Real GetAllocMvInfo (version_id: 8) mixes in 15–25s 试听片段 teasers; only shelf full MVs.
            if seconds < 30 || title.contains("试听片段") || title.contains("试听版") { continue }
            items.append(MVFeedItem(id: "qq-\(vid)", title: title, artist: artist,
                                    coverURL: cover, duration: seconds, source: "qq",
                                    vid: vid, neteaseID: nil))
        }
        return dedupFeed(items)
    }

    private static func candidateContainers(_ dict: [String: Any]) -> [[String: Any]] {
        var result: [[String: Any]] = [dict]
        if let d = dict["data"] as? [String: Any] { result.append(d) }
        if let outer = dict["mv_list"] as? [String: Any] {
            result.append(outer)
            if let d = outer["data"] as? [String: Any] { result.append(d) }
        }
        for (k, v) in dict where k.hasPrefix("req") {
            if let r = v as? [String: Any] {
                result.append(r)
                if let d = r["data"] as? [String: Any] { result.append(d) }
            }
        }
        return result
    }

    private static func dedupFeed(_ items: [MVFeedItem]) -> [MVFeedItem] {
        var seen = Set<String>()
        return items.filter { seen.insert($0.id).inserted }
    }

    /// NetEase `personalized/mv` → `result` array.
    static func parseNetEasePersonalizedMV(root: Any) -> [MVFeedItem] {
        guard let dict = root as? [String: Any] else { return [] }
        let list = (dict["result"] as? [[String: Any]])
            ?? (candidateContainers(dict).compactMap { $0["result"] as? [[String: Any]] }.first)
            ?? []
        var items: [MVFeedItem] = []
        for row in list {
            guard let id = (row["id"] as? NSNumber)?.intValue else { continue }
            let title = (row["name"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !title.isEmpty else { continue }
            var artist = row["artistName"] as? String ?? ""
            if artist.isEmpty, let artists = row["artists"] as? [[String: Any]] {
                artist = artists.compactMap { $0["name"] as? String }.joined(separator: " / ")
            }
            let cover = (row["picUrl"] as? String).flatMap(httpURL)
            let rawDuration = (row["duration"] as? NSNumber)?.doubleValue ?? 0
            let seconds = rawDuration > 10_000 ? rawDuration / 1000 : rawDuration
            items.append(MVFeedItem(id: "netease-\(id)", title: title, artist: artist,
                                    coverURL: cover, duration: seconds, source: "netease",
                                    vid: nil, neteaseID: id))
        }
        return dedupFeed(items)
    }

    // MARK: - NetEase WeAPI

    /// `song/enhance/play/mv/url` → `data.url` (often 1080p MP4).
    static func parseNetEaseMVURL(json: Any) -> URL? {
        guard let root = json as? [String: Any] else { return nil }
        let code = (root["code"] as? NSNumber)?.intValue ?? 200
        guard code == 200 else { return nil }
        let data = root["data"] as? [String: Any]
        let text = (data?["url"] as? String) ?? (root["url"] as? String)
        guard let text else { return nil }
        return httpURL(text)
    }

    /// `mv/detail` → `data.brs` map keyed by height strings ("1080", "720", ...).
    static func parseNetEaseDetailCandidates(json: Any) -> [MVStreamCandidate] {
        guard let root = json as? [String: Any],
              let data = root["data"] as? [String: Any],
              let brs = data["brs"] as? [String: Any] else { return [] }
        let ranked = brs.compactMap { key, value -> (Int, URL)? in
            guard let height = Int(key), let text = value as? String, let url = httpURL(text) else { return nil }
            return (height, url)
        }.filter { $0.0 <= 1080 }.sorted { $0.0 > $1.0 }
        let ordered = ranked.isEmpty ? [] : ranked
        return ordered.map { height, url in
            MVStreamCandidate(url: url, isHLS: url.pathExtension.lowercased() == "m3u8",
                              source: "netease", qualityLabel: "\(height)P",
                              hasAudio: true, isPreview: false, referer: "https://music.163.com/",
                              expiresAt: expiryTimestamp(from: url))
        }
    }

    /// `cloudsearch/pc` or `search/get` (`type: 1004`) → matching MV ids.
    static func parseNetEaseMVSearch(json: Any, title: String, artist: String,
                                     duration: TimeInterval) -> [(id: Int, seconds: TimeInterval)] {
        guard let root = json as? [String: Any] else { return [] }
        let result = (root["result"] as? [String: Any]) ?? (root["data"] as? [String: Any]) ?? [:]
        let mvs = (result["mvs"] as? [[String: Any]]) ?? []
        var out: [(id: Int, seconds: TimeInterval)] = []
        for mv in mvs {
            guard let id = (mv["id"] as? NSNumber)?.intValue, id > 0,
                  let name = mv["name"] as? String else { continue }
            var artistName = mv["artistName"] as? String ?? ""
            if artistName.isEmpty, let artists = mv["artists"] as? [[String: Any]] {
                artistName = artists.compactMap { $0["name"] as? String }.joined(separator: "/")
            }
            guard matches(candidateTitle: name, candidateArtist: artistName, title: title, artist: artist) else { continue }
            let seconds = ((mv["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
            if duration > 0, seconds > 0, seconds - duration > 90 || duration - seconds > 15 { continue }
            out.append((id, seconds))
        }
        return out
    }

    /// `cloudsearch/pc` or `search/get` (`type: 1`) → matching NetEase song id for dynamic cover.
    /// Requires title/artist/album/duration to agree via `RecordingMatcher.playback`;
    /// a wrong or missing album/duration is rejected instead of risking another song's cover.
    static func extractDynamicCoverSongID(json: Any, title: String, artist: String,
                                          album: String = "", duration: TimeInterval = 0) -> Int? {
        guard let root = json as? [String: Any] else { return nil }
        let result = (root["result"] as? [String: Any]) ?? (root["data"] as? [String: Any]) ?? [:]
        guard let songs = result["songs"] as? [[String: Any]], duration > 0 else { return nil }
        let target = RecordingTarget(title: title, artists: [artist], album: album, duration: duration)
        for song in songs {
            guard let id = (song["id"] as? NSNumber)?.intValue, id > 0,
                  let name = song["name"] as? String else { continue }
            var artistNames: [String] = []
            if let artists = (song["ar"] as? [[String: Any]]) ?? (song["artists"] as? [[String: Any]]) {
                artistNames = artists.compactMap { $0["name"] as? String }
            } else if let artistName = song["artistName"] as? String, !artistName.isEmpty {
                artistNames = [artistName]
            }
            let albumName = ((song["al"] as? [String: Any]) ?? (song["album"] as? [String: Any]))?["name"] as? String
                ?? song["albumName"] as? String
                ?? ""
            if !album.isEmpty {
                guard !albumName.isEmpty, MotionCoverMatcher.sameRelease(albumName, album) else { continue }
            }
            guard let dt = song["dt"] as? NSNumber ?? song["duration"] as? NSNumber else { continue }
            let seconds = dt.doubleValue > 10_000 ? dt.doubleValue / 1000 : dt.doubleValue
            guard seconds > 0, RecordingMatcher.score(
                title: name, artists: artistNames, album: albumName.isEmpty ? nil : albumName,
                duration: seconds, target: target, policy: .playback) != nil else { continue }
            return id
        }
        return nil
    }

    /// Recursively extracts video URLs from a `/api/songplay/dynamic-cover` payload.
    /// Accepts `http` (upgraded) and `.m3u8` as well as `.mp4`; ignores artwork `.jpg/.png/.webp`.
    static func extractDynamicCoverURLs(json: Any) -> (tall: URL?, square: URL?) {
        var tall: [URL] = []
        var square: [URL] = []
        func visit(_ node: Any, keyPath: String) {
            let lowerKey = keyPath.lowercased()
            if let text = node as? String {
                let lower = text.lowercased()
                guard lower.hasPrefix("http://") || lower.hasPrefix("https://"),
                      !lower.contains(".jpg"), !lower.contains(".jpeg"),
                      !lower.contains(".png"), !lower.contains(".webp"), !lower.contains(".gif") else { return }
                let isExplicitVideoURL = lower.contains(".mp4") || lower.contains(".m3u8")
                    || lowerKey.contains("url") || lowerKey.contains("video") || lowerKey.contains("play")
                guard isExplicitVideoURL else { return }
                guard let url = httpURL(text) else { return }
                let isSquare = lower.contains("square") || lower.contains("1x1") || lowerKey.contains("square") || lowerKey.contains("horizon")
                if isSquare { square.append(url) } else { tall.append(url) }
            } else if let dict = node as? [String: Any] {
                for (k, v) in dict { visit(v, keyPath: keyPath.isEmpty ? k : keyPath + "." + k) }
            } else if let array = node as? [Any] {
                for v in array { visit(v, keyPath: keyPath) }
            }
        }
        if let root = json as? [String: Any] {
            // Only inspect `data` when present so outer metadata never leaks image URLs.
            if let data = root["data"] { visit(data, keyPath: "data") } else { visit(root, keyPath: "") }
        } else {
            visit(json, keyPath: "")
        }
        tall = Self.uniqued(tall)
        square = Self.uniqued(square)
        return (tall.first ?? square.first, square.first)
    }

    // MARK: - Apple Music

    /// `amp-api` `search?types=music-videos` → collects BOTH `hlsUrl` and progressive
    /// `url` (`.m4v`) from `previews` (the repo previously only read `hlsUrl`).
    static func parseAppleMVPreviews(json: Any, title: String, artist: String) -> [MVStreamCandidate] {
        guard let root = json as? [String: Any],
              let results = root["results"] as? [String: Any],
              let mvSection = results["music-videos"] as? [String: Any],
              let list = mvSection["data"] as? [[String: Any]] else { return [] }
        var out: [MVStreamCandidate] = []
        for item in list {
            guard let attrs = item["attributes"] as? [String: Any] else { continue }
            let name = attrs["name"] as? String ?? ""
            let artistName = attrs["artistName"] as? String ?? ""
            guard matches(candidateTitle: name, candidateArtist: artistName, title: title, artist: artist) else { continue }
            let previews = (attrs["previews"] as? [[String: Any]]) ?? []
            for preview in previews {
                if let hls = (preview["hlsUrl"] as? String).flatMap(httpURL) {
                    out.append(MVStreamCandidate(url: hls, isHLS: true, source: "applePreview",
                                                 qualityLabel: "官方预览 HLS", hasAudio: true, isPreview: true,
                                                 referer: "https://music.apple.com/", expiresAt: nil))
                }
                if let raw = preview["url"] as? String, let url = httpURL(raw) {
                    let path = url.path.lowercased()
                    if path.hasSuffix(".m4v") || path.hasSuffix(".mp4") || path.hasSuffix(".mov") {
                        out.append(MVStreamCandidate(url: url, isHLS: false, source: "applePreview",
                                                     qualityLabel: "官方预览 MP4", hasAudio: true, isPreview: true,
                                                     referer: "https://music.apple.com/", expiresAt: nil))
                    }
                }
            }
            // Return previews of the best-matching MV entry only (avoid mixing other cuts).
            if !out.isEmpty { return deduplicated(out) }
        }
        return out
    }

    // MARK: - YouTube

    /// InnerTube `player` `streamingData`:
    /// - Prefer `hlsManifestUrl` (adaptive, muxed audio+video via HLS).
    /// - Then `formats` (progressive MP4 with audio track) — these work with sound.
    /// - Only when `allowVideoOnly` is true (muted KTV card / ambient backdrop) include
    ///   `adaptiveFormats` video tracks, which carry NO audio track.
    static func parseYouTubeStreams(json: Any, allowVideoOnly: Bool) -> [MVStreamCandidate] {
        guard let root = json as? [String: Any],
              let streaming = root["streamingData"] as? [String: Any] else { return [] }
        var out: [MVStreamCandidate] = []
        if let hlsText = streaming["hlsManifestUrl"] as? String, let hls = URL(string: hlsText) {
            out.append(MVStreamCandidate(url: hls, isHLS: true, source: "youtube",
                                         qualityLabel: "自适应", hasAudio: true, isPreview: false,
                                         referer: "https://www.youtube.com/",
                                         expiresAt: expiryTimestamp(from: hls)))
        }
        let progressive = (streaming["formats"] as? [[String: Any]]) ?? []
        for format in progressive {
            guard let mime = format["mimeType"] as? String, mime.hasPrefix("video/mp4"),
                  let text = format["url"] as? String, let url = URL(string: text) else { continue }
            let height = (format["height"] as? NSNumber)?.intValue ?? 720
            out.append(MVStreamCandidate(url: url, isHLS: false, source: "youtube",
                                         qualityLabel: "\(height)P 有声", hasAudio: true, isPreview: false,
                                         referer: "https://www.youtube.com/",
                                         expiresAt: expiryTimestamp(from: url)))
        }
        if allowVideoOnly {
            let adaptive = (streaming["adaptiveFormats"] as? [[String: Any]]) ?? []
            let filtered = adaptive.filter { format in
                guard let mime = format["mimeType"] as? String, mime.hasPrefix("video/mp4"),
                      mime.contains("avc1"), let text = format["url"] as? String, URL(string: text) != nil else { return false }
                return ((format["height"] as? NSNumber)?.intValue ?? 0) <= 1080
            }.sorted { (($0["height"] as? NSNumber)?.intValue ?? 0) > (($1["height"] as? NSNumber)?.intValue ?? 0) }
            for format in filtered {
                guard let text = format["url"] as? String, let url = URL(string: text) else { continue }
                let height = (format["height"] as? NSNumber)?.intValue ?? 720
                out.append(MVStreamCandidate(url: url, isHLS: false, source: "youtube",
                                             qualityLabel: "\(height)P 无声轨", hasAudio: false, isPreview: false,
                                             referer: "https://www.youtube.com/",
                                             expiresAt: expiryTimestamp(from: url)))
            }
        }
        return deduplicated(out)
    }
    /// `amp-api` `search?types=albums&extend=editorialVideo` → album motion cover HLS URLs.
    /// Only responses requested WITH `extend=editorialVideo` carry `attributes.editorialVideo`.
    static func parseAppleEditorialVideo(json: [String: Any], albumName: String,
                                         artist: String) -> [(tall: URL?, square: URL?)] {
        let targetAlbum = normalized(albumName)
        guard !targetAlbum.isEmpty,
              let results = json["results"] as? [String: Any],
              let albums = results["albums"] as? [String: Any],
              let data = albums["data"] as? [[String: Any]] else { return [] }

        struct Scored { let tall: URL?; let square: URL?; let score: Int }
        var scored: [Scored] = []
        for item in data {
            guard let attrs = item["attributes"] as? [String: Any],
                  let editorial = attrs["editorialVideo"] as? [String: Any] else { continue }
            let name = attrs["name"] as? String ?? ""
            let artistName = attrs["artistName"] as? String ?? ""
            let nName = normalized(name)
            let nArtist = normalized(artistName)
            var score = 0
            if !nName.isEmpty, nName == targetAlbum { score += 40 }
            else if !nName.isEmpty, nName.contains(targetAlbum) || targetAlbum.contains(nName) { score += 24 }
            else { continue }
            if !artist.isEmpty, !nArtist.isEmpty {
                if matches(candidateTitle: name, candidateArtist: artistName, title: albumName, artist: artist) {
                    score += 30
                } else {
                    let parts = artist.split(separator: ",").map { normalized(String($0)) }
                    if parts.contains(where: { !$0.isEmpty && nArtist.contains($0) }) { score += 16 }
                    else { continue }
                }
            }
            let tall = (editorial["motionDetailTall"] as? [String: Any]).flatMap(firstMotionVideo)
            let square = (editorial["motionDetailSquare"] as? [String: Any]).flatMap(firstMotionVideo)
            if tall != nil || square != nil {
                scored.append(Scored(tall: tall, square: square, score: score))
            }
        }
        let sorted = scored.sorted { $0.score > $1.score }
        var seen = Set<String>()
        var result: [(tall: URL?, square: URL?)] = []
        for entry in sorted {
            let key = entry.tall?.absoluteString ?? entry.square?.absoluteString ?? ""
            if seen.contains(key) { continue }
            seen.insert(key)
            result.append((entry.tall, entry.square))
        }
        return result
    }

    private static func firstMotionVideo(_ detail: [String: Any]) -> URL? {
        if let raw = detail["video"] as? String { return httpURL(raw) }
        if let video = detail["video"] as? [String: Any] {
            for key in ["url", "hlsUrl"] {
                if let raw = video[key] as? String, let u = httpURL(raw) { return u }
            }
        }
        for key in ["hlsUrl", "videoHls"] {
            if let raw = detail[key] as? String, let u = httpURL(raw) { return u }
        }
        return nil
    }
}
