import AppKit
import WebKit

/// 仅用于测试：不经过 Claude，直接跑一串浏览器操作。参数里的 "$正则" 会换成上一步结果中匹配到的编号
@MainActor
enum BrowserSelfTest {
    static func run(_ s: ChatSession, _ path: String) {
        guard let d = FileManager.default.contents(atPath: path), let steps = try? JSONSerialization.jsonObject(with: d) as? [[String: Any]] else { return }
        let dir = (path as NSString).deletingLastPathComponent
        func out(_ t: String) { FileHandle.standardError.write((t + "\n").data(using: .utf8)!) }
        Task {
            var last = ""
            for (n, st) in steps.enumerated() {
                let name = st["name"] as? String ?? ""
                var args = st["args"] as? [String: Any] ?? [:]
                if let r = args["ref"] as? String, r.hasPrefix("$"), let re = try? NSRegularExpression(pattern: String(r.dropFirst())),
                   let m = re.firstMatch(in: last, range: NSRange(last.startIndex..., in: last)), let g = Range(m.range(at: 1), in: last) { args["ref"] = String(last[g]) }
                if name == "remote" { s.enterRemoteMode(strict: true); continue }
                // 确认卡片：按 answer 自动点「允许」或「拒绝」
                let ans = st["answer"] as? String
                let timer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { _ in
                    guard let it = s.items.last(where: { $0.onResolve != nil }) else { return }
                    out("  [确认] \(it.text) | \(it.toolInput["detail"] ?? "")")
                    if ans == "none" { return }
                    if ans == "allow" { s.allow(it) } else if ans == "always" { s.allow(it, always: true) } else { s.deny(it) }
                }
                let t0 = Date()
                let r: [String: Any] = await withCheckedContinuation { c in
                    s.browser.tools.handle(id: "t\(n)", ["id": n, "method": "tools/call", "params": ["name": name, "arguments": args]]) { c.resume(returning: $0) }
                }
                timer.invalidate()
                let res = r["result"] as? [String: Any] ?? [:]
                let text = (res["content"] as? [[String: Any]] ?? []).map { $0["text"] as? String ?? {
                    if let b = $0["data"] as? String, let d = Data(base64Encoded: b) { try? d.write(to: URL(fileURLWithPath: dir + "/shot\(n).jpg")) }
                    return "（图片）" }($0) }.joined(separator: "\n")
                if !text.isEmpty { last = text }
                out("== \(n) \(name) \(args) \(String(format: "%.1f", Date().timeIntervalSince(t0)))s \(res["isError"] as? Bool == true ? "失败" : "")\n" + String(text.prefix(st["show"] as? Int ?? 700)))
            }
            out("DONE")
        }
    }
}
