import Foundation
import UIKit

enum KnowledgeTools {
    private static func s(_ d: String) -> [String: Any] { ToolKit.s(d) }

    private static var cardSchema: [String: Any] {
        var fieldProps: [String: Any] = [:]
        fieldProps["label"] = s("名称")
        fieldProps["value"] = s("值")
        var field: [String: Any] = [:]
        field["type"] = "object"
        field["properties"] = fieldProps
        field["required"] = ["label", "value"]

        var actionSchema: [String: Any] = [:]
        actionSchema["type"] = "string"
        actionSchema["enum"] = ["send", "open", "copy"]
        actionSchema["description"] = "send=把 value 作为用户消息发给助手；open=打开 http(s) 网址；copy=复制 value"
        var buttonProps: [String: Any] = [:]
        buttonProps["label"] = s("按钮文字")
        buttonProps["action"] = actionSchema
        buttonProps["value"] = s("按钮的值")
        var button: [String: Any] = [:]
        button["type"] = "object"
        button["properties"] = buttonProps
        button["required"] = ["label", "action", "value"]

        var fieldsArr: [String: Any] = [:]
        fieldsArr["type"] = "array"
        fieldsArr["items"] = field
        fieldsArr["description"] = "信息行"
        var buttonsArr: [String: Any] = [:]
        buttonsArr["type"] = "array"
        buttonsArr["items"] = button
        buttonsArr["description"] = "按钮"

        var props: [String: Any] = [:]
        props["title"] = s("标题（必填）")
        props["subtitle"] = s("副标题")
        props["body"] = s("正文")
        props["imageURL"] = s("图片 http(s) 地址")
        props["fields"] = fieldsArr
        props["buttons"] = buttonsArr

        var card: [String: Any] = [:]
        card["type"] = "object"
        card["description"] = "card_v1 卡片"
        card["properties"] = props
        card["required"] = ["title"]
        return card
    }

    @MainActor
    static func all() -> [AgentTool] {
        [
            AgentTool(spec: ToolSpec(name: "kb_search",
                                     description: "在用户的本地知识库里检索资料（关键词 + 语义混合检索），返回最相关的片段和来源文档名。kb 可填知识库名称或 id，不填则搜索全部。",
                                     parameters: ToolKit.obj(["query": s("要查的问题或关键词"), "kb": s("知识库名称或 id，可空"),
                                                              "limit": ToolKit.i("返回条数，默认 6")], ["query"])),
                      risk: { _ in .safe }, run: { a in await kbSearch(a) }),
            AgentTool(spec: ToolSpec(name: "kb_add_text",
                                     description: "把一段文字作为新文档存进知识库（知识库不存在时会按名称新建）。",
                                     parameters: ToolKit.obj(["kb": s("知识库名称或 id"), "title": s("文档标题"), "text": s("正文")], ["kb", "title", "text"])),
                      risk: { _ in .write }, run: { a in await kbAddText(a) }),
            AgentTool(spec: ToolSpec(name: "memory_save",
                                     description: "保存一条关于用户的长期记忆（偏好、事实、约定）。只存用户明确说过、以后有用的信息，不要存密钥或密码。",
                                     parameters: ToolKit.obj(["text": s("记忆内容，一句话"), "tags": s("标签，逗号分隔，可空")], ["text"])),
                      risk: { _ in .safe }, run: { a in memorySave(a) }),
            AgentTool(spec: ToolSpec(name: "memory_search",
                                     description: "搜索长期记忆，返回 id、内容和标签。",
                                     parameters: ToolKit.obj(["query": s("关键词")], ["query"])),
                      risk: { _ in .safe }, run: { a in memorySearch(a) }),
            AgentTool(spec: ToolSpec(name: "memory_delete",
                                     description: "按 id 删除一条长期记忆（id 用 memory_search 查）。",
                                     parameters: ToolKit.obj(["id": s("记忆 id")], ["id"])),
                      risk: { _ in .write }, run: { a in memoryDelete(a) }),
            AgentTool(spec: ToolSpec(name: "render_card",
                                     description: "在对话里给用户显示一张交互卡片（标题、正文、图片、信息行、按钮）。按钮 action：send 把 value 当作用户消息发回给你；open 打开 http(s) 网址；copy 复制 value。\n" + CardV1.schemaHelp,
                                     parameters: ToolKit.obj(["card": cardSchema], ["card"])),
                      risk: { _ in .safe }, run: { a in renderCard(a) }),
            AgentTool(spec: ToolSpec(name: "ocr_image",
                                     description: "识别工作区里一张图片中的文字（中文+英文，手机本地离线识别）。",
                                     parameters: ToolKit.obj(["path": s("图片相对路径，如 photos/a.jpg")], ["path"])),
                      risk: { _ in .safe }, run: { a in await ocrImage(a) }),
        ]
    }

    // MARK: implementations

    @MainActor
    static func kbSearch(_ a: [String: Any]) async -> ToolResult {
        let q = ToolKit.str(a, "query").trimmed
        guard !q.isEmpty else { return .err("query 不能为空") }
        if KnowledgeStore.all().isEmpty { return .err("还没有任何知识库。请让用户在「资源 → 知识库」里导入文档，或用 kb_add_text 添加。") }
        var kbId: String? = nil
        let kbArg = ToolKit.str(a, "kb").trimmed
        if !kbArg.isEmpty {
            guard let kb = KnowledgeStore.resolve(kbArg) else {
                let names = KnowledgeStore.all().map { $0.name }.joined(separator: "、")
                return .err("找不到知识库「\(kbArg)」。现有：\(names)")
            }
            kbId = kb.id
        }
        var limit = intValue(a["limit"])
        if limit <= 0 { limit = 6 }
        let hits = await KnowledgeStore.search(query: q, kbId: kbId, limit: min(limit, 20))
        if hits.isEmpty { return ToolResult(output: "知识库里没有找到和「\(q)」相关的内容。") }
        var body = ""
        for (i, h) in hits.enumerated() {
            body += "[\(i + 1)] 来源：\(h.docName)  相关度：\(String(format: "%.4f", h.score))\n\(h.text.truncated(1500))\n\n"
        }
        return ToolResult(output: "找到 \(hits.count) 条相关片段：\n" + Fence.untrusted("知识库", Redactor.redact(body)))
    }

    @MainActor
    static func kbAddText(_ a: [String: Any]) async -> ToolResult {
        let kbName = ToolKit.str(a, "kb").trimmed
        let title = ToolKit.str(a, "title").trimmed
        let text = ToolKit.str(a, "text")
        guard !text.trimmed.isEmpty else { return .err("text 不能为空") }
        let kb = KnowledgeStore.resolve(kbName) ?? KnowledgeStore.create(name: kbName.isEmpty ? "我的知识库" : kbName)
        let (doc, warn) = await KnowledgeStore.addDocument(kbId: kb.id, name: title.isEmpty ? "笔记" : title, text: text)
        guard let d = doc else { return .err(warn ?? "入库失败") }
        var out = "已存入知识库「\(kb.name)」：文档「\(d.name)」，\(d.chars) 字。"
        if let w = warn { out += "\n注意：" + w }
        return ToolResult(output: out)
    }

    @MainActor
    static func memorySave(_ a: [String: Any]) -> ToolResult {
        let t = ToolKit.str(a, "text").trimmed
        guard !t.isEmpty else { return .err("text 不能为空") }
        if Redactor.redact(t) != t { return .err("这条内容看起来包含密钥/密码，不能存进记忆") }
        let id = MemoryStore.save(text: t, tags: ToolKit.str(a, "tags"))
        return ToolResult(output: "已记住（id: \(id)）：\(t)")
    }

    @MainActor
    static func memorySearch(_ a: [String: Any]) -> ToolResult {
        let q = ToolKit.str(a, "query").trimmed
        let items = q.isEmpty ? Array(MemoryStore.all().prefix(20)) : MemoryStore.search(q, limit: 20)
        if items.isEmpty { return ToolResult(output: "没有找到相关记忆。") }
        let lines = items.map { "- id: \($0.id)  \($0.text)" + ($0.tags.isEmpty ? "" : "  [\($0.tags)]") }
        return ToolResult(output: lines.joined(separator: "\n"))
    }

    @MainActor
    static func memoryDelete(_ a: [String: Any]) -> ToolResult {
        let id = ToolKit.str(a, "id").trimmed
        guard let m = MemoryStore.get(id) else { return .err("没有这条记忆：\(id)") }
        MemoryStore.delete(id)
        return ToolResult(output: "已删除记忆：\(m.text)")
    }

    @MainActor
    static func renderCard(_ a: [String: Any]) -> ToolResult {
        var raw: Any? = a["card"]
        if raw == nil && a["title"] != nil { raw = a }
        let (card, err) = CardV1.normalize(raw)
        guard let c = card else { return .err(err ?? CardV1.schemaHelp) }
        return ToolResult(output: c.toolOutput())
    }

    @MainActor
    static func ocrImage(_ a: [String: Any]) async -> ToolResult {
        let rel = ToolKit.str(a, "path")
        guard let u = Workspace.resolve(rel) else { return .err("路径越界，只能访问工作区") }
        guard let data = FileManager.default.contents(atPath: u.path) else { return .err("文件不存在：\(rel)") }
        let text: String? = await Task.detached(priority: .userInitiated) { () -> String? in
            guard let img = UIImage(data: data) else { return nil }
            return KBExtract.ocr(image: img)
        }.value
        guard let t = text else { return .err("不是可识别的图片文件") }
        if t.trimmed.isEmpty { return ToolResult(output: "图片里没有识别出文字。") }
        return ToolResult(output: "识别结果：\n" + Fence.untrusted(rel, t.truncated(20000)))
    }
}
