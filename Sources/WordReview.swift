import Foundation

enum ReviewView: String, CaseIterable {
    case final = "正文", markup = "红线", original = "修订前"
    var mode: String {
        switch self { case .original: return "original"; case .markup: return "markup"; case .final: return "final" }
    }
}

struct ReviewItem: Identifiable {
    let id: String
    let paragraph: Int?
    let author: String
    let date: String
    var deleted = ""
    var inserted = ""
    var commentID: String?
    var parentID: String?
    var note = ""
    var limitation = ""
    var canDecide: Bool { commentID == nil && limitation.isEmpty }
    var kind: String {
        if commentID != nil { return parentID == nil ? "批注" : "回复" }
        if !limitation.isEmpty && deleted.isEmpty && inserted.isEmpty { return "结构修订" }
        if deleted.isEmpty { return "插入" }
        return inserted.isEmpty ? "删除" : "替换"
    }
}

final class WordReview {
    private static let w = "http://schemas.openxmlformats.org/wordprocessingml/2006/main"
    private static let w14 = "http://schemas.microsoft.com/office/word/2010/wordml"
    private static let w15 = "http://schemas.microsoft.com/office/word/2012/wordml"
    private static let office = "http://schemas.openxmlformats.org/officeDocument/2006/relationships/"
    private static let extRel = "http://schemas.microsoft.com/office/2011/relationships/commentsExtended"
    private static let stamp = ISO8601DateFormatter()
    private static let unsupported = OfficeError("此处含有复杂修订或特殊对象，已保留原内容。")
    private weak var owner: WordDocument?
    private var paths: [String: String] = [:]
    private var loaded: [String: XMLDocument] = [:]
    private(set) var modified: [String: XMLDocument] = [:]
    private var nextID = 1
    private var own = Set<String>()
    private var targets: [String: [XMLElement]] = [:]
    private var paragraphs: [XMLElement] = []
    func inheritSession(_ source: WordReview) { own = source.own }
    private(set) var items: [ReviewItem] = []
    private(set) var marks: [[String: Int]] = []
    var tracking = false
    var author = "审阅人"
    var hasRevisions: Bool { items.contains { $0.commentID == nil } }
    var hasComplex: Bool { items.contains { !$0.limitation.isEmpty } }

    func load(_ doc: WordDocument) throws {
        owner = doc
        let rels = try doc.package.relationships(for: doc.path, optional: true)
        for rel in rels.values {
            guard let name = rel.type.split(separator: "/").last.map(String.init),
                  ["settings","comments","commentsExtended"].contains(name) else { continue }
            paths[name] = rel.path
            loaded[name] = try doc.package.xml(rel.path)
        }
        func ids(_ node: XMLElement) {
            if let id = node.attributeValue("id").flatMap(Int.init), id >= nextID && id < Int(Int32.max) { nextID = id+1 }
            for child in node.elements { ids(child) }
        }
        ids(doc.body)
        refresh()
    }

    private func part(_ name: String) throws -> XMLElement {
        guard let doc = owner else { throw Self.unsupported }
        if let path = paths[name], let xml = loaded[name], let root = xml.rootElement() {
            modified[path] = xml
            return root
        }
        let folder = String(doc.path.prefix(through: doc.path.lastIndex(of: "/")!))
        let file = name + ".xml", path = folder + file
        guard !doc.package.hasPart(path) else { throw Self.unsupported }
        let relPath = OfficePackage.relationshipPath(doc.path)
        let rels: XMLDocument
        if let existing = modified[relPath] { rels = existing }
        else if doc.package.hasPart(relPath) { rels = try doc.package.xml(relPath) }
        else { rels = try XMLDocument(xmlString: "<Relationships xmlns=\"http://schemas.openxmlformats.org/package/2006/relationships\"/>") }
        let manifest = "[Content_Types].xml"
        let types = try modified[manifest] ?? doc.package.xml(manifest)
        guard let links = rels.rootElement(), let root = types.rootElement(),
              !root.elements.contains(where: { $0.attr("PartName") == "/"+path }) else { throw Self.unsupported }
        let ext = name == "commentsExtended"
        let xml = try XMLDocument(xmlString: ext
            ? "<w15:commentsEx xmlns:w15=\"\(Self.w15)\"/>"
            : "<w:\(name) xmlns:w=\"\(Self.w)\"/>")
        let link = links.newChild("Relationship")
        link.setAttr("Id", "rId"+UUID().uuidString)
        link.setAttr("Type", ext ? Self.extRel : Self.office + name)
        link.setAttr("Target", file)
        links.addChild(link)
        let entry = root.newChild("Override")
        entry.setAttr("PartName", "/"+path)
        entry.setAttr("ContentType", ext ? "application/vnd.ms-word.commentsExtended+xml" :
            "application/vnd.openxmlformats-officedocument.wordprocessingml.\(name)+xml")
        root.addChild(entry)
        modified[manifest] = types
        modified[relPath] = rels
        modified[path] = xml
        paths[name] = path
        loaded[name] = xml
        return xml.rootElement()!
    }

    private func checkNamespace() throws {
        guard let root = owner?.document.rootElement(), root.uri == Self.w else { throw Self.unsupported }
        if let bound = root.resolveNamespace(forName:"w:ins") {
            guard bound.stringValue == Self.w else { throw Self.unsupported }
        } else {
            root.addNamespace(XMLNode.namespace(withName:"w",stringValue:Self.w) as! XMLNode)
        }
    }

    func setTracking(_ enabled: Bool) throws {
        try checkNamespace()
        if enabled == tracking { return }
        let settings = try part("settings")
        if enabled {
            if let node = settings.child("trackRevisions") {
                if let value = node.attributes?.first(where: { $0.tag == "val" }) { value.stringValue = "1" }
            } else {
                let preceding = Set("writeProtection view zoom removePersonalInformation removeDateAndTime doNotDisplayPageBoundaries displayBackgroundShape printPostScriptOverText printFractionalCharacterWidth printFormsData embedTrueTypeFonts embedSystemFonts saveSubsetFonts saveFormsData mirrorMargins alignBordersAndEdges bordersDoNotSurroundHeader bordersDoNotSurroundFooter gutterAtTop hideSpellingErrors hideGrammaticalErrors activeWritingStyle proofState formsDesign attachedTemplate linkStyles stylePaneFormatFilter stylePaneSortMethod documentType mailMerge revisionView".split(separator:" ").map(String.init))
                settings.insert(settings.newChild("trackRevisions"), before: settings.elements.first { !preceding.contains($0.tag) })
            }
        } else { settings.child("trackRevisions")?.detach() }
        tracking = enabled
    }

    static func isCommentMark(_ run: XMLElement) -> Bool {
        run.tag == "r" && run.child("commentReference") != nil &&
            run.elements.allSatisfy { ["rPr","commentReference"].contains($0.tag) }
    }
    static func hasMarkup(_ p: XMLElement) -> Bool {
        p.elements.contains { ["ins","del","commentRangeStart","commentRangeEnd"].contains($0.tag) || isCommentMark($0) }
    }
    static func simpleChange(_ node: XMLElement) -> Bool {
        let leaf = node.tag == "del" ? "delText" : "t"
        return !node.elements.isEmpty && node.elements.allSatisfy { run in
            run.tag == "r" && !run.hasDescendant("rPrChange") &&
            run.elements.contains { $0.tag == leaf || WordDocument.inlineControl($0) } &&
            run.elements.allSatisfy { ["rPr",leaf].contains($0.tag) || WordDocument.inlineControl($0) }
        }
    }
    func newParagraphRun(_ p: XMLElement) -> XMLElement? {
        guard tracking, let wrapper = Self.wholeChange(p), wrapper.tag == "ins",
              own.contains(wrapper.attributeValue("id") ?? ""), wrapper.attributeValue("author") == author,
              wrapper.elements.count == 1 else { return nil }
        return wrapper.child("r")
    }

    func hasStructuralChange(_ p: XMLElement, includeRunChanges: Bool = true) -> Bool {
        if let props = p.child("pPr"),
           props.hasDescendant("ins") || props.hasDescendant("del") || props.hasDescendant("pPrChange") { return true }
        if includeRunChanges && p.hasDescendant("rPrChange") { return true }
        var parent = p.parent as? XMLElement
        while let ancestor = parent, ancestor.tag != "body" {
            if let props = ancestor.child("trPr"), props.child("ins") != nil || props.child("del") != nil { return true }
            if let props = ancestor.child("tcPr"), props.elements.contains(where: { Self.complex.contains($0.tag) }) { return true }
            parent = ancestor.parent as? XMLElement
        }
        return false
    }
    static func visible(_ p: XMLElement) -> String {
        p.elements.map { child in
            if child.tag == "r" { return WordDocument.contents(of: child) }
            if child.tag == "ins" || child.tag == "hyperlink" { return child.namedChildren("r").map(WordDocument.contents).joined() }
            return ""
        }.joined()
    }
    private static func plain(_ node: XMLElement) -> String {
        if node.tag == "t" || node.tag == "delText" { return node.stringValue ?? "" }
        if node.tag == "tab" { return "\t" }
        if node.tag == "br" { return "\u{2028}" }
        return node.elements.map(plain).joined()
    }
    private static func location(_ element: XMLElement, _ text: String, _ paragraph: Int?) -> ReviewItem {
        ReviewItem(id: text, paragraph: paragraph, author: element.attributeValue("author") ?? "未知作者",
                   date: element.attributeValue("date") ?? "")
    }
    private static let complex = Set(["moveFrom","moveTo","rPrChange","pPrChange","sectPrChange","tblPrChange",
                                      "tblGridChange","tcPrChange","trPrChange","cellIns","cellDel","cellMerge"])
    // A paragraph mark and its text are a single decision for a whole-clause
    // difference. Never unwrap a paragraph mark belonging to a partial change.
    static func wholeChange(_ p: XMLElement) -> XMLElement? {
        guard let props = p.child("pPr")?.child("rPr"), p.elements.count == 2, let change = p.elements.last,
              ["ins","del"].contains(change.tag), let mark = props.child(change.tag),
              mark.attributeValue("author") == change.attributeValue("author"),
              mark.attributeValue("date") == change.attributeValue("date"),
              p.child("pPr")?.child("sectPr") == nil, simpleChange(change),
              (p.parent as? XMLElement)?.tag == "body" else { return nil }
        return change
    }

    func refresh() {
        guard let doc = owner else { return }
        items = []; marks = []; targets = [:]; paragraphs = []
        var anchors: [String:(Int,Int)] = [:], locations: [String:Int] = [:]
        func record(_ nodes: [XMLElement], _ index: Int?, blocked: Bool = false) {
            let first = nodes[0]
            let key = "r\(index ?? -1)-\(items.count)"
            var item = Self.location(first,key,index)
            for node in nodes {
                if node.tag == "del" || node.tag == "moveFrom" { item.deleted += Self.plain(node) }
                if node.tag == "ins" || node.tag == "moveTo" { item.inserted += Self.plain(node) }
            }
            if blocked { item.limitation = "移动、结构或格式修订，请在 Word 中处理。" }
            else { targets[key] = nodes }
            items.append(item)
        }
        func visit(_ node: XMLElement) {
            if node.tag != "p" {
                if Self.complex.contains(node.tag) || ["ins","del"].contains(node.tag) { record([node], nil, blocked:true) }
                for child in node.elements { visit(child) }
                return
            }
            let i = paragraphs.count
            paragraphs.append(node)
            if let single = Self.wholeChange(node) {
                record([single],i)
                if Self.plain(single).isEmpty {
                    if single.tag == "ins" { items[items.count-1].inserted = "空段落" }
                    else { items[items.count-1].deleted = "空段落" }
                }
                return
            }
            var offset = 0
            let children = node.elements
            var n = 0
            while n < children.count {
                let child = children[n]
                n += 1
                if ["ins","del"].contains(child.tag) {
                    var group = [child]
                    if n < children.count, child.tag == "del", children[n].tag == "ins",
                       child.attributeValue("author") == children[n].attributeValue("author"),
                       child.attributeValue("date") == children[n].attributeValue("date"),
                       Self.simpleChange(children[n]) { group.append(children[n]); n += 1 }
                    record(group,i,blocked:hasStructuralChange(node) || !group.allSatisfy(Self.simpleChange))
                    for c in group where c.tag == "ins" { offset += Self.plain(c).utf16.count }
                } else if child.tag == "r" {
                    if let id = child.child("commentReference")?.attributeValue("id"), locations[id] == nil { locations[id] = i }
                    offset += WordDocument.contents(of:child).utf16.count
                } else if let id = child.attributeValue("id") {
                    if child.tag == "commentRangeStart" { anchors[id] = (i,offset); locations[id] = i }
                    if child.tag == "commentRangeEnd", let (s,start) = anchors[id], s == i, offset > start {
                        marks.append(["i":i,"start":start,"end":offset])
                    }
                }
                func inspect(_ elem: XMLElement) {
                    if Self.complex.contains(elem.tag) || ["ins","del"].contains(elem.tag) { record([elem], i, blocked:true); return }
                    for nested in elem.elements { inspect(nested) }
                }
                if !["ins","del"].contains(child.tag) { inspect(child) }
            }
        }
        visit(doc.body)
        let comments = loaded["comments"]?.rootElement()?.namedChildren("comment") ?? []
        var byParagraph: [String:String] = [:], parents: [String:String] = [:]
        for c in comments {
            if let para = c.namedChildren("p").last?.attributeValue("paraId"), let id = c.attributeValue("id") { byParagraph[para] = id }
        }
        for ex in loaded["commentsExtended"]?.rootElement()?.namedChildren("commentEx") ?? [] {
            if let child = ex.attributeValue("paraId").flatMap({byParagraph[$0]}),
               let parent = ex.attributeValue("paraIdParent").flatMap({byParagraph[$0]}) {
                parents[child] = parent
            }
        }
        for c in comments {
            guard let id = c.attributeValue("id") else { continue }
            var root = id, seen = Set<String>()
            while let p = parents[root], seen.insert(root).inserted { root = p }
            var item = Self.location(c,"c"+id,locations[root] ?? locations[id])
            item.note = c.namedChildren("p").map(Self.plain).joined(separator:"\n")
            item.commentID = id; item.parentID = parents[id]
            items.append(item)
        }
    }

    func decide(_ item: ReviewItem, accept: Bool) throws {
        guard let group = targets[item.id], items.contains(where: { $0.id == item.id && $0.deleted == item.deleted && $0.inserted == item.inserted }),
              let paragraph = group.first?.parent as? XMLElement, group.allSatisfy({ $0.parent === paragraph }) else { throw Self.unsupported }
        if let whole = Self.wholeChange(paragraph) {
            if accept == (whole.tag == "del") { paragraph.detach(); refresh(); return }
            paragraph.child("pPr")?.child("rPr")?.child(whole.tag)?.detach()
        }
        for change in group {
            if accept == (change.tag == "ins") {
                for run in change.elements {
                    if change.tag == "del" {
                        for text in run.namedChildren("delText") { text.name = run.newChild("t").name }
                    }
                    run.detach()
                    paragraph.insertChild(run, at: change.index)
                }
            }
            change.detach()
        }
        refresh()
    }

    func wrap(_ runs: [XMLElement], in p: XMLElement, deleting: Bool, date: String) -> XMLElement {
        let change = p.newChild(deleting ? "del" : "ins")
        let id = String(nextID); nextID += 1
        own.insert(id)
        change.setAttr("w:id",id)
        change.setAttr("w:author",author)
        change.setAttr("w:date",date)
        for run in runs {
            if deleting { for node in run.namedChildren("t") { node.name = p.newChild("delText").name } }
            change.addChild(run)
        }
        return change
    }

    // Positions count the final text only. Deletions and anchors are zero
    // width. Preflight the entire edit before splitting styled runs.
    private func spans(_ p: XMLElement, _ range: NSRange, commenting: Bool = false) throws -> [(XMLElement,NSRange)] {
        var offset = 0, list: [(XMLElement,NSRange)] = []
        for node in p.elements {
            guard ["pPr","bookmarkStart","bookmarkEnd","proofErr","commentRangeStart","commentRangeEnd","ins","del","r"].contains(node.tag) else { throw Self.unsupported }
            if ["ins","del"].contains(node.tag) && !Self.simpleChange(node) { throw Self.unsupported }
            if node.tag != "r" && node.tag != "ins" { continue }
            if Self.isCommentMark(node) { continue }
            let text = node.tag == "ins" ? Self.plain(node) : WordDocument.contents(of:node)
            let span = NSRange(location:offset,length:text.utf16.count)
            if node.tag == "ins" {
                let overlap = NSIntersectionRange(span,range)
                let cuts = [range.location,NSMaxRange(range)].contains { $0 > offset && $0 < NSMaxRange(span) }
                if (cuts || (overlap.length > 0 && !commenting)) &&
                    !(tracking && !commenting && node.attributeValue("author") == author && own.contains(node.attributeValue("id") ?? "")) {
                    throw OfficeError("请先接受或拒绝这条已有修订，再修改其中的文字。")
                }
            }
            offset += span.length
            if span.length > 0 { list.append((node,span)) }
        }
        guard range.location >= 0, NSMaxRange(range) <= offset, Range(range,in:Self.visible(p)) != nil else { throw Self.unsupported }
        return list
    }

    private func split(_ p: XMLElement, at pos: Int) {
        var offset = 0
        for node in p.elements where node.tag == "r" || node.tag == "ins" {
            let runs = node.tag == "r" ? [node] : node.namedChildren("r")
            let length = runs.reduce(0) { $0 + WordDocument.contents(of:$1).utf16.count }
            defer { offset += length }
            if pos <= offset || pos >= offset+length { continue }
            let left = pos-offset
            var n = 0, trailing: [XMLElement] = []
            for run in runs {
                let value = WordDocument.contents(of:run) as NSString
                if n >= left { run.detach(); trailing.append(run) }
                else if n+value.length > left {
                    let tail = run.copy() as! XMLElement
                    WordDocument.setContents(value.substring(from:left-n),in:tail)
                    WordDocument.setContents(value.substring(to:left-n),in:run)
                    trailing.append(tail)
                }
                n += value.length
            }
            let tail = node.tag == "r" ? trailing[0] : wrap(trailing,in:p,deleting:false,date:node.attributeValue("date") ?? Self.stamp.string(from:Date()))
            p.insertChild(tail,at:node.index+1)
            return
        }
    }

    func edit(_ p: XMLElement, range: NSRange, text: String) throws {
        if tracking { try checkNamespace() }
        if let run = newParagraphRun(p) {
            let old = WordDocument.contents(of:run)
            guard let slice = Range(range,in:old) else { throw Self.unsupported }
            WordDocument.setContents(old.replacingCharacters(in:slice,with:text),in:run)
            return
        }
        let before = try spans(p,range)
        if text == (Self.visible(p) as NSString).substring(with:range) { return }
        let start = range.location, end = NSMaxRange(range)
        let stamp = Self.stamp.string(from:Date())
        let previousRun = before.last { NSMaxRange($0.1) == start }?.0
        let sample = (range.length == 0 && previousRun?.tag == "ins" ? previousRun : nil)
            ?? before.first { NSMaxRange($0.1) > start }?.0 ?? before.last?.0
        let addition = p.newChild("r")
        if let style = (sample?.child("r") ?? sample)?.child("rPr") { addition.addChild(style.copy() as! XMLElement) }
        WordDocument.setContents(text,in:addition)
        split(p,at:end); split(p,at:start)
        let list = try spans(p,range)
        let selected = list.filter { NSIntersectionRange($0.1,range).length > 0 }
        var anchor: XMLElement?
        if let first = selected.first?.0 { anchor = first }
        else if let previous = list.last(where: { NSMaxRange($0.1) == start })?.0 {
            anchor = p.elements.first { $0.index > previous.index }
        } else { anchor = list.first?.0 }
        let marker = p.newChild("r")
        p.insert(marker,before:anchor)
        var deletion: XMLElement?
        for (node,_) in selected {
            let at = node.index
            node.detach()
            if tracking && node.tag == "r" {
                if let prior = deletion, prior.index+1 == at || (prior.index+1 == marker.index && marker.index+1 == at) {
                    for t in node.namedChildren("t") { t.name = p.newChild("delText").name }
                    prior.addChild(node)
                } else {
                    let del = wrap([node],in:p,deleting:true,date:stamp)
                    p.insertChild(del,at:at)
                    if at == marker.index+1 { marker.detach(); p.insertChild(marker,at:del.index+1) }
                    deletion = del
                }
            }
        }
        if !text.isEmpty {
            let previous = p.elements.last { $0.index < marker.index }
            if tracking, let prev = previous, prev.tag == "ins", prev.attributeValue("author") == author,
               own.contains(prev.attributeValue("id") ?? ""), let last = prev.elements.last,
               last.child("rPr")?.xmlString == addition.child("rPr")?.xmlString {
                WordDocument.setContents(WordDocument.contents(of:last)+text, in:last)
            } else {
                p.insert(tracking ? wrap([addition],in:p,deleting:false,date:stamp) : addition,before:marker)
            }
        }
        marker.detach()
    }

    private func paraID(_ p: XMLElement) -> String {
        if let id = p.attributeValue("paraId") { return id }
        let id = String(format:"%08X",Int.random(in:1...0x7ffffffe))
        if p.resolveNamespace(forName:"w14:paraId") == nil {
            p.addNamespace(XMLNode.namespace(withName:"w14",stringValue:Self.w14) as! XMLNode)
        }
        p.setAttr("w14:paraId",id)
        return id
    }

    func comment(_ text: String, range: NSRange? = nil, replyingTo parent: String? = nil) throws {
        guard let doc = owner, !text.trimmingCharacters(in:.whitespacesAndNewlines).isEmpty,
              text.utf16.count <= 16384, !text.unicodeScalars.contains(where: { $0.value < 32 && ![9,10,13].contains($0.value) }) else {
            throw OfficeError("请输入有效批注内容，最多 16,384 个字符。")
        }
        try checkNamespace()
        var anchor: (XMLElement,NSRange)?
        if parent == nil {
            guard let range, range.length > 0, let line = doc.cursorPage().lines.first(where: {
                $0.editable && range.location >= $0.range.location && NSMaxRange(range) <= NSMaxRange($0.range)
            }) else { throw OfficeError("请先选中同一段内的正文。") }
            guard Self.wholeChange(line.paragraph) == nil else {
                throw OfficeError("请先处理整段修订，再在该段中插入批注。")
            }
            let local = NSRange(location:range.location-line.range.location,length:range.length)
            _ = try spans(line.paragraph,local,commenting:true)
            anchor = (line.paragraph,local)
        }
        var parentRef: XMLElement?
        if let parent {
            // Word correlates threads by paragraph ID. Consumers also need
            // a real commentReference for each reply in the document story.
            var candidate: String? = parent
            var seen = Set<String>()
            while let id = candidate, seen.insert(id).inserted {
                if let index = items.first(where: { $0.commentID == id })?.paragraph,
                   paragraphs.indices.contains(index),
                   let ref = paragraphs[index].elements.first(where: { $0.child("commentReference")?.attributeValue("id") == id }) {
                    parentRef = ref; break
                }
                if let ref = paragraphs.lazy.compactMap({ p in
                    p.elements.first { $0.child("commentReference")?.attributeValue("id") == id }
                }).first { parentRef = ref; break }
                candidate = items.first(where: { $0.commentID == id })?.parentID
            }
            guard parentRef != nil else { throw OfficeError("找不到原批注在正文中的位置，暂无法回复。") }
        }
        let root = try part("comments")
        var id = 0
        let existing = root.namedChildren("comment")
        let used = Set(existing.compactMap { $0.attributeValue("id") })
        while used.contains(String(id)) { id += 1 }
        let key = String(id)
        if root.resolveNamespace(forName:"w:id") == nil {
            root.addNamespace(XMLNode.namespace(withName:"w",stringValue:Self.w) as! XMLNode)
        }
        let note = root.newChild("comment")
        note.setAttr("w:id",key); note.setAttr("w:author",author)
        note.setAttr("w:date",Self.stamp.string(from:Date()))
        for (i,str) in text.components(separatedBy:"\n").enumerated() {
            let p = root.newChild("p")
            if i == 0 {
                let ref = root.newChild("r")
                ref.addChild(root.newChild("annotationRef")); p.addChild(ref)
            }
            let run = root.newChild("r")
            WordDocument.setContents(str,in:run)
            p.addChild(run); note.addChild(p)
        }
        if parent != nil || loaded["commentsExtended"] != nil {
            let ext = try part("commentsExtended")
            if ext.resolveNamespace(forName:"w15:paraId") == nil {
                ext.addNamespace(XMLNode.namespace(withName:"w15",stringValue:Self.w15) as! XMLNode)
            }
            var parentKey: String?
            if let parent {
                guard let original = existing.first(where: { $0.attributeValue("id") == parent }),
                      let p = original.namedChildren("p").last else { throw Self.unsupported }
                parentKey = paraID(p)
            }
            for c in existing + [note] {
                guard let p = c.namedChildren("p").last else { continue }
                let pid = paraID(p)
                if ext.elements.contains(where: { $0.attributeValue("paraId") == pid }) { continue }
                let record = ext.newChild("commentEx")
                record.setAttr("w15:paraId",pid)
                if c === note, let parentKey { record.setAttr("w15:paraIdParent",parentKey) }
                record.setAttr("w15:done","0")
                ext.addChild(record)
            }
        }
        if let (p,r) = anchor {
            split(p,at:NSMaxRange(r)); split(p,at:r.location)
            let members = try spans(p,r,commenting:true).filter { NSIntersectionRange($0.1,r).length > 0 }
            guard let first = members.first?.0, let last = members.last?.0 else { throw Self.unsupported }
            func mark(_ name: String) -> XMLElement {
                let e = p.newChild(name); e.setAttr("w:id",key); return e
            }
            let preceding = p.elements.last { $0.index < first.index }
            let paired = first.tag == "ins" && preceding?.tag == "del" &&
                preceding?.attributeValue("author") == first.attributeValue("author") &&
                preceding?.attributeValue("date") == first.attributeValue("date")
            p.insert(mark("commentRangeStart"),before:paired ? preceding : first)
            p.insertChild(mark("commentRangeEnd"),at:last.index+1)
            let ref = p.newChild("r")
            ref.addChild(mark("commentReference")); p.insertChild(ref,at:last.index+2)
        }
        if let parentRef, let p = parentRef.parent as? XMLElement {
            let run = p.newChild("r"), ref = p.newChild("commentReference")
            ref.setAttr("w:id",key)
            run.addChild(ref)
            p.insertChild(run,at:parentRef.index+1)
        }
        root.addChild(note)
        refresh()
    }
}
