// QuotaMeter iOS — WidgetKit extension. Reads the snapshot the
// app writes into the shared App Group container after each
// refresh; never fetches on its own. Timeline reloads are driven
// by the app (WidgetCenter) plus a fallback entry at the next
// reset / one hour. Honest staleness: the widget shows 更新于.
import WidgetKit
import SwiftUI

@main
struct QuotaWidgetBundle: WidgetBundle {
    init() { SharedSnapshot.probeMark("bundle-init") }

    var body: some Widget {
        QuotaWidget()
    }
}

struct QuotaWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "QuotaWidget", provider: Provider()) { entry in
            WidgetView(entry: entry)
        }
        .configurationDisplayName("额度")
        .description("Muse 各账号剩余额度与重置倒计时")
        .supportedFamilies([.systemSmall, .systemMedium,
                            .accessoryCircular, .accessoryRectangular, .accessoryInline])
    }
}

struct Entry: TimelineEntry {
    let date: Date
    let snapshot: QuotaSnapshot?
}

struct Provider: TimelineProvider {
    init() { SharedSnapshot.probeMark("provider-init") }

    func placeholder(in context: Context) -> Entry {
        Entry(date: Date(), snapshot: QuotaSnapshot(accounts: [
            SnapshotAccount(name: "示例账号", percentUsed: 30, resetsAt: nil, topupText: nil),
        ], updatedAt: Date().timeIntervalSince1970))
    }

    func getSnapshot(in context: Context, completion: @escaping (Entry) -> Void) {
        SharedSnapshot.probeMark("getSnapshot")
        completion(Entry(date: Date(), snapshot: SharedSnapshot.read()))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<Entry>) -> Void) {
        SharedSnapshot.probeMark("getTimeline")
        let snap = SharedSnapshot.read()
        let now = Date()
        var next = now.addingTimeInterval(3600)
        if let snap = snap {
            for a in snap.accounts {
                if let r = a.resetsAt {
                    let d = Date(timeIntervalSince1970: r)
                    if d > now && d < next { next = d }
                }
            }
        }
        let timeline = Timeline(entries: [Entry(date: now, snapshot: snap)],
                                policy: .after(next))
        completion(timeline)
    }
}

private func countdownText(_ epoch: Double) -> String {
    let secs = max(0, Int(epoch - Date().timeIntervalSince1970))
    let d = secs / 86400, h = (secs % 86400) / 3600, m = (secs % 3600) / 60
    if d > 0 { return "\(d)天\(h)小时" }
    if h > 0 { return "\(h)小时\(m)分" }
    return "\(m)分"
}

struct WidgetView: View {
    @Environment(\.widgetFamily) var family
    let entry: Entry

    var body: some View {
        Group {
            content
        }
        .widgetURL(URL(string: "quotameter://home"))
        .containerBackground(for: .widget) {
            Color(.systemBackground)
        }
    }

    @ViewBuilder
    private var content: some View {
        if let snap = entry.snapshot, !snap.accounts.isEmpty {
            switch family {
            case .systemSmall:
                SmallView(account: snap.accounts[0], updatedAt: snap.updatedAt)
            case .accessoryCircular:
                CircularView(account: snap.accounts[0])
            case .accessoryRectangular:
                RectangularView(snapshot: snap)
            case .accessoryInline:
                InlineView(account: snap.accounts[0])
            default:
                MediumView(snapshot: snap)
            }
        } else if family == .accessoryInline {
            Text("额度待刷新")
        } else if family == .accessoryCircular {
            Image(systemName: "gauge.medium")
        } else {
            Text("打开「额度环」刷新一次")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding()
        }
    }
}

// MARK: segmented visuals (the "sleep ring" language, v0.6.2)

private struct SegmentedRing: View {
    let fraction: Double   // filled share (remaining quota)
    var segments: Int = 28
    var thickness: CGFloat = 4
    var segLen: CGFloat = 9
    var tint: Color = .accentColor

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
    var tint: Color = .accentColor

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

// What a slot shows: the weekly quota — or, once the week is
// used up and a top-up pool exists, the POOL in the same slot
// (v0.7.1, the user's design: switch, don't add a second line).
private struct DisplayState {
    var fraction: Double
    var bigNumber: Int
    var isPool: Bool
    var tail: String
}

private func displayState(for a: SnapshotAccount) -> DisplayState? {
    guard let p = a.percentUsed else { return nil }
    if p >= 100, let usedPct = a.topupUsedPct {
        let poolLeft = max(0, 100 - usedPct)
        return DisplayState(fraction: poolLeft / 100,
                            bigNumber: Int(poolLeft.rounded()),
                            isPool: true,
                            tail: a.resetsAt.map { "恢复" + countdownText($0) } ?? "额外额度")
    }
    let remaining = max(0, 100 - p)
    return DisplayState(fraction: remaining / 100,
                        bigNumber: Int(remaining.rounded()),
                        isPool: false,
                        tail: a.resetsAt.map(countdownText) ?? "")
}

private struct SmallView: View {
    let account: SnapshotAccount
    let updatedAt: Double

    var body: some View {
        VStack(spacing: 5) {
            Text(account.name).font(.headline).lineLimit(1)
            if let d = displayState(for: account) {
                SegmentedRing(fraction: d.fraction, segments: 32,
                              thickness: 4.5, segLen: 11,
                              tint: d.isPool ? .purple : .accentColor)
                    .frame(width: 92, height: 92)
                    .overlay {
                        VStack(spacing: 0) {
                            Text("\(d.bigNumber)")
                                .font(.system(size: 24, weight: .bold))
                            Text(d.isPool ? "池剩余%" : "剩余%")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                if d.isPool {
                    Text("额外额度" + (account.topupLeftShort.map { " \($0)" } ?? "")
                         + (account.resetsAt.map { " · 周额度" + countdownText($0) + "后恢复" } ?? ""))
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                        .minimumScaleFactor(0.7)
                } else if let r = account.resetsAt {
                    Text(countdownText(r) + "后重置")
                        .font(.caption).foregroundStyle(.secondary)
                }
            } else {
                Text("未登录").foregroundStyle(.secondary)
                    .frame(height: 92)
            }
            if let t = account.todayUSD {
                Text("今日约 $\(String(format: "%.2f", t))")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Text("更新于 " + Date(timeIntervalSince1970: updatedAt)
                .formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(4)
    }
}

private struct MediumView: View {
    let snapshot: QuotaSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let total = snapshot.todayTotalUSD {
                Text("今日约 $\(String(format: "%.2f", total))")
                    .font(.caption).fontWeight(.semibold)
            }
            ForEach(snapshot.accounts.prefix(5), id: \.name) { a in
                // v0.10.3: each medium row deep-links into that
                // account's web window; the widget-level URL
                // (home) covers taps outside rows and every
                // other family.
                Link(destination: URL(string: a.id.map { "quotameter://account/\($0)" }
                                      ?? "quotameter://home")!) {
                HStack(spacing: 8) {
                    Text(a.name).font(.caption).fontWeight(.medium)
                        .lineLimit(1).frame(width: 52, alignment: .leading)
                    if let d = displayState(for: a) {
                        SegmentedBar(fraction: d.fraction,
                                     tint: d.isPool ? .purple : .accentColor)
                        Text("\(d.bigNumber)%")
                            .font(.caption).fontWeight(.semibold)
                            .frame(width: 36, alignment: .trailing)
                        Text(d.tail)
                            .font(.caption2).foregroundStyle(.secondary)
                            .lineLimit(1)
                            .frame(width: 84, alignment: .trailing)
                    } else {
                        Text("未登录").font(.caption2).foregroundStyle(.secondary)
                        Spacer()
                    }
                }
                .frame(maxHeight: .infinity)
                }
            }
            Text("更新于 " + Date(timeIntervalSince1970: snapshot.updatedAt)
                .formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.tertiary)
        }
        .padding(4)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

// MARK: lock screen (accessory) views

private struct CircularView: View {
    let account: SnapshotAccount
    var body: some View {
        if let d = displayState(for: account) {
            SegmentedRing(fraction: d.fraction, segments: 18,
                          thickness: 3.6, segLen: 8, tint: .primary)
                .overlay {
                    VStack(spacing: 0) {
                        Text("\(d.bigNumber)")
                            .font(.system(size: 14, weight: .bold))
                        Text(String(account.name.suffix(1)))
                            .font(.system(size: 8))
                            .foregroundStyle(.secondary)
                    }
                }
        } else {
            Image(systemName: "gauge.medium")
        }
    }
}

private struct RectangularView: View {
    let snapshot: QuotaSnapshot
    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            ForEach(snapshot.accounts.prefix(2), id: \.name) { a in
                HStack(spacing: 5) {
                    Text(a.name).fontWeight(.semibold).lineLimit(1)
                        .frame(width: 40, alignment: .leading)
                    if let d = displayState(for: a) {
                        SegmentedBar(fraction: d.fraction,
                                     segments: 10, height: 6, tint: .primary)
                        Text("\(d.bigNumber)%")
                    } else {
                        Text("未登录").foregroundStyle(.secondary)
                    }
                }
                .font(.caption)
            }
            Text("更新于 " + Date(timeIntervalSince1970: snapshot.updatedAt)
                .formatted(date: .omitted, time: .shortened))
                .font(.caption2).foregroundStyle(.secondary)
        }
    }
}

private struct InlineView: View {
    let account: SnapshotAccount
    var body: some View {
        if let d = displayState(for: account) {
            if d.isPool {
                Text("\(account.name) 额外额度剩\(d.bigNumber)%")
            } else if let r = account.resetsAt {
                Text("\(account.name) 剩\(d.bigNumber)% · \(countdownText(r))后重置")
            } else {
                Text("\(account.name) 剩\(d.bigNumber)%")
            }
        } else {
            Text("\(account.name) 未登录")
        }
    }
}


