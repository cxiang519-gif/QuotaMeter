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
    var fetchedAt: Double

    var usage: ClaudeUsage {
        ClaudeUsage(percentUsed: percentUsed,
                    resetsAt: resetsAt.map { Date(timeIntervalSince1970: $0) },
                    topupText: topupText, topupUsedPct: topupUsedPct,
                    topupLeftShort: topupLeftShort)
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
        UserDefaults.standard.set(cookie, forKey: mirrorKey(a))
        writeBackup()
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
