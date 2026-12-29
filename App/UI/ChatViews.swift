import SwiftUI
import UIKit

/// 对话 tab root: the chat cockpit.
struct ChatCockpitView: View {
    @EnvironmentObject var state: AppState
    @StateObject var session = ChatSession()
    @State var showList = false

    var body: some View {
        NavigationStack {
            ChatView(session: session)
                .navigationTitle(session.title)
                .navigationBarTitleDisplayMode(.inline)
                .toolbar {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            showList = true
                        } label: {
                            Image(systemName: "list.bullet")
                        }
                        .accessibilityLabel("对话列表")
                    }
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            session.newConversation()
                        } label: {
                            Image(systemName: "square.and.pencil")
                        }
                        .accessibilityLabel("新对话")
                    }
                }
        }
        .sheet(isPresented: $showList) {
            ConversationListSheet(currentId: session.convId) { id in
                session.open(id)
                showList = false
            }
            .environmentObject(state)
        }
        .onAppear { consumePending() }
        .onChange(of: state.pendingPrompt) { _, _ in consumePending() }
        .onChange(of: state.openConversationId) { _, _ in consumePending() }
        .onChange(of: state.conversationsVersion) { _, _ in session.refreshTitle() }
    }

    func consumePending() {
        if let id = state.openConversationId {
            state.openConversationId = nil
            if id != session.convId { session.open(id) }
        }
        if let p = state.pendingPrompt {
            state.pendingPrompt = nil
            session.open(nil)
            session.send(p)
        }
    }
}

// MARK: - Conversation list

struct ConversationListSheet: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss
    let currentId: String?
    let onOpen: (String?) -> Void

    @State var convs: [Conversation] = []
    @State var renaming: Conversation? = nil
    @State var workflowMsg: String? = nil
    @State var deleting: Conversation? = nil

    var body: some View {
        NavigationStack {
            List {
                Button {
                    onOpen(nil)
                } label: {
                    Label("新对话", systemImage: "plus.bubble")
                }
                if convs.isEmpty {
                    Text("还没有对话")
                        .foregroundStyle(.secondary)
                }
                ForEach(convs) { c in
                    Button {
                        onOpen(c.id)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 3) {
                                Text(c.title)
                                    .foregroundStyle(Color.primary)
                                    .lineLimit(1)
                                Text("\(c.model) · \(TYFormat.relative(c.updated))")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if c.id == currentId {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                            }
                        }
                    }
                    .contextMenu {
                        Button {
                            renaming = c
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        Button {
                            let wid = WorkflowFactory.fromConversation(convId: c.id, title: c.title)
                            workflowMsg = wid.isEmpty ? "没有生成工作流（对话里可能还没有内容）。" : "已把「\(c.title)」固化成工作流，可以在「编排」里运行和修改。"
                        } label: {
                            Label("固化成工作流", systemImage: "square.stack.3d.up")
                        }
                        Button(role: .destructive) {
                            deleting = c
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                    .swipeActions(edge: .trailing) {
                        Button(role: .destructive) {
                            deleting = c
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                        Button {
                            renaming = c
                        } label: {
                            Label("重命名", systemImage: "pencil")
                        }
                        .tint(.orange)
                    }
                }
            }
            .navigationTitle("对话")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("完成") { dismiss() }
                }
            }
            .sheet(item: $renaming) { c in
                RenameSheet(original: c.title) { newTitle in
                    ChatSession.renameConversation(c.id, to: newTitle)
                    reload()
                }
            }
            .alert("工作流", isPresented: Binding(get: { workflowMsg != nil }, set: { if !$0 { workflowMsg = nil } })) {
                Button("去编排") {
                    workflowMsg = nil
                    state.tab = 2
                    dismiss()
                }
                Button("好", role: .cancel) { workflowMsg = nil }
            } message: {
                Text(workflowMsg ?? "")
            }
            .confirmationDialog("删除这个对话？", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
                                titleVisibility: .visible) {
                Button("删除", role: .destructive) {
                    if let c = deleting {
                        Store.shared.deleteConversation(c.id)
                        state.conversationsVersion += 1
                        if c.id == currentId { onOpen(nil) }
                    }
                    deleting = nil
                    reload()
                }
                Button("取消", role: .cancel) { deleting = nil }
            } message: {
                Text("消息和运行轨迹会一起删除，无法恢复。")
            }
        }
        .onAppear { reload() }
    }

    func reload() {
        convs = Store.shared.conversations()
    }
}

struct RenameSheet: View {
    @Environment(\.dismiss) var dismiss
    let original: String
    let onSave: (String) -> Void
    @State var text: String = ""

    var body: some View {
        NavigationStack {
            Form {
                TextField("对话标题", text: $text)
            }
            .navigationTitle("重命名")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        onSave(text)
                        dismiss()
                    }
                    .disabled(text.trimmed.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
        .onAppear { if text.isEmpty { text = original } }
    }
}

// MARK: - Chat view

struct ChatView: View {
    @EnvironmentObject var state: AppState
    @ObservedObject var session: ChatSession
    @State var draft: String = ""
    @State var showCall = false

    var body: some View {
        VStack(spacing: 0) {
            ChatTopBar()
            Divider()
            messageList
            composer
        }
        .background(Color(uiColor: .systemBackground))
        .sheet(item: $session.pendingApproval) { req in
            ApprovalSheet(request: req) { ok in
                session.resolveApproval(ok)
            }
        }
        .fullScreenCover(isPresented: $showCall) {
            CallModeView(send: { text in
                await session.sendAndWait(text)
            })
        }
    }

    var resultsById: [String: ChatMessage] {
        var d: [String: ChatMessage] = [:]
        for m in session.messages where m.role == .tool {
            if let id = m.toolCallId { d[id] = m }
        }
        return d
    }

    var messageList: some View {
        let results = resultsById
        return ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if session.messages.isEmpty && !session.isRunning {
                        ChatEmptyState { p in session.send(p) }
                    }
                    ForEach(session.messages) { m in
                        MessageRow(message: m, results: results, running: session.isRunning) { text in
                            session.send(text)
                        }
                    }
                    if session.isRunning && (!session.streamingText.isEmpty || !session.streamingReasoning.isEmpty) {
                        StreamingBubble(text: session.streamingText, reasoning: session.streamingReasoning)
                    }
                    if !session.status.isEmpty {
                        HStack(spacing: 8) {
                            if session.isRunning { ProgressView().controlSize(.small) }
                            Text(session.status)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Color.clear.frame(height: 1).id("bottom")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 12)
            }
            .scrollDismissesKeyboard(.interactively)
            .onChange(of: session.messages.count) { _, _ in
                withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            .onChange(of: session.streamingText.count / 80) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onChange(of: session.convId) { _, _ in
                proxy.scrollTo("bottom", anchor: .bottom)
            }
            .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
        }
    }

    var composer: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(alignment: .bottom, spacing: 8) {
                VoiceInputButton(onText: { t in
                    if draft.isEmpty { draft = t } else { draft += " " + t }
                })
                TextField("给 Tunyung 发消息…", text: $draft, axis: .vertical)
                    .lineLimit(1...6)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 8)
                    .background(Color(uiColor: .secondarySystemBackground))
                    .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                Button {
                    showCall = true
                } label: {
                    Image(systemName: "phone.fill")
                        .font(.system(size: 17))
                        .frame(width: 34, height: 34)
                }
                .accessibilityLabel("通话")
                if session.isRunning {
                    Button {
                        session.stop()
                    } label: {
                        Image(systemName: "stop.circle.fill")
                            .font(.system(size: 30))
                            .foregroundStyle(Color.red)
                    }
                    .accessibilityLabel("停止")
                } else {
                    Button {
                        let t = draft
                        draft = ""
                        session.send(t)
                    } label: {
                        Image(systemName: "arrow.up.circle.fill")
                            .font(.system(size: 30))
                    }
                    .disabled(draft.trimmed.isEmpty)
                    .accessibilityLabel("发送")
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
        .background(.bar)
    }
}

struct ChatEmptyState: View {
    let onPick: (String) -> Void
    let prompts: [String] = [
        "帮我做一个番茄钟网页，并打开预览",
        "用 Python 算一下 2 的 100 次方",
        "看看工作区里有什么文件",
        "记住：我喜欢简短直接的回答",
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Image(systemName: "sparkles")
                .font(.largeTitle)
                .foregroundStyle(Color.accentColor)
            Text("想让我做点什么？")
                .font(.title3.weight(.semibold))
            Text("我能读写工作区文件、跑代码、联网查资料、做网页和离线小程序。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            ForEach(prompts, id: \.self) { p in
                Button {
                    onPick(p)
                } label: {
                    HStack {
                        Text(p).foregroundStyle(Color.primary).multilineTextAlignment(.leading)
                        Spacer()
                        Image(systemName: "arrow.up.right").foregroundStyle(.secondary)
                    }
                    .tyCard()
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.top, 24)
    }
}

// MARK: - Top capsule: model / agent / approval mode

struct ChatTopBar: View {
    @EnvironmentObject var state: AppState
    @State var agents: [AgentProfile] = []
    @State var currentAgentId: String = "default"

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                modelMenu
                agentMenu
                modeMenu
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
        .onAppear { reloadAgents() }
    }

    func reloadAgents() {
        agents = Store.shared.agents()
        currentAgentId = Agents.current().id
    }

    var modelMenu: some View {
        Menu {
            if state.providers.isEmpty {
                Button {
                    state.showOnboarding = true
                } label: {
                    Label("添加模型（粘贴 API Key）", systemImage: "key")
                }
            }
            ForEach(state.providers) { p in
                Menu(p.name) {
                    ForEach(modelChoices(p), id: \.self) { m in
                        Button {
                            choose(p, model: m)
                        } label: {
                            if p.id == state.activeProvider?.id && p.model == m {
                                Label(m, systemImage: "checkmark")
                            } else {
                                Text(m)
                            }
                        }
                    }
                }
            }
            if !state.providers.isEmpty {
                Divider()
                Button {
                    state.showOnboarding = true
                } label: {
                    Label("添加其他模型…", systemImage: "plus")
                }
            }
        } label: {
            TopCapsuleLabel(icon: "cpu", text: state.activeProvider.map { "\($0.name) · \($0.model)" } ?? "未配置模型")
        }
    }

    func modelChoices(_ p: ProviderConfig) -> [String] {
        var list = p.models
        if !p.model.isEmpty && !list.contains(p.model) { list.insert(p.model, at: 0) }
        if list.isEmpty { list = [p.model.isEmpty ? "（未设置模型）" : p.model] }
        return list
    }

    func choose(_ p: ProviderConfig, model: String) {
        var np = p
        np.model = model
        state.save(np, key: nil)
        state.setActive(np.id)
    }

    var agentMenu: some View {
        Menu {
            ForEach(agents) { a in
                Button {
                    Store.shared.setSetting("current_agent", a.id)
                    currentAgentId = a.id
                } label: {
                    if a.id == currentAgentId {
                        Label(a.name, systemImage: "checkmark")
                    } else {
                        Text(a.name)
                    }
                }
            }
            Divider()
            Button {
                reloadAgents()
            } label: {
                Label("刷新列表", systemImage: "arrow.clockwise")
            }
        } label: {
            TopCapsuleLabel(icon: "person.crop.circle", text: agents.first(where: { $0.id == currentAgentId })?.name ?? "智能体")
        }
    }

    var modeMenu: some View {
        Menu {
            ForEach(ApprovalMode.allCases) { m in
                Button {
                    state.setMode(m)
                } label: {
                    if m == state.mode {
                        Label("\(m.label)：\(m.detail)", systemImage: "checkmark")
                    } else {
                        Text("\(m.label)：\(m.detail)")
                    }
                }
            }
        } label: {
            TopCapsuleLabel(icon: state.mode == .auto ? "bolt.fill" : "hand.raised", text: state.mode.label)
        }
    }
}

struct TopCapsuleLabel: View {
    let icon: String
    let text: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: icon)
                .font(.caption)
            Text(text)
                .font(.caption.weight(.medium))
                .lineLimit(1)
            Image(systemName: "chevron.down")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .foregroundStyle(Color.primary)
        .background(Color(uiColor: .secondarySystemBackground))
        .clipShape(Capsule())
    }
}
