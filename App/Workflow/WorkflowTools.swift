import Foundation

// MARK: - Persistence helpers

enum WFStore {
    @MainActor static func all() -> [Workflow] { Store.shared.list("workflow", Workflow.self) }
    @MainActor static func get(_ id: String) -> Workflow? { Store.shared.get("workflow", id, Workflow.self) }
    @MainActor static func save(_ wf: Workflow) {
        var w = wf
        w.updated = Date()
        Store.shared.put("workflow", w.id, w)
    }
    @MainActor static func delete(_ id: String) {
        Store.shared.remove("workflow", id)
        for r in runs(workflowId: id) { Store.shared.remove("wfrun", r.id) }
    }
    @MainActor static func runs(workflowId: String?) -> [WFRun] {
        let all = Store.shared.list("wfrun", WFRun.self)
        let f = workflowId == nil ? all : all.filter { $0.workflowId == workflowId! }
        return f.sorted { $0.started > $1.started }
    }
    @MainActor static func find(_ nameOrId: String) -> Workflow? {
        let q = nameOrId.trimmed
        guard !q.isEmpty else { return nil }
        let list = all()
        return list.first(where: { $0.id == q }) ?? list.first(where: { $0.name == q })
            ?? list.first(where: { $0.name.localizedCaseInsensitiveContains(q) })
    }
    /// Copy with fresh id (node/edge ids stay, they are per-workflow).
    @MainActor static func fork(_ wf: Workflow, name: String? = nil) -> Workflow {
        var w = wf
        w.id = UUID().uuidString
        w.name = name ?? (wf.name + "（分叉）")
        save(w)
        return w
    }

    /// Simple layered layout: BFS depth from start → row, siblings spread horizontally.
    static func autoLayout(_ wf: inout Workflow) {
        guard !wf.nodes.isEmpty else { return }
        var depth: [String: Int] = [:]
        var queue: [String] = []
        let starts = wf.nodes.filter { $0.type == .start }.map { $0.id }
        let roots = starts.isEmpty ? [wf.nodes[0].id] : starts
        for r in roots { depth[r] = 0; queue.append(r) }
        var guardN = 0
        while !queue.isEmpty && guardN < 2000 {
            guardN += 1
            let n = queue.removeFirst()
            let d = depth[n] ?? 0
            for e in wf.edges where e.from == n {
                if depth[e.to] == nil { depth[e.to] = d + 1; queue.append(e.to) }
            }
        }
        var maxD = depth.values.max() ?? 0
        for n in wf.nodes where depth[n.id] == nil { maxD += 1; depth[n.id] = maxD }
        var rows: [Int: [Int]] = [:]
        for (i, n) in wf.nodes.enumerated() { rows[depth[n.id] ?? 0, default: []].append(i) }
        let colW = 210.0, rowH = 150.0
        let widest = Double((rows.values.map { $0.count }.max() ?? 1) - 1) * colW
        for (d, idxs) in rows {
            let total = Double(idxs.count - 1) * colW
            let left = 130.0 + (widest - total) / 2
            for (k, i) in idxs.enumerated() {
                wf.nodes[i].x = left + Double(k) * colW
                wf.nodes[i].y = 80 + Double(d) * rowH
            }
        }
    }
}

// MARK: - Factory

enum WorkflowFactory {
    /// Turns a chat into a workflow: start → one 大模型 node per user message / one 工具 node per tool call → end.
    @MainActor
    static func fromConversation(convId: String, title: String) -> String {
        let msgs = Store.shared.messages(convId)
        var nodes: [WFNode] = []
        let start = WFNode(type: .start)
        nodes.append(start)
        var n = 0
        for m in msgs {
            if m.role == .user {
                let t = m.text.trimmed
                if t.isEmpty { continue }
                n += 1
                nodes.append(WFNode(type: .llm, title: "提问 \(n)：" + String(t.prefix(10)), config: ["prompt": t]))
            } else if m.role == .assistant, let calls = m.toolCalls {
                for call in calls {
                    nodes.append(WFNode(type: .tool, title: "工具：" + ToolKit.label(call.name),
                                        config: ["tool": call.name, "args": JSON.prettyArgs(call.arguments)]))
                }
            }
        }
        nodes.append(WFNode(type: .end))
        var edges: [WFEdge] = []
        for i in 0..<(nodes.count - 1) { edges.append(WFEdge(from: nodes[i].id, fromPort: "out", to: nodes[i + 1].id)) }
        for i in nodes.indices { nodes[i].x = 200; nodes[i].y = 80 + Double(i) * 130 }
        let name = title.trimmed.isEmpty ? "对话转工作流" : title.trimmed
        let wf = Workflow(id: UUID().uuidString, name: name, desc: "由对话自动生成（\(msgs.count) 条消息）",
                          nodes: nodes, edges: edges, updated: Date())
        WFStore.save(wf)
        return wf.id
    }

    /// Builds a workflow from an agent-supplied spec. nodes: [{id?, type, title?, config?}], edges: [{from, to, port?}].
    @MainActor
    static func fromSpec(name: String, desc: String, nodes rawNodes: [Any], edges rawEdges: [Any]?) -> (Workflow?, String) {
        var nodes: [WFNode] = []
        var idMap: [String: String] = [:]
        var problems: [String] = []
        for (i, raw) in rawNodes.enumerated() {
            guard let d = raw as? [String: Any] else { problems.append("第 \(i + 1) 个节点不是对象"); continue }
            let ts = ToolKit.str(d, "type")
            guard let type = WFNodeType.parse(ts) else { problems.append("第 \(i + 1) 个节点类型未知：\(ts)"); continue }
            var cfg: [String: String] = [:]
            if let c = d["config"] as? [String: Any] {
                for (k, v) in c { cfg[k] = WFTemplate.stringify(v) }
            }
            let given = ToolKit.str(d, "id").trimmed
            var nid = given.isEmpty ? WFID.short() : given
            if nodes.contains(where: { $0.id == nid }) { nid = WFID.short() }
            if !given.isEmpty { idMap[given] = nid }
            let title = ToolKit.str(d, "title").trimmed
            nodes.append(WFNode(id: nid, type: type, title: title.isEmpty ? nil : title, config: cfg))
        }
        if nodes.isEmpty { return (nil, "没有可用的节点。" + problems.joined(separator: "；")) }
        var edges: [WFEdge] = []
        if let re = rawEdges, !re.isEmpty {
            for raw in re {
                guard let d = raw as? [String: Any] else { continue }
                let f = ToolKit.str(d, "from").trimmed, t = ToolKit.str(d, "to").trimmed
                let from = idMap[f] ?? f, to = idMap[t] ?? t
                guard let fn = nodes.first(where: { $0.id == from }), nodes.contains(where: { $0.id == to }) else {
                    problems.append("连线 \(f)→\(t) 指向不存在的节点"); continue
                }
                var port = ToolKit.str(d, "port").trimmed
                if port.isEmpty { port = ToolKit.str(d, "fromPort").trimmed }
                let ports = fn.type.outPorts(fn.config)
                if port.isEmpty || !ports.contains(port) {
                    if !port.isEmpty { problems.append("节点 \(f) 没有端口 \(port)，已改为 \(ports.first ?? "out")") }
                    port = ports.first ?? "out"
                }
                edges.append(WFEdge(from: from, fromPort: port, to: to))
            }
        } else {
            if !nodes.contains(where: { $0.type == .start }) { nodes.insert(WFNode(type: .start), at: 0) }
            if !nodes.contains(where: { $0.type == .end }) { nodes.append(WFNode(type: .end)) }
            for i in 0..<(nodes.count - 1) {
                let p = nodes[i].type.outPorts(nodes[i].config).first ?? "out"
                if nodes[i].type == .end { continue }
                edges.append(WFEdge(from: nodes[i].id, fromPort: p, to: nodes[i + 1].id))
            }
        }
        if !nodes.contains(where: { $0.type == .start }) { problems.append("警告：没有开始节点，无法运行") }
        var wf = Workflow(id: UUID().uuidString, name: name.trimmed.isEmpty ? "新工作流" : name.trimmed, desc: desc,
                          nodes: nodes, edges: edges, updated: Date())
        WFStore.autoLayout(&wf)
        WFStore.save(wf)
        return (wf, problems.joined(separator: "；"))
    }

    static func summary(_ r: WFRun) -> String {
        var s = "运行状态：\(r.statusLabel)\n"
        if let e = r.error { s += "错误：\(e)\n" }
        s += "最终输出：\n\(r.output.truncated(8000))\n\n步骤：\n"
        for (i, st) in r.steps.enumerated() {
            let o = String(st.output.replacingOccurrences(of: "\n", with: " ").prefix(120))
            let mark = st.ok ? "✅" : "❌"
            var portText = ""
            if let p = st.port { portText = " →" + WFNodeType.portLabel(p) }
            s += mark + " \(i + 1). " + st.title + "（\(st.ms)ms）" + portText + "：" + o + "\n"
        }
        return s
    }
}

// MARK: - Built-in templates

enum WFTemplates {
    static func all() -> [Workflow] { [research(), support(), translate()] }

    static func research() -> Workflow {
        let s = WFNode(id: "start", type: .start, config: ["var": "topic", "default": "iPhone 上的本地大模型"])
        let a = WFNode(id: "research", type: .agent, title: "研究员调研",
                       config: ["agent": "researcher", "task": "调研主题：{{topic}}。联网查资料，列出 5-8 条关键要点，每条附来源链接。"])
        let l = WFNode(id: "summary", type: .llm, title: "整理成报告",
                       config: ["prompt": "把下面的调研资料整理成一份结构清晰的中文 Markdown 报告（标题、摘要、要点、来源）：\n\n{{research}}"])
        let w = WFNode(id: "write", type: .fileWrite, title: "写入报告",
                       config: ["path": "reports/调研报告.md", "content": "{{summary}}", "mode": "覆盖"])
        let e = WFNode(id: "end", type: .end, config: ["template": "报告已写入 reports/调研报告.md\n\n{{summary}}"])
        var wf = Workflow(id: UUID().uuidString, name: "资料调研→总结→写文件", desc: "研究员智能体联网调研，大模型整理成报告，写进工作区",
                          nodes: [s, a, l, w, e],
                          edges: [WFEdge(from: "start", to: "research"), WFEdge(from: "research", to: "summary"),
                                  WFEdge(from: "summary", to: "write"), WFEdge(from: "write", to: "end")], updated: Date())
        WFStore.autoLayout(&wf)
        return wf
    }

    static func support() -> Workflow {
        let s = WFNode(id: "start", type: .start, config: ["var": "question", "default": "我买的东西坏了，想退款"])
        let c = WFNode(id: "classify", type: .llm, title: "判断问题类别",
                       config: ["prompt": "判断下面这条客户消息属于哪一类，只回答一个词：退款、技术、其他。\n消息：{{question}}"])
        let sw = WFNode(id: "route", type: .branch, title: "按类别分流",
                        config: ["expr": "String(input).indexOf('退款') >= 0 ? '退款' : (String(input).indexOf('技术') >= 0 ? '技术' : '其他')",
                                 "cases": "退款,技术"])
        let r1 = WFNode(id: "refund", type: .llm, title: "退款客服",
                        config: ["prompt": "你是耐心的退款客服。礼貌回复客户，说明退款流程（申请→寄回→3-5个工作日到账）：\n{{question}}"])
        let r2 = WFNode(id: "tech", type: .llm, title: "技术支持",
                        config: ["prompt": "你是技术支持工程师。给出分步排查建议：\n{{question}}"])
        let r3 = WFNode(id: "other", type: .llm, title: "通用客服",
                        config: ["prompt": "你是友好的客服，简短回复客户：\n{{question}}"])
        let e = WFNode(id: "end", type: .end, config: ["template": "类别：{{classify}}\n\n{{last}}"])
        var wf = Workflow(id: UUID().uuidString, name: "条件分流客服", desc: "大模型判断类别，分支节点把问题交给不同的客服提示词",
                          nodes: [s, c, sw, r1, r2, r3, e],
                          edges: [WFEdge(from: "start", to: "classify"), WFEdge(from: "classify", to: "route"),
                                  WFEdge(from: "route", fromPort: "退款", to: "refund"),
                                  WFEdge(from: "route", fromPort: "技术", to: "tech"),
                                  WFEdge(from: "route", fromPort: "default", to: "other"),
                                  WFEdge(from: "refund", to: "end"), WFEdge(from: "tech", to: "end"),
                                  WFEdge(from: "other", to: "end")], updated: Date())
        WFStore.autoLayout(&wf)
        return wf
    }

    static func translate() -> Workflow {
        let s = WFNode(id: "start", type: .start, config: ["var": "lines", "default": "你好\n今天天气不错\n谢谢你的帮助"])
        let sp = WFNode(id: "split", type: .textSplit, title: "按行切分", config: ["source": "{{lines}}", "sep": "\\n"])
        let lp = WFNode(id: "loop", type: .loop, title: "逐句翻译", config: ["items": "{{split}}", "max": "50"])
        let tr = WFNode(id: "tr", type: .llm, title: "翻译成英文",
                        config: ["prompt": "把这句话翻译成英文，只输出译文：{{item}}"])
        let js = WFNode(id: "pair", type: .codeJS, title: "对照排版",
                        config: ["code": "var src = JSON.parse(vars.split);\nreturn input.map(function(t, i){ return (i+1) + '. ' + src[i] + ' → ' + t; }).join('\\n');"])
        let e = WFNode(id: "end", type: .end, config: ["template": "翻译结果：\n{{pair}}"])
        var wf = Workflow(id: UUID().uuidString, name: "循环批量翻译", desc: "按行切分，循环逐句翻译，JS 排成对照表",
                          nodes: [s, sp, lp, tr, js, e],
                          edges: [WFEdge(from: "start", to: "split"), WFEdge(from: "split", to: "loop"),
                                  WFEdge(from: "loop", fromPort: "body", to: "tr"),
                                  WFEdge(from: "loop", fromPort: "done", to: "pair"),
                                  WFEdge(from: "pair", to: "end")], updated: Date())
        WFStore.autoLayout(&wf)
        return wf
    }
}

// MARK: - Agent tools

enum WorkflowTools {
    @MainActor
    static func all() -> [AgentTool] {
        let typeDoc = WFNodeType.allCases.map { t -> String in
            let keys = t.fields.map { $0.key }.joined(separator: ",")
            let ports = t.outPorts(t.defaultConfig).joined(separator: "/")
            return "\(t.rawValue)(\(t.label); config: \(keys.isEmpty ? "无" : keys); 端口: \(ports.isEmpty ? "无" : ports))"
        }.joined(separator: "；")
        return [
            AgentTool(spec: ToolSpec(name: "workflow_list", description: "列出用户在 编排 页里保存的所有工作流（名称、id、节点数、说明）。",
                                     parameters: ToolKit.obj([:], [])),
                      risk: { _ in .safe },
                      run: { _ in
                          let list = WFStore.all()
                          if list.isEmpty { return ToolResult(output: "还没有工作流。可以用 workflow_create 新建。") }
                          return ToolResult(output: list.map { "- \($0.name)（id: \($0.id)）\($0.nodes.count) 个节点 \($0.desc)" }.joined(separator: "\n"))
                      }),
            AgentTool(spec: ToolSpec(name: "workflow_run", description: "按名称或 id 运行一个工作流，返回最终输出和每一步摘要。含“人工确认”节点的工作流需要用户在编排页手动运行。",
                                     parameters: ToolKit.obj(["name_or_id": ToolKit.s("工作流名称或 id"), "input": ToolKit.s("传给开始节点的输入")], ["name_or_id"])),
                      risk: { _ in .write },
                      run: { a in
                          guard let wf = WFStore.find(ToolKit.str(a, "name_or_id")) else {
                              return .err("找不到工作流：\(ToolKit.str(a, "name_or_id"))。先用 workflow_list 看看有哪些。")
                          }
                          let runner = WorkflowRunner(interactive: false)
                          let r = await runner.execute(wf, input: ToolKit.str(a, "input"))
                          return ToolResult(output: "工作流「\(wf.name)」\n" + WorkflowFactory.summary(r), isError: r.status != "ok")
                      }),
            AgentTool(spec: ToolSpec(name: "workflow_create",
                                     description: "根据描述创建一个工作流（会出现在 编排 页）。nodes 是 JSON 数组：[{\"id\":\"a\",\"type\":\"start\",\"title\":\"开始\",\"config\":{...}}]；edges 可选：[{\"from\":\"a\",\"to\":\"b\",\"port\":\"out\"}]，省略时按顺序串联（自动补开始/结束）。模板语法 {{input}}=上一步输出、{{节点id}}、{{节点id.字段}}、{{变量名}}，循环体里 {{item}} {{index}}，{{last}}=最后输出。节点类型：" + typeDoc,
                                     parameters: ToolKit.obj(["name": ToolKit.s("工作流名称"), "description": ToolKit.s("说明"),
                                                              "nodes": ToolKit.s("节点 JSON 数组"), "edges": ToolKit.s("连线 JSON 数组，可空")], ["name", "nodes"])),
                      risk: { _ in .write },
                      run: { a in
                          let nodes: [Any]? = (a["nodes"] as? [Any]) ?? (JSON.object(ToolKit.str(a, "nodes")) as? [Any])
                          guard let ns = nodes else { return .err("nodes 必须是 JSON 数组") }
                          var edges: [Any]? = a["edges"] as? [Any]
                          if edges == nil, let es = a["edges"] as? String, !es.trimmed.isEmpty {
                              guard let parsed = JSON.object(es) as? [Any] else { return .err("edges 必须是 JSON 数组") }
                              edges = parsed
                          }
                          let (wf, problems) = WorkflowFactory.fromSpec(name: ToolKit.str(a, "name"), desc: ToolKit.str(a, "description"),
                                                                        nodes: ns, edges: edges)
                          guard let w = wf else { return .err(problems) }
                          var out = "已创建工作流「\(w.name)」（id: \(w.id)），\(w.nodes.count) 个节点、\(w.edges.count) 条连线。用户可在 编排 页查看和编辑。"
                          if !problems.isEmpty { out += "\n注意：" + problems }
                          return ToolResult(output: out)
                      }),
            AgentTool(spec: ToolSpec(name: "workflow_from_conversation", description: "把最近的一次对话转换成可重复运行的工作流（每条用户消息→大模型节点，每次工具调用→工具节点）。",
                                     parameters: ToolKit.obj(["title": ToolKit.s("工作流名称，可空")], [])),
                      risk: { _ in .write },
                      run: { a in
                          guard let conv = Store.shared.conversations().first else { return .err("还没有任何对话") }
                          var title = ToolKit.str(a, "title").trimmed
                          if title.isEmpty { title = conv.title + "（工作流）" }
                          let id = WorkflowFactory.fromConversation(convId: conv.id, title: title)
                          let n = WFStore.get(id)?.nodes.count ?? 0
                          return ToolResult(output: "已根据对话「\(conv.title)」生成工作流「\(title)」（id: \(id)，\(n) 个节点），可在 编排 页打开运行。")
                      }),
        ]
    }
}
