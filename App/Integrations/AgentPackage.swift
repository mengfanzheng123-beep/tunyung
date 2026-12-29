import SwiftUI
import UniformTypeIdentifiers

/// `.agentpkg` = zip with manifest.json, agents.json, objects/<kind>.json and files/apps/**. Never secrets.
enum AgentPackage {
    static let kinds = ["workflow", "mcp", "plugin", "miniapp", "kb"]
    static let secretKeys: Set<String> = ["tokenRef", "secretRef", "keyRef", "token", "apiKey", "secret", "password"]
    static let maxFilesBytes = 50 * 1024 * 1024

    /// Recursively blank any secret-like fields.
    static func stripSecrets(_ any: Any) -> Any {
        if let d = any as? [String: Any] {
            var out: [String: Any] = [:]
            for (k, v) in d {
                if secretKeys.contains(k) { out[k] = (v is String) ? "" : NSNull() }
                else { out[k] = stripSecrets(v) }
            }
            return out
        }
        if let a = any as? [Any] { return a.map { stripSecrets($0) } }
        return any
    }

    @MainActor
    static func export() -> URL? {
        var entries: [Zip.Entry] = []
        let iso = ISO8601DateFormatter()
        let manifest: [String: Any] = ["format": "tunyung.agentpkg", "version": 1, "created": iso.string(from: Date()), "app": "Tunyung"]
        entries.append(Zip.Entry(path: "manifest.json", data: Data(JSON.string(manifest, pretty: true).utf8)))

        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let d = try? enc.encode(Store.shared.agents()) {
            entries.append(Zip.Entry(path: "agents.json", data: d))
        }
        for kind in kinds {
            let rows = Store.shared.db.query("SELECT id,json FROM objects WHERE kind=?", [kind])
            var arr: [[String: Any]] = []
            for r in rows {
                guard let id = r["id"] as? String, let js = r["json"] as? String, let obj = JSON.object(js) else { continue }
                arr.append(["id": id, "json": stripSecrets(obj)])
            }
            if !arr.isEmpty {
                entries.append(Zip.Entry(path: "objects/\(kind).json", data: Data(JSON.string(arr, pretty: true).utf8)))
            }
        }
        if let apps = Workspace.resolve("apps"), Workspace.isDir(apps) {
            var total = 0
            for f in Workspace.allFiles(under: apps, limit: 3000) {
                guard let d = FileManager.default.contents(atPath: f.path) else { continue }
                total += d.count
                if total > maxFilesBytes { break }
                entries.append(Zip.Entry(path: "files/" + Workspace.relative(f), data: d))
            }
        }
        let df = DateFormatter()
        df.dateFormat = "yyyyMMdd-HHmm"
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("agentpkg", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent("Tunyung-\(df.string(from: Date())).agentpkg")
        do {
            try? FileManager.default.removeItem(at: url)
            try Zip.create(entries).write(to: url, options: .atomic)
            return url
        } catch {
            return nil
        }
    }

    /// Short Chinese description of what an export contains.
    @MainActor
    static func contentsSummary() -> String {
        var parts: [String] = ["\(Store.shared.agents().count) 个智能体"]
        let names = ["workflow": "工作流", "mcp": "MCP 服务器", "plugin": "插件", "miniapp": "小程序", "kb": "知识库（仅名称信息）"]
        for k in kinds {
            let n = Store.shared.db.query("SELECT COUNT(*) AS n FROM objects WHERE kind=?", [k]).first?["n"] as? Int ?? 0
            if n > 0 { parts.append("\(n) 个\(names[k] ?? k)") }
        }
        return parts.joined(separator: "、")
    }

    @MainActor
    static func importPackage(_ url: URL) -> String {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        guard let data = try? Data(contentsOf: url) else { return "❌ 读取文件失败" }
        guard let entries = Zip.read(data) else { return "❌ 不是有效的分享包（无法解压）" }
        guard let mf = entries.first(where: { $0.path == "manifest.json" }),
              let manifest = JSON.object(String(data: mf.data, encoding: .utf8) ?? "") as? [String: Any],
              (manifest["format"] as? String) == "tunyung.agentpkg" else {
            return "❌ 这不是 Tunyung 分享包（缺少 manifest.json）"
        }
        if intValue(manifest["version"]) > 1 { return "❌ 分享包版本太新，请先更新 Tunyung" }

        var lines: [String] = []
        if let ag = entries.first(where: { $0.path == "agents.json" }),
           let list = try? JSONDecoder().decode([AgentProfile].self, from: ag.data) {
            for a in list { Store.shared.saveAgent(a) }
            if !list.isEmpty { lines.append("\(list.count) 个智能体") }
        }
        let names = ["workflow": "工作流", "mcp": "MCP 服务器", "plugin": "插件", "miniapp": "小程序", "kb": "知识库"]
        var needSecrets = 0
        for kind in kinds {
            guard let e = entries.first(where: { $0.path == "objects/\(kind).json" }),
                  let arr = JSON.object(String(data: e.data, encoding: .utf8) ?? "") as? [[String: Any]] else { continue }
            var n = 0
            for item in arr {
                guard let id = item["id"] as? String, !id.isEmpty, let raw = item["json"] else { continue }
                guard var obj = stripSecrets(raw) as? [String: Any] else { continue }
                // keep this device's existing keychain references when overwriting
                if let oldJS = Store.shared.db.query("SELECT json FROM objects WHERE kind=? AND id=?", [kind, id]).first?["json"] as? String {
                    let old = JSON.dict(oldJS)
                    for k in ["tokenRef", "secretRef"] {
                        if let v = old[k] as? String, !v.isEmpty { obj[k] = v }
                    }
                }
                if kind == "plugin", (obj["authType"] as? String ?? "none") != "none", (obj["secretRef"] as? String ?? "").isEmpty { needSecrets += 1 }
                Store.shared.db.run("INSERT OR REPLACE INTO objects(kind,id,json,updated) VALUES(?,?,?,?)",
                                    [kind, id, JSON.string(obj), Date().timeIntervalSince1970])
                n += 1
            }
            if n > 0 { lines.append("\(n) 个\(names[kind] ?? kind)") }
        }
        var files = 0
        for e in entries where e.path.hasPrefix("files/apps/") && !e.path.hasSuffix("/") {
            let rel = String(e.path.dropFirst("files/".count))
            guard let dest = Workspace.resolve(rel), rel.hasPrefix("apps/") else { continue }
            try? FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            if (try? e.data.write(to: dest, options: .atomic)) != nil { files += 1 }
        }
        if files > 0 {
            lines.append("\(files) 个小程序文件")
            WorkspaceEvents.shared.bump(changed: nil)
        }
        MCPHub.shared.reload()
        PluginHub.shared.reload()
        if lines.isEmpty { return "分享包是空的，没有导入任何内容。" }
        var s = "✅ 已导入：" + lines.joined(separator: "、") + "。"
        s += "\n同 id 的内容已被覆盖。密钥/令牌不会随分享包传递"
        s += needSecrets > 0 ? "，有 \(needSecrets) 个插件需要你重新填写密钥。" : "，需要认证的 MCP/插件请重新填写。"
        return s
    }
}

struct SharePackageView: View {
    @State private var exportURL: URL? = nil
    @State private var exportInfo = ""
    @State private var showImporter = false
    @State private var importResult = ""

    init() {}

    private let skipped: [(String, String)] = [
        ("灵动岛 / 实时活动（Live Activity）", "需要单独的小组件扩展（App Extension），全能签自签名无法给扩展签名，所以没有加入。"),
        ("桌面小组件", "同样需要 App Extension，自签名装不上，没有加入。"),
        ("系统分享扩展（从别的 App 分享到 Tunyung）", "需要 Share Extension，自签名无法签，没有加入。可以用本页的导入功能代替。"),
        ("Siri / 快捷指令", "已包含：用 App Intents 实现在主程序里，不需要扩展。"),
    ]

    var body: some View {
        List {
            Section {
                Button {
                    if let u = AgentPackage.export() {
                        exportURL = u
                        let size = ((try? FileManager.default.attributesOfItem(atPath: u.path)[.size]) as? Int) ?? 0
                        exportInfo = "已生成 \(u.lastPathComponent)（\(max(1, size / 1024)) KB）：\(AgentPackage.contentsSummary())"
                    } else {
                        exportURL = nil
                        exportInfo = "❌ 生成失败"
                    }
                } label: {
                    Label("生成分享包", systemImage: "shippingbox")
                }
                if let u = exportURL {
                    ShareLink(item: u) {
                        Label("分享 / 存到文件", systemImage: "square.and.arrow.up")
                    }
                }
                if !exportInfo.isEmpty {
                    Text(exportInfo).font(.footnote).foregroundStyle(.secondary)
                }
            } header: {
                Text("导出")
            } footer: {
                Text("包含：智能体、工作流、MCP 服务器、插件、小程序（含文件）、知识库名称。不包含任何 API Key、令牌和密钥，也不包含知识库文档内容和聊天记录。")
            }
            Section {
                Button {
                    showImporter = true
                } label: {
                    Label("导入 .agentpkg 文件", systemImage: "square.and.arrow.down")
                }
                if !importResult.isEmpty {
                    Text(importResult).font(.footnote).foregroundStyle(.secondary).textSelection(.enabled)
                }
            } header: {
                Text("导入")
            }
            Section("没有包含的功能") {
                ForEach(skipped.indices, id: \.self) { i in
                    VStack(alignment: .leading, spacing: 3) {
                        Text(skipped[i].0).font(.subheadline)
                        Text(skipped[i].1).font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
        .navigationTitle("分享包")
        .fileImporter(isPresented: $showImporter, allowedContentTypes: [.item]) { result in
            switch result {
            case .success(let url):
                importResult = AgentPackage.importPackage(url)
            case .failure(let error):
                importResult = "❌ " + error.localizedDescription
            }
        }
    }
}
