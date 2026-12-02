// QuotaMeter iOS — the account web window: a fully usable Muse
// session on the account's own data store, not just a login form.
// Open it to log in, and afterwards to chat with that account.
//
// v0.8.0, app-like shell: the page fills the whole screen (no
// title bar, no bottom toolbar — back/forward are the edge-swipe
// gestures, and one floating close button is the only chrome).
// Web views are POOLED per account and kept loaded, so reopening
// a window is instant instead of a cold page load every time.
// UA follows the page (v0.7.2): iPhone UA everywhere for the
// native phone layout, desktop UA only on auth.muse.ai, whose
// mobile layout buries the login form under a hero video. Auth
// popups run on the same configuration (dev46); downloads are
// saved into Documents/Downloads and announced (dev72's lesson:
// silent downloads look broken). Cookies are harvested whenever
// a page finishes so the quota fetch always has a fresh mirror.
import SwiftUI
import WebKit

struct WebWindowView: View {
    let account: Account
    var onHarvest: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var toast: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            WebWindowContainer(account: account, onHarvest: onHarvest)
                .ignoresSafeArea()
                .onDisappear { WebViewPool.shared.pauseMedia(for: account.id) }
            Button { dismiss() } label: {
                Text("关闭")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.55), in: Capsule())
            }
            .padding(.top, 10)
            .padding(.trailing, 14)
            VStack {
                Spacer()
                if let first = downloads.active.first {
                    HStack(spacing: 8) {
                        ProgressView(value: first.fraction)
                            .frame(width: 90)
                        Text(first.name).lineLimit(1).font(.caption)
                        Text("\(Int(first.fraction * 100))%").font(.caption.monospacedDigit())
                        if downloads.active.count > 1 {
                            Text("共 \(downloads.active.count) 个").font(.caption)
                        }
                        Button { DownloadCoordinator.shared.cancel(id: first.id) } label: {
                            Image(systemName: "xmark.circle.fill")
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 26)
                } else if let toast {
                    Text("已下载：\(toast)")
                        .font(.caption)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                        .background(.ultraThinMaterial, in: Capsule())
                        .padding(.bottom, 26)
                }
            }
            .frame(maxWidth: .infinity)
        }
        .onChange(of: downloads.finishedTick) { _, _ in
            toast = downloads.lastFinishedName
            Task {
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                toast = nil
            }
        }
    }
}

/// Keeps each account's web view (and its loaded page) alive
/// between openings. Cap 2, least-recently-opened evicted — a
/// loaded muse.ai page is heavy, and two is what reopening
/// patterns actually revisit.
final class WebViewPool {
    static let shared = WebViewPool()
    private var views: [String: WKWebView] = [:]
    private var order: [String] = []

    func view(for account: Account) -> WKWebView {
        if let v = views[account.id] {
            touch(account.id)
            return v
        }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.storeID)
        cfg.allowsPictureInPictureMediaPlayback = false
        DownloadCoordinator.shared.install(on: cfg)
        let v = WKWebView(frame: .zero, configuration: cfg)
        DownloadCoordinator.shared.noteWebView(v, accountID: account.id)
        v.customUserAgent = kSafariUA
        v.allowsBackForwardNavigationGestures = true
        views[account.id] = v
        touch(account.id)
        evictIfNeeded()
        v.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        return v
    }

    /// Create (and start loading) an account's view before it is
    /// first opened, so even the first open feels warm.
    func prewarm(account: Account) {
        _ = view(for: account)
    }

    /// Pause any playing media in an account's (possibly
    /// detached) web view — called when its window closes, so
    /// nothing keeps playing invisibly in the background.
    func pauseMedia(for id: String) {
        views[id]?.evaluateJavaScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})")
    }

    private func touch(_ id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }

    private func evictIfNeeded() {
        while order.count > 2 {
            let victim = order.removeFirst()
            views[victim]?.stopLoading()
            views[victim] = nil
        }
    }
}

private struct WebWindowContainer: UIViewControllerRepresentable {
    let account: Account
    var onHarvest: (String) -> Void

    func makeUIViewController(context: Context) -> WebWindowVC {
        let vc = WebWindowVC()
        vc.account = account
        vc.onHarvest = onHarvest
        return vc
    }
    func updateUIViewController(_ vc: WebWindowVC, context: Context) {}
}

final class WebWindowVC: UIViewController, WKNavigationDelegate, WKUIDelegate {
    var account: Account!
    var onHarvest: ((String) -> Void)?
    private var webView: WKWebView!
    private var wvBottom: NSLayoutConstraint!

    private var storeID: UUID { account.storeID }
    private var accountID: String { account.id }

    override func viewDidLoad() {
        super.viewDidLoad()
        let wv = WebViewPool.shared.view(for: account)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        webView = wv
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        wvBottom = wv.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.topAnchor),
            wvBottom,
            wv.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            wv.trailingAnchor.constraint(equalTo: view.trailingAnchor),
        ])
        // Follow the keyboard like Safari does: shrink the web
        // view to the visible area above the keyboard instead of
        // leaving it full-height behind it. Without this the
        // page's own keyboard handling and the fixed viewport
        // fight, and the composer floats over a void.
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
                       name: UIResponder.keyboardWillChangeFrameNotification, object: nil)
        nc.addObserver(self, selector: #selector(keyboardFrameChanged(_:)),
                       name: UIResponder.keyboardWillHideNotification, object: nil)
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func keyboardFrameChanged(_ note: Notification) {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect,
              let window = view.window else { return }
        let inWindow = window.convert(end, from: nil)
        let inView = view.convert(inWindow, from: window)
        let overlap = max(0, view.bounds.maxY - inView.minY)
        let dur = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        wvBottom.constant = -overlap
        UIView.animate(withDuration: dur) { self.view.layoutIfNeeded() }
    }

    // MARK: popups (auth) — child web view on the same configuration

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // The popup must run on the ACCOUNT's store, not whatever
        // WebKit hands us, or the login lands in the wrong place
        // and never persists — force ours and log what was found.
        let mine = WKWebsiteDataStore(forIdentifier: storeID)
        let sameStore = configuration.websiteDataStore === mine
        QMLog.add("popup \(accountID) storeSame=\(sameStore)")
        QMLog.flush()
        if !sameStore { configuration.websiteDataStore = mine }
        configuration.allowsPictureInPictureMediaPlayback = false
        DownloadCoordinator.shared.install(on: configuration)
        let popup = WKWebView(frame: view.bounds, configuration: configuration)
        DownloadCoordinator.shared.noteWebView(popup, accountID: accountID)
        popup.customUserAgent = desiredUA(for: navigationAction.request.url)
        popup.navigationDelegate = self
        popup.uiDelegate = self
        popup.allowsBackForwardNavigationGestures = true
        let host = UIViewController()
        popup.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        host.view.addSubview(popup)
        host.title = "授权登录"
        let nav = UINavigationController(rootViewController: host)
        host.navigationItem.rightBarButtonItem = UIBarButtonItem(
            barButtonSystemItem: .done, target: self, action: #selector(dismissPopup))
        present(nav, animated: true)
        if let url = navigationAction.request.url { popup.load(URLRequest(url: url)) }
        return popup
    }

    @objc private func dismissPopup() { dismiss(animated: true) }

    // MARK: per-page UA (v0.7.2) — phone layout everywhere,
    // desktop layout only where the phone one breaks (auth).

    private func desiredUA(for url: URL?) -> String {
        if let host = url?.host, host == "auth.muse.ai" || host.hasSuffix(".auth.muse.ai") {
            return kDesktopSafariUA
        }
        return kSafariUA
    }

    /// If the web view's UA does not fit the page it is heading
    /// to, switch it and restart the load with the right one.
    /// Returns true when the caller must cancel its navigation.
    private var uaSwitchTimes: [Date] = []

    private func enforceUA(_ webView: WKWebView, for url: URL?) -> Bool {
        let want = desiredUA(for: url)
        guard webView.customUserAgent != want else { return false }
        // Circuit breaker: repeated UA flips mean a redirect
        // chain is bouncing between hosts; each flip is a full
        // reload and reads as a hang. Stop flipping and let the
        // current load finish with whichever UA it has.
        let now = Date()
        uaSwitchTimes = uaSwitchTimes.filter { now.timeIntervalSince($0) < 3 }
        if uaSwitchTimes.count >= 3 {
            QMLog.add("uaGuard stop \(accountID)")
            return false
        }
        uaSwitchTimes.append(now)
        webView.customUserAgent = want
        QMLog.add("uaSwitch \(accountID) host=\(url?.host ?? "-") desktop=\(want == kDesktopSafariUA)")
        QMLog.flush()
        if let url = url { webView.load(URLRequest(url: url)) }
        return true
    }

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        _ = enforceUA(webView, for: webView.url)
    }

    // MARK: downloads — policy here; the DownloadCoordinator owns the rest

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // blob:/data: downloads never become real navigations —
        // the injected bridge script intercepts them in the page
        // and streams the file to the download coordinator.
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme == "blob" || scheme == "data" {
            decisionHandler(.cancel)
            return
        }
        // Downloads skip UA enforcement entirely: cancelling a
        // download navigation to "fix" the UA would reload the
        // file URL as a page instead of downloading it.
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        if enforceUA(webView, for: navigationAction.request.url) {
            decisionHandler(.cancel)
            return
        }
        decisionHandler(.allow)
    }

    /// MIME types that should download even though the web view
    /// could display them — a PDF is the classic case: the old
    /// "canShowMIMEType → allow" rule meant PDFs never entered
    /// the download path at all and attachment links just failed
    /// to open. (Video/audio stay displayable: he watches in the
    /// page, and the page's own download buttons come through
    /// the navigation-action path above.)
    private static let downloadMIMEs: Set<String> = [
        "application/pdf", "application/zip", "application/x-rar-compressed",
        "application/x-7z-compressed", "text/csv",
        "application/msword", "application/vnd.ms-excel", "application/vnd.ms-powerpoint",
        "application/vnd.openxmlformats-officedocument.wordprocessingml.document",
        "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet",
        "application/vnd.openxmlformats-officedocument.presentationml.presentation",
    ]

    func webView(_ webView: WKWebView, decidePolicyFor navigationResponse: WKNavigationResponse,
                 decisionHandler: @escaping (WKNavigationResponsePolicy) -> Void) {
        let http = navigationResponse.response as? HTTPURLResponse
        let disposition = http?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        let mime = navigationResponse.response.mimeType?.lowercased() ?? ""
        if disposition.contains("attachment") || Self.downloadMIMEs.contains(mime) {
            decisionHandler(.download)
        } else if navigationResponse.canShowMIMEType {
            decisionHandler(.allow)
        } else {
            decisionHandler(.download)
        }
    }

    func webView(_ webView: WKWebView, navigationAction: WKNavigationAction, didBecome download: WKDownload) {
        DownloadCoordinator.shared.attach(download, accountID: accountID)
    }

    func webView(_ webView: WKWebView, navigationResponse: WKNavigationResponse, didBecome download: WKDownload) {
        DownloadCoordinator.shared.attach(download, accountID: accountID)
    }

    // MARK: harvest

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        // Harvest on ANY finished navigation in this window (main
        // view or auth popup) and log the cookie NAMES found, so a
        // single real login shows exactly where the session lands.
        Task { @MainActor in
            let hit = await ClaudeClient.harvestCookieDetailed(storeID: self.storeID)
            QMLog.add("window \(self.accountID) main=\(webView === self.webView) names=\(hit.names)")
            QMLog.flush()
            if !hit.cookie.isEmpty { self.onHarvest?(hit.cookie) }
        }
        // Discovery probe for message notifications (v0.9.0,
        // widened v0.9.1 per 温水 "通知接口你自己看"): record
        // EVERY /api/ path the page itself calls (paths only,
        // no query strings), sampled three times after load so
        // endpoints the page hits while the user browses the
        // conversation list are captured without him having to
        // perform any special steps.
        if webView === self.webView {
            for (delayNs, tag) in [(2_500_000_000 as UInt64, "t1"),
                                   (9_000_000_000 as UInt64, "t2"),
                                   (22_000_000_000 as UInt64, "t3")] {
                Task { @MainActor in
                    try? await Task.sleep(nanoseconds: delayNs)
                    let js = """
                    (function(){
                      try {
                        var urls = performance.getEntriesByType('resource').map(function(e){ return e.name.split('?')[0]; });
                        var hits = urls.filter(function(u){ return u.indexOf('/api/') >= 0; });
                        return Array.from(new Set(hits)).slice(0, 150).join('\\n');
                      } catch(e) { return ''; }
                    })()
                    """
                    let result = try? await webView.evaluateJavaScript(js)
                    if let out = result as? String, !out.isEmpty {
                        QMLog.add("apiProbe \(self.accountID) \(tag)\n\(out)")
                        QMLog.flush()
                    }
                }
            }
        }
    }
}
