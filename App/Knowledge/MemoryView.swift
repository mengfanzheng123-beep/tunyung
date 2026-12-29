import SwiftUI

struct MemoryView: View {
    @State private var items: [MemoryItem] = []
    @State private var query = ""
    @State private var editing: MemoryEditTarget? = nil
    @State private var total = 0

    var body: some View {
        List {
            Section {
                if items.isEmpty {
                    Text(query.trimmed.isEmpty ? "还没有记忆。智能体会在你明确说过的偏好、事实上用 memory_save 记住；你也可以手动添加。" : "没有找到匹配的记忆")
                        .foregroundStyle(.secondary)
                }
                ForEach(items) { m in
                    Button {
                        editing = MemoryEditTarget(item: m)
                    } label: {
                        VStack(alignment: .leading, spacing: 4) {
                            Text(m.text).foregroundStyle(.primary)
                            HStack {
                                if !m.tags.isEmpty {
                                    Text(m.tags).font(.caption).foregroundStyle(Color.accentColor)
                                }
                                Spacer()
                                Text(m.created.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            MemoryStore.delete(m.id)
                            reload()
                        } label: {
                            Label("删除", systemImage: "trash")
                        }
                    }
                }
            } header: {
                Text("共 \(total) 条")
            } footer: {
                Text("记忆只保存在本机。对话时会自动带上与问题相关的几条。左滑删除，点按编辑。")
            }
        }
        .navigationTitle("长期记忆")
        .searchable(text: $query, prompt: "搜索记忆")
        .onChange(of: query) { _, _ in reload() }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    editing = MemoryEditTarget(item: nil)
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(item: $editing) { target in
            MemoryEditSheet(item: target.item) { reload() }
        }
        .onAppear { reload() }
    }

    private func reload() {
        let q = query.trimmed
        let everything = MemoryStore.all()
        total = everything.count
        items = q.isEmpty ? everything : MemoryStore.search(q, limit: 100)
    }
}

struct MemoryEditTarget: Identifiable {
    let id = UUID()
    let item: MemoryItem?
}

struct MemoryEditSheet: View {
    let item: MemoryItem?
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var text: String
    @State private var tags: String

    init(item: MemoryItem?, onSaved: @escaping () -> Void) {
        self.item = item
        self.onSaved = onSaved
        _text = State(initialValue: item?.text ?? "")
        _tags = State(initialValue: item?.tags ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("内容") {
                    TextEditor(text: $text).frame(minHeight: 140)
                }
                Section {
                    TextField("例如：偏好, 工作", text: $tags)
                        .textInputAutocapitalization(.never)
                } header: {
                    Text("标签（逗号分隔，可空）")
                }
                if let m = item {
                    Section {
                        Button(role: .destructive) {
                            MemoryStore.delete(m.id)
                            onSaved()
                            dismiss()
                        } label: {
                            Label("删除这条记忆", systemImage: "trash")
                        }
                    }
                }
            }
            .navigationTitle(item == nil ? "添加记忆" : "编辑记忆")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        if let m = item {
                            MemoryStore.update(m.id, text: text, tags: tags)
                        } else {
                            MemoryStore.save(text: text, tags: tags)
                        }
                        onSaved()
                        dismiss()
                    }
                    .disabled(text.trimmed.isEmpty)
                }
            }
        }
    }
}
