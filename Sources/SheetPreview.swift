import AppKit
import CoreText

/// Layout is read from an isolated workbook, so the grid can keep editing while a page is drawn.
struct SheetPreview {
    static func render(_ snapshot: OfficePackage.Snapshot, path: String) throws -> Data {
        try Task.checkCancellation()
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("sheet-preview-" + UUID().uuidString)
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let url = folder.appendingPathComponent("preview.xlsx")
        try snapshot.write(to: url)
        try Task.checkCancellation()
        let book = try Workbook(url)
        guard let reference = book.sheets.first(where: { $0.path == path }) else {
            throw OfficeError("未找到要预览的工作表。")
        }
        return try SheetPreview(book, reference).pdf()
    }

    private let sheet: Worksheet
    private let paper: CGSize
    private let printable: CGRect
    private let root: XMLElement
    private let areas: [CGRect]
    private let x, y: [CGFloat]
    private let drawings: [SheetDrawing]
    private let cells: [CellAddress]
    private let merged: [CellAddress: CellAddress]

    private init(_ book: Workbook, _ reference: Workbook.Sheet) throws {
        let sheet = try book.worksheet(reference)
        self.sheet = sheet
        guard let root = sheet.document.rootElement() else { throw OfficeError("工作表内容不可用。") }
        self.root = root
        let setup = root.child("pageSetup")
        let portrait: CGSize
        switch setup?.attr("paperSize") {
        case "1": portrait = CGSize(width: 612, height: 792)
        case "5": portrait = CGSize(width: 612, height: 1008)
        case "8": portrait = CGSize(width: 842, height: 1191)
        case "11": portrait = CGSize(width: 420, height: 595)
        default: portrait = CGSize(width: 595, height: 842)
        }
        let paper = setup?.attr("orientation") == "landscape"
            ? CGSize(width: portrait.height, height: portrait.width) : portrait
        self.paper = paper
        let margins = root.child("pageMargins")
        func margin(_ name: String, _ fallback: CGFloat) -> CGFloat {
            guard let value = margins?.attr(name).flatMap(Double.init), (0...4).contains(value) else { return fallback }
            return value * 72
        }
        let left = margin("left", 36), top = margin("top", 42)
        printable = CGRect(x: left, y: top, width: paper.width - left - margin("right", 36),
                           height: paper.height - top - margin("bottom", 42))
        guard printable.size.width > 40, printable.size.height > 40 else { throw OfficeError("工作表页边距超出纸张大小。") }

        let objects = try SheetDrawing.read(book, reference, root: root)
        var merged: [CellAddress: CellAddress] = [:]
        for (a, b) in sheet.merges where a.column <= b.column && a.row <= b.row { merged[a] = b }
        self.merged = merged
        let cells = sheet.layoutCells.filter {
            $0.column <= CellAddress.maxColumn && !sheet.isHidden($0.row) && !sheet.isColumnHidden($0.column)
        }
            .sorted { ($0.row, $0.column) < ($1.row, $1.column) }
        self.cells = cells
        // Don't expand a declared dimension (often XFD1048576) into a dense grid.
        let ranges = (book.printArea(for: reference) ?? "").components(separatedBy: ",").compactMap { item -> (CellAddress, CellAddress)? in
            guard let ref = item.components(separatedBy: "!").last,
                  let pair = Worksheet.range(ref.replacingOccurrences(of: "$", with: "")),
                  pair.0.row <= pair.1.row, pair.0.column <= pair.1.column else { return nil }
            return pair
        }
        var maxRow = cells.last?.row ?? 1, maxCol = cells.map(\.column).max() ?? 1
        for end in Array(merged.values) + objects.flatMap({ [$0.start, $0.end] }) {
            maxRow = max(maxRow, end.row)
            maxCol = max(maxCol, end.column)
        }
        maxRow = min(CellAddress.maxRow, maxRow)
        maxCol = min(CellAddress.maxColumn, maxCol)
        var xs: [CGFloat] = [0], ys: [CGFloat] = [0]
        for column in 1...maxCol {
            xs.append(xs.last! + (sheet.isColumnHidden(column) ? 0 : sheet.columnWidth(column) * 0.75))
        }
        for row in 1...maxRow {
            if row % 1024 == 0 { try Task.checkCancellation() }
            ys.append(ys.last! + (sheet.isHidden(row) ? 0 : sheet.rowHeight(row)))
        }
        x = xs
        y = ys
        let drawings = objects.map { $0.positioned(x: xs, y: ys) }
        self.drawings = drawings
        let extent = drawings.reduce(CGRect(x: 0, y: 0, width: max(1, xs.last!), height: max(1, ys.last!))) {
            $0.union($1.frame)
        }
        let specified = ranges.compactMap { a, b -> CGRect? in
            guard a.row <= maxRow, a.column <= maxCol else { return nil }
            let start = CGPoint(x: xs[a.column - 1], y: ys[a.row - 1])
            let right = b.column > maxCol ? extent.maxX : xs[b.column]
            let bottom = b.row > maxRow ? extent.maxY : ys[b.row]
            guard right > start.x, bottom > start.y else { return nil }
            return CGRect(x: start.x, y: start.y, width: right - start.x, height: bottom - start.y)
        }
        areas = specified.isEmpty ? [extent] : specified
    }

    // Break on cell boundaries, taking explicit breaks into account.
    private func slices(_ axis: [CGFloat], start: CGFloat, end: CGFloat, length: CGFloat,
                        breaks: String) throws -> [Range<CGFloat>] {
        let manual = Set((root.child(breaks)?.namedChildren("brk") ?? []).compactMap { $0.attr("id").flatMap(Int.init) })
        var result: [Range<CGFloat>] = []
        var lower = start, previous = start
        for (i, point) in axis.enumerated() where point > start && point < end {
            if point - lower > length + 0.01 && previous > lower {
                result.append(lower..<previous)
                lower = previous
            }
            if manual.contains(i) && point > lower {
                result.append(lower..<point)
                lower = point
            }
            previous = point
            if result.count > 2000 { throw OfficeError("分页过多，请缩小打印区域。") }
        }
        if end - lower > length + 0.01 && previous > lower {
            result.append(lower..<previous)
            lower = previous
        }
        while end - lower > length + 0.01 {
            guard result.count < 2000 else { throw OfficeError("分页过多，请缩小打印区域。") }
            result.append(lower..<(lower + length))
            lower += length
        }
        if end > lower { result.append(lower..<end) }
        return result
    }

    private func scale(for area: CGRect) -> CGFloat {
        let setup = root.child("pageSetup")
        let fit = ["1", "true"].contains(root.child("sheetPr")?.child("pageSetUpPr")?.attr("fitToPage") ?? "")
        let width = printable.width / area.width
        var scale: CGFloat = 1
        if fit {
            let cols = setup?.attr("fitToWidth").flatMap(Int.init) ?? 1
            let rows = setup?.attr("fitToHeight").flatMap(Int.init) ?? 1
            if cols > 0 { scale = min(scale, width * CGFloat(cols)) }
            if rows > 0 { scale = min(scale, printable.height / area.height * CGFloat(rows)) }
        } else if let percent = setup?.attr("scale").flatMap(Double.init), (10...400).contains(percent) {
            scale = percent / 100
        } else if width >= 0.35 {
            scale = min(1, width)
        }
        // A single row or column must never be cropped by a page break.
        let widest = zip(x, x.dropFirst()).map { $1 - $0 }.max() ?? 1
        let tallest = zip(y, y.dropFirst()).map { $1 - $0 }.max() ?? 1
        return max(0.01, min(scale, printable.width / max(widest, 1), printable.height / max(tallest, 1)))
    }

    private func pdf() throws -> Data {
        var box = CGRect(origin: .zero, size: paper)
        let data = NSMutableData()
        guard let sink = CGDataConsumer(data: data), let context = CGContext(consumer: sink, mediaBox: &box, nil) else {
            throw OfficeError("无法创建工作表版式。")
        }
        var pageCount = 0
        for area in areas {
            let factor = scale(for: area)
            let widths = try slices(x, start: area.minX, end: area.maxX, length: printable.width / factor, breaks: "colBreaks")
            let heights = try slices(y, start: area.minY, end: area.maxY, length: printable.height / factor, breaks: "rowBreaks")
            pageCount += widths.count * heights.count
            guard pageCount <= 2000 else { throw OfficeError("工作表超过 2,000 页，请缩小打印区域。") }
            let across = root.child("pageSetup")?.attr("pageOrder") == "overThenDown"
            for i in 0..<(widths.count * heights.count) {
                try Task.checkCancellation()
                let col = widths[across ? i % widths.count : i / heights.count]
                let row = heights[across ? i / widths.count : i % heights.count]
                let tile = CGRect(x: col.lowerBound, y: row.lowerBound, width: col.upperBound - col.lowerBound,
                                  height: row.upperBound - row.lowerBound)
                try autoreleasepool {
                    context.beginPDFPage(nil)
                    context.saveGState()
                    NSGraphicsContext.saveGraphicsState()
                    defer {
                        NSGraphicsContext.restoreGraphicsState()
                        context.restoreGState()
                        context.endPDFPage()
                    }
                    let options = root.child("printOptions")
                    let dx = options?.attr("horizontalCentered") == "1" ? (printable.width - tile.width * factor) / 2 : 0
                    let dy = options?.attr("verticalCentered") == "1" ? (printable.height - tile.height * factor) / 2 : 0
                    context.translateBy(x: printable.minX + dx, y: paper.height - printable.minY - dy)
                    context.scaleBy(x: factor, y: -factor)
                    context.translateBy(x: -tile.minX, y: -tile.minY)
                    context.clip(to: tile)
                    NSGraphicsContext.current = NSGraphicsContext(cgContext: context, flipped: true)
                    try draw(tile, in: context)
                }
            }
        }
        context.closePDF()
        return data as Data
    }

    private func rect(_ a: CellAddress, _ b: CellAddress) -> CGRect {
        let left = x[a.column - 1], top = y[a.row - 1]
        return CGRect(x: left, y: top, width: x[b.column] - left, height: y[b.row] - top)
    }

    private func draw(_ tile: CGRect, in context: CGContext) throws {
        // Binary search the sparse cell list for the first visible row of this page.
        var lo = 0, hi = cells.count
        while lo < hi {
            let mid = (lo + hi) / 2
            if y[cells[mid].row] <= tile.minY { lo = mid + 1 } else { hi = mid }
        }
        var visible: [CellAddress] = []
        for a in cells.dropFirst(lo) {
            if y[a.row - 1] >= tile.maxY { break }
            if x[a.column] > tile.minX && x[a.column - 1] < tile.maxX { visible.append(a) }
        }
        for (a,b) in merged where (x[a.column] <= tile.minX || y[a.row] <= tile.minY) && rect(a,b).intersects(tile) {
            if !sheet.isHidden(a.row) && !sheet.isColumnHidden(a.column) { visible.append(a) }
        }
        let entries = visible.compactMap { address -> (CellAddress, CGRect, SheetCellStyle)? in
            if let area = sheet.mergedRange(at: address), area.first != address { return nil }
            return (address, rect(address, merged[address] ?? address), sheet.cellStyle(address))
        }
        if ["1", "true"].contains(root.child("printOptions")?.attr("gridLines") ?? "") {
            context.setLineWidth(0.4)
            context.setStrokeColor(gray: 0.77, alpha: 1)
            for pos in x where pos >= tile.minX && pos <= tile.maxX {
                context.move(to: CGPoint(x: pos, y: tile.minY))
                context.addLine(to: CGPoint(x: pos, y: tile.maxY))
            }
            for pos in y where pos >= tile.minY && pos <= tile.maxY {
                context.move(to: CGPoint(x: tile.minX, y: pos))
                context.addLine(to: CGPoint(x: tile.maxX, y: pos))
            }
            context.strokePath()
        }
        for (address, box, style) in entries {
            if let color = style.fill ?? (merged[address] == nil ? nil : NSColor.white) {
                context.setFillColor(color.cgColor)
                context.fill(box)
            }
        }
        for (address, box, style) in entries {
            try Task.checkCancellation()
            for (side, edge) in style.edges { drawBorder(edge, side, box, context) }
            let value = sheet.gridDisplay(address, style: style)
            guard !value.text.isEmpty else { continue }
            var textBox = box
            if merged[address] == nil && !value.rightAligned && !style.wrap &&
                (style.horizontal == nil || style.horizontal == .left) {
                var c = address.column + 1
                let targetWidth = min(tile.maxX - box.minX, CGFloat(value.text.utf16.count + 1) * style.typeface.size + 4)
                while c < x.count && textBox.width < targetWidth {
                    let next = CellAddress(row: address.row, column: c)
                    if merged[next] != nil || !sheet.display(next).isEmpty || sheet.cellStyle(next).fill != nil { break }
                    textBox.size.width = x[c] - box.minX
                    c += 1
                }
            }
            drawText(value.text, numeric: value.rightAligned, style: style, box: textBox, context: context)
        }
        for object in drawings where object.frame.intersects(tile) { object.draw(context) }
    }

    private func drawBorder(_ edge: SheetCellStyle.Edge, _ side: String, _ box: CGRect, _ ctx: CGContext) {
        let horizontal = side == "top" || side == "bottom"
        let start = CGPoint(x: side == "right" ? box.maxX : box.minX, y: side == "bottom" ? box.maxY : box.minY)
        let end = CGPoint(x: horizontal ? box.maxX : start.x, y: horizontal ? start.y : box.maxY)
        ctx.saveGState()
        ctx.setStrokeColor(edge.color.cgColor)
        let kind = edge.style.lowercased()
        ctx.setLineWidth(kind == "thick" ? 2 : kind.contains("medium") ? 1.3 : 0.65)
        if kind.contains("dash") { ctx.setLineDash(phase: 0, lengths: [3, 2]) }
        if kind == "dotted" { ctx.setLineDash(phase: 0, lengths: [1, 1]) }
        ctx.move(to: start)
        ctx.addLine(to: end)
        ctx.strokePath()
        ctx.restoreGState()
    }

    private func drawText(_ string: String, numeric: Bool, style: SheetCellStyle, box: CGRect, context: CGContext) {
        let face = style.typeface
        let align = style.horizontal ?? (numeric ? .right : .left)
        let indent = CGFloat(style.indent) * face.size
        var content = box.insetBy(dx: 2, dy: 0)
        if align == .left { content.origin.x += indent }
        content.size.width -= indent
        guard content.size.width > 0 else { return }
        let paragraph = NSMutableParagraphStyle()
        paragraph.alignment = align
        paragraph.lineBreakMode = style.wrap && !numeric ? .byWordWrapping : .byTruncatingTail
        let base = face.family.flatMap { NSFont(name: $0, size: face.size) } ?? NSFont.systemFont(ofSize: face.size)
        var traits: CTFontSymbolicTraits = []
        if face.bold { traits.insert(.traitBold) }
        if face.italic { traits.insert(.traitItalic) }
        let font = CTFontCreateCopyWithSymbolicTraits(base, face.size, nil, traits, traits) ?? base
        var attributes: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: face.color ?? NSColor.black,
                                                         .paragraphStyle: paragraph]
        if face.underlined { attributes[.underlineStyle] = NSUnderlineStyle.single.rawValue }
        if face.struck { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        var text = NSAttributedString(string: string, attributes: attributes)
        let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .usesFontLeading, .truncatesLastVisibleLine]
        if numeric || !style.wrap {
            let needed = text.size().width
            if needed > content.width {
                let ratio = (content.width - 0.5) / needed
                if ratio >= (numeric ? 0.55 : 0.75) {
                    attributes[.font] = CTFontCreateCopyWithAttributes(font, face.size * ratio, nil, nil)
                    text = NSAttributedString(string: string, attributes: attributes)
                }
                // A clipped monetary amount could be mistaken for a different number.
                if numeric && text.size().width > content.width {
                    text = NSAttributedString(string: "###", attributes: attributes)
                }
            }
        }
        let height = text.boundingRect(with: content.size, options: options).height
        let extra = max(0, content.height - height)
        content.origin.y += style.vertical == "center" ? extra / 2 : style.vertical == "top" ? 0 : extra
        content.size.height = max(1, content.height - (content.origin.y - box.origin.y))
        context.saveGState()
        context.clip(to: box)
        text.draw(with: content, options: options)
        context.restoreGState()
    }
}
