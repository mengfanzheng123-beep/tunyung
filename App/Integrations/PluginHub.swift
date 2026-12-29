import Foundation

// MARK: - Models (stored as kind "plugin")

struct APIPlugin: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var name: String = ""
    var baseURL: String = ""
    /// "none" | "bearer" | "header" | "query"
    var authType: String = "none"
    /// Header name (authType "header") or query parameter name (authType "query").
    var authHeader: String = "X-API-Key"
    /// Keychain account of the secret ("" = none). Never the secret itself.
    var secretRef: String = ""
    var specJSON: String = ""
    var enabled: Bool = true
}

struct APIParam {
    var name: String
    var location: String      // path | query | header
    var required: Bool
    var schema: [String: Any]
    var description: String
}

struct APIOperation: Identifiable {
    var id: String { opId }
    var opId: String
    var method: String        // upper-case
    var path: String
    var summary: String
    var params: [APIParam]
    var bodySchema: [String: Any]?
    var bodyRequired: Bool

    var isReadOnly: Bool { method == "GET" || method == "HEAD" }

    /// Merged JSON schema for the tool: path/query/header params + `body`.
    var toolSchema: [String: Any] {
        var props: [String: Any] = [:]
        var req: [String] = []
        for p in params {
            var sch = p.schema
            if sch["type"] == nil && sch["anyOf"] == nil && sch["oneOf"] == nil { sch["type"] = "string" }
            if !p.description.isEmpty && sch["description"] == nil { sch["description"] = p.description }
            props[p.name] = sch
            if p.required && !req.contains(p.name) { req.append(p.name) }
        }
        if let b = bodySchema {
            var sch = b
            if sch["description"] == nil { sch["description"] = "JSON 请求体" }
            props["body"] = sch
            if bodyRequired { req.append("body") }
        }
        return ["type": "object", "properties": props, "required": req]
    }

    /// Example argument JSON for the test-call screen.
    var exampleArgs: String {
        var d: [String: Any] = [:]
        for p in params {
            let t = p.schema["type"] as? String ?? "string"
            switch t {
            case "integer", "number": d[p.name] = 0
            case "boolean": d[p.name] = false
            default: d[p.name] = ""
            }
        }
        if bodySchema != nil { d["body"] = [String: Any]() }
        return JSON.string(d, pretty: true)
    }
}

// MARK: - OpenAPI parsing

enum OpenAPIParser {
    static let methods = ["get", "post", "put", "patch", "delete", "head", "options"]

    /// Returns (title, servers[0].url, operations) or a Chinese error.
    static func parse(_ text: String) -> (title: String, server: String, ops: [APIOperation])? {
        guard let root = JSON.object(text.trimmed) as? [String: Any] else { return nil }
        let info = root["info"] as? [String: Any] ?? [:]
        let title = info["title"] as? String ?? ""
        var server = ""
        if let servers = root["servers"] as? [[String: Any]], let first = servers.first, var u = first["url"] as? String {
            if let vars = first["variables"] as? [String: Any] {
                for (k, v) in vars {
                    if let vd = v as? [String: Any], let def = vd["default"] { u = u.replacingOccurrences(of: "{\(k)}", with: "\(def)") }
                }
            }
            server = u
        }
        var ops: [APIOperation] = []
        var usedIds = Set<String>()
        let paths = root["paths"] as? [String: Any] ?? [:]
        for path in paths.keys.sorted() {
            guard let rawItem = paths[path], let item = shallow(rawItem, root) as? [String: Any] else { continue }
            let common = (item["parameters"] as? [Any]) ?? []
            for m in methods {
                guard let op = item[m] as? [String: Any] else { continue }
                var params: [APIParam] = []
                for raw in common + ((op["parameters"] as? [Any]) ?? []) {
                    guard let p = shallow(raw, root) as? [String: Any],
                          let name = p["name"] as? String, let loc = p["in"] as? String,
                          loc == "path" || loc == "query" || loc == "header" else { continue }
                    let strSchema: [String: Any] = ["type": "string"]
                    let rawSchema: Any = p["schema"] ?? strSchema
                    let schema = (deref(rawSchema, root, 0) as? [String: Any]) ?? strSchema
                    let np = APIParam(name: name, location: loc, required: (p["required"] as? Bool) == true || loc == "path",
                                      schema: schema, description: p["description"] as? String ?? "")
                    params.removeAll { $0.name == name && $0.location == loc }
                    params.append(np)
                }
                var bodySchema: [String: Any]? = nil
                var bodyRequired = false
                let rawBody: Any = op["requestBody"] ?? NSNull()
                if let rb = shallow(rawBody, root) as? [String: Any] {
                    bodyRequired = (rb["required"] as? Bool) == true
                    let content = rb["content"] as? [String: Any] ?? [:]
                    var media: [String: Any]? = content["application/json"] as? [String: Any]
                    if media == nil {
                        for (k, v) in content where k.lowercased().contains("json") { media = v as? [String: Any]; break }
                    }
                    if let md = media {
                        let objSchema: [String: Any] = ["type": "object"]
                        let rawMS: Any = md["schema"] ?? objSchema
                        bodySchema = (deref(rawMS, root, 0) as? [String: Any]) ?? objSchema
                    } else if !content.isEmpty {
                        bodySchema = ["type": "object", "description": "请求体（服务器要求非 JSON 格式，可能无法调用）"]
                    }
                }
                var opId = (op["operationId"] as? String)?.trimmed ?? ""
                if opId.isEmpty { opId = m + "_" + path }
                opId = IntegrationUtil.sanitize(opId, fallback: m)
                var unique = opId
                var n = 2
                while usedIds.contains(unique) { unique = opId + "_\(n)"; n += 1 }
                usedIds.insert(unique)
                let summary = (op["summary"] as? String) ?? (op["description"] as? String) ?? ""
                ops.append(APIOperation(opId: unique, method: m.uppercased(), path: path, summary: summary,
                                        params: params, bodySchema: bodySchema, bodyRequired: bodyRequired))
            }
        }
        return (title, server, ops)
    }

    /// Resolve only a top-level local `$ref` (follows chains up to 5 hops).
    static func shallow(_ any: Any, _ root: [String: Any]) -> Any {
        var cur = any
        for _ in 0..<5 {
            guard let d = cur as? [String: Any], let ref = d["$ref"] as? String, ref.hasPrefix("#/") else { return cur }
            var node: Any = root
            for comp in ref.dropFirst(2).split(separator: "/") {
                let key = String(comp).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                guard let cd = node as? [String: Any], let next = cd[key] else { return cur }
                node = next
            }
            cur = node
        }
        return cur
    }

    /// Inline local `$ref`s (depth-limited to avoid cycles).
    static func deref(_ any: Any, _ root: [String: Any], _ depth: Int) -> Any {
        if depth > 12 { return ["type": "object"] }
        if let d = any as? [String: Any] {
            if let ref = d["$ref"] as? String {
                guard ref.hasPrefix("#/") else { return ["type": "object", "description": "外部引用：\(ref)"] }
                var cur: Any = root
                for comp in ref.dropFirst(2).split(separator: "/") {
                    let key = String(comp).replacingOccurrences(of: "~1", with: "/").replacingOccurrences(of: "~0", with: "~")
                    guard let cd = cur as? [String: Any], let next = cd[key] else { return ["type": "object"] }
                    cur = next
                }
                return deref(cur, root, depth + 1)
            }
            var out: [String: Any] = [:]
            for (k, v) in d { out[k] = deref(v, root, depth + 1) }
            return out
        }
        if let a = any as? [Any] { return a.map { deref($0, root, depth + 1) } }
        return any
    }

    static func looksLikeYAML(_ text: String) -> Bool {
        let t = text.trimmed
        return !t.hasPrefix("{") && (t.hasPrefix("openapi:") || t.hasPrefix("swagger:") || t.contains("\npaths:") || t.hasPrefix("---"))
    }
}

// MARK: - Hub

@MainActor
final class PluginHub: ObservableObject {
    static let shared = PluginHub()

    @Published private(set) var plugins: [APIPlugin] = []
    private var cache: [String: (Int, [APIOperation])] = [:]

    private init() { reload() }

    func reload() {
        plugins = Store.shared.list("plugin", APIPlugin.self).sorted { $0.name.localizedCompare($1.name) == .orderedAscending }
    }

    func plugin(_ id: String) -> APIPlugin? { plugins.first { $0.id == id } }

    func operations(_ p: APIPlugin) -> [APIOperation] {
        let h = p.specJSON.hashValue
        if let c = cache[p.id], c.0 == h { return c.1 }
        let ops = OpenAPIParser.parse(p.specJSON)?.ops ?? []
        cache[p.id] = (h, ops)
        return ops
    }

    func save(_ p: APIPlugin, secret: String?) {
        var p = p
        if let s = secret?.trimmed, !s.isEmpty {
            if p.secretRef.isEmpty { p.secretRef = "plugin_secret_" + p.id }
            Vault.set(s, account: p.secretRef)
            Vault.refreshRedactor()
        }
        Store.shared.put("plugin", p.id, p)
        reload()
    }

    func clearSecret(_ p: APIPlugin) {
        var p = p
        if !p.secretRef.isEmpty { Vault.delete(p.secretRef) }
        p.secretRef = ""
        Store.shared.put("plugin", p.id, p)
        Vault.refreshRedactor()
        reload()
    }

    func delete(_ p: APIPlugin) {
        if !p.secretRef.isEmpty { Vault.delete(p.secretRef) }
        Store.shared.remove("plugin", p.id)
        cache[p.id] = nil
        Vault.refreshRedactor()
        reload()
    }

    func setEnabled(_ p: APIPlugin, _ on: Bool) {
        var p = p
        p.enabled = on
        Store.shared.put("plugin", p.id, p)
        reload()
    }

    /// Validate spec text and build a plugin (not yet saved). Returns (plugin, message).
    func makePlugin(specText: String, name: String, sourceURL: URL?) -> (APIPlugin?, String) {
        let t = specText.trimmed
        if t.isEmpty { return (nil, "内容是空的") }
        if OpenAPIParser.looksLikeYAML(t) {
            return (nil, "暂不支持 YAML 格式。请把规范转换成 JSON（很多 API 文档页有“下载 JSON”，或用 YAML→JSON 转换工具）后再导入。")
        }
        guard let parsed = OpenAPIParser.parse(t) else { return (nil, "不是有效的 JSON。") }
        let root = JSON.dict(t)
        if root["swagger"] != nil { return (nil, "这是 Swagger 2.0 规范，目前只支持 OpenAPI 3.x。") }
        if let v = root["openapi"] as? String, !v.hasPrefix("3") { return (nil, "只支持 OpenAPI 3.x（这个是 \(v)）。") }
        if parsed.ops.isEmpty { return (nil, "规范里没有找到任何接口（paths 为空）。") }
        var base = parsed.server
        if base.isEmpty || base.hasPrefix("/") {
            if let src = sourceURL, let scheme = src.scheme, let host = src.host {
                let port = src.port.map { ":\($0)" } ?? ""
                base = scheme + "://" + host + port + base
            }
        }
        var p = APIPlugin()
        let n = name.trimmed.isEmpty ? (parsed.title.isEmpty ? "plugin" : parsed.title) : name.trimmed
        p.name = n
        p.baseURL = base
        p.specJSON = t
        var msg = "解析成功：\(parsed.ops.count) 个接口"
        if parsed.ops.count > 60 { msg += "（只有前 60 个会提供给智能体）" }
        if base.isEmpty { msg += "。⚠️ 规范里没有服务器地址，请手动填写基础地址。" }
        return (p, msg)
    }

    /// Build a plugin from the quick form: url template with {param}.
    func makeQuickPlugin(name: String, method: String, urlTemplate: String, description: String) -> (APIPlugin?, String) {
        let tpl = urlTemplate.trimmed
        let probe = tpl.replacingOccurrences(of: "{", with: "").replacingOccurrences(of: "}", with: "")
        guard let pu = URL(string: probe), let scheme = pu.scheme, scheme.hasPrefix("http"), let host = pu.host else {
            return (nil, "URL 无效，要以 http:// 或 https:// 开头")
        }
        guard let schemeEnd = tpl.range(of: "://") else { return (nil, "URL 无效") }
        let afterScheme = tpl[schemeEnd.upperBound...]
        let pathStart = afterScheme.firstIndex(where: { $0 == "/" || $0 == "?" })
        let hostPart = pathStart.map { String(afterScheme[afterScheme.startIndex..<$0]) } ?? String(afterScheme)
        var rest = pathStart.map { String(afterScheme[$0...]) } ?? "/"
        _ = host
        var queryTpl = ""
        if let q = rest.firstIndex(of: "?") {
            queryTpl = String(rest[rest.index(after: q)...])
            rest = String(rest[rest.startIndex..<q])
        }
        if rest.isEmpty { rest = "/" }
        var params: [[String: Any]] = []
        func names(_ s: String) -> [String] {
            var out: [String] = []
            var cur = ""
            var inside = false
            for ch in s {
                if ch == "{" { inside = true; cur = "" }
                else if ch == "}" { if inside && !cur.isEmpty && !out.contains(cur) { out.append(cur) }; inside = false }
                else if inside { cur.append(ch) }
            }
            return out
        }
        for n in names(rest) {
            params.append(["name": n, "in": "path", "required": true, "schema": ["type": "string"]])
        }
        var fixedQuery: [String] = []
        for pair in queryTpl.split(separator: "&") {
            let kv = pair.split(separator: "=", maxSplits: 1).map(String.init)
            guard let k = kv.first, !k.isEmpty else { continue }
            let v = kv.count > 1 ? kv[1] : ""
            if v.hasPrefix("{") && v.hasSuffix("}") && v.count > 2 {
                params.append(["name": k, "in": "query", "required": true, "schema": ["type": "string"]])
            } else {
                fixedQuery.append(String(pair))
            }
        }
        if !fixedQuery.isEmpty { return (nil, "URL 里的固定查询参数（\(fixedQuery.joined(separator: "&"))）请改成 {参数} 形式，或写进基础地址后面的路径里。") }
        let m = method.lowercased()
        var op: [String: Any] = ["operationId": IntegrationUtil.sanitize(name, fallback: "call"),
                                 "summary": description.trimmed.isEmpty ? name : description.trimmed,
                                 "parameters": params]
        if m != "get" && m != "head" && m != "delete" {
            op["requestBody"] = ["required": false, "content": ["application/json": ["schema": ["type": "object", "description": "JSON 请求体"]]]]
        }
        let spec: [String: Any] = [
            "openapi": "3.0.0",
            "info": ["title": name, "version": "1.0"],
            "servers": [["url": scheme + "://" + hostPart]],
            "paths": [rest: [m: op]],
        ]
        var p = APIPlugin()
        p.name = name.trimmed.isEmpty ? "http" : name.trimmed
        p.baseURL = scheme + "://" + hostPart
        p.specJSON = JSON.string(spec, pretty: true)
        return (p, "已生成 1 个接口")
    }

    func fetchSpec(_ urlString: String) async -> (String?, String) {
        guard let u = URL(string: urlString.trimmed), u.scheme?.hasPrefix("http") == true else { return (nil, "URL 无效") }
        var r = URLRequest(url: u)
        r.timeoutInterval = 30
        r.setValue("application/json, */*", forHTTPHeaderField: "Accept")
        do {
            let (data, resp) = try await URLSession.shared.data(for: r)
            if let h = resp as? HTTPURLResponse, !(200..<300).contains(h.statusCode) { return (nil, "下载失败：HTTP \(h.statusCode)") }
            guard let s = String(data: data, encoding: .utf8) else { return (nil, "内容不是文本") }
            return (s, "已下载 \(data.count) 字节")
        } catch {
            return (nil, "下载失败：" + error.localizedDescription)
        }
    }

    // MARK: agent tools

    func agentTools() -> [AgentTool] {
        var out: [AgentTool] = []
        var used = Set<String>()
        for p in plugins where p.enabled {
            let group = IntegrationUtil.sanitize(p.name, fallback: p.id)
            for op in operations(p).prefix(60) {
                let name = IntegrationUtil.toolName("api", group, op.opId)
                if used.contains(name) { continue }
                used.insert(name)
                let pid = p.id
                let opId = op.opId
                let readOnly = op.isReadOnly
                let desc = ("[插件·\(p.name)] \(op.method) \(op.path)" + (op.summary.isEmpty ? "" : "：" + op.summary)).truncated(900)
                out.append(AgentTool(spec: ToolSpec(name: name, description: desc, parameters: op.toolSchema),
                                     risk: { _ in readOnly ? .safe : .write },
                                     run: { args in await PluginHub.shared.execute(pluginId: pid, opId: opId, args: args) }))
            }
        }
        return out
    }

    func execute(pluginId: String, opId: String, args: [String: Any]) async -> ToolResult {
        guard let p = plugin(pluginId) else { return .err("插件不存在") }
        guard let op = operations(p).first(where: { $0.opId == opId }) else { return .err("接口不存在：\(opId)") }
        return await execute(p, op, args)
    }

    func execute(_ p: APIPlugin, _ op: APIOperation, _ args: [String: Any]) async -> ToolResult {
        var path = op.path
        var query: [URLQueryItem] = []
        var headers: [String: String] = [:]
        var pathAllowed = CharacterSet.urlPathAllowed
        pathAllowed.remove(charactersIn: "/?#")
        for prm in op.params {
            guard let v = args[prm.name], !(v is NSNull) else {
                if prm.required { return .err("缺少必填参数：\(prm.name)") }
                continue
            }
            let sv: String
            if let s = v as? String { sv = s }
            else if let b = v as? Bool { sv = b ? "true" : "false" }
            else if JSONSerialization.isValidJSONObject(v) { sv = JSON.string(v) }
            else { sv = "\(v)" }
            switch prm.location {
            case "path":
                path = path.replacingOccurrences(of: "{\(prm.name)}", with: sv.addingPercentEncoding(withAllowedCharacters: pathAllowed) ?? sv)
            case "query":
                if let arr = v as? [Any] { for x in arr { query.append(URLQueryItem(name: prm.name, value: "\(x)")) } }
                else { query.append(URLQueryItem(name: prm.name, value: sv)) }
            default:
                headers[prm.name] = sv
            }
        }
        var base = p.baseURL.trimmed
        while base.hasSuffix("/") { base.removeLast() }
        if base.isEmpty { return .err("插件没有基础地址，请在插件设置里填写") }
        let secret = Vault.get(p.secretRef) ?? ""
        if p.authType == "query" && !secret.isEmpty && !p.authHeader.trimmed.isEmpty {
            query.append(URLQueryItem(name: p.authHeader.trimmed, value: secret))
        }
        guard var comps = URLComponents(string: base + (path.hasPrefix("/") ? path : "/" + path)) else { return .err("地址无效：\(base + path)") }
        if !query.isEmpty { comps.queryItems = (comps.queryItems ?? []) + query }
        guard let url = comps.url else { return .err("地址无效") }
        var r = URLRequest(url: url)
        r.httpMethod = op.method
        r.timeoutInterval = 60
        r.setValue("application/json, text/plain, */*", forHTTPHeaderField: "Accept")
        for (k, v) in headers { r.setValue(v, forHTTPHeaderField: k) }
        if !secret.isEmpty {
            if p.authType == "bearer" { r.setValue("Bearer " + secret, forHTTPHeaderField: "Authorization") }
            else if p.authType == "header" && !p.authHeader.trimmed.isEmpty { r.setValue(secret, forHTTPHeaderField: p.authHeader.trimmed) }
        } else if p.authType != "none" {
            return .err("这个插件需要密钥，但还没有保存。请在 资源→插件 里填写。")
        }
        if op.bodySchema != nil, let b = args["body"], !(b is NSNull) {
            if let s = b as? String {
                r.httpBody = s.data(using: .utf8)
            } else {
                r.httpBody = JSON.string(b).data(using: .utf8)
            }
            r.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        do {
            let (data, resp) = try await URLSession.shared.data(for: r)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            var text = String(data: data, encoding: .utf8) ?? "（二进制内容 \(data.count) 字节）"
            if let o = JSON.object(text), JSONSerialization.isValidJSONObject(o) { text = JSON.string(o, pretty: true) }
            let out = "HTTP \(code)\n" + Redactor.redact(text).truncated(12000)
            return ToolResult(output: Fence.untrusted("api:\(p.name)/\(op.opId)", out), isError: code >= 400 || code == 0)
        } catch {
            return .err("请求失败：" + error.localizedDescription)
        }
    }
}
