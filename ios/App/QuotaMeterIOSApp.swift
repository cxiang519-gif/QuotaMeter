import SwiftUI
import UIKit
import Foundation
import BackgroundTasks
import UserNotifications
import WidgetKit

@main
struct QuotaMeterIOSApp: App {
    @UIApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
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
//
// v0.10.3 hardening (the 2026-12-12 diagnosis: near-zero BG
// wakes in 4 days, summary only ever posted on app open):
// Info.plist now declares UIBackgroundModes=fetch, the refresh
// request is re-submitted when the app enters the background
// (not only after a foreground refresh), earliestBeginDate is
// 30 min instead of 2 h, submission result / pending
// notification count / authorization status are logged instead
// of swallowed by try?, and the five accounts fetch in
// parallel (results are then applied serially so the usage
// accumulator's read-modify-write never races).

enum BackgroundRefresh {
    static let taskID = "local.quotameter.ios.refresh"

    static func register() {
        BGTaskScheduler.shared.register(forTaskWithIdentifier: taskID, using: nil) { task in
            handle(task as! BGAppRefreshTask)
        }
    }

    static func schedule() {
        let req = BGAppRefreshTaskRequest(identifier: taskID)
        req.earliestBeginDate = Date(timeIntervalSinceNow: 30 * 60)
        do {
            try BGTaskScheduler.shared.submit(req)
            QMLog.add("bgSchedule ok earliest=+30m")
        } catch {
            QMLog.add("bgSchedule FAIL \(error.localizedDescription)")
        }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { s in
            center.getPendingNotificationRequests { pending in
                QMLog.add("notif auth=\(s.authorizationStatus.rawValue) pending=\(pending.count) ids=\(pending.map { $0.identifier })")
                QMLog.flush()
            }
        }
    }

    static func requestNotificationAuthorizationIfNeeded() {
        NotifyCenter2.registerCategories()
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { s in
            QMLog.add("notif authCheck=\(s.authorizationStatus.rawValue)")
            QMLog.flush()
            if s.authorizationStatus == .notDetermined {
                center.requestAuthorization(options: [.alert, .sound]) { granted, err in
                    QMLog.add("notif authRequest granted=\(granted) err=\(err?.localizedDescription ?? "-")")
                    QMLog.flush()
                }
            }
        }
    }

    private struct FetchResult {
        let account: Account
        let mirror: String
        let outcome: ClaudeOutcome
    }

    private static func handle(_ task: BGAppRefreshTask) {
        schedule()  // chain the next wake
        QMLog.add("bgWake \(Date())")
        let store = AccountStore()
        let work = Task {
            // Parallel fetch (v0.10.3): five sequential fetches
            // could outlive the BG time budget; fetch together,
            // apply serially below.
            let results: [FetchResult] = await withTaskGroup(
                of: FetchResult.self) { group in
                for a in store.accounts {
                    let mirror = store.mirroredCookie(a)
                    group.addTask {
                        let outcome = await ClaudeClient().fetchUsage(cookie: mirror)
                        return FetchResult(account: a, mirror: mirror, outcome: outcome)
                    }
                }
                var out: [FetchResult] = []
                for await r in group { out.append(r) }
                // Restore roster order for snapshot/notify order.
                let order = Dictionary(uniqueKeysWithValues:
                    store.accounts.enumerated().map { ($1.id, $0) })
                return out.sorted { (order[$0.account.id] ?? 0) < (order[$1.account.id] ?? 0) }
            }
            var snapAccounts: [SnapshotAccount] = []
            var remaining: [String: Double] = [:]
            for r in results {
                let a = r.account
                let cached = store.cachedUsage(a.id)
                var snap = SnapshotAccount(id: a.id, name: a.name,
                                           percentUsed: cached?.percentUsed,
                                           resetsAt: cached?.resetsAt,
                                           topupText: cached?.topupText,
                                           topupUsedPct: cached?.topupUsedPct,
                                           topupLeftShort: cached?.topupLeftShort)
                QMLog.add("\(a.id) outcome=\(NotifyCenter2.outcomeName(r.outcome)) bg=1")
                switch r.outcome {
                case .ok(let u):
                    if let c = cached {
                        if let oldReset = c.resetsAt,
                           Date().timeIntervalSince1970 > oldReset,
                           u.percentUsed < c.percentUsed {
                            NotifyCenter2.post(id: "reset-\(a.id)-\(Int(oldReset))",
                                title: "额度已重置",
                                body: "\(a.name) 的周额度已重置，现在剩余 \(Int(u.remaining.rounded()))%",
                                route: "usage")
                        } else if u.remaining <= 20, (100 - c.percentUsed) > 20 {
                            if NotifyCenter2.lowMuted(accountID: a.id) {
                                QMLog.add("lowMuted \(a.id) skip")
                            } else {
                                NotifyCenter2.post(id: "low-\(a.id)-\(Int(u.resetsAt?.timeIntervalSince1970 ?? 0))",
                                    title: "额度偏低",
                                    body: "\(a.name) 的周额度只剩 \(Int(u.remaining.rounded()))%",
                                    route: "usage",
                                    category: NotifyCenter2.catLow,
                                    account: a)
                            }
                        }
                    }
                    store.saveUsage(a.id, u)
                    UsageEngine.record(accountID: a.id, usage: u)
                    remaining[a.id] = u.remaining
                    snap = SnapshotAccount(id: a.id, name: a.name,
                                           percentUsed: u.percentUsed,
                                           resetsAt: u.resetsAt?.timeIntervalSince1970,
                                           topupText: u.topupText,
                                           topupUsedPct: u.topupUsedPct,
                                           topupLeftShort: u.topupLeftShort)
                case .signedOut, .noCookie:
                    if !r.mirror.isEmpty {
                        NotifyCenter2.post(id: "signedout-\(a.id)-\(UsageEngine.dayString())",
                            title: "登录已过期",
                            body: "\(a.name)：打开网页窗重新登录",
                            route: "account:\(a.id)",
                            category: NotifyCenter2.catSession,
                            account: a)
                    }
                case .failed:
                    break
                }
                let t = UsageEngine.todayUsage(accountID: a.id)
                snap.todayUSD = t.usd; snap.todayPct = t.weeklyPct; snap.todayPoolTokens = t.poolTokens
                snapAccounts.append(snap)
            }
            _ = SharedSnapshot.write(QuotaSnapshot(
                accounts: snapAccounts, updatedAt: Date().timeIntervalSince1970,
                todayTotalUSD: UsageEngine.todayTotalUSD(),
                last7USD: UsageEngine.lastDays(7).map { $0.totalUSD }))
            WidgetCenter.shared.reloadAllTimelines()
            NotifyCenter2.digestCheck(accounts: store.accounts, remaining: remaining)
            NotifyCenter2.prescheduleDigest(accounts: store.accounts, remaining: remaining)
            QMLog.flush()
            task.setTaskCompleted(success: true)
        }
        task.expirationHandler = {
            work.cancel()
            task.setTaskCompleted(success: false)
        }
    }
}


// MARK: - notifications (v0.10.0 parity, v0.10.3 actions)
//
// Routes ride in userInfo["route"]: "usage" opens the usage /
// digest page, "account:<id>" opens that account's web window,
// "home" lands on the main list. Action buttons
// (UNNotificationCategory): the "open" actions carry
// .foreground (they exist to open a window/page); every other
// action is handled in the background without bringing the app
// forward. Timing honesty: BG wakes are system-scheduled, so
// low/reset notices land at the first wake after the fact. The
// daily digest is pre-scheduled for digestHour:00 on every
// refresh (content as of that refresh, labelled 截至 HH:mm)
// and replaced with fresher numbers whenever a later refresh
// or BG wake happens before it fires — so it lands on time
// even if the app is never woken that evening.

enum NotifyCenter2 {
    static let catSession = "qm.session"
    static let catLow = "qm.low"
    static let catDigest = "qm.digest"

    static func registerCategories() {
        let session = UNNotificationCategory(
            identifier: catSession,
            actions: [
                UNNotificationAction(identifier: "session.open",
                                     title: "打开重登", options: [.foreground]),
                UNNotificationAction(identifier: "session.snooze",
                                     title: "明天再提醒", options: []),
            ],
            intentIdentifiers: [], options: [])
        let low = UNNotificationCategory(
            identifier: catLow,
            actions: [
                UNNotificationAction(identifier: "low.muteWeek",
                                     title: "本周静音", options: []),
                UNNotificationAction(identifier: "low.snooze",
                                     title: "稍后提醒", options: []),
            ],
            intentIdentifiers: [], options: [])
        let digest = UNNotificationCategory(
            identifier: catDigest,
            actions: [
                UNNotificationAction(identifier: "digest.open",
                                     title: "打开", options: [.foreground]),
                UNNotificationAction(identifier: "digest.off",
                                     title: "关闭", options: []),
            ],
            intentIdentifiers: [], options: [])
        UNUserNotificationCenter.current().setNotificationCategories(
            [session, low, digest])
    }

    static func outcomeName(_ o: ClaudeOutcome) -> String {
        switch o {
        case .ok(let u): return "ok used=\(Int(u.percentUsed.rounded()))"
        case .noCookie: return "noCookie"
        case .signedOut: return "signedOut"
        case .failed(let m): return "failed \(m)"
        }
    }

    static func post(id: String, title: String, body: String, route: String,
                     category: String? = nil, account: Account? = nil) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        var info: [String: Any] = ["route": route]
        if let account {
            info["accountID"] = account.id
            info["accountName"] = account.name
        }
        content.userInfo = info
        if let category { content.categoryIdentifier = category }
        UNUserNotificationCenter.current().add(
            UNNotificationRequest(identifier: id, content: content, trigger: nil))
    }

    /// Session ~7-day lifetime (Mac evidence 2026-12-08): remind
    /// on day 6, tap (or 打开重登) goes straight to that
    /// account's web window; 明天再提醒 re-arms for +24 h.
    static func scheduleSessionReminder(account a: Account) {
        let center = UNUserNotificationCenter.current()
        let id = "session-\(a.id)"
        center.removePendingNotificationRequests(withIdentifiers: [id])
        let fire = Date().addingTimeInterval(6 * 86400)
        let comps = Calendar.current.dateComponents(
            [.year, .month, .day, .hour, .minute], from: fire)
        let content = UNMutableNotificationContent()
        content.title = "登录即将过期"
        content.body = "\(a.name) 的登录约 7 天到期，打开网页窗重新登录可续上"
        content.sound = .default
        content.categoryIdentifier = catSession
        content.userInfo = ["route": "account:\(a.id)",
                            "accountID": a.id, "accountName": a.name]
        center.add(UNNotificationRequest(
            identifier: id, content: content,
            trigger: UNCalendarNotificationTrigger(dateMatching: comps, repeats: false)))
    }

    // MARK: low-quota mute (本周静音 action)

    static func lowMuted(accountID: String) -> Bool {
        UserDefaults.standard.double(forKey: "qmios_low_mute_until_" + accountID)
            > Date().timeIntervalSince1970
    }

    static func muteLowForWeek(accountID: String) {
        UserDefaults.standard.set(Date().timeIntervalSince1970 + 7 * 86400,
                                  forKey: "qmios_low_mute_until_" + accountID)
    }

    // MARK: daily digest — pre-schedule + catch-up

    private static let preschedDateKey = "qmios_digest_presched_date"
    private static let preschedFireKey = "qmios_digest_presched_fire"

    /// (Re)arm tonight's digestHour:00 digest from the latest
    /// numbers. Called after every foreground refresh, BG wake
    /// and backgrounding. No-op (and clears any pending one)
    /// when the digest is off or tonight's hour has passed —
    /// after the hour, digestCheck's immediate/catch-up post
    /// is the path, and tomorrow's refresh re-arms.
    static func prescheduleDigest(accounts: [Account], remaining: [String: Double]) {
        let center = UNUserNotificationCenter.current()
        let today = UsageEngine.dayString()
        let id = "digest-presched-\(today)"
        guard UsageEngine.digestOn else {
            center.removePendingNotificationRequests(withIdentifiers: [id])
            UserDefaults.standard.removeObject(forKey: preschedDateKey)
            return
        }
        let cal = Calendar.current
        guard let fire = cal.date(bySettingHour: UsageEngine.digestHour,
                                  minute: 0, second: 0, of: Date()),
              fire > Date() else {
            return
        }
        guard let built = UsageEngine.digestBody(date: today, accounts: accounts,
                                                 remaining: remaining) else {
            QMLog.add("digestPresched skip no-data \(today)")
            return
        }
        center.getNotificationSettings { s in
            guard s.authorizationStatus == .authorized
                    || s.authorizationStatus == .provisional else {
                QMLog.add("digestPresched skip auth=\(s.authorizationStatus.rawValue)")
                QMLog.flush()
                return
            }
            let asOf = Date().formatted(date: .omitted, time: .shortened)
            let content = UNMutableNotificationContent()
            content.title = "每日小结 · 约 $\(UsageEngine.fmtUSD(built.totalUSD))"
            content.body = built.body + "\n（截至 \(asOf)）"
            content.sound = .default
            content.categoryIdentifier = catDigest
            content.userInfo = ["route": "usage", "digestDate": today]
            let comps = cal.dateComponents([.year, .month, .day, .hour, .minute],
                                           from: fire)
            center.removePendingNotificationRequests(withIdentifiers: [id])
            center.add(UNNotificationRequest(
                identifier: id, content: content,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps,
                                                       repeats: false))) { err in
                QMLog.add("digestPresched \(today) fire=\(fire) err=\(err?.localizedDescription ?? "-")")
                QMLog.flush()
            }
            UserDefaults.standard.set(today, forKey: preschedDateKey)
            UserDefaults.standard.set(fire.timeIntervalSince1970, forKey: preschedFireKey)
        }
    }

    static func digestCheck(accounts: [Account], remaining: [String: Double]) {
        // If a pre-scheduled digest already fired, it WAS the
        // digest: record history silently instead of posting a
        // duplicate on the next open/wake.
        if let pDate = UserDefaults.standard.string(forKey: preschedDateKey) {
            let fire = UserDefaults.standard.double(forKey: preschedFireKey)
            if fire > 0, Date().timeIntervalSince1970 >= fire,
               !UsageEngine.digestHistory().contains(where: { $0.date == pDate }) {
                _ = UsageEngine.makeDigest(date: pDate, accounts: accounts,
                                           remaining: remaining)
                QMLog.add("digest preschedDelivered \(pDate) historyOnly")
                UserDefaults.standard.removeObject(forKey: preschedDateKey)
            }
        }
        guard let date = UsageEngine.digestDueDate(),
              let entry = UsageEngine.makeDigest(date: date, accounts: accounts,
                                                 remaining: remaining) else { return }
        post(id: "digest-\(date)",
             title: "每日小结 · 约 $\(UsageEngine.fmtUSD(entry.totalUSD))",
             body: entry.body, route: "usage", category: catDigest)
        QMLog.add("digest sent \(date) total=\(UsageEngine.fmtUSD(entry.totalUSD))")
    }

    /// Background action handling (no .foreground actions land
    /// here without opening the app).
    static func handleAction(_ actionID: String, userInfo: [AnyHashable: Any],
                             content: UNNotificationContent) {
        let accountID = userInfo["accountID"] as? String ?? ""
        let accountName = userInfo["accountName"] as? String ?? ""
        switch actionID {
        case "session.snooze":
            let c = UNMutableNotificationContent()
            c.title = content.title
            c.body = content.body
            c.sound = .default
            c.categoryIdentifier = catSession
            c.userInfo = content.userInfo
            let comps = Calendar.current.dateComponents(
                [.year, .month, .day, .hour, .minute],
                from: Date().addingTimeInterval(86400))
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "session-\(accountID)-snooze-\(UsageEngine.dayString())",
                content: c,
                trigger: UNCalendarNotificationTrigger(dateMatching: comps,
                                                       repeats: false)))
            QMLog.add("notifAction session.snooze \(accountID) \(accountName) +24h")
        case "low.muteWeek":
            muteLowForWeek(accountID: accountID)
            QMLog.add("notifAction low.muteWeek \(accountID) \(accountName)")
        case "low.snooze":
            let c = UNMutableNotificationContent()
            c.title = content.title
            c.body = content.body
            c.sound = .default
            c.categoryIdentifier = catLow
            c.userInfo = content.userInfo
            UNUserNotificationCenter.current().add(UNNotificationRequest(
                identifier: "low-\(accountID)-snooze-\(Int(Date().timeIntervalSince1970))",
                content: c,
                trigger: UNTimeIntervalNotificationTrigger(
                    timeInterval: 3 * 3600, repeats: false)))
            QMLog.add("notifAction low.snooze \(accountID) \(accountName) +3h")
        case "digest.off":
            UsageEngine.digestOn = false
            let today = UsageEngine.dayString()
            UNUserNotificationCenter.current()
                .removePendingNotificationRequests(
                    withIdentifiers: ["digest-presched-\(today)"])
            UserDefaults.standard.removeObject(forKey: preschedDateKey)
            QMLog.add("notifAction digest.off")
        default:
            QMLog.add("notifAction unknown \(actionID)")
        }
        QMLog.flush()
    }
}

final class AppDelegate: NSObject, UIApplicationDelegate,
                         UNUserNotificationCenterDelegate {
    func application(_ application: UIApplication,
                     didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]? = nil) -> Bool {
        UNUserNotificationCenter.current().delegate = self
        NotifyCenter2.registerCategories()
        return true
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                willPresent notification: UNNotification,
                                withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter,
                                didReceive response: UNNotificationResponse,
                                withCompletionHandler completionHandler: @escaping () -> Void) {
        let content = response.notification.request.content
        switch response.actionIdentifier {
        case UNNotificationDefaultActionIdentifier, "session.open", "digest.open":
            if let route = content.userInfo["route"] as? String {
                UserDefaults.standard.set(route, forKey: "qmios_pending_route")
                NotificationCenter.default.post(name: .qmRoute, object: route)
            }
        case UNNotificationDismissActionIdentifier:
            break
        default:
            NotifyCenter2.handleAction(response.actionIdentifier,
                                       userInfo: content.userInfo,
                                       content: content)
        }
        completionHandler()
    }
}

extension Notification.Name {
    static let qmRoute = Notification.Name("qmios.route")
}
