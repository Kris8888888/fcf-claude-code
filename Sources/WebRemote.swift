import Foundation
import Network
import CryptoKit
import UniformTypeIdentifiers
import AppKit
import Combine

// MARK: - 网页远程：同一个网络里的其他电脑，用浏览器打开地址、输入访问码，就能看和继续这台电脑上的对话
//
// 只在设置里开启后才监听端口。所有操作都走客户端现有的对话（ChatSession），两边看到的是同一份。
// 网页发来的消息：如果那个对话是「全部放行」，先切回「每步询问」，改文件、跑命令都要在网页上点确认。

final class WebRemote: ObservableObject {
    static let shared = WebRemote()
    /// 仅用于测试：DUIHUATAI_WEB_PORT 换个端口，避免和正在用的客户端抢
    static let port: UInt16 = UInt16(ProcessInfo.processInfo.environment["DUIHUATAI_WEB_PORT"] ?? "") ?? 8848
    /// 外网访问的入口：只在本机 127.0.0.1 上，HTTPS，由 RelayClient 把云服务器转来的连接接到这里
    static let relayPort: UInt16 = UInt16(ProcessInfo.processInfo.environment["DUIHUATAI_RELAY_PORT"] ?? "") ?? 8849

    @Published private(set) var running = false
    @Published private(set) var clients = 0          // 正在看的浏览器数
    @Published var error = ""
    @Published private(set) var code: String

    weak var app: AppState?
    private var listener: NWListener?
    private let queue = DispatchQueue(label: "webremote")
    private var tokens = Set<String>()
    private var failures: [String: (count: Int, until: Date)] = [:]
    private var totalFailures = 0
    private var streams: [ObjectIdentifier: NWConnection] = [:]
    private var pollTimer: Timer?
    private var lastSigs: [String: Int] = [:]
    private var lastListSig = 0
    private var relayListener: NWListener?

    var enabled: Bool { UserDefaults.standard.bool(forKey: "webRemoteOn") }

    init() {
        if let c = UserDefaults.standard.string(forKey: "webRemoteCode"), c.count == 6 { code = c }
        else { code = Self.newCode(); UserDefaults.standard.set(code, forKey: "webRemoteCode") }
    }

    static func newCode() -> String { String(format: "%06d", Int.random(in: 0...999_999)) }

    /// 有新的浏览器登录：系统通知 + 微信（绑过且最近聊过时）+ 日志
    private func noteLogin(_ t: String, viaRelay: Bool, from: String) {
        logins[t] = (Date(), viaRelay, from)
        let time = Date().formatted(date: .omitted, time: .shortened)
        let body = viaRelay ? "\(time) 从外网（经云服务器）登录。不是你的话，去设置 → 网页远程点「全部退出」并换访问码。"
                            : "\(time) 从局域网 \(from) 登录。"
        Notifier.shared.remind(title: "网页远程有新的浏览器登录", body: body)
        if viaRelay, WeixinBridge.shared.account != nil { WeixinBridge.shared.reply("【提醒】网页远程有新的浏览器从外网登录（\(time)）。不是你的话，回电脑上的设置 → 网页远程点「全部退出」。") }
        AppLog.write("网页远程新登录：\(viaRelay ? "外网" : "局域网 \(from)")")
    }

    /// 让所有已登录的浏览器退出（要重新输访问码）
    func kickAll() {
        queue.async { self.tokens.removeAll() }
        logins.removeAll()
        broadcast("logout")
        AppLog.write("网页远程：全部浏览器已退出")
    }

    /// 换一个访问码：已经登录的浏览器都要重新输入
    func regenerateCode() {
        code = Self.newCode()
        UserDefaults.standard.set(code, forKey: "webRemoteCode")
        queue.async { self.tokens.removeAll() }
        logins.removeAll()
        broadcast("logout")
    }

    func setEnabled(_ on: Bool) {
        UserDefaults.standard.set(on, forKey: "webRemoteOn")
        on ? start() : stop()
        if !on && RelayClient.shared.enabled { RelayClient.shared.setEnabled(false) }   // 网页远程关了，外网入口也一起关
    }

    func startIfEnabled() { if enabled { start() } }

    // MARK: 监听

    func start() {
        guard listener == nil else { return }
        error = ""
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: Self.port)!)
            l.stateUpdateHandler = { [weak self] st in
                DispatchQueue.main.async {
                    switch st {
                    case .ready: self?.running = true
                    case .failed(let e):
                        self?.running = false
                        self?.error = "启动失败：\(e.localizedDescription)。可能 \(Self.port) 端口被别的程序占用了。"
                        self?.listener = nil
                    case .cancelled: self?.running = false
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] c in self?.accept(c) }
            l.start(queue: queue)
            listener = l
            startPolling()
        } catch {
            self.error = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel(); listener = nil
        queue.async {
            for c in self.streams.values { c.cancel() }
            self.streams.removeAll()
            self.tokens.removeAll()
        }
        pollTimer?.invalidate(); pollTimer = nil
        running = false
        clients = 0
    }

    /// 这台电脑在网络里的地址（给另一台电脑用）
    static func addresses() -> [String] {
        var out: [String] = []
        // 电脑名.local：换了网络、IP 变了也能用
        let r = Shell.run("/usr/sbin/scutil", ["--get", "LocalHostName"], timeout: 3)
        let name = r.output.trimmingCharacters(in: .whitespacesAndNewlines)
        if r.code == 0, !name.isEmpty, !name.contains(" ") { out.append("http://\(name).local:\(port)") }
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return out }
        defer { freeifaddrs(ifaddr) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let a = p.pointee
            guard let sa = a.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  (Int32(a.ifa_flags) & IFF_LOOPBACK) == 0, (Int32(a.ifa_flags) & IFF_UP) != 0 else { continue }
            let name = String(cString: a.ifa_name)
            guard name.hasPrefix("en") else { continue }       // 只要有线/无线网卡，不要虚拟网卡
            var buf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            getnameinfo(sa, socklen_t(sa.pointee.sa_len), &buf, socklen_t(buf.count), nil, 0, NI_NUMERICHOST)
            out.append("http://\(String(cString: buf)):\(port)")
        }
        return out
    }

    // MARK: HTTP

    private struct Request {
        var method = "", path = "", query: [String: String] = [:]
        var headers: [String: String] = [:]
        var body = Data()
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:] }
        /// 登录凭据：优先 cookie；有的手机浏览器在自签证书的网站上不存 cookie，所以也认请求头 / 参数 t
        var token: String? {
            if let h = headers["x-fcf-token"], !h.isEmpty { return h }
            if let q = query["t"], !q.isEmpty { return q }
            for part in (headers["cookie"] ?? "").split(separator: ";") {
                let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
                if kv.count == 2, kv[0] == "fcfrc" { return String(kv[1]) }
            }
            return nil
        }
        var remote = ""
    }

    private func accept(_ c: NWConnection, relay: Bool = false) {
        c.start(queue: queue)
        read(c, Data())
    }

    // MARK: 外网入口（经云服务器）

    /// 外网最近一次有访问的时间（自动关闭用）
    private(set) var lastRelayActivity = Date.distantPast
    /// 已登录的浏览器：通行证 -> 登录时间、是不是外网
    @Published private(set) var logins: [String: (at: Date, viaRelay: Bool, from: String)] = [:]

    func startRelayEntrance(host: String) {
        guard relayListener == nil else { return }
        guard let identity = RelayTLS.identity(host: host) else { error = "外网访问：生成加密证书失败"; return }
        let tls = NWProtocolTLS.Options()
        sec_protocol_options_set_local_identity(tls.securityProtocolOptions, identity)
        let params = NWParameters(tls: tls, tcp: .init())
        params.allowLocalEndpointReuse = true
        params.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: Self.relayPort)!)
        do {
            let l = try NWListener(using: params)
            l.newConnectionHandler = { [weak self] c in self?.accept(c, relay: true) }
            l.stateUpdateHandler = { [weak self] st in
                if case .failed(let e) = st { DispatchQueue.main.async { self?.error = "外网入口启动失败：\(e.localizedDescription)"; self?.relayListener = nil } }
            }
            l.start(queue: queue)
            relayListener = l
        } catch {
            self.error = "外网入口启动失败：\(error.localizedDescription)"
        }
    }

    /// 是不是从外网入口（本机 8849）进来的连接
    private static func isRelay(_ c: NWConnection) -> Bool {
        if case .hostPort(_, let port)? = c.currentPath?.localEndpoint { return port.rawValue == relayPort }
        return false
    }

    func stopRelayEntrance() {
        relayListener?.cancel(); relayListener = nil
    }

    /// 外网来的访问先过「网址口令」：地址里 k 对了就发一张通行 cookie；没有就回 404，看起来像这里什么都没有
    private func relayGate(_ r: Request, _ c: NWConnection) -> Bool {
        let secret = RelayClient.shared.secret
        let pass = RelayClient.hmac(secret, "gate")
        // 文件票据：网页预览、下载文件时用的临时凭据，只能取那一个文件
        if r.path == "/api/file", let tk = r.query["ticket"], Self.ticket(tk) != nil { return true }
        // 网址口令：带在网址参数或请求头里都认（页面会给每个请求带上，不依赖 cookie）
        if let k = r.query["k"] ?? r.headers["x-fcf-gate"], k == secret {
            if r.path == "/" || r.path == "/index.html" {
                send(c, "200 OK", "text/html; charset=utf-8", Data(WebRemotePage.html.utf8),
                     extra: ["Set-Cookie: fcfgate=\(pass); Path=/; HttpOnly; Secure; SameSite=Lax; Max-Age=2592000", "Referrer-Policy: no-referrer"])
                return false
            }
            return true
        }
        for part in (r.headers["cookie"] ?? "").split(separator: ";") {
            let kv = part.trimmingCharacters(in: .whitespaces).split(separator: "=", maxSplits: 1)
            if kv.count == 2, kv[0] == "fcfgate", kv[1] == pass { return true }
        }
        send(c, "404 Not Found", "text/plain", Data("Not Found".utf8))
        return false
    }

    private func read(_ c: NWConnection, _ acc: Data) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 1 << 16) { [weak self] data, _, done, err in
            guard let self else { return }
            var buf = acc
            if let data { buf.append(data) }
            if let r = self.parse(buf, c) { self.route(r, c); return }
            if done || err != nil || buf.count > Self.maxUpload + 1_000_000 { c.cancel(); return }
            self.read(c, buf)
        }
    }

    private func parse(_ d: Data, _ c: NWConnection) -> Request? {
        guard let end = d.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        guard let head = String(data: d[d.startIndex..<end.lowerBound], encoding: .utf8) else { return nil }
        var r = Request()
        let lines = head.components(separatedBy: "\r\n")
        let first = lines[0].split(separator: " ")
        guard first.count >= 2 else { return nil }
        r.method = String(first[0])
        let target = String(first[1])
        let comps = URLComponents(string: target)
        r.path = comps?.path ?? target
        for q in comps?.queryItems ?? [] { r.query[q.name] = q.value ?? "" }
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                r.headers[l[..<i].lowercased()] = l[l.index(after: i)...].trimmingCharacters(in: .whitespaces)
            }
        }
        let len = Int(r.headers["content-length"] ?? "0") ?? 0
        let bodyStart = end.upperBound
        guard d.count - (bodyStart - d.startIndex) >= len else { return nil }
        r.body = d[bodyStart..<(bodyStart + len)]
        if case .hostPort(let h, _) = c.endpoint { r.remote = "\(h)" }
        return r
    }

    private func send(_ c: NWConnection, _ status: String, _ type: String, _ body: Data, extra: [String] = []) {
        var h = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for e in extra { h += e + "\r\n" }
        h += "\r\n"
        var out = Data(h.utf8); out.append(body)
        c.send(content: out, completion: .contentProcessed { _ in c.cancel() })
    }

    private func json(_ c: NWConnection, _ obj: Any, status: String = "200 OK", extra: [String] = []) {
        let d = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        send(c, status, "application/json; charset=utf-8", d, extra: extra)
    }

    private func route(_ r: Request, _ c: NWConnection) {
        if Self.isRelay(c) {
            DispatchQueue.main.async { self.lastRelayActivity = Date() }
            if !relayGate(r, c) { return }
        }
        if r.method == "GET" && (r.path == "/" || r.path == "/index.html") {
            send(c, "200 OK", "text/html; charset=utf-8", Data(WebRemotePage.html.utf8)); return
        }
        if r.path == "/api/login" && r.method == "POST" { login(r, c); return }
        // 主题只是几个颜色值：登录页也要用，不需要访问码
        if r.path == "/api/theme" { DispatchQueue.main.async { let t = Self.theme(); self.queue.async { self.json(c, t) } }; return }
        if r.path == "/api/file", r.query["ticket"] != nil { DispatchQueue.global(qos: .userInitiated).async { self.serveFile(r, c) }; return }
        guard let t = r.token, tokens.contains(t) else { json(c, ["error": "需要访问码"], status: "401 Unauthorized"); return }
        if r.path == "/api/events" { openStream(c); return }
        if r.path == "/api/upload" && r.method == "POST" { DispatchQueue.global(qos: .userInitiated).async { self.receiveUpload(r, c) }; return }
        if r.path == "/api/file" { DispatchQueue.global(qos: .userInitiated).async { self.serveFile(r, c) }; return }
        // 其余都在主线程读写客户端的数据
        DispatchQueue.main.async {
            let (status, obj) = self.handle(r)
            self.queue.async { self.json(c, obj, status: status) }
        }
    }

    private func login(_ r: Request, _ c: NWConnection) {
        let who = r.remote
        // 防猜码：同一来源每错 5 次锁一段时间，越锁越久（1、2、4…分钟，最长 1 小时）；
        // 所有来源合计错 20 次起每 20 次提醒你一次。外网来的都算同一个来源（经中转进来），换 IP 也绕不开
        if let f = failures[who], f.until > Date() {
            let m = Int(ceil(f.until.timeIntervalSinceNow / 60))
            json(c, ["error": "输错太多次，请 \(m) 分钟后再试"], status: "429 Too Many Requests"); return
        }
        let given = (r.json["code"] as? String ?? "").trimmingCharacters(in: .whitespaces)
        let current = DispatchQueue.main.sync { code }
        guard given == current else {
            var f = failures[who] ?? (0, .distantPast)
            f.count += 1
            if f.count % 5 == 0 {
                let mins = min(60.0, pow(2.0, Double(f.count / 5 - 1)))
                f.until = Date().addingTimeInterval(mins * 60)
            }
            failures[who] = f
            totalFailures += 1
            if totalFailures % 20 == 0 {
                let n = totalFailures, relay = Self.isRelay(c)
                DispatchQueue.main.async {
                    Notifier.shared.remind(title: "有人在反复试网页远程的访问码", body: "已经输错 \(n) 次\(relay ? "（从外网）" : "（从公司内网）")。不是你的话，到设置 → 网页远程换一个访问码\(relay ? "和网址口令" : "")。")
                    if relay, WeixinBridge.shared.account != nil { WeixinBridge.shared.reply("【提醒】网页远程的访问码已被从外网输错 \(n) 次。不是你的话，回电脑上换访问码和网址口令。") }
                }
            }
            json(c, ["error": "访问码不对"], status: "403 Forbidden"); return
        }
        failures[who] = nil
        totalFailures = 0
        let t = UUID().uuidString + UUID().uuidString
        tokens.insert(t)
        let viaRelay = Self.isRelay(c)
        DispatchQueue.main.async { self.noteLogin(t, viaRelay: viaRelay, from: who) }
        json(c, ["ok": true, "token": t], extra: ["Set-Cookie: fcfrc=\(t); Path=/; HttpOnly; SameSite=Lax; Max-Age=2592000"])
    }

    // MARK: 实时推送（Server-Sent Events）

    private func openStream(_ c: NWConnection) {
        let h = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nCache-Control: no-store\r\nConnection: keep-alive\r\nX-Accel-Buffering: no\r\n\r\nretry: 2000\n\nevent: hello\ndata: {}\n\n"
        c.send(content: Data(h.utf8), completion: .contentProcessed { _ in })
        let id = ObjectIdentifier(c)
        streams[id] = c
        c.stateUpdateHandler = { [weak self] st in
            switch st {
            case .failed, .cancelled: self?.queue.async { self?.streams[id] = nil; self?.updateClients() }
            default: break
            }
        }
        updateClients()
    }

    private func updateClients() {
        let n = streams.count
        DispatchQueue.main.async { self.clients = n }
    }

    private func broadcast(_ event: String, _ data: String = "{}") {
        queue.async {
            let msg = Data("event: \(event)\ndata: \(data)\n\n".utf8)
            for (id, c) in self.streams {
                c.send(content: msg, completion: .contentProcessed { [weak self] e in
                    if e != nil { self?.queue.async { self?.streams[id] = nil; c.cancel(); self?.updateClients() } }
                })
            }
        }
    }

    /// 每 0.3 秒比对一次：列表或某个对话有变化就通知网页去取（有人在看时才比对）
    private func startPolling() {
        pollTimer?.invalidate()
        var ticks = 0
        let t = Timer(timeInterval: 0.3, repeats: true) { [weak self] _ in
            guard let self, self.clients > 0, let app = self.app else { return }
            ticks += 1
            if ticks % 50 == 0 { self.broadcast("ping") }       // 15 秒一次心跳，防止中间设备断开空闲连接
            var listSig = Hasher()
            for r in app.remoteRows() { listSig.combine(r.id); listSig.combine(r.title); listSig.combine(r.busy); listSig.combine(r.live?.needsAttention ?? false) }
            let ls = listSig.finalize()
            if ls != self.lastListSig { self.lastListSig = ls; self.broadcast("list") }
            for s in app.sessions {
                var h = Hasher()
                h.combine(s.items.count); h.combine(s.busy); h.combine(s.status); h.combine(s.needsAttention); h.combine(s.title)
                if let last = s.items.last { h.combine(last.text.utf16.count); h.combine(last.streaming); h.combine(last.resolved); h.combine("\(last.toolState)") }
                h.combine(s.items.filter { $0.kind == .tool && $0.toolState == .running }.count)
                let sig = h.finalize(), key = s.id.uuidString
                if self.lastSigs[key] != sig { self.lastSigs[key] = sig; self.broadcast("session", "{\"id\":\"\(key)\"}") }
            }
        }
        RunLoop.main.add(t, forMode: .common)
        pollTimer = t
    }

    // MARK: 接口（主线程）

    private func handle(_ r: Request) -> (String, Any) {
        guard let app else { return ("503 Service Unavailable", ["error": "客户端还没准备好"]) }
        let b = r.json
        switch (r.method, r.path) {
        case ("GET", "/api/me"):
            return ("200 OK", ["ok": true, "host": Host.current().localizedName ?? "这台电脑"])
        case ("GET", "/api/theme"):
            return ("200 OK", Self.theme())
        case ("GET", "/api/list"):
            return ("200 OK", list(app))
        case ("GET", "/api/session"):
            guard let s = app.openRemote(r.query["id"] ?? "") else { return ("404 Not Found", ["error": "找不到这个对话"]) }
            return ("200 OK", snapshot(s, limit: Int(r.query["limit"] ?? "") ?? 160))
        case ("POST", "/api/new"):
            let s = ChatSession(cwd: app.lastFolder)
            s.enterRemoteMode(strict: true)
            app.addBackground(s)
            return ("200 OK", ["id": s.id.uuidString])
        default: break
        }
        guard r.method == "POST", let s = app.openRemote(b["id"] as? String ?? "") else { return ("404 Not Found", ["error": "找不到这个对话"]) }
        let item = (b["item"] as? String).flatMap { iid in s.items.first { $0.id.uuidString == iid } }
        switch r.path {
        case "/api/ticket":
            let fid = b["f"] as? String ?? ""
            guard Self.files(in: s).contains(where: { Self.fileId($0) == fid }) else { return ("404 Not Found", ["error": "文件不在这个对话里"]) }
            return ("200 OK", ["ticket": Self.makeTicket(sid: s.id.uuidString, fid: fid)])
        case "/api/send":
            let text = (b["text"] as? String ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let ups = (b["uploads"] as? [String] ?? []).compactMap(Self.upload)
            var images: [NSImage] = [], files: [URL] = []
            for u in ups {
                if ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif"].contains(u.pathExtension.lowercased()), let img = NSImage(contentsOf: u) { images.append(img) }
                else { files.append(u) }
            }
            guard !text.isEmpty || !ups.isEmpty else { return ("400 Bad Request", ["error": "消息是空的"]) }
            // 远程来的消息不用「全部放行」：改文件、跑命令都要在网页上确认
            // 回到电脑上发消息时会自动换回原来的模式
            s.enterRemoteMode()
            s.send(text: text, images: images, files: files)
        case "/api/stop": s.interrupt()
        case "/api/allow":
            guard let item else { return ("404 Not Found", ["error": "这一步已经处理过了"]) }
            s.allow(item, always: b["always"] as? Bool ?? false)
        case "/api/deny":
            guard let item else { return ("404 Not Found", ["error": "这一步已经处理过了"]) }
            s.deny(item, reason: b["reason"] as? String ?? "")
        case "/api/answer":
            guard let item, let answers = b["answers"] as? [String: String] else { return ("400 Bad Request", ["error": "回答不完整"]) }
            s.answerQuestion(item, answers: answers)
        default:
            return ("404 Not Found", ["error": "没有这个接口"])
        }
        return ("200 OK", ["ok": true])
    }

    private func list(_ app: AppState) -> [String: Any] {
        let rows = app.remoteRows()
        func rowJSON(_ r: SidebarRow) -> [String: Any] {
            ["id": r.live?.id.uuidString ?? r.id, "title": r.title, "date": r.date.timeIntervalSince1970,
             "busy": r.busy, "attention": r.live?.needsAttention ?? false, "pinned": app.isPinned(r)]
        }
        let pinned = rows.filter { app.isPinned($0) }
        let groups = Dictionary(grouping: rows.filter { !app.isPinned($0) }, by: \.cwd)
            .map { (cwd, rs) in (cwd, rs.sorted { $0.date > $1.date }) }
            .sorted { ($0.1.first?.date ?? .distantPast) > ($1.1.first?.date ?? .distantPast) }
        return ["pinned": pinned.map(rowJSON),
                "groups": groups.map { ["name": WeixinBridge.friendlyFolder($0.0), "rows": $0.1.map(rowJSON)] }]
    }

    private func snapshot(_ s: ChatSession, limit: Int) -> [String: Any] {
        let all = s.items
        let items = all.suffix(max(20, limit))
        return ["id": s.id.uuidString, "title": app?.title(for: s.sessionId, fallback: s.title) ?? s.title,
                "folder": WeixinBridge.friendlyFolder(s.cwd), "busy": s.busy, "status": s.status,
                "loading": s.loading, "mode": s.mode.label, "hidden": all.count - items.count,
                "items": items.map { it -> [String: Any] in
                    // 每个文件带上取文件用的票据（同一个文件反复用同一张，快过期才换）
                    var o = Self.itemJSON(it)
                    if var fs = o["files"] as? [[String: Any]] {
                        for i in fs.indices { if let fid = fs[i]["id"] as? String { fs[i]["ticket"] = Self.makeTicket(sid: s.id.uuidString, fid: fid) } }
                        o["files"] = fs
                    }
                    return o
                }]
    }

    static func itemJSON(_ it: ChatItem) -> [String: Any] {
        var o: [String: Any] = ["id": it.id.uuidString, "kind": "\(it.kind)", "text": it.text, "streaming": it.streaming]
        switch it.kind {
        case .tool:
            o["tool"] = it.toolName
            o["state"] = "\(it.toolState)"
            if let r = it.toolResult { o["result"] = String(r.prefix(3000)) }
            if let c = it.toolInput["command"] as? String { o["detail"] = String(c.prefix(2000)) }
            if it.subSteps > 0 { o["sub"] = "\(it.subSteps) 步 · \(it.subLatest)" }
        case .thinking:
            if let d = it.duration { o["duration"] = d }
        case .permission:
            o["tool"] = it.toolName
            if let c = it.toolInput["command"] as? String { o["detail"] = String(c.prefix(2000)) }
            else if let p = it.toolInput["file_path"] as? String { o["detail"] = WeixinBridge.shortPath(p) }
            else if let d = it.toolInput["detail"] as? String, !d.isEmpty { o["detail"] = String(d.prefix(2000)) }
            if it.toolName == "ExitPlanMode", let plan = it.toolInput["plan"] as? String { o["plan"] = plan }
            if let r = it.resolved { o["resolved"] = r }
        case .question:
            o["questions"] = (it.toolInput["questions"] as? [[String: Any]] ?? []).map { q in
                ["question": q["question"] as? String ?? "", "multi": q["multiSelect"] as? Bool ?? false,
                 "options": (q["options"] as? [[String: Any]] ?? []).map { ["label": $0["label"] as? String ?? "", "description": $0["description"] as? String ?? ""] }]
            }
            if let r = it.resolved { o["resolved"] = r }
        case .artifacts:
            o["files"] = it.artifacts.map { var f = fileJSON($0.url); f["created"] = $0.created; return f }
        case .user:
            o["files"] = it.files.map(fileJSON)
            o["images"] = it.images.count
        default: break
        }
        return o
    }

    // MARK: 对话里的文件：网页上看卡片、预览、下载

    /// 文件编号：路径的哈希（不把真实路径当参数传，网页只能拿对话里出现过的文件）
    static func fileId(_ url: URL) -> String {
        SHA256.hash(data: Data(url.standardizedFileURL.path.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func fileJSON(_ url: URL) -> [String: Any] {
        let i = FileKind.info(url)
        var isDir: ObjCBool = false
        let exists = FileManager.default.fileExists(atPath: url.path, isDirectory: &isDir)
        return ["id": fileId(url), "name": url.lastPathComponent, "path": WeixinBridge.shortPath(url.path), "ext": url.pathExtension.lowercased(),
                "type": i.type, "size": FileKind.size(url) ?? "", "exists": exists && !isDir.boolValue, "view": previewKind(url)]
    }

    /// 网页里怎么预览：image / pdf / video / audio / html / markdown / text / none（只能下载）
    static func previewKind(_ url: URL) -> String {
        switch url.pathExtension.lowercased() {
        case "png", "jpg", "jpeg", "gif", "webp", "bmp", "ico": return "image"
        case "svg": return "html"
        case "pdf": return "pdf"
        case "mp4", "mov", "m4v", "webm": return "video"
        case "mp3", "wav", "m4a", "aac", "ogg", "flac": return "audio"
        case "html", "htm": return "html"
        case "md", "markdown": return "markdown"
        case "txt", "log", "csv", "tsv", "json", "jsonl", "yaml", "yml", "xml", "toml", "ini", "conf", "sh", "zsh", "py", "js", "mjs", "ts", "tsx", "jsx",
             "swift", "css", "scss", "java", "kt", "go", "rs", "c", "h", "cpp", "m", "rb", "php", "sql", "vue", "srt", "vtt": return "text"
        default: return "none"
        }
    }

    /// 这个对话里出现过的文件（产物卡片 + 你随消息附带的）
    private static func files(in s: ChatSession) -> [URL] {
        s.items.flatMap { it -> [URL] in it.kind == .artifacts ? it.artifacts.map(\.url) : (it.kind == .user ? it.files : []) }
    }

    /// GET /api/file?s=对话&f=文件编号[&dl=1]：支持分段读取（视频拖进度要用）
    private func serveFile(_ r: Request, _ c: NWConnection) {
        var sid = r.query["s"] ?? "", fid = r.query["f"] ?? ""
        if let tk = r.query["ticket"] {
            guard let t = Self.ticket(tk) else { json(c, ["error": "链接过期了，回对话里重新点开文件"], status: "403 Forbidden"); return }
            (sid, fid) = t
        }
        let url: URL? = DispatchQueue.main.sync {
            guard let s = self.app?.openRemote(sid) else { return nil }
            return Self.files(in: s).first { Self.fileId($0) == fid }
        }
        guard let url, let size = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.size] as? Int,
              let fh = try? FileHandle(forReadingFrom: url) else {
            json(c, ["error": "文件不在了"], status: "404 Not Found"); return
        }
        defer { try? fh.close() }
        let view = Self.previewKind(url)
        var mime = UTType(filenameExtension: url.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        if view == "text" || view == "markdown" { mime = "text/plain; charset=utf-8" }
        if url.pathExtension.lowercased() == "svg" { mime = "image/svg+xml" }
        var extra = ["Accept-Ranges: bytes", "X-Content-Type-Options: nosniff"]
        // Claude 生成的网页放进隔离沙箱：脚本照跑，但碰不到网页远程的登录状态和接口
        if view == "html" { extra.append("Content-Security-Policy: sandbox allow-scripts allow-popups allow-forms allow-modals") }
        if r.query["dl"] == "1" {
            let enc = url.lastPathComponent.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? "file"
            extra.append("Content-Disposition: attachment; filename*=UTF-8''\(enc)")
        }
        if let range = r.headers["range"], range.hasPrefix("bytes="), size > 0 {
            let p = range.dropFirst(6).split(separator: "-", omittingEmptySubsequences: false)
            var start = Int(p.first ?? "") ?? 0
            var end = p.count > 1 ? (Int(p[1]) ?? size - 1) : size - 1
            if p.first?.isEmpty == true { start = max(0, size - end); end = size - 1 }    // bytes=-500：最后 500 字节
            end = min(end, size - 1, start + 8_000_000 - 1)                                 // 一次最多给 8MB
            guard start <= end else { send(c, "416 Range Not Satisfiable", mime, Data(), extra: ["Content-Range: bytes */\(size)"]); return }
            try? fh.seek(toOffset: UInt64(start))
            let d = fh.readData(ofLength: end - start + 1)
            send(c, "206 Partial Content", mime, d, extra: extra + ["Content-Range: bytes \(start)-\(end)/\(size)"])
            return
        }
        guard size <= 300_000_000 else { json(c, ["error": "文件太大（超过 300MB），没法从网页打开"], status: "413 Payload Too Large"); return }
        send(c, "200 OK", mime, fh.readDataToEndOfFile(), extra: extra)
    }

    // MARK: 文件票据：预览、下载用，不把访问码和网址口令放进文件链接里
    // （生成的网页在预览框里能读到自己的地址，链接里要是带着凭据就可能被它带走）

    private static let ticketLock = NSLock()
    private static var tickets: [String: (sid: String, fid: String, until: Date)] = [:]

    static func makeTicket(sid: String, fid: String) -> String {
        ticketLock.lock(); defer { ticketLock.unlock() }
        let now = Date()
        tickets = tickets.filter { $0.value.until > now }
        if let old = tickets.first(where: { $0.value.sid == sid && $0.value.fid == fid && $0.value.until > now.addingTimeInterval(10 * 60) }) { return old.key }
        let t = RelayClient.randomHex(16)
        tickets[t] = (sid, fid, now.addingTimeInterval(30 * 60))     // 半小时内有效：视频拖进度要反复取
        return t
    }

    static func ticket(_ t: String) -> (String, String)? {
        ticketLock.lock(); defer { ticketLock.unlock() }
        guard let v = tickets[t], v.until > Date() else { return nil }
        return (v.sid, v.fid)
    }

    // MARK: 从网页上传图片、文件：存到本机，发消息时跟着一起发给 Claude

    static let maxUpload = 50_000_000
    private static let uploadLock = NSLock()
    private static var uploads: [String: URL] = [:]

    static var uploadDir: URL {
        let f = DateFormatter(); f.dateFormat = "yyyy-MM-dd"
        let d = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.likang.duihuatai/网页上传/\(f.string(from: Date()))", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// 同名文件已经有了：照片.jpg → 照片 2.jpg、照片 3.jpg…
    static func freeName(_ url: URL) -> URL {
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return url }
        let base = url.deletingPathExtension().lastPathComponent, ext = url.pathExtension, dir = url.deletingLastPathComponent()
        for n in 2... {
            let u = dir.appendingPathComponent(ext.isEmpty ? "\(base) \(n)" : "\(base) \(n).\(ext)")
            if !fm.fileExists(atPath: u.path) { return u }
        }
        return url
    }

    /// 工作文件夹是 git 项目的话，在本机的忽略清单（.git/info/exclude，不改项目文件）里加上「远程上传/」，免得传的文件被误提交
    static func ignoreInGit(_ cwd: String) {
        var d = URL(fileURLWithPath: cwd)
        for _ in 0..<12 {
            let git = d.appendingPathComponent(".git")
            var isDir: ObjCBool = false
            if FileManager.default.fileExists(atPath: git.path, isDirectory: &isDir) {
                guard isDir.boolValue else { return }
                let ex = git.appendingPathComponent("info/exclude")
                let old = (try? String(contentsOf: ex, encoding: .utf8)) ?? ""
                if old.components(separatedBy: "\n").contains(where: { $0.trimmingCharacters(in: .whitespaces) == "远程上传/" }) { return }
                try? FileManager.default.createDirectory(at: ex.deletingLastPathComponent(), withIntermediateDirectories: true)
                try? (old + (old.isEmpty || old.hasSuffix("\n") ? "" : "\n") + "远程上传/\n").write(to: ex, atomically: true, encoding: .utf8)
                return
            }
            let up = d.deletingLastPathComponent()
            if up.path == d.path { return }
            d = up
        }
    }

    static func upload(_ id: String) -> URL? {
        uploadLock.lock(); defer { uploadLock.unlock() }
        return uploads[id]
    }

    /// POST /api/upload?name=文件名，请求体就是文件内容
    private func receiveUpload(_ r: Request, _ c: NWConnection) {
        guard !r.body.isEmpty else { json(c, ["error": "文件是空的"], status: "400 Bad Request"); return }
        guard r.body.count <= Self.maxUpload else { json(c, ["error": "文件太大了（最多 50MB）"], status: "413 Payload Too Large"); return }
        // 只留文件名本身，去掉路径和奇怪字符
        var name = (r.query["name"] ?? "").components(separatedBy: CharacterSet(charactersIn: "/\\:\0")).joined(separator: "_")
        name = name.trimmingCharacters(in: .whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        if name.isEmpty { name = "文件" }
        if name.count > 120 { name = String(name.suffix(120)) }
        let id = RelayClient.randomHex(8)
        // 放进这个对话的工作文件夹里的「远程上传」，Claude 和你都在项目里直接找得到；同名的后面加序号
        let cwd: String? = DispatchQueue.main.sync { self.app?.openRemote(r.query["s"] ?? "")?.cwd }
        let dir = cwd.map { URL(fileURLWithPath: $0).appendingPathComponent("远程上传", isDirectory: true) } ?? Self.uploadDir
        let url = Self.freeName(dir.appendingPathComponent(name))
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            if let cwd { Self.ignoreInGit(cwd) }
            try r.body.write(to: url, options: .atomic)
        } catch {
            json(c, ["error": "存不下来：\(error.localizedDescription)"], status: "500 Internal Server Error"); return
        }
        Self.uploadLock.lock(); Self.uploads[id] = url; Self.uploadLock.unlock()
        let isImage = ["png", "jpg", "jpeg", "gif", "webp", "heic", "heif"].contains(url.pathExtension.lowercased()) && NSImage(contentsOf: url) != nil
        AppLog.write("网页上传：\(url.path)（\(r.body.count) 字节）")
        json(c, ["id": id, "name": url.lastPathComponent, "image": isImage, "size": ByteCountFormatter.string(fromByteCount: Int64(r.body.count), countStyle: .file)])
    }

    /// 网页用和客户端一样的主题配色
    static func theme() -> [String: Any] {
        let st = ThemeStore.shared
        let p = st.palette
        func hex(_ v: UInt32) -> String { String(format: "#%06X", v) }
        var light: [String: String] = [:], dark: [String: String] = [:]
        for (k, pair) in [("canvas", p.canvas), ("paper", p.paper), ("sunk", p.sunk), ("ink", p.ink), ("muted", p.muted),
                          ("line", p.line), ("accent", p.accent), ("run", p.run), ("ok", p.ok), ("err", p.err)] {
            light[k] = hex(pair.light); dark[k] = hex(pair.dark)
        }
        if let a = st.accentOverride { light["accent"] = hex(a); dark["accent"] = hex(a) }
        let scheme = p.scheme == nil ? "auto" : (p.scheme == .dark ? "dark" : "light")
        return ["scheme": scheme, "light": light, "dark": dark, "fontScale": st.fontScale]
    }
}
