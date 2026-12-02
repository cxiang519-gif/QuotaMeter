// QuotaMeter iOS — read-only quota view + usable web windows.
// Muse accounts (user-managed roster): ring + remaining % + reset countdown +
// top-up pool line. Refresh on open / pull-to-refresh; no
// background polling. Each account's web window is a real Muse
// session (log in there, chat there). After every refresh the app
// writes a snapshot into the App Group container for the widget.
import SwiftUI
import WidgetKit

struct ContentView: View {
    @StateObject private var store = AccountStore()
    @State private var states: [String: RowState] = [:]
    @State private var windowTarget: Account?
    @State private var renameTarget: Account?
    @State private var renameDraft = ""
    @State private var lastRefresh: Date?
    @State private var refreshing = false
    @State private var showDownloads = false
    @State private var seenFinished = 0
    @ObservedObject private var dlManager = DownloadManager.shared
    private let client = ClaudeClient()

    enum RowState {
        case idle, loading, ok(ClaudeUsage), needsLogin, failed(String)
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(store.accounts) { account in
                        AccountRow(account: account, state: states[account.id] ?? .idle,
                                   wasLoggedIn: !store.mirroredCookie(account).isEmpty,
                                   onOpenWindow: { windowTarget = account })
                            .swipeActions(edge: .trailing) {
                                Button {
                                    renameDraft = account.name
                                    renameTarget = account
                                } label: { Label("改名", systemImage: "pencil") }
                            }
                            .swipeActions(edge: .leading) {
                                Button { windowTarget = account } label: {
                                    Label("网页窗", systemImage: "globe")
                                }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button { windowTarget = account } label: {
                                    Label("网页窗", systemImage: "globe")
                                }
                                Button {
                                    renameDraft = account.name
                                    renameTarget = account
                                } label: { Label("改名", systemImage: "pencil") }
                                Button(role: .destructive) {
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
                        windowTarget = a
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
            .sheet(item: $windowTarget) { account in
                WebWindowView(account: account) { cookie in
                    store.setMirroredCookie(account, cookie)
                }
                .onDisappear { Task { await refresh(account) } }
            }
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
        .task {
            seedFromCache()
            if let first = store.accounts.first {
                WebViewPool.shared.prewarm(account: first)
            }
            await refreshAll()
            BackgroundRefresh.requestNotificationAuthorizationIfNeeded()
        }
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
                group.addTask { await refresh(account) }
            }
        }
        lastRefresh = Date()
        refreshing = false
        BackgroundRefresh.schedule()
        let snap = QuotaSnapshot(accounts: store.accounts.map { account in
            if case .ok(let u) = states[account.id] ?? .idle {
                return SnapshotAccount(name: account.name, percentUsed: u.percentUsed,
                                       resetsAt: u.resetsAt?.timeIntervalSince1970,
                                       topupText: u.topupText,
                                       topupUsedPct: u.topupUsedPct,
                                       topupLeftShort: u.topupLeftShort)
            }
            return SnapshotAccount(name: account.name, percentUsed: nil,
                                   resetsAt: nil, topupText: nil)
        }, updatedAt: Date().timeIntervalSince1970)
        let snapStatus = SharedSnapshot.write(snap)
        QMLog.add("snapWrite=\(snapStatus)")
        WidgetCenter.shared.reloadAllTimelines()
        QMLog.add(SharedSnapshot.debugInfo())
        QMLog.flush()
    }

    @MainActor
    private func refresh(_ account: Account) async {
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
        switch outcome {
        case .ok(let u):
            states[account.id] = .ok(u)
            store.saveUsage(account.id, u)
            store.applyAutoName(account, identityName: u.identityName,
                                identityEmail: u.identityEmail)
        case .noCookie, .signedOut: states[account.id] = .needsLogin
        case .failed(let msg): states[account.id] = .failed(msg)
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
        case .needsLogin: return wasLoggedIn ? "登录已过期，点右侧重新登录" : "未登录"
        case .failed(let msg): return "失败：\(msg)"
        case .ok(let u):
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
        let stamp = ISO8601DateFormatter().string(from: Date())
        let body = (["=== \(stamp)"] + lines).joined(separator: "\n")
        try? body.write(to: doc.appendingPathComponent("qmios_debug.txt"),
                        atomically: true, encoding: .utf8)
        lines = []
    }
}
