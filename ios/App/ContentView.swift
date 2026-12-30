// QuotaMeter iOS — read-only quota view + usable web windows.
// Muse accounts (user-managed roster): ring + remaining % + reset countdown +
// top-up pool line. Refresh on open / pull-to-refresh; no
// background polling. Each account's web window is a real Muse
// session (log in there, chat there). After every refresh the app
// writes a snapshot into the App Group container for the widget.
import SwiftUI
import UIKit
import WidgetKit

struct ContentView: View {
    @StateObject private var store = AccountStore()
    @State private var states: [String: RowState] = [:]
    @State private var windowTarget: Account?
    /// v0.10.3 keep-alive: opened web windows stay mounted in
    /// an overlay (hidden by opacity), LRU-capped at
    /// WebViewPool.cap. Closing hides, never tears down.
    @State private var mountedWindows: [Account] = []
    @Environment(\.scenePhase) private var scenePhase
    @State private var renameTarget: Account?
    @State private var renameDraft = ""
    @State private var lastRefresh: Date?
    @State private var refreshing = false
    @State private var showDownloads = false
    @State private var showUsage = false
    @State private var seenFinished = 0
    @ObservedObject private var dlManager = DownloadManager.shared
    private let client = ClaudeClient()

    enum RowState {
        case idle, loading, ok(ClaudeUsage), needsLogin, failed(String)
    }

    var body: some View {
        ZStack {
        NavigationStack {
            List {
                Section {
                    ForEach(store.accounts) { account in
                        AccountRow(account: account, state: states[account.id] ?? .idle,
                                   wasLoggedIn: !store.mirroredCookie(account).isEmpty,
                                   onOpenWindow: { openWindow(account) })
                            .swipeActions(edge: .trailing) {
                                Button {
                                    renameDraft = account.name
                                    renameTarget = account
                                } label: { Label("改名", systemImage: "pencil") }
                            }
                            .swipeActions(edge: .leading) {
                                Button { openWindow(account) } label: {
                                    Label("网页窗", systemImage: "globe")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button { openWindow(account) } label: {
                                    Label("网页窗", systemImage: "globe")
                                }
                                Button {
                                    renameDraft = account.name
                                    renameTarget = account
                                } label: { Label("改名", systemImage: "pencil") }
                                Button(role: .destructive) {
                                    if windowTarget?.id == account.id { windowTarget = nil }
                                    mountedWindows.removeAll { $0.id == account.id }
                                    windowOrder.removeAll { $0 == account.id }
                                    WebViewPool.shared.evict(account.id)
                                    store.deleteAccount(account)
                                    states[account.id] = nil
                                } label: { Label("删除账号", systemImage: "trash") }
                            }
                    }
                    .onMove { store.move(fromOffsets: $0, toOffset: $1) }
                } footer: {
                    if let t = lastRefresh {
                        Text("更新于 \(t.formatted(date: .omitted, time: .shortened)) · 打开即刷新")
                    }
                }
                Section {
                    Button {
                        let a = store.addAccount()
                        openWindow(a)
                    } label: {
                        Label("添加账号", systemImage: "plus.circle")
                    }
                } footer: {
                    Text("右滑改名，长按账号可改名或删除；登录后名称会自动读取账号的名字，手改过的不会被覆盖。")
                }
            }
            .navigationTitle("额度")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    EditButton()
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { Task { await refreshAll() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(refreshing)
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showUsage = true } label: {
                        Image(systemName: "chart.bar")
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    Button { showDownloads = true } label: {
                        ZStack(alignment: .topTrailing) {
                            Image(systemName: "arrow.down.circle")
                            if dlManager.finishedTick != seenFinished || !dlManager.failures.isEmpty {
                                Circle().fill(.red).frame(width: 8, height: 8)
                                    .offset(x: 3, y: -3)
                            }
                        }
                    }
                }
            }
            .sheet(isPresented: $showUsage) {
                UsageView(store: store, states: states)
            }
            .sheet(isPresented: $showDownloads, onDismiss: { seenFinished = dlManager.finishedTick }) {
                DownloadsListView(accounts: store.accounts) { failure in
                    let account = store.accounts.first { $0.id == failure.accountID }
                        ?? store.accounts.first
                    if let account {
                        let wv = WebViewPool.shared.view(for: account)
                        DownloadCoordinator.shared.resume(failure, in: wv)
                    }
                }
            }
            .refreshable { await refreshAll() }
            .alert("账号改名", isPresented: Binding(
                get: { renameTarget != nil },
                set: { if !$0 { renameTarget = nil } }
            )) {
                TextField("名称", text: $renameDraft)
                Button("取消", role: .cancel) { renameTarget = nil }
                Button("保存") {
                    if let t = renameTarget, !renameDraft.trimmingCharacters(in: .whitespaces).isEmpty {
                        store.rename(t, to: renameDraft.trimmingCharacters(in: .whitespaces))
                    }
                    renameTarget = nil
                }
            }
        }
        // Mounted web windows (v0.10.3): only the active one is
        // visible/hittable; the rest stay in the hierarchy with
        // opacity 0 so their pages keep running.
        ForEach(mountedWindows) { account in
            let active = windowTarget?.id == account.id
            WebWindowView(account: account, isActive: active, onHarvest: { cookie in
                store.setMirroredCookie(account, cookie)
            }, onClose: { closeWindow(account) })
            .opacity(active ? 1 : 0)
            .allowsHitTesting(active)
            .accessibilityHidden(!active)
            .zIndex(active ? 2 : 1)
        }
        }
        .onOpenURL { url in
            // Widget taps (v0.10.3): home = main list (close any
            // sheet/window), account/<id> = that account's
            // window, usage kept for compatibility.
            switch url.host {
            case "home":
                applyRoute("home")
            case "usage":
                showUsage = true
            case "account":
                let id = url.lastPathComponent
                if let a = store.accounts.first(where: { $0.id == id }) {
                    showUsage = false
                    openWindow(a)
                }
            default:
                break
            }
        }
        .onChange(of: scenePhase) { _, phase in
            if phase == .background {
                // v0.10.3: re-submit the BG refresh request on
                // the way out too (it used to be submitted only
                // after a foreground refresh, so a session that
                // never refreshed left nothing queued), and
                // refresh tonight's pre-scheduled digest with
                // the freshest numbers we have.
                BackgroundRefresh.schedule()
                NotifyCenter2.prescheduleDigest(accounts: store.accounts,
                                                remaining: currentRemaining())
                QMLog.flush()
            }
        }
        .onReceive(NotificationCenter.default.publisher(
            for: UIApplication.didReceiveMemoryWarningNotification)) { _ in
            // Memory pressure: drop every non-active mounted
            // window; the active conversation is the last thing
            // to sacrifice. Dropped accounts cold-load next open.
            let keep = windowTarget?.id ?? mountedWindows.last?.id
            for a in mountedWindows where a.id != keep {
                WebViewPool.shared.evict(a.id)
            }
            mountedWindows.removeAll { $0.id != keep }
            windowOrder.removeAll { $0 != keep }
            QMLog.add("webPool memoryWarning keep=\(keep ?? "-")")
            QMLog.flush()
        }
        .onReceive(NotificationCenter.default.publisher(for: .qmRoute)) { note in
            if let route = note.object as? String { applyRoute(route) }
        }
        .task {
            if let route = UserDefaults.standard.string(forKey: "qmios_pending_route") {
                UserDefaults.standard.removeObject(forKey: "qmios_pending_route")
                applyRoute(route)
            }
            seedFromCache()
            if let first = store.accounts.first {
                WebViewPool.shared.prewarm(account: first)
            }
            await refreshAll()
            BackgroundRefresh.requestNotificationAuthorizationIfNeeded()
        }
    }

    private func applyRoute(_ route: String) {
        if route == "usage" {
            showUsage = true
        } else if route == "home" {
            showUsage = false
            showDownloads = false
            if let a = windowTarget { closeWindow(a) }
        } else if route.hasPrefix("account:") {
            let id = String(route.dropFirst("account:".count))
            if let a = store.accounts.first(where: { $0.id == id }) {
                showUsage = false
                openWindow(a)
            }
        }
    }

    /// Open (mounting if needed) an account's web window.
    /// Mounted set is LRU-capped: opening a 4th distinct
    /// account unmounts + evicts the least-recently-opened
    /// non-active window, bounding WebContent memory.
    /// LRU order of opened windows, kept apart from
    /// mountedWindows: v0.10.7 stopped reordering the mounted
    /// array on every open (remove+append), so SwiftUI never
    /// has a reason to remount a kept-alive window.
    @State private var windowOrder: [String] = []

    private func openWindow(_ account: Account) {
        let wasMounted = mountedWindows.contains { $0.id == account.id }
        windowOrder.removeAll { $0 == account.id }
        windowOrder.append(account.id)
        if !wasMounted {
            mountedWindows.append(account)
            WebViewPool.shared.noteMounted(account.id)
            while mountedWindows.count > WebViewPool.cap {
                guard let victimID = windowOrder.first(
                    where: { $0 != account.id && $0 != windowTarget?.id }),
                      let victim = mountedWindows.first(where: { $0.id == victimID })
                else { break }
                mountedWindows.removeAll { $0.id == victim.id }
                windowOrder.removeAll { $0 == victim.id }
                WebViewPool.shared.evict(victim.id)
            }
        }
        QMLog.add("webWindow open \(account.id) wasMounted=\(wasMounted) mounted=\(mountedWindows.map { $0.id })")
        QMLog.flush()
        windowTarget = account
    }

    /// Hide the window; the page stays mounted and running.
    /// Media is paused (no invisible audio), but no Escape /
    /// overlay dismissal is sent into the page — that could
    /// interrupt an in-flight reply, which is the bug this
    /// version fixes.
    private func closeWindow(_ account: Account) {
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        WebViewPool.shared.pauseMedia(for: account.id)
        if windowTarget?.id == account.id { windowTarget = nil }
        QMLog.add("webWindow close \(account.id) keptMounted=\(mountedWindows.map { $0.id })")
        QMLog.flush()
        Task { await refresh(account) }
    }

    private func currentRemaining() -> [String: Double] {
        var remaining: [String: Double] = [:]
        for a in store.accounts {
            if case .ok(let u) = states[a.id] ?? .idle { remaining[a.id] = u.remaining }
        }
        return remaining
    }

    /// Render the last known numbers immediately (v0.8.0); the
    /// refresh that follows updates them in place, silently.
    private func seedFromCache() {
        var newest: Date?
        for a in store.accounts where states[a.id] == nil {
            if let c = store.cachedUsage(a.id) {
                states[a.id] = .ok(c.usage)
                let d = Date(timeIntervalSince1970: c.fetchedAt)
                if newest == nil || d > newest! { newest = d }
            }
        }
        if lastRefresh == nil { lastRefresh = newest }
    }

    @MainActor
    private func refreshAll() async {
        refreshing = true
        await withTaskGroup(of: Void.self) { group in
            for account in store.accounts {
                group.addTask { await refresh(account, publish: false) }
            }
        }
        lastRefresh = Date()
        refreshing = false
        BackgroundRefresh.schedule()
        publishSnapshot()
        let remaining = currentRemaining()
        NotifyCenter2.digestCheck(accounts: store.accounts, remaining: remaining)
        NotifyCenter2.prescheduleDigest(accounts: store.accounts, remaining: remaining)
        QMLog.flush()
    }

    /// Write the widget snapshot and ask WidgetKit to reload.
    /// Called after refreshAll and after a single-account refresh
    /// (e.g. closing the web window after login) — the latter used
    /// to update only the list, leaving the widget on the previous
    /// snapshot until the next full refresh.
    @MainActor
    private func publishSnapshot() {
        let snap = QuotaSnapshot(accounts: store.accounts.map { account in
            let t = UsageEngine.todayUsage(accountID: account.id)
            if case .ok(let u) = states[account.id] ?? .idle {
                return SnapshotAccount(id: account.id, name: account.name, percentUsed: u.percentUsed,
                                       resetsAt: u.resetsAt?.timeIntervalSince1970,
                                       topupText: u.topupText,
                                       topupUsedPct: u.topupUsedPct,
                                       topupLeftShort: u.topupLeftShort,
                                       todayUSD: t.usd, todayPct: t.weeklyPct,
                                       todayPoolTokens: t.poolTokens)
            }
            return SnapshotAccount(id: account.id, name: account.name, percentUsed: nil,
                                   resetsAt: nil, topupText: nil,
                                   todayUSD: t.usd, todayPct: t.weeklyPct,
                                   todayPoolTokens: t.poolTokens)
        }, updatedAt: Date().timeIntervalSince1970,
           todayTotalUSD: UsageEngine.todayTotalUSD(),
           last7USD: UsageEngine.lastDays(7).map { $0.totalUSD })
        let snapStatus = SharedSnapshot.write(snap)
        QMLog.add("snapWrite=\(snapStatus)")
        WidgetCenter.shared.reloadAllTimelines()
        QMLog.add("widgetReload=all")
        QMLog.add(SharedSnapshot.debugInfo())
    }

    @MainActor
    private func refresh(_ account: Account, publish: Bool = true) async {
        if case .ok = states[account.id] ?? .idle {
            // Cached numbers stay on screen; refresh silently.
        } else {
            states[account.id] = .loading
        }
        let first = await ClaudeClient.harvestCookieDetailed(storeID: account.storeID)
        var cookie = first.cookie
        QMLog.add("\(account.id) harvest names=\(first.names) mirrorLen=\(store.mirroredCookie(account).count)")
        if cookie.isEmpty {
            let mirror = store.mirroredCookie(account)
            if !mirror.isEmpty {
                // Store reads empty (cold store, or the container was
                // replaced by an update): re-seed the session from
                // the mirror, then harvest once more.
                await ClaudeClient.seedStoreFromMirror(storeID: account.storeID, mirror: mirror)
                cookie = await ClaudeClient.harvestCookie(storeID: account.storeID)
                if cookie.isEmpty { cookie = mirror }
            }
        }
        if !cookie.isEmpty { store.setMirroredCookie(account, cookie) }
        let outcome = await client.fetchUsage(cookie: cookie)
        QMLog.add("\(account.id) outcome=\(NotifyCenter2.outcomeName(outcome))")
        switch outcome {
        case .ok(let u):
            states[account.id] = .ok(u)
            store.saveUsage(account.id, u)
            UsageEngine.record(accountID: account.id, usage: u)
            store.applyAutoName(account, identityName: u.identityName,
                                identityEmail: u.identityEmail)
        case .noCookie, .signedOut: states[account.id] = .needsLogin
        case .failed(let msg): states[account.id] = .failed(msg)
        }
        if publish {
            publishSnapshot()
            QMLog.flush()
        }
    }
}

private struct AccountRow: View {
    let account: Account
    let state: ContentView.RowState
    let wasLoggedIn: Bool
    var onOpenWindow: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            RingView(percentUsed: percentUsed)
                .frame(width: 46, height: 46)
            VStack(alignment: .leading, spacing: 3) {
                Text(account.name).font(.headline)
                Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                if case .ok(let u) = state, let top = u.topupText {
                    Text(top).font(.caption).foregroundStyle(.secondary)
                }
                if case .ok = state {
                    let t = UsageEngine.todayUsage(accountID: account.id)
                    Text("今日用 \(UsageEngine.fmtPct(t.weeklyPct))%\(t.poolTokens > 0 ? " · 池 \(fmtTokens(Int(t.poolTokens)))" : "") · 约 $\(UsageEngine.fmtUSD(t.usd))")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Spacer()
            Button(needsLogin ? "登录" : "网页窗", action: onOpenWindow)
                .buttonStyle(.bordered)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture { if !needsLogin { onOpenWindow() } }
    }

    private var percentUsed: Double? {
        if case .ok(let u) = state { return u.percentUsed }
        return nil
    }
    private var needsLogin: Bool {
        if case .needsLogin = state { return true }
        return false
    }
    private var subtitle: String {
        switch state {
        case .idle: return "未刷新"
        case .loading: return "刷新中…"
        case .needsLogin: return wasLoggedIn ? "登录已过期，打开网页窗重新登录" : "未登录"
        case .failed(let msg): return "失败：\(msg)"
        case .ok(let u):
            if u.percentUsed >= 100, u.topupUsedPct != nil {
                var s = "周额度已用完 · 用额外额度"
                if let r = u.resetsAt { s += " · 周额度" + countdownText(r) + "后恢复" }
                return s
            }
            var s = "剩余 \(Int(u.remaining.rounded()))%"
            if let r = u.resetsAt { s += " · " + countdownText(r) + "后重置" }
            return s
        }
    }
}

private struct RingView: View {
    let percentUsed: Double?
    var body: some View {
        ZStack {
            Circle().stroke(.quaternary, lineWidth: 5)
            if let p = percentUsed {
                Circle()
                    .trim(from: 0, to: max(0.001, min(1, p / 100)))
                    .stroke(Color.accentColor, style: StrokeStyle(lineWidth: 5, lineCap: .round))
                    .rotationEffect(.degrees(-90))
                Text("\(Int(p.rounded()))")
                    .font(.system(size: 13, weight: .semibold))
            } else {
                Text("–").foregroundStyle(.secondary)
            }
        }
    }
}

func countdownText(_ date: Date) -> String {
    let secs = max(0, Int(date.timeIntervalSinceNow))
    let d = secs / 86400, h = (secs % 86400) / 3600, m = (secs % 3600) / 60
    if d > 0 { return "\(d)天\(h)小时" }
    if h > 0 { return "\(h)小时\(m)分" }
    return "\(m)分"
}

/// On-device debug log (v0.4.3): group resolution + per-account
/// harvest cookie NAMES (never values). Written to
/// Documents/qmios_debug.txt at the end of every refreshAll so the
/// state can be read back over the device channel instead of
/// guessing from symptoms.
enum QMLog {
    private static var lines: [String] = []
    static func add(_ s: String) { lines.append(s) }
    static func flush() {
        let doc = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let url = doc.appendingPathComponent("qmios_debug.txt")
        let stamp = ISO8601DateFormatter().string(from: Date())
        let batch = (["=== \(stamp)"] + lines).joined(separator: "\n") + "\n"
        lines = []
        // Append, never overwrite (v0.9.3): replace-on-flush
        // destroyed every earlier batch, so a post-hoc pull only
        // ever showed the LAST event — the upload-white-screen
        // probe lines were overwritten by the next flush before
        // they could be read. Cap the file so it cannot grow
        // without bound.
        if let data = batch.data(using: .utf8) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile()
                h.write(data)
                try? h.close()
            } else {
                try? data.write(to: url)
            }
        }
        if let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int,
           size > 262_144,
           let all = try? String(contentsOf: url, encoding: .utf8) {
            try? String(all.suffix(131_072)).write(to: url, atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - usage page (v0.10.0, Mac dev94 parity)
//
// 额度 = 现在还能不能用 (live snapshot, never switches with the
// range); 消耗/金额 = 过去用了多少 (switches 今日/7/30). Amounts
// are estimates and always shown next to quota figures.

struct UsageView: View {
    @ObservedObject var store: AccountStore
    let states: [String: ContentView.RowState]
    @State private var range = 1        // 1 / 7 / 30 days
    @State private var digestOn = UsageEngine.digestOn
    @State private var digestHour = UsageEngine.digestHour
    @Environment(\.dismiss) private var dismiss

    private var chartDays: [DayUsage] { UsageEngine.lastDays(range == 1 ? 7 : range) }
    private var periodTotal: Double {
        store.accounts.reduce(0) { $0 + UsageEngine.periodUsage(accountID: $1.id, days: range).usd }
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Picker("区间", selection: $range) {
                        Text("今日").tag(1)
                        Text("7 天").tag(7)
                        Text("30 天").tag(30)
                    }
                    .pickerStyle(.segmented)
                    HStack(alignment: .firstTextBaseline) {
                        Text(range == 1 ? "今日合计" : "近 \(range) 天合计")
                            .foregroundStyle(.secondary)
                        Spacer()
                        Text("约 $\(UsageEngine.fmtUSD(periodTotal))")
                            .font(.title3).fontWeight(.semibold)
                    }
                    DailyBars(days: chartDays, accounts: store.accounts)
                        .padding(.vertical, 4)
                } header: {
                    Text("每日金额（估算）")
                } footer: {
                    Text("金额按套餐周额度与混合价 $1.85/百万 token 估算；后台取数由系统调度，累计精度粗于 Mac 版。")
                }

                Section("账号拆解") {
                    ForEach(store.accounts) { account in
                        breakdownRow(account)
                    }
                }

                Section("每日小结") {
                    Toggle("每日小结推送", isOn: $digestOn)
                        .onChange(of: digestOn) { _, v in
                            UsageEngine.digestOn = v
                            // v0.10.3: keep tonight's
                            // pre-scheduled digest in sync
                            // (preschedule removes it when off).
                            NotifyCenter2.prescheduleDigest(
                                accounts: store.accounts, remaining: [:])
                        }
                    Stepper("推送时间 \(digestHour):00 后", value: $digestHour, in: 0...23)
                        .onChange(of: digestHour) { _, v in
                            UsageEngine.digestHour = v
                            NotifyCenter2.prescheduleDigest(
                                accounts: store.accounts, remaining: [:])
                        }
                    ForEach(UsageEngine.digestHistory()) { entry in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(entry.date).fontWeight(.medium)
                                Spacer()
                                Text("约 $\(UsageEngine.fmtUSD(entry.totalUSD))")
                                    .fontWeight(.semibold)
                            }
                            ForEach(entry.body.split(separator: "\n").map(String.init),
                                    id: \.self) { line in
                                Text(line).font(.caption).foregroundStyle(.secondary)
                            }
                            DisclosureGroup("原文") {
                                Text(entry.body).font(.caption2)
                                    .foregroundStyle(.secondary)
                                    .textSelection(.enabled)
                            }
                            .font(.caption)
                        }
                        .padding(.vertical, 2)
                    }
                    if UsageEngine.digestHistory().isEmpty {
                        Text("暂无小结记录，今晚 \(digestHour):00 后首次生成。")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
            .navigationTitle("用量")
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    @ViewBuilder
    private func breakdownRow(_ account: Account) -> some View {
        let period = UsageEngine.periodUsage(accountID: account.id, days: range)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Circle().fill(AccountIdentity.color(for: account.id))
                    .frame(width: 9, height: 9)
                Text(account.name).fontWeight(.medium)
                Spacer()
                Text("约 $\(UsageEngine.fmtUSD(period.usd))").fontWeight(.semibold)
            }
            Text("\(range == 1 ? "今日" : "近 \(range) 天")用 \(UsageEngine.fmtPct(period.weeklyPct))%\(period.poolTokens > 0 ? " · 池 \(fmtTokens(Int(period.poolTokens)))" : "")")
                .font(.caption).foregroundStyle(.secondary)
            if case .ok(let u) = states[account.id] ?? .idle {
                if u.percentUsed >= 100, let usedPct = u.topupUsedPct {
                    Text("池剩余 \(Int(max(0, 100 - usedPct).rounded()))%\(u.topupLeftShort.map { "（\($0)）" } ?? "")\(u.resetsAt.map { " · 周额度" + countdownText($0) + "后恢复" } ?? "")")
                        .font(.caption).foregroundStyle(.secondary)
                    quotaBar(fraction: max(0, 100 - usedPct) / 100, tint: .purple)
                } else {
                    Text("剩余 \(Int(u.remaining.rounded()))%\(u.resetsAt.map { " · " + countdownText($0) + "后重置" } ?? "")")
                        .font(.caption).foregroundStyle(.secondary)
                    quotaBar(fraction: u.remaining / 100, tint: .accentColor)
                }
            } else {
                Text("剩余 —").font(.caption).foregroundStyle(.secondary)
            }
            HStack {
                Text("套餐").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Picker("套餐", selection: Binding(
                    get: { UsageEngine.plan(for: account.id) },
                    set: { UsageEngine.setPlan($0, for: account.id) })) {
                    ForEach(UsageEngine.plans, id: \.self) { p in
                        Text(UsageEngine.planName(p)).tag(p)
                    }
                }
                .pickerStyle(.menu)
                .font(.caption)
            }
        }
        .padding(.vertical, 2)
    }

    private func quotaBar(fraction: Double, tint: Color) -> some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.secondary.opacity(0.2))
                Capsule().fill(tint)
                    .frame(width: geo.size.width * max(0, min(1, fraction)))
            }
        }
        .frame(height: 6)
    }
}

/// Per-account identity colors (v0.10.3 stacked chart):
/// a1 blue / a2 purple / a3 orange / a4 green / a5 red,
/// matching the roster order the user knows; later accounts
/// cycle a fallback palette. (No Codex series exists on iOS —
/// the app tracks Muse accounts only, so nothing to stack
/// for Codex.)
enum AccountIdentity {
    static func color(for id: String) -> Color {
        switch id {
        case "a1": return .blue
        case "a2": return .purple
        case "a3": return .orange
        case "a4": return .green
        case "a5": return .red
        default:
            let palette: [Color] = [.teal, .pink, .indigo, .brown, .cyan]
            let n = Int(id.dropFirst()) ?? 6
            return palette[abs(n) % palette.count]
        }
    }
}

private struct DailyBars: View {
    let days: [DayUsage]
    let accounts: [Account]
    @State private var selectedDate: String?

    private var maxUSD: Double { days.map { $0.totalUSD }.max() ?? 0 }
    private var axisMax: Double {
        guard maxUSD > 0 else { return 1 }
        // Same tight-ceiling ladder as Mac dev94: ~12% headroom,
        // rounded to a readable step instead of a coarse 1/2/5 jump.
        let target = maxUSD * 1.12
        let magnitude = pow(10, floor(log10(target)))
        let normalized = target / magnitude
        let steps: [Double] = [1, 1.2, 1.5, 2, 2.5, 3, 4, 5, 6, 8, 10]
        return (steps.first { $0 >= normalized } ?? 10) * magnitude
    }
    private var peakIndex: Int? {
        guard maxUSD > 0 else { return nil }
        return days.firstIndex { $0.totalUSD == maxUSD }
    }
    private var selectedIndex: Int {
        if let selectedDate,
           let i = days.firstIndex(where: { $0.date == selectedDate }) {
            return i
        }
        return max(0, days.count - 1)
    }
    private var selectedDay: DayUsage? {
        days.indices.contains(selectedIndex) ? days[selectedIndex] : nil
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            GeometryReader { geo in
                chart(width: geo.size.width, height: geo.size.height)
            }
            .frame(height: 138)
            // Legend (identity colors, roster order)
            HStack(spacing: 10) {
                ForEach(accounts) { a in
                    HStack(spacing: 3) {
                        Circle().fill(AccountIdentity.color(for: a.id))
                            .frame(width: 8, height: 8)
                        Text(a.name).font(.caption2).lineLimit(1)
                    }
                }
                Spacer(minLength: 0)
            }
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                if let day = selectedDay {
                    Text("\(detailDate(day)) · 约 $\(UsageEngine.fmtUSD(day.totalUSD))")
                        .font(.caption).fontWeight(.semibold)
                        .lineLimit(1)
                }
                Spacer(minLength: 8)
                if days.count > 7 {
                    Text("点按或拖动查看单日")
                        .font(.caption).foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(minHeight: 18)
            // Selected-day per-account detail
            if let day = selectedDay {
                let rows = accounts.compactMap { a -> (Account, Double)? in
                    let v = day.accounts[a.id]?.usd ?? 0
                    return v > 0 ? (a, v) : nil
                }
                if rows.isEmpty {
                    Text("这天没有记录到用量")
                        .font(.caption).foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(rows, id: \.0.id) { a, v in
                            HStack(spacing: 6) {
                                Circle().fill(AccountIdentity.color(for: a.id))
                                    .frame(width: 8, height: 8)
                                Text(a.name).font(.caption)
                                Spacer()
                                Text("约 $\(UsageEngine.fmtUSD(v))")
                                    .font(.caption).monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
        .onChange(of: days.map { $0.date }) { _, dates in
            if let selectedDate, !dates.contains(selectedDate) {
                self.selectedDate = dates.last
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilitySummary)
    }

    private func chart(width: CGFloat, height: CGFloat) -> some View {
        let axisWidth: CGFloat = 42
        let amountHeight: CGFloat = 20
        let dateHeight: CGFloat = 20
        let plotWidth = max(1, width - axisWidth)
        let plotHeight = max(1, height - amountHeight - dateHeight)
        let plotTop = amountHeight
        let plotBottom = plotTop + plotHeight
        let slot = plotWidth / CGFloat(max(1, days.count))
        let barWidth = min(34, max(5, slot * 0.62))
        let today = UsageEngine.dayString()

        return ZStack {
            ForEach([0.0, 0.5, 1.0], id: \.self) { fraction in
                let y = plotBottom - plotHeight * CGFloat(fraction)
                Rectangle()
                    .fill(Color.secondary.opacity(fraction == 0 ? 0.28 : 0.14))
                    .frame(width: plotWidth, height: 0.5)
                    .position(x: axisWidth + plotWidth / 2, y: y)
                Text(axisLabel(axisMax * fraction))
                    .font(.system(size: 10).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: axisWidth - 6, alignment: .trailing)
                    .position(x: (axisWidth - 6) / 2, y: y)
            }

            ForEach(Array(days.enumerated()), id: \.element.date) { index, day in
                let centerX = axisWidth + slot * (CGFloat(index) + 0.5)
                let barHeight = day.totalUSD > 0
                    ? max(3, plotHeight * CGFloat(min(day.totalUSD / axisMax, 1)))
                    : 3
                let isToday = day.date == today
                let isSelected = index == selectedIndex
                // Stacked per-account segments (v0.10.3),
                // roster order bottom-up, identity colors;
                // non-selected/non-today bars dimmed as before.
                if day.totalUSD > 0 {
                    let dim = (isToday || isSelected) ? 1.0 : 0.55
                    let segs = segmentLayout(day: day, plotHeight: plotHeight)
                    ForEach(segs) { seg in
                        RoundedRectangle(
                            cornerRadius: seg.isTop ? min(3, barWidth / 2, seg.height / 2) : 0)
                            .fill(seg.accountID.isEmpty
                                  ? Color.secondary.opacity(0.5 * dim)
                                  : AccountIdentity.color(for: seg.accountID).opacity(dim))
                            .frame(width: barWidth, height: seg.height)
                            .position(x: centerX,
                                      y: plotBottom - seg.offset - seg.height / 2)
                    }
                    if isSelected {
                        RoundedRectangle(cornerRadius: min(4, barWidth / 2 + 1))
                            .stroke(Color.primary.opacity(0.7), lineWidth: 1.5)
                            .frame(width: barWidth + 3, height: barHeight + 3)
                            .position(x: centerX, y: plotBottom - barHeight / 2)
                    }
                } else {
                    RoundedRectangle(cornerRadius: min(3, barWidth / 2))
                        .fill(Color.secondary.opacity(0.25))
                        .frame(width: barWidth, height: barHeight)
                        .position(x: centerX, y: plotBottom - barHeight / 2)
                }

                if showsAmount(index: index, day: day) {
                    Text("$\(Int(day.totalUSD.rounded()))")
                        .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .frame(width: 52)
                        .position(
                            x: clampedLabelX(centerX, width: width, axisWidth: axisWidth),
                            y: max(9, plotBottom - barHeight - 9))
                }

                if showsDate(index: index) {
                    Text(isToday ? "今日" : String(day.date.suffix(5)))
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .frame(width: 42)
                        .position(
                            x: clampedLabelX(centerX, width: width, axisWidth: axisWidth),
                            y: plotBottom + dateHeight / 2)
                }
            }
        }
        .contentShape(Rectangle())
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    guard !days.isEmpty, value.location.x >= axisWidth else { return }
                    let raw = Int((value.location.x - axisWidth) / slot)
                    let index = min(days.count - 1, max(0, raw))
                    selectedDate = days[index].date
                }
        )
    }

    private struct Segment: Identifiable {
        let id: Int
        let accountID: String   // "" = remainder (deleted accounts)
        let offset: CGFloat     // from plot bottom
        let height: CGFloat
        let isTop: Bool
    }

    /// Precomputed stack layout (offsets cannot accumulate
    /// inside the view builder — positions are read during
    /// body evaluation, before any onAppear could run).
    private func segmentLayout(day: DayUsage, plotHeight: CGFloat) -> [Segment] {
        var raw: [(String, Double)] = accounts.compactMap { a in
            let v = day.accounts[a.id]?.usd ?? 0
            return v > 0 ? (a.id, v) : nil
        }
        // Accounts deleted since still count in the total:
        // fold any remainder into a gray top segment so the
        // bar height stays honest against the axis.
        let known = raw.reduce(0) { $0 + $1.1 }
        let rest = day.totalUSD - known
        if rest > 0.0001 { raw.append(("", rest)) }
        var out: [Segment] = []
        var cum: CGFloat = 0
        for (i, seg) in raw.enumerated() {
            let h = max(1, plotHeight * CGFloat(seg.1 / axisMax))
            out.append(Segment(id: i, accountID: seg.0, offset: cum,
                               height: h, isTop: i == raw.count - 1))
            cum += h
        }
        return out
    }

    private func showsAmount(index: Int, day: DayUsage) -> Bool {
        guard day.totalUSD > 0 else { return false }
        if days.count <= 7 { return true }
        return index == peakIndex || day.date == UsageEngine.dayString()
    }

    private func showsDate(index: Int) -> Bool {
        days.count <= 7 || index % 5 == 0 || index == days.count - 1
    }

    private func clampedLabelX(_ centerX: CGFloat, width: CGFloat,
                               axisWidth: CGFloat) -> CGFloat {
        min(max(centerX, axisWidth + 21), max(axisWidth + 21, width - 21))
    }

    private func axisLabel(_ value: Double) -> String {
        if value >= 100 || value == value.rounded() {
            return "$\(Int(value.rounded()))"
        }
        return String(format: "$%.1f", value)
    }

    private func detailDate(_ day: DayUsage) -> String {
        let parts = day.date.split(separator: "-")
        guard parts.count == 3,
              let month = Int(parts[1]), let date = Int(parts[2]) else {
            return day.date
        }
        let base = "\(month)月\(date)日"
        return day.date == UsageEngine.dayString() ? base + "（今日）" : base
    }

    private var accessibilitySummary: String {
        guard let peakIndex, let selectedDay else { return "每日金额，暂无用量" }
        return "每日金额，峰值 \(detailDate(days[peakIndex])) 约 \(UsageEngine.fmtUSD(maxUSD)) 美元，当前选中 \(detailDate(selectedDay)) 约 \(UsageEngine.fmtUSD(selectedDay.totalUSD)) 美元"
    }
}
