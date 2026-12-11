import Foundation

struct CellAddress: Hashable {
    static let maxRow = 1_048_576
    static let maxColumn = 16_384
    let row: Int
    let column: Int

    init(row: Int, column: Int) {
        self.row = row
        self.column = column
    }

    init?(_ text: String) {
        let bytes = Array(text.uppercased().utf8)
        let letters = bytes.prefix { (65...90).contains($0) }
        guard (1...3).contains(letters.count),
              let row = Int(String(decoding: bytes.dropFirst(letters.count), as: UTF8.self)),
              (1...Self.maxRow).contains(row) else { return nil }
        let column = letters.reduce(0) { $0 * 26 + Int($1 - 64) }
        guard (1...Self.maxColumn).contains(column) else { return nil }
        self.init(row: row, column: column)
    }

    static func letters(_ column: Int) -> String {
        var value = column
        var characters: [UInt8] = []
        while value > 0 {
            value -= 1
            characters.append(UInt8(value % 26 + 65))
            value /= 26
        }
        return String(decoding: characters.reversed(), as: UTF8.self)
    }

    var label: String { Self.letters(column) + String(row) }
}

enum CellKind: String, CaseIterable {
    case text = "文字"
    case number = "数字"
}

struct CellValue {
    var text = ""
    var kind = CellKind.text
    var formula: String?
    var restriction: String?
}

final class Workbook {
    struct Sheet {
        let name: String
        let path: String
        let localIndex: Int
    }

    let package: OfficePackage
    let sheets: [Sheet]
    let sheetCount: Int
    private let styles: SheetStyles
    private let main: XMLDocument
    private let mainPath: String
    private var shared: [(String, Bool)] = []
    private var loaded: [Int: Worksheet] = [:]
    private var changed: Set<Int> = []
    private var valuesChanged = false
    private var filterDefinitionsChanged: Set<Int> = []

    init(_ url: URL) throws {
        let archive = try OfficePackage(url)
        package = archive
        mainPath = try package.mainPart(type: "xl")
        main = try package.xml(mainPath)
        let relationships = try package.relationships(for: mainPath)
        let declaredSheets = main.rootElement()?.child("sheets")?.namedChildren("sheet") ?? []
        sheetCount = declaredSheets.count
        sheets = declaredSheets.enumerated().compactMap { localIndex, node in
            guard let id = node.relationshipID, let relation = relationships[id],
                  relation.type.hasSuffix("/worksheet"), node.attr("state").map({ $0 == "visible" }) ?? true else { return nil }
            return Sheet(name: node.attr("name") ?? "工作表", path: relation.path, localIndex: localIndex)
        }
        guard !sheets.isEmpty else { throw OfficeError("工作簿中没有可打开的工作表。") }
        let stylePart = relationships.values.first { $0.type.hasSuffix("/styles") }
        let themePart = relationships.values.first { $0.type.hasSuffix("/theme") }
        let base1904 = ["1", "true"].contains(main.rootElement()?.child("workbookPr")?.attr("date1904") ?? "")
        styles = SheetStyles(document: stylePart.flatMap { try? archive.xml($0.path) },
                             theme: themePart.flatMap { try? archive.xml($0.path) }, date1904: base1904)
        if let strings = relationships.values.first(where: { $0.type.hasSuffix("/sharedStrings") }) {
            let document = try package.xml(strings.path)
            shared = (document.rootElement()?.namedChildren("si") ?? []).map(Self.readString)
        }
    }

    static func readString(_ node: XMLElement) -> (String, Bool) {
        let runs = node.namedChildren("r")
        let text = node.child("t")?.stringValue ?? runs.compactMap { $0.child("t")?.stringValue }.joined()
        return (text, !runs.isEmpty || node.child("rPh") != nil)
    }

    func worksheet(_ index: Int) throws -> Worksheet {
        if let sheet = loaded[index] { return sheet }
        let sheet = try Worksheet(document: package.xml(sheets[index].path), shared: shared, signed: package.signed, styles: styles)
        loaded[index] = sheet
        return sheet
    }

    func search(_ query: String, in sheet: Int, limit: Int) throws -> [DocumentSearchHit] {
        try worksheet(sheet).search(query, limit: limit).map { address, value in
            DocumentSearchHit(location: .cell(sheet: sheet, address: address),
                              description: sheets[sheet].name + " · " + address.label,
                              excerpt: DocumentSearchHit.excerpt(in: value, matching: query))
        }
    }

    func edit(_ address: CellAddress, sheet index: Int, text: String, kind: CellKind) throws {
        try worksheet(index).edit(address, text: text, kind: kind)
        changed.insert(index)
        valuesChanged = true
    }

    func resizeRow(_ row: Int, to height: CGFloat, sheet index: Int) throws -> Bool {
        guard try worksheet(index).resizeRow(row, to: height) else { return false }
        changed.insert(index)
        return true
    }

    func resizeColumn(_ column: Int, to width: CGFloat, sheet index: Int) throws -> Bool {
        guard try worksheet(index).resizeColumn(column, to: width) else { return false }
        changed.insert(index)
        return true
    }

    func paste(_ text: String, at address: CellAddress, sheet index: Int) throws -> Int {
        let count = try worksheet(index).paste(text, at: address)
        if count > 0 {
            changed.insert(index)
            valuesChanged = true
        }
        return count
    }

    func filter(_ options: Worksheet.FilterOptions, values: Set<String>, sheet index: Int) throws {
        try worksheet(index).filter(options, values: values)
        changed.insert(index)
        filterDefinitionsChanged.insert(index)
    }

    func clearFilters(sheet index: Int) throws {
        try worksheet(index).clearValueFilters()
        changed.insert(index)
    }

    var previewParts: [String: Data] {
        var parts: [String: Data] = [:]
        for index in changed { parts[sheets[index].path] = loaded[index]?.document.xmlData }
        return parts
    }

    func save() throws {
        guard !changed.isEmpty, let root = main.rootElement() else { return }
        let followingCalculation = ["oleSize", "customWorkbookViews", "pivotCaches", "smartTagPr", "smartTagTypes",
                                    "webPublishing", "fileRecoveryPr", "webPublishObjects", "extLst"]
        if valuesChanged {
            let calc = root.child("calcPr") ?? root.newChild("calcPr")
            if calc.parent == nil {
                root.insert(calc, before: root.elements.first { followingCalculation.contains($0.tag) })
            }
            calc.setAttr("fullCalcOnLoad", "1")
        }
        if !filterDefinitionsChanged.isEmpty {
            let names: XMLElement
            if let existing = root.child("definedNames") {
                names = existing
            } else {
                names = root.newChild("definedNames")
                let following = ["calcPr"] + followingCalculation
                root.insert(names, before: root.elements.first { following.contains($0.tag) })
            }
            for index in filterDefinitionsChanged {
                guard let range = loaded[index]?.savedFilterRange else { continue }
                let sheet = sheets[index]
                let key = "_xlnm._FilterDatabase"
                let localIndex = String(sheet.localIndex)
                let existing = names.namedChildren("definedName").first {
                    $0.attr("name") == key && $0.attr("localSheetId") == localIndex
                }
                let name = existing ?? names.newChild("definedName")
                name.setAttr("name", key)
                name.setAttr("localSheetId", localIndex)
                name.setAttr("hidden", "1")
                let escaped = sheet.name.replacingOccurrences(of: "'", with: "''")
                name.stringValue = "'\(escaped)'!\(range.absoluteReference)"
                if existing == nil { names.addChild(name) }
            }
        }
        var updates: [String: XMLDocument] = [:]
        if valuesChanged || !filterDefinitionsChanged.isEmpty { updates[mainPath] = main }
        for index in changed {
            updates[sheets[index].path] = loaded[index]?.document
        }
        try package.save(updates)
        changed.removeAll()
        filterDefinitionsChanged.removeAll()
        valuesChanged = false
    }
}

final class Worksheet {
    struct FilterRange {
        let first: CellAddress
        let last: CellAddress

        var label: String { first.label + ":" + last.label }

        var absoluteReference: String {
            "$" + CellAddress.letters(first.column) + "$" + String(first.row)
                + ":$" + CellAddress.letters(last.column) + "$" + String(last.row)
        }
        var rows: ClosedRange<Int> { first.row...last.row }
        var columns: ClosedRange<Int> { first.column...last.column }

        init?(_ tuple: (CellAddress, CellAddress)) {
            guard tuple.0.row < tuple.1.row, tuple.0.column <= tuple.1.column else { return nil }
            (first, last) = tuple
        }
    }

    struct FilterOptions {
        let range: FilterRange
        let column: Int
        let values: [String]
        let selected: Set<String>
    }

    let document: XMLDocument
    private let root: XMLElement
    private let sheetData: XMLElement
    private let shared: [(String, Bool)]
    private var rows: [Int: XMLElement] = [:]
    private var cells: [CellAddress: XMLElement] = [:]
    private var merges: [(CellAddress, CellAddress)] = []
    private var formulaRanges: [(CellAddress, CellAddress)] = []
    private let signed: Bool
    private let protectedSheet: Bool
    private let styles: SheetStyles
    private let defaultHeight: CGFloat
    private let defaultWidth: CGFloat
    private var columns: [ColumnLayout]
    private(set) var layoutRevision = 0
    var canResize: Bool { !signed && !protectedSheet }
    let showGridLines: Bool

    private struct ColumnLayout {
        let columns: ClosedRange<Int>
        let width: CGFloat?
        let hidden: Bool
        let style: Int?
    }
    private(set) var lastRow = 1
    private var manualHidden: Set<Int> = []
    private var hiddenRows: Set<Int> = []
    private(set) var visibilityRevision = 0
    private var filterRange: FilterRange?
    var savedFilterRange: FilterRange? { filterRange }
    private var filterValues: [Int: Set<String>] = [:]
    private var hasAdvancedFilter = false
    var hasValueFilters: Bool { !filterValues.isEmpty && !hasAdvancedFilter }
    var hasActiveFilter: Bool { hasValueFilters || hasAdvancedFilter }

    init(document: XMLDocument, shared: [(String, Bool)], signed: Bool, styles: SheetStyles = SheetStyles()) throws {
        guard let root = document.rootElement(), let data = root.child("sheetData") else {
            throw OfficeError("无法读取工作表内容。")
        }
        self.document = document
        self.root = root
        sheetData = data
        self.shared = shared
        self.signed = signed
        self.styles = styles
        let sizing = root.child("sheetFormatPr")
        defaultHeight = Self.size(sizing?.attr("defaultRowHeight"), minimum: 5, maximum: 409) ?? 20
        defaultWidth = Self.size(sizing?.attr("defaultColWidth"), minimum: 0, maximum: 255)
            .map { Self.widthInPoints($0) } ?? (Self.size(sizing?.attr("baseColWidth"), minimum: 1, maximum: 255)
                .map { Self.widthInPoints($0 + 5 / 7) } ?? 64)
        columns = Self.readColumns(root)
        showGridLines = !["0", "false"].contains(root.child("sheetViews")?.child("sheetView")?.attr("showGridLines") ?? "")
        protectedSheet = root.child("sheetProtection").map { ($0.attr("sheet") ?? "1") != "0" } ?? false
        var previousRow = 0
        for row in data.namedChildren("row") {
            let rowNumber = row.attr("r").flatMap(Int.init) ?? (previousRow + 1)
            guard (1...CellAddress.maxRow).contains(rowNumber) else { continue }
            previousRow = rowNumber
            rows[rowNumber] = row
            if ["1", "true"].contains(row.attr("hidden") ?? "") { hiddenRows.insert(rowNumber) }
            var previousColumn = 0
            for cell in row.namedChildren("c") {
                let address = cell.attr("r").flatMap(CellAddress.init)
                    ?? CellAddress(row: rowNumber, column: previousColumn + 1)
                previousColumn = address.column
                cells[address] = cell
                if let reference = cell.child("f")?.attr("ref"), let range = Self.range(reference) {
                    formulaRanges.append(range)
                }
            }
            lastRow = max(lastRow, rowNumber)
        }
        merges = (root.child("mergeCells")?.namedChildren("mergeCell") ?? []).compactMap {
            $0.attr("ref").flatMap(Self.range)
        }
        loadFilters()
    }

    private func loadFilters() {
        if let filter = root.child("autoFilter") {
            filterRange = filter.attr("ref").flatMap(Self.range).flatMap(FilterRange.init)
            if let filterRange {
                for column in filter.namedChildren("filterColumn") {
                    guard let id = column.attr("colId").flatMap(Int.init), id >= 0,
                          id <= filterRange.last.column - filterRange.first.column else {
                        hasAdvancedFilter = true
                        continue
                    }
                    if column.elements.isEmpty { continue }
                    guard let values = column.child("filters"), column.elements.count == 1,
                          values.attr("calendarType") == nil, values.elements.allSatisfy({ $0.tag == "filter" }) else {
                        hasAdvancedFilter = true
                        continue
                    }
                    var allowed = Set(values.namedChildren("filter").compactMap { $0.attr("val") })
                    if ["1", "true"].contains(values.attr("blank") ?? "") { allowed.insert("") }
                    filterValues[id + filterRange.first.column] = allowed
                }
                if filterRange.rows.count > 50_000 { hasAdvancedFilter = true }
            } else {
                hasAdvancedFilter = true
            }
        }
        manualHidden = Set(hiddenRows.filter { row in
            hasAdvancedFilter || (rows[row]?.attr("outlineLevel").flatMap(Int.init) ?? 0) > 0 || !excluded(row)
        })
    }

    private func checkFilterSupport() throws {
        guard !signed, !protectedSheet else { throw OfficeError("工作表已受保护，无法保存筛选。") }
        guard !hasAdvancedFilter, root.child("tableParts") == nil else {
            throw OfficeError("此工作表使用结构化表或高级筛选，请在 LibreOffice 中处理。")
        }
    }

    func options(for address: CellAddress) throws -> FilterOptions {
        try checkFilterSupport()
        let range: FilterRange
        if let existing = filterRange {
            range = existing
        } else {
            let columns = cells.keys.filter { $0.row == address.row && !display($0).isEmpty }.map(\.column)
            guard let left = columns.min(), let right = columns.max() else {
                throw OfficeError("请先选中任意一个表头单元格，再设置筛选。")
            }
            let end = cells.keys.lazy.filter { (left...right).contains($0.column) }.map(\.row).max() ?? address.row
            guard let inferred = FilterRange((CellAddress(row: address.row, column: left), CellAddress(row: end, column: right))) else {
                throw OfficeError("表头下方没有可筛选的数据。")
            }
            range = inferred
        }
        guard range.columns.contains(address.column) else { throw OfficeError("请选中筛选范围中的一列。") }
        guard range.rows.count <= 50_000 else { throw OfficeError("此筛选范围超过 50,000 行，请在 LibreOffice 中处理。") }
        var unique = Set<String>()
        for row in (range.first.row + 1)...range.last.row {
            unique.insert(display(CellAddress(row: row, column: address.column)))
            guard unique.count <= 1_000 else { throw OfficeError("此列有超过 1,000 个不同值，请在 LibreOffice 中筛选。") }
        }
        let existing = filterValues[address.column]
        if let existing { unique.formUnion(existing) }
        let values = unique.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        return FilterOptions(range: range, column: address.column, values: values, selected: existing ?? unique)
    }

    func filter(_ options: FilterOptions, values: Set<String>) throws {
        try checkFilterSupport()
        guard !values.isEmpty, values.isSubset(of: Set(options.values)) else {
            throw OfficeError("请至少选择一个有效筛选值。")
        }
        filterRange = options.range
        let node: XMLElement
        if let current = root.child("autoFilter") {
            node = current
        } else {
            node = root.newChild("autoFilter")
            let following = ["sortState", "dataConsolidate", "customSheetViews", "mergeCells", "phoneticPr",
                             "conditionalFormatting", "dataValidations", "hyperlinks", "printOptions", "pageMargins",
                             "pageSetup", "headerFooter", "rowBreaks", "colBreaks", "customProperties", "cellWatches",
                             "ignoredErrors", "smartTags", "drawing", "legacyDrawing", "legacyDrawingHF", "picture",
                             "oleObjects", "controls", "webPublishItems", "tableParts", "extLst"]
            root.insert(node, before: root.elements.first { following.contains($0.tag) })
        }
        node.setAttr("ref", options.range.label)
        let id = String(options.column - options.range.first.column)
        let existing = node.namedChildren("filterColumn").first { $0.attr("colId") == id }
        if values.count == options.values.count {
            filterValues.removeValue(forKey: options.column)
            existing?.child("filters")?.detach()
        } else {
            filterValues[options.column] = values
            let column = existing ?? node.newChild("filterColumn")
            column.setAttr("colId", id)
            if existing == nil { node.insert(column, before: node.elements.first { $0.tag != "filterColumn" }) }
            column.child("filters")?.detach()
            let filters = column.newChild("filters")
            if values.contains("") { filters.setAttr("blank", "1") }
            for value in values.sorted() where !value.isEmpty {
                let item = filters.newChild("filter")
                item.setAttr("val", value)
                filters.addChild(item)
            }
            column.addChild(filters)
        }
        applyVisibility()
    }

    func clearValueFilters() throws {
        try checkFilterSupport()
        for column in root.child("autoFilter")?.namedChildren("filterColumn") ?? [] {
            column.child("filters")?.detach()
        }
        filterValues.removeAll()
        applyVisibility()
    }

    private func excluded(_ row: Int) -> Bool {
        guard let range = filterRange, row > range.first.row, range.rows.contains(row) else { return false }
        return filterValues.contains { column, allowed in !allowed.contains(display(CellAddress(row: row, column: column))) }
    }

    private func applyVisibility() {
        guard !hasAdvancedFilter else { return }
        var hidden = manualHidden
        if let range = filterRange, !filterValues.isEmpty {
            for row in range.rows where excluded(row) { hidden.insert(row) }
        }
        for row in hiddenRows.subtracting(hidden) { rows[row]?.removeAttribute(forName: "hidden") }
        let additions = hidden.subtracting(hiddenRows).sorted()
        let oldRows = rows.keys.sorted()
        var cursor = 0
        for id in additions {
            if let row = rows[id] {
                row.setAttr("hidden", "1")
                continue
            }
            while cursor < oldRows.count, oldRows[cursor] < id { cursor += 1 }
            let row = newRow(id, before: cursor < oldRows.count ? rows[oldRows[cursor]] : nil)
            row.setAttr("hidden", "1")
        }
        if hiddenRows != hidden {
            hiddenRows = hidden
            visibilityRevision += 1
        }
    }

    func isHidden(_ row: Int) -> Bool { hiddenRows.contains(row) }
    func visibleRows(upTo limit: Int) -> [Int]? {
        hiddenRows.isEmpty ? nil : (1...limit).filter { !hiddenRows.contains($0) }
    }

    func paste(_ text: String, at origin: CellAddress) throws -> Int {
        let input = try ClipboardGrid.rows(from: text)
        guard !hasActiveFilter else { throw OfficeError("请清除筛选后再批量粘贴，以免覆盖未显示的单元格。") }
        var cellsToEdit: [(CellAddress, String, CellKind)] = []
        for (rowOffset, row) in input.enumerated() {
            for (colOffset, value) in row.enumerated() {
                let target = CellAddress(row: origin.row + rowOffset, column: origin.column + colOffset)
                let kind = ClipboardGrid.kind(for: value)
                do {
                    try validate(target, text: value, kind: kind)
                    guard !isHidden(target.row), !isColumnHidden(target.column) else {
                        throw OfficeError("目标行或列已隐藏。")
                    }
                    guard !merges.contains(where: { contains(target, in: $0) }) else {
                        throw OfficeError("批量粘贴区域不能经过合并单元格。")
                    }
                } catch {
                    throw OfficeError("无法粘贴到 \(target.label) · \(error.localizedDescription)")
                }
                cellsToEdit.append((target, value, kind))
            }
        }
        for (target, value, kind) in cellsToEdit { write(target, text: value, kind: kind) }
        return cellsToEdit.count
    }

    private static func range(_ value: String) -> (CellAddress, CellAddress)? {
        let pieces = value.split(separator: ":")
        guard let first = pieces.first.flatMap({ CellAddress(String($0)) }),
              let last = pieces.last.flatMap({ CellAddress(String($0)) }) else { return nil }
        return (first, last)
    }

    private func contains(_ address: CellAddress, in range: (CellAddress, CellAddress)) -> Bool {
        address.row >= range.0.row && address.row <= range.1.row
            && address.column >= range.0.column && address.column <= range.1.column
    }

    private func contents(_ cell: XMLElement?) -> CellValue {
        guard let cell else { return CellValue() }
        let value = cell.child("v")?.stringValue ?? ""
        let formula = cell.child("f").map { $0.stringValue ?? "" }
        switch cell.attr("t") {
        case "s":
            guard let index = Int(value), shared.indices.contains(index) else {
                return CellValue(restriction: "共享文本无法识别。")
            }
            let (text, rich) = shared[index]
            return CellValue(text: text, formula: formula, restriction: rich ? "此单元格含富文本格式。" : nil)
        case "inlineStr":
            let (text, rich) = cell.child("is").map(Workbook.readString) ?? ("", false)
            return CellValue(text: text, formula: formula, restriction: rich ? "此单元格含富文本格式。" : nil)
        case "str":
            return CellValue(text: value, formula: formula)
        case nil, "n":
            return CellValue(text: value, kind: value.isEmpty ? .text : .number, formula: formula)
        default:
            return CellValue(text: value, formula: formula, restriction: "此单元格含特殊数据类型。")
        }
    }

    private static func size(_ raw: String?, minimum: Double, maximum: Double) -> CGFloat? {
        guard let value = raw.flatMap(Double.init), value.isFinite, (minimum...maximum).contains(value) else { return nil }
        return CGFloat(value)
    }

    static let rowResizeLimits: ClosedRange<CGFloat> = 8...409
    static let columnResizeLimits: ClosedRange<CGFloat> = 12...1_785

    private static func widthInPoints(_ value: CGFloat) -> CGFloat { max(6, floor(value * 7 + 0.5)) }

    private static func columnRange(_ element: XMLElement) -> ClosedRange<Int>? {
        guard let first = element.attr("min").flatMap(Int.init),
              let last = element.attr("max").flatMap(Int.init),
              (1...CellAddress.maxColumn).contains(first),
              (first...CellAddress.maxColumn).contains(last) else { return nil }
        return first...last
    }

    private static func readColumns(_ root: XMLElement) -> [ColumnLayout] {
        root.namedChildren("cols").flatMap { $0.namedChildren("col") }.compactMap { item in
            guard let range = columnRange(item) else { return nil }
            return ColumnLayout(columns: range,
                width: size(item.attr("width"), minimum: 0, maximum: 255).map(widthInPoints),
                hidden: ["1", "true"].contains(item.attr("hidden") ?? ""), style: item.attr("style").flatMap(Int.init))
        }
    }

    func rowHeight(_ row: Int) -> CGFloat {
        Self.size(rows[row]?.attr("ht"), minimum: 3, maximum: 409) ?? defaultHeight
    }

    private func column(_ number: Int) -> ColumnLayout? {
        columns.last(where: { $0.columns.contains(number) })
    }

    func columnWidth(_ number: Int) -> CGFloat { column(number)?.width ?? defaultWidth }
    func isColumnHidden(_ number: Int) -> Bool { column(number)?.hidden ?? false }

    func resizeRow(_ index: Int, to requested: CGFloat) throws -> Bool {
        guard canResize, (1...CellAddress.maxRow).contains(index), !isHidden(index), requested.isFinite else {
            throw OfficeError("该行无法调整高度。")
        }
        let limits = Self.rowResizeLimits
        let height = min(limits.upperBound, max(limits.lowerBound, (requested * 4).rounded() / 4))
        guard abs(height - rowHeight(index)) >= 0.24 else { return false }
        let row = ensureRow(index)
        row.setAttr("ht", String(Double(height)))
        row.setAttr("customHeight", "1")
        layoutRevision += 1
        return true
    }

    func resizeColumn(_ index: Int, to requested: CGFloat) throws -> Bool {
        guard canResize, (1...CellAddress.maxColumn).contains(index), !isColumnHidden(index), requested.isFinite else {
            throw OfficeError("该列无法调整宽度。")
        }
        let limits = Self.columnResizeLimits
        let widthInPoints = min(limits.upperBound, max(limits.lowerBound, requested.rounded()))
        guard abs(widthInPoints - columnWidth(index)) >= 0.99 else { return false }
        let encodedWidth = (widthInPoints * 256 / 7).rounded() / 256
        let groups = root.namedChildren("cols")
        let original = groups.flatMap { $0.namedChildren("col") }
            .last { Self.columnRange($0)?.contains(index) == true }

        let selected: XMLElement
        if let original, let range = Self.columnRange(original), let group = original.parent as? XMLElement {
            if range.lowerBound < index, let left = original.copy() as? XMLElement {
                left.setAttr("max", String(index - 1))
                group.insert(left, before: original)
            }
            if index < range.upperBound, let right = original.copy() as? XMLElement {
                right.setAttr("min", String(index + 1))
                group.insertChild(right, at: original.index + 1)
            }
            selected = original
        } else {
            let group = groups.first ?? root.newChild("cols")
            if group.parent == nil { root.insert(group, before: sheetData) }
            selected = group.newChild("col")
            group.insert(selected, before: group.namedChildren("col").first {
                (Self.columnRange($0)?.lowerBound ?? 0) > index
            })
        }
        selected.setAttr("min", String(index))
        selected.setAttr("max", String(index))
        selected.setAttr("width", String(Double(encodedWidth)))
        selected.setAttr("customWidth", "1")
        selected.removeAttribute(forName: "bestFit")
        columns = Self.readColumns(root)
        layoutRevision += 1
        return true
    }

    func cellStyle(_ address: CellAddress) -> SheetCellStyle {
        let row = rows[address.row]
        let rowStyle = row?.attr("customFormat") == "0" ? nil : row?.attr("s").flatMap(Int.init)
        let cellStyle = cells[address]?.attr("s").flatMap(Int.init)
        return styles.style(cellStyle ?? rowStyle ?? column(address.column)?.style ?? 0)
    }

    func gridDisplay(_ address: CellAddress, style: SheetCellStyle) -> (text: String, rightAligned: Bool) {
        let cell = cells[address]
        let value = contents(cell)
        if cell?.attr("t") == "b" { return (value.text == "1" ? "TRUE" : "FALSE", false) }
        let number = value.kind == .number
        return (number ? styles.format(value.text, number: style.number) : value.text, number)
    }

    func search(_ query: String, limit: Int) -> [(CellAddress, String)] {
        guard !query.isEmpty, limit > 0 else { return [] }
        let addresses = cells.keys.sorted {
            $0.row == $1.row ? $0.column < $1.column : $0.row < $1.row
        }
        var results: [(CellAddress, String)] = []
        for address in addresses {
            guard !isHidden(address.row), !isColumnHidden(address.column) else { continue }
            let cell = contents(cells[address])
            let formula = cell.formula.map { "=" + $0 } ?? ""
            var matched: String?
            if cell.text.matchesDocumentQuery(query) { matched = cell.text }
            else if formula.matchesDocumentQuery(query) { matched = formula }
            else if cell.kind == .number || cells[address]?.attr("t") == "b" {
                let formatted = gridDisplay(address, style: cellStyle(address)).text
                if formatted != cell.text, formatted.matchesDocumentQuery(query) { matched = formatted }
            }
            if let matched {
                results.append((address, matched))
                if results.count == limit { break }
            }
        }
        return results
    }

    func display(_ address: CellAddress) -> String { contents(cells[address]).text }

    func value(_ address: CellAddress) -> CellValue {
        let cell = cells[address]
        var value = contents(cell)
        if signed { value.restriction = "工作簿带有数字签名。" }
        else if protectedSheet { value.restriction = "此工作表已受保护。" }
        else if value.formula != nil { value.restriction = "公式单元格可查看，编辑请用 LibreOffice。" }
        else if cell?.attr("cm") != nil || cell?.attr("vm") != nil ||
                    formulaRanges.contains(where: { contains(address, in: $0) }) {
            value.restriction = "此单元格属于公式区域或含专用元数据。"
        } else if merges.contains(where: { address != $0.0 && contains(address, in: $0) }) {
            value.restriction = "请修改合并单元格的左上角。"
        }
        return value
    }

    static func isNumber(_ value: String) -> Bool {
        value.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
            && Double(value)?.isFinite == true
    }

    func edit(_ address: CellAddress, text: String, kind: CellKind) throws {
        try validate(address, text: text, kind: kind)
        write(address, text: text, kind: kind)
        if hasValueFilters { applyVisibility() }
    }

    private func validate(_ address: CellAddress, text: String, kind: CellKind) throws {
        guard (1...CellAddress.maxRow).contains(address.row), (1...CellAddress.maxColumn).contains(address.column) else {
            throw OfficeError("超出工作表范围。")
        }
        if let restriction = value(address).restriction { throw OfficeError(restriction) }
        guard text.utf16.count <= 32_767, !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else {
            throw OfficeError("内容过长或含不受支持的字符。")
        }
        if kind == .number, !text.isEmpty, !Self.isNumber(text) {
            throw OfficeError("请输入有效数字，例如 123 或 12.5。")
        }
    }

    private func write(_ address: CellAddress, text: String, kind: CellKind) {
        let cell = cells[address] ?? createCell(address)
        cell.child("v")?.detach()
        cell.child("is")?.detach()
        cell.removeAttribute(forName: "t")
        if !text.isEmpty {
            if kind == .text {
                cell.setAttr("t", "inlineStr")
                let inline = cell.newChild("is")
                let node = cell.newChild("t")
                node.setText(text)
                inline.addChild(node)
                cell.insert(inline, before: cell.child("extLst"))
            } else {
                let node = cell.newChild("v")
                node.setText(text)
                cell.insert(node, before: cell.child("extLst"))
            }
        }
        if let dimension = root.child("dimension"),
           let range = dimension.attr("ref").flatMap(Self.range) {
            let first = CellAddress(row: min(address.row, range.0.row), column: min(address.column, range.0.column))
            let last = CellAddress(row: max(address.row, range.1.row), column: max(address.column, range.1.column))
            dimension.setAttr("ref", first == last ? first.label : first.label + ":" + last.label)
        }
    }

    private func newRow(_ id: Int, before next: XMLElement?) -> XMLElement {
        let row = sheetData.newChild("row")
        row.setAttr("r", String(id))
        sheetData.insert(row, before: next)
        rows[id] = row
        lastRow = max(lastRow, id)
        return row
    }

    private func ensureRow(_ index: Int) -> XMLElement {
        if let existing = rows[index] { return existing }
        let next = index < lastRow ? rows.keys.filter { $0 > index }.min().flatMap { rows[$0] } : nil
        return newRow(index, before: next)
    }

    private func createCell(_ address: CellAddress) -> XMLElement {
        let row = ensureRow(address.row)
        row.removeAttribute(forName: "spans")
        let cell = row.newChild("c")
        cell.setAttr("r", address.label)
        var column = 0
        let later = row.elements.first { element in
            if element.tag != "c" { return true }
            column = element.attr("r").flatMap(CellAddress.init)?.column ?? (column + 1)
            return column > address.column
        }
        row.insert(cell, before: later)
        cells[address] = cell
        return cell
    }
}
