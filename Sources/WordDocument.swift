import AppKit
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
                let length = WordDocument.inlineText(node).utf16.count
                defer { offset += length }
                guard let run = node.parent as? XMLElement else { continue }
                let overlap = NSIntersectionRange(range, NSRange(location: offset, length: length))
                guard overlap.length > 0 else { continue }
                let before = run.elements.prefix(while: { $0 !== node })
                    .reduce(0) { $0 + WordDocument.inlineText($1).utf16.count }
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

    // One UTF-16 position per inline control. LF is reserved for paragraph
    // boundaries, so a soft break must remain distinct during cursor edits.
    static func inlineControl(_ node: XMLElement) -> Bool {
        node.tag == "tab" || (node.tag == "br" && node.attributeValue("clear") == nil &&
            (node.attributeValue("type") ?? "textWrapping") == "textWrapping")
    }

    static func inlineText(_ node: XMLElement) -> String {
        if node.tag == "t" { return node.stringValue ?? "" }
        guard inlineControl(node) else { return "" }
        return node.tag == "tab" ? "\t" : "\u{2028}"
    }

    static func contents(of run: XMLElement) -> String {
        run.elements.map(inlineText).joined()
    }

    private static func bodyRuns(_ paragraph: XMLElement) -> [XMLElement] {
        paragraph.elements.flatMap { node in
            node.tag == "hyperlink" ? node.namedChildren("r") : (node.tag == "r" ? [node] : [])
        }
    }

    static func setContents(_ text: String, in run: XMLElement) {
        if text.contains("\t") || text.contains("\u{2028}") || run.elements.contains(where: inlineControl) {
            for child in run.elements where child.tag == "t" || inlineControl(child) { child.detach() }
            var buffer = ""
            func flush() {
                guard !buffer.isEmpty else { return }
                let node = run.newChild("t")
                node.setText(buffer)
                run.addChild(node)
                buffer = ""
            }
            for scalar in text.unicodeScalars {
                if scalar == "\t" || scalar == "\u{2028}" {
                    flush()
                    run.addChild(run.newChild(scalar == "\t" ? "tab" : "br"))
                } else { buffer.unicodeScalars.append(scalar) }
            }
            flush()
            if !text.isEmpty { return }
        }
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

    var previewSnapshot: OfficePackage.Snapshot { package.snapshot(updating: reviewParts.mapValues(\.xmlData)) }

    let package: OfficePackage
    let path: String
    let document: XMLDocument
    let body: XMLElement
    let review = WordReview()
    var reviewParts: [String: XMLDocument] { review.modified.merging([path: document]) { _, new in new } }

    convenience init(_ url: URL) throws { try self.init(package: OfficePackage(url)) }

    init(package archive: OfficePackage) throws {
        package = archive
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
            review.tracking = tracked
            guard !protected, root?.child("writeProtection") == nil else {
                throw OfficeError("该文档启用了保护，仅支持阅读。")
            }
        }
        try review.load(self)
    }

    func replace(_ query: String, with replacement: String, all: Bool) throws -> Int {
        let valid: (String) -> Bool = { text in
            text.utf16.count <= 16_384 && !text.unicodeScalars.contains { $0.value < 32 }
        }
        guard !query.isEmpty, valid(query), valid(replacement) else {
            throw OfficeError("请填写要查找的文字。查找和替换支持单行文字。")
        }
        guard query != replacement else { throw OfficeError("查找和替换的文字相同。") }
        if review.tracking {
            let page = cursorPage()
            var hits: [(XMLElement, NSRange)] = []
            for line in page.lines where line.editable {
                let value = WordReview.visible(line.paragraph) as NSString
                var offset = 0
                while offset < value.length {
                    let hit = value.range(of: query, options: .literal, range: NSRange(location: offset, length: value.length-offset))
                    if hit.location == NSNotFound { break }
                    hits.append((line.paragraph, hit))
                    if !all { break }
                    offset = NSMaxRange(hit)
                }
                if !all && !hits.isEmpty { break }
            }
            for (p, r) in hits.reversed() { try review.edit(p, range: r, text: replacement) }
            return hits.count
        }
        var changed = 0
        for group in editableGroups() {
            changed += group.replace(query, with: replacement, all: all)
            if !all && changed > 0 { break }
        }
        return changed
    }

    func save() throws { try package.save(reviewParts) }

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
                guard allowed, !startedInsideField, !containsField, !review.hasStructuralChange(node) else { return }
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

extension XMLElement {
    func attributeValue(_ name: String) -> String? { attributes?.first { $0.tag == name }?.stringValue }

    func hasDescendant(_ name: String) -> Bool {
        tag == name || elements.contains { $0.hasDescendant(name) }
    }
}

// The cursor view uses UTF-16 offsets, like AppKit. Keep a direct link to each
// paragraph so repeated text, split runs and tables never require a text search.
extension WordDocument {
    struct CursorPage {
        struct Line {
            let paragraph: XMLElement
            var range: NSRange
            let editable: Bool
            var regions: [TextRegion] = []
            var fieldDepth = 0
            var hasText: Bool { editable || !regions.isEmpty }

            func editRegion(_ range: NSRange, change: (XMLElement, NSRange) throws -> Void) throws {
                let local = NSRange(location:range.location-self.range.location,length:range.length)
                guard let region = regions.first(where: { $0.start <= local.location && $0.end >= NSMaxRange(local) }) else {
                    throw OfficeError("请分开修改对象两侧的正文。")
                }
                try region.edit(paragraph, range:local, change:change)
            }

            static func isolated(_ p: XMLElement) -> CursorPage {
                let text = NSAttributedString(string:WordReview.visible(p))
                return CursorPage(text:NSMutableAttributedString(attributedString:text),
                    lines:[Line(paragraph:p,range:NSRange(location:0,length:text.length),editable:true)])
            }
        }
        let text: NSMutableAttributedString
        var lines: [Line]

        // Common typing only changes one paragraph. Avoid re-reading the
        // entire XML tree and resolving every font for each keystroke.
        mutating func applyInline(_ replacement: String, range: NSRange, tracking: Bool) -> Bool {
            guard !replacement.contains("\n"),
                  let i = lines.firstIndex(where: { NSMaxRange($0.range) >= range.location }),
                  NSMaxRange(range) <= NSMaxRange(lines[i].range) else { return false }
            if !lines[i].regions.isEmpty {
                let line = lines[i]
                let updated = TextRegion.collect(line.paragraph, depth:line.fieldDepth, tracking:tracking)
                let value = (text.string as NSString).substring(with:line.range) as NSString
                let local = NSRange(location:range.location-line.range.location,length:range.length)
                guard updated.map(\.text).joined(separator:"\u{fffc}").utf16.elementsEqual(
                    value.replacingCharacters(in:local,with:replacement).utf16) else { return false }
                lines[i].regions = updated
            }
            text.replaceCharacters(in: range, with: replacement)
            let delta = replacement.utf16.count - range.length
            if delta != 0 {
                for n in i..<lines.count {
                    if n == i { lines[n].range.length += delta } else { lines[n].range.location += delta }
                }
            }
            return true
        }
    }

    var mainPart: String { path }
    var documentXML: String { document.xmlString }

    func format(_ format: Format, range: NSRange, in page: CursorPage) throws {
        guard let line = page.lines.first(where: { $0.hasText && $0.range.location <= range.location &&
            NSMaxRange($0.range) >= NSMaxRange(range) }), range.length > 0 else {
            throw OfficeError("请在一个普通段落内选中文字。")
        }
        if !line.regions.isEmpty {
            try line.editRegion(range) { draft, local in
                try self.format(format,range:local,in:CursorPage.Line.isolated(draft))
            }
            return
        }
        guard !review.tracking && !WordReview.hasMarkup(line.paragraph) else {
            throw OfficeError("修订模式或带标记的段落暂不支持更改格式。")
        }
        let nodes = Self.bodyRuns(line.paragraph).flatMap { $0.elements.filter { $0.tag == "t" || Self.inlineControl($0) } }
        let local = NSRange(location: range.location - line.range.location, length: range.length)
        try apply(format, to: Match(nodes: nodes, range: local, context: ""))
    }

    func cursorPage() -> CursorPage {
        let text = NSMutableAttributedString()
        var lines: [CursorPage.Line] = []
        var fields = 0
        func walk(_ node: XMLElement, allowed: Bool) {
            if node.tag == "fldChar" { Self.fieldDepth(node, &fields) }
            if node.tag != "p" {
                let supported = allowed && (["body", "tbl", "tr", "tc", "sdtContent"].contains(node.tag) ||
                    (node.tag == "sdt" && Self.plainContainer(node)))
                for child in node.elements { walk(child, allowed: supported) }
                return
            }
            let depth = fields
            func markers(_ n: XMLElement) {
                if n.tag == "fldChar" { walk(n, allowed: false); return }
                for c in n.elements where c.tag != "p" { markers(c) }
            }
            markers(node)
            let safe = allowed && (!review.hasStructuralChange(node, includeRunChanges:review.tracking) ||
                                   review.newParagraphRun(node) != nil)
            let ordinary = safe && depth == 0 && !node.hasDescendant("rPrChange") && node.elements.allSatisfy { run in
                if ["commentRangeStart","commentRangeEnd"].contains(run.tag) { return true }
                if ["ins","del"].contains(run.tag) { return WordReview.simpleChange(run) }
                if WordReview.isCommentMark(run) { return true }
                if ["pPr", "proofErr", "bookmarkStart", "bookmarkEnd"].contains(run.tag) { return true }
                if run.tag == "hyperlink" {
                    return !review.tracking && !WordReview.hasMarkup(node) && run.elements.allSatisfy(Self.simpleRun)
                }
                return Self.simpleRun(run)
            }
            if !lines.isEmpty { text.append(NSAttributedString(string: "\n")) }
            let start = text.length
            let regions = safe && !ordinary ? TextRegion.collect(node,depth:depth,tracking:review.tracking) : []
            let value = regions.isEmpty ? WordReview.visible(node) : regions.map(\.text).joined(separator:"\u{fffc}")
            text.append(NSAttributedString(string: value))
            lines.append(.init(paragraph:node,range:NSRange(location:start,length:text.length-start),
                               editable:ordinary,regions:regions,fieldDepth:depth))
        }
        walk(body, allowed: true)
        return CursorPage(text: text, lines: lines)
    }

    func type(_ replacement: String, range: NSRange, in page: CursorPage) throws {
        let unsupported = OfficeError("请在普通正文或同一个表格单元格内编辑，避开图片、域和特殊段落。")
        let lines = page.lines
        guard range.location >= 0, NSMaxRange(range) <= page.text.length,
              let first = lines.firstIndex(where: { NSMaxRange($0.range) >= range.location }),
              let last = lines.firstIndex(where: { NSMaxRange($0.range) >= NSMaxRange(range) }),
              !replacement.unicodeScalars.contains(where: { $0.value < 32 && ![9, 10].contains($0.value) }) else { throw unsupported }
        if first == last, !lines[first].regions.isEmpty {
            guard !replacement.contains("\n") else { throw OfficeError("含对象的段落暂不支持拆分，请在同一处正文内输入。") }
            try lines[first].editRegion(range) { draft, local in
                try self.type(replacement,range:local,in:CursorPage.Line.isolated(draft))
            }
            return
        }
        guard lines[first...last].allSatisfy(\.editable) else { throw unsupported }
        let a = lines[first].paragraph, b = lines[last].paragraph
        let start = range.location - lines[first].range.location
        let end = NSMaxRange(range) - lines[last].range.location
        if review.tracking || lines[first...last].contains(where: { WordReview.hasMarkup($0.paragraph) }) {
            guard first == last else { throw OfficeError("修订时请在同一段内修改文字。") }
            let pieces = replacement.components(separatedBy:"\n")
            if pieces.count > 1 {
                guard review.tracking, a.parent === body, end == lines[first].range.length,
                      a.child("pPr")?.child("sectPr") == nil else {
                    throw OfficeError("请在正文段末回车新增条款，暂不支持在修订中拆分段落或单元格。")
                }
            }
            try review.edit(a, range: NSRange(location: start, length: end-start), text:pieces[0])
            var previous = a
            for piece in pieces.dropFirst() {
                let p = body.newChild("p")
                if let style = a.child("pPr")?.copy() as? XMLElement {
                    style.child("rPr")?.child("ins")?.detach()
                    p.addChild(style)
                }
                let run = body.newChild("r")
                Self.setContents(piece,in:run)
                p.addChild(run)
                body.insertChild(p,at:previous.index+1)
                review.markParagraph(p,deleting:false,date:ISO8601DateFormatter().string(from:Date()))
                previous = p
            }
            return
        }
        let pieces = replacement.components(separatedBy: "\n")
        let runs = Self.bodyRuns(a)
        let tail = first == last ? runs : Self.bodyRuns(b)
        func locate(_ pos: Int, _ list: [XMLElement], preferNext: Bool) -> (Int, Int) {
            var remaining = pos
            for (i, run) in list.enumerated() {
                let size = Self.contents(of: run).utf16.count
                if remaining < size || (remaining == size && (!preferNext || i == list.count - 1)) { return (i, remaining) }
                remaining -= size
            }
            return (0, 0)
        }
        let (i, left) = locate(start, runs, preferNext: range.length > 0)
        let (j, right) = locate(end, tail, preferNext: false)
        func run(_ value: String, like source: XMLElement?) -> XMLElement {
            let item = a.newChild("r")
            if let props = source?.child("rPr") { item.addChild(props.copy() as! XMLElement) }
            Self.setContents(value, in: item)
            return item
        }
        let prefix = runs.isEmpty ? "" : (Self.contents(of: runs[i]) as NSString).substring(to: left)
        let suffix = tail.isEmpty ? "" : (Self.contents(of: tail[j]) as NSString).substring(from: right)
        if first == last, pieces.count == 1 {
            if runs.isEmpty { a.addChild(run(replacement, like: nil)); return }
            guard runs[i...j].allSatisfy({ $0.parent === runs[i].parent }) else {
                throw OfficeError("请分开修改链接文字和普通正文。")
            }
            Self.setContents(prefix + replacement + (i == j ? suffix : ""), in: runs[i])
            if j > i {
                for k in (i + 1)..<j { Self.setContents("", in: runs[k]) }
                Self.setContents(suffix, in: runs[j])
            }
            return
        }
        guard let parent = a.parent as? XMLElement, b.parent === parent,
              lines[first...last].allSatisfy({ line in
                  line.paragraph.parent === parent && line.paragraph.child("pPr")?.child("sectPr") == nil &&
                  line.paragraph.elements.allSatisfy { ["pPr", "r", "proofErr"].contains($0.tag) }
              }), parent.elements.filter({ $0.index >= a.index && $0.index <= b.index }).count == last - first + 1
        else { throw unsupported }
        let sample = runs.isEmpty ? nil : runs[i]
        let suffixRun = suffix.isEmpty ? nil : run(suffix, like: tail[j])
        let following = Array(tail.dropFirst(j + 1))
        for item in runs.dropFirst(i) { item.detach() }
        for line in lines[first...last].dropFirst() { line.paragraph.detach() }
        a.addChild(run(prefix + pieces[0], like: sample))
        var previous = a
        for piece in pieces.dropFirst() {
            let next = a.newChild("p")
            if let props = a.child("pPr") { next.addChild(props.copy() as! XMLElement) }
            next.addChild(run(piece, like: sample))
            parent.insertChild(next, at: previous.index + 1)
            previous = next
        }
        if let suffixRun { previous.addChild(suffixRun) }
        for item in following { if item.parent != nil { item.detach() }; previous.addChild(item) }
    }
}
