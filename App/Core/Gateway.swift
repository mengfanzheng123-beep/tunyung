import Foundation

enum GatewayError: Error, LocalizedError {
    case http(Int, String)
    case badURL
    case network(String)

    var errorDescription: String? {
        switch self {
        case .badURL:
            return "地址格式不对：Base URL 要以 http:// 或 https:// 开头。"
        case .network(let m):
            return "网络连接失败：\(m)。国外服务可能需要开代理；局域网模型要和手机在同一个 WiFi。"
        case .http(let code, let msg):
            let m = msg.isEmpty ? "" : "\n服务器原话：\(msg)"
            switch code {
            case 401: return "密钥无效或已过期（401）。请检查 API Key 是否填对、是否选对了服务商。" + m
            case 403: return "没有权限（403）：这个 Key 不能用这个模型，或者地区受限。" + m
            case 400: return "请求被拒绝（400）：多半是模型名不对或参数不支持。" + m
            case 402: return "余额不足（402）：账户需要充值。" + m
            case 404: return "地址或模型不存在（404）：检查 Base URL 和模型名。" + m
            case 429: return "请求太频繁或额度用完（429），稍后再试。" + m
            case 0: return msg
            default: return "服务器出错（\(code)）。" + m
            }
        }
    }
}

enum Gateway {
    static func extractMessage(_ body: String) -> String {
        if let o = JSON.object(body) {
            if let d = o as? [String: Any] {
                if let e = d["error"] as? [String: Any], let m = e["message"] as? String { return m }
                if let e = d["error"] as? String { return e }
                if let m = d["message"] as? String { return m }
            }
            if let a = o as? [[String: Any]], let e = a.first?["error"] as? [String: Any], let m = e["message"] as? String { return m }
        }
        return String(body.prefix(300))
    }

    static func isTransient(_ error: Error) -> Bool {
        guard let u = error as? URLError else { return false }
        return [.timedOut, .networkConnectionLost, .cannotConnectToHost, .dnsLookupFailed, .notConnectedToInternet].contains(u.code)
    }

    static func backoff(_ attempt: Int, retryAfter: String?) async throws {
        var secs = pow(2.0, Double(attempt - 1))
        if let ra = retryAfter, let v = Double(ra.trimmed) { secs = min(max(v, 0.5), 30) }
        try await Task.sleep(nanoseconds: UInt64(secs * 1_000_000_000))
    }

    /// Installed by the app: on-device (Apple Foundation Models) streamer.
    static var localStreamer: ((ChatRequestInput, @escaping @MainActor (StreamEvent) -> Void) async throws -> Void)? = nil

    /// Streams one model turn. Events are delivered on the main actor in order.
    static func stream(cfg: ProviderConfig, key: String, input: ChatRequestInput,
                       onEvent: @escaping @MainActor (StreamEvent) -> Void) async throws {
        if cfg.kind == .apple {
            guard let ls = localStreamer else { throw GatewayError.http(0, "此设备不支持端侧模型") }
            try await ls(input, onEvent)
            return
        }
        let adapter = Adapters.forKind(cfg.kind)
        var inp = input
        var attempt = 0
        var usageFallbackDone = false
        while true {
            try Task.checkCancellation()
            let req = try adapter.chatRequest(cfg, key: key, input: inp)
            let bytes: URLSession.AsyncBytes
            let resp: URLResponse
            do {
                (bytes, resp) = try await URLSession.shared.bytes(for: req)
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                if attempt < 3 && isTransient(error) {
                    attempt += 1
                    try await backoff(attempt, retryAfter: nil)
                    continue
                }
                throw GatewayError.network(error.localizedDescription)
            }
            let http = resp as? HTTPURLResponse
            let code = http?.statusCode ?? 200
            if code != 200 {
                var data = Data()
                for try await b in bytes {
                    data.append(b)
                    if data.count > 64_000 { break }
                }
                let body = String(data: data, encoding: .utf8) ?? ""
                if code == 400 && cfg.kind == .openai && inp.includeUsage && !usageFallbackDone {
                    usageFallbackDone = true
                    inp.includeUsage = false
                    continue
                }
                if [429, 500, 502, 503, 504, 529].contains(code) && attempt < 3 {
                    attempt += 1
                    try await backoff(attempt, retryAfter: http?.value(forHTTPHeaderField: "Retry-After"))
                    continue
                }
                throw GatewayError.http(code, Redactor.redact(extractMessage(body)))
            }
            var parser = SSELineParser()
            let decoder = adapter.makeDecoder()
            do {
                for try await line in bytes.lines {
                    if let ev = parser.feed(line: line) {
                        for se in decoder.feed(ev) { await onEvent(se) }
                    }
                }
            } catch {
                if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
                throw GatewayError.network(error.localizedDescription)
            }
            for se in decoder.finish() { await onEvent(se) }
            return
        }
    }

    static func fetchModels(cfg: ProviderConfig, key: String) async throws -> [String] {
        if cfg.kind == .apple { return ["apple-on-device"] }
        let adapter = Adapters.forKind(cfg.kind)
        let req = try adapter.modelsRequest(cfg, key: key)
        let data: Data
        let resp: URLResponse
        do {
            (data, resp) = try await URLSession.shared.data(for: req)
        } catch {
            throw GatewayError.network(error.localizedDescription)
        }
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 200
        guard code == 200 else {
            throw GatewayError.http(code, Redactor.redact(extractMessage(String(data: data, encoding: .utf8) ?? "")))
        }
        return adapter.parseModels(data)
    }
}
