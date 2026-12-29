import SwiftUI

// MARK: - Live run panel (bottom of the canvas)

struct WFRunLogPanel: View {
    @ObservedObject var runner: WorkflowRunner
    let onClose: () -> Void
    let onOpenHistory: () -> Void

    init(runner: WorkflowRunner, onClose: @escaping () -> Void, onOpenHistory: @escaping () -> Void) {
        self.runner = runner
        self.onClose = onClose
        self.onOpenHistory = onOpenHistory
    }

    var body: some View {
        VStack(spacing: 0) {
            Divider()
            HStack(spacing: 8) {
                if runner.isRunning {
                    ProgressView().scaleEffect(0.8)
                } else if let r = runner.run {
                    Circle().fill(r.statusColor).frame(width: 9, height: 9)
                }
                Text(headline)
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                Spacer()
                if runner.isRunning {
                    Button("停止") { runner.cancel() }
                        .font(.footnote.weight(.semibold))
                        .foregroundColor(.red)
                } else {
                    Button("记录") { onOpenHistory() }.font(.footnote)
                }
                Button { onClose() } label: { Image(systemName: "chevron.down.circle.fill").foregroundColor(.secondary) }
                    .accessibilityLabel("收起")
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(Color(.systemBackground))
            Divider()
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 8) {
                        if let r = runner.run {
                            ForEach(Array(r.steps.enumerated()), id: \.element.id) { pair in
                                WFStepRow(index: pair.offset, step: pair.element, compact: true)
                            }
                            if let e = r.error, !runner.isRunning {
                                Text("⚠️ " + e)
                                    .font(.footnote)
                                    .foregroundColor(.red)
                                    .textSelection(.enabled)
                            }
                            if !runner.isRunning && r.status == "ok" {
                                VStack(alignment: .leading, spacing: 6) {
                                    Text("最终输出").font(.caption.weight(.semibold)).foregroundColor(.secondary)
                                    WFOutputView(text: r.output)
                                }
                                .padding(10)
                                .background(RoundedRectangle(cornerRadius: 10).fill(Color.green.opacity(0.08)))
                            }
                        } else {
                            Text("点右上角 ▶︎ 运行，这里会实时显示每一步。")
                                .font(.footnote)
                                .foregroundColor(.secondary)
                        }
                        Color.clear.frame(height: 1).id("wf-bottom")
                    }
                    .padding(12)
                }
                .onChange(of: runner.run?.steps.count ?? 0) { _, _ in
                    withAnimation { proxy.scrollTo("wf-bottom", anchor: .bottom) }
                }
            }
            .background(Color(.systemGroupedBackground))
        }
    }

    private var headline: String {
        if runner.isRunning { return runner.statusText.isEmpty ? "运行中…" : runner.statusText }
        guard let r = runner.run else { return "运行面板" }
        return "\(r.statusLabel) · \(r.steps.count) 步"
    }
}

/// Renders plain text or a [[card_v1]] card.
struct WFOutputView: View {
    let text: String
    var body: some View {
        if let card = CardV1.parse(text) {
            CardView(card: card, onSend: { s in AppState.shared.startChat(with: s) })
        } else {
            Text(text.isEmpty ? "（空）" : text.truncated(6000))
                .font(.footnote)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

struct WFStepRow: View {
    let index: Int
    let step: WFStep
    var compact: Bool = false
    @State private var expanded = false

    init(index: Int, step: WFStep, compact: Bool = false) {
        self.index = index
        self.step = step
        self.compact = compact
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Image(systemName: step.ok ? "checkmark.circle.fill" : "xmark.circle.fill")
                    .foregroundColor(step.ok ? .green : .red)
                    .font(.system(size: 13))
                Text("\(index + 1). \(step.title)")
                    .font(.footnote.weight(.semibold))
                    .lineLimit(1)
                if let p = step.port {
                    Text("→ " + WFNodeType.portLabel(p))
                        .font(.caption2)
                        .foregroundColor(.orange)
                }
                if step.workspaceSnapshotId != nil {
                    Image(systemName: "camera.on.rectangle").font(.caption2).foregroundColor(.blue)
                }
                Spacer()
                Text("\(step.ms)ms").font(.caption2).foregroundColor(.secondary)
                if compact {
                    Button { expanded.toggle() } label: {
                        Image(systemName: expanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                            .frame(width: 26, height: 22)
                    }
                    .buttonStyle(.borderless)
                    .accessibilityLabel(expanded ? "收起" : "展开")
                }
            }
            if compact {
                if expanded {
                    WFOutputView(text: step.output)
                } else {
                    Text(step.output.replacingOccurrences(of: "\n", with: " "))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(2)
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 8).fill(Color(.secondarySystemGroupedBackground)))
        .contentShape(Rectangle())
    }
}

// MARK: - Run history (时光倒流)

struct WFRunHistoryView: View {
    let workflowId: String?
    @Environment(\.dismiss) private var dismiss
    @State private var runs: [WFRun] = []
    @State private var confirmClear = false

    init(workflowId: String?) {
        self.workflowId = workflowId
    }

    var body: some View {
        List {
            if runs.isEmpty {
                Text("还没有运行记录。运行一次工作流后，这里能看到每一步，并从任意一步重跑。")
                    .font(.footnote)
                    .foregroundColor(.secondary)
            }
            ForEach(runs) { r in
                NavigationLink(destination: WFRunDetailView(run: r)) {
                    VStack(alignment: .leading, spacing: 4) {
                        HStack {
                            Circle().fill(r.statusColor).frame(width: 8, height: 8)
                            Text(r.workflowName.isEmpty ? "工作流" : r.workflowName).font(.subheadline.weight(.semibold)).lineLimit(1)
                            Spacer()
                            Text(r.statusLabel).font(.caption).foregroundColor(r.statusColor)
                        }
                        Text("\(WFFormat.date(r.started)) · \(r.steps.count) 步" + (r.note.map { " · " + $0 } ?? ""))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                        if !r.output.isEmpty {
                            Text(r.output.replacingOccurrences(of: "\n", with: " "))
                                .font(.caption)
                                .foregroundColor(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .onDelete { idx in
                for i in idx { Store.shared.remove("wfrun", runs[i].id) }
                runs.remove(atOffsets: idx)
            }
        }
        .navigationTitle("运行记录")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            ToolbarItem(placement: .primaryAction) {
                Button("清空") { confirmClear = true }.disabled(runs.isEmpty)
            }
        }
        .confirmationDialog("清空运行记录", isPresented: $confirmClear, titleVisibility: .visible) {
            Button("删除这里的 \(runs.count) 条记录", role: .destructive) {
                for r in runs { Store.shared.remove("wfrun", r.id) }
                runs = []
            }
            Button("取消", role: .cancel) {}
        }
        .onAppear { runs = WFStore.runs(workflowId: workflowId) }
    }
}

struct WFRunDetailView: View {
    let run: WFRun
    @StateObject private var runner = WorkflowRunner()
    @State private var selected: WFStepPick? = nil
    @State private var message: String? = nil

    init(run: WFRun) {
        self.run = run
    }

    var body: some View {
        List {
            Section {
                LabeledContent("状态", value: run.statusLabel)
                LabeledContent("开始时间", value: WFFormat.date(run.started))
                if let n = run.note { Text(n).font(.caption).foregroundColor(.secondary) }
                if !run.input.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("输入").font(.caption).foregroundColor(.secondary)
                        Text(run.input.truncated(2000)).font(.footnote).textSelection(.enabled)
                    }
                }
                if let e = run.error {
                    Text("⚠️ " + e).font(.footnote).foregroundColor(.red).textSelection(.enabled)
                }
                if !run.output.isEmpty {
                    VStack(alignment: .leading, spacing: 4) {
                        Text("最终输出").font(.caption).foregroundColor(.secondary)
                        WFOutputView(text: run.output)
                    }
                }
            } header: {
                Text(run.workflowName)
            }

            Section {
                ForEach(Array(run.steps.enumerated()), id: \.element.id) { pair in
                    Button {
                        selected = WFStepPick(index: pair.offset)
                    } label: {
                        WFStepRow(index: pair.offset, step: pair.element)
                    }
                    .buttonStyle(.plain)
                }
            } header: {
                Text("步骤时间线（点一步：查看 / 重跑 / 回滚 / 分叉）")
            }

            if let nr = runner.run {
                Section {
                    HStack {
                        if runner.isRunning { ProgressView().scaleEffect(0.8) }
                        Text(runner.isRunning ? (runner.statusText.isEmpty ? "重跑中…" : runner.statusText) : "重跑\(nr.statusLabel)")
                            .font(.footnote.weight(.semibold))
                        Spacer()
                        if runner.isRunning {
                            Button("停止") { runner.cancel() }.foregroundColor(.red)
                        }
                    }
                    ForEach(Array(nr.steps.enumerated()), id: \.element.id) { pair in
                        WFStepRow(index: pair.offset, step: pair.element, compact: true)
                    }
                    if let e = nr.error, !runner.isRunning {
                        Text("⚠️ " + e).font(.footnote).foregroundColor(.red)
                    }
                    if !runner.isRunning && nr.status == "ok" {
                        WFOutputView(text: nr.output)
                    }
                } header: {
                    Text("重跑结果（已存为新的运行记录）")
                }
            }
        }
        .navigationTitle("运行详情")
        .navigationBarTitleDisplayMode(.inline)
        .sheet(item: $selected) { pick in
            WFStepSheet(run: run, index: pick.index,
                        onRerun: { i in rerun(i) },
                        onMessage: { m in message = m })
        }
        .alert("提示", isPresented: Binding(get: { message != nil }, set: { if !$0 { message = nil } })) {
            Button("好") { message = nil }
        } message: {
            Text(message ?? "")
        }
        .alert("人工确认", isPresented: Binding(get: { runner.approvalMessage != nil }, set: { _ in })) {
            Button("继续") { runner.answerApproval(true) }
            Button("终止", role: .destructive) { runner.answerApproval(false) }
        } message: {
            Text(runner.approvalMessage ?? "")
        }
    }

    private func rerun(_ i: Int) {
        guard let wf = WFStore.get(run.workflowId) else {
            message = "原工作流已经被删除，无法重跑。"
            return
        }
        if runner.isRunning { message = "正在重跑中，请先停止。"; return }
        runner.snapshotWrites = run.steps.contains { $0.workspaceSnapshotId != nil }
        runner.rerun(wf, from: run, stepIndex: i)
    }
}

struct WFStepPick: Identifiable {
    var index: Int
    var id: Int { index }
}

struct WFStepSheet: View {
    @Environment(\.dismiss) private var dismiss
    let run: WFRun
    let index: Int
    let onRerun: (Int) -> Void
    let onMessage: (String) -> Void
    @State private var confirmRestore = false
    @State private var showVars = false

    init(run: WFRun, index: Int, onRerun: @escaping (Int) -> Void, onMessage: @escaping (String) -> Void) {
        self.run = run
        self.index = index
        self.onRerun = onRerun
        self.onMessage = onMessage
    }

    private var step: WFStep { run.steps[index] }

    /// Nearest workspace snapshot taken at or after this step = workspace state before this step.
    private var snapshotId: String? {
        guard index < run.steps.count else { return nil }
        return run.steps[index...].first(where: { $0.workspaceSnapshotId != nil })?.workspaceSnapshotId
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    LabeledContent("节点", value: step.title)
                    LabeledContent("结果", value: step.ok ? "成功" : "失败")
                    LabeledContent("耗时", value: "\(step.ms) ms")
                    if let p = step.port { LabeledContent("走向端口", value: WFNodeType.portLabel(p)) }
                } header: {
                    Text("第 \(index + 1) 步")
                }
                Section {
                    Text(step.input.isEmpty ? "（空）" : step.input.truncated(8000))
                        .font(.footnote)
                        .textSelection(.enabled)
                } header: { Text("输入") }
                Section {
                    WFOutputView(text: step.output)
                } header: { Text("输出") }
                Section {
                    DisclosureGroup("这一步之后的变量", isExpanded: $showVars) {
                        Text(JSON.prettyArgs(step.vars).truncated(8000))
                            .font(.system(.caption, design: .monospaced))
                            .textSelection(.enabled)
                    }
                }
                Section {
                    Button {
                        dismiss()
                        onRerun(index)
                    } label: {
                        Label("从这一步重跑", systemImage: "arrow.counterclockwise")
                    }
                    Button {
                        if snapshotId == nil {
                            onMessage("这次运行在这一步及之后没有保存工作区快照。运行前打开“写入类节点前自动存工作区快照”即可使用回滚。")
                            dismiss()
                        } else {
                            confirmRestore = true
                        }
                    } label: {
                        Label("回滚工作区到这一步", systemImage: "clock.arrow.2.circlepath")
                    }
                    Button {
                        fork()
                    } label: {
                        Label("分叉成新工作流", systemImage: "arrow.triangle.branch")
                    }
                } header: {
                    Text("时光倒流")
                } footer: {
                    Text("重跑会恢复上一步结束时的变量，从这个节点继续执行，并存为新的运行记录。")
                }
            }
            .navigationTitle(step.title)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("关闭") { dismiss() } }
            }
            .confirmationDialog("回滚工作区", isPresented: $confirmRestore, titleVisibility: .visible) {
                Button("把工作区恢复到第 \(index + 1) 步之前", role: .destructive) {
                    if let sid = snapshotId {
                        let ok = Snapshots.restore(sid)
                        onMessage(ok ? "工作区已回滚到第 \(index + 1) 步之前。" : "回滚失败：快照可能已被删除。")
                    }
                    dismiss()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("当前工作区里之后的改动会被快照内容覆盖。")
            }
        }
    }

    private func fork() {
        guard let wf = WFStore.get(run.workflowId) else {
            onMessage("原工作流已经被删除，无法分叉。")
            dismiss()
            return
        }
        var f = WFStore.fork(wf, name: wf.name + "（第\(index + 1)步分叉）")
        if let i = f.nodes.firstIndex(where: { $0.type == .start }), !run.input.isEmpty {
            f.nodes[i].config["default"] = run.input
            WFStore.save(f)
        }
        onMessage("已创建新工作流「\(f.name)」，在 编排 列表里可以打开编辑。")
        dismiss()
    }
}
