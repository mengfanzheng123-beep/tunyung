import Foundation
import SwiftUI

// MARK: - Workflow data model (stored as Store objects of kind "workflow" / "wfrun")

struct WFNode: Codable, Identifiable, Equatable {
    var id: String
    var type: WFNodeType
    var title: String
    var x: Double
    var y: Double
    var config: [String: String]

    init(id: String = WFID.short(), type: WFNodeType, title: String? = nil, x: Double = 200, y: Double = 100,
         config: [String: String]? = nil) {
        self.id = id
        self.type = type
        self.title = title ?? type.label
        self.x = x
        self.y = y
        var c = type.defaultConfig
        if let extra = config { for (k, v) in extra { c[k] = v } }
        self.config = c
    }
}

struct WFEdge: Codable, Identifiable, Equatable {
    var id: String
    var from: String
    var fromPort: String
    var to: String

    init(id: String = WFID.short(), from: String, fromPort: String = "out", to: String) {
        self.id = id
        self.from = from
        self.fromPort = fromPort
        self.to = to
    }
}

struct Workflow: Codable, Identifiable, Equatable {
    var id: String
    var name: String
    var desc: String
    var nodes: [WFNode]
    var edges: [WFEdge]
    var updated: Date

    static func blank(name: String = "新工作流") -> Workflow {
        let s = WFNode(type: .start, x: 200, y: 80)
        let e = WFNode(type: .end, x: 200, y: 260)
        return Workflow(id: UUID().uuidString, name: name, desc: "", nodes: [s, e],
                        edges: [WFEdge(from: s.id, fromPort: "out", to: e.id)], updated: Date())
    }

    func node(_ id: String) -> WFNode? { nodes.first { $0.id == id } }
}

struct WFStep: Codable, Identifiable, Equatable {
    var id: String = UUID().uuidString
    var nodeId: String
    var title: String
    var type: String = ""
    var input: String
    var output: String
    var ok: Bool
    var ms: Int
    /// JSON object string: variables *after* this step ran.
    var vars: String
    var workspaceSnapshotId: String? = nil
    var port: String? = nil
}

struct WFRun: Codable, Identifiable, Equatable {
    var id: String
    var workflowId: String
    var workflowName: String = ""
    var started: Date
    var status: String          // running / ok / error / cancelled
    var input: String = ""
    var output: String = ""
    var error: String? = nil
    var note: String? = nil
    /// Variables before the first step (JSON object string).
    var initialVars: String = "{}"
    var steps: [WFStep] = []

    var statusLabel: String {
        switch status {
        case "running": return "运行中"
        case "ok": return "成功"
        case "error": return "出错"
        case "cancelled": return "已停止"
        default: return status
        }
    }
    var statusColor: Color {
        switch status {
        case "ok": return .green
        case "error": return .red
        case "running": return .blue
        default: return .orange
        }
    }
}

enum WFID {
    static func short() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(8)).lowercased()
    }
}

// MARK: - Node config field definitions

enum WFFieldKind: Equatable {
    case line
    case multiline
    case code
    case number
    case agent
    case tool
    case kb
    case choice([String])
}

struct WFField: Identifiable {
    var key: String
    var label: String
    var kind: WFFieldKind
    var hint: String = ""
    var id: String { key }
}

// MARK: - The 24 node types

enum WFNodeType: String, Codable, CaseIterable, Identifiable {
    case start
    case end
    case llm
    case agent
    case tool
    case codeJS = "code_js"
    case python
    case http
    case condition
    case branch = "switch"
    case loop
    case setVar = "set_var"
    case template
    case jsonExtract = "json_extract"
    case textSplit = "text_split"
    case merge
    case kbSearch = "kb_search"
    case memoryWrite = "memory_write"
    case memoryRead = "memory_read"
    case fileWrite = "file_write"
    case fileRead = "file_read"
    case delay
    case approval
    case card

    var id: String { rawValue }

    var label: String {
        switch self {
        case .start: return "开始"
        case .end: return "结束"
        case .llm: return "大模型"
        case .agent: return "智能体"
        case .tool: return "工具"
        case .codeJS: return "代码 JS"
        case .python: return "Python"
        case .http: return "HTTP 请求"
        case .condition: return "条件"
        case .branch: return "分支"
        case .loop: return "循环"
        case .setVar: return "变量"
        case .template: return "文本模板"
        case .jsonExtract: return "JSON 提取"
        case .textSplit: return "文本切分"
        case .merge: return "合并"
        case .kbSearch: return "知识库检索"
        case .memoryWrite: return "写记忆"
        case .memoryRead: return "读记忆"
        case .fileWrite: return "写文件"
        case .fileRead: return "读文件"
        case .delay: return "延时"
        case .approval: return "人工确认"
        case .card: return "卡片输出"
        }
    }

    var symbol: String {
        switch self {
        case .start: return "play.circle.fill"
        case .end: return "flag.checkered"
        case .llm: return "sparkles"
        case .agent: return "person.crop.circle.badge.checkmark"
        case .tool: return "wrench.and.screwdriver"
        case .codeJS: return "curlybraces"
        case .python: return "chevron.left.forwardslash.chevron.right"
        case .http: return "network"
        case .condition: return "arrow.triangle.branch"
        case .branch: return "arrow.triangle.swap"
        case .loop: return "repeat"
        case .setVar: return "x.squareroot"
        case .template: return "text.quote"
        case .jsonExtract: return "doc.text.magnifyingglass"
        case .textSplit: return "scissors"
        case .merge: return "arrow.triangle.merge"
        case .kbSearch: return "books.vertical"
        case .memoryWrite: return "brain.head.profile"
        case .memoryRead: return "brain"
        case .fileWrite: return "square.and.pencil"
        case .fileRead: return "doc.text"
        case .delay: return "timer"
        case .approval: return "hand.raised"
        case .card: return "rectangle.on.rectangle"
        }
    }

    var group: String {
        switch self {
        case .start, .end: return "基础"
        case .llm, .agent: return "AI"
        case .condition, .branch, .loop, .delay: return "逻辑"
        case .setVar, .template, .jsonExtract, .textSplit, .merge: return "数据"
        case .tool, .codeJS, .python, .http, .kbSearch, .memoryWrite, .memoryRead, .fileWrite, .fileRead: return "工具"
        case .approval, .card: return "交互"
        }
    }

    static let groups = ["基础", "AI", "逻辑", "数据", "工具", "交互"]

    var color: Color {
        switch group {
        case "基础": return .green
        case "AI": return .purple
        case "逻辑": return .orange
        case "数据": return .teal
        case "工具": return .blue
        default: return .pink
        }
    }

    var hasInput: Bool { self != .start }

    /// Nodes that may change workspace files (auto workspace snapshot before them).
    var mayWrite: Bool {
        switch self {
        case .fileWrite, .tool, .agent, .python: return true
        default: return false
        }
    }

    func outPorts(_ config: [String: String]) -> [String] {
        switch self {
        case .end: return []
        case .condition: return ["true", "false"]
        case .loop: return ["body", "done"]
        case .branch: return WFNodeType.switchCases(config) + ["default"]
        default: return ["out"]
        }
    }

    static func switchCases(_ config: [String: String]) -> [String] {
        let raw = (config["cases"] ?? "").replacingOccurrences(of: "，", with: ",")
        var out: [String] = []
        for p in raw.split(separator: ",") {
            let t = String(p).trimmed
            if !t.isEmpty && !out.contains(t) && t != "default" { out.append(t) }
        }
        return out
    }

    static func portLabel(_ p: String) -> String {
        switch p {
        case "out": return ""
        case "true": return "是"
        case "false": return "否"
        case "body": return "每项"
        case "done": return "完成"
        case "default": return "其他"
        default: return p
        }
    }

    var defaultConfig: [String: String] {
        switch self {
        case .start: return ["var": "input", "default": ""]
        case .end: return ["template": "{{last}}"]
        case .llm: return ["prompt": "{{input}}", "system": "", "model": "", "save_as": ""]
        case .agent: return ["agent": "default", "task": "{{input}}", "save_as": ""]
        case .tool: return ["tool": "fs_list", "args": "{\"path\": \"\"}", "save_as": ""]
        case .codeJS: return ["code": "// input：上一步输出（JSON 会自动解析）；vars：全部变量\nreturn String(input).toUpperCase();", "save_as": ""]
        case .python: return ["code": "# input：上一步输出（JSON 会自动解析）\nprint(input)", "save_as": ""]
        case .http: return ["method": "GET", "url": "https://", "headers": "", "body": "", "save_as": ""]
        case .condition: return ["expr": "String(input).length > 0"]
        case .branch: return ["expr": "String(input).trim()", "cases": "A,B"]
        case .loop: return ["items": "{{input}}", "max": "50"]
        case .setVar: return ["name": "x", "value": "{{input}}"]
        case .template: return ["template": "{{input}}", "save_as": ""]
        case .jsonExtract: return ["source": "{{input}}", "path": "data.0.name", "save_as": ""]
        case .textSplit: return ["source": "{{input}}", "sep": "\\n"]
        case .merge: return ["mode": "文本拼接", "sep": "\\n\\n"]
        case .kbSearch: return ["query": "{{input}}", "kb": "", "limit": "5", "save_as": ""]
        case .memoryWrite: return ["text": "{{input}}", "tags": "工作流"]
        case .memoryRead: return ["query": "{{input}}", "limit": "5", "save_as": ""]
        case .fileWrite: return ["path": "output/result.md", "content": "{{input}}", "mode": "覆盖"]
        case .fileRead: return ["path": "README.md", "save_as": ""]
        case .delay: return ["seconds": "1"]
        case .approval: return ["message": "请确认是否继续：\n{{input}}"]
        case .card: return ["card": "{\"title\": \"结果\", \"body\": \"{{input}}\"}"]
        }
    }

    var fields: [WFField] {
        let saveAs = WFField(key: "save_as", label: "另存为变量名（可空）", kind: .line, hint: "之后可用 {{变量名}} 引用")
        switch self {
        case .start:
            return [WFField(key: "var", label: "输入变量名", kind: .line, hint: "如 input、topic"),
                    WFField(key: "default", label: "默认输入（运行时没填就用它）", kind: .multiline)]
        case .end:
            return [WFField(key: "template", label: "输出模板", kind: .multiline, hint: "{{last}} 是最后一步的输出")]
        case .llm:
            return [WFField(key: "prompt", label: "提示词模板", kind: .multiline),
                    WFField(key: "system", label: "系统提示（可空）", kind: .multiline),
                    WFField(key: "model", label: "模型名（空=当前模型）", kind: .line), saveAs]
        case .agent:
            return [WFField(key: "agent", label: "智能体", kind: .agent),
                    WFField(key: "task", label: "任务模板", kind: .multiline), saveAs]
        case .tool:
            return [WFField(key: "tool", label: "工具", kind: .tool),
                    WFField(key: "args", label: "参数 JSON 模板", kind: .code, hint: "值里可用 {{input}}，会自动转义"), saveAs]
        case .codeJS:
            return [WFField(key: "code", label: "JS 代码（函数体，用 return 返回）", kind: .code), saveAs]
        case .python:
            return [WFField(key: "code", label: "Python 代码（print 的内容作为输出）", kind: .code), saveAs]
        case .http:
            return [WFField(key: "method", label: "方法", kind: .choice(["GET", "POST", "PUT", "PATCH", "DELETE"])),
                    WFField(key: "url", label: "URL 模板", kind: .line),
                    WFField(key: "headers", label: "请求头（每行 Key: Value）", kind: .multiline),
                    WFField(key: "body", label: "请求体模板", kind: .multiline), saveAs]
        case .condition:
            return [WFField(key: "expr", label: "JS 条件表达式（真→是，假→否）", kind: .code, hint: "可用 input、vars")]
        case .branch:
            return [WFField(key: "expr", label: "JS 表达式（结果和分支值比较）", kind: .code),
                    WFField(key: "cases", label: "分支值（逗号分隔，不匹配走“其他”）", kind: .line)]
        case .loop:
            return [WFField(key: "items", label: "列表来源（JSON 数组或按行）", kind: .multiline, hint: "循环体里用 {{item}} {{index}}"),
                    WFField(key: "max", label: "最多循环次数", kind: .number)]
        case .setVar:
            return [WFField(key: "name", label: "变量名", kind: .line),
                    WFField(key: "value", label: "值模板", kind: .multiline)]
        case .template:
            return [WFField(key: "template", label: "文本模板", kind: .multiline), saveAs]
        case .jsonExtract:
            return [WFField(key: "source", label: "JSON 来源", kind: .multiline),
                    WFField(key: "path", label: "点路径（如 data.items.0.name）", kind: .line), saveAs]
        case .textSplit:
            return [WFField(key: "source", label: "文本来源", kind: .multiline),
                    WFField(key: "sep", label: "分隔符（\\n=换行）", kind: .line)]
        case .merge:
            return [WFField(key: "mode", label: "合并方式", kind: .choice(["文本拼接", "JSON 数组"])),
                    WFField(key: "sep", label: "分隔符（\\n=换行）", kind: .line)]
        case .kbSearch:
            return [WFField(key: "query", label: "检索词模板", kind: .multiline),
                    WFField(key: "kb", label: "知识库", kind: .kb),
                    WFField(key: "limit", label: "返回条数", kind: .number), saveAs]
        case .memoryWrite:
            return [WFField(key: "text", label: "要记住的内容", kind: .multiline),
                    WFField(key: "tags", label: "标签", kind: .line)]
        case .memoryRead:
            return [WFField(key: "query", label: "检索词模板", kind: .multiline),
                    WFField(key: "limit", label: "返回条数", kind: .number), saveAs]
        case .fileWrite:
            return [WFField(key: "path", label: "工作区相对路径", kind: .line),
                    WFField(key: "content", label: "内容模板", kind: .multiline),
                    WFField(key: "mode", label: "写入方式", kind: .choice(["覆盖", "追加"]))]
        case .fileRead:
            return [WFField(key: "path", label: "工作区相对路径", kind: .line), saveAs]
        case .delay:
            return [WFField(key: "seconds", label: "等待秒数（最多 600）", kind: .number)]
        case .approval:
            return [WFField(key: "message", label: "确认提示模板", kind: .multiline)]
        case .card:
            return [WFField(key: "card", label: "卡片 JSON 模板（title/subtitle/body/fields/buttons）", kind: .code)]
        }
    }

    /// Accepts raw values, case names and Chinese labels (for agent-built workflows).
    static func parse(_ s: String) -> WFNodeType? {
        let t = s.trimmed
        if let v = WFNodeType(rawValue: t) { return v }
        let low = t.lowercased()
        for c in WFNodeType.allCases {
            if c.rawValue == low || "\(c)".lowercased() == low || c.label == t || c.label.replacingOccurrences(of: " ", with: "") == t {
                return c
            }
        }
        switch low {
        case "js", "javascript", "code": return .codeJS
        case "py": return .python
        case "if": return .condition
        case "var", "variable": return .setVar
        case "for", "foreach": return .loop
        default: return nil
        }
    }
}
