// QuotaMeter iOS — snapshot shared between the app and the widget
// through the App Group container. Compiled into both targets.
//
// Group id resolution (v0.4.3, evidence-driven): on device, no file
// ever landed in the granted group container, so the old
// ALTAppGroups-or-literal resolution was not reaching the group
// AltStore actually granted ("<literal>.<TEAMID>"). Resolution now
// tries, in order: ALTAppGroups as [String], ALTAppGroups as
// String, and finally the embedded provisioning profile — the
// authoritative record of the application-groups entitlement the
// system enforces. The result is cached per process.
import Foundation

struct SnapshotAccount: Codable {
    /// Account id (a1...) for widget row deep links
    /// (v0.10.3); optional so snapshots written by older
    /// versions still decode.
    var id: String?
    var name: String
    var percentUsed: Double?
    var resetsAt: Double?
    var topupText: String?
    var topupUsedPct: Double?
    var topupLeftShort: String?
    var todayUSD: Double?
    var todayPct: Double?
    var todayPoolTokens: Double?
}

struct QuotaSnapshot: Codable {
    var accounts: [SnapshotAccount]
    var updatedAt: Double
    var todayTotalUSD: Double?
    var last7USD: [Double]?
}

enum SharedSnapshot {
    static let literalGroup = "group.example.app"
    private static let fileName = "quota_snapshot.json"

    private static let cachedGroupID: String = resolveGroupID()

    static func groupID() -> String { cachedGroupID }

    private static func resolveGroupID() -> String {
        if let groups = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? [String],
           let first = groups.first, !first.isEmpty {
            return first
        }
        if let group = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups") as? String,
           !group.isEmpty {
            return group
        }
        if let granted = groupFromProvisioningProfile() {
            return granted
        }
        return literalGroup
    }

    private static func groupFromProvisioningProfile() -> String? {
        guard let path = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision"),
              let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
              let start = data.range(of: Data("<?xml".utf8)),
              let end = data.range(of: Data("</plist>".utf8)) else { return nil }
        let xml = data[start.lowerBound..<end.upperBound]
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let ent = plist["Entitlements"] as? [String: Any],
              let groups = ent["com.apple.security.application-groups"] as? [String],
              let first = groups.first, !first.isEmpty else { return nil }
        return first
    }

    static func containerURL() -> URL? {
        FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID())
    }

    /// Returns a short status string (v0.4.5: the write used to
    /// swallow errors with try?, and the device-side listing could
    /// not confirm the file ever landed — log the real outcome).
    static func write(_ snapshot: QuotaSnapshot) -> String {
        guard let dir = containerURL() else { return "no-container" }
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: dir.appendingPathComponent(fileName), options: .atomic)
            return "ok"
        } catch {
            return "err:\(error.localizedDescription)"
        }
    }

    /// Widget launch probe (v0.4.9): the widget process appends a
    /// line every time the system wakes it (provider init /
    /// snapshot / timeline). If this file never appears, the
    /// extension is never launched — a signing/host refusal, not
    /// a content problem. The app reads it into its bundle dump.
    static func probeMark(_ what: String) {
        guard let dir = containerURL() else { return }
        let url = dir.appendingPathComponent("widget_probe.txt")
        let line = "\(what) \(ISO8601DateFormatter().string(from: Date()))\n"
        guard let data = line.data(using: .utf8) else { return }
        if FileManager.default.fileExists(atPath: url.path) {
            if let h = try? FileHandle(forWritingTo: url) {
                h.seekToEndOfFile(); h.write(data); try? h.close()
            }
        } else {
            try? data.write(to: url)
        }
    }

    static func probeText() -> String? {
        guard let dir = containerURL(),
              let data = try? Data(contentsOf: dir.appendingPathComponent("widget_probe.txt")),
              let s = String(data: data, encoding: .utf8) else { return nil }
        return s
    }

    static func read() -> QuotaSnapshot? {
        guard let dir = containerURL(),
              let data = try? Data(contentsOf: dir.appendingPathComponent(fileName)) else { return nil }
        return try? JSONDecoder().decode(QuotaSnapshot.self, from: data)
    }

    /// One-line state dump for the app's Documents/qmios_debug.txt.
    static func debugInfo() -> String {
        let raw = Bundle.main.object(forInfoDictionaryKey: "ALTAppGroups")
        let rawDesc = raw.map { "\(type(of: $0)):\($0)" } ?? "nil"
        let profile = Bundle.main.path(forResource: "embedded", ofType: "mobileprovision") != nil
        return "group=\(groupID()) container=\(containerURL() != nil) altGroups=\(rawDesc) profile=\(profile)"
    }
}
