import Foundation

// MARK: - {{var}} template engine

enum WFTemplate {
    static let regex: NSRegularExpression? = try? NSRegularExpression(pattern: "\\{\\{\\s*([^{}]+?)\\s*\\}\\}", options: [])

    /// Replaces {{name}}, {{nodeId}}, {{nodeId.field.0}} … `json: true` escapes values for use inside JSON strings.
    static func render(_ t: String, vars: [String: String], input: String, json: Bool = false) -> String {
        guard t.contains("{{"), let re = regex else { return t }
        let ns = t as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: t, options: [], range: NSRange(location: 0, length: ns.length)) {
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last))
            let key = ns.substring(with: m.range(at: 1)).trimmingCharacters(in: .whitespaces)
            var v = lookup(key, vars: vars, input: input) ?? ""
            if json { v = escape(v) }
            out += v
            last = m.range.location + m.range.length
        }
        out += ns.substring(from: last)
        return out
    }

    static func lookup(_ key: String, vars: [String: String], input: String) -> String? {
        if key == "input" { return input }
        if let v = vars[key] { return v }
        let parts = key.split(separator: ".", omittingEmptySubsequences: false).map { String($0) }
        guard parts.count > 1 else { return nil }
        let base: String? = parts[0] == "input" ? input : vars[parts[0]]
        guard let b = base else { return nil }
        return extract(b, path: parts.dropFirst().joined(separator: "."))
    }

    static func extract(_ jsonText: String, path: String) -> String? {
        guard let root = JSON.object(jsonText) else { return nil }
        var cur: Any = root
        for seg in path.split(separator: ".").map({ String($0) }) where !seg.isEmpty {
            if let d = cur as? [String: Any], let v = d[seg] {
                cur = v
            } else if let a = cur as? [Any], let i = Int(seg), i >= 0, i < a.count {
                cur = a[i]
            } else if let a = cur as? [Any], seg == "length" {
                cur = a.count
            } else {
                return nil
            }
        }
        return stringify(cur)
    }

    static func stringify(_ v: Any) -> String {
        if let s = v as? String { return s }
        if v is NSNull { return "" }
        if JSONSerialization.isValidJSONObject(v) { return JSON.string(v) }
        return "\(v)"
    }

    /// JSON string literal including quotes.
    static func quote(_ s: String) -> String {
        let arr = JSON.string([s])           // ["..."]
        guard arr.count >= 2 else { return "\"\"" }
        return String(arr.dropFirst().dropLast())
    }

    /// JSON-escaped content without surrounding quotes.
    static func escape(_ s: String) -> String {
        let q = quote(s)
        guard q.count >= 2 else { return "" }
        return String(q.dropFirst().dropLast())
    }

    /// For injecting a value into JS: objects/arrays stay structured, everything else becomes a string.
    static func jsLiteral(_ s: String) -> String {
        let t = s.trimmed
        if (t.hasPrefix("{") || t.hasPrefix("[")), let o = JSON.object(t), JSONSerialization.isValidJSONObject(o) {
            return JSON.string(o)
        }
        return quote(s)
    }

    static func unescapeSep(_ s: String) -> String {
        s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t")
    }

    /// JSRunner output looks like "控制台输出：…\n返回值：xxx". Returns (value, logs).
    static func jsValue(_ output: String) -> (String, String) {
        guard let r = output.range(of: "返回值：", options: .backwards) else { return (output, "") }
        let logs = String(output[output.startIndex..<r.lowerBound]).trimmed
        return (String(output[r.upperBound...]), logs)
    }
}

struct WFError: Error {
    let message: String
    init(_ m: String) { message = m }
}

private struct WFNodeResult {
    var output: String
    var port: String = "out"
}

// MARK: - Runner

@MainActor
final class WorkflowRunner: ObservableObject {
    @Published var isRunning = false
    @Published var currentNodeId: String? = nil
    @Published var run: WFRun? = nil
    @Published var approvalMessage: String? = nil
    @Published var statusText: String = ""

    /// false = called by the agent (no UI): approval nodes stop the run, dangerous tools are refused.
    let interactive: Bool
    /// Save a workspace snapshot before nodes that may write files.
    var snapshotWrites = false

    static let maxExecutions = 200
    private static var nesting = 0

    private var task: Task<Void, Never>? = nil
    private var approvalCont: CheckedContinuation<Bool, Never>? = nil
    private var wf = Workflow.blank()
    private var vars: [String: String] = [:]
    private var cur = WFRun(id: "", workflowId: "", started: Date(), status: "running")
    private var execCount = 0
    private var deferredMerges: [String] = []
    private var cancelled = false

    init(interactive: Bool = true) { self.interactive = interactive }

    // MARK: control

    func start(_ w: Workflow, input: String) {
        guard !isRunning else { return }
        isRunning = true
        task = Task { [weak self] in
            guard let self = self else { return }
            _ = await self.execute(w, input: input)
        }
    }

    func rerun(_ w: Workflow, from src: WFRun, stepIndex: Int) {
        guard !isRunning else { return }
        isRunning = true
        task = Task { [weak self] in
            guard let self = self else { return }
            _ = await self.execute(w, input: src.input, resumeFrom: src, stepIndex: stepIndex)
        }
    }

    func cancel() {
        cancelled = true
        task?.cancel()
        answerApproval(false)
    }

    func answerApproval(_ ok: Bool) {
        let c = approvalCont
        approvalCont = nil
        approvalMessage = nil
        c?.resume(returning: ok)
    }

    // MARK: execution

    @discardableResult
    func execute(_ w: Workflow, input: String, resumeFrom: WFRun? = nil, stepIndex: Int = 0) async -> WFRun {
        wf = w
        execCount = 0
        deferredMerges = []
        cancelled = false
        isRunning = true
        statusText = "运行中…"
        cur = WFRun(id: UUID().uuidString, workflowId: w.id, workflowName: w.name, started: Date(), status: "running", input: input)

        var startId: String? = nil
        var startInput = input
        var setupError: String? = nil

        if let src = resumeFrom {
            if stepIndex >= 0 && stepIndex < src.steps.count {
                let st = src.steps[stepIndex]
                cur.input = src.input
                cur.steps = Array(src.steps.prefix(stepIndex))
                cur.note = "从第 \(stepIndex + 1) 步「\(st.title)」重跑"
                let snap = stepIndex > 0 ? src.steps[stepIndex - 1].vars : src.initialVars
                vars = WorkflowRunner.decodeVars(snap)
                cur.initialVars = src.initialVars
                startInput = st.input
                if w.node(st.nodeId) != nil { startId = st.nodeId } else { setupError = "工作流里已经没有「\(st.title)」这个节点了" }
            } else {
                setupError = "找不到要重跑的步骤"
            }
        } else {
            vars = ["input": input]
            cur.initialVars = JSON.string(vars)
            if let s = w.nodes.first(where: { $0.type == .start }) { startId = s.id } else { setupError = "工作流缺少「开始」节点" }
        }
        run = cur

        WorkflowRunner.nesting += 1
        defer { WorkflowRunner.nesting -= 1 }

        if WorkflowRunner.nesting > 3 { setupError = "工作流嵌套调用超过 3 层，已停止。" }

        if let e = setupError {
            cur.status = "error"
            cur.error = e
        } else if let sid = startId {
            do {
                let last = try await walk(sid, input: startInput)
                var guardCount = 0
                while !deferredMerges.isEmpty && guardCount < 50 {
                    guardCount += 1
                    let m = deferredMerges.removeFirst()
                    _ = try await walk(m, input: vars["last"] ?? "", forceMerge: true)
                }
                if cur.output.isEmpty { cur.output = vars["last"] ?? last }
                cur.status = "ok"
            } catch {
                if cancelled || Task.isCancelled || error is CancellationError {
                    cur.status = "cancelled"
                    cur.error = "已手动停止"
                } else {
                    cur.status = "error"
                    cur.error = (error as? WFError)?.message ?? error.localizedDescription
                }
            }
        }
        Store.shared.put("wfrun", cur.id, cur)
        run = cur
        currentNodeId = nil
        isRunning = false
        approvalMessage = nil
        statusText = cur.status == "ok" ? "完成" : (cur.error ?? cur.statusLabel)
        return cur
    }

    static func decodeVars(_ s: String) -> [String: String] {
        guard let d = JSON.object(s) as? [String: Any] else { return [:] }
        var out: [String: String] = [:]
        for (k, v) in d { out[k] = WFTemplate.stringify(v) }
        return out
    }

    private func snapshotVars() -> String {
        var small: [String: String] = [:]
        for (k, v) in vars { small[k] = v.count > 20000 ? String(v.prefix(20000)) : v }
        return JSON.string(small)
    }

    private func record(_ node: WFNode, input: String, output: String, ok: Bool, t0: Date, snap: String?, port: String?) {
        let step = WFStep(nodeId: node.id, title: node.title, type: node.type.rawValue,
                          input: Redactor.redact(input).truncated(20000), output: Redactor.redact(output).truncated(20000),
                          ok: ok, ms: Int(Date().timeIntervalSince(t0) * 1000), vars: snapshotVars(),
                          workspaceSnapshotId: snap, port: port)
        cur.steps.append(step)
        run = cur
        Store.shared.put("wfrun", cur.id, cur)
    }

    private func walk(_ nodeId: String, input: String, forceMerge: Bool = false) async throws -> String {
        if cancelled || Task.isCancelled { throw CancellationError() }
        guard let node = wf.node(nodeId) else { throw WFError("找不到节点 \(nodeId)（连线指向了已删除的节点）") }

        if node.type == .merge && !forceMerge {
            let preds = wf.edges.filter { $0.to == node.id }.map { $0.from }
            let missing = preds.filter { vars[$0] == nil }
            if !missing.isEmpty {
                if !deferredMerges.contains(node.id) { deferredMerges.append(node.id) }
                return input
            }
            deferredMerges.removeAll { $0 == node.id }
        }

        execCount += 1
        if execCount > WorkflowRunner.maxExecutions {
            throw WFError("已经执行了 \(WorkflowRunner.maxExecutions) 个节点，可能有死循环，已自动停止。")
        }
        currentNodeId = node.id
        statusText = "执行：\(node.title)"

        var snap: String? = nil
        if snapshotWrites && node.type.mayWrite {
            snap = Snapshots.save("工作流「\(wf.name)」第\(cur.steps.count + 1)步前")
        }
        let t0 = Date()
        let result: WFNodeResult
        do {
            result = try await exec(node, input: input)
        } catch {
            if cancelled || Task.isCancelled || error is CancellationError {
                record(node, input: input, output: "已停止", ok: false, t0: t0, snap: snap, port: nil)
                throw CancellationError()
            }
            let msg = (error as? WFError)?.message ?? error.localizedDescription
            record(node, input: input, output: msg, ok: false, t0: t0, snap: snap, port: nil)
            throw WFError("「\(node.title)」出错：\(msg)")
        }

        vars[node.id] = result.output
        vars["last"] = result.output
        if let n = node.config["save_as"]?.trimmed, !n.isEmpty { vars[n] = result.output }
        record(node, input: input, output: result.output, ok: true, t0: t0, snap: snap,
               port: result.port == "out" ? nil : result.port)
        if node.type == .end { cur.output = result.output; run = cur }

        let nexts = wf.edges.filter { $0.from == node.id && $0.fromPort == result.port }.map { $0.to }
        var last = result.output
        for t in nexts {
            last = try await walk(t, input: result.output)
        }
        return last
    }

    private func askApproval(_ msg: String) async -> Bool {
        if cancelled { return false }
        approvalMessage = msg
        let ok: Bool = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            self.approvalCont = c
        }
        approvalMessage = nil
        return ok
    }

    private func r(_ node: WFNode, _ key: String, _ input: String, json: Bool = false) -> String {
        WFTemplate.render(node.config[key] ?? "", vars: vars, input: input, json: json)
    }

    private func num(_ node: WFNode, _ key: String, _ def: Int) -> Int {
        Int((node.config[key] ?? "").trimmed) ?? def
    }

    // swiftlint:disable:next cyclomatic_complexity
    private func exec(_ node: WFNode, input: String) async throws -> WFNodeResult {
        let c = node.config
        switch node.type {
        case .start:
            var v = input
            if v.trimmed.isEmpty { v = c["default"] ?? "" }
            let name = (c["var"] ?? "input").trimmed
            if !name.isEmpty { vars[name] = v }
            vars["input"] = v
            return WFNodeResult(output: v)

        case .end:
            let t = c["template"] ?? ""
            return WFNodeResult(output: t.trimmed.isEmpty ? input : r(node, "template", input))

        case .llm:
            let text = try await callLLM(prompt: r(node, "prompt", input), system: r(node, "system", input),
                                         model: (c["model"] ?? "").trimmed)
            return WFNodeResult(output: text)

        case .agent:
            guard AppState.shared.activeProvider != nil else { throw WFError("还没有配置模型，请先添加 API Key") }
            let aid = c["agent"] ?? ""
            let agent = Store.shared.agents().first(where: { $0.id == aid }) ?? Agents.current()
            let out = await AgentEngine.runHeadless(prompt: r(node, "task", input), agent: agent, provider: nil,
                                                    convId: "workflow-" + wf.id, depth: 1, mode: .auto)
            if cancelled || Task.isCancelled { throw CancellationError() }
            return WFNodeResult(output: out)

        case .tool:
            let name = (c["tool"] ?? "").trimmed
            guard !name.isEmpty else { throw WFError("没有选择工具") }
            let tools = ToolRegistry.tools(agent: Agents.current(), depth: 1)
            guard let tool = tools.first(where: { $0.spec.name == name }) else { throw WFError("没有这个工具：\(name)") }
            let argText = r(node, "args", input, json: true).trimmed
            var args: [String: Any] = [:]
            if !argText.isEmpty {
                guard let a = JSON.object(argText) as? [String: Any] else { throw WFError("参数不是合法的 JSON 对象：\(argText.prefix(200))") }
                args = a
            }
            let risk = tool.risk(args)
            if risk == .dangerous {
                if interactive {
                    let ok = await askApproval("工具「\(ToolKit.label(name))」是危险操作，参数：\n\(JSON.prettyArgs(argText).prefix(600))\n\n要执行吗？")
                    if !ok { throw WFError("你拒绝了这次危险操作") }
                } else {
                    throw WFError("工具「\(name)」是危险操作，智能体后台运行工作流时不允许，请在编排页手动运行。")
                }
            }
            let res = await tool.run(args)
            if res.isError { throw WFError(res.output) }
            return WFNodeResult(output: res.output)

        case .codeJS:
            let code = c["code"] ?? ""
            let script = "var input = \(WFTemplate.jsLiteral(input));\nvar vars = \(JSON.string(vars));\n(function(){\n\(code)\n})()"
            let res = await JSRunner.eval(script)
            if res.isError { throw WFError(res.output) }
            let (v, logs) = WFTemplate.jsValue(res.output)
            if v == "undefined" { return WFNodeResult(output: logs) }
            return WFNodeResult(output: v)

        case .python:
            let code = c["code"] ?? ""
            let b64 = Data(input.utf8).base64EncodedString()
            let t = input.trimmed
            let parse = t.hasPrefix("{") || t.hasPrefix("[")
            var prefix = "import json, base64\ninput = base64.b64decode('\(b64)').decode('utf-8')\n"
            if parse { prefix += "try:\n    input = json.loads(input)\nexcept Exception:\n    pass\n" }
            let res = await PythonRunner.shared.run(prefix + code)
            if res.isError { throw WFError(res.output) }
            return WFNodeResult(output: res.output)

        case .http:
            return WFNodeResult(output: try await doHTTP(node, input: input))

        case .condition:
            let expr = WorkflowRunner.cleanExpr(c["expr"] ?? "false")
            let v = try await jsEval("return !!(\n\(expr)\n);", input: input)
            return WFNodeResult(output: input, port: v == "true" ? "true" : "false")

        case .branch:
            let expr = WorkflowRunner.cleanExpr(c["expr"] ?? "input")
            let v = try await jsEval("return String(\n\(expr)\n);", input: input).trimmed
            let cases = WFNodeType.switchCases(c)
            let port = cases.contains(v) ? v : "default"
            return WFNodeResult(output: input, port: port)

        case .loop:
            let src = r(node, "items", input)
            var items: [String] = []
            if let arr = JSON.object(src.trimmed) as? [Any] {
                items = arr.map { WFTemplate.stringify($0) }
            } else {
                items = src.components(separatedBy: "\n").map { $0.trimmed }.filter { !$0.isEmpty }
            }
            let maxN = max(1, min(num(node, "max", 50), 200))
            if items.count > maxN { items = Array(items.prefix(maxN)) }
            let body = wf.edges.filter { $0.from == node.id && $0.fromPort == "body" }.map { $0.to }
            var results: [String] = []
            for (i, item) in items.enumerated() {
                if cancelled || Task.isCancelled { throw CancellationError() }
                vars["item"] = item
                vars["index"] = "\(i)"
                statusText = "循环第 \(i + 1)/\(items.count) 项"
                var last = item
                for t in body { last = try await walk(t, input: item) }
                results.append(last)
            }
            vars["item"] = nil
            vars["index"] = nil
            return WFNodeResult(output: JSON.string(results), port: "done")

        case .setVar:
            let name = (c["name"] ?? "").trimmed
            guard !name.isEmpty else { throw WFError("变量名不能为空") }
            let v = r(node, "value", input)
            vars[name] = v
            return WFNodeResult(output: v)

        case .template:
            return WFNodeResult(output: r(node, "template", input))

        case .jsonExtract:
            let src = r(node, "source", input)
            let path = (c["path"] ?? "").trimmed
            if path.isEmpty { return WFNodeResult(output: src) }
            guard JSON.object(src.trimmed) != nil else { throw WFError("来源不是合法 JSON：\(src.prefix(200))") }
            guard let v = WFTemplate.extract(src.trimmed, path: path) else { throw WFError("JSON 里没有路径 \(path)") }
            return WFNodeResult(output: v)

        case .textSplit:
            let src = r(node, "source", input)
            var sep = WFTemplate.unescapeSep(c["sep"] ?? "")
            if sep.isEmpty { sep = "\n" }
            let parts = src.components(separatedBy: sep).map { $0.trimmed }.filter { !$0.isEmpty }
            return WFNodeResult(output: JSON.string(parts))

        case .merge:
            let preds = wf.edges.filter { $0.to == node.id }.map { $0.from }
            var outs: [String] = []
            var seen: Set<String> = []
            for p in preds where !seen.contains(p) {
                seen.insert(p)
                if let v = vars[p] { outs.append(v) }
            }
            if outs.isEmpty { outs = [input] }
            if (c["mode"] ?? "") == "JSON 数组" { return WFNodeResult(output: JSON.string(outs)) }
            var sep = WFTemplate.unescapeSep(c["sep"] ?? "\n\n")
            if sep.isEmpty { sep = "\n\n" }
            return WFNodeResult(output: outs.joined(separator: sep))

        case .kbSearch:
            let q = r(node, "query", input).trimmed
            let kb = (c["kb"] ?? "").trimmed
            let hits = await KnowledgeStore.search(query: q, kbId: kb.isEmpty ? nil : kb, limit: max(1, min(num(node, "limit", 5), 30)))
            if hits.isEmpty { return WFNodeResult(output: "（知识库里没有找到相关内容）") }
            let text = hits.map { "【\($0.docName)】\($0.text)" }.joined(separator: "\n\n")
            return WFNodeResult(output: text)

        case .memoryWrite:
            let text = r(node, "text", input).trimmed
            guard !text.isEmpty else { throw WFError("要记住的内容是空的") }
            _ = MemoryStore.save(text: text, tags: c["tags"] ?? "")
            return WFNodeResult(output: "已记住：" + text.truncated(200))

        case .memoryRead:
            let items = MemoryStore.search(r(node, "query", input).trimmed, limit: max(1, min(num(node, "limit", 5), 30)))
            if items.isEmpty { return WFNodeResult(output: "（没有相关记忆）") }
            return WFNodeResult(output: items.map { "- " + $0.text }.joined(separator: "\n"))

        case .fileWrite:
            let path = r(node, "path", input).trimmed
            var content = r(node, "content", input)
            if (c["mode"] ?? "") == "追加", let u = Workspace.resolve(path), let old = try? String(contentsOf: u, encoding: .utf8) {
                content = old + (old.hasSuffix("\n") || old.isEmpty ? "" : "\n") + content
            }
            let res = ToolKit.fsWrite(["path": path, "content": content])
            if res.isError { throw WFError(res.output) }
            return WFNodeResult(output: res.output)

        case .fileRead:
            let path = r(node, "path", input).trimmed
            guard let u = Workspace.resolve(path) else { throw WFError("路径越界，只能读工作区") }
            guard let data = FileManager.default.contents(atPath: u.path) else { throw WFError("文件不存在：\(path)") }
            guard let s = String(data: data, encoding: .utf8) else { throw WFError("不是 UTF-8 文本文件") }
            return WFNodeResult(output: s.truncated(100_000))

        case .delay:
            let secs = min(max(Double((c["seconds"] ?? "1").trimmed) ?? 1, 0), 600)
            statusText = "等待 \(Int(secs)) 秒…"
            try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
            return WFNodeResult(output: input)

        case .approval:
            let msg = r(node, "message", input)
            guard interactive else {
                throw WFError("工作流里有「人工确认」节点，只能在 编排 页里手动运行。")
            }
            statusText = "等待你确认…"
            let ok = await askApproval(msg)
            if !ok {
                if cancelled { throw CancellationError() }
                throw WFError("你选择了终止")
            }
            return WFNodeResult(output: input)

        case .card:
            let json = r(node, "card", input, json: true).trimmed
            let out = "[[card_v1]]" + json
            guard CardV1.parse(out) != nil else { throw WFError("卡片 JSON 不合法（需要至少有 title）：\(json.prefix(300))") }
            return WFNodeResult(output: out)
        }
    }

    private static func cleanExpr(_ e: String) -> String {
        var t = e.trimmed
        while t.hasSuffix(";") { t.removeLast(); t = t.trimmed }
        return t.isEmpty ? "undefined" : t
    }

    private func jsEval(_ body: String, input: String) async throws -> String {
        let script = "var input = \(WFTemplate.jsLiteral(input));\nvar vars = \(JSON.string(vars));\n(function(){\n\(body)\n})()"
        let res = await JSRunner.eval(script)
        if res.isError { throw WFError("表达式出错：" + res.output) }
        return WFTemplate.jsValue(res.output).0
    }

    private func callLLM(prompt: String, system: String, model: String) async throws -> String {
        guard var cfg = AppState.shared.activeProvider else { throw WFError("还没有配置模型，请先添加 API Key") }
        if !model.isEmpty { cfg.model = model }
        let key = Vault.get(cfg.keyRef) ?? ""
        let req = ChatRequestInput(model: cfg.model, system: system, messages: [ChatMessage(role: .user, text: prompt)], tools: [])
        let text = Ref("")
        let err = Ref<String?>(nil)
        do {
            try await Gateway.stream(cfg: cfg, key: key, input: req) { ev in
                switch ev {
                case .text(let s): text.v += s
                case .error(let e): err.v = e
                default: break
                }
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw WFError((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
        if text.v.isEmpty, let e = err.v { throw WFError("模型报错：" + Redactor.redact(e)) }
        return text.v
    }

    private func doHTTP(_ node: WFNode, input: String) async throws -> String {
        let urlS = r(node, "url", input).trimmed
        guard let url = URL(string: urlS), let sch = url.scheme?.lowercased(), sch == "http" || sch == "https" else {
            throw WFError("URL 不对：\(urlS)")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.httpMethod = (node.config["method"] ?? "GET").uppercased()
        for line in r(node, "headers", input).components(separatedBy: "\n") {
            guard let idx = line.firstIndex(of: ":") else { continue }
            let k = String(line[line.startIndex..<idx]).trimmed
            let v = String(line[line.index(after: idx)...]).trimmed
            if !k.isEmpty { req.setValue(v, forHTTPHeaderField: k) }
        }
        let body = r(node, "body", input)
        if !body.isEmpty && req.httpMethod != "GET" {
            req.httpBody = Data(body.utf8)
            if req.value(forHTTPHeaderField: "Content-Type") == nil {
                let t = body.trimmed
                req.setValue(t.hasPrefix("{") || t.hasPrefix("[") ? "application/json" : "text/plain; charset=utf-8",
                             forHTTPHeaderField: "Content-Type")
            }
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let text = String(data: data.prefix(2_000_000), encoding: .utf8) ?? String(decoding: data.prefix(2_000_000), as: UTF8.self)
            if code >= 400 { throw WFError("HTTP \(code)：\(Redactor.redact(text).prefix(300))") }
            return Redactor.redact(text).truncated(60000)
        } catch let e as WFError {
            throw e
        } catch {
            if Task.isCancelled { throw CancellationError() }
            throw WFError("请求失败：\(error.localizedDescription)")
        }
    }
}
