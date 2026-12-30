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

    // A span changes only the ink. Selection, editing, clipboard data and
    // accessibility still belong to the individual cells underneath it.
    struct TextSpan {
        let column: Int
        let source: NSRect
        let box: NSRect
        let rightLimit: CGFloat
        let text: String
        let style: SheetCellStyle
    }

    // Keep a bounded working set of row layouts. Column indices are view
    // indices, so filtered rows, hidden columns and page gaps matter.
    final class TextSpans {
        private var rows: [Int:[TextSpan]] = [:]

        func clear() { rows.removeAll(keepingCapacity: true) }

        func spans(_ row: Int, in table: GridTable, sheet: Worksheet, zoom: CGFloat) -> [TextSpan] {
            if let cached = rows[row] { return cached }
            guard let handler = table.handler, let first = handler.address(row: row, column: 1) else { return [] }
            let count = table.numberOfColumns
            var result: [TextSpan] = []
            var used = Set<Int>()
            let merges = sheet.mergedRanges(in: first.row...first.row)
            func blank(_ i: Int, _ a: CellAddress, _ origin: Int) -> Bool {
                guard i > 0, i < count, !used.contains(i),
                      let b = handler.address(row:row, column:i), b.column - a.column == i - origin,
                      !merges.contains(where: { $0.contains(b) }) else { return false }
                return sheet.isBlankForOverflow(b)
            }
            for i in 1..<count {
                guard let a = handler.address(row:row,column:i), sheet.hasGridText(a),
                      !merges.contains(where: { $0.contains(a) }) else { continue }
                let style = sheet.cellStyle(a)
                guard !style.wrap, style.horizontal != .justified else { continue }
                let align = style.horizontal ?? .left
                let left = align == .right || align == .center
                let right = align == .left || align == .center
                guard (!left || blank(i-1,a,i)) && (!right || blank(i+1,a,i)) else { continue }
                let text = sheet.display(a)
                guard !text.isEmpty, text.rangeOfCharacter(from: .newlines) == nil else { continue }
                let source = table.frameOfCell(atColumn:i,row:row)
                let required = (ceil((text as NSString).size(withAttributes:[.font:style.typeface.font]).width)
                                + 4 + CGFloat(style.indent) * style.typeface.size) * zoom
                guard required > source.width else { continue }
                let extra = (required - source.width) / (left && right ? 2 : 1)
                var lo = i, hi = i, box = source
                while left && source.minX - box.minX < extra && blank(lo-1,a,i) {
                    lo -= 1
                    box = box.union(table.frameOfCell(atColumn:lo,row:row))
                }
                while right && box.maxX - source.maxX < extra && blank(hi+1,a,i) {
                    hi += 1
                    box = box.union(table.frameOfCell(atColumn:hi,row:row))
                }
                if align == .center {
                    let half = min(source.minX - box.minX,box.maxX - source.maxX)
                    box = source.insetBy(dx:-half,dy:0)
                }
                guard box.width > source.width else { continue }
                used.formUnion(lo...hi)
                // A frozen title can stay in place while blank columns
                // slide underneath it. Stop before any data scrolling in.
                var end = hi
                if i <= handler.frozenColumnCount && hi > handler.frozenColumnCount {
                    while blank(end+1,a,i) { end += 1 }
                }
                let limit = table.frameOfCell(atColumn:end,row:row).maxX
                result.append(TextSpan(column:i,source:source,box:box,rightLimit:limit,text:text,style:style))
            }
            if rows.count >= 512 { clear() }
            rows[row] = result
            return result
        }
    }

    // Horizontal table scrolling can invalidate every visible cell, even
    // when no data changed. Only rasterize new, edited or resized views.
    class GridBacking: NSView {
        private var needsPixels = true
        func invalidate() {
            needsPixels = true
            needsDisplay = true
        }

        // Very large, zoomed cells should use AppKit's clipped drawing
        // path instead of allocating a full offscreen image.
        override var wantsUpdateLayer: Bool {
            bounds.width * bounds.height <= 2_000_000
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            invalidate()
        }

        override func setFrameSize(_ newSize: NSSize) {
            let changed = frame.size != newSize
            super.setFrameSize(newSize)
            if changed { invalidate() }
        }

        override func updateLayer() {
            guard let layer else { return }
            let scale = window?.backingScaleFactor ?? 1
            guard needsPixels || layer.contents == nil || layer.contentsScale != scale else { return }
            let w = Int(ceil(bounds.width*scale)), h = Int(ceil(bounds.height*scale))
            guard w > 0, h > 0, let ctx = CGContext(data:nil,width:w,height:h,bitsPerComponent:8,
                bytesPerRow:0,space:CGColorSpace(name:CGColorSpace.sRGB)!,
                bitmapInfo:CGBitmapInfo.byteOrder32Little.rawValue | CGImageAlphaInfo.noneSkipFirst.rawValue) else { return }
            // A zoomed row can end between device pixels. Cover the
            // entire opaque texture, including its rounded last pixel.
            ctx.setFillColor(gray:1,alpha:1)
            ctx.fill(CGRect(x:0,y:0,width:w,height:h))
            ctx.translateBy(x:0,y:CGFloat(h))
            ctx.scaleBy(x:CGFloat(w)/bounds.width,y:-CGFloat(h)/bounds.height)
            ctx.translateBy(x:-bounds.minX,y:-bounds.minY)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = NSGraphicsContext(cgContext:ctx,flipped:true)
            draw(bounds)
            NSGraphicsContext.restoreGraphicsState()
            layer.contentsScale = scale
            layer.contents = ctx.makeImage()
            needsPixels = false
        }
    }

    // AppKit keeps the pixels of each frozen strip on its own layer. On a
    // small scroll, move the backing view inside the clip instead of drawing
    // the same bitmap (or remeasuring all the cells) on every wheel event.
    private final class Strip: NSView {
        final class Content: GridBacking {
            weak var surface: GridSurface?
            override var isFlipped: Bool { true }
            // Offscreen snapshots may bypass Core Animation.
            override func draw(_ dirtyRect: NSRect) { surface?.render(dirtyRect.intersection(bounds),pinned:true) }
        }
        let content = Content()
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func place(_ area: NSRect, in surface: GridSurface, pinX: Bool, pinY: Bool) {
            guard area.size.width > 0, area.size.height > 0, let clip = surface.superview else {
                if superview != nil { removeFromSuperview() }
                return
            }
            if content.superview == nil {
                wantsLayer = true
                if #available(macOS 14, *) { clipsToBounds = true }
                layer?.masksToBounds = true
                content.surface = surface
                content.wantsLayer = true
                content.layerContentsRedrawPolicy = .onSetNeedsDisplay
                addSubview(content)
            }
            if superview == nil { clip.addSubview(self, positioned:.below, relativeTo:surface) }
            let target = surface.convert(area,to:clip)
            if frame != target { frame = target }
            let source = area.offsetBy(dx:pinX ? -surface.bounds.minX : 0,dy:pinY ? -surface.bounds.minY : 0)
            let repaint = !content.bounds.contains(source) ||
                content.bounds.width > source.width + 512 || content.bounds.height > source.height + 512
            let region = repaint ? source.insetBy(dx:pinX ? 0 : -192,dy:pinY ? 0 : -160).integral : content.bounds
            let position = region.offsetBy(dx:-source.minX,dy:-source.minY)
            if content.frame != position { content.frame = position }
            if repaint {
                content.bounds = region
                content.invalidate()
            }
        }
    }

    final class GridSurface: NSView {
        weak var table: GridTable?
        let spans = TextSpans()
        private let corner = Strip(), topRows = Strip(), leftColumns = Strip()

        func invalidate(layout: Bool) {
            if layout { spans.clear() }
            for strip in [corner,topRows,leftColumns] { strip.content.invalidate() }
            needsDisplay = true
        }

        override func viewDidChangeEffectiveAppearance() {
            super.viewDidChangeEffectiveAppearance()
            invalidate(layout:false)
        }
        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        func refresh(_ table: GridTable) {
            guard table.handler?.workspace.sheet != nil, let clip = table.superview else {
                for strip in [corner,topRows,leftColumns] { strip.removeFromSuperview() }
                isHidden = true
                return
            }
            self.table = table
            if superview == nil {
                wantsLayer = true
                clip.addSubview(self, positioned: .above, relativeTo: table)
            }
            let geometry = PaneGeometry(table)
            let port = geometry.viewport
            let target = table.convert(port, to: clip)
            if frame != target { frame = target }
            if bounds != port {
                bounds = port
                needsDisplay = true
            }
            isHidden = false
            let x = geometry.width, y = geometry.height
            corner.place(NSRect(origin:port.origin,size:NSSize(width:x,height:y)),in:self,pinX:true,pinY:true)
            topRows.place(NSRect(x:port.minX+x,y:port.minY,width:port.width-x,height:y),in:self,pinX:false,pinY:true)
            leftColumns.place(NSRect(x:port.minX,y:port.minY+y,width:x,height:port.height-y),in:self,pinX:true,pinY:false)
        }

        fileprivate func render(_ source: NSRect, pinned: Bool) {
            guard let table, let handler = table.handler, let sheet = handler.workspace.sheet,
                  table.numberOfRows > 0, table.numberOfColumns > 1 else { return }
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

            let rows = table.rows(in: source)
            if pinned {
                grid.setFill()
                source.fill()
                if rows.location != NSNotFound {
                    let columns = table.columnIndexes(in: source)
                    for row in rows.location..<NSMaxRange(rows) {
                        for column in columns {
                            paint(row, column, table.frameOfCell(atColumn:column,row:row))
                        }
                    }
                }
            }
            guard !sheet.merges.isEmpty, rows.location != NSNotFound, rows.length > 0,
                  let start = handler.address(row:rows.location,column:1),
                  let end = handler.address(row:NSMaxRange(rows)-1,column:1) else { return }
            for range in sheet.mergedRanges(in:start.row...end.row) {
                let a = range.first
                guard let box = handler.rect(for:range,in:table), source.intersects(box) else { continue }
                let style = sheet.cellStyle(a)
                let value = sheet.gridDisplay(a,style:style)
                drawCell(box,value.text,value.rightAligned,style,zoom,header:false,
                         tint:selected.intersects(range) && !range.contains(handler.workspace.address))
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard let table, let handler = table.handler, let sheet = handler.workspace.sheet,
                  table.numberOfRows > 0, table.numberOfColumns > 1 else { return }
            let geometry = PaneGeometry(table)
            let x = geometry.width, y = geometry.height
            let left = bounds.minX, top = bounds.minY
            let zoom = CGFloat(handler.workspace.gridZoomPercent) / 100
            let selected = handler.workspace.selection
            if !sheet.merges.isEmpty {
                let area = NSRect(x:left+x,y:top+y,width:bounds.width-x,height:bounds.height-y)
                NSGraphicsContext.saveGraphicsState()
                area.clip()
                render(area,pinned:false)
                NSGraphicsContext.restoreGraphicsState()
            }
            var gaps: [NSRect] = []
            // Draw once above the strips so a heading can extend from a
            // pinned column into blank cells on the other side of the split.
            func drawSpans(in area: NSRect, pinned: Bool) {
                guard area.height > 0, area.intersects(dirtyRect),
                      let ctx = NSGraphicsContext.current?.cgContext else { return }
                let dy = pinned ? top : 0
                let visible = table.rows(in:area.offsetBy(dx:0,dy:-dy))
                guard visible.location != NSNotFound else { return }
                for row in visible.location..<NSMaxRange(visible) {
                    for span in spans.spans(row,in:table,sheet:sheet,zoom:zoom) {
                        let anchored = span.column <= geometry.columnCount
                        let dx = anchored ? left : 0
                        let cell = span.source.offsetBy(dx:dx,dy:dy)
                        var box = span.box.offsetBy(dx:dx,dy:dy)
                        var clip = area
                        if anchored && span.box.maxX > x {
                            box.size.width = min(box.width,max(left+x,span.rightLimit) - box.minX)
                            if box.maxX > left+x { gaps.append(box.intersection(area)) }
                        } else if !anchored {
                            clip.origin.x += x
                            clip.size.width -= x
                        }
                        guard clip.intersects(box), dirtyRect.intersects(box),
                              let a = handler.address(row:row,column:span.column) else { continue }
                        ctx.saveGState()
                        ctx.clip(to:clip)
                        // Replace the label in the source cell only. Keep
                        // neighbouring fills, selection and borders intact.
                        drawCell(cell,"",false,span.style,zoom,header:false,
                                 tint:selected.contains(a) && a != handler.workspace.address)
                        if table.editingAddress != a {
                            span.style.drawText(span.text,numeric:false,box:box,context:ctx,zoom:zoom)
                        }
                        ctx.restoreGState()
                    }
                }
            }
            drawSpans(in:NSRect(x:left,y:top,width:bounds.width,height:y),pinned:true)
            drawSpans(in:NSRect(x:left,y:top+y,width:bounds.width,height:bounds.height-y),pinned:false)
            NSColor(srgbRed: 0.28, green: 0.50, blue: 0.47, alpha: 1).setFill()
            if x > 0 {
                var start = top
                for gap in gaps where !gap.isNull {
                    if gap.minY > start { NSRect(x:left+x-1,y:start,width:1.5,height:gap.minY-start).fill() }
                    start = max(start,gap.maxY)
                }
                if start < bounds.maxY { NSRect(x:left+x-1,y:start,width:1.5,height:bounds.maxY-start).fill() }
            }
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
            if let ctx = NSGraphicsContext.current?.cgContext {
                style.drawText(text, numeric:numeric, box:box, context:ctx, zoom:scale, header:header)
            }
        }
    }
}
