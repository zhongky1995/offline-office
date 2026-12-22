import AppKit
import ImageIO

/// Embedded DrawingML objects. Relationships are resolved only within the XLSX archive.
struct SheetDrawing {
    let start: CellAddress
    let end: CellAddress
    private let offset: CGPoint
    private let target: CGPoint?
    private let size: CGSize
    private let image: CGImage?
    private let chart: SheetChart?
    private(set) var frame = CGRect.zero

    static func read(_ book: Workbook, _ sheet: Workbook.Sheet, root: XMLElement) throws -> [SheetDrawing] {
        guard let id = root.child("drawing")?.relationshipID else { return [] }
        let archive = book.package
        guard let part = try archive.relationships(for: sheet.path)[id], part.type.hasSuffix("/drawing"),
              let drawing = try archive.xml(part.path).rootElement() else { return [] }
        let links = try archive.relationships(for: part.path, optional: true)
        var result: [SheetDrawing] = []
        for anchor in drawing.elements {
            try Task.checkCancellation()
            guard anchor.child("clientData")?.attr("fPrintsWithSheet") != "0" else { continue }
            func points(_ value: String?) -> CGFloat {
                guard let n = value.flatMap(Double.init), n.isFinite else { return 0 }
                return max(-100000, min(100000, n / 12700))
            }
            func position(_ marker: XMLElement?) -> (CellAddress, CGPoint)? {
                guard let marker, let col = marker.child("col")?.stringValue.flatMap(Int.init),
                      let row = marker.child("row")?.stringValue.flatMap(Int.init),
                      (0..<CellAddress.maxRow).contains(row), (0..<CellAddress.maxColumn).contains(col) else { return nil }
                return (CellAddress(row: row + 1, column: col + 1),
                        CGPoint(x: points(marker.child("colOff")?.stringValue), y: points(marker.child("rowOff")?.stringValue)))
            }
            let pos = anchor.child("pos")
            let from = position(anchor.child("from")) ?? (CellAddress(row: 1, column: 1),
                CGPoint(x: points(pos?.attr("x")), y: points(pos?.attr("y"))))
            let to = position(anchor.child("to"))
            let ext = anchor.child("ext")
            let size = CGSize(width: points(ext?.attr("cx")), height: points(ext?.attr("cy")))
            let picture = anchor.child("pic")?.child("blipFill")?.child("blip")
            let graphic = anchor.child("graphicFrame")?.child("graphic")?.child("graphicData")
            var image: CGImage?
            var chart: SheetChart?
            if let id = picture?.attributes?.first(where: { $0.tag == "embed" })?.stringValue,
               let link = links[id], link.type.hasSuffix("/image"), let bytes = try? archive.data(link.path),
               let source = CGImageSourceCreateWithData(bytes as CFData, nil) {
                let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                               kCGImageSourceCreateThumbnailWithTransform: true,
                                               kCGImageSourceThumbnailMaxPixelSize: 2048]
                image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
            } else if let id = graphic?.child("chart")?.relationshipID, let link = links[id],
                      link.type.hasSuffix("/chart"), let xml = try? archive.xml(link.path) {
                chart = SheetChart(xml, book: book)
            }
            result.append(SheetDrawing(start: from.0, end: to?.0 ?? from.0, offset: from.1, target: to?.1,
                                       size: size, image: image, chart: chart))
        }
        return result
    }

    func positioned(x: [CGFloat], y: [CGFloat]) -> SheetDrawing {
        var copy = self
        let origin = CGPoint(x: x[start.column-1] + offset.x, y: y[start.row-1] + offset.y)
        var dimensions = size
        if let target {
            dimensions = CGSize(width: x[end.column-1] + target.x - origin.x,
                                height: y[end.row-1] + target.y - origin.y)
        }
        if dimensions.width > 0 && dimensions.height > 0 { copy.frame = CGRect(origin: origin, size: dimensions) }
        return copy
    }

    func draw(_ context: CGContext, characters: inout PDFTextMap.Characters) {
        guard !frame.isEmpty else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: frame)
        if let image {
            context.translateBy(x: frame.minX, y: frame.maxY)
            context.scaleBy(x: 1, y: -1)
            context.draw(image, in: CGRect(origin: .zero, size: frame.size))
        } else if let chart {
            chart.draw(in: frame, context: context, characters: &characters)
        } else {
            context.setFillColor(gray: 0.96, alpha: 1)
            context.fill(frame)
            characters.add("此对象暂不支持预览")
            ("此对象暂不支持预览" as NSString).draw(in: frame.insetBy(dx: 6, dy: 6),
                withAttributes: [.font: NSFont.systemFont(ofSize: 10), .foregroundColor: NSColor.darkGray])
        }
    }
}

private struct SheetChart {
    struct Series {
        let label: String
        let values: [Double?]
    }
    let kind: String
    let title: String
    let categories: [String]
    let series: [Series]

    init?(_ xml: XMLDocument, book: Workbook) {
        guard let chart = xml.rootElement()?.child("chart"), let plot = chart.child("plotArea") else { return nil }
        let types = plot.elements.filter { $0.tag.hasSuffix("Chart") }
        guard types.count == 1, let type = types.first, ["barChart","lineChart","pieChart"].contains(type.tag),
              !["stacked","percentStacked"].contains(type.child("grouping")?.attr("val") ?? "") else { return nil }
        kind = type.child("barDir")?.attr("val") == "bar" ? "horizontal" : type.tag
        title = chart.child("title")?.child("tx")?.child("rich")?.namedChildren("p").compactMap {
            $0.namedChildren("r").compactMap { $0.child("t")?.stringValue }.joined()
        }.joined(separator: " ") ?? ""
        let visibleOnly = chart.child("plotVisOnly")?.attr("val") != "0"
        // Read live ranges, including unsaved changes, before falling back to cached series.
        func values(_ container: XMLElement?, formatted: Bool = false) -> [String] {
            guard let source = container?.elements.first else { return [] }
            if let formula = source.child("f")?.stringValue, let split = formula.lastIndex(of: "!") {
                let name = String(formula[..<split]).trimmingCharacters(in: CharacterSet(charactersIn: "'"))
                    .replacingOccurrences(of: "''", with: "'")
                let range = String(formula[formula.index(after: split)...]).replacingOccurrences(of: "$", with: "")
                if let ref = book.allSheets.first(where: { $0.name == name }),
                   let data = try? book.worksheet(ref), let (a,b) = Worksheet.range(range),
                   a.row <= b.row, a.column <= b.column, a.row == b.row || a.column == b.column,
                   b.row - a.row + b.column - a.column < 10000 {
                    var result: [String] = []
                    for r in a.row...b.row {
                        for c in a.column...b.column {
                            let address = CellAddress(row: r, column: c)
                            if visibleOnly && (data.isHidden(r) || data.isColumnHidden(c)) { result.append(""); continue }
                            result.append(formatted ? data.gridDisplay(address, style: data.cellStyle(address)).text : data.display(address))
                        }
                    }
                    return result
                }
            }
            if source.tag == "v" { return [source.stringValue ?? ""] }
            let cache = source.child("numCache") ?? source.child("strCache") ?? source
            var result: [String] = []
            for pt in cache.namedChildren("pt") {
                guard let index = pt.attr("idx").flatMap(Int.init), (0..<10000).contains(index) else { continue }
                while result.count <= index { result.append("") }
                result[index] = pt.child("v")?.stringValue ?? ""
            }
            return result
        }
        let parts = type.namedChildren("ser")
        let labels = values(parts.first?.child("cat"), formatted: true)
        let raw = parts.map { part in
            Series(label: values(part.child("tx")).first ?? "", values: values(part.child("val")).map {
                guard let n = Double($0), n.isFinite, abs(n) < 1e100 else { return nil }
                return n
            })
        }
        let total = raw.map { $0.values.count }.max() ?? 0
        let indices = (0..<total).filter { i in
            !visibleOnly || !labels.indices.contains(i) || !labels[i].isEmpty ||
                raw.contains { $0.values.indices.contains(i) && $0.values[i] != nil }
        }
        categories = labels.isEmpty ? [] : indices.map { labels.indices.contains($0) ? labels[$0] : "" }
        series = raw.map { item in
            Series(label: item.label, values: indices.map { item.values.indices.contains($0) ? item.values[$0] : nil })
        }
        guard series.contains(where: { $0.values.contains(where: { $0 != nil }) }) else { return nil }
    }

    func draw(in frame: CGRect, context ctx: CGContext, characters: inout PDFTextMap.Characters) {
        let colors = [0x4472C4,0xED7D31,0xA5A5A5,0xFFC000,0x5B9BD5,0x70AD47].map { value in
            NSColor(srgbRed: CGFloat(value >> 16) / 255, green: CGFloat(value >> 8 & 255) / 255,
                    blue: CGFloat(value & 255) / 255, alpha: 1)
        }
        func label(_ text: String, _ rect: CGRect, size: CGFloat = 9, align: NSTextAlignment = .center) {
            characters.add(text)
            let style = NSMutableParagraphStyle()
            style.alignment = align
            style.lineBreakMode = .byTruncatingTail
            (text as NSString).draw(in: rect, withAttributes: [.font: NSFont.systemFont(ofSize: size),
                .foregroundColor: NSColor.darkGray, .paragraphStyle: style])
        }
        ctx.setFillColor(gray: 1, alpha: 1)
        ctx.fill(frame)
        ctx.setStrokeColor(gray: 0.78, alpha: 1)
        ctx.stroke(frame, width: 1)
        let top = frame.minY + (title.isEmpty ? 10 : 26)
        label(title, CGRect(x: frame.minX, y: frame.minY + 5, width: frame.width, height: 18), size: 12)
        let pie = kind == "pieChart"
        let names = pie ? categories : series.map(\.label)
        let legend = names.contains { !$0.isEmpty }
        if legend {
            let count = min(names.count, 8)
            let width = frame.width / CGFloat(count)
            for i in 0..<count {
                let x = frame.minX + CGFloat(i) * width + 5
                ctx.setFillColor(colors[i % colors.count].cgColor)
                ctx.fill(CGRect(x: x, y: frame.maxY - 13, width: 7, height: 7))
                label(names[i], CGRect(x: x + 10, y: frame.maxY - 15, width: max(1,width - 16), height: 13), align: .left)
            }
        }
        let horizontal = kind == "horizontal"
        let plot = CGRect(x: frame.minX + 42, y: top, width: frame.width - 56,
                          height: frame.maxY - top - (legend ? 38 : 22))
        guard plot.width > 0, plot.height > 0 else { return }
        if pie {
            let data = series[0].values.map { abs($0 ?? 0) }
            let sum = data.reduce(0,+)
            guard sum > 0 else { return }
            let center = CGPoint(x: frame.midX, y: plot.midY)
            var angle: CGFloat = -.pi / 2
            for (i,value) in data.enumerated() where value > 0 {
                let next = angle + value / sum * 2 * .pi
                ctx.setFillColor(colors[i % colors.count].cgColor)
                ctx.move(to: center)
                ctx.addArc(center: center, radius: min(plot.width, plot.height)/2, startAngle: angle, endAngle: next, clockwise: false)
                ctx.fillPath()
                angle = next
            }
            return
        }
        let numbers = series.flatMap { $0.values.compactMap { $0 } }
        let low = min(0, numbers.min() ?? 0), high = max(0, numbers.max() ?? 0)
        let span = high > low ? high - low : 1
        let n = series.map { $0.values.count }.max() ?? 1
        let step = (horizontal ? plot.height : plot.width) / CGFloat(n)
        func point(_ i: CGFloat, _ value: Double) -> CGPoint {
            let ratio = (value - low) / span
            return horizontal ? CGPoint(x: plot.minX + plot.width * ratio, y: plot.maxY - i * step)
                              : CGPoint(x: plot.minX + i * step, y: plot.maxY - plot.height * ratio)
        }
        for j in 0...4 {
            let v = low + CGFloat(j) / 4 * span
            let a = point(0, v)
            ctx.setLineWidth(0.5)
            ctx.setStrokeColor(gray: 0.85, alpha: 1)
            ctx.move(to: a)
            ctx.addLine(to: point(CGFloat(n), v))
            ctx.strokePath()
            let box = horizontal ? CGRect(x: a.x - 17, y: a.y + 2, width: 34, height: 14)
                                 : CGRect(x: a.x - 40, y: a.y - 6, width: 36, height: 14)
            label(String(format: "%.4g", v), box, align: horizontal ? .center : .right)
        }
        let stride = max(1, Int(ceil((horizontal ? 14 : 32) / step)))
        for i in 0..<n where i % stride == 0 {
            let p = point(CGFloat(i) + 0.5, low)
            let box = horizontal ? CGRect(x: p.x - 40, y: p.y - 6, width: 36, height: 14)
                                 : CGRect(x: p.x - step * CGFloat(stride)/2, y: p.y + 3, width: step * CGFloat(stride), height: 14)
            label(categories.indices.contains(i) ? categories[i] : String(i+1), box)
        }
        for (j, item) in series.enumerated() {
            let color = colors[j % colors.count].cgColor
            ctx.setStrokeColor(color)
            ctx.setFillColor(color)
            let band = 0.72 / CGFloat(series.count)
            var last: CGPoint?
            for (i,v) in item.values.enumerated() {
                guard let value = v else { last = nil; continue }
                if kind == "lineChart" {
                    let p = point(CGFloat(i)+0.5, value)
                    if let last { ctx.strokeLineSegments(between: [last,p]) }
                    ctx.fillEllipse(in: CGRect(x: p.x-1.7, y: p.y-1.7, width: 3.4, height: 3.4))
                    last = p
                } else {
                    let start = CGFloat(i) + 0.14 + CGFloat(j)*band
                    let a = point(start, 0), b = point(start + band, value)
                    ctx.fill(CGRect(x: a.x, y: a.y, width: b.x-a.x, height: b.y-a.y).standardized)
                }
            }
        }
    }
}
