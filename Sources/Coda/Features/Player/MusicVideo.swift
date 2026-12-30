#if os(iOS)
import AVFoundation
import SwiftUI

/// A real music video for the current song, played muted in the KTV
/// picture area and kept in sync with the song. Lookup is best-effort:
/// when no MV is found the KTV page falls back to the motion cover.
@MainActor
final class MusicVideoModel: ObservableObject {
    @Published private(set) var videoURL: URL?
    /// True once the lookup for the current song has settled, so the
    /// KTV page can say 无 MV instead of guessing while searching.
    @Published private(set) var lookupFinished = false
    /// Apple preview clips are 30 seconds and loop; full MVs sync.
    @Published private(set) var loopsPreview = false
    /// MVs often carry a story intro the song lacks; this much of the
    /// duration difference is assumed to sit before the music starts.
    @Published private(set) var syncOffset: TimeInterval = 0
    private var lookupKey: String?
    private var lookupTask: Task<Void, Never>?
    private var cache: [String: MusicVideoLookup.Result?] = [:]

    func load(for track: Track?) {
        guard let track else {
            lookupKey = nil
            videoURL = nil
            lookupFinished = false
            return
        }
        let key = "\(track.artistNames)|\(track.name)".lowercased()
        guard key != lookupKey else { return }
        lookupKey = key
        videoURL = nil
        lookupFinished = false
        loopsPreview = false
        syncOffset = 0
        lookupTask?.cancel()
        if let cached = cache[key] {
            apply(cached)
            return
        }
        let title = track.name
        let artist = track.artistNames
        let duration = track.duration
        let mvID = track.mvID
        lookupTask = Task { [weak self] in
            let result = await MusicVideoLookup.find(title: title, artist: artist,
                                                     duration: duration, neteaseMVID: mvID)
            guard let self, !Task.isCancelled, self.lookupKey == key else { return }
            self.cache[key] = result
            self.apply(result)
        }
    }
    private func apply(_ result: MusicVideoLookup.Result?) {
        lookupFinished = true
        videoURL = result?.url
        loopsPreview = result?.loopsPreview ?? false
        syncOffset = result?.syncOffset ?? 0
    }
}

/// Muted MV playback slaved to the song clock: follows play/pause,
/// corrects drift after seeks, holds the last frame at the end.
struct SyncedMusicVideoView: UIViewRepresentable {
    let url: URL
    let playing: Bool
    /// Current song position; sampled on each SwiftUI update and by the
    /// view's own sync timer.
    let position: () -> TimeInterval
    var loops = false

    func makeUIView(context: Context) -> PlayerLayerView {
        let view = PlayerLayerView()
        view.configure(url: url)
        view.sync(playing: playing, loops: loops, position: position)
        return view
    }

    func updateUIView(_ view: PlayerLayerView, context: Context) {
        view.configure(url: url)
        view.sync(playing: playing, loops: loops, position: position)
    }

    static func dismantleUIView(_ view: PlayerLayerView, coordinator: ()) {
        view.teardown()
    }

    final class PlayerLayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        private var playerLayer: AVPlayerLayer { layer as! AVPlayerLayer }
        private var player: AVPlayer?
        private var currentURL: URL?
        private var syncTimer: Timer?
        private var positionProvider: (() -> TimeInterval)?
        private var wantsPlaying = false
        private var loopsPreview = false

        /// One decoder per URL, shared by every layer showing it: the
        /// KTV card and its blurred backdrop used to decode the same
        /// MV twice, which is what dropped frames.
        private static var sharedPlayers: [URL: (player: AVPlayer, layers: Int)] = [:]

        func configure(url: URL) {
            guard url != currentURL else { return }
            releaseShared()
            currentURL = url
            let player: AVPlayer
            if var entry = Self.sharedPlayers[url] {
                entry.layers += 1
                Self.sharedPlayers[url] = entry
                player = entry.player
            } else {
                let item = AVPlayerItem(url: url)
                item.preferredForwardBufferDuration = 8
                item.preferredPeakBitRate = 4_000_000
                player = AVPlayer(playerItem: item)
                player.isMuted = true
                player.automaticallyWaitsToMinimizeStalling = true
                Self.sharedPlayers[url] = (player, 1)
            }
            self.player = player
            playerLayer.player = player
            playerLayer.videoGravity = .resizeAspectFill
            playerLayer.backgroundColor = UIColor.black.cgColor
            startSyncTimer()
        }

        private func releaseShared() {
            guard let currentURL, var entry = Self.sharedPlayers[currentURL] else { return }
            entry.layers -= 1
            if entry.layers <= 0 {
                entry.player.pause()
                Self.sharedPlayers[currentURL] = nil
            } else {
                Self.sharedPlayers[currentURL] = entry
            }
        }

        func sync(playing: Bool, loops: Bool, position: @escaping () -> TimeInterval) {
            wantsPlaying = playing
            loopsPreview = loops
            positionProvider = position
            applySync()
        }

        private func startSyncTimer() {
            syncTimer?.invalidate()
            let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
                self?.applySync()
            }
            RunLoop.main.add(timer, forMode: .common)
            syncTimer = timer
        }

        private func applySync() {
            guard let player, let item = player.currentItem,
                  item.status == .readyToPlay, let positionProvider else { return }
            var target = positionProvider()
            let current = player.currentTime().seconds
            let duration = item.duration.seconds
            if loopsPreview, duration.isFinite, duration > 1 {
                target = target.truncatingRemainder(dividingBy: duration)
            } else if duration.isFinite, target >= duration - 0.25 {
                if player.rate != 0 { player.pause() }
                return
            }
            if abs(current - target) > 1.2 {
                player.seek(to: CMTime(seconds: max(0, target), preferredTimescale: 600),
                            toleranceBefore: CMTime(seconds: 0.5, preferredTimescale: 600),
                            toleranceAfter: CMTime(seconds: 0.5, preferredTimescale: 600))
            }
            if wantsPlaying, player.rate == 0 {
                player.play()
            } else if !wantsPlaying, player.rate != 0 {
                player.pause()
            }
        }

        func teardown() {
            syncTimer?.invalidate()
            syncTimer = nil
            releaseShared()
            player = nil
            currentURL = nil
        }
    }
}

/// MV lookup chain, best-effort and credential-free:
/// 1. YouTube InnerTube full-length MV (muted video track). Unofficial
///    and may break when YouTube tightens client checks.
/// 2. Apple Music catalog preview HLS (30 s, high quality, exact match)
///    via the web player's anonymous token — the same undocumented
///    family as the animated artwork. Loops as a picture background.
/// Neither needs a user account. Any failure returns nil and the KTV
/// page keeps the motion cover.
enum MusicVideoLookup {
    struct Result {
        let url: URL
        let loopsPreview: Bool
        let syncOffset: TimeInterval
    }

    static func find(title: String, artist: String,
                     duration: TimeInterval, neteaseMVID: Int) async -> Result? {
        // NetEase's own MV catalog first: full-length, direct mp4, and
        // the Chinese catalog YouTube often misses. Then YouTube, then
        // Apple's 30-second preview as the picture fallback.
        if let full = await neteaseMV(title: title, artist: artist,
                                      duration: duration, mvID: neteaseMVID) {
            return full
        }
        if let full = await qqMV(title: title, artist: artist, duration: duration) {
            return full
        }
        if let full = await youtubeMV(title: title, artist: artist, duration: duration) {
            return full
        }
        return await applePreview(title: title, artist: artist)
    }

    // MARK: - NetEase MV (full-length)

    private static func neteaseMV(title: String, artist: String,
                                  duration: TimeInterval, mvID: Int) async -> Result? {
        var ids: [Int] = mvID > 0 ? [mvID] : []
        if ids.isEmpty,
           let json = try? await WeAPI.call("cloudsearch/get/web", [
               "s": "\(title) \(artist)", "type": 1004, "offset": 0,
               "total": true, "limit": 8,
           ]),
           let mvs = (json["result"] as? [String: Any])?["mvs"] as? [[String: Any]] {
            for mv in mvs {
                guard let id = (mv["id"] as? NSNumber)?.intValue,
                      let name = mv["name"] as? String,
                      matches(candidateTitle: name,
                              candidateArtist: mv["artistName"] as? String ?? "",
                              title: title, artist: artist)
                else { continue }
                let seconds = ((mv["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
                if duration > 0, seconds > 0, seconds - duration > 90 || duration - seconds > 15 {
                    continue
                }
                ids.append(id)
                if ids.count >= 3 { break }
            }
        }
        for id in ids {
            let detail = try? await WeAPI.call("mv/detail", ["id": "\(id)"])
            let data = detail?["data"] as? [String: Any]
            let seconds = ((data?["duration"] as? NSNumber)?.doubleValue ?? 0) / 1000
            let diff = duration > 0 && seconds > 0 ? seconds - duration : 0
            let offset = diff > 15 ? diff * 0.7 : 0
            // brs URLs are hotlink-protected; mv/url mints a playable
            // one. 1080 often needs VIP, so downgrade rung by rung.
            let heights = ((data?["brs"] as? [String: Any])?.keys.compactMap(Int.init)
                .filter { $0 <= 1080 }.sorted(by: >)) ?? []
            for height in heights.isEmpty ? [1080, 720, 480, 240] : heights {
                guard let json = try? await WeAPI.call(
                        "song/enhance/play/mv/url", ["id": id, "r": height]),
                      let urlText = (json["data"] as? [String: Any])?["url"] as? String,
                      let url = URL(string: urlText), url.scheme?.hasPrefix("http") == true
                else { continue }
                return Result(url: url, loopsPreview: false, syncOffset: offset)
            }
            // Last resort: the brs URL itself.
            if let brs = data?["brs"] as? [String: Any],
               let best = brs.compactMap({ key, value -> (Int, URL)? in
                   guard let height = Int(key), let text = value as? String,
                         let url = URL(string: text) else { return nil }
                   return (height, url)
               }).filter({ $0.0 <= 1080 }).max(by: { $0.0 < $1.0 }) {
                return Result(url: best.1, loopsPreview: false, syncOffset: offset)
            }
        }
        return nil
    }

    // MARK: - Matching helpers

    private static func normalized(_ text: String) -> String {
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

    private static func matches(candidateTitle: String, candidateArtist: String,
                                title: String, artist: String) -> Bool {
        let wantTitle = normalized(title)
        let wantArtist = normalized(artist)
        guard !wantTitle.isEmpty else { return false }
        let gotTitle = normalized(candidateTitle)
        let gotArtist = normalized(candidateArtist)
        let titleOK = gotTitle.contains(wantTitle) || wantTitle.contains(gotTitle)
        let artistOK = wantArtist.isEmpty || gotArtist.contains(wantArtist)
            || gotTitle.contains(wantArtist)
        return titleOK && artistOK
    }

    private static func jsonRequest(_ url: URL, method: String = "GET",
                                    body: [String: Any]? = nil,
                                    headers: [String: String] = [:]) async -> [String: Any]? {
        var request = URLRequest(url: url, timeoutInterval: 8)
        request.httpMethod = method
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        if let body {
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return object
    }


    // MARK: - QQ Music MV (full-length)

    /// Search QQ's MV catalog (t=12), then mint a stream URL through
    /// MvUrlProxy (new and legacy parameter sets). Anonymous requests
    /// usually get SD/HD; failures fall through to YouTube.
    private static func qqMV(title: String, artist: String,
                             duration: TimeInterval) async -> Result? {
        var search = URLComponents(string: "https://c.y.qq.com/soso/fcgi-bin/client_search_cp")!
        search.queryItems = [
            URLQueryItem(name: "ct", value: "24"),
            URLQueryItem(name: "format", value: "json"),
            URLQueryItem(name: "qqmusic_ver", value: "1298"),
            URLQueryItem(name: "remoteplace", value: "txt.yqq.mv"),
            URLQueryItem(name: "aggr", value: "0"),
            URLQueryItem(name: "catZhida", value: "1"),
            URLQueryItem(name: "lossless", value: "0"),
            URLQueryItem(name: "sem", value: "1"),
            URLQueryItem(name: "t", value: "12"),
            URLQueryItem(name: "p", value: "1"),
            URLQueryItem(name: "n", value: "10"),
            URLQueryItem(name: "w", value: "\(title) \(artist)"),
        ]
        guard let searchURL = search.url,
              let json = await jsonRequest(searchURL, headers: ["Referer": "https://y.qq.com/"])
        else { return nil }
        var vids: [String] = []
        collectQQVids(json, title: title, artist: artist, into: &vids)
        for vid in vids.prefix(3) {
            if let url = await qqMVStreamURL(vid: vid) {
                return Result(url: url, loopsPreview: false, syncOffset: 0)
            }
        }
        return nil
    }

    private static func collectQQVids(_ node: Any, title: String, artist: String,
                                      into vids: inout [String]) {
        if let dict = node as? [String: Any] {
            if let vid = dict["vid"] as? String, !vid.isEmpty {
                let name = (dict["name"] as? String) ?? (dict["title"] as? String)
                    ?? (dict["mv_name"] as? String) ?? ""
                let singers = (dict["singer"] as? [[String: Any]] ?? [])
                    .compactMap { $0["name"] as? String }.joined(separator: " ")
                let singerName = singers.isEmpty
                    ? ((dict["singer_name"] as? String) ?? (dict["singerName"] as? String) ?? "")
                    : singers
                if name.isEmpty || matches(candidateTitle: name, candidateArtist: singerName,
                                           title: title, artist: artist),
                   !vids.contains(vid) {
                    vids.append(vid)
                }
            }
            for value in dict.values { collectQQVids(value, title: title, artist: artist, into: &vids) }
        } else if let array = node as? [Any] {
            for value in array { collectQQVids(value, title: title, artist: artist, into: &vids) }
        }
    }

    private static func qqMVStreamURL(vid: String) async -> URL? {
        let guid = (0..<32).map { _ in String("0123456789abcdef".randomElement()!) }.joined()
        let attempts: [[String: Any]] = [
            ["module": "music.stream.MvUrlProxy", "method": "GetMvUrls",
             "param": ["vids": [vid], "request_type": 10003, "guid": guid,
                       "videoformat": 1, "format": 265, "dolby": 1,
                       "use_new_domain": 1, "use_ipv6": 1]],
            ["module": "gosrf.Stream.MvUrlProxy", "method": "GetMvUrls",
             "param": ["vids": [vid], "request_typet": 10001, "guid": guid]],
        ]
        guard let endpoint = URL(string: "https://u.y.qq.com/cgi-bin/musicu.fcg") else { return nil }
        for attempt in attempts {
            let body: [String: Any] = [
                "comm": ["ct": 24, "cv": 0, "format": "json", "inCharset": "utf-8",
                         "outCharset": "utf-8", "notice": 0, "platform": "yqq.json",
                         "needNewCode": 1, "uin": 0, "g_tk": 5381],
                "req_0": attempt,
            ]
            guard let json = await jsonRequest(endpoint, method: "POST", body: body,
                                               headers: ["Referer": "https://y.qq.com/"])
            else { continue }
            var found: [(priority: Int, url: URL)] = []
            collectStreamURLs(json, key: "", into: &found)
            if let best = found.max(by: { $0.priority < $1.priority }) { return best.url }
        }
        return nil
    }

    private static func collectStreamURLs(_ node: Any, key: String,
                                          into found: inout [(priority: Int, url: URL)]) {
        switch node {
        case let text as String:
            guard text.hasPrefix("http"), text.contains(".mp4") || text.contains(".m3u8"),
                  let url = URL(string: text) else { return }
            let priority = key.contains("freeflow") ? 3 : key.contains("comm") ? 2 : 1
            found.append((priority, url))
        case let dict as [String: Any]:
            for (childKey, value) in dict {
                collectStreamURLs(value, key: childKey, into: &found)
            }
        case let array as [Any]:
            // freeflow lists: later entries are the fresher CDN links.
            for (index, value) in array.enumerated() {
                if let text = value as? String, key.contains("freeflow"),
                   text.hasPrefix("http"), let url = URL(string: text) {
                    found.append((3 + index, url))
                } else {
                    collectStreamURLs(value, key: key, into: &found)
                }
            }
        default:
            break
        }
    }

    // MARK: - YouTube InnerTube (full MV)

    private static var innertubeContext: [String: Any] {
        ["context": ["client": [
            "clientName": "ANDROID_VR",
            "clientVersion": "1.60.19",
            "deviceMake": "Oculus",
            "deviceModel": "Quest 3",
            "osName": "Android",
            "osVersion": "12L",
            "hl": "en",
            "gl": "US",
        ]]]
    }

    private static func youtubeMV(title: String, artist: String,
                                  duration: TimeInterval) async -> Result? {
        let query = "\(artist) \(title) official music video"
        var searchBody = innertubeContext
        searchBody["query"] = query
        guard let searchURL = URL(string: "https://www.youtube.com/youtubei/v1/search"),
              let search = await jsonRequest(searchURL, method: "POST", body: searchBody)
        else { return nil }
        var candidates: [(id: String, title: String, channel: String, seconds: TimeInterval)] = []
        collectVideoRenderers(search, into: &candidates)
        let banned = ["live", "lyric", "audio only", "cover", "karaoke",
                      "reaction", "teaser", "trailer", "shorts"]
        let ranked = candidates.filter { candidate in
            let lowered = candidate.title.lowercased()
            return !banned.contains { lowered.contains($0) }
                && matches(candidateTitle: candidate.title,
                           candidateArtist: candidate.channel,
                           title: title, artist: artist)
        }.sorted { a, b in
            abs(a.seconds - duration) < abs(b.seconds - duration)
        }
        for candidate in ranked.prefix(3) {
            // Reject obvious mismatches: far longer (compilation/live)
            // or notably shorter than the song.
            let diff = candidate.seconds - duration
            if duration > 0, diff > 75 || diff < -10 { continue }
            var playerBody = innertubeContext
            playerBody["videoId"] = candidate.id
            guard let playerURL = URL(string: "https://www.youtube.com/youtubei/v1/player"),
                  let player = await jsonRequest(playerURL, method: "POST", body: playerBody),
                  let streaming = player["streamingData"] as? [String: Any],
                  let formats = streaming["adaptiveFormats"] as? [[String: Any]]
            else { continue }
            let videoFormats = formats.filter { format in
                guard let mime = format["mimeType"] as? String,
                      mime.hasPrefix("video/mp4"), mime.contains("avc1"),
                      format["url"] is String else { return false }
                return ((format["height"] as? Int) ?? 0) <= 1080
            }.sorted {
                (($0["height"] as? Int) ?? 0) > (($1["height"] as? Int) ?? 0)
            }
            if let best = videoFormats.first,
               let urlString = best["url"] as? String,
               let url = URL(string: urlString) {
                return Result(url: url, loopsPreview: false,
                              syncOffset: duration > 0 && diff > 15 ? diff * 0.7 : 0)
            }
        }
        return nil
    }

    private static func collectVideoRenderers(
        _ node: Any,
        into candidates: inout [(id: String, title: String, channel: String, seconds: TimeInterval)]
    ) {
        if let dict = node as? [String: Any] {
            if let renderer = dict["videoRenderer"] as? [String: Any],
               let id = renderer["videoId"] as? String {
                let title = runsText(renderer["title"])
                let channel = runsText(renderer["ownerText"])
                let length = runsText(renderer["lengthText"])
                candidates.append((id, title, channel, parseLength(length)))
            }
            for value in dict.values { collectVideoRenderers(value, into: &candidates) }
        } else if let array = node as? [Any] {
            for value in array { collectVideoRenderers(value, into: &candidates) }
        }
    }

    private static func runsText(_ node: Any?) -> String {
        guard let dict = node as? [String: Any] else { return "" }
        if let simple = dict["simpleText"] as? String { return simple }
        if let runs = dict["runs"] as? [[String: Any]] {
            return runs.compactMap { $0["text"] as? String }.joined()
        }
        return ""
    }

    private static func parseLength(_ text: String) -> TimeInterval {
        let parts = text.split(separator: ":").compactMap { TimeInterval($0) }
        guard !parts.isEmpty else { return 0 }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    // MARK: - Apple Music preview HLS

    private static var cachedWebToken: (token: String, expiry: Date)?

    private static func appleWebToken() async -> String? {
        if let cached = cachedWebToken, cached.expiry > Date() { return cached.token }
        let headers = ["User-Agent": "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
                       + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"]
        guard let pageURL = URL(string: "https://music.apple.com/us/browse"),
              let page = await textRequest(pageURL, headers: headers),
              let scriptPath = firstMatch(in: page, pattern: "/assets/index~[^\"']+\\.js"),
              let scriptURL = URL(string: "https://music.apple.com" + scriptPath),
              let script = await textRequest(scriptURL, headers: headers)
        else { return nil }
        for token in allMatches(in: script,
                                pattern: "eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+") {
            let parts = token.split(separator: ".")
            guard parts.count == 3,
                  let header = decodeJWTPart(String(parts[0])),
                  header["kid"] as? String == "WebPlayKid" else { continue }
            var expiry = Date().addingTimeInterval(3600)
            if let payload = decodeJWTPart(String(parts[1])),
               let exp = payload["exp"] as? TimeInterval {
                expiry = Date(timeIntervalSince1970: exp - 3600)
            }
            cachedWebToken = (token, expiry)
            return token
        }
        return nil
    }

    private static func applePreview(title: String, artist: String) async -> Result? {
        guard let token = await appleWebToken() else { return nil }
        let term = "\(artist) \(title)"
        for storefront in ["us", "cn", "hk", "tw"] {
            var components = URLComponents(
                string: "https://amp-api.music.apple.com/v1/catalog/\(storefront)/search")!
            components.queryItems = [
                URLQueryItem(name: "term", value: term),
                URLQueryItem(name: "types", value: "music-videos"),
                URLQueryItem(name: "limit", value: "10"),
            ]
            guard let url = components.url,
                  let json = await jsonRequest(url, headers: [
                      "Authorization": "Bearer \(token)",
                      "Origin": "https://music.apple.com",
                      "Referer": "https://music.apple.com/",
                  ]),
                  let results = json["results"] as? [String: Any],
                  let videos = results["music-videos"] as? [String: Any],
                  let data = videos["data"] as? [[String: Any]]
            else { continue }
            for item in data {
                guard let attributes = item["attributes"] as? [String: Any],
                      let name = attributes["name"] as? String,
                      let artistName = attributes["artistName"] as? String,
                      matches(candidateTitle: name, candidateArtist: artistName,
                              title: title, artist: artist),
                      let previews = attributes["previews"] as? [[String: Any]],
                      let hls = previews.first?["hlsUrl"] as? String,
                      let url = URL(string: hls)
                else { continue }
                return Result(url: url, loopsPreview: true, syncOffset: 0)
            }
        }
        return nil
    }

    private static func textRequest(_ url: URL, headers: [String: String]) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (data, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200
        else { return nil }
        return String(data: data, encoding: .utf8)
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        allMatches(in: text, pattern: pattern).first
    }

    private static func allMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private static func decodeJWTPart(_ part: String) -> [String: Any]? {
        var base64 = part.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}

#endif
