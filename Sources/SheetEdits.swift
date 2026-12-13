import Foundation

enum FormulaEdit {
    // Encode future functions only on edits. Never rewrite a formula loaded
    // from disk just to refresh its cache. Skip strings and table columns.
    private static let future = Set("""
        FILTER SORT UNIQUE SORTBY SEQUENCE VSTACK HSTACK TAKE DROP CHOOSECOLS CHOOSEROWS
        TOCOL TOROW LET TEXTSPLIT REGEXTEST REGEXEXTRACT REGEXREPLACE
        WORKDAY.INTL NETWORKDAYS.INTL AGGREGATE FORMULATEXT SHEET SHEETS
        CEILING.PRECISE FLOOR.PRECISE MODE.SNGL PERCENTILE.INC PERCENTILE.EXC QUARTILE.INC QUARTILE.EXC
        CONCAT IFS IFNA MAXIFS MINIFS TEXTJOIN XLOOKUP XMATCH SWITCH
        RANK.EQ RANK.AVG STDEV.S STDEV.P VAR.S VAR.P CEILING.MATH FLOOR.MATH
        ISFORMULA ISOWEEKNUM DAYS UNICHAR UNICODE TEXTBEFORE TEXTAFTER NUMBERVALUE
        """.split(whereSeparator: \.isWhitespace).map(String.init))
    private static let formulaTokens = try! NSRegularExpression(pattern:
        #""(?:[^"]|"")*"|(?:[\p{L}\p{N}_.]+)?\[(?:[^\[\]]|\[[^\]]*\])*\]|(?<![\p{L}\p{N}_.])(?:_xlfn\.ANCHORARRAY\(((?:(?:'(?:[^']|'')+'|[\p{L}\p{N}_.]+)!)?\$?[a-z]{1,3}\$?\d+)\)|((?:(?:'(?:[^']|'')+'|[\p{L}\p{N}_.]+)!)?\$?[a-z]{1,3}\$?\d+)#|([a-z_][a-z0-9_.]*)(?=\s*\()|_xlpm\.([\p{L}\p{N}_.]+))|'(?:[^']|'')*'"#, options: [.caseInsensitive])

    static func expression(_ text: String, storing: Bool) -> String {
        if !storing && !text.contains("_") { return text }
        let source = text as NSString
        let result = NSMutableString(string: text)
        let matches = formulaTokens.matches(in: text, range: NSRange(location: 0, length: source.length))
        for match in matches.reversed() {
            func group(_ i: Int) -> String? {
                let r = match.range(at: i)
                return r.location == NSNotFound ? nil : source.substring(with: r)
            }
            let replacement: String
            if storing, let ref = group(2) { replacement = "_xlfn.ANCHORARRAY(\(ref))" }
            else if !storing, let ref = group(1) { replacement = ref + "#" }
            else if !storing, let variable = group(4) { replacement = variable }
            else if let name = group(3)?.uppercased() {
                if storing && future.contains(name) {
                    replacement = (name == "FILTER" || name == "SORT" ? "_xlfn._xlws." : "_xlfn.") + name
                } else if !storing && name.hasPrefix("_XLFN."), let bare = name.split(separator: ".").dropFirst().first {
                    let prefix = bare == "_XLWS" ? "_XLFN._XLWS." : "_XLFN."
                    replacement = String(name.dropFirst(prefix.count))
                } else { continue }
            } else { continue }
            result.replaceCharacters(in: match.range, with: replacement)
        }
        return result as String
    }

    static func validate(_ input: String) throws {
        guard input.first == "=", input.utf16.count <= 8193 else {
            throw OfficeError("请输入以 = 开头的公式，例如 =SUM(B2:B10)。")
        }
        let expression = String(input.dropFirst()).trimmingCharacters(in: .whitespacesAndNewlines)
        let invalid = OfficeError("请检查公式的引号、括号和运算符。")
        guard let end = expression.last, !"+-*/^&=<>:,(".contains(end) else { throw invalid }
        var quote: Character?
        var depth = 0, brackets = 0
        for ch in expression {
            if brackets > 0 {
                if ch == "[" { brackets += 1 }
                if ch == "]" { brackets -= 1 }
            } else if let q = quote {
                if ch == q { quote = nil }
            } else if ch == "\"" || ch == "'" { quote = ch }
            else if ch == "(" { depth += 1 }
            else if ch == ")" { depth -= 1 }
            else if ch == "[" { brackets += 1 }
            else if "]|{}".contains(ch) { throw OfficeError("仅支持本工作簿内的普通公式。") }
            if depth < 0 { throw invalid }
        }
        if depth != 0 || brackets != 0 || quote != nil { throw invalid }
    }
}

enum SheetChange {
    case rows(Int, Int), columns(Int, Int)
    case sort(first: Int, last: Int, column: Int, ascending: Bool)

    var rowAxis: Bool { if case .columns = self { return false }; return true }
    var insertion: (Int, Int)? {
        switch self {
        case let .rows(at, delta), let .columns(at, delta): return (at, delta)
        case .sort: return nil
        }
    }

    // Intervals grow only on an interior insertion. Deleting either endpoint
    // shrinks the interval; deleting a single referenced cell must be explicit.
    func interval(_ lo: Int, _ hi: Int) throws -> (Int, Int)? {
        guard let (at, d) = insertion else { return (lo, hi) }
        let maxValue = rowAxis ? CellAddress.maxRow : CellAddress.maxColumn
        guard lo > 0, lo <= hi, hi <= maxValue else { throw OfficeError("单元格区域无效。") }
        if d < 0 && lo == at && hi == at { return nil }
        let start = lo + ((lo > at || (lo == at && d > 0)) ? d : 0)
        let end = hi + (hi >= at ? d : 0)
        guard end <= maxValue else { throw OfficeError("插入后将超过工作表边界。") }
        return (start, end)
    }

    private static let references = try! NSRegularExpression(pattern:
        #""(?:[^"]|"")*"|(?:[\p{L}\p{N}_.]+)?\[(?:[^\[\]]|\[[^\]]*\])*\]|(?<![\p{L}\p{N}_.])(?:('(?:[^']|'')+'|[\p{L}\p{N}_.]+)!)?(\$?[a-zA-Z]{1,3}\$?[1-9]\d*|\$?[A-Za-z]{1,3}(?=:)|\$?\d+(?=:))(?::(\$?[A-Za-z]{1,3}\$?[1-9]\d*|\$?[A-Za-z]{1,3}|\$?\d+))?(?![\p{L}\p{N}_.!(])"#)

    func translate(_ value: String, local: Bool, target: String, offset: Int = 0) throws -> String {
        try Self.translate(value, change: self, rowAxis: rowAxis, local: local, target: target, offset: offset)
    }

    static func copiedFormula(_ value: String, from: CellAddress, to: CellAddress) throws -> String {
        let shifted = try translate(value, change: nil, rowAxis: true, local: true, target: "", offset: to.row - from.row)
        return try translate(shifted, change: nil, rowAxis: false, local: true, target: "", offset: to.column - from.column)
    }

    private static func translate(_ value: String, change: SheetChange?, rowAxis: Bool, local: Bool,
                                  target: String, offset: Int) throws -> String {
        let source = value as NSString
        let matches = Self.references.matches(in: value, range: NSRange(location: 0, length: source.length))
        let result = NSMutableString(string: value)
        let unsafe = OfficeError("无法安全调整引用「\(value.prefix(70))」。请先修改该公式或名称。")
        if (change != nil && value.contains("[")) || value.range(of: #":[^,()+*/\s!:]+!"#, options: .regularExpression) != nil {
            throw unsafe
        }
        for match in matches.reversed() where match.range(at: 2).location != NSNotFound {
            func group(_ i: Int) -> String { source.substring(with: match.range(at: i)) }
            let explicit = match.range(at: 1).location != NSNotFound
            var owner = explicit ? group(1) : ""
            if owner.first == "'" { owner = String(owner.dropFirst().dropLast()).replacingOccurrences(of: "''", with: "'") }
            if change?.insertion != nil && !(explicit ? owner.caseInsensitiveCompare(target) == .orderedSame : local) { continue }
            let indexes = match.range(at: 3).location == NSNotFound ? [2] : [2, 3]
            var components: [(NSRange, Int, Bool)] = []
            for i in indexes {
                let token = group(i) as NSString
                let range = token.range(of: rowAxis ? #"\d+$"# : "[a-zA-Z]+", options: .regularExpression)
                if range.location == NSNotFound { continue }
                let part = token.substring(with: range)
                guard let number = rowAxis ? Int(part) : CellAddress(part + "1")?.column else { throw unsafe }
                let fixed = range.location > 0 && token.character(at: range.location - 1) == 36
                components.append((NSRange(location: match.range(at: i).location + range.location, length: range.length), number, fixed))
            }
            if components.isEmpty { continue }
            guard components.count == indexes.count else { throw unsafe }
            let first = components[0].1, last = components.last!.1
            let bounds: (Int, Int)
            if let change {
                guard let interval = try change.interval(first, last) else { throw unsafe }
                bounds = interval
            } else { bounds = (first, last) }
            for (i, item) in components.enumerated().reversed() {
                let n = (i == 0 ? bounds.0 : bounds.1) + (item.2 ? 0 : offset)
                guard (1...(rowAxis ? CellAddress.maxRow : CellAddress.maxColumn)).contains(n) else { throw unsafe }
                result.replaceCharacters(in: item.0, with: rowAxis ? String(n) : CellAddress.letters(n))
            }
        }
        return result as String
    }
}

extension Workbook {
    // Stage the XML separately. Any unsupported reference aborts the whole edit.
    func applying(_ change: SheetChange, sheet index: Int) throws -> Workbook {
        let target = sheets[index]
        let source = try worksheet(index)
        guard source.canResize, !hasExternalLinks, main.rootElement()?.child("workbookProtection") == nil else {
            throw OfficeError("受保护或有外部链接的工作簿不支持此操作。")
        }
        guard !source.hasActiveFilter else { throw OfficeError("请先清除筛选，以免移动隐藏记录。") }
        let parts = previewParts
        let stage = try Workbook(package: OfficePackage(base: package, parts: parts))
        var output = parts
        let grid = try stage.worksheet(index)
        guard let root = grid.document.rootElement(), let data = root.child("sheetData"),
              !["tableParts", "legacyDrawing", "controls", "oleObjects", "sortState", "rowBreaks", "colBreaks"].contains(where: { root.child($0) != nil }),
              !package.entries.contains(where: { $0.hasPrefix("xl/pivot") || $0.hasPrefix("xl/threadedComments") }) else {
            throw OfficeError("此表含结构化表格、批注、透视表或特殊对象，暂不能安全调整。")
        }
        guard !root.elements.contains(where: { $0.tag == "extLst" && $0.xmlString.contains("sqref") }),
              root.child("autoFilter")?.child("sortState") == nil else {
            throw OfficeError("工作表包含高级筛选或区域设置，暂不能安全移动。")
        }
        let rows = data.namedChildren("row")
        var destinations: [Int: Int] = [:]
        if case let .sort(first, last, column, ascending) = change {
            guard first >= 1, last > first, last <= grid.lastRow, last - first < 100_000,
                  (1...CellAddress.maxColumn).contains(column) else { throw OfficeError("请指定至少两行数据，每次最多排序 10 万行。") }
            guard !grid.merges.contains(where: { $0.1.row >= first && $0.0.row <= last }),
                  !(first...last).contains(where: grid.isHidden),
                  root.child("hyperlinks") == nil, root.child("drawing") == nil else {
                throw OfficeError("请避开合并单元格和隐藏行。含链接或浮动对象的工作表暂不支持排序。")
            }
            if let range = grid.savedFilterRange, first <= range.first.row && last >= range.first.row {
                throw OfficeError("排序范围包含筛选表头，请从表头的下一行开始。")
            }
            let keys = (first...last).map { r -> (Int, String, Double?) in
                let v = grid.value(CellAddress(row: r, column: column))
                return (r, v.text, v.kind == .number ? Double(v.text) : nil)
            }
            let ordered = keys.sorted { a, b in
                if a.1.isEmpty != b.1.isEmpty { return b.1.isEmpty }
                if let x = a.2, let y = b.2 {
                    if x != y { return ascending ? x < y : x > y }
                } else if (a.2 == nil) != (b.2 == nil) { return ascending == (a.2 != nil) }
                else {
                    let order = a.1.localizedStandardCompare(b.1)
                    if order != .orderedSame { return ascending == (order == .orderedAscending) }
                }
                return a.0 < b.0
            }
            for (i, item) in ordered.enumerated() { destinations[item.0] = first + i }
        } else if let (at, delta) = change.insertion {
            guard (delta == 1 || delta == -1), (1...(change.rowAxis ? CellAddress.maxRow : CellAddress.maxColumn)).contains(at)
            else { throw OfficeError("超出可编辑范围。") }
            if let range = grid.savedFilterRange, delta < 0,
               change.rowAxis ? range.first.row == at : (range.first.column == at && range.last.column == at) {
                throw OfficeError("不能删除筛选表头或唯一的筛选列。")
            }
            try change.adjustLayout(root, target: target.name, package: stage.package, path: target.path, parts: &output)
        }
        for row in rows {
            guard let old = row.attr("r").flatMap(Int.init) else { throw OfficeError("缺少行号。") }
            var new = destinations[old] ?? old
            if change.rowAxis, change.insertion != nil {
                guard let moved = try change.interval(old, old) else { row.detach(); continue }
                new = moved.0
            }
            row.setAttr("r", String(new))
            row.removeAttribute(forName: "spans")
            for cell in row.namedChildren("c") {
                guard let address = cell.attr("r").flatMap(CellAddress.init), address.row == old else { throw OfficeError("缺少单元格坐标。") }
                var col = address.column
                if !change.rowAxis {
                    guard let moved = try change.interval(col, col) else { cell.detach(); continue }
                    col = moved.0
                }
                cell.setAttr("r", CellAddress(row: new, column: col).label)
                if new != old, change.insertion == nil, let f = cell.child("f") {
                    f.stringValue = try change.translate(f.stringValue ?? "", local: true, target: target.name, offset: new - old)
                }
            }
        }
        if change.insertion == nil {
            let ordered = rows.sorted { Int($0.attr("r")!)! < Int($1.attr("r")!)! }
            for row in rows { row.detach() }
            for row in ordered { data.addChild(row) }
        }
        for ref in stage.allSheets where ref.path == target.path || change.insertion != nil {
            let ws = try stage.worksheet(ref)
            let local = ref.path == target.path
            var modified = local
            let special = OfficeError("工作表“\(ref.name)”包含共享、数组公式或特殊区域，无法安全移动。")
            func visit(_ element: XMLElement) throws {
                if element.tag == "f" {
                    if (element.attr("t") ?? "normal") != "normal" || element.attr("ref") != nil {
                        if local { throw special }
                    }
                }
                if change.insertion != nil && ["f", "formula", "formula1", "formula2"].contains(element.tag) {
                    let text = element.stringValue ?? ""
                    let next = try change.translate(text, local: local, target: target.name)
                    if next != text {
                        guard ws.canResize, (element.attr("t") ?? "normal") == "normal" ||
                                (!local && element.attr("t") == "array") else { throw special }
                        element.stringValue = next
                        modified = true
                    }
                }
                for child in element.elements { try visit(child) }
            }
            try visit(ws.document.rootElement()!)
            if local && source.formulaCells.contains(where: { source.value($0).restriction != nil }) { throw special }
            if modified { output[ref.path] = ws.document.xmlData }
        }
        let book = stage.main.rootElement()!
        if change.insertion != nil {
            for name in book.child("definedNames")?.namedChildren("definedName") ?? [] {
                let local = name.attr("localSheetId") == String(target.localIndex)
                name.stringValue = try change.translate(name.stringValue ?? "", local: local, target: target.name)
            }
            for path in package.entries where path.hasPrefix("xl/charts/") && path.hasSuffix(".xml") {
                let chart = try stage.package.xml(path)
                var changed = false
                func visit(_ node: XMLElement) throws {
                    if node.tag == "f" {
                        let text = node.stringValue ?? ""
                        let next = try change.translate(text, local: false, target: target.name)
                        if text != next { node.stringValue = next; changed = true }
                    }
                    for child in node.elements { try visit(child) }
                }
                if let root = chart.rootElement() { try visit(root) }
                if changed { output[path] = chart.xmlData }
            }
        }
        let calc = book.child("calcPr") ?? book.newChild("calcPr")
        if calc.parent == nil {
            let after = ["oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes",
                         "webPublishing", "fileRecoveryPr", "webPublishObjects", "extLst"]
            book.insert(calc, before: book.elements.first { after.contains($0.tag) })
        }
        calc.setAttr("fullCalcOnLoad", "1")
        output[mainPath] = stage.main.xmlData
        return try Workbook(package: OfficePackage(base: package, parts: output))
    }
}

private extension SheetChange {
    func adjustLayout(_ root: XMLElement, target: String, package: OfficePackage,
                      path: String, parts: inout [String: Data]) throws {
        guard let (at, delta) = insertion else { return }
        if !rowAxis {
            for group in root.namedChildren("cols") {
                for c in group.namedChildren("col") {
                    guard let lo = c.attr("min").flatMap(Int.init), let hi = c.attr("max").flatMap(Int.init) else {
                        throw OfficeError("无法识别列宽设置。")
                    }
                    guard let next = try interval(lo, hi) else { c.detach(); continue }
                    c.setAttr("min", String(next.0))
                    c.setAttr("max", String(next.1))
                }
                if group.elements.isEmpty { group.detach() }
            }
            if let filter = root.child("autoFilter"), let range = filter.attr("ref").flatMap(Worksheet.range),
               at > range.0.column || (at == range.0.column && delta < 0) {
                for column in filter.namedChildren("filterColumn") {
                    guard let id = column.attr("colId").flatMap(Int.init) else { continue }
                    if id + range.0.column == at && delta < 0 { column.detach() }
                    else if id + range.0.column >= at { column.setAttr("colId", String(id + delta)) }
                }
            }
        }
        if let dim = root.child("dimension"), let ref = dim.attr("ref") {
            if let moved = try? translate(ref, local: true, target: target) { dim.setAttr("ref", moved) }
            else { dim.detach() }
        }
        func visit(_ node: XMLElement) throws {
            if node.tag == "sheetData" || node.tag == "dimension" { return }
            // Frozen pane coordinates describe the viewport. Shifting topLeftCell
            // without changing the split counts can hide the first scrollable row.
            if node.tag == "sheetView", let pane = node.child("pane"),
               ["frozen", "frozenSplit"].contains(pane.attr("state")) { return }
            for key in ["ref", "sqref", "activeCell", "topLeftCell", "location"] {
                guard let text = node.attr(key) else { continue }
                if key == "location" && node.tag != "hyperlink" { continue }
                do {
                    node.setAttr(key, try translate(text, local: true, target: target))
                } catch {
                    if node.tag == "selection" || key == "topLeftCell" { node.removeAttribute(forName: key) }
                    else if node.tag == "hyperlink" && key == "ref" { node.detach(); return }
                    else { throw error }
                }
            }
            for element in node.elements { try visit(element) }
        }
        try visit(root)
        if let links = root.child("hyperlinks"), links.elements.isEmpty { links.detach() }
        for link in try package.relationships(for: path, optional: true).values where link.type.hasSuffix("/drawing") {
            let drawing = try package.xml(link.path)
            let key = rowAxis ? "row" : "col"
            for anchor in drawing.rootElement()?.elements ?? [] {
                for point in anchor.elements where ["from", "to"].contains(point.tag) {
                    guard let item = point.child(key), let pos = item.stringValue.flatMap(Int.init) else { continue }
                    if pos + 1 > at || (delta > 0 && pos + 1 == at) { item.stringValue = String(pos + delta) }
                }
            }
            parts[link.path] = drawing.xmlData
        }
    }
}
