import Foundation
import UIKit
import PDFKit
import Vision

/// Pure text extraction helpers. Not main-actor bound — call from a detached task for heavy work.
enum KBExtract {

    // MARK: OCR

    static func ocr(image: UIImage) -> String {
        guard let cg = normalized(image)?.cgImage else { return "" }
        return ocr(cgImage: cg)
    }

    static func ocr(cgImage: CGImage) -> String {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = ["zh-Hans", "en-US"]
        req.usesLanguageCorrection = true
        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
        do { try handler.perform([req]) } catch { return "" }
        let obs = req.results ?? []
        var lines: [String] = []
        for o in obs {
            if let c = o.topCandidates(1).first { lines.append(c.string) }
        }
        return lines.joined(separator: "\n")
    }

    /// Redraw with .up orientation and a capped size so Vision sees the right pixels.
    static func normalized(_ img: UIImage, maxSide: CGFloat = 3000) -> UIImage? {
        let w = img.size.width, h = img.size.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(1, maxSide / max(w, h))
        let size = CGSize(width: floor(w * scale), height: floor(h * scale))
        let fmt = UIGraphicsImageRendererFormat()
        fmt.scale = 1
        let r = UIGraphicsImageRenderer(size: size, format: fmt)
        return r.image { _ in img.draw(in: CGRect(origin: .zero, size: size)) }
    }

    // MARK: PDF

    static func pdfText(_ data: Data, progress: ((Int, Int) -> Void)? = nil) -> String {
        guard let doc = PDFDocument(data: data) else { return "" }
        var parts: [String] = []
        let n = doc.pageCount
        for i in 0..<n {
            progress?(i + 1, n)
            guard let page = doc.page(at: i) else { continue }
            var t = (page.string ?? "").trimmed
            if t.count < 5 {
                let b = page.bounds(for: .mediaBox)
                let k: CGFloat = 2.0
                let thumb = page.thumbnail(of: CGSize(width: b.width * k, height: b.height * k), for: .mediaBox)
                let o = ocr(image: thumb).trimmed
                if !o.isEmpty { t = o }
            }
            if !t.isEmpty { parts.append(t) }
        }
        return parts.joined(separator: "\n\n")
    }

    // MARK: plain text

    static func decodeText(_ data: Data) -> String {
        if let s = String(data: data, encoding: .utf8) { return s }
        let gbRaw = CFStringConvertEncodingToNSStringEncoding(CFStringEncoding(CFStringEncodings.GB_18030_2000.rawValue))
        if let s = String(data: data, encoding: String.Encoding(rawValue: gbRaw)) { return s }
        if let s = String(data: data, encoding: .utf16) { return s }
        return String(decoding: data, as: UTF8.self)
    }

    static func decodeEntities(_ s: String) -> String {
        var t = s
        let map: [(String, String)] = [("&nbsp;", " "), ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""), ("&apos;", "'"), ("&#39;", "'"), ("&amp;", "&")]
        for (k, v) in map { t = t.replacingOccurrences(of: k, with: v) }
        return t
    }

    static func stripXML(_ s: String) -> String {
        decodeEntities(s.replacingOccurrences(of: "<[^>]+>", with: "", options: .regularExpression))
    }

    // MARK: docx

    static func docxText(_ data: Data) -> String? {
        guard let entries = Zip.read(data),
              let e = entries.first(where: { $0.path == "word/document.xml" }) else { return nil }
        var x = String(decoding: e.data, as: UTF8.self)
        x = x.replacingOccurrences(of: "</w:p>", with: "\n")
        x = x.replacingOccurrences(of: "<w:tab/>", with: "\t")
        x = x.replacingOccurrences(of: "<w:br/>", with: "\n")
        x = x.replacingOccurrences(of: "<w:br [^>]*/>", with: "\n", options: .regularExpression)
        let t = stripXML(x)
        return t.replacingOccurrences(of: "\n{3,}", with: "\n\n", options: .regularExpression).trimmed
    }

    // MARK: xlsx

    static func xlsxText(_ data: Data) -> String? {
        guard let entries = Zip.read(data) else { return nil }
        var shared: [String] = []
        if let ss = entries.first(where: { $0.path == "xl/sharedStrings.xml" }) {
            let x = String(decoding: ss.data, as: UTF8.self)
            for m in matches("<si>([\\s\\S]*?)</si>", in: x) {
                let inner = m.count > 1 ? m[1] : ""
                let ts = matches("<t[^>]*>([\\s\\S]*?)</t>", in: inner).map { $0.count > 1 ? $0[1] : "" }
                shared.append(decodeEntities(ts.joined()))
            }
        }
        let sheets = entries.filter { $0.path.hasPrefix("xl/worksheets/sheet") && $0.path.hasSuffix(".xml") }
            .sorted { sheetNumber($0.path) < sheetNumber($1.path) }
        guard !sheets.isEmpty else { return nil }
        var out: [String] = []
        for sh in sheets {
            let x = String(decoding: sh.data, as: UTF8.self)
            var rows: [String] = []
            for rm in matches("<row[^>]*>([\\s\\S]*?)</row>", in: x) {
                let rowXML = rm.count > 1 ? rm[1] : ""
                var cells: [Int: String] = [:]
                var nextCol = 0
                for cm in matches("<c\\b([^>]*?)(?:/>|>([\\s\\S]*?)</c>)", in: rowXML) {
                    let attrs = cm.count > 1 ? cm[1] : ""
                    let body = cm.count > 2 ? cm[2] : ""
                    var col = nextCol
                    if let ref = matches("r=\"([A-Z]+)[0-9]+\"", in: attrs).first, ref.count > 1 {
                        col = columnIndex(ref[1])
                    }
                    nextCol = col + 1
                    let ctype = matches("\\st=\"([a-zA-Z]+)\"", in: attrs).first.map { $0.count > 1 ? $0[1] : "" } ?? ""
                    var value = ""
                    if ctype == "inlineStr" {
                        value = matches("<t[^>]*>([\\s\\S]*?)</t>", in: body).map { $0.count > 1 ? $0[1] : "" }.joined()
                        value = decodeEntities(value)
                    } else if let v = matches("<v>([\\s\\S]*?)</v>", in: body).first, v.count > 1 {
                        if ctype == "s", let idx = Int(v[1].trimmed), idx >= 0, idx < shared.count {
                            value = shared[idx]
                        } else {
                            value = decodeEntities(v[1])
                        }
                    }
                    value = value.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
                    if !value.isEmpty { cells[col] = value }
                }
                guard let maxCol = cells.keys.max() else { continue }
                var line: [String] = []
                for c in 0...min(maxCol, 200) { line.append(cells[c] ?? "") }
                rows.append(line.joined(separator: "\t"))
            }
            if !rows.isEmpty {
                let name = (sh.path as NSString).lastPathComponent.replacingOccurrences(of: ".xml", with: "")
                out.append("## " + name + "\n" + rows.joined(separator: "\n"))
            }
        }
        return out.joined(separator: "\n\n")
    }

    private static func sheetNumber(_ path: String) -> Int {
        let digits = path.filter { $0.isNumber }
        return Int(digits) ?? 0
    }

    private static func columnIndex(_ letters: String) -> Int {
        var n = 0
        for ch in letters.unicodeScalars {
            let v = Int(ch.value) - 64
            if v < 1 || v > 26 { continue }
            n = n * 26 + v
        }
        return max(0, n - 1)
    }

    /// All matches of a regex; each element = [whole match, group1, group2, …] (missing groups = "").
    static func matches(_ pattern: String, in s: String) -> [[String]] {
        guard let re = try? NSRegularExpression(pattern: pattern, options: []) else { return [] }
        let ns = s as NSString
        let res = re.matches(in: s, options: [], range: NSRange(location: 0, length: ns.length))
        return res.map { m in
            var g: [String] = []
            for i in 0..<m.numberOfRanges {
                let r = m.range(at: i)
                g.append(r.location == NSNotFound ? "" : ns.substring(with: r))
            }
            return g
        }
    }

    // MARK: dispatcher

    /// Extract text from a file's data by extension. Returns (text, error).
    static func extract(data: Data, fileName: String, progress: ((Int, Int) -> Void)? = nil) -> (String, String?) {
        let ext = (fileName as NSString).pathExtension.lowercased()
        switch ext {
        case "pdf":
            let t = pdfText(data, progress: progress)
            return t.trimmed.isEmpty ? ("", "PDF 里没有读到文字（OCR 也没识别出内容）") : (t, nil)
        case "txt", "md", "markdown", "csv", "tsv", "json", "log", "xml", "yaml", "yml", "swift", "py", "js", "ts":
            return (decodeText(data), nil)
        case "html", "htm":
            return (ToolKit.htmlToText(decodeText(data)), nil)
        case "docx":
            if let t = docxText(data), !t.isEmpty { return (t, nil) }
            return ("", "无法解析这个 docx（可能已损坏或加密）")
        case "xlsx":
            if let t = xlsxText(data), !t.isEmpty { return (t, nil) }
            return ("", "无法解析这个 xlsx（可能已损坏、加密或是空表）")
        case "png", "jpg", "jpeg", "heic", "heif", "gif", "bmp", "tiff", "tif", "webp":
            guard let img = UIImage(data: data) else { return ("", "无法读取这张图片") }
            let t = ocr(image: img)
            return t.trimmed.isEmpty ? ("", "图片里没有识别出文字") : (t, nil)
        case "doc", "xls", "ppt", "pptx", "pages", "numbers", "key":
            return ("", "暂不支持 .\(ext) 格式，请导出为 PDF、docx 或 xlsx 再导入")
        default:
            let t = decodeText(data)
            let bad = t.unicodeScalars.prefix(2000).filter { $0.value == 0 || $0.value == 0xFFFD }.count
            if bad > 20 { return ("", "不认识的文件格式 .\(ext)") }
            return (t, nil)
        }
    }
}
