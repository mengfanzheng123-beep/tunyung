import SwiftUI

struct AgentsView: View {
    @ObservedObject private var state = AppState.shared
    @State private var agents: [AgentProfile] = []
    @State private var currentId = ""
    @State private var editing: AgentProfile? = nil
    @State private var isNew = false

    init() {}

    var body: some View {
        List {
            Section {
                Button {
                    isNew = true
                    editing = AgentProfile(id: "agent-" + String(UUID().uuidString.prefix(8)).lowercased(), name: "",
                                           systemPrompt: "")
                } label: {
                    Label("新建智能体", systemImage: "plus.circle.fill")
                }
            } footer: {
                Text("每个智能体有自己的提示词、工具和模型。对话里的智能体可以用 delegate_to_agent 把任务派给别的智能体。")
            }
            Section("智能体") {
                ForEach(agents) { a in
                    HStack {
                        Button {
                            isNew = false
                            editing = a
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(a.name.isEmpty ? "未命名" : a.name).foregroundStyle(.primary)
                                Text(subtitle(a)).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer()
                        if a.id == currentId {
                            Text("当前").font(.caption).padding(.horizontal, 8).padding(.vertical, 3)
                                .background(Capsule().fill(Color.accentColor.opacity(0.15)))
                                .foregroundStyle(Color.accentColor)
                        } else {
                            Button("设为当前") { setCurrent(a) }
                                .font(.caption)
                                .buttonStyle(.bordered)
                        }
                    }
                }
                .onDelete { idx in
                    let list = agents
                    for i in idx where i < list.count { delete(list[i]) }
                }
            }
        }
        .navigationTitle("智能体")
        .onAppear(perform: reload)
        .sheet(item: $editing, onDismiss: reload) { a in
            AgentEditorSheet(agent: a, isNew: isNew)
        }
    }

    private func subtitle(_ a: AgentProfile) -> String {
        let tools = a.enabledTools.map { "\($0.count) 个工具" } ?? "全部工具"
        var model = "跟随当前模型"
        if let pid = Store.shared.setting("agent_provider_" + a.id), !pid.isEmpty,
           let p = state.providers.first(where: { $0.id == pid }) {
            model = p.name
        }
        return "\(tools) · 最多 \(a.maxSteps) 步 · \(model)"
    }

    private func reload() {
        agents = Store.shared.agents()
        currentId = Agents.current().id
    }

    private func setCurrent(_ a: AgentProfile) {
        Store.shared.setSetting("current_agent", a.id)
        reload()
    }

    private func delete(_ a: AgentProfile) {
        if agents.count <= 1 { return }
        Store.shared.db.run("DELETE FROM agents WHERE id=?", [a.id])
        Store.shared.db.run("DELETE FROM settings WHERE k=?", ["agent_provider_" + a.id])
        if currentId == a.id, let other = Store.shared.agents().first {
            Store.shared.setSetting("current_agent", other.id)
        }
        reload()
    }
}

struct AgentEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var state = AppState.shared
    @State private var agent: AgentProfile
    @State private var providerId: String
    @State private var allTools: Bool
    @State private var selected: Set<String>
    @State private var toolNames: [String] = []
    @State private var filter = ""
    private let isNew: Bool

    init(agent: AgentProfile, isNew: Bool) {
        _agent = State(initialValue: agent)
        self.isNew = isNew
        _allTools = State(initialValue: agent.enabledTools == nil || (agent.enabledTools ?? []).isEmpty)
        _selected = State(initialValue: Set(agent.enabledTools ?? []))
        _providerId = State(initialValue: "")
    }

    private var shownTools: [String] {
        let f = filter.trimmed.lowercased()
        if f.isEmpty { return toolNames }
        return toolNames.filter { $0.lowercased().contains(f) || ToolKit.label($0).lowercased().contains(f) }
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField("如：翻译官", text: $agent.name)
                }
                Section {
                    TextEditor(text: $agent.systemPrompt)
                        .frame(minHeight: 180)
                        .overlay(alignment: .topLeading) {
                            if agent.systemPrompt.isEmpty {
                                Text("写下它的身份、做事方式和要求（留空用默认提示词）")
                                    .foregroundStyle(.tertiary).padding(.top, 8).padding(.leading, 5)
                                    .allowsHitTesting(false)
                            }
                        }
                } header: {
                    Text("系统提示词")
                }
                Section("限制") {
                    Stepper("最多 \(agent.maxSteps) 步", value: $agent.maxSteps, in: 1...200)
                    Stepper("Token 预算 \(agent.tokenBudget / 1000)k", value: $agent.tokenBudget, in: 20_000...4_000_000, step: 20_000)
                }
                Section {
                    Picker("模型", selection: $providerId) {
                        Text("跟随当前模型").tag("")
                        ForEach(state.providers) { p in
                            Text("\(p.name) · \(p.model)").tag(p.id)
                        }
                    }
                } header: {
                    Text("模型")
                } footer: {
                    Text("派活给这个智能体时使用这里选的模型。")
                }
                Section {
                    Toggle("使用全部工具", isOn: $allTools)
                    if !allTools {
                        TextField("筛选工具", text: $filter)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        HStack {
                            Button("全选") { selected = Set(toolNames) }.buttonStyle(.borderless)
                            Spacer()
                            Button("全不选") { selected = [] }.buttonStyle(.borderless)
                        }
                        ForEach(shownTools, id: \.self) { name in
                            Button {
                                if selected.contains(name) { selected.remove(name) } else { selected.insert(name) }
                            } label: {
                                HStack {
                                    Image(systemName: selected.contains(name) ? "checkmark.circle.fill" : "circle")
                                        .foregroundStyle(selected.contains(name) ? Color.accentColor : Color.secondary)
                                    VStack(alignment: .leading, spacing: 1) {
                                        Text(ToolKit.label(name)).foregroundStyle(.primary)
                                        if ToolKit.label(name) != name {
                                            Text(name).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                        }
                                    }
                                }
                            }
                        }
                    }
                } header: {
                    Text(allTools ? "工具" : "工具（已选 \(selected.count)）")
                } footer: {
                    Text("新加的 MCP/插件工具在“使用全部工具”时会自动可用。")
                }
            }
            .navigationTitle(isNew ? "新建智能体" : "编辑智能体")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(agent.name.trimmed.isEmpty || (!allTools && selected.isEmpty))
                }
            }
            .onAppear {
                if toolNames.isEmpty {
                    var probe = agent
                    probe.enabledTools = nil
                    toolNames = ToolRegistry.tools(agent: probe, depth: 0).map { $0.spec.name }
                    // keep previously selected tools that are currently unavailable (e.g. disabled MCP server)
                    for n in selected where !toolNames.contains(n) { toolNames.append(n) }
                }
                providerId = Store.shared.setting("agent_provider_" + agent.id) ?? ""
            }
        }
    }

    private func save() {
        var a = agent
        a.name = a.name.trimmed
        a.enabledTools = allTools ? nil : toolNames.filter { selected.contains($0) }
        Store.shared.saveAgent(a)
        Store.shared.setSetting("agent_provider_" + a.id, providerId)
        dismiss()
    }
}
