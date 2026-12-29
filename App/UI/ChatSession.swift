import SwiftUI
import UIKit

struct ApprovalRequest: Identifiable {
    let id = UUID()
    let tool: String
    let args: String
    let risk: RiskLevel
}

/// Per-run bookkeeping so messages produced after the user switched conversations
/// still land in the conversation that started the run.
@MainActor
final class ChatRunContext {
    let convId: String
    let generation: Int
    var seq: Int
    init(convId: String, generation: Int, seq: Int) {
        self.convId = convId
        self.generation = generation
        self.seq = seq
    }
}

@MainActor
final class ChatSession: ObservableObject {
    @Published private(set) var convId: String? = nil
    @Published var title: String = "新对话"
    @Published var messages: [ChatMessage] = []
    @Published var streamingText: String = ""
    @Published var streamingReasoning: String = ""
    @Published var status: String = ""
    @Published var isRunning: Bool = false
    @Published var pendingApproval: ApprovalRequest? = nil

    private var task: Task<[ChatMessage], Never>? = nil
    private var approvalCont: CheckedContinuation<Bool, Never>? = nil
    private var nextSeq: Int = 0
    private var generation: Int = 0

    init() {}

    // MARK: open / new

    func open(_ id: String?) {
        if isRunning { stop() }
        generation += 1
        streamingText = ""
        streamingReasoning = ""
        status = ""
        isRunning = false
        guard let id = id else {
            convId = nil
            title = "新对话"
            messages = []
            nextSeq = 0
            return
        }
        convId = id
        messages = Store.shared.messages(id)
        nextSeq = messages.count
        title = Store.shared.conversations().first(where: { $0.id == id })?.title ?? "对话"
    }

    func newConversation() { open(nil) }

    // MARK: send

    /// Fire-and-forget send (composer, card buttons, pending prompts).
    func send(_ text: String) {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            _ = await self.sendAndWait(text)
        }
    }

    /// Sends a user message, runs the agent and returns the final assistant text (used by 通话 mode).
    func sendAndWait(_ text: String) async -> String {
        let t = text.trimmed
        if t.isEmpty { return "" }
        if isRunning { return "上一条还在处理中，请稍等。" }

        guard let provider = AppState.shared.activeProvider else {
            let warn = ChatMessage(role: .assistant, text: "⚠️ 还没有配置模型。请到「资源 → 模型与密钥」添加一个 API Key，或选择苹果端侧（离线）。", isError: true)
            messages.append(ChatMessage(role: .user, text: t))
            messages.append(warn)
            return warn.text
        }

        let agent = Agents.current()
        let cid = ensureConversation(firstText: t, provider: provider, agent: agent)
        generation += 1
        let ctx = ChatRunContext(convId: cid, generation: generation, seq: nextSeq)

        let user = ChatMessage(role: .user, text: t)
        record(user, ctx: ctx)

        let history = messages.filter { !($0.role == .assistant && $0.isError) }
        isRunning = true
        streamingText = ""
        streamingReasoning = ""
        status = "思考中…"

        var hooks = EngineHooks()
        hooks.onText = { [weak self] s in
            guard let self = self, self.generation == ctx.generation else { return }
            self.streamingText += s
        }
        hooks.onReasoning = { [weak self] s in
            guard let self = self, self.generation == ctx.generation else { return }
            self.streamingReasoning += s
        }
        hooks.onMessage = { [weak self] m in
            guard let self = self else { return }
            self.record(m, ctx: ctx)
        }
        hooks.onStatus = { [weak self] s in
            guard let self = self, self.generation == ctx.generation else { return }
            self.status = s
        }
        hooks.approve = { [weak self] name, args, risk in
            guard let self = self else { return false }
            return await self.askApproval(name, args, risk)
        }

        let finalHooks = hooks
        let engine = AgentEngine(convId: cid)
        let mode = AppState.shared.mode
        let job = Task { @MainActor () -> [ChatMessage] in
            return await engine.run(history: history, provider: provider, agent: agent, mode: mode, hooks: finalHooks)
        }
        task = job
        let produced: [ChatMessage] = await job.value

        if generation == ctx.generation {
            isRunning = false
            streamingText = ""
            streamingReasoning = ""
            status = ""
            task = nil
        }
        touchConversation(cid)
        let last = produced.last(where: { $0.role == .assistant && !$0.text.trimmed.isEmpty })
        return last?.text ?? "（没有输出）"
    }

    func stop() {
        task?.cancel()
        resolveApproval(false)
        status = "已停止"
    }

    // MARK: approval

    func resolveApproval(_ ok: Bool) {
        let c = approvalCont
        approvalCont = nil
        pendingApproval = nil
        c?.resume(returning: ok)
    }

    private func askApproval(_ name: String, _ args: String, _ risk: RiskLevel) async -> Bool {
        if let old = approvalCont {
            approvalCont = nil
            old.resume(returning: false)
        }
        if Task.isCancelled { return false }
        AppState.shared.tab = 1
        return await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            self.approvalCont = c
            self.pendingApproval = ApprovalRequest(tool: name, args: args, risk: risk)
        }
    }

    // MARK: persistence

    private func record(_ m: ChatMessage, ctx: ChatRunContext) {
        Store.shared.saveMessage(m, convId: ctx.convId, seq: ctx.seq)
        ctx.seq += 1
        if generation == ctx.generation && m.role == .assistant {
            streamingText = ""
            streamingReasoning = ""
        }
        if convId == ctx.convId {
            messages.append(m)
            if generation == ctx.generation { nextSeq = ctx.seq }
        }
    }

    private func ensureConversation(firstText: String, provider: ProviderConfig, agent: AgentProfile) -> String {
        if let id = convId { return id }
        let id = UUID().uuidString
        let firstLine = firstText.split(separator: "\n").first.map { String($0) } ?? firstText
        var t = String(firstLine.trimmed.prefix(24))
        if t.isEmpty { t = "新对话" }
        let c = Conversation(id: id, title: t, agentId: agent.id, providerId: provider.id, model: provider.model, updated: Date())
        Store.shared.saveConversation(c)
        convId = id
        title = t
        nextSeq = 0
        messages = []
        AppState.shared.conversationsVersion += 1
        return id
    }

    private func touchConversation(_ id: String) {
        guard var c = Store.shared.conversations().first(where: { $0.id == id }) else { return }
        c.updated = Date()
        if let p = AppState.shared.activeProvider {
            c.providerId = p.id
            c.model = p.model
        }
        Store.shared.saveConversation(c)
        AppState.shared.conversationsVersion += 1
    }

    func rename(_ newTitle: String) {
        guard let id = convId else { return }
        ChatSession.renameConversation(id, to: newTitle)
        title = newTitle.trimmed.isEmpty ? title : newTitle.trimmed
    }

    func refreshTitle() {
        guard let id = convId, let c = Store.shared.conversations().first(where: { $0.id == id }) else { return }
        if c.title != title { title = c.title }
    }

    static func renameConversation(_ id: String, to newTitle: String) {
        let t = newTitle.trimmed
        guard !t.isEmpty, var c = Store.shared.conversations().first(where: { $0.id == id }) else { return }
        c.title = t
        Store.shared.saveConversation(c)
        AppState.shared.conversationsVersion += 1
    }
}
