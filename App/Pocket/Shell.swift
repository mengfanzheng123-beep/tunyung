import Foundation

/// Tunyung's own mini shell. Runs entirely inside the app over the workspace (no real Linux binaries on iOS).
enum Shell {
    /// Output starting with this marker tells the terminal UI to clear the scrollback.
    static let clearMarker = "\u{1B}[TY_CLEAR]"

    @MainActor private static var previousCwd = ""

    // MARK: - Tokens

    struct Tok {
        var text: String
        var quoted: Bool
        var op: Bool
    }

    struct SimpleCmd {
        var args: [Tok] = []
        var redirect: String? = nil
        var append = false
    }

    struct Pipeline {
        var connector: String   // "", "&&", "||", ";"
        var cmds: [SimpleCmd]
    }

    struct R {
        var out: String
        var ok: Bool
        static func good(_ s: String) -> R { R(out: s, ok: true) }
        static func fail(_ s: String) -> R { R(out: s.hasSuffix("\n") ? s : s + "\n", ok: false) }
    }

    /// Tokenizes a command line. Returns nil when a quote is not closed.
    static func tokenize(_ line: String) -> [Tok]? {
        var toks: [Tok] = []
        var cur = ""
        var curQuoted = false
        var hasCur = false
        let chars = Array(line)
        var i = 0
        func flush() {
            if hasCur { toks.append(Tok(text: cur, quoted: curQuoted, op: false)) }
            cur = ""; curQuoted = false; hasCur = false
        }
        while i < chars.count {
            let c = chars[i]
            if c == "'" {
                hasCur = true; curQuoted = true
                i += 1
                var closed = false
                while i < chars.count {
                    if chars[i] == "'" { closed = true; break }
                    cur.append(chars[i]); i += 1
                }
                if !closed { return nil }
                i += 1
                continue
            }
            if c == "\"" {
                hasCur = true; curQuoted = true
                i += 1
                var closed = false
                while i < chars.count {
                    let d = chars[i]
                    if d == "\"" { closed = true; break }
                    if d == "\\", i + 1 < chars.count, chars[i + 1] == "\"" || chars[i + 1] == "\\" || chars[i + 1] == "$" {
                        cur.append(chars[i + 1]); i += 2; continue
                    }
                    cur.append(d); i += 1
                }
                if !closed { return nil }
                i += 1
                continue
            }
            if c == "\\" {
                if i + 1 < chars.count { cur.append(chars[i + 1]); hasCur = true; i += 2 } else { i += 1 }
                continue
            }
            if c == " " || c == "\t" || c == "\n" {
                flush(); i += 1; continue
            }
            if c == "|" {
                flush()
                if i + 1 < chars.count, chars[i + 1] == "|" { toks.append(Tok(text: "||", quoted: false, op: true)); i += 2 }
                else { toks.append(Tok(text: "|", quoted: false, op: true)); i += 1 }
                continue
            }
            if c == "&", i + 1 < chars.count, chars[i + 1] == "&" {
                flush(); toks.append(Tok(text: "&&", quoted: false, op: true)); i += 2; continue
            }
            if c == ";" {
                flush(); toks.append(Tok(text: ";", quoted: false, op: true)); i += 1; continue
            }
            if c == ">" {
                flush()
                if i + 1 < chars.count, chars[i + 1] == ">" { toks.append(Tok(text: ">>", quoted: false, op: true)); i += 2 }
                else { toks.append(Tok(text: ">", quoted: false, op: true)); i += 1 }
                continue
            }
            cur.append(c); hasCur = true; i += 1
        }
        flush()
        return toks
    }

    static func parse(_ toks: [Tok]) -> ([Pipeline], String?) {
        var pipes: [Pipeline] = []
        var connector = ""
        var cmds: [SimpleCmd] = []
        var cur = SimpleCmd()
        var i = 0
        func endCmd() -> Bool {
            if cur.args.isEmpty { return false }
            cmds.append(cur); cur = SimpleCmd(); return true
        }
        while i < toks.count {
            let t = toks[i]
            if t.op {
                switch t.text {
                case "|":
                    if !endCmd() { return ([], "语法错误：| 前面缺少命令") }
                case "&&", "||", ";":
                    let had = endCmd()
                    if !had && cmds.isEmpty && t.text != ";" { return ([], "语法错误：\(t.text) 前面缺少命令") }
                    if !cmds.isEmpty { pipes.append(Pipeline(connector: connector, cmds: cmds)) }
                    cmds = []
                    connector = t.text
                case ">", ">>":
                    guard i + 1 < toks.count, !toks[i + 1].op else { return ([], "语法错误：\(t.text) 后面缺少文件名") }
                    cur.redirect = toks[i + 1].text
                    cur.append = t.text == ">>"
                    i += 1
                default: break
                }
            } else {
                cur.args.append(t)
            }
            i += 1
        }
        _ = endCmd()
        if !cmds.isEmpty { pipes.append(Pipeline(connector: connector, cmds: cmds)) }
        return (pipes, nil)
    }

    // MARK: - Paths

    /// Joins a user path with the cwd. "/" and "~" mean the workspace root. ".." is clamped at the root.
    static func join(_ cwd: String, _ p: String) -> String {
        var path = p
        var comps: [String] = []
        if path == "~" { path = "/" } else if path.hasPrefix("~/") { path = String(path.dropFirst(1)) }
        if !path.hasPrefix("/") { comps = cwd.split(separator: "/").map(String.init) }
        for c in path.split(separator: "/") {
            let s = String(c)
            if s == "." || s.isEmpty { continue }
            if s == ".." { if !comps.isEmpty { comps.removeLast() }; continue }
            comps.append(s)
        }
        return comps.joined(separator: "/")
    }

    static func url(_ cwd: String, _ p: String) -> URL? { Workspace.resolve(join(cwd, p)) }

    static func display(_ rel: String) -> String { "/" + rel }

    // MARK: - Glob

    static func wildcardMatch(_ pattern: String, _ name: String) -> Bool {
        let p = Array(pattern), s = Array(name)
        var pi = 0, si = 0, star = -1, mark = 0
        while si < s.count {
            if pi < p.count && (p[pi] == "?" || p[pi] == s[si]) { pi += 1; si += 1 }
            else if pi < p.count && p[pi] == "*" { star = pi; mark = si; pi += 1 }
            else if star >= 0 { pi = star + 1; mark += 1; si = mark }
            else { return false }
        }
        while pi < p.count && p[pi] == "*" { pi += 1 }
        return pi == p.count
    }

    static func expandGlobs(_ args: [Tok], cwd: String) -> [String] {
        var out: [String] = []
        var prev = ""
        for (idx, t) in args.enumerated() {
            defer { prev = t.text }
            if idx == 0 || t.quoted || !(t.text.contains("*") || t.text.contains("?")) || prev == "-name" || prev == "-iname" {
                out.append(t.text); continue
            }
            let ns = t.text as NSString
            let dirPart = ns.deletingLastPathComponent
            let pat = ns.lastPathComponent
            guard let d = url(cwd, dirPart.isEmpty ? "." : dirPart) else { out.append(t.text); continue }
            let names = ((try? FileManager.default.contentsOfDirectory(atPath: d.path)) ?? [])
                .filter { !$0.hasPrefix(".") && wildcardMatch(pat, $0) }
                .sorted()
            if names.isEmpty { out.append(t.text) }
            else { out += names.map { dirPart.isEmpty ? $0 : dirPart + "/" + $0 } }
        }
        return out
    }

    // MARK: - Entry

    @MainActor
    static func run(_ command: String, cwd: inout String) async -> String {
        let line = command.trimmed
        if line.isEmpty { return "" }

        // Raw-code forms: js <code>, python <code> (rest of the line is code, no pipes).
        if let raw = rawCode(line) {
            let r = await runCode(lang: raw.0, code: raw.1, cwd: cwd)
            return r.out
        }

        guard let toks = tokenize(line) else { return "语法错误：引号没有闭合\n" }
        let (pipes, perr) = parse(toks)
        if let e = perr { return e + "\n" }
        var output = ""
        var lastOk = true
        for p in pipes {
            if p.connector == "&&" && !lastOk { continue }
            if p.connector == "||" && lastOk { continue }
            var input: String? = nil
            var stageOk = true
            for (idx, c) in p.cmds.enumerated() {
                let args = expandGlobs(c.args, cwd: cwd)
                var r = await exec(args, stdin: input, cwd: &cwd)
                if let target = c.redirect {
                    if r.out.hasPrefix(clearMarker) { r.out = "" }
                    if let u = url(cwd, target), u.standardizedFileURL.path != Workspace.root.standardizedFileURL.path, !Workspace.isDir(u) {
                        var text = r.out
                        if c.append, let old = PocketFS.readText(u) { text = old + text }
                        if PocketFS.writeText(text, to: u) {
                            WorkspaceEvents.shared.bump(changed: Workspace.relative(u))
                            r.out = ""
                        } else { r = .fail("写入失败：\(target)") }
                    } else { r = .fail("不能写入：\(target)") }
                }
                stageOk = r.ok
                if idx == p.cmds.count - 1 { output += r.out } else { input = r.out }
                if !r.ok && idx < p.cmds.count - 1 { output += r.out; break }
            }
            lastOk = stageOk
        }
        if output.count > 30000 { output = String(output.prefix(30000)) + "\n…（输出太长，已截断）\n" }
        return output
    }

    private static func rawCode(_ line: String) -> (String, String)? {
        let heads = ["js ", "python ", "python3 ", "py "]
        for h in heads where line.hasPrefix(h) {
            let rest = String(line.dropFirst(h.count)).trimmed
            let firstWord = rest.split(separator: " ").first.map(String.init) ?? ""
            let isFile = !firstWord.contains("(") && !firstWord.contains("=") &&
                (firstWord.hasSuffix(".js") || firstWord.hasSuffix(".py") || firstWord.hasSuffix(".mjs"))
            if isFile { return nil }
            if rest == "-c" || rest.isEmpty { return nil }
            var code = rest
            if h != "js ", code.hasPrefix("-c ") { code = String(code.dropFirst(3)).trimmed }
            if code.count >= 2, let f = code.first, let l = code.last, (f == "\"" && l == "\"") || (f == "'" && l == "'") {
                code = String(code.dropFirst().dropLast())
            }
            return (h == "js " ? "js" : "py", code)
        }
        return nil
    }

    @MainActor
    private static func runCode(lang: String, code: String, cwd: String) async -> R {
        if lang == "js" {
            let r = await JSRunner.eval(code)
            return R(out: r.output + "\n", ok: !r.isError)
        }
        let r = await PythonRunner.shared.run(code, cwd: cwd)
        return R(out: r.output + "\n", ok: !r.isError)
    }

    // MARK: - Helpers

    private static func flags(_ args: [String]) -> (Set<Character>, [String]) {
        var f = Set<Character>()
        var rest: [String] = []
        var noMore = false
        for a in args {
            if !noMore, a == "--" { noMore = true; continue }
            if !noMore, a.hasPrefix("-"), a.count > 1, !a.hasPrefix("--"), Int(a) == nil {
                for ch in a.dropFirst() { f.insert(ch) }
            } else { rest.append(a) }
        }
        return (f, rest)
    }

    private static func lines(_ s: String) -> [String] {
        var l = s.components(separatedBy: "\n")
        if l.last == "" { l.removeLast() }
        return l
    }

    private static func joinLines(_ l: [String]) -> String { l.isEmpty ? "" : l.joined(separator: "\n") + "\n" }

    /// Gets text from file args or stdin.
    private static func inputText(_ files: [String], stdin: String?, cwd: String, cmd: String) -> (String?, String?) {
        if files.isEmpty {
            if let s = stdin { return (s, nil) }
            return (nil, "\(cmd)：缺少文件名")
        }
        var all = ""
        for f in files {
            guard let u = url(cwd, f), PocketFS.exists(u) else { return (nil, "\(cmd)：\(f)：没有这个文件") }
            if Workspace.isDir(u) { return (nil, "\(cmd)：\(f)：是目录") }
            guard let t = PocketFS.readText(u) else { return (nil, "\(cmd)：\(f)：是二进制文件（\(PocketFS.human(PocketFS.size(u)))）") }
            all += t
            if !t.hasSuffix("\n") && files.count > 1 { all += "\n" }
        }
        return (all, nil)
    }

    private static func countArg(_ args: [String], default d: Int) -> (Int, [String]) {
        var n = d
        var rest: [String] = []
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-n", i + 1 < args.count, let v = Int(args[i + 1].replacingOccurrences(of: "+", with: "")) { n = v; i += 2; continue }
            if a.hasPrefix("-n"), let v = Int(a.dropFirst(2)) { n = v; i += 1; continue }
            if a.hasPrefix("-"), let v = Int(a.dropFirst()) { n = v; i += 1; continue }
            rest.append(a); i += 1
        }
        return (n, rest)
    }

    private static let dateFmt: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "zh_CN")
        f.dateFormat = "MM-dd HH:mm"
        return f
    }()

    static let helpText = """
    Tunyung 迷你终端（在 App 内实现，操作的是工作区，/ 就是工作区根目录）
    文件：ls [-l] [-a]  cd  pwd  cat  head/tail -n N  wc [-l]  touch  mkdir [-p]
          rm [-r]（移到回收站）  mv  cp [-r]  tree  find [目录] -name '*.js'  du  open 文件.html
    文本：echo [-n] [-e] 文字 > 文件 / >> 追加   grep [-n] [-i] [-r] [-v] [-c] [-l] 模式 [文件]
          replace 旧文字 新文字 文件   sort [-r]  uniq
    运行：js <代码>   node 文件.js   python <代码>   python 文件.py（Pyodide，首次需下载约 12MB）
    版本：snapshot save 说明 | list | restore ID | diff ID [文件] | fork ID 分支名
    网络：curl URL（只读，返回不可信外部内容）  curl -o 文件 URL（下载到工作区）
    压缩：zip out.zip 路径...   unzip 文件.zip [目标目录]
    其他：date  clear  help    组合：命令1 | grep x | head -n 5   命令1 && 命令2   命令1 ; 命令2
    说明：iOS 不允许运行真正的 Linux 程序，apt / gcc / git / npm / ssh 等不可用。
    """

    private static let unsupported: [String: String] = [
        "apt": "iOS 不支持：没有 apt 包管理器，也不能运行 Linux 程序。Python 包可在 python 里用 micropip 安装纯 Python 包。",
        "apt-get": "iOS 不支持：没有 apt 包管理器。",
        "yum": "iOS 不支持：没有 yum。", "brew": "iOS 不支持：没有 Homebrew。",
        "sudo": "iOS 不支持：App 沙盒里没有 root 权限。",
        "gcc": "iOS 不支持：手机上不能编译运行原生程序。可以用 js 或 python 运行代码。",
        "g++": "iOS 不支持：手机上不能编译运行原生程序。", "clang": "iOS 不支持：手机上不能编译运行原生程序。",
        "make": "iOS 不支持：没有 make。", "cmake": "iOS 不支持：没有 cmake。",
        "cargo": "iOS 不支持：没有 Rust 工具链。", "rustc": "iOS 不支持：没有 Rust 工具链。",
        "go": "iOS 不支持：没有 Go 工具链。", "java": "iOS 不支持：没有 Java。", "javac": "iOS 不支持：没有 Java。",
        "swift": "iOS 不支持：手机上不能运行 Swift 编译器。", "swiftc": "iOS 不支持：手机上不能运行 Swift 编译器。",
        "npm": "iOS 不支持：没有 Node.js / npm。可以用 js <代码> 或 node 文件.js（JavaScriptCore，无 Node API）。",
        "npx": "iOS 不支持：没有 npx。", "yarn": "iOS 不支持：没有 yarn。", "pnpm": "iOS 不支持：没有 pnpm。",
        "pip": "iOS 不支持 pip 命令。可以在 Python 里安装纯 Python 包：python \"import micropip; await micropip.install('包名')\"",
        "pip3": "iOS 不支持 pip 命令。可以在 Python 里用 micropip 安装纯 Python 包。",
        "git": "这里没有 git 程序。请用 snapshot 命令做版本管理（save / list / restore / diff / fork），用 repo_import 工具导入 GitHub 公开仓库。",
        "ssh": "本终端不支持 SSH。", "scp": "本终端不支持 scp。",
        "vim": "请到「编辑器」页编辑文件。", "vi": "请到「编辑器」页编辑文件。", "nano": "请到「编辑器」页编辑文件。", "emacs": "请到「编辑器」页编辑文件。",
        "top": "iOS 不支持：看不到系统进程。", "ps": "iOS 不支持：看不到系统进程。", "kill": "iOS 不支持：不能管理系统进程。",
        "chmod": "iOS 沙盒里没有可执行权限这一说，不需要 chmod。", "chown": "iOS 不支持 chown。", "ln": "本终端不支持链接文件。",
        "ping": "iOS 不支持 ping。可以用 curl URL 测试网站。", "ifconfig": "iOS 不支持查看网卡。",
        "docker": "iOS 不支持 Docker。", "systemctl": "iOS 不支持 systemctl。", "bash": "这里就是 Tunyung 自带的迷你终端，不能再启动 bash。",
        "sh": "这里就是 Tunyung 自带的迷你终端，不能再启动 sh。", "exit": "这是 App 内终端，不需要退出。",
    ]

    // MARK: - Commands

    @MainActor
    static func exec(_ argv: [String], stdin: String?, cwd: inout String) async -> R {
        guard let name = argv.first else { return .good("") }
        let args = Array(argv.dropFirst())
        let fm = FileManager.default

        switch name {
        case "help", "?":
            return .good(helpText + "\n")

        case "clear", "cls":
            return .good(clearMarker)

        case "pwd":
            return .good(display(cwd) + "\n")

        case "date":
            let f = DateFormatter()
            f.locale = Locale(identifier: "zh_CN")
            f.dateFormat = "yyyy-MM-dd HH:mm:ss EEEE zzz"
            return .good(f.string(from: Date()) + "\n")

        case "cd":
            var target = args.first ?? "~"
            if target == "-" { target = "/" + previousCwd }
            let rel = join(cwd, target)
            guard let u = Workspace.resolve(rel), Workspace.isDir(u) else { return .fail("cd：\(target)：没有这个目录") }
            previousCwd = cwd
            cwd = Workspace.relative(u)
            return .good("")

        case "ls", "ll", "dir":
            var (f, rest) = flags(args)
            if name == "ll" { f.insert("l") }
            let targets = rest.isEmpty ? ["."] : rest
            var out = ""
            for t in targets {
                guard let u = url(cwd, t), PocketFS.exists(u) else { out += "ls：\(t)：没有这个文件或目录\n"; continue }
                if targets.count > 1 && Workspace.isDir(u) { out += "\(t):\n" }
                var items: [URL] = []
                if Workspace.isDir(u) {
                    let names = ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).filter { f.contains("a") || !$0.hasPrefix(".") }.sorted()
                    items = names.map { u.appendingPathComponent($0) }
                } else { items = [u] }
                if f.contains("l") {
                    for it in items {
                        let dir = Workspace.isDir(it)
                        let sz = dir ? 0 : PocketFS.size(it)
                        let dt = PocketFS.modDate(it).map { dateFmt.string(from: $0) } ?? "--"
                        let szs = dir ? "-" : PocketFS.human(sz)
                        out += "\(dir ? "d" : "-")  \(szs.padding(toLength: 9, withPad: " ", startingAt: 0)) \(dt)  \(it.lastPathComponent)\(dir ? "/" : "")\n"
                    }
                } else {
                    let names = items.map { $0.lastPathComponent + (Workspace.isDir($0) ? "/" : "") }
                    if !names.isEmpty { out += names.joined(separator: "  ") + "\n" }
                }
            }
            return .good(out)

        case "cat":
            let (text, err) = inputText(args, stdin: stdin, cwd: cwd, cmd: "cat")
            if let e = err { return .fail(e) }
            var t = text ?? ""
            if !t.isEmpty && !t.hasSuffix("\n") { t += "\n" }
            return .good(t)

        case "head", "tail":
            let (n, files) = countArg(args, default: 10)
            let (text, err) = inputText(files, stdin: stdin, cwd: cwd, cmd: name)
            if let e = err { return .fail(e) }
            let l = lines(text ?? "")
            let k = max(0, n)
            return .good(joinLines(name == "head" ? Array(l.prefix(k)) : Array(l.suffix(k))))

        case "wc":
            let (f, files) = flags(args)
            let (text, err) = inputText(files, stdin: stdin, cwd: cwd, cmd: "wc")
            if let e = err { return .fail(e) }
            let t = text ?? ""
            let lc = t.components(separatedBy: "\n").count - (t.hasSuffix("\n") ? 1 : 0)
            let wcount = t.split(whereSeparator: { $0 == " " || $0 == "\n" || $0 == "\t" }).count
            let bc = t.utf8.count
            var parts: [String] = []
            if f.isEmpty || f.contains("l") { parts.append("\(max(0, lc))") }
            if f.isEmpty || f.contains("w") { parts.append("\(wcount)") }
            if f.isEmpty || f.contains("c") { parts.append("\(bc)") }
            if f.contains("m") { parts.append("\(t.count)") }
            return .good(parts.joined(separator: " ") + (files.count == 1 ? " \(files[0])" : "") + "\n")

        case "echo":
            var a = args
            var newline = true
            var escapes = false
            while let first = a.first, first == "-n" || first == "-e" || first == "-ne" || first == "-en" {
                if first.contains("n") { newline = false }
                if first.contains("e") { escapes = true }
                a.removeFirst()
            }
            var s = a.joined(separator: " ")
            if escapes { s = s.replacingOccurrences(of: "\\n", with: "\n").replacingOccurrences(of: "\\t", with: "\t") }
            return .good(s + (newline ? "\n" : ""))

        case "touch":
            if args.isEmpty { return .fail("touch：缺少文件名") }
            for a in args {
                guard let u = url(cwd, a), !Workspace.isDir(u) else { return .fail("touch：\(a)：路径无效") }
                if PocketFS.exists(u) {
                    try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: u.path)
                } else if !PocketFS.writeText("", to: u) { return .fail("touch：无法创建 \(a)") }
            }
            WorkspaceEvents.shared.bump(changed: nil)
            return .good("")

        case "mkdir":
            let (f, rest) = flags(args)
            if rest.isEmpty { return .fail("mkdir：缺少目录名") }
            for a in rest {
                guard let u = url(cwd, a) else { return .fail("mkdir：\(a)：路径无效") }
                if PocketFS.exists(u) { if f.contains("p") { continue } else { return .fail("mkdir：\(a)：已存在") } }
                if !f.contains("p") && !Workspace.isDir(u.deletingLastPathComponent()) { return .fail("mkdir：\(a)：上级目录不存在（可加 -p）") }
                do { try fm.createDirectory(at: u, withIntermediateDirectories: true) } catch { return .fail("mkdir：\(error.localizedDescription)") }
            }
            WorkspaceEvents.shared.bump(changed: nil)
            return .good("")

        case "rm", "rmdir", "del":
            let (f, rest) = flags(args)
            if rest.isEmpty { return .fail("rm：缺少文件名") }
            var out = ""
            var ok = true
            for a in rest {
                guard let u = url(cwd, a), PocketFS.exists(u) else {
                    if !f.contains("f") { out += "rm：\(a)：没有这个文件\n"; ok = false }
                    continue
                }
                if u.standardizedFileURL.path == Workspace.root.standardizedFileURL.path { out += "rm：不能删除整个工作区\n"; ok = false; continue }
                if Workspace.isDir(u) && !(f.contains("r") || f.contains("R") || name == "rmdir") { out += "rm：\(a)：是目录（用 rm -r）\n"; ok = false; continue }
                if PocketFS.moveToTrash(u) { out += "已移到回收站：\(Workspace.relative(u))\n" } else { out += "rm：\(a)：失败\n"; ok = false }
            }
            WorkspaceEvents.shared.bump(changed: nil)
            return R(out: out, ok: ok)

        case "mv", "cp":
            let (f, rest) = flags(args)
            guard rest.count >= 2 else { return .fail("\(name)：用法 \(name) 源 目标") }
            let srcs = Array(rest.dropLast())
            guard let dst = url(cwd, rest[rest.count - 1]) else { return .fail("\(name)：目标路径无效") }
            let dstIsDir = Workspace.isDir(dst)
            if srcs.count > 1 && !dstIsDir { return .fail("\(name)：多个源文件时目标必须是已存在的目录") }
            for s in srcs {
                guard let su = url(cwd, s), PocketFS.exists(su) else { return .fail("\(name)：\(s)：没有这个文件") }
                if su.standardizedFileURL.path == Workspace.root.standardizedFileURL.path { return .fail("\(name)：不能操作整个工作区") }
                if name == "cp" && Workspace.isDir(su) && !(f.contains("r") || f.contains("R")) { return .fail("cp：\(s)：是目录（用 cp -r）") }
                let target = dstIsDir ? dst.appendingPathComponent(su.lastPathComponent) : dst
                if target.standardizedFileURL.path == su.standardizedFileURL.path { continue }
                if target.standardizedFileURL.path.hasPrefix(su.standardizedFileURL.path + "/") { return .fail("\(name)：不能把目录放进它自己里面") }
                if PocketFS.exists(target) { PocketFS.moveToTrash(target) }
                do {
                    try fm.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    if name == "mv" { try fm.moveItem(at: su, to: target) } else { try fm.copyItem(at: su, to: target) }
                } catch { return .fail("\(name)：\(error.localizedDescription)") }
            }
            WorkspaceEvents.shared.bump(changed: Workspace.relative(dst))
            return .good("")

        case "tree":
            let t = args.first ?? "."
            guard let u = url(cwd, t), Workspace.isDir(u) else { return .fail("tree：\(t)：不是目录") }
            var out = display(Workspace.relative(u)) + "\n"
            var count = 0
            var dirs = 0, files = 0
            func walk(_ d: URL, _ prefix: String) {
                let names = ((try? fm.contentsOfDirectory(atPath: d.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                for (i, n) in names.enumerated() {
                    if count >= 600 { return }
                    count += 1
                    let last = i == names.count - 1
                    let c = d.appendingPathComponent(n)
                    let isD = Workspace.isDir(c)
                    if isD { dirs += 1 } else { files += 1 }
                    out += prefix + (last ? "└── " : "├── ") + n + (isD ? "/" : "") + "\n"
                    if isD { walk(c, prefix + (last ? "    " : "│   ")) }
                }
            }
            walk(u, "")
            if count >= 600 { out += "…（太多，只显示前 600 项）\n" }
            out += "\(dirs) 个目录，\(files) 个文件\n"
            return .good(out)

        case "find":
            var base = "."
            var pattern: String? = nil
            var ci = false
            var type: String? = nil
            var i = 0
            while i < args.count {
                let a = args[i]
                if (a == "-name" || a == "-iname"), i + 1 < args.count { pattern = args[i + 1]; ci = a == "-iname"; i += 2; continue }
                if a == "-type", i + 1 < args.count { type = args[i + 1]; i += 2; continue }
                if !a.hasPrefix("-") { base = a }
                i += 1
            }
            guard let u = url(cwd, base), Workspace.isDir(u) else { return .fail("find：\(base)：不是目录") }
            guard let e = fm.enumerator(at: u, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else { return .good("") }
            var hits: [String] = []
            for case let f as URL in e {
                let isD = Workspace.isDir(f)
                if type == "f" && isD { continue }
                if type == "d" && !isD { continue }
                if let p = pattern {
                    let n = ci ? f.lastPathComponent.lowercased() : f.lastPathComponent
                    if !wildcardMatch(ci ? p.lowercased() : p, n) { continue }
                }
                hits.append(Workspace.relative(f) + (isD ? "/" : ""))
                if hits.count >= 1000 { break }
            }
            return .good(joinLines(hits.sorted()))

        case "grep":
            let (f, rest) = flags(args)
            guard let pat = rest.first else { return .fail("grep：缺少要找的内容") }
            var files = Array(rest.dropFirst())
            let ci = f.contains("i")
            let regex = try? NSRegularExpression(pattern: pat, options: ci ? [.caseInsensitive] : [])
            func match(_ line: String) -> Bool {
                var m: Bool
                if let re = regex { m = re.firstMatch(in: line, options: [], range: NSRange(line.startIndex..., in: line)) != nil }
                else { m = ci ? line.lowercased().contains(pat.lowercased()) : line.contains(pat) }
                if f.contains("v") { m = !m }
                return m
            }
            if files.isEmpty && stdin != nil && !f.contains("r") {
                let l = lines(stdin ?? "")
                var hits: [String] = []
                for (n, line) in l.enumerated() where match(line) { hits.append(f.contains("n") ? "\(n + 1):\(line)" : line) }
                if f.contains("c") { return R(out: "\(hits.count)\n", ok: !hits.isEmpty) }
                return R(out: joinLines(hits), ok: !hits.isEmpty)
            }
            var targets: [URL] = []
            if files.isEmpty && f.contains("r") { files = ["."] }
            if files.isEmpty { return .fail("grep：缺少文件名（或用管道输入）") }
            for fl in files {
                guard let u = url(cwd, fl), PocketFS.exists(u) else { return .fail("grep：\(fl)：没有这个文件") }
                if Workspace.isDir(u) {
                    if f.contains("r") || f.contains("R") { targets += Workspace.allFiles(under: u, limit: 3000).filter { PocketFS.isProbablyText($0) } }
                    else { return .fail("grep：\(fl)：是目录（用 -r）") }
                } else { targets.append(u) }
            }
            let showName = targets.count > 1 || f.contains("r")
            var out: [String] = []
            var total = 0
            for u in targets {
                guard PocketFS.size(u) <= 5 * 1024 * 1024, let t = PocketFS.readText(u) else { continue }
                var c = 0
                for (n, line) in lines(t).enumerated() where match(line) {
                    c += 1; total += 1
                    if f.contains("l") || f.contains("c") { continue }
                    var s = ""
                    if showName { s += Workspace.relative(u) + ":" }
                    if f.contains("n") { s += "\(n + 1):" }
                    out.append(s + String(line.prefix(400)))
                    if out.count >= 1000 { break }
                }
                if f.contains("l") && c > 0 { out.append(Workspace.relative(u)) }
                if f.contains("c") { out.append((showName ? Workspace.relative(u) + ":" : "") + "\(c)") }
                if out.count >= 1000 { break }
            }
            return R(out: joinLines(out), ok: total > 0)

        case "replace":
            guard args.count >= 3 else { return .fail("replace：用法 replace 旧文字 新文字 文件") }
            let old = args[0], new = args[1]
            if old.isEmpty { return .fail("replace：旧文字不能为空") }
            var report = ""
            for fl in args.dropFirst(2) {
                guard let u = url(cwd, fl), let t = PocketFS.readText(u) else { return .fail("replace：\(fl)：不是文本文件") }
                let n = t.components(separatedBy: old).count - 1
                if n == 0 { report += "\(fl)：没有找到\n"; continue }
                if !PocketFS.writeText(t.replacingOccurrences(of: old, with: new), to: u) { return .fail("replace：写入失败") }
                report += "\(fl)：替换了 \(n) 处\n"
                WorkspaceEvents.shared.bump(changed: Workspace.relative(u))
            }
            return .good(report)

        case "du":
            let t = args.filter { !$0.hasPrefix("-") }.first ?? "."
            guard let u = url(cwd, t), PocketFS.exists(u) else { return .fail("du：\(t)：不存在") }
            var out = ""
            if Workspace.isDir(u) {
                let names = ((try? fm.contentsOfDirectory(atPath: u.path)) ?? []).filter { !$0.hasPrefix(".") }.sorted()
                for n in names.prefix(200) {
                    let c = u.appendingPathComponent(n)
                    out += PocketFS.human(PocketFS.treeSize(c)).padding(toLength: 10, withPad: " ", startingAt: 0) + " " + n + (Workspace.isDir(c) ? "/" : "") + "\n"
                }
            }
            out += PocketFS.human(PocketFS.treeSize(u)).padding(toLength: 10, withPad: " ", startingAt: 0) + " 合计 " + display(Workspace.relative(u)) + "\n"
            return .good(out)

        case "sort":
            let (f, files) = flags(args)
            let (text, err) = inputText(files, stdin: stdin, cwd: cwd, cmd: "sort")
            if let e = err { return .fail(e) }
            var l = lines(text ?? "")
            if f.contains("n") { l.sort { (Double($0.trimmed) ?? 0) < (Double($1.trimmed) ?? 0) } } else { l.sort() }
            if f.contains("r") { l.reverse() }
            if f.contains("u") { var seen = Set<String>(); l = l.filter { seen.insert($0).inserted } }
            return .good(joinLines(l))

        case "uniq":
            let (_, files) = flags(args)
            let (text, err) = inputText(files, stdin: stdin, cwd: cwd, cmd: "uniq")
            if let e = err { return .fail(e) }
            var out: [String] = []
            for l in lines(text ?? "") where out.last != l { out.append(l) }
            return .good(joinLines(out))

        case "js", "node":
            guard let fl = args.first else { return .fail("用法：js <代码> 或 node 文件.js") }
            guard let u = url(cwd, fl), let code = PocketFS.readText(u) else { return .fail("\(name)：\(fl)：没有这个文件") }
            return await runCode(lang: "js", code: code, cwd: cwd)

        case "python", "python3", "py":
            guard let fl = args.first else { return .fail("用法：python <代码> 或 python 文件.py") }
            guard let u = url(cwd, fl), let code = PocketFS.readText(u) else { return .fail("\(name)：\(fl)：没有这个文件") }
            let dir = Workspace.relative(u.deletingLastPathComponent())
            return await runCode(lang: "py", code: code, cwd: dir)

        case "snapshot", "snap":
            let sub = args.first ?? "list"
            let rest = Array(args.dropFirst())
            switch sub {
            case "save":
                let id = Snapshots.save(rest.joined(separator: " "))
                WorkspaceEvents.shared.bump(changed: nil)
                return .good("已保存快照 \(id)（分支 \(Snapshots.currentBranch)）\n")
            case "list", "ls", "log":
                let all = Snapshots.list()
                if all.isEmpty { return .good("还没有快照。用 snapshot save 说明 来保存。\n") }
                let f = DateFormatter(); f.dateFormat = "MM-dd HH:mm"
                let head = Snapshots.currentHead
                return .good(joinLines(all.prefix(100).map { "\($0.id == head ? "*" : " ") \($0.id)  [\($0.branch)]  \(f.string(from: $0.date))  \($0.files.count) 个文件  \($0.message)" }))
            case "restore", "checkout":
                guard let id = rest.first else { return .fail("用法：snapshot restore ID") }
                guard Snapshots.get(id) != nil else { return .fail("找不到快照：\(id)") }
                let ok = Snapshots.restore(id)
                return ok ? .good("已回滚到 \(id)（回滚前的状态已自动保存为快照）\n") : .fail("回滚未完全成功，部分文件没恢复")
            case "diff":
                guard let id = rest.first else { return .fail("用法：snapshot diff ID [文件]") }
                let file: String? = rest.count > 1 ? join(cwd, rest[1]) : nil
                return .good(Snapshots.diffText(id, file: file) + "\n")
            case "fork", "branch":
                guard rest.count >= 2 else { return .fail("用法：snapshot fork ID 分支名") }
                guard Snapshots.get(rest[0]) != nil else { return .fail("找不到快照：\(rest[0])") }
                let ok = Snapshots.fork(rest[0], branch: rest[1])
                return ok ? .good("已从 \(rest[0]) 分出分支 \(rest[1])，工作区已切换到该快照\n") : .fail("分叉时部分文件没恢复")
            default:
                return .fail("snapshot 子命令：save / list / restore / diff / fork")
            }

        case "curl", "wget":
            var out: String? = nil
            var urlStr: String? = nil
            var i = 0
            while i < args.count {
                let a = args[i]
                if a == "-o" || a == "-O" && name == "wget", i + 1 < args.count { out = args[i + 1]; i += 2; continue }
                if !a.hasPrefix("-") { urlStr = a }
                i += 1
            }
            guard let us = urlStr else { return .fail("用法：curl URL  或  curl -o 文件 URL") }
            if let o = out {
                guard let target = url(cwd, o), !Workspace.isDir(target), let remote = URL(string: us),
                      let sch = remote.scheme?.lowercased(), sch == "http" || sch == "https" else { return .fail("curl：地址或文件名无效") }
                var req = URLRequest(url: remote)
                req.timeoutInterval = 60
                do {
                    let (data, resp) = try await URLSession.shared.data(for: req)
                    let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if code >= 400 { return .fail("curl：HTTP \(code)") }
                    if data.count > 50 * 1024 * 1024 { return .fail("curl：文件超过 50MB，不保存") }
                    guard PocketFS.writeData(data, to: target) else { return .fail("curl：写入失败") }
                    WorkspaceEvents.shared.bump(changed: Workspace.relative(target))
                    return .good("已下载 \(PocketFS.human(data.count)) → \(Workspace.relative(target))（HTTP \(code)）\n")
                } catch { return .fail("curl：\(error.localizedDescription)") }
            }
            let r = await ToolKit.httpFetch(["url": us, "max_chars": 12000])
            return R(out: r.output + "\n", ok: !r.isError)

        case "zip":
            let (_, rest) = flags(args)
            guard rest.count >= 2 else { return .fail("用法：zip 输出.zip 路径...") }
            let paths = rest.dropFirst().map { join(cwd, $0) }
            let r = PocketFS.zip(output: join(cwd, rest[0]), paths: paths)
            return R(out: r.0 + "\n", ok: r.1)

        case "unzip":
            var rest = args.filter { $0 != "-o" && $0 != "-q" }
            var dest: String? = nil
            if let di = rest.firstIndex(of: "-d"), di + 1 < rest.count { dest = rest[di + 1]; rest.removeSubrange(di...(di + 1)) }
            guard let fl = rest.first else { return .fail("用法：unzip 文件.zip [目标目录]") }
            if dest == nil, rest.count > 1 { dest = rest[1] }
            let r = PocketFS.unzip(file: join(cwd, fl), dest: dest.map { join(cwd, $0) })
            return R(out: r.0 + "\n", ok: r.1)

        case "open", "preview":
            guard let fl = args.first, let u = url(cwd, fl) else { return .fail("用法：open 文件.html") }
            if PreviewHub.shared.open(Workspace.relative(u)) { return .good("已在「预览」页打开 \(Workspace.relative(u))\n") }
            return .fail("open：\(fl)：没有这个文件")

        default:
            if let msg = unsupported[name] { return .fail(msg) }
            return .fail("未知命令：\(name)。输入 help 查看可用命令：ls cd pwd cat head tail wc echo touch mkdir rm mv cp tree find grep replace du date clear js node python snapshot curl zip unzip open")
        }
    }
}
