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
import SafariServices

struct WebWindowView: View {
    let account: Account
    var isActive: Bool = true
    var onHarvest: (String) -> Void
    /// v0.10.3: the window is no longer a sheet. ContentView
    /// keeps opened windows MOUNTED (opacity-toggled overlay),
    /// so closing only hides this view — the WKWebView stays in
    /// the window hierarchy, its page/JS/streaming connection
    /// keeps running while the app is in the foreground, and
    /// reopening shows the same conversation instantly. The old
    /// sheet teardown detached the web view (WebKit then
    /// suspends the page) and the close handler additionally
    /// sent Escape into the page, either of which paused an
    /// in-flight reply. onClose is ContentView's hide action.
    var onClose: () -> Void = {}
    @ObservedObject private var downloads = DownloadManager.shared
    @State private var toast: String?

    var body: some View {
        ZStack(alignment: .topTrailing) {
            // v0.10.4: only the bottom edge ignores the safe
            // area. v0.10.3's full ignoresSafeArea (fine in the
            // old sheet, which had its own top inset) put the
            // page header under the status bar in the new
            // full-screen overlay — visible but untappable.
            Color(uiColor: .systemBackground).ignoresSafeArea()
            WebWindowContainer(account: account, isActive: isActive, onHarvest: onHarvest)
                .ignoresSafeArea(.container, edges: .bottom)
            Button { onClose() } label: {
                Text("关闭")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(Color.black.opacity(0.55), in: Capsule())
            }
            // Below the page's own header row (~48 pt), which
            // sits at the safe-area top since v0.10.4.
            .padding(.top, 54)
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
/// between openings. v0.10.3 cap 3 mounted windows (a loaded
/// muse.ai page is heavy — order of 100-300 MB of WebContent
/// memory each, so the cap is the memory bound): opening a 4th
/// distinct account evicts the least-recently-opened one
/// (ContentView unmounts it and calls evict), and a system
/// memory warning drops every non-active window. Evicted
/// accounts simply cold-load on next open; login persists in
/// the per-account data store either way. iOS still suspends
/// the whole app (web views included) shortly after it goes
/// to the background — no in-app trick can keep a conversation
/// streaming from the background; the keep-alive here covers
/// closing the window while staying inside the app.
final class WebViewPool {
    static let shared = WebViewPool()
    static let cap = 3
    private var views: [String: WKWebView] = [:]
    private var order: [String] = []

    func view(for account: Account) -> WKWebView {
        if let v = views[account.id] {
            touch(account.id)
            return v
        }
        let cfg = WKWebViewConfiguration()
        cfg.websiteDataStore = WKWebsiteDataStore(forIdentifier: account.storeID)
        Self.configure(cfg)
        DownloadCoordinator.shared.install(on: cfg)
        OverlaySentry.install(on: cfg)
        let v = WKWebView(frame: .zero, configuration: cfg)
        DownloadCoordinator.shared.noteWebView(v, accountID: account.id)
        v.customUserAgent = kSafariUA
        Self.style(v)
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

    /// v0.11.0 mature-shell configuration, one place for the
    /// pooled view and auth popups so they can never drift.
    /// Media: inline playback ON (WKWebView defaults it OFF on
    /// iPhone, forcing every video into the black native
    /// player); audio needs a gesture (Safari's rule), muted
    /// video autoplays inline; PiP/AirPlay on for real video.
    /// Page: mobile content mode, JS windows allowed (auth
    /// popups), fraudulent-site warning on, known hosts
    /// upgraded to HTTPS, no data-detector link hijacking,
    /// incremental rendering on (first paint sooner).
    static func configure(_ cfg: WKWebViewConfiguration) {
        cfg.allowsInlineMediaPlayback = true
        cfg.mediaTypesRequiringUserActionForPlayback = [.audio]
        cfg.allowsPictureInPictureMediaPlayback = true
        cfg.allowsAirPlayForMediaPlayback = true
        cfg.preferences.javaScriptCanOpenWindowsAutomatically = true
        cfg.preferences.minimumFontSize = 0
        cfg.preferences.isFraudulentWebsiteWarningEnabled = true
        cfg.defaultWebpagePreferences.allowsContentJavaScript = true
        cfg.defaultWebpagePreferences.preferredContentMode = .mobile
        cfg.dataDetectorTypes = []
        cfg.upgradeKnownHostsToHTTPS = true
        cfg.suppressesIncrementalRendering = false
        cfg.selectionGranularity = .dynamic
        cfg.limitsNavigationsToAppBoundDomains = false
        cfg.preferences.isElementFullscreenEnabled = true
        cfg.ignoresViewportScaleLimits = true // pinch-zoom always available
    }

    /// Safari-like surface: edge-swipe back/forward, long-press
    /// link preview, find-in-page, system background behind the
    /// page (no white flash in dark mode / overscroll), no
    /// scroll indicators, interactive keyboard dismissal.
    static func style(_ v: WKWebView) {
        v.allowsBackForwardNavigationGestures = true
        v.allowsLinkPreview = true
        v.isFindInteractionEnabled = true
        v.isOpaque = true
        v.backgroundColor = .systemBackground
        v.underPageBackgroundColor = .systemBackground
        v.scrollView.backgroundColor = .systemBackground
        v.scrollView.contentInsetAdjustmentBehavior = .never
        v.scrollView.keyboardDismissMode = .interactive
        v.scrollView.showsVerticalScrollIndicator = false
        v.scrollView.showsHorizontalScrollIndicator = false
        v.scrollView.decelerationRate = .normal
    }

    /// Pause any playing media in an account's (possibly
    /// detached) web view — called when its window closes, so
    /// nothing keeps playing invisibly in the background.
    func pauseMedia(for id: String) {
        views[id]?.evaluateJavaScript(
            "document.querySelectorAll('video,audio').forEach(function(m){try{m.pause()}catch(e){}})")
    }

    /// Detection snippet shared with the window-open probe:
    /// returns 'present' when a fullscreen fixed overlay holding
    /// media (the shape of an image/video viewer) is up.
    static let viewerDetectJS = """
    (function(){
      try {
        var vw = window.innerWidth, vh = window.innerHeight;
        var els = document.querySelectorAll('body *');
        for (var i = 0; i < els.length; i++) {
          var e = els[i];
          var st = getComputedStyle(e);
          if (st.position !== 'fixed' || st.display === 'none' || st.visibility === 'hidden') continue;
          var r = e.getBoundingClientRect();
          if (r.width >= vw * 0.95 && r.height >= vh * 0.95 && e.querySelector('img, video, canvas') && !e.querySelector('iframe')) return 'present';
        }
        return 'none';
      } catch(e) { return 'err'; }
    })()
    """

    /// When a window closes, ask the page to drop any fullscreen
    /// viewer it left open (v0.9.5): the muse.ai image viewer,
    /// once opened, survives in the pooled page and greets the
    /// user on every entry, and its own tap-outside dismissal is
    /// unreliable (the Nov 28 stuck-menu family). Sends Escape,
    /// then clicks the viewer's own close/back control; the
    /// outcome is logged so the next pull shows whether this
    /// route works on the page.
    func dismissOverlays(for id: String) {
        guard let v = views[id] else { return }
        let js = """
        (function(){
          try {
            document.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', code:'Escape', bubbles:true}));
            window.dispatchEvent(new KeyboardEvent('keydown', {key:'Escape', code:'Escape', bubbles:true}));
            var vw = window.innerWidth, vh = window.innerHeight;
            var els = document.querySelectorAll('body *');
            var overlay = null;
            for (var i = 0; i < els.length; i++) {
              var e = els[i];
              var st = getComputedStyle(e);
              if (st.position !== 'fixed' || st.display === 'none' || st.visibility === 'hidden') continue;
              var r = e.getBoundingClientRect();
              if (r.width >= vw * 0.95 && r.height >= vh * 0.95 && e.querySelector('img, video, canvas') && !e.querySelector('iframe')) { overlay = e; break; }
            }
            if (!overlay) return 'esc-only';
            var btns = overlay.querySelectorAll('button, [role="button"], a');
            for (var j = 0; j < btns.length; j++) {
              var b = btns[j];
              var label = (b.getAttribute('aria-label') || b.textContent || '').trim();
              if (/close|back|关闭|返回|×|✕|✖/i.test(label)) { b.click(); return 'clicked:' + label.slice(0, 24); }
            }
            return 'overlay-nobtn';
          } catch(e) { return 'err:' + e; }
        })()
        """
        v.evaluateJavaScript(js) { result, _ in
            QMLog.add("overlayClose \(id) -> \(result ?? "nil")")
            QMLog.flush()
        }
    }

    private func touch(_ id: String) {
        order.removeAll { $0 == id }
        order.append(id)
    }

    /// Explicit eviction (LRU overflow / memory warning):
    /// stop loading and drop the web view so its WebContent
    /// process can be reclaimed. The caller must also unmount
    /// the SwiftUI window, whose view controller holds its own
    /// reference — pool-only eviction would not free anything.
    func evict(_ id: String) {
        order.removeAll { $0 == id }
        views[id]?.stopLoading()
        views[id] = nil
        QMLog.add("webPool evict \(id) mounted=\(order)")
        QMLog.flush()
    }

    func noteMounted(_ id: String) {
        touch(id)
        QMLog.add("webPool mount \(id) mounted=\(order)")
        QMLog.flush()
    }

    private func evictIfNeeded() {
        while order.count > Self.cap {
            let victim = order.removeFirst()
            views[victim]?.stopLoading()
            views[victim] = nil
            QMLog.add("webPool evictLRU \(victim) mounted=\(order)")
            QMLog.flush()
        }
    }
}

/// v0.10.6: charm big-face root fix. Log evidence 2026-12-16:
/// tapping the top header buttons/title pill opens a Radix
/// fullscreen viewer (body-direct data-state overlay, blob
/// img 256x256) showing the Muse charm face. Old sentry never
/// fired: charm class check only saw the first 3 classes and
/// arming required the tap target itself to be small media.
/// Now: full-class charm check, any header tap (y<76) arms a
/// 3 s kill window, and a MutationObserver hides+dismisses a
/// viewer the instant it mounts while armed. Deliberate chat
/// image taps (not armed) still open the viewer normally.
///
/// v0.9.6: page-side sentry against the muse.ai image viewer
/// popping up on its own right after an upload (log evidence,
/// 2026-12-03: window opens clean, the viewer appears mid-
/// session seconds after the photo picker returns — it is the
/// page reacting to the new attachment, not leftover state, so
/// the v0.9.5 close-time cleanup aimed at the wrong moment).
/// The sentry arms for 15 s when a file input reports a
/// selection; while armed, a fullscreen media overlay is
/// dismissed the moment it appears (Escape, then the viewer's
/// own close/back control, then its first button) and every
/// step is reported through the qmOverlay handler. Outside the
/// armed window the page is left completely alone, so opening
/// an image deliberately still works.
final class OverlaySentry: NSObject, WKScriptMessageHandler {
    static let shared = OverlaySentry()

    static func install(on cfg: WKWebViewConfiguration) {
        cfg.userContentController.add(shared, name: "qmOverlay")
        cfg.userContentController.addUserScript(
            WKUserScript(source: sentryJS, injectionTime: .atDocumentEnd, forMainFrameOnly: true))
    }

    func userContentController(_ userContentController: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        QMLog.add("overlay \(message.body)")
        QMLog.flush()
    }

    static let sentryJS = """
    (function(){
      if (window.__qmSentry) return; window.__qmSentry = true;
      var armedUntil = 0, armReason = '', hunting = false;
      var attempts = 0, kills = 0, goneStreak = 0, missInfo = '';
      function post(m){ try { window.webkit.messageHandlers.qmOverlay.postMessage(m); } catch(e){} }
      function fullCls(el){ return (el && typeof el.className === 'string') ? el.className : ''; }
      function isCharmChain(t){
        var el = t;
        for (var i = 0; i < 12 && el; i++) {
          var cls = fullCls(el);
          if (cls.indexOf('hatch-muse-charm') >= 0 || cls.indexOf('status-avatar') >= 0) return true;
          el = el.parentElement;
        }
        return false;
      }
      document.addEventListener('change', function(e){
        var t = e.target;
        if (t && t.type === 'file' && t.files && t.files.length) {
          post('armed files=' + t.files.length);
          arm(15000, 'upload');
        }
      }, true);
      document.addEventListener('click', function(e){
        var t = e.target;
        if (!t || !t.getBoundingClientRect) return;
        var chain = [];
        var el = t, hasImg = false, imgInfo = '', smallMedia = false;
        var charm = isCharmChain(t);
        for (var i = 0; i < 8 && el; i++) {
          var r = el.getBoundingClientRect ? el.getBoundingClientRect() : {x:0, y:0, width:0, height:0};
          var cls = fullCls(el).trim().split(/\\s+/).slice(0, 3).join('.');
          chain.push(el.tagName + (cls ? '.' + cls : '') + '@' + Math.round(r.x) + ',' + Math.round(r.y) + ' ' + Math.round(r.width) + 'x' + Math.round(r.height));
          var im = (el.tagName === 'IMG') ? el : (el.querySelector ? el.querySelector('img') : null);
          if (im && !hasImg) {
            hasImg = true;
            var src = im.currentSrc || im.src || '';
            imgInfo = ' img alt=' + (im.alt || '').slice(0, 20) + ' src=' + (src.indexOf('blob:') === 0 ? 'blob' : src.split('/').slice(0, 4).join('/')) + ' nat=' + im.naturalWidth + 'x' + im.naturalHeight;
          }
          if ((el.tagName === 'VIDEO' || el.tagName === 'IMG') && r.width <= 90 && r.height <= 90 && r.y < 140) smallMedia = true;
          el = el.parentElement;
        }
        var tr = t.getBoundingClientRect();
        // v0.11.0: tap-chain logging removed (cost + privacy);
        // only block/arm events are reported now.
        if (charm) {
          e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
          post('blocked avatar-tap');
          arm(3000, 'avatar');
        } else if (smallMedia || tr.y < 140) {
          post('arm header-tap y=' + Math.round(tr.y));
          arm(5000, 'header');
        }
      }, true);
      ['pointerdown', 'pointerup', 'touchend'].forEach(function(type){
        document.addEventListener(type, function(e){
          if (isCharmChain(e.target)) {
            e.preventDefault(); e.stopPropagation(); e.stopImmediatePropagation();
            arm(3000, 'avatar');
          }
        }, true);
      });
      function arm(ms, reason){
        var until = Date.now() + ms;
        if (until > armedUntil) armedUntil = until;
        armReason = reason;
        attempts = 0; kills = 0; goneStreak = 0; missInfo = '';
        if (!hunting) { hunting = true; hunt(); }
      }
      function isViewer(e){
        if (!e || !e.getBoundingClientRect || !e.querySelector) return false;
        var vw = window.innerWidth, vh = window.innerHeight;
        var r = e.getBoundingClientRect();
        if (r.width < vw * 0.92 || r.height < vh * 0.92) return false;
        if (!e.querySelector('img, video, canvas')) return false;
        if (e.querySelector('iframe')) return false;
        var st = getComputedStyle(e);
        if (st.display === 'none' || st.visibility === 'hidden') return false;
        var ds = e.getAttribute && e.getAttribute('data-state');
        if (st.position === 'fixed' || st.position === 'absolute' || ds) return true;
        missInfo = 'pos=' + st.position + ' disp=' + st.display + ' vis=' + st.visibility + ' rect=' + Math.round(r.width) + 'x' + Math.round(r.height) + ' ds=' + (ds || '-');
        return false;
      }
      function findViewer(){
        var kids = document.body ? document.body.children : [];
        for (var i = 0; i < kids.length; i++) {
          if (isViewer(kids[i])) return kids[i];
        }
        return null;
      }
      function isCharmFace(ov){
        // v0.10.8: the charm big-face is a small blob image
        // (256x256) in a fullscreen viewer. Kill that shape
        // whenever it mounts, armed or not - deliberate chat
        // image viewing uses larger images and is untouched.
        var imgs = ov.querySelectorAll ? ov.querySelectorAll('img') : [];
        for (var i = 0; i < imgs.length; i++) {
          var im = imgs[i], src = im.currentSrc || im.src || '';
          if (src.indexOf('blob:') === 0 && im.naturalWidth > 0 && im.naturalWidth <= 320) return true;
        }
        return false;
      }
      function dismiss(ov){
        kills++;
        try { ov.style.setProperty('visibility', 'hidden', 'important'); } catch(e){}
        var btns = ov.querySelectorAll('button, [role="button"], a');
        var desc = [];
        for (var j = 0; j < btns.length && j < 6; j++) {
          desc.push(((btns[j].getAttribute('aria-label') || btns[j].textContent || '').trim().slice(0, 16)) || '(nolabel)');
        }
        post('kill ' + armReason + ' buttons=[' + desc.join(' | ') + ']');
        document.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', code: 'Escape', bubbles: true}));
        window.dispatchEvent(new KeyboardEvent('keydown', {key: 'Escape', code: 'Escape', bubbles: true}));
        var clicked = '';
        for (var k = 0; k < btns.length; k++) {
          var label = (btns[k].getAttribute('aria-label') || btns[k].textContent || '').trim();
          if (/close|back|关闭|返回|×|✕|✖/i.test(label)) { btns[k].click(); clicked = label.slice(0, 16); break; }
        }
        if (!clicked && btns.length) { btns[0].click(); clicked = 'first'; }
        post('dismiss clicked=' + (clicked || 'esc-only'));
      }
      function hunt(){
        if (Date.now() > armedUntil) {
          hunting = false;
          if (kills === 0 && missInfo) post('hunt-miss ' + armReason + ' ' + missInfo);
          return;
        }
        var ov = findViewer();
        if (ov) {
          goneStreak = 0;
          if (attempts < 6) { attempts++; dismiss(ov); }
          else if (attempts === 6) { attempts++; post('kill-gaveup ' + armReason); }
        } else {
          goneStreak++;
          if (kills > 0 && goneStreak >= 8) { hunting = false; return; }
        }
        setTimeout(hunt, 100);
      }
      try {
        var mo = new MutationObserver(function(muts){
          var armed = Date.now() <= armedUntil;
          for (var i = 0; i < muts.length; i++) {
            var added = muts[i].addedNodes;
            for (var j = 0; j < added.length; j++) {
              var n = added[j];
              if (n.nodeType === 1 && document.body && n.parentNode === document.body && isViewer(n) && (armed || isCharmFace(n))) {
                post('viewer-instant ' + (armed ? armReason : 'charm-face'));
                if (attempts < 6) { attempts++; dismiss(n); }
                return;
              }
            }
          }
        });
        if (document.body) mo.observe(document.body, {childList: true});
      } catch(e) { post('mo-err ' + e); }
      // Space telemetry: content lives in an iframe; report
      // each large frame's host and load/error so a white
      // Space is attributable (blocked scheme, dead host,
      // or loaded-but-blank) from one log pull.
      try {
        var seenFrames = new WeakSet();
        function watchFrames(){
          var fr = document.querySelectorAll('iframe');
          for (var i = 0; i < fr.length; i++) {
            var f = fr[i];
            if (seenFrames.has(f)) continue;
            seenFrames.add(f);
            (function(f){
              function info(tag){
                var src = f.src || '';
                var host = src.split('/')[2] || src.slice(0, 24);
                var r = f.getBoundingClientRect();
                post('iframe ' + tag + ' host=' + host + ' rect=' + Math.round(r.width) + 'x' + Math.round(r.height));
              }
              info('seen');
              f.addEventListener('load', function(){ info('load'); });
              f.addEventListener('error', function(){ info('error'); });
            })(f);
          }
        }
        watchFrames();
        new MutationObserver(watchFrames).observe(document.documentElement, {childList: true, subtree: true});
      } catch(e) { post('iframe-watch-err ' + e); }
      arm(5000, 'load');
    })()
    """
}

private struct WebWindowContainer: UIViewControllerRepresentable {
    let account: Account
    var isActive: Bool
    var onHarvest: (String) -> Void

    func makeUIViewController(context: Context) -> WebWindowVC {
        let vc = WebWindowVC()
        vc.account = account
        vc.onHarvest = onHarvest
        vc.pendingActive = isActive
        return vc
    }
    func updateUIViewController(_ vc: WebWindowVC, context: Context) {
        vc.setActive(isActive)
    }
}

final class WebWindowVC: UIViewController, WKNavigationDelegate, WKUIDelegate {
    var account: Account!
    var onHarvest: ((String) -> Void)?
    private var webView: WKWebView!
    private var wvBottom: NSLayoutConstraint!
    /// v0.10.7 instant-reopen snapshot: user report 2026-12-17
    /// entering a window shows loading again even after just
    /// leaving to the main list. The page may be reconnecting
    /// its stream, reloading after a WebContent kill, or
    /// cold-loading after LRU/memory eviction — in every case
    /// the last frame we showed can cover the wait. Capture a
    /// snapshot when the window is hidden; on re-show, put it
    /// over the web view instantly and fade it out once the
    /// page reports ready (or after a bounded wait). In-memory
    /// only, never written to disk.
    var pendingActive = false
    private var wasActive = false
    private var lastSnapshot: UIImage?
    private var snapshotView: UIImageView?
    private var snapshotToken = 0
    private var progressBar: UIProgressView!
    private var navCapsule: UIView!
    private var navHostLabel: UILabel!
    private var backButton: UIButton!
    private var forwardButton: UIButton!
    private var errorOverlay: UIView!
    private var observations: [NSKeyValueObservation] = []
    private var lastGoodURL: URL?

    func setActive(_ active: Bool) {
        guard webView != nil else { pendingActive = active; return }
        if active == wasActive { return }
        wasActive = active
        if active {
            QMLog.add("reopen \(accountID) loading=\(webView.isLoading) host=\(webView.url?.host ?? "-") snapshot=\(lastSnapshot != nil)")
            QMLog.flush()
            showSnapshotCover()
        } else {
            captureSnapshot()
        }
    }

    private func captureSnapshot() {
        let cfg = WKSnapshotConfiguration()
        cfg.snapshotWidth = NSNumber(value: 390)
        webView.takeSnapshot(with: cfg) { [weak self] image, _ in
            if let image { self?.lastSnapshot = image }
        }
    }

    private func showSnapshotCover() {
        guard let image = lastSnapshot else { return }
        snapshotView?.removeFromSuperview()
        let iv = UIImageView(image: image)
        iv.contentMode = .scaleAspectFill
        iv.clipsToBounds = true
        iv.isUserInteractionEnabled = false
        iv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(iv)
        NSLayoutConstraint.activate([
            iv.topAnchor.constraint(equalTo: webView.topAnchor),
            iv.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            iv.leadingAnchor.constraint(equalTo: webView.leadingAnchor),
            iv.trailingAnchor.constraint(equalTo: webView.trailingAnchor),
        ])
        snapshotView = iv
        snapshotToken += 1
        let token = snapshotToken
        // Fade once the page is actually ready, but never hold
        // the cover longer than 2.5 s — a stale frame must not
        // mask a live page (or a login form) for long.
        func poll(_ waited: Double) {
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { [weak self] in
                guard let self, self.snapshotToken == token,
                      let cover = self.snapshotView else { return }
                if waited >= 2.5 || !self.webView.isLoading {
                    UIView.animate(withDuration: 0.25, animations: { cover.alpha = 0 }) { _ in
                        cover.removeFromSuperview()
                        if self.snapshotView === cover { self.snapshotView = nil }
                    }
                    return
                }
                poll(waited + 0.25)
            }
        }
        poll(0)
    }

    private var storeID: UUID { account.storeID }
    private var accountID: String { account.id }

    override func viewDidLoad() {
        super.viewDidLoad()
        let wv = WebViewPool.shared.view(for: account)
        wv.navigationDelegate = self
        wv.uiDelegate = self
        webView = wv
        // v0.9.13 white-screen fix: prewarm starts loading before
        // any delegate exists, so on a fresh container the auth
        // redirect can complete with the wrong UA and no harvest
        // (log 2026-12-09: page complete, body children 0, no
        // didFinish). Reconcile on window open: wrong UA for the
        // current host -> reload with the right one; no URL ->
        // load the root.
        if let u = wv.url, u.scheme == "http" || u.scheme == "https" {
            _ = enforceUA(wv, for: URLRequest(url: u))
        } else if !wv.isLoading {
            QMLog.add("blankRecover \(accountID) no-url load root")
            QMLog.flush()
            wv.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        }
        wv.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(wv)
        wvBottom = wv.bottomAnchor.constraint(equalTo: view.bottomAnchor)
        NSLayoutConstraint.activate([
            wv.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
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
        buildChrome()
        if pendingActive { setActive(true) }
    }

    /// v0.11.0 Safari-like chrome, all zero-polling (KVO only):
    /// thin loading progress, a floating nav capsule that only
    /// appears off the main site (back/forward/reload/share +
    /// host), pull-to-refresh, and a native error overlay with
    /// retry instead of a dead white page.
    private func buildChrome() {
        progressBar = UIProgressView(progressViewStyle: .bar)
        progressBar.translatesAutoresizingMaskIntoConstraints = false
        progressBar.progressTintColor = .systemBlue
        progressBar.trackTintColor = .clear
        progressBar.alpha = 0
        view.addSubview(progressBar)
        NSLayoutConstraint.activate([
            progressBar.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor),
            progressBar.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            progressBar.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            progressBar.heightAnchor.constraint(equalToConstant: 2),
        ])
        func navBtn(_ symbol: String, _ action: Selector) -> UIButton {
            let b = UIButton(type: .system)
            b.setImage(UIImage(systemName: symbol), for: .normal)
            b.tintColor = .label
            b.addTarget(self, action: action, for: .touchUpInside)
            b.translatesAutoresizingMaskIntoConstraints = false
            b.widthAnchor.constraint(equalToConstant: 34).isActive = true
            b.heightAnchor.constraint(equalToConstant: 34).isActive = true
            return b
        }
        backButton = navBtn("chevron.left", #selector(navBack))
        forwardButton = navBtn("chevron.right", #selector(navForward))
        let reloadButton = navBtn("arrow.clockwise", #selector(navReload))
        let shareButton = navBtn("square.and.arrow.up", #selector(navShare))
        navHostLabel = UILabel()
        navHostLabel.font = .systemFont(ofSize: 12)
        navHostLabel.textColor = .secondaryLabel
        navHostLabel.lineBreakMode = .byTruncatingMiddle
        let stack = UIStackView(arrangedSubviews: [backButton, forwardButton, reloadButton, navHostLabel, shareButton])
        stack.axis = .horizontal
        stack.alignment = .center
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        navCapsule = UIView()
        navCapsule.backgroundColor = UIColor.secondarySystemBackground.withAlphaComponent(0.92)
        navCapsule.layer.cornerRadius = 19
        navCapsule.layer.shadowColor = UIColor.black.cgColor
        navCapsule.layer.shadowOpacity = 0.18
        navCapsule.layer.shadowRadius = 8
        navCapsule.layer.shadowOffset = CGSize(width: 0, height: 2)
        navCapsule.translatesAutoresizingMaskIntoConstraints = false
        navCapsule.isHidden = true
        navCapsule.addSubview(stack)
        view.addSubview(navCapsule)
        NSLayoutConstraint.activate([
            stack.topAnchor.constraint(equalTo: navCapsule.topAnchor, constant: 2),
            stack.bottomAnchor.constraint(equalTo: navCapsule.bottomAnchor, constant: -2),
            stack.leadingAnchor.constraint(equalTo: navCapsule.leadingAnchor, constant: 6),
            stack.trailingAnchor.constraint(equalTo: navCapsule.trailingAnchor, constant: -6),
            navCapsule.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 12),
            navCapsule.topAnchor.constraint(equalTo: view.safeAreaLayoutGuide.topAnchor, constant: 54),
            navCapsule.widthAnchor.constraint(lessThanOrEqualToConstant: 300),
        ])
        // Native error overlay (hidden until a load truly fails).
        errorOverlay = UIView()
        errorOverlay.backgroundColor = .systemBackground
        errorOverlay.translatesAutoresizingMaskIntoConstraints = false
        errorOverlay.isHidden = true
        let msg = UILabel()
        msg.text = "页面没加载出来\n网络或站点暂时有问题"
        msg.numberOfLines = 0
        msg.textAlignment = .center
        msg.textColor = .secondaryLabel
        msg.translatesAutoresizingMaskIntoConstraints = false
        let retry = UIButton(type: .system)
        retry.setTitle("重新加载", for: .normal)
        retry.titleLabel?.font = .systemFont(ofSize: 16, weight: .semibold)
        retry.addTarget(self, action: #selector(navReload), for: .touchUpInside)
        retry.translatesAutoresizingMaskIntoConstraints = false
        errorOverlay.addSubview(msg)
        errorOverlay.addSubview(retry)
        view.addSubview(errorOverlay)
        NSLayoutConstraint.activate([
            errorOverlay.topAnchor.constraint(equalTo: webView.topAnchor),
            errorOverlay.bottomAnchor.constraint(equalTo: webView.bottomAnchor),
            errorOverlay.leadingAnchor.constraint(equalTo: view.leadingAnchor),
            errorOverlay.trailingAnchor.constraint(equalTo: view.trailingAnchor),
            msg.centerXAnchor.constraint(equalTo: errorOverlay.centerXAnchor),
            msg.centerYAnchor.constraint(equalTo: errorOverlay.centerYAnchor, constant: -30),
            retry.centerXAnchor.constraint(equalTo: errorOverlay.centerXAnchor),
            retry.topAnchor.constraint(equalTo: msg.bottomAnchor, constant: 16),
        ])
        let refresh = UIRefreshControl()
        refresh.addTarget(self, action: #selector(pullRefresh), for: .valueChanged)
        webView.scrollView.refreshControl = refresh
        observations = [
            webView.observe(\.estimatedProgress, options: [.new]) { [weak self] wv, _ in
                guard let self else { return }
                let p = Float(wv.estimatedProgress)
                self.progressBar.setProgress(p, animated: true)
                UIView.animate(withDuration: 0.2) {
                    self.progressBar.alpha = (p > 0.01 && p < 0.99) ? 1 : 0
                }
            },
            webView.observe(\.url, options: [.new]) { [weak self] wv, _ in
                self?.updateNavCapsule(wv)
            },
            webView.observe(\.canGoBack, options: [.new]) { [weak self] wv, _ in
                self?.updateNavCapsule(wv)
            },
            webView.observe(\.canGoForward, options: [.new]) { [weak self] wv, _ in
                self?.updateNavCapsule(wv)
            },
        ]
        updateNavCapsule(webView)
    }

    private func updateNavCapsule(_ wv: WKWebView) {
        guard navCapsule != nil else { return }
        let host = wv.url?.host ?? ""
        let onMain = host == "muse.ai" || host.hasSuffix(".muse.ai")
        navCapsule.isHidden = onMain || host.isEmpty
        navHostLabel.text = host
        backButton.isEnabled = wv.canGoBack
        forwardButton.isEnabled = wv.canGoForward
        backButton.alpha = wv.canGoBack ? 1 : 0.3
        forwardButton.alpha = wv.canGoForward ? 1 : 0.3
    }

    @objc private func navBack() { webView.goBack() }
    @objc private func navForward() { webView.goForward() }
    @objc private func navReload() {
        errorOverlay.isHidden = true
        if let url = webView.url ?? lastGoodURL {
            webView.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
        } else {
            webView.load(URLRequest(url: URL(string: "https://muse.ai/")!))
        }
    }
    @objc private func pullRefresh() {
        webView.reload()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2) { [weak self] in
            self?.webView.scrollView.refreshControl?.endRefreshing()
        }
    }
    @objc private func navShare() {
        guard let url = webView.url else { return }
        let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
        vc.popoverPresentationController?.sourceView = navCapsule
        present(vc, animated: true)
    }
    private func presentSafari(_ url: URL) {
        let vc = SFSafariViewController(url: url)
        vc.preferredControlTintColor = .systemBlue
        present(vc, animated: true)
    }
    private func isInternalHost(_ host: String?) -> Bool {
        guard let host else { return true }
        return host == "muse.ai" || host.hasSuffix(".muse.ai")
            || host == "auth.meta.com" || host.hasSuffix(".meta.com")
            || host.hasSuffix(".facebook.com")
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // Upload-white-screen probe (v0.9.2): every time this
        // window (re)appears — including returning from the
        // system photo picker — record the web view's actual
        // geometry and whether the page document is still
        // alive, so a white screen can be attributed to view
        // geometry vs page loss from one reproduction.
        let f = webView.frame
        QMLog.add("appear \(accountID) wvFrame=\(Int(f.width))x\(Int(f.height))@\(Int(f.minX)),\(Int(f.minY)) bottom=\(wvBottom.constant) loading=\(webView.isLoading) host=\(webView.url?.host ?? "-")")
        QMLog.flush()
        webView.evaluateJavaScript("document.readyState + '|' + (document.body ? document.body.childElementCount : -1) + '|' + window.innerHeight") { [weak self] result, _ in
            guard let self else { return }
            QMLog.add("appear \(self.accountID) page=\(result ?? "nil")")
            QMLog.flush()
        }
        // The state right after the picker dismisses may only
        // settle a moment later; re-probe once at +1.5 s so the
        // log also holds the state the user actually ends up
        // looking at, not just the first frame after appearing.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            guard let self else { return }
            let f2 = self.webView.frame
            QMLog.add("appear+1.5 \(self.accountID) wvFrame=\(Int(f2.width))x\(Int(f2.height))@\(Int(f2.minX)),\(Int(f2.minY)) bottom=\(self.wvBottom.constant)")
            QMLog.flush()
            self.webView.evaluateJavaScript("document.readyState + '|' + (document.body ? document.body.childElementCount : -1) + '|' + window.innerHeight") { result, _ in
                QMLog.add("appear+1.5 \(self.accountID) page=\(result ?? "nil")")
                QMLog.flush()
                // v0.10.1: the old check skipped recovery while
                // isLoading was true — exactly the state the
                // auth-chain white screen was in (log
                // 2026-12-09 a2: complete|0 at appear and +1.5,
                // no blankRecover). Re-probe until the load
                // settles instead of giving up on first sight.
                if let r = result as? String, r.contains("|0|") {
                    self.scheduleBlankProbe(reason: "appear", delay: 1.5, remaining: 4)
                }
            }
            self.webView.evaluateJavaScript(WebViewPool.viewerDetectJS) { result, _ in
                QMLog.add("viewer \(self.accountID) state=\(result ?? "nil")")
                QMLog.flush()
            }
        }
    }

    deinit { NotificationCenter.default.removeObserver(self) }

    @objc private func keyboardFrameChanged(_ note: Notification) {
        guard let end = note.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        guard let window = view.window else {
            QMLog.add("kbd \(accountID) no-window end=\(end)")
            QMLog.flush()
            return
        }
        // v0.9.4 fix, convicted by the v0.9.3 probe log: around
        // the system photo picker, iOS delivers keyboard frame
        // notifications whose end frame is CGRect.zero. Trusting
        // one computed an overlap equal to the FULL screen
        // height (844) and crushed the web view to zero height —
        // the black screen after every image upload. A zero or
        // empty frame, a hide notification, or a frame that does
        // not reach the bottom of the view (floating keyboard,
        // mid-presentation noise) all mean "not covering": no
        // shrink.
        var overlap: CGFloat = 0
        if note.name != UIResponder.keyboardWillHideNotification, !end.isEmpty {
            let inWindow = window.convert(end, from: nil)
            let inView = view.convert(inWindow, from: window)
            if inView.maxY >= view.bounds.maxY - 1 {
                overlap = max(0, view.bounds.maxY - inView.minY)
            }
        }
        let dur = (note.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? Double) ?? 0.25
        wvBottom.constant = -overlap
        QMLog.add("kbd \(accountID) end=\(end) overlap=\(overlap) bottom=\(-overlap)")
        QMLog.flush()
        UIView.animate(withDuration: dur) { self.view.layoutIfNeeded() }
    }

    // MARK: popups (auth) — child web view on the same configuration

    func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                 for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        // v0.11.0 link routing: new-window external links go to
        // an in-app Safari sheet (full Safari media/share/reader,
        // conversation untouched underneath); only muse/auth
        // popups stay in the account window.
        if let url = navigationAction.request.url,
           (url.scheme == "http" || url.scheme == "https"),
           !isInternalHost(url.host) {
            QMLog.add("linkSafari \(accountID) host=\(url.host ?? "-") newWindow")
            QMLog.flush()
            presentSafari(url)
            return nil
        }
        // The popup must run on the ACCOUNT's store, not whatever
        // WebKit hands us, or the login lands in the wrong place
        // and never persists — force ours and log what was found.
        let mine = WKWebsiteDataStore(forIdentifier: storeID)
        let sameStore = configuration.websiteDataStore === mine
        QMLog.add("popup \(accountID) storeSame=\(sameStore)")
        QMLog.flush()
        if !sameStore { configuration.websiteDataStore = mine }
        WebViewPool.configure(configuration)
        DownloadCoordinator.shared.install(on: configuration)
        let popup = WKWebView(frame: view.bounds, configuration: configuration)
        DownloadCoordinator.shared.noteWebView(popup, accountID: accountID)
        popup.customUserAgent = desiredUA(for: navigationAction.request.url) ?? webView.customUserAgent ?? kSafariUA
        popup.navigationDelegate = self
        popup.uiDelegate = self
        WebViewPool.style(popup)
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

    /// Only the app host and the auth hosts have a UA opinion.
    /// Every other host (Meta/Facebook login hops, marketing
    /// pixels, external links) keeps whatever UA the current
    /// flow is already using. The v0.9.13 rule ("desktop only
    /// on auth.muse.ai, iPhone everywhere else") flipped the
    /// global UA on embedded subframe navigations and then
    /// reloaded that subframe URL as the TOP page, hijacking
    /// the login chain (log 2026-12-09 a2: uaSwitch to
    /// www.facebook.com / x-marketing pixel, navRetry root,
    /// white screen after login).
    private func desiredUA(for url: URL?) -> String? {
        guard let host = url?.host else { return nil }
        if host == "auth.muse.ai" || host.hasSuffix(".auth.muse.ai") || host == "auth.meta.com" {
            return kDesktopSafariUA
        }
        if host == "muse.ai" || host.hasSuffix(".muse.ai") {
            return kSafariUA
        }
        return nil
    }

    /// If the web view's UA does not fit the main-frame page it
    /// is heading to, switch it and restart the load with the
    /// right one. Returns true when the caller must cancel its
    /// navigation. Non-GET requests are never replayed (auth
    /// callbacks carry state in the body/URL): the UA is set
    /// for subsequent loads and the current one proceeds.
    /// Landing on the app host from the auth flow is likewise
    /// NEVER cancelled (v0.10.5): that hop IS the one-time
    /// login callback, and the old cancel-and-load-root rule
    /// discarded it unconsumed — log 2026-12-16 a3: tap login
    /// -> uaSwitch auth.meta.com -> uaSwitch muse.ai (root
    /// substituted) -> uaSwitch auth.muse.ai -> back on the
    /// landing page still signed out, white auth pages in
    /// between, every tap. Set the UA for subsequent loads
    /// and let the exact callback URL proceed. Only auth-host
    /// hops still cancel-and-replay (exact request, cancelled
    /// before it is sent, so it is consumed exactly once) to
    /// get the desktop layout on the login form.
    private var uaSwitchTimes: [Date] = []

    private func enforceUA(_ webView: WKWebView, for request: URLRequest) -> Bool {
        guard let url = request.url, let want = desiredUA(for: url),
              webView.customUserAgent != want else { return false }
        let method = (request.httpMethod ?? "GET").uppercased()
        if method != "GET" && method != "HEAD" {
            webView.customUserAgent = want
            QMLog.add("uaDefer \(accountID) host=\(url.host ?? "-") method=\(method)")
            QMLog.flush()
            return false
        }
        // App-host hops are never cancelled (see above): this
        // is the login callback coming back from auth.
        if want == kSafariUA {
            webView.customUserAgent = want
            QMLog.add("uaDefer \(accountID) host=\(url.host ?? "-") app-host")
            QMLog.flush()
            return false
        }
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
        QMLog.add("uaSwitch \(accountID) host=\(url.host ?? "-") desktop=\(want == kDesktopSafariUA)")
        QMLog.flush()
        webView.load(request)
        return true
    }

    // MARK: blank-page recovery (v0.10.1)
    //
    // A finished load whose body has zero children is the
    // white screen. Probe after appear and after every
    // didFinish (login lands via didFinish, long after the
    // appear probe has run); while still loading, re-probe a
    // bounded number of times instead of skipping recovery.
    private var blankRecoveries = 0

    private func scheduleBlankProbe(reason: String, delay: Double, remaining: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self, let wv = self.webView else { return }
            // v0.10.8: a Space page can finish loading with its
            // shell (title bar, bottom bar) rendered and the
            // content area blank - body has children, so the old
            // empty-body probe called it healthy (screenshot
            // 2026-12-23 Santa board). Probe visible text too:
            // shell-only pages carry almost no text.
            let js = "(function(){var t=document.body?(document.body.innerText||'').trim().length:-1;var f=0;var fr=document.querySelectorAll('iframe');for(var i=0;i<fr.length;i++){var r=fr[i].getBoundingClientRect();if(r.width>window.innerWidth*0.5&&r.height>window.innerHeight*0.3)f++;}return document.readyState+'|'+(document.body?document.body.childElementCount:-1)+'|'+t+'|'+f;})()"
            wv.evaluateJavaScript(js) { result, _ in
                guard let r = result as? String else { return }
                let parts = r.split(separator: "|")
                let children = parts.count > 1 ? Int(parts[1]) ?? -1 : -1
                let textLen = parts.count > 2 ? Int(parts[2]) ?? -1 : -1
                let bigFrames = parts.count > 3 ? Int(parts[3]) ?? 0 : 0
                let empty = children == 0
                let shellOnly = !empty && textLen >= 0 && textLen < 25 && wv.url?.host == "muse.ai"
                QMLog.add("blankProbe \(self.accountID) \(reason) page=\(r) loading=\(wv.isLoading) host=\(wv.url?.host ?? "-") path=\(wv.url?.path ?? "-")")
                QMLog.flush()
                guard empty || shellOnly else { self.blankRecoveries = 0; return }
                if wv.isLoading {
                    if remaining > 0 {
                        self.scheduleBlankProbe(reason: reason, delay: 1.5, remaining: remaining - 1)
                    }
                    return
                }
                // Shell-only may still be streaming content in;
                // give it bounded rechecks before reloading.
                if shellOnly && remaining > 0 {
                    self.scheduleBlankProbe(reason: reason, delay: 2.0, remaining: remaining - 1)
                    return
                }
                guard self.blankRecoveries < (bigFrames > 0 ? 1 : 3) else { return }
                self.blankRecoveries += 1
                if empty {
                    QMLog.add("blankRecover \(self.accountID) \(reason) empty-body reload root host=\(wv.url?.host ?? "-") attempt=\(self.blankRecoveries)")
                    QMLog.flush()
                    wv.load(URLRequest(url: URL(string: "https://muse.ai/")!))
                } else {
                    // Reload the same page (a Space keeps its URL),
                    // bypassing cache so a stale shell is dropped.
                    QMLog.add("blankRecover \(self.accountID) \(reason) shell-only textLen=\(textLen) reload current path=\(wv.url?.path ?? "-") attempt=\(self.blankRecoveries)")
                    QMLog.flush()
                    if let url = wv.url {
                        wv.load(URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData))
                    } else {
                        wv.load(URLRequest(url: URL(string: "https://muse.ai/")!))
                    }
                }
            }
        }
    }


    // MARK: downloads — policy here; the DownloadCoordinator owns the rest

    func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        // blob:/data: downloads never become real navigations —
        // the injected bridge script intercepts them in the page
        // and streams the file to the download coordinator.
        if let scheme = navigationAction.request.url?.scheme?.lowercased(),
           scheme == "blob" || scheme == "data" {
            if navigationAction.targetFrame?.isMainFrame == false {
                QMLog.add("navSub \(accountID) scheme=\(scheme) allow")
                QMLog.flush()
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
            return
        }
        // Subframe loads (Space iframe, embeds) are never
        // ejected or UA-flipped; log host only so a white
        // Space can be attributed from one log pull.
        if navigationAction.targetFrame?.isMainFrame == false,
           let url = navigationAction.request.url,
           url.scheme == "http" || url.scheme == "https" {
            QMLog.add("navSub \(accountID) host=\(url.host ?? "-") type=\(navigationAction.navigationType.rawValue)")
            QMLog.flush()
        }
        // Downloads skip UA enforcement entirely: cancelling a
        // download navigation to "fix" the UA would reload the
        // file URL as a page instead of downloading it.
        if navigationAction.shouldPerformDownload {
            decisionHandler(.download)
            return
        }
        // Non-web schemes hand off to the system (tel/mail/maps/
        // store links inside messages must work like Safari).
        if let url = navigationAction.request.url,
           let scheme = url.scheme?.lowercased(),
           !["http", "https", "about", "blob", "data"].contains(scheme) {
            UIApplication.shared.open(url)
            decisionHandler(.cancel)
            return
        }
        // A user-tapped external link opens in Safari sheet
        // instead of replacing the conversation (same rule for
        // same-window and new-window links — no more lottery).
        // Redirects/auth hops (not linkActivated) stay in-window.
        if navigationAction.navigationType == .linkActivated,
           navigationAction.targetFrame?.isMainFrame == true,
           let url = navigationAction.request.url,
           (url.scheme == "http" || url.scheme == "https"),
           !isInternalHost(url.host) {
            QMLog.add("linkSafari \(accountID) host=\(url.host ?? "-") tap")
            QMLog.flush()
            presentSafari(url)
            decisionHandler(.cancel)
            return
        }
        // UA enforcement is main-frame only: subframe
        // navigations (login-page embeds, pixels) must never
        // flip the global UA or reload the top page.
        if navigationAction.targetFrame?.isMainFrame == true,
           enforceUA(webView, for: navigationAction.request) {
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
        if navigationResponse.isForMainFrame,
           disposition.contains("attachment") || Self.downloadMIMEs.contains(mime) {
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

    private var failRetries = 0
    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        QMLog.add("navFail \(accountID) provisional domain=\(e.domain) code=\(e.code) host=\(webView.url?.host ?? "-")")
        QMLog.flush()
        retryAfterFailure(webView, error: error)
    }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        let e = error as NSError
        QMLog.add("navFail \(accountID) committed domain=\(e.domain) code=\(e.code) host=\(webView.url?.host ?? "-")")
        QMLog.flush()
        retryAfterFailure(webView, error: error)
    }
    private func retryAfterFailure(_ webView: WKWebView, error: Error) {
        // -999 (cancelled) and WebKit 102 (frame load
        // interrupted by a policy decision) are our own
        // UA-switch cancellations, not failures. The v0.9.13
        // retry treated 102 as a failure and reloaded the
        // root mid-login, feeding the redirect loop (log
        // 2026-12-09 a2: navRetry root three times in 5 s).
        let e = error as NSError
        if e.code == NSURLErrorCancelled { return }
        if e.domain == "WebKitErrorDomain" && e.code == 102 { return }
        // Only genuine provisional failures on the app host
        // retry, and only to the root; auth-flow failures are
        // logged, never replayed.
        guard webView.url?.host == "muse.ai" else { return }
        if failRetries >= 3 {
            // Retries exhausted: native overlay, not a dead page.
            if webView === self.webView { errorOverlay.isHidden = false }
            return
        }
        failRetries += 1
        let delay = [1.0, 3.0, 7.0][failRetries - 1]
        let target = webView.url ?? lastGoodURL ?? URL(string: "https://muse.ai/")!
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
            guard let self else { return }
            QMLog.add("navRetry \(self.accountID) attempt=\(self.failRetries) path=\(target.path)")
            QMLog.flush()
            webView.load(URLRequest(url: target))
        }
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // Gap fix + probe (v0.9.2): without this, a killed web
        // content process leaves a permanent white view. Log it
        // — so process death can be told apart from the
        // view-geometry failure — and reload, the
        // platform-recommended recovery.
        QMLog.add("terminate \(accountID) reloading")
        QMLog.flush()
        webView.reload()
    }

    // MARK: harvest

    func webView(_ webView: WKWebView, didStartProvisionalNavigation navigation: WKNavigation!) {
        if webView === self.webView { errorOverlay.isHidden = true }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        failRetries = 0
        if webView === self.webView {
            lastGoodURL = webView.url
            errorOverlay.isHidden = true
            webView.scrollView.refreshControl?.endRefreshing()
            updateNavCapsule(webView)
        }
        if webView === self.webView {
            scheduleBlankProbe(reason: "didFinish", delay: 2.0, remaining: 10)
        }
        // Harvest on ANY finished navigation in this window (main
        // view or auth popup) and log the cookie NAMES found, so a
        // single real login shows exactly where the session lands.
        Task { @MainActor in
            let hit = await ClaudeClient.harvestCookieDetailed(storeID: self.storeID)
            QMLog.add("window \(self.accountID) main=\(webView === self.webView) names=\(hit.names)")
            QMLog.flush()
            if !hit.cookie.isEmpty { self.onHarvest?(hit.cookie) }
        }
        // v0.11.0: apiProbe removed (ran 3x per load, feature
        // proven impossible via Noise tunnel — pure cost).

    }

    // MARK: JS dialogs (v0.11.0) — without these, page alert/
    // confirm/prompt silently do nothing in WKWebView.
    func webView(_ webView: WKWebView, runJavaScriptAlertPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping () -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler() })
        present(a, animated: true)
    }
    func webView(_ webView: WKWebView, runJavaScriptConfirmPanelWithMessage message: String,
                 initiatedByFrame frame: WKFrameInfo, completionHandler: @escaping (Bool) -> Void) {
        let a = UIAlertController(title: nil, message: message, preferredStyle: .alert)
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(false) })
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in completionHandler(true) })
        present(a, animated: true)
    }
    func webView(_ webView: WKWebView, runJavaScriptTextInputPanelWithPrompt prompt: String,
                 defaultText: String?, initiatedByFrame frame: WKFrameInfo,
                 completionHandler: @escaping (String?) -> Void) {
        let a = UIAlertController(title: nil, message: prompt, preferredStyle: .alert)
        a.addTextField { $0.text = defaultText }
        a.addAction(UIAlertAction(title: "取消", style: .cancel) { _ in completionHandler(nil) })
        a.addAction(UIAlertAction(title: "好", style: .default) { _ in
            completionHandler(a.textFields?.first?.text)
        })
        present(a, animated: true)
    }

    // Long-press a link: Safari-style actions. Non-link elements
    // keep the system default (image save etc.).
    func webView(_ webView: WKWebView,
                 contextMenuConfigurationForElement elementInfo: WKContextMenuElementInfo,
                 completionHandler: @escaping (UIContextMenuConfiguration?) -> Void) {
        guard let url = elementInfo.linkURL else { completionHandler(nil); return }
        let config = UIContextMenuConfiguration(identifier: nil, previewProvider: nil) { [weak self] _ in
            UIMenu(children: [
                UIAction(title: "在 Safari 中打开", image: UIImage(systemName: "safari")) { _ in
                    self?.presentSafari(url)
                },
                UIAction(title: "拷贝链接", image: UIImage(systemName: "doc.on.doc")) { _ in
                    UIPasteboard.general.url = url
                },
                UIAction(title: "共享…", image: UIImage(systemName: "square.and.arrow.up")) { _ in
                    guard let self else { return }
                    let vc = UIActivityViewController(activityItems: [url], applicationActivities: nil)
                    vc.popoverPresentationController?.sourceView = self.view
                    self.present(vc, animated: true)
                },
            ])
        }
        completionHandler(config)
    }

    // Camera/mic (voice input etc.): grant on the app host,
    // system prompt elsewhere.
    func webView(_ webView: WKWebView, requestMediaCapturePermissionFor origin: WKSecurityOrigin,
                 initiatedByFrame frame: WKFrameInfo, type: WKMediaCaptureType,
                 decisionHandler: @escaping (WKPermissionDecision) -> Void) {
        decisionHandler(isInternalHost(origin.host) ? .grant : .prompt)
    }
}
