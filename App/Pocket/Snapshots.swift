import Foundation
import CryptoKit

/// One saved snapshot (Git-like commit) of the workspace.
struct SnapshotInfo: Codable, Identifiable, Hashable {
    var id: String
    var message: String
    var date: Date
    var branch: String
    var parent: String?
    var files: [String: String]   // workspace-relative path -> sha256 hex
}

struct SnapshotDiff {
    var added: [String] = []
    var removed: [String] = []
    var changed: [String] = []
    var isEmpty: Bool { added.isEmpty && removed.isEmpty && changed.isEmpty }
}

/// Content-addressed snapshot store (no git binary). Objects: Documents/.tunyung_snapshots/objects/<aa>/<rest>.
enum Snapshots {
    static let maxFileBytes = 5 * 1024 * 1024

    private struct Head: Codable {
        var branch: String
        var head: String?
    }

    static var base: URL {
        let d = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
            .appendingPathComponent(".tunyung_snapshots", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var objectsDir: URL {
        let d = base.appendingPathComponent("objects", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    static var manifestsDir: URL {
        let d = base.appendingPathComponent("manifests", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }
    private static var headURL: URL { base.appendingPathComponent("HEAD.json") }

    private static func encoder() -> JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }
    private static func decoder() -> JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }

    private static func readHead() -> Head {
        if let d = FileManager.default.contents(atPath: headURL.path), let h = try? decoder().decode(Head.self, from: d) { return h }
        return Head(branch: "main", head: nil)
    }
    private static func writeHead(_ h: Head) {
        if let d = try? encoder().encode(h) { try? d.write(to: headURL, options: .atomic) }
    }

    static var currentBranch: String { readHead().branch }
    static var currentHead: String? { readHead().head }

    static func hash(_ d: Data) -> String {
        SHA256.hash(data: d).map { String(format: "%02x", $0) }.joined()
    }

    private static func objectURL(_ h: String) -> URL {
        let a = String(h.prefix(2))
        let b = String(h.dropFirst(2))
        return objectsDir.appendingPathComponent(a, isDirectory: true).appendingPathComponent(b)
    }

    static func objectData(_ h: String) -> Data? { FileManager.default.contents(atPath: objectURL(h).path) }

    /// Scans the workspace: path -> hash. With store=true, writes missing objects.
    static func scan(store: Bool) -> (files: [String: String], skipped: [String]) {
        var files: [String: String] = [:]
        var skipped: [String] = []
        for f in Workspace.allFiles(under: Workspace.root, limit: 20000) {
            let rel = Workspace.relative(f)
            if PocketFS.size(f) > maxFileBytes { skipped.append(rel); continue }
            guard let d = FileManager.default.contents(atPath: f.path) else { continue }
            let h = hash(d)
            files[rel] = h
            if store {
                let o = objectURL(h)
                if !FileManager.default.fileExists(atPath: o.path) {
                    try? FileManager.default.createDirectory(at: o.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try? d.write(to: o, options: .atomic)
                }
            }
        }
        return (files, skipped)
    }

    private static func newId() -> String {
        let df = DateFormatter()
        df.locale = Locale(identifier: "en_US_POSIX")
        df.dateFormat = "yyyyMMdd-HHmmss"
        let suffix = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(4)).lowercased()
        return df.string(from: Date()) + "-" + suffix
    }

    // MARK: public API

    @MainActor
    @discardableResult
    static func save(_ message: String) -> String {
        let s = scan(store: true)
        let head = readHead()
        let msg = message.trimmed.isEmpty ? "快照" : message.trimmed
        let info = SnapshotInfo(id: newId(), message: msg, date: Date(), branch: head.branch, parent: head.head, files: s.files)
        if let d = try? encoder().encode(info) {
            try? d.write(to: manifestsDir.appendingPathComponent(info.id + ".json"), options: .atomic)
        }
        writeHead(Head(branch: head.branch, head: info.id))
        return info.id
    }

    @MainActor
    static func list() -> [SnapshotInfo] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: manifestsDir.path)) ?? []
        let dec = decoder()
        var out: [SnapshotInfo] = []
        for n in names where n.hasSuffix(".json") {
            if let d = FileManager.default.contents(atPath: manifestsDir.appendingPathComponent(n).path),
               let s = try? dec.decode(SnapshotInfo.self, from: d) { out.append(s) }
        }
        return out.sorted { $0.date > $1.date }
    }

    /// Exact id or unique prefix.
    @MainActor
    static func get(_ id: String) -> SnapshotInfo? {
        let t = id.trimmed
        if t.isEmpty { return nil }
        let all = list()
        if let e = all.first(where: { $0.id == t }) { return e }
        let m = all.filter { $0.id.hasPrefix(t) || $0.id.hasSuffix(t) }
        return m.count == 1 ? m[0] : nil
    }

    /// Restores the workspace to a snapshot. Saves the current state first ("回滚前自动快照").
    /// Files not in the snapshot are moved to the trash (never deleted).
    @MainActor
    static func restore(_ id: String) -> Bool {
        guard let snap = get(id) else { return false }
        _ = save("回滚前自动快照")
        let current = scan(store: false).files
        var failures = 0
        for (p, _) in current where snap.files[p] == nil {
            if let u = Workspace.resolve(p) { PocketFS.moveToTrash(u) }
        }
        for (p, h) in snap.files where current[p] != h {
            guard let u = Workspace.resolve(p), let d = objectData(h) else { failures += 1; continue }
            if !PocketFS.writeData(d, to: u) { failures += 1 }
        }
        writeHead(Head(branch: snap.branch, head: snap.id))
        WorkspaceEvents.shared.bump(changed: nil)
        return failures == 0
    }

    @MainActor
    static func diff(_ id: String) -> SnapshotDiff {
        var r = SnapshotDiff()
        guard let snap = get(id) else { return r }
        let cur = scan(store: false).files
        for (p, h) in cur {
            if let old = snap.files[p] { if old != h { r.changed.append(p) } } else { r.added.append(p) }
        }
        for p in snap.files.keys where cur[p] == nil { r.removed.append(p) }
        r.added.sort(); r.removed.sort(); r.changed.sort()
        return r
    }

    /// Human readable diff vs current workspace; with `file`, a simple line diff for that one file.
    @MainActor
    static func diffText(_ id: String, file: String? = nil) -> String {
        guard let snap = get(id) else { return "找不到快照：\(id)" }
        if let f = file?.trimmed, !f.isEmpty {
            return lineDiff(snap: snap, path: f)
        }
        let d = diff(snap.id)
        if d.isEmpty { return "与快照 \(snap.id)「\(snap.message)」相比没有变化。" }
        var out = "当前工作区 对比 快照 \(snap.id)「\(snap.message)」：\n"
        if !d.added.isEmpty { out += "新增 \(d.added.count)：\n" + d.added.prefix(200).map { "  + " + $0 }.joined(separator: "\n") + "\n" }
        if !d.removed.isEmpty { out += "删除 \(d.removed.count)：\n" + d.removed.prefix(200).map { "  - " + $0 }.joined(separator: "\n") + "\n" }
        if !d.changed.isEmpty { out += "修改 \(d.changed.count)：\n" + d.changed.prefix(200).map { "  ~ " + $0 }.joined(separator: "\n") + "\n" }
        return out
    }

    @MainActor
    private static func lineDiff(snap: SnapshotInfo, path: String) -> String {
        var p = path
        while p.hasPrefix("/") { p.removeFirst() }
        let oldText: String = {
            guard let h = snap.files[p], let d = objectData(h) else { return "" }
            return String(data: d, encoding: .utf8) ?? ""
        }()
        let newText: String = {
            guard let u = Workspace.resolve(p) else { return "" }
            return PocketFS.readText(u) ?? ""
        }()
        if snap.files[p] == nil && newText.isEmpty { return "快照和当前都没有这个文件：\(p)" }
        if oldText == newText { return "\(p) 没有变化。" }
        let oldLines = Array(oldText.components(separatedBy: "\n").prefix(5000))
        let newLines = Array(newText.components(separatedBy: "\n").prefix(5000))
        let changes = newLines.difference(from: oldLines)
        var removed: [(Int, String)] = []
        var inserted: [(Int, String)] = []
        for c in changes {
            switch c {
            case let .remove(offset, element, _): removed.append((offset, element))
            case let .insert(offset, element, _): inserted.append((offset, element))
            }
        }
        removed.sort { $0.0 < $1.0 }
        inserted.sort { $0.0 < $1.0 }
        var out = "--- 快照 \(snap.id)/\(p)\n+++ 当前 \(p)\n"
        out += "删除 \(removed.count) 行，新增 \(inserted.count) 行\n"
        for (o, l) in removed.prefix(400) { out += "-\(o + 1): \(l)\n" }
        for (o, l) in inserted.prefix(400) { out += "+\(o + 1): \(l)\n" }
        return out
    }

    /// Creates a branch label at a snapshot: restores it, then records the new branch name.
    @MainActor
    static func fork(_ id: String, branch: String) -> Bool {
        let name = branch.trimmed.isEmpty ? "branch-\(Int(Date().timeIntervalSince1970) % 100000)" : branch.trimmed
        guard let snap = get(id) else { return false }
        let ok = restore(snap.id)
        writeHead(Head(branch: name, head: snap.id))
        return ok
    }

    /// Deletes a snapshot manifest (objects are kept; they're cheap and deduplicated).
    @MainActor
    static func delete(_ id: String) {
        try? FileManager.default.removeItem(at: manifestsDir.appendingPathComponent(id + ".json"))
    }
}
