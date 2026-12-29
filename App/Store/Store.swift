import Foundation
import SQLite3

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Thin wrapper over the sqlite3 C API. All calls happen on the main actor (app scale is small).
final class SQLiteDB {
    private var db: OpaquePointer?
    private(set) var hasFTS = false

    init(path: String) {
        if sqlite3_open_v2(path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil) != SQLITE_OK {
            db = nil
        }
        exec("PRAGMA journal_mode=WAL;")
        exec("PRAGMA foreign_keys=ON;")
    }

    deinit { sqlite3_close(db) }

    @discardableResult
    func exec(_ sql: String) -> Bool {
        var err: UnsafeMutablePointer<CChar>?
        let ok = sqlite3_exec(db, sql, nil, nil, &err) == SQLITE_OK
        if let e = err { sqlite3_free(e) }
        return ok
    }

    @discardableResult
    func run(_ sql: String, _ args: [Any?] = []) -> Bool {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        defer { sqlite3_finalize(st) }
        bind(st, args)
        let rc = sqlite3_step(st)
        return rc == SQLITE_DONE || rc == SQLITE_ROW
    }

    func query(_ sql: String, _ args: [Any?] = []) -> [[String: Any]] {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        bind(st, args)
        var rows: [[String: Any]] = []
        while sqlite3_step(st) == SQLITE_ROW {
            var row: [String: Any] = [:]
            for i in 0..<sqlite3_column_count(st) {
                let name = String(cString: sqlite3_column_name(st, i))
                switch sqlite3_column_type(st, i) {
                case SQLITE_INTEGER: row[name] = Int(sqlite3_column_int64(st, i))
                case SQLITE_FLOAT: row[name] = sqlite3_column_double(st, i)
                case SQLITE_TEXT: row[name] = String(cString: sqlite3_column_text(st, i))
                default: break
                }
            }
            rows.append(row)
        }
        return rows
    }

    private func bind(_ st: OpaquePointer?, _ args: [Any?]) {
        for (i, a) in args.enumerated() {
            let idx = Int32(i + 1)
            switch a {
            case nil: sqlite3_bind_null(st, idx)
            case let v as Int: sqlite3_bind_int64(st, idx, Int64(v))
            case let v as Double: sqlite3_bind_double(st, idx, v)
            case let v as Bool: sqlite3_bind_int(st, idx, v ? 1 : 0)
            case let v as String: sqlite3_bind_text(st, idx, v, -1, SQLITE_TRANSIENT)
            default: sqlite3_bind_text(st, idx, "\(a!)", -1, SQLITE_TRANSIENT)
            }
        }
    }

    func migrate() {
        exec("""
        CREATE TABLE IF NOT EXISTS providers(id TEXT PRIMARY KEY, json TEXT NOT NULL, sort INTEGER DEFAULT 0);
        CREATE TABLE IF NOT EXISTS agents(id TEXT PRIMARY KEY, json TEXT NOT NULL);
        CREATE TABLE IF NOT EXISTS conversations(id TEXT PRIMARY KEY, title TEXT, agent_id TEXT, provider_id TEXT, model TEXT,
            created REAL, updated REAL);
        CREATE TABLE IF NOT EXISTS messages(id TEXT PRIMARY KEY, conv_id TEXT NOT NULL, seq INTEGER, role TEXT, text TEXT,
            json TEXT NOT NULL, created REAL);
        CREATE INDEX IF NOT EXISTS idx_messages_conv ON messages(conv_id, seq);
        CREATE TABLE IF NOT EXISTS trace_spans(id TEXT PRIMARY KEY, conv_id TEXT, run_id TEXT, kind TEXT, name TEXT,
            input TEXT, output TEXT, status TEXT, ms INTEGER, tokens_in INTEGER, tokens_out INTEGER, created REAL);
        CREATE INDEX IF NOT EXISTS idx_trace_conv ON trace_spans(conv_id, created);
        CREATE TABLE IF NOT EXISTS settings(k TEXT PRIMARY KEY, v TEXT);
        CREATE TABLE IF NOT EXISTS objects(kind TEXT NOT NULL, id TEXT NOT NULL, json TEXT NOT NULL, updated REAL, PRIMARY KEY(kind,id));
        CREATE TABLE IF NOT EXISTS kb_chunks(id TEXT PRIMARY KEY, kb_id TEXT, doc_id TEXT, doc_name TEXT, seq INTEGER, text TEXT, vec TEXT);
        CREATE INDEX IF NOT EXISTS idx_kb_chunks ON kb_chunks(kb_id, doc_id);
        CREATE TABLE IF NOT EXISTS memories(id TEXT PRIMARY KEY, text TEXT, tags TEXT, created REAL);
        """)
        hasFTS = exec("CREATE VIRTUAL TABLE IF NOT EXISTS messages_fts USING fts5(text, conv_id UNINDEXED, msg_id UNINDEXED);")
        if hasFTS {
            exec("CREATE VIRTUAL TABLE IF NOT EXISTS kb_fts USING fts5(text, chunk_id UNINDEXED, kb_id UNINDEXED);")
            exec("CREATE VIRTUAL TABLE IF NOT EXISTS mem_fts USING fts5(text, mem_id UNINDEXED);")
        }
    }
}

struct Conversation: Identifiable, Equatable {
    var id: String
    var title: String
    var agentId: String
    var providerId: String
    var model: String
    var updated: Date
}

struct TraceSpan: Identifiable {
    var id: String
    var convId: String
    var runId: String
    var kind: String
    var name: String
    var input: String
    var output: String
    var status: String
    var ms: Int
    var tokensIn: Int
    var tokensOut: Int
    var created: Date
}

struct AgentProfile: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var systemPrompt: String
    var maxSteps: Int = 24
    var tokenBudget: Int = 400_000
    var enabledTools: [String]? = nil
}

@MainActor
final class Store {
    static let shared = Store()
    let db: SQLiteDB
    private let enc = JSONEncoder()
    private let dec = JSONDecoder()

    private init() {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        db = SQLiteDB(path: dir.appendingPathComponent("tunyung.sqlite").path)
        db.migrate()
    }

    // MARK: generic JSON objects (workflows, mcp servers, plugins, mini apps, kbs, eval runs …)
    func list<T: Codable>(_ kind: String, _ type: T.Type) -> [T] {
        db.query("SELECT json FROM objects WHERE kind=? ORDER BY updated DESC", [kind]).compactMap {
            guard let s = $0["json"] as? String, let d = s.data(using: .utf8) else { return nil }
            return try? dec.decode(T.self, from: d)
        }
    }
    func get<T: Codable>(_ kind: String, _ id: String, _ type: T.Type) -> T? {
        guard let s = db.query("SELECT json FROM objects WHERE kind=? AND id=?", [kind, id]).first?["json"] as? String,
              let d = s.data(using: .utf8) else { return nil }
        return try? dec.decode(T.self, from: d)
    }
    func put<T: Codable>(_ kind: String, _ id: String, _ obj: T) {
        guard let d = try? enc.encode(obj), let s = String(data: d, encoding: .utf8) else { return }
        db.run("INSERT OR REPLACE INTO objects(kind,id,json,updated) VALUES(?,?,?,?)", [kind, id, s, Date().timeIntervalSince1970])
    }
    func remove(_ kind: String, _ id: String) { db.run("DELETE FROM objects WHERE kind=? AND id=?", [kind, id]) }

    // MARK: settings
    func setting(_ k: String) -> String? { db.query("SELECT v FROM settings WHERE k=?", [k]).first?["v"] as? String }
    func setSetting(_ k: String, _ v: String) { db.run("INSERT OR REPLACE INTO settings(k,v) VALUES(?,?)", [k, v]) }

    // MARK: providers (no key material — only keyRef pointing into Keychain)
    func providers() -> [ProviderConfig] {
        db.query("SELECT json FROM providers ORDER BY sort, rowid").compactMap {
            guard let s = $0["json"] as? String, let d = s.data(using: .utf8) else { return nil }
            return try? dec.decode(ProviderConfig.self, from: d)
        }
    }
    func saveProvider(_ p: ProviderConfig) {
        guard let d = try? enc.encode(p), let s = String(data: d, encoding: .utf8) else { return }
        db.run("INSERT INTO providers(id,json) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json", [p.id, s])
    }
    func deleteProvider(_ id: String) { db.run("DELETE FROM providers WHERE id=?", [id]) }

    // MARK: agents
    func agents() -> [AgentProfile] {
        db.query("SELECT json FROM agents ORDER BY rowid").compactMap {
            guard let s = $0["json"] as? String, let d = s.data(using: .utf8) else { return nil }
            return try? dec.decode(AgentProfile.self, from: d)
        }
    }
    func saveAgent(_ a: AgentProfile) {
        guard let d = try? enc.encode(a), let s = String(data: d, encoding: .utf8) else { return }
        db.run("INSERT INTO agents(id,json) VALUES(?,?) ON CONFLICT(id) DO UPDATE SET json=excluded.json", [a.id, s])
    }

    // MARK: conversations
    func conversations() -> [Conversation] {
        db.query("SELECT * FROM conversations ORDER BY updated DESC").map(Store.conv)
    }
    private static func conv(_ r: [String: Any]) -> Conversation {
        Conversation(id: r["id"] as? String ?? "", title: r["title"] as? String ?? "新对话",
                     agentId: r["agent_id"] as? String ?? "", providerId: r["provider_id"] as? String ?? "",
                     model: r["model"] as? String ?? "", updated: Date(timeIntervalSince1970: r["updated"] as? Double ?? 0))
    }
    func saveConversation(_ c: Conversation) {
        db.run("""
        INSERT INTO conversations(id,title,agent_id,provider_id,model,created,updated) VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET title=excluded.title, agent_id=excluded.agent_id, provider_id=excluded.provider_id,
        model=excluded.model, updated=excluded.updated
        """, [c.id, c.title, c.agentId, c.providerId, c.model, Date().timeIntervalSince1970, c.updated.timeIntervalSince1970])
    }
    func deleteConversation(_ id: String) {
        db.run("DELETE FROM messages WHERE conv_id=?", [id])
        db.run("DELETE FROM trace_spans WHERE conv_id=?", [id])
        if db.hasFTS { db.run("DELETE FROM messages_fts WHERE conv_id=?", [id]) }
        db.run("DELETE FROM conversations WHERE id=?", [id])
    }

    // MARK: messages
    func messages(_ convId: String) -> [ChatMessage] {
        db.query("SELECT json FROM messages WHERE conv_id=? ORDER BY seq", [convId]).compactMap {
            guard let s = $0["json"] as? String, let d = s.data(using: .utf8) else { return nil }
            return try? dec.decode(ChatMessage.self, from: d)
        }
    }
    func saveMessage(_ m: ChatMessage, convId: String, seq: Int) {
        guard let d = try? enc.encode(m), let s = String(data: d, encoding: .utf8) else { return }
        db.run("""
        INSERT INTO messages(id,conv_id,seq,role,text,json,created) VALUES(?,?,?,?,?,?,?)
        ON CONFLICT(id) DO UPDATE SET text=excluded.text, json=excluded.json
        """, [m.id, convId, seq, m.role.rawValue, m.text, s, m.createdAt.timeIntervalSince1970])
        if db.hasFTS && (m.role == .user || m.role == .assistant) && !m.text.isEmpty {
            db.run("DELETE FROM messages_fts WHERE msg_id=?", [m.id])
            db.run("INSERT INTO messages_fts(text,conv_id,msg_id) VALUES(?,?,?)", [m.text, convId, m.id])
        }
    }
    func deleteMessages(_ convId: String, fromSeq: Int) {
        db.run("DELETE FROM messages WHERE conv_id=? AND seq>=?", [convId, fromSeq])
    }

    /// Full-text search over chat history. Returns (conv_id, snippet).
    func search(_ q: String) -> [(String, String)] {
        let term = q.trimmed
        guard !term.isEmpty else { return [] }
        if db.hasFTS {
            let quoted = "\"" + term.replacingOccurrences(of: "\"", with: "") + "\""
            let rows = db.query("SELECT conv_id, snippet(messages_fts, 0, '【', '】', '…', 12) AS s FROM messages_fts WHERE messages_fts MATCH ? LIMIT 50", [quoted])
            if !rows.isEmpty { return rows.map { ($0["conv_id"] as? String ?? "", $0["s"] as? String ?? "") } }
        }
        return db.query("SELECT conv_id, substr(text,1,80) AS s FROM messages WHERE text LIKE ? LIMIT 50", ["%" + term + "%"])
            .map { ($0["conv_id"] as? String ?? "", $0["s"] as? String ?? "") }
    }

    // MARK: traces (always redacted before write)
    func addSpan(_ t: TraceSpan) {
        db.run("INSERT INTO trace_spans(id,conv_id,run_id,kind,name,input,output,status,ms,tokens_in,tokens_out,created) VALUES(?,?,?,?,?,?,?,?,?,?,?,?)",
               [t.id, t.convId, t.runId, t.kind, t.name, Redactor.redact(t.input).truncated(20000),
                Redactor.redact(t.output).truncated(20000), t.status, t.ms, t.tokensIn, t.tokensOut, t.created.timeIntervalSince1970])
    }
    func spans(convId: String? = nil, limit: Int = 300) -> [TraceSpan] {
        let rows = convId == nil
            ? db.query("SELECT * FROM trace_spans ORDER BY created DESC LIMIT ?", [limit])
            : db.query("SELECT * FROM trace_spans WHERE conv_id=? ORDER BY created DESC LIMIT ?", [convId, limit])
        return rows.map {
            TraceSpan(id: $0["id"] as? String ?? "", convId: $0["conv_id"] as? String ?? "", runId: $0["run_id"] as? String ?? "",
                      kind: $0["kind"] as? String ?? "", name: $0["name"] as? String ?? "", input: $0["input"] as? String ?? "",
                      output: $0["output"] as? String ?? "", status: $0["status"] as? String ?? "", ms: $0["ms"] as? Int ?? 0,
                      tokensIn: $0["tokens_in"] as? Int ?? 0, tokensOut: $0["tokens_out"] as? Int ?? 0,
                      created: Date(timeIntervalSince1970: $0["created"] as? Double ?? 0))
        }
    }
    func clearSpans() { db.run("DELETE FROM trace_spans") }
    func stats() -> (convs: Int, msgs: Int, spans: Int, tokens: Int) {
        let c = db.query("SELECT COUNT(*) AS n FROM conversations").first?["n"] as? Int ?? 0
        let m = db.query("SELECT COUNT(*) AS n FROM messages").first?["n"] as? Int ?? 0
        let s = db.query("SELECT COUNT(*) AS n, COALESCE(SUM(tokens_in+tokens_out),0) AS t FROM trace_spans").first
        return (c, m, s?["n"] as? Int ?? 0, s?["t"] as? Int ?? 0)
    }
}
