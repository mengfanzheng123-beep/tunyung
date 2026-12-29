import SwiftUI

struct WFPortRef: Equatable {
    var node: String
    var port: String
}

// MARK: - Canvas editor

struct WorkflowEditorView: View {
    @State private var wf: Workflow
    @StateObject private var runner = WorkflowRunner()

    @State private var scale: CGFloat = 1
    @State private var baseScale: CGFloat = 1
    @State private var offset: CGSize = .zero
    @State private var baseOffset: CGSize = .zero
    @State private var viewSize: CGSize = CGSize(width: 390, height: 600)
    @State private var dragStart: [String: CGPoint] = [:]

    @State private var pending: WFPortRef? = nil
    @State private var inspecting: WFNode? = nil
    @State private var edgeTarget: WFEdge? = nil
    @State private var showEdgeMenu = false
    @State private var showPalette = false
    @State private var showRunSheet = false
    @State private var showHistory = false
    @State private var showInfo = false
    @State private var showLog = false
    @State private var runInput = ""
    @State private var snapshotWrites = false
    @State private var toast: String? = nil

    static let nodeW: CGFloat = 170
    static let nodeH: CGFloat = 60

    init(workflow: Workflow) {
        _wf = State(initialValue: workflow)
    }

    var body: some View {
        VStack(spacing: 0) {
            if let p = pending {
                HStack(spacing: 8) {
                    Image(systemName: "link")
                    Text(pendingText(p))
                        .font(.footnote)
                        .lineLimit(2)
                    Spacer(minLength: 0)
                    Button("取消") { pending = nil }.font(.footnote.weight(.semibold))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Color.accentColor.opacity(0.15))
            }
            GeometryReader { geo in
                ZStack(alignment: .topLeading) {
                    Color(.secondarySystemBackground)
                        .contentShape(Rectangle())
                        .onTapGesture { pending = nil }
                        .gesture(panGesture)
                    canvasContent
                        .scaleEffect(scale, anchor: .topLeading)
                        .offset(offset)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
                .clipped()
                .simultaneousGesture(magnifyGesture)
                .onAppear { viewSize = geo.size }
                .onChange(of: geo.size) { _, newSize in viewSize = newSize }
            }
            .overlay(alignment: .bottomTrailing) { zoomControls }
            .overlay(alignment: .bottomLeading) {
                Button { showPalette = true } label: {
                    Image(systemName: "plus")
                        .font(.system(size: 22, weight: .bold))
                        .foregroundColor(.white)
                        .frame(width: 52, height: 52)
                        .background(Circle().fill(Color.accentColor))
                        .shadow(radius: 3)
                }
                .padding(14)
                .accessibilityLabel("添加节点")
            }
            .overlay(alignment: .top) {
                if let t = toast {
                    Text(t)
                        .font(.footnote)
                        .padding(.horizontal, 14)
                        .padding(.vertical, 8)
                        .background(Capsule().fill(Color(.systemBackground)))
                        .shadow(radius: 3)
                        .padding(.top, 10)
                }
            }
            if showLog {
                WFRunLogPanel(runner: runner, onClose: { showLog = false }, onOpenHistory: { showHistory = true })
                    .frame(height: 300)
            }
        }
        .navigationTitle(wf.name)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if runner.isRunning {
                    Button { runner.cancel() } label: { Image(systemName: "stop.fill").foregroundColor(.red) }
                        .accessibilityLabel("停止")
                } else {
                    Button { showRunSheet = true } label: { Image(systemName: "play.fill") }
                        .accessibilityLabel("运行")
                }
                Menu {
                    Button { showPalette = true } label: { Label("添加节点", systemImage: "plus.square.on.square") }
                    Button { showLog.toggle() } label: { Label(showLog ? "隐藏运行面板" : "显示运行面板", systemImage: "list.bullet.rectangle") }
                    Button { showHistory = true } label: { Label("运行记录（时光倒流）", systemImage: "clock.arrow.circlepath") }
                    Button {
                        WFStore.autoLayout(&wf)
                        save()
                        offset = .zero; baseOffset = .zero
                    } label: { Label("自动整理布局", systemImage: "square.grid.3x1.below.line.grid.1x2") }
                    Button { showInfo = true } label: { Label("名称和说明", systemImage: "pencil") }
                    Button {
                        save()
                        let f = WFStore.fork(wf)
                        flash("已分叉为「\(f.name)」，在编排列表里")
                    } label: { Label("分叉成新工作流", systemImage: "arrow.triangle.branch") }
                } label: {
                    Image(systemName: "ellipsis.circle")
                }
            }
        }
        .sheet(item: $inspecting) { n in
            WFNodeInspector(node: n, workflow: wf,
                            onSave: { updated in applyNode(updated) },
                            onDelete: { deleteNode(n.id) },
                            onDeleteEdge: { eid in deleteEdge(eid) })
        }
        .sheet(isPresented: $showPalette) {
            WFPalette { t in addNode(t) }
        }
        .sheet(isPresented: $showRunSheet) { runSheet }
        .sheet(isPresented: $showHistory) {
            NavigationStack { WFRunHistoryView(workflowId: wf.id) }
        }
        .sheet(isPresented: $showInfo) {
            WFInfoSheet(name: wf.name, desc: wf.desc) { n, d in
                wf.name = n.trimmed.isEmpty ? wf.name : n.trimmed
                wf.desc = d
                save()
            }
        }
        .confirmationDialog("连线", isPresented: $showEdgeMenu, titleVisibility: .visible) {
            Button("删除这条连线", role: .destructive) {
                if let e = edgeTarget { deleteEdge(e.id) }
                edgeTarget = nil
            }
            Button("取消", role: .cancel) { edgeTarget = nil }
        } message: {
            Text(edgeDescription)
        }
        .alert("人工确认", isPresented: Binding(get: { runner.approvalMessage != nil }, set: { _ in })) {
            Button("继续") { runner.answerApproval(true) }
            Button("终止", role: .destructive) { runner.answerApproval(false) }
        } message: {
            Text(runner.approvalMessage ?? "")
        }
        .onDisappear { save() }
    }

    // MARK: canvas pieces

    private var canvasSize: CGSize {
        let mx = (wf.nodes.map { $0.x }.max() ?? 0) + 400
        let my = (wf.nodes.map { $0.y }.max() ?? 0) + 500
        return CGSize(width: max(mx, 1000), height: max(my, 1200))
    }

    private var lastStatus: [String: Bool] {
        var d: [String: Bool] = [:]
        for s in runner.run?.steps ?? [] { d[s.nodeId] = s.ok }
        return d
    }

    private var canvasContent: some View {
        let size = canvasSize
        let status = lastStatus
        return ZStack(alignment: .topLeading) {
            edgePath
                .stroke(Color.secondary.opacity(0.75), style: StrokeStyle(lineWidth: 2, lineCap: .round))
                .frame(width: size.width, height: size.height)
                .allowsHitTesting(false)
            ForEach(wf.edges) { e in
                edgeHandle(e)
            }
            ForEach(wf.nodes) { n in
                nodeView(n, status: status[n.id])
            }
        }
        .frame(width: size.width, height: size.height, alignment: .topLeading)
        .coordinateSpace(name: "wfcanvas")
    }

    private var edgePath: Path {
        var p = Path()
        for e in wf.edges {
            guard let a = outPoint(e), let b = inPoint(e.to) else { continue }
            let (c1, c2) = controls(a, b)
            p.move(to: a)
            p.addCurve(to: b, control1: c1, control2: c2)
        }
        return p
    }

    private func controls(_ a: CGPoint, _ b: CGPoint) -> (CGPoint, CGPoint) {
        let dy = max(40, abs(b.y - a.y) / 2)
        return (CGPoint(x: a.x, y: a.y + dy), CGPoint(x: b.x, y: b.y - dy))
    }

    private func outPoint(_ e: WFEdge) -> CGPoint? {
        guard let n = wf.node(e.from) else { return nil }
        let ports = n.type.outPorts(n.config)
        guard let i = ports.firstIndex(of: e.fromPort) else { return nil }
        let w = WorkflowEditorView.nodeW, h = WorkflowEditorView.nodeH
        let x = CGFloat(n.x) - w / 2 + w * CGFloat(i + 1) / CGFloat(ports.count + 1)
        return CGPoint(x: x, y: CGFloat(n.y) + h / 2)
    }

    private func inPoint(_ id: String) -> CGPoint? {
        guard let n = wf.node(id) else { return nil }
        return CGPoint(x: CGFloat(n.x), y: CGFloat(n.y) - WorkflowEditorView.nodeH / 2)
    }

    private func edgeHandle(_ e: WFEdge) -> some View {
        let a = outPoint(e) ?? .zero
        let b = inPoint(e.to) ?? .zero
        let (c1, c2) = controls(a, b)
        let mid = CGPoint(x: (a.x + 3 * c1.x + 3 * c2.x + b.x) / 8, y: (a.y + 3 * c1.y + 3 * c2.y + b.y) / 8)
        let label = WFNodeType.portLabel(e.fromPort)
        return Group {
            if outPoint(e) != nil && inPoint(e.to) != nil {
                Text(label.isEmpty ? "·" : label)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(Color(.systemBackground)))
                    .overlay(Capsule().stroke(Color.secondary.opacity(0.4), lineWidth: 1))
                    .frame(minWidth: 30, minHeight: 30)
                    .contentShape(Rectangle())
                    .onTapGesture {
                        edgeTarget = e
                        showEdgeMenu = true
                    }
                    .position(mid)
            }
        }
    }

    private func nodeView(_ n: WFNode, status: Bool?) -> some View {
        let running = runner.currentNodeId == n.id
        let ports = n.type.outPorts(n.config)
        let w = WorkflowEditorView.nodeW, h = WorkflowEditorView.nodeH
        let isPendingSource = pending?.node == n.id
        return HStack(spacing: 8) {
            Image(systemName: n.type.symbol)
                .font(.system(size: 14, weight: .semibold))
                .foregroundColor(.white)
                .frame(width: 30, height: 30)
                .background(RoundedRectangle(cornerRadius: 8).fill(n.type.color))
            VStack(alignment: .leading, spacing: 2) {
                Text(n.title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundColor(.primary)
                    .lineLimit(1)
                Text(n.type.label)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 0)
            if running {
                ProgressView().scaleEffect(0.7)
            } else if let ok = status {
                Image(systemName: ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(ok ? .green : .red)
                    .font(.system(size: 14))
            }
        }
        .padding(.horizontal, 10)
        .frame(width: w, height: h)
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.systemBackground)))
        .overlay(
            RoundedRectangle(cornerRadius: 12)
                .stroke(running ? Color.accentColor : (isPendingSource ? Color.accentColor.opacity(0.7) : n.type.color.opacity(0.55)),
                        lineWidth: running ? 3 : 1.5)
        )
        .shadow(color: Color.black.opacity(running ? 0.25 : 0.08), radius: running ? 8 : 3, x: 0, y: 1)
        .contentShape(Rectangle())
        .onTapGesture { tapNode(n) }
        .gesture(nodeDrag(n))
        .overlay(alignment: .topLeading) {
            ZStack(alignment: .topLeading) {
                if n.type.hasInput {
                    Circle()
                        .fill(Color(.systemBackground))
                        .overlay(Circle().stroke(Color.secondary, lineWidth: 2))
                        .frame(width: 12, height: 12)
                        .position(x: w / 2, y: 0)
                        .allowsHitTesting(false)
                }
                ForEach(Array(ports.enumerated()), id: \.offset) { pair in
                    portView(node: n, port: pair.element)
                        .position(x: w * CGFloat(pair.offset + 1) / CGFloat(ports.count + 1), y: h)
                }
            }
            .frame(width: w, height: h)
        }
        .position(x: CGFloat(n.x), y: CGFloat(n.y))
    }

    private func portView(node: WFNode, port: String) -> some View {
        let selected = pending == WFPortRef(node: node.id, port: port)
        let label = WFNodeType.portLabel(port)
        return VStack(spacing: 1) {
            Circle()
                .fill(selected ? Color.accentColor : node.type.color)
                .overlay(Circle().stroke(Color(.systemBackground), lineWidth: 2))
                .frame(width: selected ? 18 : 14, height: selected ? 18 : 14)
            if !label.isEmpty {
                Text(label)
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundColor(node.type.color)
                    .lineLimit(1)
                    .fixedSize()
            }
        }
        .frame(width: 34, height: label.isEmpty ? 30 : 40, alignment: .top)
        .offset(y: label.isEmpty ? 8 : 13)
        .contentShape(Rectangle())
        .onTapGesture {
            let ref = WFPortRef(node: node.id, port: port)
            pending = (pending == ref) ? nil : ref
        }
    }

    private func nodeDrag(_ n: WFNode) -> some Gesture {
        DragGesture(minimumDistance: 4, coordinateSpace: .named("wfcanvas"))
            .onChanged { v in
                if dragStart[n.id] == nil { dragStart[n.id] = CGPoint(x: CGFloat(n.x), y: CGFloat(n.y)) }
                guard let s = dragStart[n.id], let i = wf.nodes.firstIndex(where: { $0.id == n.id }) else { return }
                wf.nodes[i].x = Double(max(WorkflowEditorView.nodeW / 2 + 4, s.x + v.translation.width))
                wf.nodes[i].y = Double(max(WorkflowEditorView.nodeH / 2 + 8, s.y + v.translation.height))
            }
            .onEnded { _ in
                dragStart[n.id] = nil
                save()
            }
    }

    private var panGesture: some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { v in
                offset = CGSize(width: baseOffset.width + v.translation.width, height: baseOffset.height + v.translation.height)
            }
            .onEnded { _ in baseOffset = offset }
    }

    private var magnifyGesture: some Gesture {
        MagnificationGesture()
            .onChanged { v in scale = min(2.5, max(0.3, baseScale * v)) }
            .onEnded { _ in baseScale = scale }
    }

    private var zoomControls: some View {
        VStack(spacing: 0) {
            Button { setScale(scale * 1.2) } label: { Image(systemName: "plus.magnifyingglass").frame(width: 40, height: 38) }
            Divider().frame(width: 40)
            Button { setScale(1); offset = .zero; baseOffset = .zero } label: {
                Text("\(Int((scale * 100).rounded()))%").font(.caption2.weight(.semibold)).frame(width: 40, height: 30)
            }
            Divider().frame(width: 40)
            Button { setScale(scale / 1.2) } label: { Image(systemName: "minus.magnifyingglass").frame(width: 40, height: 38) }
        }
        .background(RoundedRectangle(cornerRadius: 12).fill(Color(.systemBackground)))
        .shadow(radius: 2)
        .padding(14)
    }

    private func setScale(_ s: CGFloat) {
        scale = min(2.5, max(0.3, s))
        baseScale = scale
    }

    private func pendingText(_ p: WFPortRef) -> String {
        let title = wf.node(p.node)?.title ?? ""
        let pl = WFNodeType.portLabel(p.port)
        let portPart = pl.isEmpty ? "" : "的“" + pl + "”端口"
        return "连线中：从「" + title + "」" + portPart + "出发，点目标节点完成"
    }

    private var edgeDescription: String {
        guard let e = edgeTarget else { return "" }
        let a = wf.node(e.from)?.title ?? "?"
        let b = wf.node(e.to)?.title ?? "?"
        let p = WFNodeType.portLabel(e.fromPort)
        let mid = p.isEmpty ? "" : "（" + p + "）"
        return "「" + a + "」" + mid + " → 「" + b + "」"
    }

    // MARK: run sheet

    private var runSheet: some View {
        NavigationStack {
            Form {
                Section {
                    TextEditor(text: $runInput)
                        .frame(minHeight: 120)
                } header: {
                    Text("运行输入")
                } footer: {
                    Text("留空则使用“开始”节点里的默认输入：" + (startDefault.isEmpty ? "（无）" : String(startDefault.prefix(60))))
                }
                Section {
                    Toggle("写入类节点前自动存工作区快照", isOn: $snapshotWrites)
                } footer: {
                    Text("在 写文件 / 工具 / 智能体 / Python 节点前保存快照，之后可在运行记录里“回滚工作区到这一步”。")
                }
                Section {
                    Button {
                        save()
                        runner.snapshotWrites = snapshotWrites
                        runner.start(wf, input: runInput)
                        showRunSheet = false
                        showLog = true
                    } label: {
                        Label("开始运行", systemImage: "play.fill").frame(maxWidth: .infinity)
                    }
                    .disabled(runner.isRunning)
                }
            }
            .navigationTitle("运行「\(wf.name)」")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { showRunSheet = false } }
            }
        }
    }

    private var startDefault: String {
        wf.nodes.first(where: { $0.type == .start })?.config["default"] ?? ""
    }

    // MARK: mutations

    private func save() { WFStore.save(wf) }

    private func flash(_ s: String) {
        toast = s
        Task { @MainActor in
            try? await Task.sleep(nanoseconds: 2_200_000_000)
            if toast == s { toast = nil }
        }
    }

    private func tapNode(_ n: WFNode) {
        if let p = pending {
            connect(p, to: n)
        } else {
            inspecting = n
        }
    }

    private func connect(_ p: WFPortRef, to n: WFNode) {
        defer { pending = nil }
        if p.node == n.id { flash("不能连到自己"); return }
        if !n.type.hasInput { flash("“开始”节点不能作为连线终点"); return }
        if wf.edges.contains(where: { $0.from == p.node && $0.fromPort == p.port && $0.to == n.id }) { flash("这条连线已经存在"); return }
        wf.edges.append(WFEdge(from: p.node, fromPort: p.port, to: n.id))
        save()
        flash("已连线")
    }

    private func addNode(_ t: WFNodeType) {
        if t == .start && wf.nodes.contains(where: { $0.type == .start }) {
            flash("一个工作流只能有一个“开始”节点")
            return
        }
        let cx = Double((viewSize.width / 2 - offset.width) / scale)
        let cy = Double((viewSize.height / 2 - offset.height) / scale)
        var node = WFNode(type: t, x: max(100, cx), y: max(50, cy))
        // avoid stacking exactly on top of another node
        var tries = 0
        while tries < 10 && wf.nodes.contains(where: { abs($0.x - node.x) < 30 && abs($0.y - node.y) < 30 }) {
            node.x += 24; node.y += 24; tries += 1
        }
        wf.nodes.append(node)
        save()
        flash("已添加「\(t.label)」。点上游节点的输出端口，再点它即可连线")
    }

    private func applyNode(_ updated: WFNode) {
        guard let i = wf.nodes.firstIndex(where: { $0.id == updated.id }) else { return }
        wf.nodes[i] = updated
        let ports = updated.type.outPorts(updated.config)
        wf.edges.removeAll { $0.from == updated.id && !ports.contains($0.fromPort) }
        save()
    }

    private func deleteNode(_ id: String) {
        wf.nodes.removeAll { $0.id == id }
        wf.edges.removeAll { $0.from == id || $0.to == id }
        if pending?.node == id { pending = nil }
        save()
    }

    private func deleteEdge(_ id: String) {
        wf.edges.removeAll { $0.id == id }
        save()
    }
}

// MARK: - Name / description sheet

struct WFInfoSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State var name: String
    @State var desc: String
    let onSave: (String, String) -> Void

    init(name: String, desc: String, onSave: @escaping (String, String) -> Void) {
        _name = State(initialValue: name)
        _desc = State(initialValue: desc)
        self.onSave = onSave
    }

    var body: some View {
        NavigationStack {
            Form {
                Section { TextField("名称", text: $name) } header: { Text("名称") }
                Section { TextEditor(text: $desc).frame(minHeight: 100) } header: { Text("说明") }
            }
            .navigationTitle("名称和说明")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) { Button("保存") { onSave(name, desc); dismiss() } }
            }
        }
    }
}

// MARK: - Node palette

struct WFPalette: View {
    @Environment(\.dismiss) private var dismiss
    let onPick: (WFNodeType) -> Void

    init(onPick: @escaping (WFNodeType) -> Void) {
        self.onPick = onPick
    }

    var body: some View {
        NavigationStack {
            List {
                ForEach(WFNodeType.groups, id: \.self) { g in
                    Section {
                        ForEach(WFNodeType.allCases.filter { $0.group == g }) { t in
                            Button {
                                onPick(t)
                                dismiss()
                            } label: {
                                HStack(spacing: 12) {
                                    Image(systemName: t.symbol)
                                        .font(.system(size: 15, weight: .semibold))
                                        .foregroundColor(.white)
                                        .frame(width: 32, height: 32)
                                        .background(RoundedRectangle(cornerRadius: 8).fill(t.color))
                                    VStack(alignment: .leading, spacing: 2) {
                                        Text(t.label).foregroundColor(.primary)
                                        Text(t.blurb).font(.caption).foregroundColor(.secondary)
                                    }
                                }
                            }
                        }
                    } header: {
                        Text(g)
                    }
                }
            }
            .navigationTitle("添加节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
        }
    }
}

// MARK: - Node inspector

struct WFNodeInspector: View {
    @Environment(\.dismiss) private var dismiss
    @State private var node: WFNode
    let workflow: Workflow
    let onSave: (WFNode) -> Void
    let onDelete: () -> Void
    let onDeleteEdge: (String) -> Void

    @State private var agents: [AgentProfile] = []
    @State private var toolNames: [String] = []
    @State private var toolDescs: [String: String] = [:]
    @State private var kbs: [KnowledgeBase] = []
    @State private var edges: [WFEdge] = []
    @State private var confirmDelete = false

    init(node: WFNode, workflow: Workflow, onSave: @escaping (WFNode) -> Void, onDelete: @escaping () -> Void,
         onDeleteEdge: @escaping (String) -> Void) {
        _node = State(initialValue: node)
        self.workflow = workflow
        self.onSave = onSave
        self.onDelete = onDelete
        self.onDeleteEdge = onDeleteEdge
        _edges = State(initialValue: workflow.edges.filter { $0.from == node.id || $0.to == node.id })
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    TextField("标题", text: $node.title)
                    LabeledContent("类型", value: node.type.label)
                    HStack {
                        Text("引用").foregroundColor(.secondary)
                        Spacer()
                        Text("{{\(node.id)}}")
                            .font(.system(.footnote, design: .monospaced))
                            .textSelection(.enabled)
                    }
                } header: {
                    Text("基本")
                } footer: {
                    Text(node.type.blurb)
                }

                if !node.type.fields.isEmpty {
                    Section {
                        ForEach(node.type.fields) { f in
                            fieldView(f)
                        }
                    } header: {
                        Text("配置")
                    } footer: {
                        Text("模板语法：{{input}} 上一步输出 · {{last}} 最近输出 · {{节点ID}} · {{节点ID.字段}} · 循环里 {{item}} {{index}}")
                    }
                }

                if !edges.isEmpty {
                    Section {
                        ForEach(edges) { e in
                            HStack {
                                Text(edgeText(e)).font(.footnote)
                                Spacer()
                                Button(role: .destructive) {
                                    onDeleteEdge(e.id)
                                    edges.removeAll { $0.id == e.id }
                                } label: {
                                    Image(systemName: "trash")
                                }
                                .buttonStyle(.borderless)
                            }
                        }
                    } header: {
                        Text("连线")
                    }
                }

                Section {
                    Button(role: .destructive) { confirmDelete = true } label: {
                        Label("删除这个节点", systemImage: "trash")
                    }
                }
            }
            .navigationTitle(node.type.label)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("取消") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onSave(node)
                        dismiss()
                    }
                }
            }
            .confirmationDialog("删除节点", isPresented: $confirmDelete, titleVisibility: .visible) {
                Button("删除「\(node.title)」和它的连线", role: .destructive) {
                    onDelete()
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            }
            .onAppear(perform: load)
        }
    }

    private func load() {
        agents = Store.shared.agents()
        let tools = ToolRegistry.tools(agent: Agents.current(), depth: 1)
        toolNames = tools.map { $0.spec.name }.sorted()
        var d: [String: String] = [:]
        for t in tools { d[t.spec.name] = t.spec.description }
        toolDescs = d
        kbs = Store.shared.list("kb", KnowledgeBase.self)
    }

    private func binding(_ key: String) -> Binding<String> {
        Binding(get: { node.config[key] ?? "" }, set: { node.config[key] = $0 })
    }

    private func edgeText(_ e: WFEdge) -> String {
        let a = workflow.node(e.from)?.title ?? "?"
        let b = workflow.node(e.to)?.title ?? "?"
        let p = WFNodeType.portLabel(e.fromPort)
        return a + (p.isEmpty ? "" : "（\(p)）") + " → " + b
    }

    @ViewBuilder
    private func fieldView(_ f: WFField) -> some View {
        switch f.kind {
        case .line, .number:
            VStack(alignment: .leading, spacing: 4) {
                Text(f.label).font(.caption).foregroundColor(.secondary)
                TextField(f.hint.isEmpty ? f.label : f.hint, text: binding(f.key))
                    .keyboardType(f.kind == .number ? .numbersAndPunctuation : .default)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }
        case .multiline, .code:
            VStack(alignment: .leading, spacing: 4) {
                Text(f.label).font(.caption).foregroundColor(.secondary)
                TextEditor(text: binding(f.key))
                    .font(f.kind == .code ? .system(.footnote, design: .monospaced) : .body)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(f.kind == .code)
                    .frame(minHeight: f.kind == .code ? 140 : 100)
                if !f.hint.isEmpty {
                    Text(f.hint).font(.caption2).foregroundColor(.secondary)
                }
            }
        case .agent:
            Picker(f.label, selection: binding(f.key)) {
                if !agents.contains(where: { $0.id == (node.config[f.key] ?? "") }) {
                    Text("当前智能体").tag(node.config[f.key] ?? "")
                }
                ForEach(agents) { a in
                    Text(a.name).tag(a.id)
                }
            }
        case .tool:
            VStack(alignment: .leading, spacing: 4) {
                Picker(f.label, selection: binding(f.key)) {
                    if !toolNames.contains(node.config[f.key] ?? "") {
                        Text("（未选择）").tag(node.config[f.key] ?? "")
                    }
                    ForEach(toolNames, id: \.self) { n in
                        Text(n).tag(n)
                    }
                }
                .pickerStyle(.navigationLink)
                if let d = toolDescs[node.config[f.key] ?? ""] {
                    Text(d).font(.caption2).foregroundColor(.secondary).lineLimit(4)
                }
            }
        case .kb:
            Picker(f.label, selection: binding(f.key)) {
                Text("全部知识库").tag("")
                ForEach(kbs) { k in
                    Text(k.name).tag(k.id)
                }
            }
        case .choice(let opts):
            Picker(f.label, selection: binding(f.key)) {
                if !opts.contains(node.config[f.key] ?? "") {
                    Text(node.config[f.key] ?? "").tag(node.config[f.key] ?? "")
                }
                ForEach(opts, id: \.self) { o in
                    Text(o).tag(o)
                }
            }
        }
    }
}
