import Foundation

struct ProviderPreset: Identifiable, Equatable {
    let id: String
    let name: String
    let kind: ProtocolKind
    let baseURL: String
    let defaultModels: [String]
    let needsKey: Bool
}

enum Presets {
    static let all: [ProviderPreset] = [
        ProviderPreset(id: "openai", name: "OpenAI", kind: .openai, baseURL: "https://api.openai.com/v1",
                       defaultModels: ["gpt-4.1", "gpt-4.1-mini", "gpt-4o-mini"], needsKey: true),
        ProviderPreset(id: "deepseek", name: "DeepSeek", kind: .openai, baseURL: "https://api.deepseek.com/v1",
                       defaultModels: ["deepseek-chat", "deepseek-reasoner"], needsKey: true),
        ProviderPreset(id: "siliconflow", name: "硅基流动", kind: .openai, baseURL: "https://api.siliconflow.cn/v1",
                       defaultModels: ["deepseek-ai/DeepSeek-V3", "Qwen/Qwen2.5-72B-Instruct"], needsKey: true),
        ProviderPreset(id: "zhipu", name: "智谱", kind: .openai, baseURL: "https://open.bigmodel.cn/api/paas/v4",
                       defaultModels: ["glm-4-flash", "glm-4-plus"], needsKey: true),
        ProviderPreset(id: "qwen", name: "通义千问", kind: .openai, baseURL: "https://dashscope.aliyuncs.com/compatible-mode/v1",
                       defaultModels: ["qwen-plus", "qwen-max", "qwen-turbo"], needsKey: true),
        ProviderPreset(id: "kimi", name: "Kimi", kind: .openai, baseURL: "https://api.moonshot.cn/v1",
                       defaultModels: ["moonshot-v1-32k", "moonshot-v1-8k"], needsKey: true),
        ProviderPreset(id: "openrouter", name: "OpenRouter", kind: .openai, baseURL: "https://openrouter.ai/api/v1",
                       defaultModels: ["openrouter/auto"], needsKey: true),
        ProviderPreset(id: "anthropic", name: "Claude", kind: .anthropic, baseURL: "https://api.anthropic.com",
                       defaultModels: ["claude-sonnet-4-5", "claude-haiku-4-5"], needsKey: true),
        ProviderPreset(id: "gemini", name: "Gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com",
                       defaultModels: ["gemini-2.5-flash", "gemini-2.5-pro"], needsKey: true),
        ProviderPreset(id: "ollama", name: "Ollama（局域网）", kind: .openai, baseURL: "http://192.168.1.10:11434/v1",
                       defaultModels: ["qwen2.5:7b", "llama3.1:8b"], needsKey: false),
        ProviderPreset(id: "lmstudio", name: "LM Studio（局域网）", kind: .openai, baseURL: "http://192.168.1.10:1234/v1",
                       defaultModels: [], needsKey: false),
        ProviderPreset(id: "custom", name: "自定义 / 中转", kind: .openai, baseURL: "",
                       defaultModels: [], needsKey: false),
        ProviderPreset(id: "apple", name: "苹果端侧（离线）", kind: .apple, baseURL: "on-device",
                       defaultModels: ["apple-on-device"], needsKey: false),
    ]

    static let openAIFamily = ["openai", "deepseek", "siliconflow", "zhipu", "qwen", "kimi", "custom"]

    static func byId(_ id: String) -> ProviderPreset? { all.first { $0.id == id } }
}

enum KeyDetection: Equatable {
    case exact(String)
    case choose([String])
    case local
    case empty

    var candidates: [String] {
        switch self {
        case .exact(let id): return [id]
        case .choose(let ids): return ids
        case .local: return ["ollama", "lmstudio", "custom"]
        case .empty: return Presets.all.map { $0.id }
        }
    }

    var hint: String {
        switch self {
        case .exact(let id): return "识别为：\(Presets.byId(id)?.name ?? id)"
        case .choose: return "这是通用格式的 Key，请点选是哪家的"
        case .local: return "没有 Key：按局域网模型处理"
        case .empty: return "粘贴 Key 后自动识别服务商"
        }
    }
}

enum KeyDetector {
    static func detect(key: String, baseURL: String = "") -> KeyDetection {
        let k = key.trimmed
        let u = baseURL.trimmed.lowercased()
        if k.isEmpty {
            return isLocal(u) ? .local : .empty
        }
        if k.hasPrefix("sk-ant-") { return .exact("anthropic") }
        if k.hasPrefix("AIza") { return .exact("gemini") }
        if k.hasPrefix("sk-or-") { return .exact("openrouter") }
        if k.hasPrefix("sk-") { return .choose(Presets.openAIFamily) }
        // Zhipu keys look like "<32 hex>.<secret>"
        let parts = k.split(separator: ".")
        if parts.count == 2, parts[0].count >= 24, parts[0].allSatisfy({ $0.isHexDigit }) {
            return .exact("zhipu")
        }
        return .choose(["custom"] + Presets.openAIFamily.filter { $0 != "custom" })
    }

    static func isLocal(_ url: String) -> Bool {
        let u = url.lowercased()
        guard u.hasPrefix("http://") else { return false }
        return u.contains("://192.168.") || u.contains("://10.") || u.contains("://127.0.0.1")
            || u.contains("://localhost") || u.contains(".local") || u.contains("://172.")
    }
}
