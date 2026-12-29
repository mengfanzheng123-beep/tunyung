import Foundation

// MARK: - Basic chat types (pure Foundation, shared by app + unit tests)

enum Role: String, Codable {
    case system, user, assistant, tool
}

struct ToolCall: Codable, Hashable, Identifiable {
    var id: String
    var name: String
    var arguments: String
    /// Provider-specific opaque data that must be echoed back (e.g. Gemini thoughtSignature).
    var meta: String? = nil
}

struct ChatMessage: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var role: Role
    var text: String = ""
    var reasoning: String? = nil
    var toolCalls: [ToolCall]? = nil
    var toolCallId: String? = nil
    var toolName: String? = nil
    var isError: Bool = false
    var tokensIn: Int = 0
    var tokensOut: Int = 0
    var createdAt: Date = Date()
}

struct ToolSpec {
    var name: String
    var description: String
    var parameters: [String: Any]
}

enum StreamEvent: Equatable {
    case text(String)
    case reasoning(String)
    case toolCall(ToolCall)
    case usage(input: Int, output: Int)
    case done(String)
    case error(String)
}

enum ProtocolKind: String, Codable, CaseIterable {
    case openai, anthropic, gemini, apple

    var label: String {
        switch self {
        case .openai: return "OpenAI 兼容"
        case .anthropic: return "Anthropic"
        case .gemini: return "Gemini"
        case .apple: return "苹果端侧模型"
        }
    }
}

struct ProviderConfig: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String
    var preset: String
    var kind: ProtocolKind
    var baseURL: String
    var model: String
    var models: [String] = []
    /// Keychain account name. Empty = provider without key (LAN models).
    var keyRef: String = ""
    var headers: [String: String] = [:]
}

// MARK: - JSON helpers

enum JSON {
    static func string(_ obj: Any, pretty: Bool = false) -> String {
        guard JSONSerialization.isValidJSONObject(obj) else {
            if let s = obj as? String { return s }
            return "\(obj)"
        }
        var opts: JSONSerialization.WritingOptions = [.sortedKeys, .withoutEscapingSlashes]
        if pretty { opts.insert(.prettyPrinted) }
        guard let d = try? JSONSerialization.data(withJSONObject: obj, options: opts) else { return "{}" }
        return String(data: d, encoding: .utf8) ?? "{}"
    }

    static func object(_ s: String) -> Any? {
        guard let d = s.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: d, options: [.fragmentsAllowed])
    }

    static func dict(_ s: String) -> [String: Any] {
        return object(s) as? [String: Any] ?? [:]
    }

    static func prettyArgs(_ s: String) -> String {
        if let o = object(s), JSONSerialization.isValidJSONObject(o) { return string(o, pretty: true) }
        return s
    }
}

func intValue(_ a: Any?) -> Int {
    if let i = a as? Int { return i }
    if let d = a as? Double { return Int(d) }
    if let s = a as? String, let i = Int(s) { return i }
    return 0
}

extension String {
    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nilIfEmpty: String? { isEmpty ? nil : self }

    func truncated(_ n: Int) -> String {
        if count <= n { return self }
        return String(prefix(n)) + "\n…（已截断，共 \(count) 字符）"
    }
}

final class Ref<T> {
    var v: T
    init(_ v: T) { self.v = v }
}
