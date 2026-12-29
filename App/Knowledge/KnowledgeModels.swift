import Foundation

// MARK: - Knowledge base models (stored as generic object kind "kb")

struct KBDoc: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var chars: Int
    var added: Date
}

struct KnowledgeBase: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var docCount: Int
    var chunkCount: Int
    var embedModel: String?
    var useEmbeddings: Bool
    var docs: [KBDoc]
    var created: Date

    init(id: String = UUID().uuidString, name: String) {
        self.id = id
        self.name = name
        self.docCount = 0
        self.chunkCount = 0
        self.embedModel = nil
        self.useEmbeddings = false
        self.docs = []
        self.created = Date()
    }
}

struct KBHit {
    var docName: String
    var text: String
    var score: Double
    var kbId: String = ""
    var chunkId: String = ""
}

// MARK: - Memory

struct MemoryItem: Identifiable, Equatable {
    var id: String
    var text: String
    var tags: String
    var created: Date
}

// MARK: - Cards

struct CardField: Codable, Equatable {
    var label: String
    var value: String
}

struct CardButton: Codable, Equatable {
    var label: String
    /// "send" | "open" | "copy"
    var action: String
    var value: String
}

struct CardV1: Codable, Equatable {
    var title: String
    var subtitle: String?
    var body: String?
    var imageURL: String?
    var fields: [CardField]?
    var buttons: [CardButton]?

    static let marker = "[[card_v1]]"

    static let schemaHelp = """
    卡片 JSON 格式（card_v1）：
    {"title":"标题(必填)","subtitle":"副标题(可选)","body":"正文(可选)","imageURL":"https://...(可选)",
     "fields":[{"label":"名称","value":"值"}],
     "buttons":[{"label":"按钮文字","action":"send|open|copy","value":"send=发给助手的话 / open=http(s)网址 / copy=要复制的文字"}]}
    """

    /// Parse a tool output of the form "[[card_v1]]{json}".
    static func parse(_ toolOutput: String) -> CardV1? {
        guard let r = toolOutput.range(of: marker) else { return nil }
        let rest = String(toolOutput[r.upperBound...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard let start = rest.firstIndex(of: "{"), let end = rest.lastIndex(of: "}"), start <= end else { return nil }
        let json = String(rest[start...end])
        guard let d = json.data(using: .utf8) else { return nil }
        return try? JSONDecoder().decode(CardV1.self, from: d)
    }

    /// Validate + normalize an arbitrary JSON object into a card. Returns (card, nil) or (nil, error).
    static func normalize(_ obj: Any?) -> (CardV1?, String?) {
        var dict: [String: Any]? = obj as? [String: Any]
        if dict == nil, let s = obj as? String { dict = JSON.object(s) as? [String: Any] }
        guard let d = dict else { return (nil, "card 必须是 JSON 对象。\n" + schemaHelp) }
        func str(_ k: String) -> String? {
            if let s = d[k] as? String { return s.trimmed.nilIfEmpty }
            if let n = d[k] as? NSNumber { return n.stringValue }
            return nil
        }
        guard let title = str("title") else { return (nil, "缺少 title。\n" + schemaHelp) }
        var card = CardV1(title: title, subtitle: str("subtitle"), body: str("body"), imageURL: nil, fields: nil, buttons: nil)
        if let img = str("imageURL") ?? str("image") {
            if let u = URL(string: img), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https" {
                card.imageURL = img
            } else {
                return (nil, "imageURL 必须是 http/https 地址。\n" + schemaHelp)
            }
        }
        if let raw = d["fields"] {
            guard let arr = raw as? [Any] else { return (nil, "fields 必须是数组。\n" + schemaHelp) }
            var out: [CardField] = []
            for item in arr {
                guard let f = item as? [String: Any] else { return (nil, "fields 里每一项必须是 {label,value} 对象。\n" + schemaHelp) }
                let label = (f["label"] as? String) ?? (f["label"].map { "\($0)" } ?? "")
                let value = (f["value"] as? String) ?? (f["value"].map { "\($0)" } ?? "")
                if label.trimmed.isEmpty && value.trimmed.isEmpty { continue }
                out.append(CardField(label: label, value: value))
            }
            card.fields = out.isEmpty ? nil : out
        }
        if let raw = d["buttons"] {
            guard let arr = raw as? [Any] else { return (nil, "buttons 必须是数组。\n" + schemaHelp) }
            var out: [CardButton] = []
            for item in arr {
                guard let b = item as? [String: Any] else { return (nil, "buttons 里每一项必须是 {label,action,value} 对象。\n" + schemaHelp) }
                let label = ((b["label"] as? String) ?? "").trimmed
                let action = ((b["action"] as? String) ?? "").trimmed.lowercased()
                let value = (b["value"] as? String) ?? (b["value"].map { "\($0)" } ?? "")
                guard !label.isEmpty else { return (nil, "按钮缺少 label。\n" + schemaHelp) }
                guard ["send", "open", "copy"].contains(action) else {
                    return (nil, "按钮「\(label)」的 action 必须是 send、open 或 copy。\n" + schemaHelp)
                }
                if action == "open" {
                    guard let u = URL(string: value.trimmed), let sch = u.scheme?.lowercased(), sch == "http" || sch == "https" else {
                        return (nil, "按钮「\(label)」是 open，value 必须是 http/https 网址。\n" + schemaHelp)
                    }
                }
                out.append(CardButton(label: label, action: action, value: value))
            }
            card.buttons = out.isEmpty ? nil : out
        }
        return (card, nil)
    }

    func toolOutput() -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        guard let d = try? enc.encode(self), let s = String(data: d, encoding: .utf8) else { return CardV1.marker + "{}" }
        return CardV1.marker + s
    }
}
