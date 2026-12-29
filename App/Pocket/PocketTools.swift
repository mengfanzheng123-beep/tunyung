import Foundation

/// Agent tools for Phase 2 口袋电脑.
enum PocketTools {
    /// The agent's terminal working directory (kept between shell_run calls).
    @MainActor static var agentCwd = ""

    static func shellRisk(_ command: String) -> RiskLevel {
        let c = " " + command.lowercased() + " "
        let writeMarks = [" rm ", " rmdir ", " mv ", " cp ", ">", " touch ", " mkdir ", " replace ", " unzip ", " zip ",
                          " snapshot restore", " snapshot fork", " snap restore", " snap fork", " -o ", " python", " py ", " node ", " del "]
        for m in writeMarks where c.contains(m) { return .write }
        if c.hasPrefix(" rm") || c.hasPrefix(" mv") || c.hasPrefix(" cp") { return .write }
        return .safe
    }

    @MainActor
    static func all() -> [AgentTool] {
        [
            AgentTool(spec: ToolSpec(name: "shell_run",
                                     description: "在手机上的迷你终端里执行命令（App 自带实现，操作工作区，/ 是工作区根目录）。支持 ls cd pwd cat head tail wc echo(> >>) touch mkdir -p rm(移到回收站) mv cp -r tree find grep -rni replace du date js node python snapshot curl zip unzip，以及 | 管道、&& 和 ;。工作目录在多次调用之间保持。不能运行 apt/gcc/git/npm 等真正的 Linux 程序。",
                                     parameters: ToolKit.obj(["command": ToolKit.s("要执行的命令"), "cwd": ToolKit.s("可选：先切换到这个目录（相对工作区）")], ["command"])),
                      risk: { a in shellRisk(ToolKit.str(a, "command")) },
                      run: { a in
                          var cwd = agentCwd
                          let want = ToolKit.str(a, "cwd").trimmed
                          if !want.isEmpty {
                              if let u = Workspace.resolve(Shell.join("", want)), Workspace.isDir(u) { cwd = Workspace.relative(u) }
                              else { return .err("目录不存在：\(want)") }
                          }
                          let cmd = ToolKit.str(a, "command")
                          let out = await Shell.run(cmd, cwd: &cwd)
                          agentCwd = cwd
                          var text = out.hasPrefix(Shell.clearMarker) ? "（已清屏）" : out
                          if text.trimmed.isEmpty { text = "（完成，无输出）" }
                          let failed = text.hasPrefix("未知命令") || text.hasPrefix("语法错误") || text.hasPrefix("iOS 不支持")
                          return ToolResult(output: "[cwd: /\(cwd)]\n" + Redactor.redact(text).truncated(20000), isError: failed)
                      }),
            AgentTool(spec: ToolSpec(name: "python_run",
                                     description: "在手机本地运行 Python 3（Pyodide/WebAssembly，含 numpy/pandas 等科学包，按 import 自动加载；纯 Python 包可用 micropip 安装）。工作区的文本文件会同步到 /work（当前目录），运行后新建/修改的文本文件会写回工作区。返回输出、错误和最后一个表达式的值。首次使用需下载约 12MB 运行时（约 1 分钟）。",
                                     parameters: ToolKit.obj(["code": ToolKit.s("Python 代码"), "cwd": ToolKit.s("可选：工作区内的工作目录")], ["code"])),
                      risk: { _ in .safe },
                      run: { a in await PythonRunner.shared.run(ToolKit.str(a, "code"), cwd: Shell.join("", ToolKit.str(a, "cwd"))) }),
            AgentTool(spec: ToolSpec(name: "snapshot_save",
                                     description: "给整个工作区保存一个快照（类似 git commit，内容寻址去重，超过 5MB 的文件跳过）。大改动前先保存。",
                                     parameters: ToolKit.obj(["message": ToolKit.s("快照说明")], ["message"])),
                      risk: { _ in .safe },
                      run: { a in
                          let id = Snapshots.save(ToolKit.str(a, "message"))
                          WorkspaceEvents.shared.bump(changed: nil)
                          let n = Snapshots.get(id)?.files.count ?? 0
                          return ToolResult(output: "已保存快照 \(id)（分支 \(Snapshots.currentBranch)，\(n) 个文件）")
                      }),
            AgentTool(spec: ToolSpec(name: "snapshot_list",
                                     description: "列出工作区快照（最新在前），带 ID、分支、时间、文件数、说明。* 表示当前所在快照。",
                                     parameters: ToolKit.obj([:], [])),
                      risk: { _ in .safe },
                      run: { _ in
                          let all = Snapshots.list()
                          if all.isEmpty { return ToolResult(output: "还没有快照") }
                          let f = DateFormatter()
                          f.locale = Locale(identifier: "zh_CN")
                          f.dateFormat = "MM-dd HH:mm"
                          let head = Snapshots.currentHead
                          let lines = all.prefix(60).map { s -> String in
                              "\(s.id == head ? "*" : " ") \(s.id) [\(s.branch)] \(f.string(from: s.date)) \(s.files.count)个文件 \(s.message)"
                          }
                          return ToolResult(output: "当前分支：\(Snapshots.currentBranch)\n" + lines.joined(separator: "\n"))
                      }),
            AgentTool(spec: ToolSpec(name: "snapshot_restore",
                                     description: "把工作区回滚到某个快照。会先自动保存当前状态为“回滚前自动快照”；快照里没有的文件会移到回收站。",
                                     parameters: ToolKit.obj(["id": ToolKit.s("快照 ID（或唯一前缀）")], ["id"])),
                      risk: { _ in .dangerous },
                      run: { a in
                          let id = ToolKit.str(a, "id")
                          guard let s = Snapshots.get(id) else { return .err("找不到快照：\(id)") }
                          let ok = Snapshots.restore(s.id)
                          return ok ? ToolResult(output: "已回滚到 \(s.id)「\(s.message)」，回滚前状态已自动保存。")
                                    : ToolResult.err("回滚时有文件没能恢复")
                      }),
            AgentTool(spec: ToolSpec(name: "snapshot_diff",
                                     description: "对比当前工作区和某个快照：列出新增/删除/修改的文件；给 path 时显示该文件的逐行差异。",
                                     parameters: ToolKit.obj(["id": ToolKit.s("快照 ID"), "path": ToolKit.s("可选：只看这个文件的行差异")], ["id"])),
                      risk: { _ in .safe },
                      run: { a in
                          let id = ToolKit.str(a, "id")
                          guard Snapshots.get(id) != nil else { return .err("找不到快照：\(id)") }
                          let p = ToolKit.str(a, "path").trimmed
                          return ToolResult(output: Snapshots.diffText(id, file: p.isEmpty ? nil : p).truncated(20000))
                      }),
            AgentTool(spec: ToolSpec(name: "snapshot_fork",
                                     description: "从某个快照分出一个新分支（给分支起名），并把工作区切换到那个快照，之后保存的快照记在新分支上。",
                                     parameters: ToolKit.obj(["id": ToolKit.s("快照 ID"), "branch": ToolKit.s("新分支名")], ["id", "branch"])),
                      risk: { _ in .write },
                      run: { a in
                          let id = ToolKit.str(a, "id")
                          guard Snapshots.get(id) != nil else { return .err("找不到快照：\(id)") }
                          let br = ToolKit.str(a, "branch")
                          let ok = Snapshots.fork(id, branch: br)
                          return ok ? ToolResult(output: "已从 \(id) 分出分支 \(Snapshots.currentBranch)，工作区已切换。") : ToolResult.err("分叉时有文件没能恢复")
                      }),
            AgentTool(spec: ToolSpec(name: "miniapp_create",
                                     description: "把一个完整的单文件 HTML 应用保存为离线小程序（写到 apps/<名字>/index.html）并固定到工作台。HTML 必须自包含：不要引用 CDN/外部脚本，CSS 和 JS 内联，数据用 localStorage。同名小程序会被更新。",
                                     parameters: ToolKit.obj(["name": ToolKit.s("小程序名称（中文可）"),
                                                              "icon": ToolKit.s("SF Symbols 图标名，如 timer、checklist、gamecontroller.fill"),
                                                              "html": ToolKit.s("完整 HTML")], ["name", "html"])),
                      risk: { _ in .write },
                      run: { a in
                          let html = ToolKit.str(a, "html")
                          if html.trimmed.isEmpty { return .err("html 不能为空") }
                          guard let app = MiniApps.create(name: ToolKit.str(a, "name"), icon: ToolKit.str(a, "icon"), html: html) else {
                              return .err("保存小程序失败")
                          }
                          var note = ""
                          let lower = html.lowercased()
                          if lower.contains("src=\"http") || lower.contains("href=\"http") || lower.contains("src='http") {
                              note = "\n⚠️ HTML 里引用了外部网址，离线时这些资源会加载失败，建议内联。"
                          }
                          return ToolResult(output: "已创建小程序「\(app.name)」→ \(app.path)，已固定到工作台。可用 preview_open 打开 \(app.path) 自检。" + note)
                      }),
            AgentTool(spec: ToolSpec(name: "repo_import",
                                     description: "把 GitHub 公开仓库下载到工作区（解压到 <仓库名>/，跳过超过 20MB 的单个文件）。repo 可写 owner/repo 或完整 GitHub 链接；不填分支时先试 main 再试 master。",
                                     parameters: ToolKit.obj(["repo": ToolKit.s("owner/repo 或 https://github.com/owner/repo"), "branch": ToolKit.s("可选：分支名")], ["repo"])),
                      risk: { _ in .write },
                      run: { a in
                          let br = ToolKit.str(a, "branch").trimmed
                          return await PocketFS.importRepo(ToolKit.str(a, "repo"), branch: br.isEmpty ? nil : br)
                      }),
            AgentTool(spec: ToolSpec(name: "zip_create",
                                     description: "把工作区里的文件/目录打包成 zip。",
                                     parameters: ToolKit.obj(["output": ToolKit.s("输出 zip 的相对路径，如 dist/site.zip"),
                                                              "paths": ToolKit.s("要打包的相对路径，多个用逗号分隔")], ["output", "paths"])),
                      risk: { _ in .write },
                      run: { a in
                          var paths: [String] = []
                          if let arr = a["paths"] as? [String] { paths = arr }
                          else { paths = ToolKit.str(a, "paths").components(separatedBy: CharacterSet(charactersIn: ",，\n")).map { $0.trimmed }.filter { !$0.isEmpty } }
                          let r = PocketFS.zip(output: ToolKit.str(a, "output"), paths: paths)
                          return r.1 ? ToolResult(output: r.0) : ToolResult.err(r.0)
                      }),
            AgentTool(spec: ToolSpec(name: "unzip",
                                     description: "解压工作区里的 zip 文件（支持 store/deflate，不支持 ZIP64）。不填 dest 时解压到同名目录。",
                                     parameters: ToolKit.obj(["path": ToolKit.s("zip 文件相对路径"), "dest": ToolKit.s("可选：目标目录")], ["path"])),
                      risk: { _ in .write },
                      run: { a in
                          let d = ToolKit.str(a, "dest").trimmed
                          let r = PocketFS.unzip(file: ToolKit.str(a, "path"), dest: d.isEmpty ? nil : d)
                          return r.1 ? ToolResult(output: r.0) : ToolResult.err(r.0)
                      }),
        ]
    }
}
