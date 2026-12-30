// QuotaMeter iOS — Muse subscription fetch client.
// Protocol ported 1:1 from the macOS app (dev75): same endpoints,
// headers, discovery walk and stale-action self-heal (404 and 409
// flavours). Only the shell changed: async/await instead of
// callbacks, cookie supplied by the caller (harvested from the
// account's WKWebsiteDataStore), no healer modes.
import Foundation
import WebKit

struct ClaudeUsage {
    var percentUsed: Double
    var resetsAt: Date?
    var topupText: String?
    var topupUsedPct: Double?
    var topupLeftShort: String?
    var poolLeftTokens: Double?
    var poolTotalTokens: Double?
    var identityName: String?
    var identityEmail: String?
    var remaining: Double { max(0, 100 - percentUsed) }
}

func fmtTokens(_ n: Int) -> String {
    if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1e9) }
    if n >= 1_000_000 { return String(format: "%.0fM", Double(n) / 1e6) }
    if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1e3) }
    return "\(n)"
}

enum ClaudeOutcome {
    case ok(ClaudeUsage)
    case noCookie
    case signedOut
    case failed(String)
}

let kOrigin = "https://muse.ai"
let kUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
let kSafariUA = "Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Mobile/15E148 Safari/604.1"
// Desktop Safari UA for the web WINDOW (v0.7.1): with the iPhone
// UA the auth pages stack their hero mascot video full-screen
// above the login form; the desktop UA gets the side-by-side
// layout where the form stays visible (macOS dev40's lesson).
let kDesktopSafariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/18.0 Safari/605.1.15"

// MARK: - regex / value helpers (same semantics as the macOS app)

func regexFirst(_ pattern: String, in text: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let m = re.firstMatch(in: text, range: range) else { return nil }
    var out: [String] = []
    for i in 0..<m.numberOfRanges {
        if let r = Range(m.range(at: i), in: text) { out.append(String(text[r])) } else { out.append("") }
    }
    return out
}

func regexAll(_ pattern: String, in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return re.matches(in: text, range: range).map { m in
        Range(m.range, in: text).map { String(text[$0]) } ?? ""
    }
}

func numVal(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let s = v as? String { return Double(s) }
    return nil
}

// MARK: - redirect recorder (verbatim from macOS)

final class RedirectRecorder: NSObject, URLSessionTaskDelegate {
    var locations: [String] = []
    func reset() { locations = [] }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let u = request.url?.absoluteString { locations.append(u) }
        completionHandler(request)
    }
}

// MARK: - client

final class ClaudeClient {
    private let recorder = RedirectRecorder()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg, delegate: recorder, delegateQueue: nil)
    }()
    private let actionKey = "qm_action_id"

    /// Harvest the muse.ai cookie string from an account's web store.
    /// Store creation is main-thread bound (macOS dev73 lesson).
    ///
    /// v0.4.3: a for-identifier store reads EMPTY until a web view
    /// has used it in this process (macOS dev48; on iOS the device
    /// evidence was decisive — the roster and the on-disk stores
    /// survived every update, yet not one cookie mirror was ever
    /// written, i.e. every cold harvest came back empty). Attach a
    /// throwaway web view and give WebKit a beat to load the store
    /// before reading its cookies.
    @MainActor
    static func harvestCookie(storeID: UUID) async -> String {
        await harvestCookieDetailed(storeID: storeID).cookie
    }

    /// Same harvest, also returning the cookie NAMES found (never
    /// values — dev50 discipline) for the on-device debug log.
    @MainActor
    static func harvestCookieDetailed(storeID: UUID) async -> (cookie: String, names: [String]) {
        let store = WKWebsiteDataStore(forIdentifier: storeID)
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = store
        let warmer = WKWebView(frame: .zero, configuration: cfg)
        warmer.load(URLRequest(url: URL(string: "about:blank")!))
        try? await Task.sleep(nanoseconds: 600_000_000)
        let cookies: [HTTPCookie] = await withCheckedContinuation { cont in
            store.httpCookieStore.getAllCookies { cont.resume(returning: $0) }
        }
        warmer.stopLoading()
        let mine = cookies.filter { $0.domain.hasSuffix("muse.ai") }
        return (mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; "),
                mine.map { $0.name }.sorted())
    }

    /// Re-seed an account's data store from its mirrored cookie
    /// string. If an install/update replaced the app container, the
    /// WebKit store comes back empty even though the mirror (kept
    /// in the App Group backup) still holds a valid session —
    /// writing the cookies back makes the web window open logged
    /// in again without a fresh Muse login.
    @MainActor
    static func seedStoreFromMirror(storeID: UUID, mirror: String) async {
        let cookieStore = WKWebsiteDataStore(forIdentifier: storeID).httpCookieStore
        for pair in mirror.split(separator: ";") {
            let p = pair.trimmingCharacters(in: .whitespaces)
            guard let eq = p.firstIndex(of: "=") else { continue }
            let name = String(p[..<eq])
            let value = String(p[p.index(after: eq)...])
            guard !name.isEmpty, !value.isEmpty else { continue }
            if let cookie = HTTPCookie(properties: [
                .domain: "muse.ai", .path: "/", .name: name, .value: value, .secure: true,
            ]) {
                await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                    cookieStore.setCookie(cookie) { cont.resume() }
                }
            }
        }
    }

    private func request(url: String, method: String, headers: [String: String], body: Data?) async -> (Int, String) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        do {
            let (data, resp) = try await session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            return (status, String(data: data, encoding: .utf8) ?? "")
        } catch {
            return (0, "")
        }
    }

    private func signedOut(status: Int) -> Bool {
        if status == 401 || status == 403 { return true }
        return recorder.locations.contains { $0.hasPrefix("https://auth.muse.ai/") }
    }

    private func chunkPaths(_ text: String) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for m in regexAll("static/(?:immutable/)?chunks/[\\w~.-]+\\.js", in: text) {
            let p = "/_next/" + m
            if seen.insert(p).inserted { out.append(p) }
        }
        return out
    }

    private func fetchChunks(_ paths: [String]) async -> [String] {
        var results = [String](repeating: "", count: paths.count)
        await withTaskGroup(of: (Int, String).self) { group in
            for (i, p) in paths.enumerated() {
                group.addTask {
                    let (status, text) = await self.request(url: kOrigin + p, method: "GET",
                        headers: ["Accept": "*/*", "User-Agent": kUA], body: nil)
                    return (i, status == 200 ? text : "")
                }
            }
            for await (i, text) in group { results[i] = text }
        }
        return results
    }

    /// Returns nil = signed out, "" = discovery failed, else the id.
    private func discover(cookie: String) async -> String? {
        recorder.reset()
        let (status, pageText) = await request(url: kOrigin + "/", method: "GET",
            headers: ["Cookie": cookie, "Accept": "text/html", "User-Agent": kUA], body: nil)
        if signedOut(status: status) { return nil }
        guard status == 200 else { return "" }
        let paths = Array(chunkPaths(pageText).prefix(96))
        if paths.isEmpty {
            QMLog.add("discover: no chunk paths in shell (\(pageText.count)B)")
            QMLog.flush()
        }
        return await discoverInChunks(paths: paths, shellPaths: paths, index: 0, accumulated: "", cookie: cookie)
    }

    private func discoverInChunks(paths: [String], shellPaths: [String], index: Int, accumulated: String, cookie: String) async -> String? {
        if accumulated.count > 8 * 1024 * 1024 { return "" }
        if index >= paths.count {
            // v0.10.8 (= Mac dev110): settings module not located -
            // still scan every shell chunk before giving up.
            QMLog.add("discover: settings module not found in \(paths.count) chunks, scanning shell chunks")
            QMLog.flush()
            return await findActionID(paths: shellPaths, index: 0)
        }
        let batch = Array(paths[index..<min(index + 8, paths.count)])
        let texts = await fetchChunks(batch)
        let text = accumulated + "\n" + texts.joined(separator: "\n")
        if let module = regexFirst("\\.A\\((\\d+)\\)\\.then\\(\\(\\{[^}]*Settings", in: text)?[1],
           let loader = regexFirst("[,{\\[]\(module),\\w+=>\\{\\w+\\.v\\(\\w+=>Promise\\.all\\(\\[([^\\]]*)", in: text)?[1] {
            let settingsPaths = Array(chunkPaths(loader).prefix(32))
            // v0.10.8 (2026-12-23 redeploy): the action id stopped
            // being findable inside the settings chunks alone, so
            // search settings chunks first, then every shell chunk.
            var seen = Set(settingsPaths)
            let all = settingsPaths + shellPaths.filter { seen.insert($0).inserted }
            return await findActionID(paths: all, index: 0)
        }
        return await discoverInChunks(paths: paths, shellPaths: shellPaths, index: index + 8, accumulated: text, cookie: cookie)
    }

    private func findActionID(paths: [String], index: Int, nameHits: Int = 0, bytes: Int = 0) async -> String? {
        if index >= paths.count {
            QMLog.add("discover: action id not found chunks=\(paths.count) bytes=\(bytes) nameHits=\(nameHits)")
            QMLog.flush()
            return ""
        }
        let batch = Array(paths[index..<min(index + 8, paths.count)])
        let texts = await fetchChunks(batch)
        var hits = nameHits, total = bytes
        for body in texts {
            total += body.count
            hits += body.components(separatedBy: "fetchSubscriptionAction").count - 1
            if let id = regexFirst("\"([0-9a-f]{40,}),[^\"]{0,200}\"fetchSubscriptionAction\"", in: body)?[1] {
                return id
            }
            if let id = regexFirst("\"([0-9a-f]{40,})\"[^;]{0,200}?fetchSubscriptionAction", in: body)?[1] {
                return id
            }
            // v0.10.8 looser fallbacks (Mac dev110): shorter id,
            // wider span, name-before-id emit order.
            if let id = regexFirst("\"([0-9a-f]{20,})\"[^;]{0,400}?fetchSubscriptionAction", in: body)?[1] {
                QMLog.add("discover: action id via loose pattern")
                QMLog.flush()
                return id
            }
            if let id = regexFirst("fetchSubscriptionAction[^;]{0,400}?\"([0-9a-f]{20,})\"", in: body)?[1] {
                QMLog.add("discover: action id via reversed pattern")
                QMLog.flush()
                return id
            }
        }
        return await findActionID(paths: paths, index: index + 8, nameHits: hits, bytes: total)
    }

    private func post(actionID: String, cookie: String) async -> (Int, String) {
        recorder.reset()
        let body = "[{\"includeAgreement\":true}]".data(using: .utf8)
        return await request(url: kOrigin + "/", method: "POST", headers: [
            "Cookie": cookie,
            "Content-Type": "application/json",
            "Accept": "text/x-component",
            "Next-Action": actionID,
            "Origin": kOrigin,
            "Sec-Fetch-Site": "same-origin",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Dest": "empty",
            "User-Agent": kUA,
        ], body: body)
    }

    private func isStale(status: Int, body: String) -> Bool {
        if status == 404 && body.lowercased().contains("server action not found") { return true }
        // Since the 2026-11-25 redeploy a stale id answers 409 with
        // "Server Action unavailable." — same remedy: rediscover.
        if status == 409 && body.contains("Server Action unavailable") { return true }
        return false
    }

    func fetchUsage(cookie: String) async -> ClaudeOutcome {
        if cookie.isEmpty { return .noCookie }
        if let cached = UserDefaults.standard.string(forKey: actionKey), !cached.isEmpty {
            let (status, body) = await post(actionID: cached, cookie: cookie)
            if isStale(status: status, body: body) {
                UserDefaults.standard.removeObject(forKey: actionKey)
                return await discoverAndPost(cookie: cookie)
            }
            if signedOut(status: status) { return .signedOut }
            guard status == 200 else { return .failed("HTTP \(status)") }
            if let u = parse(body) { return .ok(u) }
            return .failed("无法解析订阅数据")
        }
        return await discoverAndPost(cookie: cookie)
    }

    private func discoverAndPost(cookie: String) async -> ClaudeOutcome {
        guard let id = await discover(cookie: cookie) else { return .signedOut }
        if id.isEmpty { return .failed("接口发现失败") }
        UserDefaults.standard.set(id, forKey: actionKey)
        let (status, body) = await post(actionID: id, cookie: cookie)
        if signedOut(status: status) { return .signedOut }
        if isStale(status: status, body: body) { return .failed("订阅接口已变更") }
        guard status == 200 else { return .failed("HTTP \(status)") }
        if let u = parse(body) { return .ok(u) }
        return .failed("无法解析订阅数据")
    }

    private func tokensLeft(_ label: String?) -> String? {
        guard let label = label else { return nil }
        return regexFirst("\\(([^()]+ tokens left)\\)", in: label)?[1]
    }

    private func parse(_ body: String) -> ClaudeUsage? {
        for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let jsonText = regexFirst("^[0-9a-f]+:(\\{.*\\})\\s*$", in: String(line))?[1],
                  let data = jsonText.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (row["success"] as? NSNumber)?.boolValue == true,
                  let sub = row["subscription"] as? [String: Any],
                  let usageDict = sub["usage"] as? [String: Any],
                  let pct = numVal(usageDict["percentUsed"]) else { continue }
            var u = ClaudeUsage(percentUsed: min(100, max(0, pct)))
            // Identity for auto-naming: probe the payload for the
            // account's own display name / email (subscription dict
            // first, then the top-level row). Keys are logged so a
            // miss is diagnosable from the on-device log instead of
            // guessing.
            let nameKeys = ["accountName", "displayName", "fullName", "ownerName", "userName"]
            let mailKeys = ["email", "accountEmail", "userEmail", "billingEmail"]
            for dict in [sub, row] {
                if u.identityName == nil {
                    u.identityName = nameKeys.lazy.compactMap { dict[$0] as? String }.first
                }
                if u.identityEmail == nil {
                    u.identityEmail = mailKeys.lazy.compactMap { dict[$0] as? String }.first
                }
            }
            QMLog.add("subKeys=\(sub.keys.sorted().joined(separator: ",")) idName=\(u.identityName ?? "-") idMail=\(u.identityEmail ?? "-")")
            if let ts = numVal(usageDict["resetsAt"]) { u.resetsAt = Date(timeIntervalSince1970: ts) }
            if let bal = numVal(sub["topupBalance"]), let tot = numVal(sub["topupTotal"]), tot > 0 {
                let value = tokensLeft(sub["topupRowValueLabel"] as? String)
                    ?? (sub["topupRowValueLabel"] as? String)
                    ?? (fmtTokens(Int(bal * 25)) + " tokens left")
                u.topupText = "\(sub["topupRowLabel"] as? String ?? "额外额度")：\(value)"
                u.topupUsedPct = (1 - bal / tot) * 100
                u.poolLeftTokens = bal * 25
                u.poolTotalTokens = tot * 25
                u.topupLeftShort = value.replacingOccurrences(of: " tokens left", with: "")
            }
            return u
        }
        return nil
    }
}
