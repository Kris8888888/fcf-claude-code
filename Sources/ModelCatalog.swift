import Foundation
import Combine

/// 模型菜单里每个系列用哪个版本——自动跟最新，用的人不用管：
/// 1. Claude Code 升级后，从它本体里读出它认识的模型，取每个系列最新的版本
/// 2. 客户端自带「已确认可用」名单：补上 Claude Code 还没认识、但公司后台已经能用的（比如 Fable 5.2）
/// 3. 设置 → 模型服务里点「获取最新模型」，直接问公司后台有没有更新的版本，有就记下来，不用等发版
/// 4. 某个版本调用报「没有这个模型」，记下来以后不再用，自动退回上一个能用的版本
enum ModelFamily: String, CaseIterable {
    case fable, opus, sonnet, haiku
    var name: String { rawValue.capitalized }
}

final class ModelCatalog: ObservableObject {
    static let shared = ModelCatalog()

    /// 已确认公司后台能用的版本（发版时更新）。Claude Code 认识更新的版本时以它为准
    /// 仅用于测试：DUIHUATAI_KNOWN_MODELS=逗号分隔，假装自带名单是旧的
    static let known: [String] = ProcessInfo.processInfo.environment["DUIHUATAI_KNOWN_MODELS"]?.split(separator: ",").map(String.init)
        ?? ["claude-fable-5-2", "claude-opus-5-6", "claude-sonnet-5-6", "claude-haiku-5-5"]

    @Published private(set) var scanned: [String] = UserDefaults.standard.stringArray(forKey: "modelScan.ids") ?? []
    @Published private(set) var probed: [String] = UserDefaults.standard.stringArray(forKey: "modelScan.probed") ?? []
    @Published private(set) var probing = false
    @Published private(set) var probeNote = ""
    private var bad: Set<String> = Set(UserDefaults.standard.stringArray(forKey: "modelScan.bad") ?? [])

    /// 这个系列现在用哪个完整模型名
    func id(for f: ModelFamily) -> String {
        let all = (Self.known + scanned + probed).filter { Self.family(of: $0) == f && !bad.contains($0) }
        return all.max { Self.version($0) < Self.version($1) } ?? f.rawValue
    }

    func label(for f: ModelFamily) -> String { Self.pretty(id(for: f)) }

    /// 调用报「没有这个模型」：以后不再用它，返回退回去的那个
    @discardableResult
    func markUnavailable(_ id: String) -> String? {
        guard let f = Self.family(of: id), !bad.contains(id) else { return nil }
        bad.insert(id)
        UserDefaults.standard.set(Array(bad), forKey: "modelScan.bad")
        objectWillChange.send()
        let back = self.id(for: f)
        AppLog.write("模型 \(id) 用不了，换成 \(back)")
        upgradeDefaultSetting()
        return back
    }

    /// 设置里选的默认模型（存在 ~/.claude/settings.json）有更新的版本、或者那个版本用不了时，自动换成现在该用的版本
    func upgradeDefaultSetting() {
        let url = URL(fileURLWithPath: NSString(string: "~/.claude/settings.json").expandingTildeInPath)
        guard let d = try? Data(contentsOf: url), var j = (try? JSONSerialization.jsonObject(with: d)) as? [String: Any],
              let cur = j["model"] as? String, cur.hasPrefix("claude-"), let f = Self.family(of: cur) else { return }
        let want = id(for: f)
        guard want != cur, want.hasPrefix("claude-"), bad.contains(cur) || Self.version(want) > Self.version(cur) else { return }
        j["model"] = want
        guard let out = try? JSONSerialization.data(withJSONObject: j, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]) else { return }
        try? out.write(to: url, options: .atomic)
        AppLog.write("默认模型 \(cur) 自动换成 \(want)")
    }

    /// Claude 报「没有这个模型」时的那句话里找出模型名
    static func unavailableModel(in text: String) -> String? {
        let t = text.lowercased()
        guard t.contains("issue with the selected model") || t.contains("not_found_error") || t.contains("model_not_found")
                || (t.contains("model") && (t.contains("may not exist") || t.contains("does not exist") || t.contains("not found"))) else { return nil }
        guard let r = text.range(of: #"claude-[a-z]+-\d-\d{1,2}"#, options: .regularExpression) else { return nil }
        return String(text[r])
    }

    /// 后台读 Claude Code 本体（只在它升级后读一次，几百 MB 的文件也就零点几秒）
    func refresh() {
        DispatchQueue.global(qos: .utility).async {
            guard let bin = Self.claudeBinary(),
                  let attrs = try? FileManager.default.attributesOfItem(atPath: bin) else { return }
            let stamp = "\(bin)|\((attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)|\(attrs[.size] ?? 0)"
            if UserDefaults.standard.string(forKey: "modelScan.stamp") == stamp { return }
            guard let d = try? Data(contentsOf: URL(fileURLWithPath: bin), options: .alwaysMapped) else { return }
            var found = Set<String>()
            for f in ModelFamily.allCases {
                let needle = Data("claude-\(f.rawValue)-".utf8)
                var from = d.startIndex
                while let r = d.range(of: needle, in: from..<d.endIndex) {
                    // 读后面的「5-5」：一位数字、横杠、一到两位数字
                    var i = r.upperBound, s = ""
                    while i < d.endIndex, s.count < 5 {
                        let c = d[i]
                        guard (c >= 48 && c <= 57) || c == 45 else { break }
                        s.append(Character(UnicodeScalar(c))); i += 1
                    }
                    let parts = s.split(separator: "-")
                    if parts.count >= 2, parts[0].count == 1, (1...2).contains(parts[1].count) {
                        found.insert("claude-\(f.rawValue)-\(parts[0])-\(parts[1])")
                    }
                    from = r.upperBound
                }
            }
            let ids = Array(found).sorted()
            DispatchQueue.main.async {
                UserDefaults.standard.set(stamp, forKey: "modelScan.stamp")
                UserDefaults.standard.set(ids, forKey: "modelScan.ids")
                self.scanned = ids
                self.upgradeDefaultSetting()
                AppLog.write("读到 Claude Code 认识的最新模型：" + ModelFamily.allCases.map { self.label(for: $0) }.joined(separator: "、"))
            }
        }
    }

    // MARK: 手动获取最新模型

    /// 比现在更新的版本号可能叫什么：小版本往后两个，加上下一个大版本的几种叫法
    static func candidates(after id: String) -> [String] {
        guard let f = family(of: id), version(id) > 0 else { return [] }
        let major = version(id) / 100, minor = version(id) % 100
        let p = "claude-\(f.rawValue)-"
        return ["\(p)\(major)-\(minor + 1)", "\(p)\(major)-\(minor + 2)", "\(p)\(major + 1)", "\(p)\(major + 1)-0", "\(p)\(major + 1)-1", "\(p)\(major + 1)-5"]
    }

    enum Probe { case ok, missing, failed(String) }

    /// 用 FCF 启动器各发一句最短的话。没有这个版本时后台直接回 404，不花钱
    func fetchLatest() {
        guard !probing else { return }
        probing = true
        probeNote = ""
        let before = Dictionary(uniqueKeysWithValues: ModelFamily.allCases.map { ($0, id(for: $0)) })
        // 之前记成「用不了」的也重新问一次，后台可能已经开通了
        let retry = bad.filter { b in Self.family(of: b).map { Self.version(b) > Self.version(before[$0] ?? "") } ?? false }
        let ids = Array(Set(before.values.flatMap { Self.candidates(after: $0) }).union(retry))
        DispatchQueue.global(qos: .userInitiated).async {
            _ = LoginEnv.shared
            let q = OperationQueue(); q.maxConcurrentOperationCount = 6
            let lock = NSLock()
            var found: [String] = [], errors: [String] = []
            for m in ids {
                q.addOperation {
                    let r = Self.probe(m)
                    lock.lock(); defer { lock.unlock() }
                    switch r { case .ok: found.append(m); case .missing: break; case .failed(let e): errors.append(e) }
                }
            }
            q.waitUntilAllOperationsAreFinished()
            DispatchQueue.main.async { self.finishProbe(found: found, errors: errors, before: before) }
        }
    }

    private func finishProbe(found: [String], errors: [String], before: [ModelFamily: String]) {
        probing = false
        if !found.isEmpty {
            probed = Array(Set(probed + found)).sorted()
            UserDefaults.standard.set(probed, forKey: "modelScan.probed")
            bad.subtract(found)
            UserDefaults.standard.set(Array(bad), forKey: "modelScan.bad")
            upgradeDefaultSetting()
        }
        let new = ModelFamily.allCases.filter { id(for: $0) != before[$0] }.map { label(for: $0) }
        if !new.isEmpty { probeNote = "新增 " + new.joined(separator: "、") }
        else if let e = errors.first { probeNote = "没查成：" + e }
        else { probeNote = "已经是最新" }
        AppLog.write("获取最新模型：\(probeNote)" + (errors.isEmpty ? "" : "（\(errors.count) 个没查成：\(errors[0])）"))
    }

    static func probe(_ model: String) -> Probe {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: LoginEnv.claudePath)
        p.arguments = ["-p", "回复OK", "--model", model, "--output-format", "json", "--no-session-persistence",
                       "--strict-mcp-config", "--disable-slash-commands", "--tools", "", "--system-prompt", "只回复OK"]
        p.currentDirectoryURL = FileManager.default.temporaryDirectory
        p.environment = LoginEnv.shared
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        p.standardInput = FileHandle.nullDevice
        do { try p.run() } catch { return .failed("Claude Code 启动不了") }
        // 网络不通时别一直等：连启动器带它拉起来的 Claude 一起停
        let late = DispatchWorkItem { 
            guard p.isRunning else { return }
            let kids = ClaudeProcess.descendants(of: p.processIdentifier)
            p.terminate()
            for k in kids { kill(k, SIGKILL) }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 60, execute: late)
        let text = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        p.waitUntilExit()
        late.cancel()
        return parseProbe(text, model: model)
    }

    static func parseProbe(_ text: String, model: String) -> Probe {
        for line in text.split(separator: "\n").reversed() where line.hasPrefix("{") {
            guard let j = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any], j["type"] as? String == "result" else { continue }
            if j["is_error"] as? Bool != true {
                // 后台要是悄悄换成了别的模型来答，不算有这个版本
                return (j["modelUsage"] as? [String: Any])?.keys.contains { $0.hasPrefix(model) } == true ? .ok : .missing
            }
            let msg = j["result"] as? String ?? ""
            if j["api_error_status"] as? Int == 404 || unavailableModel(in: msg) != nil { return .missing }
            return .failed(LoginController.isAuthError(msg) ? "登录过期了，先重新登录" : String(ToolLabel.firstLine(msg).prefix(40)))
        }
        return .failed("后台没有回应，检查一下网络")
    }

    // MARK: 工具

    /// FCF 启动器最后跑的那个 Claude Code 本体：PATH 里的 claude（跳过 FCF 自己的启动器），顺着链接找到真文件
    static func claudeBinary() -> String? {
        let fcf = NSString(string: "~/.fcf/bin").expandingTildeInPath
        for dir in (LoginEnv.shared["PATH"] ?? "").split(separator: ":").map(String.init) where dir != fcf {
            let p = dir + "/claude"
            guard FileManager.default.isExecutableFile(atPath: p) else { continue }
            let real = URL(fileURLWithPath: p).resolvingSymlinksInPath().path
            // 启动脚本只有几 KB，本体至少几 MB
            if let size = (try? FileManager.default.attributesOfItem(atPath: real))?[.size] as? Int, size > 5_000_000 { return real }
        }
        return nil
    }

    static func family(of id: String) -> ModelFamily? {
        ModelFamily.allCases.first { id.hasPrefix("claude-\($0.rawValue)-") || id == $0.rawValue }
    }

    static func version(_ id: String) -> Int {
        let p = id.split(separator: "-").compactMap { Int($0) }
        guard p.count >= 2 else { return (p.first ?? 0) * 100 }   // claude-opus-6 这种没有小版本的
        return p[0] * 100 + p[1]
    }

    /// claude-opus-5-5 → Opus 5.5
    static func pretty(_ id: String) -> String {
        let parts = id.replacingOccurrences(of: "claude-", with: "").split(separator: "-").map(String.init)
        guard let name = parts.first else { return id }
        let ver = parts.dropFirst().prefix { $0.count <= 2 && Int($0) != nil }
        return name.capitalized + (ver.isEmpty ? "" : " " + ver.joined(separator: "."))
    }
}
