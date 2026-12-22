import AppKit
import PDFKit
import WebKit

/// A short-lived, nonpersistent typesetter. Only a PDF is passed on to the UI.
final class OfficeLayout: NSObject, WKNavigationDelegate {
    struct Input {
        let isWord: Bool
        let script: String
        let base64: String
        let reviewMode: String

        static func legacyWord(_ url: URL) throws -> Data {
            try localCommand("/usr/bin/textutil", [
                "-noload", "-nostore", "-format", "doc", "-convert", "docx", "-stdout", url.path
            ])
        }

        init(_ url: URL, snapshot: OfficePackage.Snapshot? = nil,
             editing: Bool = false, review: ReviewView = .final, resources: URL = Bundle.main.resourceURL!.appendingPathComponent("Layout")) throws {
            reviewMode = review.mode
            let ext = url.pathExtension.lowercased()
            isWord = ["docx", "doc", "dot"].contains(ext)
            let files = isWord ? ["jszip.min.js", "docx-preview.min.js"] : ["pptx.min.js"]
            script = try (files + (editing ? [isWord ? "word-editor.js" : "slide-editor.js"] : []) + ["layout.js"]).map {
                try String(contentsOf: resources.appendingPathComponent($0), encoding: .utf8)
            }.joined(separator: "\n;\n")
            let data: Data
            if ext == "doc" || ext == "dot" {
                data = try Self.legacyWord(url)
            } else if let snapshot, !snapshot.parts.isEmpty {
                let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: directory) }
                let draft = directory.appendingPathComponent("preview." + ext)
                try snapshot.write(to: draft)
                data = try Data(contentsOf: draft)
            } else {
                if let snapshot, try FileVersion(url) != snapshot.version { throw OfficeError("原文件已在其他程序中更改。") }
                data = try Data(contentsOf: url)
            }
            base64 = data.base64EncodedString()
        }
    }

    private let view: WKWebView
    private let world = WKContentWorld.defaultClient
    private var input: Input?
    private var completion: ((Result<Data, Error>) -> Void)?
    private var timeout: DispatchWorkItem?
    private let output = NSMutableData()
    private var context: CGContext?
    private var pageCharacters: [PDFTextMap.Characters] = []
    private var wordPages: [[String: Any]] = []
    private var count = 0
    private var index = 0
    private let failure = OfficeError("无法生成本地版面预览，请检查文件是否完整或受到保护。")

    static func configuration() -> WKWebViewConfiguration {
        let config = WKWebViewConfiguration()
        config.websiteDataStore = .nonPersistent()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        return config
    }

    override init() {
        let config = Self.configuration()
        view = WKWebView(frame: CGRect(x: 0, y: 0, width: 1280, height: 960), configuration: config)
        super.init()
        view.navigationDelegate = self
    }

    func render(_ input: Input, completion: @escaping (Result<Data, Error>) -> Void) {
        self.input = input
        self.completion = completion
        guard let consumer = CGDataConsumer(data: output),
              let context = CGContext(consumer: consumer, mediaBox: nil, nil) else {
            finish(.failure(failure))
            return
        }
        self.context = context
        resetTimer()
        view.loadHTMLString(Self.html, baseURL: nil)
    }

    static let html = """
            <!doctype html><html lang="zh-CN"><head><meta charset="utf-8">
            <meta http-equiv="Content-Security-Policy" content="default-src 'none'; script-src 'none'; style-src 'unsafe-inline'; img-src blob: data:; font-src blob: data:; base-uri 'none'; form-action 'none'">
            </head><body></body></html>
            """
    private func resetTimer() {
        timeout?.cancel()
        let item = DispatchWorkItem { [weak self] in
            self?.finish(.failure(OfficeError("本地排版超时，未能完成版面预览。")))
        }
        timeout = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 40, execute: item)
    }

    func cancel() {
        completion = nil
        timeout?.cancel()
        view.navigationDelegate = nil
        view.stopLoading()
        context?.closePDF()
        context = nil
        input = nil
    }

    private func finish(_ result: Result<Data, Error>) {
        let callback = completion
        cancel()
        callback?(result)
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { finish(.failure(failure)) }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        finish(.failure(failure))
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard let input else { return }
        self.input = nil
        webView.callAsyncJavaScript(input.script, arguments: ["input": input.base64, "isWord": input.isWord, "reviewMode":input.reviewMode],
                                    in: nil, in: world) { [weak self] result in
            guard let self, self.completion != nil else { return }
            switch result {
            case .success(let pages as [[String: Any]]):
                self.wordPages = pages
                self.count = pages.count
            case .success(let count as Int): self.count = count
            default:
                self.finish(.failure(self.failure))
                return
            }
            guard self.count > 0 else { self.finish(.failure(self.failure)); return }
            self.next()
        }
    }

    private func next() {
        if index == count {
            if !wordPages.isEmpty { addOutline() }
            context?.closePDF()
            context = nil
            let exported = PDFTextMap.repair(output as Data, pages: pageCharacters)
            guard let pdf = PDFDocument(data: exported), pdf.pageCount == count else {
                finish(.failure(failure))
                return
            }
            finish(.success(exported))
            return
        }
        resetTimer()
        if !wordPages.isEmpty {
            capture(wordPages[index])
            return
        }
        view.callAsyncJavaScript("return await globalThis.drawSlide(i)", arguments: ["i": index],
                                 in: nil, in: world) { [weak self] result in
            guard let self, self.completion != nil else { return }
            guard case .success(let rect as [String: Any]) = result else {
                self.finish(.failure(self.failure))
                return
            }
            self.capture(rect)
        }
    }

    private func capture(_ values: [String: Any]) {
        guard let y = values["y"] as? Double, let w = values["width"] as? Double, let h = values["height"] as? Double,
              y.isFinite, w > 0, h > 0, w <= 19200, h <= 19200 else {
            finish(.failure(failure))
            return
        }
        var characters = PDFTextMap.Characters()
        characters.add(values["characters"] as? String ?? "")
        pageCharacters.append(characters)
        let config = WKPDFConfiguration()
        config.rect = CGRect(x: 0, y: y, width: w, height: h)
        view.createPDF(configuration: config) { [weak self] result in
            guard let self, let context = self.context else { return }
            guard case .success(let data) = result, let provider = CGDataProvider(data: data as CFData),
                  let pdf = CGPDFDocument(provider), let page = pdf.page(at: 1), pdf.numberOfPages == 1 else {
                self.finish(.failure(self.failure))
                return
            }
            // WebKit uses CSS pixels (96/in); PDFKit expects points (72/in).
            var box = CGRect(x: 0, y: 0, width: w * 0.75, height: h * 0.75)
            let media = NSData(bytes: &box, length: MemoryLayout<CGRect>.size)
            context.beginPDFPage([kCGPDFContextMediaBox as String: media] as CFDictionary)
            context.saveGState()
            context.concatenate(page.getDrawingTransform(.mediaBox, rect: box, rotate: 0, preserveAspectRatio: false))
            context.drawPDFPage(page)
            context.restoreGState()
            context.endPDFPage()
            self.index += 1
            self.next()
        }
    }

    private func addOutline() {
        let root = NSMutableArray()
        var stack: [(Int, NSMutableArray)] = [(-1, root)]
        for (number, info) in wordPages.enumerated() {
            guard let headings = info["headings"] as? [[String: Any]],
                  let height = info["height"] as? Double, let width = info["width"] as? Double else { continue }
            for item in headings {
                guard let title = item["title"] as? String, let level = item["level"] as? Int,
                      let top = item["top"] as? Double else { continue }
                while stack.count > 1 && stack.last!.0 >= level { stack.removeLast() }
                let children = NSMutableArray()
                let rect = CGRect(x: 0, y: 0, width: width * 0.75, height: (height - top) * 0.75 + 12)
                let entry: NSDictionary = [kCGPDFOutlineTitle: title, kCGPDFOutlineChildren: children,
                    kCGPDFOutlineDestination: number + 1, kCGPDFOutlineDestinationRect: rect.dictionaryRepresentation]
                stack.last!.1.add(entry)
                stack.append((level, children))
            }
        }
        if root.count > 0, let context { CGPDFContextSetOutline(context, [kCGPDFOutlineChildren: root] as CFDictionary) }
    }
}

// Quartz sometimes maps CJK glyphs to their equivalent radical code points.
// Keep all other characters (notably full-width punctuation) as authored.
enum WordPreviewText {
    // Some simplified radicals have no Unicode compatibility decomposition.
    private static let simplified: [Unicode.Scalar: Unicode.Scalar] = Dictionary(uniqueKeysWithValues: zip(
        "⻅⻆⻇⻈⻉⻋⻐⻓⻔⻘⻙⻚⻛⻜⻝⻠⻢⻣⻤⻥⻦⻧⻨⻩⻫⻬⻭⻮⻯⻰⻲⻳".unicodeScalars,
        "见角角讠贝车钅长门青韦页风飞食饣马骨鬼鱼鸟卤麦黄斉齐歯齿竜龙亀龟".unicodeScalars))

    static func normalize(_ text: String) -> String {
        var result = String.UnicodeScalarView()
        for scalar in text.unicodeScalars {
            if let mapped = simplified[scalar] {
                result.append(mapped)
            } else if (0x2E80...0x2FDF).contains(scalar.value) {
                result.append(contentsOf: String(scalar).precomposedStringWithCompatibilityMapping.unicodeScalars)
            } else {
                result.append(scalar)
            }
        }
        return String(result)
    }

    static func find(_ query: String, in pdf: PDFDocument) -> [PDFSelection] {
        let options: NSString.CompareOptions = [.caseInsensitive, .diacriticInsensitive]
        var hits: [PDFSelection] = []
        for index in 0..<pdf.pageCount {
            guard let page = pdf.page(at: index), let source = page.string else { continue }
            let text = normalize(source) as NSString
            var offset = 0
            while offset < text.length {
                let range = text.range(of: query, options: options,
                                       range: NSRange(location: offset, length: text.length - offset))
                guard range.location != NSNotFound, range.length > 0 else { break }
                if NSMaxRange(range) <= page.numberOfCharacters, let selection = page.selection(for: range) {
                    hits.append(selection)
                }
                offset = NSMaxRange(range)
            }
        }
        return hits
    }
}
