import AppKit

struct SheetCellStyle {
    struct Typeface {
        var family: String?
        var size: CGFloat = 11
        var bold = false
        var italic = false
        var underlined = false
        var struck = false
        var color: NSColor?

        func font(at scale: CGFloat) -> NSFont {
            let points = max(5, min(700, size * scale))
            let base = family.flatMap {
                NSFont(name: $0, size: points) ?? NSFontManager.shared.font(withFamily: $0, traits: [], weight: 5, size: points)
            } ?? .systemFont(ofSize: points)
            var traits: NSFontTraitMask = []
            if bold { traits.insert(.boldFontMask) }
            if italic { traits.insert(.italicFontMask) }
            return traits.isEmpty ? base : NSFontManager.shared.convert(base, toHaveTrait: traits)
        }
    }

    struct Edge {
        let color: NSColor
        let style: String
    }

    var typeface = Typeface()
    var fill: NSColor?
    var edges: [String: Edge] = [:]
    var horizontal: NSTextAlignment?
    var vertical = "bottom"
    var wrap = false
    var indent = 0
    var number = 0
}

final class SheetStyles {
    private let styles: [SheetCellStyle]
    private let customFormats: [Int: String]
    let date1904: Bool
    private var numberFormatters: [String: NumberFormatter] = [:]
    private var dateFormatters: [String: DateFormatter] = [:]

    init(document: XMLDocument? = nil, theme: XMLDocument? = nil, date1904: Bool = false) {
        self.date1904 = date1904
        let root = document?.rootElement()
        let colors = Colors(root: root, theme: theme)
        var formats: [Int: String] = [:]
        for entry in root?.child("numFmts")?.namedChildren("numFmt") ?? [] {
            if let id = entry.attr("numFmtId").flatMap(Int.init), let code = entry.attr("formatCode") {
                formats[id] = code
            }
        }
        customFormats = formats

        let fonts = root?.child("fonts")?.namedChildren("font").map { node -> SheetCellStyle.Typeface in
            var font = SheetCellStyle.Typeface()
            font.family = node.child("name")?.attr("val")
            if let size = node.child("sz")?.attr("val").flatMap(Double.init), size.isFinite, (1...500).contains(size) {
                font.size = size
            }
            font.bold = Self.on(node.child("b"))
            font.italic = Self.on(node.child("i"))
            font.underlined = Self.on(node.child("u")) && node.child("u")?.attr("val") != "none"
            font.struck = Self.on(node.child("strike"))
            font.color = colors.read(node.child("color"))
            return font
        } ?? []
        let fills: [NSColor?] = root?.child("fills")?.namedChildren("fill").map { node in
            guard let pattern = node.child("patternFill"), pattern.attr("patternType") == "solid" else { return nil }
            return colors.read(pattern.child("fgColor"))
        } ?? []
        let borders: [[String: SheetCellStyle.Edge]] = root?.child("borders")?.namedChildren("border").map { node in
            var edges: [String: SheetCellStyle.Edge] = [:]
            for side in ["left", "right", "top", "bottom", "start", "end"] {
                guard let border = node.child(side), let style = border.attr("style"), style != "none" else { continue }
                edges[side == "start" ? "left" : side == "end" ? "right" : side] =
                    SheetCellStyle.Edge(color: colors.read(border.child("color")) ?? .black, style: style)
            }
            return edges
        } ?? []
        let masters = root?.child("cellStyleXfs")?.namedChildren("xf") ?? []
        styles = (root?.child("cellXfs")?.namedChildren("xf") ?? []).map { entry in
            let base = entry.attr("xfId").flatMap(Int.init).flatMap { masters.indices.contains($0) ? masters[$0] : nil }
            func pick(_ key: String, apply: String) -> Int {
                if entry.attr(apply) == "0", let inherited = base?.attr(key).flatMap(Int.init) { return inherited }
                return entry.attr(key).flatMap(Int.init) ?? base?.attr(key).flatMap(Int.init) ?? 0
            }
            var style = SheetCellStyle()
            let font = pick("fontId", apply: "applyFont")
            let fill = pick("fillId", apply: "applyFill")
            let border = pick("borderId", apply: "applyBorder")
            if fonts.indices.contains(font) { style.typeface = fonts[font] }
            if fills.indices.contains(fill) { style.fill = fills[fill] }
            if borders.indices.contains(border) { style.edges = borders[border] }
            style.number = pick("numFmtId", apply: "applyNumberFormat")
            let alignment = entry.attr("applyAlignment") == "0" ? base?.child("alignment")
                : entry.child("alignment") ?? base?.child("alignment")
            switch alignment?.attr("horizontal") {
            case "left": style.horizontal = .left
            case "center", "centerContinuous": style.horizontal = .center
            case "right": style.horizontal = .right
            case "justify", "distributed": style.horizontal = .justified
            default: break
            }
            style.vertical = alignment?.attr("vertical") ?? "bottom"
            style.wrap = ["1", "true"].contains(alignment?.attr("wrapText") ?? "")
            style.indent = max(0, min(20, alignment?.attr("indent").flatMap(Int.init) ?? 0))
            return style
        }
    }

    private static func on(_ element: XMLElement?) -> Bool {
        guard let element else { return false }
        return !["0", "false", "off"].contains(element.attr("val") ?? "")
    }

    func style(_ index: Int) -> SheetCellStyle {
        if styles.indices.contains(index) { return styles[index] }
        return styles.first ?? SheetCellStyle()
    }

    func numberFormat(_ index: Int) -> SheetFormat.Number? {
        if let code = customFormats[index] {
            return SheetFormat.Number.allCases.first { $0.builtIn == nil && $0.code == code }
        }
        return SheetFormat.Number.allCases.first { $0.builtIn == index }
    }

    func isCalendarDate(_ index: Int) -> Bool {
        if let code = customFormats[index], let pattern = Self.datePattern(code) {
            return pattern.contains("y") || pattern.contains("d")
        }
        return (14...17).contains(index) || index == 22 || (27...31).contains(index) || (34...36).contains(index)
    }

    func format(_ raw: String, number index: Int) -> String {
        guard index != 0, let value = Double(raw), value.isFinite else { return raw }
        if let date = Self.dates[index] { return formatDate(value, pattern: date) ?? raw }
        if index == 46 {
            guard value >= 0, value < 10_000_000 else { return raw }
            let total = Int((value * 86_400).rounded())
            return String(format: "%d:%02d:%02d", total / 3600, total / 60 % 60, total % 60)
        }
        guard let code = Self.numbers[index] ?? customFormats[index], code.count <= 200 else { return raw }
        if customFormats[index] != nil, let pattern = Self.datePattern(code) {
            return formatDate(value, pattern: pattern) ?? raw
        }
        let normalizedNumberCode = code.replacingOccurrences(of: "\"", with: "'")
        let key = normalizedNumberCode.replacingOccurrences(of: #"(\[(?:Black|Blue|Cyan|Green|Magenta|Red|White|Yellow)\])"#,
                                             with: "", options: [.regularExpression, .caseInsensitive])
        guard !key.contains("["), !key.contains("_"), !key.contains("*"), !key.contains("?"), !key.contains("@"),
              key.contains("0") || key.contains("#") else { return raw }
        let formatter: NumberFormatter
        if let cached = numberFormatters[key] {
            formatter = cached
        } else {
            formatter = NumberFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.formatterBehavior = .behavior10_4
            formatter.format = key
            numberFormatters[key] = formatter
        }
        return formatter.string(from: NSNumber(value: value)) ?? raw
    }

    private func formatDate(_ value: Double, pattern: String) -> String? {
        guard (0..<3_000_000).contains(value) else { return nil }
        let formatter: DateFormatter
        if let existing = dateFormatters[pattern] {
            formatter = existing
        } else {
            formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.calendar = Calendar(identifier: .gregorian)
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = pattern
            dateFormatters[pattern] = formatter
        }
        let days = date1904 ? value + 1462 : value + (value < 60 ? 1 : 0)
        return formatter.string(from: Date(timeIntervalSince1970: (days - 25_569) * 86_400))
    }

    private static func datePattern(_ code: String) -> String? {
        guard code.count <= 200 else { return nil }
        let normalized = code.lowercased().replacingOccurrences(of: "\\", with: "")
            .replacingOccurrences(of: #"^\[\$-[^\]]+\]"#, with: "", options: .regularExpression)
        let recognized: [String: String] = [
            "yyyy-m-d": "yyyy-M-d", "yyyy.mm.dd": "yyyy.MM.dd", "yyyy.m.d": "yyyy.M.d",
            "yyyy年m月d日": "yyyy年M月d日", "yyyy年mm月dd日": "yyyy年MM月dd日",
            "yyyy-mm": "yyyy-MM", "yyyy/m": "yyyy/M", "m/d/yy": "M/d/yy", "d-mmm-yy": "d-MMM-yy",
            "yyyy-mm-dd": "yyyy-MM-dd", "yyyy/m/d": "yyyy/M/d", "yyyy/mm/dd": "yyyy/MM/dd",
            "yy-mm-dd": "yy-MM-dd", "m/d/yyyy": "M/d/yyyy", "mm/dd/yyyy": "MM/dd/yyyy",
            "dd/mm/yyyy": "dd/MM/yyyy", "yyyy-mm-dd hh:mm": "yyyy-MM-dd HH:mm",
            "yyyy-mm-dd hh:mm:ss": "yyyy-MM-dd HH:mm:ss", "hh:mm:ss": "HH:mm:ss",
            "yyyy\"年\"m\"月\"d\"日\"": "yyyy'年'M'月'd'日'"
        ]
        return recognized[normalized]
    }

    private static let numbers = [
        1: "0", 2: "0.00", 3: "#,##0", 4: "#,##0.00", 5: "$#,##0;($#,##0)", 6: "$#,##0;($#,##0)",
        7: "$#,##0.00;($#,##0.00)", 8: "$#,##0.00;($#,##0.00)", 9: "0%", 10: "0.00%", 11: "0.00E00",
        37: "#,##0;(#,##0)", 38: "#,##0;(#,##0)", 39: "#,##0.00;(#,##0.00)", 40: "#,##0.00;(#,##0.00)",
        41: "#,##0", 42: "$#,##0", 43: "#,##0.00", 44: "$#,##0.00", 48: "##0.0E0"
    ]

    private static let dates = [
        14: "MM-dd-yy", 15: "d-MMM-yy", 16: "d-MMM", 17: "MMM-yy", 18: "h:mm a", 19: "h:mm:ss a",
        27: "yyyy/MM/dd", 28: "yyyy年M月d日", 29: "yyyy年M月d日", 30: "M/d/yy", 31: "yyyy年M月d日",
        34: "yyyy年M月", 35: "M月d日", 36: "yyyy/MM/dd",
        20: "H:mm", 21: "H:mm:ss", 22: "M/d/yy H:mm", 45: "mm:ss", 47: "mmss.S"
    ]

    private struct Colors {
        let theme: [String?]
        let palette: [String]
        static let indexed = [
            "000000","FFFFFF","FF0000","00FF00","0000FF","FFFF00","FF00FF","00FFFF",
            "000000","FFFFFF","FF0000","00FF00","0000FF","FFFF00","FF00FF","00FFFF",
            "800000","008000","000080","808000","800080","008080","C0C0C0","808080",
            "9999FF","993366","FFFFCC","CCFFFF","660066","FF8080","0066CC","CCCCFF",
            "000080","FF00FF","FFFF00","00FFFF","800080","800000","008080","0000FF",
            "00CCFF","CCFFFF","CCFFCC","FFFF99","99CCFF","FF99CC","CC99FF","FFCC99",
            "3366FF","33CCCC","99CC00","FFCC00","FF9900","FF6600","666699","969696",
            "003366","339966","003300","333300","993300","993366","333399","333333"
        ]

        init(root: XMLElement?, theme: XMLDocument?) {
            let scheme = theme?.rootElement()?.child("themeElements")?.child("clrScheme")
            let fallback = ["FFFFFF","000000","EEECE1","1F497D","4F81BD","C0504D","9BBB59","8064A2","4BACC6","F79646","0000FF","800080"]
            let flags = ["lt1","dk1","lt2","dk2","accent1","accent2","accent3","accent4","accent5","accent6","hlink","folHlink"]
            self.theme = flags.enumerated().map { index, flag in
                let color = scheme?.child(flag)?.elements.first
                return color?.attr("lastClr") ?? color?.attr("val") ?? fallback[index]
            }
            let custom = root?.child("colors")?.child("indexedColors")?.namedChildren("rgbColor") ?? []
            palette = custom.isEmpty ? Self.indexed : custom.map { $0.attr("rgb") ?? "" }
        }

        func read(_ element: XMLElement?) -> NSColor? {
            guard let element else { return nil }
            var hex = element.attr("rgb")
            if let id = element.attr("theme").flatMap(Int.init), theme.indices.contains(id) { hex = theme[id] }
            if let id = element.attr("indexed").flatMap(Int.init), palette.indices.contains(id) { hex = palette[id] }
            guard let hex, (6...8).contains(hex.count), let value = UInt32(hex, radix: 16) else { return nil }
            let red = CGFloat((value >> 16) & 255) / 255
            let green = CGFloat((value >> 8) & 255) / 255
            let blue = CGFloat(value & 255) / 255
            let requestedTint = element.attr("tint").flatMap(Double.init) ?? 0
            let tint = requestedTint.isFinite ? max(-1, min(1, requestedTint)) : 0
            func shade(_ component: CGFloat) -> CGFloat {
                tint >= 0 ? component + (1 - component) * tint : component * (1 + tint)
            }
            return NSColor(srgbRed: shade(red), green: shade(green), blue: shade(blue), alpha: 1)
        }
    }
}
