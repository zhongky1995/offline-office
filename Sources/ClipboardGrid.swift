import Foundation

enum ClipboardGrid {
    static func rows(from input: String) throws -> [[String]] {
        guard input.utf8.count <= 4 * 1024 * 1024 else {
            throw OfficeError("剪贴板内容过大，请分批粘贴。")
        }
        let bytes = Array(input.utf8)
        var rows: [[String]] = []
        var row: [String] = []
        var field: [UInt8] = []
        var cursor = 0
        var quoted = false
        var closedQuote = false
        var afterLineBreak = false
        var count = 0

        func finishField() throws {
            count += 1
            guard count <= 20_000 else { throw OfficeError("一次最多粘贴 20,000 个单元格。") }
            row.append(String(decoding: field, as: UTF8.self))
            field.removeAll(keepingCapacity: true)
            closedQuote = false
        }

        while cursor < bytes.count {
            let next = bytes[cursor]
            cursor += 1
            afterLineBreak = false
            if quoted {
                if next == 34 {
                    if cursor < bytes.count, bytes[cursor] == 34 {
                        field.append(next)
                        cursor += 1
                    } else {
                        quoted = false
                        closedQuote = true
                    }
                } else {
                    field.append(next)
                }
                continue
            }
            if next == 9 {
                try finishField()
            } else if next == 10 || next == 13 {
                if next == 13, cursor < bytes.count, bytes[cursor] == 10 { cursor += 1 }
                try finishField()
                rows.append(row)
                row.removeAll(keepingCapacity: true)
                afterLineBreak = true
            } else if next == 34, field.isEmpty, !closedQuote {
                quoted = true
            } else {
                guard !closedQuote else { throw OfficeError("剪贴板表格的引号无法解析。") }
                field.append(next)
            }
        }
        guard !quoted else { throw OfficeError("剪贴板表格有未闭合的引号。") }
        if !afterLineBreak {
            try finishField()
            rows.append(row)
        }
        return rows
    }

    static func kind(for text: String) -> CellKind {
        guard Worksheet.isNumber(text),
              text.range(of: #"^[+-]?0[0-9]"#, options: .regularExpression) == nil,
              text.prefix(while: { $0 != "E" && $0 != "e" }).filter(\.isNumber).count <= 15 else { return .text }
        return .number
    }
}

struct GridSelection: Equatable {
    let rows: ClosedRange<Int>
    let columns: ClosedRange<Int>

    init(_ anchor: CellAddress, _ end: CellAddress? = nil) {
        let other = end ?? anchor
        rows = min(anchor.row, other.row)...max(anchor.row, other.row)
        columns = min(anchor.column, other.column)...max(anchor.column, other.column)
    }

    var multiple: Bool { rows.count > 1 || columns.count > 1 }
    var label: String {
        let first = CellAddress(row: rows.lowerBound, column: columns.lowerBound).label
        let last = CellAddress(row: rows.upperBound, column: columns.upperBound).label
        return multiple ? first + ":" + last : first
    }

    func contains(_ cell: CellAddress) -> Bool { rows.contains(cell.row) && columns.contains(cell.column) }

    func visible(in sheet: Worksheet) throws -> [[CellAddress]] {
        let cols = columns.filter { !sheet.isColumnHidden($0) }
        var result: [[CellAddress]] = []
        for row in rows where !sheet.isHidden(row) {
            try GridBlock.checkSize((result.count + 1) * cols.count)
            result.append(cols.map { CellAddress(row: row, column: $0) })
        }
        return result
    }
}

// Only a copy made in this app carries typed values and executable formulas.
// Other apps receive tab-separated text, with formula results instead of code.
struct GridBlock {
    struct Entry {
        let text: String
        let kind: CellKind
        var source: CellAddress?
        var dateFormat: Int?
    }
    let entries: [[Entry]]
    var hasFormulas: Bool { entries.contains { $0.contains { $0.kind == .formula } } }

    static func checkSize(_ count: Int) throws {
        guard count <= 20_000 else { throw OfficeError("一次最多操作 20,000 个单元格，请分批处理。") }
    }

    init(text: String) throws {
        entries = try ClipboardGrid.rows(from: text).map { row in
            row.map { Entry(text: $0, kind: ClipboardGrid.kind(for: $0)) }
        }
    }

    init(sheet: Worksheet, selection: GridSelection, forFill: Bool = false) throws {
        var bytes = 0
        entries = try selection.visible(in: sheet).map { row in
            try row.map { address in
                let value = sheet.value(address)
                let entry: Entry
                if let formula = value.formula, value.restriction == nil {
                    entry = Entry(text: "=" + formula, kind: .formula, source: address)
                } else {
                    // Only a fill within this sheet can safely reuse a workbook-local format ID.
                    let number = forFill && value.kind == .number ? sheet.cellStyle(address).number : 0
                    let dateFormat = number != 0 && sheet.styles.isCalendarDate(number) ? number : nil
                    entry = Entry(text: value.text, kind: value.kind, dateFormat: dateFormat)
                }
                bytes += entry.text.utf8.count
                guard bytes <= 4 * 1024 * 1024 else { throw OfficeError("复制内容过大，请分批复制。") }
                return entry
            }
        }
    }

    func plainText(in sheet: Worksheet) -> String {
        entries.map { row in
            row.map { entry in
                let text = entry.source.map { sheet.value($0).text } ?? entry.text
                if text.isEmpty || text.rangeOfCharacter(from: CharacterSet(charactersIn: "\t\n\r\"")) != nil {
                    return "\"" + text.replacingOccurrences(of: "\"", with: "\"\"") + "\""
                }
                return text
            }.joined(separator: "\t")
        }.joined(separator: "\n")
    }

    func forEachTarget(in selection: GridSelection, _ body: (CellAddress, Entry) throws -> Void) throws {
        guard let width = entries.first?.count, width > 0 else { return }
        let height = entries.count
        if selection.multiple {
            try Self.checkSize(selection.rows.count * selection.columns.count)
            guard entries.allSatisfy({ $0.count == width }), selection.rows.count % height == 0,
                  selection.columns.count % width == 0 else {
                throw OfficeError("选区大小与复制区域不匹配。请单击粘贴起点，或选中整倍数大小的区域。")
            }
        }
        for y in 0..<(selection.multiple ? selection.rows.count : height) {
            let row = entries[y % height]
            for x in 0..<(selection.multiple ? selection.columns.count : row.count) {
                let address = CellAddress(row: selection.rows.lowerBound + y, column: selection.columns.lowerBound + x)
                try body(address, row[x % row.count])
            }
        }
    }
}

// A fill extends the selection on one axis. Negative offsets repeat the
// pattern backwards, so the last source row sits just above the first.
struct GridFill: Equatable {
    let source: GridSelection
    let destination: GridSelection
    let combined: GridSelection

    init?(_ source: GridSelection, to point: CellAddress, preferRows: Bool) {
        self.source = source
        let rows = source.rows, cols = source.columns
        var r = rows, c = cols
        if !rows.contains(point.row) && (preferRows || cols.contains(point.column)) {
            r = point.row < rows.lowerBound ? point.row...(rows.lowerBound - 1) : (rows.upperBound + 1)...point.row
        } else if !cols.contains(point.column) {
            c = point.column < cols.lowerBound ? point.column...(cols.lowerBound - 1) : (cols.upperBound + 1)...point.column
        } else { return nil }
        destination = GridSelection(CellAddress(row: r.lowerBound, column: c.lowerBound),
                                    CellAddress(row: r.upperBound, column: c.upperBound))
        combined = GridSelection(CellAddress(row: min(rows.lowerBound, r.lowerBound), column: min(cols.lowerBound, c.lowerBound)),
                                 CellAddress(row: max(rows.upperBound, r.upperBound), column: max(cols.upperBound, c.upperBound)))
    }

    func block(in sheet: Worksheet, repeatOnly: Bool = false) throws -> GridBlock {
        try GridBlock.checkSize(destination.rows.count * destination.columns.count)
        try GridBlock.checkSize(source.rows.count * source.columns.count)
        guard !sheet.hasActiveFilter, !combined.rows.contains(where: sheet.isHidden),
              !combined.columns.contains(where: sheet.isColumnHidden) else {
            throw OfficeError("请先清除筛选，填充范围不能跨过隐藏行列。")
        }
        guard !sheet.merges.contains(where: {
            let area = GridSelection($0.0, $0.1)
            return combined.rows.overlaps(area.rows) && combined.columns.overlaps(area.columns)
        }) else { throw OfficeError("自动填充不能经过合并单元格。") }
        for row in source.rows {
            for column in source.columns {
                let address = CellAddress(row: row, column: column)
                let value = sheet.value(address)
                if let restriction = value.restriction { throw OfficeError("\(address.label) · \(restriction)") }
                guard value.formula != nil || !value.text.isEmpty else {
                    throw OfficeError("源区域含空白单元格 \(address.label)，请只选要填充的内容或公式。")
                }
            }
        }
        return try GridBlock(extending: GridBlock(sheet: sheet, selection: source, forFill: true), fill: self, sheet: sheet, repeatOnly: repeatOnly)
    }
}

extension GridBlock {
    init(extending block: GridBlock, fill: GridFill, sheet: Worksheet, repeatOnly: Bool) throws {
        let vertical = fill.source.rows != fill.destination.rows
        let axis = vertical ? fill.source.rows : fill.source.columns
        var series: [Int: SheetSeries] = [:]
        if !repeatOnly {
            for line in vertical ? fill.source.columns : fill.source.rows {
                let values = vertical ? block.entries.map { $0[line - fill.source.columns.lowerBound] }
                                      : block.entries[line - fill.source.rows.lowerBound]
                series[line] = SheetSeries(values, date1904: sheet.styles.date1904)
            }
        }
        func offset(_ position: Int, _ range: ClosedRange<Int>) -> Int {
            ((position - range.lowerBound) % range.count + range.count) % range.count
        }
        var bytes = 0
        entries = try fill.destination.rows.map { row in
            let line = block.entries[offset(row, fill.source.rows)]
            return try fill.destination.columns.map { column in
                let position = (vertical ? row : column) - axis.lowerBound
                let fallback = line[offset(column, fill.source.columns)]
                let entry = try series[vertical ? column : row]?.entry(at: position) ?? fallback
                bytes += entry.text.utf8.count
                guard bytes <= 4 * 1024 * 1024 else { throw OfficeError("填充内容过大，请分批填充。") }
                return entry
            }
        }
    }
}
