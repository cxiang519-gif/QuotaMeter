// QuotaMeter iOS — account roster. Five accounts, each with its own
// WKWebsiteDataStore (by UUID) so sessions never mix. The roster and
// per-account store UUIDs persist in UserDefaults; a harvested cookie
// mirror is kept per account as a cold-start fallback (macOS dev48).
// The roster + mirrors are ALSO backed up into the App Group
// container: if an install/update ever replaces the app container,
// UserDefaults and the WebKit stores come back empty, but the group
// container survives — on launch the backup restores the roster and
// the mirrors re-seed the web sessions (ClaudeClient.seedStore…).
import Foundation
import Security

/// Last successful fetch per account (v0.8.0): the list renders
/// these instantly on open and refreshes silently over them, so
/// opening the app no longer cascades row-by-row loading states.
struct CachedUsage: Codable {
    var percentUsed: Double
    var resetsAt: Double?
    var topupText: String?
    var topupUsedPct: Double?
    var topupLeftShort: String?
    var poolLeftTokens: Double?
    var poolTotalTokens: Double?
    var fetchedAt: Double

    var usage: ClaudeUsage {
        ClaudeUsage(percentUsed: percentUsed,
                    resetsAt: resetsAt.map { Date(timeIntervalSince1970: $0) },
                    topupText: topupText, topupUsedPct: topupUsedPct,
                    topupLeftShort: topupLeftShort,
                    poolLeftTokens: poolLeftTokens, poolTotalTokens: poolTotalTokens)
    }
}

struct Account: Identifiable, Codable, Equatable {
    var id: String        // a1, a2, ... (never reused)
    var name: String
    var storeID: UUID
    // True once the user renames the account by hand: the
    // auto-name read from the logged-in account must not
    // override a name the user chose.
    var nameLocked: Bool = false

    enum CodingKeys: String, CodingKey { case id, name, storeID, nameLocked }

    init(id: String, name: String, storeID: UUID, nameLocked: Bool = false) {
        self.id = id
        self.name = name
        self.storeID = storeID
        self.nameLocked = nameLocked
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        name = try c.decode(String.self, forKey: .name)
        storeID = try c.decode(UUID.self, forKey: .storeID)
        nameLocked = try c.decodeIfPresent(Bool.self, forKey: .nameLocked) ?? false
    }
}

final class AccountStore: ObservableObject {
    @Published var accounts: [Account] = []
    private let rosterKey = "qmios_roster_v1"

    private struct Backup: Codable {
        var roster: [Account]
        var mirrors: [String: String]
    }

    private func backupURL() -> URL? {
        SharedSnapshot.containerURL()?.appendingPathComponent("qmios_backup.json")
    }

    private func writeBackup() {
        var mirrors: [String: String] = [:]
        for a in accounts {
            let c = mirroredCookie(a)
            if !c.isEmpty { mirrors[a.id] = c }
        }
        guard let data = try? JSONEncoder().encode(Backup(roster: accounts, mirrors: mirrors))
        else { return }
        if let url = backupURL() {
            try? data.write(to: url, options: .atomic)
        }
        // Second copy in an iCloud-synced keychain item: the group
        // container dies with the app, the keychain does not — a
        // delete + reinstall restores roster and logins from here,
        // and the same backup reaches the user's other devices.
        KeychainBackup.save(data)
    }

    private func readBackup() -> Backup? {
        if let url = backupURL(),
           let data = try? Data(contentsOf: url),
           let backup = try? JSONDecoder().decode(Backup.self, from: data) {
            return backup
        }
        if let data = KeychainBackup.load() {
            return try? JSONDecoder().decode(Backup.self, from: data)
        }
        return nil
    }

    init() {
        if let data = UserDefaults.standard.data(forKey: rosterKey),
           let saved = try? JSONDecoder().decode([Account].self, from: data), !saved.isEmpty {
            accounts = saved
        } else if let backup = readBackup(), !backup.roster.isEmpty {
            // Container was replaced (update/reinstall): restore.
            // Mirrors first — persist() rewrites the backup and must
            // already see them.
            accounts = backup.roster
            for (id, cookie) in backup.mirrors {
                UserDefaults.standard.set(cookie, forKey: "qmios_cookie_" + id)
            }
            persist()
        } else {
            // Fresh install: start with ONE blank account. More are
            // added by the user; each is auto-named from the
            // logged-in account after its first successful fetch.
            accounts = [Account(id: "a1", name: "账号 1", storeID: UUID())]
            persist()
        }
        let maxSeq = accounts.compactMap { Int($0.id.dropFirst()) }.max() ?? 1
        nextSeq = max(UserDefaults.standard.integer(forKey: seqKey), maxSeq + 1)
    }

    private let seqKey = "qmios_next_seq"
    private var nextSeq: Int = 2

    /// Add a blank account with a fresh store and a never-reused
    /// id; returns it so the UI can open its login window at once.
    func addAccount() -> Account {
        let seq = nextSeq
        nextSeq += 1
        UserDefaults.standard.set(nextSeq, forKey: seqKey)
        let a = Account(id: "a\(seq)", name: "账号 \(seq)", storeID: UUID())
        accounts.append(a)
        persist()
        return a
    }

    func move(fromOffsets source: IndexSet, toOffset destination: Int) {
        accounts.move(fromOffsets: source, toOffset: destination)
        persist()
    }

    func deleteAccount(_ account: Account) {
        accounts.removeAll { $0.id == account.id }
        UserDefaults.standard.removeObject(forKey: "qmios_cookie_" + account.id)
        persist()
    }

    /// Name an account from its logged-in identity (display name
    /// preferred, email as the distinguisher). Skipped when the
    /// user has renamed the account by hand; de-duplicated
    /// against the other accounts' names.
    func applyAutoName(_ account: Account, identityName: String?, identityEmail: String?) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }),
              !accounts[i].nameLocked else { return }
        var candidate = identityName?.trimmingCharacters(in: .whitespaces) ?? ""
        let taken = Set(accounts.filter { $0.id != account.id }.map { $0.name })
        if candidate.isEmpty || taken.contains(candidate) {
            if let mail = identityEmail?.trimmingCharacters(in: .whitespaces),
               !mail.isEmpty, !taken.contains(mail) {
                candidate = mail
            }
        }
        if candidate.isEmpty || candidate == accounts[i].name { return }
        if taken.contains(candidate) {
            var n = 2
            while taken.contains("\(candidate) \(n)") { n += 1 }
            candidate = "\(candidate) \(n)"
        }
        accounts[i].name = candidate
        persist()
    }

    private func persist() {
        if let data = try? JSONEncoder().encode(accounts) {
            UserDefaults.standard.set(data, forKey: rosterKey)
        }
        writeBackup()
    }

    func rename(_ account: Account, to name: String) {
        guard let i = accounts.firstIndex(where: { $0.id == account.id }) else { return }
        accounts[i].name = name
        accounts[i].nameLocked = true
        persist()
    }

    // MARK: cookie mirror (fallback when the store reads cold)

    private func mirrorKey(_ a: Account) -> String { "qmios_cookie_" + a.id }
    func mirroredCookie(_ a: Account) -> String {
        UserDefaults.standard.string(forKey: mirrorKey(a)) ?? ""
    }

    // MARK: usage cache (v0.8.0)

    private let usageCacheKey = "qmios_usage_cache_v1"

    func cachedUsage(_ accountID: String) -> CachedUsage? {
        usageCache()[accountID]
    }

    func saveUsage(_ accountID: String, _ u: ClaudeUsage) {
        var all = usageCache()
        all[accountID] = CachedUsage(
            percentUsed: u.percentUsed,
            resetsAt: u.resetsAt?.timeIntervalSince1970,
            topupText: u.topupText, topupUsedPct: u.topupUsedPct,
            topupLeftShort: u.topupLeftShort,
            poolLeftTokens: u.poolLeftTokens, poolTotalTokens: u.poolTotalTokens,
            fetchedAt: Date().timeIntervalSince1970)
        if let data = try? JSONEncoder().encode(all) {
            UserDefaults.standard.set(data, forKey: usageCacheKey)
        }
    }

    private func usageCache() -> [String: CachedUsage] {
        guard let data = UserDefaults.standard.data(forKey: usageCacheKey),
              let all = try? JSONDecoder().decode([String: CachedUsage].self, from: data)
        else { return [:] }
        return all
    }
    func setMirroredCookie(_ a: Account, _ cookie: String) {
        let old = mirroredCookie(a)
        UserDefaults.standard.set(cookie, forKey: mirrorKey(a))
        // Session clock (v0.10.0): a changed mirror means a fresh
        // harvest/login — the ~7-day server session runs from
        // here; day-6 reminder is (re)scheduled by NotifyCenter2.
        if !cookie.isEmpty, cookie != old {
            UserDefaults.standard.set(Date().timeIntervalSince1970,
                                      forKey: "qmios_login_at_" + a.id)
            NotifyCenter2.scheduleSessionReminder(account: a)
        }
        writeBackup()
    }

    func loginAt(_ a: Account) -> Date? {
        let t = UserDefaults.standard.double(forKey: "qmios_login_at_" + a.id)
        return t > 0 ? Date(timeIntervalSince1970: t) : nil
    }
}

// MARK: keychain backup (synchronizable — survives deletion, syncs
// to the user's other devices through iCloud Keychain)

private enum KeychainBackup {
    private static let service = "local.quotameter.ios.backup"
    private static let account = "qmios_backup"

    static func save(_ data: Data) {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kCFBooleanTrue!,
        ]
        let attrs: [String: Any] = [kSecValueData as String: data]
        if SecItemUpdate(query as CFDictionary, attrs as CFDictionary) == errSecItemNotFound {
            var item = query
            item[kSecValueData as String] = data
            item[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
            SecItemAdd(item as CFDictionary, nil)
        }
    }

    static func load() -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecAttrSynchronizable as String: kSecAttrSynchronizableAny,
            kSecReturnData as String: kCFBooleanTrue!,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var out: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &out) == errSecSuccess else { return nil }
        return out as? Data
    }
}

// MARK: - usage engine (v0.10.0, Mac dev80-94 parity)
//
// Daily consumption accumulator + money estimate + 90-day records
// + digest history, mirroring the macOS口径: plan weekly tokens
// Free 100M / Power 500M / Maximum 3B (publicly reported), blended
// Spark rate $1.85/M, figures labelled 约. iOS background fetch is
// system-scheduled, so accumulation granularity is coarser than
// the resident Mac app — increments are banked whenever a fetch
// happens (foreground refresh or BG wake), never polled.

struct DayAccountUsage: Codable {
    var weeklyPct: Double = 0      // percentage points consumed that day
    var poolTokens: Double = 0
    var usd: Double = 0
}

struct DayUsage: Codable {
    var date: String               // yyyy-MM-dd (local)
    var accounts: [String: DayAccountUsage] = [:]
    var totalUSD: Double { accounts.values.reduce(0) { $0 + $1.usd } }
}

struct DigestEntry: Codable, Identifiable {
    var date: String
    var totalUSD: Double
    var body: String
    var id: String { date }
}

enum UsageEngine {
    static let blendedUSDPerMillion = 1.85
    static let planWeeklyTokens: [String: Double] = [
        "free": 100_000_000, "power": 500_000_000, "maximum": 3_000_000_000,
    ]
    static let plans = ["free", "power", "maximum"]
    static func planName(_ p: String) -> String {
        ["free": "Free", "power": "Power", "maximum": "Maximum"][p] ?? "Free"
    }
    static func plan(for accountID: String) -> String {
        let p = UserDefaults.standard.string(forKey: "qmios_plan_" + accountID) ?? "free"
        return plans.contains(p) ? p : "free"
    }
    static func setPlan(_ p: String, for accountID: String) {
        UserDefaults.standard.set(p, forKey: "qmios_plan_" + accountID)
    }

    private static let accKey = "qmios_daily_acc_v1"
    private static let daysKey = "qmios_daily_usage_v1"
    private static let digestKey = "qmios_digest_history_v1"

    private struct Acc: Codable {
        var date: String
        var lastPct: Double?
        var lastPoolLeft: Double?
        var todayPct: Double = 0
        var todayPool: Double = 0
    }

    static func dayString(_ date: Date = Date()) -> String {
        let f = DateFormatter()
        f.dateFormat = "yyyy-MM-dd"
        f.locale = Locale(identifier: "en_US_POSIX")
        return f.string(from: date)
    }

    static func usd(weeklyPct: Double, poolTokens: Double, accountID: String) -> Double {
        let weekly = weeklyPct / 100 * (planWeeklyTokens[plan(for: accountID)] ?? 100_000_000)
        return (weekly + poolTokens) / 1_000_000 * blendedUSDPerMillion
    }

    /// Bank one successful fetch into today's accumulator and the
    /// 90-day record. Weekly increment: rise = difference; drop
    /// (reset) = new value. Pool increment: positive balance drop.
    static func record(accountID: String, usage u: ClaudeUsage) {
        let today = dayString()
        var accs = loadAccs()
        var acc = accs[accountID] ?? Acc(date: today)
        if acc.date != today {
            acc = Acc(date: today, lastPct: acc.lastPct, lastPoolLeft: acc.lastPoolLeft)
        }
        if let last = acc.lastPct {
            acc.todayPct += u.percentUsed >= last ? (u.percentUsed - last) : u.percentUsed
        }
        if let lastPool = acc.lastPoolLeft, let pool = u.poolLeftTokens, pool < lastPool {
            acc.todayPool += lastPool - pool
        }
        acc.lastPct = u.percentUsed
        if let pool = u.poolLeftTokens { acc.lastPoolLeft = pool }
        accs[accountID] = acc
        saveAccs(accs)

        var days = loadDays()
        if let i = days.firstIndex(where: { $0.date == today }) {
            days[i].accounts[accountID] = DayAccountUsage(
                weeklyPct: acc.todayPct, poolTokens: acc.todayPool,
                usd: usd(weeklyPct: acc.todayPct, poolTokens: acc.todayPool, accountID: accountID))
        } else {
            days.append(DayUsage(date: today, accounts: [accountID: DayAccountUsage(
                weeklyPct: acc.todayPct, poolTokens: acc.todayPool,
                usd: usd(weeklyPct: acc.todayPct, poolTokens: acc.todayPool, accountID: accountID))]))
        }
        days.sort { $0.date < $1.date }
        if days.count > 90 { days = Array(days.suffix(90)) }
        saveDays(days)
    }

    static func todayUsage(accountID: String) -> DayAccountUsage {
        loadDays().first { $0.date == dayString() }?.accounts[accountID] ?? DayAccountUsage()
    }
    static func todayTotalUSD() -> Double {
        loadDays().first { $0.date == dayString() }?.totalUSD ?? 0
    }
    static func days() -> [DayUsage] { loadDays() }

    /// Last N calendar days (oldest first), zero-filled.
    static func lastDays(_ n: Int) -> [DayUsage] {
        let byDate = Dictionary(uniqueKeysWithValues: loadDays().map { ($0.date, $0) })
        let cal = Calendar.current
        return (0..<n).reversed().map { back in
            let d = cal.date(byAdding: .day, value: -back, to: Date()) ?? Date()
            let key = dayString(d)
            return byDate[key] ?? DayUsage(date: key)
        }
    }

    static func periodUsage(accountID: String, days n: Int) -> DayAccountUsage {
        var out = DayAccountUsage()
        for d in lastDays(n) {
            if let a = d.accounts[accountID] {
                out.weeklyPct += a.weeklyPct
                out.poolTokens += a.poolTokens
                out.usd += a.usd
            }
        }
        return out
    }

    // MARK: digest

    static var digestOn: Bool {
        get { UserDefaults.standard.object(forKey: "qmios_digest_on") as? Bool ?? true }
        set { UserDefaults.standard.set(newValue, forKey: "qmios_digest_on") }
    }
    static var digestHour: Int {
        get {
            let h = UserDefaults.standard.integer(forKey: "qmios_digest_hour")
            return (0...23).contains(h) && UserDefaults.standard.object(forKey: "qmios_digest_hour") != nil ? h : 23
        }
        set { UserDefaults.standard.set(newValue, forKey: "qmios_digest_hour") }
    }

    static func digestHistory() -> [DigestEntry] {
        guard let data = UserDefaults.standard.data(forKey: digestKey),
              let list = try? JSONDecoder().decode([DigestEntry].self, from: data)
        else { return [] }
        return list.sorted { $0.date > $1.date }
    }

    /// Build (and store) the digest for a day from its record.
    /// Returns nil when the day has no recorded consumption.
    /// Digest body for a day without storing history — the
    /// pre-scheduled 23:00 notification (v0.10.3) is built from
    /// this at refresh time and replaced on every later
    /// refresh; only makeDigest records it as sent.
    static func digestBody(date: String, accounts: [Account],
                           remaining: [String: Double]) -> (totalUSD: Double, body: String)? {
        guard let day = loadDays().first(where: { $0.date == date }),
              day.totalUSD > 0 || !day.accounts.isEmpty else { return nil }
        var lines: [String] = []
        for a in accounts {
            let u = day.accounts[a.id] ?? DayAccountUsage()
            var s = "\(a.name)：今日用 \(fmtPct(u.weeklyPct))%"
            if u.poolTokens > 0 { s += " · 池 \(fmtTokens(Int(u.poolTokens)))" }
            s += " · 约 $\(fmtUSD(u.usd))"
            if let r = remaining[a.id] { s += " · 剩余 \(Int(r.rounded()))%" }
            lines.append(s)
        }
        return (day.totalUSD, lines.joined(separator: "\n"))
    }

    @discardableResult
    static func makeDigest(date: String, accounts: [Account],
                           remaining: [String: Double]) -> DigestEntry? {
        guard let day = loadDays().first(where: { $0.date == date }),
              let built = digestBody(date: date, accounts: accounts,
                                     remaining: remaining) else { return nil }
        let body = built.body
        let entry = DigestEntry(date: date, totalUSD: day.totalUSD, body: body)
        var hist = digestHistory().filter { $0.date != date }
        hist.append(entry)
        hist.sort { $0.date > $1.date }
        if hist.count > 30 { hist = Array(hist.prefix(30)) }
        if let data = try? JSONEncoder().encode(hist) {
            UserDefaults.standard.set(data, forKey: digestKey)
        }
        return entry
    }

    /// Due check, called after foreground refresh and BG wakes.
    /// iOS timing is system-scheduled: the digest fires at the
    /// first wake at/after the digest hour, or as a next-day
    /// catch-up — never promised on the dot.
    static func digestDueDate() -> String? {
        guard digestOn else { return nil }
        let today = dayString()
        let hour = Calendar.current.component(.hour, from: Date())
        let have = Set(digestHistory().map { $0.date })
        if hour >= digestHour, !have.contains(today) { return today }
        let yesterday = dayString(Calendar.current.date(byAdding: .day, value: -1, to: Date()) ?? Date())
        if !have.contains(yesterday),
           loadDays().contains(where: { $0.date == yesterday && $0.totalUSD > 0 }) {
            return yesterday
        }
        return nil
    }

    static func fmtPct(_ v: Double) -> String {
        v < 10 ? String(format: "%.1f", v) : String(format: "%.0f", v)
    }
    static func fmtUSD(_ v: Double) -> String { String(format: "%.2f", v) }

    // MARK: persistence helpers

    private static func loadAccs() -> [String: Acc] {
        guard let data = UserDefaults.standard.data(forKey: accKey),
              let m = try? JSONDecoder().decode([String: Acc].self, from: data) else { return [:] }
        return m
    }
    private static func saveAccs(_ m: [String: Acc]) {
        if let data = try? JSONEncoder().encode(m) {
            UserDefaults.standard.set(data, forKey: accKey)
        }
    }
    private static func loadDays() -> [DayUsage] {
        guard let data = UserDefaults.standard.data(forKey: daysKey),
              let list = try? JSONDecoder().decode([DayUsage].self, from: data) else { return [] }
        return list
    }
    private static func saveDays(_ list: [DayUsage]) {
        if let data = try? JSONEncoder().encode(list) {
            UserDefaults.standard.set(data, forKey: daysKey)
        }
    }
}
