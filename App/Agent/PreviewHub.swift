import Foundation
import WebKit

/// One shared WKWebView used both by the agent's `preview_open` tool (self-check) and the 口袋电脑 preview pane.
@MainActor
final class PreviewHub: NSObject, ObservableObject, WKScriptMessageHandler, WKNavigationDelegate {
    static let shared = PreviewHub()

    @Published var currentPath: String? = nil
    @Published var logs: [String] = []
    @Published var title: String = ""
    @Published var reloadToken = 0

    private(set) var webView: WKWebView!
    private var loadWaiters: [CheckedContinuation<Void, Never>] = []

    override init() {
        super.init()
        let cfg = WKWebViewConfiguration()
        let ucc = WKUserContentController()
        let js = """
        (function(){
          function send(level, args){
            try{ window.webkit.messageHandlers.tylog.postMessage(level + ': ' + Array.prototype.map.call(args, function(a){
              try{ return (typeof a === 'object') ? JSON.stringify(a) : String(a) }catch(e){ return String(a) } }).join(' ')) }catch(e){}
          }
          ['log','info','warn','error','debug'].forEach(function(l){
            var o = console[l]; console[l] = function(){ send(l, arguments); if(o) o.apply(console, arguments) }
          });
          window.addEventListener('error', function(e){ send('error', [ (e.message||'Error') + ' @' + (e.filename||'').split('/').pop() + ':' + (e.lineno||0) ]) });
          window.addEventListener('unhandledrejection', function(e){ send('error', ['Unhandled promise: ' + (e.reason && e.reason.message || e.reason)]) });
        })();
        """
        ucc.addUserScript(WKUserScript(source: js, injectionTime: .atDocumentStart, forMainFrameOnly: false))
        cfg.userContentController = ucc
        cfg.allowsInlineMediaPlayback = true
        webView = WKWebView(frame: CGRect(x: 0, y: 0, width: 390, height: 700), configuration: cfg)
        webView.navigationDelegate = self
        ucc.add(self, name: "tylog")
    }

    func userContentController(_ userContentController: WKUserContentController, didReceive message: WKScriptMessage) {
        logs.append("\(message.body)")
        if logs.count > 500 { logs.removeFirst(logs.count - 500) }
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        title = webView.title ?? ""
        resumeWaiters()
    }

    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        logs.append("error: 加载失败 \(error.localizedDescription)"); resumeWaiters()
    }

    func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
        logs.append("error: 加载失败 \(error.localizedDescription)"); resumeWaiters()
    }

    private func resumeWaiters() {
        let w = loadWaiters
        loadWaiters.removeAll()
        w.forEach { $0.resume() }
    }

    @discardableResult
    func open(_ rel: String) -> Bool {
        guard let u = Workspace.resolve(rel), FileManager.default.fileExists(atPath: u.path) else { return false }
        logs.removeAll()
        title = ""
        currentPath = Workspace.relative(u)
        webView.loadFileURL(u, allowingReadAccessTo: Workspace.root)
        reloadToken += 1
        return true
    }

    func reload() {
        if let p = currentPath { open(p) }
    }

    func openForAgent(_ rel: String, waitMs: Int) async -> ToolResult {
        guard open(rel) else { return .err("文件不存在：\(rel)") }
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
            loadWaiters.append(c)
            Task { @MainActor [weak self] in try? await Task.sleep(nanoseconds: 10_000_000_000); self?.resumeWaiters() }
        }
        try? await Task.sleep(nanoseconds: UInt64(max(200, min(waitMs, 8000))) * 1_000_000)
        let text = (try? await webView.evaluateJavaScript("document.body ? document.body.innerText.slice(0, 1500) : ''")) as? String ?? ""
        let errs = logs.filter { $0.hasPrefix("error") }
        var out = "已打开预览：\(currentPath ?? rel)\n标题：\(title.isEmpty ? "(无)" : title)\n"
        out += "页面可见文字（前1500字）：\n\(text.isEmpty ? "(空白页)" : text)\n"
        out += "console（\(logs.count) 条）：\n" + (logs.isEmpty ? "(无)" : logs.suffix(40).joined(separator: "\n"))
        if !errs.isEmpty { out += "\n⚠️ 发现 \(errs.count) 个 JS 报错，请修复后再次预览。" }
        return ToolResult(output: out, isError: !errs.isEmpty)
    }
}
