import Foundation
#if canImport(FoundationNetworking)
import FoundationNetworking
#endif

/// Shared, concurrency-safe Apple Music catalog web token + `amp-api` client.
///
/// Rate-limit discipline (the AM plugin was getting 429s while the host
/// fired its own amp-api lookups in bursts): every host amp-api request
/// goes through this one gate — strictly serial, at least 350ms apart,
/// identical requests single-flighted, successes cached 10 minutes,
/// misses 2 minutes, and a 429 (or Retry-After) puts the whole client
/// into exponential cooldown (30s doubling to 120s) during which calls
/// return nil immediately instead of piling onto Apple's limit.
///
/// Why this exists: MV preview lookup and dynamic-cover (`editorialVideo`) lookup
/// both hit `amp-api.music.apple.com` with the public `WebPlayKid` bearer token
/// published in `music.apple.com`'s JS bundle. Previously only MV preview lookup
/// had a token fetcher, and it read only one script name; sharing one client here
/// means one cached token, single-flight refresh on 401, and consistent headers.
actor AppleCatalogClient {
    static let shared = AppleCatalogClient()

    private var cachedToken: (value: String, expiresAt: Date)?
    private var refreshTask: Task<String?, Never>?
    // Serial gate + cache + cooldown (see header).
    private var gateBusy = false
    private var gateWaiters: [CheckedContinuation<Void, Never>] = []
    private var lastRequestAt: Date?
    private var cooldownUntil: Date?
    private var cooldownStep = 0
    private var responseCache: [String: (json: [String: Any]?, expiresAt: Date)] = [:]
    private var inflight: [String: Task<[String: Any]?, Never>] = [:]
    private static let minInterval: TimeInterval = 0.35
    private static let hitLifetime: TimeInterval = 600
    private static let missLifetime: TimeInterval = 120
    private let session: URLSession

    static let userAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) "
        + "AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.0 Safari/605.1.15"

    init(session: URLSession? = nil) {
        if let session {
            self.session = session
        } else {
            let config = URLSessionConfiguration.default
            config.timeoutIntervalForRequest = 10
            config.timeoutIntervalForResource = 20
            self.session = URLSession(configuration: config)
        }
    }

    func token(forceRefresh: Bool = false) async -> String? {
        if !forceRefresh, let cachedToken, cachedToken.expiresAt.timeIntervalSinceNow > 600 {
            return cachedToken.value
        }
        if let refreshTask { return await refreshTask.value }
        let task = Task { await self.fetchToken() }
        refreshTask = task
        let result = await task.value
        refreshTask = nil
        return result
    }

    /// GET an `amp-api` path (e.g. `/v1/catalog/us/search`), returning JSON dictionary.
    /// Serialized, spaced, cached and cooldown-aware; nil on any failure.
    func get(path: String, query: [URLQueryItem]) async -> [String: Any]? {
        let key = path + "?" + query.map { "\($0.name)=\($0.value ?? "")" }.joined(separator: "&")
        if let cached = responseCache[key], cached.expiresAt > Date() {
            return cached.json
        }
        if let existing = inflight[key] { return await existing.value }
        if let cooldownUntil, cooldownUntil > Date() { return nil }
        let task = Task { await self.performGet(path: path, query: query, key: key) }
        inflight[key] = task
        let result = await task.value
        inflight[key] = nil
        return result
    }

    /// True while a 429 cooldown is running; callers with optional work
    /// (prefetch, multi-region fan-out) should skip entirely.
    var isCoolingDown: Bool {
        if let cooldownUntil { return cooldownUntil > Date() }
        return false
    }

    private func performGet(path: String, query: [URLQueryItem], key: String) async -> [String: Any]? {
        // Join the serial queue: one amp-api request in flight, ever.
        await acquireGate()
        defer { releaseGate() }
        if let cached = responseCache[key], cached.expiresAt > Date() {
            return cached.json
        }
        if let cooldownUntil, cooldownUntil > Date() { return nil }
        if let lastRequestAt {
            let wait = Self.minInterval - Date().timeIntervalSince(lastRequestAt)
            if wait > 0 { try? await Task.sleep(for: .seconds(wait)) }
        }
        lastRequestAt = Date()
        guard let token = await token() else {
            responseCache[key] = (nil, Date().addingTimeInterval(Self.missLifetime))
            return nil
        }
        let json = await sendGet(path: path, query: query, bearer: token, allowRefresh: true)
        responseCache[key] = (json, Date().addingTimeInterval(
            json == nil ? Self.missLifetime : Self.hitLifetime))
        if responseCache.count > 256 {
            responseCache = responseCache.filter { $0.value.expiresAt > Date() }
        }
        return json
    }

    private func acquireGate() async {
        if !gateBusy { gateBusy = true; return }
        await withCheckedContinuation { gateWaiters.append($0) }
    }

    private func releaseGate() {
        if gateWaiters.isEmpty { gateBusy = false }
        else { gateWaiters.removeFirst().resume() }
    }

    private func noteRateLimited(retryAfter: TimeInterval?) {
        cooldownStep = min(cooldownStep + 1, 3)
        let backoff = retryAfter ?? min(30 * pow(2, Double(cooldownStep - 1)), 120)
        cooldownUntil = Date().addingTimeInterval(max(backoff, 5))
        RunLog.warning(.playback, "Apple amp-api 限流，宿主冷却 \(Int(max(backoff, 5)))s")
    }

    private func sendGet(path: String, query: [URLQueryItem], bearer: String,
                         allowRefresh: Bool) async -> [String: Any]? {
        guard var components = URLComponents(string: "https://amp-api.music.apple.com" + path) else { return nil }
        components.queryItems = query.isEmpty ? nil : query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.httpMethod = "GET"
        request.setValue("Bearer \(bearer)", forHTTPHeaderField: "Authorization")
        request.setValue("https://music.apple.com", forHTTPHeaderField: "Origin")
        request.setValue("https://music.apple.com/", forHTTPHeaderField: "Referer")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        do {
            let (data, response) = try await session.data(for: request)
            guard let http = response as? HTTPURLResponse else { return nil }
            if http.statusCode == 429 {
                let retry = (http.value(forHTTPHeaderField: "Retry-After")).flatMap(TimeInterval.init)
                noteRateLimited(retryAfter: retry)
                return nil
            }
            if http.statusCode == 401, allowRefresh {
                guard let fresh = await token(forceRefresh: true), fresh != bearer else { return nil }
                return await sendGet(path: path, query: query, bearer: fresh, allowRefresh: false)
            }
            guard http.statusCode == 200, !data.isEmpty else { return nil }
            cooldownStep = 0
            return try JSONSerialization.jsonObject(with: data) as? [String: Any]
        } catch {
            return nil
        }
    }

    private func fetchToken() async -> String? {
        let headers = ["User-Agent": Self.userAgent,
                       "Accept": "text/html,application/xhtml+xml",
                       "Accept-Language": "en-US,en;q=0.9"]
        for pageURLString in ["https://music.apple.com/us/browse", "https://music.apple.com/us",
                              "https://music.apple.com/cn"] {
            guard let pageURL = URL(string: pageURLString),
                  let html = await textRequest(pageURL, headers: headers) else { continue }
            let allScripts = regexMatches(in: html, pattern: "/assets/[A-Za-z0-9_.~-]+\\.js")
            var seen = Set<String>()
            var scripts = allScripts.filter { $0.contains("index") }
            scripts.append(contentsOf: allScripts)
            var tried = 0
            for path in scripts where !path.contains("chunk") || scripts.count <= 2 {
                if seen.contains(path) { continue }
                seen.insert(path)
                tried += 1
                if tried > 4 { break }
                guard let scriptURL = URL(string: "https://music.apple.com" + path),
                      let script = await textRequest(scriptURL, headers: [
                          "User-Agent": Self.userAgent,
                          "Referer": "https://music.apple.com/",
                      ]) else { continue }
                if let found = firstWebPlayToken(in: script) {
                    return found
                }
            }
        }
        return nil
    }

    private func firstWebPlayToken(in script: String) -> String? {
        for token in regexMatches(in: script, pattern: "eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+") {
            let parts = token.split(separator: ".")
            guard parts.count == 3,
                  let header = decodeJWTPart(String(parts[0])),
                  header["kid"] as? String == "WebPlayKid" else { continue }
            var expiry = Date().addingTimeInterval(3600)
            if let payload = decodeJWTPart(String(parts[1])), let exp = number(payload["exp"]) {
                let expDate = Date(timeIntervalSince1970: exp - 3600)
                expiry = expDate.timeIntervalSinceNow > 900 ? expDate : Date().addingTimeInterval(1800)
            }
            cachedToken = (token, expiry)
            return token
        }
        return nil
    }

    private func textRequest(_ url: URL, headers: [String: String]) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 10)
        for (key, value) in headers { request.setValue(value, forHTTPHeaderField: key) }
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200,
              let text = String(data: data, encoding: .utf8) else { return nil }
        return text
    }

    private func number(_ any: Any?) -> TimeInterval? {
        if let n = any as? NSNumber { return n.doubleValue }
        if let s = any as? String { return TimeInterval(s) }
        return nil
    }

    private func regexMatches(in text: String, pattern: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return [] }
        let range = NSRange(text.startIndex..., in: text)
        return regex.matches(in: text, range: range).compactMap {
            Range($0.range, in: text).map { String(text[$0]) }
        }
    }

    private func decodeJWTPart(_ part: String) -> [String: Any]? {
        var base64 = part.replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        while base64.count % 4 != 0 { base64 += "=" }
        guard let data = Data(base64Encoded: base64) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
