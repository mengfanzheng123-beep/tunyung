import Foundation

// Core logic unit tests. Built and run on the macOS runner with:
//   swiftc -target arm64-apple-macos14 App/Core/*.swift Tests/main.swift -o coretests && ./coretests

var passed = 0
var failed = 0

func check(_ cond: Bool, _ name: String, file: String = #file, line: Int = #line) {
    if cond { passed += 1 } else { failed += 1; print("FAIL [\(line)]: \(name)") }
}

func feedAll(_ dec: StreamDecoder, _ lines: [String]) -> [StreamEvent] {
    var p = SSELineParser()
    var out: [StreamEvent] = []
    for l in lines { if let e = p.feed(line: l) { out += dec.feed(e) } }
    out += dec.finish()
    return out
}

// --- Key detection
check(KeyDetector.detect(key: "sk-ant-api03-abc") == .exact("anthropic"), "anthropic prefix")
check(KeyDetector.detect(key: "AIzaSyD-123") == .exact("gemini"), "gemini prefix")
check(KeyDetector.detect(key: "sk-or-v1-xyz") == .exact("openrouter"), "openrouter prefix")
if case .choose(let c) = KeyDetector.detect(key: "sk-1234567890") { check(c.contains("deepseek") && c.contains("openai"), "sk- family chips") } else { check(false, "sk- choose") }
check(KeyDetector.detect(key: "  ", baseURL: "http://192.168.1.5:11434/v1") == .local, "LAN no key")
check(KeyDetector.detect(key: "") == .empty, "empty")
check(KeyDetector.detect(key: "0123456789abcdef0123456789abcdef.SecretPart") == .exact("zhipu"), "zhipu format")
check(Presets.byId("deepseek")?.baseURL == "https://api.deepseek.com/v1", "preset lookup")

// --- Redactor
Redactor.knownSecrets = ["mySuperSecretValue123"]
let red = Redactor.redact("key sk-abcdefghijklmnop and AIzaSyA1234567890abcdefghijk, Authorization: Bearer abc.def.ghijklmnop api_key=hunter2xx mySuperSecretValue123")
check(!red.contains("abcdefghijklmnop"), "sk redacted")
check(!red.contains("1234567890abcdefghijk"), "gemini redacted")
check(!red.contains("ghijklmnop"), "bearer redacted")
check(!red.contains("hunter2xx"), "api_key= redacted")
check(!red.contains("mySuperSecretValue123"), "known secret redacted")
check(Redactor.redact("hello 世界") == "hello 世界", "plain untouched")

// --- Loop detector
let ld = LoopDetector(limit: 3)
check(!ld.recordCall(name: "fs_read", arguments: "{\"path\":\"a\"}"), "loop 1")
check(!ld.recordCall(name: "fs_read", arguments: "{ \"path\" : \"a\" }"), "loop 2 normalized")
check(ld.recordCall(name: "fs_read", arguments: "{\"path\":\"a\"}"), "loop 3 trips")
check(!ld.recordCall(name: "fs_read", arguments: "{\"path\":\"b\"}"), "different args resets")
check(!ld.recordResult(error: "boom") && !ld.recordResult(error: "boom") && ld.recordResult(error: "boom"), "error repeat trips")
check(!ld.recordResult(error: nil), "success resets")

// --- SSE parser
var sp = SSELineParser()
check(sp.feed(line: "event: message_start") == nil, "event line")
check(sp.feed(line: "data: {\"a\":1}") == SSEEvent(event: "message_start", data: "{\"a\":1}"), "data tagged")
check(sp.feed(line: ": ping") == nil, "comment")
check(sp.feed(line: "{\"raw\":true}")?.data == "{\"raw\":true}", "ndjson")

// --- OpenAI decoder with split tool call + reasoning + usage
let oa = feedAll(OpenAIDecoder(), [
    "data: {\"choices\":[{\"delta\":{\"reasoning_content\":\"想\"}}]}",
    "data: {\"choices\":[{\"delta\":{\"content\":\"你好\"}}]}",
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_1\",\"function\":{\"name\":\"fs_read\",\"arguments\":\"{\\\"pa\"}}]}}]}",
    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"th\\\":\\\"a.txt\\\"}\"}}]}}]}",
    "data: {\"choices\":[{\"delta\":{},\"finish_reason\":\"tool_calls\"}]}",
    "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":10,\"completion_tokens\":5}}",
    "data: [DONE]",
])
check(oa.contains(.reasoning("想")), "openai reasoning")
check(oa.contains(.text("你好")), "openai text")
check(oa.contains(.toolCall(ToolCall(id: "call_1", name: "fs_read", arguments: "{\"path\":\"a.txt\"}"))), "openai tool call assembled")
check(oa.contains(.usage(input: 10, output: 5)), "openai usage")
check(oa.last == .done("tool_calls"), "openai done once")
check(oa.filter { if case .done = $0 { return true }; return false }.count == 1, "single done")
check(feedAll(OpenAIDecoder(), ["data: {\"error\":{\"message\":\"bad\"}}"]).contains(.error("bad")), "openai error")

// --- Anthropic decoder
let an = feedAll(AnthropicDecoder(), [
    "event: message_start", "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":7,\"output_tokens\":1}}}",
    "event: content_block_start", "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"thinking\",\"thinking\":\"\"}}",
    "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"thinking_delta\",\"thinking\":\"嗯\"}}",
    "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}",
    "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"text_delta\",\"text\":\"好\"}}",
    "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"tool_use\",\"id\":\"toolu_9\",\"name\":\"js_eval\",\"input\":{}}}",
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"code\\\":\"}}",
    "data: {\"type\":\"content_block_delta\",\"index\":2,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"\\\"1+1\\\"}\"}}",
    "data: {\"type\":\"content_block_stop\",\"index\":2}",
    "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":12}}",
    "data: {\"type\":\"message_stop\"}",
])
check(an.contains(.reasoning("嗯")), "anthropic thinking")
check(an.contains(.text("好")), "anthropic text")
check(an.contains(.toolCall(ToolCall(id: "toolu_9", name: "js_eval", arguments: "{\"code\":\"1+1\"}"))), "anthropic tool_use")
check(an.contains(.usage(input: 7, output: 12)), "anthropic usage")
check(an.last == .done("tool_use"), "anthropic done")

// --- Gemini decoder
let gm = feedAll(GeminiDecoder(), [
    "data: {\"candidates\":[{\"content\":{\"role\":\"model\",\"parts\":[{\"text\":\"思考\",\"thought\":true},{\"text\":\"答\"}]}}]}",
    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"fs_list\",\"args\":{\"path\":\"\"}},\"thoughtSignature\":\"SIG\"}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":3,\"candidatesTokenCount\":4}}",
])
check(gm.contains(.reasoning("思考")) && gm.contains(.text("答")), "gemini text/thought")
let gcall = gm.compactMap { e -> ToolCall? in if case .toolCall(let c) = e { return c }; return nil }.first
check(gcall?.name == "fs_list" && gcall?.meta == "SIG" && gcall?.arguments == "{\"path\":\"\"}", "gemini functionCall + signature")
check(gm.contains(.usage(input: 3, output: 4)), "gemini usage")

// --- Request bodies
let cfgO = ProviderConfig(name: "x", preset: "deepseek", kind: .openai, baseURL: "https://api.deepseek.com/v1/", model: "deepseek-chat")
let hist: [ChatMessage] = [
    ChatMessage(role: .user, text: "hi"),
    ChatMessage(role: .assistant, text: "", reasoning: "r", toolCalls: [ToolCall(id: "c1", name: "fs_list", arguments: "{}", meta: "SIG")]),
    ChatMessage(role: .tool, text: "ok", toolCallId: "c1", toolName: "fs_list"),
]
let tools = [ToolSpec(name: "fs_list", description: "d", parameters: ["type": "object", "properties": [String: Any](), "additionalProperties": false])]
let inp = ChatRequestInput(model: "m", system: "sys", messages: hist, tools: tools)
if let r = try? OpenAIAdapter().chatRequest(cfgO, key: "sk-test", input: inp) {
    check(r.url?.absoluteString == "https://api.deepseek.com/v1/chat/completions", "openai url join")
    check(r.value(forHTTPHeaderField: "Authorization") == "Bearer sk-test", "openai auth header")
    let b = JSON.dict(String(data: r.httpBody!, encoding: .utf8)!)
    let msgs = b["messages"] as? [[String: Any]] ?? []
    check(msgs.count == 4 && (msgs[0]["role"] as? String) == "system", "openai system first")
    check((msgs[2]["reasoning_content"] as? String) == "r", "deepseek reasoning echoed")
    check((msgs[3]["tool_call_id"] as? String) == "c1", "openai tool msg")
    check(b["stream_options"] != nil, "stream_options present")
} else { check(false, "openai request built") }

let cfgA = ProviderConfig(name: "c", preset: "anthropic", kind: .anthropic, baseURL: "https://api.anthropic.com", model: "x")
if let r = try? AnthropicAdapter().chatRequest(cfgA, key: "sk-ant-k", input: inp) {
    check(r.url?.absoluteString == "https://api.anthropic.com/v1/messages", "anthropic url")
    check(r.value(forHTTPHeaderField: "x-api-key") == "sk-ant-k" && r.value(forHTTPHeaderField: "anthropic-version") != nil, "anthropic headers")
    let b = JSON.dict(String(data: r.httpBody!, encoding: .utf8)!)
    let msgs = b["messages"] as? [[String: Any]] ?? []
    check(msgs.count == 3 && (msgs[2]["role"] as? String) == "user", "anthropic tool_result as user")
    let c2 = (msgs[2]["content"] as? [[String: Any]])?.first
    check((c2?["type"] as? String) == "tool_result", "anthropic tool_result block")
    check((b["system"] as? String) == "sys", "anthropic system top-level")
} else { check(false, "anthropic request built") }

let cfgG = ProviderConfig(name: "g", preset: "gemini", kind: .gemini, baseURL: "https://generativelanguage.googleapis.com", model: "gemini-2.5-flash")
if let r = try? GeminiAdapter().chatRequest(cfgG, key: "AIzaKEY", input: ChatRequestInput(model: "gemini-2.5-flash", system: "s", messages: hist, tools: tools)) {
    check(r.url?.absoluteString == "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse", "gemini url")
    check(!(r.url?.absoluteString.contains("AIzaKEY") ?? true) && r.value(forHTTPHeaderField: "x-goog-api-key") == "AIzaKEY", "gemini key in header only")
    let s = String(data: r.httpBody!, encoding: .utf8)!
    check(!s.contains("additionalProperties"), "gemini schema cleaned")
    check(s.contains("\"thoughtSignature\":\"SIG\""), "gemini signature echoed")
    check(s.contains("functionResponse"), "gemini functionResponse")
} else { check(false, "gemini request built") }

// --- Models parsing
check(OpenAIAdapter().parseModels("{\"data\":[{\"id\":\"b\"},{\"id\":\"a\"}]}".data(using: .utf8)!) == ["a", "b"], "openai models")
check(GeminiAdapter().parseModels("{\"models\":[{\"name\":\"models/gemini-x\",\"supportedGenerationMethods\":[\"generateContent\"]},{\"name\":\"models/emb\",\"supportedGenerationMethods\":[\"embedContent\"]}]}".data(using: .utf8)!) == ["gemini-x"], "gemini models")

// --- Markdown blocks
let md = MarkdownBlocks.parse("# 标题\n文字一\n文字二\n\n- 项目\n```js\nlet a=1\n```\n尾")
check(md == [.heading(1, "标题"), .paragraph("文字一\n文字二"), .bullet("项目"), .code("js", "let a=1"), .paragraph("尾")], "markdown blocks")
check(MarkdownBlocks.parse("```\nunclosed") == [.code("", "unclosed")], "markdown streaming fence")

// --- Error messages
check(GatewayError.http(401, "").errorDescription?.contains("401") == true, "401 chinese")
check(Gateway.extractMessage("{\"error\":{\"message\":\"Invalid key\"}}") == "Invalid key", "extract error")

// --- Zip
let pyZip = Data(base64Encoded: "UEsDBBQAAAAIAKVmnV0yLHT6FgAAACwBAAALAAAAYS9oZWxsby50eHR7snfB06V7FUJK8ypL89IVnoxycXMBUEsDBBQAAAAIAKVmnV2DFtyMAwAAAAEAAAAFAAAAYi50eHSrAABQSwECFAMUAAAACAClZp1dMix0+hYAAAAsAQAACwAAAAAAAAAAAAAAgAEAAAAAYS9oZWxsby50eHRQSwECFAMUAAAACAClZp1dgxbcjAMAAAABAAAABQAAAAAAAAAAAAAAgAE/AAAAYi50eHRQSwUGAAAAAAIAAgBsAAAAZQAAAAAA")!
let pe = Zip.read(pyZip) ?? []
check(pe.count == 2 && pe[0].path == "a/hello.txt" && String(data: pe[0].data, encoding: .utf8) == String(repeating: "你好 Tunyung ", count: 20), "zip read python deflate")
check(pe.count == 2 && String(data: pe[1].data, encoding: .utf8) == "x", "zip read small")
let big = Data(String(repeating: "abc 中文 ", count: 500).utf8)
let rt = Zip.read(Zip.create([Zip.Entry(path: "x/y.txt", data: big), Zip.Entry(path: "e.txt", data: Data())])) ?? []
check(rt.count == 2 && rt[0].data == big && rt[1].data.isEmpty, "zip roundtrip")
check(Zip.crc32(Data("123456789".utf8)) == 0xCBF43926, "crc32")

print("PASSED \(passed)  FAILED \(failed)")
if failed > 0 { exit(1) }
