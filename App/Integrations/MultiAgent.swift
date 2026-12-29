import Foundation

/// Sub-agent tools: delegate, run in parallel, hand off.
enum MultiAgent {
    @MainActor
    static func find(_ key: String) -> AgentProfile? {
        let k = key.trimmed
        guard !k.isEmpty else { return nil }
        let all = Store.shared.agents()
        return all.first { $0.id == k } ?? all.first { $0.name == k }
            ?? all.first { $0.name.lowercased() == k.lowercased() }
            ?? all.first { $0.name.contains(k) || k.contains($0.name) }
    }

    /// Per-agent model: Store setting "agent_provider_<id>", else the active provider.
    @MainActor
    static func provider(for agent: AgentProfile) -> ProviderConfig? {
        let state = AppState.shared
        if let pid = Store.shared.setting("agent_provider_" + agent.id), !pid.isEmpty,
           let p = state.providers.first(where: { $0.id == pid }) {
            return p
        }
        return state.activeProvider
    }

    /// Runs one agent headless. Returns (final text, step count, ok).
    @MainActor
    static func runSub(agentKey: String, task: String, depth: Int) async -> (String, Int, Bool) {
        guard let agent = find(agentKey) else {
            let names = Store.shared.agents().map { $0.name }.joined(separator: "、")
            return ("找不到智能体“\(agentKey)”。可用的有：\(names)", 0, false)
        }
        guard let prov = MultiAgent.provider(for: agent) else { return ("还没有配置模型", 0, false) }
        let t = task.trimmed
        if t.isEmpty { return ("任务内容是空的", 0, false) }
        let convId = "sub-" + String(UUID().uuidString.prefix(8))
        let engine = AgentEngine(convId: convId, depth: depth + 1)
        var hooks = EngineHooks()
        hooks.approve = { _, _, r in r != .dangerous }
        let prompt = "【上级智能体派给你的任务】\n" + t + "\n\n完成后直接给出最终结果（简洁、可直接使用）。"
        let msgs = await engine.run(history: [ChatMessage(role: .user, text: prompt)], provider: prov, agent: agent,
                                    mode: .auto, hooks: hooks)
        let steps = msgs.filter { $0.role == .assistant }.count
        let final = msgs.last(where: { $0.role == .assistant && !$0.text.isEmpty && !$0.isError })?.text
            ?? msgs.last(where: { $0.role == .assistant && !$0.text.isEmpty })?.text
            ?? "（没有输出）"
        let failed = msgs.last?.isError == true && msgs.last(where: { $0.role == .assistant && !$0.isError && !$0.text.isEmpty }) == nil
        return ("【\(agent.name)】（\(steps) 步）\n" + final.truncated(12000), steps, !failed)
    }

    @MainActor
    static func tools(depth: Int) -> [AgentTool] {
        let names = Store.shared.agents().map { "\($0.name)（id: \($0.id)）" }.joined(separator: "、")
        let s = ToolKit.s
        return [
            AgentTool(spec: ToolSpec(name: "delegate_to_agent",
                                     description: "把一个子任务派给另一个智能体去独立完成（它有自己的提示词和工具，自动执行，危险操作会被拒绝），返回它的最终结果。可用智能体：\(names)",
                                     parameters: ToolKit.obj(["agent": s("智能体名称或 id"), "task": s("完整、独立的任务描述（对方看不到当前对话）")], ["agent", "task"])),
                      risk: { _ in .safe },
                      run: { a in
                          let r = await MultiAgent.runSub(agentKey: ToolKit.str(a, "agent"), task: ToolKit.str(a, "task"), depth: depth)
                          return ToolResult(output: r.0, isError: !r.2)
                      }),
            AgentTool(spec: ToolSpec(name: "parallel_agents",
                                     description: "同时把多个子任务派给智能体（最多 3 个同时跑，总共最多 8 个），全部完成后合并返回结果。可用智能体：\(names)",
                                     parameters: ToolKit.obj(["tasks": ["type": "array", "description": "任务列表",
                                                                        "items": ToolKit.obj(["agent": s("智能体名称或 id"), "task": s("任务描述")], ["agent", "task"])]],
                                                             ["tasks"])),
                      risk: { _ in .safe },
                      run: { a in await MultiAgent.parallel(a, depth: depth) }),
            AgentTool(spec: ToolSpec(name: "handoff_to_agent",
                                     description: "把后续对话交给另一个智能体（切换“当前智能体”，用户下一条消息起由它回答）。可用智能体：\(names)",
                                     parameters: ToolKit.obj(["agent": s("智能体名称或 id"), "note": s("交接说明，可空")], ["agent"])),
                      risk: { _ in .safe },
                      run: { a in
                          guard let ag = MultiAgent.find(ToolKit.str(a, "agent")) else { return .err("找不到这个智能体") }
                          Store.shared.setSetting("current_agent", ag.id)
                          let note = ToolKit.str(a, "note").trimmed
                          return ToolResult(output: "已交接：当前智能体切换为“\(ag.name)”，用户的下一条消息起由它接手。" + (note.isEmpty ? "" : "交接说明：" + note))
                      }),
        ]
    }

    @MainActor
    static func parallel(_ a: [String: Any], depth: Int) async -> ToolResult {
        var items: [(String, String)] = []
        for raw in (a["tasks"] as? [Any]) ?? [] {
            if let d = raw as? [String: Any] {
                items.append((ToolKit.str(d, "agent"), ToolKit.str(d, "task")))
            }
        }
        if items.isEmpty { return .err("tasks 为空，需要 [{agent, task}, …]") }
        if items.count > 8 { items = Array(items.prefix(8)) }
        var results = [String](repeating: "", count: items.count)
        var okCount = 0
        await withTaskGroup(of: (Int, String, Bool).self) { group in
            var next = 0
            while next < min(3, items.count) {
                let idx = next
                let agentKey = items[idx].0
                let taskText = items[idx].1
                next += 1
                group.addTask { @MainActor in
                    let r = await MultiAgent.runSub(agentKey: agentKey, task: taskText, depth: depth)
                    return (idx, r.0, r.2)
                }
            }
            while let r = await group.next() {
                results[r.0] = r.1
                if r.2 { okCount += 1 }
                if next < items.count {
                    let idx = next
                    let agentKey = items[idx].0
                    let taskText = items[idx].1
                    next += 1
                    group.addTask { @MainActor in
                        let r2 = await MultiAgent.runSub(agentKey: agentKey, task: taskText, depth: depth)
                        return (idx, r2.0, r2.2)
                    }
                }
            }
        }
        var out = "并行任务完成：\(okCount)/\(items.count) 个成功\n"
        for (i, r) in results.enumerated() {
            out += "\n―― 任务 \(i + 1)：\(items[i].1.prefix(40)) ――\n" + r + "\n"
        }
        return ToolResult(output: out, isError: okCount == 0)
    }
}
