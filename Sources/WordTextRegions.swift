import Foundation

extension WordDocument {
    // A mixed paragraph keeps one paragraph ID for navigation and review.
    // Only contiguous, independently editable XML ranges become input fields.
    struct TextRegion {
        let first: Int
        let lower: Int
        var last: Int
        var upper: Int
        var text: String
        let start: Int
        var end: Int { start + text.utf16.count }

        var descriptor: [Int] { [first, lower, last, upper, start, end] }

        // Only plain, unbound labels. A container's identity and metadata
        // must stay outside the draft paragraph used for editing its text.
        private static func label(_ node: XMLElement) -> XMLElement? {
            let content: XMLElement
            switch node.tag {
            case "hyperlink", "smartTag": content = node
            case "sdt":
                guard WordDocument.plainContainer(node), let body = node.child("sdtContent") else { return nil }
                content = body
            default: return nil
            }
            return !content.elements.isEmpty && content.elements.allSatisfy(WordDocument.simpleRun) ? content : nil
        }

        static func collect(_ p: XMLElement, depth: Int, tracking: Bool) -> [TextRegion] {
            var fields = depth
            var regions: [TextRegion] = []
            var adjacent = false
            func append(_ value: String, at index: Int, from lo: Int = 0, to hi: Int = -1) {
                if adjacent {
                    let n = regions.count - 1
                    regions[n].last = index
                    regions[n].upper = hi
                    regions[n].text += value
                } else {
                    let start = regions.last.map { $0.end + 1 } ?? 0
                    regions.append(TextRegion(first:index, lower:lo, last:index, upper:hi, text:value, start:start))
                }
                adjacent = true
            }
            func skip(_ element: XMLElement) {
                adjacent = false
                if element.tag == "fldChar" {
                    WordDocument.fieldDepth(element, &fields)
                } else if element.tag != "p" {
                    for child in element.elements { skip(child) }
                }
            }
            for (index, node) in p.elements.enumerated() {
                if node.tag == "r", !WordDocument.hidden(node), !node.hasDescendant("rPrChange") {
                    let children = node.elements.filter { $0.tag != "rPr" }
                    for (j, child) in children.enumerated() {
                        if fields == 0 && (child.tag == "t" || WordDocument.inlineControl(child)) {
                            append(WordDocument.inlineText(child), at:index, from:j, to:j+1)
                        } else { skip(child) }
                    }
                } else if fields == 0, ["ins","del"].contains(node.tag), WordReview.simpleChange(node) {
                    append(node.tag == "ins" ? node.namedChildren("r").map(WordDocument.contents).joined() : "", at:index)
                } else if fields == 0, !tracking, let label = label(node) {
                    adjacent = false
                    append(label.elements.map(WordDocument.contents).joined(), at:index)
                    adjacent = false
                } else { skip(node) }
            }
            return regions
        }

        // Work on copies so a failed edit cannot remove or duplicate a drawing,
        // field, note reference or break, even inside the same run as the text.
        func edit(_ paragraph: XMLElement, range: NSRange, change: (XMLElement, NSRange) throws -> Void) throws {
            let invalid = OfficeError("请在同一处正文内修改，不要跨过图片、分页符或自动字段。")
            let children = paragraph.elements
            guard children.indices.contains(first), children.indices.contains(last),
                  range.location >= start, NSMaxRange(range) <= end else { throw invalid }
            let label = first == last ? Self.label(children[first]) : nil
            let parent = label ?? paragraph
            let nodes = label?.elements ?? Array(children[first...last])
            let draft = paragraph.newChild("p")
            var before: XMLElement?, after: XMLElement?
            for (index, node) in nodes.enumerated() {
                let children = node.elements.filter { $0.tag != "rPr" }
                let lo = index == 0 ? lower : 0
                let hi = index == nodes.count-1 && upper >= 0 ? upper : children.count
                guard lo <= hi, hi <= children.count else { throw invalid }
                func slice(_ keep: Range<Int>) -> XMLElement {
                    let copy = node.copy() as! XMLElement
                    for (j, child) in copy.elements.filter({ $0.tag != "rPr" }).enumerated() where !keep.contains(j) {
                        child.detach()
                    }
                    return copy
                }
                if lo > 0 { before = slice(0..<lo) }
                if hi < children.count { after = slice(hi..<children.count) }
                draft.addChild(slice(lo..<hi))
            }
            guard WordReview.visible(draft).utf16.elementsEqual(text.utf16) else { throw invalid }
            try change(draft,NSRange(location:range.location-start,length:range.length))
            let position = nodes[0].index
            for node in nodes { node.detach() }
            let items = [before].compactMap { $0 } + draft.elements + [after].compactMap { $0 }
            for (n, item) in items.enumerated() {
                if item.parent != nil { item.detach() }
                parent.insertChild(item,at:position+n)
            }
        }
    }

    static func fieldDepth(_ marker: XMLElement, _ depth: inout Int) {
        switch marker.attributeValue("fldCharType") {
        case "begin": depth += 1
        case "end": depth = max(0, depth - 1)
        default: break
        }
    }

    // Only ordinary rich text. Bound controls, placeholders,
    // form values, generated tables of contents and locked controls stay intact.
    static func plainContainer(_ node: XMLElement) -> Bool {
        guard let props = node.child("sdtPr") else { return true }
        return props.elements.allSatisfy { element in
            ["id","tag","alias","rPr","richText","appearance","color"].contains(element.tag) ||
                (element.tag == "lock" && element.attributeValue("val") == "unlocked")
        }
    }

    static func hidden(_ run: XMLElement) -> Bool {
        guard let props = run.child("rPr") else { return false }
        return ["vanish","webHidden","specVanish"].contains { key in
            guard let flag = props.child(key) else { return false }
            return !["0","off","false"].contains(flag.attributeValue("val") ?? "1")
        }
    }

    static func simpleRun(_ run: XMLElement) -> Bool {
        run.tag == "r" && !hidden(run) && !run.hasDescendant("rPrChange") &&
            run.elements.allSatisfy { ["rPr","t"].contains($0.tag) || inlineControl($0) }
    }
}
