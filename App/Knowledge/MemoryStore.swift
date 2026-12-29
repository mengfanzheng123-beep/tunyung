import Foundation

enum MemoryStore {
    private static func item(_ r: [String: Any]) -> MemoryItem {
        MemoryItem(id: r["id"] as? String ?? "", text: r["text"] as? String ?? "", tags: r["tags"] as? String ?? "",
                   created: Date(timeIntervalSince1970: r["created"] as? Double ?? 0))
    }

    @MainActor @discardableResult
    static func save(text: String, tags: String) -> String {
        let t = text.trimmed
        guard !t.isEmpty else { return "" }
        let id = UUID().uuidString
        let db = Store.shared.db
        db.run("INSERT INTO memories(id,text,tags,created) VALUES(?,?,?,?)", [id, t, tags.trimmed, Date().timeIntervalSince1970])
        if db.hasFTS { db.run("INSERT INTO mem_fts(text,mem_id) VALUES(?,?)", [t + " " + tags.trimmed, id]) }
        return id
    }

    @MainActor
    static func update(_ id: String, text: String, tags: String) {
        let t = text.trimmed
        guard !t.isEmpty else { return }
        let db = Store.shared.db
        db.run("UPDATE memories SET text=?, tags=? WHERE id=?", [t, tags.trimmed, id])
        if db.hasFTS {
            db.run("DELETE FROM mem_fts WHERE mem_id=?", [id])
            db.run("INSERT INTO mem_fts(text,mem_id) VALUES(?,?)", [t + " " + tags.trimmed, id])
        }
    }

    @MainActor
    static func all() -> [MemoryItem] {
        Store.shared.db.query("SELECT id,text,tags,created FROM memories ORDER BY created DESC").map { MemoryStore.item($0) }
    }

    @MainActor
    static func get(_ id: String) -> MemoryItem? {
        Store.shared.db.query("SELECT id,text,tags,created FROM memories WHERE id=?", [id]).first.map { MemoryStore.item($0) }
    }

    @MainActor
    static func delete(_ id: String) {
        let db = Store.shared.db
        db.run("DELETE FROM memories WHERE id=?", [id])
        if db.hasFTS { db.run("DELETE FROM mem_fts WHERE mem_id=?", [id]) }
    }

    /// Keyword search: FTS5 (when available) + CJK bigram / word LIKE matching, ranked by hits.
    @MainActor
    static func search(_ q: String, limit: Int) -> [MemoryItem] {
        let query = q.trimmed
        let lim = max(1, limit)
        guard !query.isEmpty else { return [] }
        let db = Store.shared.db
        var score: [String: Double] = [:]
        if db.hasFTS, let m = KBText.ftsQuery(query) {
            let rows = db.query("SELECT mem_id FROM mem_fts WHERE mem_fts MATCH ? ORDER BY bm25(mem_fts) LIMIT 50", [m])
            for (i, r) in rows.enumerated() {
                if let id = r["mem_id"] as? String { score[id, default: 0] += 1.0 / Double(60 + i + 1) }
            }
        }
        let terms = KBText.terms(query, cap: 12)
        if !terms.isEmpty {
            let cond = terms.map { _ in "(text LIKE ? OR tags LIKE ?)" }.joined(separator: " OR ")
            var args: [Any?] = []
            for t in terms { args.append("%" + t + "%"); args.append("%" + t + "%") }
            let rows = db.query("SELECT id, text, tags FROM memories WHERE " + cond + " LIMIT 300", args)
            var scored: [(String, Int)] = []
            for r in rows {
                guard let id = r["id"] as? String else { continue }
                let hay = ((r["text"] as? String ?? "") + " " + (r["tags"] as? String ?? "")).lowercased()
                var s = 0
                for t in terms where hay.contains(t) { s += 1 }
                if s > 0 { scored.append((id, s)) }
            }
            scored.sort { $0.1 > $1.1 }
            for (i, pr) in scored.enumerated() { score[pr.0, default: 0] += 1.0 / Double(60 + i + 1) }
        }
        let ids = score.sorted { $0.value > $1.value }.prefix(lim).map { $0.key }
        return ids.compactMap { get($0) }
    }

    /// Memories relevant to `q`; falls back to the 3 most recent when nothing matches. Never crashes on empty input.
    @MainActor
    static func relevant(_ q: String, limit: Int) -> [MemoryItem] {
        let lim = max(1, limit)
        let hits = search(q, limit: lim)
        if !hits.isEmpty { return hits }
        return Array(all().prefix(min(3, lim)))
    }
}
