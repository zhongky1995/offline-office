import AppKit
import SwiftUI
import WebKit

struct SlidePaper: NSViewRepresentable {
    let canvas: SlideCanvas
    func makeNSView(context: Context) -> WKWebView { canvas.view }
    func updateNSView(_ view: WKWebView, context: Context) {}
}

// This view draws only the current slide. No archive is generated during a
// gesture or a keystroke. A new deck is needed only for an external redraw.
final class SlideCanvas: NSObject, WKNavigationDelegate, WKScriptMessageHandler {
    let view: WKWebView
    private weak var workspace: Workspace?
    private var loaded = false
    private var initialized = false
    private var epoch = 0
    private var needsDeck = true
    private var drawing = false
    private var jumpPending = false
    private var pendingHighlight: String?
    private var timeout: DispatchWorkItem?
    private var work: DispatchWorkItem?
    private let queue = DispatchQueue(label: "local.offline-office.slides", qos: .userInitiated)

    init(workspace: Workspace) {
        self.workspace = workspace
        view = WKWebView(frame: NSRect(x: 0, y: 0, width: 760, height: 570), configuration: OfficeLayout.configuration())
        super.init()
        view.navigationDelegate = self
        view.setAccessibilityLabel("幻灯片编辑")
        view.configuration.userContentController.add(self, contentWorld: .defaultClient, name: "slide")
        view.loadHTMLString(OfficeLayout.html, baseURL: nil)
    }

    func stop() {
        workspace = nil
        timeout?.cancel()
        work?.cancel()
        view.configuration.userContentController.removeScriptMessageHandler(forName: "slide", contentWorld: .defaultClient)
        view.navigationDelegate = nil
        view.stopLoading()
    }

    func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction,
                 decisionHandler: @escaping (WKNavigationActionPolicy) -> Void) {
        decisionHandler(action.request.url?.absoluteString == "about:blank" && action.targetFrame?.isMainFrame == true ? .allow : .cancel)
    }
    func webViewWebContentProcessDidTerminate(_ webView: WKWebView) { workspace?.slideFailed() }
    func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
        workspace?.slideFailed()
    }
    func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
        guard !loaded else { return }
        loaded = true
        show()
    }

    func changed() { needsDeck = true }

    func show(reload: Bool = false) {
        guard let w = workspace, case .presentation(let deck) = w.editor, let slide = w.slide else { return }
        if reload { needsDeck = true }
        guard loaded else { return }
        // Coalesce rapid page changes. A single in-flight draw is enough,
        // even while the first request is still decoding the archive.
        if drawing && !reload {
            jumpPending = true
            pendingHighlight = nil
            return
        }
        jumpPending = false
        drawing = true
        epoch += 1
        let id = epoch
        work?.cancel()
        timeout?.cancel()
        let timer = DispatchWorkItem { [weak self] in
            guard let self, self.epoch == id else { return }
            self.workspace?.slideFailed()
        }
        timeout = timer
        DispatchQueue.main.asyncAfter(deadline: .now()+40, execute: timer)
        w.slideLoading(true)
        pendingHighlight = nil
        let data: [String: Any] = ["index": w.index, "epoch": id, "objects": slide.canvasObjects]
        if initialized && !needsDeck {
            run("await slidePage.display(data)", ["data": data])
            return
        }
        let snapshot = deck.previewSnapshot
        let item = DispatchWorkItem { [weak self] in
            let result = Result { try OfficeLayout.Input(snapshot.url, snapshot: snapshot, editing: true) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.epoch == id, let workspace = self.workspace else { return }
                guard case .success(let input) = result else { workspace.slideFailed(); return }
                if self.initialized {
                    self.run("await slidePage.reload(data,input)",
                             ["input":input.base64,"data":data])
                } else {
                    self.initialized = true
                    self.run(input.script, ["input":input.base64,"isWord":false,"editing":data])
                }
            }
        }
        work = item
        queue.async(execute: item)
    }

    private func run(_ script: String, _ arguments: [String: Any]) {
        let id = epoch
        view.callAsyncJavaScript(script, arguments: arguments, in: nil, in: .defaultClient) { [weak self] result in
            if case .failure = result, let self, self.epoch == id { self.workspace?.slideFailed() }
        }
    }

    func overview(_ index: Int?) {
        guard initialized, let w = workspace, !w.previewBusy else { return }
        if let index {
            if needsDeck { show(); return }
            run("slidePage.overview(i)", ["i":index])
        } else {
            run("slidePage.overview(null)", [:])
        }
    }

    func zoom(_ mode: PageZoom, percent: Int = 100) {
        guard initialized, workspace?.previewBusy == false else { return }
        if mode == .manual { run("slidePage.size(n)", ["n": percent]) }
        else { run("slidePage.size(mode)", ["mode":mode == .page ? "page" : "width"]) }
    }

    func highlight(_ index: Int) {
        guard let w = workspace, let slide = w.slide,
              let id = slide.pageObjects.first(where: { $0.paragraphs.contains { $0.contains(index) } })?.id else { return }
        if !initialized || w.previewBusy { pendingHighlight = id }
        else { run("slidePage.highlight(id)", ["id":id]) }
    }

    func userContentController(_ controller: WKUserContentController, didReceive message: WKScriptMessage) {
        guard let w = workspace, w.slideCanvas === self, message.frameInfo.isMainFrame,
              let data = message.body as? [String: Any],
              let kind = data["kind"] as? String else { return }
        if kind == "key", let key = data["key"] as? String {
            w.slideKey(key)
            return
        }
        guard data["epoch"] as? Int == epoch else { return }
        if kind == "columns", w.slideOverview, let count = data["count"] as? Int {
            w.overviewColumns = max(1, count)
            return
        }
        if kind == "open", w.slideOverview, let index = data["index"] as? Int {
            w.selectSlide(index)
            return
        }
        if kind == "ready" {
            timeout?.cancel()
            needsDeck = false
            drawing = false
            if jumpPending {
                let highlight = pendingHighlight
                show()
                pendingHighlight = highlight
                return
            }
            w.slideLoading(false)
            if w.slideOverview { overview(w.overviewIndex) }
            if let id = pendingHighlight {
                pendingHighlight = nil
                run("slidePage.highlight(id)", ["id":id])
            }
            return
        }
        guard !jumpPending else { return }
        if kind == "zoom", let percent = data["percent"] as? Int { w.slideZoom(percent); return }
        if kind == "undo" || kind == "redo" { w.undo(kind == "redo"); return }
        guard let id = data["id"] as? String else { return }
        do {
            if kind == "select" {
                w.selectObject(id)
            } else if kind == "frame", let old = data["old"] as? [Int], let next = data["frame"] as? [Int] {
                try w.transformObject(id, from: old, to: next)
                needsDeck = true
            } else if kind == "edit", let paragraph = data["paragraph"] as? Int,
                      let start = data["start"] as? Int, let end = data["end"] as? Int,
                      start >= 0, end >= start, let original = data["original"] as? String,
                      let insert = data["insert"] as? String {
                try w.typeSlide(id, paragraph: paragraph, original: original,
                                range: NSRange(location: start, length: end-start), replacement: insert)
                needsDeck = true
            }
        } catch {
            w.cursorWarning(error)
            show(reload: true)
        }
    }
}
