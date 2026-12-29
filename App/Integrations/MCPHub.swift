import Foundation

// MARK: - Models (stored as kind "mcp")

struct MCPToolInfo: Codable, Equatable {
    var name: String
    var description: String
    var schemaJSON: String
}

struct MCPServer: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var url: String = ""
    /// "http" (Streamable HTTP) or "sse" (legacy HTTP+SSE)
    var transport: String = "http"
    var enabled: Bool = true
    /// Keychain account for the bearer token ("" = none). Never the token itself.
    var tokenRef: String = ""
    var tools: [MCPToolInfo] = []
}

struct IntegrationError: LocalizedError {
    let msg: String
    init(_ m: String) { msg = m }
    var errorDescription: String? { msg }
}

/// Shared helpers for tool names / JSON-RPC ids.
enum IntegrationUtil {
    private static let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-")

    /// Keep only [a-zA-Z0-9_-]; falls back to `fallback` when nothing readable remains (e.g. Chinese names).
    static func sanitize(_ s: String, fallback: String) -> String {
        var out = ""
        for sc in s.unicodeScalars {
            if allowed.contains(sc) { out.unicodeScalars.append(sc) } else { out += "_" }
        }
        while out.contains("__") { out = out.replacingOccurrences(of: "__", with: "_") }
        let core = out.trimmingCharacters(in: CharacterSet(charactersIn: "_"))
        let hasAlnum = core.unicodeScalars.contains { CharacterSet.alphanumerics.contains($0) }
        if core.isEmpty || !hasAlnum {
            let fb = fallback.unicodeScalars.filter { allowed.contains($0) }
            var f = ""
            f.unicodeScalars.append(contentsOf: fb)
            return f.isEmpty ? "x" : String(f.prefix(12))
        }
        return core
    }

    static func toolName(_ prefix: String, _ group: String, _ name: String) -> String {
        let full = prefix + "__" + group + "__" + name
        return full.count <= 64 ? full : String(full.prefix(64))
    }

    static func idString(_ a: Any?) -> String {
        if let i = a as? Int { return "\(i)" }
        if let d = a as? Double { return "\(Int(d))" }
        if let s = a as? String { return s }
        return ""
    }

    static func schemaDict(_ json: String) -> [String: Any] {
        var d = JSON.dict(json)
        if d["type"] == nil { d["type"] = "object" }
        if (d["type"] as? String) == "object" && d["properties"] == nil { d["properties"] = [String: Any]() }
        return d
    }
}

// MARK: - Legacy HTTP+SSE session

@MainActor
final class MCPSSESession {
    let url: URL
    let token: String?
    private(set) var postURL: URL? = nil
    private(set) var closed = false
    var initialized = false
    private var pending: [String: CheckedContinuation<[String: Any], Error>] = [:]
    private var endpointWaiters: [String: CheckedContinuation<URL, Error>] = [:]
    private var streamTask: Task<Void, Never>? = nil

    init(url: URL, token: String?) {
        self.url = url
        self.token = token
    }

    func start() {
        streamTask = Task { @MainActor [weak self] in
            await self?.runStream()
        }
    }

    func close() {
        streamTask?.cancel()
        streamTask = nil
        failAll(IntegrationError("连接已关闭"))
    }

    private func runStream() async {
        var req = URLRequest(url: url)
        req.httpMethod = "GET"
        req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        if let t = token, !t.isEmpty { req.setValue("Bearer " + t, forHTTPHeaderField: "Authorization") }
        req.timeoutInterval = 300
        do {
            let (bytes, resp) = try await URLSession.shared.bytes(for: req)
            if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
                failAll(IntegrationError(MCPHub.statusMessage(h.statusCode, body: "")))
                return
            }
            var parser = SSELineParser()
            for try await line in bytes.lines {
                if Task.isCancelled { break }
                guard let ev = parser.feed(line: line) else { continue }
                handle(ev)
            }
            failAll(IntegrationError("SSE 连接已断开"))
        } catch {
            failAll(IntegrationError("SSE 连接失败：" + error.localizedDescription))
        }
    }

    private func handle(_ ev: SSEEvent) {
        let data = ev.data.trimmed
        if postURL == nil && !data.isEmpty && !data.hasPrefix("{") {
            if let u = URL(string: data, relativeTo: url)?.absoluteURL {
                postURL = u
                let w = endpointWaiters
                endpointWaiters = [:]
                for (_, c) in w { c.resume(returning: u) }
            }
            return
        }
        guard data.hasPrefix("{"), let msg = JSON.object(data) as? [String: Any] else { return }
        deliver(msg)
    }

    private func deliver(_ msg: [String: Any]) {
        let id = IntegrationUtil.idString(msg["id"])
        if let method = msg["method"] as? String {
            // server → client request: answer pings, ignore the rest
            if method == "ping" && !id.isEmpty, let p = postURL {
                let body: [String: Any] = ["jsonrpc": "2.0", "id": msg["id"] ?? id, "result": [String: Any]()]
                Task { @MainActor [weak self] in _ = try? await self?.post(p, body) }
            }
            return
        }
        if !id.isEmpty, let c = pending.removeValue(forKey: id) {
            c.resume(returning: msg)
        }
    }

    private func failAll(_ e: Error) {
        closed = true
        let p = pending
        pending = [:]
        for (_, c) in p { c.resume(throwing: e) }
        let w = endpointWaiters
        endpointWaiters = [:]
        for (_, c) in w { c.resume(throwing: e) }
    }

    private func fail(_ key: String, _ e: Error) {
        if let c = pending.removeValue(forKey: key) { c.resume(throwing: e) }
    }

    private func failEndpoint(_ key: String, _ e: Error) {
        if let c = endpointWaiters.removeValue(forKey: key) { c.resume(throwing: e) }
    }

    func endpoint() async throws -> URL {
        if let u = postURL { return u }
        if closed { throw IntegrationError("SSE 连接已断开") }
        let key = UUID().uuidString
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<URL, Error>) in
            self.endpointWaiters[key] = c
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                self?.failEndpoint(key, IntegrationError("60 秒内没有收到服务器的 endpoint 事件（地址可能不是 SSE 端点）"))
            }
        }
    }

    @discardableResult
    func post(_ to: URL, _ body: [String: Any]) async throws -> Data {
        var r = URLRequest(url: to)
        r.httpMethod = "POST"
        r.timeoutInterval = 60
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        if let t = token, !t.isEmpty { r.setValue("Bearer " + t, forHTTPHeaderField: "Authorization") }
        r.httpBody = JSON.string(body).data(using: .utf8)
        let (data, resp) = try await URLSession.shared.data(for: r)
        if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) {
            throw IntegrationError(MCPHub.statusMessage(h.statusCode, body: String(data: data, encoding: .utf8) ?? ""))
        }
        return data
    }

    func request(id: Int, method: String, params: [String: Any]?) async throws -> [String: Any] {
        let to = try await endpoint()
        let key = "\(id)"
        var body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let p = params { body["params"] = p }
        return try await withCheckedThrowingContinuation { (c: CheckedContinuation<[String: Any], Error>) in
            self.pending[key] = c
            Task { @MainActor [weak self] in
                guard let self = self else { return }
                do {
                    let data = try await self.post(to, body)
                    // Some servers answer directly in the POST body.
                    if let s = String(data: data, encoding: .utf8)?.trimmed, s.hasPrefix("{"),
                       let msg = JSON.object(s) as? [String: Any], IntegrationUtil.idString(msg["id"]) == key {
                        self.deliver(msg)
                    }
                } catch {
                    self.fail(key, error)
                }
            }
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 60_000_000_000)
                self?.fail(key, IntegrationError("MCP 请求超时（60 秒）：\(method)"))
            }
        }
    }

    func notify(method: String) async {
        guard let to = try? await endpoint() else { return }
        _ = try? await post(to, ["jsonrpc": "2.0", "method": method])
    }
}

// MARK: - Hub

@MainActor
final class MCPHub: ObservableObject {
    static let shared = MCPHub()

    @Published private(set) var servers: [MCPServer] = []

    private var httpSession: [String: String] = [:]     // server id → Mcp-Session-Id
    private var httpReady: Set<String> = []
    private var sseSessions: [String: MCPSSESession] = [:]
    private var nextId = 1

    private init() { reload() }

    func reload() {
        servers = Store.shared.list("mcp", MCPServer.self).sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    func server(_ id: String) -> MCPServer? { servers.first { $0.id == id } }

    func save(_ s: MCPServer, token: String?) {
        var s = s
        if let t = token?.trimmed, !t.isEmpty {
            if s.tokenRef.isEmpty { s.tokenRef = "mcp_token_" + s.id }
            Vault.set(t, account: s.tokenRef)
            Vault.refreshRedactor()
        }
        Store.shared.put("mcp", s.id, s)
        resetSession(s.id)
        reload()
    }

    func clearToken(_ s: MCPServer) {
        var s = s
        if !s.tokenRef.isEmpty { Vault.delete(s.tokenRef) }
        s.tokenRef = ""
        Store.shared.put("mcp", s.id, s)
        Vault.refreshRedactor()
        resetSession(s.id)
        reload()
    }

    func delete(_ s: MCPServer) {
        if !s.tokenRef.isEmpty { Vault.delete(s.tokenRef) }
        Store.shared.remove("mcp", s.id)
        resetSession(s.id)
        Vault.refreshRedactor()
        reload()
    }

    func setEnabled(_ s: MCPServer, _ on: Bool) {
        var s = s
        s.enabled = on
        Store.shared.put("mcp", s.id, s)
        reload()
    }

    func resetSession(_ id: String) {
        httpSession[id] = nil
        httpReady.remove(id)
        sseSessions[id]?.close()
        sseSessions[id] = nil
    }

    static func statusMessage(_ code: Int, body: String) -> String {
        let b = body.trimmed.prefix(300)
        switch code {
        case 401, 403: return "认证失败（HTTP \(code)）：令牌错误或没有权限。\(b)"
        case 404: return "地址不存在（HTTP 404）。如果是旧版 SSE 服务器，请把传输方式改成 SSE。\(b)"
        case 405: return "服务器不接受这种请求（HTTP 405）。可以试试切换传输方式。\(b)"
        default: return "HTTP \(code)：\(b)"
        }
    }

    // MARK: agent tools

    func agentTools() -> [AgentTool] {
        var out: [AgentTool] = []
        var used = Set<String>()
        for s in servers where s.enabled {
            let group = IntegrationUtil.sanitize(s.name, fallback: s.id)
            for t in s.tools {
                let name = IntegrationUtil.toolName("mcp", group, IntegrationUtil.sanitize(t.name, fallback: "tool"))
                if used.contains(name) { continue }
                used.insert(name)
                let serverId = s.id
                let toolName = t.name
                let desc = ("[MCP·\(s.name)] " + (t.description.isEmpty ? t.name : t.description)).truncated(900)
                out.append(AgentTool(spec: ToolSpec(name: name, description: desc, parameters: IntegrationUtil.schemaDict(t.schemaJSON)),
                                     risk: { _ in .write },
                                     run: { args in await MCPHub.shared.call(server: serverId, tool: toolName, args: args) }))
            }
        }
        return out
    }

    /// `server` may be the server id or its name.
    func call(server: String, tool: String, args: [String: Any]) async -> ToolResult {
        guard let s = servers.first(where: { $0.id == server }) ?? servers.first(where: { $0.name == server }) else {
            return .err("没有这个 MCP 服务器：\(server)")
        }
        do {
            let res = try await rpc(s, "tools/call", ["name": tool, "arguments": args])
            let (text, isErr) = MCPHub.resultText(res)
            return ToolResult(output: Fence.untrusted("mcp:\(s.name)/\(tool)", text.truncated(30000)), isError: isErr)
        } catch {
            return .err("MCP 调用失败：" + ((error as? LocalizedError)?.errorDescription ?? error.localizedDescription))
        }
    }

    /// Connect, list tools (all pages) and cache them. Returns nil on success or a Chinese error.
    func refreshTools(_ serverId: String) async -> String? {
        guard var s = server(serverId) else { return "服务器不存在" }
        resetSession(serverId)
        do {
            var all: [MCPToolInfo] = []
            var cursor: String? = nil
            var pages = 0
            repeat {
                var params: [String: Any] = [:]
                if let c = cursor { params["cursor"] = c }
                let res = try await rpc(s, "tools/list", params)
                if let e = res["error"] as? [String: Any] {
                    return "MCP 出错：" + ((e["message"] as? String) ?? JSON.string(e))
                }
                let r = res["result"] as? [String: Any] ?? [:]
                for t in (r["tools"] as? [[String: Any]]) ?? [] {
                    guard let n = t["name"] as? String else { continue }
                    let schema = (t["inputSchema"] as? [String: Any]) ?? ["type": "object", "properties": [String: Any]()]
                    all.append(MCPToolInfo(name: n, description: (t["description"] as? String) ?? "", schemaJSON: JSON.string(schema)))
                }
                cursor = (r["nextCursor"] as? String)?.nilIfEmpty
                pages += 1
            } while cursor != nil && pages < 20
            s.tools = all
            Store.shared.put("mcp", s.id, s)
            reload()
            return nil
        } catch {
            return (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
        }
    }

    // MARK: JSON-RPC

    private func takeId() -> Int { nextId += 1; return nextId }

    private func rpc(_ s: MCPServer, _ method: String, _ params: [String: Any]?) async throws -> [String: Any] {
        let token = Vault.get(s.tokenRef)
        if s.transport == "sse" {
            let sess = try await sseSession(s, token: token)
            return try await sess.request(id: takeId(), method: method, params: params)
        }
        try await ensureHTTPInit(s, token: token)
        do {
            return try await httpPost(s, token: token, method: method, params: params, id: takeId())
        } catch let e as IntegrationError where e.msg.hasPrefix("SESSION_EXPIRED") {
            resetSession(s.id)
            try await ensureHTTPInit(s, token: token)
            return try await httpPost(s, token: token, method: method, params: params, id: takeId())
        }
    }

    private var initParams: [String: Any] {
        ["protocolVersion": "2025-06-18", "capabilities": [String: Any](),
         "clientInfo": ["name": "Tunyung", "version": "1.0"]]
    }

    private func sseSession(_ s: MCPServer, token: String?) async throws -> MCPSSESession {
        if let x = sseSessions[s.id], !x.closed, x.initialized { return x }
        guard let u = URL(string: s.url.trimmed), u.scheme?.hasPrefix("http") == true else { throw IntegrationError("地址无效：\(s.url)") }
        sseSessions[s.id]?.close()
        let sess = MCPSSESession(url: u, token: token)
        sseSessions[s.id] = sess
        sess.start()
        let res = try await sess.request(id: takeId(), method: "initialize", params: initParams)
        if let e = res["error"] as? [String: Any] {
            throw IntegrationError("初始化失败：" + ((e["message"] as? String) ?? JSON.string(e)))
        }
        await sess.notify(method: "notifications/initialized")
        sess.initialized = true
        return sess
    }

    private func ensureHTTPInit(_ s: MCPServer, token: String?) async throws {
        if httpReady.contains(s.id) { return }
        let res = try await httpPost(s, token: token, method: "initialize", params: initParams, id: takeId())
        if let e = res["error"] as? [String: Any] {
            throw IntegrationError("初始化失败：" + ((e["message"] as? String) ?? JSON.string(e)))
        }
        try? await httpNotify(s, token: token, method: "notifications/initialized")
        httpReady.insert(s.id)
    }

    private func baseRequest(_ s: MCPServer, token: String?) throws -> URLRequest {
        guard let u = URL(string: s.url.trimmed), u.scheme?.hasPrefix("http") == true else { throw IntegrationError("地址无效：\(s.url)") }
        var r = URLRequest(url: u)
        r.httpMethod = "POST"
        r.timeoutInterval = 60
        r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        r.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
        r.setValue("2025-06-18", forHTTPHeaderField: "MCP-Protocol-Version")
        if let sid = httpSession[s.id] { r.setValue(sid, forHTTPHeaderField: "Mcp-Session-Id") }
        if let t = token, !t.isEmpty { r.setValue("Bearer " + t, forHTTPHeaderField: "Authorization") }
        return r
    }

    private func httpNotify(_ s: MCPServer, token: String?, method: String) async throws {
        var r = try baseRequest(s, token: token)
        r.httpBody = JSON.string(["jsonrpc": "2.0", "method": method]).data(using: .utf8)
        _ = try await URLSession.shared.data(for: r)
    }

    private func httpPost(_ s: MCPServer, token: String?, method: String, params: [String: Any]?, id: Int) async throws -> [String: Any] {
        var r = try baseRequest(s, token: token)
        var body: [String: Any] = ["jsonrpc": "2.0", "id": id, "method": method]
        if let p = params { body["params"] = p }
        r.httpBody = JSON.string(body).data(using: .utf8)
        let hadSession = httpSession[s.id] != nil
        let (bytes, resp) = try await URLSession.shared.bytes(for: r)
        guard let h = resp as? HTTPURLResponse else { throw IntegrationError("服务器没有返回 HTTP 响应") }
        if let sid = h.value(forHTTPHeaderField: "Mcp-Session-Id"), !sid.isEmpty { httpSession[s.id] = sid }
        let ctype = (h.value(forHTTPHeaderField: "Content-Type") ?? "").lowercased()
        let wantId = "\(id)"
        if !(200..<300).contains(h.statusCode) {
            var txt = ""
            for try await line in bytes.lines { txt += line + "\n"; if txt.count > 2000 { break } }
            if h.statusCode == 404 && hadSession && method != "initialize" { throw IntegrationError("SESSION_EXPIRED") }
            throw IntegrationError(MCPHub.statusMessage(h.statusCode, body: txt))
        }
        if ctype.contains("text/event-stream") {
            var parser = SSELineParser()
            var fallback: [String: Any]? = nil
            for try await line in bytes.lines {
                guard let ev = parser.feed(line: line) else { continue }
                guard let msg = JSON.object(ev.data) as? [String: Any] else { continue }
                if msg["result"] != nil || msg["error"] != nil {
                    if IntegrationUtil.idString(msg["id"]) == wantId { return msg }
                    if fallback == nil { fallback = msg }
                }
            }
            if let f = fallback { return f }
            throw IntegrationError("服务器的事件流结束了，但没有返回结果")
        }
        var txt = ""
        for try await line in bytes.lines { txt += line + "\n" }
        let t = txt.trimmed
        if t.isEmpty { return ["result": [String: Any]()] }
        if let d = JSON.object(t) as? [String: Any] { return d }
        if let arr = JSON.object(t) as? [[String: Any]] {
            return arr.first { IntegrationUtil.idString($0["id"]) == wantId } ?? arr.first ?? [:]
        }
        throw IntegrationError("服务器返回的不是 JSON：\(t.prefix(200))")
    }

    // MARK: result → text

    static func resultText(_ res: [String: Any]) -> (String, Bool) {
        if let e = res["error"] as? [String: Any] {
            return ("MCP 出错：" + ((e["message"] as? String) ?? JSON.string(e)), true)
        }
        let r = res["result"] as? [String: Any] ?? [:]
        var parts: [String] = []
        for c in (r["content"] as? [[String: Any]]) ?? [] {
            let type = c["type"] as? String ?? ""
            switch type {
            case "text":
                parts.append(c["text"] as? String ?? "")
            case "image":
                let kb = ((c["data"] as? String)?.count ?? 0) * 3 / 4 / 1024
                parts.append("[图片 \(c["mimeType"] as? String ?? "")，约 \(kb)KB]")
            case "audio":
                parts.append("[音频 \(c["mimeType"] as? String ?? "")]")
            case "resource":
                let rsrc = c["resource"] as? [String: Any] ?? [:]
                if let t = rsrc["text"] as? String { parts.append(t) }
                else if let u = rsrc["uri"] as? String { parts.append("[资源] " + u) }
                else { parts.append("[资源]") }
            case "resource_link":
                parts.append("[资源链接] " + (c["uri"] as? String ?? ""))
            default:
                parts.append(JSON.string(c))
            }
        }
        if parts.isEmpty, let sc = r["structuredContent"] { parts.append(JSON.string(sc)) }
        var t = parts.joined(separator: "\n")
        if t.isEmpty { t = JSON.string(r) }
        let isErr = (r["isError"] as? Bool) == true
        return ((isErr ? "（工具报告出错）\n" : "") + t, isErr)
    }
}
