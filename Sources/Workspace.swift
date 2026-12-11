import AppKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

final class Workspace: ObservableObject {
    enum Editor {
        case workbook(Workbook)
        case presentation(Presentation)
        case pdf(LocalPDF)
        case word
    }

    @Published private(set) var url: URL?
    @Published private(set) var editor: Editor?
    @Published private(set) var index = 0
    @Published private(set) var sheet: Worksheet?
    @Published private(set) var address = CellAddress(row: 1, column: 1)
    @Published private(set) var sheetScrollRequest = 0
    @Published private(set) var columnStart = 1
    @Published private(set) var slide: Slide?
    @Published private(set) var selectedRun: Int?
    @Published private(set) var slideImages: [Int: NSImage] = [:]
    @Published var showSheetFilter = false
    @Published private(set) var filterOptions: Worksheet.FilterOptions?
    @Published var filterSelection: Set<String> = []
    @Published var filterQuery = ""
    @Published private(set) var cellValue = CellValue()
    @Published var location = ""
    @Published var draftText = "" { didSet { reflectState() } }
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
    @Published var showFind = false
    @Published private(set) var findFocusRequest = 0
    @Published private(set) var findScanning = false
    @Published private(set) var findTruncated = false
    @Published private(set) var findSkippedPart = false
    @Published private(set) var findHit: DocumentSearchHit?
    @Published var showNavigation = false
    @Published var showHeadings = false
    @Published var findText = "" {
        didSet {
            if findText != oldValue, lastQuery != nil {
                pdfView?.clearSelection()
                resetFind()
            }
        }
    }
    @Published private(set) var findPosition = 0
    @Published private(set) var findCount = 0
    @Published private(set) var hasPDFSelection = false
    @Published private(set) var message = ""
    @Published var showPDFNotes = false
    weak var pdfView: DocumentPDFView?
    private var word: WordDocument?
    private var wordPreviewData: Data?
    private var found: [PDFSelection] = []
    private var officeHits: [DocumentSearchHit] = []
    private var searchRequest = UUID()
    private var lastQuery: String?
    private weak var searchedDocument: PDFDocument?
    weak var window: NSWindow?
    private var fileChanged = false { didSet { reflectState() } }
    private var baselineText = ""
    private var baselineKind = CellKind.text
    private var previewID = UUID()
    private var previewWork: DispatchWorkItem?
    private let previewQueue = DispatchQueue(label: "local.offline-office.preview", qos: .userInitiated)

    var readablePDF: PDFDocument? {
        switch editor {
        case .pdf(let pdf): return pdf.document
        case .word: return preview
        default: return nil
        }
    }

    var showingGrid: Bool { sheet != nil && !showSheetLayout }

    var canvasDocument: PDFDocument? {
        switch editor {
        case .presentation: return preview
        case .workbook where showSheetLayout && sheetLayoutIndex != nil: return preview
        default: return readablePDF
        }
    }

    var sheetLayoutIndex: Int? {
        guard case .workbook(let workbook) = editor, let preview,
              preview.pageCount == workbook.sheetCount, workbook.sheets.indices.contains(index) else { return nil }
        return workbook.sheets[index].localIndex
    }

    var canZoom: Bool { showingGrid || canvasDocument != nil }
    var displayedZoom: Int { showingGrid ? gridZoomPercent : zoomPercent }
    var zoomRange: ClosedRange<Double> { showingGrid ? 25...300 : 10...500 }

    var slidePreviewIndex: Int {
        guard case .presentation(let presentation) = editor, presentation.paths.indices.contains(index) else { return index }
        return previewPaths.firstIndex(of: presentation.paths[index]) ?? index
    }

    var canModifyWordSelection: Bool { canReplaceWord && hasPDFSelection && !previewBusy }

    var canReplaceWord: Bool { url?.pathExtension.lowercased() == "docx" }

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

    func chooseFile() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = ["xlsx", "pptx", "xls", "ppt", "xlsm", "pptm", "docx", "doc", "ods", "odp", "pdf"].compactMap { UTType(filenameExtension: $0) }
        panel.canChooseDirectories = false
        panel.directoryURL = url?.deletingLastPathComponent()
        panel.prompt = "打开"
        if panel.runModal() == .OK, let url = panel.url { open(url) }
    }

    func open(_ target: URL) {
        let target = target.resolvingSymlinksInPath()
        if target == url { return }
        do {
            switch target.pathExtension.lowercased() {
            case "xlsx", "pptx", "pdf", "docx", "doc": break
            case "xls", "xlsm", "ppt", "pptm", "ods", "odp":
                sendToLibreOffice(target)
                return
            default:
                throw OfficeError("请选择 Excel、PowerPoint、Word 或 PDF 文件。")
            }
            guard finishCurrent() else { return }
            switch target.pathExtension.lowercased() {
            case "xlsx":
                let workbook = try Workbook(target)
                let first = try workbook.worksheet(0)
                reset(to: target, editor: .workbook(workbook))
                sheet = first
                inspectCell(CellAddress(row: nextVisibleRow(from: 1, direction: 1),
                                        column: nextVisibleColumn(from: 1, direction: 1)))
            case "pptx":
                let presentation = try Presentation(target)
                let first = try presentation.slide(0)
                reset(to: target, editor: .presentation(presentation))
                slide = first
                inspectRun(first.runs.isEmpty ? nil : 0)
                updateSlideImages(presentation)
                startPreview(.slides)
            case "docx", "doc":
                reset(to: target, editor: .word)
                startPreview(.word)
            default:
                let pdf = try LocalPDF(target)
                reset(to: target, editor: .pdf(pdf))
                if !pdf.canComment { message = "此 PDF 已加密、含签名栏或限制批注。可继续查看。" }
            }
        } catch {
            show(error, title: "打开失败", detail: target.lastPathComponent)
        }
    }

    private func reset(to target: URL?, editor: Editor?) {
        previewID = UUID()
        previewWork?.cancel()
        preview = nil
        previewMessage = ""
        previewBusy = false
        previewPaths = []
        word = nil
        wordPreviewData = nil
        showFind = false
        showNavigation = false
        showHeadings = false
        findText = ""
        resetFind()
        zoomPercent = 100
        gridZoomPercent = 100
        showSheetLayout = false
        self.url = target
        self.editor = editor
        sheet = nil
        slide = nil
        selectedRun = nil
        slideImages = [:]
        showSheetFilter = false
        filterOptions = nil
        filterSelection = []
        filterQuery = ""
        index = 0
        columnStart = 1
        location = ""
        pdfPage = 1
        hasPDFSelection = false
        showPDFNotes = false
        message = ""
        loadDraft("")
        fileChanged = false
        revision += 1
        window?.representedURL = target
        window?.title = target?.lastPathComponent ?? "本地文档"
        reflectState()
    }

    func selectSheet(_ newIndex: Int) {
        guard index != newIndex, case .workbook(let workbook) = editor else { return }
        do {
            try commit()
            let next = try workbook.worksheet(newIndex)
            index = newIndex
            sheet = next
            columnStart = 1
            inspectCell(CellAddress(row: nextVisibleRow(from: 1, direction: 1),
                                        column: nextVisibleColumn(from: 1, direction: 1)))
            revision += 1
        } catch { show(error, title: "无法切换工作表") }
    }

    private func inspectCell(_ newAddress: CellAddress) {
        guard let sheet else { return }
        if newAddress.column < columnStart || newAddress.column >= columnStart + 24 {
            columnStart = ((newAddress.column - 1) / 24) * 24 + 1
        }
        address = newAddress
        cellValue = sheet.value(newAddress)
        loadDraft(cellValue.text, kind: cellValue.kind)
    }

    func selectCell(_ newAddress: CellAddress) {
        guard address != newAddress, sheet?.isHidden(newAddress.row) != true,
              sheet?.isColumnHidden(newAddress.column) != true else { return }
        do {
            try commit()
            guard sheet?.isHidden(newAddress.row) != true else { return }
            inspectCell(newAddress)
        } catch { show(error, title: "无法切换单元格") }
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
        guard case .workbook(let workbook) = editor else { return }
        if showSheetLayout {
            showSheetLayout = false
            previewID = UUID()
            previewWork?.cancel()
            preview = nil
            previewBusy = false
            return
        }
        do {
            try commit()
            showSheetLayout = true
            startPreview(.sheets, draft: workbook.previewParts)
        } catch { show(error, title: "无法打开工作表版式") }
    }

    @discardableResult
    func resizeSheetRow(_ row: Int, to height: CGFloat) -> Bool {
        guard case .workbook(let workbook) = editor else { return false }
        do {
            guard try workbook.resizeRow(row, to: height, sheet: index) else { return false }
            markChanged("已调整第 \(row) 行高度，按 ⌘S 保存")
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
            guard try workbook.resizeColumn(column, to: width, sheet: index) else { return false }
            markChanged("已调整 \(CellAddress.letters(column)) 列宽度，按 ⌘S 保存")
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
        if let formula = cellValue.formula, !formula.isEmpty { return "=" + formula }
        return canEdit ? draftText : selectedGridText
    }

    func copyCellContent() {
        let value = cellContentToCopy
        guard !value.isEmpty else { return }
        let clipboard = NSPasteboard.general
        clipboard.clearContents()
        if clipboard.setString(value, forType: .string) { message = "已复制单元格内容" }
    }

    func pasteCells() {
        guard case .workbook(let workbook) = editor else { return }
        guard let input = NSPasteboard.general.string(forType: .string), !input.isEmpty else {
            message = "请先复制要粘贴的表格或制表符分隔的文字。"
            return
        }
        do {
            try commit()
            let count = try workbook.paste(input, at: address, sheet: index)
            guard count > 0 else { return }
            inspectCell(address)
            markChanged("已粘贴 \(count) 个单元格，按 ⌘S 保存")
        } catch { show(error, title: "无法批量粘贴") }
    }

    func openSheetFilter() {
        guard let sheet else { return }
        do {
            try commit()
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
            try workbook.filter(options, values: filterSelection, sheet: index)
            showSheetFilter = false
            if let sheet, sheet.isHidden(address.row) {
                inspectCell(CellAddress(row: options.range.first.row, column: options.column))
            }
            markChanged("已更新筛选，按 ⌘S 保存")
        } catch { show(error, title: "无法应用筛选") }
    }

    func clearSheetFilter() {
        guard case .workbook(let workbook) = editor else { return }
        do {
            try commit()
            try workbook.clearFilters(sheet: index)
            showSheetFilter = false
            markChanged("已清除筛选，按 ⌘S 保存")
        } catch { show(error, title: "无法清除筛选") }
    }

    private func markChanged(_ status: String) {
        fileChanged = true
        revision += 1
        if lastQuery != nil, officeSearchScope != nil { resetFind() }
        message = status
    }

    func selectSlide(_ newIndex: Int) {
        guard index != newIndex, case .presentation(let presentation) = editor,
              presentation.paths.indices.contains(newIndex) else { return }
        do {
            try commit()
            let next = try presentation.slide(newIndex)
            index = newIndex
            slide = next
            inspectRun(next.runs.isEmpty ? nil : 0)
            updateSlideImages(presentation)
        } catch { show(error, title: "无法切换幻灯片") }
    }

    func moveSlide(_ step: Int) {
        guard case .presentation(let presentation) = editor, presentation.paths.indices.contains(index + step) else { return }
        do {
            try commit()
            try presentation.move(from: index, to: index + step)
            index += step
            markChanged("已调整页序，按 ⌘S 保存")
        } catch { show(error, title: "无法调整页序") }
    }

    private func updateSlideImages(_ presentation: Presentation) {
        var images: [Int: NSImage] = [:]
        if let slide {
            for position in slide.pictures.indices.prefix(30) {
                if let data = try? presentation.imageData(slide: index, picture: position),
                   let image = NSImage(data: data) {
                    images[position] = image
                }
            }
        }
        slideImages = images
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
            try presentation.replaceImage(slide: index, picture: picture, with: image)
            slideImages[picture] = NSImage(data: image.data)
            markChanged("已更换图片，按 ⌘S 保存并刷新页面")
        } catch { show(error, title: "无法更换图片") }
    }

    private func inspectRun(_ run: Int?) {
        selectedRun = run
        loadDraft(run.flatMap { slide?.runs[$0].text } ?? "")
    }

    func selectRun(_ run: Int) {
        guard run != selectedRun else { return }
        do {
            try commit()
            inspectRun(run)
        } catch { show(error, title: "无法切换文字片段") }
    }

    private func loadDraft(_ text: String, kind: CellKind = .text) {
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
        switch editor {
        case .workbook(let workbook):
            try workbook.edit(address, sheet: index, text: draftText, kind: draftKind)
            cellValue = sheet?.value(address) ?? CellValue()
        case .presentation(let presentation):
            guard let selectedRun else { return }
            try presentation.edit(slide: index, run: selectedRun, text: draftText)
        default:
            return
        }
        baselineText = draftText
        baselineKind = draftKind
        markChanged("有未保存的更改")
    }

    @discardableResult
    func save() -> Bool {
        do {
            try commit()
            guard fileChanged else { return true }
            switch editor {
            case .workbook(let workbook):
                try workbook.save()
                if showSheetLayout { startPreview(.sheets) }
            case .presentation(let presentation):
                try presentation.save()
                startPreview(.slides)
            case .pdf(let pdf): try pdf.save()
            case .word:
                try word?.save()
                startPreview(.word)
            case nil: return true
            }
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

    private func startPreview(_ format: LibreOffice.PreviewFormat, draft: [String: Data] = [:]) {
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
        previewBusy = true
        if format == .word {
            wordPreviewData = nil
            hasPDFSelection = false
            pdfView?.clearSelection()
        }
        if preview == nil { previewMessage = "正在生成版面预览…" }
        guard let application = LibreOffice.application else {
            previewMessage = "找不到 LibreOffice，无法生成预览。"
            previewBusy = false
            return
        }
        let item = DispatchWorkItem { [weak self] in
            let result = Result { try LibreOffice.render(url, as: format, using: application, draft: draft) }
            DispatchQueue.main.async {
                guard let self, self.previewID == id else { return }
                self.previewBusy = false
                switch result {
                case .success(let data):
                    self.previewPaths = paths
                    self.preview = PDFDocument(data: data)
                    if format == .word, self.preview != nil {
                        self.wordPreviewData = data
                        self.resetFind()
                    }
                    self.previewMessage = self.preview == nil ? "无法读取版面预览。" : ""
                case .failure(let error):
                    self.preview = nil
                    self.previewMessage = error.localizedDescription
                }
            }
        }
        previewWork = item
        previewQueue.async(execute: item)
    }

    func openInLibreOffice() {
        guard let url else { return }
        if isDirty {
            let alert = NSAlert()
            alert.messageText = "先保存更改，再交给 LibreOffice？"
            alert.addButton(withTitle: "保存并打开")
            alert.addButton(withTitle: "取消")
            guard alert.runModal() == .alertFirstButtonReturn, save() else { return }
        }
        sendToLibreOffice(url)
    }

    private func sendToLibreOffice(_ target: URL) {
        guard let application = LibreOffice.application else {
            show(OfficeError("未找到已安装的 LibreOffice。"), title: "无法打开 LibreOffice")
            return
        }
        let configuration = NSWorkspace.OpenConfiguration()
        NSWorkspace.shared.open([target], withApplicationAt: application, configuration: configuration) { [weak self] app, error in
            DispatchQueue.main.async {
                guard let self else { return }
                if let error { self.show(error, title: "LibreOffice 打开失败"); return }
                self.message = "已用 LibreOffice 打开"
                if target == self.url, !self.isDirty { self.reset(to: nil, editor: nil) }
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
        if showingGrid {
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

    var canSearch: Bool { officeSearchScope != nil || readablePDF != nil }
    var hasSearched: Bool { lastQuery != nil }

    var workbookFindHits: [DocumentSearchHit] {
        guard case .workbook = editor, showFind, !findScanning else { return [] }
        return officeHits
    }

    func openFind() {
        guard canSearch else { return }
        showFind = true
        findFocusRequest += 1
    }

    func closeFind() {
        showFind = false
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
        if officeSearchScope != nil {
            searchOffice(query, direction: direction)
        } else if let document = readablePDF, let view = pdfView, view.document === document {
            if lastQuery != query || searchedDocument !== document {
                searchedDocument = document
                lastQuery = query
                found = document.findString(query, withOptions: [.caseInsensitive, .diacriticInsensitive])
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

    var canExportWordPDF: Bool { wordPreviewData != nil && !isDirty }

    func exportWordPDF() {
        guard canExportWordPDF, let data = wordPreviewData, let url else { return }
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.pdf]
        panel.directoryURL = url.deletingLastPathComponent()
        panel.nameFieldStringValue = url.deletingPathExtension().lastPathComponent + ".pdf"
        panel.prompt = "导出"
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            try data.write(to: destination, options: .atomic)
            message = "已导出 PDF"
        } catch { show(error, title: "导出失败") }
    }

    func editWordSelection(_ format: WordDocument.Format? = nil, askForSize: Bool = false) {
        guard canModifyWordSelection, let url, let view = pdfView,
              let selected = view.currentSelection?.string?.trimmingCharacters(in: .whitespacesAndNewlines),
              !selected.isEmpty else { return }
        do {
            let current = try word ?? WordDocument(url)
            word = current
            let query = selected.replacingOccurrences(of: #"\s*\R\s*"#, with: " ", options: .regularExpression)
            let matches = current.selections(matching: query, allowMixedStyles: format != nil || askForSize)
            guard !matches.isEmpty else {
                throw OfficeError("请选取同一段内的正文。页眉、批注、字段和部分混合样式选区无法定位。")
            }
            guard matches.count <= 60 else { throw OfficeError("匹配位置过多，请选中更长的文字。") }
            let directMatches = view.document?.findString(query, withOptions: [.literal]).count ?? 1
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
            markChanged("已更新选中文字，按 ⌘S 保存")
            startPreview(.word, draft: current.previewParts)
        } catch { show(error, title: "无法修改选中文字") }
    }

    func replaceWordText() {
        guard canReplaceWord, let url else { return }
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
            let count = try current.replace(query.stringValue, with: replacement.stringValue, all: choice == .alertSecondButtonReturn)
            guard count > 0 else {
                message = "未找到可直接替换的匹配文字"
                return
            }
            markChanged("已替换 \(count) 处，按 ⌘S 保存")
            startPreview(.word, draft: current.previewParts)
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
            try pdf.addHighlight(selection)
            view.clearSelection()
            pdfChanged("已添加高亮")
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
            try pdf.addNote(contents, page: page)
            pdfChanged("已添加批注")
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
            try pdf.merge(panel.urls)
            pdfChanged("已追加 \(panel.urls.count) 个 PDF")
        } catch { show(error, title: "合并失败") }
    }

    private func pdfChanged(_ description: String) {
        fileChanged = true
        message = description + "，按 ⌘S 保存"
        revision += 1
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
