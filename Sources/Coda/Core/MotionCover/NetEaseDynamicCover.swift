import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// NetEase Cloud Music's own dynamic cover (动态封面) and MV stream lookup via weapi.
///
/// Build 219 root causes fixed here:
/// 1. `WeAPI` modulus was a 276-hex corrupted value (canonical is 256 hex) — RSA failed server-side
///    and NetEase answered with empty bodies for every request.
/// 2. `cloudsearch/get/web` returned `code: 50000005`; switched to `cloudsearch/pc` with `search/get` fallback.
/// 3. Dynamic cover `songplay/dynamic-cover` returned 301 anonymously and requires `songId` (not `id`) plus
///    login cookie `MUSIC_U` when available. NetEase 301 / empty-body WAF blocks are NEVER cached as "no cover".
/// 4. WeAPI requests are serialized through a global gate (>= 0.85s spacing + back-off on empty bodies)
///    to avoid tripping NetEase WAF from concurrent page lookups.
extension MotionCoverFetcher {
    private enum NetEaseDynamicLookup {
        case video(tall: URL, square: URL?)
        case noVideo
    }

    func neteaseDynamicCover(_ track: Track) async throws -> MotionCoverMatcher.Outcome? {
        // `songplay/dynamic-cover` answers 301 without a logged-in MUSIC_U.
        // Check both direct credentials and the plugin `cookie` blob; absence
        // of login is an authorization boundary, not "this song has no
        // motion cover", so it returns nil (unavailable) and is never cached
        // as a negative.
        let hasLogin = await WeAPI.hasLogin()
        guard hasLogin else { return nil }
        let target = RecordingTarget(track: track)

        var songIDs: [Int] = []
        if track.provider == .netease, track.id > 0 {
            // Existing NetEase song id is a reliable identifier; still try it
            // first without a search round-trip.
            songIDs.append(track.id)
        } else {
            let search = try await neteaseSearchSongID(track, target: target)
            guard let found = search.id else { return search.available ? .unmatched : nil }
            songIDs.append(found)
        }
        for songID in songIDs {
            guard let lookup = try await neteaseDynamicCoverLookup(songID: songID) else {
                // 301/5xx / WAF / network failure: temporary or unauthorized.
                return nil
            }
            switch lookup {
            case .video(let tall, let square):
                let sq = (square != tall) ? square : nil
                return .video(albumID: "netease-\(songID)", tall: tall, square: sq)
            case .noVideo:
                continue
            }
        }
        return .noVideo
    }

    private func neteaseSearchSongID(_ track: Track, target: RecordingTarget) async throws -> (id: Int?, available: Bool) {
        let artist = track.artists.first?.name ?? ""
        let keyword = "\(track.name) \(artist)".trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty else { return (nil, true) }
        var available = false
        if let json = try await weapi("cloudsearch/pc", [
            "s": keyword, "type": "1", "offset": "0", "total": true, "limit": "8",
        ]) {
            available = true
            if let id = MVStreamCatalog.extractDynamicCoverSongID(
                json: json, title: track.name, artist: artist, album: track.album.name,
                duration: track.duration) {
                return (id, true)
            }
        }
        if let json = try await weapi("search/get", [
            "s": keyword, "type": "1", "offset": "0", "total": true, "limit": "8",
        ]) {
            available = true
            if let id = MVStreamCatalog.extractDynamicCoverSongID(
                json: json, title: track.name, artist: artist, album: track.album.name,
                duration: track.duration) {
                return (id, true)
            }
        }
        return (nil, available)
    }

    private func neteaseDynamicCoverLookup(songID: Int) async throws -> NetEaseDynamicLookup? {
        guard let json = try await weapi("songplay/dynamic-cover", ["songId": "\(songID)"]) else { return nil }
        let code = (json["code"] as? NSNumber)?.intValue ?? 0
        guard code == 200 else { return nil }
        let urls = MVStreamCatalog.extractDynamicCoverURLs(json: json)
        guard let tall = urls.tall ?? urls.square else { return .noVideo }
        return .video(tall: tall, square: urls.square)
    }

    private func weapi(_ path: String, _ payload: [String: Any]) async throws -> [String: Any]? {
        try await WeAPI.call(path, payload, session: session)
    }

    // MARK: - MV helpers (used by MV lookup and featured MV shelf)

    /// NetEase MV shelf from `personalized/mv` (weapi empty payload `{}`).
    func neteaseMVFeed() async -> [MVFeedItem] {
        guard let json = try? await WeAPI.call("personalized/mv", [:], session: session) else { return [] }
        let code = (json["code"] as? NSNumber)?.intValue ?? 200
        guard code == 200 else { return [] }
        return MVStreamCatalog.parseNetEasePersonalizedMV(root: json)
    }

    /// Resolves playable NetEase MV streams for a song (or a known NetEase MV id), with verified parsing.
    func neteaseMVCandidates(title: String, artist: String, duration: TimeInterval,
                             mvid: Int) async -> [MVStreamCandidate] {
        var ids: [Int] = mvid > 0 ? [mvid] : []
        if ids.isEmpty {
            let query = "\(artist) \(title)".trimmingCharacters(in: .whitespaces)
            for path in ["cloudsearch/pc", "search/get"] {
                guard let json = try? await WeAPI.call(path, [
                    "s": query, "type": "1004", "limit": "8", "offset": "0", "total": true,
                ], session: session) else { continue }
                let hits = MVStreamCatalog.parseNetEaseMVSearch(json: json, title: title,
                                                                artist: artist, duration: duration)
                if !hits.isEmpty {
                    for (id, _) in hits.prefix(2) where !ids.contains(id) { ids.append(id) }
                    break
                }
            }
        }
        var out: [MVStreamCandidate] = []
        for id in ids.prefix(2) {
            var idCandidates: [MVStreamCandidate] = []
            // Build 227 #3: 720P first (fastest to start, phone-card sharp, easy
            // hardware decode), then 1080/480/240 only as a fallback chain when
            // a higher rung is unavailable. Each rung costs one 0.85s WeAPIGate
            // slot, so stop at the FIRST rung that returns a playable URL instead
            // of always paying for two rungs before starting playback.
            for rung in ["720", "1080", "480", "240"] {
                if let json = try? await WeAPI.call("song/enhance/play/mv/url", [
                    "id": id, "r": rung,
                ], session: session), (json["code"] as? NSNumber)?.intValue == 200,
                   let data = json["data"] as? [String: Any],
                   let urlString = data["url"] as? String, !urlString.isEmpty,
                   let url = MVStreamCatalog.httpURL(urlString) {
                    let r = (data["r"] as? NSNumber)?.intValue ?? Int(rung) ?? 0
                    idCandidates.append(MVStreamCandidate(
                        url: url, isHLS: url.absoluteString.lowercased().contains(".m3u8"),
                        source: "netease", qualityLabel: r > 0 ? "\(r)P" : "\(rung)P",
                        hasAudio: true, isPreview: false,
                        referer: "https://music.163.com/",
                        expiresAt: Date().addingTimeInterval(3_300).timeIntervalSince1970))
                    if !idCandidates.isEmpty { break }
                }
            }
            if idCandidates.isEmpty,
               let detail = try? await WeAPI.call("mv/detail", ["id": id], session: session) {
                idCandidates.append(contentsOf: MVStreamCatalog.parseNetEaseDetailCandidates(json: detail).map { c in
                    MVStreamCandidate(url: c.url, isHLS: c.isHLS, source: c.source, qualityLabel: c.qualityLabel,
                                      hasAudio: c.hasAudio, isPreview: c.isPreview, referer: "https://music.163.com/",
                                      expiresAt: c.expiresAt)
                })
            }
            if !idCandidates.isEmpty {
                out.append(contentsOf: idCandidates)
                break
            }
        }
        return MVStreamCatalog.deduplicated(out)
    }
}

/// Rate gate for NetEase weapi: serializes start slots with spacing and lets WAF back-offs push
/// subsequent requests out instead of hammering NetEase when risk control kicks in.
private actor WeAPIGate {
    static let shared = WeAPIGate()
    private var nextSlot: TimeInterval = 0

    func acquire(minSpacing: TimeInterval = 0.85) async {
        let now = ProcessInfo.processInfo.systemUptime
        let slot = max(now, nextSlot)
        nextSlot = slot + minSpacing
        let wait = slot - now
        if wait > 0.02 {
            try? await Task.sleep(nanoseconds: UInt64(min(wait, 8) * 1_000_000_000))
        }
    }

    func backOff(_ seconds: TimeInterval) {
        let now = ProcessInfo.processInfo.systemUptime
        nextSlot = max(nextSlot, now + seconds)
    }
}

/// NetEase weapi: double AES-CBC with a random secret, secret RSA-encrypted (raw, reversed)
/// under NetEase's public modulus — same scheme as `PluginCrypto` and CloudMusicApi.
enum WeAPI {
    static let canonicalModulus = "e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c938701114af6c9d05c4f7f0c3685b7a46bee255932575cce10b424d813cfe4875d3e82047b97ddef52741d546b8e289dc6935b3ece0462db0a22b8e7"

    static let chromeUserAgent = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 "
        + "(KHTML, like Gecko) Chrome/122.0.0.0 Safari/537.36"

    static let sharedSession: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 12
        configuration.timeoutIntervalForResource = 20
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        return URLSession(configuration: configuration)
    }()

    private static let cookieLock = NSLock()
    nonisolated(unsafe) private static var cookieCache: (cookie: String, csrf: String, at: Date)?

    static func call(_ path: String, _ payload: [String: Any],
                     session: URLSession? = nil) async throws -> [String: Any]? {
        let client = session ?? sharedSession
        let trimmed = path.hasPrefix("/") ? String(path.dropFirst()) : path
        for attempt in 0..<3 {
            try Task.checkCancellation()
            await WeAPIGate.shared.acquire(minSpacing: 0.85)
            let cookie = await cookieInfo()
            var body = payload
            body["csrf_token"] = cookie.csrf
            guard let serialized = try? JSONSerialization.data(withJSONObject: body) else { return nil }
            let text = String(decoding: serialized, as: UTF8.self)
            let secret = String(PluginCrypto.randomBytes(16).map {
                Character(UnicodeScalar(97 + $0 % 26))
            })
            func aes(_ value: String, key: String) throws -> String {
                var options = PluginCrypto.CipherOptions()
                options.key = Data(key.utf8)
                options.iv = Data("0102030405060708".utf8)
                return try PluginCrypto.cipher(Data(value.utf8), options).base64EncodedString()
            }
            guard let firstAES = try? aes(text, key: "0CoJUm6Qyw8W8jud"),
                  let params = try? aes(firstAES, key: secret),
                  let rsaData = try? PluginCrypto.rsa(
                      Data(String(secret.reversed()).utf8),
                      publicKey: canonicalModulus, padding: "none") else { return nil }
            let encSecKey = rsaData.map { String(format: "%02x", $0) }.joined()
            var form = URLComponents()
            form.queryItems = [URLQueryItem(name: "params", value: params),
                               URLQueryItem(name: "encSecKey", value: encSecKey)]
            guard let formBody = form.percentEncodedQuery.map({ Data($0.utf8) }) else { return nil }

            var urlComponents = URLComponents(string: "https://music.163.com/weapi/" + trimmed)
            var query = urlComponents?.queryItems ?? []
            query.append(URLQueryItem(name: "csrf_token", value: cookie.csrf))
            urlComponents?.queryItems = query
            guard let url = urlComponents?.url else { return nil }

            var request = URLRequest(url: url, timeoutInterval: 12)
            request.httpMethod = "POST"
            request.httpBody = formBody
            request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
            request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
            request.setValue("https://music.163.com", forHTTPHeaderField: "Origin")
            request.setValue(chromeUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue(cookie.cookie, forHTTPHeaderField: "Cookie")

            let data: Data
            let response: URLResponse
            do {
                (data, response) = try await client.data(for: request)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64(1_200_000_000 * (attempt + 1)))
                    continue
                }
                throw error
            }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  !data.isEmpty,
                  let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  json["code"] != nil else {
                // Empty 200 body or HTML WAF challenge = temporary risk control, never a "no result".
                await WeAPIGate.shared.backOff(Double(attempt + 1) * 2.0)
                if attempt < 2 {
                    try? await Task.sleep(nanoseconds: UInt64((1_500_000_000 + Int64(attempt) * 1_500_000_000)))
                    continue
                }
                return nil
            }
            return json
        }
        return nil
    }

    /// Whether a NetEase login cookie (MUSIC_U) is available, accepting both
    /// a direct credential key and the plugin's single `cookie` blob.
    static func hasLogin() async -> Bool {
        let info = await cookieInfo()
        return info.cookie.contains("MUSIC_U=")
    }

    private static func cookieInfo() async -> (cookie: String, csrf: String) {
        cookieLock.lock()
        if let cached = cookieCache, Date().timeIntervalSince(cached.at) < 60 {
            cookieLock.unlock()
            return (cached.cookie, cached.csrf)
        }
        cookieLock.unlock()

        let nmtid: String = {
            let key = "netease.weapi.nmtid"
            if let saved = UserDefaults.standard.string(forKey: key), saved.count == 32 { return saved }
            let generated = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
            UserDefaults.standard.set(generated, forKey: key)
            return generated
        }()
        var credentials = await MainActor.run { () -> [String: String] in
            MusicAccountManager.shared.accounts.first(where: { $0.provider == .netease })?.credentials ?? [:]
        }
        // Plugin cookie strings sometimes arrive under a single `cookie` blob.
        if let rawCookie = credentials["cookie"], credentials["MUSIC_U"] == nil {
            for pair in rawCookie.split(separator: ";") {
                let parts = pair.split(separator: "=", maxSplits: 1)
                if parts.count == 2 {
                    credentials[String(parts[0]).trimmingCharacters(in: .whitespaces)] =
                        String(parts[1]).trimmingCharacters(in: .whitespaces)
                }
            }
        }
        let csrf = credentials["__csrf"] ?? ""
        var parts = ["NMTID=\(nmtid)", "appver=9.0.0", "os=pc", "__csrf=\(csrf)"]
        if let musicU = credentials["MUSIC_U"], !musicU.isEmpty { parts.append("MUSIC_U=\(musicU)") }
        if let musicA = credentials["MUSIC_A"], !musicA.isEmpty { parts.append("MUSIC_A=\(musicA)") }
        let cookie = parts.joined(separator: "; ") + ";"
        cookieLock.lock()
        cookieCache = (cookie, csrf, Date())
        cookieLock.unlock()
        return (cookie, csrf)
    }
}
