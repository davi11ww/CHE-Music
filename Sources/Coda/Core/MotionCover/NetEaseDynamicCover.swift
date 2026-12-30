import Foundation

/// NetEase Cloud Music's own dynamic cover （动态封面）, as a supplement to
/// Apple Music motion artwork: much of the Chinese catalog has a NetEase
/// dynamic cover and no Apple editorial video. Best-effort — the weapi
/// endpoints are unofficial and may answer empty off-region or under
/// risk control, in which case the caller keeps the still cover.
extension MotionCoverFetcher {
    func neteaseDynamicCover(_ track: Track) async throws -> MotionCoverMatcher.Outcome? {
        var songIDs: [Int] = []
        // A NetEase track already carries its NetEase song id.
        if track.provider == .netease, track.id > 0 { songIDs.append(track.id) }
        if let found = try? await neteaseSearchSongID(track), !songIDs.contains(found) {
            songIDs.append(found)
        }
        for songID in songIDs {
            guard let video = try? await neteaseDynamicCoverVideo(songID: songID) else { continue }
            return .video(albumID: "netease-\(songID)", tall: video, square: nil)
        }
        return nil
    }

    /// Finds the NetEase song for this track by title + artist, accepting
    /// name variants （繁简 is folded by `RecordingMatcher.normalized`,
    /// edition/featuring suffixes by containment).
    private func neteaseSearchSongID(_ track: Track) async throws -> Int? {
        let artist = track.artists.first?.name ?? ""
        let keyword = "\(track.name) \(artist)".trimmingCharacters(in: .whitespaces)
        guard !keyword.isEmpty,
              let json = try await weapi("cloudsearch/get/web", [
                  "s": keyword, "type": 1, "offset": 0, "total": true, "limit": 8,
              ]),
              let songs = (json["result"] as? [String: Any])?["songs"] as? [[String: Any]]
        else { return nil }
        let wantedTitle = RecordingMatcher.normalized(track.name)
        let wantedArtist = RecordingMatcher.normalized(artist)
        let wantedAlbum = RecordingMatcher.normalized(track.album.name)
        for song in songs {
            guard let id = (song["id"] as? NSNumber)?.intValue,
                  let name = song["name"] as? String else { continue }
            let title = RecordingMatcher.normalized(name)
            guard title == wantedTitle || title.contains(wantedTitle) || wantedTitle.contains(title)
            else { continue }
            let artists = (song["ar"] as? [[String: Any]] ?? [])
                .compactMap { $0["name"] as? String }
                .map(RecordingMatcher.normalized)
            let album = RecordingMatcher.normalized(
                (song["al"] as? [String: Any])?["name"] as? String ?? "")
            if artists.contains(wantedArtist) || (!wantedAlbum.isEmpty && album == wantedAlbum) {
                return id
            }
        }
        return nil
    }

    private func neteaseDynamicCoverVideo(songID: Int) async throws -> URL? {
        // Public implementations disagree on path/parameter names;
        // try the matrix, first hit wins.
        let attempts: [(String, [String: Any])] = [
            ("songplay/dynamic-cover", ["songId": "\(songID)"]),
            ("songplay/dynamic-cover", ["id": "\(songID)"]),
            ("song/dynamic/cover", ["songId": "\(songID)", "id": "\(songID)"]),
            ("songplay/dynamic-cover", ["songId": "\(songID)", "id": "\(songID)"]),
        ]
        for (path, payload) in attempts {
            if let json = try? await weapi(path, payload),
               let url = Self.dynamicCoverURL(in: json) { return url }
        }
        return nil
    }

    private static func dynamicCoverURL(in json: [String: Any]) -> URL? {
        // The response shape is undocumented and has moved before; take
        // the first https mp4 anywhere in it, preferring cover/video keys.
        var candidates: [(score: Int, url: URL)] = []
        func walk(_ value: Any, key: String) {
            switch value {
            case let text as String:
                guard text.hasPrefix("https://"),
                      text.lowercased().contains(".mp4") || text.lowercased().contains(".m3u8"),
                      let url = URL(string: text) else { return }
                let lower = key.lowercased()
                let score = (lower.contains("cover") ? 2 : 0)
                    + (lower.contains("video") || lower.contains("url") ? 1 : 0)
                candidates.append((score, url))
            case let dict as [String: Any]:
                for (childKey, child) in dict { walk(child, key: childKey) }
            case let array as [Any]:
                for child in array { walk(child, key: key) }
            default:
                break
            }
        }
        walk(json, key: "")
        return candidates.max { $0.score < $1.score }?.url
    }

    private func weapi(_ path: String, _ payload: [String: Any]) async throws -> [String: Any]? {
        try await WeAPI.call(path, payload, session: session)
    }
}

/// NetEase weapi: double AES-CBC with a random secret, the secret
/// RSA-encrypted (raw, reversed) under NetEase's public modulus — the
/// same scheme the NetEase plugin uses through `PluginCrypto`.
/// Shared by the dynamic-cover and MV lookups.
enum WeAPI {
    static func call(_ path: String, _ payload: [String: Any],
                     session: URLSession = .shared) async throws -> [String: Any]? {
        var body = payload
        body["csrf_token"] = ""
        let text = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        let secret = String(PluginCrypto.randomBytes(16).map {
            Character(UnicodeScalar(97 + $0 % 26))
        })
        func aes(_ value: String, key: String) throws -> String {
            var options = PluginCrypto.CipherOptions()
            options.key = Data(key.utf8)
            options.iv = Data("0102030405060708".utf8)
            return try PluginCrypto.cipher(Data(value.utf8), options).base64EncodedString()
        }
        let params = try aes(aes(text, key: "0CoJUm6Qyw8W8jud"), key: secret)
        let modulus = "e0b509f6259df8642dbc35662901477df22677ec152b5ff68ace615bb7b725152b3ab17a876aea8a5aa76d2e417629ec4ee341f56135fccf695280104e0312ecbda92557c938701114af6a50234131c685437d02223b969930a323da9428123af1a05f02a86757b76d8095508f746a9d48a9ad533a8e19f104152a58b61e292b9b5a1b0f3a81a7c34aab"
        let encSecKey = try PluginCrypto.rsa(
            Data(String(secret.reversed()).utf8), publicKey: modulus, padding: "none"
        ).map { String(format: "%02x", $0) }.joined()

        var request = URLRequest(url: URL(string: "https://music.163.com/weapi/\(path)?csrf_token=")!)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("https://music.163.com/", forHTTPHeaderField: "Referer")
        request.setValue("appver=9.0.0; os=ios; osver=17.0; channel=distribution; __csrf=",
                         forHTTPHeaderField: "Cookie")
        var form = URLComponents()
        form.queryItems = [URLQueryItem(name: "params", value: params),
                           URLQueryItem(name: "encSecKey", value: encSecKey)]
        request.httpBody = form.percentEncodedQuery.map { Data($0.utf8) }

        let (data, response) = try await session.data(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200, !data.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return nil }
        return json
    }
}
