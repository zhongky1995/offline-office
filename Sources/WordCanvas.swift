import AppKit
import SwiftUI
import WebKit

struct WordPaper: NSViewRepresentable {
    let canvas: WordCanvas

    func makeNSView(context: Context) -> WKWebView { canvas.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

// The DOM is a projection of the OOXML document. Only verified UTF-16 edits
// reach WordDocument. Never serialize browser HTML into a user's file.
final class WordCanvas: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    struct Heading: Identifiable {
        let id: Int
        let title: String
        let page: Int
        let level: Int
    }
    let view: WKWebView
    weak var workspace: Workspace?
    private var doc: WordDocument
    private var map: WordDocument.CursorPage
    private var epoch = 1
    private var loaded = false
    private var timeout: DispatchWorkItem?
    private(set) var selected: NSRange?
    private(set) var headings: [Heading] = []
    private(set) var count = 0
    private var paper = CGSize.zero
    private var fit: PageZoom = .manual
    private var resizeObserver: NSObjectProtocol?

    init(_ doc: WordDocument, workspace: Workspace) {
        self.workspace = workspace
        self.doc = doc
        map = doc.cursorPage()
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 950, height: 660), configuration: OfficeLayout.configuration())
        super.init()
        view.setAccessibilityLabel("Word 分页编辑")
        view.navigationDelegate = self
        view.configuration.userContentController.add(self, contentWorld: .defaultClient, name: "word")
        view.postsFrameChangedNotifications = true
        resizeObserver = NotificationCenter.default.addObserver(forName: NSView.frameDidChangeNotification,
                                                               object: view, queue: .main) { [weak self] _ in
            guard let self, self.fit != .manual else { return }
            self.fitPage(self.fit)
        }
        let timeout = DispatchWorkItem { [weak self] in
            guard let self, self.count == 0 else { return }
            self.workspace?.wordSurfaceFailed()
        }
        self.timeout = timeout
        DispatchQueue.main.asyncAfter(deadline: .now()+40, execute: timeout)
        view.loadHTMLString(OfficeLayout.html, baseURL: nil)
    }

    func stop() {
        timeout?.cancel()
        workspace = nil
        if let resizeObserver { NotificationCenter.default.removeObserver(resizeObserver) }
        view.configuration.userContentController.removeScriptMessageHandler(forName: "word", contentWorld: .defaultClient)
        view.navigationDelegate = nil
        view.stopLoading()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }

    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { workspace?.wordSurfaceFailed() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        workspace?.wordSurfaceFailed()
    }

    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !loaded else { return }
        loaded = true
        do {
            let input = try OfficeLayout.Input(doc.package.url, editing: true)
            let args: [String: Any] = ["input": input.base64, "isWord": true, "editing": payload()]
            run(input.script, args)
        } catch { workspace?.wordSurfaceFailed() }
    }

    private func run(_ script: String, _ arguments: [String: Any] = [:]) {
        view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
            if case .failure = result {
                self?.workspace?.wordSurfaceFailed()
            }
        }
    }

    private func payload(serial: Int? = nil, caret: Int? = nil) -> [String: Any] {
        let source = map.text.string as NSString
        let lines: [Any] = map.lines.map { line -> Any in
            if line.hasText { return source.substring(with: line.range) }
            return NSNull()
        }
        let review = workspace?.reviewView ?? .final
        var result: [String: Any] = ["mode": review.mode, "comments": doc.review.marks, "epoch": epoch, "force": serial == nil, "path": doc.mainPart,
                                     "xml": doc.documentXML, "lines": lines, "scale": scale]
        var regions: [String:[[Int]]] = [:]
        for (i,line) in map.lines.enumerated() where !line.regions.isEmpty {
            regions[String(i)] = line.regions.map(\.descriptor)
        }
        result["regions"] = regions
        if let serial { result["serial"] = serial }
        if let caret, let i = map.lines.firstIndex(where: { NSMaxRange($0.range) >= caret }) {
            let offset = max(0, caret - map.lines[i].range.location)
            result["caret"] = ["i": i, "start": offset, "end": offset]
        }
        return result
    }

    func redraw(_ document: WordDocument, caret: Int? = nil) {
        doc = document
        map = doc.cursorPage()
        epoch += 1
        selected = nil
        workspace?.wordSelected(false)
        // A view switch while page one is rendering invalidates its epoch.
        // Queue the replacement even before the first page count arrives.
        if loaded { run("await wordPage.display(data)", ["data": payload(caret: caret)]) }
    }

    func format(_ format: WordDocument.Format) throws -> Int {
        guard workspace?.reviewView != .original, let selected else { throw OfficeError("请在同一段内选择文字。") }
        try doc.format(format, range: selected, in: map)
        return NSMaxRange(selected)
    }

    func reveal(_ i: Int) {
        if count > 0 { run("wordPage.reveal(index)", ["index":i]) }
    }

    func go(_ page: Int) { if count > 0 { run("wordPage.go(page)", ["page": page]) } }
    func find(_ text: String, _ direction: Int) {
        if count > 0 { run("wordPage.find(query,direction)", ["query": text, "direction": direction]) }
    }

    private var scale = 0.75
    func zoom(_ percent: Int) {
        fit = .manual
        scale = Double(percent) * 0.0075
        if loaded { run("globalThis.wordPage?.zoom(scale)", ["scale": scale]) }
    }

    func fitPage(_ mode: PageZoom) {
        guard paper.width > 0, paper.height > 0, view.bounds.width > 50 else { return }
        let w = (view.bounds.width - 32) / paper.width
        let h = (view.bounds.height - 36) / paper.height
        let percent = max(10, min(500, Int((mode == .width ? w : min(w,h)) / 0.0075)))
        if workspace?.zoomPercent != percent { workspace?.setZoom(percent) }
        fit = mode
    }

    private func range(_ body: [String: Any], edit: Bool) throws -> NSRange {
        let conflict = OfficeError("文字位置已变化，已恢复文档内容，请重新选择。")
        guard let i = body["i"] as? Int, let start = body["start"] as? Int,
              let end = body["end"] as? Int else { throw conflict }
        let j = body["through"] as? Int ?? i
        guard map.lines.indices.contains(i), map.lines.indices.contains(j), i <= j else { throw conflict }
        let a = map.lines[i], b = map.lines[j]
        guard a.hasText && b.hasText, (0...a.range.length).contains(start),
              (0...b.range.length).contains(end), i != j || start <= end else { throw conflict }
        if edit {
            let source = map.text.string as NSString
            guard let old = body["old"] as? String, let last = body["last"] as? String,
                  old.utf16.elementsEqual(source.substring(with: a.range).utf16),
                  last.utf16.elementsEqual(source.substring(with: b.range).utf16) else { throw conflict }
        }
        return NSRange(location: a.range.location + start, length: b.range.location + end - a.range.location - start)
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let w = workspace, w.wordCanvas === self, message.frameInfo.isMainFrame,
              let body = message.body as? [String: Any], body["epoch"] as? Int == epoch else { return }
        switch body["kind"] as? String {
        case "pages":
            timeout?.cancel()
            count = body["count"] as? Int ?? 0
            paper = CGSize(width: body["width"] as? Double ?? 0, height: body["height"] as? Double ?? 0)
            headings = (body["headings"] as? [[String: Any]] ?? []).enumerated().map { index, item in
                Heading(id: index, title: item["title"] as? String ?? "", page: item["page"] as? Int ?? 1,
                        level: item["level"] as? Int ?? 0)
            }
            w.wordPagesChanged(count)
        case "page": w.wordVisiblePage(body["page"] as? Int ?? 1)
        case "selection":
            selected = try? range(body, edit: false)
            w.wordSelected((selected?.length ?? 0) > 0)
        case "found":
            if let query = body["query"] as? String, query == w.findText.trimmingCharacters(in: .whitespacesAndNewlines) {
                w.wordFound(query, count: body["count"] as? Int ?? 0, position: body["position"] as? Int ?? 0)
            }
        case "edit":
            guard let insert = body["insert"] as? String else { return }
            do {
                guard w.reviewView != .original else { throw OfficeError("修订前的内容仅供对照，请切回「正文」编辑。") }
                let target = try range(body, edit: true)
                try w.typeWord(insert, range: target, page: map)
                if !map.applyInline(insert, range: target, tracking: doc.review.tracking) { map = doc.cursorPage() }
            } catch {
                w.cursorWarning(error)
                redraw(doc)
            }
        case "refresh":
            if let serial = body["serial"] as? Int {
                run("await wordPage.display(data)", ["data":payload(serial: serial)])
            }
        case "undo": w.undo()
        case "redo": w.undo(true)
        case "readonly": w.wordReadOnlyHint()
        case "warn":
            switch body["reason"] as? String {
            case "range": w.cursorWarning(OfficeError("请在同一段落内选择文字。"))
            case "object": w.cursorWarning(OfficeError("请在对象一侧编辑，暂不支持跨对象删除或分段。"))
            default: w.cursorWarning(OfficeError("请分段粘贴长文本。"))
            }
        default: break
        }
    }
}
