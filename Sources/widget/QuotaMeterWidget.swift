import WidgetKit
import SwiftUI
import Foundation
import AppIntents
import CoreFoundation

// QuotaMeter desktop widget (dev88): quota + usage at a glance.
// Reads the snapshot the app writes into the App Group container
// after each fetch; never fetches on its own. Visual language
// matches the iOS widget (segmented ring/bar, identity palette,
// pool takeover in purple) — with the dev87 lesson applied:
// pool mode still shows when the weekly quota comes back.

private struct Strings {
    let lang: String
    func t(_ zh: String, _ en: String, _ ja: String) -> String {
        switch lang {
        case "en": return en
        case "ja": return ja
        default: return zh
        }
    }
    var remaining: String { t("剩余%", "left %", "残り%") }
    var poolRemaining: String { t("池剩余%", "pool %", "プール残り%") }
    var today: String { t("今日", "Today", "今日") }
    var todayTotal: String { t("今日合计", "Today total", "今日合計") }
    var updated: String { t("更新于", "Updated", "更新") }
    var notLoggedIn: String { t("未登录", "Signed out", "未ログイン") }
    var openApp: String { t("打开「额度环」刷新一次", "Open QuotaMeter to refresh", "QuotaMeter を開いて更新") }
    var weeklyBack: String { t("周额度恢复", "Weekly back in", "週枠回復まで") }
    var resetsIn: String { t("后重置", "to reset", "でリセット") }
    var pool: String { t("额外池", "Pool", "プール") }
    var dailyCost: String { t("每日金额", "Daily cost", "日別金額") }
    var refresh: String { t("刷新用量", "Refresh usage", "使用量を更新") }
}

private let palette: [Color] = [.blue, .purple, .orange, .green, .red, .teal, .pink, .indigo]

// Deep links (dev90): the whole widget lands on the usage page;
// account rows in medium/large land on the accounts page. The
// refresh button is an interactive-widget intent: it cannot
// fetch (no login state in the extension), so it leaves a
// marker in the App Group container and posts a Darwin
// notification; the resident app performs the fetch, rewrites
// the snapshot and reloads timelines.
private let usageURL = URL(string: "quotameter://usage")!
private let accountsURL = URL(string: "quotameter://accounts")!

struct RefreshQuotaIntent: AppIntent {
    static var title: LocalizedStringResource = "刷新用量"
    static var description = IntentDescription("让额度环重新取数并更新小组件")

    func perform() async throws -> some IntentResult {
        QMWidgetRefreshRequest.write(source: "widget")
        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(rawValue: qmWidgetRefreshDarwinName as CFString),
            nil, nil, true)
        return .result()
    }
}

private struct RefreshButton: View {
    let s: Strings

    var body: some View {
        Button(intent: RefreshQuotaIntent()) {
            Image(systemName: "arrow.clockwise")
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.secondary)
                .frame(width: 24, height: 24)
                .background(Color.secondary.opacity(0.14), in: Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(s.refresh)
    }
}
private func accountColor(_ a: QMWidgetSnapshot.Account) -> Color {
    palette[((a.colorIndex % palette.count) + palette.count) % palette.count]
}

private func countdown(_ epoch: Double) -> String {
    let secs = max(0, Int(epoch - Date().timeIntervalSince1970))
    let d = secs / 86400, h = (secs % 86400) / 3600, m = (secs % 3600) / 60
    if d > 0 { return "\(d)d\(h)h" }
    if h > 0 { return "\(h)h\(m)m" }
    return "\(m)m"
}

private func money(_ v: Double) -> String { String(format: "$%.2f", v) }

private func poolTokens(_ n: Double) -> String {
    if n >= 1_000_000_000 { return String(format: "%.2fB", n / 1e9) }
    if n >= 1_000_000 { return String(format: "%.0fM", n / 1e6) }
    if n >= 1_000 { return String(format: "%.1fK", n / 1e3) }
    return "\(Int(n))"
}

/// What a slot shows: weekly quota, or the pool once the week
/// is used up (same switch-don't-stack rule as panel/iOS).
private struct DisplayState {
    var fraction: Double
    var bigNumber: Int
    var isPool: Bool
}

private func displayState(for a: QMWidgetSnapshot.Account) -> DisplayState? {
    guard let rem = a.remaining else { return nil }
    if rem <= 0, let usedPct = a.poolUsedPct {
        let poolLeft = max(0, 100 - usedPct)
        return DisplayState(fraction: poolLeft / 100,
                            bigNumber: Int(poolLeft.rounded()), isPool: true)
    }
    return DisplayState(fraction: rem / 100,
                        bigNumber: Int(rem.rounded()), isPool: false)
}

// MARK: segmented visuals (iOS widget language)

private struct SegmentedRing: View {
    let fraction: Double
    var segments: Int = 32
    var thickness: CGFloat = 4.5
    var segLen: CGFloat = 11
    var tint: Color = .teal

    var body: some View {
        GeometryReader { geo in
            let size = min(geo.size.width, geo.size.height)
            let filled = Int((max(0, min(1, fraction)) * Double(segments)).rounded())
            ZStack {
                ForEach(0..<segments, id: \.self) { i in
                    VStack(spacing: 0) {
                        Capsule()
                            .fill(i < filled ? tint : Color.secondary.opacity(0.25))
                            .frame(width: thickness, height: segLen)
                        Spacer(minLength: 0)
                    }
                    .frame(width: size, height: size)
                    .rotationEffect(.degrees(Double(i) / Double(segments) * 360))
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
    }
}

private struct SegmentedBar: View {
    let fraction: Double
    var segments: Int = 18
    var height: CGFloat = 8
    var tint: Color = .teal

    var body: some View {
        let filled = Int((max(0, min(1, fraction)) * Double(segments)).rounded())
        HStack(spacing: 2) {
            ForEach(0..<segments, id: \.self) { i in
                Capsule()
                    .fill(i < filled ? tint : Color.secondary.opacity(0.25))
                    .frame(height: height)
            }
        }
    }
}

// MARK: entry / provider

struct QMEntry: TimelineEntry {
    var date: Date
    var snapshot: QMWidgetSnapshot?
}

struct QMProvider: TimelineProvider {
    func placeholder(in context: Context) -> QMEntry {
        QMEntry(date: Date(), snapshot: QMWidgetSnapshot(
            updatedAt: Date().timeIntervalSince1970, lang: "zh", primaryIndex: 0,
            accounts: [.init(name: "示例账号", remaining: 68, resetsAt: nil,
                             poolLeftTokens: nil, poolUsedPct: nil,
                             todayUSD: 12.34, colorIndex: 0)],
            codexTodayUSD: 4.13, codexTodayTokens: 812_000,
            todayTotalUSD: 16.47, daily: []))
    }

    func getSnapshot(in context: Context, completion: @escaping (QMEntry) -> Void) {
        completion(QMEntry(date: Date(), snapshot: QMWidgetSnapshot.load()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<QMEntry>) -> Void) {
        let snap = QMWidgetSnapshot.load()
        let now = Date()
        var next = now.addingTimeInterval(3600)
        if let snap {
            for a in snap.accounts {
                if let r = a.resetsAt {
                    let d = Date(timeIntervalSince1970: r)
                    if d > now && d < next { next = d }
                }
            }
        }
        completion(Timeline(entries: [QMEntry(date: now, snapshot: snap)],
                            policy: .after(next)))
    }
}

// MARK: views

private struct SmallView: View {
    let snap: QMWidgetSnapshot
    let s: Strings
    var account: QMWidgetSnapshot.Account? {
        snap.accounts.indices.contains(snap.primaryIndex)
            ? snap.accounts[snap.primaryIndex] : snap.accounts.first
    }

    var body: some View {
        VStack(spacing: 4) {
            if let a = account {
                HStack(spacing: 5) {
                    Circle().fill(accountColor(a)).frame(width: 7, height: 7)
                    Text(a.name).font(.headline).lineLimit(1)
                    Spacer(minLength: 0)
                    RefreshButton(s: s)
                }
                if let d = displayState(for: a) {
                    SegmentedRing(fraction: d.fraction,
                                  tint: d.isPool ? .purple : accountColor(a))
                        .frame(width: 84, height: 84)
                        .overlay {
                            VStack(spacing: 0) {
                                Text("\(d.bigNumber)")
                                    .font(.system(size: 24, weight: .bold))
                                Text(d.isPool ? s.poolRemaining : s.remaining)
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    if d.isPool {
                        Text(s.pool + (a.poolLeftTokens.map { " " + poolTokens($0) } ?? "")
                             + (a.resetsAt.map { " · " + s.weeklyBack + " " + countdown($0) } ?? ""))
                            .font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            .minimumScaleFactor(0.8)
                    } else if let r = a.resetsAt {
                        Text(countdown(r) + " " + s.resetsIn)
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Text(s.today + " " + money(a.todayUSD))
                        .font(.caption).fontWeight(.semibold)
                } else {
                    Text(s.notLoggedIn).foregroundStyle(.secondary)
                        .frame(height: 84)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

private struct AccountRow: View {
    let a: QMWidgetSnapshot.Account
    let s: Strings

    var body: some View {
        HStack(spacing: 8) {
            Circle().fill(accountColor(a)).frame(width: 7, height: 7)
            Text(a.name).font(.caption).fontWeight(.medium)
                .lineLimit(1).frame(width: 52, alignment: .leading)
            if let d = displayState(for: a) {
                SegmentedBar(fraction: d.fraction,
                             tint: d.isPool ? .purple : accountColor(a))
                Text("\(d.bigNumber)%")
                    .font(.caption).fontWeight(.semibold)
                    .frame(width: 38, alignment: .trailing)
                Text(tail(d))
                    .font(.caption2).foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(width: 108, alignment: .trailing)
            } else {
                Text(s.notLoggedIn).font(.caption2).foregroundStyle(.secondary)
                Spacer()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    private func tail(_ d: DisplayState) -> String {
        if d.isPool {
            var t = s.pool + (a.poolLeftTokens.map { " " + poolTokens($0) } ?? "")
            if let r = a.resetsAt { t += " · " + countdown(r) }
            return t
        }
        if let r = a.resetsAt { return countdown(r) + " " + s.resetsIn }
        return ""
    }
}

private struct MediumView: View {
    let snap: QMWidgetSnapshot
    let s: Strings

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(s.todayTotal).font(.headline)
                Spacer()
                RefreshButton(s: s)
                Text(money(snap.todayTotalUSD))
                    .font(.headline).fontWeight(.bold)
            }
            ForEach(Array(snap.accounts.prefix(5).enumerated()), id: \.offset) { _, a in
                Link(destination: accountsURL) {
                    AccountRow(a: a, s: s)
                }
                .buttonStyle(.plain)
            }
            Spacer(minLength: 0)
            Text(s.updated + " " + Date(timeIntervalSince1970: snap.updatedAt)
                .formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

private struct DailyChart: View {
    let daily: [QMWidgetSnapshot.Day]
    let s: Strings

    var body: some View {
        let maxTotal = max(daily.map(\.total).max() ?? 0, 0.01)
        VStack(alignment: .leading, spacing: 4) {
            Text(s.dailyCost).font(.caption).fontWeight(.semibold)
                .foregroundStyle(.secondary)
            HStack(alignment: .bottom, spacing: 10) {
                ForEach(Array(daily.enumerated()), id: \.offset) { _, d in
                    VStack(spacing: 3) {
                        Text(money(d.total))
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                            .lineLimit(1)
                        RoundedRectangle(cornerRadius: 3)
                            .fill(Color.purple.opacity(d.day == daily.last?.day ? 1 : 0.65))
                            .frame(height: max(3, 64 * d.total / maxTotal))
                        Text(String(d.day.suffix(5)))
                            .font(.system(size: 9)).foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity)
                }
            }
        }
    }
}

private struct LargeView: View {
    let snap: QMWidgetSnapshot
    let s: Strings

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(s.todayTotal).font(.title3).fontWeight(.semibold)
                Spacer()
                RefreshButton(s: s)
                Text(money(snap.todayTotalUSD))
                    .font(.title3).fontWeight(.bold)
            }
            ForEach(Array(snap.accounts.prefix(5).enumerated()), id: \.offset) { _, a in
                Link(destination: accountsURL) {
                    AccountRow(a: a, s: s)
                }
                .buttonStyle(.plain)
            }
            Divider()
            DailyChart(daily: snap.daily, s: s)
            Spacer(minLength: 0)
            Text(s.updated + " " + Date(timeIntervalSince1970: snap.updatedAt)
                .formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

struct QMWidgetView: View {
    @Environment(\.widgetFamily) var family
    var entry: QMEntry

    var body: some View {
        Group {
            if let snap = entry.snapshot, !snap.accounts.isEmpty {
                let s = Strings(lang: snap.lang)
                switch family {
                case .systemSmall: SmallView(snap: snap, s: s)
                case .systemLarge: LargeView(snap: snap, s: s)
                default: MediumView(snap: snap, s: s)
                }
            } else {
                VStack(spacing: 8) {
                    Text(Strings(lang: "zh").openApp)
                        .font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                    RefreshButton(s: Strings(lang: "zh"))
                }
            }
        }
        .widgetURL(usageURL)
        .containerBackground(.background, for: .widget)
    }
}

struct QuotaMeterWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "QuotaMeterWidget", provider: QMProvider()) { entry in
            QMWidgetView(entry: entry)
        }
        .configurationDisplayName("额度环")
        .description("Muse 各账号额度、额外池与每日用量")
        .supportedFamilies([.systemSmall, .systemMedium, .systemLarge])
    }
}

@main
struct QuotaMeterWidgetBundle: WidgetBundle {
    var body: some Widget { QuotaMeterWidget() }
}
