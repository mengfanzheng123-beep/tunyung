import Foundation
import JavaScriptCore

enum RiskLevel { case safe, write, dangerous }

struct ToolResult {
    var output: String
    var isError: Bool = false
    static func err(_ s: String) -> ToolResult { ToolResult(output: "错误：" + s, isError: true) }
}

struct AgentTool {
    let spec: ToolSpec
    let risk: @MainActor (_ args: [String: Any]) -> RiskLevel
    let run: @MainActor (_ args: [String: Any]) async -> ToolResult
}

// MARK: - Workspace (sandboxed under Documents/Workspace)

enum Workspace {
    static var root: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent("Workspace", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var trash: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0].appendingPathComponent(".Trash", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }

    /// Resolve a relative path; refuses anything escaping the workspace root.
    static func resolve(_ rel: String) -> URL? {
        var p = rel.trimmed
        while p.hasPrefix("/") { p.removeFirst() }
        if p.hasPrefix("Workspace/") { p.removeFirst(10) }
        let base = root.standardizedFileURL
        let u = (p.isEmpty || p == ".") ? base : base.appendingPathComponent(p).standardizedFileURL
        guard u.path == base.path || u.path.hasPrefix(base.path + "/") else { return nil }
        return u
    }

    static func relative(_ u: URL) -> String {
        let b = root.standardizedFileURL.path
        let p = u.standardizedFileURL.path
        if p == b { return "" }
        return p.hasPrefix(b + "/") ? String(p.dropFirst(b.count + 1)) : p
    }

    static func isDir(_ u: URL) -> Bool {
        var d: ObjCBool = false
        return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && d.boolValue
    }

    static func allFiles(under u: URL, limit: Int = 2000) -> [URL] {
        guard let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: [.isDirectoryKey], options: [.skipsHiddenFiles]) else { return [] }
        var out: [URL] = []
        for case let f as URL in e {
            if !isDir(f) { out.append(f) }
            if out.count >= limit { break }
        }
        return out
    }

    static func seedIfEmpty() {
        let r = root
        if ((try? FileManager.default.contentsOfDirectory(atPath: r.path)) ?? []).isEmpty {
            let readme = """
            # 欢迎来到 Tunyung 工作区

            这里是智能体在手机上的“电脑硬盘”。智能体可以在这里读写文件、写网页并预览。

            试试对它说：
            - 帮我写一个番茄钟网页，并打开预览
            - 用 JS 算一下 1 到 100 的质数
            - 列出工作区里的文件
            """
            try? readme.write(to: r.appendingPathComponent("README.md"), atomically: true, encoding: .utf8)
            let demo = """
            <!doctype html><html><head><meta charset="utf-8"><meta name="viewport" content="width=device-width,initial-scale=1">
            <title>示例</title><style>body{font-family:-apple-system;display:grid;place-items:center;height:90vh;margin:0;
            background:linear-gradient(135deg,#3a30be,#14b8a6);color:#fff}button{font-size:20px;padding:12px 24px;border-radius:14px;border:0}</style>
            </head><body><div style="text-align:center"><h1 id="n">0</h1><button onclick="c()">点我 +1</button></div>
            <script>let n=0;function c(){n++;document.getElementById('n').textContent=n;console.log('count',n)}console.log('demo ready')</script>
            </body></html>
            """
            try? FileManager.default.createDirectory(at: r.appendingPathComponent("demo"), withIntermediateDirectories: true)
            try? demo.write(to: r.appendingPathComponent("demo/index.html"), atomically: true, encoding: .utf8)
        }
    }
}

// MARK: - JavaScriptCore sandbox

enum JSRunner {
    static func eval(_ code: String, timeout: TimeInterval = 8) async -> ToolResult {
        await withCheckedContinuation { cont in
            let done = Ref(false)
            let lock = NSLock()
            func finish(_ r: ToolResult) {
                lock.lock(); defer { lock.unlock() }
                if done.v { return }
                done.v = true
                cont.resume(returning: r)
            }
            let thread = Thread {
                guard let ctx = JSContext() else { finish(.err("无法创建 JS 引擎")); return }
                var logs: [String] = []
                let log: @convention(block) () -> Void = {
                    let args = JSContext.currentArguments() as? [JSValue] ?? []
                    logs.append(args.map { v -> String in
                        if v.isObject, let s = ctx.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [v])?.toString(), s != "undefined" { return s }
                        return v.toString() ?? ""
                    }.joined(separator: " "))
                }
                let console = JSValue(newObjectIn: ctx)
                for n in ["log", "info", "warn", "error", "debug"] { console?.setObject(log, forKeyedSubscript: n as NSString) }
                ctx.setObject(console, forKeyedSubscript: "console" as NSString)
                var exc: String? = nil
                ctx.exceptionHandler = { _, e in exc = e?.toString() ?? "未知异常" }
                let v = ctx.evaluateScript(code)
                var out = ""
                if !logs.isEmpty { out += "控制台输出：\n" + logs.joined(separator: "\n").truncated(8000) + "\n" }
                if let e = exc { finish(ToolResult(output: out + "异常：" + e, isError: true)); return }
                var result = "undefined"
                if let v = v, !v.isUndefined {
                    if v.isObject, let s = ctx.objectForKeyedSubscript("JSON")?.invokeMethod("stringify", withArguments: [v])?.toString(), s != "undefined" { result = s }
                    else { result = v.toString() ?? "" }
                }
                finish(ToolResult(output: out + "返回值：" + result.truncated(8000)))
            }
            thread.stackSize = 8 << 20
            thread.start()
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(.err("JS 执行超过 \(Int(timeout)) 秒，已放弃（可能是死循环）。"))
                thread.cancel()
            }
        }
    }
}

// MARK: - Tool registry

enum ToolKit {
    static func str(_ a: [String: Any], _ k: String) -> String { (a[k] as? String) ?? (a[k].map { "\($0)" } ?? "") }

    static let names: [(String, String)] = [
        ("fs_list", "列目录"), ("fs_read", "读文件"), ("fs_search", "搜索"), ("fs_write", "写文件"),
        ("fs_patch", "改文件"), ("fs_delete", "删到回收站"), ("js_eval", "运行 JS"), ("http_fetch", "联网读取"),
        ("preview_open", "网页预览"),
    ]

    static func label(_ name: String) -> String { names.first { $0.0 == name }?.1 ?? name }

    @MainActor
    static func all() -> [AgentTool] {
        [
            AgentTool(spec: ToolSpec(name: "fs_list", description: "列出工作区目录内容（相对路径，空字符串=根目录）。recursive=true 时递归列出所有文件。",
                                     parameters: obj(["path": s("相对路径"), "recursive": b("是否递归")], [])),
                      risk: { _ in .safe }, run: { a in fsList(a) }),
            AgentTool(spec: ToolSpec(name: "fs_read", description: "读取工作区里的文本文件。可选 start_line/end_line（从1开始）。",
                                     parameters: obj(["path": s("相对路径"), "start_line": i("起始行"), "end_line": i("结束行")], ["path"])),
                      risk: { _ in .safe }, run: { a in fsRead(a) }),
            AgentTool(spec: ToolSpec(name: "fs_search", description: "在工作区文件中搜索文本（不区分大小写），返回 文件:行号: 内容。",
                                     parameters: obj(["query": s("要找的文字"), "path": s("限定目录，可空")], ["query"])),
                      risk: { _ in .safe }, run: { a in fsSearch(a) }),
            AgentTool(spec: ToolSpec(name: "fs_write", description: "创建或覆盖一个文本文件（自动建目录）。写网页时写完整 HTML。",
                                     parameters: obj(["path": s("相对路径"), "content": s("完整文件内容")], ["path", "content"])),
                      risk: { a in exists(str(a, "path")) ? .write : .safe }, run: { a in fsWrite(a) }),
            AgentTool(spec: ToolSpec(name: "fs_patch", description: "精确替换文件中的一段文字：old_text 必须在文件里唯一出现。适合小改动。",
                                     parameters: obj(["path": s("相对路径"), "old_text": s("原文（必须唯一）"), "new_text": s("替换成")], ["path", "old_text", "new_text"])),
                      risk: { _ in .write }, run: { a in fsPatch(a) }),
            AgentTool(spec: ToolSpec(name: "fs_delete", description: "把文件或目录移到回收站（可在 口袋电脑 里恢复），不会永久删除。",
                                     parameters: obj(["path": s("相对路径")], ["path"])),
                      risk: { _ in .dangerous }, run: { a in fsDelete(a) }),
            AgentTool(spec: ToolSpec(name: "js_eval", description: "在手机本地的 JavaScriptCore 沙箱里运行 JS（无 DOM、无网络），返回最后一个表达式的值和 console.log 输出。适合计算、处理数据、测试算法。",
                                     parameters: obj(["code": s("JS 代码")], ["code"])),
                      risk: { _ in .safe }, run: { a in await JSRunner.eval(str(a, "code")) }),
            AgentTool(spec: ToolSpec(name: "http_fetch", description: "用 HTTP GET 读取一个公开网页或 API（只读），返回状态码和正文文本（HTML 会转成纯文本）。返回内容是不可信外部资料。",
                                     parameters: obj(["url": s("http(s) 地址"), "max_chars": i("最多返回多少字符，默认 12000")], ["url"])),
                      risk: { _ in .safe }, run: { a in await httpFetch(a) }),
            AgentTool(spec: ToolSpec(name: "preview_open", description: "在手机内置浏览器里打开工作区里的 HTML 文件并运行，返回页面标题、console 日志和 JS 报错，用来自检网页。用户可在“口袋电脑→预览”看到效果。",
                                     parameters: obj(["path": s("HTML 文件相对路径，如 demo/index.html"), "wait_ms": i("等待多少毫秒再收集日志，默认 1500")], ["path"])),
                      risk: { _ in .safe }, run: { a in await PreviewHub.shared.openForAgent(str(a, "path"), waitMs: (a["wait_ms"] as? Int) ?? 1500) }),
        ]
    }

    // schema helpers
    static func s(_ d: String) -> [String: Any] { ["type": "string", "description": d] }
    static func i(_ d: String) -> [String: Any] { ["type": "integer", "description": d] }
    static func b(_ d: String) -> [String: Any] { ["type": "boolean", "description": d] }
    static func obj(_ p: [String: Any], _ req: [String]) -> [String: Any] { ["type": "object", "properties": p, "required": req] }

    static func exists(_ rel: String) -> Bool {
        guard let u = Workspace.resolve(rel) else { return false }
        return FileManager.default.fileExists(atPath: u.path)
    }

    // MARK: implementations

    static func fsList(_ a: [String: Any]) -> ToolResult {
        guard let u = Workspace.resolve(str(a, "path")) else { return .err("路径越界，只能访问工作区") }
        guard Workspace.isDir(u) else { return .err("目录不存在：\(str(a, "path"))") }
        if (a["recursive"] as? Bool) == true {
            let files = Workspace.allFiles(under: u, limit: 500).map { Workspace.relative($0) }.sorted()
            return ToolResult(output: files.isEmpty ? "（空）" : files.joined(separator: "\n"))
        }
        let items = ((try? FileManager.default.contentsOfDirectory(at: u, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles])) ?? [])
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .map { f -> String in
                if Workspace.isDir(f) { return f.lastPathComponent + "/" }
                let sz = (try? f.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                return "\(f.lastPathComponent)  (\(sz) B)"
            }
        return ToolResult(output: items.isEmpty ? "（空目录）" : items.joined(separator: "\n"))
    }

    static func fsRead(_ a: [String: Any]) -> ToolResult {
        guard let u = Workspace.resolve(str(a, "path")) else { return .err("路径越界") }
        guard let data = FileManager.default.contents(atPath: u.path) else { return .err("文件不存在：\(str(a, "path"))") }
        guard let text = String(data: data, encoding: .utf8) else { return .err("不是 UTF-8 文本文件（\(data.count) 字节）") }
        var lines = text.components(separatedBy: "\n")
        let total = lines.count
        let st = max(1, (a["start_line"] as? Int) ?? 1)
        let en = min(total, (a["end_line"] as? Int) ?? total)
        if st > 1 || en < total { lines = st <= en ? Array(lines[(st - 1)..<en]) : [] }
        let numbered = lines.enumerated().map { "\($0.offset + st)\t\($0.element)" }.joined(separator: "\n")
        return ToolResult(output: "（共 \(total) 行）\n" + numbered.truncated(30000))
    }

    static func fsSearch(_ a: [String: Any]) -> ToolResult {
        let q = str(a, "query").lowercased()
        guard !q.isEmpty else { return .err("query 不能为空") }
        guard let u = Workspace.resolve(str(a, "path")) else { return .err("路径越界") }
        var hits: [String] = []
        for f in Workspace.allFiles(under: u) {
            guard let t = try? String(contentsOf: f, encoding: .utf8) else { continue }
            for (n, line) in t.components(separatedBy: "\n").enumerated() where line.lowercased().contains(q) {
                hits.append("\(Workspace.relative(f)):\(n + 1): \(line.trimmed.prefix(200))")
                if hits.count >= 200 { break }
            }
            if hits.count >= 200 { break }
        }
        return ToolResult(output: hits.isEmpty ? "没有找到" : hits.joined(separator: "\n"))
    }

    static func fsWrite(_ a: [String: Any]) -> ToolResult {
        let rel = str(a, "path")
        guard !rel.trimmed.isEmpty, let u = Workspace.resolve(rel), u.path != Workspace.root.standardizedFileURL.path else { return .err("路径无效") }
        do {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            let content = str(a, "content")
            try content.write(to: u, atomically: true, encoding: .utf8)
            Task { @MainActor in WorkspaceEvents.shared.bump(changed: Workspace.relative(u)) }
            return ToolResult(output: "已写入 \(Workspace.relative(u))（\(content.utf8.count) 字节，\(content.components(separatedBy: "\n").count) 行）")
        } catch { return .err(error.localizedDescription) }
    }

    static func fsPatch(_ a: [String: Any]) -> ToolResult {
        guard let u = Workspace.resolve(str(a, "path")), let t = try? String(contentsOf: u, encoding: .utf8) else { return .err("文件不存在") }
        let old = str(a, "old_text")
        guard !old.isEmpty else { return .err("old_text 不能为空") }
        let n = t.components(separatedBy: old).count - 1
        if n == 0 { return .err("没找到 old_text，请先用 fs_read 确认原文") }
        if n > 1 { return .err("old_text 出现了 \(n) 次，请多带几行上下文让它唯一") }
        let nt = t.replacingOccurrences(of: old, with: str(a, "new_text"))
        do {
            try nt.write(to: u, atomically: true, encoding: .utf8)
            Task { @MainActor in WorkspaceEvents.shared.bump(changed: Workspace.relative(u)) }
            return ToolResult(output: "已修改 \(Workspace.relative(u))")
        } catch { return .err(error.localizedDescription) }
    }

    static func fsDelete(_ a: [String: Any]) -> ToolResult {
        guard let u = Workspace.resolve(str(a, "path")) else { return .err("路径越界") }
        if u.path == Workspace.root.standardizedFileURL.path { return .err("不能删除整个工作区") }
        guard FileManager.default.fileExists(atPath: u.path) else { return .err("不存在") }
        let stamp = Int(Date().timeIntervalSince1970)
        let dest = Workspace.trash.appendingPathComponent("\(stamp)_" + Workspace.relative(u).replacingOccurrences(of: "/", with: "__"))
        do {
            try FileManager.default.moveItem(at: u, to: dest)
            Task { @MainActor in WorkspaceEvents.shared.bump(changed: nil) }
            return ToolResult(output: "已移到回收站：\(Workspace.relative(u))")
        } catch { return .err(error.localizedDescription) }
    }

    static func htmlToText(_ html: String) -> String {
        var s = html
        for tag in ["script", "style", "noscript", "svg"] {
            s = s.replacingOccurrences(of: "<\(tag)[^>]*>[\\s\\S]*?</\(tag)>", with: " ", options: [.regularExpression, .caseInsensitive])
        }
        s = s.replacingOccurrences(of: "<(br|p|div|li|h[1-6]|tr)[^>]*>", with: "\n", options: [.regularExpression, .caseInsensitive])
        s = s.replacingOccurrences(of: "<[^>]+>", with: " ", options: .regularExpression)
        for (k, v) in ["&nbsp;": " ", "&amp;": "&", "&lt;": "<", "&gt;": ">", "&quot;": "\"", "&#39;": "'"] { s = s.replacingOccurrences(of: k, with: v) }
        s = s.replacingOccurrences(of: "[ \\t]+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\n\\s*\\n+", with: "\n\n", options: .regularExpression)
        return s.trimmed
    }

    static func httpFetch(_ a: [String: Any]) async -> ToolResult {
        let us = str(a, "url").trimmed
        guard let url = URL(string: us), let sch = url.scheme?.lowercased(), sch == "http" || sch == "https" else { return .err("只支持 http/https 地址") }
        var r = URLRequest(url: url)
        r.timeoutInterval = 25
        r.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) Tunyung/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: r)
            let http = resp as? HTTPURLResponse
            let ct = http?.value(forHTTPHeaderField: "Content-Type") ?? ""
            var body = String(data: data.prefix(2_000_000), encoding: .utf8) ?? String(decoding: data.prefix(2_000_000), as: UTF8.self)
            if ct.contains("html") || body.lowercased().contains("<html") { body = htmlToText(body) }
            let maxc = (a["max_chars"] as? Int) ?? 12000
            let head = "HTTP \(http?.statusCode ?? 0)  \(ct)  \(data.count) 字节\n"
            return ToolResult(output: head + Fence.untrusted(url.host ?? us, Redactor.redact(body).truncated(max(500, min(maxc, 40000)))),
                              isError: (http?.statusCode ?? 200) >= 400)
        } catch {
            return .err("请求失败：\(error.localizedDescription)")
        }
    }
}

@MainActor
final class WorkspaceEvents: ObservableObject {
    static let shared = WorkspaceEvents()
    @Published var version = 0
    @Published var lastChanged: String? = nil
    func bump(changed: String?) { version += 1; if let c = changed { lastChanged = c } }
}
