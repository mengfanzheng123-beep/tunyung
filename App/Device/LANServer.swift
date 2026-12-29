import Foundation
import Network
import SwiftUI

/// Phase 6: OpenAI-compatible HTTP API served from the phone on the local network.
/// Off by default, PIN-protected, only alive while the app is in the foreground.
@MainActor
final class LANServer: ObservableObject {
    static let shared = LANServer()

    @Published var running = false
    @Published var port: UInt16 = 8848
    @Published var pin: String = ""
    @Published var log: [String] = []
    @Published var error: String? = nil
    @Published var requestCount = 0

    private var listener: NWListener?

    init() {
        pin = Store.shared.setting("lan_pin") ?? String(format: "%06d", Int.random(in: 0...999_999))
        Store.shared.setSetting("lan_pin", pin)
        if let p = UInt16(Store.shared.setting("lan_port") ?? "") { port = p }
    }

    func regeneratePIN() {
        pin = String(format: "%06d", Int.random(in: 0...999_999))
        Store.shared.setSetting("lan_pin", pin)
    }

    func start() {
        stop()
        error = nil
        do {
            guard let p = NWEndpoint.Port(rawValue: port) else { error = "端口无效"; return }
            let l = try NWListener(using: .tcp, on: p)
            l.stateUpdateHandler = { [weak self] st in
                Task { @MainActor in
                    switch st {
                    case .ready: self?.running = true; self?.add("服务已启动，端口 \(self?.port ?? 0)")
                    case .failed(let e): self?.running = false; self?.error = "启动失败：\(e.localizedDescription)"
                    case .cancelled: self?.running = false
                    default: break
                    }
                }
            }
            l.newConnectionHandler = { [weak self] conn in
                Task { @MainActor in self?.accept(conn) }
            }
            l.start(queue: .main)
            listener = l
            Store.shared.setSetting("lan_port", "\(port)")
        } catch {
            self.error = "启动失败：\(error.localizedDescription)"
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        running = false
    }

    private func add(_ s: String) {
        let df = DateFormatter(); df.dateFormat = "HH:mm:ss"
        log.insert("[\(df.string(from: Date()))] " + s, at: 0)
        if log.count > 200 { log.removeLast(log.count - 200) }
    }

    // MARK: connection handling

    private func accept(_ conn: NWConnection) {
        conn.start(queue: .main)
        receive(conn, buffer: Data())
    }

    private func receive(_ conn: NWConnection, buffer: Data) {
        conn.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, isComplete, err in
            Task { @MainActor in
                guard let self = self else { return }
                var buf = buffer
                if let d = data { buf.append(d) }
                if let req = HTTPRequest.parse(buf) {
                    await self.handle(req, conn)
                } else if isComplete || err != nil || buf.count > 8 << 20 {
                    conn.cancel()
                } else {
                    self.receive(conn, buffer: buf)
                }
            }
        }
    }

    private func send(_ conn: NWConnection, status: Int, json: Any) {
        let body = Data(JSON.string(json).utf8)
        let head = "HTTP/1.1 \(status) \(status == 200 ? "OK" : "Error")\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        var d = Data(head.utf8); d.append(body)
        conn.send(content: d, completion: .contentProcessed { _ in conn.cancel() })
    }

    private func sendRaw(_ conn: NWConnection, _ s: String, close: Bool = false) {
        conn.send(content: Data(s.utf8), completion: .contentProcessed { _ in if close { conn.cancel() } })
    }

    private func handle(_ req: HTTPRequest, _ conn: NWConnection) async {
        requestCount += 1
        add("\(req.method) \(req.path)")
        if req.method == "OPTIONS" {
            sendRaw(conn, "HTTP/1.1 204 No Content\r\nAccess-Control-Allow-Origin: *\r\nAccess-Control-Allow-Headers: *\r\nAccess-Control-Allow-Methods: GET, POST, OPTIONS\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", close: true)
            return
        }
        if req.path == "/" || req.path == "/health" {
            send(conn, status: 200, json: ["ok": true, "name": "Tunyung LAN API"]); return
        }
        let auth = req.headers["authorization"] ?? ""
        guard auth == "Bearer \(pin)" else {
            add("拒绝：PIN 不对")
            send(conn, status: 401, json: ["error": ["message": "需要 Authorization: Bearer <PIN>", "type": "auth"]]); return
        }
        let ps = AppState.shared.providers
        if req.method == "GET" && req.path.hasPrefix("/v1/models") {
            let data = ps.flatMap { p in (p.models.isEmpty ? [p.model] : p.models).map { ["id": $0, "object": "model", "owned_by": p.name] } }
            send(conn, status: 200, json: ["object": "list", "data": data]); return
        }
        guard req.method == "POST" && req.path.hasPrefix("/v1/chat/completions") else {
            send(conn, status: 404, json: ["error": ["message": "不支持的路径：\(req.path)"]]); return
        }
        let body = JSON.dict(String(data: req.body, encoding: .utf8) ?? "")
        let model = body["model"] as? String ?? ""
        guard var cfg = ps.first(where: { $0.model == model || $0.models.contains(model) }) ?? AppState.shared.activeProvider else {
            send(conn, status: 400, json: ["error": ["message": "手机上还没有配置模型"]]); return
        }
        if !model.isEmpty && (cfg.models.contains(model) || cfg.model == model) { cfg.model = model }
        var system = ""
        var msgs: [ChatMessage] = []
        for m in body["messages"] as? [[String: Any]] ?? [] {
            let role = m["role"] as? String ?? "user"
            var text = ""
            if let s = m["content"] as? String { text = s }
            else if let parts = m["content"] as? [[String: Any]] { text = parts.compactMap { $0["text"] as? String }.joined(separator: "\n") }
            switch role {
            case "system": system += (system.isEmpty ? "" : "\n") + text
            case "assistant": msgs.append(ChatMessage(role: .assistant, text: text))
            default: msgs.append(ChatMessage(role: .user, text: text))
            }
        }
        let stream = body["stream"] as? Bool ?? false
        let input = ChatRequestInput(model: cfg.model, system: system, messages: msgs, tools: [],
                                     maxTokens: (body["max_tokens"] as? Int) ?? 4096)
        let key = Vault.get(cfg.keyRef) ?? ""
        let id = "chatcmpl-" + UUID().uuidString.prefix(12).lowercased()
        let created = Int(Date().timeIntervalSince1970)
        if stream {
            sendRaw(conn, "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n")
            let mdl = cfg.model
            do {
                try await Gateway.stream(cfg: cfg, key: key, input: input) { [weak self] ev in
                    var delta: [String: Any]? = nil
                    switch ev {
                    case .text(let t): delta = ["content": t]
                    case .reasoning(let r): delta = ["reasoning_content": r]
                    default: break
                    }
                    if let d = delta {
                        let chunk: [String: Any] = ["id": id, "object": "chat.completion.chunk", "created": created, "model": mdl,
                                                    "choices": [["index": 0, "delta": d, "finish_reason": NSNull()]]]
                        self?.sendRaw(conn, "data: " + JSON.string(chunk) + "\n\n")
                    }
                }
                let fin: [String: Any] = ["id": id, "object": "chat.completion.chunk", "created": created, "model": mdl,
                                          "choices": [["index": 0, "delta": [String: Any](), "finish_reason": "stop"]]]
                sendRaw(conn, "data: " + JSON.string(fin) + "\n\ndata: [DONE]\n\n", close: true)
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                sendRaw(conn, "data: " + JSON.string(["error": ["message": msg]]) + "\n\ndata: [DONE]\n\n", close: true)
                add("错误：\(msg.prefix(80))")
            }
        } else {
            let text = Ref(""), reasoning = Ref(""), usage = Ref((0, 0))
            do {
                try await Gateway.stream(cfg: cfg, key: key, input: input) { ev in
                    switch ev {
                    case .text(let t): text.v += t
                    case .reasoning(let r): reasoning.v += r
                    case .usage(let i, let o): usage.v = (i, o)
                    default: break
                    }
                }
                var msg: [String: Any] = ["role": "assistant", "content": text.v]
                if !reasoning.v.isEmpty { msg["reasoning_content"] = reasoning.v }
                send(conn, status: 200, json: ["id": id, "object": "chat.completion", "created": created, "model": cfg.model,
                                               "choices": [["index": 0, "message": msg, "finish_reason": "stop"]],
                                               "usage": ["prompt_tokens": usage.v.0, "completion_tokens": usage.v.1,
                                                         "total_tokens": usage.v.0 + usage.v.1]])
            } catch {
                let msg = (error as? LocalizedError)?.errorDescription ?? error.localizedDescription
                send(conn, status: 502, json: ["error": ["message": msg]])
                add("错误：\(msg.prefix(80))")
            }
        }
    }

    static func localIPs() -> [String] {
        var out: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return [] }
        defer { freeifaddrs(ifaddr) }
        var ptr: UnsafeMutablePointer<ifaddrs>? = first
        while let p = ptr {
            let ifa = p.pointee
            if let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                let name = String(cString: ifa.ifa_name)
                if name.hasPrefix("en") || name.hasPrefix("bridge") {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                        out.append(String(cString: host))
                    }
                }
            }
            ptr = ifa.ifa_next
        }
        return out
    }
}

struct HTTPRequest {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    static func parse(_ data: Data) -> HTTPRequest? {
        let sep = Data("\r\n\r\n".utf8)
        guard let r = data.range(of: sep) else { return nil }
        guard let head = String(data: data.subdata(in: data.startIndex..<r.lowerBound), encoding: .utf8) else { return nil }
        let lines = head.components(separatedBy: "\r\n")
        let first = lines.first?.split(separator: " ").map(String.init) ?? []
        guard first.count >= 2 else { return nil }
        var headers: [String: String] = [:]
        for l in lines.dropFirst() {
            if let i = l.firstIndex(of: ":") {
                headers[l[..<i].lowercased()] = String(l[l.index(after: i)...]).trimmed
            }
        }
        let len = Int(headers["content-length"] ?? "0") ?? 0
        let body = data.subdata(in: r.upperBound..<data.endIndex)
        if body.count < len { return nil }
        return HTTPRequest(method: first[0].uppercased(), path: first[1], headers: headers, body: body.prefix(len))
    }
}

struct LANServerView: View {
    @ObservedObject private var server = LANServer.shared
    @State private var portText = ""

    var body: some View {
        Form {
            Section {
                Toggle("开启局域网 API", isOn: Binding(get: { server.running }, set: { $0 ? server.start() : server.stop() }))
                if let e = server.error { Text(e).foregroundStyle(.red).font(.footnote) }
                HStack {
                    Text("端口")
                    TextField("8848", text: $portText)
                        .keyboardType(.numberPad).multilineTextAlignment(.trailing)
                        .onSubmit { if let p = UInt16(portText) { server.port = p } }
                }
                HStack {
                    Text("PIN")
                    Spacer()
                    Text(server.pin).font(.body.monospaced()).textSelection(.enabled)
                    Button("换一个") { server.regeneratePIN() }
                }
            } footer: {
                Text("默认关闭。开启后，同一 WiFi 下的电脑可以把手机当成 OpenAI 兼容接口来用（转发到你在手机上配置的模型，用的是手机里的 Key，但 Key 本身不会外泄）。必须带 PIN。App 切到后台或锁屏后服务会暂停。")
            }
            Section("连接地址") {
                let ips = LANServer.localIPs()
                if ips.isEmpty { Text("没有检测到 WiFi 地址，请连接 WiFi。").foregroundStyle(.secondary) }
                ForEach(ips, id: \.self) { ip in
                    let base = "http://\(ip):\(server.port)/v1"
                    HStack {
                        Text(base).font(.callout.monospaced()).textSelection(.enabled)
                        Spacer()
                        Button { UIPasteboard.general.string = base } label: { Image(systemName: "doc.on.doc") }
                    }
                }
                if let ip = ips.first {
                    let curl = "curl http://\(ip):\(server.port)/v1/chat/completions -H \"Authorization: Bearer \(server.pin)\" -H \"Content-Type: application/json\" -d '{\"model\":\"\(AppState.shared.activeProvider?.model ?? "")\",\"messages\":[{\"role\":\"user\",\"content\":\"你好\"}]}'"
                    Text(curl).font(.caption.monospaced()).textSelection(.enabled)
                    Button("复制测试命令") { UIPasteboard.general.string = curl }
                }
            }
            Section("请求日志（\(server.requestCount)）") {
                if server.log.isEmpty { Text("暂无").foregroundStyle(.secondary) }
                ForEach(server.log, id: \.self) { Text($0).font(.caption.monospaced()) }
            }
        }
        .onAppear { portText = "\(server.port)" }
        .navigationTitle("局域网 API")
    }
}
