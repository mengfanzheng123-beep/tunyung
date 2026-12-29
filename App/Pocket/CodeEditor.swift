import SwiftUI
import UIKit

/// Regex-based syntax highlighter for the pocket code editor.
enum PocketHighlighter {
    struct Rule {
        let regex: NSRegularExpression
        let color: UIColor
        let group: Int
    }

    private static func re(_ p: String, _ opts: NSRegularExpression.Options = []) -> NSRegularExpression? {
        try? NSRegularExpression(pattern: p, options: opts)
    }

    private static func kw(_ words: [String]) -> String {
        "\\b(" + words.joined(separator: "|") + ")\\b"
    }

    static let swiftKW = ["let", "var", "func", "if", "else", "guard", "return", "struct", "class", "enum", "case", "switch", "default",
                          "for", "in", "while", "repeat", "import", "self", "Self", "init", "true", "false", "nil", "try", "await", "async",
                          "throws", "throw", "static", "private", "fileprivate", "public", "internal", "extension", "protocol", "some", "any",
                          "where", "defer", "break", "continue", "do", "catch", "final", "override", "mutating", "inout", "typealias", "as", "is"]
    static let jsKW = ["const", "let", "var", "function", "return", "if", "else", "for", "while", "do", "switch", "case", "default", "break",
                       "continue", "new", "class", "extends", "import", "export", "from", "async", "await", "try", "catch", "finally",
                       "throw", "typeof", "instanceof", "this", "null", "undefined", "true", "false", "of", "in", "interface", "type",
                       "enum", "implements", "public", "private", "readonly", "static", "yield", "delete", "void"]
    static let pyKW = ["def", "class", "return", "if", "elif", "else", "for", "while", "in", "not", "and", "or", "is", "None", "True",
                       "False", "import", "from", "as", "try", "except", "finally", "with", "lambda", "yield", "pass", "break",
                       "continue", "raise", "global", "nonlocal", "async", "await", "self", "print", "del", "assert"]

    static func language(for path: String) -> String {
        let ext = (path as NSString).pathExtension.lowercased()
        switch ext {
        case "swift": return "swift"
        case "js", "mjs", "cjs", "jsx": return "js"
        case "ts", "tsx": return "js"
        case "html", "htm", "xml", "svg", "vue": return "html"
        case "css", "scss", "less": return "css"
        case "json": return "json"
        case "py": return "py"
        case "md", "markdown": return "md"
        default: return "plain"
        }
    }

    private static var cache: [String: [Rule]] = [:]

    static func rules(for lang: String) -> [Rule] {
        if let r = cache[lang] { return r }
        var out: [Rule] = []
        func add(_ p: String, _ c: UIColor, _ opts: NSRegularExpression.Options = [], group: Int = 0) {
            if let r = re(p, opts) { out.append(Rule(regex: r, color: c, group: group)) }
        }
        let num = "\\b\\d+(\\.\\d+)?\\b"
        let dq = "\"(?:[^\"\\\\\\n]|\\\\.)*\""
        let sq = "'(?:[^'\\\\\\n]|\\\\.)*'"
        let bt = "`(?:[^`\\\\]|\\\\.)*`"
        switch lang {
        case "swift":
            add(num, .systemBlue)
            add(kw(swiftKW), .systemPink)
            add("@\\w+", .systemOrange)
            add(dq, .systemRed)
            add("//.*$", .systemGreen, [.anchorsMatchLines])
            add("/\\*[\\s\\S]*?\\*/", .systemGreen)
        case "js":
            add(num, .systemBlue)
            add(kw(jsKW), .systemPink)
            add(dq, .systemRed); add(sq, .systemRed); add(bt, .systemRed)
            add("//.*$", .systemGreen, [.anchorsMatchLines])
            add("/\\*[\\s\\S]*?\\*/", .systemGreen)
        case "py":
            add(num, .systemBlue)
            add(kw(pyKW), .systemPink)
            add("@\\w+", .systemOrange)
            add(dq, .systemRed); add(sq, .systemRed)
            add("#.*$", .systemGreen, [.anchorsMatchLines])
            add("\"\"\"[\\s\\S]*?\"\"\"", .systemRed)
        case "html":
            add("</?[A-Za-z][\\w:-]*", .systemPink)
            add("/?>", .systemPink)
            add("\\s([A-Za-z_:][\\w:.-]*)(?==)", .systemOrange, group: 1)
            add(dq, .systemRed); add(sq, .systemRed)
            add("<!--[\\s\\S]*?-->", .systemGreen)
        case "css":
            add(num + "(px|em|rem|%|vh|vw|s|ms)?", .systemBlue)
            add("([\\w-]+)(?=\\s*:)", .systemTeal, group: 1)
            add("#[0-9a-fA-F]{3,8}\\b", .systemBlue)
            add("!important", .systemPink)
            add(dq, .systemRed); add(sq, .systemRed)
            add("/\\*[\\s\\S]*?\\*/", .systemGreen)
        case "json":
            add(num, .systemBlue)
            add("\\b(true|false|null)\\b", .systemPink)
            add(dq, .systemRed)
            add("(" + dq + ")(?=\\s*:)", .systemPurple, group: 1)
        case "md":
            add("^#{1,6} .*$", .systemPink, [.anchorsMatchLines])
            add("\\*\\*[^*\\n]+\\*\\*", .systemOrange)
            add("`[^`\\n]+`", .systemRed)
            add("\\[[^\\]\\n]+\\]\\([^)\\n]+\\)", .systemBlue)
            add("^\\s*([-*+]|\\d+\\.) ", .systemPurple, [.anchorsMatchLines])
            add("^```[\\s\\S]*?^```", .systemGreen, [.anchorsMatchLines])
        default:
            break
        }
        cache[lang] = out
        return out
    }

    static var font: UIFont { UIFont.monospacedSystemFont(ofSize: 13, weight: .regular) }

    static func apply(to storage: NSTextStorage, lang: String) {
        let full = NSRange(location: 0, length: storage.length)
        storage.beginEditing()
        storage.setAttributes([.font: font, .foregroundColor: UIColor.label], range: full)
        if storage.length <= 300_000 {
            let text = storage.string
            for r in rules(for: lang) {
                r.regex.enumerateMatches(in: text, options: [], range: full) { m, _, _ in
                    guard let m = m else { return }
                    let rg = r.group < m.numberOfRanges ? m.range(at: r.group) : m.range
                    if rg.location != NSNotFound && rg.length > 0 {
                        storage.addAttribute(.foregroundColor, value: r.color, range: rg)
                    }
                }
            }
        }
        storage.endEditing()
    }
}

/// Holds a weak reference to the live UITextView so toolbar buttons can undo/redo/dismiss.
final class PocketEditorBox {
    weak var textView: UITextView?
}

/// Monospaced code editor. Never becomes first responder on its own.
struct PocketCodeEditor: UIViewRepresentable {
    @Binding var text: String
    var language: String
    var box: PocketEditorBox

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextView {
        let tv = UITextView()
        tv.delegate = context.coordinator
        tv.autocorrectionType = .no
        tv.autocapitalizationType = .none
        tv.spellCheckingType = .no
        tv.smartQuotesType = .no
        tv.smartDashesType = .no
        tv.smartInsertDeleteType = .no
        tv.keyboardDismissMode = .interactive
        tv.alwaysBounceVertical = true
        tv.backgroundColor = .secondarySystemBackground
        tv.textContainerInset = UIEdgeInsets(top: 10, left: 6, bottom: 40, right: 6)
        tv.font = PocketHighlighter.font
        tv.text = text
        context.coordinator.lastLanguage = language
        PocketHighlighter.apply(to: tv.textStorage, lang: language)
        box.textView = tv
        return tv
    }

    func updateUIView(_ tv: UITextView, context: Context) {
        context.coordinator.parent = self
        box.textView = tv
        if tv.text != text {
            tv.text = text
            PocketHighlighter.apply(to: tv.textStorage, lang: language)
            context.coordinator.lastLanguage = language
        } else if context.coordinator.lastLanguage != language {
            context.coordinator.lastLanguage = language
            PocketHighlighter.apply(to: tv.textStorage, lang: language)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UITextViewDelegate {
        var parent: PocketCodeEditor
        var lastLanguage = ""
        private var generation = 0

        init(_ p: PocketCodeEditor) { parent = p }

        func textViewDidChange(_ textView: UITextView) {
            parent.text = textView.text ?? ""
            generation += 1
            let my = generation
            let lang = parent.language
            Task { @MainActor [weak self, weak textView] in
                try? await Task.sleep(nanoseconds: 250_000_000)
                guard let self = self, self.generation == my, let tv = textView, tv.markedTextRange == nil else { return }
                let sel = tv.selectedRange
                PocketHighlighter.apply(to: tv.textStorage, lang: lang)
                tv.selectedRange = sel
                tv.typingAttributes = [.font: PocketHighlighter.font, .foregroundColor: UIColor.label]
            }
        }
    }
}
