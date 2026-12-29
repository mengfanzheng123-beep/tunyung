import SwiftUI
import UIKit
import WebKit
import UniformTypeIdentifiers

// MARK: - Shared state for the 口袋电脑 tab (kept across tab switches)

struct PocketTermLine: Identifiable {
    let id = UUID()
    var text: String
    var isCommand: Bool
}

@MainActor
final class PocketModel: ObservableObject {
    static let shared = PocketModel()

    @Published var section = 0
    @Published var expanded: Set<String> = []
    @Published var notice: String? = nil

    // editor
    @Published var editorPath: String? = nil
    @Published var editorText = ""
    @Published var savedText = ""
    let editorBox = PocketEditorBox()
    var editorDirty: Bool { editorPath != nil && editorText != savedText }

    // terminal
    @Published var termLines: [PocketTermLine] = [PocketTermLine(text: "Tunyung 迷你终端 · 输入 help 查看命令（/ = 工作区）", isCommand: false)]
    @Published var termCwd = ""
    @Published var termInput = ""
    @Published var termRunning = false
    var history: [String] = []
    var historyIndex = 0

    var prompt: String { "/" + termCwd + " $" }

    func openInEditor(_ rel: String) {
        guard let u = Workspace.resolve(rel) else { return }
        guard PocketFS.isProbablyText(u), PocketFS.size(u) <= 3 * 1024 * 1024, let t = PocketFS.readText(u) else {
            notice = "这个文件不是文本或太大（\(PocketFS.human(PocketFS.size(u)))），不能在编辑器里打开"
            return
        }
        editorPath = Workspace.relative(u)
        editorText = t
        savedText = t
        section = 1
    }

    func reloadEditorIfClean() {
        guard let p = editorPath, !editorDirty else { return }
        guard let u = Workspace.resolve(p), let t = PocketFS.readText(u) else {
            if let u = Workspace.resolve(p), !PocketFS.exists(u) { editorPath = nil; editorText = ""; savedText = "" }
            return
        }
        if t != savedText { editorText = t; savedText = t }
    }

    func saveEditor() {
        guard let p = editorPath, let u = Workspace.resolve(p) else { return }
        if PocketFS.writeText(editorText, to: u) {
            savedText = editorText
            WorkspaceEvents.shared.bump(changed: p)
            notice = "已保存 \(p)"
        } else {
            notice = "保存失败"
        }
    }

    func appendTerm(_ text: String, isCommand: Bool = false) {
        var t = text
        if t.hasSuffix("\n") { t.removeLast() }
        termLines.append(PocketTermLine(text: t, isCommand: isCommand))
        if termLines.count > 1500 { termLines.removeFirst(termLines.count - 1500) }
    }

    func runTerminal() {
        let cmd = termInput.trimmed
        guard !cmd.isEmpty, !termRunning else { return }
        termInput = ""
        if history.last != cmd { history.append(cmd) }
        historyIndex = history.count
        appendTerm(prompt + " " + cmd, isCommand: true)
        termRunning = true
        Task { @MainActor in
            var cwd = self.termCwd
            let out = await Shell.run(cmd, cwd: &cwd)
            self.termCwd = cwd
            self.termRunning = false
            if out.hasPrefix(Shell.clearMarker) {
                self.termLines.removeAll()
            } else if !out.isEmpty {
                self.appendTerm(out)
            }
        }
    }

    func historyUp() {
        guard !history.isEmpty else { return }
        historyIndex = max(0, historyIndex - 1)
        termInput = history[historyIndex]
    }

    func historyDown() {
        guard !history.isEmpty else { return }
        historyIndex = min(history.count, historyIndex + 1)
        termInput = historyIndex < history.count ? history[historyIndex] : ""
    }
}

// MARK: - Root

struct PocketView: View {
    @ObservedObject private var model = PocketModel.shared
    private let sections = ["文件", "编辑器", "终端", "预览", "快照", "小程序"]

    init() {}

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                sectionBar
                Divider()
                content
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .navigationTitle("口袋电脑")
            .navigationBarTitleDisplayMode(.inline)
        }
        .alert("提示", isPresented: Binding(get: { model.notice != nil }, set: { if !$0 { model.notice = nil } })) {
            Button("好") { model.notice = nil }
        } message: {
            Text(model.notice ?? "")
        }
    }

    private var sectionBar: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(0..<sections.count, id: \.self) { i in
                    Button {
                        model.section = i
                    } label: {
                        Text(sections[i])
                            .font(.subheadline.weight(model.section == i ? .semibold : .regular))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 7)
                            .background(Capsule().fill(model.section == i ? Color.accentColor.opacity(0.18) : Color(.secondarySystemBackground)))
                            .foregroundStyle(model.section == i ? Color.accentColor : Color.primary)
                    }
                    .buttonStyle(.plain)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
        }
    }

    @ViewBuilder
    private var content: some View {
        switch model.section {
        case 0: PocketFilesPane(model: model)
        case 1: PocketEditorPane(model: model)
        case 2: PocketTerminalPane(model: model)
        case 3: PocketPreviewPane()
        case 4: PocketSnapshotsPane()
        default: PocketMiniAppsPane()
        }
    }
}

// MARK: - 文件

struct PocketFileRow: Identifiable, Hashable {
    var id: String { path }
    var path: String
    var name: String
    var depth: Int
    var isDir: Bool
    var size: Int
}

struct PocketNameRequest: Identifiable {
    enum Kind { case newFile, newFolder, rename }
    let id = UUID()
    var kind: Kind
    var dir: String          // parent dir for new items
    var target: String       // item being renamed
    var initial: String
    var title: String
}

struct PocketFilesPane: View {
    @ObservedObject var model: PocketModel
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var rows: [PocketFileRow] = []
    @State private var nameRequest: PocketNameRequest? = nil
    @State private var showImporter = false
    @State private var importDir = ""
    @State private var showTrash = false
    @State private var showRepo = false

    var body: some View {
        VStack(spacing: 0) {
            toolbar
            List {
                if rows.isEmpty {
                    Text("工作区是空的").foregroundStyle(.secondary)
                }
                ForEach(rows) { row in
                    rowView(row)
                }
            }
            .listStyle(.plain)
        }
        .onAppear { rebuild() }
        .onChange(of: events.version) { _, _ in rebuild() }
        .onChange(of: model.expanded) { _, _ in rebuild() }
        .sheet(item: $nameRequest) { req in
            PocketRenameSheet(title: req.title, text: req.initial) { name in handleName(req, name) }
        }
        .sheet(isPresented: $showTrash) { PocketTrashSheet() }
        .sheet(isPresented: $showRepo) { PocketRepoImportSheet() }
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [UTType.item], allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls): importFiles(urls)
            case .failure(let e): model.notice = "导入失败：\(e.localizedDescription)"
            }
        }
    }

    private var toolbar: some View {
        HStack(spacing: 16) {
            Button {
                nameRequest = PocketNameRequest(kind: .newFile, dir: "", target: "", initial: "", title: "新建文件（根目录）")
            } label: { Label("文件", systemImage: "doc.badge.plus") }
            Button {
                nameRequest = PocketNameRequest(kind: .newFolder, dir: "", target: "", initial: "", title: "新建文件夹（根目录）")
            } label: { Label("文件夹", systemImage: "folder.badge.plus") }
            Menu {
                Button {
                    importDir = ""
                    showImporter = true
                } label: { Label("从“文件”App 导入", systemImage: "square.and.arrow.down") }
                Button {
                    showRepo = true
                } label: { Label("导入 GitHub 公开仓库", systemImage: "shippingbox") }
            } label: { Label("导入", systemImage: "tray.and.arrow.down") }
            Spacer()
            Button {
                showTrash = true
            } label: { Image(systemName: "trash") }
            .accessibilityLabel("回收站")
        }
        .font(.subheadline)
        .labelStyle(.titleAndIcon)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
    }

    @ViewBuilder
    private func rowView(_ row: PocketFileRow) -> some View {
        let url = Workspace.resolve(row.path) ?? Workspace.root
        Button {
            if row.isDir {
                if model.expanded.contains(row.path) { model.expanded.remove(row.path) } else { model.expanded.insert(row.path) }
            } else {
                model.openInEditor(row.path)
            }
        } label: {
            HStack(spacing: 8) {
                if row.isDir {
                    Image(systemName: model.expanded.contains(row.path) ? "chevron.down" : "chevron.right")
                        .font(.caption2).foregroundStyle(.secondary).frame(width: 12)
                    Image(systemName: "folder.fill").foregroundStyle(Color.accentColor)
                } else {
                    Color.clear.frame(width: 12, height: 1)
                    Image(systemName: icon(for: row.name)).foregroundStyle(.secondary)
                }
                Text(row.name).lineLimit(1)
                Spacer()
                if !row.isDir {
                    Text(PocketFS.human(row.size)).font(.caption2).foregroundStyle(.secondary)
                }
            }
            .padding(.leading, CGFloat(row.depth) * 16)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if row.isDir {
                Button {
                    nameRequest = PocketNameRequest(kind: .newFile, dir: row.path, target: "", initial: "", title: "在 \(row.name) 里新建文件")
                } label: { Label("新建文件", systemImage: "doc.badge.plus") }
                Button {
                    nameRequest = PocketNameRequest(kind: .newFolder, dir: row.path, target: "", initial: "", title: "在 \(row.name) 里新建文件夹")
                } label: { Label("新建文件夹", systemImage: "folder.badge.plus") }
                Button {
                    importDir = row.path
                    showImporter = true
                } label: { Label("导入文件到这里", systemImage: "square.and.arrow.down") }
            } else {
                Button { model.openInEditor(row.path) } label: { Label("在编辑器打开", systemImage: "pencil") }
                if PocketFS.htmlExts.contains((row.name as NSString).pathExtension.lowercased()) {
                    Button {
                        PreviewHub.shared.open(row.path)
                        model.section = 3
                    } label: { Label("预览", systemImage: "safari") }
                }
            }
            ShareLink(item: url) { Label("分享 / 导出", systemImage: "square.and.arrow.up") }
            Button {
                nameRequest = PocketNameRequest(kind: .rename, dir: "", target: row.path, initial: row.name, title: "重命名")
            } label: { Label("重命名", systemImage: "character.cursor.ibeam") }
            Button(role: .destructive) {
                if let u = Workspace.resolve(row.path), PocketFS.moveToTrash(u) {
                    WorkspaceEvents.shared.bump(changed: nil)
                }
            } label: { Label("移到回收站", systemImage: "trash") }
        }
    }

    private func icon(for name: String) -> String {
        switch (name as NSString).pathExtension.lowercased() {
        case "html", "htm": return "globe"
        case "js", "ts", "swift", "py", "css", "json", "mjs": return "chevron.left.forwardslash.chevron.right"
        case "md", "txt": return "doc.text"
        case "png", "jpg", "jpeg", "gif", "webp", "heic": return "photo"
        case "zip": return "doc.zipper"
        case "pdf": return "doc.richtext"
        default: return "doc"
        }
    }

    private func rebuild() {
        var out: [PocketFileRow] = []
        func walk(_ dir: URL, _ depth: Int) {
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: dir.path)) ?? [])
                .filter { !$0.hasPrefix(".") }
            let items = names.map { dir.appendingPathComponent($0) }
                .sorted { a, b in
                    let da = Workspace.isDir(a), db = Workspace.isDir(b)
                    if da != db { return da }
                    return a.lastPathComponent.localizedStandardCompare(b.lastPathComponent) == .orderedAscending
                }
            for u in items {
                if out.count > 3000 { return }
                let rel = Workspace.relative(u)
                let d = Workspace.isDir(u)
                out.append(PocketFileRow(path: rel, name: u.lastPathComponent, depth: depth, isDir: d, size: d ? 0 : PocketFS.size(u)))
                if d && model.expanded.contains(rel) { walk(u, depth + 1) }
            }
        }
        walk(Workspace.root, 0)
        rows = out
    }

    private func handleName(_ req: PocketNameRequest, _ raw: String) {
        let name = raw.trimmed
        guard !name.isEmpty, !name.contains("..") else { model.notice = "名字无效"; return }
        let fm = FileManager.default
        switch req.kind {
        case .newFile, .newFolder:
            let rel = req.dir.isEmpty ? name : req.dir + "/" + name
            guard let u = Workspace.resolve(rel) else { model.notice = "路径无效"; return }
            if PocketFS.exists(u) { model.notice = "已存在：\(rel)"; return }
            if req.kind == .newFolder {
                do { try fm.createDirectory(at: u, withIntermediateDirectories: true) } catch { model.notice = error.localizedDescription; return }
            } else {
                if !PocketFS.writeText("", to: u) { model.notice = "创建失败"; return }
            }
            if !req.dir.isEmpty { model.expanded.insert(req.dir) }
            WorkspaceEvents.shared.bump(changed: rel)
            if req.kind == .newFile { model.openInEditor(rel) }
        case .rename:
            guard let src = Workspace.resolve(req.target) else { return }
            let dst = src.deletingLastPathComponent().appendingPathComponent(name)
            guard Workspace.resolve(Workspace.relative(dst)) != nil else { model.notice = "路径无效"; return }
            if PocketFS.exists(dst) { model.notice = "已存在同名文件"; return }
            do { try fm.moveItem(at: src, to: dst) } catch { model.notice = error.localizedDescription; return }
            if model.editorPath == req.target { model.editorPath = Workspace.relative(dst) }
            WorkspaceEvents.shared.bump(changed: Workspace.relative(dst))
        }
    }

    private func importFiles(_ urls: [URL]) {
        guard let dir = Workspace.resolve(importDir) else { return }
        var n = 0
        var failed: [String] = []
        for src in urls {
            let scoped = src.startAccessingSecurityScopedResource()
            defer { if scoped { src.stopAccessingSecurityScopedResource() } }
            var dest = dir.appendingPathComponent(src.lastPathComponent)
            if PocketFS.exists(dest) {
                let ext = dest.pathExtension
                let stem = dest.deletingPathExtension().lastPathComponent
                let stamp = Int(Date().timeIntervalSince1970) % 100000
                dest = dir.appendingPathComponent(ext.isEmpty ? "\(stem)-\(stamp)" : "\(stem)-\(stamp).\(ext)")
            }
            do {
                try FileManager.default.copyItem(at: src, to: dest)
                n += 1
            } catch {
                failed.append(src.lastPathComponent)
            }
        }
        if !importDir.isEmpty { model.expanded.insert(importDir) }
        WorkspaceEvents.shared.bump(changed: nil)
        model.notice = "已导入 \(n) 个" + (failed.isEmpty ? "" : "，失败：" + failed.joined(separator: "，"))
    }
}

struct PocketTrashSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var items: [PocketFS.TrashItem] = []
    @State private var confirmEmpty = false
    @State private var info: String? = nil

    var body: some View {
        NavigationStack {
            List {
                if let i = info { Text(i).font(.footnote).foregroundStyle(.secondary) }
                if items.isEmpty { Text("回收站是空的").foregroundStyle(.secondary) }
                ForEach(items) { it in
                    HStack {
                        Image(systemName: it.isDir ? "folder" : "doc")
                        VStack(alignment: .leading, spacing: 2) {
                            Text(it.originalPath).lineLimit(2)
                            Text(it.date, style: .date).font(.caption2).foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("恢复") {
                            if let p = PocketFS.restoreFromTrash(it) { info = "已恢复到 \(p)" } else { info = "恢复失败" }
                            reload()
                        }
                        .buttonStyle(.bordered)
                    }
                }
            }
            .navigationTitle("回收站")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
                ToolbarItem(placement: .destructiveAction) {
                    Button("清空", role: .destructive) { confirmEmpty = true }.disabled(items.isEmpty)
                }
            }
            .confirmationDialog("永久删除回收站里的全部内容？此操作不能撤销。", isPresented: $confirmEmpty, titleVisibility: .visible) {
                Button("永久删除", role: .destructive) {
                    PocketFS.emptyTrash()
                    reload()
                }
                Button("取消", role: .cancel) {}
            }
        }
        .onAppear { reload() }
    }

    private func reload() { items = PocketFS.trashItems() }
}

struct PocketRepoImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var repo = ""
    @State private var branch = ""
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("owner/repo 或 GitHub 链接", text: $repo)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    TextField("分支（可空，自动试 main / master）", text: $branch)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } footer: {
                    Text("只支持公开仓库；下载后解压到工作区的 <仓库名>/ 目录，超过 20MB 的单个文件会跳过。")
                }
                Section {
                    Button {
                        busy = true
                        result = "正在下载…"
                        let r = repo, b = branch.trimmed
                        Task { @MainActor in
                            let out = await PocketFS.importRepo(r, branch: b.isEmpty ? nil : b)
                            result = out.output
                            busy = false
                        }
                    } label: {
                        HStack {
                            Text("导入")
                            if busy { Spacer(); ProgressView() }
                        }
                    }
                    .disabled(busy || repo.trimmed.isEmpty)
                }
                if !result.isEmpty {
                    Section("结果") { Text(result).font(.footnote).textSelection(.enabled) }
                }
            }
            .navigationTitle("导入 GitHub 仓库")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
    }
}

// MARK: - 编辑器

struct PocketEditorPane: View {
    @ObservedObject var model: PocketModel
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var showPicker = false

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            if model.editorPath != nil {
                PocketCodeEditor(text: $model.editorText,
                                 language: PocketHighlighter.language(for: model.editorPath ?? ""),
                                 box: model.editorBox)
                footer
            } else {
                VStack(spacing: 12) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right").font(.largeTitle).foregroundStyle(.secondary)
                    Text("还没有打开文件").foregroundStyle(.secondary)
                    Button("打开文件") { showPicker = true }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .onChange(of: events.version) { _, _ in model.reloadEditorIfClean() }
        .sheet(isPresented: $showPicker) {
            PocketFilePickerSheet(title: "打开文件", files: PocketFS.textFiles()) { p in model.openInEditor(p) }
        }
    }

    private var header: some View {
        HStack(spacing: 14) {
            Button { showPicker = true } label: {
                HStack(spacing: 4) {
                    Image(systemName: "folder")
                    Text(model.editorPath ?? "打开…").lineLimit(1).truncationMode(.head)
                }
            }
            Spacer()
            Button { model.editorBox.textView?.undoManager?.undo() } label: { Image(systemName: "arrow.uturn.backward") }
                .accessibilityLabel("撤销")
                .disabled(model.editorPath == nil)
            Button { model.editorBox.textView?.undoManager?.redo() } label: { Image(systemName: "arrow.uturn.forward") }
                .accessibilityLabel("重做")
                .disabled(model.editorPath == nil)
            Button { model.editorBox.textView?.resignFirstResponder() } label: { Image(systemName: "keyboard.chevron.compact.down") }
                .accessibilityLabel("收起键盘")
            if let p = model.editorPath, PocketFS.htmlExts.contains((p as NSString).pathExtension.lowercased()) {
                Button {
                    if model.editorDirty { model.saveEditor() }
                    PreviewHub.shared.open(p)
                    model.section = 3
                } label: { Image(systemName: "play.fill") }
                .accessibilityLabel("保存并预览")
            }
            Button("保存") { model.saveEditor() }
                .fontWeight(.semibold)
                .disabled(!model.editorDirty)
        }
        .font(.subheadline)
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var footer: some View {
        let lines = model.editorText.isEmpty ? 0 : model.editorText.components(separatedBy: "\n").count
        let lang = PocketHighlighter.language(for: model.editorPath ?? "")
        return HStack {
            Text("\(lines) 行 · \(model.editorText.utf8.count) 字节 · \(lang)")
            Spacer()
            Text(model.editorDirty ? "未保存" : "已保存").foregroundStyle(model.editorDirty ? Color.orange : Color.secondary)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 5)
    }
}

struct PocketFilePickerSheet: View {
    let title: String
    let files: [String]
    let onPick: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var query = ""

    init(title: String, files: [String], onPick: @escaping (String) -> Void) {
        self.title = title
        self.files = files
        self.onPick = onPick
    }

    private var filtered: [String] {
        let q = query.trimmed.lowercased()
        if q.isEmpty { return files }
        return files.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        NavigationStack {
            List {
                if filtered.isEmpty { Text("没有文件").foregroundStyle(.secondary) }
                ForEach(filtered, id: \.self) { f in
                    Button {
                        onPick(f)
                        dismiss()
                    } label: {
                        Text(f).font(.system(.footnote, design: .monospaced)).lineLimit(2)
                    }
                }
            }
            .searchable(text: $query, prompt: "搜索文件名")
            .navigationTitle(title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } } }
        }
    }
}

// MARK: - 终端

struct PocketTerminalPane: View {
    @ObservedObject var model: PocketModel
    private let quickKeys = ["ls", "ls -l", "cd ..", "cat ", "|", ">", "&&", "\"", "'", "-", "/", "*", "grep -rn ", "tree", "clear", "help"]

    var body: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 4) {
                        ForEach(model.termLines) { line in
                            Text(line.text)
                                .font(.system(.footnote, design: .monospaced))
                                .foregroundStyle(line.isCommand ? Color.accentColor : Color.primary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .textSelection(.enabled)
                        }
                        if model.termRunning {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("运行中…").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Color.clear.frame(height: 1).id("bottom")
                    }
                    .padding(10)
                }
                .background(Color(.secondarySystemBackground))
                .onChange(of: model.termLines.count) { _, _ in
                    withAnimation { proxy.scrollTo("bottom", anchor: .bottom) }
                }
                .onAppear { proxy.scrollTo("bottom", anchor: .bottom) }
            }
            Divider()
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 6) {
                    ForEach(quickKeys, id: \.self) { k in
                        Button(k) { insertKey(k) }
                            .font(.system(.caption, design: .monospaced))
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 6)
            }
            HStack(spacing: 8) {
                Text(model.prompt)
                    .font(.system(.footnote, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .frame(maxWidth: 120, alignment: .leading)
                TextField("输入命令，help 查看帮助", text: $model.termInput)
                    .font(.system(.body, design: .monospaced))
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.go)
                    .onSubmit { model.runTerminal() }
                Button { model.historyUp() } label: { Image(systemName: "chevron.up") }
                    .accessibilityLabel("上一条命令")
                Button { model.historyDown() } label: { Image(systemName: "chevron.down") }
                    .accessibilityLabel("下一条命令")
                Button { model.runTerminal() } label: { Image(systemName: "return") }
                    .accessibilityLabel("执行")
                    .disabled(model.termRunning || model.termInput.trimmed.isEmpty)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
        }
    }

    private func insertKey(_ k: String) {
        if k == "clear" { model.termLines.removeAll(); return }
        if k == "help" || k == "tree" || k == "ls" || k == "ls -l" || k == "cd .." {
            model.termInput = k
            model.runTerminal()
            return
        }
        let needsSpace = ["|", ">", "&&"].contains(k)
        if needsSpace && !model.termInput.isEmpty && !model.termInput.hasSuffix(" ") { model.termInput += " " }
        model.termInput += k + (needsSpace ? " " : "")
    }
}

// MARK: - 预览

struct PocketPreviewPane: View {
    @ObservedObject private var hub = PreviewHub.shared
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var files: [String] = []
    @State private var showLogs = true

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Menu {
                    if files.isEmpty { Text("工作区里没有 HTML 文件") }
                    ForEach(files, id: \.self) { f in
                        Button(f) { _ = hub.open(f) }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.richtext")
                        Text(hub.currentPath ?? "选择页面").lineLimit(1).truncationMode(.head)
                    }
                }
                Spacer()
                Button { hub.reload() } label: { Image(systemName: "arrow.clockwise") }
                    .accessibilityLabel("重新加载")
                    .disabled(hub.currentPath == nil)
                Button { showLogs.toggle() } label: {
                    Image(systemName: showLogs ? "terminal.fill" : "terminal")
                }
                .accessibilityLabel("控制台")
            }
            .font(.subheadline)
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            Divider()
            if hub.currentPath != nil {
                PocketHostedWebView(webView: hub.webView)
            } else {
                VStack(spacing: 10) {
                    Image(systemName: "safari").font(.largeTitle).foregroundStyle(.secondary)
                    Text("选择一个 HTML 文件预览，或让智能体用 preview_open 打开。").font(.footnote).foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .padding()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            if showLogs {
                Divider()
                VStack(alignment: .leading, spacing: 0) {
                    HStack {
                        Text("控制台（\(hub.logs.count)）").font(.caption.weight(.semibold))
                        if !hub.title.isEmpty { Text("· \(hub.title)").font(.caption).foregroundStyle(.secondary).lineLimit(1) }
                        Spacer()
                        Button("清空") { hub.logs.removeAll() }.font(.caption)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 2) {
                            ForEach(Array(hub.logs.suffix(200).enumerated()), id: \.offset) { item in
                                Text(item.element)
                                    .font(.system(.caption2, design: .monospaced))
                                    .foregroundStyle(item.element.hasPrefix("error") ? Color.red : (item.element.hasPrefix("warn") ? Color.orange : Color.primary))
                                    .frame(maxWidth: .infinity, alignment: .leading)
                                    .textSelection(.enabled)
                            }
                        }
                        .padding(.horizontal, 10)
                    }
                }
                .frame(height: 150)
                .background(Color(.secondarySystemBackground))
            }
        }
        .onAppear { files = PocketFS.htmlFiles() }
        .onChange(of: events.version) { _, _ in files = PocketFS.htmlFiles() }
    }
}

// MARK: - 快照

struct PocketSnapshotsPane: View {
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var items: [SnapshotInfo] = []
    @State private var message = ""
    @State private var diffFor: SnapshotInfo? = nil
    @State private var forkFor: SnapshotInfo? = nil
    @State private var restoreFor: SnapshotInfo? = nil
    @State private var showRestore = false
    @State private var info: String? = nil
    @State private var branch = ""
    @State private var head: String? = nil

    private static let df: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm:ss"
        return f
    }()

    var body: some View {
        List {
            Section {
                TextField("快照说明（可空）", text: $message)
                Button {
                    let id = Snapshots.save(message)
                    message = ""
                    info = "已保存快照 \(id)"
                    WorkspaceEvents.shared.bump(changed: nil)
                } label: { Label("保存快照", systemImage: "camera.on.rectangle") }
            } header: {
                Text("当前分支：\(branch)")
            } footer: {
                Text("快照像 git 提交：只保存变化的内容，超过 5MB 的文件跳过。回滚前会自动保存当前状态；被移除的文件进回收站。")
            }
            if let i = info {
                Section { Text(i).font(.footnote).foregroundStyle(.secondary) }
            }
            Section("历史（\(items.count)）") {
                if items.isEmpty { Text("还没有快照").foregroundStyle(.secondary) }
                ForEach(items) { s in
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            if s.id == head { Image(systemName: "checkmark.circle.fill").foregroundStyle(.green).font(.caption) }
                            Text(s.message).font(.subheadline).lineLimit(2)
                        }
                        Text("\(s.id) · [\(s.branch)] · \(PocketSnapshotsPane.df.string(from: s.date)) · \(s.files.count) 个文件")
                            .font(.caption2.monospaced())
                            .foregroundStyle(.secondary)
                        HStack(spacing: 10) {
                            Button("对比") { diffFor = s }
                            Button("回滚") { restoreFor = s; showRestore = true }
                            Button("分叉") { forkFor = s }
                        }
                        .font(.caption)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    .swipeActions {
                        Button(role: .destructive) {
                            Snapshots.delete(s.id)
                            reload()
                        } label: { Label("删除记录", systemImage: "trash") }
                    }
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: events.version) { _, _ in reload() }
        .sheet(item: $diffFor) { s in PocketDiffSheet(snap: s) }
        .sheet(item: $forkFor) { s in
            PocketRenameSheet(title: "从 \(s.id) 分叉：新分支名", text: "") { name in
                let ok = Snapshots.fork(s.id, branch: name)
                info = ok ? "已分出分支 \(Snapshots.currentBranch)，工作区已切换到该快照" : "分叉时有文件没能恢复"
                reload()
            }
        }
        .confirmationDialog("回滚到这个快照？", isPresented: $showRestore, titleVisibility: .visible) {
            Button("回滚（先自动保存当前状态）", role: .destructive) {
                if let s = restoreFor {
                    let ok = Snapshots.restore(s.id)
                    info = ok ? "已回滚到 \(s.id)「\(s.message)」" : "回滚时有文件没能恢复"
                }
                restoreFor = nil
                reload()
            }
            Button("取消", role: .cancel) { restoreFor = nil }
        } message: {
            Text("快照里没有的文件会移到回收站，可以恢复。")
        }
    }

    private func reload() {
        items = Snapshots.list()
        branch = Snapshots.currentBranch
        head = Snapshots.currentHead
    }
}

struct PocketDiffSheet: View {
    let snap: SnapshotInfo
    @Environment(\.dismiss) private var dismiss
    @State private var diff = SnapshotDiff()
    @State private var fileText: String? = nil
    @State private var loaded = false

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    ProgressView()
                } else if diff.isEmpty {
                    Text("与当前工作区相比没有变化").foregroundStyle(.secondary)
                } else {
                    group("新增（当前有、快照没有）", diff.added, "plus.circle", .green)
                    group("删除（快照有、当前没有）", diff.removed, "minus.circle", .red)
                    group("修改", diff.changed, "pencil.circle", .orange)
                }
                if let t = fileText {
                    Section("行差异") {
                        ScrollView(.horizontal) {
                            Text(t).font(.system(.caption2, design: .monospaced)).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle("对比 \(snap.message)")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } } }
        }
        .onAppear {
            diff = Snapshots.diff(snap.id)
            loaded = true
        }
    }

    @ViewBuilder
    private func group(_ title: String, _ files: [String], _ icon: String, _ color: Color) -> some View {
        if !files.isEmpty {
            Section("\(title)：\(files.count)") {
                ForEach(files.prefix(300), id: \.self) { f in
                    Button {
                        fileText = Snapshots.diffText(snap.id, file: f)
                    } label: {
                        Label(f, systemImage: icon).foregroundStyle(color).font(.footnote)
                    }
                }
            }
        }
    }
}

// MARK: - 小程序

struct PocketMiniAppsPane: View {
    @ObservedObject private var events = WorkspaceEvents.shared
    @State private var apps: [MiniApp] = []
    @State private var idea = ""
    @State private var running: MiniApp? = nil
    @State private var renaming: MiniApp? = nil
    @State private var deleting: MiniApp? = nil
    @State private var showDelete = false

    var body: some View {
        List {
            Section {
                TextField("一句话做小程序，例如：记账本、番茄钟、背单词", text: $idea, axis: .vertical)
                    .lineLimit(1...3)
                Button {
                    let t = idea.trimmed
                    idea = ""
                    AppState.shared.startChat(with: "做一个离线小程序：\(t)，完成后用 miniapp_create 固定到工作台")
                } label: { Label("让智能体去做", systemImage: "wand.and.stars") }
                .disabled(idea.trimmed.isEmpty)
            } header: {
                Text("一句话做小程序")
            } footer: {
                Text("小程序是单个 HTML 文件，存在工作区 apps/ 里，完全离线运行（支持 WebAssembly）。")
            }
            Section("全部小程序（\(apps.count)）") {
                if apps.isEmpty { Text("还没有小程序").foregroundStyle(.secondary) }
                ForEach(apps) { app in
                    HStack(spacing: 12) {
                        Image(systemName: MiniApps.validIcon(app.icon))
                            .font(.title3)
                            .foregroundStyle(Color.accentColor)
                            .frame(width: 32)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(app.name)
                            Text(app.path).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                        }
                        Spacer()
                        Button {
                            MiniApps.setPinned(app, !app.pinned)
                        } label: {
                            Image(systemName: app.pinned ? "pin.fill" : "pin")
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel(app.pinned ? "取消固定" : "固定到工作台")
                        Button("打开") { running = app }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                    }
                    .contextMenu {
                        Button { renaming = app } label: { Label("重命名", systemImage: "pencil") }
                        Button {
                            PocketModel.shared.openInEditor(app.path)
                        } label: { Label("编辑源码", systemImage: "chevron.left.forwardslash.chevron.right") }
                        Button(role: .destructive) {
                            deleting = app
                            showDelete = true
                        } label: { Label("删除（移到回收站）", systemImage: "trash") }
                    }
                }
            }
        }
        .onAppear { reload() }
        .onChange(of: events.version) { _, _ in reload() }
        .fullScreenCover(item: $running) { app in MiniAppRunnerView(app: app) }
        .sheet(item: $renaming) { app in
            PocketRenameSheet(title: "重命名小程序", text: app.name) { MiniApps.rename(app, to: $0) }
        }
        .confirmationDialog("删除这个小程序？", isPresented: $showDelete, titleVisibility: .visible) {
            Button("删除（文件移到回收站）", role: .destructive) {
                if let d = deleting { MiniApps.delete(d) }
                deleting = nil
            }
            Button("取消", role: .cancel) { deleting = nil }
        }
    }

    private func reload() { apps = MiniApps.all() }
}
