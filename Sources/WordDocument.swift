import Foundation

final class WordDocument {
    private struct TextGroup {
        let nodes: [XMLElement]

        var text: String { nodes.map { $0.stringValue ?? "" }.joined() }

        func replace(_ query: String, with replacement: String, all: Bool) -> Int {
            let strings = nodes.map { ($0.stringValue ?? "") as NSString }
            let source = strings.map { $0 as String }.joined() as NSString
            var ends: [Int] = []
            for string in strings { ends.append((ends.last ?? 0) + string.length) }
            var hits: [NSRange] = []
            var offset = 0
            while offset < source.length {
                let hit = source.range(of: query, options: .literal,
                                       range: NSRange(location: offset, length: source.length - offset))
                guard hit.location != NSNotFound else { break }
                hits.append(hit)
                if !all { break }
                offset = NSMaxRange(hit)
            }

            for hit in hits.reversed() {
                guard let first = ends.firstIndex(where: { $0 > hit.location }),
                      let last = ends.firstIndex(where: { $0 >= NSMaxRange(hit) }) else { continue }
                let startOfFirst = first == 0 ? 0 : ends[first - 1]
                let startOfLast = last == 0 ? 0 : ends[last - 1]
                let start = hit.location - startOfFirst
                let end = NSMaxRange(hit) - startOfLast
                let front = ((nodes[first].stringValue ?? "") as NSString).substring(to: start)
                let back = ((nodes[last].stringValue ?? "") as NSString).substring(from: end)
                if first == last {
                    nodes[first].setText(front + replacement + back)
                } else {
                    nodes[first].setText(front + replacement)
                    for index in (first + 1)..<last { nodes[index].setText("") }
                    nodes[last].setText(back)
                }
            }
            return hits.count
        }
    }

    struct Match {
        fileprivate let nodes: [XMLElement]
        fileprivate let range: NSRange
        let context: String

        fileprivate var parts: [(run: XMLElement, range: NSRange)] {
            var positions: [(run: XMLElement, range: NSRange)] = []
            var offset = 0
            for node in nodes {
                let length = (node.stringValue ?? "").utf16.count
                defer { offset += length }
                guard let run = node.parent as? XMLElement else { continue }
                let overlap = NSIntersectionRange(range, NSRange(location: offset, length: length))
                guard overlap.length > 0 else { continue }
                let before = run.namedChildren("t").prefix(while: { $0 !== node })
                    .reduce(0) { $0 + ($1.stringValue ?? "").utf16.count }
                let local = NSRange(location: before + overlap.location - offset, length: overlap.length)
                if let last = positions.last, last.run === run {
                    positions[positions.count - 1].range = NSUnionRange(last.range, local)
                } else {
                    positions.append((run, local))
                }
            }
            return positions
        }
    }

    enum Format {
        case bold, italic, underline, size(Int)
    }

    func selections(matching text: String, allowMixedStyles: Bool) -> [Match] {
        guard !text.isEmpty, text.utf16.count <= 16_384 else { return [] }
        var selections: [Match] = []
        for group in editableGroups(preserveStyle: !allowMixedStyles) {
            let textInDocument = group.text as NSString
            var offset = 0
            while offset < textInDocument.length {
                let hit = textInDocument.range(of: text, options: .literal,
                    range: NSRange(location: offset, length: textInDocument.length - offset))
                guard hit.location != NSNotFound else { break }
                let low = max(0, hit.location - 30)
                let high = min(textInDocument.length, NSMaxRange(hit) + 34)
                let excerpt = textInDocument.rangeOfComposedCharacterSequences(for: NSRange(location: low, length: high - low))
                let context = (low > 0 ? "…" : "") + textInDocument.substring(with: excerpt)
                    + (high < textInDocument.length ? "…" : "")
                selections.append(Match(nodes: group.nodes, range: hit, context: context))
                if selections.count > 60 { return selections }
                offset = NSMaxRange(hit)
            }
        }
        return selections
    }

    func update(_ match: Match, text: String) throws {
        guard text.utf16.count <= 16_384, !text.unicodeScalars.contains(where: { $0.value < 32 }) else {
            throw OfficeError("选中文字支持替换为一行文字。")
        }
        let parts = match.parts
        guard !parts.isEmpty else { throw OfficeError("选区已失效，请重新选择文字。") }
        for (index, part) in parts.enumerated() {
            let contents = Self.contents(of: part.run)
            let next = (contents as NSString).replacingCharacters(in: part.range, with: index == 0 ? text : "")
            Self.setContents(next, in: part.run)
        }
    }

    func apply(_ format: Format, to match: Match) throws {
        let parts = match.parts
        guard !parts.isEmpty else { throw OfficeError("选区已失效，请重新选择文字。") }
        let property: String
        let value: String
        switch format {
        case .bold: (property, value) = ("b", Self.toggled("b", parts: parts))
        case .italic: (property, value) = ("i", Self.toggled("i", parts: parts))
        case .underline: (property, value) = ("u", Self.toggled("u", parts: parts) == "0" ? "none" : "single")
        case .size(let points):
            guard (6...144).contains(points) else { throw OfficeError("字号请输入 6 到 144 之间的整数。") }
            (property, value) = ("sz", String(points * 2))
        }
        for part in parts {
            guard let parent = part.run.parent as? XMLElement else { continue }
            let contents = Self.contents(of: part.run) as NSString
            let before = contents.substring(to: part.range.location)
            let selectedText = contents.substring(with: part.range)
            let after = contents.substring(from: NSMaxRange(part.range))
            let formatted = part.run.copy() as! XMLElement
            Self.setContents(selectedText, in: formatted)
            Self.setProperty(property, value: value, in: formatted)
            switch format {
            case .size: Self.setProperty("szCs", value: value, in: formatted)
            case .bold: Self.setProperty("bCs", value: value, in: formatted)
            case .italic: Self.setProperty("iCs", value: value, in: formatted)
            case .underline: break
            }

            let position = part.run.index
            if before.isEmpty {
                parent.replaceChild(at: position, with: formatted)
            } else {
                Self.setContents(before, in: part.run)
                parent.insertChild(formatted, at: position + 1)
            }
            if !after.isEmpty {
                let trailing = part.run.copy() as! XMLElement
                Self.setContents(after, in: trailing)
                parent.insertChild(trailing, at: formatted.index + 1)
            }
        }
    }

    private static func contents(of run: XMLElement) -> String {
        run.namedChildren("t").compactMap(\.stringValue).joined()
    }

    private static func setContents(_ text: String, in run: XMLElement) {
        let nodes = run.namedChildren("t")
        let first = nodes.first ?? run.newChild("t")
        if first.parent == nil { run.addChild(first) }
        first.setText(text)
        for node in nodes.dropFirst() { node.detach() }
    }

    private static func toggled(_ property: String, parts: [(run: XMLElement, range: NSRange)]) -> String {
        let allSet = parts.allSatisfy { part in
            guard let node = part.run.child("rPr")?.child(property) else { return false }
            return !["0", "false", "off", "none"].contains(node.attributeValue("val") ?? "1")
        }
        return allSet ? "0" : "1"
    }

    private static func setProperty(_ name: String, value: String, in run: XMLElement) {
        let properties: XMLElement
        if let existing = run.child("rPr") {
            properties = existing
        } else {
            properties = run.newChild("rPr")
            run.insertChild(properties, at: 0)
        }
        let property: XMLElement
        if let existing = properties.child(name) {
            property = existing
        } else {
            let order = ["rStyle", "rFonts", "b", "bCs", "i", "iCs", "caps", "smallCaps", "strike", "dstrike",
                         "outline", "shadow", "emboss", "imprint", "noProof", "snapToGrid", "vanish", "webHidden",
                         "color", "spacing", "w", "kern", "position", "sz", "szCs", "highlight", "u", "effect",
                         "bdr", "shd", "fitText", "vertAlign", "rtl", "cs", "em", "lang", "eastAsianLayout",
                         "specVanish", "oMath", "rPrChange"]
            property = properties.newChild(name)
            let position = order.firstIndex(of: name) ?? order.count
            properties.insert(property, before: properties.elements.first {
                (order.firstIndex(of: $0.tag) ?? order.count) > position
            })
        }
        if let attribute = property.attributes?.first(where: { $0.tag == "val" }) {
            attribute.stringValue = value
        } else {
            let prefix = run.prefix.map { $0.isEmpty ? "w" : $0 } ?? "w"
            if run.prefix?.isEmpty != false, let uri = run.uri {
                property.addNamespace(XMLNode.namespace(withName: prefix, stringValue: uri) as! XMLNode)
            }
            property.setAttr(prefix + ":val", value)
        }
    }

    var previewParts: [String: Data] { [path: document.xmlData] }

    private let package: OfficePackage
    private let path: String
    private let document: XMLDocument
    private let body: XMLElement

    init(_ url: URL) throws {
        package = try OfficePackage(url)
        guard !package.signed else { throw OfficeError("带数字签名的 Word 文档可阅读，正文替换受限。") }
        path = try package.mainPart(type: "word")
        document = try package.xml(path)
        guard let body = document.rootElement()?.child("body") else {
            throw OfficeError("无法读取 Word 正文。")
        }
        self.body = body
        if let settings = try package.relationships(for: path, optional: true).values.first(where: { $0.type.hasSuffix("/settings") }) {
            let root = try package.xml(settings.path).rootElement()
            let flags = ["1", "true", "on"]
            let protected = root?.child("documentProtection")?.attributeValue("enforcement").map(flags.contains) ?? false
            let tracked = root?.child("trackRevisions").map { flags.contains($0.attributeValue("val") ?? "1") } ?? false
            guard !protected, !tracked, root?.child("writeProtection") == nil else {
                throw OfficeError("该文档启用了保护或修订。请在 LibreOffice 中编辑。")
            }
        }
    }

    func replace(_ query: String, with replacement: String, all: Bool) throws -> Int {
        let valid: (String) -> Bool = { text in
            text.utf16.count <= 16_384 && !text.unicodeScalars.contains { $0.value < 32 }
        }
        guard !query.isEmpty, valid(query), valid(replacement) else {
            throw OfficeError("请填写要查找的文字。查找和替换支持单行文字。")
        }
        guard query != replacement else { throw OfficeError("查找和替换的文字相同。") }
        var changed = 0
        for group in editableGroups() {
            changed += group.replace(query, with: replacement, all: all)
            if !all && changed > 0 { break }
        }
        return changed
    }

    func save() throws { try package.save([path: document]) }

    private func editableGroups(preserveStyle: Bool = true) -> [TextGroup] {
        var groups: [TextGroup] = []
        var fieldDepth = 0
        func inspectFieldMarkers(_ node: XMLElement) {
            if node.tag == "fldChar" {
                switch node.attributeValue("fldCharType") {
                case "begin": fieldDepth += 1
                case "end": fieldDepth = max(0, fieldDepth - 1)
                default: break
                }
            }
            for child in node.elements { inspectFieldMarkers(child) }
        }
        func inspect(_ node: XMLElement, allowed: Bool) {
            if node.tag == "p" {
                let startedInsideField = fieldDepth > 0
                let containsField = node.elements.contains { $0.hasDescendant("fldChar") }
                inspectFieldMarkers(node)
                guard allowed, !startedInsideField, !containsField else { return }
                groups.append(contentsOf: paragraphGroups(node, preserveStyle: preserveStyle))
                return
            }
            let supportedContainer = ["body", "tbl", "tr", "tc"].contains(node.tag)
            for child in node.elements { inspect(child, allowed: allowed && supportedContainer) }
        }
        inspect(body, allowed: true)
        return groups
    }

    private func paragraphGroups(_ paragraph: XMLElement, preserveStyle: Bool) -> [TextGroup] {
        var groups: [TextGroup] = []
        var texts: [XMLElement] = []
        var formatting: String?
        func flush() {
            if !texts.isEmpty { groups.append(TextGroup(nodes: texts)) }
            texts.removeAll(keepingCapacity: true)
            formatting = nil
        }
        for run in paragraph.elements {
            if run.tag == "proofErr" { continue }
            let children = run.elements
            guard run.tag == "r", !children.isEmpty,
                  run.child("rPr")?.child("vanish") == nil, run.child("rPr")?.child("webHidden") == nil,
                  children.allSatisfy({ $0.tag == "rPr" || $0.tag == "t" }) else {
                flush()
                continue
            }
            let style = run.child("rPr")?.xmlString ?? ""
            if preserveStyle, let formatting, formatting != style { flush() }
            formatting = style
            texts.append(contentsOf: run.namedChildren("t").filter { !($0.stringValue ?? "").isEmpty })
        }
        flush()
        return groups
    }
}

private extension XMLElement {
    func attributeValue(_ name: String) -> String? { attributes?.first { $0.tag == name }?.stringValue }

    func hasDescendant(_ name: String) -> Bool {
        tag == name || elements.contains { $0.hasDescendant(name) }
    }
}
