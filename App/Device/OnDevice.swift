import Foundation
import SwiftUI
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Phase 6: Apple on-device model (Foundation Models, iOS 26+). No network, no key, no tool calling.
enum OnDevice {
    static var statusText: String {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            return AppleLocal.statusText()
        }
        return "需要 iOS 26 及以上系统。"
        #else
        return "当前编译环境没有 Foundation Models 框架。"
        #endif
    }

    static var isAvailable: Bool {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) { return AppleLocal.available() }
        #endif
        return false
    }

    @MainActor
    static func install() {
        #if canImport(FoundationModels)
        if #available(iOS 26.0, *) {
            Gateway.localStreamer = { input, onEvent in
                try await AppleLocal.stream(input, onEvent: onEvent)
            }
            return
        }
        #endif
        Gateway.localStreamer = { _, _ in
            throw GatewayError.http(0, "端侧模型不可用：" + OnDevice.statusText)
        }
    }

    static func transcript(_ input: ChatRequestInput) -> String {
        var lines: [String] = []
        for m in input.messages.suffix(16) {
            switch m.role {
            case .user: lines.append("用户：" + m.text)
            case .assistant: if !m.text.isEmpty { lines.append("助手：" + m.text) }
            case .tool: lines.append("工具结果：" + m.text.prefix(1500))
            case .system: lines.append("系统：" + m.text)
            }
        }
        var s = lines.joined(separator: "\n\n")
        if s.count > 12000 { s = String(s.suffix(12000)) }
        return s + "\n\n助手："
    }
}

#if canImport(FoundationModels)
@available(iOS 26.0, *)
enum AppleLocal {
    static func available() -> Bool {
        if case .available = SystemLanguageModel.default.availability { return true }
        return false
    }

    static func statusText() -> String {
        switch SystemLanguageModel.default.availability {
        case .available:
            return "可用：苹果端侧模型已就绪（完全离线，免费，不需要 Key）。"
        case .unavailable(let reason):
            switch reason {
            case .deviceNotEligible:
                return "不可用：这台设备不支持 Apple 智能。"
            case .appleIntelligenceNotEnabled:
                return "不可用：请到 设置 → Apple 智能与 Siri 打开 Apple 智能（国行/中国大陆地区账号可能不提供）。"
            case .modelNotReady:
                return "暂不可用：模型还在下载或准备中，连上 WiFi 充电一会儿再试。"
            @unknown default:
                return "不可用：系统未提供端侧模型（地区、语言或设置限制）。"
            }
        @unknown default:
            return "不可用：未知状态。"
        }
    }

    @MainActor
    static func stream(_ input: ChatRequestInput, onEvent: @escaping @MainActor (StreamEvent) -> Void) async throws {
        guard available() else { throw GatewayError.http(0, statusText()) }
        let instr = String((input.system.isEmpty ? "你是一个乐于助人的中文助手。" : input.system).prefix(4000))
            + "\n注意：你是端侧小模型，无法调用工具，只根据对话直接回答。"
        let session = LanguageModelSession(instructions: instr)
        let prompt = OnDevice.transcript(input)
        var sent = ""
        do {
            let stream = session.streamResponse(to: prompt)
            for try await snap in stream {
                let full = snap.content
                if full.count > sent.count && full.hasPrefix(sent) {
                    onEvent(.text(String(full.dropFirst(sent.count))))
                } else if full != sent {
                    onEvent(.text(full))
                }
                sent = full
            }
        } catch {
            throw GatewayError.http(0, "端侧模型出错：\(error.localizedDescription)")
        }
        onEvent(.done("stop"))
    }
}
#endif

struct OnDeviceStatusView: View {
    @State private var status = OnDevice.statusText
    @State private var prompt = "用三句话介绍一下你自己。"
    @State private var output = ""
    @State private var running = false

    var body: some View {
        Form {
            Section("状态") {
                Text(status).font(.callout)
                Button("重新检测") { status = OnDevice.statusText }
            }
            Section("说明") {
                Text("苹果端侧模型在手机本地运行：不联网、不花钱、不需要 Key。它是小模型，适合简单问答、改写和总结，不能调用工具。iOS 26 起提供，需要支持 Apple 智能的机型并在设置里开启；部分地区不提供。")
                    .font(.footnote).foregroundStyle(.secondary)
                Button("添加为模型（苹果端侧）") { addProvider() }
                    .disabled(AppState.shared.providers.contains { $0.kind == .apple })
            }
            Section("试一试") {
                TextField("问题", text: $prompt, axis: .vertical)
                Button(running ? "生成中…" : "运行") { Task { await run() } }.disabled(running)
                if !output.isEmpty { Text(output).textSelection(.enabled) }
            }
        }
        .navigationTitle("端侧模型")
    }

    private func addProvider() {
        let p = ProviderConfig(name: "苹果端侧（离线）", preset: "apple", kind: .apple, baseURL: "on-device",
                               model: "apple-on-device", models: ["apple-on-device"])
        AppState.shared.save(p, key: nil)
    }

    @MainActor
    private func run() async {
        running = true; output = ""
        defer { running = false }
        let cfg = ProviderConfig(name: "apple", preset: "apple", kind: .apple, baseURL: "on-device", model: "apple-on-device")
        do {
            try await Gateway.stream(cfg: cfg, key: "", input: ChatRequestInput(model: "apple-on-device", system: "", messages: [ChatMessage(role: .user, text: prompt)], tools: [])) { ev in
                if case .text(let t) = ev { output += t }
            }
        } catch {
            output = "⚠️ " + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription)
        }
    }
}
