import SwiftUI

// MARK: - Markdown

enum TYMarkdown {
    static func inline(_ s: String) -> AttributedString {
        let opts = AttributedString.MarkdownParsingOptions(interpretedSyntax: .inlineOnlyPreservingWhitespace)
        if let a = try? AttributedString(markdown: s, options: opts) { return a }
        return AttributedString(s)
    }

    static func headingFont(_ level: Int) -> Font {
        switch level {
        case 1: return Font.title3.bold()
        case 2: return Font.headline
        default: return Font.subheadline.bold()
        }
    }
}

struct MarkdownText: View {
    let text: String

    var body: some View {
        let blocks = MarkdownBlocks.parse(text)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(blocks.enumerated()), id: \.offset) { item in
                MarkdownBlockView(block: item.element)
            }
        }
    }
}

struct MarkdownBlockView: View {
    let block: MDBlock

    var body: some View {
        switch block {
        case .heading(let level, let s):
            Text(TYMarkdown.inline(s))
                .font(TYMarkdown.headingFont(level))
                .padding(.top, 2)
        case .bullet(let s):
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text("•").foregroundStyle(.secondary)
                Text(TYMarkdown.inline(s))
                    .fixedSize(horizontal: false, vertical: true)
            }
        case .paragraph(let s):
            Text(TYMarkdown.inline(s))
                .fixedSize(horizontal: false, vertical: true)
        case .code(let lang, let code):
            CodeBlockView(lang: lang, code: code)
        }
    }
}

struct CodeBlockView: View {
    let lang: String
    let code: String
    @State private var copied = false

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text(lang.isEmpty ? "代码" : lang)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    TYClipboard.copy(code)
                    copied = true
                    DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { copied = false }
                } label: {
                    Label(copied ? "已复制" : "复制", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption)
                }
                .buttonStyle(.borderless)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color(uiColor: .tertiarySystemFill))
            ScrollView(.horizontal, showsIndicators: false) {
                Text(code)
                    .font(.system(.footnote, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(10)
            }
        }
        .background(Color(uiColor: .secondarySystemFill))
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Message rows

struct MessageRow: View {
    let message: ChatMessage
    let results: [String: ChatMessage]
    let running: Bool
    let onSend: (String) -> Void

    var body: some View {
        switch message.role {
        case .user:
            UserBubble(message: message)
        case .assistant:
            AssistantBubble(message: message, results: results, running: running)
        case .tool:
            ToolMessageView(message: message, paired: isPaired, onSend: onSend)
        case .system:
            Text(message.text)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(maxWidth: .infinity)
        }
    }

    private var isPaired: Bool {
        guard let id = message.toolCallId else { return false }
        return results[id] != nil && results[id]?.id == message.id
    }
}

struct UserBubble: View {
    let message: ChatMessage

    var body: some View {
        HStack {
            Spacer(minLength: 40)
            Text(message.text)
                .textSelection(.enabled)
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
                .foregroundStyle(.white)
                .background(Color.accentColor)
                .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
                .contextMenu { MessageMenu(text: message.text) }
        }
    }
}

struct MessageMenu: View {
    let text: String

    var body: some View {
        Button {
            TYClipboard.copy(text)
        } label: {
            Label("复制", systemImage: "doc.on.doc")
        }
        ShareLink(item: text) {
            Label("分享", systemImage: "square.and.arrow.up")
        }
    }
}

struct ReasoningView: View {
    let text: String
    var startExpanded: Bool = false
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            Text(text)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        } label: {
            Label("思考过程", systemImage: "brain")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
        .onAppear { if startExpanded { expanded = true } }
    }
}

struct AssistantBubble: View {
    let message: ChatMessage
    let results: [String: ChatMessage]
    let running: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let r = message.reasoning, !r.trimmed.isEmpty {
                ReasoningView(text: r)
            }
            if !message.text.trimmed.isEmpty {
                MarkdownText(text: message.text)
                    .textSelection(.enabled)
                    .foregroundStyle(message.isError ? Color.red : Color.primary)
                    .contextMenu { MessageMenu(text: message.text) }
            }
            if let calls = message.toolCalls {
                ForEach(calls) { call in
                    ToolCallCard(call: call, result: results[call.id], running: running)
                }
            }
            if message.tokensIn + message.tokensOut > 0 {
                Text("↑\(TYFormat.tokens(message.tokensIn)) ↓\(TYFormat.tokens(message.tokensOut)) tokens")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CollapsibleText: View {
    let title: String
    let text: String
    var tint: Color = .secondary
    @State private var expanded = false

    var body: some View {
        DisclosureGroup(isExpanded: $expanded) {
            ScrollView(.horizontal, showsIndicators: false) {
                Text(text.truncated(6000))
                    .font(.system(.caption, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.vertical, 4)
            }
        } label: {
            Text(title)
                .font(.caption)
                .foregroundStyle(tint)
        }
    }
}

struct ToolCallCard: View {
    let call: ToolCall
    let result: ChatMessage?
    let running: Bool

    private var isError: Bool { result?.isError ?? false }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Image(systemName: "wrench.and.screwdriver")
                    .foregroundStyle(isError ? Color.red : Color.accentColor)
                Text(ToolKit.label(call.name))
                    .font(.subheadline.weight(.semibold))
                if ToolKit.label(call.name) != call.name {
                    Text(call.name)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                if result == nil {
                    if running {
                        ProgressView().controlSize(.small)
                    } else {
                        Text("未执行").font(.caption2).foregroundStyle(.secondary)
                    }
                } else {
                    Image(systemName: isError ? "xmark.octagon.fill" : "checkmark.circle.fill")
                        .foregroundStyle(isError ? Color.red : Color.green)
                }
            }
            CollapsibleText(title: "参数", text: JSON.prettyArgs(call.arguments))
            if let r = result, call.name != "render_card" {
                CollapsibleText(title: isError ? "结果（出错）" : "结果", text: r.text, tint: isError ? .red : .secondary)
            }
        }
        .padding(10)
        .background(isError ? Color.red.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .stroke(isError ? Color.red.opacity(0.5) : Color(uiColor: .separator).opacity(0.4), lineWidth: 1)
        )
        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
    }
}

struct ToolMessageView: View {
    let message: ChatMessage
    let paired: Bool
    let onSend: (String) -> Void

    var body: some View {
        if message.toolName == "render_card", let card = CardV1.parse(message.text) {
            CardView(card: card, onSend: onSend)
                .frame(maxWidth: .infinity, alignment: .leading)
        } else if paired {
            EmptyView()
        } else {
            VStack(alignment: .leading, spacing: 4) {
                Label(ToolKit.label(message.toolName ?? "工具"), systemImage: "wrench.and.screwdriver")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(message.isError ? Color.red : Color.secondary)
                CollapsibleText(title: message.isError ? "结果（出错）" : "结果", text: message.text,
                                tint: message.isError ? .red : .secondary)
            }
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(message.isError ? Color.red.opacity(0.08) : Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
    }
}

struct StreamingBubble: View {
    let text: String
    let reasoning: String

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if !reasoning.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    Label("思考中", systemImage: "brain")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(String(reasoning.suffix(1200)))
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            if !text.isEmpty {
                Text(text)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

// MARK: - Approval sheet

struct ApprovalSheet: View {
    let request: ApprovalRequest
    let onDecide: (Bool) -> Void

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 10) {
                        Image(systemName: request.risk == .dangerous ? "exclamationmark.triangle.fill" : "hand.raised.fill")
                            .font(.title2)
                            .foregroundStyle(TYRisk.color(request.risk))
                        VStack(alignment: .leading, spacing: 2) {
                            Text(ToolKit.label(request.tool))
                                .font(.headline)
                            Text(request.tool)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Text(TYRisk.label(request.risk))
                            .font(.caption.weight(.semibold))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 4)
                            .foregroundStyle(TYRisk.color(request.risk))
                            .background(TYRisk.color(request.risk).opacity(0.15))
                            .clipShape(Capsule())
                    }
                    Text("智能体想执行这个操作，需要你确认：")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                    Text(JSON.prettyArgs(request.args).truncated(8000))
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .padding(10)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Color(uiColor: .secondarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .padding()
            }
            .safeAreaInset(edge: .bottom) {
                HStack(spacing: 12) {
                    Button(role: .destructive) {
                        onDecide(false)
                    } label: {
                        Text("拒绝").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                    Button {
                        onDecide(true)
                    } label: {
                        Text("允许").frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TYRisk.color(request.risk))
                    .controlSize(.large)
                }
                .padding()
                .background(.bar)
            }
            .navigationTitle("需要确认")
            .navigationBarTitleDisplayMode(.inline)
        }
        .presentationDetents([.medium, .large])
        .interactiveDismissDisabled()
    }
}
