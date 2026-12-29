import Foundation

struct SSEEvent: Equatable {
    var event: String?
    var data: String
}

/// Line-based SSE parser. Works with URLSession.AsyncBytes.lines (which drops empty lines),
/// so every `data:` line is emitted as its own event, tagged with the last `event:` name.
struct SSELineParser {
    private var pendingEvent: String? = nil

    mutating func feed(line raw: String) -> SSEEvent? {
        var line = raw
        while line.hasSuffix("\r") || line.hasSuffix("\n") { line.removeLast() }
        if line.isEmpty { pendingEvent = nil; return nil }
        if line.hasPrefix(":") { return nil }
        if line.hasPrefix("event:") {
            pendingEvent = String(line.dropFirst(6)).trimmed
            return nil
        }
        if line.hasPrefix("data:") {
            var v = String(line.dropFirst(5))
            if v.hasPrefix(" ") { v.removeFirst() }
            return SSEEvent(event: pendingEvent, data: v)
        }
        if line.hasPrefix("id:") || line.hasPrefix("retry:") { return nil }
        // Some servers stream raw JSON lines (NDJSON) instead of SSE.
        if line.hasPrefix("{") { return SSEEvent(event: nil, data: line) }
        return nil
    }
}

// MARK: - Minimal markdown block splitter (used by the chat renderer)

enum MDBlock: Equatable {
    case heading(Int, String)
    case bullet(String)
    case paragraph(String)
    case code(String, String)
}

enum MarkdownBlocks {
    static func parse(_ text: String) -> [MDBlock] {
        var out: [MDBlock] = []
        var para: [String] = []
        var inCode = false
        var lang = ""
        var code: [String] = []

        func flushPara() {
            if !para.isEmpty {
                out.append(.paragraph(para.joined(separator: "\n")))
                para.removeAll()
            }
        }

        for rawLine in text.components(separatedBy: "\n") {
            let line = rawLine
            let t = line.trimmingCharacters(in: .whitespaces)
            if t.hasPrefix("```") {
                if inCode {
                    out.append(.code(lang, code.joined(separator: "\n")))
                    code.removeAll(); inCode = false; lang = ""
                } else {
                    flushPara()
                    inCode = true
                    lang = String(t.dropFirst(3)).trimmed
                }
                continue
            }
            if inCode { code.append(line); continue }
            if t.isEmpty { flushPara(); continue }
            if t.hasPrefix("#") {
                let level = t.prefix(while: { $0 == "#" }).count
                if level <= 6, t.dropFirst(level).hasPrefix(" ") {
                    flushPara()
                    out.append(.heading(level, String(t.dropFirst(level)).trimmed))
                    continue
                }
            }
            if t.hasPrefix("- ") || t.hasPrefix("* ") || t.hasPrefix("• ") {
                flushPara()
                out.append(.bullet(String(t.dropFirst(2))))
                continue
            }
            para.append(line)
        }
        if inCode { out.append(.code(lang, code.joined(separator: "\n"))) }
        flushPara()
        return out
    }
}
