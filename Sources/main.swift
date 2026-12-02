import AppKit
import ServiceManagement
import UserNotifications
import WebKit
import IOKit
import IOKit.ps
import CoreWLAN

// QuotaMeter: tiny menu bar meter for Codex + Muse (muse.ai) quotas.
// - Muse: POST muse.ai fetchSubscriptionAction with a manually pasted Cookie
//   header (same protocol as the public CodexBar museai plugin, reimplemented).
//   The usage API is percent-only; no absolute Muse token/cost figures exist.
// - Codex: GET chatgpt.com/backend-api/wham/usage + /wham/rate-limit-reset-credits
//   with the Codex CLI OAuth token from ~/.codex/auth.json (read-only).
// - Codex token/cost stats come from local session logs (see stats.swift).
// - Codex item: shows the 5h session window; hovering swaps it to the weekly
//   window (ring + numbers). Panels use bars, and close on any outside click.
// - Notifications: reset credits expiring (3d/1d), any window under 15%,
//   and window resets. Codex panel predicts time-to-exhaustion while active.
// - Muse: several accounts can be monitored (dev43 roster); hovering the
//   M item swaps the ring between accounts, the panel lists both.
// - Conversation shortcuts live in shortcuts.swift (user-picked links).
// - Codex panel can ping with "你好" to anchor each new 5h window early:
//   API first (raw POST /backend-api/codex/responses with the CLI OAuth
//   token and the cheapest catalog model, ~16 tokens), falling back to
//   codex exec resume into a chosen thread. Weekly remaining under 10%
//   skips the auto ping.
// Secrets are never logged. The Muse cookie lives only in UserDefaults.

let kCookieKey = "qm_cookie"
/// The subscription server-action ID belongs to the site's
/// current deploy, not to any account's session: it is shared by
/// all clients and validated on every use (a stale ID answers
/// 404 "server action not found", which clears and rediscovers).
/// Cookie changes therefore must NOT clear it — dev49 removed
/// three such clears after one account's Chrome import wiped the
/// cache and every account's rediscovery failed at once
/// (2026-11-15 01:37, site had moved to immutable chunk paths).
let kActionKey = "qm_action_id"
let kCookie2Key = "qm_cookie2"
let kCookieMode1Key = "qm_cookie_mode1"
let kCookieMode2Key = "qm_cookie_mode2"
let kChromeProfile1Key = "qm_chrome_profile1"
let kChromeProfile2Key = "qm_chrome_profile2"

// MARK: - Muse account roster (dev43)
//
// Through dev42 the app had exactly two hard-coded Muse slots.
// dev43 makes the roster a list: the roster itself (account ids +
// web-store UUIDs) lives in qm_accounts_v3, and every per-account
// setting lives under a key derived from the account id. First
// launch migrates the two legacy slots as accounts a1/a2, COPYING
// their legacy values into the new keys; the legacy keys are left
// untouched, so rolling back to dev42 loses nothing.
struct QMClaudeAccount { let id: String; var storeID: String }

private let kAccountsKey = "qm_accounts_v3"
private var claudeAccountsCache: [QMClaudeAccount]?

func claudeAccounts() -> [QMClaudeAccount] {
    if let c = claudeAccountsCache { return c }
    let d = UserDefaults.standard
    if let data = d.data(forKey: kAccountsKey),
       let raw = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] {
        let list = raw.compactMap { r -> QMClaudeAccount? in
            guard let id = r["id"], let store = r["store"] else { return nil }
            return QMClaudeAccount(id: id, storeID: store)
        }
        if !list.isEmpty { claudeAccountsCache = list; return list }
    }
    // Migration from the two legacy slots (values copied, not moved).
    func legacyStoreID(_ key: String) -> String {
        if let v = d.string(forKey: key), UUID(uuidString: v) != nil { return v }
        return UUID().uuidString
    }
    let list = [QMClaudeAccount(id: "a1", storeID: legacyStoreID("qm_webstore_1")),
                QMClaudeAccount(id: "a2", storeID: legacyStoreID("qm_webstore_2"))]
    saveClaudeAccounts(list)
    func copyValue(_ legacy: String, _ new: String) {
        if d.object(forKey: new) == nil, let v = d.object(forKey: legacy) { d.set(v, forKey: new) }
    }
    copyValue(kCookieKey, claudeCookieKey("a1")); copyValue(kCookie2Key, claudeCookieKey("a2"))
    copyValue(kCookieMode1Key, "qm_cookie_mode_a1"); copyValue(kCookieMode2Key, "qm_cookie_mode_a2")
    copyValue(kChromeProfile1Key, "qm_chrome_profile_a1"); copyValue(kChromeProfile2Key, "qm_chrome_profile_a2")
    copyValue("qm_claude_name1", "qm_claude_name_a1"); copyValue("qm_claude_name2", "qm_claude_name_a2")
    copyValue("qm_claude_surface1", "qm_claude_surface_a1"); copyValue("qm_claude_surface2", "qm_claude_surface_a2")
    copyValue("qm_claude_links1", "qm_claude_links_a1"); copyValue("qm_claude_links2", "qm_claude_links_a2")
    logLine("accounts migrated: \(list.count) (legacy keys kept)")
    return list
}

func saveClaudeAccounts(_ list: [QMClaudeAccount]) {
    let raw = list.map { ["id": $0.id, "store": $0.storeID] }
    if let data = try? JSONSerialization.data(withJSONObject: raw) {
        UserDefaults.standard.set(data, forKey: kAccountsKey)
    }
    claudeAccountsCache = list
}

func claudeCookieKey(_ id: String) -> String { "qm_cookie_" + id }

func claudeAccountID(at index: Int) -> String? {
    let list = claudeAccounts()
    return list.indices.contains(index) ? list[index].id : nil
}

/// Cookie source for a Muse account: "manual" (default, pasted
/// by hand), "auto" (imported from Chrome on auth failure or on
/// demand — CodexBar's Automatic mode, which the first build
/// skipped; see cookieimport.swift), or "web" (dev43: the account
/// lives in its own web window; the fetch cookie is harvested from
/// that window's data store, so no browser profile is involved).
func claudeCookieMode(_ slot: Int) -> String {
    guard let id = claudeAccountID(at: slot) else { return "manual" }
    return UserDefaults.standard.string(forKey: "qm_cookie_mode_" + id) ?? "manual"
}

/// The Chrome profile folder an account's Automatic mode reads from.
func claudeChromeProfile(_ slot: Int) -> String? {
    guard let id = claudeAccountID(at: slot) else { return nil }
    let v = UserDefaults.standard.string(forKey: "qm_chrome_profile_" + id)
    return (v?.isEmpty == false) ? v : nil
}
let kUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/143.0.0.0 Safari/537.36"
/// dev40: the web window poses as Safari. Under the Chrome UA,
/// muse.ai serves spaces a data:-document bootstrap whose blob:
/// document has an opaque origin (blob:null/...) and never loads
/// in WKWebView — the CVM handshake times out (probe, 2026-11-12).
/// Under the Safari UA the bundle arrives directly as a
/// blob:https://muse.ai document and loads fine.
let kSafariUA = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/26.0 Safari/605.1.15"
let kOrigin = "https://muse.ai"
/// Account identity colours by roster position (dev43: was just
/// blue/purple for the two hard-coded slots).
let kClaudePalette: [NSColor] = [.systemBlue, .systemPurple, .systemOrange, .systemGreen,
                                 .systemRed, .systemTeal, .systemPink, .systemIndigo]

func logLine(_ s: String) {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    let file = dir.appendingPathComponent("quotameter.log")
    let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd HH:mm:ss"
    let line = "[\(df.string(from: Date()))] \(s)\n"
    if let h = try? FileHandle(forWritingTo: file) {
        h.seekToEndOfFile(); h.write(line.data(using: .utf8)!); try? h.close()
    } else {
        try? line.write(to: file, atomically: true, encoding: .utf8)
    }
}

// Keep the app log bounded (dev61): at launch, if it passed 2 MB,
// roll it to quotameter.log.old (one generation). Launch-only check,
// so logLine itself stays exactly as cheap as before.
func rotateLogIfNeeded() {
    let dir = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs")
    let file = dir.appendingPathComponent("quotameter.log")
    let old = dir.appendingPathComponent("quotameter.log.old")
    let size = (try? FileManager.default.attributesOfItem(atPath: file.path))?[.size] as? Int ?? 0
    if size > 2_000_000 {
        try? FileManager.default.removeItem(at: old)
        try? FileManager.default.moveItem(at: file, to: old)
    }
}

func regexFirst(_ pattern: String, in text: String) -> [String]? {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return nil }
    let range = NSRange(text.startIndex..., in: text)
    guard let m = re.firstMatch(in: text, range: range) else { return nil }
    var groups: [String] = []
    for i in 0..<m.numberOfRanges {
        if let r = Range(m.range(at: i), in: text) { groups.append(String(text[r])) } else { groups.append("") }
    }
    return groups
}

func regexAll(_ pattern: String, in text: String) -> [String] {
    guard let re = try? NSRegularExpression(pattern: pattern) else { return [] }
    let range = NSRange(text.startIndex..., in: text)
    return re.matches(in: text, range: range).compactMap { m in
        Range(m.range, in: text).map { String(text[$0]) }
    }
}

func numVal(_ v: Any?) -> Double? {
    if let n = v as? NSNumber { return n.doubleValue }
    if let d = v as? Double { return d }
    if let i = v as? Int { return Double(i) }
    return nil
}

func parseDateVal(_ v: Any?) -> Date? {
    if let n = numVal(v) { return Date(timeIntervalSince1970: n) }
    if let s = v as? String {
        let f1 = ISO8601DateFormatter(); f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: s) { return d }
        let f2 = ISO8601DateFormatter(); f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: s)
    }
    return nil
}

func compactCountdown(_ interval: TimeInterval) -> String {
    if interval <= 0 { return "0m" }
    let totalMin = Int(interval) / 60
    let d = totalMin / 1440, h = (totalMin % 1440) / 60, m = totalMin % 60
    if d > 0 { return "\(d)d\(h)h" }
    if h > 0 { return "\(h)h\(m)m" }
    return "\(m)m"
}

func fmtTokens(_ n: Int) -> String {
    if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1e9) }
    if n >= 1_000_000 { return String(format: "%.0fM", Double(n) / 1e6) }
    if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1e3) }
    return "\(n)"
}

func fmtMoney(_ v: Double) -> String { String(format: "$%.2f", v) }

/// Top-up pool sizes: Chinese renders in 亿, other languages via fmtTokens.
/// Panel-grade pool figure. The coarse 亿 rounding hides real
/// movement (a million tokens is only 0.01 亿), so after a click —
/// in the panel — the pool shows 亿 to 4 decimals (10k-token
/// granularity, trailing zeros trimmed); other languages get the
/// grouped integer. The menu bar keeps the coarse form.
func fmtPoolPrecise(_ v: Double) -> String {
    if currentLang == .zh, v >= 100_000_000 {
        var t = String(format: "%.4f", v / 100_000_000)
        while t.hasSuffix("0") { t.removeLast() }
        if t.hasSuffix(".") { t.removeLast() }
        return t + " 亿"
    }
    if currentLang != .zh {
        let nf = NumberFormatter()
        nf.numberStyle = .decimal
        nf.locale = currentLocale
        if let g = nf.string(from: NSNumber(value: Int64(v))) { return g }
    }
    return fmtPoolTokens(v)
}

func fmtPoolTokens(_ v: Double) -> String {
    if currentLang == .zh, v >= 100_000_000 {
        let y = v / 100_000_000
        return (y == y.rounded() ? String(format: "%.0f", y) : String(format: "%.1f", y)) + " 亿"
    }
    return fmtTokens(Int(v))
}

func fmtReset(_ date: Date) -> String {
    let df = DateFormatter()
    df.locale = currentLocale; df.dateFormat = Calendar.current.isDateInToday(date) ? "HH:mm" : L("M月d日 HH:mm")
    return df.string(from: date)
}

func fmtDay(_ date: Date) -> String {
    let df = DateFormatter(); df.locale = currentLocale; df.dateFormat = L("M月d日")
    return df.string(from: date)
}

/// The original app icon for a bundle id, menu-bar sized. Falls back to a
/// tinted symbol when the app is not installed.
func appIconImage(bundleIds: [String], fallbackSymbol: String) -> NSImage {
    for bid in bundleIds {
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bid) {
            let icon = (NSWorkspace.shared.icon(forFile: url.path).copy() as? NSImage)
                ?? NSWorkspace.shared.icon(forFile: url.path)
            return icon
        }
    }
    if let s = ringSymbolImage(fallbackSymbol, pointSize: 14, color: .labelColor) { return s }
    return NSImage()
}

/// The menu-bar look: the original app icon clipped into the middle of
/// the remaining-amount ring. The icon is a full-colour image, so it reads
/// as a separate layer from the thin arc instead of blurring into it the
/// way a line-glyph did.
func ringIconImage(remaining: Double?, icon: NSImage, badge: (ch: String, color: NSColor)? = nil) -> NSImage {
    let size: CGFloat = 22
    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { _ in
        let center = NSPoint(x: size / 2, y: size / 2)
        let lw: CGFloat = 2.2
        let radius = size / 2 - lw / 2 - 0.5
        let track = NSBezierPath()
        track.appendArc(withCenter: center, radius: radius, startAngle: 0, endAngle: 360)
        track.lineWidth = lw
        NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setStroke()
        track.stroke()
        if let r = remaining {
            let frac = max(0, min(1, r / 100))
            if frac > 0 {
                let arc = NSBezierPath()
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - 360 * frac, clockwise: true)
                arc.lineWidth = lw
                arc.lineCapStyle = .round
                (frac < 0.10 ? NSColor.systemRed : (frac < 0.25 ? NSColor.systemOrange : NSColor.systemTeal)).setStroke()
                arc.stroke()
            }
        }
        let d: CGFloat = 13
        let rect = NSRect(x: center.x - d / 2, y: center.y - d / 2, width: d, height: d)
        NSGraphicsContext.saveGraphicsState()
        NSBezierPath(ovalIn: rect).addClip()
        icon.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
        NSGraphicsContext.restoreGraphicsState()
        if let badge {
            // Account badge: a coloured disc with the account's
            // initial, pinned to the icon's bottom-right corner —
            // the universal "this is an account" marker, so the
            // title no longer needs a name prefix.
            let bd: CGFloat = 10.5
            let brect = NSRect(x: size - bd - 0.5, y: 0.5, width: bd, height: bd)
            badge.color.setFill()
            NSBezierPath(ovalIn: brect).fill()
            NSColor.white.withAlphaComponent(0.9).setStroke()
            let ringB = NSBezierPath(ovalIn: brect.insetBy(dx: 0.5, dy: 0.5))
            ringB.lineWidth = 1
            ringB.stroke()
            let ps = NSMutableParagraphStyle(); ps.alignment = .center
            let astr = NSAttributedString(string: badge.ch, attributes: [
                .font: NSFont.systemFont(ofSize: 7, weight: .bold),
                .foregroundColor: NSColor.white, .paragraphStyle: ps])
            let th = astr.size().height
            astr.draw(in: NSRect(x: brect.minX, y: brect.minY + (bd - th) / 2 - 0.5, width: bd, height: th))
        }
        return true
    }
    img.isTemplate = false
    return img
}

/// Tinted SF Symbol glyph drawn in the middle of a menu-bar ring.
func ringSymbolImage(_ name: String, pointSize: CGFloat, color: NSColor) -> NSImage? {
    guard let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) else { return nil }
    let cfg = NSImage.SymbolConfiguration(pointSize: pointSize, weight: .bold)
    guard let sym = base.withSymbolConfiguration(cfg) else { return nil }
    let out = NSImage(size: sym.size, flipped: false) { rect in
        sym.draw(in: rect)
        color.setFill()
        rect.fill(using: .sourceAtop)
        return true
    }
    return out
}

func ringImage(remaining: Double?, symbol: String, size: CGFloat = 16) -> NSImage {
    let img = NSImage(size: NSSize(width: size, height: size), flipped: false) { rect in
        let lineWidth: CGFloat = 2.2
        let inset = lineWidth / 2 + 0.5
        let circleRect = rect.insetBy(dx: inset, dy: inset)
        NSColor.tertiaryLabelColor.setStroke()
        let bg = NSBezierPath(ovalIn: circleRect); bg.lineWidth = lineWidth; bg.stroke()
        if let r = remaining {
            let frac = max(0, min(1, r / 100))
            if frac > 0 {
                let color: NSColor = r < 10 ? .systemRed : (r < 25 ? .systemOrange : .systemTeal)
                color.setStroke()
                let arc = NSBezierPath()
                let center = NSPoint(x: rect.midX, y: rect.midY)
                let radius = (rect.width - lineWidth) / 2 - 0.5
                arc.appendArc(withCenter: center, radius: radius, startAngle: 90, endAngle: 90 - CGFloat(frac) * 360, clockwise: true)
                arc.lineWidth = lineWidth
                arc.lineCapStyle = .round
                arc.stroke()
            }
        }
        if let s = ringSymbolImage(symbol, pointSize: size * 0.52, color: .labelColor) {
            let ts = s.size
            s.draw(in: NSRect(x: rect.midX - ts.width / 2, y: rect.midY - ts.height / 2, width: ts.width, height: ts.height))
        }
        return true
    }
    img.isTemplate = false
    return img
}

// MARK: - Bar UI (popover visualization)

final class BarView: NSView {
    var fraction: Double = 0 { didSet { needsDisplay = true } }
    var tint: NSColor = .systemTeal { didSet { needsDisplay = true } }
    override func draw(_ dirty: NSRect) {
        let r = bounds
        guard r.height > 0 else { return }
        let track = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor.tertiaryLabelColor.setFill(); track.fill()
        let w = r.width * CGFloat(max(0, min(1, fraction)))
        if w > 0.5 {
            let fr = NSRect(x: 0, y: 0, width: max(w, r.height), height: r.height)
            let fill = NSBezierPath(roundedRect: fr, xRadius: r.height / 2, yRadius: r.height / 2)
            tint.setFill(); fill.fill()
        }
    }
}

final class BarRow: NSView {
    private let titleL = NSTextField(labelWithString: "")
    private let pctL = NSTextField(labelWithString: "")
    private let bar = BarView()
    private let subL = NSTextField(labelWithString: "")
    init(width: CGFloat = 252) {
        super.init(frame: .zero)
        titleL.font = .systemFont(ofSize: 11.5, weight: .medium)
        pctL.font = .monospacedDigitSystemFont(ofSize: 15.5, weight: .semibold)
        pctL.alignment = .right
        subL.font = .systemFont(ofSize: 10.5)
        subL.textColor = .secondaryLabelColor
        for v in [titleL, pctL, bar, subL] {
            v.translatesAutoresizingMaskIntoConstraints = false
            addSubview(v)
        }
        NSLayoutConstraint.activate([
            widthAnchor.constraint(equalToConstant: width),
            titleL.leadingAnchor.constraint(equalTo: leadingAnchor),
            titleL.topAnchor.constraint(equalTo: topAnchor),
            pctL.trailingAnchor.constraint(equalTo: trailingAnchor),
            pctL.topAnchor.constraint(equalTo: topAnchor),
            pctL.leadingAnchor.constraint(greaterThanOrEqualTo: titleL.trailingAnchor, constant: 8),
            bar.leadingAnchor.constraint(equalTo: leadingAnchor),
            bar.trailingAnchor.constraint(equalTo: trailingAnchor),
            bar.topAnchor.constraint(equalTo: titleL.bottomAnchor, constant: 9),
            bar.heightAnchor.constraint(equalToConstant: 6),
            subL.leadingAnchor.constraint(equalTo: leadingAnchor),
            subL.trailingAnchor.constraint(equalTo: trailingAnchor),
            subL.topAnchor.constraint(equalTo: bar.bottomAnchor, constant: 3),
            subL.bottomAnchor.constraint(equalTo: bottomAnchor),
        ])
    }
    required init?(coder: NSCoder) { fatalError() }
    func setData(title: String, remaining: Double?, sub: String, dot: NSColor? = nil) {
        if let dot {
            let s = NSMutableAttributedString(string: "● ", attributes: [
                .font: NSFont.systemFont(ofSize: 9, weight: .medium), .foregroundColor: dot])
            s.append(NSAttributedString(string: title, attributes: [
                .font: NSFont.systemFont(ofSize: 11.5, weight: .medium), .foregroundColor: NSColor.labelColor]))
            titleL.attributedStringValue = s
        } else {
            titleL.stringValue = title
        }
        if let r = remaining {
            pctL.stringValue = "\(Int(r.rounded()))%"
            bar.fraction = r / 100
            bar.tint = r < 10 ? .systemRed : (r < 25 ? .systemOrange : .systemTeal)
        } else {
            pctL.stringValue = "--"
            bar.fraction = 0
        }
        subL.stringValue = sub
    }
}

// Brightness follow bar (dev65; restyled dev66 to replicate the
// Control Center Displays module in the user's screenshot): a
// frosted-glass card (the panel's content view is a visual-effect
// view) carrying the display's name and a thick capsule slider --
// white fill whose rounded end is the thumb, translucent
// remainder, sun glyphs at both ends. This view draws only the
// title and the slider; the card itself is the effect view.
final class BrightBarView: NSView {
    var value: Float = 0 { didSet { needsDisplay = true } }
    var title: String = "" { didSet { needsDisplay = true } }
    override func draw(_ dirty: NSRect) {
        if !title.isEmpty {
            let attrs: [NSAttributedString.Key: Any] = [
                .font: NSFont.systemFont(ofSize: 14.5, weight: .semibold),
                .foregroundColor: NSColor.white,
            ]
            NSAttributedString(string: title, attributes: attrs).draw(at: NSPoint(x: 14, y: bounds.maxY - 22))
        }
        let cy: CGFloat = 21
        // Symbol-configuration rendering (dev67): drawing a raw
        // symbol image into a fixed rect shrinks the glyph inside
        // its padding; configuring the point size and drawing at
        // natural size matches how the system itself renders them
        // in Control Center.
        func sun(_ name: String, _ pt: CGFloat, _ cx: CGFloat) {
            let cfg = NSImage.SymbolConfiguration(pointSize: pt, weight: .regular, scale: .large)
            guard let img = NSImage(systemSymbolName: name, accessibilityDescription: nil)?.withSymbolConfiguration(cfg) else { return }
            let sz = img.size
            let r = NSRect(x: cx - sz.width / 2, y: cy - sz.height / 2, width: sz.width, height: sz.height)
            img.draw(in: r)
            NSColor.white.setFill()
            r.fill(using: .sourceAtop)
        }
        sun("sun.min.fill", 12, 24)
        sun("sun.max.fill", 16, bounds.maxX - 33)
        // Thin track (dev68): the menu-bar Display module in the
        // user's screenshot uses a slim 6 pt slider -- white fill,
        // translucent remainder, no capsule thumb. (The thick
        // capsule in the expanded Displays module was the wrong
        // reference surface.)
        let tx0: CGFloat = 45, tx1: CGFloat = bounds.maxX - 48
        let trackRect = NSRect(x: tx0, y: cy - 2.25, width: tx1 - tx0, height: 4.5)
        NSColor.white.withAlphaComponent(0.35).setFill()
        NSBezierPath(roundedRect: trackRect, xRadius: 2.25, yRadius: 2.25).fill()
        let v = CGFloat(max(0, min(1, value)))
        let fw = (tx1 - tx0) * v
        if fw > 1 {
            let fr = NSRect(x: tx0, y: cy - 2.25, width: max(fw, 4.5), height: 4.5)
            NSColor.white.withAlphaComponent(0.95).setFill()
            NSBezierPath(roundedRect: fr, xRadius: 2.25, yRadius: 2.25).fill()
        }
    }
}

final class HoverTracker: NSResponder {
    var onEnter: (() -> Void)?
    var onExit: (() -> Void)?
    override func mouseEntered(with event: NSEvent) { onEnter?() }
    override func mouseExited(with event: NSEvent) { onExit?() }
}

// MARK: - Muse (muse.ai)

/// Minimal sparkline: a soft-filled polyline, normalized to a fixed
/// ceiling when one is set, otherwise to the series maximum.
final class SparkView: NSView {
    var values: [Double] = [] { didSet { needsDisplay = true } }
    var ceiling: Double? = nil { didSet { needsDisplay = true } }
    var color: NSColor = .systemBlue { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let b = bounds.insetBy(dx: 0.5, dy: 0.5)
        NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setStroke()
        let base = NSBezierPath()
        base.move(to: NSPoint(x: b.minX, y: b.minY))
        base.line(to: NSPoint(x: b.maxX, y: b.minY))
        base.lineWidth = 0.5
        base.stroke()
        guard values.count >= 2 else { return }
        let hi = max(ceiling ?? (values.max() ?? 1), 0.0001)
        let stepX = b.width / CGFloat(values.count - 1)
        let line = NSBezierPath()
        for (i, v) in values.enumerated() {
            let y = b.minY + b.height * CGFloat(min(max(v / hi, 0), 1))
            let p = NSPoint(x: b.minX + stepX * CGFloat(i), y: y)
            if i == 0 { line.move(to: p) } else { line.line(to: p) }
        }
        let fill = line.copy() as! NSBezierPath
        fill.line(to: NSPoint(x: b.maxX, y: b.minY))
        fill.line(to: NSPoint(x: b.minX, y: b.minY))
        fill.close()
        color.withAlphaComponent(0.15).setFill()
        fill.fill()
        color.setStroke()
        line.lineWidth = 1.5
        line.lineJoinStyle = .round
        line.stroke()
    }
}

/// Slim stacked bar at the top of a Top-5 column: segments are shares of
/// the column's real total, the empty track is the rest. No text needed.
final class ShareStripView: NSView {
    var segments: [(frac: Double, color: NSColor)] = [] { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let r = bounds
        let track = NSBezierPath(roundedRect: r, xRadius: r.height / 2, yRadius: r.height / 2)
        NSColor.tertiaryLabelColor.withAlphaComponent(0.3).setFill()
        track.fill()
        NSGraphicsContext.saveGraphicsState()
        track.addClip()
        var x = r.minX
        for s in segments {
            let w = r.width * CGFloat(min(max(s.frac, 0), 1))
            if w <= 0 { continue }
            s.color.setFill()
            NSRect(x: x, y: r.minY, width: w, height: r.height).fill()
            x += w
            if x >= r.maxX { break }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

/// Small donut gauge for the system panel header — same visual family
/// as the menu-bar quota rings. Supports a second stacked arc segment
/// and an SF Symbol (or fallback bolt) in the center.
final class RingGaugeView: NSView {
    var value: Double = 0 { didSet { needsDisplay = true } }
    var color: NSColor = .systemBlue { didSet { needsDisplay = true } }
    var value2: Double = 0 { didSet { needsDisplay = true } }
    var color2: NSColor = .clear { didSet { needsDisplay = true } }
    var symbolName: String? = nil { didSet { needsDisplay = true } }
    var symbolDim = false { didSet { needsDisplay = true } }
    var bolt = false { didSet { needsDisplay = true } }
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        let lw: CGFloat = 4
        let c = NSPoint(x: bounds.midX, y: bounds.midY)
        let r = (min(bounds.width, bounds.height) - lw) / 2
        let track = NSBezierPath()
        track.appendArc(withCenter: c, radius: r, startAngle: 0, endAngle: 360)
        track.lineWidth = lw
        NSColor.tertiaryLabelColor.withAlphaComponent(0.35).setStroke()
        track.stroke()
        func arc(_ from: Double, _ span: Double, _ col: NSColor) {
            guard span > 0.003 else { return }
            let p = NSBezierPath()
            p.appendArc(withCenter: c, radius: r, startAngle: CGFloat(90 - 360 * from),
                        endAngle: CGFloat(90 - 360 * (from + span)), clockwise: true)
            p.lineWidth = lw
            p.lineCapStyle = .round
            col.setStroke()
            p.stroke()
        }
        let v = min(max(value, 0), 1)
        arc(0, v, color)
        arc(v, min(max(value2, 0), 1 - v), color2)
        if let name = symbolName, let base = NSImage(systemSymbolName: name, accessibilityDescription: nil) {
            let img = base.withSymbolConfiguration(NSImage.SymbolConfiguration(pointSize: 14, weight: .semibold)) ?? base
            // Aspect-fit: glyphs like the wide battery or the tall plug
            // must keep their own proportions, never squash to a square.
            let box = bounds.width * 0.62
            let sz = img.size
            let scale = (sz.width > 0 && sz.height > 0) ? min(box / sz.width, box / sz.height) : 1
            let w = sz.width * scale, h = sz.height * scale
            let rect = NSRect(x: c.x - w / 2, y: c.y - h / 2, width: w, height: h)
            img.draw(in: rect, from: .zero, operation: .sourceOver, fraction: 1)
            (symbolDim ? NSColor.tertiaryLabelColor : NSColor.labelColor.withAlphaComponent(0.75)).setFill()
            rect.fill(using: .sourceAtop)
        } else if bolt {
            let b = NSBezierPath()
            let pts: [(CGFloat, CGFloat)] = [(0.56, 1), (0.18, 0.42), (0.4, 0.42), (0.3, 0), (0.78, 0.56), (0.54, 0.56)]
            let w = bounds.width * 0.34, h = bounds.height * 0.34
            let ox = c.x - w / 2, oy = c.y - h / 2
            for (i, p) in pts.enumerated() {
                let pt = NSPoint(x: ox + p.0 * w, y: oy + p.1 * h)
                if i == 0 { b.move(to: pt) } else { b.line(to: pt) }
            }
            b.close()
            NSColor.secondaryLabelColor.setFill()
            b.fill()
        }
    }
}

/// Bottom-right corner grip: drag resizes the system panel, double-click
/// restores the default width. Reports screen-space drag deltas.
final class ResizeGripView: NSView {
    var onBegin: (() -> Void)?
    var onDrag: ((CGFloat) -> Void)?
    var onEnd: (() -> Void)?
    var onReset: (() -> Void)?
    private var startX: CGFloat = 0
    override func draw(_ dirtyRect: NSRect) {
        super.draw(dirtyRect)
        // Embossed diagonal lines: a light pass offset up-left, then the
        // main pass in label color, so the grip reads on any background.
        for pass in 0..<2 {
            if pass == 0 {
                NSColor.white.withAlphaComponent(0.4).setStroke()
            } else {
                NSColor.labelColor.withAlphaComponent(0.5).setStroke()
            }
            let d: CGFloat = pass == 0 ? 0.8 : 0
            for i in 0..<4 {
                let o = CGFloat(i) * 4
                let p = NSBezierPath()
                p.move(to: NSPoint(x: bounds.maxX - 2 - o + d, y: bounds.minY + 2 - d))
                p.line(to: NSPoint(x: bounds.maxX - 2 + d, y: bounds.minY + 2 + o - d))
                p.lineWidth = 1.7
                p.lineCapStyle = .round
                p.stroke()
            }
        }
    }
    override func resetCursorRects() {
        if #available(macOS 15.0, *) {
            addCursorRect(bounds, cursor: .frameResize(position: .bottomRight, directions: .all))
        } else {
            addCursorRect(bounds, cursor: .crosshair)
        }
    }
    override func mouseDown(with event: NSEvent) {
        if event.clickCount == 2 { onReset?(); return }
        startX = NSEvent.mouseLocation.x
        onBegin?()
    }
    override func mouseDragged(with event: NSEvent) {
        onDrag?(NSEvent.mouseLocation.x - startX)
    }
    override func mouseUp(with event: NSEvent) {
        onEnd?()
    }
}

/// Label whose tooltip always mirrors its full text, so anything the
/// layout truncates with an ellipsis stays readable on hover.
final class TipTextField: NSTextField {
    override var stringValue: String {
        didSet { toolTip = stringValue }
    }

    /// True when the (single-line, truncating) text is currently clipped.
    var isClipped: Bool {
        guard bounds.width > 0, !stringValue.isEmpty else { return false }
        guard let full = cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)) else { return false }
        return full.width > bounds.width + 1
    }

    private var expandedWrap = false

    /// Click a clipped label to expand it in place (word wrap, full
    /// text); click again to collapse. Hover tooltips proved unreliable
    /// in the user's environment, so clicking is the guaranteed path.
    /// Fields that already wrap (e.g. the multi-line history) ignore it.
    override func mouseDown(with event: NSEvent) {
        guard expandedWrap || (lineBreakMode == .byTruncatingTail && isClipped) else {
            super.mouseDown(with: event)
            return
        }
        expandedWrap.toggle()
        if expandedWrap {
            lineBreakMode = .byWordWrapping
            maximumNumberOfLines = 0
        } else {
            lineBreakMode = .byTruncatingTail
            maximumNumberOfLines = 1
        }
        NotificationCenter.default.post(name: Notification.Name("qmTextWrapToggled"), object: self)
    }

    override func resetCursorRects() {
        addCursorRect(bounds, cursor: .pointingHand)
    }
    static func makeLabel(_ s: String) -> TipTextField {
        let f = TipTextField()
        f.isBordered = false
        f.drawsBackground = false
        f.isEditable = false
        f.isSelectable = false
        f.stringValue = s
        return f
    }
}

struct ClaudeUsage {
    var percentUsed: Double
    var resetsAt: Date?
    var tokensLeftText: String?
    var topupText: String?
    var topupExpiry: Date?
    var topupUsedPct: Double?
    var topupLeftTokens: Double?
    var remaining: Double { max(0, 100 - percentUsed) }
}

enum ClaudeOutcome {
    case ok(ClaudeUsage)
    case noCookie
    case signedOut
    case failed(String)
}

final class RedirectRecorder: NSObject, URLSessionTaskDelegate {
    var locations: [String] = []
    func reset() { locations = [] }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        if let u = request.url?.absoluteString { locations.append(u) }
        completionHandler(request)
    }
}

final class ClaudeClient {
    private let recorder = RedirectRecorder()
    private lazy var session: URLSession = {
        let cfg = URLSessionConfiguration.default
        cfg.timeoutIntervalForRequest = 30
        cfg.httpCookieStorage = nil
        return URLSession(configuration: cfg, delegate: recorder, delegateQueue: nil)
    }()
    private let cookieKey: String
    init(cookieKey: String = kCookieKey) { self.cookieKey = cookieKey }
    var cookie: String { UserDefaults.standard.string(forKey: cookieKey) ?? "" }
    /// Account index (0/1) and the app delegate's cookie healer.
    /// When a fetch ends in an auth failure, the healer may refresh
    /// the stored cookie (Automatic mode); the fetch then retries
    /// once with whatever it wrote. Nil healer = Manual mode.
    var slot = 0
    var healer: ((@escaping (Bool) -> Void) -> Void)?

    private func request(url: String, method: String, headers: [String: String], body: Data?, completion: @escaping (Int, String) -> Void) {
        var req = URLRequest(url: URL(string: url)!)
        req.httpMethod = method
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = body
        session.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = data.flatMap { String(data: $0, encoding: .utf8) } ?? ""
            completion(status, text)
        }.resume()
    }

    private func signedOut(status: Int) -> Bool {
        if status == 401 || status == 403 { return true }
        return recorder.locations.contains { $0.hasPrefix("https://auth.muse.ai/") }
    }

    private func chunkPaths(_ text: String) -> [String] {
        var seen = Set<String>(); var out: [String] = []
        for m in regexAll("static/(?:immutable/)?chunks/[\\w~.-]+\\.js", in: text) {
            let p = "/_next/" + m
            if seen.insert(p).inserted { out.append(p) }
        }
        return out
    }

    private func fetchChunks(_ paths: [String], completion: @escaping ([String]) -> Void) {
        var results = [String](repeating: "", count: paths.count)
        let group = DispatchGroup()
        for (i, p) in paths.enumerated() {
            group.enter()
            request(url: kOrigin + p, method: "GET", headers: ["Accept": "*/*", "User-Agent": kUA], body: nil) { status, text in
                if status == 200 { results[i] = text }
                group.leave()
            }
        }
        group.notify(queue: .main) { completion(results) }
    }

    private func discover(completion: @escaping (String?) -> Void) {
        recorder.reset()
        request(url: kOrigin + "/", method: "GET", headers: ["Cookie": cookie, "Accept": "text/html", "User-Agent": kUA], body: nil) { [self] status, pageText in
            if signedOut(status: status) { completion(nil); return }
            guard status == 200 else { completion(""); return }
            let paths = Array(chunkPaths(pageText).prefix(96))
            if paths.isEmpty { logLine("Muse discover: no chunk paths in shell (\(pageText.count)B)") }
            discoverInChunks(paths: paths, index: 0, accumulated: "", completion: completion)
        }
    }

    private func discoverInChunks(paths: [String], index: Int, accumulated: String, completion: @escaping (String?) -> Void) {
        if accumulated.count > 8 * 1024 * 1024 { completion(""); return }
        if index >= paths.count { logLine("Muse discover: settings module not found in \(paths.count) chunks"); completion(""); return }
        let batch = Array(paths[index..<min(index + 8, paths.count)])
        fetchChunks(batch) { [self] texts in
            let text = accumulated + "\n" + texts.joined(separator: "\n")
            if let module = regexFirst("\\.A\\((\\d+)\\)\\.then\\(\\(\\{[^}]*Settings", in: text)?[1],
               let loader = regexFirst("[,{\\[]\(module),\\w+=>\\{\\w+\\.v\\(\\w+=>Promise\\.all\\(\\[([^\\]]*)", in: text)?[1] {
                let settingsPaths = Array(chunkPaths(loader).prefix(32))
                findActionID(paths: settingsPaths, index: 0, completion: completion)
            } else {
                discoverInChunks(paths: paths, index: index + 8, accumulated: text, completion: completion)
            }
        }
    }

    private func findActionID(paths: [String], index: Int, completion: @escaping (String?) -> Void) {
        if index >= paths.count { logLine("Muse discover: action id not found in settings chunks"); completion(""); return }
        let batch = Array(paths[index..<min(index + 8, paths.count)])
        fetchChunks(batch) { [self] texts in
            for body in texts {
                if let id = regexFirst("\"([0-9a-f]{40,})\",[^\"]{0,200}\"fetchSubscriptionAction\"", in: body)?[1] {
                    completion(id); return
                }
                // Turbopack emit (2026-11-25): createServerReference("id",
                // callServer, void 0, findSourceMapURL, "name") - the strict
                // pattern above cannot span it, so fall back to a loose one
                // (probe-verified against the live settings chunk).
                if let id = regexFirst("\"([0-9a-f]{40,})\"[^;]{0,200}?fetchSubscriptionAction", in: body)?[1] {
                    completion(id); return
                }
            }
            findActionID(paths: paths, index: index + 8, completion: completion)
        }
    }

    private func post(actionID: String, completion: @escaping (Int, String) -> Void) {
        recorder.reset()
        let body = "[{\"includeAgreement\":true}]".data(using: .utf8)
        request(url: kOrigin + "/", method: "POST", headers: [
            "Cookie": cookie,
            "Content-Type": "application/json",
            "Accept": "text/x-component",
            "Next-Action": actionID,
            "Origin": kOrigin,
            "Sec-Fetch-Site": "same-origin",
            "Sec-Fetch-Mode": "cors",
            "Sec-Fetch-Dest": "empty",
            "User-Agent": kUA,
        ], body: body, completion: completion)
    }

    private func isStale(status: Int, body: String) -> Bool {
        if status == 404 && body.lowercased().contains("server action not found") { return true }
        // Since the 2026-11-25 redeploy a stale id answers 409 with
        // "Server Action unavailable." (x-nextjs-action-not-found)
        // instead of the old 404 - same remedy: drop it, rediscover.
        if status == 409 && body.contains("Server Action unavailable") { return true }
        return false
    }

    func fetchUsage(completion: @escaping (ClaudeOutcome) -> Void) {
        fetchUsageOnce { [self] outcome in
            guard let healer, Self.healable(outcome) else { completion(outcome); return }
            healer { ok in
                if ok { self.fetchUsageOnce(completion: completion) } else { completion(outcome) }
            }
        }
    }

    /// Outcomes that mean "the session itself is dead" — the ones a
    /// fresh cookie can plausibly fix. (2026-11-11's rotation
    /// surfaced as HTTP 409 on the POST while discovery still
    /// worked, so 409 counts alongside the classic 401/403.)
    private static func healable(_ outcome: ClaudeOutcome) -> Bool {
        switch outcome {
        case .signedOut: return true
        case .failed(let m): return m == "HTTP 409" || m == "HTTP 401" || m == "HTTP 403"
        default: return false
        }
    }

    private func fetchUsageOnce(completion: @escaping (ClaudeOutcome) -> Void) {
        guard !cookie.isEmpty else { completion(.noCookie); return }
        let stored = UserDefaults.standard.string(forKey: kActionKey)
        if let id = stored, !id.isEmpty {
            post(actionID: id) { [self] status, body in
                if isStale(status: status, body: body) {
                    UserDefaults.standard.removeObject(forKey: kActionKey)
                    discoverAndPost(completion: completion)
                } else if signedOut(status: status) {
                    completion(.signedOut)
                } else {
                    finish(status: status, body: body, completion: completion)
                }
            }
        } else {
            discoverAndPost(completion: completion)
        }
    }

    private func discoverAndPost(completion: @escaping (ClaudeOutcome) -> Void) {
        discover { [self] id in
            guard let id = id else { completion(.signedOut); return }
            guard !id.isEmpty else { completion(.failed(L("找不到订阅接口，站点可能改版"))); return }
            post(actionID: id) { [self] status, body in
                if isStale(status: status, body: body) { completion(.failed(L("订阅接口已变更"))); return }
                if signedOut(status: status) { completion(.signedOut); return }
                UserDefaults.standard.set(id, forKey: kActionKey)
                finish(status: status, body: body, completion: completion)
            }
        }
    }

    private func finish(status: Int, body: String, completion: @escaping (ClaudeOutcome) -> Void) {
        guard status == 200 else { completion(.failed("HTTP \(status)")); return }
        guard let usage = parse(body) else { completion(.failed(L("返回内容无法解析"))); return }
        completion(.ok(usage))
    }

    private func tokensLeft(_ label: String?) -> String? {
        guard let label = label else { return nil }
        return regexFirst("\\(([^()]+ tokens left)\\)", in: label)?[1]
    }

    /// The token quantity in the server's own top-up label, e.g.
    /// "(1B tokens left)", "(1,000,000,000 tokens left)", or a zh
    /// label using 亿/万. Nil when the label carries no token figure.
    private func labelTokens(_ label: String?) -> Double? {
        guard let label = label,
              let caps = regexFirst("([0-9][0-9,.]*)\\s*(B|M|K|亿|万)?\\s*tokens", in: label),
              let num = Double(caps[1].replacingOccurrences(of: ",", with: "")) else { return nil }
        switch caps[2] {
        case "B": return num * 1e9
        case "亿": return num * 1e8
        case "M": return num * 1e6
        case "万": return num * 1e4
        case "K": return num * 1e3
        default: return num
        }
    }

    private func parse(_ body: String) -> ClaudeUsage? {
        for line in body.split(separator: "\n", omittingEmptySubsequences: true) {
            guard let jsonText = regexFirst("^[0-9a-f]+:(\\{.*\\})\\s*$", in: String(line))?[1],
                  let data = jsonText.data(using: .utf8),
                  let row = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  (row["success"] as? NSNumber)?.boolValue == true,
                  let sub = row["subscription"] as? [String: Any],
                  let usageDict = sub["usage"] as? [String: Any],
                  let pct = numVal(usageDict["percentUsed"]) else { continue }
            var u = ClaudeUsage(percentUsed: min(100, max(0, pct)))
            if let ts = numVal(usageDict["resetsAt"]) { u.resetsAt = Date(timeIntervalSince1970: ts) }
            u.tokensLeftText = tokensLeft(sub["usageRowValueLabel"] as? String)
            if let bal = numVal(sub["topupBalance"]), let tot = numVal(sub["topupTotal"]), tot > 0 {
                let value = tokensLeft(sub["topupRowValueLabel"] as? String)
                    ?? (sub["topupRowValueLabel"] as? String)
                    ?? (fmtTokens(Int(bal * 25)) + " tokens left")
                u.topupText = "\(sub["topupRowLabel"] as? String ?? L("额外额度"))：\(value)"
                u.topupUsedPct = (1 - bal / tot) * 100
                // topupBalance/topupTotal are Muse's internal counters,
                // NOT tokens: the server's own label counts 25 tokens
                // per counter unit (documented example: 1B tokens left
                // reads 40,000,000; both local accounts match exactly).
                // Prefer the label's own number, else apply the 25x.
                u.topupLeftTokens = labelTokens(sub["topupRowValueLabel"] as? String) ?? bal * 25
            }
            var topupExp: Date? = nil
            var anyExp: Date? = nil
            for (k, v) in sub where k.lowercased().contains("expir") {
                guard let d = parseDateVal(v) else { continue }
                if k.lowercased().contains("topup") { topupExp = d } else if anyExp == nil { anyExp = d }
            }
            u.topupExpiry = topupExp ?? (u.topupText != nil ? anyExp : nil)
            return u
        }
        return nil
    }
}

// MARK: - Codex (chatgpt.com wham/usage + rate-limit-reset-credits, auth from ~/.codex/auth.json)

struct CodexUsage {
    var sessionUsed: Double?; var sessionReset: Date?
    var weeklyUsed: Double?; var weeklyReset: Date?
    var sessionRemaining: Double? { sessionUsed.map { max(0, 100 - $0) } }
    var weeklyRemaining: Double? { weeklyUsed.map { max(0, 100 - $0) } }
}

struct ResetCredit {
    var status: String
    var expiresAt: Date?
}

enum CodexOutcome {
    case ok(CodexUsage)
    case noAuth
    case expired
    case failed(String)
}

final class CodexClient {
    private func codexHome() -> URL {
        if let e = ProcessInfo.processInfo.environment["CODEX_HOME"], !e.isEmpty {
            return URL(fileURLWithPath: e)
        }
        return FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex")
    }

    private func loadAuth() -> (token: String, accountId: String?)? {
        let url = codexHome().appendingPathComponent("auth.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let at = tokens["access_token"] as? String, !at.isEmpty else { return nil }
        return (at, tokens["account_id"] as? String)
    }

    /// Token access for the ping's raw API call (same read-only auth file).
    func pingAuth() -> (token: String, accountId: String?)? { loadAuth() }

    private func authedRequest(_ urlString: String) -> URLRequest? {
        guard let auth = loadAuth() else { return nil }
        var req = URLRequest(url: URL(string: urlString)!)
        req.timeoutInterval = 30
        req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
        if let aid = auth.accountId { req.setValue(aid, forHTTPHeaderField: "ChatGPT-Account-Id") }
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.setValue(kUA, forHTTPHeaderField: "User-Agent")
        return req
    }

    func fetchUsage(completion: @escaping (CodexOutcome) -> Void) {
        guard let req = authedRequest("https://chatgpt.com/backend-api/wham/usage") else {
            completion(.noAuth); return
        }
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 || status == 403 { completion(.expired); return }
            guard status == 200, let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                completion(.failed("HTTP \(status)")); return
            }
            completion(.ok(Self.parse(root)))
        }.resume()
    }

    func fetchResetCredits(completion: @escaping ([ResetCredit]?) -> Void) {
        guard let req = authedRequest("https://chatgpt.com/backend-api/wham/rate-limit-reset-credits") else {
            completion(nil); return
        }
        URLSession.shared.dataTask(with: req) { data, resp, _ in
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let data = data,
                  let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let list = root["credits"] as? [[String: Any]] else {
                completion(nil); return
            }
            let credits = list.map { c in
                ResetCredit(status: (c["status"] as? String) ?? "",
                            expiresAt: parseDateVal(c["expires_at"]))
            }
            completion(credits)
        }.resume()
    }

    private static func parse(_ root: [String: Any]) -> CodexUsage {
        var u = CodexUsage()
        guard let rl = root["rate_limit"] as? [String: Any] else { return u }
        struct W { var seconds: Double; var used: Double; var reset: Date? }
        func window(_ v: Any?) -> W? {
            guard let d = v as? [String: Any], let used = numVal(d["used_percent"]) else { return nil }
            let secs = numVal(d["limit_window_seconds"]) ?? 0
            let reset = numVal(d["reset_at"]).map { Date(timeIntervalSince1970: $0) }
            return W(seconds: secs, used: used, reset: reset)
        }
        let primary = window(rl["primary_window"])
        let secondary = window(rl["secondary_window"])
        var windows = [primary, secondary].compactMap { $0 }
        if windows.count == 2 {
            windows.sort { $0.seconds < $1.seconds }
            u.sessionUsed = windows[0].used; u.sessionReset = windows[0].reset
            u.weeklyUsed = windows[1].used; u.weeklyReset = windows[1].reset
        } else if let w = windows.first {
            if w.seconds > 86400 { u.weeklyUsed = w.used; u.weeklyReset = w.reset }
            else { u.sessionUsed = w.used; u.sessionReset = w.reset }
        } else {
            if let p = primary { u.sessionUsed = p.used; u.sessionReset = p.reset }
            if let s = secondary { u.weeklyUsed = s.used; u.weeklyReset = s.reset }
        }
        return u
    }
}

// MARK: - Cookie window

final class CookieWindowController: NSWindowController {
    /// One account's settings controls (dev43: cards are built in
    /// a loop over the roster instead of two hard-coded sets).
    private final class AccountControls {
        let index: Int
        let id: String
        let nameField = NSTextField()
        let seg = NSSegmentedControl(labels: [L("应用"), L("网页")], trackingMode: .selectOne, target: nil, action: nil)
        let tv = NSTextView()
        let modePop = NSPopUpButton()
        let profPop = NSPopUpButton()
        let refreshBtn = NSButton()
        let status = NSTextField(labelWithString: "")
        let deleteBtn = NSButton()
        init(index: Int, id: String) { self.index = index; self.id = id }
    }
    private var accountControls: [AccountControls] = []
    private let chromeProfiles = ChromeImport.profiles()
    var onSave: (([(cookie: String, name: String)]) -> Void)?
    var onOpenWebWindow: ((Int) -> Void)?
    var onAddAccount: (() -> Void)?
    var onDeleteAccount: ((Int) -> Void)?
    var onReopenSettings: (() -> Void)?
    var onLanguage: ((String) -> Void)?
    var onChromeRefresh: ((Int, String, @escaping (String) -> Void) -> Void)?
    private let langPop = NSPopUpButton()
    private let thresholdField = NSTextField()
    private let autostartSwitch = NSSwitch()
    private let compactSwitch = NSSwitch()
    private let barPrioritySwitch = NSSwitch()
    private let extBrightSwitch = NSSwitch()
    var onPrefsChanged: (() -> Void)?

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 560),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        window.title = L("Muse 账号设置")
        window.backgroundColor = .underPageBackgroundColor
        self.init(window: window)
        window.center()

        let hint = NSTextField(wrappingLabelWithString: L("Cookie 三种来源：手动粘贴（从浏览器开发者工具复制）、自动（Chrome）（读取已登录账号，会话刷新后自动跟上）、网页窗登录（在额度环的网页窗里登录一次，自动同步）。只存本机。"))
        hint.font = NSFont.systemFont(ofSize: 11.5)
        hint.textColor = .secondaryLabelColor

        // dev43: one card per roster account, built in a loop.
        let accounts = claudeAccounts()
        let primaryIdx = min(max(UserDefaults.standard.integer(forKey: "qm_claude_primary"), 0), max(0, accounts.count - 1))
        var stackViews: [NSView] = [section(header: L("通用"), card: generalCard()), hint]
        for (i, a) in accounts.enumerated() {
            let ctl = AccountControls(index: i, id: a.id)
            accountControls.append(ctl)
            stackViews.append(section(header: L("账号 %d", i + 1),
                                      card: accountCard(ctl: ctl, isPrimary: i == primaryIdx, canDelete: accounts.count > 1)))
        }
        let addBtn = NSButton(title: L("＋ 添加账号"), target: self, action: #selector(addAccountClicked))
        addBtn.bezelStyle = .rounded
        let addRow = NSStackView(views: [addBtn])
        addRow.orientation = .horizontal
        stackViews.append(addRow)
        let stack = NSStackView(views: stackViews)
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 18
        stack.translatesAutoresizingMaskIntoConstraints = false

        let cancelBtn = NSButton(title: L("取消"), target: self, action: #selector(cancelClicked))
        cancelBtn.bezelStyle = .rounded
        let saveBtn = NSButton(title: L("保存"), target: self, action: #selector(saveClicked))
        saveBtn.bezelStyle = .rounded
        saveBtn.keyEquivalent = "\r"
        let spacer = NSView()
        spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
        spacer.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let btnRow = NSStackView(views: [spacer, cancelBtn, saveBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 8
        btnRow.translatesAutoresizingMaskIntoConstraints = false

        guard let content = window.contentView else { return }
        // dev44: the stack lives in a scroll view. (dev45: the
        // stack must NOT be pinned to the clip view's bottom — that
        // made the document height a required window height and
        // locked vertical resizing; its height comes from its own
        // arranged subviews, the clip view scrolls the overflow.)
        // With several
        // account cards (dev43) it outgrows the screen, and the old
        // fixed-fit window left the lower cards and the buttons
        // below unreachable — no scrolling, no resizing.
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        scroll.translatesAutoresizingMaskIntoConstraints = false
        scroll.documentView = stack
        content.addSubview(scroll)
        content.addSubview(btnRow)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: content.leadingAnchor),
            scroll.trailingAnchor.constraint(equalTo: content.trailingAnchor),
            scroll.topAnchor.constraint(equalTo: content.topAnchor),
            scroll.bottomAnchor.constraint(equalTo: btnRow.topAnchor, constant: -16),
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor, constant: 20),
            stack.trailingAnchor.constraint(equalTo: scroll.contentView.trailingAnchor, constant: -20),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor, constant: 18),
            btnRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 20),
            btnRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -20),
            btnRow.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            hint.widthAnchor.constraint(equalTo: stack.widthAnchor),
        ])
        for v in stack.arrangedSubviews where v !== hint {
            v.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
        }
        content.layoutSubtreeIfNeeded()
        let fitHeight = stack.fittingSize.height + 16 + 30 + 36
        let maxHeight = (NSScreen.main?.visibleFrame.height ?? 900) - 40
        window.setContentSize(NSSize(width: 460, height: min(max(fitHeight, 320), maxHeight)))
        window.minSize = NSSize(width: 460, height: 320)
    }

    /// A System-Settings-style section: small bold header above the card.
    private func section(header: String, card: NSView) -> NSStackView {
        let head = NSTextField(labelWithString: header)
        head.font = NSFont.systemFont(ofSize: 13, weight: .bold)
        let s = NSStackView(views: [head, card])
        s.orientation = .vertical
        s.alignment = .leading
        s.spacing = 7
        card.widthAnchor.constraint(equalTo: s.widthAnchor).isActive = true
        return s
    }

    /// Rounded card/well whose layer colors follow the appearance.
    /// Freezing a semantic color into a layer's cgColor keeps the
    /// light-mode value forever — the settings cards stayed white in
    /// dark mode while their labels turned white and vanished.
    private final class ThemedCard: NSView {
        var fillColor: NSColor = .textBackgroundColor
        var corner: CGFloat = 10
        override var wantsUpdateLayer: Bool { true }
        override func updateLayer() {
            guard let layer = layer else { return }
            layer.cornerRadius = corner
            layer.backgroundColor = fillColor.cgColor
            layer.borderWidth = 0.5
            layer.borderColor = NSColor.separatorColor.cgColor
        }
    }

    private func hairline() -> NSBox {
        let line = NSBox()
        line.boxType = .separator
        return line
    }

    private func row(label text: String, control: NSView) -> NSStackView {
        let label = NSTextField(labelWithString: text)
        label.font = NSFont.systemFont(ofSize: 13)
        label.widthAnchor.constraint(equalToConstant: 108).isActive = true
        let gap = NSView()
        gap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        gap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let row = NSStackView(views: [label, gap, control])
        row.orientation = .horizontal
        row.alignment = .centerY
        row.spacing = 8
        return row
    }

    /// One account as a rounded card: label-left / control-right rows with
    /// hairline dividers, and the Cookie text in an inset well — the shape
    /// of a System Settings pane.
    private func accountCard(ctl: AccountControls, isPrimary: Bool, canDelete: Bool) -> NSView {
        let nameField = ctl.nameField, seg = ctl.seg, tv = ctl.tv
        let modePop = ctl.modePop, profPop = ctl.profPop, refreshBtn = ctl.refreshBtn, status = ctl.status
        nameField.placeholderString = L("可留空")
        nameField.stringValue = UserDefaults.standard.string(forKey: "qm_claude_name_" + ctl.id) ?? ""
        nameField.widthAnchor.constraint(equalToConstant: 230).isActive = true
        let nameRow = row(label: L("名称"), control: nameField)

        // Only the primary account may open in the Muse app (it
        // holds exactly one sign-in); for other accounts the app
        // segment is disabled and an inherited "app" value displays
        // as web, matching the effective behaviour.
        let storedSurface = UserDefaults.standard.string(forKey: "qm_claude_surface_" + ctl.id) ?? (ctl.id == "a1" ? "app" : "web")
        seg.selectedSegment = (storedSurface == "app" && isPrimary) ? 0 : 1
        if !isPrimary { seg.setEnabled(false, forSegment: 0) }
        let openRow = row(label: L("打开方式"), control: seg)

        // Cookie source: manual paste, automatic import from the
        // Chrome profile this account is bound to, or the account's
        // own web window (dev43).
        modePop.addItems(withTitles: [L("手动粘贴"), L("自动（Chrome）"), L("网页窗登录")])
        let mode = claudeCookieMode(ctl.index)
        modePop.selectItem(at: mode == "auto" ? 1 : (mode == "web" ? 2 : 0))
        modePop.target = self
        modePop.action = #selector(cookieModeChanged(_:))
        profPop.addItems(withTitles: chromeProfiles.map { $0.name })
        if let saved = claudeChromeProfile(ctl.index),
           let idx = chromeProfiles.firstIndex(where: { $0.dir == saved }) {
            profPop.selectItem(at: idx)
        }
        refreshBtn.bezelStyle = .rounded
        refreshBtn.target = self
        refreshBtn.action = #selector(refreshChromeClicked(_:))
        let srcControls = NSStackView(views: [modePop, profPop, refreshBtn])
        srcControls.orientation = .horizontal
        srcControls.spacing = 6
        let sourceRow = row(label: L("Cookie 来源"), control: srcControls)
        status.font = NSFont.systemFont(ofSize: 11)
        status.textColor = .tertiaryLabelColor
        applyCookieMode(ctl)

        let cookieLabel = NSTextField(labelWithString: "Cookie")
        cookieLabel.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        cookieLabel.textColor = .secondaryLabelColor
        let cookieHint = NSTextField(labelWithString: L("留空表示不改"))
        cookieHint.font = NSFont.systemFont(ofSize: 11)
        cookieHint.textColor = .tertiaryLabelColor
        let cookieGap = NSView()
        cookieGap.setContentHuggingPriority(.defaultLow, for: .horizontal)
        cookieGap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let cookieRow = NSStackView(views: [cookieLabel, cookieGap, cookieHint])
        cookieRow.orientation = .horizontal
        cookieRow.spacing = 8

        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.borderType = .noBorder
        scroll.drawsBackground = false
        tv.isRichText = false
        tv.font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        tv.textContainerInset = NSSize(width: 5, height: 5)
        tv.drawsBackground = false
        scroll.documentView = tv
        let well = ThemedCard()
        well.fillColor = .controlBackgroundColor
        well.corner = 8
        well.wantsLayer = true
        scroll.translatesAutoresizingMaskIntoConstraints = false
        well.addSubview(scroll)
        NSLayoutConstraint.activate([
            scroll.leadingAnchor.constraint(equalTo: well.leadingAnchor, constant: 2),
            scroll.trailingAnchor.constraint(equalTo: well.trailingAnchor, constant: -2),
            scroll.topAnchor.constraint(equalTo: well.topAnchor, constant: 2),
            scroll.bottomAnchor.constraint(equalTo: well.bottomAnchor, constant: -2),
            well.heightAnchor.constraint(equalToConstant: 62),
        ])

        var innerViews: [NSView] = [nameRow, hairline(), openRow, hairline(), sourceRow, status, hairline(), cookieRow, well]
        var fullWidth: [NSView] = [nameRow, openRow, sourceRow, status, cookieRow, well]
        if canDelete {
            ctl.deleteBtn.title = L("删除账号")
            ctl.deleteBtn.bezelStyle = .rounded
            ctl.deleteBtn.font = NSFont.systemFont(ofSize: 12)
            ctl.deleteBtn.contentTintColor = .systemRed
            ctl.deleteBtn.tag = ctl.index
            ctl.deleteBtn.target = self
            ctl.deleteBtn.action = #selector(deleteAccountClicked(_:))
            let delGap = NSView()
            delGap.setContentHuggingPriority(.defaultLow, for: .horizontal)
            delGap.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let delRow = NSStackView(views: [delGap, ctl.deleteBtn])
            delRow.orientation = .horizontal
            delRow.spacing = 8
            innerViews.append(delRow)
            fullWidth.append(delRow)
        }
        let inner = NSStackView(views: innerViews)
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.translatesAutoresizingMaskIntoConstraints = false
        for v in fullWidth {
            v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        }
        for v in inner.arrangedSubviews where v is NSBox {
            v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        }

        let card = ThemedCard()
        card.wantsLayer = true
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
        ])
        return card
    }

    private func generalCard() -> NSView {
        langPop.removeAllItems()
        for t in [L("跟随系统"), "中文", "English", "日本語"] {
            langPop.menu?.addItem(NSMenuItem(title: t, action: nil, keyEquivalent: ""))
        }
        let codes = ["auto", "zh", "en", "ja"]
        let cur = UserDefaults.standard.string(forKey: "qm_lang") ?? "auto"
        langPop.selectItem(at: codes.firstIndex(of: cur) ?? 0)
        langPop.target = self
        langPop.action = #selector(langChanged)
        let langRow = row(label: L("语言"), control: langPop)

        thresholdField.stringValue = "\(UserDefaults.standard.object(forKey: "qm_low_threshold") as? Int ?? 15)"
        thresholdField.alignment = .center
        thresholdField.widthAnchor.constraint(equalToConstant: 52).isActive = true
        let thrCtl = NSStackView(views: [thresholdField, NSTextField(labelWithString: "%")])
        thrCtl.orientation = .horizontal; thrCtl.spacing = 4; thrCtl.alignment = .centerY
        let thrRow = row(label: L("低额提醒"), control: thrCtl)

        autostartSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        autostartSwitch.target = self
        autostartSwitch.action = #selector(autostartChanged)
        let asRow = row(label: L("开机自启"), control: autostartSwitch)

        compactSwitch.state = UserDefaults.standard.bool(forKey: "qm_compact") ? .on : .off
        compactSwitch.target = self
        compactSwitch.action = #selector(compactChanged)
        let cpRow = row(label: L("极简模式"), control: compactSwitch)

        barPrioritySwitch.state = UserDefaults.standard.bool(forKey: "qm_bar_self_priority") ? .on : .off
        barPrioritySwitch.target = self
        barPrioritySwitch.action = #selector(barPriorityChanged)
        let bpRow = row(label: L("优先保留额度环"), control: barPrioritySwitch)

        extBrightSwitch.state = UserDefaults.standard.bool(forKey: "qm_ext_bright_follow") ? .on : .off
        extBrightSwitch.target = self
        extBrightSwitch.action = #selector(extBrightChanged)
        let ebRow = row(label: L("外接屏亮度跟随内建屏"), control: extBrightSwitch)
        let ebHint = NSTextField(wrappingLabelWithString: L("以当前两屏亮度为锚点跟随（之后拖动外接屏亮度即可重新定锚）；短暂的亮度变化会被忽略；合盖时自动停用。"))
        ebHint.font = NSFont.systemFont(ofSize: 11.5)
        ebHint.textColor = .secondaryLabelColor

        let updBtn = NSButton(title: L("检查更新…"), target: self, action: #selector(checkUpdates))
        updBtn.bezelStyle = .rounded
        let updRow = row(label: L("更新"), control: updBtn)

        let rows = [langRow, thrRow, asRow, cpRow, bpRow, ebRow, ebHint, updRow]
        let inner = NSStackView(views: [langRow, hairline(), thrRow, hairline(), asRow, hairline(), cpRow, hairline(), bpRow, hairline(), ebRow, ebHint, hairline(), updRow])
        inner.orientation = .vertical
        inner.alignment = .leading
        inner.spacing = 10
        inner.translatesAutoresizingMaskIntoConstraints = false
        for v in rows { v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true }
        for v in inner.arrangedSubviews where v is NSBox {
            v.widthAnchor.constraint(equalTo: inner.widthAnchor).isActive = true
        }
        let card = ThemedCard()
        card.wantsLayer = true
        card.addSubview(inner)
        NSLayoutConstraint.activate([
            inner.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 14),
            inner.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -14),
            inner.topAnchor.constraint(equalTo: card.topAnchor, constant: 12),
            inner.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -12),
        ])
        return card
    }

    @objc private func autostartChanged() {
        do {
            if autostartSwitch.state == .on { try SMAppService.mainApp.register() }
            else { try SMAppService.mainApp.unregister() }
            logLine("launch at login -> \(autostartSwitch.state == .on)")
        } catch {
            logLine("launch at login failed: \(error.localizedDescription)")
            autostartSwitch.state = SMAppService.mainApp.status == .enabled ? .on : .off
        }
    }

    @objc private func compactChanged() {
        UserDefaults.standard.set(compactSwitch.state == .on, forKey: "qm_compact")
        onPrefsChanged?()
    }

    @objc private func barPriorityChanged() {
        UserDefaults.standard.set(barPrioritySwitch.state == .on, forKey: "qm_bar_self_priority")
        onPrefsChanged?()
    }

    @objc private func extBrightChanged() {
        let on = extBrightSwitch.state == .on
        UserDefaults.standard.set(on, forKey: "qm_ext_bright_follow")
        if on { UserDefaults.standard.set(true, forKey: "qm_ext_bright_recapture") }
        onPrefsChanged?()
    }

    @objc private func checkUpdates() {
        NSWorkspace.shared.open(URL(string: "https://github.com/cxiang519-gif/QuotaMeter/releases")!)
    }

    @objc private func langChanged() {
        let codes = ["auto", "zh", "en", "ja"]
        let i = langPop.indexOfSelectedItem
        if codes.indices.contains(i) { onLanguage?(codes[i]) }
    }

    /// Reflect one slot's source choice onto its controls: in
    /// automatic mode the profile picker and refresh button wake up
    /// and the paste well locks (its content would be overwritten
    /// by imports anyway).
    private func applyCookieMode(_ ctl: AccountControls) {
        // 0 manual paste, 1 automatic from Chrome, 2 web window.
        let mode = ctl.modePop.indexOfSelectedItem
        ctl.profPop.isEnabled = mode == 1 && !chromeProfiles.isEmpty
        ctl.refreshBtn.isEnabled = mode != 0
        ctl.refreshBtn.title = mode == 2 ? L("打开网页窗") : L("立即刷新")
        ctl.tv.isEditable = mode == 0
        if mode == 2 {
            ctl.status.stringValue = L("在网页窗里登录后，取数自动同步该会话")
        } else if ctl.status.stringValue == L("在网页窗里登录后，取数自动同步该会话") {
            ctl.status.stringValue = ""
        }
    }

    @objc private func cookieModeChanged(_ sender: NSPopUpButton) {
        guard let ctl = accountControls.first(where: { $0.modePop === sender }) else { return }
        applyCookieMode(ctl)
    }

    @objc private func refreshChromeClicked(_ sender: NSButton) {
        guard let ctl = accountControls.first(where: { $0.refreshBtn === sender }) else { return }
        // In web mode the same button opens the account's window.
        if ctl.modePop.indexOfSelectedItem == 2 {
            onOpenWebWindow?(ctl.index)
            return
        }
        let idx = ctl.profPop.indexOfSelectedItem
        guard chromeProfiles.indices.contains(idx) else {
            ctl.status.stringValue = L("未找到 Chrome 配置")
            return
        }
        sender.isEnabled = false
        ctl.status.stringValue = L("正在从 Chrome 读取…")
        onChromeRefresh?(ctl.index, chromeProfiles[idx].dir) { msg in
            ctl.status.stringValue = msg
            sender.isEnabled = true
        }
    }

    /// Roster edits apply immediately on the app side; the window
    /// then reopens so its cards match the new roster. (Unsaved
    /// edits in other cards are lost — roster changes are rare,
    /// deliberate actions.)
    @objc private func addAccountClicked() {
        onAddAccount?()
        window?.close()
        onReopenSettings?()
    }

    @objc private func deleteAccountClicked(_ sender: NSButton) {
        onDeleteAccount?(sender.tag)
        window?.close()
        onReopenSettings?()
    }

    @objc private func saveClicked() {
        if let v = Int(thresholdField.stringValue.trimmingCharacters(in: .whitespaces)) {
            UserDefaults.standard.set(min(max(v, 1), 50), forKey: "qm_low_threshold")
        }
        for ctl in accountControls {
            UserDefaults.standard.set(ctl.seg.selectedSegment == 1 ? "web" : "app", forKey: "qm_claude_surface_" + ctl.id)
            let mode = ["manual", "auto", "web"][min(max(ctl.modePop.indexOfSelectedItem, 0), 2)]
            UserDefaults.standard.set(mode, forKey: "qm_cookie_mode_" + ctl.id)
            if chromeProfiles.indices.contains(ctl.profPop.indexOfSelectedItem) {
                UserDefaults.standard.set(chromeProfiles[ctl.profPop.indexOfSelectedItem].dir, forKey: "qm_chrome_profile_" + ctl.id)
            }
        }
        onSave?(accountControls.map {
            (cookie: $0.tv.string.trimmingCharacters(in: .whitespacesAndNewlines),
             name: $0.nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines))
        })
        window?.close()
    }

    @objc private func cancelClicked() { window?.close() }
}

// MARK: - Muse web window

/// WKWebView with two extra context-menu items on conversation
/// pages. Neither the Muse app nor the page itself offers a
/// share / copy-link entry anywhere (user checked, 2026-11-10),
/// so the page URL is the only handle on a conversation — these
/// items save it straight into the account's quick-jump list, or
/// onto the clipboard for the editor.
final class MuseWebView: WKWebView {
    var onAddCurrentPage: ((URL, String) -> Void)?

    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard let url = self.url, url.path.count > 1,
              url.host == "muse.ai" || url.host?.hasSuffix(".muse.ai") == true else { return }
        menu.addItem(.separator())
        let add = NSMenuItem(title: L("把当前对话加入快捷对话"), action: #selector(addCurrentPage), keyEquivalent: "")
        add.target = self
        menu.addItem(add)
        let copy = NSMenuItem(title: L("复制本页链接"), action: #selector(copyPageLink), keyEquivalent: "")
        copy.target = self
        menu.addItem(copy)
    }

    @objc private func addCurrentPage() {
        guard let url = self.url else { return }
        onAddCurrentPage?(url, title ?? "")
    }

    @objc private func copyPageLink() {
        guard let url = self.url else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
    }
}

/// Opens muse.ai as one specific account: the account's own cookies (the
/// same ones pasted for monitoring) are injected into a per-account
/// persistent web store, so the page always lands on exactly the chosen
/// account — no browser profile has to be logged in correctly first.
final class ClaudeWebWindowController: NSWindowController, WKUIDelegate, WKNavigationDelegate, WKDownloadDelegate {
    private let webView: MuseWebView
    let cookieStamp: String
    let slot: Int
    /// Set by the app delegate: a right-click "add to shortcuts"
    /// from this window lands in this account's quick-jump list.
    var onAddToShortcuts: ((Int, String, URL) -> Void)?
    /// Set by the app delegate: when this window closes, the
    /// delegate drops the controller so the web view and its
    /// WebContent process are released with it (dev51; the user
    /// chose freeing memory over instant reopen). Reopening
    /// rebuilds the window from the account's stored cookie and
    /// pays the full page boot again — that is the trade.
    var onClosed: ((ClaudeWebWindowController) -> Void)?
    private var closeObserver: NSObjectProtocol?
    /// False until the initial post-cookie load has been issued; a
    /// jump requested before that is queued and becomes the initial
    /// load instead of the home page.
    private var initialLoadDone = false
    private var queuedJump: URL?

    init(cookies: [HTTPCookie], stamp: String, slot: Int, storeID: String) {
        cookieStamp = stamp
        self.slot = slot
        // dev43: the store UUID is owned by the account roster
        // (qm_accounts_v3); a1/a2 inherited the legacy
        // qm_webstore_1/2 values at migration, so existing window
        // sign-ins survive untouched.
        let idString = storeID
        let config = WKWebViewConfiguration()
        if let uuid = UUID(uuidString: idString) {
            config.websiteDataStore = WKWebsiteDataStore(forIdentifier: uuid)
        }
        webView = MuseWebView(frame: NSRect(x: 0, y: 0, width: 1080, height: 760), configuration: config)
        webView.customUserAgent = kSafariUA // dev40 (was kUA): spaces need the Safari-served bootstrap
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1080, height: 760),
                              styleMask: [.titled, .closable, .resizable, .miniaturizable],
                              backing: .buffered, defer: false)
        window.contentView = webView
        super.init(window: window)
        webView.uiDelegate = self
        webView.navigationDelegate = self
        webView.onAddCurrentPage = { [weak self] url, title in
            guard let self = self else { return }
            self.onAddToShortcuts?(self.slot, title, url)
        }
        window.center()
        closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: window, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            if let o = self.closeObserver { NotificationCenter.default.removeObserver(o); self.closeObserver = nil }
            self.onClosed?(self)
        }
        let store = config.websiteDataStore.httpCookieStore
        let parsedNames = cookies.map { $0.name }
        let group = DispatchGroup()
        for c in cookies { group.enter(); store.setCookie(c) { group.leave() } }
        group.notify(queue: .main) { [weak self] in
            guard let self = self else { return }
            // dev50 probe (names only, never values): what the seed
            // parsed vs what the window store actually kept — a name
            // lost between the two lists, or a duplicate collapsing,
            // explains a window that opens signed out while the API
            // fetch with the same header works.
            store.getAllCookies { stored in
                let storeNames = stored.filter { $0.domain.hasSuffix("muse.ai") }.map { $0.name }
                logLine("Muse webview slot \(self.slot + 1) seed probe: parsed=[\(parsedNames.joined(separator: ","))] store=[\(storeNames.joined(separator: ","))]")
                self.initialLoadDone = true
                let target = self.queuedJump ?? URL(string: "https://muse.ai/")!
                self.queuedJump = nil
                self.webView.load(URLRequest(url: target))
            }
        }
    }

    deinit {
        if let o = closeObserver { NotificationCenter.default.removeObserver(o) }
    }

    /// Jump straight to one conversation in this account's session.
    /// A first load can bounce through the sign-in flow and lose the
    /// target, so if the web view is not on the conversation after a
    /// few seconds the load is issued once more — the web-window
    /// counterpart of the app deep-link re-delivery.
    func navigate(to url: URL) {
        if !initialLoadDone { queuedJump = url; return }
        webView.load(URLRequest(url: url))
        let marker = url.lastPathComponent
        guard marker.count > 1 else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 4) { [weak self] in
            guard let self = self else { return }
            if self.webView.url?.absoluteString.contains(marker) != true {
                self.webView.load(URLRequest(url: url))
            }
        }
    }

    /// Brief title-bar confirmation (the add-to-shortcuts click
    /// otherwise changes nothing visible in this window).
    func flashTitle(_ text: String) {
        guard let w = window else { return }
        let old = w.title
        w.title = text
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.6) { [weak self] in
            if self?.window?.title == text { self?.window?.title = old }
        }
    }

    required init?(coder: NSCoder) { fatalError() }

    /// WebKit leaves file picking to the host app: without this
    /// callback the page's attach ("+") button silently does
    /// nothing — no panel, no error (reported 2026-11-09).
    func webView(_ webView: WKWebView, runOpenPanelWith parameters: WKOpenPanelParameters, initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = parameters.allowsDirectories
        panel.allowsMultipleSelection = parameters.allowsMultipleSelection
        if let win = window {
            panel.beginSheetModal(for: win) { resp in
                completionHandler(resp == .OK ? panel.urls : nil)
            }
        } else {
            completionHandler(panel.runModal() == .OK ? panel.urls : nil)
        }
    }

    /// Links inside conversations that ask for a new window
    /// (target=_blank / window.open) go nowhere without this:
    /// WebKit drops the request when the delegate vends no web
    /// view, so chat answers' links looked dead (reported
    /// 2026-11-11). Route by host — muse.ai links load in this
    /// window (the account's session lives here; the default
    /// browser may be signed in to the other account), everything
    /// else goes to the default browser so the conversation the
    /// user is reading stays put.
    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration, for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        guard let url = navigationAction.request.url else { return nil }
        if navigationAction.shouldPerformDownload {
            // A download link that asks for a new window lands here,
            // not in the navigation policy below; start the download
            // on this web view so the download delegate owns the file.
            webView.startDownload(using: navigationAction.request) { [weak self] download in
                guard let self = self else { return }
                download.delegate = self
            }
            return nil
        }
        if url.scheme == "about" || Self.authHosts.contains(url.host ?? "") {
            // Connector OAuth (dev46): the sign-in popup starts as
            // about:blank, then navigates to the identity provider.
            // Sending it to macOS (the old fall-through for every
            // non-muse.ai URL) produced the "no application set to
            // open about:blank" dialog, and a real provider URL in
            // the default browser could never complete the flow:
            // that browser is not signed into this account and has
            // no opener window to report back to. Known identity
            // hosts and blank placeholders therefore get a real
            // child window on the SAME configuration, which carries
            // this account's own data store.
            return makeAuthPopup(configuration: configuration)
        }
        if url.host == "muse.ai" || url.host?.hasSuffix(".muse.ai") == true {
            webView.load(navigationAction.request)
        } else {
            logLine("Muse webview slot \(slot) external link -> browser: \(url.host ?? url.scheme ?? "?")")
            NSWorkspace.shared.open(url)
        }
        return nil
    }

    /// Popup web views kept alive until they close (dev46).
    private var authPopups: [AuthPopup] = []

    /// One OAuth popup: its window and web view, retained
    /// together (dev47). dev46 kept only the web view and let the
    /// window's lifetime ride on AppKit defaults; when a popup
    /// closed, the window could deallocate while its transform
    /// animation still held references, and the app died in
    /// _NSWindowTransformAnimation teardown (crash report
    /// 2026-11-13 19:47, EXC_BAD_ACCESS, main thread).
    private final class AuthPopup {
        let window: NSWindow
        let webView: WKWebView
        var closeObserver: NSObjectProtocol?
        init(window: NSWindow, webView: WKWebView) {
            self.window = window
            self.webView = webView
        }
        deinit {
            if let o = closeObserver { NotificationCenter.default.removeObserver(o) }
        }
    }

    /// Identity-provider hosts whose sign-in flows must stay
    /// inside the account window instead of the default browser.
    private static let authHosts: Set<String> = ["accounts.google.com", "login.microsoftonline.com",
        "login.live.com", "appleid.apple.com", "github.com", "app.slack.com", "www.facebook.com"]

    private func makeAuthPopup(configuration: WKWebViewConfiguration) -> WKWebView {
        let popup = WKWebView(frame: NSRect(x: 0, y: 0, width: 520, height: 640), configuration: configuration)
        popup.uiDelegate = self
        popup.navigationDelegate = self
        popup.customUserAgent = kSafariUA
        let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 640),
                           styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        win.isReleasedWhenClosed = false
        win.title = L("授权登录")
        win.contentView = popup
        let holder = AuthPopup(window: win, webView: popup)
        holder.closeObserver = NotificationCenter.default.addObserver(forName: NSWindow.willCloseNotification, object: win, queue: .main) { [weak self] _ in
            // Drop the holder on the next runloop turn, after
            // AppKit has finished the close animation that still
            // references the window and its content.
            DispatchQueue.main.async { self?.authPopups.removeAll { $0 === holder } }
        }
        authPopups.append(holder)
        win.center()
        win.makeKeyAndOrderFront(nil)
        logLine("Muse webview slot \(slot) auth popup opened")
        return popup
    }

    func webViewDidClose(_ webView: WKWebView) {
        if let holder = authPopups.first(where: { $0.webView === webView }) {
            holder.window.close()
            logLine("Muse webview slot \(slot) auth popup closed by page")
        }
    }

    /// Popup navigation probe (dev47): log only the host of each
    /// navigation inside an auth popup, so a failed sign-in flow
    /// shows where it went (Muse login? identity provider?)
    /// without recording URLs, which carry OAuth state values.
    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if authPopups.contains(where: { $0.webView === webView }) {
            logLine("Muse webview slot \(slot) auth popup nav -> \(webView.url?.host ?? "?")")
        }
    }

    // MARK: Downloads (dev39)

    /// Downloads had no owner at all: this controller was only the
    /// UI delegate, with no navigation or download delegate, so a
    /// file response had nowhere to go and the click silently died
    /// — the download-side sibling of the dev29 upload and dev38
    /// new-window bugs (reported 2026-11-11). Standard WebKit
    /// route (WKDownload, macOS 11.3+): turn download-intent
    /// navigations and responses the web view cannot display — or
    /// that the server marks as an attachment — into a WKDownload
    /// and own it here. Runs only on a download click: no timers,
    /// no polling, nothing resident.
    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction, preferences: WKWebpagePreferences, decisionHandler: @escaping (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download, preferences)
        } else {
            decisionHandler(.allow, preferences)
        }
    }

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse, decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        if let http = navigationResponse.response as? HTTPURLResponse,
           let disp = http.value(forHTTPHeaderField: "Content-Disposition"),
           disp.lowercased().contains("attachment") {
            decisionHandler(.download)
        } else if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        download.delegate = self
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        download.delegate = self
    }

    /// Destination per in-flight download, so the finish handler
    /// can name the file it landed.
    private var downloadDestinations: [ObjectIdentifier: URL] = [:]

    /// Save panel per download (dev72): dev39's silent straight-
    /// to-Downloads route left no visible trace — clicks looked
    /// dead and repeat clicks piled up " 2", " 3" copies (user
    /// report 2026-11-21). The panel names the destination up
    /// front (default ~/Downloads); cancel cancels the download,
    /// and the panel itself handles overwrite confirmation.
    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse, suggestedFilename: String, completionHandler: @escaping (URL?) -> Void) {
        let raw = suggestedFilename.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = raw.isEmpty ? "download" : (raw as NSString).lastPathComponent
        let panel = NSSavePanel()
        panel.nameFieldStringValue = base
        panel.canCreateDirectories = true
        panel.directoryURL = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first
        let key = ObjectIdentifier(download)
        let finish: (NSApplication.ModalResponse) -> Void = { [weak self] resp in
            guard let self else { completionHandler(nil); return }
            guard resp == .OK, let url = panel.url else {
                logLine("Muse webview slot \(self.slot + 1) download cancelled at save panel")
                completionHandler(nil)
                return
            }
            self.downloadDestinations[key] = url
            logLine("Muse webview slot \(self.slot + 1) download start: \(url.lastPathComponent)")
            self.flashTitle(L("正在下载：%@", url.lastPathComponent))
            completionHandler(url)
        }
        if let win = window ?? webView.window {
            panel.beginSheetModal(for: win, completionHandler: finish)
        } else {
            finish(panel.runModal())
        }
    }

    /// Download feedback in Notification Centre (dev72): the
    /// 1.6 s title flash proved too easy to miss. Mirrors the
    /// AppDelegate notify idiom; fires only on download events,
    /// so the resident cost stays zero.
    private func notifyDownload(title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: "download-\(UUID().uuidString)", content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { err in
            if let err = err { logLine("download notify failed: \(err.localizedDescription)") }
        }
        logLine("download notify: \(title) — \(body)")
    }

    func downloadDidFinish(_ download: WKDownload) {
        let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        let name = url?.lastPathComponent ?? "file"
        logLine("Muse webview slot \(slot + 1) download finished: \(name)")
        flashTitle(L("已下载：%@", name))
        let folder = url?.deletingLastPathComponent().lastPathComponent ?? "Downloads"
        notifyDownload(title: L("下载完成"), body: "\(name) → \(folder)")
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let url = downloadDestinations.removeValue(forKey: ObjectIdentifier(download))
        logLine("Muse webview slot \(slot + 1) download failed: \(error.localizedDescription)")
        flashTitle(L("下载失败"))
        let name = url?.lastPathComponent ?? "file"
        notifyDownload(title: L("下载失败"), body: "\(name): \(error.localizedDescription)")
    }
}

// MARK: - Muse conversation shortcuts

/// One saved Muse conversation in an account's quick-jump list.
/// Stored per account under qm_claude_links_<id>, edited from the
/// Muse panel only — deliberately a separate family from the
/// Codex/GPT shortcuts (separate storage, editor and UI) so the
/// two can never mix or affect each other (user call 2026-11-10).
struct ClaudeLink: Codable {
    var name: String
    var url: String
}

final class ClaudeLinkEditorController: NSWindowController {
    private let slot: Int
    private let onSave: ([ClaudeLink]) -> Void
    private var draft: [ClaudeLink]
    private var nameFields: [NSTextField] = []
    private var urlFields: [NSTextField] = []
    private let stack = NSStackView()

    init(slot: Int, accountName: String, links: [ClaudeLink], onSave: @escaping ([ClaudeLink]) -> Void) {
        self.slot = slot
        self.onSave = onSave
        self.draft = links
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("管理快捷对话") + " · " + accountName
        super.init(window: window)
        window.center()
        let hint = NSTextField(wrappingLabelWithString: L("给这个账号添加要快速跳转的对话，可加多条。在浏览器或网页窗里打开对话，复制地址栏的 muse.ai 链接粘进来；在面板里点条目，就按这个账号的打开方式直达（应用或网页窗）。"))
        hint.frame = NSRect(x: 16, y: 376, width: 548, height: 56)
        window.contentView?.addSubview(hint)
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 64, width: 548, height: 304))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 8
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor, constant: 8),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor, constant: 8),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -16),
        ])
        window.contentView?.addSubview(scroll)
        let addBtn = NSButton(title: L("＋ 添加一条"), target: self, action: #selector(addRow))
        addBtn.bezelStyle = .rounded
        addBtn.frame = NSRect(x: 16, y: 14, width: 110, height: 28)
        window.contentView?.addSubview(addBtn)
        let saveBtn = NSButton(title: L("保存"), target: self, action: #selector(saveClicked))
        saveBtn.bezelStyle = .rounded; saveBtn.keyEquivalent = "\r"
        saveBtn.frame = NSRect(x: 484, y: 14, width: 80, height: 28)
        window.contentView?.addSubview(saveBtn)
        let cancelBtn = NSButton(title: L("取消"), target: self, action: #selector(cancelClicked))
        cancelBtn.bezelStyle = .rounded
        cancelBtn.frame = NSRect(x: 396, y: 14, width: 80, height: 28)
        window.contentView?.addSubview(cancelBtn)
        rebuildRows()
    }

    required init?(coder: NSCoder) { fatalError() }

    private func harvest() {
        guard nameFields.count == draft.count, urlFields.count == draft.count else { return }
        for i in draft.indices {
            draft[i].name = nameFields[i].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            draft[i].url = urlFields[i].stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }

    private func rebuildRows() {
        for v in stack.arrangedSubviews { stack.removeArrangedSubview(v); v.removeFromSuperview() }
        nameFields = []
        urlFields = []
        for (i, link) in draft.enumerated() {
            let nameF = NSTextField(string: link.name)
            nameF.placeholderString = L("名称")
            nameF.translatesAutoresizingMaskIntoConstraints = false
            nameF.widthAnchor.constraint(equalToConstant: 110).isActive = true
            let urlF = NSTextField(string: link.url)
            urlF.placeholderString = L("粘贴 muse.ai 对话链接")
            urlF.translatesAutoresizingMaskIntoConstraints = false
            urlF.widthAnchor.constraint(equalToConstant: 330).isActive = true
            let del = NSButton(title: L("删除"), target: self, action: #selector(deleteRow(_:)))
            del.bezelStyle = .rounded
            del.tag = i
            let row = NSStackView(views: [nameF, urlF, del])
            row.orientation = .horizontal
            row.spacing = 6
            row.alignment = .centerY
            stack.addArrangedSubview(row)
            nameFields.append(nameF)
            urlFields.append(urlF)
        }
    }

    @objc private func addRow() {
        harvest()
        draft.append(ClaudeLink(name: "", url: ""))
        rebuildRows()
    }

    @objc private func deleteRow(_ sender: NSButton) {
        harvest()
        guard draft.indices.contains(sender.tag) else { return }
        draft.remove(at: sender.tag)
        rebuildRows()
    }

    @objc private func saveClicked() {
        harvest()
        let cleaned = draft.filter { !$0.url.isEmpty }.map { link -> ClaudeLink in
            var l = link
            if l.name.isEmpty { l.name = L("对话") }
            return l
        }
        onSave(cleaned)
        window?.close()
    }

    @objc private func cancelClicked() { window?.close() }
}

// MARK: - Ping thread picker

final class PingThreadPickerController: NSWindowController {
    var onPick: ((String, String) -> Void)?
    var onCreate: (() -> Void)?
    private var entries: [(id: String, name: String, updated: Date)] = []
    convenience init(entries: [(id: String, name: String, updated: Date)]) {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 460, height: 420),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("选择发送「你好」的对话")
        window.center()
        self.init(window: window)
        self.entries = entries
        let hint = NSTextField(wrappingLabelWithString: L("点一个对话作为目标。以后手动和自动发送都发到这个对话里。"))
        hint.frame = NSRect(x: 16, y: 372, width: 428, height: 36)
        window.contentView?.addSubview(hint)
        let scroll = NSScrollView(frame: NSRect(x: 16, y: 16, width: 428, height: 348))
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let stack = NSStackView()
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 6
        let df = DateFormatter(); df.locale = currentLocale; df.dateFormat = L("M月d日 HH:mm")
        let createBtn = NSButton(title: L("＋ 新建专用对话（推荐，这个对话平时别在应用里打开）"), target: self, action: #selector(pick(_:)))
        createBtn.bezelStyle = .rounded; createBtn.alignment = .left; createBtn.tag = -1
        createBtn.translatesAutoresizingMaskIntoConstraints = false
        createBtn.widthAnchor.constraint(equalToConstant: 396).isActive = true
        stack.addArrangedSubview(createBtn)
        for (i, e) in entries.enumerated() {
            let b = NSButton(title: "\(e.name)　·　\(df.string(from: e.updated))", target: self, action: #selector(pick(_:)))
            b.bezelStyle = .rounded; b.alignment = .left; b.tag = i
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 396).isActive = true
            stack.addArrangedSubview(b)
        }
        if entries.isEmpty {
            stack.addArrangedSubview(NSTextField(labelWithString: L("没读到对话列表（~/.codex/session_index.jsonl）")))
        }
        scroll.documentView = stack
        stack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: scroll.contentView.leadingAnchor, constant: 8),
            stack.topAnchor.constraint(equalTo: scroll.contentView.topAnchor, constant: 8),
            stack.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor, constant: -16),
        ])
        window.contentView?.addSubview(scroll)
    }
    @objc private func pick(_ sender: NSButton) {
        if sender.tag == -1 { onCreate?(); window?.close(); return }
        guard entries.indices.contains(sender.tag) else { return }
        let e = entries[sender.tag]
        onPick?(e.id, e.name)
        window?.close()
    }
}

// MARK: - App


// MARK: - External display brightness follow (dev58)
// Follow the built-in display's brightness (kept current by macOS
// ambient-light auto-brightness) onto external displays through
// DisplayServices -- the same channel the System Settings slider
// uses. Probed 2026-11-18: VCP writes via m1ddc are ignored by the
// PG27UQR's current pipeline, DisplayServices writes stick, HDR on
// included. Values are the system's 0...1 scale on both sides.
private enum DispBright {
    typealias GetFn = @convention(c) (UInt32, UnsafeMutablePointer<Float>) -> Int32
    typealias SetFn = @convention(c) (UInt32, Float) -> Int32
    private static let getFn: GetFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesGetBrightness") else { return nil }
        return unsafeBitCast(sym, to: GetFn.self)
    }()
    private static let setFn: SetFn? = {
        guard let h = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
              let sym = dlsym(h, "DisplayServicesSetBrightness") else { return nil }
        return unsafeBitCast(sym, to: SetFn.self)
    }()
    static func get(_ id: CGDirectDisplayID) -> Float? {
        guard let f = getFn else { return nil }
        var v: Float = 0
        return f(id, &v) == 0 ? v : nil
    }
    @discardableResult
    static func set(_ id: CGDirectDisplayID, _ v: Float) -> Bool {
        guard let f = setFn else { return false }
        return f(id, v) == 0
    }
    private static func onlineIDs() -> [CGDirectDisplayID] {
        var ids = [CGDirectDisplayID](repeating: 0, count: 8)
        var n: UInt32 = 0
        CGGetOnlineDisplayList(8, &ids, &n)
        return Array(ids.prefix(Int(n)))
    }
    static func builtinID() -> CGDirectDisplayID? { onlineIDs().first { CGDisplayIsBuiltin($0) != 0 } }
    static func externalIDs() -> [CGDirectDisplayID] { onlineIDs().filter { CGDisplayIsBuiltin($0) == 0 } }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, UNUserNotificationCenterDelegate {
    private var claudeClients: [ClaudeClient] = []
    private let codexClient = CodexClient()
    private let stats = CodexStats()

    private var codexItem: NSStatusItem!
    private var claudeItem: NSStatusItem!
    private let codexPopover = NSPopover()
    private let claudePopover = NSPopover()
    private let sysPopover = NSPopover()
    private var sysItem: NSStatusItem!
    private var sysPanelStack: NSStackView?
    private let sysMemBox = NSStackView()
    private let sysEnergyBox = NSStackView()
    private let sysSelf = TipTextField.makeLabel("")
    private var sysTimer: Timer?
    private var sysPrevGroups: [String: (energy: UInt64, cpu: UInt64, time: Date)] = [:]
    private var sysSelfPrev: (cpu: TimeInterval, time: Date)?
    private var selfIdlePrev: (cpuSec: Double, time: Date)?
    private var sysIconCache: [String: NSImage] = [:]
    private let sysCPUBox = NSStackView()
    private let sysTotals = NSTextField(labelWithString: L("整机：…"))
    private let sparkCPU = SparkView()
    private let sparkMem = SparkView()
    private let sparkEnergy = SparkView()
    private let sparkNetDown = SparkView()
    private let sparkNetUp = SparkView()
    private let stripMem = ShareStripView()
    private let stripCPU = ShareStripView()
    private let stripEnergy = ShareStripView()
    private var sysTotCPUFrac01: Double = 0
    private var sysMemUsedFrac01: Double = 0
    private var sysPinned = UserDefaults.standard.bool(forKey: "qm_sys_pin")
    private let sysPinBtn = NSButton()
    private let sysCapMem = TipTextField.makeLabel("")
    private let sysCapCPU = TipTextField.makeLabel("")
    private let sysCapEnergy = TipTextField.makeLabel("")
    private let netCapDown = TipTextField.makeLabel("")
    private let netCapUp = TipTextField.makeLabel("")
    private let netStats = TipTextField.makeLabel("")
    private var sysNetW: [NSLayoutConstraint] = []
    private var netPrev: (inB: UInt32, outB: UInt32, time: Date)?
    private var netTotalIn: UInt64 = 0
    private var netTotalOut: UInt64 = 0
    private var netLinkLogged = false
    private var netPeakDown: Double = 0
    private var netPeakUp: Double = 0
    private let gpuRing = RingGaugeView()
    private let batRing = RingGaugeView()
    private let gpuTitleL = TipTextField.makeLabel("")
    private let gpuSubL = TipTextField.makeLabel("")
    private let batTitleL = TipTextField.makeLabel("")
    private let batSubL = TipTextField.makeLabel("")
    private let powRing = RingGaugeView()
    private var powTeleWarned = false
    private let powTitleL = TipTextField.makeLabel("")
    private let powSubL = TipTextField.makeLabel("")
    private lazy var sysDesignMaxW: Double = computeDesignMaxW()
    private var sysPanelWidth: CGFloat = {
        let v = UserDefaults.standard.double(forKey: "qm_sys_width")
        return (v >= 600 && v <= 900) ? CGFloat(v) : 798
    }()
    private var sysInnerW: [NSLayoutConstraint] = []
    private var sysColW: [NSLayoutConstraint] = []
    private var sysDragStartWidth: CGFloat?
    private func sysColWidth() -> CGFloat { (sysPanelWidth - 22 - 20) / 3 }
    private var histCPU: [(Date, Double)] = []
    private var histMem: [(Date, Double)] = []
    private var histEnergy: [(Date, Double)] = []
    private var histNetDown: [(Date, Double)] = []
    private var histNetUp: [(Date, Double)] = []
    private var prevCPUTicks: (user: UInt64, sys: UInt64, idle: UInt64, nice: UInt64)?
    private let machFactor: Double = {
        var tb = mach_timebase_info_data_t()
        mach_timebase_info(&tb)
        return Double(tb.numer) / Double(tb.denom)
    }()
    private let codexHover = HoverTracker()
    private var codexHovering = false
    private var outsideClickMonitor: Any?

    private var codexUsage: CodexUsage?
    private var codexStatus = L("尚未获取")
    private var codexCredits: [ResetCredit]?
    private var claudeUsages: [ClaudeUsage?] = []
    private var claudeStatuses: [String] = []
    /// (Re)build the per-account API clients and state arrays from
    /// the roster (dev43). Called at launch and whenever Settings
    /// adds or removes an account. Usage state resets on a roster
    /// change; the next fetch repopulates every account.
    private func rebuildClaudeClients() {
        let accounts = claudeAccounts()
        claudeClients = accounts.enumerated().map { i, a in
            let c = ClaudeClient(cookieKey: claudeCookieKey(a.id))
            c.slot = i
            c.healer = { [weak self] done in self?.healClaudeCookie(slot: i, done: done) }
            return c
        }
        claudeUsages = [ClaudeUsage?](repeating: nil, count: accounts.count)
        claudeStatuses = [String](repeating: L("尚未获取"), count: accounts.count)
        claudeFetching = [Bool](repeating: false, count: accounts.count)
        lastClaudeFetch = [Date](repeating: .distantPast, count: accounts.count)
        if claudePrimary >= accounts.count { claudePrimary = 0 }
    }

    /// dev43 "web" cookie source: read the account's session out of
    /// its own web window's data store and mirror it into the
    /// account's cookie key, so the API client and the window always
    /// ride the same session. Reports whether a muse.ai session was
    /// found at all.
    /// WKWebsiteDataStore(forIdentifier:) must be obtained on the
    /// main thread: with a cold store (its web window closed and
    /// released, dev51) a call from the URLSession delegate queue
    /// traps inside WebKit — EXC_BREAKPOINT in allDataStores(),
    /// crash 2026-11-22 14:15 on the healer path right after a
    /// cookie-source switch. Hop to main first; every harvest
    /// caller (fetch, healer, Settings) funnels through here.
    private func harvestWebCookie(slot i: Int, done: @escaping (Bool) -> Void) {
        if Thread.isMainThread {
            harvestWebCookieOnMain(slot: i, done: done)
        } else {
            logLine("harvest hop to main (slot \(i + 1))")
            DispatchQueue.main.async { [weak self] in
                guard let self else { done(false); return }
                self.harvestWebCookieOnMain(slot: i, done: done)
            }
        }
    }

    private func harvestWebCookieOnMain(slot i: Int, done: @escaping (Bool) -> Void) {
        guard let id = claudeAccountID(at: i),
              let uuid = UUID(uuidString: claudeAccounts()[i].storeID) else { done(false); return }
        let store = WKWebsiteDataStore(forIdentifier: uuid)
        store.httpCookieStore.getAllCookies { cookies in
            let mine = cookies.filter { $0.domain.hasSuffix("muse.ai") && !$0.value.isEmpty }
            guard !mine.isEmpty else { done(false); return }
            let header = mine.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
            let key = claudeCookieKey(id)
            if UserDefaults.standard.string(forKey: key) != header {
                UserDefaults.standard.set(header, forKey: key)
                logLine("Muse[\(i + 1)] web cookie harvested (\(mine.count) cookies)")
            }
            done(true)
        }
    }

    private func claudeSurface(_ i: Int) -> String {
        guard let id = claudeAccountID(at: i) else { return "web" }
        let stored = UserDefaults.standard.string(forKey: "qm_claude_surface_" + id) ?? (id == "a1" ? "app" : "web")
        // Only the primary account may open in the Muse app: the
        // app holds exactly one sign-in, so an "app" surface on any
        // other account would land in the primary's conversations.
        return (stored == "app" && i != claudePrimary) ? "web" : stored
    }

    /// Parse a stored Cookie header into real cookies for muse.ai.
    private func museCookies(from raw: String) -> [HTTPCookie] {
        var out: [HTTPCookie] = []
        for part in raw.split(separator: ";") {
            let kv = part.split(separator: "=", maxSplits: 1).map { $0.trimmingCharacters(in: .whitespaces) }
            guard kv.count == 2, !kv[0].isEmpty else { continue }
            if let c = HTTPCookie(properties: [.domain: ".muse.ai", .path: "/", .name: kv[0], .value: kv[1]]) {
                out.append(c)
            }
        }
        return out
    }

    @objc private func openClaudeRowClicked(_ sender: NSButton) { openClaudeSurface(slot: sender.tag) }

    /// The account's web-window controller, created or rebuilt when
    /// its cookie changed. Shared by the plain surface open and by
    /// conversation jumps.
    private func ensureWebWC(_ i: Int) -> ClaudeWebWindowController? {
        guard let id = claudeAccountID(at: i) else { return nil }
        let webMode = claudeCookieMode(i) == "web"
        let raw = UserDefaults.standard.string(forKey: claudeCookieKey(id)) ?? ""
        // Web-mode windows own their session: never seeded from the
        // mirrored cookie and never rebuilt for cookie churn — the
        // stamp is the store id, constant for the account's life.
        let stamp = webMode ? "web:" + claudeAccounts()[i].storeID : raw
        if webWCs[i] == nil || webStamps[i] != stamp {
            webWCs[i]?.close()
            let wc = ClaudeWebWindowController(cookies: webMode ? [] : museCookies(from: raw), stamp: stamp, slot: i, storeID: claudeAccounts()[i].storeID)
            wc.onAddToShortcuts = { [weak self] slot, name, url in
                self?.addClaudeLinkFromWeb(slot: slot, name: name, url: url)
            }
            wc.onClosed = { [weak self] closed in
                guard let self = self else { return }
                // Identity check: a rebuild may already have put a
                // newer controller in this slot (this one was closed
                // by the rebuild itself); release only our own entry.
                if self.webWCs[closed.slot] === closed {
                    self.webWCs[closed.slot] = nil
                    self.webStamps[closed.slot] = nil
                    logLine("Muse webview slot \(closed.slot + 1) released on close")
                }
            }
            webWCs[i] = wc
            webStamps[i] = stamp
        }
        return webWCs[i]
    }

    /// Show an account's web window without navigating anywhere.
    /// Used by the plain surface open for "web" accounts, and by
    /// the panel's web-window button for "app" accounts — their
    /// conversations can only be captured from a web window (the
    /// app offers no link), so the window must be reachable for
    /// every account.
    private func showWebWindow(_ i: Int) {
        guard let wc = ensureWebWC(i) else { return }
        wc.window?.title = L("%@ · Muse 网页", claudeName(i))
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// Wake one account where it lives: the official app for "app" accounts,
    /// muse.ai in that account's own Chrome profile for "web" accounts.
    private func openClaudeSurface(slot i: Int) {
        if claudeSurface(i) == "app" {
            if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.meta.endo") {
                NSWorkspace.shared.openApplication(at: url, configuration: NSWorkspace.OpenConfiguration(), completionHandler: nil)
                logLine("Muse open app (slot \(i + 1))")
            } else {
                logLine("Muse app not found")
            }
            return
        }
        showWebWindow(i)
        logLine("Muse open webview slot \(i + 1)")
    }

    /// Quick-jump to one Muse conversation through the account it
    /// belongs to (user request 2026-11-10: same wake-and-jump as
    /// the Codex/GPT shortcuts, app and web both). "app" accounts
    /// hand the link to the Muse app with the usual cold-start
    /// re-delivery; whether the app routes a muse.ai URL to the
    /// conversation is its own call — if the hand-off errors, or
    /// the app is missing, the account's web window is the
    /// guaranteed landing. "web" accounts jump in their web window.
    private func jumpToClaudeConversation(slot i: Int, url: URL) {
        if claudeSurface(i) == "app" {
            if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.meta.endo") {
                logLine("Muse jump app slot \(i + 1) \(url.absoluteString)")
                ShortcutsController.deliver(url, to: appURL) { [weak self] in
                    logLine("Muse jump app hand-off failed, web fallback slot \(i + 1)")
                    self?.openClaudeWebJump(slot: i, url: url)
                }
                return
            }
            logLine("Muse jump: app not found, web fallback slot \(i + 1)")
        }
        openClaudeWebJump(slot: i, url: url)
    }

    private func openClaudeWebJump(slot i: Int, url: URL) {
        guard let wc = ensureWebWC(i) else { return }
        wc.window?.title = L("%@ · Muse 网页", claudeName(i))
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
        wc.navigate(to: url)
        logLine("Muse jump web slot \(i + 1) \(url.absoluteString)")
    }

    // MARK: Muse conversation shortcuts (per account, panel-owned)

    private func claudeLinks(_ slot: Int) -> [ClaudeLink] {
        guard let id = claudeAccountID(at: slot),
              let data = UserDefaults.standard.data(forKey: "qm_claude_links_" + id),
              let list = try? JSONDecoder().decode([ClaudeLink].self, from: data) else { return [] }
        return list
    }

    private func setClaudeLinks(_ slot: Int, _ list: [ClaudeLink]) {
        if let data = try? JSONEncoder().encode(list) {
            if let id = claudeAccountID(at: slot) {
                UserDefaults.standard.set(data, forKey: "qm_claude_links_" + id)
            }
        }
        logLine("Muse links saved slot \(slot + 1) n=\(list.count)")
        claudeLinksDirty = true
    }

    /// A web window's right-click "add current conversation": the
    /// page title becomes the entry name (generic titles fall back
    /// to a plain label; renaming lives in the editor). Duplicate
    /// URLs are refused with their own title-bar flash.
    private func addClaudeLinkFromWeb(slot: Int, name: String, url: URL) {
        let link = url.absoluteString
        var list = claudeLinks(slot)
        if list.contains(where: { $0.url == link }) {
            webWCs[slot]?.flashTitle(L("已在快捷对话中"))
            logLine("Muse link add skipped (dup) slot \(slot + 1)")
            return
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let display = (trimmed.isEmpty || trimmed == "Muse" || trimmed == "muse.ai") ? L("对话") : trimmed
        list.append(ClaudeLink(name: display, url: link))
        setClaudeLinks(slot, list)
        rebuildClaudeLinkBoxes()
        webWCs[slot]?.flashTitle(L("已加入快捷对话"))
        logLine("Muse link added slot \(slot + 1) \(link)")
    }

    /// Panel display order: primary account first, the rest in
    /// roster order (dev43).
    private func claudeDisplayOrder() -> [Int] {
        let n = claudeAccounts().count
        guard n > 0 else { return [] }
        let p = min(claudePrimary, n - 1)
        return [p] + (0..<n).filter { $0 != p }
    }

    /// Rebuild the Muse panel's account rows from the roster.
    /// Called at panel build, on roster changes and on primary
    /// changes. Each row: usage line, extra/open line, quick-link
    /// box, and (for non-primary rows) a set-primary button.
    private func rebuildClaudeRows() {
        for v in muRowsStack.arrangedSubviews { muRowsStack.removeArrangedSubview(v); v.removeFromSuperview() }
        muRowViews = []
        for (pos, account) in claudeDisplayOrder().enumerated() {
            if pos > 0 {
                let sep = separator()
                muRowsStack.addArrangedSubview(sep)
                sep.widthAnchor.constraint(equalToConstant: 252).isActive = true
            }
            let rv = ClaudeRowViews(account: account)
            rv.extra.font = NSFont.systemFont(ofSize: 11.5)
            rv.extra.lineBreakMode = .byTruncatingTail
            rv.extra.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            rv.openBtn.target = self; rv.openBtn.action = #selector(openClaudeRowClicked(_:))
            rv.openBtn.bezelStyle = .rounded; rv.openBtn.font = NSFont.systemFont(ofSize: 12)
            rv.openBtn.tag = account
            let openRow = NSStackView(views: [rv.extra, flexSpacer(), rv.openBtn])
            openRow.orientation = .horizontal; openRow.spacing = 8; openRow.alignment = .centerY
            openRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
            rv.linkBox.orientation = .vertical; rv.linkBox.alignment = .leading; rv.linkBox.spacing = 3
            rv.linkBox.widthAnchor.constraint(equalToConstant: 252).isActive = true
            muRowsStack.addArrangedSubview(rv.row)
            muRowsStack.addArrangedSubview(openRow)
            muRowsStack.addArrangedSubview(rv.linkBox)
            if account != claudePrimary {
                rv.primaryBtn.target = self; rv.primaryBtn.action = #selector(setClaudePrimaryClicked(_:))
                rv.primaryBtn.bezelStyle = .rounded; rv.primaryBtn.font = NSFont.systemFont(ofSize: 12)
                rv.primaryBtn.tag = account
                muRowsStack.addArrangedSubview(rightRow(rv.primaryBtn))
            }
            muRowViews.append(rv)
        }
        rebuildClaudeLinkBoxes()
    }

    private func rebuildClaudeLinkBoxes() {
        for rv in muRowViews { rebuildClaudeLinkBox(rv.linkBox, account: rv.account) }
    }

    private func rebuildClaudeLinkBox(_ box: NSStackView, account slot: Int) {
        for v in box.arrangedSubviews { box.removeArrangedSubview(v); v.removeFromSuperview() }
        let head = sectionHead(L("快捷对话"))
        box.addArrangedSubview(head)
        for (idx, link) in claudeLinks(slot).enumerated() {
            let b = NSButton(title: "↗ " + (link.name.isEmpty ? link.url : link.name),
                             target: self, action: #selector(jumpClaudeLinkClicked(_:)))
            b.isBordered = false
            b.alignment = .left
            b.font = NSFont.systemFont(ofSize: 12)
            b.contentTintColor = .controlAccentColor
            b.cell?.lineBreakMode = .byTruncatingTail
            b.tag = slot * 1000 + idx
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(lessThanOrEqualToConstant: 252).isActive = true
            box.addArrangedSubview(b)
        }
        let mg = NSButton(title: L("管理…"), target: self, action: #selector(manageClaudeLinksClicked(_:)))
        mg.tag = slot
        mg.isBordered = false
        mg.font = NSFont.systemFont(ofSize: 11.5)
        mg.contentTintColor = .secondaryLabelColor
        let mgRow = NSStackView()
        mgRow.orientation = .horizontal
        // "App" accounts get a web-window entry here: their
        // conversations can only be captured from a web window
        // (the app hands out no link), so the capture path must
        // be reachable without switching the account's surface.
        if claudeSurface(slot) == "app" {
            let wb = NSButton(title: L("网页窗"), target: self, action: #selector(openWebWinClicked(_:)))
            wb.tag = slot
            wb.isBordered = false
            wb.font = NSFont.systemFont(ofSize: 11.5)
            wb.contentTintColor = .controlAccentColor
            mgRow.addArrangedSubview(wb)
        }
        mgRow.addArrangedSubview(flexSpacer())
        mgRow.addArrangedSubview(mg)
        mgRow.translatesAutoresizingMaskIntoConstraints = false
        mgRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        box.addArrangedSubview(mgRow)
    }

    @objc private func jumpClaudeLinkClicked(_ sender: NSButton) {
        let slot = sender.tag / 1000, idx = sender.tag % 1000
        let links = claudeLinks(slot)
        guard links.indices.contains(idx),
              let url = URL(string: links[idx].url.trimmingCharacters(in: .whitespacesAndNewlines)) else { return }
        claudePopover.performClose(nil)
        jumpToClaudeConversation(slot: slot, url: url)
    }

    @objc private func manageClaudeLinksClicked(_ sender: NSButton) { openClaudeLinkEditor(slot: sender.tag) }

    @objc private func openWebWinClicked(_ sender: NSButton) {
        claudePopover.performClose(nil)
        showWebWindow(sender.tag)
        logLine("Muse panel webwin slot \(sender.tag + 1)")
    }

    private func openClaudeLinkEditor(slot: Int) {
        let wc = ClaudeLinkEditorController(slot: slot, accountName: claudeName(slot), links: claudeLinks(slot)) { [weak self] list in
            guard let self = self else { return }
            self.setClaudeLinks(slot, list)
            self.rebuildClaudeLinkBoxes()
        }
        claudeLinkEditorWC = wc
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    private func claudeName(_ i: Int) -> String {
        claudeCustomName(i) ?? L("账号 %d", i + 1)
    }

    private func claudeCustomName(_ i: Int) -> String? {
        guard let id = claudeAccountID(at: i) else { return nil }
        let s = (UserDefaults.standard.string(forKey: "qm_claude_name_" + id) ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return s.isEmpty ? nil : s
    }

    private var compactMode: Bool { UserDefaults.standard.bool(forKey: "qm_compact") }

    /// Settings: when on, the bar keeps itself whole — it never
    /// shrinks or hides the system item to make room for other
    /// apps' icons; if space runs out, macOS parks what it parks.
    private var barSelfPriority: Bool { UserDefaults.standard.bool(forKey: "qm_bar_self_priority") }

    /// Adaptive bar rungs (after Glancebar's "never evicted" design):
    /// 0 = full titles with countdowns, 1 = percentages/pool only,
    /// 2 = rung 1 plus the system item hides itself. evaluateBarRung
    /// moves between them from measured menu-bar space.
    private var barRung = 0
    private var occMissStreak = 0
    private var roomyStreak = 0
    /// Last headroom measured on a notch screen. Step-up answers to
    /// this whenever a notch screen is connected (see evaluateBarRung).
    private var notchHeadroom: CGFloat? = nil
    private var lastRungChange = Date.distantPast
    private var rungUpDelay: TimeInterval = 60
    private var rungEvaluating = false
    private var rungApplying = false
    private var showCountdown: Bool { !compactMode && barRung == 0 }
    private var claudePrimary: Int {
        get { min(max(UserDefaults.standard.integer(forKey: "qm_claude_primary"), 0), max(0, claudeAccounts().count - 1)) }
        set { UserDefaults.standard.set(newValue, forKey: "qm_claude_primary") }
    }

    private func hasCookie(_ i: Int) -> Bool {
        // "web" accounts are configured by construction: their
        // session lives in the web window's store, and a fetch
        // reports 未在网页窗登录 until the user signs in there.
        if claudeCookieMode(i) == "web" { return true }
        guard let id = claudeAccountID(at: i) else { return false }
        return !(UserDefaults.standard.string(forKey: claudeCookieKey(id)) ?? "").isEmpty
    }
    private var todayStat = DayStat()
    private var weekStat = DayStat()
    private var statsUpdated: Date?

    private var lastCodexFetch = Date.distantPast
    private var lastCreditsFetch = Date.distantPast
    private var lastClaudeFetch: [Date] = []
    private var lastStatsFetch = Date.distantPast
    private var codexFetching = false
    private var creditsFetching = false
    private var claudeFetching: [Bool] = []
    private var statsFetching = false

    private var cookieWC: CookieWindowController?

    // Notification + prediction state
    private var prevUsed: [String: Double] = [:]
    private var lowNotified: [String: Bool] = [:]
    private var creditNotified = Set<String>()
    private var sessionSamples: [(Date, Double)] = []

    // Codex panel
    private let cxSessionRow = BarRow()
    private let cxBurn = NSTextField(labelWithString: "")
    private let cxWeekBurn = NSTextField(labelWithString: "")
    private let cxWeeklyRow = BarRow()
    private let cxCredits = NSTextField(labelWithString: "")
    private let cxStatHead = NSTextField(labelWithString: L("用量统计（估算）"))
    private let cxToday = NSTextField(labelWithString: "")
    private let cxWeek = NSTextField(labelWithString: "")
    private let cxUpdated = TipTextField.makeLabel("")
    private let cxShortcutPop = NSPopUpButton()
    // Ping (卡五小时窗口)
    private let pingHead = NSTextField(labelWithString: L("卡五小时窗口"))
    private let pingToggle = NSButton()
    private let pingBox = NSStackView()
    private var codexPanelStack: NSStackView?
    private var claudePanelStack: NSStackView?
    private let pingTarget = TipTextField.makeLabel("")
    private let pingStatus = TipTextField.makeLabel(L("尚未发送"))
    private let pingHistory = TipTextField.makeLabel("")
    private let cxLangPop = NSPopUpButton()
    private let muLangPop = NSPopUpButton()
    private let pingAuto = NSSwitch()
    private let pingAutoWeekly = NSSwitch()
    private let pingModeSeg = NSSegmentedControl()
    private let pingPlanHourPop = NSPopUpButton()
    private let pingPlanWinPop = NSPopUpButton()
    private let pingPlanRow = NSStackView()
    private let pingPlanTotal = NSTextField(labelWithString: "")
    private let digestHead = NSTextField(labelWithString: L("每日小结"))
    private let digestSwitch = NSSwitch()
    private let digestHourPop = NSPopUpButton()
    private var lastWeeklyBoundary: Date?
    private var pingPickerWC: PingThreadPickerController?
    private var lastSessionBoundary: Date?
    private var pingSending = false
    private var pingCooldownUntil = Date.distantPast
    private var pingTouched = false
    // Muse panel (two accounts)
    /// dev43: one view bundle per Muse account row in the panel,
    /// rebuilt whenever the roster or the primary changes. Rows are
    /// displayed primary-first; each bundle knows its account index.
    private final class ClaudeRowViews {
        let account: Int
        let row = BarRow()
        let extra = TipTextField.makeLabel("")
        let openBtn = NSButton(title: "", target: nil, action: nil)
        let primaryBtn = NSButton(title: "", target: nil, action: nil)
        /// Per-account quick-jump link list, shown under the
        /// account's row in this panel only (kept apart from the
        /// Codex/GPT list).
        let linkBox = NSStackView()
        init(account: Int) { self.account = account }
    }
    private var muRowViews: [ClaudeRowViews] = []
    private let muRowsStack = NSStackView()
    /// Scroll container for the account list in the Muse panel
    /// (dev52): with five accounts the bare stack outgrew the
    /// screen and the popover's bottom rows were unreachable.
    /// Only the account list scrolls; the title, auto-switch row,
    /// language row and buttons stay fixed outside it.
    private let muScrollView = NSScrollView()
    private var muScrollHeight: NSLayoutConstraint?
    /// The height the scroll area is currently allowed: the full
    /// rows height, capped by syncPanelSize so the whole popover
    /// fits the screen. measuredHeight reports this for the
    /// scroll view (an NSScrollView's own fitting size says
    /// nothing about its document).
    private var muScrollCappedHeight: CGFloat = 0
    private var claudeLinksDirty = false
    private var claudeLinkEditorWC: ClaudeLinkEditorController?
    private let muUpdated = TipTextField.makeLabel("")
    private var webWCs: [Int: ClaudeWebWindowController] = [:]
    private var webStamps: [Int: String] = [:]
    private let muAutoSwitch = NSSwitch()
    private let claudeHover = HoverTracker()
    private var claudeHovering = false
    private lazy var codexAppIcon = appIconImage(bundleIds: ["com.openai.chatgpt", "com.openai.codex"], fallbackSymbol: "terminal")
    private lazy var claudeAppIcon = appIconImage(bundleIds: ["com.meta.endo"], fallbackSymbol: "sparkles")

    /// An accessory app ships without a main menu, which silently
    /// kills the standard key equivalents (Cmd+X/C/V/A) in every
    /// window: AppKit dispatches them through the Edit menu, and
    /// there was none. Copy/paste in the web windows was dead
    /// because of this (reported 2026-11-09). The menu is never
    /// displayed (accessory policy) but key dispatch works.
    private func installMainMenu() {
        let main = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(NSMenuItem(title: L("退出 QuotaMeter"), action: #selector(NSApplication.terminate(_:)), keyEquivalent: ""))
        appItem.submenu = appMenu
        main.addItem(appItem)
        let winItem = NSMenuItem()
        let winMenu = NSMenu(title: L("窗口"))
        winMenu.addItem(NSMenuItem(title: L("关闭窗口"), action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w"))
        winItem.submenu = winMenu
        main.addItem(winItem)
        let editItem = NSMenuItem()
        let edit = NSMenu(title: L("编辑"))
        edit.addItem(NSMenuItem(title: L("撤销"), action: Selector("undo:"), keyEquivalent: "z"))
        let redo = NSMenuItem(title: L("重做"), action: Selector("redo:"), keyEquivalent: "z")
        redo.keyEquivalentModifierMask = [.command, .shift]
        edit.addItem(redo)
        edit.addItem(.separator())
        edit.addItem(NSMenuItem(title: L("剪切"), action: #selector(NSText.cut(_:)), keyEquivalent: "x"))
        edit.addItem(NSMenuItem(title: L("拷贝"), action: #selector(NSText.copy(_:)), keyEquivalent: "c"))
        edit.addItem(NSMenuItem(title: L("粘贴"), action: #selector(NSText.paste(_:)), keyEquivalent: "v"))
        edit.addItem(NSMenuItem(title: L("全选"), action: #selector(NSText.selectAll(_:)), keyEquivalent: "a"))
        editItem.submenu = edit
        main.addItem(editItem)
        NSApp.mainMenu = main
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        rotateLogIfNeeded()
        installMainMenu()
        rebuildClaudeClients()
        ChromeImport.runSelfTestIfNeeded()
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { granted, _ in
            logLine("notification authorization: \(granted)")
        }
        backfillPingTokens()
        NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification, object: nil, queue: .main) { [weak self] _ in
            self?.evaluateBarRung()
        }
        NotificationCenter.default.addObserver(forName: Notification.Name("qmTextWrapToggled"), object: nil, queue: .main) { [weak self] _ in
            guard let self = self else { return }
            for pop in [self.codexPopover, self.claudePopover, self.sysPopover] where pop.isShown {
                self.syncPanelSize(pop)
            }
        }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.didWakeNotification, object: nil, queue: .main) { [weak self] _ in
            self?.syncExternalBrightness()
        }
        DistributedNotificationCenter.default().addObserver(forName: Notification.Name("com.apple.screenIsUnlocked"), object: nil, queue: .main) { [weak self] _ in
            self?.syncExternalBrightness()
        }
        if let b = DispBright.builtinID(), let bv = DispBright.get(b) {
            let exts = DispBright.externalIDs().compactMap { DispBright.get($0) }
            logLine("dispbright: builtin=\(String(format: "%.3f", bv)) ext=\(exts.map { String(format: "%.3f", $0) }.joined(separator: ","))")
        }
        repairBarPositions()
        codexItem = makeItem(image: ringIconImage(remaining: nil, icon: codexAppIcon), action: #selector(toggleCodex), name: "qm.codex2")
        claudeItem = makeItem(image: ringIconImage(remaining: nil, icon: claudeAppIcon), action: #selector(toggleClaude), name: "qm.claude")
        if let b = codexItem.button {
            codexHover.onEnter = { [weak self] in self?.codexHovering = true; self?.updateCodexUI() }
            codexHover.onExit = { [weak self] in self?.codexHovering = false; self?.updateCodexUI() }
            let ta = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: codexHover, userInfo: nil)
            b.addTrackingArea(ta)
        }
        if let b = claudeItem.button {
            claudeHover.onEnter = { [weak self] in self?.claudeHovering = true; self?.updateClaudeUI() }
            claudeHover.onExit = { [weak self] in self?.claudeHovering = false; self?.updateClaudeUI() }
            let ta = NSTrackingArea(rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect], owner: claudeHover, userInfo: nil)
            b.addTrackingArea(ta)
        }
        sysItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        sysItem.autosaveName = "qm.sys"
        sysItem.length = 22
        if let b = sysItem.button {
            let img = NSImage(systemSymbolName: "gauge.medium", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "gauge", accessibilityDescription: nil)
                ?? NSImage(systemSymbolName: "chart.bar.fill", accessibilityDescription: nil)
            img?.size = NSSize(width: 17, height: 17)
            b.image = img
            b.action = #selector(toggleSys)
            b.target = self
            b.toolTip = L("系统资源占用（内存 / 能耗 Top 5）")
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { [weak self] in
            guard let self = self else { return }
            for item in [self.claudeItem, self.codexItem, self.sysItem] {
                guard let item else { continue }
                let f = item.button?.window?.frame
                logLine("bar census: \(item.autosaveName) vis=\(item.isVisible) len=\(Int(item.length)) frame=\(f.map { "[\(Int($0.minX))..\(Int($0.maxX))]" } ?? "none")")
            }
        }
        buildPanels()
        schedulerTick()
        let t = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in self?.schedulerTick() }
        t.tolerance = 5
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    /// Fit a status item to the longest of the titles it can show
    /// WITHOUT a data change (its hover states, in the current
    /// rung's format — see evaluateBarRung): hovering then never
    /// resizes anything, which matters beside the notch, where a
    /// few points of growth make macOS evict a neighbouring item.
    /// Growth is instant (a longer title never clips); shrinking is
    /// lazy (2s), so brief states do not make neighbours jump.
    private var itemShrinkWork: [ObjectIdentifier: DispatchWorkItem] = [:]

    private func fitItemLength(_ item: NSStatusItem, candidates: [String]) {
        guard let b = item.button else { return }
        let font = b.font ?? NSFont.systemFont(ofSize: 12)
        var w: CGFloat = 0
        for t in candidates { w = max(w, (t as NSString).size(withAttributes: [.font: font]).width) }
        let target = ceil(22 + 5 + w + 3)
        let key = ObjectIdentifier(item)
        if target > item.length + 0.5 {
            itemShrinkWork[key]?.cancel()
            itemShrinkWork[key] = nil
            item.length = target
        } else if target < item.length - 0.5 {
            itemShrinkWork[key]?.cancel()
            if rungApplying {
                item.length = target
                return
            }
            let work = DispatchWorkItem { [weak item] in
                guard let item else { return }
                item.length = target
            }
            itemShrinkWork[key] = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 2, execute: work)
        } else {
            // Same width as the title now on screen — but an older
            // pending shrink may still be armed against a title that
            // is gone. Disarm it: left armed, it fires 2s later and
            // clips the current title (hovering back and forth over
            // the Codex item made its countdown vanish, 2026-11-09).
            itemShrinkWork[key]?.cancel()
            itemShrinkWork[key] = nil
        }
    }

    /// Measure the space our items actually got and step down before
    /// macOS evicts one of them. There is no overflow warning: an
    /// item that no longer fits beside the notch is silently parked
    /// under it or off the left edge (measured by hop.tools), but
    /// its window frame still reports where it landed — that, plus
    /// the screen's auxiliary top areas, is the ground truth here.
    /// Stepping down is immediate; stepping up needs real headroom
    /// (>= 120pt, or a notch-less screen) and a quiet interval that
    /// doubles after each eviction, so the bar cannot flap.
    /// The system can hide an item behind our back: a command-drag
    /// off the menu bar flips isVisible from the system side and,
    /// with an autosaveName set, that hidden state persists across
    /// launches — while applyBarRung only writes visibility on rung
    /// changes, so nothing ever brought the item back (2026-11-13:
    /// the gauge stayed gone under self-priority exactly this way;
    /// sysprobe caught vis=false at process start, rung 0, no rung
    /// line ever logged). Re-assert our own visibility state on
    /// every evaluation pass; this only fires when something is
    /// actually wrong.
    /// dev53: the two rings took turns holding one menu-bar slot
    /// (user report 2026-11-16: drag one out and it appears, but
    /// the other vanishes — Muse and GPT can never show at the
    /// same time). The autosaveNames are distinct in code, so the
    /// suspicion falls on the persisted preferred positions: if
    /// two records collapsed onto the same coordinate under some
    /// earlier build, every launch faithfully restores the fight.
    /// Census every StatusItem record once at launch (positions
    /// and visibility flags only — numbers, nothing sensitive),
    /// and if two of our three positions sit on top of each other,
    /// clear all three and let the system seat the items fresh in
    /// creation order.
    private func repairBarPositions() {
        logLine("bar config: selfPriority=\(barSelfPriority) rung=\(barRung)")
        let keys = UserDefaults.standard.dictionaryRepresentation().keys
            .filter { $0.contains("StatusItem") }.sorted()
        for k in keys {
            let v = UserDefaults.standard.object(forKey: k)
            logLine("bar record: \(k) = \(v.map { "\($0)" } ?? "nil")")
        }
        // dev56: the codex item was re-seated under a fresh
        // autosaveName (qm.codex2) after its qm.codex seat ended up
        // fully hidden behind the notch (user: "根本看不到 GPT").
        // A name with no saved position is seated by the system at
        // the left end of the extras row — the visible empty area —
        // like any newly added menu bar app. Drop the trapped
        // legacy record; the repair/census logic follows the new
        // name from here on.
        if UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position qm.codex") != nil {
            UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position qm.codex")
            logLine("bar record: legacy qm.codex position removed (item reseated as qm.codex2)")
        }
        let names = ["qm.claude", "qm.codex2", "qm.sys"]
        var pos: [String: Double] = [:]
        for n in names {
            if let d = UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position " + n) as? NSNumber {
                pos[n] = d.doubleValue
            }
        }
        let vals = Array(pos.values)
        var collision = false
        for i in vals.indices { for j in vals.indices where j > i {
            if abs(vals[i] - vals[j]) < 4 { collision = true }
        } }
        if collision {
            for n in names {
                UserDefaults.standard.removeObject(forKey: "NSStatusItem Preferred Position " + n)
            }
            logLine("bar position collision cleared: \(pos)")
        }
        // dev54: an item whose anchor lands it behind the notch is
        // invisible on the built-in screen while every ladder
        // detector still sees a healthy in-bounds "visible" window
        // — the notch is mid-screen, not an edge. Census proof
        // (2026-11-16 16:03): codex anchor 678 seated its frame at
        // [739..854] on the 1512-wide built-in; the notch spans
        // ~[662..851], so the ring sat under it all day while Muse
        // [998..1113] and sys [1113..1151] showed fine — and the
        // user's drag reshuffle seated Muse into the same dead
        // zone instead ("only one of the two can show"). If a
        // notched screen is connected, compute each item's
        // prospective frame from its anchor (re-read fresh: the
        // collision pass above may have cleared keys) and shift
        // any intersecting anchor right until it clears the notch.
        if let ns = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil }),
           let auxL = ns.auxiliaryTopLeftArea, let auxR = ns.auxiliaryTopRightArea {
            let W = ns.frame.width
            let notchMin = auxL.maxX - ns.frame.minX
            let notchMax = auxR.minX - ns.frame.minX
            let estLen: [String: Double] = ["qm.claude": 130, "qm.codex2": 130, "qm.sys": 40]
            var orig: [String: Double] = [:]
            for n in names {
                if let d = UserDefaults.standard.object(forKey: "NSStatusItem Preferred Position " + n) as? NSNumber {
                    orig[n] = d.doubleValue
                }
            }
            // dev55: dev54's absolute shift (clear the notch by 8)
            // under-delivered — foreign items whose anchors fall
            // between ours and the right edge interleave and pack
            // the shifted item back left (census: anchor 526 still
            // landed at [812..927], straddling the notch edge 848).
            // Reseat a trapped item so it HUGS its nearest healthy
            // right-of-notch neighbour instead (neighbour anchor
            // + 6): the interleave window shrinks to 6pt, too small
            // for any foreign item to squeeze into. A 20pt safety
            // band right of the notch counts as trapped, since the
            // prospective frame ignores packing slop.
            func trapped(_ n: String) -> Bool {
                guard let p = orig[n], let len = estLen[n] else { return false }
                let hi = W - p, lo = hi - len
                return lo < notchMax + 20 && hi > notchMin
            }
            func rightOfNotch(_ n: String) -> Bool {
                guard let p = orig[n], let len = estLen[n] else { return false }
                return (W - p) - len >= notchMax
            }
            for n in names where trapped(n) {
                let hug = names.filter { $0 != n && !trapped($0) && rightOfNotch($0) && (orig[$0] ?? .infinity) < (orig[n] ?? 0) }
                    .max(by: { (orig[$0] ?? 0) < (orig[$1] ?? 0) })
                let newPos: Double
                if let hug {
                    newPos = (orig[hug] ?? 0) + 6
                } else {
                    newPos = max(0, W - notchMax - (estLen[n] ?? 130) - 70)
                }
                UserDefaults.standard.set(newPos, forKey: "NSStatusItem Preferred Position " + n)
                logLine("bar notch repair: \(n) anchor \(Int(orig[n] ?? -1)) -> \(Int(newPos)) (notch [\(Int(notchMin))..\(Int(notchMax))], hug=\(hug ?? "none"))")
            }
        }
    }

    private func reassertItemVisibility() {
        for item in [codexItem, claudeItem] {
            if let item, !item.isVisible {
                item.isVisible = true
                logLine("item visibility re-asserted: \(item.autosaveName)")
            }
        }
        // dev74: the dashboard item is never hidden at any rung.
        // It is a 22 pt icon — hiding it bought almost no space
        // and cost it its seat: macOS re-seats a re-shown item by
        // its rough right-edge record, so it kept coming back in
        // the wrong place (user report 2026-11-22). Shrink-only.
        if let sysItem, !sysItem.isVisible {
            sysItem.isVisible = true
            logLine("sys item visibility re-asserted: true (rung \(barRung))")
        }
    }

    private func evaluateBarRung(fromTick: Bool = false) {
        guard !rungEvaluating else { return }
        rungEvaluating = true
        defer { rungEvaluating = false }
        reassertItemVisibility()
        if barSelfPriority {
            if barRung != 0 {
                let oldRung = barRung
                barRung = 0
                lastRungChange = Date()
                logLine("rung \(oldRung)->0 (self priority)")
                applyBarRung()
            }
            return
        }
        var evicted = false
        var headroom: CGFloat? = nil
        // dev56: notch geometry comes from the screen LIST, not
        // from the items' own window screen. The three items share
        // one window that migrates with menu-bar focus, and that
        // window's screen never exposed aux areas to this loop —
        // the notch branch stayed dead all day on 2026-11-16 while
        // GPT sat under the notch (zero rung changes since 11-13),
        // even though the launch repair, reading NSScreen.screens,
        // finds the notch every time. Frames are global, so
        // intersecting them with the notch rect is exact wherever
        // the window currently sits; headroom is only sampled for
        // frames inside the notched screen's own x-range, so a
        // window parked on another display cannot poison it.
        var notchRect: NSRect? = nil
        var notchScreenFrame: NSRect? = nil
        if let ns = NSScreen.screens.first(where: { $0.auxiliaryTopLeftArea != nil && $0.auxiliaryTopRightArea != nil }),
           let auxL = ns.auxiliaryTopLeftArea, let auxR = ns.auxiliaryTopRightArea {
            notchRect = NSRect(x: auxL.maxX, y: auxL.minY, width: auxR.minX - auxL.maxX, height: auxL.height)
            notchScreenFrame = ns.frame
        }
        for item in [claudeItem, codexItem, sysItem] {
            guard let item, let win = item.button?.window, let screen = win.screen else { continue }
            let f = win.frame
            if f.minX < screen.frame.minX - 2 { evicted = true }
            if let nr = notchRect, let nsf = notchScreenFrame {
                if f.maxX > nr.minX + 2, f.minX < nr.maxX - 2, f.maxY > nr.minY { evicted = true }
                if f.maxX > nsf.minX, f.minX < nsf.maxX {
                    headroom = min(headroom ?? .greatestFiniteMagnitude, f.minX - nr.maxX)
                }
            }
        }
        if fromTick, let nr = notchRect {
            let strad = [claudeItem, codexItem, sysItem].compactMap { $0?.button?.window?.frame }
                .filter { $0.maxX > nr.minX + 2 && $0.minX < nr.maxX - 2 }
            if !strad.isEmpty {
                let ws = codexItem?.button?.window?.screen
                logLine("rung probe: straddle \(strad.map { "[\(Int($0.minX))..\(Int($0.maxX)) y\(Int($0.minY))..\(Int($0.maxY))]" }.joined(separator: ",")) evicted=\(evicted) head=\(headroom.map { Int($0) } ?? -1) rung=\(barRung) winScreenAux=\(ws?.auxiliaryTopLeftArea != nil) selfPri=\(barSelfPriority)")
            }
        }
        // Occlusion: a parked item keeps a plausible frame (probe
        // 2026-11-09 18:08: frame [866..996], geometry clean, yet
        // occlusionState not-visible while its siblings read
        // visible). Require two consecutive misses so launch and
        // display transients cannot fire this.
        var anyVisible = false
        var anyMissing = false
        for item in [claudeItem, codexItem, sysItem] {
            guard let item, item.isVisible, let win = item.button?.window else { continue }
            if win.occlusionState.contains(.visible) { anyVisible = true } else { anyMissing = true }
        }
        // A miss only counts as parking when a sibling IS visible.
        // If every item reads dark at once, the whole menu bar is
        // not rendering (display asleep, screen switched, full-
        // screen space) — stepping down then hides items for no
        // reason (false trip to rung 2 on 2026-11-09 18:43).
        let occMissing = anyMissing && anyVisible
        if occMissing { occMissStreak += 1 } else { occMissStreak = 0 }
        let occFired = occMissStreak >= 2
        // Step-up answers to the notch screen whenever one is
        // connected. The three items are a single window that
        // migrates with menu-bar focus, so a roomy reading on a
        // notch-less external display must not promote a rung the
        // built-in screen cannot fit (2026-11-09 21:41: promoted
        // while focused on the external, GPT stayed parked on the
        // built-in). headroom is only non-nil when this pass
        // measured a notch screen, so it doubles as the notch
        // sample; with no sample yet, promotion waits.
        if let h = headroom { notchHeadroom = h }
        let anyNotch = NSScreen.screens.contains { $0.auxiliaryTopLeftArea != nil }
        let effUp: CGFloat? = anyNotch ? notchHeadroom : headroom
        let upRoomy = effUp != nil ? effUp! >= 120 : !anyNotch
        // Promotion needs a stable picture: two consecutive 30s
        // ticks agreeing the bar is roomy and fully visible. The
        // old rule read frames mid-relayout (a phantom head=137)
        // and promoted straight back into the next parking.
        let roomyNow = upRoomy && !anyMissing && !evicted
        if fromTick {
            if roomyNow { roomyStreak += 1 } else { roomyStreak = 0 }
        }
        let now = Date()
        let tight = headroom != nil && headroom! < 16
        // dev74: occlusion alone no longer steps the ladder down
        // on the old two-miss fuse. In the two-display setup the
        // items' shared window reads not-visible while it sits on
        // the other screen, and that lie flapped the ladder on a
        // ~90 s cycle (2026-11-21 23:18-23:35: six flips, each one
        // re-seating the items). Occlusion now needs six
        // consecutive misses and, by itself, can only reach
        // rung 1; rung 2 wants geometric evidence (evicted/tight).
        let occOnly = occFired && !evicted && !tight
        let occArmed = occFired && occMissStreak >= 6
        if evicted || tight || occArmed {
            if barRung < 2 && now.timeIntervalSince(lastRungChange) >= 5 && !(occOnly && barRung >= 1) {
                let old = barRung
                barRung += 1
                lastRungChange = now
                roomyStreak = 0
                if evicted || occArmed { rungUpDelay = min(rungUpDelay * 2, 600) }
                logLine("rung \(old)->\(barRung) (\(evicted ? "evicted" : tight ? "tight" : "occ")) head=\(headroom.map { Int($0) } ?? -1)")
                applyBarRung()
            }
            return
        }
        if barRung > 0, fromTick, roomyStreak >= 2, occMissStreak == 0,
           now.timeIntervalSince(lastRungChange) >= rungUpDelay,
           upRoomy {
            let old = barRung
            barRung -= 1
            lastRungChange = now
            roomyStreak = 0
            // dev74: decay, never reset — the old reset to 60 is
            // what kept the flap loop at full speed forever.
            rungUpDelay = max(60, rungUpDelay / 2)
            logLine("rung \(old)->\(barRung) (roomy) head=\(effUp.map { Int($0) } ?? -1)")
            applyBarRung()
        }
        if fromTick, barRung == 0, rungUpDelay > 60,
           now.timeIntervalSince(lastRungChange) >= 600 {
            rungUpDelay = 60
            logLine("rung delay reset after quiet spell")
        }
    }

    private func applyBarRung() {
        // dev74: no visibility change here — the rungs now only
        // narrow the rings (see updateCodexUI / updateClaudeUI);
        // the dashboard item stays seated at every rung.
        rungApplying = true
        updateCodexUI()
        updateClaudeUI()
        rungApplying = false
    }

    private func flexSpacer() -> NSView {
        let sp = NSView()
        sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        return sp
    }

    private func makeItem(image: NSImage, action: Selector, name: String) -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        // A stable autosaveName makes macOS persist this item's
        // menu-bar position by identity. Without it positions are
        // kept by creation-order index (Item-0/1/2) and the three
        // items permute whenever creation order shifts between
        // launches (user report 2026-11-10).
        item.autosaveName = name
        if let b = item.button {
            b.image = image
            b.title = "--"
            b.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
            b.imagePosition = .imageLeft
            b.action = action
            b.target = self
        }
        return item
    }

    private func panel(title: String, rows: [NSView], buttons: [NSButton], footer: NSTextField? = nil) -> NSViewController {
        let vc = NSViewController()
        let view = NSView()
        let titleLabel = NSTextField(labelWithString: title)
        titleLabel.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        var btnViews: [NSView] = []
        if let f = footer {
            btnViews.append(f)
            let sp = NSView()
            sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
            sp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            btnViews.append(sp)
        }
        btnViews.append(contentsOf: buttons)
        let btnRow = NSStackView(views: btnViews)
        btnRow.orientation = .horizontal; btnRow.spacing = 8; btnRow.alignment = .centerY
        btnRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        for b in buttons { b.font = NSFont.systemFont(ofSize: 11.5) }
        let all: [NSView] = [titleLabel] + rows + [btnRow]
        let stack = NSStackView(views: all)
        stack.orientation = .vertical; stack.alignment = .leading; stack.spacing = 7
        stack.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 11),
            stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -11),
            stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 9),
            stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -9),
        ])
        vc.view = view
        view.layoutSubtreeIfNeeded()
        vc.preferredContentSize = view.fittingSize
        return vc
    }

    private func sectionHead(_ t: String) -> NSTextField {
        let l = NSTextField(labelWithString: t)
        l.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        l.textColor = .secondaryLabelColor
        return l
    }

    private func separator() -> NSBox {
        let b = NSBox(); b.boxType = .separator
        b.translatesAutoresizingMaskIntoConstraints = false
        b.widthAnchor.constraint(equalToConstant: 252).isActive = true
        return b
    }

    /// A row that right-aligns a quiet action control.
    private func rightRow(_ v: NSView) -> NSStackView {
        let sp = NSView()
        sp.setContentHuggingPriority(.defaultLow, for: .horizontal)
        sp.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let s = NSStackView(views: [sp, v])
        s.orientation = .horizontal; s.spacing = 8
        s.widthAnchor.constraint(equalToConstant: 252).isActive = true
        return s
    }

    /// NSPopover only grows on its own; push the fitting size explicitly
    /// so collapsing a section shrinks the panel instead of leaving a
    /// blank area under the content.
    private func syncPanelSize(_ pop: NSPopover) {
        guard let vc = pop.contentViewController else { return }
        let stack = (pop === codexPopover) ? codexPanelStack : (pop === sysPopover ? sysPanelStack : claudePanelStack)
        guard let stack = stack else { return }
        if pop === claudePopover {
            // dev52: measure the account rows in full, then
            // everything else with the scroll area counted as 0,
            // and give the scroll area whatever room the screen
            // leaves (floor 160 so at least one account shows).
            let rowsH = measuredHeight(muRowsStack)
            muScrollCappedHeight = 0
            let fixedH = 18 + measuredHeight(stack)
            let screenH = NSScreen.main?.visibleFrame.height ?? 900
            muScrollCappedHeight = min(rowsH, max(160, screenH - 76 - fixedH))
            muScrollHeight?.constant = muScrollCappedHeight
        }
        let w: CGFloat = (pop === sysPopover) ? sysPanelWidth : 274
        let size = NSSize(width: w, height: ceil(18 + measuredHeight(stack)))
        if abs(pop.contentSize.height - size.height) > 1 {
            logLine("panelsize set=\(Int(size.width))x\(Int(size.height)) was=\(Int(pop.contentSize.width))x\(Int(pop.contentSize.height))")
        }
        vc.preferredContentSize = size
        pop.contentSize = size
    }

    /// Height of a view with hidden stack children excluded, measured by
    /// walking the stacks — NSView.fittingSize cannot be trusted here: the
    /// probe log showed it reporting the expanded height unchanged across
    /// four section toggles.
    private func measuredHeight(_ v: NSView) -> CGFloat {
        if v.isHidden { return 0 }
        if v === muScrollView { return muScrollCappedHeight }
        if let s = v as? NSStackView {
            if s.orientation == .horizontal {
                return s.arrangedSubviews.filter { !$0.isHidden }.map { measuredHeight($0) }.max() ?? 0
            }
            var h: CGFloat = 0
            var n = 0
            for sub in s.arrangedSubviews where !sub.isHidden {
                h += measuredHeight(sub)
                n += 1
            }
            if n > 1 { h += s.spacing * CGFloat(n - 1) }
            return h
        }
        if let tf = v as? NSTextField {
            // Measure the text at the width it will really get; a wrapping
            // field's fittingSize at frame width 0 wraps into dozens of
            // lines and explodes the total.
            let w = tf.frame.width > 1 ? tf.frame.width : 252
            if let sz = tf.cell?.cellSize(forBounds: NSRect(x: 0, y: 0, width: w, height: CGFloat.greatestFiniteMagnitude)) {
                return sz.height
            }
            return tf.fittingSize.height
        }
        return v.fittingSize.height
    }

    private func applyPingSection() {
        let open = UserDefaults.standard.bool(forKey: "qm_ping_section_open")
        pingToggle.title = (open ? "▾ " : "▸ ") + L("卡五小时窗口")
        pingBox.isHidden = !open
        syncPanelSize(codexPopover)
    }

    @objc private func togglePingSection() {
        let now = !UserDefaults.standard.bool(forKey: "qm_ping_section_open")
        UserDefaults.standard.set(now, forKey: "qm_ping_section_open")
        logLine("ping section toggled open=\(now)")
        applyPingSection()
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self = self else { return }
            self.syncPanelSize(self.codexPopover)
        }
    }

    private func buildPanels() {
        codexPopover.delegate = self
        claudePopover.delegate = self
        sysPopover.delegate = self
        cxBurn.font = NSFont.systemFont(ofSize: 10.5)
        cxBurn.textColor = .secondaryLabelColor
        cxWeekBurn.font = NSFont.systemFont(ofSize: 10.5)
        cxWeekBurn.textColor = .secondaryLabelColor
        cxCredits.font = NSFont.systemFont(ofSize: 11.5)
        cxStatHead.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        cxStatHead.textColor = .secondaryLabelColor
        for l in [cxToday, cxWeek] { l.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular) }
        cxUpdated.font = NSFont.systemFont(ofSize: 10.5); cxUpdated.textColor = .secondaryLabelColor
        for l in [cxBurn, cxWeekBurn, cxCredits] {
            l.cell?.wraps = true
            l.maximumNumberOfLines = 2
            l.lineBreakMode = .byWordWrapping
            l.preferredMaxLayoutWidth = 252
            l.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        }
        cxUpdated.lineBreakMode = .byTruncatingTail
        cxUpdated.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pingHead.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        pingHead.textColor = .secondaryLabelColor
        pingTarget.font = NSFont.systemFont(ofSize: 11.5)
        pingTarget.lineBreakMode = .byTruncatingTail
        pingTarget.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pingStatus.lineBreakMode = .byTruncatingTail
        pingStatus.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        pingStatus.font = NSFont.systemFont(ofSize: 10.5); pingStatus.textColor = .secondaryLabelColor
        pingHistory.font = NSFont.systemFont(ofSize: 10.5); pingHistory.textColor = .secondaryLabelColor
        pingHistory.maximumNumberOfLines = 6
        pingHistory.lineBreakMode = .byWordWrapping
        let pingSelect = NSButton(title: L("选择对话…"), target: self, action: #selector(openPingPicker))
        pingSelect.bezelStyle = .rounded
        let pingSend = NSButton(title: L("立即发送你好"), target: self, action: #selector(pingNow))
        pingSend.bezelStyle = .rounded
        let pingTargetRow = NSStackView(views: [pingTarget, flexSpacer(), pingSelect])
        pingTargetRow.orientation = .horizontal; pingTargetRow.spacing = 8; pingTargetRow.alignment = .centerY
        pingTargetRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        let pingStatusRow = NSStackView(views: [pingStatus, flexSpacer(), pingSend])
        pingStatusRow.orientation = .horizontal; pingStatusRow.spacing = 8; pingStatusRow.alignment = .centerY
        pingStatusRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        pingAuto.target = self; pingAuto.action = #selector(pingAutoChanged)
        let pingAutoLabel = NSTextField(labelWithString: L("自动发送"))
        pingAutoLabel.font = NSFont.systemFont(ofSize: 11.5)
        pingAutoWeekly.target = self; pingAutoWeekly.action = #selector(pingAutoWeeklyChanged)
        let pingWeeklyLabel = NSTextField(labelWithString: L("周也自动"))
        pingWeeklyLabel.font = NSFont.systemFont(ofSize: 11.5)
        let pingAutoRow = NSStackView(views: [pingAuto, pingAutoLabel, pingAutoWeekly, pingWeeklyLabel])
        pingAutoRow.orientation = .horizontal; pingAutoRow.spacing = 6; pingAutoRow.alignment = .centerY
        pingModeSeg.trackingMode = .selectOne
        pingModeSeg.segmentStyle = .rounded
        pingModeSeg.segmentCount = 2
        pingModeSeg.setLabel(L("即时"), forSegment: 0)
        pingModeSeg.setLabel(L("计划"), forSegment: 1)
        pingModeSeg.setWidth(64, forSegment: 0)
        pingModeSeg.setWidth(64, forSegment: 1)
        pingModeSeg.selectedSegment = UserDefaults.standard.bool(forKey: "qm_ping_planned") ? 1 : 0
        pingModeSeg.target = self; pingModeSeg.action = #selector(pingModeChanged)
        let pingModeLabel = NSTextField(labelWithString: L("模式"))
        pingModeLabel.font = NSFont.systemFont(ofSize: 11.5)
        pingPlanTotal.font = NSFont.systemFont(ofSize: 11.5)
        pingPlanTotal.textColor = .secondaryLabelColor
        let pingModeRow = NSStackView(views: [pingModeLabel, pingModeSeg, flexSpacer(), pingPlanTotal])
        pingModeRow.orientation = .horizontal; pingModeRow.spacing = 8; pingModeRow.alignment = .centerY
        pingModeRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        for h in 0...23 {
            let item = NSMenuItem(title: "\(h):00", action: nil, keyEquivalent: "")
            item.tag = h
            pingPlanHourPop.menu?.addItem(item)
        }
        pingPlanHourPop.selectItem(withTag: UserDefaults.standard.object(forKey: "qm_ping_plan_start") as? Int ?? 9)
        pingPlanHourPop.target = self; pingPlanHourPop.action = #selector(pingPlanChanged)
        for n in 1...4 {
            let item = NSMenuItem(title: "\(n)", action: nil, keyEquivalent: "")
            item.tag = n
            pingPlanWinPop.menu?.addItem(item)
        }
        pingPlanWinPop.selectItem(withTag: UserDefaults.standard.object(forKey: "qm_ping_plan_windows") as? Int ?? 2)
        pingPlanWinPop.target = self; pingPlanWinPop.action = #selector(pingPlanChanged)
        let planStartLabel = NSTextField(labelWithString: L("开始"))
        planStartLabel.font = NSFont.systemFont(ofSize: 11.5)
        planStartLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        let planWinLabel = NSTextField(labelWithString: L("窗口"))
        planWinLabel.font = NSFont.systemFont(ofSize: 11.5)
        planWinLabel.setContentCompressionResistancePriority(.required, for: .horizontal)
        pingPlanRow.orientation = .horizontal; pingPlanRow.spacing = 6; pingPlanRow.alignment = .centerY
        pingPlanRow.widthAnchor.constraint(equalToConstant: 252).isActive = true
        for v in [planStartLabel, pingPlanHourPop, planWinLabel, pingPlanWinPop] as [NSView] {
            pingPlanRow.addArrangedSubview(v)
        }
        applyPlanUI()
        digestHead.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        digestHead.textColor = .secondaryLabelColor
        digestSwitch.target = self; digestSwitch.action = #selector(digestSwitchChanged)
        for (t, h) in [("8:00", 8), ("9:00", 9), ("20:00", 20), ("21:00", 21), ("22:00", 22), ("23:00", 23)] {
            let item = NSMenuItem(title: t, action: nil, keyEquivalent: "")
            item.tag = h
            digestHourPop.menu?.addItem(item)
        }
        digestHourPop.selectItem(withTag: UserDefaults.standard.object(forKey: "qm_digest_hour") as? Int ?? 22)
        digestHourPop.target = self; digestHourPop.action = #selector(digestHourChanged)
        let digestLabel = NSTextField(labelWithString: L("每日小结"))
        digestLabel.font = NSFont.systemFont(ofSize: 11.5)
        let digestRow = NSStackView(views: [digestSwitch, digestLabel, digestHourPop])
        digestRow.orientation = .horizontal; digestRow.spacing = 8; digestRow.alignment = .centerY
        pingToggle.bezelStyle = .rounded
        pingToggle.font = NSFont.systemFont(ofSize: 11.5)
        pingToggle.alignment = .left
        pingToggle.widthAnchor.constraint(equalToConstant: 252).isActive = true
        pingToggle.target = self; pingToggle.action = #selector(togglePingSection)
        pingBox.orientation = .vertical; pingBox.alignment = .leading; pingBox.spacing = 6
        pingBox.widthAnchor.constraint(equalToConstant: 252).isActive = true
        for v in [pingTargetRow, pingStatusRow, pingAutoRow, pingModeRow, pingPlanRow, pingHistory] {
            pingBox.addArrangedSubview(v)
        }
        applyPingSection()
        let cxRefresh = NSButton(title: L("刷新"), target: self, action: #selector(refreshCodexNow))
        cxRefresh.bezelStyle = .rounded
        let cxQuit = NSButton(title: L("退出"), target: self, action: #selector(quitApp))
        cxQuit.bezelStyle = .rounded
        cxShortcutPop.pullsDown = true
        cxShortcutPop.bezelStyle = .rounded
        cxShortcutPop.font = NSFont.systemFont(ofSize: 12)
        cxShortcutPop.translatesAutoresizingMaskIntoConstraints = false
        cxShortcutPop.widthAnchor.constraint(equalToConstant: 252).isActive = true
        rebuildShortcutMenu()
        codexPopover.contentViewController = panel(
            title: L("Codex 额度"),
            rows: [cxSessionRow, cxBurn, cxWeeklyRow, cxWeekBurn, cxCredits, separator(), cxToday, cxWeek,
                   separator(), pingToggle, pingBox,
                   separator(), digestRow,
                   separator(), cxShortcutPop, separator(), makeLangRow(cxLangPop)],
            buttons: [cxRefresh, cxQuit], footer: cxUpdated)
        codexPanelStack = codexPopover.contentViewController?.view.subviews.first as? NSStackView
        codexPopover.behavior = .transient

        muRowsStack.orientation = .vertical
        muRowsStack.alignment = .leading
        muRowsStack.spacing = 5
        muScrollView.documentView = muRowsStack
        muScrollView.drawsBackground = false
        muScrollView.borderType = .noBorder
        muScrollView.hasVerticalScroller = true
        muScrollView.autohidesScrollers = true
        muScrollView.translatesAutoresizingMaskIntoConstraints = false
        muScrollView.widthAnchor.constraint(equalToConstant: 252).isActive = true
        muScrollHeight = muScrollView.heightAnchor.constraint(equalToConstant: 120)
        muScrollHeight?.isActive = true
        muRowsStack.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            muRowsStack.leadingAnchor.constraint(equalTo: muScrollView.contentView.leadingAnchor),
            muRowsStack.trailingAnchor.constraint(equalTo: muScrollView.contentView.trailingAnchor),
            muRowsStack.topAnchor.constraint(equalTo: muScrollView.contentView.topAnchor),
        ])
        rebuildClaudeRows()
        muAutoSwitch.target = self; muAutoSwitch.action = #selector(claudeAutoSwitchChanged)
        let muAutoLabel = NSTextField(labelWithString: L("主账号剩余低于 15% 时自动切换"))
        muAutoLabel.font = NSFont.systemFont(ofSize: 11.5)
        muAutoLabel.cell?.wraps = true
        muAutoLabel.maximumNumberOfLines = 2
        muAutoLabel.lineBreakMode = .byWordWrapping
        muAutoLabel.preferredMaxLayoutWidth = 208
        muAutoLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let muAutoRow = NSStackView(views: [muAutoSwitch, muAutoLabel])
        muAutoRow.orientation = .horizontal; muAutoRow.spacing = 8; muAutoRow.alignment = .centerY
        muUpdated.font = NSFont.systemFont(ofSize: 10.5); muUpdated.textColor = .secondaryLabelColor
        muUpdated.lineBreakMode = .byTruncatingTail
        muUpdated.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let muRefresh = NSButton(title: L("刷新"), target: self, action: #selector(refreshClaudeNow))
        muRefresh.bezelStyle = .rounded
        let muCookie = NSButton(title: L("设置…"), target: self, action: #selector(openCookieWindow))
        muCookie.bezelStyle = .rounded
        let muQuit = NSButton(title: L("退出"), target: self, action: #selector(quitApp))
        muQuit.bezelStyle = .rounded
        claudePopover.contentViewController = panel(
            title: L("Muse 每周额度"),
            rows: [muScrollView, separator(), muAutoRow, separator(), makeLangRow(muLangPop)],
            buttons: [muRefresh, muCookie, muQuit], footer: muUpdated)
        claudePanelStack = claudePopover.contentViewController?.view.subviews.first as? NSStackView
        claudePopover.behavior = .transient

        sysSelf.font = NSFont.systemFont(ofSize: 10.5); sysSelf.textColor = .secondaryLabelColor
        sysSelf.lineBreakMode = .byTruncatingTail
        sysSelf.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        for box in [sysMemBox, sysCPUBox, sysEnergyBox] {
            box.orientation = .vertical; box.alignment = .leading; box.spacing = 5
            let bc = box.widthAnchor.constraint(equalToConstant: 252); bc.isActive = true; sysColW.append(bc)
        }
        for cap in [sysCapMem, sysCapCPU, sysCapEnergy] {
            cap.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            cap.textColor = .secondaryLabelColor
            cap.lineBreakMode = .byTruncatingTail
        }
        // Three columns side by side: memory, CPU, energy.
        for strip in [stripMem, stripCPU, stripEnergy] {
            strip.translatesAutoresizingMaskIntoConstraints = false
            let sc = strip.widthAnchor.constraint(equalToConstant: 252); sc.isActive = true; sysColW.append(sc)
            strip.heightAnchor.constraint(equalToConstant: 6).isActive = true
        }
        let memCol = NSStackView(views: [sysCapMem, stripMem, sectionHead(L("内存 Top 5")), sysMemBox])
        memCol.orientation = .vertical; memCol.alignment = .leading; memCol.spacing = 5
        let cpuCol = NSStackView(views: [sysCapCPU, stripCPU, sectionHead("CPU Top 5"), sysCPUBox])
        cpuCol.orientation = .vertical; cpuCol.alignment = .leading; cpuCol.spacing = 5
        let enCol = NSStackView(views: [sysCapEnergy, stripEnergy, sectionHead(L("能耗 Top 5")), sysEnergyBox])
        enCol.orientation = .vertical; enCol.alignment = .leading; enCol.spacing = 5
        let cols = NSStackView(views: [memCol, cpuCol, enCol])
        cols.orientation = .horizontal; cols.alignment = .top; cols.spacing = 10
        let cc1 = cols.widthAnchor.constraint(equalToConstant: 776); cc1.isActive = true; sysInnerW.append(cc1)
        // Curves row, one sparkline under each column.
        sparkCPU.color = .systemGreen; sparkCPU.ceiling = 100
        sparkMem.color = .systemBlue
        sparkEnergy.color = .systemOrange
        var sparkCols: [NSView] = []
        for (spark, cap) in [(sparkMem, L("内存")), (sparkCPU, "CPU"), (sparkEnergy, L("能耗"))] {
            spark.translatesAutoresizingMaskIntoConstraints = false
            let kc = spark.widthAnchor.constraint(equalToConstant: 252); kc.isActive = true; sysColW.append(kc)
            spark.heightAnchor.constraint(equalToConstant: 34).isActive = true
            let capLabel = NSTextField(labelWithString: cap)
            capLabel.font = NSFont.systemFont(ofSize: 10)
            capLabel.textColor = .secondaryLabelColor
            let c = NSStackView(views: [capLabel, spark])
            c.orientation = .vertical; c.alignment = .leading; c.spacing = 3
            sparkCols.append(c)
        }
        let sparksRow = NSStackView(views: sparkCols)
        sparksRow.orientation = .horizontal; sparksRow.alignment = .top; sparksRow.spacing = 10
        let cc2 = sparksRow.widthAnchor.constraint(equalToConstant: 776); cc2.isActive = true; sysInnerW.append(cc2)
        // dev76: network band under the curves row — same grammar as
        // the columns above (caption over sparkline), two half-width
        // rate curves for down/up plus one stats line.
        sparkNetDown.color = .systemTeal
        sparkNetUp.color = .systemIndigo
        netCapDown.stringValue = L("下行")
        netCapUp.stringValue = L("上行")
        var netCols: [NSView] = []
        for (spark, cap) in [(sparkNetDown, netCapDown), (sparkNetUp, netCapUp)] {
            cap.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
            cap.textColor = .secondaryLabelColor
            cap.lineBreakMode = .byTruncatingTail
            spark.translatesAutoresizingMaskIntoConstraints = false
            let kc = spark.widthAnchor.constraint(equalToConstant: 383); kc.isActive = true; sysNetW.append(kc)
            spark.heightAnchor.constraint(equalToConstant: 34).isActive = true
            let c = NSStackView(views: [cap, spark])
            c.orientation = .vertical; c.alignment = .leading; c.spacing = 3
            netCols.append(c)
        }
        let netRow = NSStackView(views: netCols)
        netRow.orientation = .horizontal; netRow.alignment = .top; netRow.spacing = 10
        let nc1 = netRow.widthAnchor.constraint(equalToConstant: 776); nc1.isActive = true; sysInnerW.append(nc1)
        netStats.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        netStats.textColor = .secondaryLabelColor
        netStats.lineBreakMode = .byTruncatingTail
        let netBand = NSStackView(views: [netRow, netStats])
        netBand.orientation = .vertical; netBand.alignment = .leading; netBand.spacing = 3
        let sysSep = NSBox(); sysSep.boxType = .separator
        sysSep.translatesAutoresizingMaskIntoConstraints = false
        let cc3 = sysSep.widthAnchor.constraint(equalToConstant: 776); cc3.isActive = true; sysInnerW.append(cc3)
        let sysRefresh = NSButton(title: L("刷新"), target: self, action: #selector(sysRefreshNow))
        sysRefresh.bezelStyle = .rounded
        let sysQuit = NSButton(title: L("退出"), target: self, action: #selector(quitApp))
        sysQuit.bezelStyle = .rounded
        for b in [sysRefresh, sysQuit] { b.font = NSFont.systemFont(ofSize: 11.5) }
        let sysBtnRow = NSStackView(views: [sysSelf, flexSpacer(), sysRefresh, sysQuit])
        sysBtnRow.orientation = .horizontal; sysBtnRow.spacing = 8; sysBtnRow.alignment = .centerY
        let cc4 = sysBtnRow.widthAnchor.constraint(equalToConstant: 776); cc4.isActive = true; sysInnerW.append(cc4)
        let sysTitle = NSTextField(labelWithString: L("系统资源"))
        sysTitle.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        sysPinBtn.target = self; sysPinBtn.action = #selector(toggleSysPin)
        sysPinBtn.bezelStyle = .inline; sysPinBtn.isBordered = false
        sysPinBtn.imagePosition = .imageOnly
        sysPinBtn.translatesAutoresizingMaskIntoConstraints = false
        sysPinBtn.widthAnchor.constraint(equalToConstant: 22).isActive = true
        sysPinBtn.heightAnchor.constraint(equalToConstant: 22).isActive = true
        let sysHeadRow = NSStackView(views: [sysTitle, flexSpacer(), sysPinBtn])
        sysHeadRow.orientation = .horizontal; sysHeadRow.alignment = .centerY; sysHeadRow.spacing = 8
        let cc5 = sysHeadRow.widthAnchor.constraint(equalToConstant: 776); cc5.isActive = true; sysInnerW.append(cc5)
        for ring in [gpuRing, batRing, powRing] {
            ring.translatesAutoresizingMaskIntoConstraints = false
            ring.widthAnchor.constraint(equalToConstant: 34).isActive = true
            ring.heightAnchor.constraint(equalToConstant: 34).isActive = true
        }
        gpuTitleL.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        batTitleL.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        powTitleL.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        for l in [gpuSubL, batSubL, powSubL] { l.font = NSFont.systemFont(ofSize: 10.5); l.textColor = .secondaryLabelColor }
        let gpuLabels = NSStackView(views: [gpuTitleL, gpuSubL])
        gpuLabels.orientation = .vertical; gpuLabels.alignment = .leading; gpuLabels.spacing = 2
        let batLabels = NSStackView(views: [batTitleL, batSubL])
        batLabels.orientation = .vertical; batLabels.alignment = .leading; batLabels.spacing = 2
        let powLabels = NSStackView(views: [powTitleL, powSubL])
        powLabels.orientation = .vertical; powLabels.alignment = .leading; powLabels.spacing = 2
        // One ring group per column below: each group takes a column
        // width so the three rings sit exactly over the three panels.
        let gpuGroup = NSStackView(views: [gpuRing, gpuLabels])
        gpuGroup.orientation = .horizontal; gpuGroup.alignment = .centerY; gpuGroup.spacing = 8
        let batGroup = NSStackView(views: [batRing, batLabels])
        batGroup.orientation = .horizontal; batGroup.alignment = .centerY; batGroup.spacing = 8
        let powGroup = NSStackView(views: [powRing, powLabels])
        powGroup.orientation = .horizontal; powGroup.alignment = .centerY; powGroup.spacing = 8
        for g in [gpuGroup, batGroup, powGroup] {
            let wc = g.widthAnchor.constraint(equalToConstant: 252); wc.isActive = true; sysColW.append(wc)
        }
        let headRow = NSStackView(views: [gpuGroup, batGroup, powGroup])
        headRow.orientation = .horizontal; headRow.alignment = .centerY; headRow.spacing = 10
        let hw = headRow.widthAnchor.constraint(equalToConstant: 776); hw.isActive = true; sysInnerW.append(hw)
        let sysStack = NSStackView(views: [sysHeadRow, headRow, cols, sysSep, sparksRow, netBand, sysBtnRow])
        sysStack.orientation = .vertical; sysStack.alignment = .leading; sysStack.spacing = 7
        sysStack.translatesAutoresizingMaskIntoConstraints = false
        let sysView = NSView()
        sysView.addSubview(sysStack)
        NSLayoutConstraint.activate([
            sysStack.leadingAnchor.constraint(equalTo: sysView.leadingAnchor, constant: 11),
            sysStack.trailingAnchor.constraint(equalTo: sysView.trailingAnchor, constant: -11),
            sysStack.topAnchor.constraint(equalTo: sysView.topAnchor, constant: 9),
            sysStack.bottomAnchor.constraint(equalTo: sysView.bottomAnchor, constant: -9),
        ])
        let grip = ResizeGripView()
        grip.translatesAutoresizingMaskIntoConstraints = false
        sysView.addSubview(grip)
        NSLayoutConstraint.activate([
            grip.trailingAnchor.constraint(equalTo: sysView.trailingAnchor, constant: -1),
            grip.bottomAnchor.constraint(equalTo: sysView.bottomAnchor, constant: -1),
            grip.widthAnchor.constraint(equalToConstant: 20),
            grip.heightAnchor.constraint(equalToConstant: 20),
        ])
        grip.onBegin = { [weak self] in self?.sysDragStartWidth = self?.sysPanelWidth }
        grip.onDrag = { [weak self] dx in
            guard let self = self, let s = self.sysDragStartWidth else { return }
            self.applySysWidthLive(s + dx)
        }
        grip.onEnd = { [weak self] in
            guard let self = self else { return }
            self.sysDragStartWidth = nil
            UserDefaults.standard.set(Double(self.sysPanelWidth), forKey: "qm_sys_width")
            self.syncPanelSize(self.sysPopover)
            logLine("sys width set \(Int(self.sysPanelWidth))")
        }
        grip.onReset = { [weak self] in self?.applySysWidth(798, persist: true) }
        let sysVC = NSViewController()
        sysVC.view = sysView
        sysView.layoutSubtreeIfNeeded()
        sysVC.preferredContentSize = sysView.fittingSize
        sysPopover.contentViewController = sysVC
        sysPanelStack = sysStack
        applySysPin()
        applySysWidth(sysPanelWidth, persist: false)
        logLine("sys chip [\(chipBrand())] designMaxW=\(sysDesignMaxW)")
    }

    // Panels close on ANY click outside them (no need to click the icon again).
    private func armOutsideClickWatch() {
        if outsideClickMonitor != nil { return }
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            guard let self = self else { return }
            for pop in [self.codexPopover, self.claudePopover, self.sysPopover] where pop.isShown {
                if pop === self.sysPopover && self.sysPinned { continue }
                if let w = pop.contentViewController?.view.window, !w.frame.contains(NSEvent.mouseLocation) {
                    pop.performClose(nil)
                }
            }
        }
    }

    private func disarmOutsideClickWatchIfIdle() {
        if codexPopover.isShown || claudePopover.isShown || sysPopover.isShown { return }
        if let m = outsideClickMonitor { NSEvent.removeMonitor(m); outsideClickMonitor = nil }
    }

    func popoverDidClose(_ notification: Notification) {
        if (notification.object as? NSPopover) === sysPopover { stopSysSampling() }
        disarmOutsideClickWatchIfIdle()
    }

    private func applySysWidthLive(_ w: CGFloat) {
        sysPanelWidth = min(max(w, 600), 900)
        let inner = sysPanelWidth - 22
        for c in sysInnerW { c.constant = inner }
        for c in sysColW { c.constant = sysColWidth() }
        for c in sysNetW { c.constant = (sysPanelWidth - 32) / 2 }
        var sz = sysPopover.contentSize
        sz.width = sysPanelWidth
        sysPopover.contentSize = sz
        sysPopover.contentViewController?.preferredContentSize = sz
    }

    private func applySysWidth(_ w: CGFloat, persist: Bool) {
        applySysWidthLive(w)
        if persist { UserDefaults.standard.set(Double(sysPanelWidth), forKey: "qm_sys_width") }
        if sysPopover.contentViewController != nil { syncPanelSize(sysPopover) }
    }

    private func chipBrand() -> String {
        var size = 0
        sysctlbyname("machdep.cpu.brand_string", nil, &size, nil, 0)
        guard size > 0 else { return "" }
        var buf = [CChar](repeating: 0, count: size)
        sysctlbyname("machdep.cpu.brand_string", &buf, &size, nil, 0)
        return String(cString: buf)
    }

    /// Approximate peak package power per chip from public measurements
    /// (Apple publishes no TDP). 0 = unknown chip; the energy strip then
    /// falls back to scaling by the apps' own sum.
    private func computeDesignMaxW() -> Double {
        let b = chipBrand()
        let table: [(String, Double)] = [
            ("M4 Max", 125), ("M4 Pro", 74), ("M4", 46),
            ("M3 Max", 115), ("M3 Pro", 57), ("M3", 42),
            ("M2 Max", 96), ("M2 Pro", 63), ("M2", 36),
            ("M1 Max", 92), ("M1 Pro", 55), ("M1", 31),
        ]
        for (k, v) in table where b.contains(k) { return v }
        return 0
    }

    private func applySysPin() {
        sysPopover.behavior = sysPinned ? .applicationDefined : .transient
        sysPinBtn.image = NSImage(systemSymbolName: sysPinned ? "pin.fill" : "pin", accessibilityDescription: nil)
        sysPinBtn.contentTintColor = sysPinned ? .controlAccentColor : .secondaryLabelColor
        sysPinBtn.toolTip = sysPinned ? L("已钉住，点击取消") : L("钉住面板")
    }

    @objc private func toggleSysPin() {
        sysPinned.toggle()
        UserDefaults.standard.set(sysPinned, forKey: "qm_sys_pin")
        applySysPin()
        logLine("sys pin \(sysPinned)")
    }

    // MARK: Notifications

    private func notify(id: String, title: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        let req = UNNotificationRequest(identifier: id, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(req) { err in
            if let err = err { logLine("notify failed: \(err.localizedDescription)") }
        }
        logLine("notify: \(title) — \(body)")
    }

    private func checkWindow(key: String, name: String, remaining: Double?) {
        guard let r = remaining else { return }
        let used = 100 - r
        if let prev = prevUsed[key], prev >= 50, used <= 2 {
            notify(id: "reset-\(key)-\(Int(Date().timeIntervalSince1970))",
                   title: L("%@已重置", name), body: L("额度已恢复到 100%"))
        }
        prevUsed[key] = used
        let lowTh = Double(UserDefaults.standard.object(forKey: "qm_low_threshold") as? Int ?? 15)
        if r < lowTh, lowNotified[key] != true {
            lowNotified[key] = true
            notify(id: "low-\(key)", title: L("%@即将用完", name), body: L("仅剩 %d%%", Int(r.rounded())))
        } else if r >= lowTh + 10 {
            lowNotified[key] = false
        }
    }

    private func checkCreditExpiry() {
        guard let credits = codexCredits else { return }
        let avail = credits.filter { $0.status.lowercased() == "available" }
        let now = Date()
        for (label, threshold) in [("3d", 3 * 86400.0), ("1d", 86400.0)] {
            let soon = avail.filter { c in
                guard let e = c.expiresAt else { return false }
                let t = e.timeIntervalSince(now)
                return t > 0 && t <= threshold
            }
            guard !soon.isEmpty, let nearest = soon.compactMap({ $0.expiresAt }).min() else { continue }
            let key = "credit-\(label)-\(Int(nearest.timeIntervalSince1970))"
            if creditNotified.contains(key) { continue }
            creditNotified.insert(key)
            notify(id: key, title: L("重置券即将到期"),
                   body: L("%d 张 Codex 重置券将在 %@ 到期（%@ 后），别浪费", soon.count, fmtDay(nearest), compactCountdown(nearest.timeIntervalSince(now))))
        }
    }

    private func burnInfo() -> (String, Bool) {
        guard let u = codexUsage, let rem = u.sessionRemaining else { return ("", false) }
        if let a = newestCodexActivity(), Date().timeIntervalSince(a) > 300 { return ("", false) }
        let now = Date()
        let s = sessionSamples.filter { now.timeIntervalSince($0.0) <= 2 * 3600 }
        guard let first = s.first, let last = s.last else { return ("", false) }
        let spanH = last.0.timeIntervalSince(first.0) / 3600
        let delta = last.1 - first.1
        guard spanH >= 8.0 / 60, delta >= 1 else { return ("", false) }
        let rate = delta / spanH
        guard rate > 0 else { return ("", false) }
        let hoursLeft = rem / rate
        if hoursLeft > 24 { return ("", false) }
        if let reset = u.sessionReset, hoursLeft * 3600 >= reset.timeIntervalSinceNow { return ("", false) }
        let eta = now.addingTimeInterval(hoursLeft * 3600)
        return (L("按当前速度约 %@ 用完", fmtReset(eta)), hoursLeft < 1)
    }

    private func rebuildShortcutMenu() {
        let menu = NSMenu()
        let head = NSMenuItem(title: L("快捷对话"), action: nil, keyEquivalent: "")
        menu.addItem(head)
        menu.addItem(.separator())
        let links = ShortcutsController.storedLinks
        if links.isEmpty {
            let it = NSMenuItem(title: L("（还没有添加）"), action: nil, keyEquivalent: "")
            it.isEnabled = false
            menu.addItem(it)
        } else {
            for (i, link) in links.enumerated() {
                let it = NSMenuItem(title: link.name.isEmpty ? link.url : link.name,
                                    action: #selector(openShortcut(_:)), keyEquivalent: "")
                it.target = self
                it.tag = i
                menu.addItem(it)
            }
        }
        menu.addItem(.separator())
        let mg = NSMenuItem(title: L("管理快捷对话…"), action: #selector(openShortcutEditor), keyEquivalent: "")
        mg.target = self
        menu.addItem(mg)
        cxShortcutPop.menu = menu
    }

    @objc private func openShortcut(_ sender: NSMenuItem) {
        let links = ShortcutsController.storedLinks
        guard links.indices.contains(sender.tag) else { return }
        codexPopover.performClose(nil)
        ShortcutsController.openLink(links[sender.tag])
    }

    @objc private func openShortcutEditor() {
        codexPopover.performClose(nil)
        ShortcutsController.openEditor()
    }

    @objc private func toggleCodex() {
        if codexPopover.isShown { codexPopover.performClose(nil); return }
        claudePopover.performClose(nil)
        sysPopover.performClose(nil)
        updateCodexUI()
        rebuildShortcutMenu()
        if let b = codexItem.button {
            codexPopover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self else { return }
                self.syncPanelSize(self.codexPopover)
            }
            armOutsideClickWatch()
        }
        if Date().timeIntervalSince(lastStatsFetch) > 60 { computeStats() }
        if Date().timeIntervalSince(lastCodexFetch) > 300 { fetchCodex() }
        if Date().timeIntervalSince(lastCreditsFetch) > 300 { fetchCredits() }
    }

    @objc private func toggleClaude() {
        if claudePopover.isShown { claudePopover.performClose(nil); return }
        codexPopover.performClose(nil)
        sysPopover.performClose(nil)
        updateClaudeUI()
        if let b = claudeItem.button {
            claudePopover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self else { return }
                self.syncPanelSize(self.claudePopover)
            }
            armOutsideClickWatch()
        }
        if Date().timeIntervalSince(lastClaudeFetch[0]) > 300 || Date().timeIntervalSince(lastClaudeFetch[1]) > 300 { fetchClaude() }
    }

    // MARK: System monitor (memory / energy Top 5, sampled only while open)

    @objc private func toggleSys() {
        if sysPopover.isShown { sysPopover.performClose(nil); return }
        codexPopover.performClose(nil)
        claudePopover.performClose(nil)
        if let b = sysItem.button {
            sysPopover.show(relativeTo: b.bounds, of: b, preferredEdge: .minY)
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { [weak self] in
                guard let self = self else { return }
                self.syncPanelSize(self.sysPopover)
            }
            armOutsideClickWatch()
        }
        startSysSampling()
    }

    @objc private func sysRefreshNow() { takeSysSample() }

    private func startSysSampling() {
        stopSysSampling()
        takeSysSample()
        let t = Timer.scheduledTimer(withTimeInterval: 4, repeats: true) { [weak self] _ in self?.takeSysSample() }
        t.tolerance = 0.5
        sysTimer = t
        logLine("sys sampling start")
    }

    private func stopSysSampling() {
        if sysTimer != nil { logLine("sys sampling stop") }
        sysTimer?.invalidate()
        sysTimer = nil
        // Baselines intentionally kept: the first sample after reopening
        // averages over the closed interval and renders instantly,
        // instead of two columns of placeholder text for four seconds.
    }

    /// dev78: network band data, layout convicted by the dev77
    /// probe on the real machine (2026-12-01): ifa_data is the
    /// 32-bit if_data layout — mtu at byte 8, a link-rate field at
    /// 16, ipackets 20, opackets 28, ibytes 40, obytes 44. The
    /// 64-bit reads dev76 assumed land on zeroes, hence the all-zero
    /// panel. Byte counters are UInt32 and wrap at 4 GiB, so deltas
    /// are modular and totals are extended into UInt64 in-app.
    /// Sampled only on the panel's existing 4 s tick: no new timer,
    /// no cost while the panel is closed.
    private func readNetCounters() -> (inB: UInt32, outB: UInt32, field16: UInt32)? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let first = head else { return nil }
        defer { freeifaddrs(first) }
        var best: (inB: UInt32, outB: UInt32, field16: UInt32)?
        var cur: UnsafeMutablePointer<ifaddrs>? = first
        while let c = cur {
            let ifa = c.pointee
            cur = ifa.ifa_next
            guard let addr = ifa.ifa_addr, addr.pointee.sa_family == UInt8(AF_LINK),
                  let data = ifa.ifa_data else { continue }
            if ifa.ifa_flags & UInt32(bitPattern: IFF_LOOPBACK) != 0 { continue }
            let name = String(cString: ifa.ifa_name)
            guard name.hasPrefix("en") else { continue }
            let f16 = data.load(fromByteOffset: 16, as: UInt32.self)
            let inB = data.load(fromByteOffset: 40, as: UInt32.self)
            let outB = data.load(fromByteOffset: 44, as: UInt32.self)
            if best == nil || UInt64(inB) + UInt64(outB) > UInt64(best!.inB) + UInt64(best!.outB) {
                best = (inB, outB, f16)
            }
        }
        return best
    }

    private func sampleNetwork(now: Date) {
        guard let s = readNetCounters() else { return }
        if netLinkLogged == false {
            netLinkLogged = true
            logLine("netlink field16=\(s.field16) cwMbps=\(CWWiFiClient.shared().interface()?.transmitRate() ?? 0)")
        }
        if let p = netPrev {
            let dt = now.timeIntervalSince(p.time)
            let dIn32 = s.inB &- p.inB
            let dOut32 = s.outB &- p.outB
            netTotalIn += UInt64(dIn32)
            netTotalOut += UInt64(dOut32)
            if dt > 0.5 {
                let dIn = Double(dIn32) / dt
                let dOut = Double(dOut32) / dt
                netPeakDown = max(netPeakDown, dIn)
                netPeakUp = max(netPeakUp, dOut)
                appendHist(&histNetDown, now, dIn / 1_048_576)
                appendHist(&histNetUp, now, dOut / 1_048_576)
                netCapDown.stringValue = L("下行 %@", fmtRate(dIn))
                netCapUp.stringValue = L("上行 %@", fmtRate(dOut))
            }
        } else {
            netTotalIn = UInt64(s.inB)
            netTotalOut = UInt64(s.outB)
        }
        netPrev = (s.inB, s.outB, now)
        sparkNetDown.values = histNetDown.map { $0.1 }
        sparkNetUp.values = histNetUp.map { $0.1 }
        var parts: [String] = []
        let cw = wifiLinkRate()
        let linkBps = cw > 0 ? cw : (s.field16 >= 1_000_000 ? s.field16 : 0)
        if linkBps > 0 { parts.append(L("链路 %@", fmtLinkRate(linkBps))) }
        if netPeakDown > 0 || netPeakUp > 0 {
            parts.append(L("峰值 ↓ %@ ↑ %@", fmtRate(netPeakDown), fmtRate(netPeakUp)))
        }
        parts.append(L("累计 ↓ %@ ↑ %@", fmtBytes(netTotalIn), fmtBytes(netTotalOut)))
        netStats.stringValue = parts.joined(separator: " · ")
    }

    private func fmtRate(_ bps: Double) -> String {
        if bps >= 1_048_576 { return String(format: "%.1f MB/s", bps / 1_048_576) }
        if bps >= 1024 { return String(format: "%.0f KB/s", bps / 1024) }
        return String(format: "%.0f B/s", bps)
    }

    /// Wi-Fi interfaces report baudrate 0 in the counter struct;
    /// the negotiated rate lives in CoreWLAN (no permission needed
    /// for the rate itself). Returns bits/s, 0 when unavailable.
    private func wifiLinkRate() -> UInt32 {
        guard let r = CWWiFiClient.shared().interface()?.transmitRate(), r > 0 else { return 0 }
        return UInt32(r * 1_000_000)
    }

    private func fmtLinkRate(_ baud: UInt32) -> String {
        let mbps = Double(baud) / 1_000_000
        if mbps >= 1000 { return String(format: "%.1f Gbps", mbps / 1000) }
        return String(format: "%.0f Mbps", mbps)
    }

    private struct SysGroupAgg { var name: String; var path: String; var foot: UInt64 = 0; var energy: UInt64 = 0; var cpu: UInt64 = 0 }

    /// proc_pid_rusage's third argument is the address of the caller's
    /// struct itself (the canonical C usage casts &struct to
    /// rusage_info_t). Passing the address of a pointer slot instead
    /// made the kernel write the whole struct over a stack slot:
    /// SIGABRT, stack buffer overflow, crash report 2026-11-07 18:53:47.
    private func readRusage<T>(_ pid: pid_t, _ flavor: Int32, into info: inout T) -> Bool {
        withUnsafeMutablePointer(to: &info) { p in
            let typed = UnsafeMutableRawPointer(p).assumingMemoryBound(to: rusage_info_t?.self)
            return proc_pid_rusage(pid, flavor, typed) == 0
        }
    }

    /// One rusage pass over every readable pid: phys_footprint for the
    /// memory list (the same number Activity Monitor shows), cumulative
    /// kernel energy counters for the energy list (differenced between
    /// passes into average watts). Processes that refuse rusage (other
    /// users') are skipped; helpers fold into their outermost .app.
    private func takeSysSample() {
        updateSysHeadline()
        let now = Date()
        sampleNetwork(now: now)
        var count = proc_listallpids(nil, 0)
        guard count > 0 else { return }
        var pids = [pid_t](repeating: 0, count: Int(count) + 64)
        count = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
        guard count > 0 else { return }
        var groups: [String: SysGroupAgg] = [:]
        var skipped = 0
        var pathBuf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        for pid in pids.prefix(Int(count)) {
            if pid <= 0 { continue }
            var foot: UInt64 = 0
            var energy: UInt64 = 0
            var cpu: UInt64 = 0
            var ok = false
            var ru6 = rusage_info_v6()
            let rc6: Int32 = readRusage(pid, RUSAGE_INFO_V6, into: &ru6) ? 0 : -1
            if rc6 == 0 {
                foot = ru6.ri_phys_footprint
                energy = ru6.ri_energy_nj
                cpu = ru6.ri_user_time + ru6.ri_system_time
                ok = true
            } else {
                var ru4 = rusage_info_v4()
                let rc4: Int32 = readRusage(pid, RUSAGE_INFO_V4, into: &ru4) ? 0 : -1
                if rc4 == 0 {
                    foot = ru4.ri_phys_footprint
                    energy = ru4.ri_billed_energy
                    cpu = ru4.ri_user_time + ru4.ri_system_time
                    ok = true
                }
            }
            if !ok { skipped += 1; continue }
            if proc_pidpath(pid, &pathBuf, UInt32(pathBuf.count)) <= 0 { continue }
            let path = String(cString: pathBuf)
            let key: String
            let name: String
            if let r = path.range(of: ".app/") {
                key = String(path[path.startIndex..<r.upperBound].dropLast())
                name = (key as NSString).lastPathComponent.replacingOccurrences(of: ".app", with: "")
            } else {
                key = path
                name = (path as NSString).lastPathComponent
            }
            var g = groups[key] ?? SysGroupAgg(name: name, path: key)
            g.foot += foot
            g.energy += energy
            g.cpu += cpu
            groups[key] = g
        }
        for app in NSWorkspace.shared.runningApplications {
            if let u = app.bundleURL?.path, var g = groups[u], let ln = app.localizedName {
                g.name = ln
                groups[u] = g
            }
        }
        renderSys(groups: groups, now: now, pidCount: Int(count), skipped: skipped)
    }

    private func fmtDurMins(_ m: Int) -> String {
        m >= 60 ? L("%d 小时 %d 分", m / 60, m % 60) : L("%d 分钟", m)
    }

    /// Whole-machine GPU + battery/power headline rows for the system
    /// panel. Plain IOKit reads, sampled from takeSysSample — only while
    /// the panel is open. macOS publishes no per-process GPU accounting
    /// (Activity Monitor has the same limit), so GPU is machine-wide.
    /// Tracks the current charge session's start so the panel can show
    /// elapsed charging time. Called from panel samples and from the
    /// scheduler's existing 30 s totals tick — no new timers.
    private func noteChargeState(charging: Bool) {
        if charging {
            if UserDefaults.standard.double(forKey: "qm_charge_start") == 0 {
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "qm_charge_start")
            }
        } else if UserDefaults.standard.double(forKey: "qm_charge_start") != 0 {
            UserDefaults.standard.removeObject(forKey: "qm_charge_start")
        }
    }

    private func readChargeFlag() -> Bool? {
        let svc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        guard svc != 0 else { return nil }
        defer { IOObjectRelease(svc) }
        guard let v = IORegistryEntryCreateCFProperty(svc, "IsCharging" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? NSNumber else { return nil }
        return v.boolValue
    }

    private func updateSysHeadline() {
        // GPU ring (machine-wide; macOS publishes no per-process GPU data).
        var gpuUtil = -1.0
        var gpuMem: UInt64 = 0
        var iter: io_iterator_t = 0
        if IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOAccelerator"), &iter) == KERN_SUCCESS {
            var svc = IOIteratorNext(iter)
            while svc != 0 {
                if let cf = IORegistryEntryCreateCFProperty(svc, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? [String: Any] {
                    if let u = (cf["Device Utilization %"] as? NSNumber)?.doubleValue { gpuUtil = max(gpuUtil, u) }
                    if let m = (cf["In use system memory"] as? NSNumber)?.uint64Value { gpuMem += m }
                }
                IOObjectRelease(svc)
                svc = IOIteratorNext(iter)
            }
            IOObjectRelease(iter)
        }
        gpuRing.symbolName = "cpu"
        if gpuUtil >= 0 {
            gpuRing.value = gpuUtil / 100
            gpuRing.color = .systemPurple
            gpuTitleL.stringValue = String(format: "GPU %.0f%%", gpuUtil)
            gpuSubL.stringValue = gpuMem > 0 ? L("显存 %@", fmtBytes(gpuMem)) : ""
        } else {
            gpuTitleL.stringValue = "GPU"
            gpuSubL.stringValue = ""
        }

        // Battery ring + power flow from AppleSmartBattery telemetry.
        var pct: Double? = nil
        var charging = false, external = false, full = false
        var inW: Double? = nil, batW: Double? = nil, sysW: Double? = nil
        var adapterRatedW: Double? = nil
        var minsFull: Int? = nil, minsEmpty: Int? = nil
        let bsvc = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("AppleSmartBattery"))
        if bsvc != 0 {
            func prop(_ k: String) -> Any? {
                IORegistryEntryCreateCFProperty(bsvc, k as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
            }
            charging = (prop("IsCharging") as? NSNumber)?.boolValue ?? false
            external = (prop("ExternalConnected") as? NSNumber)?.boolValue ?? false
            full = (prop("FullyCharged") as? NSNumber)?.boolValue ?? false
            if let raw = (prop("AppleRawCurrentCapacity") as? NSNumber)?.doubleValue,
               let mx = (prop("AppleRawMaxCapacity") as? NSNumber)?.doubleValue, mx > 0 { pct = raw / mx * 100 }
            if let tel = prop("PowerTelemetryData") as? [String: Any] {
                if let v = (tel["SystemPowerIn"] as? NSNumber)?.doubleValue { inW = v / 1000 }
                if let v = (tel["BatteryPower"] as? NSNumber)?.doubleValue { batW = v / 1000 }
                if let v = (tel["SystemLoad"] as? NSNumber)?.doubleValue { sysW = v / 1000 }
            } else if !powTeleWarned {
                powTeleWarned = true
                logLine("pow: PowerTelemetryData missing on this system")
            }
            if let ad = prop("AdapterDetails") as? [String: Any], let w = (ad["Watts"] as? NSNumber)?.doubleValue {
                adapterRatedW = w > 1000 ? w / 1000 : w
            }
            if batW == nil, let mv = (prop("Voltage") as? NSNumber)?.doubleValue,
               let ma = (prop("InstantAmperage") as? NSNumber)?.doubleValue {
                var w = mv * ma / 1_000_000
                if !charging { w = -abs(w) }
                batW = w
            }
            func validMins(_ v: Any?) -> Int? {
                guard let n = (v as? NSNumber)?.intValue, n > 0, n < 1440 else { return nil }
                return n
            }
            minsFull = validMins(prop("AvgTimeToFull")) ?? validMins(prop("TimeRemaining"))
            minsEmpty = validMins(prop("AvgTimeToEmpty")) ?? validMins(prop("TimeRemaining"))
            IOObjectRelease(bsvc)
        }
        // Override state + percentage with the system's own power-source
        // feed — the exact values the menu bar battery icon uses. The
        // raw cell registers above drift from the displayed percentage
        // and their state flags can lag when the charger is unplugged.
        if let blob = IOPSCopyPowerSourcesInfo()?.takeRetainedValue(),
           let list = IOPSCopyPowerSourcesList(blob)?.takeRetainedValue() as? [CFTypeRef] {
            for src in list {
                guard let d = IOPSGetPowerSourceDescription(blob, src)?.takeUnretainedValue() as? NSDictionary,
                      (d[kIOPSTypeKey] as? String) == kIOPSInternalBatteryType else { continue }
                if let cc = (d[kIOPSCurrentCapacityKey] as? NSNumber)?.doubleValue,
                   let mc = (d[kIOPSMaxCapacityKey] as? NSNumber)?.doubleValue, mc > 0 { pct = cc / mc * 100 }
                external = (d[kIOPSPowerSourceStateKey] as? String) == kIOPSACPowerValue
                charging = (d[kIOPSIsChargingKey] as? NSNumber)?.boolValue ?? charging
                full = (d[kIOPSIsChargedKey] as? NSNumber)?.boolValue ?? full
                if let t = (d[kIOPSTimeToFullChargeKey] as? NSNumber)?.intValue, t > 0 { minsFull = t }
                if let t = (d[kIOPSTimeToEmptyKey] as? NSNumber)?.intValue, t > 0 { minsEmpty = t }
            }
        }
        let atLimit = external && !charging && !full && (batW ?? 0) > -1
        noteChargeState(charging: charging)
        var chargeElapsed: Int? = nil
        if charging {
            let st0 = UserDefaults.standard.double(forKey: "qm_charge_start")
            if st0 > 0 { chargeElapsed = Int(Date().timeIntervalSince1970 - st0) / 60 }
        }
        if let p = pct {
            batRing.value = p / 100
            batRing.color = p <= 15 ? .systemRed : (p <= 30 ? .systemOrange : .systemMint)
        }
        batRing.symbolName = charging ? "battery.100.bolt" : "battery.100percent"
        batRing.bolt = false
        var title = pct.map { String(format: "%.0f%%", $0) } ?? "\u{2014}"
        if full { title += " · " + L("已充满") }
        else if charging { title += " · " + L("充电中") }
        else if atLimit { title += " · " + L("已达目标电量") }
        else if external { title += " · " + L("已接电源") }
        batTitleL.stringValue = title
        var flowNums: [String] = []
        if external {
            if let sw = sysW ?? (inW != nil && batW != nil ? max(inW! - batW!, 0) : nil) {
                flowNums.append(L("系统") + String(format: " %.0f W", sw))
            }
            if let b = batW { flowNums.append(L("电池") + String(format: " %+.0f W", b)) }
        }
        // Battery sub-line: current draw + how long it can sustain.
        var batNums: [String] = []
        if external {
            if let sw = sysW ?? (inW != nil && batW != nil ? max(inW! - batW!, 0) : nil) {
                batNums.append(L("耗电") + String(format: " %.0f W", sw))
            }
        } else {
            if let b = batW { batNums.append(L("耗电") + String(format: " %.0f W", abs(b))) }
            if let t = minsEmpty { batNums.append(L("约剩 %@", fmtDurMins(t))) }
        }
        batSubL.stringValue = batNums.joined(separator: " · ")

        // Power ring: full circle is the adapter's rated watts (or the
        // current input when the rating is unknown). Light arc = system
        // draw, dark arc = power flowing into the battery; the two add
        // up to what the charger is actually delivering.
        powRing.symbolName = "powerplug.fill"
        if external, let i = inW, i > 0 {
            let scale = max(adapterRatedW ?? 0, i)
            let sw = sysW ?? max(i - (batW ?? 0), 0)
            powRing.value = min(sw, i) / scale
            powRing.color = NSColor.systemBlue.withAlphaComponent(0.45)
            powRing.value2 = batW != nil ? max(batW!, 0) / scale : 0
            powRing.color2 = .systemGreen
            powRing.symbolDim = false
            var ptitle = L("输入 %.0f W", i)
            if full { ptitle += " · " + L("已充满") }
            else if atLimit { ptitle += " · " + L("已达目标电量") }
            else if charging, let t = minsFull { ptitle += " · " + L("约 %@ 充满", fmtDurMins(t)) }
            if charging, let e = chargeElapsed, e >= 1 { ptitle += " · " + L("已充 %@", fmtDurMins(e)) }
            powTitleL.stringValue = ptitle
            powSubL.stringValue = flowNums.joined(separator: " · ")
        } else if let b = batW, b < 0 {
            powRing.value = abs(b) / 100
            powRing.color = NSColor.systemOrange.blended(withFraction: 0.22, of: .systemRed) ?? .systemOrange
            powRing.value2 = 0
            powRing.symbolDim = true
            powTitleL.stringValue = L("放电 %.0f W", abs(b))
            powSubL.stringValue = ""
        } else {
            powRing.value = 0
            powRing.value2 = 0
            powTitleL.stringValue = L("功率")
            powSubL.stringValue = ""
        }
    }

    private func renderSys(groups: [String: SysGroupAgg], now: Date, pidCount: Int, skipped: Int) {
        let mem = Array(groups.values.sorted { $0.foot > $1.foot }.prefix(5))
        let memTotal = max(groups.values.reduce(0) { $0 + $1.foot }, 1)
        let ramBytes = Double(ProcessInfo.processInfo.physicalMemory)
        let memTopShare = ramBytes > 0 ? Double(mem.reduce(0) { $0 + $1.foot }) / ramBytes : 0
        stripMem.segments = [(memTopShare, NSColor.systemBlue),
                             (max(sysMemUsedFrac01 - memTopShare, 0), NSColor.systemBlue.withAlphaComponent(0.3))]
        var memRows: [SysRowData] = mem.map { g in
            (icon: sysIcon(g.path), name: g.name, value: fmtBytes(g.foot),
             frac: Double(g.foot) / Double(memTotal), color: NSColor.systemBlue)
        }
        // dev57: close the books. The lists only cover processes
        // macOS lets us read; the gap between the five listed apps
        // and the whole-machine used figure (kernel, system
        // processes, the unlisted tail) shows as one computed row
        // instead of silently missing. Same accounting the strip
        // above already draws as its light segment.
        let memUsedBytes = sysMemUsedFrac01 * ramBytes
        let memRest = memUsedBytes - Double(mem.reduce(0) { $0 + $1.foot })
        if memUsedBytes > 0, memRest > 0 {
            memRows.append((icon: nil, name: L("系统及其他"), value: fmtBytes(UInt64(memRest)),
                            frac: memRest / memUsedBytes,
                            color: NSColor.systemBlue.withAlphaComponent(0.45)))
        }
        fillSysBox(sysMemBox, rows: memRows)
        var watts: [(SysGroupAgg, Double)] = []
        for (key, g) in groups {
            guard let prev = sysPrevGroups[key] else { continue }
            let dt = now.timeIntervalSince(prev.time)
            if dt > 0.5, g.energy >= prev.energy {
                let w = Double(g.energy - prev.energy) / 1e9 / dt
                if w > 0.002 { watts.append((g, w)) }
            }
        }
        watts.sort { $0.1 > $1.1 }
        let top = Array(watts.prefix(5))
        if top.isEmpty {
            stripEnergy.segments = []
            sysCapEnergy.stringValue = ""
            fillSysBox(sysEnergyBox, rows: [], placeholder: "")
        } else {
            let totW = max(watts.reduce(0) { $0 + $1.1 }, 0.0001)
            sysCapEnergy.stringValue = String(format: L("应用合计 %.1f W"), totW)
            let enAlphas: [Double] = [0.95, 0.75, 0.58, 0.43, 0.3]
            if sysDesignMaxW > 0 {
                // Strip scales to the chip's design peak; the row bars
                // below keep scaling to the apps' own sum.
                var segs: [(frac: Double, color: NSColor)] = top.enumerated().map { (i, e) in
                    (e.1 / sysDesignMaxW, NSColor.systemOrange.withAlphaComponent(enAlphas[min(i, 4)]))
                }
                let rest = totW - top.reduce(0) { $0 + $1.1 }
                if rest > 0 { segs.append((rest / sysDesignMaxW, NSColor.systemOrange.withAlphaComponent(0.15))) }
                stripEnergy.segments = segs
            } else {
                stripEnergy.segments = top.enumerated().map { (i, e) in (e.1 / totW, NSColor.systemOrange.withAlphaComponent(enAlphas[min(i, 4)])) }
            }
            fillSysBox(sysEnergyBox, rows: top.map { (g, w) in
                (icon: sysIcon(g.path), name: g.name, value: fmtWatts(w), frac: w / totW, color: NSColor.systemOrange)
            })
        }
        var cpus: [(SysGroupAgg, Double)] = []
        for (key, g) in groups {
            guard let prev = sysPrevGroups[key] else { continue }
            let dt = now.timeIntervalSince(prev.time)
            if dt > 0.5, g.cpu >= prev.cpu {
                let pct = Double(g.cpu - prev.cpu) * machFactor / (dt * 1e9) * 100
                if pct > 0.5 { cpus.append((g, pct)) }
            }
        }
        cpus.sort { $0.1 > $1.1 }
        let topCPU = Array(cpus.prefix(5))
        if topCPU.isEmpty {
            stripCPU.segments = []
            fillSysBox(sysCPUBox, rows: [], placeholder: "")
        } else {
            let cap = Double(ProcessInfo.processInfo.activeProcessorCount) * 100
            let cpuTopShare = topCPU.reduce(0) { $0 + $1.1 } / cap
            stripCPU.segments = [(cpuTopShare, NSColor.systemGreen),
                                 (max(sysTotCPUFrac01 - cpuTopShare, 0), NSColor.systemGreen.withAlphaComponent(0.3))]
            var cpuRows: [SysRowData] = topCPU.map { (g, p) in
                (icon: sysIcon(g.path), name: g.name, value: fmtPct(p), frac: min(p / cap, 1), color: NSColor.systemGreen)
            }
            // dev57: the CPU twin of the memory closing row —
            // whole-machine load (host ticks, kernel included)
            // minus the five listed apps.
            let cpuRest = sysTotCPUFrac01 * cap - topCPU.reduce(0) { $0 + $1.1 }
            if cpuRest >= 0.5 {
                cpuRows.append((icon: nil, name: L("系统及其他"), value: fmtPct(cpuRest),
                                frac: min(cpuRest / cap, 1),
                                color: NSColor.systemGreen.withAlphaComponent(0.45)))
            }
            fillSysBox(sysCPUBox, rows: cpuRows)
        }
        if !sysPrevGroups.isEmpty {
            appendHist(&histEnergy, now, watts.reduce(0) { $0 + $1.1 })
        }
        sysPrevGroups = groups.mapValues { (energy: $0.energy, cpu: $0.cpu, time: now) }
        var ru = rusage()
        if getrusage(RUSAGE_SELF, &ru) == 0 {
            let cpu = Double(ru.ru_utime.tv_sec) + Double(ru.ru_utime.tv_usec) / 1e6
                    + Double(ru.ru_stime.tv_sec) + Double(ru.ru_stime.tv_usec) / 1e6
            var pct = ""
            if let p = sysSelfPrev {
                let dt = now.timeIntervalSince(p.time)
                if dt > 0.2 { pct = String(format: " · CPU %.1f%%", (cpu - p.cpu) / dt * 100) }
            }
            sysSelfPrev = (cpu: cpu, time: now)
            var footText = ""
            var ru6 = rusage_info_v6()
            let rc: Int32 = readRusage(getpid(), RUSAGE_INFO_V6, into: &ru6) ? 0 : -1
            if rc == 0 { footText = L("内存 %@", fmtBytes(ru6.ri_phys_footprint)) }
            sysSelf.stringValue = L("额度环自身：%1$@%2$@", footText, pct)
        }
        recordTotals(now: now)
        if sysPopover.isShown { syncPanelSize(sysPopover) }
    }

    private typealias SysRowData = (icon: NSImage?, name: String, value: String, frac: Double, color: NSColor)

    private func fillSysBox(_ box: NSStackView, rows: [SysRowData], placeholder: String? = nil) {
        for v in box.arrangedSubviews { box.removeArrangedSubview(v); v.removeFromSuperview() }
        if rows.isEmpty {
            if let p = placeholder, p.isEmpty { return }
            let l = NSTextField(labelWithString: placeholder ?? "—")
            l.font = NSFont.systemFont(ofSize: 11.5); l.textColor = .secondaryLabelColor
            box.addArrangedSubview(l)
            return
        }
        for r in rows {
            let row = sysRow(r)
            box.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: box.widthAnchor).isActive = true
        }
    }

    private func sysRow(_ r: SysRowData) -> NSView {
        let iv = NSImageView()
        iv.image = r.icon
        iv.translatesAutoresizingMaskIntoConstraints = false
        iv.widthAnchor.constraint(equalToConstant: 16).isActive = true
        iv.heightAnchor.constraint(equalToConstant: 16).isActive = true
        let name = TipTextField.makeLabel(r.name)
        name.font = NSFont.systemFont(ofSize: 11.5)
        name.lineBreakMode = .byTruncatingTail
        name.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        let val = NSTextField(labelWithString: r.value)
        val.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .regular)
        val.alignment = .right
        let head = NSStackView(views: [iv, name, flexSpacer(), val])
        head.orientation = .horizontal; head.spacing = 6; head.alignment = .centerY
        let track = NSView()
        track.wantsLayer = true
        track.layer?.backgroundColor = NSColor.tertiaryLabelColor.withAlphaComponent(0.3).cgColor
        track.layer?.cornerRadius = 1.5
        track.translatesAutoresizingMaskIntoConstraints = false
        track.heightAnchor.constraint(equalToConstant: 3).isActive = true
        let fill = NSView()
        fill.wantsLayer = true
        fill.layer?.backgroundColor = r.color.withAlphaComponent(0.85).cgColor
        fill.layer?.cornerRadius = 1.5
        fill.translatesAutoresizingMaskIntoConstraints = false
        track.addSubview(fill)
        NSLayoutConstraint.activate([
            fill.leadingAnchor.constraint(equalTo: track.leadingAnchor),
            fill.topAnchor.constraint(equalTo: track.topAnchor),
            fill.bottomAnchor.constraint(equalTo: track.bottomAnchor),
            fill.widthAnchor.constraint(equalTo: track.widthAnchor, multiplier: max(0.02, min(1, r.frac))),
        ])
        let col = NSStackView(views: [head, track])
        col.orientation = .vertical; col.alignment = .leading; col.spacing = 3
        head.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        track.widthAnchor.constraint(equalTo: col.widthAnchor).isActive = true
        return col
    }

    private func sysIcon(_ path: String) -> NSImage? {
        if let img = sysIconCache[path] { return img }
        let img = NSWorkspace.shared.icon(forFile: path)
        img.size = NSSize(width: 16, height: 16)
        sysIconCache[path] = img
        return img
    }

    /// Whole-machine totals from two host calls: CPU load from
    /// host_processor_info tick deltas, memory from host_statistics64.
    private func computeTotals() -> (cpuPct: Double?, memUsedGB: Double, memTotalGB: Double, memFreeGB: Double, pressure: Int32) {
        var cpuPct: Double? = nil
        var numCPUs: mach_msg_type_number_t = 0
        var cpuInfo: processor_info_array_t? = nil
        var cpuInfoCount: mach_msg_type_number_t = 0
        let rc = host_processor_info(mach_host_self(), PROCESSOR_CPU_LOAD_INFO, &numCPUs, &cpuInfo, &cpuInfoCount)
        if rc == KERN_SUCCESS, let info = cpuInfo {
            var u: UInt64 = 0, s: UInt64 = 0, i: UInt64 = 0, n: UInt64 = 0
            let stride = Int(CPU_STATE_MAX)
            for c in 0..<Int(numCPUs) {
                let base = c * stride
                u += UInt64(info[base + Int(CPU_STATE_USER)])
                s += UInt64(info[base + Int(CPU_STATE_SYSTEM)])
                i += UInt64(info[base + Int(CPU_STATE_IDLE)])
                n += UInt64(info[base + Int(CPU_STATE_NICE)])
            }
            vm_deallocate(mach_task_self_, vm_address_t(bitPattern: info),
                          vm_size_t(cpuInfoCount) * vm_size_t(MemoryLayout<integer_t>.size))
            if let p = prevCPUTicks {
                let du = u &- p.user, ds = s &- p.sys, di = i &- p.idle, dn = n &- p.nice
                let total = du + ds + di + dn
                if total > 0 { cpuPct = Double(du + ds + dn) / Double(total) * 100 }
            }
            prevCPUTicks = (user: u, sys: s, idle: i, nice: n)
        }
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let mrc = withUnsafeMutablePointer(to: &stats) { p in
            p.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var totalBytes: UInt64 = 0
        var totalLen = MemoryLayout<UInt64>.size
        sysctlbyname("hw.memsize", &totalBytes, &totalLen, nil, 0)
        var pressure: Int32 = 1
        var plen = MemoryLayout<Int32>.size
        sysctlbyname("kern.memorystatus_vm_pressure_level", &pressure, &plen, nil, 0)
        let page = Double(getpagesize())
        let gb = 1_073_741_824.0
        // Activity Monitor caliber: total minus truly-free, file cache
        // and purgeable pages. (active+wired alone under-reads badly and
        // barely moves, which made the caption look frozen.)
        let used = mrc == KERN_SUCCESS ? max(Double(totalBytes) - Double(stats.free_count + stats.external_page_count + stats.purgeable_count) * page, 0) / gb : 0
        let free = mrc == KERN_SUCCESS ? Double(stats.free_count) * page / gb : 0
        return (cpuPct, used, Double(totalBytes) / gb, free, pressure)
    }

    /// Refresh the totals line and the CPU/memory curves. Runs on the
    /// scheduler's existing 30 s tick as well as on panel samples, so
    /// the curves cost no extra wakeups; only totals are recorded in
    /// the background, per-app data stays panel-only.
    private func recordTotals(now: Date) {
        if let c = readChargeFlag() { noteChargeState(charging: c) }
        let t = computeTotals()
        if let c = t.cpuPct { appendHist(&histCPU, now, c) }
        sysTotCPUFrac01 = (t.cpuPct ?? 0) / 100
        sysMemUsedFrac01 = t.memTotalGB > 0 ? t.memUsedGB / t.memTotalGB : 0
        appendHist(&histMem, now, t.memUsedGB)
        sparkMem.ceiling = t.memTotalGB > 0 ? t.memTotalGB : nil
        sysCapCPU.stringValue = t.cpuPct.map { String(format: L("整机 %.0f%%"), $0) } ?? ""
        var memCap = String(format: L("已用 %.1f / %.0f GB · 空闲 %.1f GB"), t.memUsedGB, t.memTotalGB, t.memFreeGB)
        if t.pressure >= 2 { memCap += L(" · 压力偏高") }
        sysCapMem.stringValue = memCap
        sparkCPU.values = histCPU.map { $0.1 }
        sparkMem.values = histMem.map { $0.1 }
        sparkEnergy.values = histEnergy.map { $0.1 }
    }

    private func appendHist(_ h: inout [(Date, Double)], _ t: Date, _ v: Double) {
        h.append((t, v))
        let cutoff = t.addingTimeInterval(-3600)
        while let f = h.first, f.0 < cutoff { h.removeFirst() }
        if h.count > 720 { h.removeFirst(h.count - 720) }
    }

    private func fmtPct(_ p: Double) -> String {
        if p >= 10 { return String(format: "%.0f%%", p) }
        return String(format: "%.1f%%", p)
    }

    private func fmtBytes(_ b: UInt64) -> String {
        let gb = Double(b) / 1_073_741_824
        if gb >= 1 { return String(format: "%.2f GB", gb) }
        let mb = Double(b) / 1_048_576
        if mb >= 10 { return String(format: "%.0f MB", mb) }
        return String(format: "%.1f MB", mb)
    }

    private func fmtWatts(_ w: Double) -> String {
        if w >= 10 { return String(format: "%.1f W", w) }
        if w >= 1 { return String(format: "%.2f W", w) }
        return String(format: "%.0f mW", w * 1000)
    }

    @objc private func refreshCodexNow() { fetchCodex(); fetchCredits(); computeStats() }
    @objc private func refreshClaudeNow() { fetchClaude() }
    @objc private func quitApp() { NSApp.terminate(nil) }

    /// One language row for a panel footer: label + language popup.
    /// Changing it stores qm_lang and relaunches, so every label —
    /// including the ones built once at launch — comes up translated.
    private func makeLangRow(_ pop: NSPopUpButton) -> NSStackView {
        pop.removeAllItems()
        for t in [L("跟随系统"), "中文", "English", "日本語"] {
            pop.menu?.addItem(NSMenuItem(title: t, action: nil, keyEquivalent: ""))
        }
        let codes = ["auto", "zh", "en", "ja"]
        pop.selectItem(at: codes.firstIndex(of: UserDefaults.standard.string(forKey: "qm_lang") ?? "auto") ?? 0)
        pop.target = self
        pop.action = #selector(langPopChanged(_:))
        pop.font = NSFont.systemFont(ofSize: 12)
        let lab = NSTextField(labelWithString: L("语言"))
        lab.font = NSFont.systemFont(ofSize: 11.5)
        let row = NSStackView(views: [lab, flexSpacer(), pop])
        row.orientation = .horizontal; row.spacing = 8; row.alignment = .centerY
        row.widthAnchor.constraint(equalToConstant: 252).isActive = true
        return row
    }

    @objc private func langPopChanged(_ sender: NSPopUpButton) {
        let codes = ["auto", "zh", "en", "ja"]
        let i = sender.indexOfSelectedItem
        if codes.indices.contains(i) { setLanguageAndRelaunch(codes[i]) }
    }

    private func setLanguageAndRelaunch(_ code: String) {
        if (UserDefaults.standard.string(forKey: "qm_lang") ?? "auto") == code { return }
        UserDefaults.standard.set(code, forKey: "qm_lang")
        logLine("language -> \(code); relaunching")
        let cfg = NSWorkspace.OpenConfiguration()
        cfg.createsNewApplicationInstance = true
        NSWorkspace.shared.openApplication(at: Bundle.main.bundleURL, configuration: cfg, completionHandler: nil)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { NSApp.terminate(nil) }
    }

    /// Automatic-mode recovery, called by a Muse client whose
    /// fetch just died of an auth failure. Reports true only when
    /// the stored cookie actually changed, so the client retries
    /// solely when there is something new to try.
    func healClaudeCookie(slot: Int, done: @escaping (Bool) -> Void) {
        switch claudeCookieMode(slot) {
        case "auto":
            importClaudeCookieFromChrome(slot: slot, profileDir: nil) { changed, _ in done(changed) }
        case "web":
            let before = claudeAccountID(at: slot).map { UserDefaults.standard.string(forKey: claudeCookieKey($0)) ?? "" }
            harvestWebCookie(slot: slot) { found in
                let after = claudeAccountID(at: slot).map { UserDefaults.standard.string(forKey: claudeCookieKey($0)) ?? "" }
                done(found && before != after)
            }
        default:
            done(false)
        }
    }

    /// Shared by the self-heal and Settings' "refresh now": imports
    /// the account's current muse.ai cookies from its Chrome
    /// profile on a background queue, writes the same defaults key
    /// manual paste uses, logs the outcome (never the cookie), and
    /// reports (changed, user-facing message).
    func importClaudeCookieFromChrome(slot: Int, profileDir: String?,
                                       completion: @escaping (Bool, String) -> Void) {
        ChromeImport.runSelfTestIfNeeded()
        let profile = profileDir ?? claudeChromeProfile(slot) ?? ChromeImport.profiles().first?.dir
        guard let profile else {
            logLine("Muse[\(slot + 1)] chrome import: no profile")
            completion(false, L("未找到 Chrome 配置"))
            return
        }
        DispatchQueue.global(qos: .utility).async {
            let result = ChromeImport.importHeader(profileDir: profile)
            DispatchQueue.main.async {
                switch result {
                case .success(let header):
                    guard let aid = claudeAccountID(at: slot) else { completion(false, L("未找到 Chrome 配置")); return }
                    let key = claudeCookieKey(aid)
                    let changed = UserDefaults.standard.string(forKey: key) != header
                    if changed {
                        UserDefaults.standard.set(header, forKey: key)
                    }
                    logLine("Muse[\(slot + 1)] chrome import ok profile=\(profile) changed=\(changed)")
                    completion(changed, changed ? L("已从 Chrome 刷新") : L("Chrome 里的 Cookie 没有变化"))
                case .failure(let e):
                    logLine("Muse[\(slot + 1)] chrome import failed profile=\(profile): \(e)")
                    completion(false, e.userText)
                }
            }
        }
    }

    /// dev43: append a fresh account. It defaults to the
    /// web-window sign-in source, so no Chrome profile and no
    /// pasted cookie are needed; it gets its own web-store UUID,
    /// so its window can never see another account's session.
    private func addClaudeAccount() {
        var list = claudeAccounts()
        let id = "a" + String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
        list.append(QMClaudeAccount(id: id, storeID: UUID().uuidString))
        saveClaudeAccounts(list)
        UserDefaults.standard.set("web", forKey: "qm_cookie_mode_" + id)
        logLine("account added: \(id) (total \(list.count))")
        rebuildClaudeClients()
        rebuildClaudeRows()
        updateClaudeUI()
        fetchClaude()
    }

    /// dev43: remove an account and its per-account settings. The
    /// roster always keeps at least one account.
    private func deleteClaudeAccount(at index: Int) {
        var list = claudeAccounts()
        guard list.count > 1, list.indices.contains(index) else { return }
        if webWCs[index] != nil { webWCs[index]?.close(); webWCs[index] = nil; webStamps[index] = nil }
        let removed = list.remove(at: index)
        saveClaudeAccounts(list)
        let d = UserDefaults.standard
        for prefix in ["qm_cookie_", "qm_cookie_mode_", "qm_chrome_profile_", "qm_claude_name_", "qm_claude_surface_", "qm_claude_links_"] {
            d.removeObject(forKey: prefix + removed.id)
        }
        if let uuid = UUID(uuidString: removed.storeID) {
            WKWebsiteDataStore.remove(forIdentifier: uuid) { _ in }
        }
        logLine("account deleted: \(removed.id) (total \(list.count))")
        rebuildClaudeClients()
        rebuildClaudeRows()
        updateClaudeUI()
        fetchClaude()
    }

    @objc private func openCookieWindow() {
        claudePopover.performClose(nil)
        let wc = CookieWindowController()
        wc.onSave = { [weak self] entries in
            for (i, e) in entries.enumerated() {
                guard let id = claudeAccountID(at: i) else { continue }
                if !e.cookie.isEmpty { UserDefaults.standard.set(e.cookie, forKey: claudeCookieKey(id)) }
                UserDefaults.standard.set(e.name, forKey: "qm_claude_name_" + id)
            }
            logLine("cookie updated by user")
            self?.lastClaudeFetch = [Date](repeating: .distantPast, count: claudeAccounts().count)
            self?.fetchClaude()
        }
        wc.onAddAccount = { [weak self] in self?.addClaudeAccount() }
        wc.onDeleteAccount = { [weak self] idx in self?.deleteClaudeAccount(at: idx) }
        wc.onOpenWebWindow = { [weak self] idx in self?.showWebWindow(idx) }
        wc.onReopenSettings = { [weak self] in self?.openCookieWindow() }
        wc.onLanguage = { [weak self] code in self?.setLanguageAndRelaunch(code) }
        wc.onChromeRefresh = { [weak self] slot, profile, report in
            guard let self else { report(L("读取 Chrome 配置失败")); return }
            self.importClaudeCookieFromChrome(slot: slot, profileDir: profile) { changed, msg in
                if changed {
                    self.lastClaudeFetch = [Date](repeating: .distantPast, count: claudeAccounts().count)
                    self.fetchClaude()
                }
                report(msg)
            }
        }
        wc.onPrefsChanged = { [weak self] in self?.updateCodexUI(); self?.updateClaudeUI(); self?.evaluateBarRung(); self?.updateExtBrightWatcher() }
        cookieWC = wc
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    /// Idle self-usage for the gauge item's hover tooltip: what the app
    /// costs while it is NOT sampling. Runs on the existing 30 s tick and
    /// only while the panel is closed, so the number stays a true idle
    /// baseline to compare against the in-panel sampling figure.
    private func updateSelfIdle(now: Date) {
        if sysTimer != nil { return }
        var ru6 = rusage_info_v6()
        guard readRusage(getpid(), RUSAGE_INFO_V6, into: &ru6) else { return }
        let cpuSec = Double(ru6.ri_user_time + ru6.ri_system_time) * machFactor / 1e9
        var cpuText = ""
        if let p = selfIdlePrev {
            let dt = now.timeIntervalSince(p.time)
            if dt > 1 { cpuText = String(format: " · CPU %.1f%%", (cpuSec - p.cpuSec) / dt * 100) }
        }
        selfIdlePrev = (cpuSec, now)
        sysItem.button?.toolTip = L("额度环静息：内存 %1$@%2$@", fmtBytes(ru6.ri_phys_footprint), cpuText)
    }

    // Brightness follow (dev59 offset -> dev64 anchor + gate):
    // the two panels' comfortable levels differ (probe: built-in
    // 0.063 vs external 0.520 at the same moment), so the external
    // follows through an ANCHOR pair instead of a constant offset
    // (see extBrightMap), and a change only earns a follow after
    // it proves it is staying (see evaluateExtBrightAdoption).
    // The anchor is captured when the switch is turned on
    // (settings sets the recapture flag) and re-anchored whenever
    // the external's value moves without us -- the user dragged
    // its slider, which becomes the new anchor. Rides the existing
    // 30s tick (plus wake / unlock). Lid closed -> built-in leaves
    // the online list -> hands off. Failures are silent.
    private var extBrightLastWritten: [CGDirectDisplayID: Float] = [:]
    private var extBrightAdoptedSrc: Float?
    private var extBrightPendingSrc: Float?
    private var extBrightPendingSince: Date?
    private var extBrightPendingExtreme: Float = 0
    private var extBrightPendingWindow: TimeInterval = 3.5
    private var extBrightLastAdoptAt: Date?
    private var extBrightLastAdoptDir: Float = 0
    private var extBrightProvisional = false
    private func syncExternalBrightness() {
        let d = UserDefaults.standard
        guard d.bool(forKey: "qm_ext_bright_follow") else { return }
        guard let builtin = DispBright.builtinID(), let src = DispBright.get(builtin) else { return }
        let exts = DispBright.externalIDs()
        guard let firstExt = exts.first else { return }
        if d.bool(forKey: "qm_ext_bright_recapture") || d.object(forKey: "qm_ext_bright_anchor_src") == nil {
            let recapture = d.bool(forKey: "qm_ext_bright_recapture")
            d.set(false, forKey: "qm_ext_bright_recapture")
            if let cur = DispBright.get(firstExt) {
                var aExt = cur
                if !recapture, d.object(forKey: "qm_ext_bright_offset") != nil {
                    // Convert the dev59 offset: freeze the pair the
                    // user has been living with as the anchor.
                    aExt = min(max(src + Float(d.double(forKey: "qm_ext_bright_offset")), 0.05), 1.0)
                }
                d.set(Double(src), forKey: "qm_ext_bright_anchor_src")
                d.set(Double(aExt), forKey: "qm_ext_bright_anchor_ext")
                extBrightLastWritten[firstExt] = cur
                extBrightAdoptedSrc = src
                extBrightPendingSrc = nil; extBrightPendingSince = nil
                extBrightProvisional = false
                logLine("extbright anchor: builtin=\(String(format: "%.3f", src)) ext=\(String(format: "%.3f", aExt))\(recapture ? " (captured)" : " (from offset)")")
            }
        }
        guard d.object(forKey: "qm_ext_bright_anchor_src") != nil else { return }
        var aSrc = Float(d.double(forKey: "qm_ext_bright_anchor_src"))
        var aExt = Float(d.double(forKey: "qm_ext_bright_anchor_ext"))
        let effSrc = evaluateExtBrightAdoption(src: src)
        let target = extBrightMap(effSrc, anchorSrc: aSrc, anchorExt: aExt)
        for ext in exts {
            guard let cur = DispBright.get(ext) else { continue }
            if let last = extBrightLastWritten[ext], abs(cur - last) > 0.02 {
                d.set(Double(src), forKey: "qm_ext_bright_anchor_src")
                d.set(Double(cur), forKey: "qm_ext_bright_anchor_ext")
                aSrc = src; aExt = cur
                extBrightLastWritten[ext] = cur
                extBrightRawTarget[ext] = nil
                extBrightSmooth[ext] = nil
                extBrightAdoptedSrc = src
                extBrightPendingSrc = nil; extBrightPendingSince = nil
                extBrightProvisional = false
                logLine("extbright reanchor: anchor builtin=\(String(format: "%.3f", src)) ext=\(String(format: "%.3f", cur)) (ext dragged)")
                continue
            }
            if extBrightRawTarget[ext] == nil && abs(target - cur) < 0.01 { continue }
            // Hand the raw target to the animator (dev63): it
            // low-passes the target into a continuous trajectory
            // and walks the panel along it -- see extBrightAnimTick.
            if let prev = extBrightRawTarget[ext] {
                if abs(prev - target) >= 0.01 {
                    logLine("extbright follow: builtin=\(String(format: "%.3f", effSrc)) anchor=\(String(format: "%.3f", aExt)) ext ->\(String(format: "%.3f", target)) (smooth)")
                }
            } else {
                logLine("extbright follow: builtin=\(String(format: "%.3f", effSrc)) anchor=\(String(format: "%.3f", aExt)) ext \(String(format: "%.3f", cur))->\(String(format: "%.3f", target)) (smooth)")
                if extBrightSmooth[ext] == nil { extBrightSmooth[ext] = cur }
                if abs(target - cur) >= 0.03 { showExtBrightBar(value: cur, display: ext) }
            }
            extBrightRawTarget[ext] = target
            startExtBrightAnim()
        }
    }

    // Follow-worthiness gate (dev64, user's ask): most daily
    // brightness changes are transients -- a hand shadowing the
    // sensor, a value that swings out and comes straight back
    // (2026-11-18 logs: 1.000->0.717->1.000 in 3 s). Judge by
    // shape, not source: a change must leave a 0.03 deadband AND
    // stay out for a confirmation window before the panel follows.
    // Big jumps (>= 0.15) confirm in 1.5 s; movement continuing in
    // the direction of the last adoption confirms in 1 s; anything
    // that returns inside the deadband first is logged as a
    // transient and dropped. Returns the source value to aim from.
    private func evaluateExtBrightAdoption(src: Float) -> Float {
        guard let adopted = extBrightAdoptedSrc else {
            extBrightAdoptedSrc = src
            return src
        }
        let delta = src - adopted
        if abs(delta) < 0.03 {
            if extBrightPendingSrc != nil, let since = extBrightPendingSince {
                let held = Date().timeIntervalSince(since)
                if abs(extBrightPendingExtreme - adopted) >= 0.05 && held >= 0.5 {
                    logLine("extbright transient ignored: builtin \(String(format: "%.3f", adopted))->\(String(format: "%.3f", extBrightPendingExtreme)) for \(String(format: "%.1f", held))s")
                }
                extBrightPendingSrc = nil; extBrightPendingSince = nil
                extBrightProvisional = false
            }
            return adopted
        }
        guard let since = extBrightPendingSince else {
            extBrightPendingSrc = src
            extBrightPendingSince = Date()
            extBrightPendingExtreme = src
            var window = 3.5
            if abs(delta) >= 0.15 { window = 1.5 }
            else if let at = extBrightLastAdoptAt, Date().timeIntervalSince(at) < 10, extBrightLastAdoptDir != 0, (delta > 0) == (extBrightLastAdoptDir > 0) { window = 1.0 }
            extBrightPendingWindow = window
            return adopted
        }
        if abs(src - adopted) > abs(extBrightPendingExtreme - adopted) { extBrightPendingExtreme = src }
        let held = Date().timeIntervalSince(since)
        if held >= extBrightPendingWindow {
            extBrightAdoptedSrc = src
            extBrightLastAdoptAt = Date()
            extBrightLastAdoptDir = delta
            extBrightPendingSrc = nil; extBrightPendingSince = nil
            extBrightProvisional = false
            logLine("extbright adopt: builtin \(String(format: "%.3f", adopted))->\(String(format: "%.3f", src)) (held \(String(format: "%.1f", held))s)")
            return src
        }
        // Provisional follow (dev65): once a candidate has held
        // 1.2 s, aim from it without committing -- a deliberate
        // adjustment gets a visible answer in ~1.2 s instead of
        // sitting out the whole confirmation window. If the
        // candidate cancels, the next pass aims from the adopted
        // value again and the panel glides home, so a transient
        // becomes a shallow sag instead of a full round trip.
        if held >= 1.2 {
            if !extBrightProvisional {
                extBrightProvisional = true
                logLine("extbright provisional: builtin \(String(format: "%.3f", adopted))->\(String(format: "%.3f", src))")
            }
            return src
        }
        return adopted
    }

    // Anchor-segment mapping (dev64): the anchor pair maps to
    // itself; above it, the built-in's remaining range stretches
    // over the external's remaining range up to 1.0, below it down
    // to the 0.05 floor. A constant offset (dev59) clamped at the
    // top and left a dead zone -- with offset +0.081, built-in
    // 0.92-1.00 all pinned the external at 1.0. Segments keep every
    // part of the range alive. Slopes clamp to [0.2, 3] so a
    // degenerate anchor can't make the follow hair-trigger or
    // inert.
    private func extBrightMap(_ src: Float, anchorSrc: Float, anchorExt: Float) -> Float {
        let lo: Float = 0.05, hi: Float = 1.0
        func slope(_ num: Float, _ den: Float) -> Float {
            den > 0.01 ? min(max(num / den, 0.2), 3.0) : 1.0
        }
        if src >= anchorSrc {
            return min(max(anchorExt + (src - anchorSrc) * slope(hi - anchorExt, 1.0 - anchorSrc), lo), hi)
        }
        return min(max(anchorExt - (anchorSrc - src) * slope(anchorExt - lo, anchorSrc), lo), hi)
    }

    // Animator (dev63): the follow logic above only names a RAW
    // target, and the built-in's reported value is itself a
    // staircase (~0.024 steps), so dev62's walk -- reach the step,
    // wait, walk again -- still read as steps. Here the raw target
    // is low-passed into a continuous trajectory (exponential
    // approach, tau ~0.9 s; tau ~0.35 s when the gap is large,
    // i.e. a deliberate slider jump rather than ambient drift),
    // and the panel is walked along that trajectory every 40 ms
    // with steps capped at 1% of the current value -- under the
    // perceptual threshold the ramp probes validated (0.002-0.003
    // steps read back exactly; the value channel has no quantum
    // wall). The timer exists only while a walk is in flight.
    // Brightness bar (dev65): hangs under the quota rings for the
    // duration of a follow walk and fades 1.2 s after it settles.
    // Created lazily on first use; hidden panels cost nothing.
    private var extBrightBarPanel: NSPanel?
    private var extBrightBarView: BrightBarView?
    private var extBrightBarHideWork: DispatchWorkItem?

    private func showExtBrightBar(value: Float, display: CGDirectDisplayID) {
        extBrightBarHideWork?.cancel(); extBrightBarHideWork = nil
        if extBrightBarPanel == nil {
            let cardFrame = NSRect(x: 0, y: 0, width: 300, height: 64)
            let card = NSVisualEffectView(frame: cardFrame)
            card.material = .popover
            card.blendingMode = .behindWindow
            card.state = .active
            card.appearance = NSAppearance(named: .darkAqua)
            card.wantsLayer = true
            card.layer?.cornerRadius = 20
            card.layer?.cornerCurve = .continuous
            card.layer?.masksToBounds = true
            card.layer?.borderWidth = 1
            card.layer?.borderColor = NSColor.white.withAlphaComponent(0.45).cgColor
            // Calibrated lift (dev70): the native CC material is
            // nearly bare wallpaper (sampled (74,111,168) against
            // wallpaper (83,115,167)); every public dark material
            // tints far heavier (popover measured (50,76,119)).
            // This translucent blue layer over the frost restores
            // the missing bleed-through brightness/saturation.
            let lift = NSView(frame: cardFrame)
            lift.wantsLayer = true
            lift.layer?.backgroundColor = NSColor(srgbRed: 103.0 / 255, green: 154.0 / 255, blue: 228.0 / 255, alpha: 0.45).cgColor
            lift.layer?.cornerRadius = 20
            lift.layer?.cornerCurve = .continuous
            lift.layer?.masksToBounds = true
            card.addSubview(lift)
            let view = BrightBarView(frame: cardFrame)
            view.title = L("显示器")
            view.autoresizingMask = [.width, .height]
            card.addSubview(view)
            let panel = NSPanel(contentRect: cardFrame, styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: false)
            panel.contentView = card
            panel.isFloatingPanel = true
            panel.level = .statusBar
            panel.backgroundColor = .clear
            panel.isOpaque = false
            panel.hasShadow = true
            panel.ignoresMouseEvents = true
            panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
            panel.isReleasedWhenClosed = false
            extBrightBarPanel = panel
            extBrightBarView = view
        }
        guard let panel = extBrightBarPanel else { return }
        extBrightBarView?.value = value
        let anchorWin = [claudeItem, codexItem, sysItem].compactMap { $0?.button?.window }.first
        if let win = anchorWin, let screen = win.screen {
            let f = win.frame
            var x = f.midX - panel.frame.width / 2
            x = max(screen.visibleFrame.minX + 4, min(x, screen.visibleFrame.maxX - panel.frame.width - 4))
            panel.setFrameOrigin(NSPoint(x: x, y: f.minY - panel.frame.height - 4))
        }
        if !panel.isVisible {
            panel.alphaValue = 0
            panel.orderFrontRegardless()
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.2
                panel.animator().alphaValue = 1
            }
        }
    }

    private func updateExtBrightBar(_ v: Float) {
        if extBrightBarPanel?.isVisible == true { extBrightBarView?.value = v }
    }

    private func scheduleExtBrightBarHide() {
        extBrightBarHideWork?.cancel()
        let work = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.extBrightBarPanel, panel.isVisible else { return }
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 0
            }, completionHandler: { panel.orderOut(nil) })
        }
        extBrightBarHideWork = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: work)
    }

    private func hideExtBrightBarNow() {
        extBrightBarHideWork?.cancel(); extBrightBarHideWork = nil
        extBrightBarPanel?.orderOut(nil)
    }

    private func startExtBrightAnim() {
        if extBrightAnimTimer != nil { return }
        let t = Timer.scheduledTimer(withTimeInterval: 0.04, repeats: true) { [weak self] _ in self?.extBrightAnimTick() }
        t.tolerance = 0.01
        extBrightAnimTimer = t
    }

    private func stopExtBrightAnim() {
        extBrightAnimTimer?.invalidate()
        extBrightAnimTimer = nil
        extBrightRawTarget.removeAll()
        extBrightSmooth.removeAll()
        scheduleExtBrightBarHide()
    }

    private func extBrightAnimTick() {
        if extBrightRawTarget.isEmpty { stopExtBrightAnim(); return }
        for (ext, raw) in Array(extBrightRawTarget) {
            guard let cur = DispBright.get(ext) else {
                extBrightRawTarget[ext] = nil; extBrightSmooth[ext] = nil; continue
            }
            // A hand on the panel's own slider wins: if it no
            // longer sits where our last step put it, abandon the
            // walk; the next sync pass re-anchors the offset.
            if let last = extBrightLastWritten[ext], abs(cur - last) > 0.02 {
                extBrightRawTarget[ext] = nil; extBrightSmooth[ext] = nil
                continue
            }
            var sm = extBrightSmooth[ext] ?? cur
            let gap = raw - sm
            // alpha = 1 - exp(-dt/tau) at dt = 0.04 s: 0.0435 for
            // tau 0.9 s (ambient), 0.108 for tau 0.35 s (big jump)
            sm += gap * (abs(gap) > 0.15 ? 0.108 : 0.0435)
            extBrightSmooth[ext] = sm
            let delta = sm - cur
            if abs(raw - cur) < 0.004 && abs(delta) < 0.004 {
                // Settled: land exactly on the raw target so the
                // panel never sits a rounding error away from it.
                if cur != raw && DispBright.set(ext, raw) { extBrightLastWritten[ext] = raw; updateExtBrightBar(raw) }
                extBrightRawTarget[ext] = nil; extBrightSmooth[ext] = nil
            } else if abs(delta) > 0.0009 {
                let cap = max(0.002, cur * 0.01)
                let next = cur + max(-cap, min(cap, delta))
                if DispBright.set(ext, next) { extBrightLastWritten[ext] = next; updateExtBrightBar(next) }
            }
        }
        if extBrightRawTarget.isEmpty { stopExtBrightAnim() }
    }

    // Adaptive watcher (dev60, user's design): macOS publishes no
    // brightness-change notification, so a cheap sentry approximates
    // one. Idle: read the built-in value every 2 s and compare.
    // Auto-brightness moves as a smooth ramp, so any movement flips
    // the sentry into chase mode (0.25 s reads, syncing along the
    // ramp); ~1 s of stillness drops it back to idle. The timer
    // exists only while the follow switch is on.
    private var extBrightTimer: Timer?
    private var extBrightChasing = false
    private var extBrightLastSrc: Float?
    private var extBrightStillTicks = 0
    private var extBrightAnimTimer: Timer?
    private var extBrightRawTarget: [CGDirectDisplayID: Float] = [:]
    private var extBrightSmooth: [CGDirectDisplayID: Float] = [:]

    private func updateExtBrightWatcher() {
        let on = UserDefaults.standard.bool(forKey: "qm_ext_bright_follow")
        if on, extBrightTimer == nil {
            extBrightChasing = false
            extBrightLastSrc = nil
            extBrightStillTicks = 0
            setExtBrightTimer(2.0)
            logLine("extbright watcher on (idle 2s)")
        } else if !on {
            stopExtBrightAnim()
            hideExtBrightBarNow()
            extBrightAdoptedSrc = nil
            extBrightPendingSrc = nil; extBrightPendingSince = nil
            extBrightProvisional = false
            if extBrightTimer != nil {
                extBrightTimer?.invalidate()
                extBrightTimer = nil
                extBrightChasing = false
                logLine("extbright watcher off")
            }
        }
    }

    private func setExtBrightTimer(_ interval: TimeInterval) {
        extBrightTimer?.invalidate()
        let t = Timer.scheduledTimer(withTimeInterval: interval, repeats: true) { [weak self] _ in self?.extBrightWatchTick() }
        t.tolerance = interval * 0.25
        extBrightTimer = t
    }

    private func extBrightWatchTick() {
        guard UserDefaults.standard.bool(forKey: "qm_ext_bright_follow"),
              let builtin = DispBright.builtinID(), let src = DispBright.get(builtin) else { return }
        let moved = extBrightLastSrc.map { abs(src - $0) >= 0.001 } ?? false
        if extBrightChasing {
            if moved || extBrightPendingSrc != nil {
                extBrightStillTicks = 0
                syncExternalBrightness()
            } else {
                extBrightStillTicks += 1
                if extBrightStillTicks >= 4 {
                    extBrightChasing = false
                    extBrightStillTicks = 0
                    syncExternalBrightness()
                    setExtBrightTimer(2.0)
                    logLine("extbright chase end (settled at \(String(format: "%.3f", src)))")
                }
            }
        } else if moved {
            extBrightChasing = true
            extBrightStillTicks = 0
            setExtBrightTimer(0.25)
            logLine("extbright chase start (builtin \(String(format: "%.3f", extBrightLastSrc ?? src))->\(String(format: "%.3f", src)))")
            syncExternalBrightness()
        }
        extBrightLastSrc = src
    }

    private func schedulerTick() {
        let now = Date()
        // Re-measure menu-bar space on the existing 30s tick: a
        // user drag (or another app's icon) can evict an item while
        // no fetch or hover is happening to notice it.
        evaluateBarRung(fromTick: true)
        updateExtBrightWatcher()
        syncExternalBrightness()
        recordTotals(now: now)
        updateSelfIdle(now: now)
        let museDue = claudeAccounts().indices.contains { hasCookie($0) && now.timeIntervalSince(lastClaudeFetch[$0]) >= 1800 }
        if museDue { fetchClaude() }
        let active = newestCodexActivity().map { now.timeIntervalSince($0) < 180 } ?? false
        // 60 s fast lane OFF since 2026-11-18 (user: Codex rarely
        // used now); Codex fetches ride the 30 min cadence until the
        // flag is set: defaults write local.quotameter.app
        // qm_codex_fastlane -bool true
        let codexInterval: TimeInterval = (UserDefaults.standard.bool(forKey: "qm_codex_fastlane") && active) ? 60 : 1800
        if now.timeIntervalSince(lastCodexFetch) >= codexInterval { fetchCodex() }
        if now.timeIntervalSince(lastCreditsFetch) >= (active ? 300 : 1800) { fetchCredits() }
        if now.timeIntervalSince(lastStatsFetch) >= (active ? 120 : 1800) { computeStats() }
        if pingBoundaryPending(now: now), now.timeIntervalSince(lastCodexFetch) > 45 { fetchCodex() }
        checkDigest(now: now)
    }

    private func fetchCodex() {
        if codexFetching { return }
        codexFetching = true
        lastCodexFetch = Date()
        codexClient.fetchUsage { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.codexFetching = false
                switch outcome {
                case .ok(let u):
                    self.codexUsage = u; self.codexStatus = L("正常")
                    self.detectRoll(u: u)
                    if let r = u.sessionReset { self.lastSessionBoundary = r }
                    if let r = u.weeklyReset { self.lastWeeklyBoundary = r }
                    if let wu = u.weeklyUsed {
                        var arr = UserDefaults.standard.array(forKey: "qm_weekly_samples") as? [[Double]] ?? []
                        arr.append([Date().timeIntervalSince1970, wu])
                        let cutoff = Date().timeIntervalSince1970 - 3 * 24 * 3600
                        arr = arr.filter { $0[0] >= cutoff }
                        if arr.count > 300 { arr = Array(arr.suffix(300)) }
                        UserDefaults.standard.set(arr, forKey: "qm_weekly_samples")
                    }
                    logLine("codex ok session=\(u.sessionUsed.map { Int($0) } ?? -1) weekly=\(u.weeklyUsed.map { Int($0) } ?? -1)")
                    if let su = u.sessionUsed {
                        self.sessionSamples.append((Date(), su))
                        self.sessionSamples = self.sessionSamples.filter { Date().timeIntervalSince($0.0) <= 2 * 3600 }
                    }
                    self.checkWindow(key: "codex-session", name: L("Codex 5 小时额度"), remaining: u.sessionRemaining)
                    self.checkWindow(key: "codex-weekly", name: L("Codex 每周额度"), remaining: u.weeklyRemaining)
                case .noAuth:
                    self.codexUsage = nil; self.codexStatus = L("未找到 Codex 登录文件（~/.codex/auth.json）")
                    logLine("codex: no auth file")
                case .expired:
                    self.codexStatus = L("登录已过期，用一次 Codex 后自动恢复")
                    logLine("codex: token expired")
                case .failed(let m):
                    self.codexStatus = L("出错：%@", m)
                    logLine("codex failed: \(m)")
                }
                self.updateCodexUI()
            }
        }
    }

    private func fetchCredits() {
        if creditsFetching { return }
        creditsFetching = true
        lastCreditsFetch = Date()
        codexClient.fetchResetCredits { [weak self] credits in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.creditsFetching = false
                if let credits = credits {
                    self.codexCredits = credits
                    let statuses = credits.map { $0.status }.joined(separator: ",")
                    logLine("credits n=\(credits.count) statuses=[\(statuses)]")
                    self.checkCreditExpiry()
                }
                self.updateCodexUI()
            }
        }
    }

    private func fetchClaude() {
        let idx = claudeAccounts().indices
        for i in idx where hasCookie(i) { fetchClaudeAccount(i) }
        if idx.allSatisfy({ !hasCookie($0) }), claudeStatuses.indices.contains(claudePrimary) {
            claudeStatuses[claudePrimary] = L("未设置 Cookie：点我后选「设置 Cookie…」")
            updateClaudeUI()
        }
    }

    private func fetchClaudeAccount(_ i: Int) {
        guard claudeClients.indices.contains(i), !claudeFetching[i] else { return }
        if claudeCookieMode(i) == "web" {
            // Refresh the fetch cookie from the account's own web
            // window first, then run the normal fetch.
            claudeFetching[i] = true
            harvestWebCookie(slot: i) { [weak self] found in
                guard let self = self else { return }
                self.claudeFetching[i] = false
                if found { self.fetchClaudeAccountNow(i) }
                else if let id = claudeAccountID(at: i),
                        !(UserDefaults.standard.string(forKey: claudeCookieKey(id)) ?? "").isEmpty {
                    // The account's data store reads empty until a
                    // web view has used it in this process (observed
                    // 2026-11-13: after every relaunch the web-mode
                    // account fetched nothing until its window was
                    // opened once). A mirrored cookie from an
                    // earlier harvest is a live session in the usual
                    // case, so ride it instead of blanking the
                    // account until the window happens to open
                    // (dev48). If it has truly expired, the fetch
                    // fails auth and the healer path asks for the
                    // window again, exactly as before.
                    self.fetchClaudeAccountNow(i)
                }
                else {
                    self.claudeUsages[i] = nil
                    self.claudeStatuses[i] = L("未在网页窗登录")
                    self.updateClaudeUI()
                }
            }
            return
        }
        fetchClaudeAccountNow(i)
    }

    private func fetchClaudeAccountNow(_ i: Int) {
        if claudeFetching[i] { return }
        claudeFetching[i] = true
        lastClaudeFetch[i] = Date()
        let label = claudeName(i)
        claudeClients[i].fetchUsage { [weak self] outcome in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.claudeFetching[i] = false
                switch outcome {
                case .ok(let u):
                    self.claudeUsages[i] = u; self.claudeStatuses[i] = L("正常")
                    logLine("Muse[\(i + 1)] ok used=\(Int(u.percentUsed))%" + (u.topupLeftTokens.map { " pool=\(Int($0))" } ?? ""))
                    self.checkWindow(key: "claude-weekly-\(i + 1)", name: L("Muse %@ 每周额度", label), remaining: u.remaining)
                case .noCookie:
                    self.claudeStatuses[i] = L("未设置 Cookie")
                case .signedOut:
                    self.claudeUsages[i] = nil; self.claudeStatuses[i] = L("登录已过期：重新粘贴 Cookie")
                    logLine("Muse[\(i + 1)]: signed out")
                case .failed(let m):
                    self.claudeStatuses[i] = L("出错：%@", m)
                    logLine("Muse[\(i + 1)] failed: \(m)")
                }
                self.updateClaudeUI()
            }
        }
    }


    // MARK: Ping （卡五小时窗口）

    @objc private func openPingPicker() {
        codexPopover.performClose(nil)
        let wc = PingThreadPickerController(entries: threadEntries())
        wc.onPick = { [weak self] id, name in
            UserDefaults.standard.set(id, forKey: "qm_ping_thread")
            UserDefaults.standard.set(name, forKey: "qm_ping_thread_name")
            logLine("ping target set: \(name)")
            self?.updateCodexUI()
        }
        wc.onCreate = { [weak self] in self?.createPingThread() }
        pingPickerWC = wc
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }

    @objc private func pingNow() { runPing(auto: false) }

    @objc private func pingAutoChanged() {
        let on = pingAuto.state == .on
        UserDefaults.standard.set(on, forKey: "qm_ping_auto")
        logLine("ping auto: \(on)")
    }

    @objc private func pingModeChanged() {
        let planned = pingModeSeg.selectedSegment == 1
        UserDefaults.standard.set(planned, forKey: "qm_ping_planned")
        logLine("ping mode: \(planned ? "planned" : "instant")")
        applyPlanUI()
        syncPanelSize(codexPopover)
    }

    @objc private func pingPlanChanged() {
        UserDefaults.standard.set(pingPlanHourPop.selectedTag(), forKey: "qm_ping_plan_start")
        UserDefaults.standard.set(pingPlanWinPop.selectedTag(), forKey: "qm_ping_plan_windows")
        logLine("ping plan: start=\(pingPlanHourPop.selectedTag()):00 windows=\(pingPlanWinPop.selectedTag())")
        applyPlanUI()
    }

    private func applyPlanUI() {
        let planned = UserDefaults.standard.bool(forKey: "qm_ping_planned")
        pingPlanRow.isHidden = !planned
        pingPlanTotal.isHidden = !planned
        let n = UserDefaults.standard.object(forKey: "qm_ping_plan_windows") as? Int ?? 2
        pingPlanTotal.stringValue = L("共 %d 小时", n * 5)
    }

    private func threadEntries() -> [(id: String, name: String, updated: Date)] {
        let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/session_index.jsonl")
        guard let text = try? String(contentsOf: url, encoding: .utf8) else { return [] }
        var best: [String: (String, Date)] = [:]
        let f1 = ISO8601DateFormatter(); f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let f2 = ISO8601DateFormatter(); f2.formatOptions = [.withInternetDateTime]
        for line in text.split(separator: "\n") {
            guard let data = line.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let id = obj["id"] as? String,
                  let name = obj["thread_name"] as? String, !name.isEmpty,
                  name != "Guardian review" else { continue }
            let d = (obj["updated_at"] as? String).flatMap { f1.date(from: $0) ?? f2.date(from: $0) } ?? .distantPast
            if let cur = best[id], cur.1 >= d { continue }
            best[id] = (name, d)
        }
        return Array(best.map { (id: $0.key, name: $0.value.0, updated: $0.value.1) }
            .sorted { $0.updated > $1.updated }
            .prefix(20))
    }

    private func resolveCodexBinary() -> String? {
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path
        let candidates = ["/Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                          "/Applications/ChatGPT.app/Contents/Resources/codex-cli/bin/codex",
                          "/Applications/Codex.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex",
                          "/opt/homebrew/bin/codex", "/usr/local/bin/codex",
                          home + "/.local/bin/codex", home + "/.npm-global/bin/codex",
                          home + "/.bun/bin/codex"]
        for c in candidates where fm.isExecutableFile(atPath: c) { return c }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/zsh")
        p.arguments = ["-lc", "command -v codex"]
        let pipe = Pipe(); p.standardOutput = pipe; p.standardError = Pipe()
        try? p.run(); p.waitUntilExit()
        let out = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let path = out.trimmingCharacters(in: .whitespacesAndNewlines)
        return path.hasPrefix("/") ? path : nil
    }

    private func sessionCwd(id: String) -> String? {
        let fm = FileManager.default
        let roots = [fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/sessions"),
                     fm.homeDirectoryForCurrentUser.appendingPathComponent(".codex/archived_sessions")]
        for root in roots {
            guard let en = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let f as URL in en {
                guard f.lastPathComponent.hasSuffix("\(id).jsonl") else { continue }
                guard let data = try? Data(contentsOf: f),
                      let nl = data.firstIndex(of: 0x0A) else { return nil }
                let first = data.subdata(in: 0..<nl)
                if let obj = try? JSONSerialization.jsonObject(with: first) as? [String: Any],
                   let payload = obj["payload"] as? [String: Any],
                   let cwd = payload["cwd"] as? String { return cwd }
                return nil
            }
        }
        return nil
    }

    private func execPingOnce(bin: String, args: [String], cwd: String?) -> (code: Int32, out: String, tail: String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: bin)
        p.arguments = args
        if let cwd = cwd { p.currentDirectoryURL = URL(fileURLWithPath: cwd) }
        var env = ProcessInfo.processInfo.environment
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:" + (env["PATH"] ?? "/usr/bin:/bin")
        p.environment = env
        let outPipe = Pipe(); let errPipe = Pipe()
        p.standardOutput = outPipe; p.standardError = errPipe
        let sema = DispatchSemaphore(value: 0)
        p.terminationHandler = { _ in sema.signal() }
        do { try p.run() } catch { return (-1, "", error.localizedDescription) }
        if sema.wait(timeout: .now() + 180) == .timedOut {
            p.terminate()
            _ = sema.wait(timeout: .now() + 5)
            return (-2, "", "timeout 180s")
        }
        let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let outText = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        let tail = String(errText.suffix(300)).replacingOccurrences(of: "\n", with: " ")
        return (p.terminationStatus, outText, tail)
    }

    private func cheapestCodexModel() -> String? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/models_cache.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) else { return nil }
        let models: [[String: Any]]
        if let d = obj as? [String: Any] { models = (d["models"] as? [[String: Any]]) ?? [] }
        else { models = (obj as? [[String: Any]]) ?? [] }
        let markers = ["affordable", "cheap", "low cost", "low-cost", "mini", "luna"]
        var bestSlug: String?
        var bestPriority = Int.min
        for m in models {
            guard let slug = m["slug"] as? String, !slug.isEmpty else { continue }
            if let vis = m["visibility"] as? String, vis != "list" { continue }
            let hay = ((m["description"] as? String ?? "") + " " + slug).lowercased()
            guard markers.contains(where: { hay.contains($0) }) else { continue }
            let prio = (m["priority"] as? NSNumber)?.intValue ?? 0
            if prio > bestPriority || (prio == bestPriority && slug < (bestSlug ?? "\u{10FFFF}")) {
                bestPriority = prio; bestSlug = slug
            }
        }
        return bestSlug
    }

    /// One raw Responses turn against the ChatGPT backend — the same endpoint
    /// the Codex CLI uses, billed to the subscription, but without the agent
    /// system prompt (which is what makes the CLI path cost ~12k+ tokens).
    /// Shape mirrors windowping's measured api mode (~16 tokens per ping).
    private func pingViaAPI() -> (ok: Bool, tokens: Int?, error: String?) {
        guard let auth = codexClient.pingAuth() else { return (false, nil, L("读不到登录令牌")) }
        guard let model = cheapestCodexModel() else { return (false, nil, L("读不到模型目录")) }
        let body: [String: Any] = [
            "model": model,
            "stream": true,
            "input": [["role": "user", "content": [["type": "input_text", "text": "你好"]]]],
            "tools": [],
            "tool_choice": "auto",
            "parallel_tool_calls": false,
            "reasoning": ["effort": "low"],
            "store": false,
            "include": [],
            "max_output_tokens": 16,
        ]
        var req = URLRequest(url: URL(string: "https://chatgpt.com/backend-api/codex/responses")!)
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("Bearer \(auth.token)", forHTTPHeaderField: "Authorization")
        if let aid = auth.accountId { req.setValue(aid, forHTTPHeaderField: "ChatGPT-Account-ID") }
        req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
        req.setValue("codex_cli_rs/0.167.0", forHTTPHeaderField: "User-Agent")
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "session-id")
        req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "thread-id")
        req.setValue(UUID().uuidString.lowercased(), forHTTPHeaderField: "x-client-request-id")
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        var resultData: Data?
        var resultStatus = 0
        var resultErr: Error?
        let sema = DispatchSemaphore(value: 0)
        URLSession.shared.dataTask(with: req) { d, r, e in
            resultData = d
            resultStatus = (r as? HTTPURLResponse)?.statusCode ?? 0
            resultErr = e
            sema.signal()
        }.resume()
        if sema.wait(timeout: .now() + 70) == .timedOut { return (false, nil, L("接口超时")) }
        if let e = resultErr { return (false, nil, L("网络错误 %@", e.localizedDescription)) }
        guard resultStatus == 200, let data = resultData else {
            let snippet = resultData.map { String(decoding: $0.prefix(300), as: UTF8.self) } ?? ""
            return (false, nil, "HTTP \(resultStatus): \(snippet)")
        }
        let text = String(decoding: data, as: UTF8.self)
        var completed = false
        var failure: String?
        var inTok: Int?
        var outTok: Int?
        for line in text.split(separator: "\n") {
            let s = line.trimmingCharacters(in: .whitespaces)
            guard s.hasPrefix("data:") else { continue }
            let payload = s.dropFirst(5).trimmingCharacters(in: .whitespaces)
            guard payload != "[DONE]", let d = String(payload).data(using: .utf8),
                  let ev = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  let kind = ev["type"] as? String else { continue }
            if kind == "response.completed" {
                completed = true
                var usage = ev["usage"] as? [String: Any]
                if usage == nil, let resp = ev["response"] as? [String: Any] {
                    usage = resp["usage"] as? [String: Any]
                }
                if let u = usage {
                    inTok = (u["input_tokens"] as? NSNumber)?.intValue
                    outTok = (u["output_tokens"] as? NSNumber)?.intValue
                }
            } else if kind == "error" || kind == "response.failed" {
                if let eobj = ev["error"] as? [String: Any] { failure = (eobj["message"] as? String) ?? L("请求失败") }
                else if let es = ev["error"] as? String { failure = es }
                else { failure = L("请求失败") }
            }
        }
        if let f = failure, !completed { return (false, nil, f) }
        guard completed else { return (false, nil, L("数据流未完成")) }
        let total = (inTok != nil || outTok != nil) ? (inTok ?? 0) + (outTok ?? 0) : nil
        logLine("ping api ok model=\(model) tokens=\(total ?? -1)")
        return (true, total, nil)
    }

    private func runPing(auto: Bool, boundary: Date? = nil, weeklyBoundary: Date? = nil) {
        guard !pingSending else { return }
        pingTouched = true
        pingSending = true
        pingStatus.stringValue = L("发送中…")
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let api = self.pingViaAPI()
            if api.ok {
                self.finishPing(auto: auto, boundary: boundary, weeklyBoundary: weeklyBoundary, ok: true, route: "接口", tokens: api.tokens, failText: "", logText: "")
                return
            }
            logLine("ping api failed: \(api.error ?? "?") -> cli fallback")
            let id = UserDefaults.standard.string(forKey: "qm_ping_thread") ?? ""
            guard !id.isEmpty, let bin = self.resolveCodexBinary() else {
                self.finishPing(auto: auto, boundary: boundary, weeklyBoundary: weeklyBoundary, ok: false, route: "接口", tokens: nil,
                                failText: L("发送失败：接口不通（%@），也没有可用的命令行兜底", api.error ?? ""),
                                logText: "api failed and no cli fallback: \(api.error ?? "")")
                return
            }
            let cwd = self.sessionCwd(id: id)
            var res = self.execPingOnce(bin: bin, args: ["exec", "resume", "--all", "--skip-git-repo-check", id, "你好"], cwd: cwd)
            var via = "A"
            if res.code != 0 {
                res = self.execPingOnce(bin: bin, args: ["exec", "--skip-git-repo-check", "resume", "--all", id, "你好"], cwd: cwd)
                via = "B"
            }
            if res.code == 0 {
                logLine("ping cli ok via \(via)")
                self.finishPing(auto: auto, boundary: boundary, weeklyBoundary: weeklyBoundary, ok: true, route: "命令行", tokens: nil, failText: "", logText: "")
            } else if res.tail.contains("active writer") {
                self.finishPing(auto: auto, boundary: boundary, weeklyBoundary: weeklyBoundary, ok: false, route: "命令行", tokens: nil,
                                failText: L("发送失败：这个对话正开在 ChatGPT 里被占用——在应用里切到别的对话，或改用专用对话"),
                                logText: "cli code=\(res.code) tail=\(res.tail)")
            } else {
                self.finishPing(auto: auto, boundary: boundary, weeklyBoundary: weeklyBoundary, ok: false, route: "命令行", tokens: nil,
                                failText: L("发送失败（退出码 %d），详情看日志", res.code),
                                logText: "cli code=\(res.code) tail=\(res.tail)")
            }
        }
    }

    private func finishPing(auto: Bool, boundary: Date?, weeklyBoundary: Date?, ok: Bool, route: String, tokens: Int?, failText: String, logText: String) {
        DispatchQueue.main.async {
            self.pingSending = false
            let kind = "\(auto ? "自动" : "手动")·\(route)"
            if ok {
                if let b = boundary { UserDefaults.standard.set(b.timeIntervalSince1970, forKey: "qm_ping_last_reset") }
                if let wb = weeklyBoundary { UserDefaults.standard.set(wb.timeIntervalSince1970, forKey: "qm_ping_last_weekly_reset") }
                let df = DateFormatter(); df.dateFormat = "HH:mm"
                var s = L("已发送 %@ · %@", df.string(from: Date()), L(route))
                if let t = tokens { s += " · \(t) tokens" }
                self.pingStatus.stringValue = s
                logLine("ping ok (\(auto ? "auto" : "manual"), via \(route)" + (tokens.map { ", \($0) tokens" } ?? ""))
                UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: "qm_ping_last_sent")
                UserDefaults.standard.set(auto, forKey: "qm_ping_last_auto")
                UserDefaults.standard.set(route, forKey: "qm_ping_last_route")
                if let t = tokens { UserDefaults.standard.set(t, forKey: "qm_ping_last_tokens") }
                self.recordPing(kind: kind, ok: true, tokens: tokens)
                if auto {
                    self.notify(id: "ping-ok-\(Int(Date().timeIntervalSince1970))",
                                title: L("自动发送你好成功"), body: L("五小时新窗口已经开启"))
                }
                DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.fetchCodex() }
            } else {
                self.pingCooldownUntil = Date().addingTimeInterval(600)
                self.recordPing(kind: kind, ok: false)
                self.pingStatus.stringValue = failText
                logLine("ping failed: \(logText)")
                if auto {
                    self.notify(id: "ping-fail-\(Int(Date().timeIntervalSince1970))",
                                title: L("自动发送你好失败"), body: L("卡窗口没成功，点开 Codex 面板看一眼"))
                }
            }
            self.updateCodexUI()
        }
    }

    /// One-time: sends from before v4.7 have no token count stored, but
    /// the app's own log recorded the exact figures at send time
    /// ("ping ok (auto, via 接口, 20 tokens"). Match history entries
    /// against it once and fill the numbers in.
    private func backfillPingTokens() {
        let d = UserDefaults.standard
        if d.bool(forKey: "qm_ping_backfill_v1") { return }
        d.set(true, forKey: "qm_ping_backfill_v1")
        let logPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/quotameter.log")
        guard let text = try? String(contentsOfFile: logPath, encoding: .utf8) else { return }
        var found: [String: Int] = [:]
        let logRe = try! NSRegularExpression(pattern: "\\] ping ok \\((auto|manual), via ([^,]+), (\\d+) tokens")
        let timeRe = try! NSRegularExpression(pattern: "(\\d{2}):(\\d{2}):\\d{2}\\] ping ok")
        for line in text.split(separator: "\n") {
            let s = String(line)
            guard let m = logRe.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)),
                  let tm = timeRe.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { continue }
            func g(_ re: NSRegularExpression, _ mm: NSTextCheckingResult, _ i: Int) -> String {
                String(s[Range(mm.range(at: i), in: s)!])
            }
            let kind = g(logRe, m, 1) == "auto" ? L("自动") : L("手动")
            found["\(g(timeRe, tm, 1)):\(g(timeRe, tm, 2))|\(kind)|\(g(logRe, m, 2))"] = Int(g(logRe, m, 3))
        }
        if found.isEmpty { logLine("ping backfill: no log matches"); return }
        let histRe = try! NSRegularExpression(pattern: "(\\d{2}):(\\d{2}) · (自动|手动)·(接口|命令行) · 成功")
        var hist = d.stringArray(forKey: "qm_ping_history") ?? []
        var changed = 0
        for i in hist.indices where !hist[i].contains("tokens") {
            let s = hist[i]
            guard let m = histRe.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) else { continue }
            func g(_ j: Int) -> String { String(s[Range(m.range(at: j), in: s)!]) }
            if let t = found["\(g(1)):\(g(2))|\(g(3))|\(g(4))"] {
                hist[i] += " · \(t) tokens"
                changed += 1
            }
        }
        if changed > 0 { d.set(hist, forKey: "qm_ping_history") }
        if d.integer(forKey: "qm_ping_last_tokens") == 0, let first = hist.first,
           let m = histRe.firstMatch(in: first, range: NSRange(first.startIndex..., in: first)) {
            func g(_ j: Int) -> String { String(first[Range(m.range(at: j), in: first)!]) }
            if let t = found["\(g(1)):\(g(2))|\(g(3))|\(g(4))"] {
                d.set(g(4), forKey: "qm_ping_last_route")
                d.set(t, forKey: "qm_ping_last_tokens")
            }
        }
        logLine("ping backfill matched \(changed) entries")
    }

    private func recordPing(kind: String, ok: Bool, tokens: Int? = nil) {
        let df = DateFormatter(); df.dateFormat = "M月d日 HH:mm"
        var entry = "\(df.string(from: Date())) · \(kind) · \(ok ? "成功" : "失败")"
        if let t = tokens { entry += " · \(t) tokens" }
        var arr = UserDefaults.standard.stringArray(forKey: "qm_ping_history") ?? []
        arr.insert(entry, at: 0)
        if arr.count > 5 { arr = Array(arr.prefix(5)) }
        UserDefaults.standard.set(arr, forKey: "qm_ping_history")
        renderPingHistory()
    }

    private func renderPingHistory() {
        let arr = UserDefaults.standard.stringArray(forKey: "qm_ping_history") ?? []
        pingHistory.stringValue = arr.isEmpty ? "" : L("发送记录（最近 5 次）\n") + arr.map(localizedHistoryEntry).joined(separator: "\n")
        pingHistory.isHidden = arr.isEmpty
    }

    private func createPingThread() {
        guard !pingSending else { return }
        pingTouched = true
        guard let bin = resolveCodexBinary() else {
            pingStatus.stringValue = L("找不到 codex 命令")
            logLine("ping create failed: codex binary not found")
            return
        }
        pingSending = true
        pingStatus.stringValue = L("正在新建专用对话…")
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let self = self else { return }
            let res = self.execPingOnce(bin: bin, args: ["exec", "--json", "--skip-git-repo-check", "你好"], cwd: home)
            var newId: String?
            if res.code == 0 {
                for line in res.out.split(separator: "\n") {
                    guard let d = line.data(using: .utf8),
                          let obj = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                          let tid = obj["thread_id"] as? String else { continue }
                    newId = tid; break
                }
            }
            let code = res.code, tail = res.tail
            DispatchQueue.main.async {
                self.pingSending = false
                if let tid = newId {
                    UserDefaults.standard.set(tid, forKey: "qm_ping_thread")
                    UserDefaults.standard.set("卡窗口专用", forKey: "qm_ping_thread_name")
                    self.pingStatus.stringValue = L("专用对话已建好（刚才已顺带发出第一句你好）")
                    logLine("ping thread created: \(tid)")
                    self.recordPing(kind: "新建专用对话", ok: true)
                    DispatchQueue.main.asyncAfter(deadline: .now() + 5) { [weak self] in self?.fetchCodex() }
                } else {
                    self.pingStatus.stringValue = L("新建失败（退出码 %d），详情看日志", res.code)
                    logLine("ping create failed code=\(code) tail=\(tail)")
                }
                self.updateCodexUI()
            }
        }
    }

    /// True while a known reset moment has passed but has not been processed yet.
    private func pingBoundaryPending(now: Date) -> Bool {
        let d = UserDefaults.standard
        if d.bool(forKey: "qm_ping_auto"), d.bool(forKey: "qm_ping_planned") {
            let startHour = d.object(forKey: "qm_ping_plan_start") as? Int ?? 9
            let planN = d.object(forKey: "qm_ping_plan_windows") as? Int ?? 2
            if let planStart = Calendar.current.date(bySettingHour: startHour, minute: 0, second: 0, of: now), now >= planStart {
                let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
                let counted = d.string(forKey: "qm_ping_plan_day") == df.string(from: now) ? d.integer(forKey: "qm_ping_plan_count") : 0
                if counted < planN, !codexSessionAnchored { return true }
            }
        }
        if d.bool(forKey: "qm_ping_auto") {
            let prev = d.double(forKey: "qm_ping_prev_reset")
            if prev > 0, now.timeIntervalSince1970 >= prev,
               d.double(forKey: "qm_ping_last_reset") < prev { return true }
        }
        if d.bool(forKey: "qm_ping_auto_weekly") {
            let prev = d.double(forKey: "qm_ping_prev_weekly_reset")
            if prev > 0, now.timeIntervalSince1970 >= prev,
               d.double(forKey: "qm_ping_last_weekly_reset") < prev { return true }
        }
        return false
    }

    /// Roll detection, run on every successful usage fetch. Compares against the
    /// reset time known BEFORE this window rolled (qm_ping_prev_reset): once that
    /// moment has passed and the fresh window is still <=5% used, it has not been
    /// anchored yet — ping now. The boundary is marked processed either way
    /// (pinged, skipped for low weekly quota, or already started by the user).
    /// Plan-mode bookkeeping: count each newly appeared active session
    /// window once, attributed to the day it started (reset − 5h). Runs
    /// in both modes so switching to plan mode mid-day starts sane.
    /// Whether the session window is genuinely anchored. The usage
    /// API reports a rolling reset_at (about now + 5h, different on
    /// every poll) when NO window is running; that phantom used to
    /// fool the plan counter (a "new window" on every fetch — 34 in
    /// a day) and the plan fire guard (reset forever in the future),
    /// so plan mode could never fire on an idle day (2026-11-09).
    /// A real window's reset is identical across polls — or the
    /// window already shows usage.
    private var codexSessionAnchored = false

    private func noteWindowStart(u: CodexUsage) {
        let d = UserDefaults.standard
        let now = Date()
        let rv = u.sessionReset?.timeIntervalSince1970 ?? 0
        let obs = d.double(forKey: "qm_ping_obs_reset")
        var anchored = false
        if let r = u.sessionReset, r > now {
            if (u.sessionUsed ?? 0) > 0 { anchored = true }
            else if obs > 0, abs(rv - obs) <= 2 { anchored = true }
        }
        codexSessionAnchored = anchored
        d.set(rv, forKey: "qm_ping_obs_reset")
        guard anchored, let r = u.sessionReset else { return }
        guard d.double(forKey: "qm_ping_plan_last_reset") != rv else { return }
        d.set(rv, forKey: "qm_ping_plan_last_reset")
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let startDay = df.string(from: r.addingTimeInterval(-5 * 3600))
        if d.string(forKey: "qm_ping_plan_day") == startDay {
            d.set(d.integer(forKey: "qm_ping_plan_count") + 1, forKey: "qm_ping_plan_count")
        } else {
            d.set(startDay, forKey: "qm_ping_plan_day")
            d.set(1, forKey: "qm_ping_plan_count")
        }
        logLine("ping plan: window counted day=\(startDay) n=\(d.integer(forKey: "qm_ping_plan_count"))")
    }

    /// Plan mode: before the day's start time nothing fires. From the
    /// start time on, whenever no session window is running and fewer
    /// windows have started today than the plan allows, one ping
    /// anchors the next window — the first lands on the start time,
    /// the rest chain back-to-back, then the day stops.
    private func checkPlannedPing(u: CodexUsage, now: Date) {
        let d = UserDefaults.standard
        guard !pingSending else { return }
        if let w = u.weeklyRemaining, w < 10 { return }
        let startHour = d.object(forKey: "qm_ping_plan_start") as? Int ?? 9
        let planN = d.object(forKey: "qm_ping_plan_windows") as? Int ?? 2
        guard let planStart = Calendar.current.date(bySettingHour: startHour, minute: 0, second: 0, of: now),
              now >= planStart else { return }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let counted = d.string(forKey: "qm_ping_plan_day") == df.string(from: now) ? d.integer(forKey: "qm_ping_plan_count") : 0
        guard counted < planN else { return }
        if codexSessionAnchored { return }
        guard (u.sessionUsed ?? 0) <= 5 else { return }
        // Backoff after any planned fire: on success the next fetch
        // sees the new window anyway, so this only throttles retries
        // after a failed fire.
        guard now.timeIntervalSince1970 - d.double(forKey: "qm_ping_plan_last_fire") >= 900 else { return }
        d.set(now.timeIntervalSince1970, forKey: "qm_ping_plan_last_fire")
        logLine("ping plan: fire window \(counted + 1) of \(planN)")
        runPing(auto: true)
    }

    private func detectRoll(u: CodexUsage) {
        let d = UserDefaults.standard
        let now = Date()
        var due5: Date?
        var dueW: Date?
        noteWindowStart(u: u)
        if d.bool(forKey: "qm_ping_auto"), d.bool(forKey: "qm_ping_planned") {
            checkPlannedPing(u: u, now: now)
        } else if d.bool(forKey: "qm_ping_auto") {
            let prev = d.double(forKey: "qm_ping_prev_reset")
            if prev > 0, now.timeIntervalSince1970 >= prev,
               d.double(forKey: "qm_ping_last_reset") < prev {
                if (u.sessionUsed ?? 0) <= 5 {
                    if let w = u.weeklyRemaining, w < 10 {
                        logLine("ping skipped: weekly remaining \(Int(w))%")
                    } else {
                        due5 = Date(timeIntervalSince1970: prev)
                    }
                }
                d.set(prev, forKey: "qm_ping_last_reset")
            }
        }
        if d.bool(forKey: "qm_ping_auto_weekly") {
            let prev = d.double(forKey: "qm_ping_prev_weekly_reset")
            if prev > 0, now.timeIntervalSince1970 >= prev,
               d.double(forKey: "qm_ping_last_weekly_reset") < prev {
                if (u.weeklyUsed ?? 0) <= 5 {
                    dueW = Date(timeIntervalSince1970: prev)
                }
                d.set(prev, forKey: "qm_ping_last_weekly_reset")
            }
        }
        if let r = u.sessionReset { d.set(r.timeIntervalSince1970, forKey: "qm_ping_prev_reset") }
        if let r = u.weeklyReset { d.set(r.timeIntervalSince1970, forKey: "qm_ping_prev_weekly_reset") }
        if (due5 != nil || dueW != nil) && !pingSending {
            runPing(auto: true, boundary: due5, weeklyBoundary: dueW)
        }
    }

    @objc private func setClaudePrimaryClicked(_ sender: NSButton) {
        let i = sender.tag
        guard claudeAccounts().indices.contains(i), i != claudePrimary else { return }
        claudePrimary = i
        logLine("Muse primary -> \(i + 1)")
        rebuildClaudeRows()
        updateClaudeUI()
    }

    @objc private func claudeAutoSwitchChanged() {
        let on = muAutoSwitch.state == .on
        UserDefaults.standard.set(on, forKey: "qm_claude_autoswitch")
        logLine("Muse autoswitch: \(on)")
        if on { updateClaudeUI() }
    }

    /// With auto-switch on: if the primary account is nearly empty and the
    /// other account is clearly healthier, promote the other one.
    private func maybeAutoSwitchClaude() {
        guard UserDefaults.standard.bool(forKey: "qm_claude_autoswitch") else { return }
        let p = claudePrimary
        guard claudeUsages.indices.contains(p), let pu = claudeUsages[p], pu.remaining < 15 else { return }
        var best: Int? = nil
        for i in claudeUsages.indices where i != p && hasCookie(i) {
            guard let u = claudeUsages[i], u.remaining > pu.remaining + 10 else { continue }
            if best == nil || u.remaining > (claudeUsages[best!] ?? pu).remaining { best = i }
        }
        guard let o = best, let ou = claudeUsages[o] else { return }
        claudePrimary = o
        logLine("Muse auto switch: primary -> \(o + 1) (was \(Int(pu.remaining.rounded()))%, other \(Int(ou.remaining.rounded()))%)")
        notify(id: "claude-autoswitch-\(Int(Date().timeIntervalSince1970))",
               title: L("Muse 主账号已自动切换"),
               body: L("%@ 成为主账号（原主账号仅剩 %d%%）", claudeName(o), Int(pu.remaining.rounded())))
        rebuildClaudeRows()
    }

    @objc private func pingAutoWeeklyChanged() {
        let on = pingAutoWeekly.state == .on
        UserDefaults.standard.set(on, forKey: "qm_ping_auto_weekly")
        logLine("ping auto weekly: \(on)")
    }

    @objc private func digestSwitchChanged() {
        let on = digestSwitch.state == .on
        UserDefaults.standard.set(on, forKey: "qm_digest_on")
        logLine("digest on: \(on)")
    }

    @objc private func digestHourChanged() {
        let h = digestHourPop.selectedTag()
        UserDefaults.standard.set(h, forKey: "qm_digest_hour")
        logLine("digest hour: \(h)")
    }

    /// Weekly burn-down forecast from persisted weekly-used samples (48h span).
    private func weeklyBurnInfo() -> (String, Bool) {
        guard let u = codexUsage, let rem = u.weeklyRemaining, let reset = u.weeklyReset else { return ("", false) }
        let raw = UserDefaults.standard.array(forKey: "qm_weekly_samples") as? [[Double]] ?? []
        let now = Date()
        let pts = raw.map { (Date(timeIntervalSince1970: $0[0]), $0[1]) }
            .filter { now.timeIntervalSince($0.0) <= 48 * 3600 }
        guard let first = pts.first, let last = pts.last else { return ("", false) }
        let spanH = last.0.timeIntervalSince(first.0) / 3600
        let delta = last.1 - first.1
        guard spanH >= 6, delta >= 2 else { return ("", false) }
        let rate = delta / spanH
        guard rate > 0 else { return ("", false) }
        let eta = now.addingTimeInterval(rem / rate * 3600)
        guard eta < reset else { return ("", false) }
        let df = DateFormatter(); df.locale = currentLocale; df.dateFormat = L("M月d日 HH:mm")
        return (L("周额度按近两天速度约 %@ 用完", df.string(from: eta)), eta.timeIntervalSince(now) < 24 * 3600)
    }

    private func checkDigest(now: Date) {
        guard UserDefaults.standard.bool(forKey: "qm_digest_on") else { return }
        let hour = UserDefaults.standard.object(forKey: "qm_digest_hour") as? Int ?? 22
        let cal = Calendar.current
        guard let target = cal.date(bySettingHour: hour, minute: 0, second: 0, of: now), now >= target else { return }
        let df = DateFormatter(); df.dateFormat = "yyyy-MM-dd"
        let today = df.string(from: now)
        guard UserDefaults.standard.string(forKey: "qm_digest_day") != today else { return }
        UserDefaults.standard.set(today, forKey: "qm_digest_day")
        fetchCodex(); fetchClaude(); computeStats()
        DispatchQueue.main.asyncAfter(deadline: .now() + 8) { [weak self] in
            guard let self = self else { return }
            var parts: [String] = []
            parts.append(L("Codex 今日 %@ tokens · %@", fmtTokens(self.todayStat.tokens), fmtMoney(self.todayStat.cost)))
            if let u = self.codexUsage {
                if let s = u.sessionRemaining { parts.append(L("5 小时剩 %d%%", Int(s.rounded()))) }
                if let w = u.weeklyRemaining { parts.append(L("周剩 %d%%", Int(w.rounded()))) }
            }
            for i in claudeAccounts().indices where self.hasCookie(i) {
                if let cu = self.claudeUsages[i] {
                    parts.append(L("Muse %@ 剩 %d%%", claudeName(i), Int(cu.remaining.rounded())))
                }
            }
            self.notify(id: "digest-\(today)", title: L("额度环每日小结"), body: parts.joined(separator: L("；")))
            logLine("digest sent: \(parts.joined(separator: " | "))")
        }
    }

    private func computeStats() {
        if statsFetching { return }
        statsFetching = true
        lastStatsFetch = Date()
        stats.compute { [weak self] today, week in
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.statsFetching = false
                self.todayStat = today; self.weekStat = week
                self.statsUpdated = Date()
                logLine("stats today=\(today.tokens) week=\(week.tokens)")
                self.updateCodexUI()
            }
        }
    }

    private func resetSub(_ reset: Date?) -> String {
        guard let r = reset else { return "" }
        return L("%@ 重置", fmtReset(r))
    }

    private func creditsText() -> String {
        guard let credits = codexCredits else { return "" }
        let avail = credits.filter { $0.status.lowercased() == "available" }
        let others = credits.count - avail.count
        if avail.isEmpty { return credits.isEmpty ? "" : L("重置券：暂无可用") }
        var s = L("重置券：%d 张可用", avail.count)
        let exps = avail.compactMap { $0.expiresAt }.sorted()
        if let e = exps.first {
            s += L(" · 最近 %@ 到期", fmtDay(e))
        }
        if others > 0 { s += L(" · 另 %d 张已用/过期", others) }
        return s
    }

    private func updateCodexUI() {
        guard let b = codexItem.button else { return }
        var tip: [String] = []
        if let u = codexUsage {
            var dispRemaining: Double? = nil
            var dispReset: Date? = nil
            if codexHovering, let w = u.weeklyRemaining {
                dispRemaining = w; dispReset = u.weeklyReset
            } else if let s = u.sessionRemaining {
                dispRemaining = s; dispReset = u.sessionReset
            } else {
                dispRemaining = u.weeklyRemaining; dispReset = u.weeklyReset
            }
            b.image = ringIconImage(remaining: dispRemaining, icon: codexAppIcon)
            func cxT(_ rem: Double?, _ reset: Date?, session: Bool) -> String {
                guard let rem else { return "--" }
                var t = "\(Int(rem.rounded()))%"
                // The session countdown is only real while a window
                // is anchored; unanchored, the API's rolling reset
                // would show a phantom "4h59m" all day long.
                if showCountdown, let reset, !session || codexSessionAnchored {
                    t += " " + compactCountdown(reset.timeIntervalSinceNow)
                }
                return t
            }
            let dispIsWeekly = (codexHovering && u.weeklyRemaining != nil) || (u.sessionRemaining == nil && u.weeklyRemaining != nil)
            b.title = cxT(dispRemaining, dispReset, session: !dispIsWeekly)
            fitItemLength(codexItem, candidates: [cxT(u.sessionRemaining, u.sessionReset, session: true), cxT(u.weeklyRemaining, u.weeklyReset, session: false)])
            evaluateBarRung()
            cxSessionRow.setData(title: L("会话（5 小时）"), remaining: u.sessionRemaining, sub: codexSessionAnchored ? resetSub(u.sessionReset) : L("未开始"))
            let (bt, urgent) = burnInfo()
            cxBurn.stringValue = bt
            cxBurn.textColor = urgent ? .systemOrange : .secondaryLabelColor
            if !bt.isEmpty { tip.append(L("会话：%@", bt)) }
            cxWeeklyRow.setData(title: L("每周"), remaining: u.weeklyRemaining, sub: resetSub(u.weeklyReset))
            let (wt, wurgent) = weeklyBurnInfo()
            cxWeekBurn.stringValue = wt
            cxWeekBurn.textColor = wurgent ? .systemOrange : .secondaryLabelColor
            if !wt.isEmpty { tip.append(L("每周：%@", wt)) }
            if let s = u.sessionRemaining { tip.append(L("会话（5h）剩余 %d%%", Int(s.rounded())) + (u.sessionReset.map { L(" · %@ 重置", fmtReset($0)) } ?? "")) }
            if let w = u.weeklyRemaining { tip.append(L("每周剩余 %d%%", Int(w.rounded())) + (u.weeklyReset.map { L(" · %@ 重置", fmtReset($0)) } ?? "")) }
        } else {
            b.image = ringIconImage(remaining: nil, icon: codexAppIcon)
            b.title = codexStatus.hasPrefix(L("登录已过期")) ? L("过期") : "--"
            fitItemLength(codexItem, candidates: [b.title])
            cxSessionRow.setData(title: L("会话（5 小时）"), remaining: nil, sub: codexStatus)
            cxBurn.stringValue = ""
            cxWeeklyRow.setData(title: L("每周"), remaining: nil, sub: "")
            cxWeekBurn.stringValue = ""
            tip.append(codexStatus)
        }
        let ct = creditsText()
        cxCredits.stringValue = ct
        if !ct.isEmpty { tip.append(ct) }
        if statsUpdated != nil {
            cxToday.stringValue = L("今日　%@ tokens · %@", fmtTokens(todayStat.tokens), fmtMoney(todayStat.cost))
            cxWeek.stringValue = L("近 7 天　%@ tokens · %@", fmtTokens(weekStat.tokens), fmtMoney(weekStat.cost))
            tip.append(cxToday.stringValue)
            tip.append(cxWeek.stringValue)
        } else {
            cxToday.stringValue = L("今日　统计中…")
            cxWeek.stringValue = ""
        }
        let df = DateFormatter(); df.dateFormat = "HH:mm"
        cxUpdated.stringValue = L("上次更新 %@", df.string(from: lastCodexFetch))
        let pname = UserDefaults.standard.string(forKey: "qm_ping_thread_name") ?? ""
        pingTarget.stringValue = pname.isEmpty ? L("目标对话：未选择") : L("目标对话：%@", pname)
        pingAuto.state = UserDefaults.standard.bool(forKey: "qm_ping_auto") ? .on : .off
        pingAutoWeekly.state = UserDefaults.standard.bool(forKey: "qm_ping_auto_weekly") ? .on : .off
        pingModeSeg.selectedSegment = UserDefaults.standard.bool(forKey: "qm_ping_planned") ? 1 : 0
        pingPlanHourPop.selectItem(withTag: UserDefaults.standard.object(forKey: "qm_ping_plan_start") as? Int ?? 9)
        pingPlanWinPop.selectItem(withTag: UserDefaults.standard.object(forKey: "qm_ping_plan_windows") as? Int ?? 2)
        applyPlanUI()
        digestSwitch.state = UserDefaults.standard.bool(forKey: "qm_digest_on") ? .on : .off
        renderPingHistory()
        cxBurn.isHidden = cxBurn.stringValue.isEmpty
        cxWeekBurn.isHidden = cxWeekBurn.stringValue.isEmpty
        if !pingTouched {
            let last = UserDefaults.standard.double(forKey: "qm_ping_last_sent")
            if last > 0 {
                let df2 = DateFormatter(); df2.locale = currentLocale; df2.dateFormat = L("M月d日 HH:mm")
                let when = df2.string(from: Date(timeIntervalSince1970: last))
                let how = UserDefaults.standard.bool(forKey: "qm_ping_last_auto") ? L("自动") : L("手动")
                var restored = L("上次发送：%1$@ · %2$@", when, how)
                if let route = UserDefaults.standard.string(forKey: "qm_ping_last_route") { restored += " · " + L(route) }
                let lastTokens = UserDefaults.standard.integer(forKey: "qm_ping_last_tokens")
                if lastTokens > 0 { restored += " · \(lastTokens) tokens" }
                pingStatus.stringValue = restored
            }
        }
        b.toolTip = (["Codex"] + tip.filter { !$0.isEmpty }).joined(separator: "\n")
        syncPanelSize(codexPopover)
    }

    private func claudeExtraText(_ u: ClaudeUsage) -> String {
        var parts: [String] = []
        var renderedPool = false
        if let left = u.topupLeftTokens, let used = u.topupUsedPct {
            parts.append(L("额外池已用 %d%%（剩余 %@）", Int(used.rounded()), fmtPoolPrecise(left)))
            renderedPool = true
        } else if let x = u.topupText {
            let core = x.split(separator: "：", maxSplits: 1).last.map(String.init) ?? x
            parts.append(L("额外池 ") + core)
        }
        if !renderedPool, let used = u.topupUsedPct, used >= 0.5 { parts.append(L("已用 %d%%", Int(used.rounded()))) }
        if let e = u.topupExpiry { parts.append(L("%@ 到期", fmtDay(e))) }
        return parts.joined(separator: " · ")
    }

    private func fillClaudeRow(_ row: BarRow, extra: NSTextField, index i: Int, isPrimary: Bool, tip: inout [String]) {
        let label = claudeName(i) + (isPrimary ? L("（主账号）") : "") + " · " + (claudeSurface(i) == "app" ? L("应用") : L("网页"))
        let dot: NSColor? = claudeAccounts().indices.filter { hasCookie($0) }.count >= 2 ? claudeDotColor(i) : nil
        if let u = claudeUsages[i] {
            var sub = resetSub(u.resetsAt)
            if let left = u.tokensLeftText { sub += " · \(left)" }
            row.setData(title: label, remaining: u.remaining, sub: sub, dot: dot)
            extra.stringValue = claudeExtraText(u)
            tip.append(L("%@ 每周剩余 %d%%", label, Int(u.remaining.rounded())) + (u.resetsAt.map { L(" · %@ 重置", fmtReset($0)) } ?? ""))
            if !extra.stringValue.isEmpty { tip.append("\(label) \(extra.stringValue)") }
        } else if hasCookie(i) {
            row.setData(title: label, remaining: nil, sub: claudeStatuses[i], dot: dot)
            extra.stringValue = ""
            tip.append(L("%@：%@", label, claudeStatuses[i]))
        } else {
            let noneConfigured = claudeAccounts().indices.allSatisfy { !hasCookie($0) }
            row.setData(title: label, remaining: nil, sub: (i == claudePrimary && noneConfigured) ? claudeStatuses[i] : L("未设置：在「设置 Cookie…」里配置"), dot: dot)
            extra.stringValue = ""
        }
    }

    /// Account identity for the menu bar: a badge on the ring icon
    /// instead of a name prefix in the title (shown whenever two or
    /// more accounts are configured). Colours come from
    /// kClaudePalette by roster position; the panel rows carry the
    /// same colours as dots so the mapping is learnable.
    private func claudeBadge(_ i: Int) -> (ch: String, color: NSColor)? {
        guard claudeAccounts().indices.filter({ hasCookie($0) }).count >= 2 else { return nil }
        let ch = claudeCustomName(i).flatMap { $0.first.map(String.init) } ?? "\(i + 1)"
        return (ch, kClaudePalette[i % kClaudePalette.count])
    }

    private func claudeDotColor(_ i: Int) -> NSColor { kClaudePalette[i % kClaudePalette.count] }

    /// The menu-bar title account i would show right now (pool
    /// takeover included), in the current rung's format.
    private func claudeBarTitle(_ i: Int) -> String? {
        let autoSwitchOn = UserDefaults.standard.bool(forKey: "qm_claude_autoswitch")
        guard let u = claudeUsages[i] else { return nil }
        if u.remaining <= 0, !autoSwitchOn, u.topupUsedPct != nil, let poolLeft = u.topupLeftTokens {
            return L("池") + fmtPoolTokens(poolLeft).replacingOccurrences(of: " ", with: "")
        }
        var t = "\(Int(u.remaining.rounded()))%"
        if showCountdown, let r = u.resetsAt { t += " " + compactCountdown(r.timeIntervalSinceNow) }
        return t
    }

    private func updateClaudeUI() {
        guard let b = claudeItem.button else { return }
        var tip: [String] = []
        maybeAutoSwitchClaude()
        let primary = claudePrimary
        // Hovering the ring previews the first other configured
        // account (with two accounts this is exactly the old
        // "other"); the ring itself always returns to the primary.
        let other = claudeAccounts().indices.first { $0 != primary && hasCookie($0) } ?? primary
        let disp = (claudeHovering && other != primary) ? other : primary
        let autoSwitchOn = UserDefaults.standard.bool(forKey: "qm_claude_autoswitch")
        if let u = claudeUsages[disp], u.remaining <= 0, !autoSwitchOn,
           let poolUsed = u.topupUsedPct, let poolLeft = u.topupLeftTokens {
            b.image = ringIconImage(remaining: 100 - poolUsed, icon: claudeAppIcon, badge: claudeBadge(disp))
            b.title = L("池") + fmtPoolTokens(poolLeft).replacingOccurrences(of: " ", with: "")
            tip.append(L("周额度已用完，菜单栏显示额外池"))
        } else if let u = claudeUsages[disp] {
            b.image = ringIconImage(remaining: u.remaining, icon: claudeAppIcon, badge: claudeBadge(disp))
            var t = "\(Int(u.remaining.rounded()))%"
            if let r = u.resetsAt, showCountdown { t += " " + compactCountdown(r.timeIntervalSinceNow) }
            b.title = t
        } else {
            b.image = ringIconImage(remaining: nil, icon: claudeAppIcon, badge: claudeBadge(disp))
            let s = claudeStatuses[disp]
            b.title = s.hasPrefix(L("未设置")) ? L("未设置") : (s.hasPrefix(L("登录已过期")) ? L("过期") : "--")
        }
        for rv in muRowViews {
            fillClaudeRow(rv.row, extra: rv.extra, index: rv.account, isPrimary: rv.account == primary, tip: &tip)
            rv.openBtn.title = claudeSurface(rv.account) == "app" ? L("打开应用") : L("打开网页")
            if rv.account != primary {
                rv.primaryBtn.isHidden = !hasCookie(rv.account)
                if hasCookie(rv.account) { rv.primaryBtn.title = L("把「%@」设为主账号", claudeName(rv.account)) }
            }
        }
        if claudeLinksDirty {
            claudeLinksDirty = false
            rebuildClaudeLinkBoxes()
        }
        muAutoSwitch.state = UserDefaults.standard.bool(forKey: "qm_claude_autoswitch") ? .on : .off
        let latest = lastClaudeFetch.max() ?? Date.distantPast
        if latest == Date.distantPast {
            muUpdated.stringValue = ""
        } else {
            let df = DateFormatter(); df.dateFormat = "HH:mm"
            muUpdated.stringValue = L("上次更新 %@", df.string(from: latest))
        }
        var cands: [String] = [b.title]
        for i in claudeAccounts().indices where hasCookie(i) {
            if let t = claudeBarTitle(i) { cands.append(t) }
        }
        fitItemLength(claudeItem, candidates: cands)
        evaluateBarRung()
        b.toolTip = (["Muse (muse.ai)"] + tip.filter { !$0.isEmpty }).joined(separator: "\n")
        syncPanelSize(claudePopover)
    }

}

let delegate = AppDelegate()
let app = NSApplication.shared
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
