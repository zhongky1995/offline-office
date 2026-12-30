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
    case formula = "公式"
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
    let allSheets: [Sheet]
    private var dynamicIndex: String?
    private let hasOtherMetadata: Bool
    let hasExternalLinks: Bool
    let date1904: Bool
    private var styles: SheetStyles
    private var stylePath: String?
    private let theme: XMLDocument?
    private var styleUpdates: [String: XMLDocument] = [:]
    let main: XMLDocument
    let mainPath: String
    private var shared: [(String, Bool)] = []
    private var loaded: [String: Worksheet] = [:]
    private var changed: Set<String> = []
    private var valuesChanged = false
    private var filterDefinitionsChanged: Set<Int> = []

    convenience init(_ url: URL) throws { try self.init(package: OfficePackage(url)) }

    init(package archive: OfficePackage) throws {
        package = archive
        mainPath = try package.mainPart(type: "xl")
        main = try package.xml(mainPath)
        let relationships = try package.relationships(for: mainPath)
        let metadata = relationships.values.first { $0.type.hasSuffix("/sheetMetadata") }
        hasOtherMetadata = metadata != nil || package.entries.contains("xl/metadata.xml")
        if let path = metadata?.path, let doc = try? package.xml(path) { dynamicIndex = Self.arrayIndex(doc) }
        hasExternalLinks = relationships.values.contains { $0.type.hasSuffix("/externalLink") }
        let declaredSheets = main.rootElement()?.child("sheets")?.namedChildren("sheet") ?? []
        allSheets = declaredSheets.enumerated().compactMap { localIndex, node in
            guard let id = node.relationshipID, let relation = relationships[id],
                  relation.type.hasSuffix("/worksheet") else { return nil }
            return Sheet(name: node.attr("name") ?? "工作表", path: relation.path, localIndex: localIndex)
        }
        sheets = allSheets.filter { declaredSheets[$0.localIndex].attr("state").map { $0 == "visible" } ?? true }
        guard !sheets.isEmpty else { throw OfficeError("工作簿中没有可打开的工作表。") }
        let stylePart = relationships.values.first { $0.type.hasSuffix("/styles") }
        let themePart = relationships.values.first { $0.type.hasSuffix("/theme") }
        let base1904 = ["1", "true"].contains(main.rootElement()?.child("workbookPr")?.attr("date1904") ?? "")
        date1904 = base1904
        stylePath = stylePart?.path
        theme = themePart.flatMap { try? archive.xml($0.path) }
        styles = SheetStyles(document: stylePart.flatMap { try? archive.xml($0.path) }, theme: theme, date1904: base1904)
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
        try worksheet(sheets[index])
    }

    func worksheet(_ reference: Sheet) throws -> Worksheet {
        if let sheet = loaded[reference.path] { return sheet }
        let sheet = try Worksheet(document: package.xml(reference.path), shared: shared, signed: package.signed, styles: styles)
        sheet.dynamicIndex = dynamicIndex
        loaded[reference.path] = sheet
        return sheet
    }

    func search(_ query: String, in sheet: Int, limit: Int) throws -> [DocumentSearchHit] {
        try worksheet(sheet).search(query, limit: limit).map { address, value in
            DocumentSearchHit(location: .cell(sheet: sheet, address: address),
                              description: sheets[sheet].name + " · " + address.label,
                              excerpt: DocumentSearchHit.excerpt(in: value, matching: query))
        }
    }

    func edit(_ address: CellAddress, sheet index: Int, text: String, kind: CellKind, replaceFormula: Bool = false) throws {
        try worksheet(index).edit(address, text: text, kind: kind, replaceFormula: replaceFormula)
        changed.insert(sheets[index].path)
        valuesChanged = true
    }

    func resizeRow(_ row: Int, to height: CGFloat, sheet index: Int) throws -> Bool {
        guard try worksheet(index).resizeRow(row, to: height) else { return false }
        changed.insert(sheets[index].path)
        return true
    }

    func resizeColumn(_ column: Int, to width: CGFloat, sheet index: Int) throws -> Bool {
        guard try worksheet(index).resizeColumn(column, to: width) else { return false }
        changed.insert(sheets[index].path)
        return true
    }

    func paste(_ text: String, at address: CellAddress, sheet index: Int) throws -> Int {
        try updateCells(GridSelection(address), pasting: GridBlock(text: text), sheet: index)
    }

    func updateCells(_ selection: GridSelection, pasting block: GridBlock?, sheet index: Int) throws -> Int {
        let grid = try worksheet(index)
        // Stage number-format changes before touching any values. A failed
        // destination check must not leave a partially formatted selection.
        var dateStyles: [(CellAddress, Int)] = []
        var editor: SheetStyleEditor?
        if let block, let stylePath, block.entries.contains(where: { $0.contains { $0.dateFormat != nil } }) {
            try block.forEachTarget(in: selection) { address, entry in
                guard let format = entry.dateFormat, !styles.isCalendarDate(grid.cellStyle(address).number) else { return }
                if editor == nil {
                    let original = try styleUpdates[stylePath] ?? package.xml(stylePath)
                    editor = try SheetStyleEditor(original, change: .number(.date))
                }
                if let editor {
                    let id = try editor.withNumberFormat(format, for: grid.styleIndex(address))
                    dateStyles.append((address, id))
                }
            }
        }
        let count = try grid.updateCells(selection, pasting: block)
        if count > 0 {
            if let editor, let stylePath {
                installStyles(editor.document, path: stylePath)
                for (address, id) in dateStyles { grid.setStyle(id, at: address) }
            }
            changed.insert(sheets[index].path)
            valuesChanged = true
        }
        return count
    }

    // A snapshot of workbook-local style IDs, never the source cells or their values.
    struct FormatPattern {
        fileprivate weak var owner: Workbook?
        fileprivate let ids: [[Int]]
        let label: String

        func destination(_ selection: GridSelection) throws -> GridSelection {
            if selection.multiple { return selection }
            let start = selection.first
            let end = CellAddress(row: start.row + ids.count - 1, column: start.column + ids[0].count - 1)
            guard end.row <= CellAddress.maxRow, end.column <= CellAddress.maxColumn else {
                throw OfficeError("格式刷超出工作表边界。请重新选择起点。")
            }
            return GridSelection(start, end)
        }

        func style(row: Int, column: Int) -> Int {
            let line = ids[row % ids.count]
            return line[column % line.count]
        }
    }

    func copyFormat(_ selection: GridSelection, sheet index: Int) throws -> FormatPattern {
        let grid = try worksheet(index)
        let ids = try selection.visible(in: grid).map { $0.map(grid.styleIndex) }
        guard ids.first?.isEmpty == false else { throw OfficeError("请选择可见的单元格。") }
        return FormatPattern(owner: self, ids: ids, label: sheets[index].name + "!" + selection.label)
    }

    func format(_ selection: GridSelection, sheet index: Int, change: SheetFormat) throws -> Int {
        let grid = try worksheet(index)
        guard grid.canResize else { throw OfficeError("工作表受保护或工作簿已签名。") }
        let cells = try selection.visible(in: grid)
        if case .paint(let pattern) = change {
            guard pattern.owner === self else { throw OfficeError("请在当前工作簿中重新选择格式。") }
            if stylePath == nil { return 0 }
        }
        var parts = styleUpdates
        let path: String
        let original: XMLDocument
        if let stylePath {
            path = stylePath
            original = try parts[path] ?? package.xml(path)
        } else {
            // Minimal OOXML exports can omit the style part and both declarations.
            let relPath = OfficePackage.relationshipPath(mainPath)
            let rel = try parts[relPath] ?? package.xml(relPath)
            let types = try parts["[Content_Types].xml"] ?? package.xml("[Content_Types].xml")
            guard let links = rel.rootElement(), let contents = types.rootElement(),
                  let type = links.elements.compactMap({ $0.attr("Type") }).first(where: { $0.hasSuffix("/worksheet") }) else {
                throw OfficeError("无法为此文件创建样式表。")
            }
            path = package.entries.contains("xl/styles.xml") ? "xl/styles-\(UUID().uuidString).xml" : "xl/styles.xml"
            let link = links.newChild("Relationship")
            link.setAttr("Id", "rId" + UUID().uuidString)
            link.setAttr("Type", String(type.dropLast("worksheet".count)) + "styles")
            link.setAttr("Target", "/" + path)
            links.addChild(link)
            let entry = contents.newChild("Override")
            entry.setAttr("PartName", "/" + path)
            entry.setAttr("ContentType", "application/vnd.openxmlformats-officedocument.spreadsheetml.styles+xml")
            contents.addChild(entry)
            parts[relPath] = rel
            parts["[Content_Types].xml"] = types
            original = try SheetStyleEditor.standard(namespace: main.rootElement()?.uri ?? "")
        }
        let editor = try SheetStyleEditor(original, change: change)
        var edits: [(CellAddress, Int)] = []
        for (y, row) in cells.enumerated() {
            for (x, address) in row.enumerated() {
                let old = grid.styleIndex(address)
                let next = try editor.index(for: old, address: address, in: selection, row: y, column: x)
                if next != old { edits.append((address, next)) }
            }
        }
        guard !edits.isEmpty else { return 0 }
        if editor.addedRecords {
            styleUpdates = parts
            installStyles(editor.document, path: path)
        }
        for (address, id) in edits { grid.setStyle(id, at: address) }
        changed.insert(sheets[index].path)
        return edits.count
    }

    private func installStyles(_ document: XMLDocument, path: String) {
        styleUpdates[path] = document
        stylePath = path
        styles = SheetStyles(document: document, theme: theme, date1904: date1904)
        for sheet in loaded.values { sheet.styles = styles }
    }

    func filter(_ options: Worksheet.FilterOptions, values: Set<String>, sheet index: Int) throws {
        try worksheet(index).filter(options, values: values)
        changed.insert(sheets[index].path)
        filterDefinitionsChanged.insert(index)
    }

    func clearFilters(sheet index: Int) throws {
        try worksheet(index).clearValueFilters()
        changed.insert(sheets[index].path)
    }

    var previewParts: [String: Data] {
        package.snapshot(updating: updates.mapValues(\.xmlData)).parts
    }

    @discardableResult
    func applyCalculation(_ updates: [String: Worksheet.Calculation]) throws -> Bool {
        let targets = try allSheets.compactMap { reference -> (String, Worksheet, Worksheet.Calculation)? in
            guard let update = updates[reference.path] else { return nil }
            return (reference.path, try worksheet(reference), update)
        }
        if targets.contains(where: { !$0.2.dynamicAnchors.isEmpty }) { try installDynamicMetadata() }
        var modified = false
        for (path, sheet, update) in targets where sheet.applyCalculation(update) {
            changed.insert(path)
            modified = true
        }
        return modified
    }

    func printArea(for sheet: Sheet) -> String? {
        main.rootElement()?.child("definedNames")?.namedChildren("definedName").first {
            $0.attr("name") == "_xlnm.Print_Area" && $0.attr("localSheetId") == String(sheet.localIndex)
        }?.stringValue
    }

    private var updates: [String: XMLDocument] {
        guard let root = main.rootElement() else { return [:] }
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
                let sheet = sheets[index]
                guard let range = loaded[sheet.path]?.savedFilterRange else { continue }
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
        var updates = styleUpdates
        if valuesChanged || !filterDefinitionsChanged.isEmpty { updates[mainPath] = main }
        for path in changed {
            updates[path] = loaded[path]?.document
        }
        return updates
    }

    func save() throws {
        try package.save(updates)
        styleUpdates.removeAll()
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
    fileprivate let root: XMLElement
    private let sheetData: XMLElement
    private let shared: [(String, Bool)]
    private var rows: [Int: XMLElement] = [:]
    fileprivate var dynamicIndex: String?
    fileprivate var cells: [CellAddress: XMLElement] = [:]
    private(set) var frozen: SheetFreeze = .none
    private(set) var merges: [(CellAddress, CellAddress)] = [] {
        didSet { mergeIndex = nil }
    }
    private var mergeIndex: [(range: GridSelection, lastRow: Int)]?
    private var formulaRanges: [(CellAddress, CellAddress)] = []
    private let signed: Bool
    private let protectedSheet: Bool
    fileprivate(set) var styles: SheetStyles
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
    fileprivate var hiddenRows: Set<Int> = []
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
        frozen = readFreeze()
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
            throw OfficeError("暂不支持修改结构化表或高级筛选。")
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
        guard range.rows.count <= 50_000 else { throw OfficeError("请将筛选范围缩小至 50,000 行以内。") }
        var unique = Set<String>()
        for row in (range.first.row + 1)...range.last.row {
            unique.insert(display(CellAddress(row: row, column: address.column)))
            guard unique.count <= 1_000 else { throw OfficeError("此列有超过 1,000 个不同值，请缩小筛选范围。") }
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

    // Validate the entire destination before changing any XML. Clearing leaves
    // the existing style and row/column structure in place.
    func updateCells(_ selection: GridSelection, pasting block: GridBlock?) throws -> Int {
        var edits: [(CellAddress, String, CellKind)] = []
        if let block {
            guard !hasActiveFilter else { throw OfficeError("请清除筛选后再批量粘贴，以免覆盖未显示的单元格。") }
            try block.forEachTarget(in: selection) { target, entry in
                do {
                    let text = try entry.source.map { try SheetChange.copiedFormula(entry.text, from: $0, to: target) } ?? entry.text
                    try validate(target, text: text, kind: entry.kind)
                    guard !isHidden(target.row), !isColumnHidden(target.column) else {
                        throw OfficeError("目标行或列已隐藏。")
                    }
                    guard !merges.contains(where: { contains(target, in: $0) }) else {
                        throw OfficeError("批量粘贴区域不能经过合并单元格。")
                    }
                    if !text.isEmpty || cells[target] != nil { edits.append((target, text, entry.kind)) }
                } catch {
                    throw OfficeError("无法粘贴到 \(target.label) · \(error.localizedDescription)")
                }
            }
        } else {
            for row in try selection.visible(in: self) {
                for target in row {
                    if selection.multiple, merges.contains(where: { contains(target, in: $0) }) {
                        throw OfficeError("选区经过合并单元格，请单独清空合并区域的左上角。")
                    }
                    guard cells[target] != nil else { continue }
                    let old = value(target)
                    if let restriction = old.restriction { throw OfficeError("\(target.label) · \(restriction)") }
                    if old.formula != nil || !old.text.isEmpty { edits.append((target, "", .text)) }
                }
            }
        }
        for (target, text, kind) in edits { write(target, text: text, kind: kind) }
        if !edits.isEmpty && hasValueFilters { applyVisibility() }
        return edits.count
    }

    static func range(_ value: String) -> (CellAddress, CellAddress)? {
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
        let formula = cell.child("f").map { node in
            let raw = node.stringValue ?? ""
            return raw.hasPrefix("=") ? String(raw.dropFirst()) : raw
        }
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
    // Column storage and drag sizes use 96-dpi pixels. Row heights and
    // type sizes already use 72-dpi points.
    static let pointsPerColumnUnit: CGFloat = 72.0 / 96.0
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

    fileprivate func setStyle(_ index: Int, at address: CellAddress) {
        let cell = cells[address] ?? createCell(address)
        cell.setAttr("s", String(index))
        extendDimension(to: address)
    }

    fileprivate func styleIndex(_ address: CellAddress) -> Int {
        let row = rows[address.row]
        let rowStyle = row?.attr("customFormat") == "0" ? nil : row?.attr("s").flatMap(Int.init)
        let cellStyle = cells[address]?.attr("s").flatMap(Int.init)
        return cellStyle ?? rowStyle ?? column(address.column)?.style ?? 0
    }

    func cellStyle(_ address: CellAddress) -> SheetCellStyle {
        styles.style(styleIndex(address))
    }

    func numberFormat(_ address: CellAddress) -> SheetFormat.Number? {
        styles.numberFormat(cellStyle(address).number)
    }

    // A styled empty cell can receive overflow. A formula returning an
    // empty string still owns its space, as do numeric and error cells.
    func isBlankForOverflow(_ address: CellAddress) -> Bool {
        guard let cell = cells[address] else { return true }
        guard cell.child("f") == nil else { return false }
        if cell.child("v") == nil && cell.child("is") == nil { return true }
        let value = contents(cell)
        return value.text.isEmpty && value.restriction == nil
    }

    func hasGridText(_ address: CellAddress) -> Bool {
        guard let kind = cells[address]?.attr("t") else { return false }
        return kind == "s" || kind == "str" || kind == "inlineStr"
    }

    func gridDisplay(_ address: CellAddress, style: SheetCellStyle) -> (text: String, rightAligned: Bool) {
        let cell = cells[address]
        let value = contents(cell)
        if cell?.attr("t") == "b" { return (value.text == "1" ? "TRUE" : "FALSE", false) }
        let number = value.kind == .number
        return (number ? styles.format(value.text, number: style.number) : value.text, number)
    }

    struct FormulaCache: Equatable {
        let type: String?
        let value: String?

        static let empty = Self(type: nil, value: nil)
    }

    struct Calculation {
        var values: [CellAddress: FormulaCache] = [:]
        var arrayReferences: [CellAddress: String] = [:]
        var dynamicAnchors: Set<CellAddress> = []
        var letExpressions: [CellAddress: String] = [:]
        var issues: [FormulaIssue] = []
    }

    var layoutCells: Dictionary<CellAddress, XMLElement>.Keys { cells.keys }

    var formulaCells: [CellAddress] { cells.keys.filter { cells[$0]?.child("f") != nil } }

    func calculatedValues(from output: Worksheet, formulas: [CellAddress], name: String, issues: [FormulaIssue]) -> Calculation {
        var total = Calculation()
        total.issues = issues
        let blocked = Set(issues.filter(\.keep).map(\.address))
        for address in formulas where !blocked.contains(address) {
            do {
                let result = try calculatedCell(from: output, address: address)
                total.values.merge(result.values) { _, new in new }
                total.arrayReferences.merge(result.arrayReferences) { _, new in new }
                total.dynamicAnchors.formUnion(result.dynamicAnchors)
                total.letExpressions.merge(result.letExpressions) { _, new in new }
            } catch {
                total.issues.append(FormulaIssue(sheet: name, row: address.row, column: address.column,
                                                 reason: "无法安全写入结果，已保留原值。", keep: true))
            }
        }
        return total
    }

    private func calculatedCell(from output: Worksheet, address: CellAddress) throws -> Calculation {
        let unsupported = OfficeError("工作簿包含暂不支持的公式或数组，已保留原公式结果。")
        var result = Calculation()
        guard let source = cells[address], let formula = source.child("f"),
              let calculated = output.cells[address], let outputFormula = calculated.child("f"),
              formula.attr("t") != "dataTable" else { throw unsupported }
        let cache = output.formulaCache(calculated)
        guard cache.value != nil, cache.type != "e" || Self.supportedFormulaErrors.contains(cache.value ?? "") else {
            throw unsupported
        }
        // IronCalc emits the Excel _xlpm. names scoped by LET. Only take
        // that encoding for new inputs that round-trip to the same formula.
        if source.child("v") == nil, let raw = formula.stringValue, raw.contains("_xlfn.LET("),
           let encoded = outputFormula.stringValue, encoded.contains("_xlpm."),
           FormulaEdit.expression(encoded, storing: false) == FormulaEdit.expression(raw, storing: false) {
            result.letExpressions[address] = encoded
        }
        result.values[address] = cache
        let incoming = output.isDynamic(calculated)
        let wasDynamic = isDynamic(source)
        guard formula.attr("t") == "array" || outputFormula.attr("t") == "array" else { return result }
        let originalRef = formula.attr("ref") ?? address.label
        let newRef = outputFormula.attr("ref") ?? address.label
        guard let original = Self.range(originalRef), original.0 == address,
              let current = Self.range(newRef), current.0 == address,
              original.1.row >= address.row, original.1.column >= address.column,
              current.1.row >= address.row, current.1.column >= address.column else { throw unsupported }
        if !wasDynamic && formula.attr("t") == "array" {
            guard newRef == originalRef else { throw unsupported }
        } else if incoming || wasDynamic {
            guard wasDynamic || (source.attr("cm") == nil && source.attr("vm") == nil &&
                  (formula.attr("t") ?? "normal") == "normal") else { throw unsupported }
            if !wasDynamic { result.dynamicAnchors.insert(address) }
        } else { throw unsupported }
        if newRef != originalRef || result.dynamicAnchors.contains(address) { result.arrayReferences[address] = newRef }
        if original.1 == address && current.1 == address { return result }
        for (member, existing) in cells
            where member != address && contains(member, in: original)
            && (!contains(member, in: current) || output.cells[member] == nil) {
            guard existing.child("f") == nil, existing.attr("cm") == nil, existing.attr("vm") == nil else {
                throw unsupported
            }
            result.values[member] = .empty
        }
        for (member, calculated) in output.cells where member != address && contains(member, in: current) {
            let existing = cells[member]
            let insideOriginal = contains(member, in: original)
            guard calculated.child("f") == nil, existing?.child("f") == nil,
                  existing?.attr("cm") == nil, existing?.attr("vm") == nil,
                  insideOriginal || formulaCache(existing) == .empty,
                  insideOriginal || !merges.contains(where: { contains(member, in: $0) }) else { throw unsupported }
            let cached = output.formulaCache(calculated)
            guard cached.type != "e" || Self.supportedFormulaErrors.contains(cached.value ?? "") else {
                throw unsupported
            }
            result.values[member] = cached
        }
        return result
    }

    private static let supportedFormulaErrors = Set(["#DIV/0!", "#N/A", "#NULL!", "#NUM!", "#REF!", "#VALUE!", "#SPILL!", "#CALC!"])

    private func formulaCache(_ cell: XMLElement?) -> FormulaCache {
        guard let cell else { return .empty }
        switch cell.attr("t") {
        case "s", "inlineStr": return FormulaCache(type: "str", value: contents(cell).text)
        case "str", "b", "e", "d": return FormulaCache(type: cell.attr("t"), value: cell.child("v")?.stringValue)
        default:
            guard let value = cell.child("v")?.stringValue else { return .empty }
            return FormulaCache(type: nil, value: value)
        }
    }

    @discardableResult
    func applyCalculation(_ calculation: Calculation) -> Bool {
        var changed = false
        let values = calculation.values.sorted {
            $0.key.row == $1.key.row ? $0.key.column < $1.key.column : $0.key.row < $1.key.row
        }
        for (address, cache) in values where formulaCache(cells[address]) != cache {
            let cell = cells[address] ?? createCell(address)
            cell.child("v")?.detach()
            cell.child("is")?.detach()
            if let type = cache.type { cell.setAttr("t", type) }
            else { cell.removeAttribute(forName: "t") }
            if let value = cache.value {
                let node = cell.newChild("v")
                node.setText(value)
                cell.insert(node, before: cell.child("extLst"))
                extendDimension(to: address)
            }
            changed = true
        }
        for (address, expression) in calculation.letExpressions {
            cells[address]?.child("f")?.setText(expression)
            changed = true
        }
        if !calculation.arrayReferences.isEmpty {
            for address in calculation.dynamicAnchors {
                cells[address]?.setAttr("cm", dynamicIndex ?? "1")
                cells[address]?.child("f")?.setAttr("t", "array")
            }
            for (address, reference) in calculation.arrayReferences {
                cells[address]?.child("f")?.setAttr("ref", reference)
            }
            formulaRanges = cells.values.compactMap { $0.child("f")?.attr("ref").flatMap(Self.range) }
            changed = true
        }
        return changed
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
        value.formula = value.formula.map { FormulaEdit.expression($0, storing: false) }
        if signed { value.restriction = "工作簿带有数字签名。" }
        else if protectedSheet { value.restriction = "此工作表已受保护。" }
        else if isDynamic(cell) { value.restriction = nil }
        else if let f = cell?.child("f"), (f.attr("t") ?? "normal") != "normal" || f.attr("ref") != nil {
            value.restriction = "共享、数组或数据表公式只读。"
        }
        else if cell?.attr("cm") != nil || cell?.attr("vm") != nil ||
                    formulaRanges.contains(where: { contains(address, in: $0) }) {
            value.restriction = "此单元格属于公式区域或含专用元数据。"
        } else if merges.contains(where: { address != $0.0 && contains(address, in: $0) }) {
            value.restriction = "请修改合并单元格的左上角。"
        }
        else if value.formula != nil { value.restriction = nil }
        return value
    }

    static func isNumber(_ value: String) -> Bool {
        value.range(of: #"^[+-]?(?:[0-9]+(?:\.[0-9]*)?|\.[0-9]+)(?:[eE][+-]?[0-9]+)?$"#, options: .regularExpression) != nil
            && Double(value)?.isFinite == true
    }

    func edit(_ address: CellAddress, text: String, kind: CellKind, replaceFormula: Bool = false) throws {
        try validate(address, text: text, kind: kind, replaceFormula: replaceFormula)
        write(address, text: text, kind: kind)
        if hasValueFilters { applyVisibility() }
    }

    private func validate(_ address: CellAddress, text: String, kind: CellKind, replaceFormula: Bool = false) throws {
        guard (1...CellAddress.maxRow).contains(address.row), (1...CellAddress.maxColumn).contains(address.column) else {
            throw OfficeError("超出工作表范围。")
        }
        let previous = value(address)
        if let restriction = previous.restriction { throw OfficeError(restriction) }
        if previous.formula != nil && kind != .formula && !replaceFormula { throw OfficeError("请先在公式模式中清空原公式。") }
        if kind == .formula && !text.isEmpty { try FormulaEdit.validate(text) }
        guard text.utf16.count <= 32_767, !text.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10, 13].contains($0.value) }) else {
            throw OfficeError("内容过长或含不受支持的字符。")
        }
        if kind == .number, !text.isEmpty, !Self.isNumber(text) {
            throw OfficeError("请输入有效数字，例如 123 或 12.5。")
        }
    }

    private func write(_ address: CellAddress, text: String, kind: CellKind) {
        let cell = cells[address] ?? createCell(address)
        removeSpill(cell)
        cell.child("f")?.detach()
        cell.child("v")?.detach()
        cell.child("is")?.detach()
        cell.removeAttribute(forName: "t")
        if !text.isEmpty {
            if kind == .formula {
                let formula = cell.newChild("f")
                formula.setText(FormulaEdit.expression(String(text.dropFirst()), storing: true))
                cell.insert(formula, before: cell.child("extLst"))
            } else if kind == .text {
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
        extendDimension(to: address)
    }

    private func extendDimension(to address: CellAddress) {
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

struct SheetFreeze: Equatable {
    let rows: Int
    let columns: Int

    init(rows: Int = 0, columns: Int = 0) {
        self.rows = rows
        self.columns = columns
    }

    init(before address: CellAddress) {
        self.init(rows: address.row - 1, columns: address.column - 1)
    }

    static let none = SheetFreeze()
    static let row = SheetFreeze(rows: 1)
    static let column = SheetFreeze(columns: 1)
    static let both = SheetFreeze(rows: 1, columns: 1)
    var isEmpty: Bool { self == .none }
    var boundary: CellAddress { CellAddress(row: rows + 1, column: columns + 1) }

    var summary: String {
        var parts = [String]()
        if rows > 0 { parts.append(rows == 1 ? "首行" : "前 \(rows) 行") }
        if columns > 0 { parts.append(columns == 1 ? "首列" : "前 \(columns) 列") }
        return parts.joined(separator: "和")
    }
}

extension GridSelection {
    var first: CellAddress { CellAddress(row: rows.lowerBound, column: columns.lowerBound) }
    var last: CellAddress { CellAddress(row: rows.upperBound, column: columns.upperBound) }
    func intersects(_ other: GridSelection) -> Bool {
        rows.overlaps(other.rows) && columns.overlaps(other.columns)
    }
}

extension Workbook {
    @discardableResult
    func freeze(_ options: SheetFreeze, sheet index: Int) throws -> Bool {
        let grid = try worksheet(index)
        guard try grid.setFreeze(options) else { return false }
        changed.insert(sheets[index].path)
        return true
    }

    func merge(_ area: GridSelection, sheet index: Int) throws {
        let grid = try worksheet(index)
        if let tables = grid.root.child("tableParts") {
            let relations = try package.relationships(for: sheets[index].path)
            for table in tables.namedChildren("tablePart") {
                guard let id = table.relationshipID, let link = relations[id],
                      let ref = try package.xml(link.path).rootElement()?.attr("ref").flatMap(Worksheet.range),
                      !area.intersects(GridSelection(ref.0, ref.1)) else {
                    throw OfficeError("合并区域不能与结构化表格重叠。")
                }
            }
        }
        try grid.merge(area)
        changed.insert(sheets[index].path)
    }

    @discardableResult
    func unmerge(_ area: GridSelection, sheet index: Int) throws -> Int {
        let count = try worksheet(index).unmerge(area)
        if count > 0 { changed.insert(sheets[index].path) }
        return count
    }
}

extension Worksheet {
    private var primaryView: XMLElement? {
        let views = root.child("sheetViews")?.namedChildren("sheetView") ?? []
        return views.first { $0.attr("workbookViewId") == "0" } ?? views.first
    }

    private func readFreeze() -> SheetFreeze {
        guard let pane = primaryView?.child("pane"), ["frozen", "frozenSplit"].contains(pane.attr("state")) else { return .none }
        func count(_ key: String, limit: Int) -> Int {
            guard let value = pane.attr(key).flatMap(Double.init), let n = Int(exactly: value),
                  (1..<limit).contains(n) else { return 0 }
            return n
        }
        return SheetFreeze(rows: count("ySplit", limit: CellAddress.maxRow),
                           columns: count("xSplit", limit: CellAddress.maxColumn))
    }

    fileprivate func setFreeze(_ options: SheetFreeze) throws -> Bool {
        guard canResize else { throw OfficeError("工作表受保护或工作簿已签名。") }
        guard (0..<CellAddress.maxRow).contains(options.rows), (0..<CellAddress.maxColumn).contains(options.columns)
        else { throw OfficeError("冻结范围超出工作表。") }
        if options == frozen { return false }
        let views = root.child("sheetViews") ?? root.newChild("sheetViews")
        if views.parent == nil {
            root.insert(views, before: root.elements.first { !["sheetPr", "dimension"].contains($0.tag) })
        }
        let view = primaryView ?? views.newChild("sheetView")
        if view.parent == nil {
            view.setAttr("workbookViewId", "0")
            views.insert(view, before: views.child("extLst"))
        }
        view.child("pane")?.detach()
        for old in view.namedChildren("selection") { old.detach() }
        view.removeAttribute(forName: "topLeftCell")
        let row = options.rows > 0, col = options.columns > 0
        let boundary = options.boundary
        let active = row && col ? "bottomRight" : row ? "bottomLeft" : "topRight"
        var nodes: [XMLElement] = []
        if !options.isEmpty {
            let pane = view.newChild("pane")
            if col { pane.setAttr("xSplit", String(options.columns)) }
            if row { pane.setAttr("ySplit", String(options.rows)) }
            pane.setAttr("topLeftCell", boundary.label)
            pane.setAttr("state", "frozen")
            pane.setAttr("activePane", active)
            nodes.append(pane)
            for (name, address) in [("topRight", CellAddress(row: 1, column: boundary.column).label),
                                    ("bottomLeft", CellAddress(row: boundary.row, column: 1).label),
                                    ("bottomRight", boundary.label)]
                where (row && col) || name == active {
                let selection = view.newChild("selection")
                selection.setAttr("pane", name)
                selection.setAttr("activeCell", address)
                selection.setAttr("sqref", address)
                nodes.append(selection)
            }
        }
        for node in nodes.reversed() { view.insert(node, before: view.elements.first) }
        frozen = options
        return true
    }

    // Index ranges rather than expanding large merged rectangles into cells.
    // The running maximum keeps merges that start above the viewport searchable.
    func mergedRanges(in rows: ClosedRange<Int>) -> [GridSelection] {
        guard !merges.isEmpty else { return [] }
        if mergeIndex == nil {
            var end = 0
            mergeIndex = merges.map { GridSelection($0.0, $0.1) }
                .sorted { $0.rows.lowerBound < $1.rows.lowerBound }.map { area in
                    end = max(end, area.rows.upperBound)
                    return (area, end)
                }
        }
        guard let index = mergeIndex else { return [] }
        var low = 0, high = index.count
        while low < high {
            let mid = (low + high) / 2
            if index[mid].lastRow < rows.lowerBound { low = mid + 1 } else { high = mid }
        }
        var result: [GridSelection] = []
        for item in index[low...] {
            if item.range.rows.lowerBound > rows.upperBound { break }
            if item.range.rows.upperBound >= rows.lowerBound { result.append(item.range) }
        }
        return result
    }

    func mergedRange(at address: CellAddress) -> GridSelection? {
        mergedRanges(in: address.row...address.row).first { $0.contains(address) }
    }

    func intersectsMerge(_ area: GridSelection) -> Bool {
        mergedRanges(in: area.rows).contains { area.intersects($0) }
    }

    fileprivate func merge(_ area: GridSelection) throws {
        guard canResize else { throw OfficeError("工作表受保护或工作簿已签名。") }
        guard area.multiple else { throw OfficeError("请先拖选两个或更多单元格。") }
        try GridBlock.checkSize(area.rows.count * area.columns.count)
        guard !intersectsMerge(area) else { throw OfficeError("选区与已有合并区域重叠，请先取消合并。") }
        guard !area.rows.contains(where: isHidden), !area.columns.contains(where: isColumnHidden) else {
            throw OfficeError("合并区域不能跨过隐藏行列。")
        }
        if let filter = savedFilterRange, area.rows.contains(filter.first.row), area.columns.overlaps(filter.columns) {
            throw OfficeError("合并区域不能覆盖筛选表头。")
        }
        guard !formulaRanges.contains(where: { area.intersects(GridSelection($0.0, $0.1)) }) else {
            throw OfficeError("合并区域不能覆盖数组公式。")
        }
        for row in area.rows {
            for col in area.columns {
                let address = CellAddress(row: row, column: col)
                guard let cell = cells[address] else { continue }
                if let f = cell.child("f"), (f.attr("t") ?? "normal") != "normal" {
                    throw OfficeError("\(address.label) 是特殊公式，无法合并。")
                }
                if cell.attr("cm") != nil || cell.attr("vm") != nil { throw OfficeError("\(address.label) 含专用数据，无法合并。") }
                if address != area.first && (cell.child("f") != nil || cell.child("is") != nil || cell.child("v") != nil) {
                    throw OfficeError("\(address.label) 已有内容。请先将要保留的内容移到 \(area.first.label)，再合并。")
                }
            }
        }
        let group = root.child("mergeCells") ?? root.newChild("mergeCells")
        if group.parent == nil {
            let earlier = ["sheetPr", "dimension", "sheetViews", "sheetFormatPr", "cols", "sheetData", "sheetCalcPr",
                           "sheetProtection", "protectedRanges", "scenarios", "autoFilter", "sortState", "dataConsolidate", "customSheetViews"]
            root.insert(group, before: root.elements.first { !earlier.contains($0.tag) })
        }
        let node = group.newChild("mergeCell")
        node.setAttr("ref", area.label)
        group.addChild(node)
        group.setAttr("count", String(group.namedChildren("mergeCell").count))
        merges.append((area.first, area.last))
        extendDimension(to: area.first)
        extendDimension(to: area.last)
    }

    fileprivate func unmerge(_ area: GridSelection) throws -> Int {
        guard canResize else { throw OfficeError("工作表受保护或工作簿已签名。") }
        guard let group = root.child("mergeCells") else { return 0 }
        let matches = group.namedChildren("mergeCell").filter { node in
            guard let ref = node.attr("ref").flatMap(Self.range) else { return false }
            return area.intersects(GridSelection(ref.0, ref.1))
        }
        guard !matches.isEmpty else { return 0 }
        for node in matches { node.detach() }
        let remaining = group.namedChildren("mergeCell")
        if remaining.isEmpty { group.detach() }
        else { group.setAttr("count", String(remaining.count)) }
        merges = remaining.compactMap { $0.attr("ref").flatMap(Self.range) }
        return matches.count
    }
}

struct FormulaIssue: Codable, Identifiable {
    let sheet: String
    let row: Int
    let column: Int
    let reason: String
    let keep: Bool
    var address: CellAddress { CellAddress(row: row, column: column) }
    var id: String { sheet + "!" + address.label }
    var detail: String { keep ? "结果未更新 · " + reason : "计算错误 · " + reason }
}

extension Workbook {
    // Never replace unfamiliar metadata (rich data, linked data types etc.).
    // Reuse an existing dynamic-array record, or create the standard XLDAPR part.
    private static func arrayIndex(_ doc: XMLDocument) -> String? {
        guard let root = doc.rootElement(),
              let type = root.child("metadataTypes")?.namedChildren("metadataType").firstIndex(where: { $0.attr("name") == "XLDAPR" }),
              let record = root.child("cellMetadata")?.namedChildren("bk").firstIndex(where: {
                  $0.elements.count == 1 && $0.child("rc")?.attr("t") == String(type + 1)
              }) else { return nil }
        return String(record+1)
    }

    private func installDynamicMetadata() throws {
        if dynamicIndex != nil { return }
        guard !hasOtherMetadata else { throw OfficeError("此工作簿已有不兼容的单元格元数据。") }
        let path = "xl/metadata.xml"
        let relPath = OfficePackage.relationshipPath(mainPath)
        let rels = try styleUpdates[relPath] ?? package.xml(relPath)
        let types = try styleUpdates["[Content_Types].xml"] ?? package.xml("[Content_Types].xml")
        guard let links = rels.rootElement(), let entries = types.rootElement(),
              let rel = links.elements.compactMap({ $0.attr("Type") }).first(where: { $0.hasSuffix("/worksheet") }) else {
            throw OfficeError("无法添加动态数组元数据。")
        }
        let metadata = try XMLDocument(xmlString: """
        <metadata xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:xda="http://schemas.microsoft.com/office/spreadsheetml/2017/dynamicarray">
        <metadataTypes count="1"><metadataType name="XLDAPR" minSupportedVersion="120000" copy="1" pasteAll="1" pasteValues="1" merge="1" splitFirst="1" rowColShift="1" clearFormats="1" clearComments="1" assign="1" coerce="1" cellMeta="1"/></metadataTypes>
        <futureMetadata name="XLDAPR" count="1"><bk><extLst><ext uri="{bdbb8cdc-fa1e-496e-a857-3c3f30c029c3}"><xda:dynamicArrayProperties fDynamic="1" fCollapsed="0"/></ext></extLst></bk></futureMetadata>
        <cellMetadata count="1"><bk><rc t="1" v="0"/></bk></cellMetadata></metadata>
        """)
        let link = links.newChild("Relationship")
        link.setAttr("Id", "rId"+UUID().uuidString)
        link.setAttr("Type", String(rel.dropLast("worksheet".count)) + "sheetMetadata")
        link.setAttr("Target", "metadata.xml")
        links.addChild(link)
        let entry = entries.newChild("Override")
        entry.setAttr("PartName", "/" + path)
        entry.setAttr("ContentType", "application/vnd.openxmlformats-officedocument.spreadsheetml.sheetMetadata+xml")
        entries.addChild(entry)
        styleUpdates[relPath] = rels
        styleUpdates["[Content_Types].xml"] = types
        styleUpdates[path] = metadata
        dynamicIndex = "1"
        for grid in loaded.values { grid.dynamicIndex = dynamicIndex }
    }

    func calculationContext(_ sheet: Sheet, grid: Worksheet, formulas: [CellAddress]) throws -> [String: Any] {
        var tables: [[String: Any]] = []
        var filtered = grid.filteredRows
        if let parts = grid.root.child("tableParts") {
            let rels = try package.relationships(for: sheet.path, optional: true)
            for part in parts.namedChildren("tablePart") {
                guard let id = part.relationshipID, let path = rels[id]?.path,
                      let table = try? package.xml(path).rootElement(),
                      let bounds = table.attr("ref").flatMap(Worksheet.range),
                      let columns = table.child("tableColumns")?.namedChildren("tableColumn").compactMap({ $0.attr("name") }),
                      columns.count == bounds.1.column - bounds.0.column + 1 else { continue }
                let header = table.attr("headerRowCount").flatMap(Int.init) ?? 1
                let total = table.attr("totalsRowCount").flatMap(Int.init) ?? 0
                let names = [table.attr("displayName"),table.attr("name")].compactMap { $0 }
                tables.append(["names":names,"columns":columns,"r":bounds.0.row,"c":bounds.0.column,
                               "bottom":bounds.1.row,"right":bounds.1.column,"header":header,"total":total])
                if table.child("autoFilter")?.child("filterColumn") != nil {
                    filtered.formUnion(grid.hiddenRows.filter { $0 > bounds.0.row && $0 <= bounds.1.row })
                }
            }
        }
        let cells = formulas.compactMap { address -> [Any]? in
            guard let cell = grid.cells[address], let f = cell.child("f") else { return nil }
            var kind = f.attr("t") ?? "normal"
            if kind == "array" { kind = grid.isDynamic(cell) ? "dynamic" : "fixed" }
            let last = f.attr("ref").flatMap(Worksheet.range)?.1 ?? address
            return [address.row,address.column,f.stringValue ?? "",kind,[last.row,last.column],cell.child("v") == nil]
        }
        let merges = grid.merges.map { ["r":$0.0.row,"c":$0.0.column,"bottom":$0.1.row,"right":$0.1.column] }
        let errors = grid.cells.compactMap { address, cell -> [Int]? in
            cell.attr("t") == "e" && cell.child("f") == nil ? [address.row,address.column] : nil
        }
        return ["errorCells":errors,"name":sheet.name,"tables":tables,"cells":cells,"last":grid.lastRow,"merges":merges,
                "filtered":Array(filtered),"hidden":Array(grid.hiddenRows),"canSpill":!hasOtherMetadata || dynamicIndex != nil]
    }
}

extension Worksheet {
    fileprivate var filteredRows: Set<Int> {
        if hasAdvancedFilter, let range = filterRange {
            return Set(hiddenRows.filter { range.rows.contains($0) && $0 != range.first.row })
        }
        return Set(hiddenRows.filter(excluded))
    }

    fileprivate func isDynamic(_ cell: XMLElement?) -> Bool {
        guard let dynamicIndex, cell?.attr("cm") == dynamicIndex, let f = cell?.child("f"),
              f.attr("t") == "array", let ref = f.attr("ref").flatMap(Self.range) else { return false }
        return cell?.attr("r") == ref.0.label
    }

    private func removeSpill(_ cell: XMLElement) {
        guard isDynamic(cell), let area = cell.child("f")?.attr("ref").flatMap(Self.range) else { return }
        for (address, member) in cells where address != area.0 && contains(address,in:area) &&
            member.child("f") == nil && member.attr("cm") == nil && member.attr("vm") == nil {
            member.child("v")?.detach()
            member.child("is")?.detach()
            member.removeAttribute(forName:"t")
        }
        cell.removeAttribute(forName:"cm")
        formulaRanges.removeAll { $0.0 == area.0 }
    }
}
