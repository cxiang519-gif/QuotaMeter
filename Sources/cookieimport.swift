// Chrome cookie import for muse.ai sessions (Automatic mode).
//
// CodexBar's muse.ai provider offers Automatic / Manual / Off cookie
// sources; QuotaMeter shipped Manual-only, and a server-side session
// rotation (2026-11-11: both pasted cookies died at 03:58 with
// HTTP 409 while Chrome's SSO-backed sessions silently renewed)
// forced a manual re-paste. Automatic mode closes that gap: on an
// auth failure, or on demand from Settings, the current muse.ai
// cookies are read from the Chrome profile the account is bound to
// and written into the same UserDefaults keys Manual mode uses.
//
// Everything is system stock: the Cookies SQLite store is read
// through /usr/bin/sqlite3 (hex output, no linking), the Safe
// Storage password comes from the Keychain (one system consent
// prompt), and decryption is Chrome's long-standing macOS scheme —
// PBKDF2-HMAC-SHA1 (salt "saltysalt", 1003 rounds, 16-byte key) +
// AES-128-CBC with an all-spaces IV. The KDF is hand-rolled below:
// the CommonCrypto PBKDF2 call, reached through the bridging
// header, silently produced a zero key (dev37 diagnostic build,
// 2026-11-11), while CCCrypt AES on the same path works. Cookie
// values are never logged.

import Foundation
import Security

// MARK: - Hand-rolled SHA-1 / HMAC / PBKDF2 (see note above)

private func rol32(_ x: UInt32, _ n: UInt32) -> UInt32 { (x << n) | (x >> (32 - n)) }

private func sha1Digest(_ input: [UInt8]) -> [UInt8] {
    var msg = input
    let bitLen = UInt64(input.count) &* 8
    msg.append(0x80)
    while msg.count % 64 != 56 { msg.append(0) }
    for i in (0..<8).reversed() { msg.append(UInt8((bitLen >> UInt64(i * 8)) & 0xff)) }
    var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
    for chunkStart in stride(from: 0, to: msg.count, by: 64) {
        var w = [UInt32](repeating: 0, count: 80)
        for i in 0..<16 {
            let j = chunkStart + i * 4
            w[i] = UInt32(msg[j]) << 24 | UInt32(msg[j + 1]) << 16 | UInt32(msg[j + 2]) << 8 | UInt32(msg[j + 3])
        }
        for i in 16..<80 { w[i] = rol32(w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16], 1) }
        var (a, b, c, d, e) = (h[0], h[1], h[2], h[3], h[4])
        for i in 0..<80 {
            let f: UInt32
            let k: UInt32
            switch i {
            case 0..<20: f = (b & c) | ((~b) & d); k = 0x5A827999
            case 20..<40: f = b ^ c ^ d; k = 0x6ED9EBA1
            case 40..<60: f = (b & c) | (b & d) | (c & d); k = 0x8F1BBCDC
            default: f = b ^ c ^ d; k = 0xCA62C1D6
            }
            let tmp = rol32(a, 5) &+ f &+ e &+ k &+ w[i]
            e = d; d = c; c = rol32(b, 30); b = a; a = tmp
        }
        h[0] = h[0] &+ a; h[1] = h[1] &+ b; h[2] = h[2] &+ c; h[3] = h[3] &+ d; h[4] = h[4] &+ e
    }
    var out = [UInt8]()
    for v in h {
        out += [UInt8((v >> 24) & 0xff), UInt8((v >> 16) & 0xff), UInt8((v >> 8) & 0xff), UInt8(v & 0xff)]
    }
    return out
}

private func hmacSHA1(key: [UInt8], message: [UInt8]) -> [UInt8] {
    var k = key
    if k.count > 64 { k = sha1Digest(k) }
    if k.count < 64 { k += [UInt8](repeating: 0, count: 64 - k.count) }
    let ipad = k.map { $0 ^ 0x36 }
    let opad = k.map { $0 ^ 0x5c }
    return sha1Digest(opad + sha1Digest(ipad + message))
}

private func pbkdf2SHA1(password: [UInt8], salt: [UInt8], iterations: Int, keyLength: Int) -> [UInt8] {
    var derived = [UInt8]()
    var blockIndex: UInt32 = 1
    while derived.count < keyLength {
        let msg = salt + [UInt8((blockIndex >> 24) & 0xff), UInt8((blockIndex >> 16) & 0xff),
                          UInt8((blockIndex >> 8) & 0xff), UInt8(blockIndex & 0xff)]
        var u = hmacSHA1(key: password, message: msg)
        var t = u
        for _ in 1..<iterations {
            u = hmacSHA1(key: password, message: u)
            for i in 0..<t.count { t[i] ^= u[i] }
        }
        derived += t
        blockIndex += 1
    }
    return Array(derived.prefix(keyLength))
}

enum ChromeImport {
    struct Profile: Equatable {
        let dir: String   // folder name under Google/Chrome
        let name: String  // display name from Local State
    }

    enum Failure: Error, CustomStringConvertible {
        case noChrome        // Chrome support dir missing
        case noDatabase      // no Cookies db in the profile
        case keychain(Int32) // OSStatus from SecItemCopyMatching
        case query(String)   // sqlite3 said no
        case decrypt         // a v10 value would not decrypt
        case noCookies       // profile holds no muse.ai cookies

        var description: String {
            switch self {
            case .noChrome: return "no chrome"
            case .noDatabase: return "no cookie db"
            case .keychain(let s): return "keychain \(s)"
            case .query(let m): return "sqlite: \(m)"
            case .decrypt: return "decrypt failed"
            case .noCookies: return "no muse.ai cookies"
            }
        }

        /// Short user-facing reason for the settings status label.
        var userText: String {
            switch self {
            case .noChrome: return L("未找到 Chrome")
            case .noDatabase: return L("该配置没有 Cookie 数据库")
            case .keychain: return L("钥匙串授权未通过")
            case .query: return L("读取 Chrome 配置失败")
            case .decrypt: return L("Cookie 解密失败")
            case .noCookies: return L("该配置里没有 muse.ai 登录")
            }
        }
    }

    static var chromeRoot: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Google/Chrome")
    }

    /// Profiles Chrome itself knows about, from Local State.
    static func profiles() -> [Profile] {
        let url = chromeRoot.appendingPathComponent("Local State")
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let profile = root["profile"] as? [String: Any],
              let cache = profile["info_cache"] as? [String: Any] else { return [] }
        var out: [Profile] = []
        for dir in cache.keys.sorted() {
            guard let info = cache[dir] as? [String: Any] else { continue }
            if dir == "Guest Profile" || dir == "System Profile" { continue }
            out.append(Profile(dir: dir, name: (info["name"] as? String) ?? dir))
        }
        return out
    }

    private static func databaseURL(profileDir: String) -> URL? {
        let base = chromeRoot.appendingPathComponent(profileDir)
        let fm = FileManager.default
        for rel in ["Network/Cookies", "Cookies"] {
            let u = base.appendingPathComponent(rel)
            if fm.fileExists(atPath: u.path) { return u }
        }
        return nil
    }

    private static func safeStoragePassword() -> Result<String, Failure> {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: "Chrome Safe Storage",
            kSecAttrAccount as String: "Chrome",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let data = item as? Data,
              let pw = String(data: data, encoding: .utf8), !pw.isEmpty else {
            return .failure(.keychain(status))
        }
        return .success(pw)
    }

    private static func deriveKey(password: String) -> Data {
        Data(pbkdf2SHA1(password: [UInt8](password.utf8),
                        salt: [UInt8]("saltysalt".utf8),
                        iterations: 1003, keyLength: 16))
    }

    /// Decrypt one Chrome v10 value. Newer Chromes prepend the
    /// SHA-256 of the cookie's host to the plaintext; strip it when
    /// present so the value matches what the browser would send.
    private static func decryptValue(_ encrypted: Data, key: Data, host: String) -> String? {
        guard encrypted.count > 3, encrypted.prefix(3) == Data("v10".utf8) else { return nil }
        let cipher = encrypted.dropFirst(3)
        guard !cipher.isEmpty, cipher.count % 16 == 0 else { return nil }
        var out = Data(count: cipher.count + 16)
        let outCap = out.count
        var outLen = 0
        let iv = Data(repeating: 0x20, count: 16)
        let rc = cipher.withUnsafeBytes { cPtr in
            key.withUnsafeBytes { kPtr in
                iv.withUnsafeBytes { iPtr in
                    out.withUnsafeMutableBytes { oPtr in
                        // Raw values again: operation 1 = kCCDecrypt,
                        // algorithm 0 = kCCAlgorithmAES, option 1 =
                        // kCCOptionPKCS7Padding; success is 0.
                        CCCrypt(1, 0, 1,
                                kPtr.baseAddress, 16, iPtr.baseAddress,
                                cPtr.baseAddress, cipher.count,
                                oPtr.baseAddress, outCap, &outLen)
                    }
                }
            }
        }
        lastCryptorRC = rc
        lastOutLen = outLen
        guard rc == 0, outLen > 0 else { return nil }
        var plain = out.prefix(outLen)
        if plain.count > 32 {
            let hostData = Data(host.utf8)
            var hash = [UInt8](repeating: 0, count: 32) // CC_SHA256_DIGEST_LENGTH
            hostData.withUnsafeBytes { p in
                _ = CC_SHA256(p.baseAddress, CC_LONG(hostData.count), &hash)
            }
            if plain.prefix(32).elementsEqual(hash) { plain = plain.dropFirst(32) }
        }
        return String(data: plain, encoding: .utf8)
    }

    /// Read the profile's muse.ai cookies as a Cookie header value.
    static func importHeader(profileDir: String) -> Result<String, Failure> {
        guard FileManager.default.fileExists(atPath: chromeRoot.path) else { return .failure(.noChrome) }
        guard let db = databaseURL(profileDir: profileDir) else { return .failure(.noDatabase) }

        // Copy the store out first: Chrome holds it open, and WAL
        // keeps the freshest rows outside the main file, so read a
        // snapshot rather than the live file.
        let tmp = FileManager.default.temporaryDirectory
            .appendingPathComponent("qm-chrome-\(UUID().uuidString)")
        do { try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true) }
        catch { return .failure(.query("tmp")) }
        defer { try? FileManager.default.removeItem(at: tmp) }
        let snap = tmp.appendingPathComponent("Cookies")
        do {
            try FileManager.default.copyItem(at: db, to: snap)
            for suffix in ["-wal", "-shm"] {
                let side = URL(fileURLWithPath: db.path + suffix)
                if FileManager.default.fileExists(atPath: side.path) {
                    try? FileManager.default.copyItem(at: side, to: URL(fileURLWithPath: snap.path + suffix))
                }
            }
        } catch { return .failure(.query("copy")) }

        let sql = "SELECT host_key, name, hex(encrypted_value), value FROM cookies WHERE host_key = 'muse.ai' OR host_key LIKE '%.muse.ai' ORDER BY host_key, name"
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/sqlite3")
        proc.arguments = ["-readonly", "-noheader", "-separator", "\t", snap.path, sql]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        do { try proc.run() } catch { return .failure(.query("launch")) }
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard proc.terminationStatus == 0 else {
            let err = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
            return .failure(.query(err.trimmingCharacters(in: .whitespacesAndNewlines)))
        }
        let text = String(data: outData, encoding: .utf8) ?? ""
        var rows: [(host: String, name: String, encHex: String, plain: String)] = []
        for line in text.split(separator: "\n") {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false)
            guard f.count == 4 else { continue }
            rows.append((String(f[0]), String(f[1]), String(f[2]), String(f[3])))
        }
        guard !rows.isEmpty else { return .failure(.noCookies) }

        // Only touch the Keychain when something actually needs
        // decrypting, so the consent prompt stays tied to real work.
        var key: Data?
        if rows.contains(where: { !$0.encHex.isEmpty }) {
            switch safeStoragePassword() {
            case .failure(let e): return .failure(e)
            case .success(let pw): key = deriveKey(password: pw)
            }
        }
        var pairs: [String] = []
        for row in rows {
            if !row.encHex.isEmpty {
                guard let key, let bytes = Data(hexString: row.encHex),
                      let value = decryptValue(bytes, key: key, host: row.host) else { return .failure(.decrypt) }
                if !value.isEmpty { pairs.append("\(row.name)=\(value)") }
            } else if !row.plain.isEmpty {
                pairs.append("\(row.name)=\(row.plain)")
            }
        }
        guard !pairs.isEmpty else { return .failure(.noCookies) }
        // dev50 probe (names and hosts only, never values): which
        // keys a Chrome profile actually holds, to compare a profile
        // whose seeded web window signs in against one that does not.
        logLine("chrome cookie probe \(profileDir): " + rows.map { "\($0.host):\($0.name)" }.joined(separator: ","))
        return .success(pairs.joined(separator: "; "))
    }

    // MARK: - Crypto self-test
    //
    // Vector generated with openssl (PBKDF2-HMAC-SHA1 + AES-128-CBC,
    // IV = 16 spaces, PKCS7 padding) over the plaintext
    // "qmok-7f3a9c51" with the password "qm-selftest-pw". Runs the
    // production decrypt path end to end except the Keychain, so a
    // broken primitive shows up in the log before any real cookie
    // is touched.
    private static var selfTestDone = false
    // Temporary diagnostics for the first failing build (dev37):
    // the cryptor status of the most recent decrypt attempt.
    static var lastCryptorRC: Int32 = 0
    static var lastOutLen = -1
    static func runSelfTestIfNeeded() {
        guard !selfTestDone else { return }
        selfTestDone = true
        // Stage checks, one per primitive, against published /
        // openssl-generated vectors. Failures log one diag line
        // (the test password is synthetic — safe to print).
        let shaOK = sha1Digest([UInt8]("abc".utf8)).map { String(format: "%02x", $0) }.joined()
            == "a9993e364706816aba3e25717850c26c9cd0d89d"
        let key = deriveKey(password: "qm-selftest-pw")
        let keyHex = key.map { String(format: "%02x", $0) }.joined()
        let blob = Data(hexString: "763130cc8171f7bf89879fd3c6a4ce3286f750") ?? Data()
        let value = decryptValue(blob, key: key, host: "muse.ai")
        let ok = shaOK && keyHex == "5a18a9aa4e9de2244d744720121e5d62" && value == "qmok-7f3a9c51"
        if !ok {
            logLine("chromeimport selftest diag sha=\(shaOK) key=\(keyHex) rc=\(lastCryptorRC) outLen=\(lastOutLen) value=\(value ?? "nil")")
        }
        logLine("chromeimport selftest \(ok ? "ok" : "FAILED")")
    }
}

extension Data {
    init?(hexString: String) {
        let s = hexString.replacingOccurrences(of: " ", with: "")
        guard s.count % 2 == 0 else { return nil }
        var data = Data(capacity: s.count / 2)
        var i = s.startIndex
        while i < s.endIndex {
            let j = s.index(i, offsetBy: 2)
            guard let b = UInt8(s[i..<j], radix: 16) else { return nil }
            data.append(b)
            i = j
        }
        self = data
    }
}
