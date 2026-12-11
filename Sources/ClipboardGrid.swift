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
