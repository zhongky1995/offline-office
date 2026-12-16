import Foundation

enum SheetFormat {
    enum Border: String, CaseIterable {
        case all = "所有框线", outside = "外框线", thick = "粗外框线", bottom = "下框线", none = "无框线"
    }

    enum Number: String, CaseIterable {
        case general = "常规", integer = "整数", decimal = "两位小数", grouped = "千分位"
        case percent = "百分比", precise = "百分比（两位）", currency = "人民币", date = "日期", time = "时间", scientific = "科学计数"

        var builtIn: Int? {
            switch self {
            case .general: return 0
            case .integer: return 1
            case .decimal: return 2
            case .grouped: return 4
            case .percent: return 9
            case .precise: return 10
            case .scientific: return 11
            case .time: return 21
            case .currency, .date: return nil
            }
        }
        var code: String { self == .date ? "yyyy-mm-dd" : "\"¥\"#,##0.00" }
    }

    case family(String), size(Int), bold(Bool), italic(Bool), underline(Bool)
    case textColor(String?), fill(String?), horizontal(String), vertical(String), wrap(Bool)
    case border(Border), number(Number), paint(Workbook.FormatPattern)
}

// Work on a separate stylesheet. Never mutate an xf or component that may be
// shared by another cell, including cells on other sheets.
final class SheetStyleEditor {
    let document: XMLDocument
    private let root: XMLElement
    private let masters: [XMLElement]
    private var records: [String: [XMLElement]] = [:]
    private var ids: [String: [String: Int]] = [:]
    private var cache: [Int: Int] = [:]
    private var paintCache: [Int: [Int: Int]] = [:]
    private(set) var addedRecords = false
    private var numberCache: [Int: [Int: Int]] = [:]
    private let change: SheetFormat
    private let sides = ["left", "right", "top", "bottom"]

    init(_ original: XMLDocument, change: SheetFormat) throws {
        self.change = change
        document = try XMLDocument(data: original.xmlData, options: OfficePackage.xmlOptions)
        guard let sheet = document.rootElement(), sheet.tag == "styleSheet" else { throw OfficeError("工作簿样式表无效。") }
        root = sheet
        masters = sheet.child("cellStyleXfs")?.namedChildren("xf") ?? []
        for (key, item) in [("fonts", "font"), ("fills", "fill"), ("borders", "border"), ("cellXfs", "xf")] {
            records[key] = sheet.child(key)?.namedChildren(item) ?? []
        }
    }

    static func standard(namespace: String) throws -> XMLDocument {
        let doc = try XMLDocument(xmlString: """
        <styleSheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
          <fonts count="1"><font><sz val="11"/><name val="Calibri"/></font></fonts>
          <fills count="2"><fill><patternFill patternType="none"/></fill><fill><patternFill patternType="gray125"/></fill></fills>
          <borders count="1"><border><left/><right/><top/><bottom/><diagonal/></border></borders>
          <cellStyleXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0"/></cellStyleXfs>
          <cellXfs count="1"><xf numFmtId="0" fontId="0" fillId="0" borderId="0" xfId="0"/></cellXfs>
          <cellStyles count="1"><cellStyle name="Normal" xfId="0" builtinId="0"/></cellStyles>
        </styleSheet>
        """, options: [.nodeLoadExternalEntitiesNever])
        if !namespace.isEmpty { doc.rootElement()?.namespace(forPrefix: "")?.stringValue = namespace }
        return doc
    }

    private func record(_ group: String, _ index: Int) throws -> XMLElement {
        guard let values = records[group], values.indices.contains(index) else {
            throw OfficeError("原文件的样式索引无效，已取消本次格式调整。")
        }
        return values[index]
    }

    private func intern(_ group: String, _ node: XMLElement) throws -> Int {
        if ids[group] == nil {
            var lookup: [String: Int] = [:]
            for (i, item) in (records[group] ?? []).enumerated() { lookup[item.xmlString(options: [.nodeCompactEmptyElement])] = i }
            ids[group] = lookup
        }
        let key = node.xmlString(options: [.nodeCompactEmptyElement])
        if let id = ids[group]?[key] { return id }
        let next = records[group]?.count ?? 0
        guard let parent = root.child(group), next < 65_000 else { throw OfficeError("样式表缺少必要的定义或样式过多。") }
        parent.insert(node, before: parent.child("extLst"))
        parent.setAttr("count", String(next + 1))
        addedRecords = true
        records[group, default: []].append(node)
        ids[group, default: [:]][key] = next
        return next
    }

    private func numberID(_ number: SheetFormat.Number) throws -> Int {
        if let index = number.builtIn { return index }
        let formats = root.child("numFmts") ?? root.newChild("numFmts")
        if formats.parent == nil { root.insert(formats, before: root.elements.first) }
        let existing = formats.namedChildren("numFmt")
        if let item = existing.first(where: { $0.attr("formatCode") == number.code }),
           let index = item.attr("numFmtId").flatMap(Int.init) { return index }
        let taken = Set(existing.compactMap { $0.attr("numFmtId").flatMap(Int.init) })
        guard let index = (164...65535).first(where: { !taken.contains($0) }) else { throw OfficeError("数字格式数量超出限制。") }
        let entry = formats.newChild("numFmt")
        entry.setAttr("numFmtId", String(index))
        entry.setAttr("formatCode", number.code)
        formats.addChild(entry)
        formats.setAttr("count", String(existing.count + 1))
        return index
    }

    func withNumberFormat(_ format: Int, for old: Int) throws -> Int {
        if let id = numberCache[format]?[old] { return id }
        let xf = try record("cellXfs", old).copy() as! XMLElement
        xf.setAttr("numFmtId", String(format))
        xf.setAttr("applyNumberFormat", "1")
        let id = try intern("cellXfs", xf)
        numberCache[format, default: [:]][old] = id
        return id
    }

    private func paintedIndex(from source: Int, onto old: Int) throws -> Int {
        if source == old { return old }
        if let result = paintCache[source]?[old] { return result }
        let style = try record("cellXfs", source)
        let target = try record("cellXfs", old)
        // Keep destination protection, quote prefix, pivot flags and extensions.
        // Most pairs can share the existing xf without rewriting styles.xml.
        let sameBase = style.attr("xfId") == target.attr("xfId")
        let flags = ["applyProtection", "quotePrefix", "pivotButton"]
        if sameBase && flags.allSatisfy({ style.attr($0) == target.attr($0) }),
           style.child("protection")?.xmlString == target.child("protection")?.xmlString,
           style.child("extLst") == nil, target.child("extLst") == nil {
            paintCache[source, default: [:]][old] = source
            return source
        }
        let xf = target.copy() as! XMLElement
        let base = style.attr("xfId").flatMap(Int.init).flatMap { masters.indices.contains($0) ? masters[$0] : nil }
        for (name, flag) in [("fontId", "applyFont"), ("fillId", "applyFill"),
                             ("borderId", "applyBorder"), ("numFmtId", "applyNumberFormat")] {
            let value = style.attr(flag) == "0" ? nil : style.attr(name)
            xf.setAttr(name, value ?? base?.attr(name) ?? "0")
            xf.setAttr(flag, "1")
        }
        xf.child("alignment")?.detach()
        let alignment = style.attr("applyAlignment") == "0" ? nil : style.child("alignment")
        let resolved = alignment ?? base?.child("alignment")
        xf.insert((resolved?.copy() as? XMLElement) ?? xf.newChild("alignment"), before: xf.elements.first)
        xf.setAttr("applyAlignment", "1")
        let result = try intern("cellXfs", xf)
        paintCache[source, default: [:]][old] = result
        return result
    }

    func index(for old: Int, address: CellAddress, in selection: GridSelection, row: Int, column: Int) throws -> Int {
        if case .paint(let pattern) = change {
            return try paintedIndex(from: pattern.style(row: row, column: column), onto: old)
        }
        var mask = 0
        if case .border(let mode) = change {
            switch mode {
            case .all, .none: mask = 15
            case .bottom: mask = 8
            case .outside, .thick:
                if selection.columns.lowerBound == address.column { mask |= 1 }
                if selection.columns.upperBound == address.column { mask |= 2 }
                if selection.rows.lowerBound == address.row { mask |= 4 }
                if selection.rows.upperBound == address.row { mask |= 8 }
                if mask == 0 { return old }
            }
        }
        let original = try record("cellXfs", old)
        let key = old * 16 + mask
        if let cached = cache[key] { return cached }
        let xf = original.copy() as! XMLElement
        let base = xf.attr("xfId").flatMap(Int.init).flatMap { masters.indices.contains($0) ? masters[$0] : nil }
        func inherited(_ name: String, _ flag: String) -> Int {
            let fallback = base?.attr(name).flatMap(Int.init) ?? 0
            if xf.attr(flag) == "0" { return fallback }
            return xf.attr(name).flatMap(Int.init) ?? fallback
        }
        func apply(_ name: String, _ flag: String, _ index: Int) {
            xf.setAttr(name, String(index))
            xf.setAttr(flag, "1")
        }
        switch change {
        case .number(let format):
            apply("numFmtId", "applyNumberFormat", try numberID(format))
        case .horizontal, .vertical, .wrap:
            let alignment: XMLElement
            if let current = xf.child("alignment"), xf.attr("applyAlignment") != "0" {
                alignment = current
            } else {
                xf.child("alignment")?.detach()
                alignment = (base?.child("alignment")?.copy() as? XMLElement) ?? xf.newChild("alignment")
                xf.insert(alignment, before: xf.elements.first)
            }
            switch change {
            case .horizontal(let value): alignment.setAttr("horizontal", value)
            case .vertical(let value): alignment.setAttr("vertical", value)
            case .wrap(let on): alignment.setAttr("wrapText", on ? "1" : "0")
            default: break
            }
            xf.setAttr("applyAlignment", "1")
        case .fill(let rgb):
            var id = 0
            if let rgb {
                let fill = root.newChild("fill")
                let pattern = fill.newChild("patternFill")
                pattern.setAttr("patternType", "solid")
                let color = pattern.newChild("fgColor")
                color.setAttr("rgb", "FF" + rgb)
                pattern.addChild(color)
                fill.addChild(pattern)
                id = try intern("fills", fill)
            }
            apply("fillId", "applyFill", id)
        case .border(let mode):
            let border = try record("borders", inherited("borderId", "applyBorder")).copy() as! XMLElement
            let order = sides + ["diagonal", "vertical", "horizontal", "extLst"]
            for (i, side) in sides.enumerated() where mask & (1 << i) != 0 {
                if i < 2 { border.child(i == 0 ? "start" : "end")?.detach() }
                let edge = border.newChild(side)
                if mode != .none {
                    edge.setAttr("style", mode == .thick ? "thick" : "thin")
                    let color = edge.newChild("color")
                    color.setAttr("rgb", "FF222222")
                    edge.addChild(color)
                }
                border.child(side)?.detach()
                border.insert(edge, before: border.elements.first { (order.firstIndex(of: $0.tag) ?? -1) > i })
            }
            if mode == .none {
                for name in ["diagonal", "vertical", "horizontal"] { border.child(name)?.detach() }
                for flag in ["diagonalUp", "diagonalDown"] { border.removeAttribute(forName: flag) }
            }
            apply("borderId", "applyBorder", try intern("borders", border))
        default:
            let font = try record("fonts", inherited("fontId", "applyFont")).copy() as! XMLElement
            func set(_ name: String, _ value: String?, attribute: String = "val") {
                font.child(name)?.detach()
                if let value {
                    let node = font.newChild(name)
                    node.setAttr(attribute, value)
                    font.insert(node, before: font.child("extLst"))
                }
            }
            switch change {
            case .family(let name):
                for part in ["scheme", "charset", "family"] { font.child(part)?.detach() }
                set("name", name)
            case .size(let points): set("sz", String(points))
            case .bold(let on): set("b", on ? "1" : nil)
            case .italic(let on): set("i", on ? "1" : nil)
            case .underline(let on): set("u", on ? "single" : nil)
            case .textColor(let rgb): set("color", rgb.map { "FF" + $0 }, attribute: "rgb")
            default: break
            }
            apply("fontId", "applyFont", try intern("fonts", font))
        }
        let result = try intern("cellXfs", xf)
        cache[key] = result
        return result
    }
}
