import AppKit
import WebKit
import UniformTypeIdentifiers

/// 内置浏览器：用系统自带的 Safari 内核，每个对话各有一组标签页，登录状态全 App 共用并且会保留。
/// 跟日常用的浏览器完全分开，读不到那边的密码和登录。

@MainActor
final class BrowserTab: NSObject, ObservableObject, Identifiable {
    let id: Int
    let webView: WKWebView
    @Published var title = ""
    @Published var url: URL?
    @Published var loading = false
    @Published var progress = 0.0
    @Published var canBack = false
    @Published var canForward = false
    @Published var failure: String?
    @Published var untrustedHost: String?      // 证书不受信任的网站：由你决定要不要继续打开
    var trusted: Set<String> = []
    var frames: [WKFrameInfo] = []             // 内嵌页面，编号从 1 开始
    var committed = true                       // false = 新网页还没连上，画面上仍是旧的
    private var obs: [NSKeyValueObservation] = []

    init(id: Int, webView: WKWebView) {
        self.id = id
        self.webView = webView
        super.init()
        func watch<V>(_ k: KeyPath<WKWebView, V>, _ f: @escaping @MainActor (BrowserTab, WKWebView) -> Void) {
            obs.append(webView.observe(k, options: [.initial, .new]) { [weak self] w, _ in
                MainActor.assumeIsolated { if let self { f(self, w) } }
            })
        }
        watch(\.title) { $0.title = $1.title ?? "" }
        watch(\.url) { $0.url = $1.url }
        watch(\.isLoading) { $0.loading = $1.isLoading }
        watch(\.estimatedProgress) { $0.progress = $1.estimatedProgress }
        watch(\.canGoBack) { $0.canBack = $1.canGoBack }
        watch(\.canGoForward) { $0.canForward = $1.canGoForward }
    }

    var name: String { !title.isEmpty ? title : url?.host ?? "新标签页" }

    func load(_ u: URL) {
        failure = nil; untrustedHost = nil
        webView.load(URLRequest(url: u))
    }

    func reload() {
        failure = nil; untrustedHost = nil
        if webView.url == nil, let url { load(url) } else { webView.reload() }
    }

    struct ScriptError: LocalizedError { let errorDescription: String? }

    /// 在隔离环境里跑脚本；网页卡住（比如弹着对话框）时不会一直等
    func js(_ body: String, _ args: [String: Any] = [:], frame: Int = 0, timeout: Double = 15) async throws -> Any? {
        let info = frames.indices.contains(frame - 1) ? frames[frame - 1] : nil
        if info == nil && frame > 0 { throw ScriptError(errorDescription: "这个内嵌页面已经不在了，重新读一次网页。") }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<Any?, Error>) in
            var done = false
            webView.callAsyncJavaScript(body, arguments: args, in: info, in: BrowserModel.world) { r in
                guard !done else { return }
                done = true
                switch r {
                case .success(let v): c.resume(returning: v)
                case .failure(let e):
                    let m = (e as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? e.localizedDescription
                    c.resume(throwing: ScriptError(errorDescription: "网页没有响应：" + m))
                }
            }
            DispatchQueue.main.asyncAfter(deadline: .now() + timeout) {
                guard !done else { return }
                done = true
                c.resume(throwing: ScriptError(errorDescription: "网页 \(Int(timeout)) 秒没有响应，可能正弹着对话框。"))
            }
        }
    }
}

struct BrowserDownload: Identifiable {
    let id = UUID()
    var name: String
    var file: URL?
    var state: State = .running
    enum State: Equatable { case running, done, failed(String) }
}

@MainActor
final class BrowserModel: NSObject, ObservableObject {
    static let world = WKContentWorld.world(name: "fcf")

    unowned let session: ChatSession
    @Published var tabs: [BrowserTab] = []
    @Published var current: Int?
    @Published var shown = false
    @Published var activity: String?                 // Claude 正在做什么（nil = 没在用）
    @Published var downloads: [BrowserDownload] = []
    @Published var focusAddress = 0
    /// 发生过、还没告诉 Claude 的事（弹窗文字、开始下载、开了新标签页）
    var notes: [String] = []
    private var nextId = 1
    private var running: [ObjectIdentifier: UUID] = [:]
    private var keep: [ObjectIdentifier: WKDownload] = [:]
    private lazy var relay = ScriptRelay(self)
    lazy var tools = BrowserTools(self)

    init(session: ChatSession) { self.session = session }

    var tab: BrowserTab? { tabs.first { $0.id == current } }

    // MARK: 标签页

    private func makeConfiguration() -> WKWebViewConfiguration {
        let c = WKWebViewConfiguration()
        c.websiteDataStore = .default()
        c.preferences.javaScriptCanOpenWindowsAutomatically = true
        c.preferences.isElementFullscreenEnabled = true
        // 报成本机 Safari 的版本：内核就是它，不带的话有些网站会当成不支持的浏览器
        let v = Bundle(path: "/Applications/Safari.app")?.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "18.0"
        c.applicationNameForUserAgent = "Version/\(v) Safari/605.1.15"
        c.userContentController.addUserScript(WKUserScript(source: BrowserScript.source, injectionTime: .atDocumentStart, forMainFrameOnly: false, in: Self.world))
        c.userContentController.add(relay, contentWorld: Self.world, name: "fcf")
        return c
    }

    @discardableResult
    func newTab(_ url: URL? = nil, configuration: WKWebViewConfiguration? = nil, select: Bool = true) -> BrowserTab {
        let w = WKWebView(frame: NSRect(x: 0, y: 0, width: 1000, height: 800), configuration: configuration ?? makeConfiguration())
        w.navigationDelegate = self
        w.uiDelegate = self
        w.allowsBackForwardNavigationGestures = true
        w.allowsMagnification = true
        let t = BrowserTab(id: nextId, webView: w)
        nextId += 1
        tabs.append(t)
        BrowserParking.park(w)
        if select || current == nil { current = t.id }
        if let url { t.load(url) }
        return t
    }

    func close(_ t: BrowserTab) {
        guard let i = tabs.firstIndex(where: { $0 === t }) else { return }
        t.webView.stopLoading()
        t.webView.navigationDelegate = nil
        t.webView.uiDelegate = nil
        t.webView.removeFromSuperview()
        tabs.remove(at: i)
        if current == t.id { current = tabs.isEmpty ? nil : tabs[min(i, tabs.count - 1)].id }
    }

    func closeAll() {
        tools.cancelAll()
        for d in keep.values { d.cancel { _ in } }
        tabs.forEach(close)
        shown = false
    }

    func toggle() {
        shown.toggle()
        if shown && tabs.isEmpty { newTab(); focusAddress += 1 }
    }

    /// 地址栏：像网址就打开，不像就搜索
    static func url(from raw: String) -> URL? {
        let s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return nil }
        if let u = URL(string: s), let sch = u.scheme?.lowercased(), ["http", "https"].contains(sch), u.host != nil { return u }
        let host = s.split(separator: "/").first.map(String.init) ?? s
        if !s.contains(" "), host.contains(".") || host.hasPrefix("localhost"), !s.contains("://"),
           let u = URL(string: (host.hasPrefix("localhost") || host.first?.isNumber == true ? "http://" : "https://") + s), u.host != nil { return u }
        var c = URLComponents(string: "https://www.bing.com/search")!
        c.queryItems = [URLQueryItem(name: "q", value: s)]
        return c.url
    }

    // MARK: 下载

    /// 下载的文件放进当前对话的文件夹；对话就在个人文件夹里时放「下载」，免得散在外面
    var downloadFolder: URL {
        let home = NSHomeDirectory()
        return URL(fileURLWithPath: session.cwd == home ? home + "/Downloads" : session.cwd)
    }

    static func freeName(_ name: String, in dir: URL) -> URL {
        var clean = (name.replacingOccurrences(of: ":", with: "-") as NSString).lastPathComponent
        while clean.hasPrefix(".") { clean.removeFirst() }
        if clean.isEmpty || clean == "/" { clean = "下载的文件" }
        let ext = (clean as NSString).pathExtension, stem = (clean as NSString).deletingPathExtension
        var u = dir.appendingPathComponent(clean), n = 2
        while FileManager.default.fileExists(atPath: u.path) {
            u = dir.appendingPathComponent(ext.isEmpty ? "\(stem) \(n)" : "\(stem) \(n).\(ext)"); n += 1
        }
        return u
    }

    func track(_ d: WKDownload, name: String) {
        d.delegate = self
        let rec = BrowserDownload(name: name)
        downloads.append(rec)
        running[ObjectIdentifier(d)] = rec.id
        keep[ObjectIdentifier(d)] = d
    }

    private func update(_ d: WKDownload, _ f: (inout BrowserDownload) -> Void) {
        guard let id = running[ObjectIdentifier(d)], let i = downloads.firstIndex(where: { $0.id == id }) else { return }
        f(&downloads[i])
        if downloads[i].state != .running { running[ObjectIdentifier(d)] = nil; keep[ObjectIdentifier(d)] = nil }
    }

    // MARK: 清除登录

    func clearLogins() {
        WKWebsiteDataStore.default().removeData(ofTypes: WKWebsiteDataStore.allWebsiteDataTypes(), modifiedSince: .distantPast) { [weak self] in
            MainActor.assumeIsolated { self?.tabs.forEach { $0.reload() } }
        }
    }

    /// 网页弹窗显示在哪个窗口上
    private var window: NSWindow? { tab?.webView.window.flatMap { $0 is BrowserParking.Lot ? nil : $0 } ?? NSApp.mainWindow }
}

/// 收网页脚本的「准备好了」：借它拿到每个内嵌页面的位置。单独一个对象，避免互相抓着不放
private final class ScriptRelay: NSObject, WKScriptMessageHandler {
    weak var model: BrowserModel?
    init(_ m: BrowserModel) { model = m }
    func userContentController(_ c: WKUserContentController, didReceive m: WKScriptMessage) {
        MainActor.assumeIsolated {
            guard let t = model?.tabs.first(where: { $0.webView === m.webView }) else { return }
            if !m.frameInfo.isMainFrame { t.frames.append(m.frameInfo) }
        }
    }
}

/// 没显示在界面上的网页停在一个看不见的窗口里：后台对话里的网页也能照常加载和操作
@MainActor
enum BrowserParking {
    final class Lot: NSWindow {
        override var canBecomeKey: Bool { false }
        override var canBecomeMain: Bool { false }
    }
    private static let lot: Lot = {
        let w = Lot(contentRect: NSRect(x: -20000, y: -20000, width: 1000, height: 800), styleMask: .borderless, backing: .buffered, defer: false)
        w.isReleasedWhenClosed = false
        w.ignoresMouseEvents = true
        w.isExcludedFromWindowsMenu = true
        w.collectionBehavior = [.stationary, .ignoresCycle, .transient]
        w.hasShadow = false
        return w
    }()

    static func park(_ v: WKWebView) {
        // 窗口在屏幕外时系统会把网页当成「看不见」而暂停，关掉这个判断
        let sel = NSSelectorFromString("_setWindowOcclusionDetectionEnabled:")
        if v.responds(to: sel), let imp = v.method(for: sel) {
            typealias F = @convention(c) (AnyObject, Selector, Bool) -> Void
            unsafeBitCast(imp, to: F.self)(v, sel, false)
        }
        v.removeFromSuperview()
        v.translatesAutoresizingMaskIntoConstraints = true
        v.autoresizingMask = []
        v.frame = NSRect(x: 0, y: 0, width: max(v.frame.width, 700), height: max(v.frame.height, 600))
        lot.contentView?.addSubview(v)
        if !lot.isVisible { lot.orderBack(nil) }
    }
}

// MARK: 网页加载

extension BrowserModel: WKNavigationDelegate {
    private func tab(of w: WKWebView) -> BrowserTab? { tabs.first { $0.webView === w } }

    func webView(_ w: WKWebView, decidePolicyFor a: WKNavigationAction, preferences: WKWebpagePreferences,
                 decisionHandler: @escaping @MainActor (WKNavigationActionPolicy, WKWebpagePreferences) -> Void) {
        preferences.preferredContentMode = .desktop
        let scheme = a.request.url?.scheme?.lowercased() ?? ""
        if a.shouldPerformDownload { decisionHandler(.download, preferences); return }
        // 只认网页地址；「在某某 App 里打开」这类跳转不跟
        if !["http", "https", "about", "blob", "data"].contains(scheme) {
            notes.append("网页想打开别的应用（\(scheme)），已拦下。")
            decisionHandler(.cancel, preferences); return
        }
        decisionHandler(.allow, preferences)
    }

    func webView(_ w: WKWebView, decidePolicyFor r: WKNavigationResponse, decisionHandler: @escaping @MainActor (WKNavigationResponsePolicy) -> Void) {
        let cd = (r.response as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Disposition")?.lowercased() ?? ""
        decisionHandler(!r.canShowMIMEType || cd.hasPrefix("attachment") ? .download : .allow)
    }

    func webView(_ w: WKWebView, navigationAction a: WKNavigationAction, didBecome d: WKDownload) {
        track(d, name: a.request.url?.lastPathComponent ?? "文件")
    }

    func webView(_ w: WKWebView, navigationResponse r: WKNavigationResponse, didBecome d: WKDownload) {
        track(d, name: r.response.suggestedFilename ?? "文件")
    }

    func webView(_ w: WKWebView, didStartProvisionalNavigation n: WKNavigation!) {
        guard let t = tab(of: w) else { return }
        t.failure = nil; t.untrustedHost = nil; t.committed = false
    }

    func webView(_ w: WKWebView, didCommit n: WKNavigation!) {
        tab(of: w)?.frames = []
        tab(of: w)?.committed = true
    }

    func webView(_ w: WKWebView, didFailProvisionalNavigation n: WKNavigation!, withError e: Error) { failed(w, e) }
    func webView(_ w: WKWebView, didFail n: WKNavigation!, withError e: Error) { failed(w, e) }

    private func failed(_ w: WKWebView, _ e: Error) {
        let e = e as NSError
        tab(of: w)?.committed = true
        // 取消、转成下载都不算出错
        guard let t = tab(of: w), e.code != NSURLErrorCancelled, !(e.domain == "WebKitErrorDomain" && e.code == 102) else { return }
        let u = e.userInfo[NSURLErrorFailingURLErrorKey] as? URL
        if [NSURLErrorServerCertificateUntrusted, NSURLErrorServerCertificateHasBadDate, NSURLErrorServerCertificateHasUnknownRoot, NSURLErrorServerCertificateNotYetValid].contains(e.code) {
            t.untrustedHost = u?.host
            t.failure = "\(u?.host ?? "这个网站")的安全证书不受信任。公司测试环境常见，不熟悉的网站别继续。"
        } else {
            t.failure = "打不开\(u?.host.map { " \($0)" } ?? "这个网页")：\(e.localizedDescription)"
        }
        if let u { t.url = u }
    }

    func webView(_ w: WKWebView, didReceive c: URLAuthenticationChallenge,
                 completionHandler: @escaping @MainActor (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        if c.protectionSpace.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           let t = tab(of: w), t.trusted.contains(c.protectionSpace.host), let trust = c.protectionSpace.serverTrust {
            completionHandler(.useCredential, URLCredential(trust: trust)); return
        }
        completionHandler(.performDefaultHandling, nil)
    }

    func webViewWebContentProcessDidTerminate(_ w: WKWebView) {
        tab(of: w)?.failure = "这个网页崩溃了，点刷新重新打开。"
    }
}

// MARK: 新窗口、弹窗、选文件

extension BrowserModel: WKUIDelegate {
    func webView(_ w: WKWebView, createWebViewWith c: WKWebViewConfiguration, for a: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? {
        let t = newTab(configuration: c)
        notes.append("网页打开了新标签页 \(t.id)，已切换过去。")
        return t.webView
    }

    func webViewDidClose(_ w: WKWebView) { if let t = tab(of: w) { close(t) } }

    private func ask(_ w: WKWebView, _ text: String, cancel: Bool, field: NSTextField? = nil, done: @escaping @MainActor (Bool) -> Void) {
        let a = NSAlert()
        a.messageText = w.url?.host ?? "网页提示"
        a.informativeText = String(text.prefix(1000))
        a.accessoryView = field
        a.addButton(withTitle: "好")
        if cancel { a.addButton(withTitle: "取消") }
        if let window { a.beginSheetModal(for: window) { r in MainActor.assumeIsolated { done(r == .alertFirstButtonReturn) } } }
        else { done(false) }
    }

    func webView(_ w: WKWebView, runJavaScriptAlertPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping @MainActor () -> Void) {
        // Claude 操作时弹出的提示直接转告它，不挡着
        if activity != nil { notes.append("网页弹出提示：" + String(m.prefix(500))); completionHandler(); return }
        ask(w, m, cancel: false) { _ in completionHandler() }
    }

    func webView(_ w: WKWebView, runJavaScriptConfirmPanelWithMessage m: String, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping @MainActor (Bool) -> Void) {
        ask(w, m, cancel: true) { [weak self] ok in
            self?.notes.append("网页问「\(m.prefix(300))」，用户选了\(ok ? "好" : "取消")。")
            completionHandler(ok)
        }
    }

    func webView(_ w: WKWebView, runJavaScriptTextInputPanelWithPrompt p: String, defaultText: String?, initiatedByFrame f: WKFrameInfo,
                 completionHandler: @escaping @MainActor (String?) -> Void) {
        let field = NSTextField(string: defaultText ?? "")
        field.frame = NSRect(x: 0, y: 0, width: 260, height: 24)
        ask(w, p, cancel: true, field: field) { completionHandler($0 ? field.stringValue : nil) }
    }

    func webView(_ w: WKWebView, runOpenPanelWith p: WKOpenPanelParameters, initiatedByFrame f: WKFrameInfo, completionHandler: @escaping @MainActor ([URL]?) -> Void) {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = p.allowsMultipleSelection
        panel.canChooseDirectories = p.allowsDirectories
        panel.directoryURL = URL(fileURLWithPath: session.cwd)
        let done: (NSApplication.ModalResponse) -> Void = { r in MainActor.assumeIsolated { completionHandler(r == .OK ? panel.urls : nil) } }
        if let window { panel.beginSheetModal(for: window, completionHandler: done) } else { completionHandler(nil) }
    }
}

// MARK: 下载过程

extension BrowserModel: WKDownloadDelegate {
    /// 能直接安装或运行的文件
    private static let installers: Set<String> = ["dmg", "pkg", "mpkg", "app", "command", "sh", "tool", "terminal", "scpt", "applescript", "jar", "exe", "msi", "bat", "mobileconfig"]

    func download(_ d: WKDownload, decideDestinationUsing r: URLResponse, suggestedFilename name: String, completionHandler: @escaping @MainActor (URL?) -> Void) {
        let place: @MainActor () -> Void = { [weak self] in
            guard let self else { completionHandler(nil); return }
            let u = Self.freeName(name, in: self.downloadFolder)
            self.update(d) { $0.name = u.lastPathComponent; $0.file = u }
            completionHandler(u)
        }
        guard activity != nil, Self.installers.contains((name as NSString).pathExtension.lowercased()) else { place(); return }
        // Claude 下载安装包、脚本这类能运行的文件前先问
        Task {
            let a = await session.askBrowser("下载 \(name)", detail: r.url?.absoluteString ?? "", host: r.url?.host ?? "", always: false)
            if a.ok { place() } else {
                self.update(d) { $0.state = .failed("你没有同意下载") }
                completionHandler(nil)
            }
        }
    }

    func downloadDidFinish(_ d: WKDownload) {
        guard let id = running[ObjectIdentifier(d)], let f = downloads.first(where: { $0.id == id })?.file else { return }
        // 跟普通浏览器一样打上「来自网络」的标记，打开时系统会照常检查
        var u = f, v = URLResourceValues()
        v.quarantineProperties = [kLSQuarantineAgentNameKey as String: "FCF启动claude code", kLSQuarantineTypeKey as String: kLSQuarantineTypeWebDownload as String]
        try? u.setResourceValues(v)
        update(d) { $0.state = .done }
        notes.append("已下载：" + f.path)
    }

    func download(_ d: WKDownload, didFailWithError e: Error, resumeData: Data?) {
        update(d) { if $0.state == .running { $0.state = .failed(e.localizedDescription) } }
        notes.append("下载失败：" + e.localizedDescription)
    }
}
