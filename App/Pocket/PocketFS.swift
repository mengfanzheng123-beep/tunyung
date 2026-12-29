import Foundation

/// Shared file helpers for the 口袋电脑 module (all paths are workspace-relative).
enum PocketFS {
    static let binaryExts: Set<String> = [
        "png", "jpg", "jpeg", "gif", "webp", "heic", "heif", "bmp", "tiff", "ico", "icns",
        "pdf", "zip", "gz", "tgz", "tar", "bz2", "xz", "7z", "rar", "ipa", "dmg", "apk",
        "mp3", "mp4", "mov", "m4a", "m4v", "wav", "aac", "flac", "ogg", "webm",
        "wasm", "ttf", "otf", "woff", "woff2", "sqlite", "db", "bin", "o", "a", "so", "dylib",
        "xlsx", "docx", "pptx", "xls", "doc", "ppt", "key", "numbers", "pages", "psd", "car", "data", "pyc",
    ]

    static let htmlExts: Set<String> = ["html", "htm"]

    static func isProbablyText(_ u: URL) -> Bool {
        !binaryExts.contains(u.pathExtension.lowercased())
    }

    static func exists(_ u: URL) -> Bool { FileManager.default.fileExists(atPath: u.path) }

    static func size(_ u: URL) -> Int {
        let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
        if let n = attrs?[.size] as? NSNumber { return n.intValue }
        return 0
    }

    static func modDate(_ u: URL) -> Date? {
        let attrs = try? FileManager.default.attributesOfItem(atPath: u.path)
        return attrs?[.modificationDate] as? Date
    }

    static func treeSize(_ u: URL) -> Int {
        if !Workspace.isDir(u) { return size(u) }
        guard let e = FileManager.default.enumerator(at: u, includingPropertiesForKeys: nil, options: []) else { return 0 }
        var total = 0
        for case let f as URL in e where !Workspace.isDir(f) { total += size(f) }
        return total
    }

    static func human(_ bytes: Int) -> String {
        ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    static func readText(_ u: URL) -> String? {
        guard let d = FileManager.default.contents(atPath: u.path) else { return nil }
        return String(data: d, encoding: .utf8)
    }

    @discardableResult
    static func writeText(_ text: String, to u: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: u, atomically: true, encoding: .utf8)
            return true
        } catch { return false }
    }

    @discardableResult
    static func writeData(_ data: Data, to u: URL) -> Bool {
        do {
            try FileManager.default.createDirectory(at: u.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: u, options: .atomic)
            return true
        } catch { return false }
    }

    /// Moves a workspace item to the trash (never deletes permanently). Same naming as fs_delete.
    @discardableResult
    static func moveToTrash(_ u: URL) -> Bool {
        let rootPath = Workspace.root.standardizedFileURL.path
        if u.standardizedFileURL.path == rootPath { return false }
        guard exists(u) else { return false }
        let stamp = Int(Date().timeIntervalSince1970)
        let flat = Workspace.relative(u).replacingOccurrences(of: "/", with: "__")
        var dest = Workspace.trash.appendingPathComponent("\(stamp)_" + flat)
        if exists(dest) {
            dest = Workspace.trash.appendingPathComponent("\(stamp)_\(Int.random(in: 1000...9999))" + "x_" + flat)
        }
        do {
            try FileManager.default.moveItem(at: u, to: dest)
            return true
        } catch { return false }
    }

    struct TrashItem: Identifiable, Hashable {
        var id: String { name }
        var name: String
        var originalPath: String
        var date: Date
        var isDir: Bool
    }

    static func trashItems() -> [TrashItem] {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Workspace.trash.path)) ?? []
        var out: [TrashItem] = []
        for n in names where !n.hasPrefix(".") {
            var orig = n
            var date = Date()
            if let idx = n.firstIndex(of: "_") {
                let stampStr = String(n[n.startIndex..<idx])
                let digits = stampStr.prefix { $0.isNumber }
                if let t = Double(String(digits)) { date = Date(timeIntervalSince1970: t) }
                orig = String(n[n.index(after: idx)...])
                // random-suffixed variant "<stamp>_<4 digits>x_<flat>"
                if orig.range(of: "^[0-9]{4}x_", options: .regularExpression) != nil { orig = String(orig.dropFirst(6)) }
            }
            orig = orig.replacingOccurrences(of: "__", with: "/")
            let u = Workspace.trash.appendingPathComponent(n)
            out.append(TrashItem(name: n, originalPath: orig, date: date, isDir: Workspace.isDir(u)))
        }
        return out.sorted { $0.date > $1.date }
    }

    /// Restores a trash item to its original path (adds a suffix if something already lives there).
    @MainActor
    static func restoreFromTrash(_ item: TrashItem) -> String? {
        let src = Workspace.trash.appendingPathComponent(item.name)
        guard exists(src), var dest = Workspace.resolve(item.originalPath) else { return nil }
        if exists(dest) {
            let ext = dest.pathExtension
            let stem = dest.deletingPathExtension().lastPathComponent
            let newName = ext.isEmpty ? "\(stem) (恢复)" : "\(stem) (恢复).\(ext)"
            dest = dest.deletingLastPathComponent().appendingPathComponent(newName)
        }
        do {
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.moveItem(at: src, to: dest)
            WorkspaceEvents.shared.bump(changed: Workspace.relative(dest))
            return Workspace.relative(dest)
        } catch { return nil }
    }

    /// Permanently empties the trash (only on explicit user request from the UI).
    static func emptyTrash() {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: Workspace.trash.path)) ?? []
        for n in names { try? FileManager.default.removeItem(at: Workspace.trash.appendingPathComponent(n)) }
    }

    /// Text files in the workspace (skips binary extensions and hidden files).
    static func textFiles(limit: Int = 3000) -> [String] {
        Workspace.allFiles(under: Workspace.root, limit: limit)
            .filter { isProbablyText($0) }
            .map { Workspace.relative($0) }
            .sorted()
    }

    static func htmlFiles() -> [String] {
        Workspace.allFiles(under: Workspace.root, limit: 5000)
            .filter { htmlExts.contains($0.pathExtension.lowercased()) }
            .map { Workspace.relative($0) }
            .sorted()
    }

    // MARK: zip / unzip

    /// Creates a zip from workspace-relative paths. Returns (message, ok).
    @MainActor
    static func zip(output: String, paths: [String]) -> (String, Bool) {
        guard let outURL = Workspace.resolve(output), !output.trimmed.isEmpty else { return ("输出路径无效", false) }
        var entries: [Zip.Entry] = []
        var total = 0
        var skipped: [String] = []
        for p in paths where !p.trimmed.isEmpty {
            guard let u = Workspace.resolve(p), exists(u) else { skipped.append(p + "（不存在）"); continue }
            let baseParent = u.deletingLastPathComponent()
            let files: [URL] = Workspace.isDir(u) ? Workspace.allFiles(under: u, limit: 20000) : [u]
            for f in files {
                if f.standardizedFileURL.path == outURL.standardizedFileURL.path { continue }
                let sz = size(f)
                if sz > 50 * 1024 * 1024 { skipped.append(Workspace.relative(f) + "（超过 50MB）"); continue }
                if total + sz > 300 * 1024 * 1024 { skipped.append(Workspace.relative(f) + "（总量超过 300MB）"); continue }
                guard let d = FileManager.default.contents(atPath: f.path) else { continue }
                let bp = baseParent.standardizedFileURL.path
                let fp = f.standardizedFileURL.path
                let name = fp.hasPrefix(bp + "/") ? String(fp.dropFirst(bp.count + 1)) : f.lastPathComponent
                entries.append(Zip.Entry(path: name, data: d))
                total += sz
            }
        }
        if entries.isEmpty { return ("没有可打包的文件" + (skipped.isEmpty ? "" : "：" + skipped.joined(separator: "，")), false) }
        let data = Zip.create(entries)
        guard writeData(data, to: outURL) else { return ("写入失败：\(output)", false) }
        WorkspaceEvents.shared.bump(changed: Workspace.relative(outURL))
        var msg = "已打包 \(entries.count) 个文件 → \(Workspace.relative(outURL))（\(human(data.count))）"
        if !skipped.isEmpty { msg += "\n跳过：" + skipped.prefix(20).joined(separator: "，") }
        return (msg, true)
    }

    /// Extracts entries into a workspace directory. `stripTop` removes a single shared top folder.
    @MainActor
    static func extract(_ entries: [Zip.Entry], into destRel: String, stripTop: Bool, maxFile: Int = 50 * 1024 * 1024) -> (written: Int, skipped: [String], ok: Bool) {
        guard let dest = Workspace.resolve(destRel) else { return (0, ["目标路径越界"], false) }
        var prefix = ""
        if stripTop, let first = entries.first, let slash = first.path.firstIndex(of: "/") {
            let top = String(first.path[first.path.startIndex...slash])
            if entries.allSatisfy({ $0.path.hasPrefix(top) }) { prefix = top }
        }
        var written = 0
        var skipped: [String] = []
        let destPath = dest.standardizedFileURL.path
        for e in entries {
            var p = e.path
            if !prefix.isEmpty { p = String(p.dropFirst(prefix.count)) }
            if p.isEmpty || p.hasPrefix("__MACOSX") || p.hasSuffix("/.DS_Store") || p == ".DS_Store" { continue }
            if e.data.count > maxFile { skipped.append(p + "（\(human(e.data.count))，太大）"); continue }
            let target = dest.appendingPathComponent(p).standardizedFileURL
            guard target.path.hasPrefix(destPath + "/") else { skipped.append(p + "（路径越界）"); continue }
            if writeData(e.data, to: target) { written += 1 } else { skipped.append(p + "（写入失败）") }
        }
        WorkspaceEvents.shared.bump(changed: Workspace.relative(dest))
        return (written, skipped, true)
    }

    @MainActor
    static func unzip(file: String, dest: String?) -> (String, Bool) {
        guard let u = Workspace.resolve(file), let data = FileManager.default.contents(atPath: u.path) else { return ("找不到文件：\(file)", false) }
        guard let entries = Zip.read(data) else { return ("不是有效的 zip（或是不支持的 ZIP64 格式）", false) }
        var d = dest?.trimmed ?? ""
        if d.isEmpty {
            let parent = Workspace.relative(u.deletingLastPathComponent())
            let stem = u.deletingPathExtension().lastPathComponent
            d = parent.isEmpty ? stem : parent + "/" + stem
        }
        let r = extract(entries, into: d, stripTop: false)
        if !r.ok { return (r.skipped.joined(separator: "，"), false) }
        var msg = "已解压 \(r.written) 个文件 → \(d)/"
        if !r.skipped.isEmpty { msg += "\n跳过 \(r.skipped.count) 个：" + r.skipped.prefix(20).joined(separator: "，") }
        return (msg, true)
    }

    // MARK: GitHub repo import

    /// Parses "owner/repo", "https://github.com/owner/repo(.git)(/tree/branch)".
    static func parseRepo(_ s: String) -> (owner: String, repo: String, branch: String?)? {
        var t = s.trimmed
        if t.hasSuffix("/") { t.removeLast() }
        for p in ["https://", "http://"] where t.hasPrefix(p) { t = String(t.dropFirst(p.count)) }
        if t.hasPrefix("www.") { t = String(t.dropFirst(4)) }
        if t.hasPrefix("github.com/") { t = String(t.dropFirst(11)) }
        let parts = t.split(separator: "/").map(String.init)
        guard parts.count >= 2 else { return nil }
        let owner = parts[0]
        var repo = parts[1]
        if repo.hasSuffix(".git") { repo = String(repo.dropLast(4)) }
        let ok = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "-_."))
        guard !owner.isEmpty, !repo.isEmpty,
              owner.unicodeScalars.allSatisfy({ ok.contains($0) }),
              repo.unicodeScalars.allSatisfy({ ok.contains($0) }) else { return nil }
        var branch: String? = nil
        if parts.count >= 4, parts[2] == "tree" { branch = parts[3...].joined(separator: "/") }
        return (owner, repo, branch)
    }

    @MainActor
    static func importRepo(_ spec: String, branch: String?) async -> ToolResult {
        guard let r = parseRepo(spec) else { return .err("看不懂仓库地址，请用 owner/repo 或 https://github.com/owner/repo") }
        var branches: [String] = []
        if let b = branch?.trimmed, !b.isEmpty { branches = [b] }
        else if let b = r.branch { branches = [b] }
        else { branches = ["main", "master"] }
        var lastErr = ""
        for b in branches {
            let encoded = b.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? b
            guard let url = URL(string: "https://codeload.github.com/\(r.owner)/\(r.repo)/zip/refs/heads/\(encoded)") else { continue }
            var req = URLRequest(url: url)
            req.timeoutInterval = 120
            do {
                let (data, resp) = try await URLSession.shared.data(for: req)
                let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                if code != 200 { lastErr = "分支 \(b)：HTTP \(code)"; continue }
                if data.count > 150 * 1024 * 1024 { return .err("仓库压缩包 \(human(data.count))，超过 150MB，手机上不导入") }
                guard let entries = Zip.read(data) else { return .err("下载成功但解压失败（可能是 ZIP64 超大仓库）") }
                let res = extract(entries, into: r.repo, stripTop: true, maxFile: 20 * 1024 * 1024)
                if !res.ok { return .err(res.skipped.joined(separator: "，")) }
                var out = "已导入 \(r.owner)/\(r.repo)（分支 \(b)，压缩包 \(human(data.count))）→ 工作区 \(r.repo)/，共写入 \(res.written) 个文件。"
                if !res.skipped.isEmpty { out += "\n跳过 \(res.skipped.count) 个：" + res.skipped.prefix(15).joined(separator: "，") }
                if let top = Workspace.resolve(r.repo) {
                    let names = ((try? FileManager.default.contentsOfDirectory(atPath: top.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                    out += "\n顶层：" + names.prefix(40).joined(separator: "  ")
                }
                return ToolResult(output: out)
            } catch {
                lastErr = "分支 \(b)：\(error.localizedDescription)"
            }
        }
        return .err("下载失败（\(lastErr)）。私有仓库无法用这种方式导入；也可能是分支名不对。")
    }
}
