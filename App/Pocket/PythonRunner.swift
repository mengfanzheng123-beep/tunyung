import Foundation
import WebKit
import UIKit

/// Runs Python on-device with Pyodide (WebAssembly) inside a hidden WKWebView.
/// The runtime (~12MB) is downloaded from jsDelivr mirrors on first use and cached by WebKit.
@MainActor
final class PythonRunner: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = PythonRunner()

    @Published var status: String = "未启动（首次使用需下载约 12MB Python 运行时）"
    @Published var isReady = false
    @Published var isRunning = false

    private var webView: WKWebView?
    private var pageLoaded = false
    private var pageWaiters: [CheckedContinuation<Void, Never>] = []

    static let mirrors = [
        "https://cdn.jsdelivr.net/pyodide/v0.27.7/full/",
        "https://fastly.jsdelivr.net/pyodide/v0.27.7/full/",
        "https://testingcf.jsdelivr.net/pyodide/v0.27.7/full/",
        "https://gcore.jsdelivr.net/pyodide/v0.27.7/full/",
    ]

    override init() {
        super.init()
    }

    private static var pageHTML: String {
        let mirrorsJS = "[" + mirrors.map { "'" + $0 + "'" }.joined(separator: ",") + "]"
        return """
        <!doctype html><html><head><meta charset="utf-8"><title>py</title></head><body>
        <script>
        var MIRRORS = \(mirrorsJS);
        var py = null, loading = null;
        function post(o){ try{ window.webkit.messageHandlers.typy.postMessage(o) }catch(e){} }
        function withTimeout(p, ms, what){
          return new Promise(function(res, rej){
            var t = setTimeout(function(){ rej(new Error(what + ' 超时')) }, ms);
            p.then(function(v){ clearTimeout(t); res(v) }, function(e){ clearTimeout(t); rej(e) });
          });
        }
        function loadScript(src){
          return new Promise(function(res, rej){
            var s = document.createElement('script'); s.src = src;
            s.onload = function(){ res() };
            s.onerror = function(){ s.remove(); rej(new Error('脚本加载失败')) };
            document.head.appendChild(s);
          });
        }
        async function ensurePy(){
          if (py) return py;
          if (loading) return loading;
          loading = (async function(){
            var lastErr = null;
            for (var i = 0; i < MIRRORS.length; i++){
              var m = MIRRORS[i];
              var host = m.split('/')[2];
              try{
                post({type:'status', text:'正在从 ' + host + ' 下载 Python 运行时（首次约 12MB）…'});
                if (typeof loadPyodide === 'undefined') { await withTimeout(loadScript(m + 'pyodide.js'), 40000, '下载 pyodide.js'); }
                post({type:'status', text:'正在启动 Python（' + host + '）…'});
                py = await withTimeout(loadPyodide({indexURL: m}), 120000, '启动 Pyodide');
                post({type:'status', text:'Python 已就绪（Pyodide 0.27.7，镜像 ' + host + '）', ready:true});
                return py;
              }catch(e){
                lastErr = e;
                post({type:'status', text:'镜像 ' + host + ' 失败：' + (e && e.message || e) + '，换下一个…'});
              }
            }
            loading = null;
            throw (lastErr || new Error('所有镜像都失败'));
          })();
          return loading;
        }
        function mkdirp(FS, p){
          var parts = p.split('/').filter(function(x){ return x.length > 0 });
          var cur = '';
          for (var i = 0; i < parts.length; i++){
            cur += '/' + parts[i];
            try{ FS.mkdir(cur) }catch(e){}
          }
        }
        function rmrf(FS, p){
          var st; try{ st = FS.stat(p) }catch(e){ return }
          if (FS.isDir(st.mode)){
            var names = FS.readdir(p);
            for (var i = 0; i < names.length; i++){ var n = names[i]; if (n === '.' || n === '..') continue; rmrf(FS, p + '/' + n) }
            try{ FS.rmdir(p) }catch(e){}
          } else { try{ FS.unlink(p) }catch(e){} }
        }
        function walk(FS, p, cb){
          var names; try{ names = FS.readdir(p) }catch(e){ return }
          for (var i = 0; i < names.length; i++){
            var n = names[i]; if (n === '.' || n === '..' || n === '__pycache__') continue;
            var full = p + '/' + n; var st; try{ st = FS.stat(full) }catch(e){ continue }
            if (FS.isDir(st.mode)) walk(FS, full, cb); else cb(full, st);
          }
        }
        async function tyRun(code, filesJSON, cwd){
          var p = await ensurePy();
          var FS = p.FS;
          var files = JSON.parse(filesJSON);
          rmrf(FS, '/work'); mkdirp(FS, '/work');
          var before = {};
          for (var i = 0; i < files.length; i++){
            var f = files[i]; var full = '/work/' + f.p;
            mkdirp(FS, full.substring(0, full.lastIndexOf('/')));
            try{ FS.writeFile(full, f.t); before[f.p] = f.t }catch(e){}
          }
          var out = [], err = [];
          p.setStdout({batched: function(s){ out.push(s) }});
          p.setStderr({batched: function(s){ err.push(s) }});
          var ok = true, result = null;
          var dir = '/work' + (cwd ? '/' + cwd : '');
          mkdirp(FS, dir);
          try{
            p.globals.set('__ty_cwd', dir);
            p.runPython('import os\\nos.chdir(__ty_cwd)');
            try{ await p.loadPackagesFromImports(code) }catch(e){ err.push('自动加载依赖失败：' + (e && e.message || e)) }
            var r = await p.runPythonAsync(code);
            if (r !== undefined && r !== null){
              try{ result = String(r) }catch(e){ result = '(无法显示的返回值)' }
              if (r && typeof r.destroy === 'function'){ try{ r.destroy() }catch(e){} }
            }
          }catch(e){ ok = false; err.push(String(e && e.message || e)) }
          var changed = [], skipped = [];
          var dec = new TextDecoder('utf-8', {fatal: true});
          walk(FS, '/work', function(full, st){
            var rel = full.substring(6);
            if (st.size > 2000000){ if (!(rel in before)) skipped.push(rel); return }
            try{
              var bytes = FS.readFile(full);
              var t = dec.decode(bytes);
              if (before[rel] !== t) changed.push({p: rel, t: t});
            }catch(e){ if (!(rel in before)) skipped.push(rel) }
          });
          return JSON.stringify({ok: ok, out: out.join('\\n'), err: err.join('\\n'), result: result, files: changed, skipped: skipped});
        }
        post({type:'page', text:'loaded'});
        </script></body></html>
        """
    }

    private func makeWebView() -> WKWebView {
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        ucc.add(self, name: "typy")
        cfg.userContentController = ucc
        let wv = WKWebView(frame: CGRect(x: 0, y: 0, width: 2, height: 2), configuration: cfg)
        wv.navigationDelegate = self
        wv.alpha = 0.01
        wv.isUserInteractionEnabled = false
        wv.isAccessibilityElement = false
        return wv
    }

    private func attachToWindow(_ wv: WKWebView) {
        guard wv.superview == nil else { return }
        let windows = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap { $0.windows }
        if let w = windows.first(where: { $0.isKeyWindow }) ?? windows.first {
            wv.frame = CGRect(x: 0, y: 0, width: 2, height: 2)
            w.addSubview(wv)
            w.sendSubviewToBack(wv)
        }
    }

    private func ensurePage() async -> WKWebView {
        if let wv = webView, pageLoaded { attachToWindow(wv); return wv }
        let wv: WKWebView
        if let existing = webView { wv = existing } else {
            wv = makeWebView()
            webView = wv
            pageLoaded = false
            attachToWindow(wv)
            wv.loadHTMLString(PythonRunner.pageHTML, baseURL: URL(string: "https://tunyung-python.local/"))
        }
        if !pageLoaded {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                pageWaiters.append(c)
                Task { @MainActor [weak self] in
                    try? await Task.sleep(nanoseconds: 15_000_000_000)
                    self?.resumePageWaiters()
                }
            }
        }
        return wv
    }

    private func resumePageWaiters() {
        let w = pageWaiters
        pageWaiters.removeAll()
        w.forEach { $0.resume() }
    }

    /// Throws away the web view (e.g. after an infinite loop); the next run reloads the runtime from WebKit's cache.
    func reset() {
        webView?.stopLoading()
        webView?.removeFromSuperview()
        webView?.configuration.userContentController.removeScriptMessageHandler(forName: "typy")
        webView = nil
        pageLoaded = false
        isReady = false
        isRunning = false
        resumePageWaiters()
        status = "已重置（下次运行会重新启动 Python）"
    }

    // MARK: WK delegates

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let d = message.body as? [String: Any] else { return }
        let type = d["type"] as? String ?? ""
        let text = d["text"] as? String ?? ""
        if type == "status" {
            status = text
            if (d["ready"] as? Bool) == true { isReady = true }
        } else if type == "page" {
            pageLoaded = true
            resumePageWaiters()
        }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        pageLoaded = true
        resumePageWaiters()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        status = "Python 页面加载失败：\(error.localizedDescription)"
        resumePageWaiters()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        status = "Python 页面加载失败：\(error.localizedDescription)"
        resumePageWaiters()
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
        // iOS killed the web process (memory). Start fresh next time.
        self.webView?.removeFromSuperview()
        self.webView = nil
        pageLoaded = false
        isReady = false
        status = "Python 进程被系统回收（内存不足），下次运行会重新启动"
        resumePageWaiters()
    }

    // MARK: workspace sync

    private func collectFiles() -> (json: String, count: Int) {
        var arr: [[String: String]] = []
        var total = 0
        let limit = 2 * 1024 * 1024
        for f in Workspace.allFiles(under: Workspace.root, limit: 4000) {
            guard PocketFS.isProbablyText(f) else { continue }
            let sz = PocketFS.size(f)
            if sz > 512 * 1024 || total + sz > limit { continue }
            guard let t = PocketFS.readText(f) else { continue }
            arr.append(["p": Workspace.relative(f), "t": t])
            total += sz
        }
        return (JSON.string(arr), arr.count)
    }

    // MARK: run

    func run(_ code: String) async -> ToolResult {
        await run(code, cwd: "")
    }

    func run(_ code: String, cwd: String, timeout: TimeInterval = 60) async -> ToolResult {
        if code.trimmed.isEmpty { return .err("代码为空") }
        var waited = 0
        while isRunning && waited < 600 {
            try? await Task.sleep(nanoseconds: 200_000_000)
            waited += 1
        }
        if isRunning { return .err("上一段 Python 还在运行") }
        isRunning = true
        defer { isRunning = false }

        let firstLoad = !isReady
        if firstLoad { status = "正在准备 Python（首次使用需下载约 12MB Python 运行时，可能要 1 分钟）…" }
        let wv = await ensurePage()
        guard pageLoaded else {
            reset()
            return .err("Python 页面没有加载起来，请稍后再试")
        }
        let files = collectFiles()
        let limit: TimeInterval = firstLoad ? max(timeout, 240) : timeout
        let js = "return await tyRun(code, files, cwd);"
        let args: [String: Any] = ["code": code, "files": files.json, "cwd": cwd]

        let done = Ref(false)
        let raw: Result<Any, Error>? = await withCheckedContinuation { (c: CheckedContinuation<Result<Any, Error>?, Never>) in
            wv.callAsyncJavaScript(js, arguments: args, in: nil, in: .page, completionHandler: { (res: Result<Any, Error>) in
                if done.v { return }
                done.v = true
                c.resume(returning: res)
            })
            DispatchQueue.main.asyncAfter(deadline: .now() + limit) {
                if done.v { return }
                done.v = true
                c.resume(returning: nil)
            }
        }

        guard let result = raw else {
            reset()
            return .err("Python 运行超过 \(Int(limit)) 秒，已强制停止（可能是死循环，或网络太慢没下载完运行时）。")
        }
        switch result {
        case .failure(let e):
            let msg = (e as NSError).userInfo["WKJavaScriptExceptionMessage"] as? String ?? e.localizedDescription
            if !isReady { status = "Python 启动失败：\(msg)" }
            return .err("Python 运行失败：\(msg)")
        case .success(let any):
            guard let s = any as? String else { return .err("Python 没有返回结果") }
            let d = JSON.dict(s)
            isReady = true
            var out = ""
            let stdout = d["out"] as? String ?? ""
            let stderr = d["err"] as? String ?? ""
            if !stdout.isEmpty { out += "输出：\n" + stdout.truncated(12000) + "\n" }
            if !stderr.isEmpty { out += "错误输出：\n" + stderr.truncated(6000) + "\n" }
            if let r = d["result"] as? String { out += "返回值：" + r.truncated(4000) + "\n" }
            var written: [String] = []
            if let changed = d["files"] as? [[String: Any]] {
                for f in changed {
                    guard let p = f["p"] as? String, let t = f["t"] as? String, let u = Workspace.resolve(p) else { continue }
                    if PocketFS.writeText(t, to: u) { written.append(p) }
                }
            }
            if !written.isEmpty {
                out += "已写回工作区：" + written.prefix(30).joined(separator: "，") + (written.count > 30 ? " 等 \(written.count) 个" : "") + "\n"
                WorkspaceEvents.shared.bump(changed: written.first)
            }
            if let sk = d["skipped"] as? [String], !sk.isEmpty {
                out += "（二进制或超大文件没有写回：" + sk.prefix(10).joined(separator: "，") + "）\n"
            }
            if out.isEmpty { out = "（运行完成，没有输出）" }
            let ok = (d["ok"] as? Bool) ?? true
            return ToolResult(output: out.trimmed, isError: !ok)
        }
    }
}
