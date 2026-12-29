import SwiftUI

struct PluginsView: View {
    @ObservedObject private var hub = PluginHub.shared
    @State private var showImport = false
    @State private var showQuick = false
    @State private var detail: APIPlugin? = nil

    init() {}

    var body: some View {
        List {
            Section {
                Button { showImport = true } label: { Label("导入 OpenAPI 规范（JSON）", systemImage: "square.and.arrow.down") }
                Button { showQuick = true } label: { Label("快捷 HTTP 插件", systemImage: "bolt.horizontal") }
            } footer: {
                Text("插件把任意 HTTP API 变成智能体的工具，工具名为 api__插件__接口。GET 接口直接调用，其他方法按审批模式确认。")
            }
            Section("已安装") {
                if hub.plugins.isEmpty {
                    Text("还没有插件").foregroundStyle(.secondary)
                }
                ForEach(hub.plugins) { p in
                    Button { detail = p } label: {
                        HStack {
                            Image(systemName: "puzzlepiece.extension")
                                .foregroundStyle(p.enabled ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(p.name).foregroundStyle(.primary)
                                Text("\(hub.operations(p).count) 个接口 · \(p.enabled ? "已启用" : "已停用")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
                .onDelete { idx in
                    let list = hub.plugins
                    for i in idx where i < list.count { hub.delete(list[i]) }
                }
            }
        }
        .navigationTitle("插件")
        .sheet(isPresented: $showImport) { PluginImportSheet(quick: false) }
        .sheet(isPresented: $showQuick) { PluginImportSheet(quick: true) }
        .sheet(item: $detail) { p in PluginDetailSheet(plugin: p) }
    }
}

// MARK: - Import (OpenAPI or quick form)

struct PluginImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    private let quick: Bool
    @State private var name = ""
    @State private var specText = ""
    @State private var specURL = ""
    @State private var method = "GET"
    @State private var urlTemplate = ""
    @State private var desc = ""
    @State private var authType = "none"
    @State private var authHeader = "X-API-Key"
    @State private var secret = ""
    @State private var status = ""
    @State private var busy = false

    init(quick: Bool) { self.quick = quick }

    var body: some View {
        NavigationStack {
            Form {
                Section("名称") {
                    TextField(quick ? "插件名称（如 weather）" : "插件名称（留空用规范里的标题）", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if quick {
                    Section {
                        Picker("方法", selection: $method) {
                            ForEach(["GET", "POST", "PUT", "PATCH", "DELETE"], id: \.self) { Text($0).tag($0) }
                        }
                        TextField("https://api.example.com/v1/items/{id}?q={q}", text: $urlTemplate, axis: .vertical)
                            .keyboardType(.URL)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                        TextField("说明（告诉智能体这个接口做什么）", text: $desc, axis: .vertical)
                    } header: {
                        Text("接口")
                    } footer: {
                        Text("用 {参数名} 标出参数，路径里和 ? 后面的都可以。POST/PUT/PATCH 会多一个 JSON 请求体参数 body。")
                    }
                } else {
                    Section {
                        HStack {
                            TextField("规范地址 https://…/openapi.json", text: $specURL)
                                .keyboardType(.URL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            Button("获取") { Task { await fetch() } }
                                .disabled(busy || specURL.trimmed.isEmpty)
                        }
                        TextEditor(text: $specText)
                            .font(.caption.monospaced())
                            .frame(minHeight: 160)
                            .overlay(alignment: .topLeading) {
                                if specText.isEmpty {
                                    Text("或者把 OpenAPI 3.x JSON 粘贴到这里").font(.caption).foregroundStyle(.tertiary)
                                        .padding(.top, 8).padding(.leading, 5).allowsHitTesting(false)
                                }
                            }
                    } header: {
                        Text("OpenAPI 规范")
                    } footer: {
                        Text("只支持 JSON 格式的 OpenAPI 3.x；YAML 请先转换成 JSON。")
                    }
                }
                Section {
                    Picker("认证方式", selection: $authType) {
                        Text("无").tag("none")
                        Text("Bearer 令牌").tag("bearer")
                        Text("自定义请求头").tag("header")
                        Text("查询参数").tag("query")
                    }
                    if authType == "header" || authType == "query" {
                        TextField(authType == "header" ? "请求头名称（如 X-API-Key）" : "参数名（如 key）", text: $authHeader)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if authType != "none" {
                        SecureField("密钥", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                } header: {
                    Text("认证")
                } footer: {
                    Text("密钥只存在本机钥匙串，不会进入数据库或分享包。")
                }
                if !status.isEmpty {
                    Section { Text(status).font(.footnote).foregroundStyle(.secondary) }
                }
            }
            .navigationTitle(quick ? "快捷 HTTP 插件" : "导入 OpenAPI")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") { save() }
                        .disabled(busy || (quick ? urlTemplate.trimmed.isEmpty : specText.trimmed.isEmpty))
                }
            }
        }
    }

    private func fetch() async {
        busy = true
        status = "正在下载…"
        let (text, msg) = await PluginHub.shared.fetchSpec(specURL)
        busy = false
        status = msg
        if let t = text {
            specText = t
            if OpenAPIParser.looksLikeYAML(t) { status = "下载成功，但这是 YAML 格式，暂不支持。请找 JSON 版本。" }
        }
    }

    private func save() {
        let hub = PluginHub.shared
        let result: (APIPlugin?, String)
        if quick {
            if name.trimmed.isEmpty { status = "请填写插件名称"; return }
            result = hub.makeQuickPlugin(name: name, method: method, urlTemplate: urlTemplate, description: desc)
        } else {
            result = hub.makePlugin(specText: specText, name: name, sourceURL: URL(string: specURL.trimmed))
        }
        guard var p = result.0 else { status = "❌ " + result.1; return }
        p.authType = authType
        p.authHeader = authHeader.trimmed
        if authType != "none" && secret.trimmed.isEmpty { status = "请填写密钥，或把认证方式改成“无”"; return }
        hub.save(p, secret: secret)
        dismiss()
    }
}

// MARK: - Detail / test call

struct PluginDetailSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var hub = PluginHub.shared
    @State private var plugin: APIPlugin
    @State private var secret = ""
    @State private var selectedOp = ""
    @State private var argsText = "{}"
    @State private var output = ""
    @State private var busy = false
    @State private var confirmDelete = false

    init(plugin: APIPlugin) { _plugin = State(initialValue: plugin) }

    private var ops: [APIOperation] { hub.operations(plugin) }

    var body: some View {
        NavigationStack {
            Form {
                Section("设置") {
                    Toggle("启用（给智能体使用）", isOn: Binding(get: { plugin.enabled }, set: { v in
                        plugin.enabled = v
                        hub.setEnabled(plugin, v)
                    }))
                    TextField("基础地址", text: $plugin.baseURL)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("认证方式", selection: $plugin.authType) {
                        Text("无").tag("none")
                        Text("Bearer 令牌").tag("bearer")
                        Text("自定义请求头").tag("header")
                        Text("查询参数").tag("query")
                    }
                    if plugin.authType == "header" || plugin.authType == "query" {
                        TextField("名称", text: $plugin.authHeader)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    if plugin.authType != "none" {
                        SecureField(plugin.secretRef.isEmpty ? "密钥" : "已保存密钥（\(Vault.masked(plugin.secretRef))），留空不改", text: $secret)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    }
                    Button("保存设置") {
                        hub.save(plugin, secret: secret)
                        secret = ""
                        if let p = hub.plugin(plugin.id) { plugin = p }
                        output = "已保存"
                    }
                    if !plugin.secretRef.isEmpty {
                        Button("清除已保存的密钥", role: .destructive) {
                            hub.clearSecret(plugin)
                            if let p = hub.plugin(plugin.id) { plugin = p }
                        }
                    }
                }
                Section("测试调用") {
                    if ops.isEmpty {
                        Text("没有解析到接口").foregroundStyle(.secondary)
                    } else {
                        Picker("接口", selection: $selectedOp) {
                            ForEach(ops) { op in Text("\(op.method) \(op.opId)").tag(op.opId) }
                        }
                        .onChange(of: selectedOp) { _, newValue in
                            if let op = ops.first(where: { $0.opId == newValue }) { argsText = op.exampleArgs }
                        }
                        if let op = ops.first(where: { $0.opId == selectedOp }) {
                            Text("\(op.method) \(op.path)" + (op.summary.isEmpty ? "" : "\n" + op.summary))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                        TextEditor(text: $argsText)
                            .font(.caption.monospaced())
                            .frame(minHeight: 110)
                        Button {
                            Task { await runTest() }
                        } label: {
                            HStack {
                                Text(busy ? "调用中…" : "调用")
                                if busy { Spacer(); ProgressView() }
                            }
                        }
                        .disabled(busy || selectedOp.isEmpty)
                    }
                    if !output.isEmpty {
                        Text(output).font(.caption.monospaced()).textSelection(.enabled)
                    }
                }
                Section("接口列表（\(ops.count)）") {
                    ForEach(ops) { op in
                        VStack(alignment: .leading, spacing: 2) {
                            Text("\(op.method) \(op.path)").font(.caption.monospaced())
                            Text(op.opId + (op.summary.isEmpty ? "" : " · " + op.summary))
                                .font(.caption2).foregroundStyle(.secondary).lineLimit(2)
                        }
                    }
                }
                Section {
                    Button("删除插件", role: .destructive) { confirmDelete = true }
                }
            }
            .navigationTitle(plugin.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .confirmationDialog("确定删除这个插件？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    hub.delete(plugin)
                    dismiss()
                }
            }
            .onAppear {
                if selectedOp.isEmpty, let first = ops.first {
                    selectedOp = first.opId
                    argsText = first.exampleArgs
                }
            }
        }
    }

    private func runTest() async {
        guard let op = ops.first(where: { $0.opId == selectedOp }) else { return }
        guard let args = JSON.object(argsText) as? [String: Any] else { output = "参数不是有效的 JSON 对象"; return }
        busy = true
        output = ""
        let r = await hub.execute(plugin, op, args)
        busy = false
        output = (r.isError ? "❌ " : "✅ ") + r.output
    }
}
