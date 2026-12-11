import AppKit
import PDFKit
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
        table.toolTip = "拖动列标题右边线调整列宽，拖动行号下边线调整行高"
        scroll.documentView = table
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
        override func mouseDown(with event: NSEvent) {
            guard let table = tableView as? GridTable, let handler = table.handler, handler.canResize else {
                super.mouseDown(with: event)
                return
            }
            let point = convert(event.locationInWindow, from: nil)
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

    final class GridTable: NSTableView {
        weak var handler: Coordinator?

        override func resetCursorRects() {
            super.resetCursorRects()
            guard handler?.canResize == true, !tableColumns.isEmpty else { return }
            let gutter = rect(ofColumn: 0)
            let visible = visibleRect
            guard visible.intersects(gutter) else { return }
            let nearby = rows(in: visible.insetBy(dx: 0, dy: -5))
            guard nearby.location != NSNotFound else { return }
            for row in nearby.location..<NSMaxRange(nearby) {
                let edge = rect(ofRow: row).maxY
                let grip = NSRect(x: gutter.minX, y: edge - 4, width: gutter.width, height: 8)
                addCursorRect(grip, cursor: .resizeUpDown)
            }
        }

        override func mouseDown(with event: NSEvent) {
            let point = convert(event.locationInWindow, from: nil)
            let row = row(at: point)
            let column = column(at: point)
            if column == 0, let handler, handler.canResize {
                let above = self.row(at: NSPoint(x: point.x, y: point.y - 4))
                if above >= 0, abs(rect(ofRow: above).maxY - point.y) <= 4 {
                    dragRow(above, startingAt: event, with: handler)
                    return
                }
            }
            if row >= 0 && column > 0 {
                window?.makeFirstResponder(self)
                handler?.select(row: row, column: column)
                return
            }
            super.mouseDown(with: event)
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

        @objc func paste(_ sender: Any?) { handler?.paste() }

        override func magnify(with event: NSEvent) { handler?.magnify(event.magnification) }

        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 123: handler?.move(rows: 0, columns: -1)
            case 124: handler?.move(rows: 0, columns: 1)
            case 125: handler?.move(rows: 1, columns: 0)
            case 126: handler?.move(rows: -1, columns: 0)
            default: super.keyDown(with: event)
            }
        }
    }

    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        private let workspace: Workspace
        private var currentWorksheet: Worksheet?
        private var currentRevision = -1
        private var currentColumn = 0
        private var currentAddress: CellAddress?
        private var lastScrollRequest = 0
        private var visibleRows: [Int]?
        private var columns: [Int] = []
        private var rowLimit = 1
        private var currentVisibility = -1
        private var currentLayout = -1
        private var scale: CGFloat = 1
        private var rowPreview: (row: Int, height: CGFloat)?
        var canResize: Bool { currentWorksheet?.canResize == true }

        init(_ workspace: Workspace) { self.workspace = workspace }

        func update(_ table: GridTable) {
            let previous = currentAddress
            let changesInColumns = currentColumn != workspace.columnStart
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
                let end = min(currentColumn + 23, CellAddress.maxColumn)
                columns = (currentColumn...end).filter { currentWorksheet?.isColumnHidden($0) != true }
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
            let newLimit = min(CellAddress.maxRow, max((currentWorksheet?.lastRow ?? 1) + 30, workspace.address.row + 30))
            let visibility = currentWorksheet?.visibilityRevision ?? 0
            let rowMappingChanged = changesInSheet || currentVisibility != visibility || rowLimit != newLimit
            if rowMappingChanged {
                currentVisibility = visibility
                rowLimit = newLimit
                visibleRows = currentWorksheet?.visibleRows(upTo: rowLimit)
            }
            if changesInColumns || rowMappingChanged || currentRevision != workspace.revision || cellChanged || scaleChanged {
                currentRevision = workspace.revision
                table.reloadData()
            }
            let scrollRequested = lastScrollRequest != workspace.sheetScrollRequest
            lastScrollRequest = workspace.sheetScrollRequest
            if changesInColumns || changesInSheet || cellChanged || scaleChanged || scrollRequested {
                if let visibleRows {
                    if let position = visibleRows.firstIndex(of: workspace.address.row) { table.scrollRowToVisible(position) }
                } else {
                    table.scrollRowToVisible(workspace.address.row - 1)
                }
                if let column = columns.firstIndex(of: workspace.address.column) {
                    if column == 0, let scrolling = table.enclosingScrollView {
                        let clip = scrolling.contentView
                        clip.scroll(to: NSPoint(x: 0, y: clip.bounds.minY))
                        scrolling.reflectScrolledClipView(clip)
                    } else {
                        table.scrollColumnToVisible(column + 1)
                    }
                }
            }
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
                let style = currentWorksheet.cellStyle(address)
                let display = currentWorksheet.gridDisplay(address, style: style)
                cell.configure(display.text, label: address.label, selected: address == currentAddress,
                               header: false, style: style, rightAligned: display.rightAligned, scale: scale)
            } else {
                cell.configure(String(number), label: "第 \(number) 行", selected: false, header: true,
                               style: SheetCellStyle(), rightAligned: true, scale: scale)
            }
            return cell
        }

        func select(row: Int, column: Int) {
            guard columns.indices.contains(column - 1) else { return }
            workspace.selectCell(CellAddress(row: visibleRows?[row] ?? row + 1, column: columns[column - 1]))
        }

        func paste() { workspace.pasteCells() }

        func magnify(_ amount: CGFloat) {
            workspace.setZoom(Int((CGFloat(workspace.gridZoomPercent) * (1 + amount)).rounded()))
        }

        func move(rows: Int, columns: Int) {
            let position = workspace.address
            let targetRow = min(CellAddress.maxRow, max(1, position.row + rows))
            let targetColumn = min(CellAddress.maxColumn, max(1, position.column + columns))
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
        private var selected = false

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

        override func draw(_ dirtyRect: NSRect) {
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
                case "top": path.move(to: CGPoint(x: box.minX, y: box.maxY)); path.line(to: CGPoint(x: box.maxX, y: box.maxY))
                default: path.move(to: CGPoint(x: box.minX, y: box.minY)); path.line(to: CGPoint(x: box.maxX, y: box.minY))
                }
                if edge.style.lowercased().contains("dash") { path.setLineDash([3 * zoom, 2 * zoom], count: 2, phase: 0) }
                if edge.style == "dotted" { path.setLineDash([zoom, 2 * zoom], count: 2, phase: 0) }
                edge.color.setStroke()
                path.lineWidth = max(0.75, width * zoom)
                path.stroke()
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
