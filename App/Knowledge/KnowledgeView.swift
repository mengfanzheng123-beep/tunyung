import SwiftUI
import UIKit
import PhotosUI
import UniformTypeIdentifiers

// MARK: - KB list

struct KnowledgeView: View {
    @State private var kbs: [KnowledgeBase] = []
    @State private var newName = ""
    @State private var pendingDelete: KnowledgeBase? = nil
    @State private var showDeleteConfirm = false

    var body: some View {
        List {
            Section {
                HStack {
                    TextField("新知识库名称", text: $newName)
                        .textInputAutocapitalization(.never)
                        .submitLabel(.done)
                        .onSubmit { create() }
                    Button("新建") { create() }
                        .buttonStyle(.borderedProminent)
                }
            } footer: {
                Text("把 PDF、Word、Excel、图片、网页等资料放进知识库，智能体对话时会用 kb_search 检索它们。所有内容只存在本机。")
            }
            Section("我的知识库") {
                if kbs.isEmpty {
                    Text("还没有知识库，先在上面新建一个。").foregroundStyle(.secondary)
                }
                ForEach(kbs) { kb in
                    NavigationLink {
                        KBDetailView(kbId: kb.id)
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(kb.name).font(.headline)
                            Text("\(kb.docCount) 个文档 · \(kb.chunkCount) 个片段" + (kb.useEmbeddings ? " · 向量已开启" : ""))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                }
                .onDelete { idx in
                    if let i = idx.first, i < kbs.count {
                        pendingDelete = kbs[i]
                        showDeleteConfirm = true
                    }
                }
            }
            Section {
                NavigationLink {
                    MemoryView()
                } label: {
                    Label("长期记忆", systemImage: "brain.head.profile")
                }
            }
        }
        .navigationTitle("知识库")
        .onAppear { reload() }
        .confirmationDialog("删除知识库「\(pendingDelete?.name ?? "")」？里面的文档和片段会一起删除，不能恢复。",
                            isPresented: $showDeleteConfirm, titleVisibility: .visible) {
            Button("删除", role: .destructive) {
                if let kb = pendingDelete { KnowledgeStore.deleteKB(kb.id) }
                pendingDelete = nil
                reload()
            }
            Button("取消", role: .cancel) { pendingDelete = nil }
        }
    }

    private func reload() { kbs = KnowledgeStore.all() }

    private func create() {
        let n = newName.trimmed
        guard !n.isEmpty else { return }
        KnowledgeStore.create(name: n)
        newName = ""
        reload()
    }
}

// MARK: - KB detail model

@MainActor
final class KBDetailModel: ObservableObject {
    let kbId: String
    @Published var kb: KnowledgeBase?
    @Published var busy = false
    @Published var status = ""
    @Published var progress: Double? = nil
    @Published var message: String? = nil
    @Published var messageIsError = false
    @Published var hits: [KBHit] = []
    @Published var searched = false
    @Published var vecCount = 0
    @Published var embedModelText = ""

    init(kbId: String) {
        self.kbId = kbId
        reload()
        embedModelText = kb?.embedModel ?? ""
    }

    func reload() {
        kb = KnowledgeStore.get(kbId)
        vecCount = KnowledgeStore.vectorCount(kbId: kbId)
    }

    func report(_ text: String, error: Bool) {
        message = text
        messageIsError = error
    }

    func setUseEmbeddings(_ on: Bool) {
        guard var k = KnowledgeStore.get(kbId) else { return }
        k.useEmbeddings = on
        if on && (k.embedModel ?? "").trimmed.isEmpty {
            k.embedModel = KnowledgeStore.defaultEmbedModel()
            embedModelText = k.embedModel ?? ""
        }
        KnowledgeStore.save(k)
        reload()
        if on {
            if (k.embedModel ?? "").trimmed.isEmpty {
                report("当前服务商没有默认向量模型，请在下面填写模型名称后点「重建向量」。", error: true)
            } else if k.chunkCount > vecCount {
                report("已开启。点「重建向量」为已有片段生成向量（会调用当前模型服务的向量接口）。", error: false)
            }
        }
    }

    func saveEmbedModel() {
        guard var k = KnowledgeStore.get(kbId) else { return }
        let m = embedModelText.trimmed
        if (k.embedModel ?? "") == m { return }
        k.embedModel = m.isEmpty ? nil : m
        KnowledgeStore.save(k)
        reload()
    }

    func pageProgress(_ i: Int, _ n: Int, name: String) {
        guard n > 0 else { return }
        status = "正在解析「\(name)」第 \(i)/\(n) 页…"
        progress = Double(i) / Double(n)
    }

    private func begin(_ s: String) {
        busy = true
        status = s
        progress = nil
        message = nil
    }

    private func end() {
        busy = false
        status = ""
        progress = nil
        reload()
    }

    private func ingest(name: String, text: String) async -> String? {
        status = "正在切片入库「\(name)」…"
        let (doc, warn) = await KnowledgeStore.addDocument(kbId: kbId, name: name, text: text)
        if doc == nil { return "「\(name)」入库失败：" + (warn ?? "未知原因") }
        if let w = warn { return "「\(name)」已入库，但向量生成失败：" + w }
        return nil
    }

    func importFiles(_ urls: [URL]) async {
        guard !busy, !urls.isEmpty else { return }
        begin("准备导入 \(urls.count) 个文件…")
        var ok = 0
        var errors: [String] = []
        for (i, u) in urls.enumerated() {
            let name = u.lastPathComponent
            status = "正在读取「\(name)」（\(i + 1)/\(urls.count)）…"
            let scoped = u.startAccessingSecurityScopedResource()
            let data = try? Data(contentsOf: u)
            if scoped { u.stopAccessingSecurityScopedResource() }
            guard let d = data else { errors.append("「\(name)」无法读取"); continue }
            let model = self
            let result: (String, String?) = await Task.detached(priority: .userInitiated) { () -> (String, String?) in
                return KBExtract.extract(data: d, fileName: name, progress: { p, n in
                    Task { @MainActor in model.pageProgress(p, n, name: name) }
                })
            }.value
            progress = nil
            if let e = result.1 { errors.append("「\(name)」：" + e); continue }
            if let e = await ingest(name: name, text: result.0) { errors.append(e) }
            ok += 1
        }
        end()
        finish(ok: ok, errors: errors)
    }

    func importImages(_ images: [UIImage], label: String) async {
        guard !busy, !images.isEmpty else { return }
        begin("正在识别图片文字…")
        var ok = 0
        var errors: [String] = []
        let df = DateFormatter()
        df.locale = Locale(identifier: "zh_CN")
        df.dateFormat = "yyyy-MM-dd HH:mm:ss"
        for (i, img) in images.enumerated() {
            status = "正在识别第 \(i + 1)/\(images.count) 张…"
            progress = Double(i) / Double(images.count)
            let text: String = await Task.detached(priority: .userInitiated) { () -> String in
                return KBExtract.ocr(image: img)
            }.value
            if text.trimmed.isEmpty { errors.append("第 \(i + 1) 张图片没有识别出文字"); continue }
            let name = label + " " + df.string(from: Date()) + (images.count > 1 ? " #\(i + 1)" : "")
            if let e = await ingest(name: name, text: text) { errors.append(e) }
            ok += 1
        }
        end()
        finish(ok: ok, errors: errors)
    }

    func importPhotoItems(_ items: [PhotosPickerItem]) async {
        guard !busy, !items.isEmpty else { return }
        begin("正在读取照片…")
        var images: [UIImage] = []
        var failed = 0
        for item in items {
            if let d = try? await item.loadTransferable(type: Data.self), let img = UIImage(data: d) {
                images.append(img)
            } else {
                failed += 1
            }
        }
        busy = false
        if images.isEmpty {
            end()
            report("没能读取所选照片（\(failed) 张失败）", error: true)
            return
        }
        await importImages(images, label: "照片识别")
        if failed > 0 { report((message ?? "") + "\n另有 \(failed) 张照片读取失败。", error: true) }
    }

    func importText(title: String, text: String) async -> Bool {
        guard !busy else { return false }
        let body = text.trimmed
        guard !body.isEmpty else { report("内容为空", error: true); return false }
        begin("正在入库…")
        let name = title.trimmed.isEmpty ? String(body.prefix(16)) : title.trimmed
        let e = await ingest(name: name, text: body)
        end()
        finish(ok: e == nil || e?.contains("已入库") == true ? 1 : 0, errors: e.map { [$0] } ?? [])
        return e == nil || e?.contains("已入库") == true
    }

    func importWeb(_ urlString: String) async -> Bool {
        guard !busy else { return false }
        var s = urlString.trimmed
        if !s.lowercased().hasPrefix("http://") && !s.lowercased().hasPrefix("https://") { s = "https://" + s }
        guard let url = URL(string: s), url.host != nil else { report("网址无效", error: true); return false }
        begin("正在下载网页…")
        var req = URLRequest(url: url)
        req.timeoutInterval = 30
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 17_0 like Mac OS X) Tunyung/1.0", forHTTPHeaderField: "User-Agent")
        do {
            let result = try await URLSession.shared.data(for: req)
            let data = result.0
            let code = (result.1 as? HTTPURLResponse)?.statusCode ?? 0
            if code >= 400 {
                end()
                report("网页返回 HTTP \(code)，没有导入", error: true)
                return false
            }
            let raw = KBExtract.decodeText(data.prefix(5_000_000))
            var title = url.host ?? s
            if let m = KBExtract.matches("<title[^>]*>([\\s\\S]*?)</title>", in: String(raw.prefix(200_000))).first, m.count > 1 {
                let t = KBExtract.decodeEntities(m[1]).trimmed
                if !t.isEmpty { title = String(t.prefix(60)) }
            }
            let isHTML = raw.lowercased().contains("<html") || raw.lowercased().contains("<body") || raw.lowercased().contains("<div")
            let text = isHTML ? ToolKit.htmlToText(raw) : raw
            if text.trimmed.isEmpty {
                end()
                report("网页里没有提取到文字（可能需要登录或是动态渲染页面）", error: true)
                return false
            }
            let e = await ingest(name: title, text: "来源：\(url.absoluteString)\n\n" + text)
            end()
            let ok = e == nil || e?.contains("已入库") == true
            finish(ok: ok ? 1 : 0, errors: e.map { [$0] } ?? [])
            return ok
        } catch {
            end()
            report("下载失败：" + error.localizedDescription, error: true)
            return false
        }
    }

    private func finish(ok: Int, errors: [String]) {
        if errors.isEmpty {
            report(ok > 0 ? "已导入 \(ok) 个文档。" : "没有导入任何内容。", error: ok == 0)
        } else {
            report((ok > 0 ? "已导入 \(ok) 个文档。\n" : "") + errors.joined(separator: "\n"), error: true)
        }
    }

    func rebuildVectors() async {
        guard !busy else { return }
        saveEmbedModel()
        guard let k = KnowledgeStore.get(kbId) else { return }
        if (k.embedModel ?? "").trimmed.isEmpty { report("请先填写向量模型名称", error: true); return }
        if !k.useEmbeddings {
            var k2 = k
            k2.useEmbeddings = true
            KnowledgeStore.save(k2)
        }
        begin("正在生成向量…")
        let model = self
        let err = await KnowledgeStore.rebuildVectors(kbId: kbId) { done, total in
            model.status = "正在生成向量 \(done)/\(total)…"
            model.progress = total > 0 ? Double(done) / Double(total) : nil
        }
        end()
        if let e = err { report(e, error: true) } else { report("向量已重建：\(vecCount) 个片段。", error: false) }
    }

    func deleteDoc(_ id: String) {
        KnowledgeStore.deleteDoc(kbId: kbId, docId: id)
        reload()
    }

    func runSearch(_ q: String) async {
        let query = q.trimmed
        guard !query.isEmpty else { return }
        hits = await KnowledgeStore.search(query: query, kbId: kbId, limit: 8)
        searched = true
    }
}

// MARK: - KB detail view

struct KBDetailView: View {
    @StateObject private var model: KBDetailModel
    @State private var showFiles = false
    @State private var showPhotos = false
    @State private var photoItems: [PhotosPickerItem] = []
    @State private var showCamera = false
    @State private var showPaste = false
    @State private var showWeb = false
    @State private var testQuery = ""
    @State private var previewDoc: KBDocBox? = nil

    init(kbId: String) {
        _model = StateObject(wrappedValue: KBDetailModel(kbId: kbId))
    }

    static var importTypes: [UTType] {
        var t: [UTType] = [.pdf, .plainText, .text, .commaSeparatedText, .json, .html, .image, .xml]
        let extra: [UTType?] = [UTType(filenameExtension: "md"), UTType(filenameExtension: "markdown"),
                                UTType("org.openxmlformats.wordprocessingml.document"),
                                UTType("org.openxmlformats.spreadsheetml.sheet"),
                                UTType(filenameExtension: "docx"), UTType(filenameExtension: "xlsx"),
                                UTType(filenameExtension: "tsv")]
        for e in extra { if let u = e, !t.contains(u) { t.append(u) } }
        return t
    }

    var body: some View {
        List {
            statusSection
            docsSection
            vectorSection
            searchSection
        }
        .navigationTitle(model.kb?.name ?? "知识库")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) { importMenu }
        }
        .fileImporter(isPresented: $showFiles, allowedContentTypes: KBDetailView.importTypes, allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                Task { await model.importFiles(urls) }
            case .failure(let e):
                model.report("选择文件失败：" + e.localizedDescription, error: true)
            }
        }
        .photosPicker(isPresented: $showPhotos, selection: $photoItems, maxSelectionCount: 10, matching: .images)
        .onChange(of: photoItems) { _, items in
            guard !items.isEmpty else { return }
            let picked = items
            photoItems = []
            Task { await model.importPhotoItems(picked) }
        }
        .fullScreenCover(isPresented: $showCamera) {
            KBCameraPicker(onImage: { img in
                showCamera = false
                Task { await model.importImages([img], label: "拍照识别") }
            }, onCancel: {
                showCamera = false
            })
            .ignoresSafeArea()
        }
        .sheet(isPresented: $showPaste) {
            KBPasteSheet(model: model)
        }
        .sheet(isPresented: $showWeb) {
            KBWebSheet(model: model)
        }
        .sheet(item: $previewDoc) { box in
            KBDocPreview(kbId: model.kbId, doc: box.doc)
        }
        .onAppear { model.reload() }
    }

    private var importMenu: some View {
        Menu {
            Button { showFiles = true } label: { Label("文件（PDF/Word/Excel/文本/图片）", systemImage: "doc") }
            Button { showPhotos = true } label: { Label("照片（识别文字）", systemImage: "photo.on.rectangle") }
            Button {
                if UIImagePickerController.isSourceTypeAvailable(.camera) {
                    showCamera = true
                } else {
                    model.report("这台设备没有可用的相机，无法拍照识别。", error: true)
                }
            } label: { Label("拍照识别入库", systemImage: "camera") }
            Button { showPaste = true } label: { Label("粘贴文本", systemImage: "doc.on.clipboard") }
            Button { showWeb = true } label: { Label("网页导入", systemImage: "globe") }
        } label: {
            Label("导入", systemImage: "plus")
        }
        .disabled(model.busy)
    }

    @ViewBuilder
    private var statusSection: some View {
        if model.busy || model.message != nil {
            Section {
                if model.busy {
                    VStack(alignment: .leading, spacing: 6) {
                        HStack(spacing: 8) {
                            ProgressView()
                            Text(model.status).font(.subheadline)
                        }
                        if let p = model.progress {
                            ProgressView(value: min(max(p, 0), 1))
                        }
                    }
                }
                if let m = model.message, !model.busy {
                    HStack(alignment: .top) {
                        Image(systemName: model.messageIsError ? "exclamationmark.triangle" : "checkmark.circle")
                            .foregroundStyle(model.messageIsError ? Color.orange : Color.green)
                        Text(m).font(.subheadline)
                        Spacer()
                        Button {
                            model.message = nil
                        } label: {
                            Image(systemName: "xmark").font(.caption)
                        }
                        .buttonStyle(.borderless)
                    }
                }
            }
        }
    }

    private var docsSection: some View {
        Section {
            let docs = model.kb?.docs ?? []
            if docs.isEmpty {
                Text("还没有文档。点右上角「导入」添加文件、照片、拍照、粘贴文本或网页。")
                    .foregroundStyle(.secondary)
            }
            ForEach(Array(docs.reversed())) { d in
                Button {
                    previewDoc = KBDocBox(doc: d)
                } label: {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(d.name).foregroundStyle(.primary).lineLimit(2)
                        Text("\(d.chars) 字 · " + d.added.formatted(date: .abbreviated, time: .shortened))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                }
                .swipeActions {
                    Button(role: .destructive) {
                        model.deleteDoc(d.id)
                    } label: {
                        Label("删除", systemImage: "trash")
                    }
                }
            }
        } header: {
            Text("文档（\(model.kb?.docCount ?? 0)）· 片段 \(model.kb?.chunkCount ?? 0)")
        }
    }

    private var vectorSection: some View {
        Section {
            Toggle("语义向量检索", isOn: Binding(get: { model.kb?.useEmbeddings ?? false },
                                           set: { model.setUseEmbeddings($0) }))
            HStack {
                Text("向量模型").foregroundStyle(.secondary)
                TextField("如 text-embedding-3-small", text: $model.embedModelText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .multilineTextAlignment(.trailing)
                    .submitLabel(.done)
                    .onSubmit { model.saveEmbedModel() }
                    .onChange(of: model.embedModelText) { _, _ in model.saveEmbedModel() }
            }
            Button {
                Task { await model.rebuildVectors() }
            } label: {
                Label("重建向量", systemImage: "arrow.triangle.2.circlepath")
            }
            .disabled(model.busy || (model.kb?.chunkCount ?? 0) == 0)
        } header: {
            Text("向量（已生成 \(model.vecCount)/\(model.kb?.chunkCount ?? 0)）")
        } footer: {
            Text("开启后用当前模型服务的向量接口（OpenAI 兼容 /embeddings 或 Gemini）生成向量，与关键词检索混合排序。关闭或失败时只用关键词检索。")
        }
    }

    private var searchSection: some View {
        Section("检索测试") {
            HStack {
                TextField("输入问题试试检索效果", text: $testQuery)
                    .submitLabel(.search)
                    .onSubmit { Task { await model.runSearch(testQuery) } }
                Button("检索") { Task { await model.runSearch(testQuery) } }
                    .disabled(testQuery.trimmed.isEmpty)
            }
            if model.searched && model.hits.isEmpty {
                Text("没有找到相关片段").foregroundStyle(.secondary)
            }
            ForEach(Array(model.hits.enumerated()), id: \.offset) { pair in
                VStack(alignment: .leading, spacing: 4) {
                    HStack {
                        Text("#\(pair.offset + 1) \(pair.element.docName)").font(.caption.bold()).lineLimit(1)
                        Spacer()
                        Text(String(format: "%.4f", pair.element.score)).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                    }
                    Text(pair.element.text).font(.caption).lineLimit(6).textSelection(.enabled)
                }
            }
        }
    }
}

struct KBDocBox: Identifiable {
    var doc: KBDoc
    var id: String { doc.id }
}

// MARK: - Doc preview

struct KBDocPreview: View {
    let kbId: String
    let doc: KBDoc
    @Environment(\.dismiss) private var dismiss
    @State private var chunks: [String] = []

    var body: some View {
        NavigationStack {
            List {
                Section("共 \(chunks.count) 个片段 · \(doc.chars) 字") {
                    ForEach(Array(chunks.enumerated()), id: \.offset) { pair in
                        VStack(alignment: .leading, spacing: 4) {
                            Text("片段 \(pair.offset + 1)").font(.caption.bold()).foregroundStyle(.secondary)
                            Text(pair.element).font(.callout).textSelection(.enabled)
                        }
                    }
                }
            }
            .navigationTitle(doc.name)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
            .onAppear { chunks = KnowledgeStore.chunks(kbId: kbId, docId: doc.id) }
        }
    }
}

// MARK: - Paste sheet

struct KBPasteSheet: View {
    @ObservedObject var model: KBDetailModel
    @Environment(\.dismiss) private var dismiss
    @State private var title = ""
    @State private var text = ""

    var body: some View {
        NavigationStack {
            Form {
                Section("标题（可空）") {
                    TextField("文档标题", text: $title)
                }
                Section {
                    TextEditor(text: $text).frame(minHeight: 220)
                    Button {
                        if let s = UIPasteboard.general.string { text = text.isEmpty ? s : text + "\n" + s }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("正文")
                } footer: {
                    Text("\(text.count) 字")
                }
            }
            .navigationTitle("粘贴文本")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("入库") {
                        let t = title
                        let body = text
                        dismiss()
                        Task { _ = await model.importText(title: t, text: body) }
                    }
                    .disabled(text.trimmed.isEmpty || model.busy)
                }
            }
        }
    }
}

// MARK: - Web sheet

struct KBWebSheet: View {
    @ObservedObject var model: KBDetailModel
    @Environment(\.dismiss) private var dismiss
    @State private var url = ""

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("https://…", text: $url)
                        .keyboardType(.URL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button {
                        if let s = UIPasteboard.general.string { url = s.trimmed }
                    } label: {
                        Label("粘贴网址", systemImage: "doc.on.clipboard")
                    }
                } header: {
                    Text("网页地址")
                } footer: {
                    Text("会下载网页并提取正文文字入库。需要登录或纯 JS 渲染的页面可能提取不到内容。")
                }
            }
            .navigationTitle("网页导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        let u = url
                        dismiss()
                        Task { _ = await model.importWeb(u) }
                    }
                    .disabled(url.trimmed.isEmpty || model.busy)
                }
            }
        }
    }
}

// MARK: - Camera

struct KBCameraPicker: UIViewControllerRepresentable {
    var onImage: (UIImage) -> Void
    var onCancel: () -> Void

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIViewController(context: Context) -> UIImagePickerController {
        let p = UIImagePickerController()
        if UIImagePickerController.isSourceTypeAvailable(.camera) {
            p.sourceType = .camera
        }
        p.delegate = context.coordinator
        return p
    }

    func updateUIViewController(_ uiViewController: UIImagePickerController, context: Context) {}

    final class Coordinator: NSObject, UIImagePickerControllerDelegate, UINavigationControllerDelegate {
        let parent: KBCameraPicker
        init(_ parent: KBCameraPicker) { self.parent = parent }

        func imagePickerController(_ picker: UIImagePickerController, didFinishPickingMediaWithInfo info: [UIImagePickerController.InfoKey: Any]) {
            if let img = info[.originalImage] as? UIImage {
                parent.onImage(img)
            } else {
                parent.onCancel()
            }
        }

        func imagePickerControllerDidCancel(_ picker: UIImagePickerController) {
            parent.onCancel()
        }
    }
}
