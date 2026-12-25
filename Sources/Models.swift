import Foundation
import AppKit

enum ItemKind { case user, assistant, thinking, tool, question, permission, notice, error, artifacts, local, login }
enum ToolState { case running, done, failed, stopped }

final class ChatItem: ObservableObject, Identifiable {
    let id = UUID()
    let kind: ItemKind
    @Published var text: String
    @Published var streaming = false
    var images: [NSImage] = []
    var files: [URL] = []
    var artifacts: [Artifact] = []
    let startedAt = Date()
    @Published var duration: TimeInterval?
    var stamp: Date?        // 读回旧对话时记录里的时间（现场的消息用 startedAt）
    var turnEnd: Date?      // 这一轮在这条结束（收到 Claude 的「本轮结束」时记下）
    var when: Date { turnEnd ?? stamp ?? startedAt }

    // 工具步骤
    var toolUseId = ""
    var toolName = ""
    var toolInput: [String: Any] = [:]
    @Published var toolResult: String?
    @Published var toolState: ToolState = .running
    @Published var subSteps = 0
    @Published var subLatest = ""

    // 待用户处理的请求（选择题 / 权限）
    var requestId = ""
    @Published var resolved: String?
    var onResolve: ((_ ok: Bool, _ always: Bool, _ note: String) -> Void)?   // 客户端自己发起的确认（内置浏览器），不回给 Claude Code

    init(_ kind: ItemKind, _ text: String = "") {
        self.kind = kind
        self.text = text
    }

    static func tool(id: String, name: String, input: [String: Any]) -> ChatItem {
        let it = ChatItem(.tool, ToolLabel.summary(name: name, input: input))
        it.toolUseId = id
        it.toolName = name
        // 只用来显示：写大文件、大段替换时别把整份内容一直留在内存里（权限确认卡片要原样回传，不走这里）
        it.toolInput = input.mapValues { v in
            if let s = v as? String, s.count > 20000 { return String(s.prefix(20000)) + "\n…（后面还有 \(s.count - 20000) 字，没有显示）" }
            return v
        }
        return it
    }

    var inputJSON: String {
        guard let d = try? JSONSerialization.data(withJSONObject: toolInput, options: [.prettyPrinted, .sortedKeys]),
              let s = String(data: d, encoding: .utf8) else { return "" }
        return s.replacingOccurrences(of: "\\/", with: "/")
    }
}

enum ToolLabel {
    static func summary(name: String, input: [String: Any]) -> String {
        func s(_ k: String) -> String { (input[k] as? String) ?? "" }
        func file(_ k: String) -> String { (s(k) as NSString).lastPathComponent }
        switch name {
        case "Bash":
            let d = s("description")
            return "运行：" + (d.isEmpty ? firstLine(s("command")) : d)
        case "Read": return "读取 " + file("file_path")
        case "Write": return "写入 " + file("file_path")
        case "Edit", "MultiEdit": return "修改 " + file("file_path")
        case "NotebookEdit": return "修改 " + file("notebook_path")
        case "Grep": return "搜索内容 " + s("pattern")
        case "Glob": return "查找文件 " + s("pattern")
        case "WebFetch": return "打开网页 " + s("url")
        case "WebSearch": return "搜索网页 " + s("query")
        case "Task", "Agent": return "子任务：" + s("description")
        case "Skill": return "加载技能 " + s("skill")
        case "TodoWrite", "TaskCreate", "TaskUpdate": return "更新待办"
        case "ToolSearch": return "加载工具 " + s("query")
        case "AskUserQuestion": return "向你提问"
        case "ExitPlanMode": return "提交计划"
        case let n where n.hasPrefix(BrowserTools.prefix):
            switch String(n.dropFirst(BrowserTools.prefix.count)) {
            case "open": return "打开网页 " + s("url")
            case "read": return s("find").isEmpty ? "读网页" : "在网页上找 " + s("find")
            case "click": return "点击网页"
            case "type": return "填写 " + s("text")
            case "press": return "按键 " + s("key")
            case "scroll": return "滚动网页"
            case "screenshot": return "给网页截图"
            case "back": return "后退一页"
            case "tabs": return "查看标签页"
            case "download": return "下载 " + s("url")
            case "wait_for_user": return "等你操作：" + s("reason")
            default: return "操作网页"
            }
        default:
            if name.hasPrefix("mcp__") {
                let parts = name.split(separator: "_", omittingEmptySubsequences: true)
                return "调用 " + (parts.last.map(String.init) ?? name)
            }
            return name
        }
    }

    static func firstLine(_ t: String) -> String {
        let l = t.split(separator: "\n").first.map(String.init) ?? t
        return l.count > 90 ? String(l.prefix(90)) + "…" : l
    }
}

struct SlashCommand: Identifiable, Hashable {
    var id: String { name }
    let name: String
    let description: String
}

enum PermissionMode: String, CaseIterable, Identifiable {
    case `default`, acceptEdits, plan, bypassPermissions
    var id: String { rawValue }
    var label: String {
        switch self {
        case .default: return "每步询问"
        case .acceptEdits: return "自动改文件"
        case .plan: return "只做计划"
        case .bypassPermissions: return "全部放行"
        }
    }
}

/// 输入框右下角的模型菜单。具体用哪个版本由 ModelCatalog 决定，自动跟最新
enum ModelChoice: String, CaseIterable, Identifiable {
    case inherit = "", fable, opus, sonnet, haiku
    var id: String { rawValue }
    var family: ModelFamily? { ModelFamily(rawValue: rawValue) }
    /// 传给 Claude 的完整模型名；空 = 用默认设置
    var modelId: String { family.map { ModelCatalog.shared.id(for: $0) } ?? "" }
    var label: String { family.map { ModelCatalog.shared.label(for: $0) } ?? "默认模型" }
}
