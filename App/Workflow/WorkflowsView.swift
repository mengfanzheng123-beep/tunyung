import SwiftUI

// MARK: - Tab root: workflow list

struct WorkflowsView: View {
    @State private var items: [Workflow] = []
    @State private var showTemplates = false
    @State private var showFromConv = false
    @State private var showRuns = false
    @State private var confirmDelete: Workflow? = nil
    @State private var showDeleteConfirm = false

    init() {}

    var body: some View {
        NavigationStack {
            List {
                if items.isEmpty {
                    Section {
                        VStack(alignment: .leading, spacing: 10) {
                            Label("还没有工作流", systemImage: "point.3.connected.trianglepath.dotted")
                                .font(.headline)
                            Text("工作流像 Coze 的编排画布：把大模型、智能体、工具、代码、条件、循环等节点连起来，一键重复运行。每次运行都有记录，可以“时光倒流”从任意一步重跑。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 6)
                        Button { createBlank() } label: { Label("新建空白工作流", systemImage: "plus.square") }
                        Button { showTemplates = true } label: { Label("从模板创建", systemImage: "square.grid.2x2") }
                        Button { showFromConv = true } label: { Label("把一次对话变成工作流", systemImage: "bubble.left.and.text.bubble.right") }
                    }
                } else {
                    Section {
                        ForEach(items) { wf in
                            NavigationLink(destination: WorkflowEditorView(workflow: wf)) {
                                WFRow(wf: wf)
                            }
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) {
                                    confirmDelete = wf
                                    showDeleteConfirm = true
                                } label: { Label("删除", systemImage: "trash") }
                                Button {
                                    _ = WFStore.fork(wf, name: wf.name + "（副本）")
                                    reload()
                                } label: { Label("复制", systemImage: "doc.on.doc") }
                                .tint(.blue)
                            }
                            .contextMenu {
                                Button {
                                    _ = WFStore.fork(wf, name: wf.name + "（副本）")
                                    reload()
                                } label: { Label("复制一份", systemImage: "doc.on.doc") }
                                Button(role: .destructive) {
                                    confirmDelete = wf
                                    showDeleteConfirm = true
                                } label: { Label("删除", systemImage: "trash") }
                            }
                        }
                    } header: {
                        Text("我的工作流（\(items.count)）")
                    }
                }
            }
            .navigationTitle("编排")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { showRuns = true } label: { Image(systemName: "clock.arrow.circlepath") }
                        .accessibilityLabel("运行记录")
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button { createBlank() } label: { Label("新建空白工作流", systemImage: "plus.square") }
                        Button { showTemplates = true } label: { Label("从模板创建", systemImage: "square.grid.2x2") }
                        Button { showFromConv = true } label: { Label("从对话生成", systemImage: "bubble.left.and.text.bubble.right") }
                    } label: {
                        Image(systemName: "plus")
                    }
                }
            }
            .onAppear { reload() }
            .sheet(isPresented: $showTemplates, onDismiss: { reload() }) {
                WFTemplateGallery()
            }
            .sheet(isPresented: $showFromConv, onDismiss: { reload() }) {
                WFFromConversationSheet()
            }
            .sheet(isPresented: $showRuns) {
                NavigationStack { WFRunHistoryView(workflowId: nil) }
            }
            .confirmationDialog("删除工作流", isPresented: $showDeleteConfirm, titleVisibility: .visible) {
                Button("删除「\(confirmDelete?.name ?? "")」及其运行记录", role: .destructive) {
                    if let w = confirmDelete { WFStore.delete(w.id) }
                    confirmDelete = nil
                    reload()
                }
                Button("取消", role: .cancel) { confirmDelete = nil }
            }
        }
    }

    private func reload() { items = WFStore.all() }

    private func createBlank() {
        let wf = Workflow.blank(name: "新工作流 \(items.count + 1)")
        WFStore.save(wf)
        reload()
    }
}

private struct WFRow: View {
    let wf: Workflow
    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: "point.3.connected.trianglepath.dotted")
                .font(.system(size: 18, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 38, height: 38)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 10))
            VStack(alignment: .leading, spacing: 3) {
                Text(wf.name).font(.body.weight(.semibold)).lineLimit(1)
                Text(wf.desc.isEmpty ? "\(wf.nodes.count) 个节点 · \(wf.edges.count) 条连线" : wf.desc)
                    .font(.caption)
                    .foregroundColor(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
    }
}

// MARK: - Templates gallery

struct WFTemplateGallery: View {
    @Environment(\.dismiss) private var dismiss
    @State private var templates: [Workflow] = WFTemplates.all()

    init() {}

    var body: some View {
        NavigationStack {
            List {
                Section {
                    ForEach(templates) { t in
                        VStack(alignment: .leading, spacing: 8) {
                            Text(t.name).font(.headline)
                            Text(t.desc).font(.footnote).foregroundColor(.secondary)
                            ScrollView(.horizontal, showsIndicators: false) {
                                HStack(spacing: 6) {
                                    ForEach(t.nodes) { n in
                                        Label(n.title, systemImage: n.type.symbol)
                                            .font(.caption2)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 4)
                                            .background(n.type.color.opacity(0.15))
                                            .clipShape(Capsule())
                                    }
                                }
                            }
                            Button {
                                var w = t
                                w.id = UUID().uuidString
                                WFStore.save(w)
                                dismiss()
                            } label: {
                                Label("使用这个模板", systemImage: "plus.circle.fill")
                            }
                            .buttonStyle(.borderedProminent)
                        }
                        .padding(.vertical, 6)
                    }
                } footer: {
                    Text("模板里的大模型/智能体节点会使用你当前选择的模型。")
                }
            }
            .navigationTitle("工作流模板")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }
}

// MARK: - From conversation

struct WFFromConversationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var convs: [Conversation] = []
    @State private var done: String? = nil

    init() {}

    var body: some View {
        NavigationStack {
            List {
                if convs.isEmpty {
                    Text("还没有对话。先去 对话 页聊一次，再回来生成工作流。")
                        .foregroundColor(.secondary)
                }
                ForEach(convs) { c in
                    Button {
                        let id = WorkflowFactory.fromConversation(convId: c.id, title: c.title + "（工作流）")
                        let n = WFStore.get(id)?.nodes.count ?? 0
                        done = "已生成「\(c.title)（工作流）」，共 \(n) 个节点。"
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(c.title).foregroundColor(.primary).lineLimit(1)
                            Text(WFFormat.date(c.updated)).font(.caption).foregroundColor(.secondary)
                        }
                    }
                }
            }
            .navigationTitle("选择一次对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .onAppear { convs = Store.shared.conversations() }
            .alert("完成", isPresented: Binding(get: { done != nil }, set: { if !$0 { done = nil } })) {
                Button("好") { done = nil; dismiss() }
            } message: {
                Text(done ?? "")
            }
        }
    }
}

enum WFFormat {
    static func date(_ d: Date) -> String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "M月d日 HH:mm:ss"
        return f.string(from: d)
    }
}

extension WFNodeType {
    var blurb: String {
        switch self {
        case .start: return "工作流入口，接收运行输入"
        case .end: return "按模板输出最终结果"
        case .llm: return "用当前模型生成文本"
        case .agent: return "把任务交给一个智能体（可用工具）"
        case .tool: return "调用任意智能体工具"
        case .codeJS: return "在本地 JS 沙箱里处理数据"
        case .python: return "在手机上运行 Python"
        case .http: return "发送 HTTP 请求调用 API"
        case .condition: return "JS 表达式为真走“是”，否则走“否”"
        case .branch: return "按表达式结果走不同分支"
        case .loop: return "对列表的每一项运行一遍循环体"
        case .setVar: return "设置一个变量供后面引用"
        case .template: return "用 {{变量}} 拼接文本"
        case .jsonExtract: return "按点路径从 JSON 里取值"
        case .textSplit: return "把文本切成 JSON 数组"
        case .merge: return "等所有上游完成后合并它们的输出"
        case .kbSearch: return "在知识库里检索相关片段"
        case .memoryWrite: return "写入长期记忆"
        case .memoryRead: return "检索长期记忆"
        case .fileWrite: return "写入工作区文件"
        case .fileRead: return "读取工作区文件"
        case .delay: return "等待几秒再继续"
        case .approval: return "暂停，等你点“继续”或“终止”"
        case .card: return "输出一张可交互的卡片"
        }
    }
}
