import SwiftUI
import WebKit
import QuickLook
import UIKit

// Downloads hub (v0.9.0). One place owns everything about
// getting files out of the web views:
//
//  - WKDownload delegation with progress, human-readable
//    errors, resume data kept for failed downloads, redirect
//    and authentication challenges handled, and every step
//    written to the app log (the old code logged nothing,
//    which made failures impossible to diagnose afterwards).
//  - A JavaScript bridge for the class of downloads WKWebView
//    cannot see at all: files the page builds in memory and
//    offers through blob:/data: URLs (the standard Firefox-iOS
//    approach — read the blob inside the page, stream it to
//    native in base64 chunks, reassemble on disk).
//  - An in-app downloads list with QuickLook preview and
//    sharing, so a finished file is one tap away instead of
//    buried in the Files app.

struct DownloadedFile: Identifiable {
    let url: URL
    let name: String
    let size: Int64
    let modified: Date
    var id: String { url.path }
}

struct FailedDownload: Codable, Identifiable {
    var id: String
    var name: String
    var message: String
    var accountID: String
    var date: TimeInterval
    var resumeFile: String?
}

final class DownloadManager: ObservableObject {
    static let shared = DownloadManager()

    struct Active: Identifiable {
        let id: String
        var name: String
        var fraction: Double
    }

    @Published var active: [Active] = []
    @Published var finishedTick: Int = 0
    @Published var lastFinishedName: String?
    @Published var failures: [FailedDownload] = []

    private init() { failures = Self.loadFailures() }

    // MARK: locations

    static var downloadsDir: URL {
        let dir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Downloads", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static var resumeDir: URL {
        let dir = downloadsDir.appendingPathComponent(".resume", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    static func files() -> [DownloadedFile] {
        let fm = FileManager.default
        let urls = (try? fm.contentsOfDirectory(
            at: downloadsDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles])) ?? []
        return urls.map { u in
            let v = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            return DownloadedFile(url: u, name: u.lastPathComponent,
                                  size: Int64(v?.fileSize ?? 0),
                                  modified: v?.contentModificationDate ?? Date(timeIntervalSince1970: 0))
        }.sorted { $0.modified > $1.modified }
    }

    // MARK: naming

    static func sanitize(_ raw: String, mime: String?) -> String {
        var name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        for bad in ["/", "\\", ":", "\0"] { name = name.replacingOccurrences(of: bad, with: "_") }
        while name.hasPrefix(".") { name.removeFirst() }
        if name.isEmpty || name == "_" { name = "file" }
        if (name as NSString).pathExtension.isEmpty, let ext = extForMime(mime) {
            name += "." + ext
        }
        return name
    }

    static func extForMime(_ mime: String?) -> String? {
        switch mime?.lowercased() {
        case "application/pdf": return "pdf"
        case "video/mp4": return "mp4"
        case "video/quicktime": return "mov"
        case "audio/mpeg": return "mp3"
        case "image/png": return "png"
        case "image/jpeg": return "jpg"
        case "text/plain": return "txt"
        case "text/markdown": return "md"
        case "text/html": return "html"
        case "application/zip": return "zip"
        case "application/json": return "json"
        default: return nil
        }
    }

    /// Destination that never overwrites: `name`, `name 2`, …
    static func uniqueDestination(_ filename: String) -> URL {
        let dir = downloadsDir
        var dest = dir.appendingPathComponent(filename)
        var n = 2
        let base = dest.deletingPathExtension().lastPathComponent
        let ext = dest.pathExtension
        while FileManager.default.fileExists(atPath: dest.path) {
            dest = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            n += 1
        }
        return dest
    }

    // MARK: active tracking (called on the main queue)

    func begin(id: String, name: String) {
        if !active.contains(where: { $0.id == id }) {
            active.append(Active(id: id, name: name, fraction: 0))
        }
    }

    func update(id: String, fraction: Double) {
        if let i = active.firstIndex(where: { $0.id == id }) {
            active[i].fraction = fraction
        }
    }

    func end(id: String) { active.removeAll { $0.id == id } }

    func finish(name: String) {
        lastFinishedName = name
        finishedTick += 1
    }

    // MARK: failures (persisted)

    private static var stateURL: URL { resumeDir.appendingPathComponent("state.json") }

    private static func loadFailures() -> [FailedDownload] {
        guard let data = try? Data(contentsOf: stateURL),
              let list = try? JSONDecoder().decode([FailedDownload].self, from: data)
        else { return [] }
        return list
    }

    private func persistFailures() {
        if let data = try? JSONEncoder().encode(failures) {
            try? data.write(to: Self.stateURL, options: .atomic)
        }
    }

    func addFailure(_ f: FailedDownload) {
        failures.removeAll { $0.id == f.id }
        failures.insert(f, at: 0)
        persistFailures()
    }

    func removeFailure(id: String) {
        if let f = failures.first(where: { $0.id == id }), let rf = f.resumeFile {
            try? FileManager.default.removeItem(at: Self.resumeDir.appendingPathComponent(rf))
        }
        failures.removeAll { $0.id == id }
        persistFailures()
    }
}

// MARK: - Coordinator

final class DownloadCoordinator: NSObject, WKDownloadDelegate, WKScriptMessageHandler {
    static let shared = DownloadCoordinator()

    private var observations: [String: NSKeyValueObservation] = [:]
    private var liveDownloads: [String: WKDownload] = [:]
    private var names: [String: String] = [:]
    private var accounts: [String: String] = [:]
    private var viewAccounts: [ObjectIdentifier: String] = [:]

    private struct BridgeJob {
        var name: String
        var handle: FileHandle
        var tempURL: URL
        var total: Int64
        var received: Int64
        var accountID: String
    }
    private var jobs: [String: BridgeJob] = [:]
    private var cancelledJobs: Set<String> = []

    private static func key(_ download: WKDownload) -> String {
        "\(ObjectIdentifier(download).hashValue)"
    }

    // MARK: bridge installation

    func install(on config: WKWebViewConfiguration) {
        let ucc = config.userContentController
        // Popup configurations are copies that share the source
        // web view's content controller — if our script is
        // already there, the handler is too; don't add twice.
        if !ucc.userScripts.contains(where: { $0.source.contains("__qmDlBridge") }) {
            ucc.addUserScript(WKUserScript(source: Self.bridgeJS,
                                           injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false))
            ucc.add(self, name: "qmDownload")
        }
        // Video guard: a video the user taps to play goes to the
        // system fullscreen player, so the page's own message
        // menu can never open over the video and wedge the UI
        // (its outside-tap dismissal is broken in the page's
        // theater view — screenshot 2026-11-28 22:00). Ambient
        // muted/looping previews stay inline.
        if !ucc.userScripts.contains(where: { $0.source.contains("__qmVideoGuard") }) {
            ucc.addUserScript(WKUserScript(source: Self.videoJS,
                                           injectionTime: .atDocumentStart,
                                           forMainFrameOnly: false))
        }
    }

    // v0.10.8: the old guard only exempted muted+looping, so the
    // Muse charm animation (short, muted, not looping) tapped in
    // the header was hijacked into the black native player
    // (screenshot 2026-12-23: 8 s, muted, black). Now only a
    // genuinely watchable video goes fullscreen: not muted, not
    // looping, longer than 15 s (when duration is known), not
    // inside the charm/status-avatar, and rendered large.
    private static let videoJS = """
    (function(){
      if (window.__qmVideoGuard) return; window.__qmVideoGuard = 1;
      var lastTap = 0;
      // Belt-and-braces with allowsInlineMediaPlayback: stamp
      // playsinline on every video the page mounts, so WebKit
      // never promotes ambient media to the native player.
      function stamp(v){ try{ v.setAttribute('playsinline',''); v.setAttribute('webkit-playsinline',''); }catch(_){} }
      function scan(root){ if(!root||!root.querySelectorAll) return; if(root.tagName==='VIDEO') stamp(root); var vs=root.querySelectorAll('video'); for(var i=0;i<vs.length;i++) stamp(vs[i]); }
      scan(document);
      // v0.11.0: only inspect added nodes, not the whole DOM on
      // every mutation (chat pages mutate constantly).
      try{ new MutationObserver(function(muts){ for(var i=0;i<muts.length;i++){ var ns=muts[i].addedNodes; for(var j=0;j<ns.length;j++){ if(ns[j].nodeType===1) scan(ns[j]); } } }).observe(document.documentElement,{childList:true,subtree:true}); }catch(_){}
      document.addEventListener('pointerdown', function(){ lastTap = Date.now(); }, true);
      document.addEventListener('play', function(e){
        var v = e.target;
        if (!v || v.tagName !== 'VIDEO') return;
        if (v.muted || v.loop) return;
        if (isFinite(v.duration) && v.duration > 0 && v.duration <= 15) return;
        var el = v;
        for (var i = 0; i < 10 && el; i++) {
          var cls = (typeof el.className === 'string') ? el.className : '';
          if (cls.indexOf('hatch-muse-charm') >= 0 || cls.indexOf('status-avatar') >= 0) return;
          el = el.parentElement;
        }
        var r = v.getBoundingClientRect ? v.getBoundingClientRect() : {width:0,height:0};
        if (r.width < 160 || r.height < 90) return;
        if (Date.now() - lastTap > 1200) return;
        if (v.webkitEnterFullscreen) { try { v.webkitEnterFullscreen(); } catch(_){} }
      }, true);
    })();
    """

    func noteWebView(_ webView: WKWebView, accountID: String) {
        viewAccounts[ObjectIdentifier(webView)] = accountID
    }

    // MARK: WKDownload lifecycle

    func attach(_ download: WKDownload, accountID: String) {
        download.delegate = self
        let key = Self.key(download)
        liveDownloads[key] = download
        accounts[key] = accountID
        let name = download.originalRequest?.url?.lastPathComponent ?? "文件"
        names[key] = name
        DownloadManager.shared.begin(id: key, name: name)
        QMLog.add("dl start \(accountID) \(name)")
        observations[key] = download.progress.observe(\.fractionCompleted, options: [.new]) { _, _ in
            let f = download.progress.fractionCompleted
            DispatchQueue.main.async { DownloadManager.shared.update(id: key, fraction: f) }
        }
    }

    func download(_ download: WKDownload, decideDestinationUsing response: URLResponse,
                  suggestedFilename: String,
                  completionHandler: @escaping (URL?) -> Void) {
        let clean = DownloadManager.sanitize(suggestedFilename, mime: response.mimeType)
        let dest = DownloadManager.uniqueDestination(clean)
        names[Self.key(download)] = dest.lastPathComponent
        QMLog.add("dl dest \(dest.lastPathComponent)")
        completionHandler(dest)
    }

    func downloadDidFinish(_ download: WKDownload) {
        let key = Self.key(download)
        let name = names[key] ?? "文件"
        QMLog.add("dl done \(name)")
        cleanup(key)
        DownloadManager.shared.finish(name: name)
    }

    func download(_ download: WKDownload, didFailWithError error: Error, resumeData: Data?) {
        let key = Self.key(download)
        let name = names[key] ?? "文件"
        let human = Self.humanMessage(error)
        QMLog.add("dl fail \(name) \(error.localizedDescription)")
        QMLog.flush()
        var resumeFile: String?
        if let data = resumeData {
            let fn = "\(key).resume"
            if (try? data.write(to: DownloadManager.resumeDir.appendingPathComponent(fn))) != nil {
                resumeFile = fn
            }
        }
        DownloadManager.shared.addFailure(FailedDownload(
            id: key, name: name, message: human,
            accountID: accounts[key] ?? "", date: Date().timeIntervalSince1970,
            resumeFile: resumeFile))
        cleanup(key)
    }

    func download(_ download: WKDownload, willPerformHTTPRedirection response: HTTPURLResponse,
                  newRequest request: URLRequest,
                  decisionHandler: @escaping (WKDownload.RedirectPolicy) -> Void) {
        decisionHandler(.allow)
    }

    func download(_ download: WKDownload, didReceive challenge: URLAuthenticationChallenge,
                  completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        completionHandler(.performDefaultHandling, nil)
    }

    private func cleanup(_ key: String) {
        observations[key]?.invalidate()
        observations[key] = nil
        liveDownloads[key] = nil
        names[key] = nil
        accounts[key] = nil
        DownloadManager.shared.end(id: key)
    }

    func cancel(id: String) {
        if let d = liveDownloads[id] { d.cancel() }
        if jobs[id] != nil { cancelledJobs.insert(id) }
    }

    func resume(_ failure: FailedDownload, in webView: WKWebView) {
        guard let rf = failure.resumeFile,
              let data = try? Data(contentsOf: DownloadManager.resumeDir.appendingPathComponent(rf))
        else { return }
        webView.resumeDownload(fromResumeData: data) { [weak self] download in
            self?.attach(download, accountID: failure.accountID)
            DownloadManager.shared.removeFailure(id: failure.id)
            QMLog.add("dl resume \(failure.name)")
        }
    }

    static func humanMessage(_ error: Error) -> String {
        let ns = error as NSError
        if ns.domain == NSURLErrorDomain {
            switch ns.code {
            case NSURLErrorNotConnectedToInternet, NSURLErrorNetworkConnectionLost:
                return "网络中断，可在下载列表里继续"
            case NSURLErrorTimedOut:
                return "连接超时，可在下载列表里继续"
            case NSURLErrorCancelled:
                return "已取消"
            default:
                return "网络错误（\(ns.code)），可在下载列表里继续"
            }
        }
        return error.localizedDescription
    }

    // MARK: bridge messages (blob:/data: files built inside the page)

    func userContentController(_ ucc: WKUserContentController,
                               didReceive message: WKScriptMessage) {
        guard message.name == "qmDownload",
              let body = message.body as? [String: Any],
              let t = body["t"] as? String,
              let id = body["id"] as? String else { return }
        switch t {
        case "start":
            let rawName = (body["name"] as? String) ?? ""
            let mime = body["mime"] as? String
            let name = DownloadManager.sanitize(rawName, mime: mime)
            let total = (body["size"] as? NSNumber)?.int64Value ?? 0
            let temp = FileManager.default.temporaryDirectory
                .appendingPathComponent("qmbridge-\(id).part")
            FileManager.default.createFile(atPath: temp.path, contents: nil)
            guard let handle = try? FileHandle(forWritingTo: temp) else { return }
            let accountID = message.webView.flatMap { viewAccounts[ObjectIdentifier($0)] } ?? ""
            jobs[id] = BridgeJob(name: name, handle: handle, tempURL: temp,
                                 total: total, received: 0, accountID: accountID)
            DownloadManager.shared.begin(id: id, name: name)
            QMLog.add("dl bridge start \(name) \(total)B")
        case "chunk":
            guard var job = jobs[id], let b64 = body["data"] as? String,
                  let data = Data(base64Encoded: b64) else { return }
            if cancelledJobs.contains(id) { endJob(id, success: false); return }
            try? job.handle.write(contentsOf: data)
            job.received += Int64(data.count)
            jobs[id] = job
            if job.total > 0 {
                DownloadManager.shared.update(
                    id: id, fraction: Double(job.received) / Double(job.total))
            }
        case "end":
            guard let job = jobs[id] else { return }
            if cancelledJobs.contains(id) { endJob(id, success: false); return }
            try? job.handle.close()
            jobs[id] = nil
            let dest = DownloadManager.uniqueDestination(job.name)
            do {
                try FileManager.default.moveItem(at: job.tempURL, to: dest)
                QMLog.add("dl bridge done \(dest.lastPathComponent)")
                DownloadManager.shared.end(id: id)
                DownloadManager.shared.finish(name: dest.lastPathComponent)
            } catch {
                QMLog.add("dl bridge movefail \(error.localizedDescription)")
                endJob(id, success: false)
            }
        case "error":
            QMLog.add("dl bridge error \(body["message"] as? String ?? "?")")
            let failedName = jobs[id]?.name ?? "页面文件"
            if jobs[id] != nil { endJob(id, success: false) }
            DownloadManager.shared.addFailure(FailedDownload(
                id: id, name: failedName,
                message: "页面生成的文件没能传出来，请重试",
                accountID: "", date: Date().timeIntervalSince1970, resumeFile: nil))
        default:
            break
        }
    }

    private func endJob(_ id: String, success: Bool) {
        if let job = jobs[id] {
            try? job.handle.close()
            try? FileManager.default.removeItem(at: job.tempURL)
            jobs[id] = nil
        }
        cancelledJobs.remove(id)
        DownloadManager.shared.end(id: id)
    }

    // The bridge script: page-world, document start. Records
    // blobs as the page creates them, intercepts download
    // clicks (both real clicks and programmatic .click() on
    // detached anchors), reads the blob inside the page and
    // streams it to native in ~512 KB base64 chunks.
    static let bridgeJS = """
    (function(){
      if (window.__qmDlBridge) return;
      window.__qmDlBridge = true;
      var blobs = {};
      var seq = 0;
      var origCreate = URL.createObjectURL;
      if (origCreate) {
        URL.createObjectURL = function(obj){
          var u = origCreate.call(URL, obj);
          try { if (obj instanceof Blob) blobs[u] = obj; } catch(e){}
          return u;
        };
      }
      function post(o){ try { window.webkit.messageHandlers.qmDownload.postMessage(o); } catch(e){} }
      function pump(blob, name){
        var id = 'b' + (++seq) + Date.now().toString(36);
        post({t:'start', id:id, name:name || '', mime:blob.type || '', size:blob.size});
        var CH = 512 * 1024;
        var off = 0;
        function next(){
          if (off >= blob.size) { post({t:'end', id:id}); return; }
          var slice = blob.slice(off, off + CH);
          var r = new FileReader();
          r.onload = function(){
            var s = String(r.result || '');
            var comma = s.indexOf(',');
            post({t:'chunk', id:id, data: comma >= 0 ? s.slice(comma + 1) : s});
            off += CH;
            next();
          };
          r.onerror = function(){ post({t:'error', id:id, message:'read failed'}); };
          r.readAsDataURL(slice);
        }
        if (blob.size === 0) { post({t:'end', id:id}); } else { next(); }
      }
      function handle(url, name){
        if (blobs[url]) { pump(blobs[url], name); return; }
        fetch(url).then(function(r){ return r.blob(); })
          .then(function(b){ pump(b, name); })
          .catch(function(e){
            post({t:'error', id:'x' + Date.now().toString(36), message:String(e)});
          });
      }
      document.addEventListener('click', function(e){
        var a = (e.target && e.target.closest) ? e.target.closest('a') : null;
        if (!a || !a.href) return;
        if (a.href.indexOf('blob:') === 0 || a.href.indexOf('data:') === 0) {
          e.preventDefault();
          e.stopPropagation();
          handle(a.href, a.download || '');
        }
      }, true);
      var origClick = HTMLAnchorElement.prototype.click;
      HTMLAnchorElement.prototype.click = function(){
        var href = this.href || '';
        if (href.indexOf('blob:') === 0 || href.indexOf('data:') === 0) {
          handle(href, this.download || '');
          return;
        }
        return origClick.call(this);
      };
    })();
    """
}

// MARK: - Downloads list UI

struct DownloadsListView: View {
    let accounts: [Account]
    var onResume: (FailedDownload) -> Void
    @ObservedObject private var manager = DownloadManager.shared
    @State private var files: [DownloadedFile] = []
    @State private var preview: DownloadedFile?
    @State private var shareItem: DownloadedFile?

    var body: some View {
        NavigationStack {
            List {
                if !manager.failures.isEmpty {
                    Section("失败") {
                        ForEach(manager.failures) { f in
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(f.name).font(.subheadline)
                                    Text(f.message).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer()
                                if f.resumeFile != nil {
                                    Button("继续") { onResume(f) }
                                        .buttonStyle(.bordered)
                                }
                            }
                            .swipeActions {
                                Button("删除", role: .destructive) {
                                    manager.removeFailure(id: f.id)
                                }
                            }
                        }
                    }
                }
                Section("已下载") {
                    if files.isEmpty {
                        Text("还没有下载的文件。在网页窗里点下载，文件会出现在这里，也能在「文件」App 的 额度环 → Downloads 里找到。")
                            .font(.subheadline).foregroundStyle(.secondary)
                    }
                    ForEach(files) { f in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(f.name).font(.subheadline)
                                Text("\(Self.sizeText(f.size)) · \(f.modified.formatted(date: .abbreviated, time: .shortened))")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Button { shareItem = f } label: {
                                Image(systemName: "square.and.arrow.up")
                            }
                            .buttonStyle(.borderless)
                        }
                        .contentShape(Rectangle())
                        .onTapGesture { preview = f }
                        .swipeActions {
                            Button("删除", role: .destructive) {
                                try? FileManager.default.removeItem(at: f.url)
                                reload()
                            }
                        }
                    }
                }
            }
            .navigationTitle("下载")
            .onAppear(perform: reload)
            .onChange(of: manager.finishedTick) { _, _ in reload() }
            .sheet(item: $preview) { f in
                QuickLookPreview(url: f.url).ignoresSafeArea()
            }
            .sheet(item: $shareItem) { f in
                ShareSheet(items: [f.url])
            }
        }
    }

    private func reload() { files = DownloadManager.files() }

    static func sizeText(_ n: Int64) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.0f KB", Double(n) / 1024) }
        return String(format: "%.1f MB", Double(n) / 1048576)
    }
}

private struct QuickLookPreview: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> QLPreviewController {
        let vc = QLPreviewController()
        vc.dataSource = context.coordinator
        return vc
    }
    func updateUIViewController(_ vc: QLPreviewController, context: Context) {}
    func makeCoordinator() -> Coordinator { Coordinator(url: url) }
    final class Coordinator: NSObject, QLPreviewControllerDataSource {
        let url: URL
        init(url: URL) { self.url = url }
        func numberOfPreviewItems(in controller: QLPreviewController) -> Int { 1 }
        func previewController(_ controller: QLPreviewController,
                               previewItemAt index: Int) -> QLPreviewItem { url as NSURL }
    }
}

private struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]
    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }
    func updateUIViewController(_ vc: UIActivityViewController, context: Context) {}
}
