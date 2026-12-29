import Foundation

struct ChatRequestInput {
    var model: String
    var system: String
    var messages: [ChatMessage]
    var tools: [ToolSpec]
    var maxTokens: Int = 8192
    var includeUsage: Bool = true
}

protocol StreamDecoder: AnyObject {
    func feed(_ e: SSEEvent) -> [StreamEvent]
    func finish() -> [StreamEvent]
}

protocol LLMAdapter {
    func chatRequest(_ cfg: ProviderConfig, key: String, input: ChatRequestInput) throws -> URLRequest
    func modelsRequest(_ cfg: ProviderConfig, key: String) throws -> URLRequest
    func parseModels(_ data: Data) -> [String]
    func makeDecoder() -> StreamDecoder
}

enum Adapters {
    static func forKind(_ k: ProtocolKind) -> LLMAdapter {
        switch k {
        case .openai, .apple: return OpenAIAdapter()
        case .anthropic: return AnthropicAdapter()
        case .gemini: return GeminiAdapter()
        }
    }
}

func joinURL(_ base: String, _ path: String) -> URL? {
    var b = base.trimmed
    while b.hasSuffix("/") { b.removeLast() }
    guard b.hasPrefix("http://") || b.hasPrefix("https://") else { return nil }
    return URL(string: b + path)
}

private func baseRequest(_ url: URL, method: String = "POST", headers: [String: String]) -> URLRequest {
    var r = URLRequest(url: url)
    r.httpMethod = method
    r.timeoutInterval = 300
    if method == "POST" { r.setValue("application/json", forHTTPHeaderField: "Content-Type") }
    for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
    return r
}

// MARK: - OpenAI chat-completions compatible

struct OpenAIAdapter: LLMAdapter {
    func buildBody(_ cfg: ProviderConfig, input: ChatRequestInput) -> [String: Any] {
        var msgs: [[String: Any]] = []
        if !input.system.isEmpty { msgs.append(["role": "system", "content": input.system]) }
        for m in input.messages {
            switch m.role {
            case .system:
                msgs.append(["role": "system", "content": m.text])
            case .user:
                msgs.append(["role": "user", "content": m.text])
            case .assistant:
                var d: [String: Any] = ["role": "assistant"]
                if let tc = m.toolCalls, !tc.isEmpty {
                    d["content"] = m.text.isEmpty ? NSNull() : m.text
                    d["tool_calls"] = tc.map { c -> [String: Any] in
                        ["id": c.id, "type": "function",
                         "function": ["name": c.name, "arguments": c.arguments.isEmpty ? "{}" : c.arguments]]
                    }
                    // DeepSeek thinking mode requires the reasoning of tool-call turns to be echoed back.
                    if cfg.preset == "deepseek", let r = m.reasoning, !r.isEmpty { d["reasoning_content"] = r }
                } else {
                    d["content"] = m.text
                }
                msgs.append(d)
            case .tool:
                msgs.append(["role": "tool", "tool_call_id": m.toolCallId ?? "", "content": m.text])
            }
        }
        var body: [String: Any] = ["model": input.model, "messages": msgs, "stream": true]
        if input.includeUsage { body["stream_options"] = ["include_usage": true] }
        if !input.tools.isEmpty {
            body["tools"] = input.tools.map { t -> [String: Any] in
                ["type": "function", "function": ["name": t.name, "description": t.description, "parameters": t.parameters]]
            }
        }
        return body
    }

    func chatRequest(_ cfg: ProviderConfig, key: String, input: ChatRequestInput) throws -> URLRequest {
        guard let url = joinURL(cfg.baseURL, "/chat/completions") else { throw GatewayError.badURL }
        var h = cfg.headers
        h["Accept"] = "text/event-stream"
        if !key.isEmpty { h["Authorization"] = "Bearer \(key)" }
        var r = baseRequest(url, headers: h)
        r.httpBody = try JSONSerialization.data(withJSONObject: buildBody(cfg, input: input))
        return r
    }

    func modelsRequest(_ cfg: ProviderConfig, key: String) throws -> URLRequest {
        guard let url = joinURL(cfg.baseURL, "/models") else { throw GatewayError.badURL }
        var h = cfg.headers
        if !key.isEmpty { h["Authorization"] = "Bearer \(key)" }
        var r = baseRequest(url, method: "GET", headers: h)
        r.timeoutInterval = 20
        return r
    }

    func parseModels(_ data: Data) -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return [] }
        let arr = (o["data"] as? [[String: Any]]) ?? (o["models"] as? [[String: Any]]) ?? []
        return arr.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }.sorted()
    }

    func makeDecoder() -> StreamDecoder { OpenAIDecoder() }
}

final class OpenAIDecoder: StreamDecoder {
    private struct Partial { var id = ""; var name = ""; var args = "" }
    private var parts: [Int: Partial] = [:]
    private var emitted = false
    private var finishReason = "stop"

    func feed(_ e: SSEEvent) -> [StreamEvent] {
        let d = e.data.trimmed
        if d == "[DONE]" { return finish() }
        guard let obj = JSON.object(d) as? [String: Any] else { return [] }
        var out: [StreamEvent] = []
        if let err = obj["error"] {
            if let ed = err as? [String: Any] { out.append(.error((ed["message"] as? String) ?? JSON.string(ed))) }
            else { out.append(.error("\(err)")) }
            return out
        }
        if let u = obj["usage"] as? [String: Any] {
            out.append(.usage(input: intValue(u["prompt_tokens"]), output: intValue(u["completion_tokens"])))
        }
        if let choices = obj["choices"] as? [[String: Any]], let c = choices.first {
            let delta = (c["delta"] as? [String: Any]) ?? (c["message"] as? [String: Any]) ?? [:]
            if let r = delta["reasoning_content"] as? String, !r.isEmpty { out.append(.reasoning(r)) }
            else if let r = delta["reasoning"] as? String, !r.isEmpty { out.append(.reasoning(r)) }
            if let t = delta["content"] as? String, !t.isEmpty { out.append(.text(t)) }
            if let tcs = delta["tool_calls"] as? [[String: Any]] {
                for (i, tc) in tcs.enumerated() {
                    let idx = (tc["index"] as? Int) ?? i
                    var p = parts[idx] ?? Partial()
                    if let id = tc["id"] as? String, !id.isEmpty { p.id = id }
                    if let f = tc["function"] as? [String: Any] {
                        if let n = f["name"] as? String, !n.isEmpty, p.name.isEmpty { p.name = n }
                        if let a = f["arguments"] as? String { p.args += a }
                        else if let a = f["arguments"], JSONSerialization.isValidJSONObject(a) { p.args += JSON.string(a) }
                    }
                    parts[idx] = p
                }
            }
            if let fr = c["finish_reason"] as? String { finishReason = fr }
        }
        return out
    }

    func finish() -> [StreamEvent] {
        guard !emitted else { return [] }
        emitted = true
        var out: [StreamEvent] = []
        for k in parts.keys.sorted() {
            guard let p = parts[k], !p.name.isEmpty else { continue }
            let id = p.id.isEmpty ? "call_\(k)_\(UUID().uuidString.prefix(8))" : p.id
            out.append(.toolCall(ToolCall(id: id, name: p.name, arguments: p.args.isEmpty ? "{}" : p.args)))
        }
        out.append(.done(finishReason))
        return out
    }
}

// MARK: - Anthropic messages

struct AnthropicAdapter: LLMAdapter {
    private func path(_ cfg: ProviderConfig, _ p: String) -> URL? {
        let b = cfg.baseURL.trimmed
        if b.hasSuffix("/v1") || b.hasSuffix("/v1/") { return joinURL(b, p) }
        return joinURL(b, "/v1" + p)
    }

    func buildBody(_ cfg: ProviderConfig, input: ChatRequestInput) -> [String: Any] {
        var out: [[String: Any]] = []
        func push(_ role: String, _ blocks: [[String: Any]]) {
            if var last = out.last, (last["role"] as? String) == role {
                var c = last["content"] as? [[String: Any]] ?? []
                c.append(contentsOf: blocks)
                last["content"] = c
                out[out.count - 1] = last
            } else {
                out.append(["role": role, "content": blocks])
            }
        }
        for m in input.messages {
            switch m.role {
            case .system, .user:
                push("user", [["type": "text", "text": m.text.isEmpty ? "(空)" : m.text]])
            case .assistant:
                var blocks: [[String: Any]] = []
                if !m.text.isEmpty { blocks.append(["type": "text", "text": m.text]) }
                for c in m.toolCalls ?? [] {
                    blocks.append(["type": "tool_use", "id": c.id, "name": c.name, "input": JSON.dict(c.arguments)])
                }
                if blocks.isEmpty { blocks.append(["type": "text", "text": "(空)"]) }
                push("assistant", blocks)
            case .tool:
                var b: [String: Any] = ["type": "tool_result", "tool_use_id": m.toolCallId ?? "", "content": m.text.isEmpty ? "(空)" : m.text]
                if m.isError { b["is_error"] = true }
                push("user", [b])
            }
        }
        if let first = out.first, (first["role"] as? String) != "user" {
            out.insert(["role": "user", "content": [["type": "text", "text": "继续"]]], at: 0)
        }
        var body: [String: Any] = ["model": input.model, "max_tokens": input.maxTokens, "messages": out, "stream": true]
        if !input.system.isEmpty { body["system"] = input.system }
        if !input.tools.isEmpty {
            body["tools"] = input.tools.map { t -> [String: Any] in
                ["name": t.name, "description": t.description, "input_schema": t.parameters]
            }
        }
        return body
    }

    private func headers(_ cfg: ProviderConfig, key: String) -> [String: String] {
        var h = cfg.headers
        h["x-api-key"] = key
        h["anthropic-version"] = "2023-06-01"
        return h
    }

    func chatRequest(_ cfg: ProviderConfig, key: String, input: ChatRequestInput) throws -> URLRequest {
        guard let url = path(cfg, "/messages") else { throw GatewayError.badURL }
        var h = headers(cfg, key: key)
        h["Accept"] = "text/event-stream"
        var r = baseRequest(url, headers: h)
        r.httpBody = try JSONSerialization.data(withJSONObject: buildBody(cfg, input: input))
        return r
    }

    func modelsRequest(_ cfg: ProviderConfig, key: String) throws -> URLRequest {
        guard let url = path(cfg, "/models") else { throw GatewayError.badURL }
        var r = baseRequest(url, method: "GET", headers: headers(cfg, key: key))
        r.timeoutInterval = 20
        return r
    }

    func parseModels(_ data: Data) -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = o["data"] as? [[String: Any]] else { return [] }
        return arr.compactMap { $0["id"] as? String }
    }

    func makeDecoder() -> StreamDecoder { AnthropicDecoder() }
}

final class AnthropicDecoder: StreamDecoder {
    private struct Block { var type: String; var id: String; var name: String; var json: String }
    private var blocks: [Int: Block] = [:]
    private var inTok = 0
    private var outTok = 0
    private var stop = "end_turn"
    private var finished = false

    func feed(_ e: SSEEvent) -> [StreamEvent] {
        guard let obj = JSON.object(e.data) as? [String: Any] else { return [] }
        let type = (obj["type"] as? String) ?? e.event ?? ""
        var out: [StreamEvent] = []
        switch type {
        case "message_start":
            if let m = obj["message"] as? [String: Any], let u = m["usage"] as? [String: Any] {
                inTok = intValue(u["input_tokens"]) + intValue(u["cache_read_input_tokens"])
                outTok = intValue(u["output_tokens"])
            }
        case "content_block_start":
            let idx = intValue(obj["index"])
            if let cb = obj["content_block"] as? [String: Any] {
                let t = (cb["type"] as? String) ?? ""
                blocks[idx] = Block(type: t, id: (cb["id"] as? String) ?? "", name: (cb["name"] as? String) ?? "", json: "")
                if t == "text", let s = cb["text"] as? String, !s.isEmpty { out.append(.text(s)) }
            }
        case "content_block_delta":
            let idx = intValue(obj["index"])
            if let d = obj["delta"] as? [String: Any] {
                switch (d["type"] as? String) ?? "" {
                case "text_delta":
                    if let s = d["text"] as? String, !s.isEmpty { out.append(.text(s)) }
                case "thinking_delta":
                    if let s = d["thinking"] as? String, !s.isEmpty { out.append(.reasoning(s)) }
                case "input_json_delta":
                    if let s = d["partial_json"] as? String { blocks[idx]?.json += s }
                default: break
                }
            }
        case "content_block_stop":
            let idx = intValue(obj["index"])
            if let b = blocks[idx], b.type == "tool_use" {
                out.append(.toolCall(ToolCall(id: b.id.isEmpty ? "toolu_\(idx)" : b.id, name: b.name,
                                              arguments: b.json.isEmpty ? "{}" : b.json)))
                blocks[idx] = nil
            }
        case "message_delta":
            if let d = obj["delta"] as? [String: Any], let s = d["stop_reason"] as? String { stop = s }
            if let u = obj["usage"] as? [String: Any] {
                outTok = intValue(u["output_tokens"])
                out.append(.usage(input: inTok, output: outTok))
            }
        case "message_stop":
            out.append(contentsOf: finish())
        case "error":
            let err = obj["error"] as? [String: Any]
            out.append(.error((err?["message"] as? String) ?? JSON.string(obj)))
        default:
            break
        }
        return out
    }

    func finish() -> [StreamEvent] {
        guard !finished else { return [] }
        finished = true
        return [.done(stop)]
    }
}

// MARK: - Google Gemini

struct GeminiAdapter: LLMAdapter {
    static func cleanSchema(_ v: Any) -> Any {
        if let d = v as? [String: Any] {
            var o: [String: Any] = [:]
            for (k, val) in d where k != "$schema" && k != "additionalProperties" {
                o[k] = cleanSchema(val)
            }
            return o
        }
        if let a = v as? [Any] { return a.map { cleanSchema($0) } }
        return v
    }

    private func root(_ cfg: ProviderConfig) -> String {
        var b = cfg.baseURL.trimmed
        while b.hasSuffix("/") { b.removeLast() }
        if b.hasSuffix("/v1beta") { b.removeLast(7) }
        return b
    }

    func buildBody(_ cfg: ProviderConfig, input: ChatRequestInput) -> [String: Any] {
        var contents: [[String: Any]] = []
        func push(_ role: String, _ parts: [[String: Any]]) {
            if var last = contents.last, (last["role"] as? String) == role {
                var p = last["parts"] as? [[String: Any]] ?? []
                p.append(contentsOf: parts)
                last["parts"] = p
                contents[contents.count - 1] = last
            } else {
                contents.append(["role": role, "parts": parts])
            }
        }
        for m in input.messages {
            switch m.role {
            case .system, .user:
                push("user", [["text": m.text.isEmpty ? " " : m.text]])
            case .assistant:
                var parts: [[String: Any]] = []
                if !m.text.isEmpty { parts.append(["text": m.text]) }
                for c in m.toolCalls ?? [] {
                    var p: [String: Any] = ["functionCall": ["name": c.name, "args": JSON.dict(c.arguments)]]
                    if let sig = c.meta, !sig.isEmpty { p["thoughtSignature"] = sig }
                    parts.append(p)
                }
                if parts.isEmpty { parts.append(["text": " "]) }
                push("model", parts)
            case .tool:
                push("user", [["functionResponse": ["name": m.toolName ?? "tool", "response": ["result": m.text]]]])
            }
        }
        var body: [String: Any] = ["contents": contents, "generationConfig": ["maxOutputTokens": input.maxTokens]]
        if !input.system.isEmpty { body["systemInstruction"] = ["parts": [["text": input.system]]] }
        if !input.tools.isEmpty {
            let decls = input.tools.map { t -> [String: Any] in
                ["name": t.name, "description": t.description, "parameters": GeminiAdapter.cleanSchema(t.parameters)]
            }
            body["tools"] = [["functionDeclarations": decls]]
        }
        return body
    }

    func chatRequest(_ cfg: ProviderConfig, key: String, input: ChatRequestInput) throws -> URLRequest {
        var model = input.model
        if model.hasPrefix("models/") { model.removeFirst(7) }
        let enc = model.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? model
        guard let url = joinURL(root(cfg), "/v1beta/models/\(enc):streamGenerateContent?alt=sse") else { throw GatewayError.badURL }
        var h = cfg.headers
        h["x-goog-api-key"] = key
        h["Accept"] = "text/event-stream"
        var r = baseRequest(url, headers: h)
        r.httpBody = try JSONSerialization.data(withJSONObject: buildBody(cfg, input: input))
        return r
    }

    func modelsRequest(_ cfg: ProviderConfig, key: String) throws -> URLRequest {
        guard let url = joinURL(root(cfg), "/v1beta/models?pageSize=200") else { throw GatewayError.badURL }
        var h = cfg.headers
        h["x-goog-api-key"] = key
        var r = baseRequest(url, method: "GET", headers: h)
        r.timeoutInterval = 20
        return r
    }

    func parseModels(_ data: Data) -> [String] {
        guard let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let arr = o["models"] as? [[String: Any]] else { return [] }
        return arr.compactMap { m -> String? in
            let methods = m["supportedGenerationMethods"] as? [String] ?? ["generateContent"]
            guard methods.contains("generateContent"), var n = m["name"] as? String else { return nil }
            if n.hasPrefix("models/") { n.removeFirst(7) }
            return n
        }
    }

    func makeDecoder() -> StreamDecoder { GeminiDecoder() }
}

final class GeminiDecoder: StreamDecoder {
    private var counter = 0
    private var finishReason = "STOP"
    private var finished = false

    func feed(_ e: SSEEvent) -> [StreamEvent] {
        guard let obj = JSON.object(e.data) as? [String: Any] else { return [] }
        var out: [StreamEvent] = []
        if let err = obj["error"] as? [String: Any] {
            out.append(.error((err["message"] as? String) ?? JSON.string(err)))
            return out
        }
        if let cands = obj["candidates"] as? [[String: Any]], let c = cands.first {
            if let content = c["content"] as? [String: Any], let parts = content["parts"] as? [[String: Any]] {
                for p in parts {
                    if let fc = p["functionCall"] as? [String: Any] {
                        counter += 1
                        let args = fc["args"].map { JSONSerialization.isValidJSONObject($0) ? JSON.string($0) : "{}" } ?? "{}"
                        let id = (fc["id"] as? String) ?? "gc_\(counter)_\(UUID().uuidString.prefix(6))"
                        out.append(.toolCall(ToolCall(id: id, name: (fc["name"] as? String) ?? "", arguments: args,
                                                      meta: p["thoughtSignature"] as? String)))
                    } else if let t = p["text"] as? String, !t.isEmpty {
                        if (p["thought"] as? Bool) == true { out.append(.reasoning(t)) } else { out.append(.text(t)) }
                    }
                }
            }
            if let fr = c["finishReason"] as? String { finishReason = fr }
        }
        if let u = obj["usageMetadata"] as? [String: Any] {
            out.append(.usage(input: intValue(u["promptTokenCount"]),
                              output: intValue(u["candidatesTokenCount"]) + intValue(u["thoughtsTokenCount"])))
        }
        return out
    }

    func finish() -> [StreamEvent] {
        guard !finished else { return [] }
        finished = true
        return [.done(finishReason)]
    }
}
