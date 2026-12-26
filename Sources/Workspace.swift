import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

final class Workspace: ObservableObject {
    static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "coffice"

    enum Editor {
        case workbook(Workbook)
        case presentation(Presentation)
        case pdf(LocalPDF)
        case word
        case quickLook(URL)
    }

    @Published private(set) var url: URL?
    @Published private(set) var editor: Editor? {
        didSet { cancelFormatPainter() } // Style IDs belong to one workbook revision.
    }
    struct FormatPainter {
        let pattern: Workbook.FormatPattern
        var continuous: Bool
    }
    @Published private(set) var formatPainter: FormatPainter?
    @Published private(set) var index = 0
    @Published private(set) var sheet: Worksheet? {
        didSet { updateGridFreeze() }
    }
    @Published private(set) var address = CellAddress(row: 1, column: 1)
    @Published private(set) var selectionEnd: CellAddress?
    var selection: GridSelection { GridSelection(address, selectionEnd) }
    private var copiedGrid: (name: NSPasteboard.Name, change: Int, text: String, block: GridBlock)?
    @Published private(set) var sheetScrollRequest = 0
    @Published private(set) var columnStart = 1
    @Published private(set) var slide: Slide?
    @Published private(set) var selectedRun: Int?
    @Published private(set) var slideImages: [Int: NSImage] = [:]
    @Published var showSort = false
    @Published var showSheetFilter = false
    @Published var showingIssues = false
    @Published private(set) var filterOptions: Worksheet.FilterOptions?
    @Published var filterSelection: Set<String> = []
    @Published var filterQuery = ""
    @Published private(set) var cellValue = CellValue()
    @Published var location = ""
    @Published var draftText = "" { didSet { if draftText != oldValue { discarded = nil }; reflectState() } }
    @Published var draftKind = CellKind.text { didSet { reflectState() } }
    @Published private(set) var revision = 0
    @Published private(set) var preview: PDFDocument?
    @Published private(set) var previewMessage = ""
    @Published private(set) var previewBusy = false
    private var previewPaths: [String] = []
    @Published private(set) var pdfPage = 1
    @Published private(set) var zoomPercent = 100
    @Published private(set) var gridZoomPercent = 100
    @Published private(set) var showSheetLayout = false
    // Keep viewing preferences separate from document undo and saved content.
    struct Panels: Equatable {
        var toolbar = true
        var navigation = false
        var inspector = false
        var find = false
        var results = false
    }

    @Published private(set) var panels = Panels() {
        didSet {
            if !panels.toolbar { cancelFormatPainter() }
            if panels.inspector != oldValue.inspector, case .presentation(let deck) = editor, slide != nil {
                updateSlideImages(deck)
            }
        }
    }
    @Published private var beforeFocus: Panels?
    private var beforeFullScreen: (panels: Panels, focus: Panels?)?
    private var inFullScreen = false

    var isFocused: Bool { beforeFocus != nil }
    var showFind: Bool { panels.find }
    var showReview: Bool {
        get { panels.inspector }
        set { panels.inspector = newValue }
    }
    var canToggleInspector: Bool {
        if slideOverview { return false }
        switch editor {
        case .workbook: return showingGrid || showFind
        case .word: return canReview
        case .presentation, .pdf: return true
        default: return false
        }
    }
    var inspectorVisible: Bool {
        if slideOverview { return false }
        if case .workbook = editor, showFind { return panels.results }
        return canToggleInspector && panels.inspector
    }

    func toggleInspector() {
        guard canToggleInspector else { return }
        if case .word = editor {
            toggleWordReview()
        } else if case .workbook = editor, showFind {
            panels.results.toggle()
        } else {
            panels.inspector.toggle()
        }
    }

    func toggleToolbar() { panels.toolbar.toggle() }
    func toggleSlideList() { panels.navigation.toggle() }

    func toggleFocus() {
        guard editor != nil else { return }
        if let prior = beforeFocus {
            panels = prior
            beforeFocus = nil
        } else {
            beforeFocus = panels
            panels = Panels(toolbar: false)
        }
    }

    func setFullScreen(_ active: Bool) {
        guard active != inFullScreen else { return }
        inFullScreen = active
        if active {
            enterFullScreenLayout()
        } else if let prior = beforeFullScreen {
            panels = prior.panels
            beforeFocus = prior.focus
            beforeFullScreen = nil
        }
    }

    private func enterFullScreenLayout() {
        guard editor != nil else { return }
        beforeFullScreen = (panels, beforeFocus)
        if !isFocused { toggleFocus() }
    }

    @Published private(set) var findFocusRequest = 0
    @Published private(set) var findScanning = false
    @Published private(set) var findTruncated = false
    @Published private(set) var findSkippedPart = false
    @Published private(set) var findHit: DocumentSearchHit?
    @Published var showHeadings = false
    @Published var findText = "" {
        didSet {
            if findText != oldValue, lastQuery != nil {
                wordCanvas?.find("", 1)
                pdfView?.clearSelection()
                resetFind()
            }
        }
    }
    @Published private(set) var findPosition = 0
    @Published private(set) var findCount = 0
    @Published private(set) var hasPDFSelection = false
    @Published private(set) var message = ""
    @Published private(set) var calculationMessage = ""
    @Published private(set) var formulaIssues: [FormulaIssue] = []
    weak var pdfView: DocumentPDFView?
    @Published var reviewFilter = ""
    @Published private(set) var reviewView: ReviewView = .final
    @Published private(set) var reviewItems: [ReviewItem] = []
    @Published private(set) var reviewAuthor = UserDefaults.standard.string(forKey:"coffice.reviewAuthor") ?? "审阅人"
    var trackingWord: Bool { word?.review.tracking == true }
    var canReview: Bool { wordCanvas != nil && word != nil }
    var hasWordChanges: Bool { reviewItems.contains { $0.commentID == nil } }
    var hasComplexChanges: Bool { word?.review.hasComplex == true }

    private func syncReview(_ doc: WordDocument) {
        doc.review.author = reviewAuthor
        reviewItems = doc.review.items
        if (reviewView == .original && !hasWordChanges) ||
            (reviewItems.isEmpty && !trackingWord && reviewView != .final) {
            reviewView = .final
        }
        if !reviewItems.contains(where: { $0.author == reviewFilter }) { reviewFilter = "" }
    }

    // Visibility is per window. Only trackWord changes the DOCX recording flag.
    func toggleWordReview() {
        guard canReview else { return }
        showReview.toggle()
        selectReviewView(showReview && (trackingWord || !reviewItems.isEmpty) ? .markup : .final)
    }

    func selectReviewView(_ mode: ReviewView) {
        guard let doc = word, reviewView != mode else { return }
        if mode == .original && !hasWordChanges { return }
        if mode == .markup && reviewItems.isEmpty && !trackingWord { return }
        invalidateWordPDF()
        reviewView = mode
        wordCanvas?.redraw(doc)
        switch mode {
        case .original: message = "修订前的内容仅供对照，切回「正文」可编辑"
        case .final: message = trackingWord ? "已隐藏标记，仍在记录修订" : "可直接编辑正文，已有修订和批注仍保留"
        case .markup: message = trackingWord ? "正在记录修订" : "仅显示已有标记，新输入不会记录为修订"
        }
    }

    func configureReviewer(_ name: String) {
        let value = String(name.trimmingCharacters(in:.whitespacesAndNewlines).prefix(80))
        guard !value.isEmpty, !value.unicodeScalars.contains(where: { $0.value < 32 }) else { return }
        reviewAuthor = value
        word?.review.author = value
        UserDefaults.standard.set(value,forKey:"coffice.reviewAuthor")
    }

    func askReviewer() {
        let prompt = NSAlert()
        prompt.messageText = "审阅人姓名"
        prompt.informativeText = "此名称会写入此后新增的修订和批注，对收到文件的人可见。"
        let field = NSTextField(frame:NSRect(x:0,y:0,width:300,height:26))
        field.stringValue = reviewAuthor
        prompt.accessoryView = field
        prompt.addButton(withTitle:"确定"); prompt.addButton(withTitle:"取消")
        prompt.window.initialFirstResponder = field
        if prompt.runModal() == .alertFirstButtonReturn { configureReviewer(field.stringValue) }
    }

    private func changeReview(_ title: String, display: ReviewView? = nil, _ work: (WordDocument) throws -> Void) {
        guard let doc = word, canReview else { return }
        let before = capture()
        do {
            let copy = try WordDocument(package: OfficePackage(base:doc.package,parts:before.parts,removed:before.removed))
            copy.review.author = reviewAuthor
            copy.review.inheritSession(doc.review)
            try work(copy)
            word = copy
            if let display { reviewView = display }
            syncReview(copy)
            invalidateWordPDF()
            if display != .final { showReview = true }
            markChanged(title + "，按 ⌘S 保存",before:before)
            wordCanvas?.redraw(copy)
        } catch { cursorWarning(error) }
    }

    func trackWord(_ enabled: Bool) {
        guard enabled != trackingWord else { return }
        changeReview(enabled ? "已开启修订" : "已停止记录新修订，原修订仍保留",
                     display: enabled ? .markup : .final) {
            try $0.review.setTracking(enabled)
        }
    }

    func decideReview(_ item: ReviewItem, accept: Bool) {
        changeReview(accept ? "已接受修订" : "已拒绝修订") {
            try $0.review.decide(item,accept:accept)
        }
    }

    func addReviewNote(_ text: String, range: NSRange?, parent: String? = nil) {
        changeReview(parent == nil ? "已添加批注" : "已回复批注") {
            try $0.review.comment(text,range:range,replyingTo:parent)
        }
    }

    func askReviewNote(_ item: ReviewItem? = nil) {
        let selection = wordCanvas?.selected
        guard item != nil || selection != nil else { message = "请先在同一段内选中文字"; return }
        let alert = NSAlert()
        alert.messageText = item == nil ? "添加批注" : "回复批注"
        alert.informativeText = item.map { $0.author + " · " + String($0.note.prefix(125)) } ?? "批注人 · " + reviewAuthor
        let scroll = NSScrollView(frame:NSRect(x:0,y:0,width:340,height:108))
        let field = NSTextView(frame:scroll.bounds)
        field.font = .systemFont(ofSize:14); field.isRichText = false
        field.autoresizingMask = [.width]
        field.textContainerInset = NSSize(width:6,height:5)
        scroll.documentView = field
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        alert.accessoryView = scroll
        alert.addButton(withTitle:"添加"); alert.addButton(withTitle:"取消")
        alert.window.initialFirstResponder = field
        if alert.runModal() == .alertFirstButtonReturn {
            addReviewNote(field.string,range:selection,parent:item?.commentID)
        }
    }

    func compareWord() {
        guard let doc = word, let url else { return }
        let open = NSOpenPanel()
        open.title = "选择修改后的合同"
        open.message = "以当前文档为原稿，对比正文和表格文字。红线版将另存，不会覆盖两份原件。"
        open.allowedContentTypes = [UTType(filenameExtension:"docx")!]
        open.directoryURL = url.deletingLastPathComponent()
        guard open.runModal() == .OK, let other = open.url else { return }
        do {
            let diff = try doc.compared(to: WordDocument(other),author:reviewAuthor)
            let panel = NSSavePanel()
            panel.allowedContentTypes = open.allowedContentTypes
            panel.directoryURL = open.directoryURL
            panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + "-红线对比.docx"
            panel.message = "发现 \(diff.review.items.count) 处文字差异。沿用原稿的版式和批注，未对比格式、图片或页眉页脚。"
            guard panel.runModal() == .OK, let dest = panel.url else { return }
            try diff.writeComparison(to:dest,other:other)
            if let openDocuments { openDocuments([dest]) }
            else if !isDirty { self.open(dest) }
            else { NSWorkspace.shared.activateFileViewerSelecting([dest]) }
            message = "已另存红线对比 · " + dest.lastPathComponent
        } catch { show(error,title:"无法生成红线对比") }
    }

    private var word: WordDocument?
    private var wordPreviewData: Data?
    private var found: [PDFSelection] = []
    private var officeHits: [DocumentSearchHit] = []
    private var searchRequest = UUID()
    private var lastQuery: String?
    private weak var searchedDocument: PDFDocument?
    weak var window: NSWindow?
    var openDocuments: (([URL]) -> Void)?
    @Published var narrowWindow = false
    private var fileChanged = false { didSet { reflectState() } }
    private var baselineText = ""
    private var baselineKind = CellKind.text
    private var previewID = UUID()
    private var layout: OfficeLayout?
    private var sheetPreviewTask: Task<Void, Never>?
    private var previewWork: DispatchWorkItem?
    private let previewQueue = DispatchQueue(label: "local.offline-office.preview", qos: .userInitiated)
    private let spreadsheetCalculator = SpreadsheetCalculator()
    private var spreadsheetCalculation: SpreadsheetCalculation?
    private weak var manualCalculation: SpreadsheetCalculation?

    private struct HistoryItem {
        let id: UUID
        var parts: [String: Data]
        var removed: Set<String>
        let index: Int
        let address: CellAddress
        let run: Int?
        let caret: Int
        let issues: [FormulaIssue]
        let pending: Bool
        var cost: Int { parts.values.reduce(0) { $0 + $1.count } }
    }
    private var past: [HistoryItem] = []
    private var future: [HistoryItem] = []
    private var stateID = UUID()
    private var savedID = UUID()
    private var discarded: (String, CellKind)?
    private var lastTyping = Date.distantPast
    private(set) var caret = 0
    @Published private(set) var wordCanvas: WordCanvas?
    @Published private(set) var wordPageCount = 0
    private var exportWhenReady = false
    @Published private(set) var draftID = UUID()

    private var archive: OfficePackage? {
        switch editor {
        case .workbook(let book): return book.package
        case .presentation(let deck): return deck.package
        case .word: return word?.package
        default: return nil
        }
    }

    private func currentParts() -> [String: Data] {
        switch editor {
        case .workbook(let book): return book.previewParts
        case .presentation(let deck): return deck.previewSnapshot.parts
        case .word: return word?.previewSnapshot.parts ?? [:]
        case .pdf(let pdf): return pdf.document.dataRepresentation().map { ["pdf": $0] } ?? [:]
        default: return [:]
        }
    }

    private func capture() -> HistoryItem {
        HistoryItem(id: stateID, parts: currentParts(), removed: archive?.removed ?? [], index: index, address: address, run: selectedRun,
                    caret: caret, issues: formulaIssues, pending: spreadsheetCalculation != nil)
    }

    private func trimHistory() {
        var bytes = (past + future).reduce(0) { $0 + $1.cost }
        while past.count + future.count > 50 || (bytes > 48 * 1024 * 1024 && past.count + future.count > 1) {
            if past.count >= future.count { bytes -= past.removeFirst().cost }
            else { bytes -= future.removeFirst().cost }
        }
    }

    // When saving over a part for the first time, older snapshots which still
    // relied on the disk copy must retain that copy for subsequent undo.
    private func preserveHistory() throws {
        guard let archive else { return }
        for path in Set(currentParts().keys).union(archive.removed) {
            if !archive.entries.contains(path) {
                if case .word = editor {
                    for i in past.indices where past[i].parts[path] == nil { past[i].removed.insert(path) }
                    for i in future.indices where future[i].parts[path] == nil { future[i].removed.insert(path) }
                }
                continue
            }
            guard past.contains(where: { $0.parts[path] == nil }) || future.contains(where: { $0.parts[path] == nil }) else { continue }
            let old = try archive.diskData(path)
            for i in past.indices where past[i].parts[path] == nil && !past[i].removed.contains(path) { past[i].parts[path] = old }
            for i in future.indices where future[i].parts[path] == nil && !future[i].removed.contains(path) { future[i].parts[path] = old }
        }
        trimHistory()
    }

    var canUndo: Bool { hasDraft || !past.isEmpty }
    var canRedo: Bool { !hasDraft && (discarded != nil || !future.isEmpty) }

    func undo(_ redo: Bool = false) {
        cancelFormatPainter()
        if hasDraft {
            if !redo {
                let previous = (draftText, draftKind)
                loadDraft(baselineText, kind: baselineKind)
                discarded = previous
                draftID = UUID()
            }
            return
        }
        if redo, let discarded {
            draftText = discarded.0
            draftKind = discarded.1
            self.discarded = nil
            return
        }
        guard let item = redo ? future.last : past.last else { return }
        let current = capture()
        do {
            switch editor {
            case .workbook(let old):
                let next = try Workbook(package: OfficePackage(base: old.package, parts: item.parts))
                let grid = try next.worksheet(item.index)
                spreadsheetCalculation?.cancel()
                spreadsheetCalculation = nil
                calculationMessage = ""
                formulaIssues = item.issues
                editor = .workbook(next)
                sheet = grid
                index = item.index
                columnStart = 1
                inspectCell(item.address)
                sheetScrollRequest += 1
                if item.pending { recalculate(next) }
                if showSheetLayout { previewSheet(next) }
            case .presentation(let old):
                let next = try Presentation(package: OfficePackage(base: old.package, parts: item.parts))
                if slideOverview { toggleSlideOverview() }
                slide = try next.slide(item.index)
                editor = .presentation(next)
                index = item.index
                inspectRun(item.run)
                updateSlideImages(next)
                repaintSlide(next)
            case .word:
                guard let old = word else { return }
                let next = try WordDocument(package: OfficePackage(base: old.package, parts: item.parts, removed: item.removed))
                word = next
                syncReview(next)
                caret = item.caret
                if let wordCanvas { invalidateWordPDF(); wordCanvas.redraw(next, caret: caret) }
                else { startPreview(.word, snapshot: next.previewSnapshot) }
            case .pdf(let pdf):
                guard let data = item.parts["pdf"] else { throw OfficeError("缺少 PDF 历史记录。") }
                try pdf.restore(data)
                hasPDFSelection = false
            default: return
            }
            if redo { future.removeLast(); past.append(current) }
            else { past.removeLast(); future.append(current) }
            lastTyping = .distantPast
            discarded = nil
            draftID = UUID()
            stateID = item.id
            fileChanged = stateID != savedID
            trimHistory()
            resetFind()
            revision += 1
            message = (redo ? "已重做" : "已撤销") + (isDirty ? "，按 ⌘S 保存" : "，与磁盘文件一致")
        } catch { show(error, title: "无法恢复文档") }
    }

    func cursorWarning(_ error: Error) { message = error.localizedDescription; NSSound.beep() }

    func wordReadOnlyHint() {
        message = reviewView == .original ? "修订前仅供对照，请切回「正文」编辑。" :
            "此处为只读对象或受保护内容。请点击旁边的正文编辑。"
    }

    func wordVisiblePage(_ page: Int) { if pdfPage != page { pdfPage = page } }
    func wordSelected(_ value: Bool) { if hasPDFSelection != value { hasPDFSelection = value } }
    func wordPagesChanged(_ count: Int) {
        wordPageCount = count
        if panels.navigation && preview == nil && !previewBusy { startPreview(.word, snapshot: word?.previewSnapshot) }
    }
    func wordFound(_ query: String, count: Int, position: Int) {
        lastQuery = query
        findCount = count
        findPosition = position
    }

    func wordSurfaceFailed() {
        guard let canvas = wordCanvas else { return }
        canvas.stop()
        wordCanvas = nil
        wordPageCount = 0
        message = "分页编辑暂不可用，已切换到本地预览。"
        startPreview(.word, snapshot: word?.previewSnapshot)
    }

    func toggleWordNavigation() {
        panels.navigation.toggle()
        if panels.navigation && wordCanvas != nil && preview == nil && !previewBusy {
            startPreview(.word, snapshot: word?.previewSnapshot)
        }
    }

    private func invalidateWordPDF() {
        guard wordCanvas != nil else { return }
        if previewBusy {
            previewID = UUID()
            previewWork?.cancel()
            layout?.cancel()
            layout = nil
            previewBusy = false
        }
        exportWhenReady = false
        wordPreviewData = nil
        if preview != nil { preview = nil }
        if lastQuery != nil { resetFind() }
    }

    func typeWord(_ text: String, range: NSRange, page: WordDocument.CursorPage) throws {
        guard let doc = word, wordCanvas != nil else { throw OfficeError("无法编辑此文档。") }
        let now = Date()
        let group = now.timeIntervalSince(lastTyping) < 1.2 && stateID != savedID &&
            (range.location == caret || NSMaxRange(range) == caret) && range.length <= 1 &&
            text.utf16.count <= 2 && !text.contains("\n")
        caret = range.location
        let before = group ? nil : capture()
        guard reviewView != .original else { throw OfficeError("修订前的内容仅供对照，请切回「正文」编辑。") }
        try doc.type(text, range: range, in: page)
        if trackingWord || !reviewItems.isEmpty {
            doc.review.refresh()
            syncReview(doc)
        }
        invalidateWordPDF()
        caret = range.location + text.utf16.count
        markChanged(trackingWord ? "修订已记录，按 ⌘S 保存" : "已编辑正文，按 ⌘S 保存", before: before)
        lastTyping = text.contains("\n") ? .distantPast : now
    }

    func changeSheet(_ change: SheetChange) {
        do {
            try commit()
            guard case .workbook(let book) = editor else { return }
            if let request = spreadsheetCalculation {
                request.waitUntilFinished()
                completeCalculation(request, workbook: book)
            }
            let before = capture()
            let next = try book.applying(change, sheet: index)
            let grid = try next.worksheet(index)
            sheet = grid
            editor = .workbook(next)
            var target = address
            if let (at, delta) = change.insertion, delta > 0 {
                target = change.rowAxis ? CellAddress(row: at, column: address.column) : CellAddress(row: address.row, column: at)
            }
            inspectCell(target)
            sheetScrollRequest += 1
            markChanged("工作表已更新，按 ⌘S 保存", before: before)
            recalculate(next)
        } catch { show(error, title: "无法调整工作表") }
    }

    var readablePDF: PDFDocument? {
        switch editor {
        case .pdf(let pdf): return pdf.document
        case .workbook where showSheetLayout: return preview
        case .word: return wordCanvas == nil ? preview : nil
        default: return nil
        }
    }

    var showingGrid: Bool { sheet != nil && !showSheetLayout }

    var canvasDocument: PDFDocument? {
        switch editor {
        case .presentation: return preview
        default: return readablePDF
        }
    }

    var canZoom: Bool { !slideOverview && (slideCanvas != nil || showingGrid || canvasDocument != nil || wordCanvas != nil) }
    var displayedZoom: Int { showingGrid ? gridZoomPercent : zoomPercent }
    var zoomRange: ClosedRange<Double> { showingGrid ? 25...300 : 10...500 }

    var slidePreviewIndex: Int { previewPage(for: index) }

    func previewPage(for index: Int) -> Int {
        guard case .presentation(let presentation) = editor, presentation.paths.indices.contains(index) else { return index }
        return previewPaths.firstIndex(of: presentation.paths[index]) ?? index
    }

    var canModifyWordSelection: Bool { canReplaceWord && hasPDFSelection && (wordCanvas != nil || !previewBusy) }

    var canReplaceWord: Bool { word != nil && wordCanvas != nil }

    var isDirty: Bool { fileChanged || hasDraft }
    var hasDraft: Bool {
        canEdit && (draftText != baselineText || (sheet != nil && draftKind != baselineKind && !draftText.isEmpty))
    }
    var canEdit: Bool {
        switch editor {
        case .workbook: return sheet != nil && cellValue.restriction == nil
        case .presentation(let presentation): return selectedRun != nil && !presentation.package.signed
        default: return false
        }
    }

    private static let supportedExtensions = [
        "xlsx", "pptx", "docx", "pdf", "xls", "xlt", "doc", "dot", "ppt", "pps", "pot", "xlsm", "pptm", "ods", "odp"
    ]

    var legacyFormat: LegacyOffice? { url.flatMap(LegacyOffice.init) }
    @Published private(set) var convertingLegacy = false

    func convertLegacy() {
        guard let source = url, let format = legacyFormat, !convertingLegacy else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [UTType(filenameExtension: format.rawValue)!]
        panel.title = "转换为可编辑副本"
        panel.prompt = "转换并打开"
        panel.message = format.warning
        panel.directoryURL = source.deletingLastPathComponent()
        let preferred = source.deletingPathExtension().appendingPathExtension(format.rawValue)
        panel.nameFieldStringValue = FileManager.default.fileExists(atPath: preferred.path)
            ? source.deletingPathExtension().lastPathComponent + "-可编辑副本." + format.rawValue
            : preferred.lastPathComponent
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        convertLegacy(to: destination)
    }

    func convertLegacy(to destination: URL) {
        guard let source = url, let format = legacyFormat, !convertingLegacy else { return }
        convertingLegacy = true
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let result = Result { try format.createCopy(of: source, at: destination) }
            DispatchQueue.main.async {
                guard let self, self.url == source else { return }
                self.convertingLegacy = false
                switch result {
                case .success:
                    self.message = "已另存可编辑副本 · " + destination.lastPathComponent
                    self.requestOpen([destination])
                case .failure(let error):
                    self.show(error, title: "无法转换为可编辑副本")
                }
            }
        }
    }

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = Self.supportedExtensions.compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        panel.directoryURL = url?.deletingLastPathComponent()
        panel.prompt = "打开"
        if panel.runModal() == .OK { requestOpen(panel.urls) }
    }

    func requestOpen(_ urls: [URL]) {
        if let openDocuments { openDocuments(urls) }
        else if let first = urls.first { open(first) }
    }

    func open(_ target: URL) {
        let target = target.resolvingSymlinksInPath()
        if target == url { return }
        do {
            guard Self.supportedExtensions.contains(target.pathExtension.lowercased()) else {
                throw OfficeError("请选择 Excel、PowerPoint、Word 或 PDF 文件。")
            }
            guard finishCurrent() else { return }
            switch target.pathExtension.lowercased() {
            case "xlsx":
                let workbook = try Workbook(target)
                let first = try workbook.worksheet(0)
                reset(to: target, editor: .workbook(workbook))
                panels.inspector = true
                sheet = first
                inspectCell(CellAddress(row: nextVisibleRow(from: 1, direction: 1),
                                        column: nextVisibleColumn(from: 1, direction: 1)))
            case "ppt", "pps", "pot", "pptm", "odp", "xls", "xlt", "xlsm", "ods":
                reset(to: target, editor: .quickLook(target))
                let format = ["xls", "xlt", "xlsm", "ods"].contains(target.pathExtension.lowercased()) ? ".xlsx" : ".pptx"
                message = legacyFormat == .excel ? "旧版 Excel · 只读，可转换为 XLSX 副本" : "系统快速查看 · 仅供阅读，编辑请使用 \(format)"
            case "pptx":
                let presentation = try Presentation(target)
                let first = try presentation.slide(0)
                reset(to: target, editor: .presentation(presentation))
                panels.navigation = true
                panels.inspector = true
                slide = first
                inspectRun(first.runs.isEmpty ? nil : 0)
                updateSlideImages(presentation)
                if presentation.package.signed { startPreview(.slides) }
                else {
                    previewBusy = true
                    slideCanvas = SlideCanvas(workspace: self)
                }
            case "docx", "doc", "dot":
                reset(to: target, editor: .word)
                if target.pathExtension.lowercased() == "docx", let document = try? WordDocument(target) {
                    word = document
                    syncReview(document)
                    if trackingWord { message = "此文档已开启修订，可关闭「记录修订」后直接编辑" }
                    else if !reviewItems.isEmpty { message = "已隐藏修订和批注，点「审阅」可查看" }
                    wordCanvas = WordCanvas(document, workspace: self)
                } else {
                    message = legacyFormat == .word ? "旧版 Word · 只读，可转换为 DOCX 副本" : "此文档受保护或包含特殊结构，仅供阅读"
                    startPreview(.word)
                }
            default:
                let pdf = try LocalPDF(target)
                reset(to: target, editor: .pdf(pdf))
                if !pdf.canComment { message = "此 PDF 已加密、含签名栏或限制批注。可继续查看。" }
            }
            if inFullScreen { enterFullScreenLayout() }
        } catch {
            show(error, title: "打开失败", detail: target.lastPathComponent)
        }
    }

    private func reset(to target: URL?, editor: Editor?) {
        convertingLegacy = false
        exportID = UUID()
        exportTask?.cancel()
        exportTask = nil
        exportLayout?.cancel()
        exportLayout = nil
        exportingPDF = false
        sheetPDFData = nil
        sheetPreviewTask?.cancel()
        sheetPreviewTask = nil
        spreadsheetCalculation?.cancel()
        spreadsheetCalculation = nil
        calculationMessage = ""
        formulaIssues = []
        showingIssues = false
        previewID = UUID()
        previewWork?.cancel()
        layout?.cancel()
        layout = nil
        preview = nil
        previewMessage = ""
        previewBusy = false
        previewPaths = []
        past.removeAll()
        future.removeAll()
        stateID = UUID()
        savedID = stateID
        caret = 0
        lastTyping = .distantPast
        slideAssets.cancelAllOperations()
        assetRequest = UUID()
        slideOverview = false
        slideCanvas?.stop()
        slideCanvas = nil
        typingTarget = nil
        wordCanvas?.stop()
        wordCanvas = nil
        wordPageCount = 0
        exportWhenReady = false
        word = nil
        reviewFilter = ""
        reviewView = .final
        reviewItems = []
        wordPreviewData = nil
        slide = nil
        panels = Panels()
        beforeFocus = nil
        beforeFullScreen = nil
        showHeadings = false
        findText = ""
        resetFind()
        zoomPercent = 100
        gridZoomPercent = 100
        showSheetLayout = false
        self.url = target
        self.editor = editor
        sheet = nil
        selectionEnd = nil
        selectedRun = nil
        slideImages = [:]
        showSort = false
        showSheetFilter = false
        filterOptions = nil
        filterSelection = []
        filterQuery = ""
        index = 0
        columnStart = 1
        location = ""
        pdfPage = 1
        hasPDFSelection = false
        message = ""
        loadDraft("")
        fileChanged = false
        revision += 1
        window?.representedURL = target
        window?.title = target?.lastPathComponent ?? Workspace.appName
        reflectState()
    }

    func selectSheet(_ newIndex: Int) {
        guard index != newIndex, case .workbook(let workbook) = editor, workbook.sheets.indices.contains(newIndex) else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let next = try workbook.worksheet(newIndex)
            index = newIndex
            sheet = next
            if showSheetLayout { previewSheet(workbook) }
            columnStart = 1
            inspectCell(CellAddress(row: nextVisibleRow(from: 1, direction: 1),
                                        column: nextVisibleColumn(from: 1, direction: 1)))
            revision += 1
        } catch { show(error, title: "无法切换工作表") }
    }

    // Keep normal paging for oversized imported panes. Even at minimum zoom
    // every visible row/column uses at least five points in the native grid.
    static let pageWidth = 24
    private(set) var gridFreeze: SheetFreeze = .none

    private func updateGridFreeze() {
        guard let sheet, !sheet.frozen.isEmpty else { gridFreeze = .none; return }
        let freeze = sheet.frozen
        let screens = NSScreen.screens
        func fits(_ count: Int, _ span: CGFloat?, hidden: (Int) -> Bool) -> Bool {
            guard let span else { return count <= Self.pageWidth }
            let capacity = Int(span / 5)
            if count <= capacity { return true }
            var visible = 0
            for i in 1...count where !hidden(i) {
                visible += 1
                if visible > capacity { return false }
            }
            return true
        }
        let rows = fits(freeze.rows, screens.map { $0.frame.height }.max(), hidden: sheet.isHidden)
        let columns = fits(freeze.columns, screens.map { $0.frame.width }.max(), hidden: sheet.isColumnHidden)
        gridFreeze = SheetFreeze(rows: rows ? freeze.rows : 0, columns: columns ? freeze.columns : 0)
    }

    private func updateColumnPage(for column: Int) {
        let fixed = gridFreeze.columns
        guard column > fixed else { return }
        let start = (column - fixed - 1) / Self.pageWidth * Self.pageWidth + 1
        if columnStart != start { columnStart = start }
    }

    private func crossesColumnGap(_ range: ClosedRange<Int>) -> Bool {
        columnStart > 1 && range.lowerBound <= gridFreeze.columns && range.upperBound > gridFreeze.columns
    }

    private func inspectCell(_ newAddress: CellAddress) {
        guard let sheet else { return }
        let newAddress = sheet.mergedRange(at: newAddress)?.first ?? newAddress
        updateColumnPage(for: newAddress.column)
        selectionEnd = nil
        draftID = UUID()
        address = newAddress
        cellValue = sheet.value(newAddress)
        if let formula = cellValue.formula {
            loadDraft("=" + formula, kind: .formula)
        } else { loadDraft(cellValue.text, kind: cellValue.kind) }
    }

    func selectCell(_ newAddress: CellAddress) {
        let newAddress = sheet?.mergedRange(at: newAddress)?.first ?? newAddress
        if selectionEnd != nil { selectionEnd = nil }
        guard address != newAddress, sheet?.isHidden(newAddress.row) != true,
              sheet?.isColumnHidden(newAddress.column) != true else { return }
        do {
            try commit()
            guard sheet?.isHidden(newAddress.row) != true else { return }
            inspectCell(newAddress)
        } catch { show(error, title: "无法切换单元格") }
    }

    func extendSelection(to end: CellAddress) {
        guard !hasDraft, showingGrid else { return }
        if crossesColumnGap(GridSelection(address, end).columns) {
            message = "冻结列与当前列之间有未显示的列，请在同一列区间内拖选。"
            return
        }
        let next = end == address ? nil : end
        if next != selectionEnd { selectionEnd = next }
    }

    func typeInCell(_ text: String) {
        cancelFormatPainter()
        guard canEdit, showingGrid else { return }
        draftKind = text == baselineText ? baselineKind :
            (text.hasPrefix("=") || (text.isEmpty && cellValue.formula != nil) ? .formula : ClipboardGrid.kind(for: text))
        draftText = text
    }

    func finishCellEdit() -> Bool {
        do { try commit(); return true }
        catch { cursorWarning(error); return false }
    }

    func cancelCellEdit() {
        loadDraft(baselineText, kind: baselineKind)
        draftID = UUID()
        message = "已取消本次输入"
    }

    func jump(_ location: String) {
        guard let address = CellAddress(location.trimmingCharacters(in: .whitespacesAndNewlines)) else {
            show(OfficeError("请输入有效的单元格地址，例如 B12。"), title: "定位单元格")
            return
        }
        if sheet?.isHidden(address.row) == true || sheet?.isColumnHidden(address.column) == true {
            message = "该行或列已隐藏。"
        } else {
            selectCell(address)
        }
    }

    func nextVisibleRow(from start: Int, direction: Int) -> Int {
        var row = start
        while (1...CellAddress.maxRow).contains(row), sheet?.isHidden(row) == true { row += direction }
        return (1...CellAddress.maxRow).contains(row) ? row : address.row
    }

    func nextVisibleColumn(from start: Int, direction: Int) -> Int {
        var column = start
        while (1...CellAddress.maxColumn).contains(column), sheet?.isColumnHidden(column) == true { column += direction }
        return (1...CellAddress.maxColumn).contains(column) ? column : address.column
    }

    func toggleSheetLayout() {
        cancelFormatPainter()
        guard case .workbook = editor else { return }
        if showSheetLayout {
            showSheetLayout = false
            sheetPDFData = nil
            sheetPreviewTask?.cancel()
            sheetPreviewTask = nil
            previewID = UUID()
            preview = nil
            previewBusy = false
            return
        }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            showSheetLayout = true
            previewSheet(workbook)
        } catch { show(error, title: "无法打开工作表版式") }
    }

    @discardableResult
    func resizeSheetRow(_ row: Int, to height: CGFloat) -> Bool {
        guard case .workbook(let workbook) = editor else { return false }
        do {
            let before = capture()
            guard try workbook.resizeRow(row, to: height, sheet: index) else { return false }
            markChanged("已调整第 \(row) 行高度，按 ⌘S 保存", before: before)
            return true
        } catch {
            show(error, title: "无法调整行高")
            return false
        }
    }

    @discardableResult
    func resizeSheetColumn(_ column: Int, to width: CGFloat) -> Bool {
        guard case .workbook(let workbook) = editor else { return false }
        do {
            let before = capture()
            guard try workbook.resizeColumn(column, to: width, sheet: index) else { return false }
            markChanged("已调整 \(CellAddress.letters(column)) 列宽度，按 ⌘S 保存", before: before)
            return true
        } catch {
            show(error, title: "无法调整列宽")
            return false
        }
    }

    var selectedGridText: String {
        guard let sheet else { return "" }
        return sheet.gridDisplay(address, style: sheet.cellStyle(address)).text
    }

    var cellContentToCopy: String {
        if !canEdit, let formula = cellValue.formula, !formula.isEmpty { return "=" + formula }
        return canEdit ? draftText : selectedGridText
    }

    func copyCellContent() {
        let value = cellContentToCopy
        guard !value.isEmpty else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(value, forType: .string) { message = "已复制单元格内容" }
    }

    func copyCells(to clipboard: NSPasteboard = .general) {
        cancelFormatPainter()
        do {
            try commit()
            guard let sheet else { return }
            let block = try GridBlock(sheet: sheet, selection: selection)
            let text = block.plainText(in: sheet)
            clipboard.clearContents()
            guard clipboard.setString(text, forType: .string) else { throw OfficeError("无法写入剪贴板。") }
            copiedGrid = (clipboard.name, clipboard.changeCount, text, block)
            message = "已复制 \(selection.label) 的可见内容"
        } catch { show(error, title: "无法复制选区") }
    }

    func pasteCells(from clipboard: NSPasteboard = .general) {
        guard let input = clipboard.string(forType: .string), !input.isEmpty else {
            message = "请先复制要粘贴的表格或制表符分隔的文字。"
            return
        }
        do {
            if let copy = copiedGrid, copy.name == clipboard.name, copy.change == clipboard.changeCount, copy.text == input {
                try updateSelection(pasting: copy.block)
            } else {
                try updateSelection(pasting: GridBlock(text: input))
            }
        } catch { show(error, title: "无法批量粘贴") }
    }

    func clearCells() {
        do { try updateSelection(pasting: nil) }
        catch { show(error, title: "无法清空选区") }
    }

    func freezeAtSelection() {
        let target = SheetFreeze(before: address)
        if !target.isEmpty { setFreeze(target) }
    }

    func setFreeze(_ options: SheetFreeze) {
        guard showingGrid else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let before = capture()
            guard try workbook.freeze(options, sheet: index) else { return }
            updateGridFreeze()
            updateColumnPage(for: address.column)
            sheetScrollRequest += 1
            let text = options.isEmpty ? "已取消冻结" : "已冻结" + options.summary
            markChanged(text + "，按 ⌘S 保存", before: before)
        } catch { cursorWarning(error) }
    }

    func mergeCells(unmerge: Bool = false) {
        guard showingGrid else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let area = selection
            let before = capture()
            if unmerge {
                let count = try workbook.unmerge(area, sheet: index)
                guard count > 0 else { return }
                inspectCell(area.first)
                markChanged("已取消 \(count) 处合并，按 ⌘S 保存", before: before)
            } else {
                try workbook.merge(area, sheet: index)
                inspectCell(area.first)
                markChanged("已合并 \(area.label)，按 ⌘S 保存", before: before)
            }
        } catch { cursorWarning(error) }
    }

    func cancelFormatPainter() {
        if formatPainter != nil { formatPainter = nil }
    }

    func toggleFormatPainter(continuous: Bool = false) {
        if formatPainter != nil {
            if continuous { formatPainter?.continuous = true }
            else { cancelFormatPainter() }
            return
        }
        guard showingGrid, sheet?.canResize == true else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let pattern = try workbook.copyFormat(selection, sheet: index)
            formatPainter = FormatPainter(pattern: pattern, continuous: continuous)
        } catch { cursorWarning(error) }
    }

    func paintSelection() {
        guard let painter = formatPainter, showingGrid, !hasDraft else { return }
        if !painter.continuous { cancelFormatPainter() }
        do {
            let area = try painter.pattern.destination(selection)
            guard !crossesColumnGap(area.columns) else { throw OfficeError("格式刷不能跨过未显示的列。") }
            guard case .workbook(let workbook) = editor else { return }
            let before = capture()
            let count = try workbook.format(area, sheet: index, change: .paint(painter.pattern))
            if !selection.multiple && area.multiple {
                extendSelection(to: CellAddress(row: area.rows.upperBound, column: area.columns.upperBound))
            }
            if count > 0 {
                markChanged("已刷入 \(count) 个单元格的格式，按 ⌘S 保存", before: before, painting: true)
            } else { message = "目标区域的格式没有变化" }
        } catch {
            cancelFormatPainter()
            cursorWarning(error)
        }
    }

    func formatCells(_ change: SheetFormat) {
        cancelFormatPainter()
        guard showingGrid else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let before = capture()
            let count = try workbook.format(selection, sheet: index, change: change)
            if count > 0 { markChanged("已调整 \(count) 个可见单元格的格式，按 ⌘S 保存", before: before) }
        } catch { cursorWarning(error) }
    }

    func fillCells(_ fill: GridFill, repeatOnly: Bool = false) {
        guard showingGrid, selection == fill.source else { return }
        if crossesColumnGap(fill.combined.columns) {
            message = "填充范围不能跨过未显示的列。"
            return
        }
        do {
            try commit()
            guard let sheet else { return }
            try updateSelection(pasting: fill.block(in: sheet, repeatOnly: repeatOnly), fill: fill)
        } catch { cursorWarning(error) }
    }

    private func updateSelection(pasting block: GridBlock?, fill: GridFill? = nil) throws {
        guard showingGrid else { return }
        try commit()
        guard case .workbook(let workbook) = editor else { return }
        let before = capture()
        let end = selectionEnd
        let staged = block?.hasFormulas == true
        let book = try staged ? Workbook(package: OfficePackage(base: workbook.package, parts: before.parts)) : workbook
        let target = fill?.destination ?? selection
        let count = try book.updateCells(target, pasting: block, sheet: index)
        guard count > 0 else { message = "选区已为空"; return }
        if staged, let block {
            var targets: [CellAddress] = []
            try block.forEachTarget(in: target) { if $1.kind == .formula { targets.append($0) } }
            try acceptFormulas(in: book, at: targets)
        }
        if let range = fill?.combined {
            inspectCell(CellAddress(row: range.rows.lowerBound, column: range.columns.lowerBound))
            selectionEnd = CellAddress(row: range.rows.upperBound, column: range.columns.upperBound)
        } else {
            inspectCell(address)
            selectionEnd = end
        }
        let action = fill != nil ? "填充" : (block == nil ? "清空" : "粘贴")
        markChanged("已\(action) \(count) 个单元格，按 ⌘S 保存", before: before)
        if !staged { recalculate(book) }
    }

    func openSheetFilter() {
        do {
            try commit()
            guard let sheet else { return }
            let options = try sheet.options(for: address)
            filterOptions = options
            filterSelection = options.selected
            filterQuery = ""
            showSheetFilter = true
        } catch { show(error, title: "无法筛选此列") }
    }

    func applySheetFilter() {
        guard let options = filterOptions, case .workbook(let workbook) = editor else { return }
        do {
            let before = capture()
            try workbook.filter(options, values: filterSelection, sheet: index)
            selectionEnd = nil
            showSheetFilter = false
            if let sheet, sheet.isHidden(address.row) {
                inspectCell(CellAddress(row: options.range.first.row, column: options.column))
            }
            markChanged("已更新筛选，按 ⌘S 保存", before: before)
            recalculate(workbook)
        } catch { show(error, title: "无法应用筛选") }
    }

    func clearSheetFilter() {
        guard case .workbook = editor else { return }
        do {
            try commit()
            guard case .workbook(let workbook) = editor else { return }
            let before = capture()
            try workbook.clearFilters(sheet: index)
            selectionEnd = nil
            showSheetFilter = false
            markChanged("已清除筛选，按 ⌘S 保存", before: before)
            recalculate(workbook)
        } catch { show(error, title: "无法清除筛选") }
    }

    private func markChanged(_ status: String, before: HistoryItem?, painting: Bool = false) {
        if !painting { cancelFormatPainter() }
        if let before { past.append(before) }
        future.removeAll()
        discarded = nil
        lastTyping = .distantPast
        stateID = UUID()
        trimHistory()
        fileChanged = true
        revision += 1
        if lastQuery != nil, officeSearchScope != nil { resetFind() }
        message = status
    }

    @Published private(set) var slideCanvas: SlideCanvas?
    private var typingTarget: String?

    func slideLoading(_ busy: Bool) { previewBusy = busy }
    func slideZoom(_ value: Int) { if zoomPercent != value { zoomPercent = value } }

    func slideFailed() {
        guard let canvas = slideCanvas, case .presentation(let deck) = editor else { return }
        canvas.stop()
        slideOverview = false
        slideCanvas = nil
        message = "直接编辑暂不可用，可用右侧列表修改文字。"
        startPreview(.slides, snapshot: deck.previewSnapshot)
    }

    private func repaintSlide(_ deck: Presentation) {
        if let canvas = slideCanvas { canvas.show(reload: true) }
        else { startPreview(.slides, snapshot: deck.previewSnapshot) }
    }

    func selectObject(_ id: String) {
        guard !hasDraft, let item = slide?.pageObjects.first(where: { $0.id == id }) else { return }
        if let run = item.paragraphs.lazy.compactMap({ $0.first }).first { inspectRun(run) }
    }

    func transformObject(_ id: String, from old: [Int], to next: [Int]) throws {
        guard case .presentation(let deck) = editor, old != next else { return }
        let before = capture()
        try deck.setFrame(slide: index, id: id, from: old, to: next)
        markChanged(old.suffix(2) == next.suffix(2) ? "已移动对象，按 ⌘S 保存" : "已调整大小，按 ⌘S 保存", before: before)
    }

    func typeSlide(_ id: String, paragraph: Int, original: String, range: NSRange, replacement: String) throws {
        guard case .presentation(let deck) = editor, !hasDraft else { throw OfficeError("请先应用右侧的文字修改。") }
        let target = "\(index):\(id):\(paragraph)"
        let now = Date()
        let group = target == typingTarget && stateID != savedID && now.timeIntervalSince(lastTyping) < 1.2 &&
            (range.location == caret || NSMaxRange(range) == caret) && range.length <= 1 && replacement.utf16.count <= 2
        let before = group ? nil : capture()
        let run = try deck.type(slide: index, id: id, paragraph: paragraph, original: original,
                                range: range, replacement: replacement)
        inspectRun(run)
        markChanged("已修改幻灯片文字，按 ⌘S 保存", before: before)
        lastTyping = now
        typingTarget = target
        caret = range.location + replacement.utf16.count
    }

    @Published private(set) var slideOverview = false
    @Published var showSlideProgress = false
    @Published private(set) var overviewIndex = 0
    var overviewColumns = 1

    var canShowSlides: Bool {
        guard case .presentation = editor else { return false }
        return slideOverview || (!previewBusy && (slideCanvas != nil || preview != nil))
    }

    func toggleSlideOverview() {
        guard canShowSlides else { return }
        if slideOverview {
            slideOverview = false
            slideCanvas?.overview(nil)
        } else {
            do { try commit() } catch { show(error, title: "无法应用当前修改"); return }
            window?.makeFirstResponder(nil)
            overviewIndex = index
            overviewColumns = 1
            slideOverview = true
            slideCanvas?.overview(index)
        }
    }

    @discardableResult
    func slideKey(_ key: String) -> Bool {
        guard case .presentation(let deck) = editor else { return false }
        if slideOverview {
            switch key {
            case "Escape": toggleSlideOverview(); return true
            case "Enter": selectSlide(overviewIndex); return true
            default: break
            }
        }
        let delta: Int
        switch key {
        case "ArrowLeft", "PageUp": delta = -1
        case "ArrowRight", "PageDown": delta = 1
        case "ArrowUp": delta = slideOverview ? -overviewColumns : -1
        case "ArrowDown": delta = slideOverview ? overviewColumns : 1
        default: return false
        }
        if slideOverview {
            let target = overviewIndex + delta
            if deck.paths.indices.contains(target) {
                overviewIndex = target
                slideCanvas?.overview(target)
            }
        } else {
            selectSlide(index + delta)
        }
        return true
    }

    func selectSlide(_ newIndex: Int) {
        if slideOverview { toggleSlideOverview() }
        guard index != newIndex, case .presentation(let presentation) = editor,
              presentation.paths.indices.contains(newIndex) else { return }
        do {
            try commit()
            let next = try presentation.slide(newIndex)
            index = newIndex
            slide = next
            inspectRun(next.runs.isEmpty ? nil : 0)
            updateSlideImages(presentation)
            slideCanvas?.show()
        } catch { show(error, title: "无法切换幻灯片") }
    }

    func moveSlide(_ step: Int) {
        guard case .presentation(let presentation) = editor, presentation.paths.indices.contains(index + step) else { return }
        do {
            try commit()
            let before = capture()
            try presentation.move(from: index, to: index + step)
            index += step
            if previewBusy { slideCanvas?.show(reload: true) }
            else { slideCanvas?.changed() }
            markChanged("已调整页序，按 ⌘S 保存", before: before)
        } catch { show(error, title: "无法调整页序") }
    }

    private let slideAssets: OperationQueue = {
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private var assetRequest = UUID()

    private func updateSlideImages(_ presentation: Presentation) {
        let request = UUID()
        assetRequest = request
        if !slideImages.isEmpty { slideImages = [:] }
        presentation.prepareSlideAssets(at: index, inspector: panels.inspector, queue: slideAssets) { [weak self] images in
            DispatchQueue.main.async {
                guard let self, self.assetRequest == request else { return }
                self.slideImages = images.mapValues { NSImage(cgImage: $0, size: .zero) }
            }
        }
    }

    func replaceSlideImage(_ picture: Int) {
        guard case .presentation(let presentation) = editor else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]
        panel.directoryURL = url?.deletingLastPathComponent()
        panel.prompt = "换图"
        guard panel.runModal() == .OK, let source = panel.url else { return }
        do {
            try commit()
            let image = try SlideImage(source)
            let before = capture()
            try presentation.replaceImage(slide: index, picture: picture, with: image)
            updateSlideImages(presentation)
            markChanged("已更换图片，按 ⌘S 保存", before: before)
            repaintSlide(presentation)
        } catch { show(error, title: "无法更换图片") }
    }

    private func inspectRun(_ run: Int?) {
        selectedRun = run
        loadDraft(run.flatMap { slide?.runs[$0].text } ?? "")
    }

    func selectRun(_ run: Int) {
        guard run != selectedRun else { slideCanvas?.highlight(run); return }
        do {
            try commit()
            inspectRun(run)
            slideCanvas?.highlight(run)
        } catch { show(error, title: "无法切换文字片段") }
    }

    private func loadDraft(_ text: String, kind: CellKind = .text) {
        discarded = nil
        baselineText = text
        baselineKind = kind
        draftText = text
        draftKind = kind
        reflectState()
    }

    func applyDraft() {
        do { try commit() }
        catch { show(error, title: "无法应用编辑") }
    }

    private func commit() throws {
        guard hasDraft else { return }
        let before = capture()
        var validated = false
        switch editor {
        case .workbook(let workbook):
            if draftKind == .formula && !draftText.isEmpty {
                // A failed parse or unsupported function must not replace a working formula.
                let next = try Workbook(package: OfficePackage(base: workbook.package, parts: before.parts))
                try next.edit(address, sheet: index, text: draftText, kind: .formula)
                try acceptFormulas(in: next, at: [address])
                validated = true
            } else {
                try workbook.edit(address, sheet: index, text: draftText, kind: draftKind, replaceFormula: true)
            }
            inspectCell(address)
        case .presentation(let presentation):
            guard let selectedRun else { return }
            try presentation.edit(slide: index, run: selectedRun, text: draftText)
        default:
            return
        }
        baselineText = draftText
        baselineKind = draftKind
        markChanged("有未保存的更改", before: before)
        if !validated, case .workbook(let workbook) = editor { recalculate(workbook) }
        if case .presentation(let presentation) = editor {
            repaintSlide(presentation)
        }
    }

    private func acceptFormulas(in next: Workbook, at addresses: [CellAddress]) throws {
        let request = spreadsheetCalculator.start(next.package.snapshot(updating: next.previewParts)) { _ in }
        request.waitUntilFinished()
        guard let result = try request.result?.get(), let update = result[next.sheets[index].path] else {
            throw OfficeError("未取得公式计算结果。")
        }
        let edited = Set(addresses)
        if let issue = update.issues.first(where: { $0.keep && edited.contains($0.address) }) {
            throw OfficeError(issue.id + " · " + issue.reason)
        }
        guard addresses.allSatisfy({ update.values[$0] != nil }) else {
            throw OfficeError("无法计算该公式，请检查引用和函数。")
        }
        try next.applyCalculation(result)
        let grid = try next.worksheet(index)
        spreadsheetCalculation?.cancel()
        spreadsheetCalculation = nil
        sheet = grid
        editor = .workbook(next)
        reportCalculation(result, book: next)
    }

    private func reportCalculation(_ result: SpreadsheetCalculation.Updates, book: Workbook, manual: Bool = false) {
        formulaIssues = book.allSheets.flatMap { sheet in
            (result[sheet.path]?.issues ?? []).sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        }
        if result.isEmpty { calculationMessage = manual ? "工作簿没有公式" : "" }
        else { calculationMessage = formulaIssues.isEmpty ? "公式已离线重算" : "其余公式已重算" }
    }

    var selectedFormulaIssue: FormulaIssue? {
        guard case .workbook(let book) = editor, book.sheets.indices.contains(index) else { return nil }
        let name = book.sheets[index].name
        return formulaIssues.first { $0.sheet == name && $0.address == address }
    }

    func selectFormulaIssue(_ issue: FormulaIssue) {
        guard case .workbook(let book) = editor else { return }
        guard let target = book.sheets.firstIndex(where: { $0.name == issue.sheet }) else {
            message = "\(issue.id) 位于隐藏的工作表中。"
            return
        }
        if showSheetLayout { toggleSheetLayout() }
        selectSheet(target)
        guard index == target else { return }
        if sheet?.isHidden(issue.row) == true || sheet?.isColumnHidden(issue.column) == true {
            message = "\(issue.id) 所在的行或列已隐藏，请先检查筛选或隐藏设置。"
            return
        }
        selectCell(issue.address)
        if address == issue.address { sheetScrollRequest += 1 }
    }

    var canRefreshFormulas: Bool {
        guard case .workbook(let book) = editor else { return false }
        return !book.package.signed && spreadsheetCalculation == nil
    }

    func refreshFormulas() {
        guard canRefreshFormulas else { return }
        do {
            try commit()
            guard case .workbook(let book) = editor, spreadsheetCalculation == nil else { return }
            recalculate(book)
            manualCalculation = spreadsheetCalculation
        } catch { cursorWarning(error) }
    }

    private func recalculate(_ workbook: Workbook) {
        spreadsheetCalculation?.cancel()
        calculationMessage = "正在离线重算公式…"
        spreadsheetCalculation = spreadsheetCalculator.start(workbook.package.snapshot(updating: workbook.previewParts)) {
            [weak self, weak workbook] request in
            if let workbook { self?.completeCalculation(request, workbook: workbook) }
        }
    }

    private func completeCalculation(_ request: SpreadsheetCalculation, workbook: Workbook) {
        guard request === spreadsheetCalculation, case .workbook(let current) = editor, current === workbook else { return }
        spreadsheetCalculation = nil
        defer { if showSheetLayout { previewSheet(workbook) } }
        do {
            let result = try request.result?.get() ?? [:]
            let manual = request === manualCalculation
            let before = manual ? capture() : nil
            let changed = try workbook.applyCalculation(result)
            if manual && changed { markChanged("公式结果已更新，按 ⌘S 保存", before: before) }
            reportCalculation(result, book: workbook, manual: manual)
            if !result.isEmpty {
                if !hasDraft, let sheet { cellValue = sheet.value(address) }
                revision += 1
                if lastQuery != nil { resetFind() }
            }
        } catch {
            formulaIssues = []
            calculationMessage = "公式未更新 · \(error.localizedDescription)"
        }
    }

    @discardableResult
    func save() -> Bool {
        do {
            try commit()
            // Manual calculation can change cached results even without an edit.
            if case .workbook(let workbook) = editor, let request = spreadsheetCalculation {
                request.waitUntilFinished()
                completeCalculation(request, workbook: workbook)
            }
            guard fileChanged else { return true }
            switch editor {
            case .workbook(let workbook):
                try preserveHistory()
                try workbook.save()
                if showSheetLayout && preview == nil { previewSheet(workbook) }
            case .presentation(let presentation):
                try preserveHistory()
                try presentation.save()
                if slideCanvas == nil { startPreview(.slides) }
                else if previewBusy { slideCanvas?.show(reload: true) }
            case .pdf(let pdf): try pdf.save()
            case .word:
                try preserveHistory()
                try word?.save()
                if wordCanvas == nil { startPreview(.word) }
            case .quickLook, nil: return true
            }
            savedID = stateID
            lastTyping = .distantPast
            fileChanged = false
            message = "已保存到原文件"
            return true
        } catch {
            show(error, title: "保存失败")
            return false
        }
    }

    func finishCurrent() -> Bool {
        guard isDirty else { return true }
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "要保存“\(url?.lastPathComponent ?? "")”的更改吗？"
        alert.informativeText = "保存会更新磁盘上的原文件。"
        alert.addButton(withTitle: "保存")
        alert.addButton(withTitle: "取消")
        let discard = alert.addButton(withTitle: "不保存")
        discard.hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn: return save()
        case .alertThirdButtonReturn: return true
        default: return false
        }
    }

    func closeFile() {
        if finishCurrent() { closeFileWithoutPrompt() }
    }

    func closeFileWithoutPrompt() { reset(to: nil, editor: nil) }

    private func reflectState() { window?.isDocumentEdited = isDirty }

    private enum PreviewFormat { case word, slides }

    private func startPreview(_ format: PreviewFormat, snapshot: OfficePackage.Snapshot? = nil,
                              exportMode: ReviewView? = nil) {
        guard let url else { return }
        let paths: [String]
        if case .presentation(let presentation) = editor {
            paths = presentation.paths
        } else {
            paths = []
        }
        let id = UUID()
        previewID = id
        previewWork?.cancel()
        layout?.cancel()
        layout = nil
        previewBusy = true
        if format == .word && wordCanvas == nil {
            wordPreviewData = nil
            hasPDFSelection = false
            pdfView?.clearSelection()
        }
        if preview == nil { previewMessage = "正在生成版面预览…" }
        let complete: (Result<Data, Error>) -> Void = { [weak self] result in
            guard let self, self.previewID == id else { return }
            self.layout = nil
            self.previewWork = nil
            self.previewBusy = false
            do {
                let data = try result.get()
                guard let document = PDFDocument(data: data), document.pageCount > 0,
                      format != .slides || document.pageCount == paths.count else {
                    throw OfficeError("无法读取完整的版面预览。")
                }
                if let exportMode {
                    self.writeWordPDF(data, mode: exportMode)
                    return
                }
                self.previewPaths = paths
                self.preview = document
                if format == .word {
                    self.wordPreviewData = data
                    if self.wordCanvas == nil { self.resetFind() }
                    if self.exportWhenReady {
                        self.exportWhenReady = false
                        self.exportWordPDF()
                    }
                }
                self.previewMessage = ""
            } catch {
                self.preview = nil
                self.previewMessage = error.localizedDescription
                if self.wordCanvas != nil {
                    self.exportWhenReady = false
                    self.message = error.localizedDescription
                }
            }
        }
        let mode = exportMode ?? reviewView
        let item = DispatchWorkItem { [weak self] in
            let result = Result { try OfficeLayout.Input(url, snapshot: snapshot, review:mode) }
            DispatchQueue.main.async {
                guard let self, self.previewID == id else { return }
                switch result {
                case .success(let input):
                    let layout = OfficeLayout()
                    self.layout = layout
                    layout.render(input, completion: complete)
                case .failure(let error): complete(.failure(error))
                }
            }
        }
        previewWork = item
        previewQueue.async(execute: item)
    }

    private func previewSheet(_ workbook: Workbook) {
        sheetPDFData = nil
        sheetPreviewTask?.cancel()
        let id = UUID()
        previewID = id
        preview = nil
        pdfPage = 1
        previewBusy = true
        guard spreadsheetCalculation == nil else {
            previewMessage = "正在等待公式重算…"
            return
        }
        previewMessage = "正在生成工作表版式…"
        let path = workbook.sheets[index].path
        let snapshot = workbook.package.snapshot(updating: workbook.previewParts)
        sheetPreviewTask = Task.detached(priority: .userInitiated) { [weak self] in
            let result = Result { try SheetPreview.render(snapshot, path: path) }
            guard !Task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.previewID == id, self.showSheetLayout else { return }
                self.sheetPreviewTask = nil
                self.previewBusy = false
                do {
                    let bytes = try result.get()
                    guard let doc = PDFDocument(data: bytes), doc.pageCount > 0 else {
                        throw OfficeError("工作表版式生成失败。")
                    }
                    self.sheetPDFData = bytes
                    self.preview = doc
                    self.previewMessage = ""
                } catch {
                    self.previewMessage = error.localizedDescription
                }
            }
        }
    }

    func updatePDFNavigation(_ view: DocumentPDFView) {
        guard view === pdfView, let document = canvasDocument, view.document === document else { return }
        let percent = Int((view.scaleFactor * 100).rounded())
        if zoomPercent != percent { zoomPercent = percent }
        guard readablePDF === document else { return }
        if let page = view.currentPage {
            let displayedPage = document.index(for: page) + 1
            if pdfPage != displayedPage { pdfPage = displayedPage }
        }
        let selected = !(view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        if hasPDFSelection != selected { hasPDFSelection = selected }
    }

    func changeZoom(_ direction: Int) {
        let factor = direction > 0 ? 1.2 : 1 / 1.2
        setZoom(Int((Double(displayedZoom) * factor).rounded()))
    }

    func setZoom(_ percent: Int) {
        if let slideCanvas {
            zoomPercent = max(10, min(500, percent))
            slideCanvas.zoom(.manual, percent: zoomPercent)
        } else if let wordCanvas {
            zoomPercent = max(10, min(500, percent))
            wordCanvas.zoom(zoomPercent)
        } else if showingGrid {
            let clamped = max(25, min(300, percent))
            if gridZoomPercent != clamped { gridZoomPercent = clamped }
        } else if let document = canvasDocument, let view = pdfView, view.document === document {
            view.setScale(CGFloat(percent) / 100)
            updatePDFNavigation(view)
        }
    }

    func fitZoom(_ zoom: PageZoom) {
        if zoom == .manual {
            setZoom(100)
        } else if let slideCanvas {
            slideCanvas.zoom(zoom)
        } else if let wordCanvas {
            wordCanvas.fitPage(zoom)
        } else if let document = canvasDocument, let view = pdfView, view.document === document {
            view.fit(zoom)
            updatePDFNavigation(view)
        }
    }

    var officeSearchScope: String? {
        switch editor {
        case .workbook: return "搜索工作簿内可见的单元格"
        case .presentation: return "搜索全部幻灯片的文字"
        default: return nil
        }
    }

    var canSearch: Bool { officeSearchScope != nil || readablePDF != nil || wordCanvas != nil }
    var hasSearched: Bool { lastQuery != nil }

    var workbookFindHits: [DocumentSearchHit] {
        guard case .workbook = editor, showFind, !findScanning else { return [] }
        return officeHits
    }

    func openFind() {
        if slideOverview { toggleSlideOverview() }
        cancelFormatPainter()
        guard canSearch else { return }
        panels.find = true
        panels.results = true
        findFocusRequest += 1
    }

    func closeFind() {
        wordCanvas?.find("", 1)
        panels.find = false
        panels.results = false
        if readablePDF != nil { pdfView?.clearSelection() }
        resetFind()
    }

    private func resetFind() {
        searchRequest = UUID()
        found = []
        officeHits = []
        lastQuery = nil
        searchedDocument = nil
        findPosition = 0
        findCount = 0
        findScanning = false
        findTruncated = false
        findSkippedPart = false
        findHit = nil
    }

    func find(_ direction: Int = 1) {
        let query = findText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSearch, !query.isEmpty else {
            if readablePDF != nil { pdfView?.clearSelection() }
            resetFind()
            return
        }
        if let wordCanvas { wordCanvas.find(query, direction) }
        else if officeSearchScope != nil {
            searchOffice(query, direction: direction)
        } else if let document = readablePDF, let view = pdfView, view.document === document {
            if lastQuery != query || searchedDocument !== document {
                searchedDocument = document
                lastQuery = query
                if case .word = editor {
                    found = WordPreviewText.find(query, in: document)
                } else {
                    found = document.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
                }
                findCount = found.count
                findPosition = 0
            }
            guard !found.isEmpty else {
                view.clearSelection()
                return
            }
            let next = nextMatchIndex(direction)
            findPosition = next + 1
            let hit = found[next]
            view.setCurrentSelection(hit, animate: true)
            view.go(to: hit)
        }
    }

    private func nextMatchIndex(_ direction: Int) -> Int {
        if findPosition == 0 {
            return direction > 0 ? 0 : findCount - 1
        }
        return (findPosition + direction - 1 + findCount) % findCount
    }

    private func searchOffice(_ query: String, direction: Int) {
        guard !findScanning else { return }
        do { try commit() }
        catch { show(error, title: "查找前无法应用当前编辑"); return }

        if lastQuery == query {
            revealOfficeMatch(direction)
            return
        }
        let parts: Range<Int>
        let maxHits: Int?
        let searchPart: (Int, Int) throws -> [DocumentSearchHit]
        switch editor {
        case .workbook(let workbook):
            parts = workbook.sheets.indices
            maxHits = nil
            searchPart = { try workbook.search(query, in: $0, limit: $1) }
        case .presentation(let presentation):
            parts = presentation.paths.indices
            maxHits = 1_000
            searchPart = { try presentation.search(query, in: $0, limit: $1) }
        default:
            return
        }

        resetFind()
        lastQuery = query
        findScanning = true
        let request = searchRequest
        func scan(_ part: Int) {
            guard searchRequest == request else { return }
            let remaining = maxHits.map { $0 + 1 - officeHits.count } ?? Int.max
            if parts.contains(part), remaining > 0 {
                do {
                    officeHits.append(contentsOf: try searchPart(part, remaining))
                } catch {
                    findSkippedPart = true
                }
                DispatchQueue.main.async { scan(part + 1) }
            } else {
                if let maxHits, officeHits.count > maxHits {
                    findTruncated = true
                    officeHits.removeLast()
                }
                findCount = officeHits.count
                findScanning = false
                revealOfficeMatch(direction)
            }
        }
        DispatchQueue.main.async { scan(parts.lowerBound) }
    }

    private func revealOfficeMatch(_ direction: Int) {
        guard !officeHits.isEmpty else { return }
        revealOfficeMatch(at: nextMatchIndex(direction))
    }

    func selectWorkbookMatch(at offset: Int) {
        guard case .workbook = editor, showFind, !findScanning else { return }
        revealOfficeMatch(at: offset)
    }

    private func revealOfficeMatch(at offset: Int) {
        guard officeHits.indices.contains(offset) else { return }
        let request = searchRequest
        let hit = officeHits[offset]
        switch hit.location {
        case .cell(let sheetIndex, let cell):
            if showSheetLayout { toggleSheetLayout() }
            selectSheet(sheetIndex)
            guard index == sheetIndex else { return }
            selectCell(cell)
            guard address == cell else { return }
            sheetScrollRequest += 1
        case .slide(let slideIndex, let run):
            selectSlide(slideIndex)
            guard index == slideIndex else { return }
            if let run { selectRun(run) }
        }
        guard searchRequest == request else { return }
        findPosition = offset + 1
        findHit = hit
    }

    struct DocumentHeading: Identifiable {
        let id: Int
        let level: Int
        let title: String
        let destination: PDFDestination
    }

    func headings(in document: PDFDocument?) -> [DocumentHeading] {
        guard let root = document?.outlineRoot else { return [] }
        var result: [DocumentHeading] = []
        func collect(_ outline: PDFOutline, level: Int) {
            for index in 0..<outline.numberOfChildren {
                guard let child = outline.child(at: index) else { continue }
                if let title = child.label,
                   let destination = child.destination ?? (child.action as? PDFActionGoTo)?.destination {
                    result.append(DocumentHeading(id: result.count, level: level, title: title, destination: destination))
                }
                collect(child, level: level + 1)
            }
        }
        collect(root, level: 0)
        return result
    }

    @Published private(set) var exportingPDF = false
    private var exportTask: Task<Void, Never>?
    private var exportLayout: OfficeLayout?
    private var exportID = UUID()
    private var sheetPDFData: Data?

    var exportTitle: String {
        switch editor {
        case .workbook: return "导出当前工作表为 PDF…"
        case .presentation: return "导出全部幻灯片为 PDF…"
        case .word: return "导出正文 PDF…"
        default: return "导出 PDF…"
        }
    }

    var canExportPDF: Bool {
        guard !exportingPDF, !isDirty, !previewBusy else { return false }
        switch editor {
        case .workbook(let book): return book.sheets.indices.contains(index) && spreadsheetCalculation == nil
        case .presentation(let deck): return !deck.paths.isEmpty
        case .word: return canExportWordPDF
        default: return false
        }
    }

    func exportPDF() {
        guard canExportPDF else { return }
        if case .word = editor { exportWordPDF(.final); return }
        var suffix = ""
        if case .workbook(let book) = editor {
            let name = book.sheets[index].name
            suffix = "-" + name.replacingOccurrences(of:"/",with:"-").replacingOccurrences(of:":",with:"-")
        }
        generatePDF { [weak self] result in
            guard let self else { return }
            switch result {
            case .success(let data): self.writePDF(data, suffix:suffix)
            case .failure(let error): self.show(error, title:"导出失败")
            }
        }
    }

    // Keep export independent of navigation and slide gestures. A completed
    // job must still belong to the same window, saved version and sheet.
    func generatePDF(_ completion: @escaping (Result<Data,Error>) -> Void) {
        guard canExportPDF, let url else { return }
        let id = UUID(), state = stateID, sheetIndex = sheet == nil ? nil : index
        let snapshot: OfficePackage.Snapshot
        let path: String?
        switch editor {
        case .workbook(let book):
            if showSheetLayout, preview != nil, let data = sheetPDFData {
                completion(.success(data))
                return
            }
            snapshot = book.package.snapshot(updating:book.previewParts)
            path = book.sheets[index].path
        case .presentation(let deck):
            snapshot = deck.previewSnapshot
            path = nil
        default: return
        }
        exportID = id
        exportingPDF = true
        let finish: (Result<Data,Error>) -> Void = { [weak self] result in
            guard let self, self.exportID == id else { return }
            self.exportTask = nil
            self.exportLayout = nil
            self.exportingPDF = false
            guard self.stateID == state, !self.isDirty, sheetIndex == nil || sheetIndex == self.index else {
                self.message = "文档或工作表已更改，请重新导出。"
                return
            }
            completion(result)
        }
        exportTask = Task.detached(priority:.userInitiated) { [weak self] in
            do {
                if let path {
                    let data = try SheetPreview.render(snapshot,path:path)
                    try Task.checkCancellation()
                    await MainActor.run { finish(.success(data)) }
                } else {
                    let input = try OfficeLayout.Input(url,snapshot:snapshot)
                    try Task.checkCancellation()
                    await MainActor.run { [weak self] in
                        guard let self, self.exportID == id else { return }
                        let renderer = OfficeLayout()
                        self.exportLayout = renderer
                        renderer.render(input,completion:finish)
                    }
                }
            } catch {
                await MainActor.run { finish(.failure(error)) }
            }
        }
    }

    var canExportWordPDF: Bool { (wordPreviewData != nil || wordCanvas != nil) && !isDirty && !previewBusy }

    func exportWordPDF(_ mode: ReviewView? = nil) {
        guard canExportWordPDF else { return }
        if let mode, mode != reviewView, let word, wordCanvas != nil {
            exportWhenReady = false
            startPreview(.word, snapshot: word.previewSnapshot, exportMode: mode)
            return
        }
        if wordCanvas != nil && wordPreviewData == nil {
            exportWhenReady = true
            startPreview(.word, snapshot: word?.previewSnapshot)
            return
        }
        if let data = wordPreviewData { writeWordPDF(data, mode: reviewView) }
    }

    private func writeWordPDF(_ data: Data, mode: ReviewView) {
        writePDF(data, suffix: reviewItems.isEmpty ? "" : "-" + mode.rawValue)
    }

    private func writePDF(_ data: Data, suffix: String) {
        guard !isDirty, let url else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + suffix + ".pdf"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try data.write(to: destination, options: .atomic)
            message = "已导出 PDF"
        } catch { show(error, title: "导出失败") }
    }

    func editWordSelection(_ format: WordDocument.Format? = nil, askForSize: Bool = false) {
        if let canvas = wordCanvas, let word {
            var choice = format
            if askForSize {
                let alert = NSAlert()
                alert.messageText = "设置选中文字的字号"
                let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 26))
                field.placeholderString = "字号（6–144 磅）"
                alert.accessoryView = field
                alert.window.initialFirstResponder = field
                alert.addButton(withTitle: "应用")
                alert.addButton(withTitle: "取消")
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                choice = .size(field.integerValue)
            }
            guard let choice else { return }
            do {
                let before = capture()
                caret = try canvas.format(choice)
                invalidateWordPDF()
                markChanged("已更新文字格式，按 ⌘S 保存", before: before)
                canvas.redraw(word, caret: caret)
            } catch { show(error, title: "无法修改选中文字") }
            return
        }
        guard canModifyWordSelection, let url, let view = pdfView,
              let selected = view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else { return }
        do {
            let current = try word ?? WordDocument(url)
            word = current
            let query = WordPreviewText.normalize(selected)
                .replacingOccurrences(of: #"(?<=[\p{Han}])\s*\R\s*(?=[\p{Han}])"#, with: "", options: .regularExpression)
                .replacingOccurrences(of: #"\s*\R\s*"#, with: " ", options: .regularExpression)
            let matches = current.selections(matching: query, allowMixedStyles: format != nil || askForSize)
            guard !matches.isEmpty else {
                throw OfficeError("请选取同一段内的正文。页眉、批注、字段和部分混合样式选区无法定位。")
            }
            guard matches.count <= 60 else { throw OfficeError("匹配位置过多，请选中更长的文字。") }
            let directMatches = view.document.map { WordPreviewText.find(query, in: $0).count } ?? 1
            let needsChoice = matches.count != 1 || directMatches > 1
            let alert = NSAlert()
            alert.messageText = askForSize ? "设置选中文字的字号" : format == nil ? "修改选中文字" : "确认要设置格式的位置"
            alert.informativeText = needsChoice ? "预览中可能有相同文字，请确认正文中的目标位置。" : matches[0].context
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            let options = NSPopUpButton(frame: .zero, pullsDown: false)
            if needsChoice {
                for (position, match) in matches.enumerated() {
                    options.addItem(withTitle: "\(position + 1). " + match.context)
                }
                options.setAccessibilityLabel("选择匹配位置")
                stack.addArrangedSubview(options)
                options.widthAnchor.constraint(equalToConstant: 380).isActive = true
            }
            let input = NSTextField(string: askForSize ? "" : query)
            if askForSize || format == nil {
                input.placeholderString = askForSize ? "字号（磅）" : "选中文字"
                input.setAccessibilityLabel(input.placeholderString ?? "")
                stack.addArrangedSubview(input)
                input.widthAnchor.constraint(equalToConstant: 380).isActive = true
            }
            if !stack.arrangedSubviews.isEmpty {
                stack.frame = NSRect(x: 0, y: 0, width: 380, height: stack.arrangedSubviews.count == 1 ? 27 : 62)
                alert.accessoryView = stack
                alert.addButton(withTitle: "应用")
                alert.addButton(withTitle: "取消")
                alert.window.initialFirstResponder = (askForSize || format == nil) ? input : options
                guard alert.runModal() == .alertFirstButtonReturn else { return }
            }
            let before = capture()
            let choice = matches[needsChoice ? max(0, options.indexOfSelectedItem) : 0]
            if askForSize {
                guard let size = Int(input.stringValue.trimmingCharacters(in: .whitespaces)) else {
                    throw OfficeError("请输入整数，例如 12。")
                }
                try current.apply(.size(size), to: choice)
            } else if let format {
                try current.apply(format, to: choice)
            } else {
                guard input.stringValue != query else { return }
                try current.update(choice, text: input.stringValue)
            }
            markChanged("已更新选中文字，按 ⌘S 保存", before: before)
            startPreview(.word, snapshot: current.previewSnapshot)
        } catch { show(error, title: "无法修改选中文字") }
    }

    func replaceWordText() {
        guard canReplaceWord, reviewView != .original, let url else { return }
        do {
            let current = try word ?? WordDocument(url)
            word = current
            let query = NSTextField(string: "")
            query.placeholderString = "查找文字"
            query.setAccessibilityLabel("查找文字")
            let replacement = NSTextField(string: "")
            replacement.placeholderString = "替换为"
            replacement.setAccessibilityLabel("替换为")
            let stack = NSStackView(views: [query, replacement])
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.frame = NSRect(x: 0, y: 0, width: 320, height: 60)
            for field in [query, replacement] { field.widthAnchor.constraint(equalToConstant: 320).isActive = true }
            let alert = NSAlert()
            alert.messageText = "替换正文文字"
            alert.informativeText = "匹配普通正文和表格内的文字，保留原有格式。替换为留空可删除匹配文字。"
            alert.accessoryView = stack
            alert.addButton(withTitle: "替换一处")
            alert.addButton(withTitle: "全部替换")
            let cancel = alert.addButton(withTitle: "取消")
            cancel.keyEquivalent = "\u{1b}"
            alert.window.initialFirstResponder = query
            let choice = alert.runModal()
            guard choice == .alertFirstButtonReturn || choice == .alertSecondButtonReturn else { return }
            let before = capture()
            let staged = try WordDocument(package:OfficePackage(base:current.package,parts:before.parts,removed:before.removed))
            staged.review.author = reviewAuthor
            staged.review.inheritSession(current.review)
            let count = try staged.replace(query.stringValue, with: replacement.stringValue, all: choice == .alertSecondButtonReturn)
            guard count > 0 else {
                message = "未找到可直接替换的匹配文字"
                return
            }
            markChanged("已替换 \(count) 处，按 ⌘S 保存", before: before)
            word = staged
            staged.review.refresh()
            syncReview(staged)
            if let wordCanvas { invalidateWordPDF(); wordCanvas.redraw(staged) }
            else { startPreview(.word, snapshot: staged.previewSnapshot) }
        } catch { show(error, title: "无法替换正文") }
    }

    struct PDFNote: Identifiable {
        let id: String
        let page: PDFPage
        let number: Int
        let text: String
    }

    func notes(in pdf: LocalPDF) -> [PDFNote] {
        (0..<pdf.document.pageCount).flatMap { index -> [PDFNote] in
            guard let page = pdf.document.page(at: index) else { return [] }
            return page.annotations.enumerated().compactMap { position, annotation in
                guard annotation.type == "Text", let content = annotation.contents, !content.isEmpty else { return nil }
                return PDFNote(id: "\(index)-\(position)", page: page, number: index + 1, text: content)
            }
        }
    }

    func highlight() {
        guard case .pdf(let pdf) = editor, let view = pdfView, let selection = view.currentSelection else { return }
        do {
            let before = capture()
            try pdf.addHighlight(selection)
            view.clearSelection()
            pdfChanged("已添加高亮", before: before)
        } catch { show(error, title: "添加高亮失败") }
    }

    func note() {
        guard case .pdf(let pdf) = editor, let view = pdfView, let page = view.currentPage, pdf.canComment else { return }
        let input = NSTextField(string: "")
        input.frame = NSRect(x: 0, y: 0, width: 320, height: 26)
        input.placeholderString = "输入批注"
        input.setAccessibilityLabel("批注内容")
        let alert = NSAlert()
        alert.messageText = "在第 \(pdf.document.index(for: page) + 1) 页添加批注"
        alert.accessoryView = input
        alert.addButton(withTitle: "添加")
        alert.addButton(withTitle: "取消")
        alert.window.initialFirstResponder = input
        let result = alert.runModal()
        let contents = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        guard result == .alertFirstButtonReturn, !contents.isEmpty else { return }
        do {
            let before = capture()
            try pdf.addNote(contents, page: page)
            pdfChanged("已添加批注", before: before)
        } catch { show(error, title: "添加批注失败") }
    }

    func mergePDF() {
        guard case .pdf(let pdf) = editor, pdf.canAssemble else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = pdf.url.deletingLastPathComponent()
        panel.allowsMultipleSelection = true
        panel.message = "选中的 PDF 会追加到当前文件的末尾。"
        panel.prompt = "合并"
        guard panel.runModal() == .OK else { return }
        do {
            let before = capture()
            try pdf.merge(panel.urls)
            pdfChanged("已追加 \(panel.urls.count) 个 PDF", before: before)
        } catch { show(error, title: "合并失败") }
    }

    private func pdfChanged(_ description: String, before: HistoryItem) {
        markChanged(description + "，按 ⌘S 保存", before: before)
        pdfView?.layoutDocumentView()
        pdfView?.documentView?.needsDisplay = true
    }

    func show(_ error: Error, title: String, detail: String? = nil) {
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = [detail, error.localizedDescription].compactMap { $0 }.joined(separator: "\n")
        alert.addButton(withTitle: "好")
        alert.runModal()
    }
}
