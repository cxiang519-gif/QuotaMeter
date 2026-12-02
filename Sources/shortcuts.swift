import AppKit

// QuotaMeter conversation shortcuts (user-picked, any number).
// The Codex panel's L("快捷对话") pull-down lists the conversations the
// user saved (it used to be its own menu-bar item; the user asked to
// fold it into the panel to save menu-bar space). Choosing one opens
// its link through NSWorkspace, which launches the handling app:
// a codex:// deep link therefore wakes the ChatGPT app and jumps
// straight to that conversation; an https://chatgpt.com link is first
// handed to the ChatGPT app and falls back to the default browser
// if the app rejects it. Muse conversations deliberately do NOT
// live here (user call 2026-11-10: the two families must not mix
// or affect each other) — they have their own per-account lists in
// the Muse panel, stored and edited separately.
// Links are stored as JSON in UserDefaults under "qm_links".
// Add links in the editor: in the ChatGPT/Codex app, use a chat's
// "copy deep link" if available, or paste the chatgpt.com URL.

struct ShortcutLink: Codable {
    var name: String
    var url: String
}

final class ShortcutsController {
    private static var editorWC: ShortcutEditorController?

    static var storedLinks: [ShortcutLink] {
        get {
            guard let data = UserDefaults.standard.data(forKey: "qm_links"),
                  let list = try? JSONDecoder().decode([ShortcutLink].self, from: data) else { return [] }
            return list
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                UserDefaults.standard.set(data, forKey: "qm_links")
            }
            logLine("shortcuts saved n=\(newValue.count)")
        }
    }

    static func openLink(_ link: ShortcutLink) {
        let raw = link.url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: raw) else { return }
        // chatgpt.com links: try the ChatGPT app first, browser as fallback.
        if let host = url.host, host == "chatgpt.com" || host.hasSuffix(".chatgpt.com") {
            let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.chatgpt")
                ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex")
            if let appURL = appURL {
                deliver(url, to: appURL)
                return
            }
        }
        // App deep links (codex:// …) get the same cold-start treatment.
        // Plain web links open in the browser, which lands on the page
        // correctly even from a cold launch, so they skip this.
        if let scheme = url.scheme, scheme != "http" && scheme != "https",
           let appURL = NSWorkspace.shared.urlForApplication(toOpen: url) {
            deliver(url, to: appURL)
            return
        }
        NSWorkspace.shared.open(url)
    }

    /// Deliver a link to its app. A cold launch swallows the
    /// navigation — the app comes up on its home view and the link is
    /// lost, which is why a second click used to be needed. When the
    /// app was not running, deliver the link once more after it has
    /// had a few seconds to come up. onError replaces the default
    /// browser fallback (Muse links fall back to the account's web
    /// window instead) and fires at most once.
    static func deliver(_ url: URL, to appURL: URL, onError: (() -> Void)? = nil) {
        let bid = Bundle(url: appURL)?.bundleIdentifier
        let wasRunning = bid.map { !NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty } ?? true
        var fellBack = false
        func openOnce() {
            let cfg = NSWorkspace.OpenConfiguration()
            cfg.activates = true
            NSWorkspace.shared.open([url], withApplicationAt: appURL, configuration: cfg) { _, error in
                guard error != nil else { return }
                if let onError = onError {
                    if !fellBack { fellBack = true; onError() }
                } else {
                    NSWorkspace.shared.open(url)
                }
            }
        }
        openOnce()
        guard !wasRunning, let bid = bid else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) {
            if NSRunningApplication.runningApplications(withBundleIdentifier: bid).isEmpty {
                // Still coming up (large app, cold disk): one last
                // delivery a few seconds later, which lands either way.
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { openOnce() }
            } else {
                openOnce()
            }
        }
    }

    static func openEditor() {
        let wc = ShortcutEditorController()
        editorWC = wc
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        wc.window?.makeKeyAndOrderFront(nil)
    }
}

// MARK: - Shortcut editor window

final class ShortcutEditorController: NSWindowController {
    private var draft: [ShortcutLink] = []
    private var nameFields: [NSTextField] = []
    private var urlFields: [NSTextField] = []
    private let stack = NSStackView()

    convenience init() {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 580, height: 440),
                              styleMask: [.titled, .closable], backing: .buffered, defer: false)
        window.title = L("管理快捷对话")
        window.center()
        self.init(window: window)
        draft = ShortcutsController.storedLinks
        let hint = NSTextField(wrappingLabelWithString: L("自己挑要放进来的对话，可加多条。链接来源：Codex 本地对话在应用里对着对话用「复制深链」（codex:// 开头，点开自动唤醒应用直达）；ChatGPT 对话粘 chatgpt.com 的链接（打开时优先交给 ChatGPT 应用，接不住才回浏览器）。"))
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
            urlF.placeholderString = L("粘贴对话链接（codex://… 或 https://chatgpt.com/…）")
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
        draft.append(ShortcutLink(name: "", url: ""))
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
        let cleaned = draft.filter { !$0.url.isEmpty }.map { link -> ShortcutLink in
            var l = link
            if l.name.isEmpty { l.name = L("对话") }
            return l
        }
        ShortcutsController.storedLinks = cleaned
        window?.close()
    }

    @objc private func cancelClicked() { window?.close() }
}
