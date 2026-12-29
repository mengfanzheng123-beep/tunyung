import Foundation
import SwiftUI

struct EvalResult: Codable, Identifiable {
    var id: String = UUID().uuidString
    var providerName: String
    var model: String
    var output: String = ""
    var firstTokenMs: Int = 0
    var totalMs: Int = 0
    var tokensIn: Int = 0
    var tokensOut: Int = 0
    var error: String? = nil
    var score: Int = 0   // user rating 0-5
}

struct EvalRun: Codable, Identifiable {
    var id: String = UUID().uuidString
    var prompt: String
    var created: Date = Date()
    var results: [EvalResult]
}

struct EvalLane: Identifiable, Equatable {
    var id = UUID().uuidString
    var providerId: String
    var model: String
}

@MainActor
final class EvalBench: ObservableObject {
    @Published var lanes: [EvalLane] = []
    @Published var prompt = "用 100 字解释什么是量子纠缠，并举一个生活中的类比。"
    @Published var system = ""
    @Published var current: EvalRun? = nil
    @Published var running = false
    @Published var history: [EvalRun] = []

    init() {
        let ps = AppState.shared.providers
        lanes = ps.prefix(2).map { EvalLane(providerId: $0.id, model: $0.model) }
        history = Store.shared.list("eval", EvalRun.self)
    }

    func run() async {
        let ps = AppState.shared.providers
        let picked = lanes.compactMap { lane -> (EvalLane, ProviderConfig)? in
            guard var p = ps.first(where: { $0.id == lane.providerId }) else { return nil }
            if !lane.model.trimmed.isEmpty { p.model = lane.model.trimmed }
            return (lane, p)
        }
        guard !picked.isEmpty, !prompt.trimmed.isEmpty else { return }
        running = true
        var run = EvalRun(prompt: prompt, results: picked.map { EvalResult(providerName: $0.1.name, model: $0.1.model) })
        current = run
        await withTaskGroup(of: Void.self) { group in
            for (idx, pair) in picked.enumerated() {
                let cfg = pair.1
                group.addTask { @MainActor in
                    let t0 = Date()
                    let first = Ref(0)
                    let key = Vault.get(cfg.keyRef) ?? ""
                    let input = ChatRequestInput(model: cfg.model, system: self.system,
                                                 messages: [ChatMessage(role: .user, text: self.prompt)], tools: [])
                    do {
                        try await Gateway.stream(cfg: cfg, key: key, input: input) { ev in
                            guard var cur = self.current, idx < cur.results.count else { return }
                            switch ev {
                            case .text(let t):
                                if first.v == 0 { first.v = Int(Date().timeIntervalSince(t0) * 1000); cur.results[idx].firstTokenMs = first.v }
                                cur.results[idx].output += t
                            case .usage(let i, let o):
                                cur.results[idx].tokensIn = i; cur.results[idx].tokensOut = o
                            case .error(let e):
                                cur.results[idx].error = e
                            default: break
                            }
                            self.current = cur
                        }
                    } catch {
                        if var cur = self.current, idx < cur.results.count {
                            cur.results[idx].error = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                            self.current = cur
                        }
                    }
                    if var cur = self.current, idx < cur.results.count {
                        cur.results[idx].totalMs = Int(Date().timeIntervalSince(t0) * 1000)
                        self.current = cur
                    }
                }
            }
        }
        if let c = current { run = c }
        Store.shared.put("eval", run.id, run)
        history = Store.shared.list("eval", EvalRun.self)
        running = false
    }

    func rate(_ idx: Int, _ score: Int) {
        guard var c = current, idx < c.results.count else { return }
        c.results[idx].score = score
        current = c
        Store.shared.put("eval", c.id, c)
        history = Store.shared.list("eval", EvalRun.self)
    }
}

struct EvalBenchView: View {
    @StateObject private var bench = EvalBench()
    @ObservedObject private var app = AppState.shared

    var body: some View {
        List {
            Section("题目") {
                TextField("要测试的问题", text: $bench.prompt, axis: .vertical).lineLimit(2...6)
                TextField("系统提示（可空）", text: $bench.system, axis: .vertical).lineLimit(1...3)
            }
            Section {
                ForEach($bench.lanes) { $lane in
                    VStack(alignment: .leading, spacing: 6) {
                        Picker("服务商", selection: $lane.providerId) {
                            ForEach(app.providers) { p in Text(p.name).tag(p.id) }
                        }
                        .onChange(of: lane.providerId) { _, newValue in
                            lane.model = app.providers.first(where: { $0.id == newValue })?.model ?? ""
                        }
                        TextField("模型名", text: $lane.model)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .font(.callout.monospaced())
                    }
                }
                .onDelete { bench.lanes.remove(atOffsets: $0) }
                if bench.lanes.count < 4, let first = app.providers.first {
                    Button { bench.lanes.append(EvalLane(providerId: first.id, model: first.model)) } label: {
                        Label("加一个对比模型", systemImage: "plus")
                    }
                }
            } header: { Text("参赛模型（最多 4 个，同时跑）") }
            Section {
                Button {
                    Task { await bench.run() }
                } label: {
                    HStack { Spacer(); Text(bench.running ? "比赛中…" : "开始对比").bold(); Spacer() }
                }
                .disabled(bench.running || bench.lanes.isEmpty || app.providers.isEmpty)
                if app.providers.isEmpty { Text("先在 资源→模型与密钥 添加模型").font(.footnote).foregroundStyle(.secondary) }
            }
            if let run = bench.current {
                Section("结果") {
                    ScrollView(.horizontal) {
                        HStack(alignment: .top, spacing: 12) {
                            ForEach(Array(run.results.enumerated()), id: \.element.id) { idx, r in
                                resultCard(idx, r)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            }
            if !bench.history.isEmpty {
                Section("历史") {
                    ForEach(bench.history.prefix(30)) { h in
                        Button { bench.current = h; bench.prompt = h.prompt } label: {
                            VStack(alignment: .leading) {
                                Text(h.prompt).lineLimit(1)
                                Text(h.results.map { "\($0.model) \($0.totalMs)ms" }.joined(separator: " · "))
                                    .font(.caption).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                    }
                    .onDelete { idx in
                        for i in idx { Store.shared.remove("eval", bench.history[i].id) }
                        bench.history = Store.shared.list("eval", EvalRun.self)
                    }
                }
            }
        }
        .scrollDismissesKeyboard(.interactively)
        .navigationTitle("评测台")
    }

    private func resultCard(_ idx: Int, _ r: EvalResult) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(r.model).font(.headline).lineLimit(1)
            Text(r.providerName).font(.caption).foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Label("\(r.firstTokenMs)ms", systemImage: "bolt").font(.caption2)
                Label("\(r.totalMs)ms", systemImage: "timer").font(.caption2)
                Label("\(r.tokensOut)", systemImage: "number").font(.caption2)
            }
            .foregroundStyle(.secondary)
            Divider()
            if let e = r.error {
                Text("⚠️ " + e).font(.caption).foregroundStyle(.red)
            }
            ScrollView {
                Text(r.output.isEmpty ? (bench.running ? "等待输出…" : "（无输出）") : r.output)
                    .font(.callout).textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 260)
            HStack {
                ForEach(1...5, id: \.self) { s in
                    Image(systemName: s <= r.score ? "star.fill" : "star")
                        .foregroundStyle(.yellow)
                        .onTapGesture { bench.rate(idx, s) }
                }
            }
        }
        .padding(12)
        .frame(width: 260)
        .background(RoundedRectangle(cornerRadius: 14).fill(Color(.secondarySystemBackground)))
    }
}
