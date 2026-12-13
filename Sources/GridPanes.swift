import AppKit

extension SheetGrid {
    // Geometry is in document coordinates. Drawing, mouse tracking and the
    // editor must all use the same transform, including the row-number gutter.
    struct PaneGeometry {
        let viewport: NSRect
        let rowCount: Int
        let columnCount: Int
        let width: CGFloat
        let height: CGFloat

        init(_ table: GridTable) {
            var box = table.visibleRect
            if let header = table.headerView, header.superview != nil {
                let top = max(0, table.convert(header.bounds, from: header).maxY)
                let bottom = box.maxY
                box.origin.y = max(box.minY, top)
                box.size.height = max(0, bottom - box.minY)
            }
            viewport = box
            // Temporarily release an axis that would cover the entire viewport.
            // Resizing or zooming out restores it without changing the workbook.
            let cols = table.handler?.frozenColumnCount ?? 0
            let rows = table.handler?.frozenRowCount ?? 0
            let x = cols > 0 && cols < table.numberOfColumns ? table.rect(ofColumn: cols).maxX : 0
            let y = rows > 0 && rows <= table.numberOfRows ? table.rect(ofRow: rows - 1).maxY : 0
            width = x + 36 <= box.width ? x : 0
            height = y + 20 <= box.height ? y : 0
            columnCount = width > 0 ? cols : 0
            rowCount = height > 0 ? rows : 0
        }

        func logical(_ point: NSPoint) -> NSPoint {
            var result = point
            if width > 0 && point.x < viewport.minX + width { result.x -= viewport.minX }
            if height > 0 && point.y < viewport.minY + height { result.y -= viewport.minY }
            return result
        }

        func displayed(_ original: NSRect) -> NSRect? {
            var rect = original
            if width > 0 {
                if rect.minX < width {
                    rect.origin.x += viewport.minX
                    if original.maxX > width { rect.size.width = max(viewport.minX + width, original.maxX) - rect.minX }
                }
                else if rect.minX < viewport.minX + width {
                    let right = rect.maxX
                    rect.origin.x = viewport.minX + width
                    rect.size.width = right - rect.minX
                }
            }
            if height > 0 {
                if rect.minY < height {
                    rect.origin.y += viewport.minY
                    if original.maxY > height { rect.size.height = max(viewport.minY + height, original.maxY) - rect.minY }
                }
                else if rect.minY < viewport.minY + height {
                    let bottom = rect.maxY
                    rect.origin.y = viewport.minY + height
                    rect.size.height = bottom - rect.minY
                }
            }
            // CGRect.width/height standardize negative extents. A cell hidden
            // entirely behind the divider must not expose an editor or fill handle.
            return rect.size.width > 0 && rect.size.height > 0 ? rect : nil
        }
    }

    // Only paint the visible strips and merged cells. NSTableView continues
    // recycling ordinary cells, even when the worksheet has many rows.
    final class GridSurface: NSView {
        weak var table: GridTable?
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func refresh(_ table: GridTable) {
            guard let sheet = table.handler?.workspace.sheet, let clip = table.superview,
                  !sheet.frozen.isEmpty || !sheet.merges.isEmpty else {
                isHidden = true
                return
            }
            self.table = table
            if superview == nil { clip.addSubview(self, positioned: .above, relativeTo: table) }
            let port = PaneGeometry(table).viewport
            frame = table.convert(port, to: clip)
            bounds = port
            isHidden = false
            needsDisplay = true
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let table, let handler = table.handler, let sheet = handler.workspace.sheet,
                  table.numberOfRows > 0, table.numberOfColumns > 1 else { return }
            let geometry = PaneGeometry(table)
            let x = geometry.width, y = geometry.height
            let left = bounds.minX, top = bounds.minY
            let zoom = CGFloat(handler.workspace.gridZoomPercent) / 100
            let grid = sheet.showGridLines ? table.gridColor : .white
            let selected = handler.workspace.selection

            func paint(_ row: Int, _ col: Int, _ box: NSRect) {
                guard let address = handler.address(row: row, column: max(1, col)) else { return }
                let header = col == 0
                let style = header ? SheetCellStyle() : sheet.cellStyle(address)
                let content = header ? (String(address.row), true) : sheet.gridDisplay(address, style: style)
                drawCell(box, content.0, content.1, style, zoom, header: header,
                         tint: !header && selected.contains(address) && address != handler.workspace.address)
            }

            func region(_ area: NSRect, pinnedX: Bool, pinnedY: Bool) {
                guard area.width > 0, area.height > 0, area.intersects(dirtyRect) else { return }
                NSGraphicsContext.saveGraphicsState()
                defer { NSGraphicsContext.restoreGraphicsState() }
                area.clip()
                let dx = pinnedX ? left : 0, dy = pinnedY ? top : 0
                let source = area.offsetBy(dx: -dx, dy: -dy)
                let rows = table.rows(in: source)
                if pinnedX || pinnedY {
                    grid.setFill()
                    area.fill()
                    if rows.location != NSNotFound {
                        let columns = table.columnIndexes(in: source)
                        for row in rows.location..<NSMaxRange(rows) {
                            for column in columns {
                                let box = table.frameOfCell(atColumn: column, row: row).offsetBy(dx: dx, dy: dy)
                                paint(row, column, box)
                            }
                        }
                    }
                }
                guard rows.location != NSNotFound, rows.length > 0,
                      let start = handler.address(row: rows.location, column: 1),
                      let end = handler.address(row: NSMaxRange(rows) - 1, column: 1) else { return }
                for range in sheet.mergedRanges(in: start.row...end.row) {
                    let a = range.first
                    guard let box = handler.rect(for: range, in: table), source.intersects(box) else { continue }
                    let style = sheet.cellStyle(a)
                    let value = sheet.gridDisplay(a, style: style)
                    drawCell(box.offsetBy(dx: dx, dy: dy), value.text, value.rightAligned, style, zoom,
                             header: false, tint: selected.intersects(range) && !range.contains(handler.workspace.address))
                }
            }

            region(NSRect(x: left + x, y: top + y, width: bounds.width - x, height: bounds.height - y), pinnedX: false, pinnedY: false)
            region(NSRect(x: left + x, y: top, width: bounds.width - x, height: y), pinnedX: false, pinnedY: true)
            region(NSRect(x: left, y: top + y, width: x, height: bounds.height - y), pinnedX: true, pinnedY: false)
            region(NSRect(x: left, y: top, width: x, height: y), pinnedX: true, pinnedY: true)
            NSColor(srgbRed: 0.28, green: 0.50, blue: 0.47, alpha: 1).setFill()
            if x > 0 { NSRect(x: left + x - 1, y: top, width: 1.5, height: bounds.height).fill() }
            if y > 0 { NSRect(x: left, y: top + y - 1, width: bounds.width, height: 1.5).fill() }
        }

        private func drawCell(_ box: NSRect, _ text: String, _ numeric: Bool, _ style: SheetCellStyle,
                              _ scale: CGFloat, header: Bool, tint: Bool) {
            NSGraphicsContext.saveGraphicsState()
            defer { NSGraphicsContext.restoreGraphicsState() }
            box.clip()
            GridLabel.drawBox(box, style: style, header: header, zoom: scale, flipped: true)
            if tint {
                NSColor.systemTeal.withAlphaComponent(0.22).setFill()
                box.fill()
            }
            guard !text.isEmpty else { return }
            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = style.horizontal ?? (numeric ? .right : .left)
            paragraph.lineBreakMode = style.wrap ? .byWordWrapping : .byTruncatingTail
            let font = header ? NSFont.monospacedDigitSystemFont(ofSize: max(6, 10 * scale), weight: .medium)
                              : style.typeface.font(at: scale)
            var attrs: [NSAttributedString.Key: Any] = [.font: font, .paragraphStyle: paragraph,
                .foregroundColor: header ? NSColor.secondaryLabelColor : style.typeface.color ?? .black]
            if style.typeface.underlined { attrs[.underlineStyle] = NSUnderlineStyle.single.rawValue }
            if style.typeface.struck { attrs[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
            let value = NSAttributedString(string: text, attributes: attrs)
            var rect = box.insetBy(dx: max(2, 4 * scale), dy: 0)
            let indent = min(CGFloat(style.indent) * 8 * scale, 26 * scale)
            if paragraph.alignment != .right { rect.origin.x += indent }
            rect.size.width -= indent
            guard rect.width > 0 else { return }
            let options: NSString.DrawingOptions = [.usesLineFragmentOrigin, .truncatesLastVisibleLine]
            let h = ceil(value.boundingRect(with: NSSize(width: rect.width, height: rect.height), options: options).height)
            let spare = max(0, rect.height - h)
            if header || style.vertical == "center" { rect.origin.y += spare / 2 }
            else if style.vertical != "top" { rect.origin.y += spare }
            value.draw(with: rect, options: options)
        }
    }
}
