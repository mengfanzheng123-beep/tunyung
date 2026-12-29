import Foundation

// MARK: - Text helpers shared by knowledge + memory search

enum KBText {
    static func isCJK(_ v: UInt32) -> Bool {
        return (0x4E00...0x9FFF).contains(v) || (0x3400...0x4DBF).contains(v) || (0xF900...0xFAFF).contains(v)
            || (0x3040...0x30FF).contains(v) || (0xAC00...0xD7AF).contains(v) || (0x20000...0x2A6DF).contains(v)
    }

    /// Search terms: latin/digit words (>=2 chars, lowercased) + CJK bigrams (single CJK char if run is 1).
    static func terms(_ q: String, cap: Int = 16) -> [String] {
        var out: [String] = []
        var seen = Set<String>()
        func add(_ t: String) {
            if t.isEmpty || seen.contains(t) || out.count >= cap { return }
            seen.insert(t); out.append(t)
        }
        var cjkRun: [Character] = []
        var word = ""
        func flushCJK() {
            if cjkRun.count == 1 { add(String(cjkRun[0])) }
            else if cjkRun.count >= 2 {
                for i in 0..<(cjkRun.count - 1) { add(String(cjkRun[i]) + String(cjkRun[i + 1])) }
            }
            cjkRun.removeAll()
        }
        func flushWord() {
            if word.count >= 2 { add(word.lowercased()) }
            word = ""
        }
        for ch in q {
            let v = ch.unicodeScalars.first?.value ?? 0
            if isCJK(v) {
                flushWord(); cjkRun.append(ch)
            } else if ch.isLetter || ch.isNumber {
                flushCJK(); word.append(ch)
            } else {
                flushCJK(); flushWord()
            }
        }
        flushCJK(); flushWord()
        return out
    }

    /// FTS5 MATCH expression: each whitespace/punctuation token quoted, OR-joined. nil when nothing usable.
    static func ftsQuery(_ q: String) -> String? {
        var toks: [String] = []
        var cur = ""
        for ch in q {
            if ch.isLetter || ch.isNumber { cur.append(ch) } else { if !cur.isEmpty { toks.append(cur) }; cur = "" }
        }
        if !cur.isEmpty { toks.append(cur) }
        let quoted = toks.prefix(16).map { "\"" + $0.replacingOccurrences(of: "\"", with: "") + "\"" }
        return quoted.isEmpty ? nil : quoted.joined(separator: " OR ")
    }

    /// ~size chars per chunk, `overlap` chars carried over, split on paragraph/sentence boundaries.
    static func chunk(_ text: String, size: Int = 700, overlap: Int = 120) -> [String] {
        let clean = text.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\r", with: "\n")
        let boundaries: Set<Character> = ["。", "！", "？", ".", "!", "?", "\n", "；", ";"]
        var pieces: [String] = []
        var cur = ""
        for ch in clean {
            cur.append(ch)
            if boundaries.contains(ch) { pieces.append(cur); cur = "" }
        }
        if !cur.isEmpty { pieces.append(cur) }

        var chunks: [String] = []
        var buf = ""
        func emit() {
            let t = buf.trimmed
            if !t.isEmpty { chunks.append(t) }
            let tail = String(buf.suffix(overlap))
            buf = tail
        }
        for p in pieces {
            if p.count > size {
                if buf.trimmed.count > overlap { emit() }
                // hard-split very long piece
                var rest = Substring(p)
                while !rest.isEmpty {
                    let take = rest.prefix(size - min(overlap, buf.count))
                    buf += take
                    rest = rest.dropFirst(take.count)
                    if buf.count >= size { emit() }
                }
                continue
            }
            if buf.count + p.count > size && buf.trimmed.count > overlap { emit() }
            buf += p
        }
        let last = buf.trimmed
        if !last.isEmpty {
            // avoid emitting a chunk that is only the overlap tail of the previous one
            if let prev = chunks.last, prev.hasSuffix(last) {} else { chunks.append(last) }
        }
        return chunks
    }
}

// MARK: - Knowledge store

enum KnowledgeStore {
    static let kind = "kb"

    // MARK: CRUD

    @MainActor static func all() -> [KnowledgeBase] {
        Store.shared.list(kind, KnowledgeBase.self).sorted { $0.created > $1.created }
    }

    @MainActor static func get(_ id: String) -> KnowledgeBase? { Store.shared.get(kind, id, KnowledgeBase.self) }

    @MainActor static func save(_ kb: KnowledgeBase) { Store.shared.put(kind, kb.id, kb) }

    @MainActor @discardableResult
    static func create(name: String) -> KnowledgeBase {
        var kb = KnowledgeBase(name: name.trimmed.isEmpty ? "我的知识库" : name.trimmed)
        kb.embedModel = defaultEmbedModel()
        save(kb)
        return kb
    }

    /// Resolve by id or (case-insensitive) name.
    @MainActor static func resolve(_ idOrName: String) -> KnowledgeBase? {
        let k = idOrName.trimmed
        guard !k.isEmpty else { return nil }
        let list = all()
        return list.first { $0.id == k } ?? list.first { $0.name.lowercased() == k.lowercased() }
            ?? list.first { $0.name.lowercased().contains(k.lowercased()) }
    }

    @MainActor static func deleteKB(_ id: String) {
        let db = Store.shared.db
        db.run("DELETE FROM kb_chunks WHERE kb_id=?", [id])
        if db.hasFTS { db.run("DELETE FROM kb_fts WHERE kb_id=?", [id]) }
        Store.shared.remove(kind, id)
    }

    @MainActor static func deleteDoc(kbId: String, docId: String) {
        let db = Store.shared.db
        if db.hasFTS {
            db.run("DELETE FROM kb_fts WHERE chunk_id IN (SELECT id FROM kb_chunks WHERE kb_id=? AND doc_id=?)", [kbId, docId])
        }
        db.run("DELETE FROM kb_chunks WHERE kb_id=? AND doc_id=?", [kbId, docId])
        if var kb = get(kbId) {
            kb.docs.removeAll { $0.id == docId }
            recount(&kb)
            save(kb)
        }
    }

    @MainActor static func recount(_ kb: inout KnowledgeBase) {
        kb.docCount = kb.docs.count
        kb.chunkCount = Store.shared.db.query("SELECT COUNT(*) AS n FROM kb_chunks WHERE kb_id=?", [kb.id]).first?["n"] as? Int ?? 0
    }

    @MainActor static func chunks(kbId: String, docId: String) -> [String] {
        Store.shared.db.query("SELECT text FROM kb_chunks WHERE kb_id=? AND doc_id=? ORDER BY seq", [kbId, docId])
            .compactMap { $0["text"] as? String }
    }

    // MARK: ingest

    /// Chunk + store text as a new document. If the KB uses embeddings, embeds the new chunks
    /// (embedding failure keeps the document with keyword search only and returns a Chinese warning).
    @MainActor
    static func addDocument(kbId: String, name: String, text: String) async -> (KBDoc?, String?) {
        let body = text.trimmed
        guard !body.isEmpty else { return (nil, "内容为空，没有可入库的文字") }
        guard var kb = get(kbId) else { return (nil, "知识库不存在") }
        let pieces = KBText.chunk(body)
        let doc = KBDoc(id: UUID().uuidString, name: name.trimmed.isEmpty ? "未命名文档" : name.trimmed, chars: body.count, added: Date())
        let db = Store.shared.db
        var ids: [String] = []
        db.exec("BEGIN")
        for (i, p) in pieces.enumerated() {
            let cid = UUID().uuidString
            ids.append(cid)
            db.run("INSERT INTO kb_chunks(id,kb_id,doc_id,doc_name,seq,text,vec) VALUES(?,?,?,?,?,?,?)",
                   [cid, kb.id, doc.id, doc.name, i, p, nil])
            if db.hasFTS {
                db.run("INSERT INTO kb_fts(text,chunk_id,kb_id) VALUES(?,?,?)", [p, cid, kb.id])
            }
        }
        db.exec("COMMIT")
        kb.docs.append(doc)
        recount(&kb)
        save(kb)
        var warn: String? = nil
        if kb.useEmbeddings {
            let pairs = zip(ids, pieces).map { ($0.0, $0.1) }
            warn = await embedChunks(kb: kb, pairs: pairs, progress: nil)
        }
        return (doc, warn)
    }

    // MARK: embeddings

    @MainActor static func defaultEmbedModel(preset: String? = nil) -> String? {
        let p = preset ?? AppState.shared.activeProvider?.preset ?? ""
        switch p {
        case "openai": return "text-embedding-3-small"
        case "siliconflow": return "BAAI/bge-m3"
        case "zhipu": return "embedding-3"
        case "qwen": return "text-embedding-v3"
        case "gemini": return "text-embedding-004"
        default: return nil
        }
    }

    enum EmbedError: LocalizedError {
        case msg(String)
        var errorDescription: String? {
            switch self { case .msg(let s): return s }
        }
    }

    /// Embed a batch of texts with the active provider. Throws EmbedError with a Chinese message.
    @MainActor
    static func embed(_ texts: [String], model: String) async throws -> [[Float]] {
        guard let p = AppState.shared.activeProvider else { throw EmbedError.msg("还没有配置模型服务，无法生成向量") }
        let m = model.trimmed
        guard !m.isEmpty else { throw EmbedError.msg("请先填写向量模型名称（当前服务商没有默认向量模型）") }
        let key = Vault.get(p.keyRef) ?? ""
        var req: URLRequest
        var body: [String: Any]
        switch p.kind {
        case .openai:
            guard let url = joinURL(p.baseURL, "/embeddings") else { throw EmbedError.msg("服务地址无效") }
            req = URLRequest(url: url)
            if !key.isEmpty { req.setValue("Bearer " + key, forHTTPHeaderField: "Authorization") }
            body = ["model": m, "input": texts]
        case .gemini:
            var b = p.baseURL.trimmed
            while b.hasSuffix("/") { b.removeLast() }
            if b.hasSuffix("/v1beta") { b.removeLast(7) }
            if b.isEmpty { b = "https://generativelanguage.googleapis.com" }
            let modelPath = m.hasPrefix("models/") ? m : "models/" + m
            guard let url = URL(string: b + "/v1beta/" + modelPath + ":batchEmbedContents") else { throw EmbedError.msg("服务地址无效") }
            req = URLRequest(url: url)
            req.setValue(key, forHTTPHeaderField: "x-goog-api-key")
            body = ["requests": texts.map { ["model": modelPath, "content": ["parts": [["text": $0]]]] }]
        case .anthropic:
            throw EmbedError.msg("Claude 没有向量接口，请切换到 OpenAI/硅基流动/智谱/通义/Gemini 等服务后再开启向量")
        case .apple:
            throw EmbedError.msg("苹果端侧模型不提供向量接口，已只用关键词检索")
        }
        req.httpMethod = "POST"
        req.timeoutInterval = 60
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        for (k, v) in p.headers { req.setValue(v, forHTTPHeaderField: k) }
        req.httpBody = try? JSONSerialization.data(withJSONObject: body)
        let result: (Data, URLResponse)
        do { result = try await URLSession.shared.data(for: req) } catch {
            throw EmbedError.msg("向量请求失败：" + error.localizedDescription)
        }
        let data = result.0
        let resp = result.1
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:]
        if code >= 400 || code == 0 {
            var msg = ""
            if let e = obj["error"] as? [String: Any] { msg = (e["message"] as? String) ?? "" }
            else if let e = obj["error"] as? String { msg = e }
            if msg.isEmpty { msg = String(decoding: data.prefix(300), as: UTF8.self) }
            throw EmbedError.msg("向量接口返回 HTTP \(code)：" + Redactor.redact(msg).truncated(300))
        }
        var out: [[Float]] = []
        if p.kind == .gemini {
            let arr = obj["embeddings"] as? [[String: Any]] ?? []
            for e in arr { out.append(toFloats(e["values"])) }
        } else {
            let arr = (obj["data"] as? [[String: Any]] ?? []).sorted { intValue($0["index"]) < intValue($1["index"]) }
            for e in arr { out.append(toFloats(e["embedding"])) }
        }
        guard out.count == texts.count, !(out.first?.isEmpty ?? true) else {
            throw EmbedError.msg("向量接口返回的格式不对（数量不符或为空），请检查模型名称")
        }
        return out
    }

    static func toFloats(_ a: Any?) -> [Float] {
        guard let arr = a as? [Any] else { return [] }
        return arr.compactMap { v -> Float? in
            if let d = v as? Double { return Float(d) }
            if let n = v as? NSNumber { return n.floatValue }
            return nil
        }
    }

    static func vecString(_ v: [Float]) -> String {
        "[" + v.map { String(format: "%.6g", Double($0)) }.joined(separator: ",") + "]"
    }

    static func parseVec(_ s: String?) -> [Float]? {
        guard let s = s, !s.isEmpty, let d = s.data(using: .utf8),
              let arr = (try? JSONSerialization.jsonObject(with: d)) as? [Any] else { return nil }
        let f = toFloats(arr)
        return f.isEmpty ? nil : f
    }

    /// Embed (chunk_id, text) pairs in batches of 16. Returns nil on success, Chinese error on failure.
    @MainActor
    static func embedChunks(kb: KnowledgeBase, pairs: [(String, String)], progress: (@MainActor (Int, Int) -> Void)?) async -> String? {
        let model = (kb.embedModel ?? defaultEmbedModel() ?? "").trimmed
        guard !model.isEmpty else { return "未设置向量模型名称，已只用关键词检索" }
        let db = Store.shared.db
        var done = 0
        var i = 0
        while i < pairs.count {
            let batch = Array(pairs[i..<min(i + 16, pairs.count)])
            do {
                let vecs = try await embed(batch.map { String($0.1.prefix(2000)) }, model: model)
                db.exec("BEGIN")
                for (j, pr) in batch.enumerated() {
                    db.run("UPDATE kb_chunks SET vec=? WHERE id=?", [vecString(vecs[j]), pr.0])
                }
                db.exec("COMMIT")
            } catch {
                return (error.localizedDescription) + "（已保留关键词检索）"
            }
            done += batch.count
            progress?(done, pairs.count)
            i += 16
        }
        return nil
    }

    /// Re-embed every chunk of a KB.
    @MainActor
    static func rebuildVectors(kbId: String, progress: (@MainActor (Int, Int) -> Void)?) async -> String? {
        guard let kb = get(kbId) else { return "知识库不存在" }
        Store.shared.db.run("UPDATE kb_chunks SET vec=NULL WHERE kb_id=?", [kbId])
        let rows = Store.shared.db.query("SELECT id, text FROM kb_chunks WHERE kb_id=? ORDER BY doc_id, seq", [kbId])
        let pairs: [(String, String)] = rows.compactMap {
            guard let id = $0["id"] as? String, let t = $0["text"] as? String else { return nil }
            return (id, t)
        }
        if pairs.isEmpty { return "知识库里还没有内容" }
        return await embedChunks(kb: kb, pairs: pairs, progress: progress)
    }

    @MainActor static func vectorCount(kbId: String) -> Int {
        Store.shared.db.query("SELECT COUNT(*) AS n FROM kb_chunks WHERE kb_id=? AND vec IS NOT NULL", [kbId]).first?["n"] as? Int ?? 0
    }

    // MARK: search

    static func cosine(_ a: [Float], _ b: [Float]) -> Double {
        let n = min(a.count, b.count)
        guard n > 0 else { return 0 }
        var dot: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0..<n {
            dot += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i]
        }
        let den = (na.squareRoot() * nb.squareRoot())
        return den > 0 ? Double(dot / den) : 0
    }

    /// Hybrid search: FTS5 bm25 + CJK-bigram LIKE fallback + vector cosine (when available), merged by RRF.
    @MainActor
    static func search(query: String, kbId: String?, limit: Int) async -> [KBHit] {
        let q = query.trimmed
        let lim = max(1, min(limit, 50))
        guard !q.isEmpty else { return [] }
        let db = Store.shared.db
        var kbs = all()
        if let k = kbId?.trimmed, !k.isEmpty { kbs = kbs.filter { $0.id == k } }
        guard !kbs.isEmpty else { return [] }
        let kbIds = Set(kbs.map { $0.id })
        var lists: [[String]] = []   // ranked chunk id lists

        // 1) FTS5
        if db.hasFTS, let m = KBText.ftsQuery(q) {
            var rows: [[String: Any]]
            if kbs.count == 1 {
                rows = db.query("SELECT chunk_id, bm25(kb_fts) AS s FROM kb_fts WHERE kb_fts MATCH ? AND kb_id=? ORDER BY s LIMIT 60", [m, kbs[0].id])
            } else {
                rows = db.query("SELECT chunk_id, kb_id, bm25(kb_fts) AS s FROM kb_fts WHERE kb_fts MATCH ? ORDER BY s LIMIT 120", [m])
                rows = rows.filter { kbIds.contains(($0["kb_id"] as? String) ?? "") }
            }
            let ids = rows.compactMap { $0["chunk_id"] as? String }
            if !ids.isEmpty { lists.append(ids) }
        }

        // 2) LIKE n-gram fallback (handles Chinese, which the default tokenizer splits poorly)
        let terms = KBText.terms(q, cap: 12)
        if !terms.isEmpty {
            let likeSQL = terms.map { _ in "text LIKE ?" }.joined(separator: " OR ")
            var args: [Any?] = []
            var sql = "SELECT id, kb_id, text FROM kb_chunks WHERE (" + likeSQL + ")"
            for t in terms { args.append("%" + t + "%") }
            if kbs.count == 1 { sql += " AND kb_id=?"; args.append(kbs[0].id) }
            sql += " LIMIT 400"
            let rows = db.query(sql, args).filter { kbIds.contains(($0["kb_id"] as? String) ?? "") }
            var scored: [(String, Int)] = []
            for r in rows {
                guard let id = r["id"] as? String, let t = (r["text"] as? String)?.lowercased() else { continue }
                var s = 0
                for term in terms where t.contains(term) { s += 1 }
                if s > 0 { scored.append((id, s)) }
            }
            scored.sort { $0.1 > $1.1 }
            let ids = scored.prefix(60).map { $0.0 }
            if !ids.isEmpty { lists.append(Array(ids)) }
        }

        // 3) vectors
        let vecKBs = kbs.filter { $0.useEmbeddings && vectorCount(kbId: $0.id) > 0 }
        var models: [String: [String]] = [:]
        for kb in vecKBs {
            let m = (kb.embedModel ?? defaultEmbedModel() ?? "").trimmed
            if !m.isEmpty { models[m, default: []].append(kb.id) }
        }
        for (model, ids) in models {
            guard let qv = (try? await embed([q], model: model))?.first else { continue }
            var scored: [(String, Double)] = []
            for kid in ids {
                let rows = db.query("SELECT id, vec FROM kb_chunks WHERE kb_id=? AND vec IS NOT NULL", [kid])
                for r in rows {
                    guard let id = r["id"] as? String, let v = parseVec(r["vec"] as? String) else { continue }
                    scored.append((id, cosine(qv, v)))
                }
            }
            scored.sort { $0.1 > $1.1 }
            let top = scored.prefix(60).map { $0.0 }
            if !top.isEmpty { lists.append(Array(top)) }
        }

        // RRF merge
        var fused: [String: Double] = [:]
        for l in lists {
            for (rank, id) in l.enumerated() { fused[id, default: 0] += 1.0 / Double(60 + rank + 1) }
        }
        let ranked = fused.sorted { $0.value > $1.value }.prefix(lim)
        var hits: [KBHit] = []
        for (id, score) in ranked {
            guard let r = db.query("SELECT kb_id, doc_name, text FROM kb_chunks WHERE id=?", [id]).first else { continue }
            hits.append(KBHit(docName: r["doc_name"] as? String ?? "", text: r["text"] as? String ?? "", score: score,
                              kbId: r["kb_id"] as? String ?? "", chunkId: id))
        }
        return hits
    }
}
