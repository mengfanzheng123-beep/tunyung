import SwiftUI

struct MCPView: View {
    @ObservedObject private var hub = MCPHub.shared
    @State private var editing: MCPServer? = nil
    @State private var isNew = false

    init() {}

    var body: some View {
        List {
            Section {
                Button {
                    isNew = true
                    editing = MCPServer(name: "", url: "", transport: "http")
                } label: {
                    Label("添加 MCP 服务器", systemImage: "plus.circle.fill")
                }
            } footer: {
                Text("MCP 服务器给智能体提供外部工具（如 GitHub、数据库、搜索）。支持 Streamable HTTP 和旧版 SSE。工具名会显示为 mcp__服务器__工具。")
            }
            Section("服务器") {
                if hub.servers.isEmpty {
                    Text("还没有添加服务器").foregroundStyle(.secondary)
                }
                ForEach(hub.servers) { s in
                    Button {
                        isNew = false
                        editing = s
                    } label: {
                        HStack {
                            Image(systemName: "server.rack")
                                .foregroundStyle(s.enabled ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(s.name.isEmpty ? "未命名" : s.name).foregroundStyle(.primary)
                                Text("\(s.transport == "sse" ? "SSE" : "HTTP") · \(s.tools.count) 个工具 · \(s.enabled ? "已启用" : "已停用")")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "chevron.right").font(.caption).foregroundStyle(.tertiary)
                        }
                    }
                }
                .onDelete { idx in
                    let list = hub.servers
                    for i in idx where i < list.count { hub.delete(list[i]) }
                }
            }
        }
        .navigationTitle("MCP 服务器")
        .sheet(item: $editing) { s in
            MCPServerSheet(server: s, isNew: isNew)
        }
    }
}

struct MCPServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var hub = MCPHub.shared
    @State private var server: MCPServer
    @State private var token = ""
    @State private var status = ""
    @State private var busy = false
    @State private var confirmDelete = false
    private let isNew: Bool

    init(server: MCPServer, isNew: Bool) {
        _server = State(initialValue: server)
        self.isNew = isNew
    }

    private var current: MCPServer { hub.server(server.id) ?? server }

    var body: some View {
        NavigationStack {
            Form {
                Section("基本信息") {
                    TextField("名称（如 github）", text: $server.name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("地址 https://…", text: $server.url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("传输方式", selection: $server.transport) {
                        Text("Streamable HTTP").tag("http")
                        Text("旧版 SSE").tag("sse")
                    }
                    Toggle("启用（给智能体使用）", isOn: $server.enabled)
                }
                Section {
                    SecureField(current.tokenRef.isEmpty ? "Bearer 令牌（可选）" : "已保存令牌，留空不修改", text: $token)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    if !current.tokenRef.isEmpty {
                        Button("清除已保存的令牌", role: .destructive) {
                            hub.clearToken(current)
                            server.tokenRef = ""
                            status = "已清除令牌"
                        }
                    }
                } header: {
                    Text("认证")
                } footer: {
                    Text("令牌只保存在本机钥匙串里，不会进入数据库或分享包。")
                }
                Section {
                    Button {
                        Task { await saveAndTest() }
                    } label: {
                        HStack {
                            Text(busy ? "正在连接…" : "保存并连接测试 / 刷新工具")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || server.url.trimmed.isEmpty)
                    if !status.isEmpty {
                        Text(status).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                    }
                }
                Section("工具（\(current.tools.count)）") {
                    if current.tools.isEmpty {
                        Text("还没有工具。点上面的按钮连接并获取。").foregroundStyle(.secondary)
                    }
                    ForEach(current.tools, id: \.name) { t in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(t.name).font(.subheadline.monospaced())
                            if !t.description.isEmpty {
                                Text(t.description).font(.caption).foregroundStyle(.secondary).lineLimit(3)
                            }
                        }
                    }
                }
                if !isNew || hub.server(server.id) != nil {
                    Section {
                        Button("删除这个服务器", role: .destructive) { confirmDelete = true }
                    }
                }
            }
            .navigationTitle(isNew ? "添加 MCP" : (server.name.isEmpty ? "MCP" : server.name))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        persist()
                        dismiss()
                    }
                    .disabled(server.url.trimmed.isEmpty)
                }
            }
            .confirmationDialog("确定删除？", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    hub.delete(current)
                    dismiss()
                }
            }
        }
    }

    private func persist() {
        var s = server
        s.name = s.name.trimmed.isEmpty ? (URL(string: s.url.trimmed)?.host ?? "mcp") : s.name.trimmed
        s.url = s.url.trimmed
        if let existing = hub.server(s.id) {
            s.tools = existing.tools
            s.tokenRef = existing.tokenRef
        }
        hub.save(s, token: token)
        token = ""
        if let saved = hub.server(s.id) { server = saved }
    }

    private func saveAndTest() async {
        persist()
        busy = true
        status = "正在连接 \(server.url) …"
        let err = await hub.refreshTools(server.id)
        busy = false
        if let e = err {
            status = "❌ " + e
        } else {
            let n = hub.server(server.id)?.tools.count ?? 0
            status = "✅ 连接成功，获取到 \(n) 个工具"
            if let saved = hub.server(server.id) { server = saved }
        }
    }
}
