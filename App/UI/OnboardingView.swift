import SwiftUI
import UIKit

/// 1-Key onboarding: paste one key, the app figures out the provider, tests it and saves it.
struct OnboardingView: View {
    @EnvironmentObject var state: AppState
    @Environment(\.dismiss) var dismiss

    @State var key: String = ""
    @State var baseURL: String = ""
    @State var presetId: String = ""
    @State var name: String = ""
    @State var model: String = ""
    @State var models: [String] = []
    @State var testing = false
    @State var testMsg: String = ""
    @State var testOK = false

    var detection: KeyDetection { KeyDetector.detect(key: key, baseURL: baseURL) }
    var preset: ProviderPreset? { Presets.byId(presetId) }
    let keylessIds: [String] = ["apple", "ollama", "lmstudio"]

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("粘贴一个 API Key 就能开始")
                            .font(.headline)
                        Text("自动识别服务商、测试连接、拉取模型列表。密钥只存在本机钥匙串里。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.vertical, 4)
                    SecureField("API Key（sk-… / AIza… / sk-ant-…）", text: $key)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("Base URL（可选，中转/局域网填这里）", text: $baseURL)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Button {
                        if let s = UIPasteboard.general.string?.trimmed, !s.isEmpty {
                            if s.lowercased().hasPrefix("http") { baseURL = s } else { key = s }
                        }
                    } label: {
                        Label("从剪贴板粘贴", systemImage: "doc.on.clipboard")
                    }
                }

                Section {
                    Text(detection.hint)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    PresetChips(ids: detection.candidates, selected: presetId) { id in select(id) }
                } header: {
                    Text("服务商")
                }

                Section {
                    PresetChips(ids: keylessIds, selected: presetId) { id in select(id) }
                    Text("苹果端侧模型需要 iOS 26 且设备支持 Apple 智能；Ollama / LM Studio 需要同一 Wi‑Fi 下的电脑，把 Base URL 改成电脑的局域网地址。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } header: {
                    Text("不用密钥")
                }

                if let p = preset {
                    Section {
                        TextField("名称", text: $name)
                        if p.kind != .apple {
                            TextField("Base URL", text: $baseURL)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                                .keyboardType(.URL)
                        }
                        LabeledContent("协议", value: p.kind.label)
                        Button {
                            test()
                        } label: {
                            HStack {
                                Label("测试连接", systemImage: "bolt.horizontal.circle")
                                Spacer()
                                if testing { ProgressView() }
                            }
                        }
                        .disabled(testing || !canTest)
                        if !testMsg.isEmpty {
                            Text(testMsg)
                                .font(.footnote)
                                .foregroundStyle(testOK ? Color.green : Color.red)
                        }
                    } header: {
                        Text("连接")
                    }

                    Section {
                        if !models.isEmpty {
                            Picker("模型", selection: $model) {
                                ForEach(pickerModels, id: \.self) { m in
                                    Text(m).tag(m)
                                }
                            }
                            .pickerStyle(.navigationLink)
                        }
                        TextField("模型名（可手动填写）", text: $model)
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                    } header: {
                        Text("模型")
                    }

                    Section {
                        Button {
                            save()
                        } label: {
                            Text("保存并开始使用")
                                .frame(maxWidth: .infinity)
                                .fontWeight(.semibold)
                        }
                        .disabled(!canSave)
                        if p.needsKey && key.trimmed.isEmpty {
                            Text("这个服务商需要 API Key")
                                .font(.caption)
                                .foregroundStyle(.orange)
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("添加模型")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("跳过") { close() }
                }
            }
            .onChange(of: key) { _, _ in autoSelect() }
            .onChange(of: baseURL) { _, _ in
                if presetId.isEmpty { autoSelect() }
            }
        }
    }

    var pickerModels: [String] {
        var l = models
        if !model.isEmpty && !l.contains(model) { l.insert(model, at: 0) }
        return l
    }

    var canTest: Bool {
        guard let p = preset else { return false }
        if p.kind == .apple { return true }
        if p.needsKey && key.trimmed.isEmpty { return false }
        return !baseURL.trimmed.isEmpty
    }

    var canSave: Bool {
        guard let p = preset else { return false }
        if p.needsKey && key.trimmed.isEmpty { return false }
        if p.kind != .apple && baseURL.trimmed.isEmpty { return false }
        return !model.trimmed.isEmpty
    }

    func autoSelect() {
        if case .exact(let id) = detection, id != presetId {
            select(id)
        }
    }

    func select(_ id: String) {
        guard let p = Presets.byId(id) else { return }
        let oldPreset = preset
        presetId = id
        let cur = baseURL.trimmed
        let isPresetURL = Presets.all.contains(where: { $0.baseURL == cur })
        if cur.isEmpty || isPresetURL || p.kind == .apple || oldPreset?.kind == .apple {
            baseURL = p.baseURL
        }
        if name.trimmed.isEmpty || Presets.all.contains(where: { $0.name == name }) {
            name = p.name
        }
        models = p.defaultModels
        model = p.defaultModels.first ?? ""
        testMsg = ""
        testOK = false
    }

    func buildConfig() -> ProviderConfig? {
        guard let p = preset else { return nil }
        let n = name.trimmed.isEmpty ? p.name : name.trimmed
        return ProviderConfig(name: n, preset: p.id, kind: p.kind, baseURL: baseURL.trimmed,
                              model: model.trimmed, models: models)
    }

    func test() {
        guard let cfg = buildConfig(), let p = preset else { return }
        testing = true
        testMsg = ""
        let k = key.trimmed
        Task { @MainActor in
            do {
                let list = try await Gateway.fetchModels(cfg: cfg, key: k)
                if list.isEmpty {
                    models = p.defaultModels
                    testOK = true
                    testMsg = "连接成功，但没有返回模型列表，已使用预设模型。"
                } else {
                    models = list
                    testOK = true
                    testMsg = "连接成功，发现 \(list.count) 个模型。"
                }
                if model.trimmed.isEmpty || !models.contains(model) {
                    model = models.first ?? model
                }
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                testOK = false
                if !p.defaultModels.isEmpty {
                    if models.isEmpty { models = p.defaultModels }
                    testMsg = msg + "\n（拉取模型列表失败，已保留预设模型，可以直接保存试试。）"
                } else {
                    testMsg = msg
                }
            }
            testing = false
        }
    }

    func save() {
        guard let cfg = buildConfig() else { return }
        let k = key.trimmed
        state.save(cfg, key: k.isEmpty ? nil : k)
        state.setActive(cfg.id)
        key = ""
        close()
    }

    func close() {
        state.showOnboarding = false
        dismiss()
    }
}

struct PresetChips: View {
    let ids: [String]
    let selected: String
    let onSelect: (String) -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(ids, id: \.self) { id in
                    if let p = Presets.byId(id) {
                        Button {
                            onSelect(id)
                        } label: {
                            Text(p.name)
                                .font(.subheadline.weight(id == selected ? .semibold : .regular))
                                .padding(.horizontal, 12)
                                .padding(.vertical, 7)
                                .foregroundStyle(id == selected ? Color.white : Color.primary)
                                .background(id == selected ? Color.accentColor : Color(uiColor: .tertiarySystemFill))
                                .clipShape(Capsule())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
            .padding(.vertical, 2)
        }
    }
}
