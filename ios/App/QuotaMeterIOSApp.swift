import SwiftUI
import Foundation
import BackgroundTasks
import UserNotifications
import WidgetKit

@main
struct QuotaMeterIOSApp: App {
    init() {
        BundleDiag.run()
        BackgroundRefresh.register()
    }

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
    }
}

// v0.4.7 diagnostic: dump the INSTALLED bundle's truth — whether the
// widget appex survived installation, the bundle ID it was rewritten
// to, and the provisioning profile it actually carries. Written to
// Documents/qmios_debug.txt at every launch; read back via devicectl.
enum BundleDiag {
    static func run() {
        // Channel self-test (v0.4.11): the app marks the probe file
        // itself, so a dump containing app-launch lines but no widget
        // lines proves the channel works and the widget never ran.
        SharedSnapshot.probeMark("app-launch")
        var lines: [String] = []
        let ver = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") ?? "?"
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") ?? "?"
        lines.append("=== bundleDiag \(Date()) app=\(Bundle.main.bundleIdentifier ?? "?") ver=\(ver)/\(build)")
        let pluginsPath = Bundle.main.bundlePath + "/PlugIns"
        let plugins = (try? FileManager.default.contentsOfDirectory(atPath: pluginsPath)) ?? ["<err>"]
        lines.append("PlugIns: \(plugins)")
        if let appexName = plugins.first(where: { $0.hasSuffix(".appex") }) {
            let appexPath = pluginsPath + "/" + appexName
            if let info = NSDictionary(contentsOfFile: appexPath + "/Info.plist") {
                lines.append("appex id=\(info["CFBundleIdentifier"] ?? "?") disp=\(info["CFBundleDisplayName"] ?? "?") minOS=\(info["MinimumOSVersion"] ?? "nil") pkg=\(info["CFBundlePackageType"] ?? "?")")
                lines.append("appex ALTAppGroups=\(String(describing: info["ALTAppGroups"]))")
                if let ns = info["NSExtension"] as? [String: Any] {
                    lines.append("appex NSExtension=\(ns)")
                }
                if let exe = info["CFBundleExecutable"] as? String {
                    let attrs = try? FileManager.default.attributesOfItem(atPath: appexPath + "/" + exe)
                    lines.append("appex exe=\(exe) size=\(attrs?[.size] ?? "?")")
                }
            } else {
                lines.append("appex Info.plist unreadable")
            }
            lines.append("appex profile: " + profileSummary(path: appexPath + "/embedded.mobileprovision"))
            lines.append("appex sig: " + sigInfo(bundlePath: appexPath))
        }
        lines.append("app profile: " + profileSummary(path: Bundle.main.bundlePath + "/embedded.mobileprovision"))
        lines.append("app sig: " + sigInfo(bundlePath: Bundle.main.bundlePath))
        lines.append("app ALTAppGroups=\(String(describing: Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups")))")
        lines.append("widget probe: " + (SharedSnapshot.probeText() ?? "none"))
        let text = lines.joined(separator: "\n") + "\n"
        // Own file (v0.4.8): QMLog.flush() overwrites qmios_debug.txt on
        // every refresh, which wiped the v0.4.7 dump before it was read.
        if let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first {
            try? text.write(to: docs.appendingPathComponent("qmios_bundle.txt"),
                            atomically: true, encoding: .utf8)
        }
    }

    static func profileSummary(path: String) -> String {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return "none" }
        let xml = data[start.lowerBound..<end.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any] else { return "unparsable" }
        let ent = plist["Entitlements"] as? [String: Any] ?? [:]
        return "name=\(plist["Name"] ?? "?") appID=\(ent["application-identifier"] ?? "?") groups=\(ent["com.apple.security.application-groups"] ?? "nil")"
    }

    /// Read a bundle's code-signature facts (identifier, team, flags,
    /// entitlements as baked into the signature itself) — the one
    /// layer plain file inspection cannot see (v0.4.10). The SecCode
    /// APIs are macOS-only, so the Mach-O superblob is parsed by
    /// hand; all offsets mirror the verified Python parser.
    static func sigInfo(bundlePath: String) -> String {
        guard let info = NSDictionary(contentsOfFile: bundlePath + "/Info.plist"),
              let exe = info["CFBundleExecutable"] as? String else { return "no exe" }
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: bundlePath + "/" + exe)) else { return "unreadable" }
        func u32le(_ o: Int) -> Int { Int(data[o]) | Int(data[o + 1]) << 8 | Int(data[o + 2]) << 16 | Int(data[o + 3]) << 24 }
        func u32be(_ o: Int) -> Int { Int(data[o]) << 24 | Int(data[o + 1]) << 16 | Int(data[o + 2]) << 8 | Int(data[o + 3]) }
        guard data.count > 32 else { return "short" }
        let ncmds = u32le(16)
        var off = 32
        var sigOff = 0
        for _ in 0..<ncmds {
            let cmd = u32le(off), size = u32le(off + 4)
            if cmd == 0x1d { sigOff = u32le(off + 8) }
            off += size
        }
        guard sigOff > 0, sigOff + 12 <= data.count else { return "no LC_CODE_SIGNATURE" }
        let count = u32be(sigOff + 8)
        var parts: [String] = []
        for i in 0..<count {
            let eoff = sigOff + 12 + i * 8
            let boff = sigOff + u32be(eoff + 4)
            guard boff + 8 <= data.count else { continue }
            let bmagic = u32be(boff), blen = u32be(boff + 4)
            if bmagic == 0xfade7171 {
                let s = String(data: data[boff + 8..<min(boff + blen, data.count)], encoding: .utf8) ?? "?"
                parts.append("ent=" + s.replacingOccurrences(of: "\n", with: " "))
            } else if bmagic == 0xfade0c02 {
                let flags = u32be(boff + 12)
                let version = u32be(boff + 8)
                let identOff = u32be(boff + 20)
                let teamOff = version >= 0x20100 ? u32be(boff + 48) : 0
                func cstr(_ o: Int) -> String {
                    guard o > 0, boff + o < data.count else { return "" }
                    var end = boff + o
                    while end < data.count && data[end] != 0 { end += 1 }
                    return String(data: data[boff + o..<end], encoding: .utf8) ?? ""
                }
                parts.append("cdflags=\(String(flags, radix: 16)) ident=\(cstr(identOff)) team=\(cstr(teamOff))")
            }
        }
        return parts.isEmpty ? "no blobs" : parts.joined(separator: " | ")
    }
}


// MARK: - background refresh + local notifications (v0.8.0)
//
// True push is impossible on this route (no server, no paid
// account push certificate). What exists: BGAppRefreshTask —
// the system wakes the app a few times a day on its own
// schedule; each wake fetches with the mirrored cookies and
// posts a LOCAL notification when a weekly quota has reset or
// has just dropped to 20% or less. Timing is the system's,
// never guaranteed.

enum BackgroundRefresh {
    static let taskID = "local.quotameter.ios.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            handle(task as! BGAppRefreshTask)
        }
    }

    static func schedule() {
        let req = BGAppRefreshTaskRequest(identifier: taskID)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 2 * 3600)
        try? BGTaskScheduler.shared.submit(req)
    }

    static func requestNotificationAuthorizationIfNeeded() {
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { s in
            if s.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
            }
        }
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()  // chain the next wake
        let store = AccountStore()
        let client = ClaudeClient()
        let work = Task {
            var notes: [String] = []
            var snapAccounts: [SnapshotAccount] = []
            for a in store.accounts {
                let cached = store.cachedUsage(a.id)
                var snap = SnapshotAccount(name: a.name, percentUsed: cached?.percentUsed,
                                           resetsAt: cached?.resetsAt,
                                           topupText: cached?.topupText,
                                           topupUsedPct: cached?.topupUsedPct,
                                           topupLeftShort: cached?.topupLeftShort)
                let mirror = store.mirroredCookie(a)
                if !mirror.isEmpty,
                   case .ok(let u) = await client.fetchUsage(cookie: mirror) {
                    if let c = cached {
                        if let oldReset = c.resetsAt,
                           Date().timeIntervalSince1970 > oldReset,
                           u.percentUsed < c.percentUsed {
                            notes.append("\(a.name) 的周额度已重置，现在剩余 \(Int(u.remaining.rounded()))%")
                        } else if u.remaining <= 20, (100 - c.percentUsed) > 20 {
                            notes.append("\(a.name) 的周额度只剩 \(Int(u.remaining.rounded()))%")
                        }
                    }
                    store.saveUsage(a.id, u)
                    snap = SnapshotAccount(name: a.name, percentUsed: u.percentUsed,
                                           resetsAt: u.resetsAt?.timeIntervalSince1970,
                                           topupText: u.topupText,
                                           topupUsedPct: u.topupUsedPct,
                                           topupLeftShort: u.topupLeftShort)
                }
                snapAccounts.append(snap)
            }
            _ = SharedSnapshot.write(QuotaSnapshot(accounts: snapAccounts,
                                                   updatedAt: Date().timeIntervalSince1970))
            WidgetCenter.shared.reloadAllTimelines()
            for n in notes { post(n) }
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }

    private static func post(_ body: String) {
        let content = UNMutableNotificationContent()
        content.title = "额度环"
        content.body = body
        content.sound = .default
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil))
    }
}
