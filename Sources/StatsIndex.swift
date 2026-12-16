import Foundation

/// 从本机会话记录（~/.claude/projects/**/*.jsonl）现算统计。
/// Claude Code 自己的 stats-cache.json 只在终端敲 /stats 时才更新，客户端用户几乎不会去敲，所以不靠它。
/// 每个文件记下读到哪儿，下次只读新追加的部分；结果存在 Application Support/stats-index.json。
enum StatsIndex {
    struct DayAgg: Codable {
        var msgs = 0, tools = 0
        var models: [String: [Int]] = [:]   // 模型 → [输入, 输出, 缓存读取, 缓存写入]
    }
    struct FileAgg: Codable {
        var size: Int64 = 0, offset: Int64 = 0
        var lastMsg: String?
        var lastDay = 0, lastModel = "", lastUsage: [Int] = []
        var side = false
        var first: Double?, last: Double?
        var active: Double = 0              // 停顿不超过 30 分钟的时间累加，隔天接着用不算进去
        var days: [Int: DayAgg] = [:]       // 本地日期（自 1970 起的天数）
    }
    struct Index: Codable { var version = 2; var files: [String: FileAgg] = [:] }

    static var root: URL { URL(fileURLWithPath: NSString(string: "~/.claude/projects").expandingTildeInPath) }
    static var cacheURL: URL {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("com.likang.duihuatai", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("stats-index.json")
    }

    static func build() -> StatsCache? {
        var idx = (try? Data(contentsOf: cacheURL)).flatMap { try? JSONDecoder().decode(Index.self, from: $0) } ?? Index()
        if idx.version != Index().version { idx = Index() }
        var seen = Set<String>()
        let fm = FileManager.default
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) {
            for case let url as URL in e where url.pathExtension == "jsonl" {
                let path = url.path
                seen.insert(path)
                let size = Int64((try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                var f = idx.files[path] ?? FileAgg()
                if size < f.offset { f = FileAgg() }           // 文件被改短了，重算
                if size == f.size && f.offset > 0 { continue }
                f.side = path.contains("/subagents/")
                scan(url, into: &f)
                f.size = size
                idx.files[path] = f
            }
        }
        idx.files = idx.files.filter { seen.contains($0.key) }
        if let d = try? JSONEncoder().encode(idx) { try? d.write(to: cacheURL, options: .atomic) }
        return summarize(idx)
    }

    // MARK: 读一个文件新追加的部分

    static let pAssistant = Array(#""type":"assistant""#.utf8)
    static let pUser = Array(#""type":"user""#.utf8)
    static let pToolResult = Array(#""tool_use_id""#.utf8)
    static let pMeta = Array(#""isMeta":true"#.utf8)
    static let pTime = Array(#""timestamp":""#.utf8)

    static func scan(_ url: URL, into f: inout FileAgg) {
        guard let h = try? FileHandle(forReadingFrom: url) else { return }
        defer { try? h.close() }
        try? h.seek(toOffset: UInt64(f.offset))
        guard let data = try? h.readToEnd(), !data.isEmpty else { return }
        data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            guard let base = raw.baseAddress?.assumingMemoryBound(to: UInt8.self) else { return }
            let n = raw.count
            var start = 0
            while start < n {
                guard let nl = memchr(base + start, 0x0A, n - start) else { break }   // 最后半行没写完，下次再读
                let end = base.distance(to: nl.assumingMemoryBound(to: UInt8.self))
                line(base + start, end - start, &f)
                start = end + 1
            }
            f.offset += Int64(start)
        }
    }

    static func has(_ p: UnsafePointer<UInt8>, _ len: Int, _ needle: [UInt8]) -> UnsafeRawPointer? {
        needle.withUnsafeBytes { memmem(p, len, $0.baseAddress, needle.count) }.map { UnsafeRawPointer($0) }
    }

    /// "2026-12-04T06:28:50.153Z" → 秒（UTC），不走 DateFormatter，几十万行也快
    static func epoch(_ p: UnsafePointer<UInt8>, _ len: Int) -> Double? {
        guard let at = has(p, len, pTime) else { return nil }
        let s = at.assumingMemoryBound(to: UInt8.self) + pTime.count
        guard p.distance(to: s) + 19 <= len else { return nil }
        func num(_ i: Int, _ c: Int) -> Int { var v = 0; for k in 0..<c { v = v * 10 + Int(s[i + k]) - 48 }; return v }
        var t = tm()
        t.tm_year = Int32(num(0, 4) - 1900); t.tm_mon = Int32(num(5, 2) - 1); t.tm_mday = Int32(num(8, 2))
        t.tm_hour = Int32(num(11, 2)); t.tm_min = Int32(num(14, 2)); t.tm_sec = Int32(num(17, 2))
        return Double(timegm(&t))
    }

    static let tz = TimeZone.current
    static func dayKey(_ e: Double) -> Int {
        Int(floor((e + Double(tz.secondsFromGMT(for: Date(timeIntervalSince1970: e)))) / 86400))
    }

    static func line(_ p: UnsafePointer<UInt8>, _ len: Int, _ f: inout FileAgg) {
        let isA = has(p, len, pAssistant) != nil
        if !isA {
            // 用户真正发的话：不是工具结果、不是系统塞的说明
            guard has(p, len, pUser) != nil, has(p, len, pToolResult) == nil, has(p, len, pMeta) == nil,
                  let e = epoch(p, len) else { return }
            touch(&f, e)
            f.days[dayKey(e), default: DayAgg()].msgs += 1
            return
        }
        guard let j = try? JSONSerialization.jsonObject(with: Data(bytesNoCopy: UnsafeMutableRawPointer(mutating: p), count: len, deallocator: .none)) as? [String: Any],
              j["type"] as? String == "assistant", let m = j["message"] as? [String: Any],
              let e = epoch(p, len) else { return }
        touch(&f, e)
        let day = dayKey(e)
        var d = f.days[day] ?? DayAgg()
        for c in (m["content"] as? [[String: Any]]) ?? [] where c["type"] as? String == "tool_use" { d.tools += 1 }
        // 同一条回复按内容块拆成好几行，每行都带一份 usage：按最后一行算，先减掉上一行记的
        let id = (m["id"] as? String) ?? ""
        let model = m["model"] as? String ?? ""
        guard !model.isEmpty, model != "<synthetic>", let u = m["usage"] as? [String: Any] else { f.days[day] = d; return }
        let now = [u["input_tokens"] as? Int ?? 0, u["output_tokens"] as? Int ?? 0,
                   u["cache_read_input_tokens"] as? Int ?? 0, u["cache_creation_input_tokens"] as? Int ?? 0]
        if id == f.lastMsg && !id.isEmpty {
            f.days[day] = d
            var od = f.days[f.lastDay] ?? DayAgg()
            var v = od.models[f.lastModel] ?? [0, 0, 0, 0]
            for i in 0..<4 { v[i] -= f.lastUsage[safe: i] ?? 0 }
            od.models[f.lastModel] = v
            f.days[f.lastDay] = od
            d = f.days[day] ?? DayAgg()
        } else {
            d.msgs += 1
        }
        var v = d.models[model] ?? [0, 0, 0, 0]
        for i in 0..<4 { v[i] += now[i] }
        d.models[model] = v
        f.lastMsg = id; f.lastDay = day; f.lastModel = model; f.lastUsage = now
        f.days[day] = d
    }

    static func touch(_ f: inout FileAgg, _ e: Double) {
        if let l = f.last, e > l, e - l <= 1800 { f.active += e - l }
        f.first = min(f.first ?? e, e)
        f.last = max(f.last ?? e, e)
    }

    // MARK: 汇总成统计页要的样子

    static func summarize(_ idx: Index) -> StatsCache? {
        var msgs: [Int: Int] = [:], tools: [Int: Int] = [:], sessions: [Int: Int] = [:]
        var tokens: [Int: [String: Int]] = [:]
        var totals: [String: [Int]] = [:]
        var s = StatsCache()
        var first: Double?
        for f in idx.files.values {
            for (day, d) in f.days {
                msgs[day, default: 0] += d.msgs
                tools[day, default: 0] += d.tools
                if !f.side && d.msgs > 0 { sessions[day, default: 0] += 1 }
                for (m, v) in d.models {
                    tokens[day, default: [:]][m, default: 0] += v.reduce(0, +)
                    var t = totals[m] ?? [0, 0, 0, 0]
                    for i in 0..<4 { t[i] += v[i] }
                    totals[m] = t
                }
            }
            if !f.side, let a = f.first, let b = f.last {
                s.totalSessions += 1
                s.longestSessionMs = max(s.longestSessionMs, f.active * 1000)
                first = min(first ?? a, a)
            }
        }
        // 会话记录会被 Claude Code 定期清掉；更早的日子用它自己的旧统计缓存补上
        if let old = StatsCache.load() {
            let earliest = msgs.keys.min() ?? Int.max
            for d in old.days {
                let k = dayKey(d.date.timeIntervalSince1970 + 43200)
                guard k < earliest else { continue }
                msgs[k, default: 0] += d.messages; tools[k, default: 0] += d.tools; sessions[k, default: 0] += d.sessions
            }
            for (date, byModel) in old.dailyModelTokens {
                let k = dayKey(date.timeIntervalSince1970 + 43200)
                guard k < earliest else { continue }
                for (m, n) in byModel { tokens[k, default: [:]][m, default: 0] += n }
            }
            if let f0 = old.firstSession { first = min(first ?? f0.timeIntervalSince1970, f0.timeIntervalSince1970) }
        }
        guard !msgs.isEmpty else { return nil }
        let date = { (k: Int) -> Date in
            // 天数是按本地时区切的，换回本地零点
            let utc = Date(timeIntervalSince1970: Double(k) * 86400)
            return utc.addingTimeInterval(-Double(tz.secondsFromGMT(for: utc)))
        }
        s.days = msgs.keys.sorted().map { StatsCache.Day(date: date($0), messages: msgs[$0] ?? 0, sessions: sessions[$0] ?? 0, tools: tools[$0] ?? 0) }
        s.dailyModelTokens = tokens.keys.sorted().map { (date($0), tokens[$0] ?? [:]) }
        s.modelUsage = totals.mapValues { StatsCache.ModelTotals(input: $0[0], output: $0[1], cacheRead: $0[2], cacheWrite: $0[3]) }
        s.firstSession = first.map { Date(timeIntervalSince1970: $0) }
        let f = DateFormatter(); f.dateFormat = "M月d日 H:mm"
        s.computedDate = f.string(from: Date())
        return s
    }
}

/// 统计面板用：后台算，算完刷新
final class StatsStore: ObservableObject {
    static let shared = StatsStore()
    @Published var stats: StatsCache?
    @Published var loading = false
    @Published var loaded = false

    func refresh() {
        guard !loading else { return }
        loading = true
        DispatchQueue.global(qos: .userInitiated).async {
            let s = StatsIndex.build()
            var sums: [String: Int] = [:]
            for d in s?.dailyModelTokens ?? [] { for (m, n) in d.byModel { sums[m, default: 0] += n } }
            DispatchQueue.main.async {
                SeriesColor.order = sums.sorted { $0.value > $1.value }.map(\.key)
                self.stats = s; self.loading = false; self.loaded = true
            }
        }
    }
}

private extension Array {
    subscript(safe i: Int) -> Element? { indices.contains(i) ? self[i] : nil }
}
