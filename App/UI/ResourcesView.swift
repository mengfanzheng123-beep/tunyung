import SwiftUI
import UIKit

/// 资源 tab root.
struct ResourcesView: View {
    @EnvironmentObject var state: AppState

    var body: some View {
        NavigationStack {
            List {
                Section {
                    NavigationLink {
                        ProviderListView()
                    } label: {
                        ResourceRow(icon: "key.fill", color: .orange, title: "模型与密钥",
                                    subtitle: state.activeProvider.map { "当前：\($0.name) · \($0.model)" } ?? "还没有配置")
                    }
                    NavigationLink {
                        AgentsView()
                    } label: {
                        ResourceRow(icon: "person.2.fill", color: .blue, title: "智能体", subtitle: "人设、工具、步数和预算")
                    }
                } header: {
                    Text("大脑")
                }

                Section {
                    NavigationLink {
                        KnowledgeView()
                    } label: {
                        ResourceRow(icon: "books.vertical.fill", color: .brown, title: "知识库", subtitle: "导入文档，让智能体检索")
                    }
                    NavigationLink {
                        MemoryView()
                    } label: {
                        ResourceRow(icon: "brain.head.profile", color: .pink, title: "长期记忆", subtitle: "它记住的关于你的事")
                    }
                } header: {
                    Text("知识")
                }

                Section {
                    NavigationLink {
                        MCPView()
                    } label: {
                        ResourceRow(icon: "puzzlepiece.extension.fill", color: .purple, title: "MCP 服务", subtitle: "连接远程 MCP 工具")
                    }
                    NavigationLink {
                        PluginsView()
                    } label: {
                        ResourceRow(icon: "curlybraces", color: .indigo, title: "API 插件", subtitle: "导入 OpenAPI，变成工具")
                    }
                    NavigationLink {
                        SharePackageView()
                    } label: {
                        ResourceRow(icon: "shippingbox.fill", color: .teal, title: "分享包", subtitle: "导出/导入智能体配置（不含密钥）")
                    }
                } header: {
                    Text("扩展")
                }

                Section {
                    NavigationLink {
                        EvalBenchView()
                    } label: {
                        ResourceRow(icon: "square.split.2x1.fill", color: .mint, title: "评测台", subtitle: "多个模型同题对比")
                    }
                    NavigationLink {
                        LANServerView()
                    } label: {
                        ResourceRow(icon: "network", color: .green, title: "局域网 API", subtitle: "把手机变成 OpenAI 兼容接口")
                    }
                    NavigationLink {
                        OnDeviceStatusView()
                    } label: {
                        ResourceRow(icon: "iphone", color: .gray, title: "端侧模型", subtitle: "苹果离线模型状态")
                    }
                    NavigationLink {
                        TraceView()
                    } label: {
                        ResourceRow(icon: "waveform.path.ecg", color: .red, title: "运行轨迹", subtitle: "每一步模型调用和工具执行")
                    }
                } header: {
                    Text("工具台")
                }

                Section {
                    NavigationLink {
                        AppSettingsView()
                    } label: {
                        ResourceRow(icon: "gearshape.fill", color: .secondary, title: "设置", subtitle: "外观、默认审批模式、关于")
                    }
                }
            }
            .navigationTitle("资源")
        }
    }
}

struct ResourceRow: View {
    let icon: String
    let color: Color
    let title: String
    let subtitle: String

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(Color.white)
                .frame(width: 30, height: 30)
                .background(color)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                Text(subtitle)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Providers

struct ProviderListView: View {
    @EnvironmentObject var state: AppState
    @State var showAdd = false

    var body: some View {
        List {
            if state.providers.isEmpty {
                Text("还没有模型。点右上角 + 粘贴一个 API Key。")
                    .foregroundStyle(.secondary)
            }
            ForEach(state.providers) { p in
                NavigationLink {
                    ProviderEditView(provider: p)
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(p.name)
                            Text("\(p.model) · \(p.kind.label)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                            Text(p.keyRef.isEmpty ? "无需密钥" : "密钥：" + Vault.masked(p.keyRef))
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        if p.id == state.activeProvider?.id {
                            Text("当前")
                                .font(.caption.weight(.semibold))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .foregroundStyle(Color.accentColor)
                                .background(Color.accentColor.opacity(0.15))
                                .clipShape(Capsule())
                        }
                    }
                }
                .swipeActions(edge: .trailing) {
                    Button(role: .destructive) {
                        state.delete(p)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                    Button {
                        state.setActive(p.id)
                    } label: {
                        Label("设为当前", systemImage: "checkmark.circle")
                    }
                    .tint(.green)
                }
            }
            Section {
                Text("API Key 只保存在本机钥匙串（仅此设备），不会写进数据库、日志或分享包。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .navigationTitle("模型与密钥")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAdd = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加模型")
            }
        }
        .sheet(isPresented: $showAdd) {
            OnboardingView()
                .environmentObject(state)
        }
    }
}

struct ProviderEditView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss
    @State var p: ProviderConfig
    @State var newKey: String = ""
    @State var fetching = false
    @State var msg: String = ""
    @State var msgOK = true
    @State var confirmDelete = false

    init(provider: ProviderConfig) {
        _p = State(initialValue: provider)
    }

    var body: some View {
        Form {
            Section {
                TextField("名称", text: $p.name)
                if p.kind != .apple {
                    TextField("Base URL", text: $p.baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                }
                LabeledContent("协议", value: p.kind.label)
                LabeledContent("预设", value: Presets.byId(p.preset)?.name ?? p.preset)
            } header: {
                Text("基本")
            }

            Section {
                if !p.models.isEmpty {
                    Picker("模型", selection: $p.model) {
                        ForEach(modelChoices, id: \.self) { m in
                            Text(m).tag(m)
                        }
                    }
                    .pickerStyle(.navigationLink)
                }
                TextField("模型名（可手动填写）", text: $p.model)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                Button {
                    refetch()
                } label: {
                    HStack {
                        Label("重新获取模型列表", systemImage: "arrow.clockwise")
                        Spacer()
                        if fetching { ProgressView() }
                    }
                }
                .disabled(fetching)
                if !msg.isEmpty {
                    Text(msg)
                        .font(.footnote)
                        .foregroundStyle(msgOK ? Color.green : Color.red)
                }
            } header: {
                Text("模型（共 \(p.models.count) 个）")
            }

            if p.kind != .apple {
                Section {
                    LabeledContent("当前密钥", value: p.keyRef.isEmpty ? "未设置" : Vault.masked(p.keyRef))
                    SecureField("粘贴新密钥以替换", text: $newKey)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("保存新密钥") {
                        state.save(p, key: newKey)
                        newKey = ""
                        refreshFromState()
                        msg = "新密钥已存入钥匙串"
                        msgOK = true
                    }
                    .disabled(newKey.trimmed.isEmpty)
                } header: {
                    Text("密钥（只存在本机钥匙串）")
                }
            }

            Section {
                Button("保存修改") {
                    state.save(p, key: nil)
                    refreshFromState()
                    msg = "已保存"
                    msgOK = true
                }
                Button(activeButtonTitle) {
                    state.save(p, key: nil)
                    state.setActive(p.id)
                }
                .disabled(p.id == state.activeProvider?.id)
                Button("删除这个模型", role: .destructive) {
                    confirmDelete = true
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle(p.name)
        .navigationBarTitleDisplayMode(.inline)
        .confirmationDialog("删除「\(p.name)」？", isPresented: $confirmDelete, titleVisibility: .visible) {
            Button("删除（连同钥匙串里的密钥）", role: .destructive) {
                state.delete(p)
                dismiss()
            }
            Button("取消", role: .cancel) {}
        }
    }

    var activeButtonTitle: String {
        if p.id == state.activeProvider?.id { return "已是当前模型" }
        return "设为当前模型"
    }

    var modelChoices: [String] {
        var l = p.models
        if !p.model.isEmpty && !l.contains(p.model) { l.insert(p.model, at: 0) }
        return l
    }

    func refreshFromState() {
        if let np = state.providers.first(where: { $0.id == p.id }) {
            p.keyRef = np.keyRef
        }
    }

    func refetch() {
        fetching = true
        msg = ""
        let cfg = p
        let key = Vault.get(cfg.keyRef) ?? ""
        Task { @MainActor in
            do {
                let list = try await Gateway.fetchModels(cfg: cfg, key: key)
                if list.isEmpty {
                    msg = "接口没有返回模型"
                    msgOK = false
                } else {
                    p.models = list
                    if p.model.isEmpty { p.model = list[0] }
                    state.save(p, key: nil)
                    msg = "获取到 \(list.count) 个模型，已保存"
                    msgOK = true
                }
            } catch {
                msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                msgOK = false
            }
            fetching = false
        }
    }
}

// MARK: - Trace

struct TraceView: View {
    @State var spans: [TraceSpan] = []
    @State var confirmClear = false

    var body: some View {
        List {
            if spans.isEmpty {
                Text("还没有运行记录")
                    .foregroundStyle(.secondary)
            }
            ForEach(spans) { s in
                NavigationLink {
                    TraceDetailView(span: s)
                } label: {
                    TraceRow(span: s)
                }
            }
        }
        .navigationTitle("运行轨迹")
        .refreshable { reload() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空") { confirmClear = true }
                    .disabled(spans.isEmpty)
            }
        }
        .confirmationDialog("清空全部运行轨迹？", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("清空", role: .destructive) {
                Store.shared.clearSpans()
                reload()
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear { reload() }
    }

    func reload() {
        spans = Store.shared.spans()
    }
}

enum TYTrace {
    static func icon(_ kind: String) -> String {
        switch kind {
        case "llm": return "brain"
        case "tool": return "wrench.and.screwdriver"
        case "workflow": return "square.stack.3d.up"
        case "agent": return "person.2"
        default: return "circle.dashed"
        }
    }

    static func kindLabel(_ kind: String) -> String {
        switch kind {
        case "llm": return "模型"
        case "tool": return "工具"
        case "workflow": return "工作流"
        case "agent": return "智能体"
        default: return kind
        }
    }
}

struct TraceRow: View {
    let span: TraceSpan

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: TYTrace.icon(span.kind))
                .foregroundStyle(span.status == "error" ? Color.red : Color.accentColor)
                .frame(width: 22)
            VStack(alignment: .leading, spacing: 2) {
                Text(span.kind == "tool" ? ToolKit.label(span.name) : span.name)
                    .lineLimit(1)
                HStack(spacing: 8) {
                    Text("\(span.ms) ms")
                    if span.tokensIn + span.tokensOut > 0 {
                        Text("↑\(TYFormat.tokens(span.tokensIn)) ↓\(TYFormat.tokens(span.tokensOut))")
                    }
                    Text(TYFormat.time(span.created))
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer()
            Image(systemName: span.status == "error" ? "xmark.octagon.fill" : "checkmark.circle.fill")
                .foregroundStyle(span.status == "error" ? Color.red : Color.green)
        }
    }
}

struct TraceDetailView: View {
    let span: TraceSpan

    var body: some View {
        List {
            Section {
                LabeledContent("类型", value: TYTrace.kindLabel(span.kind))
                LabeledContent("名称", value: span.name)
                LabeledContent("状态", value: span.status == "error" ? "出错" : span.status)
                LabeledContent("耗时", value: "\(span.ms) ms")
                LabeledContent("Tokens", value: "输入 \(span.tokensIn) / 输出 \(span.tokensOut)")
                LabeledContent("时间", value: TYFormat.time(span.created))
            }
            Section {
                Text(Redactor.redact(span.input).isEmpty ? "（空）" : Redactor.redact(span.input))
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("输入（已脱敏）")
            }
            Section {
                Text(Redactor.redact(span.output).isEmpty ? "（空）" : Redactor.redact(span.output))
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
            } header: {
                Text("输出（已脱敏）")
            }
        }
        .navigationTitle("轨迹详情")
        .navigationBarTitleDisplayMode(.inline)
    }
}

// MARK: - Settings

struct AppSettingsView: View {
    @EnvironmentObject var state: AppState
    @State var stats: (convs: Int, msgs: Int, spans: Int, tokens: Int) = (0, 0, 0, 0)

    var version: String {
        let v = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0"
        let b = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(v)（\(b)）"
    }

    var body: some View {
        Form {
            Section {
                Picker("外观", selection: Binding(get: { state.appearance }, set: { state.setAppearance($0) })) {
                    Text("跟随系统").tag(0)
                    Text("浅色").tag(1)
                    Text("深色").tag(2)
                }
                .pickerStyle(.segmented)
            } header: {
                Text("外观")
            }

            Section {
                Picker("默认审批模式", selection: Binding(get: { state.mode }, set: { state.setMode($0) })) {
                    ForEach(ApprovalMode.allCases) { m in
                        Text(m.label).tag(m)
                    }
                }
                Text(state.mode.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("工具审批")
            }

            Section {
                LabeledContent("对话", value: "\(stats.convs)")
                LabeledContent("消息", value: "\(stats.msgs)")
                LabeledContent("运行步骤", value: "\(stats.spans)")
                LabeledContent("累计 Tokens", value: TYFormat.tokens(stats.tokens))
            } header: {
                Text("统计")
            }

            Section {
                LabeledContent("版本", value: version)
                LabeledContent("端侧模型", value: OnDevice.statusText)
                Text("密钥只存在本机钥匙串（仅此设备），不会进入数据库、日志、运行轨迹或分享包。所有对话和文件都保存在这台 iPhone 上。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } header: {
                Text("关于 Tunyung")
            }
        }
        .navigationTitle("设置")
        .onAppear { stats = Store.shared.stats() }
    }
}
