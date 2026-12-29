import SwiftUI
import UIKit

/// 工作台 tab root.
struct HomeView: View {
    @EnvironmentObject var state: AppState
    @State var stats: (convs: Int, msgs: Int, spans: Int, tokens: Int) = (0, 0, 0, 0)
    @State var recent: [Conversation] = []
    @State var query: String = ""
    @State var results: [(String, String)] = []
    @State var searched = false

    let quickPrompts: [(String, String)] = [
        ("globe", "做一个精美的个人主页网页，并打开预览自检"),
        ("chart.bar", "写一个记账小程序，做成离线小程序固定到工作台"),
        ("doc.text.magnifyingglass", "总结一下工作区里所有文件都是干什么的"),
        ("terminal", "用 Python 生成 10 个随机强密码"),
        ("newspaper", "联网查一下今天的科技新闻，挑 5 条简要总结"),
        ("brain.head.profile", "根据你对我的记忆，给我一些建议"),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    header
                    statsRow
                    searchSection
                    quickSection
                    VStack(alignment: .leading, spacing: 10) {
                        Text("我的小程序")
                            .font(.headline)
                        MiniAppGrid()
                    }
                    recentSection
                }
                .padding(16)
            }
            .scrollDismissesKeyboard(.interactively)
            .background(Color(uiColor: .systemGroupedBackground))
            .navigationTitle("工作台")
        }
        .onAppear { reload() }
        .onChange(of: state.conversationsVersion) { _, _ in reload() }
    }

    func reload() {
        stats = Store.shared.stats()
        recent = Array(Store.shared.conversations().prefix(8))
    }

    var greeting: String {
        let h = Calendar.current.component(.hour, from: Date())
        switch h {
        case 5..<11: return "早上好"
        case 11..<13: return "中午好"
        case 13..<18: return "下午好"
        case 18..<23: return "晚上好"
        default: return "夜深了"
        }
    }

    var header: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("\(greeting)，Green")
                .font(.largeTitle.weight(.bold))
            Text("手机就是我的电脑，说一句话我就开工。")
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Button {
                if state.providers.isEmpty {
                    state.showOnboarding = true
                } else {
                    state.tab = 4
                }
            } label: {
                HStack(spacing: 6) {
                    Circle()
                        .fill(state.activeProvider == nil ? Color.orange : Color.green)
                        .frame(width: 8, height: 8)
                    Text(state.activeProvider.map { "\($0.name) · \($0.model)" } ?? "还没有模型，点这里粘贴 API Key")
                        .font(.footnote.weight(.medium))
                        .lineLimit(1)
                    Image(systemName: "chevron.right")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                .foregroundStyle(Color.primary)
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(Color(uiColor: .secondarySystemGroupedBackground))
                .clipShape(Capsule())
            }
            .buttonStyle(.plain)
        }
    }

    var statsRow: some View {
        HStack(spacing: 10) {
            TYStatTile(title: "对话", value: "\(stats.convs)", icon: "bubble.left.and.bubble.right")
            TYStatTile(title: "消息", value: "\(stats.msgs)", icon: "text.bubble")
            TYStatTile(title: "步骤", value: "\(stats.spans)", icon: "point.3.connected.trianglepath.dotted")
            TYStatTile(title: "Tokens", value: TYFormat.tokens(stats.tokens), icon: "gauge.with.dots.needle.33percent")
        }
    }

    var searchSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass")
                    .foregroundStyle(.secondary)
                TextField("搜索全部聊天记录", text: $query)
                    .submitLabel(.search)
                    .onSubmit { runSearch() }
                if !query.isEmpty {
                    Button {
                        query = ""
                        results = []
                        searched = false
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))

            if searched {
                if results.isEmpty {
                    Text("没有找到相关记录")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    VStack(alignment: .leading, spacing: 0) {
                        ForEach(Array(results.enumerated()), id: \.offset) { item in
                            Button {
                                openConversation(item.element.0)
                            } label: {
                                VStack(alignment: .leading, spacing: 3) {
                                    Text(title(for: item.element.0))
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(Color.accentColor)
                                        .lineLimit(1)
                                    Text(item.element.1)
                                        .font(.footnote)
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(2)
                                        .multilineTextAlignment(.leading)
                                }
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.vertical, 8)
                            }
                            .buttonStyle(.plain)
                            Divider()
                        }
                    }
                    .tyCard()
                }
            }
        }
    }

    func runSearch() {
        results = Store.shared.search(query)
        searched = true
    }

    func title(for convId: String) -> String {
        Store.shared.conversations().first(where: { $0.id == convId })?.title ?? "对话"
    }

    var quickSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("快捷开始")
                .font(.headline)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 10), GridItem(.flexible(), spacing: 10)], spacing: 10) {
                ForEach(Array(quickPrompts.enumerated()), id: \.offset) { item in
                    Button {
                        state.startChat(with: item.element.1)
                    } label: {
                        VStack(alignment: .leading, spacing: 8) {
                            Image(systemName: item.element.0)
                                .font(.title3)
                                .foregroundStyle(Color.accentColor)
                            Text(item.element.1)
                                .font(.footnote)
                                .foregroundStyle(Color.primary)
                                .multilineTextAlignment(.leading)
                                .lineLimit(3)
                                .frame(maxWidth: .infinity, alignment: .leading)
                            Spacer(minLength: 0)
                        }
                        .frame(height: 96, alignment: .topLeading)
                        .tyCard()
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    var recentSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("最近对话")
                    .font(.headline)
                Spacer()
                Button("全部") { state.tab = 1 }
                    .font(.subheadline)
            }
            if recent.isEmpty {
                Text("还没有对话，点上面的快捷开始试试。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .tyCard()
            } else {
                VStack(spacing: 0) {
                    ForEach(recent) { c in
                        Button {
                            openConversation(c.id)
                        } label: {
                            HStack {
                                Image(systemName: "bubble.left")
                                    .foregroundStyle(Color.accentColor)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(c.title)
                                        .foregroundStyle(Color.primary)
                                        .lineLimit(1)
                                    Text(TYFormat.relative(c.updated))
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundStyle(.tertiary)
                            }
                            .padding(.vertical, 9)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        if c.id != recent.last?.id { Divider() }
                    }
                }
                .tyCard()
            }
        }
    }

    func openConversation(_ id: String) {
        state.openConversationId = id
        state.tab = 1
    }
}
