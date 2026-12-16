import AppKit
import PDFKit
import QuickLookUI
import SwiftUI

enum PageZoom {
    case page, width, manual
}

final class DocumentPDFView: PDFView {
    private(set) var zoom = PageZoom.page
    private var lastFrame = CGSize.zero

    override func layout() {
        super.layout()
        guard bounds.size != lastFrame else { return }
        lastFrame = bounds.size
        DispatchQueue.main.async { [weak self] in self?.refit() }
    }

    func refit() {
        guard zoom != .manual, let page = currentPage ?? document?.page(at: 0) else { return }
        let area = page.bounds(for: displayBox)
        let width = bounds.width - 44
        let height = bounds.height - 36
        guard width > 0, height > 0, area.width > 0, area.height > 0 else { return }
        let fitWidth = width / area.width
        let target = zoom == .width ? fitWidth : min(fitWidth, height / area.height)
        apply(target)
    }

    func fit(_ zoom: PageZoom) {
        self.zoom = zoom
        refit()
    }

    override func magnify(with event: NSEvent) {
        setScale(scaleFactor * (1 + event.magnification))
    }

    func setScale(_ factor: CGFloat) {
        zoom = .manual
        apply(factor)
    }

    private func apply(_ factor: CGFloat) {
        guard factor.isFinite else { return }
        autoScales = false
        let clamped = max(minScaleFactor, min(maxScaleFactor, factor))
        if abs(scaleFactor - clamped) > 0.001 { scaleFactor = clamped }
    }
}

struct PDFCanvas: NSViewRepresentable {
    let document: PDFDocument
    var slideIndex: Int?
    var accessibilityName: String?
    @ObservedObject var workspace: Workspace

    func makeCoordinator() -> Coordinator { Coordinator(workspace) }

    func makeNSView(context: Context) -> DocumentPDFView {
        let view = DocumentPDFView()
        view.backgroundColor = .underPageBackgroundColor
        view.displaysPageBreaks = true
        view.pageBreakMargins = NSEdgeInsets(top: 17, left: 18, bottom: 17, right: 18)
        view.displayMode = slideIndex == nil ? .singlePageContinuous : .singlePage
        view.displayDirection = .vertical
        if workspace.showSheetLayout { view.fit(.width) }
        view.setAccessibilityLabel(accessibilityName ?? (slideIndex == nil ? "文档页面" : "幻灯片页面"))
        context.coordinator.attach(to: view)
        return view
    }

    func updateNSView(_ view: DocumentPDFView, context: Context) {
        if view.document !== document {
            let previous = view.currentPage.map { view.document?.index(for: $0) ?? 0 } ?? 0
            let scale = view.scaleFactor
            view.document = document
            view.minScaleFactor = 0.10
            view.maxScaleFactor = 5.0
            if let page = document.page(at: max(0, min(previous, document.pageCount - 1))) {
                view.go(to: page)
            }
            if view.zoom == .manual { view.setScale(scale) } else { view.refit() }
        }
        if let index = slideIndex, let page = document.page(at: index), view.currentPage !== page {
            view.go(to: page)
            view.refit()
        }
    }

    final class Coordinator {
        weak var workspace: Workspace?
        private var observers: [NSObjectProtocol] = []

        init(_ workspace: Workspace) { self.workspace = workspace }

        func attach(to view: DocumentPDFView) {
            workspace?.pdfView = view
            for name in [Notification.Name.PDFViewPageChanged, .PDFViewSelectionChanged, .PDFViewDocumentChanged, .PDFViewScaleChanged] {
                let observer = NotificationCenter.default.addObserver(forName: name, object: view, queue: .main) { [weak self, weak view] _ in
                    DispatchQueue.main.async {
                        if let view { self?.workspace?.updatePDFNavigation(view) }
                    }
                }
                observers.append(observer)
            }
        }

        deinit {
            for observer in observers { NotificationCenter.default.removeObserver(observer) }
        }
    }
}

struct PageThumbnails: NSViewRepresentable {
    let view: PDFView

    func makeNSView(context: Context) -> PDFThumbnailView {
        let thumbnails = PDFThumbnailView()
        thumbnails.thumbnailSize = NSSize(width: 126, height: 152)
        thumbnails.allowsMultipleSelection = false
        thumbnails.backgroundColor = .controlBackgroundColor
        thumbnails.setAccessibilityLabel("页面缩略图")
        return thumbnails
    }

    func updateNSView(_ thumbnails: PDFThumbnailView, context: Context) {
        if thumbnails.pdfView !== view { thumbnails.pdfView = view }
    }
}

struct SheetGrid: NSViewRepresentable {
    @ObservedObject var workspace: Workspace

    func makeCoordinator() -> Coordinator { Coordinator(workspace) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        let table = GridTable()
        table.style = .fullWidth
        table.headerView = GridHeader()
        table.rowHeight = 26
        table.intercellSpacing = NSSize(width: 1, height: 1)
        table.gridStyleMask = [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
        table.gridColor = NSColor(srgbRed: 0.86, green: 0.87, blue: 0.88, alpha: 1)
        table.backgroundColor = .white
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.allowsColumnReordering = false
        table.allowsMultipleSelection = false
        table.dataSource = context.coordinator
        table.delegate = context.coordinator
        table.handler = context.coordinator
        table.setAccessibilityLabel("工作表网格")
        table.toolTip = "选中后直接输入可覆盖原内容，双击修改原内容。拖右下角小方块延伸序列或公式，按住 ⌥ 拖动可重复原内容。"
        scroll.documentView = table
        table.watchViewport(scroll.contentView)
        scroll.hasHorizontalScroller = true
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let table = scroll.documentView as? GridTable else { return }
        context.coordinator.update(table)
    }

    final class GridHeader: NSTableHeaderView {
        override func draw(_ dirtyRect: NSRect) {
            super.draw(dirtyRect)
            guard let table = tableView as? GridTable, visibleRect.minX > 0 else { return }
            let count = PaneGeometry(table).columnCount
            guard count > 0 else { return }
            for index in 0...count {
                let box = headerRect(ofColumn: index).offsetBy(dx: visibleRect.minX, dy: 0)
                NSColor.controlBackgroundColor.setFill()
                box.fill()
                table.tableColumns[index].headerCell.draw(withFrame: box, in: self)
            }
        }

        override func mouseDown(with event: NSEvent) {
            guard let table = tableView as? GridTable, let handler = table.handler, handler.canResize else {
                super.mouseDown(with: event)
                return
            }
            let point = convert(event.locationInWindow, from: nil)
            let pane = PaneGeometry(table)
            if pane.width > 0, visibleRect.minX > 0, point.x < visibleRect.minX + pane.width + 5 {
                if let index = (1...pane.columnCount).first(where: {
                    abs(point.x - visibleRect.minX - headerRect(ofColumn: $0).maxX) <= 5
                }), let window {
                    let column = table.tableColumns[index]
                    let initial = column.width
                    while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) {
                        column.width = min(column.maxWidth, max(column.minWidth, initial + next.locationInWindow.x - event.locationInWindow.x))
                        if next.type == .leftMouseUp { break }
                    }
                    if !handler.finishColumn(column) { column.width = initial }
                }
                return
            }
            let divider = table.tableColumns.indices.dropFirst().first {
                abs(headerRect(ofColumn: $0).maxX - point.x) <= 5
            }
            guard let divider else {
                super.mouseDown(with: event)
                return
            }
            let column = table.tableColumns[divider]
            let original = column.width
            super.mouseDown(with: event)
            if abs(column.width - original) >= 0.5, !handler.finishColumn(column) {
                column.width = original
            }
        }
    }

    // Non-interactive overlay keeps the handle visible above labels and grid lines.
    final class GridOutline: NSView {
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        var preview = false
        var showsHandle = true

        override func draw(_ dirtyRect: NSRect) {
            let edge = NSColor(srgbRed: 0.02, green: 0.47, blue: 0.38, alpha: 1)
            let line = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
            line.lineWidth = 1.7
            if preview {
                edge.withAlphaComponent(0.10).setFill()
                bounds.fill()
                line.setLineDash([5, 3], count: 2, phase: 0)
            }
            edge.setStroke()
            line.stroke()
            if showsHandle {
                let grip = NSRect(x: bounds.maxX - 9, y: bounds.maxY - 9, width: 9, height: 9)
                NSColor.white.setFill()
                grip.fill()
                edge.setFill()
                grip.insetBy(dx: 1, dy: 1).fill()
            }
        }
    }

    final class GridTable: NSTableView, NSTextFieldDelegate {
        weak var handler: Coordinator?
        private var trackingCells = false
        private let outline = GridOutline()
        private let surface = GridSurface()
        var updating = false

        func watchViewport(_ clip: NSClipView) {
            clip.postsBoundsChangedNotifications = true
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                name: NSView.boundsDidChangeNotification, object: clip)
            NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged),
                name: NSTableView.columnDidResizeNotification, object: self)
        }

        @objc func viewportChanged() {
            guard !updating, superview != nil, let sheet = workspace?.sheet else { return }
            surface.refresh(self)
            if let clip = headerView?.superview as? NSClipView,
               abs(clip.bounds.minX - visibleRect.minX) > 0.25 {
                clip.scroll(to: NSPoint(x: visibleRect.minX, y: clip.bounds.minY))
            }
            headerView?.needsDisplay = true
            if !sheet.frozen.isEmpty || !sheet.merges.isEmpty {
                showSelection()
                refreshEditor()
            }
        }

        private func displayedRect(_ range: GridSelection) -> NSRect? {
            let area = range.multiple ? range : workspace?.sheet?.mergedRange(at: range.first) ?? range
            guard let logical = handler?.rect(for: area, in: self) else { return nil }
            return PaneGeometry(self).displayed(logical)
        }

        private let preview = GridOutline()
        private var selectionFrame = NSRect.zero
        private var fillSource: GridSelection?
        private var dragFill: GridFill?
        private var handle: NSRect? {
            guard !outline.isHidden, outline.showsHandle, editorField == nil, outline.superview != nil else { return nil }
            return NSRect(x: selectionFrame.maxX - 10, y: selectionFrame.maxY - 10, width: 11, height: 11)
        }

        func showSelection() {
            guard let clip = superview, let workspace, let rect = displayedRect(workspace.selection), editorField == nil else {
                outline.isHidden = true
                return
            }
            // NSTableView inserts recycled row views above its own subviews.
            // Keep the outline in the scrolling clip view, above the document.
            if outline.superview == nil || clip.subviews.last === surface {
                clip.addSubview(outline, positioned: .above, relativeTo: nil)
            }
            let showsHandle = workspace.formatPainter == nil && handler?.canResize == true && workspace.sheet?.intersectsMerge(workspace.selection) == false
            let changed = selectionFrame != rect || outline.isHidden || outline.showsHandle != showsHandle
            selectionFrame = rect
            outline.frame = convert(rect, to: clip)
            outline.showsHandle = showsHandle
            outline.isHidden = false
            if changed {
                outline.needsDisplay = true
                window?.invalidateCursorRects(for: self)
            }
        }

        private func showFill(_ fill: GridFill?) {
            if dragFill == fill { return }
            dragFill = fill
            guard let clip = superview, let fill, let rect = displayedRect(fill.destination) else {
                preview.removeFromSuperview()
                return
            }
            preview.preview = true
            preview.showsHandle = false
            preview.frame = convert(rect, to: clip)
            if preview.superview == nil { clip.addSubview(preview, positioned: .above, relativeTo: nil) }
            preview.needsDisplay = true
        }

        private func endFill(commit: Bool, repeatOnly: Bool = false) {
            let result = dragFill
            fillSource = nil
            showFill(nil)
            if commit, let result { workspace?.fillCells(result, repeatOnly: repeatOnly) }
        }

        private var editorField: NSTextField?
        private var editID: UUID?
        private var workspace: Workspace? { handler?.workspace }

        private func beginEditing(row: Int, column: Int) {
            guard let workspace, let window, workspace.canEdit, editorField == nil else { return }
            let field = NSTextField(string: workspace.draftText)
            field.delegate = self
            field.usesSingleLineMode = true
            field.isAutomaticTextCompletionEnabled = false
            field.focusRingType = .none
            field.isBordered = false
            field.drawsBackground = true
            field.wantsLayer = true
            field.layer?.borderColor = NSColor.systemTeal.cgColor
            field.layer?.borderWidth = 2
            field.setAccessibilityLabel("编辑 " + workspace.address.label)
            editID = workspace.draftID
            editorField = field
            outline.isHidden = true
            positionEditor(row: row, column: column)
            superview?.addSubview(field, positioned: .above, relativeTo: nil)
            window.makeFirstResponder(field)
            if let text = field.currentEditor() as? NSTextView {
                text.isAutomaticQuoteSubstitutionEnabled = false
                text.isAutomaticDashSubstitutionEnabled = false
                text.isAutomaticSpellingCorrectionEnabled = false
                text.selectAll(nil)
            }
        }

        private func positionEditor(row: Int, column: Int) {
            guard let field = editorField, let workspace else { return }
            guard let clip = superview else { return }
            guard var box = displayedRect(GridSelection(workspace.address)) else {
                field.isHidden = true
                return
            }
            field.isHidden = false
            let font = NSFont.systemFont(ofSize: min(28, max(13, CGFloat(workspace.gridZoomPercent) * 0.13)))
            field.font = font
            let textWidth = (String(workspace.draftText.prefix(256)) as NSString).size(withAttributes: [.font: font]).width
            box.size.width = min(max(box.width, textWidth + 14, 40), visibleRect.width)
            box.origin.x = max(visibleRect.minX, min(box.minX, visibleRect.maxX - box.width))
            box.size.height = max(box.height, field.intrinsicContentSize.height + 4)
            field.frame = convert(box, to: clip)
        }

        func refreshEditor() {
            guard editorField != nil else { return }
            guard let workspace, editID == workspace.draftID, workspace.showingGrid,
                  let (row, column) = handler?.activePosition else {
                dismissEditor()
                return
            }
            positionEditor(row: row, column: column)
        }

        private func dismissEditor() {
            guard let field = editorField else { return }
            editorField = nil
            editID = nil
            field.delegate = nil
            let focused = field.currentEditor() != nil
            field.abortEditing()
            field.removeFromSuperview()
            if focused { window?.makeFirstResponder(self) }
            showSelection()
        }

        private func finishEditing() -> Bool {
            guard editorField != nil, let workspace else { return true }
            if editID == workspace.draftID && !workspace.finishCellEdit() { return false }
            dismissEditor()
            window?.makeFirstResponder(self)
            return true
        }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = editorField, let workspace, editID == workspace.draftID else { return }
            workspace.typeInCell(field.stringValue)
        }

        func controlTextDidEndEditing(_ notification: Notification) {
            guard let field = editorField, notification.object as? NSTextField === field else { return }
            let valid = editID == workspace?.draftID
            dismissEditor()
            if valid { _ = workspace?.finishCellEdit() }
        }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            switch command {
            case #selector(NSResponder.cancelOperation(_:)):
                if editID == workspace?.draftID { workspace?.cancelCellEdit() }
                dismissEditor()
                window?.makeFirstResponder(self)
            case #selector(NSResponder.insertNewline(_:)), #selector(NSResponder.insertTab(_:)),
                 #selector(NSResponder.insertBacktab(_:)):
                let vertical = command == #selector(NSResponder.insertNewline(_:))
                let backwards = command == #selector(NSResponder.insertBacktab(_:)) ||
                    (vertical && NSApp.currentEvent?.modifierFlags.contains(.shift) == true)
                let step = backwards ? -1 : 1
                if finishEditing() { handler?.move(rows: vertical ? step : 0, columns: vertical ? 0 : step) }
            default: return false
            }
            return true
        }

        override func resetCursorRects() {
            super.resetCursorRects()
            if workspace?.formatPainter != nil {
                addCursorRect(visibleRect, cursor: .crosshair)
                return
            }
            if let handle { addCursorRect(handle, cursor: .crosshair) }
            guard handler?.canResize == true, !tableColumns.isEmpty else { return }
            let pane = PaneGeometry(self)
            let gutter = rect(ofColumn: 0).offsetBy(dx: pane.width > 0 ? pane.viewport.minX : 0, dy: 0)
            let visible = pane.viewport
            for row in 0..<pane.rowCount {
                let edge = visible.minY + rect(ofRow: row).maxY
                addCursorRect(NSRect(x: gutter.minX, y: edge - 4, width: gutter.width, height: 8), cursor: .resizeUpDown)
            }
            guard visible.intersects(gutter) else { return }
            let nearby = rows(in: visible.insetBy(dx: 0, dy: -5))
            guard nearby.location != NSNotFound else { return }
            for row in nearby.location..<NSMaxRange(nearby) {
                let edge = rect(ofRow: row).maxY
                if edge <= visible.minY + pane.height { continue }
                let grip = NSRect(x: gutter.minX, y: edge - 4, width: gutter.width, height: 8)
                addCursorRect(grip, cursor: .resizeUpDown)
            }
        }

        override func mouseDown(with event: NSEvent) {
            trackingCells = false
            endFill(commit: false)
            guard finishEditing() else { return }
            let point = convert(event.locationInWindow, from: nil)
            if let handle, handle.contains(point), let workspace, workspace.formatPainter == nil, event.clickCount == 1 {
                window?.makeFirstResponder(self)
                guard workspace.finishCellEdit() else { return }
                fillSource = workspace.selection
                return
            }
            let pane = PaneGeometry(self)
            let logical = pane.logical(point)
            let row = row(at: logical)
            let column = column(at: logical)
            if column == 0, let handler, handler.canResize {
                if pane.height > 0, abs(point.y - pane.viewport.minY - pane.height) <= 4 {
                    dragRow(pane.rowCount - 1, startingAt: event, with: handler)
                    return
                }
                let above = self.row(at: NSPoint(x: logical.x, y: logical.y - 4))
                if above >= 0, abs(rect(ofRow: above).maxY - logical.y) <= 4 {
                    dragRow(above, startingAt: event, with: handler)
                    return
                }
            }
            if row >= 0 && column > 0 {
                window?.makeFirstResponder(self)
                guard let workspace, let address = handler?.address(row: row, column: column) else { return }
                if workspace.formatPainter == nil, event.modifierFlags.contains(.shift), !workspace.hasDraft {
                    workspace.extendSelection(to: address)
                } else {
                    let anchor = workspace.sheet?.mergedRange(at: address)?.first ?? address
                    workspace.selectCell(anchor)
                    guard workspace.address == anchor else { return }
                    if event.clickCount == 2, workspace.formatPainter == nil {
                        beginEditing(row: row, column: column)
                        return
                    }
                }
                trackingCells = true
                return
            }
            super.mouseDown(with: event)
        }

        override func mouseDragged(with event: NSEvent) {
            guard trackingCells || fillSource != nil, numberOfRows > 0, numberOfColumns > 1 else { return }
            autoscroll(with: event)
            var point = convert(event.locationInWindow, from: nil)
            point.x = min(max(point.x, rect(ofColumn: 1).minX + 1), rect(ofColumn: numberOfColumns - 1).maxX - 1)
            point.y = min(max(point.y, 1), rect(ofRow: numberOfRows - 1).maxY - 1)
            let logical = PaneGeometry(self).logical(point)
            if let end = handler?.address(row: row(at: logical), column: column(at: logical)) {
                if let source = fillSource {
                    let box = selectionFrame
                    let dx = max(box.minX - point.x, point.x - box.maxX, 0)
                    let dy = max(box.minY - point.y, point.y - box.maxY, 0)
                    showFill(GridFill(source, to: end, preferRows: dy >= dx))
                } else if let workspace {
                    workspace.extendSelection(to: workspace.sheet?.mergedRange(at: end)?.first == workspace.address ? workspace.address : end)
                }
            }
        }

        override func mouseUp(with event: NSEvent) {
            let paint = trackingCells && workspace?.formatPainter != nil
            trackingCells = false
            if paint { workspace?.paintSelection() }
            if fillSource != nil { endFill(commit: true, repeatOnly: event.modifierFlags.contains(.option)) }
        }

        private func dragRow(_ row: Int, startingAt event: NSEvent, with handler: Coordinator) {
            guard let window else { return }
            let start = event.locationInWindow.y
            let existing = handler.height(at: row)
            var height = existing
            var finished = false
            NSCursor.resizeUpDown.push()
            defer {
                NSCursor.pop()
                handler.previewRow(nil, height: nil, in: self)
                if finished, abs(height - existing) >= 0.5 { handler.finishRow(row, with: height) }
                window.invalidateCursorRects(for: self)
            }
            while let next = window.nextEvent(matching: [.leftMouseDragged, .leftMouseUp, .keyDown]) {
                if next.type == .keyDown, next.keyCode == 53 { return }
                if next.type == .leftMouseDragged || next.type == .leftMouseUp {
                    height = handler.limitHeight(existing + start - next.locationInWindow.y)
                    handler.previewRow(row, height: height, in: self)
                }
                if next.type == .leftMouseUp {
                    finished = true
                    return
                }
            }
        }

        @objc func copy(_ sender: Any?) { workspace?.copyCells() }
        @objc func paste(_ sender: Any?) { workspace?.pasteCells() }

        override func magnify(with event: NSEvent) { handler?.magnify(event.magnification) }

        override func keyDown(with event: NSEvent) {
            if workspace?.formatPainter != nil {
                workspace?.cancelFormatPainter()
                if event.keyCode == 53 { return }
            }
            if fillSource != nil {
                if event.keyCode == 53 { endFill(commit: false) }
                return
            }
            switch event.keyCode {
            case 36, 76:
                if let (row, column) = handler?.activePosition, let workspace {
                    workspace.selectCell(workspace.address)
                    beginEditing(row: row, column: column)
                }
            case 51, 117: workspace?.clearCells()
            case 53:
                if let workspace { workspace.selectCell(workspace.address) }
            case 48: handler?.move(rows: 0, columns: event.modifierFlags.contains(.shift) ? -1 : 1)
            case 123: handler?.move(rows: 0, columns: -1)
            case 124: handler?.move(rows: 0, columns: 1)
            case 125: handler?.move(rows: 1, columns: 0)
            case 126: handler?.move(rows: -1, columns: 0)
            default:
                // Let the field editor handle the *first* keystroke, too. This preserves
                // the input method's marked text, dead keys and keyboard layout.
                guard event.modifierFlags.intersection([.command, .control]).isEmpty,
                      let chars = event.charactersIgnoringModifiers, !chars.isEmpty,
                      chars.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0)
                          && !(0xF700...0xF8FF).contains($0.value) }),
                      let workspace, workspace.canEdit, workspace.showingGrid,
                      let (row, column) = handler?.activePosition else {
                    super.keyDown(with: event)
                    return
                }
                workspace.selectCell(workspace.address)
                beginEditing(row: row, column: column)
                if let editor = editorField?.currentEditor() as? NSTextView {
                    editor.keyDown(with: event)
                }
            }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        let workspace: Workspace
        private var selection: GridSelection?
        private var currentWorksheet: Worksheet?
        private var currentRevision = -1
        private var currentColumn = 0
        private var frozen: SheetFreeze = .none
        private(set) var frozenRowCount = 0
        private(set) var frozenColumnCount = 0
        private var currentAddress: CellAddress?
        private var lastScrollRequest = 0
        private var visibleRows: [Int]?
        private var columns: [Int] = []
        private var rowLimit = 1
        private var painting = false
        private var currentVisibility = -1
        private var currentLayout = -1
        private var scale: CGFloat = 1
        private var rowPreview: (row: Int, height: CGFloat)?
        var canResize: Bool { currentWorksheet?.canResize == true }

        init(_ workspace: Workspace) { self.workspace = workspace }

        func update(_ table: GridTable) {
            table.updating = true
            if painting != (workspace.formatPainter != nil) {
                painting.toggle()
                table.window?.invalidateCursorRects(for: table)
            }
            let previous = currentAddress
            let previousFreeze = frozen
            frozen = workspace.gridFreeze
            let rangeChanged = selection != workspace.selection
            selection = workspace.selection
            let changesInColumns = currentColumn != workspace.columnStart || previousFreeze.columns != frozen.columns
            let changesInSheet = currentWorksheet !== workspace.sheet
            let newScale = CGFloat(workspace.gridZoomPercent) / 100
            let scaleChanged = scale != newScale
            currentWorksheet = workspace.sheet
            currentAddress = workspace.address
            scale = newScale
            let layout = currentWorksheet?.layoutRevision ?? 0
            let layoutChanged = currentLayout != layout
            currentLayout = layout
            if changesInColumns || changesInSheet {
                currentColumn = workspace.columnStart
                for column in table.tableColumns { table.removeTableColumn(column) }
                let number = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("row"))
                number.title = ""
                table.addTableColumn(number)
                let fixed = frozen.columns
                let start = fixed + currentColumn
                let end = min(start + Workspace.pageWidth, CellAddress.maxColumn + 1)
                columns = (1..<(fixed + 1)).filter { currentWorksheet?.isColumnHidden($0) != true }
                frozenColumnCount = columns.count
                columns += (start..<end).filter { currentWorksheet?.isColumnHidden($0) != true }
                for position in columns {
                    let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(String(position)))
                    column.title = CellAddress.letters(position)
                    table.addTableColumn(column)
                }
            }
            if changesInColumns || changesInSheet || scaleChanged || layoutChanged {
                table.gridStyleMask = currentWorksheet?.showGridLines == false ? [] : [.solidVerticalGridLineMask, .solidHorizontalGridLineMask]
                table.rowHeight = 20 * scale
                for column in table.tableColumns {
                    let base = Int(column.identifier.rawValue).map { currentWorksheet?.columnWidth($0) ?? 64 } ?? 42
                    let width = max(5, base * scale)
                    let resizable = column.identifier.rawValue != "row" && canResize
                    column.minWidth = resizable ? max(5, min(width, Worksheet.columnResizeLimits.lowerBound * scale)) : width
                    column.maxWidth = resizable ? Worksheet.columnResizeLimits.upperBound * scale : width
                    column.width = width
                    column.resizingMask = resizable ? [.userResizingMask] : []
                    column.headerCell.font = NSFont.systemFont(ofSize: max(7, 11 * scale), weight: .medium)
                }
                table.window?.invalidateCursorRects(for: table)
            }
            let cellChanged = previous != currentAddress
            let last = max(currentWorksheet?.lastRow ?? 1, workspace.address.row, frozen.rows)
            let newLimit = min(CellAddress.maxRow, last + 30)
            let visibility = currentWorksheet?.visibilityRevision ?? 0
            let rowMappingChanged = changesInSheet || currentVisibility != visibility || rowLimit != newLimit
            if rowMappingChanged {
                currentVisibility = visibility
                rowLimit = newLimit
                visibleRows = currentWorksheet?.visibleRows(upTo: rowLimit)
            }
            if rowMappingChanged || previousFreeze.rows != frozen.rows {
                frozenRowCount = rowIndex(before: frozen.rows + 1)
            }
            if changesInColumns || rowMappingChanged || currentRevision != workspace.revision || scaleChanged {
                currentRevision = workspace.revision
                table.reloadData()
            } else if rangeChanged || cellChanged {
                // Keep a drag cheap, even on sheets with thousands of rows.
                let visible = table.rows(in: table.visibleRect)
                if visible.location != NSNotFound {
                    let visibleColumns = table.columnIndexes(in: table.visibleRect)
                    for row in visible.location..<NSMaxRange(visible) {
                        for column in visibleColumns where column > 0 {
                            guard let cell = table.view(atColumn: column, row: row, makeIfNecessary: false) as? GridLabel,
                                  let address = address(row: row, column: column) else { continue }
                            cell.selected = address == currentAddress
                            cell.inRange = selection?.contains(address) == true
                        }
                    }
                }
            }
            let scrollRequested = lastScrollRequest != workspace.sheetScrollRequest
            lastScrollRequest = workspace.sheetScrollRequest
            if changesInColumns || changesInSheet || cellChanged || scaleChanged || scrollRequested,
               let (row, column) = activePosition {
                let pane = PaneGeometry(table)
                if row >= pane.rowCount { table.scrollRowToVisible(row) }
                if column > pane.columnCount { table.scrollColumnToVisible(column) }
                if let scroll = table.enclosingScrollView {
                    let port = PaneGeometry(table).viewport
                    let clip = scroll.contentView
                    var origin = clip.bounds.origin
                    let cell = table.frameOfCell(atColumn: column, row: row)
                    if row >= pane.rowCount, pane.height > 0, cell.minY < port.minY + pane.height {
                        origin.y += cell.minY - port.minY - pane.height
                    }
                    if column == 1 && pane.width == 0 { origin.x = 0 }
                    if column > pane.columnCount, pane.width > 0, cell.minX < port.minX + pane.width {
                        origin.x = max(0, cell.minX - pane.width)
                    }
                    if origin != clip.bounds.origin {
                        clip.scroll(to: origin)
                        scroll.reflectScrolledClipView(clip)
                    }
                }
            }
            table.updating = false
            table.viewportChanged()
            table.refreshEditor()
            table.showSelection()
        }

        func numberOfRows(in tableView: NSTableView) -> Int { visibleRows?.count ?? rowLimit }

        func height(at row: Int) -> CGFloat {
            let number = visibleRows?[row] ?? row + 1
            return max(5, (currentWorksheet?.rowHeight(number) ?? 20) * scale)
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            if let rowPreview, rowPreview.row == row { return rowPreview.height }
            return height(at: row)
        }

        func limitHeight(_ height: CGFloat) -> CGFloat {
            let limits = Worksheet.rowResizeLimits
            return min(limits.upperBound * scale, max(limits.lowerBound * scale, height))
        }

        func previewRow(_ row: Int?, height: CGFloat?, in table: GridTable) {
            let previous = rowPreview?.row
            if let row, let height {
                rowPreview = (row, height)
            } else {
                rowPreview = nil
            }
            guard let changed = row ?? previous else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0
                table.noteHeightOfRows(withIndexesChanged: IndexSet(integer: changed))
                table.viewportChanged()
            }
        }

        func finishRow(_ row: Int, with height: CGFloat) {
            let number = visibleRows?[row] ?? row + 1
            workspace.resizeSheetRow(number, to: height / scale)
        }

        func finishColumn(_ column: NSTableColumn) -> Bool {
            guard let position = Int(column.identifier.rawValue) else { return false }
            return workspace.resizeSheetColumn(position, to: column.width / scale)
        }

        func tableView(_ tableView: NSTableView, shouldSelectRow row: Int) -> Bool { false }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column else { return nil }
            let id = NSUserInterfaceItemIdentifier("grid-cell")
            let cell = (tableView.makeView(withIdentifier: id, owner: nil) as? GridLabel) ?? GridLabel()
            cell.identifier = id
            let number = visibleRows?[row] ?? row + 1
            if let columnNumber = Int(column.identifier.rawValue), let currentWorksheet {
                let address = CellAddress(row: number, column: columnNumber)
                cell.inRange = selection?.contains(address) == true
                let style = currentWorksheet.cellStyle(address)
                let display = currentWorksheet.gridDisplay(address, style: style)
                cell.configure(display.text, label: address.label, selected: address == currentAddress,
                               header: false, style: style, rightAligned: display.rightAligned, scale: scale)
            } else {
                cell.inRange = false
                cell.configure(String(number), label: "第 \(number) 行", selected: false, header: true,
                               style: SheetCellStyle(), rightAligned: true, scale: scale)
            }
            return cell
        }

        func address(row: Int, column: Int) -> CellAddress? {
            guard row >= 0, row < (visibleRows?.count ?? rowLimit), columns.indices.contains(column - 1) else { return nil }
            return CellAddress(row: visibleRows?[row] ?? row + 1, column: columns[column - 1])
        }

        func rect(for range: GridSelection, in table: GridTable) -> NSRect? {
            guard let first = position(CellAddress(row: range.rows.lowerBound, column: range.columns.lowerBound)),
                  let last = position(CellAddress(row: range.rows.upperBound, column: range.columns.upperBound)) else { return nil }
            return table.frameOfCell(atColumn: first.1, row: first.0)
                .union(table.frameOfCell(atColumn: last.1, row: last.0))
        }

        var activePosition: (Int, Int)? { position(workspace.address) }

        // Count only displayed rows before a sheet coordinate, including
        // when the boundary itself is hidden by a filter.
        private func rowIndex(before number: Int) -> Int {
            guard let visibleRows else { return number - 1 }
            var low = 0, high = visibleRows.count
            while low < high {
                let mid = (low + high) / 2
                if visibleRows[mid] < number { low = mid + 1 } else { high = mid }
            }
            return low
        }

        private func position(_ cell: CellAddress) -> (Int, Int)? {
            guard let column = columns.firstIndex(of: cell.column) else { return nil }
            let row = rowIndex(before: cell.row)
            guard row >= 0, row < rowLimit else { return nil }
            if let visibleRows, row >= visibleRows.count || visibleRows[row] != cell.row { return nil }
            return (row, column + 1)
        }

        func magnify(_ amount: CGFloat) {
            workspace.setZoom(Int((CGFloat(workspace.gridZoomPercent) * (1 + amount)).rounded()))
        }

        func move(rows: Int, columns: Int) {
            let position = workspace.address
            let last = workspace.sheet?.mergedRange(at: position)?.last ?? position
            let targetRow = min(CellAddress.maxRow, max(1, (rows > 0 ? last.row : position.row) + rows))
            let targetColumn = min(CellAddress.maxColumn, max(1, (columns > 0 ? last.column : position.column) + columns))
            let row = rows == 0 ? position.row : workspace.nextVisibleRow(from: targetRow, direction: rows)
            let column = columns == 0 ? position.column : workspace.nextVisibleColumn(from: targetColumn, direction: columns)
            workspace.selectCell(CellAddress(row: row, column: column))
        }
    }

    final class GridLabel: NSView {
        private let label = NSTextField(labelWithString: "")
        private var style = SheetCellStyle()
        private var left: NSLayoutConstraint?
        private var right: NSLayoutConstraint?
        private var top: NSLayoutConstraint?
        private var midpoint: NSLayoutConstraint?
        private var bottom: NSLayoutConstraint?
        private var zoom: CGFloat = 1
        private var header = false
        var selected = false { didSet { if oldValue != selected { needsDisplay = true } } }
        var inRange = false { didSet { if oldValue != inRange { needsDisplay = true } } }

        override init(frame: NSRect) {
            super.init(frame: frame)
            label.maximumNumberOfLines = 1
            label.translatesAutoresizingMaskIntoConstraints = false
            addSubview(label)
            let left = label.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 4)
            let right = label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -4)
            let top = label.topAnchor.constraint(equalTo: topAnchor)
            let midpoint = label.centerYAnchor.constraint(equalTo: centerYAnchor)
            let bottom = label.bottomAnchor.constraint(equalTo: bottomAnchor)
            let height = label.heightAnchor.constraint(lessThanOrEqualTo: heightAnchor)
            NSLayoutConstraint.activate([left, right, height, midpoint])
            self.left = left
            self.right = right
            self.top = top
            self.midpoint = midpoint
            self.bottom = bottom
        }

        required init?(coder: NSCoder) { nil }

        func configure(_ text: String, label description: String, selected: Bool, header: Bool,
                       style: SheetCellStyle, rightAligned: Bool, scale: CGFloat) {
            self.style = style
            self.header = header
            self.selected = selected
            zoom = scale
            let inset = max(2, 4 * scale)
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = style.horizontal ?? (rightAligned ? .right : .left)
            paragraph.lineBreakMode = style.wrap ? .byWordWrapping : .byTruncatingTail
            let font = header ? NSFont.monospacedDigitSystemFont(ofSize: max(6, 10 * scale), weight: .medium)
                : style.typeface.font(at: scale)
            let textColor = header ? NSColor.secondaryLabelColor : style.typeface.color ?? .black
            var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: textColor, .paragraphStyle: paragraph]
            if style.typeface.underlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.typeface.struck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            label.maximumNumberOfLines = style.wrap ? 0 : 1
            label.lineBreakMode = paragraph.lineBreakMode
            label.attributedStringValue = NSAttributedString(string: text, attributes: attributes)
            label.setAccessibilityLabel(description + (text.isEmpty ? "，空白" : "，" + text))
            let indentation = min(CGFloat(style.indent) * 8 * scale, 26 * scale)
            left?.constant = inset + (paragraph.alignment == .right ? 0 : indentation)
            right?.constant = -inset - (paragraph.alignment == .right ? indentation : 0)
            top?.isActive = false
            midpoint?.isActive = false
            bottom?.isActive = false
            if header || ["center", "distributed", "justify"].contains(style.vertical) {
                midpoint?.isActive = true
            } else if style.vertical == "top" {
                top?.isActive = true
            } else {
                bottom?.isActive = true
            }
            needsDisplay = true
        }

        static func drawBox(_ bounds: NSRect, style: SheetCellStyle, header: Bool, zoom: CGFloat, flipped: Bool) {
            (header ? NSColor.controlBackgroundColor : style.fill ?? .white).setFill()
            bounds.fill()
            for (side, edge) in style.edges {
                let width: CGFloat = ["thick", "double"].contains(edge.style) ? 2 : edge.style.hasPrefix("medium") ? 1.45 : 0.85
                let inset = max(0.6, width * zoom / 2)
                let box = bounds.insetBy(dx: inset, dy: inset)
                let path = NSBezierPath()
                switch side {
                case "left": path.move(to: CGPoint(x: box.minX, y: box.minY)); path.line(to: CGPoint(x: box.minX, y: box.maxY))
                case "right": path.move(to: CGPoint(x: box.maxX, y: box.minY)); path.line(to: CGPoint(x: box.maxX, y: box.maxY))
                case "top":
                    let y = flipped ? box.minY : box.maxY
                    path.move(to: CGPoint(x: box.minX, y: y)); path.line(to: CGPoint(x: box.maxX, y: y))
                default:
                    let y = flipped ? box.maxY : box.minY
                    path.move(to: CGPoint(x: box.minX, y: y)); path.line(to: CGPoint(x: box.maxX, y: y))
                }
                if edge.style.lowercased().contains("dash") { path.setLineDash([3 * zoom, 2 * zoom], count: 2, phase: 0) }
                if edge.style == "dotted" { path.setLineDash([zoom, 2 * zoom], count: 2, phase: 0) }
                edge.color.setStroke()
                path.lineWidth = max(0.75, width * zoom)
                path.stroke()
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            Self.drawBox(bounds, style: style, header: header, zoom: zoom, flipped: isFlipped)
            if inRange && !selected {
                NSColor.systemTeal.withAlphaComponent(0.22).setFill()
                bounds.fill()
            }
            if selected {
                NSColor.systemTeal.setStroke()
                let outline = NSBezierPath(rect: bounds.insetBy(dx: 1, dy: 1))
                outline.lineWidth = 1.7
                outline.stroke()
            }
        }
    }
}


struct LocalQuickLookView: NSViewRepresentable {
    let url: URL

    func makeNSView(context: Context) -> QLPreviewView {
        let view = QLPreviewView(frame: .zero, style: .normal)!
        view.previewItem = url as NSURL
        return view
    }

    func updateNSView(_ view: QLPreviewView, context: Context) {}
    static func dismantleNSView(_ view: QLPreviewView, coordinator: ()) { view.close() }
}
