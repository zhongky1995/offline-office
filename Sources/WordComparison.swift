import Foundation

extension WordDocument {
    // Start with the original package. Never transplant another document's
    // relationship IDs, styles, section properties, attachments or fields.
    func compared(to revised: WordDocument, author: String) throws -> WordDocument {
        let left = try WordDocument(package:OfficePackage(base:package,parts:previewSnapshot.parts,removed:package.removed))
        guard !left.review.hasRevisions, !revised.review.hasRevisions else {
            throw OfficeError("对比需要两份没有待处理修订的 DOCX，请先在副本中处理已有修订。")
        }
        let a = left.cursorPage(), b = revised.cursorPage()
        guard a.lines.count + b.lines.count <= 6000 else { throw OfficeError("文档过长，请分章节对比。") }
        let unsafe = OfficeError("差异涉及表格结构、域或复杂段落，不能安全生成红线。请按相同结构的正文对比。")
        func tableShape(_ node: XMLElement) -> [String] {
            if node.tag == "p" { return [] }
            let structural = ["tbl","tr","tc"].contains(node.tag)
            return (structural ? [node.tag] : []) + node.elements.flatMap(tableShape) + (structural ? ["/"] : [])
        }
        guard tableShape(left.body) == tableShape(revised.body) else { throw unsafe }
        func strings(_ page: CursorPage) -> [String] {
            page.lines.map { line in
                let p = line.paragraph
                return ((p.parent as? XMLElement)?.tag ?? "") + "\u{1f}" +
                  (line.editable ? WordReview.visible(p) : p.stringValue ?? "")
            }
        }
        let old = strings(a), new = strings(b)
        let diff = new.difference(from:old)
        if diff.isEmpty { throw OfficeError("正文和表格文字没有差异。对比不包含格式、页眉页脚及批注。") }
        var removed = Set<Int>(), added = Set<Int>()
        for change in diff {
            switch change {
            case .remove(let i,_,_): removed.insert(i)
            case .insert(let i,_,_): added.insert(i)
            }
        }
        try left.review.setTracking(true)
        left.review.author = author
        let date = ISO8601DateFormatter().string(from:Date())
        var i = 0, j = 0
        while i < old.count || j < new.count {
            if !removed.contains(i) && !added.contains(j) {
                guard i < old.count, j < new.count, old[i] == new[j] else { throw unsafe }
                i += 1; j += 1; continue
            }
            let x = i, y = j
            while removed.contains(i) { i += 1 }
            while added.contains(j) { j += 1 }
            let pairs = min(i-x,j-y)
            for k in 0..<pairs {
                let p = a.lines[x+k], q = b.lines[y+k]
                guard p.editable, q.editable, !WordReview.hasMarkup(p.paragraph),
                      (p.paragraph.parent as? XMLElement)?.tag == (q.paragraph.parent as? XMLElement)?.tag else { throw unsafe }
                try left.review.diffText(p.paragraph, new: WordReview.visible(q.paragraph))
            }
            for k in (x+pairs)..<i {
                let p = a.lines[k]
                guard p.editable, p.paragraph.parent === left.body, !WordReview.hasMarkup(p.paragraph),
                      p.paragraph.elements.allSatisfy({ ["pPr","r"].contains($0.tag) }),
                      p.paragraph.child("pPr")?.child("sectPr") == nil else { throw unsafe }
                left.review.markParagraph(p.paragraph,deleting:true,date:date)
            }
            for k in (y+pairs)..<j {
                let q = b.lines[k]
                guard q.editable, q.paragraph.parent === revised.body else { throw unsafe }
                let next = i < a.lines.count ? a.lines[i].paragraph : left.body.child("sectPr")
                var position = next
                while let node = position, node.parent !== left.body { position = node.parent as? XMLElement }
                if i < a.lines.count, (next?.parent as? XMLElement)?.tag == "tc",
                   i > 0, (a.lines[i-1].paragraph.parent as? XMLElement)?.tag == "tc" { throw unsafe }
                let p = left.body.newChild("p")
                let run = left.body.newChild("r")
                WordDocument.setContents(WordReview.visible(q.paragraph),in:run)
                p.addChild(run)
                left.body.insert(p,before:position)
                left.review.markParagraph(p,deleting:false,date:date)
            }
        }
        left.review.refresh()
        guard strings(left.cursorPageForComparison()) == new, left.review.hasRevisions else { throw unsafe }
        return left
    }

    private func cursorPageForComparison() -> CursorPage {
        let page = cursorPage()
        return CursorPage(text:page.text,lines:page.lines.compactMap { line in
            guard let change = WordReview.wholeChange(line.paragraph) else { return line }
            if change.tag == "del" { return nil }
            return CursorPage.Line(paragraph:line.paragraph,range:line.range,editable:true)
        })
    }
}

extension WordReview {
    func markParagraph(_ p: XMLElement, deleting: Bool, date: String) {
        let properties = p.child("pPr") ?? p.newChild("pPr")
        if properties.parent == nil { p.insertChild(properties,at:0) }
        let style = properties.child("rPr") ?? p.newChild("rPr")
        if style.parent == nil { properties.addChild(style) }
        style.addChild(wrap([],in:p,deleting:deleting,date:date))
        var runs = p.namedChildren("r")
        if runs.isEmpty {
            let run = p.newChild("r"); WordDocument.setContents("",in:run); runs = [run]
        }
        for run in runs { run.detach() }
        p.addChild(wrap(runs,in:p,deleting:deleting,date:date))
    }

    fileprivate func diffText(_ p: XMLElement, new: String) throws {
        let original = Self.visible(p)
        // Keep amounts and deadlines legible: 30 → 60, not 3 → 6.
        func tokens(_ text: String) -> [String] {
            var out: [String] = []
            let chars = Array(text)
            var i = 0
            while i < chars.count {
                let start = i
                i += 1
                if chars[start].isNumber {
                    while i < chars.count {
                        if chars[i].isNumber { i += 1 }
                        else if ".,，".contains(chars[i]), i+1 < chars.count, chars[i+1].isNumber { i += 2 }
                        else { break }
                    }
                    if i < chars.count && "%％".contains(chars[i]) { i += 1 }
                }
                out.append(String(chars[start..<i]))
            }
            return out
        }
        let a = tokens(original), b = tokens(new)
        // Bound worst-case Myers diff memory on long, unrelated clauses.
        if a.count + b.count > 3000 {
            try edit(p,range:NSRange(location:0,length:original.utf16.count),text:new)
            return
        }
        var gone = Set<Int>(), added = Set<Int>()
        for change in b.difference(from:a) {
            switch change {
            case .remove(let i,_,_): gone.insert(i)
            case .insert(let i,_,_): added.insert(i)
            }
        }
        var edits: [(NSRange,String)] = []
        var i = 0, j = 0, pos = 0
        while i < a.count || j < b.count {
            if !gone.contains(i) && !added.contains(j) {
                guard i < a.count && j < b.count else { throw OfficeError("无法对齐条款。") }
                pos += a[i].utf16.count; i += 1; j += 1; continue
            }
            let start = pos, first = j
            while gone.contains(i) { pos += a[i].utf16.count; i += 1 }
            while added.contains(j) { j += 1 }
            edits.append((NSRange(location:start,length:pos-start),b[first..<j].joined()))
        }
        for (range,replacement) in edits.reversed() { try edit(p,range:range,text:replacement) }
    }
}

extension WordDocument {
    func writeComparison(to destination: URL, other: URL) throws {
        let fm = FileManager.default
        guard destination.pathExtension.lowercased() == "docx",
              !fm.fileExists(atPath:destination.path),
              ![package.url,other].contains(where: { $0.resolvingSymlinksInPath() == destination.resolvingSymlinksInPath() }) else {
            throw OfficeError("请选择一个未使用的 DOCX 文件名，以保护两份原件。")
        }
        let temp = destination.deletingLastPathComponent().appendingPathComponent(".coffice-\(UUID().uuidString).docx")
        defer { try? fm.removeItem(at:temp) }
        try previewSnapshot.write(to:temp)
        let check = try WordDocument(temp)
        guard check.review.items.count == review.items.count, check.review.tracking else {
            throw OfficeError("对比文件未通过修订回读校验。")
        }
        try fm.moveItem(at:temp,to:destination)
    }
}
