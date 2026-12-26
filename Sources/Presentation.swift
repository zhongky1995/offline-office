import Foundation
import ImageIO
import UniformTypeIdentifiers

struct SlideImage {
    let data: Data
    let fileExtension: String
    let contentType: String

    init(_ url: URL) throws {
        let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard size > 0, size <= 32 * 1024 * 1024,
              let source = CGImageSourceCreateWithURL(url as CFURL, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0, Double(width) * Double(height) < 80_000_000,
              let kind = CGImageSourceGetType(source) else {
            throw OfficeError("请选用可读取的图片，文件大小上限为 32 MB。")
        }
        let orientation = properties[kCGImagePropertyOrientation] as? Int ?? 1
        let type = kind as String
        if orientation == 1, type == UTType.jpeg.identifier || type == UTType.png.identifier {
            let jpg = type == UTType.jpeg.identifier
            data = try Data(contentsOf: url)
            fileExtension = jpg ? "jpg" : "png"
            contentType = jpg ? "image/jpeg" : "image/png"
        } else {
            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: 4096
            ]
            let buffer = NSMutableData()
            guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary),
                  let output = CGImageDestinationCreateWithData(buffer, UTType.png.identifier as CFString, 1, nil) else {
                throw OfficeError("无法转换该图片。")
            }
            CGImageDestinationAddImage(output, image, nil)
            guard CGImageDestinationFinalize(output), buffer.length <= 32 * 1024 * 1024 else {
                throw OfficeError("转换后的图片过大，请用尺寸更小的图片。")
            }
            data = buffer as Data
            fileExtension = "png"
            contentType = "image/png"
        }
    }
}

final class Presentation {
    let package: OfficePackage
    private(set) var paths: [String]
    private let mainPath: String
    private let main: XMLDocument
    private let slideList: XMLElement
    private var slideIDs: [XMLElement]
    private var loaded: [String: Slide] = [:]
    private var relationParts: [String: XMLDocument] = [:]
    private var changed: Set<String> = []
    private var orderChanged = false
    private var contentTypes: XMLDocument?
    private var newMedia: [String: Data] = [:]
    private var pendingImages: [String: (id: String, mediaPath: String)] = [:]

    convenience init(_ url: URL) throws { try self.init(package: OfficePackage(url)) }

    init(package archive: OfficePackage) throws {
        package = archive
        mainPath = try package.mainPart(type: "ppt")
        main = try package.xml(mainPath)
        let relationships = try package.relationships(for: mainPath)
        guard let list = main.rootElement()?.child("sldIdLst") else {
            throw OfficeError("演示文稿缺少幻灯片列表。")
        }
        slideList = list
        slideIDs = list.namedChildren("sldId")
        paths = slideIDs.compactMap {
            guard let id = $0.relationshipID, let relation = relationships[id], relation.type.hasSuffix("/slide") else { return nil }
            return relation.path
        }
        guard !paths.isEmpty, paths.count == slideIDs.count else {
            throw OfficeError("演示文稿中包含无法打开的幻灯片。")
        }
    }

    func slide(_ index: Int) throws -> Slide {
        let path = paths[index]
        if let slide = loaded[path] { return slide }
        let slide = Slide(try package.xml(path))
        loaded[path] = slide
        return slide
    }

    func search(_ query: String, in index: Int, limit: Int) throws -> [DocumentSearchHit] {
        try slide(index).matchingText(query, limit: limit).map { text, run in
            DocumentSearchHit(location: .slide(index: index, run: run),
                              description: "第 \(index + 1) 张幻灯片",
                              excerpt: DocumentSearchHit.excerpt(in: text, matching: query))
        }
    }

    func edit(slide index: Int, run: Int, text: String) throws {
        guard !package.signed else { throw OfficeError("该演示文稿带有数字签名。") }
        guard !text.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 }) else {
            throw OfficeError("请逐段编辑，暂不支持插入换行。")
        }
        try slide(index).runs[run].node.setText(text)
        changed.insert(paths[index])
    }

    func move(from index: Int, to destination: Int) throws {
        guard !package.signed else { throw OfficeError("该演示文稿带有数字签名。") }
        guard paths.indices.contains(index), paths.indices.contains(destination), index != destination else { return }
        let identifiers = slideIDs.map { $0.attr("id") }
        let sectionLists = main.rootElement()?.child("extLst")?.elements.flatMap { extensionNode in
            extensionNode.namedChildren("sectionLst").flatMap { $0.namedChildren("section").compactMap { $0.child("sldIdLst") } }
        } ?? []
        if !sectionLists.isEmpty {
            let sourceSection = sectionLists.first { list in
                list.namedChildren("sldId").contains { $0.attr("id") == identifiers[index] }
            }
            let targetSection = sectionLists.first { list in
                list.namedChildren("sldId").contains { $0.attr("id") == identifiers[destination] }
            }
            guard let sourceSection, sourceSection === targetSection,
                  let source = sourceSection.namedChildren("sldId").first(where: { $0.attr("id") == identifiers[index] }),
                  let target = sourceSection.namedChildren("sldId").first(where: { $0.attr("id") == identifiers[destination] }) else {
                throw OfficeError("此演示文稿按节组织，请在同一个节内调整页序。")
            }
            Self.moveNode(source, relativeTo: target, before: index > destination, in: sourceSection)
        }
        Self.moveNode(slideIDs[index], relativeTo: slideIDs[destination], before: index > destination, in: slideList)
        let moved = paths.remove(at: index)
        paths.insert(moved, at: destination)
        let movedID = slideIDs.remove(at: index)
        slideIDs.insert(movedID, at: destination)
        orderChanged = true
    }

    private static func moveNode(_ item: XMLElement, relativeTo target: XMLElement, before: Bool, in list: XMLElement) {
        item.detach()
        list.insertChild(item, at: target.index + (before ? 0 : 1))
    }

    func imageData(slide index: Int, picture: Int) throws -> Data? {
        let path = paths[index]
        let image = try slide(index).pictures[picture]
        if let draft = pendingImages[path + "#" + String(picture)] { return newMedia[draft.mediaPath] }
        guard let id = image.reference.stringValue,
              let relation = try package.relationships(for: path)[id], relation.type.hasSuffix("/image") else { return nil }
        return try package.data(relation.path)
    }

    // Freeze only immutable identifiers and pending image bytes. The background
    // reader shares the thread-safe data cache, never the live XML documents.
    func prepareSlideAssets(at index: Int, inspector: Bool, queue: OperationQueue,
                            completion: @escaping ([Int: CGImage]) -> Void) {
        queue.cancelAllOperations()
        let path = paths[index]
        let refs = inspector ? loaded[path]?.pictures.prefix(30).map { $0.reference.stringValue } ?? [] : []
        let neighbors = [index+1, index-1].compactMap { paths.indices.contains($0) ? paths[$0] : nil }
        let snapshot = package.snapshot(updating: [:])
        let reader = OfficePackage(base: package, parts: snapshot.parts, removed: snapshot.removed)
        let pending = pendingImages, media = newMedia
        let work = BlockOperation()
        work.addExecutionBlock { [weak work] in
            guard let work else { return }
            for part in neighbors where !work.isCancelled {
                _ = try? reader.data(part)
            }
            guard !work.isCancelled, !refs.isEmpty else { return }
            let relations = try? reader.relationships(for: path)
            let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true, kCGImageSourceThumbnailMaxPixelSize: 144,
                kCGImageSourceShouldCacheImmediately: true]
            var images: [Int: CGImage] = [:]
            for (i, id) in refs.enumerated() {
                guard !work.isCancelled else { return }
                let bytes: Data?
                if let draft = pending[path + "#" + String(i)] {
                    bytes = media[draft.mediaPath]
                } else if let id, let relation = relations?[id], relation.type.hasSuffix("/image") {
                    bytes = try? reader.data(relation.path)
                } else { continue }
                if let bytes, let source = CGImageSourceCreateWithData(bytes as CFData, nil) {
                    images[i] = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
                }
            }
            if !work.isCancelled { completion(images) }
        }
        queue.addOperation(work)
    }

    func replaceImage(slide index: Int, picture: Int, with image: SlideImage) throws {
        guard !package.signed else { throw OfficeError("该演示文稿带有数字签名。") }
        let path = paths[index]
        let model = try slide(index)
        guard model.pictures.indices.contains(picture) else { throw OfficeError("未找到所选图片。") }
        let reference = model.pictures[picture].reference
        let relationPath = OfficePackage.relationshipPath(path)
        let relations = try relationParts[relationPath] ?? package.xml(relationPath)
        let types = try contentTypes ?? package.xml("[Content_Types].xml")
        guard let relationsRoot = relations.rootElement(), let typesRoot = types.rootElement(),
              let oldID = reference.stringValue,
              let oldRelation = relationsRoot.namedChildren("Relationship").first(where: { $0.attr("Id") == oldID }),
              let type = oldRelation.attr("Type"), type.hasSuffix("/image") else {
            throw OfficeError("该图片没有可替换的内嵌图像。")
        }
        let key = path + "#" + String(picture)
        let pending = pendingImages[key]
        let id = pending?.id ?? "rIdLocal" + UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let mediaPath = "ppt/media/LocalDocument-" + UUID().uuidString + "." + image.fileExtension
        let relative = String(repeating: "../", count: max(0, path.split(separator: "/").count - 2))
            + "media/" + String(mediaPath.split(separator: "/").last ?? "")
        let relation = pending == nil ? relationsRoot.newChild("Relationship") : oldRelation
        relation.setAttr("Id", id)
        relation.setAttr("Type", type)
        relation.setAttr("Target", relative)
        if pending == nil { relationsRoot.addChild(relation) }

        if let pending {
            newMedia.removeValue(forKey: pending.mediaPath)
            typesRoot.namedChildren("Override").first { $0.attr("PartName") == "/" + pending.mediaPath }?.detach()
        }
        if !typesRoot.namedChildren("Default").contains(where: {
            $0.attr("Extension")?.lowercased() == image.fileExtension && $0.attr("ContentType") == image.contentType
        }) {
            let override = typesRoot.newChild("Override")
            override.setAttr("PartName", "/" + mediaPath)
            override.setAttr("ContentType", image.contentType)
            typesRoot.addChild(override)
        }
        reference.stringValue = id
        newMedia[mediaPath] = image.data
        pendingImages[key] = (id, mediaPath)
        relationParts[relationPath] = relations
        contentTypes = types
        changed.insert(path)
    }

    private var updates: [String: XMLDocument] {
        var updates = relationParts
        for path in changed { updates[path] = loaded[path]?.document }
        if orderChanged { updates[mainPath] = main }
        if let contentTypes { updates["[Content_Types].xml"] = contentTypes }
        return updates
    }

    var previewSnapshot: OfficePackage.Snapshot {
        package.snapshot(updating: updates.mapValues(\.xmlData).merging(newMedia) { xml, _ in xml })
    }

    func save() throws {
        try package.save(updates, binaries: newMedia)
        changed.removeAll()
        relationParts.removeAll()
        newMedia.removeAll()
        pendingImages.removeAll()
        orderChanged = false
        contentTypes = nil
    }
}

final class Slide {
    struct Run {
        let box: Int
        let paragraph: Int
        let node: XMLElement
        var text: String { node.stringValue ?? "" }
    }

    struct Picture {
        let name: String
        let reference: XMLNode
    }

    private struct SearchParagraph {
        struct Piece {
            let node: XMLElement?
            let runIndex: Int?

            var text: String { node.map { $0.stringValue ?? "" } ?? " " }
        }

        let pieces: [Piece]
    }

    let document: XMLDocument
    let runs: [Run]
    let pictures: [Picture]
    private let searchableParagraphs: [SearchParagraph]

    init(_ document: XMLDocument) {
        self.document = document
        let shapes = document.rootElement()?.child("cSld")?.child("spTree")
        var captured: [Run] = []
        var images: [Picture] = []
        var paragraphs: [SearchParagraph] = []
        var box = 0

        func collectText(_ body: XMLElement, shapeBox: Int?) {
            for (position, paragraph) in body.namedChildren("p").enumerated() {
                var pieces: [SearchParagraph.Piece] = []
                for element in paragraph.elements {
                    if element.tag == "br" {
                        pieces.append(.init(node: nil, runIndex: nil))
                    } else if ["r", "fld"].contains(element.tag), let text = element.child("t") {
                        var runIndex: Int?
                        if let shapeBox, element.tag == "r" {
                            runIndex = captured.count
                            captured.append(Run(box: shapeBox, paragraph: position + 1, node: text))
                        }
                        pieces.append(.init(node: text, runIndex: runIndex))
                    }
                }
                if !pieces.isEmpty { paragraphs.append(SearchParagraph(pieces: pieces)) }
            }
        }

        func collectTable(_ element: XMLElement) {
            let data = element.child("graphic")?.child("graphicData")?.child("tbl")
            for row in data?.namedChildren("tr") ?? [] {
                for cell in row.namedChildren("tc") {
                    if let body = cell.child("txBody") { collectText(body, shapeBox: nil) }
                }
            }
        }

        func collect(_ tree: XMLElement) {
            for element in tree.elements {
                if element.tag == "grpSp" {
                    collect(element)
                } else if element.tag == "pic",
                          let blip = element.child("blipFill")?.child("blip"),
                          blip.attr("r:link") == nil, blip.child("extLst") == nil,
                          let reference = blip.attributes?.first(where: {
                              $0.name == "r:embed" || ($0.tag == "embed" && $0.uri?.hasSuffix("/relationships") == true)
                          }) {
                    let name = element.child("nvPicPr")?.child("cNvPr")?.attr("name")
                    images.append(Picture(name: name ?? "图片 \(images.count + 1)", reference: reference))
                } else if element.tag == "sp", let body = element.child("txBody") {
                    let hasRuns = body.namedChildren("p").contains { $0.namedChildren("r").contains { $0.child("t") != nil } }
                    if hasRuns { box += 1 }
                    collectText(body, shapeBox: hasRuns ? box : nil)
                } else if element.tag == "graphicFrame" {
                    collectTable(element)
                }
            }
        }
        if let shapes { collect(shapes) }
        runs = captured
        pictures = images
        searchableParagraphs = paragraphs
    }

    func matchingText(_ query: String, limit: Int) -> [(String, Int?)] {
        guard !query.isEmpty, limit > 0 else { return [] }
        var results: [(String, Int?)] = []
        for paragraph in searchableParagraphs {
            let pieces = paragraph.pieces.map { ($0.text, $0.runIndex) }
            let text = pieces.map(\.0).joined()
            var start = text.startIndex
            while start < text.endIndex,
                  let range = text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive],
                                         range: start..<text.endIndex) {
                let offset = text.utf16.distance(from: text.utf16.startIndex, to: range.lowerBound)
                let end = text.utf16.distance(from: text.utf16.startIndex, to: range.upperBound)
                var consumed = 0
                var hitRun: Int?
                for (piece, run) in pieces {
                    let next = consumed + piece.utf16.count
                    if consumed < end, next > offset, let run {
                        hitRun = run
                        break
                    }
                    consumed = next
                }
                results.append((text, hitRun))
                if results.count == limit { return results }
                start = range.upperBound
            }
        }
        return results
    }
}

// Page objects are keyed by the slide-local cNvPr id, never by displayed text
// or by the order of images in the archive. Geometry stays in DrawingML EMUs.
extension Slide {
    struct PageObject {
        let id: String
        let node: XMLElement
        let paragraphs: [[Int]]
        let move: Bool
        let resize: Bool
        let aspect: Bool
        let transform: XMLElement?
        let picture: Bool

        var frame: [Int]? {
            guard let origin = transform?.child("off"), let extent = transform?.child("ext"),
                  let x = origin.attr("x").flatMap(Int.init), let y = origin.attr("y").flatMap(Int.init),
                  let width = extent.attr("cx").flatMap(Int.init), let height = extent.attr("cy").flatMap(Int.init),
                  width > 0, height > 0 else { return nil }
            return [x, y, width, height]
        }
    }

    var pageObjects: [PageObject] {
        guard let tree = document.rootElement()?.child("cSld")?.child("spTree") else { return [] }
        let indexes = Dictionary(uniqueKeysWithValues: runs.enumerated().map { (ObjectIdentifier($1.node), $0) })
        var objects: [PageObject] = []
        for node in tree.elements where node.tag == "sp" || node.tag == "pic" {
            let picture = node.tag == "pic"
            let nv = node.child(picture ? "nvPicPr" : "nvSpPr")
            let transform = node.child("spPr")?.child("xfrm")
            guard let id = nv?.child("cNvPr")?.attr("id"), UInt32(id) != nil else { continue }
            let lock = nv?.child(picture ? "cNvPicPr" : "cNvSpPr")?.child(picture ? "picLocks" : "spLocks")
            func locked(_ name: String) -> Bool { ["1","true","on"].contains(lock?.attr(name) ?? "0") }
            if locked("noSelect") { continue }
            var paragraphs: [[Int]] = []
            if !picture, let body = node.child("txBody"), !locked("noTextEdit") {
                for p in body.namedChildren("p") {
                    let plain = p.elements.allSatisfy { ["pPr", "r", "endParaRPr", "extLst"].contains($0.tag) }
                    let ids = p.namedChildren("r").compactMap { run -> Int? in
                        guard let t = run.child("t") else { return nil }
                        return indexes[ObjectIdentifier(t)]
                    }
                    paragraphs.append(plain && ids.count == p.namedChildren("r").count ? ids : [])
                }
            }
            if !picture && node.child("txBody") == nil { continue }
            let aligned = ["rot", "flipH", "flipV"].allSatisfy { ["0","false"].contains(transform?.attr($0) ?? "0") }
            let direct = aligned && node.child("spPr") != nil &&
                (transform != nil || nv?.child("nvPr")?.child("ph") != nil)
            objects.append(PageObject(id: id, node: node, paragraphs: paragraphs,
                                      move: direct && !locked("noMove"), resize: direct && !locked("noResize"),
                                      aspect: locked("noChangeAspect"), transform: transform, picture: picture))
        }
        let counts = Dictionary(grouping: objects, by: \.id)
        return objects.filter { counts[$0.id]?.count == 1 }
    }

    var canvasObjects: [[String: Any]] {
        pageObjects.map { object in
            var item: [String: Any] = ["id": object.id, "picture": object.picture,
                                       "move": object.move, "resize": object.resize, "aspect": object.aspect,
                                       "paragraphs": object.paragraphs.map { ids in
                                           ids.map { ["index": $0, "text": runs[$0].text] as [String: Any] }
                                       }]
            if let frame = object.frame { item["frame"] = frame }
            else if object.transform == nil { item["placeholder"] = true }
            return item
        }
    }
}

extension Presentation {
    func setFrame(slide index: Int, id: String, from old: [Int], to next: [Int]) throws {
        guard !package.signed, paths.indices.contains(index), old.count == 4, next.count == 4,
              let object = try slide(index).pageObjects.first(where: { $0.id == id }),
              let props = object.node.child("spPr"),
              (object.frame == old || object.transform == nil),
              (object.move || next.prefix(2) == old.prefix(2)),
              (object.resize || next.suffix(2) == old.suffix(2)),
              next.allSatisfy({ (-2147483647...2147483647).contains($0) }),
              next[2] > 0, next[3] > 0 else { throw OfficeError("该对象的位置或大小不可修改。") }
        let transform: XMLElement
        if let existing = object.transform {
            transform = existing
        } else {
            // A layout placeholder may not have its own transform. Override
            // this instance only, leaving the layout and master untouched.
            let uri = "http://schemas.openxmlformats.org/drawingml/2006/main"
            transform = XMLElement(name: "a:xfrm")
            transform.addNamespace(XMLNode.namespace(withName: "a", stringValue: uri) as! XMLNode)
            transform.addChild(XMLElement(name: "a:off"))
            transform.addChild(XMLElement(name: "a:ext"))
            props.insert(transform, before: props.elements.first)
        }
        guard let off = transform.child("off"), let ext = transform.child("ext") else {
            throw OfficeError("缺少位置数据，无法调整对象。")
        }
        off.setAttr("x", String(next[0]))
        off.setAttr("y", String(next[1]))
        ext.setAttr("cx", String(next[2]))
        ext.setAttr("cy", String(next[3]))
        changed.insert(paths[index])
    }

    // Keep each run's properties, hyperlinks and surrounding XML intact.
    @discardableResult
    func type(slide index: Int, id: String, paragraph: Int, original: String,
              range: NSRange, replacement: String) throws -> Int {
        let invalid = OfficeError("该段落已变化，或包含特殊内容。请重新选择文字。")
        guard !package.signed, paths.indices.contains(index) else { throw invalid }
        let sheet = try slide(index)
        guard let object = sheet.pageObjects.first(where: { $0.id == id }),
              object.paragraphs.indices.contains(paragraph), range.location >= 0, range.length >= 0,
              range.location <= original.utf16.count, range.length <= original.utf16.count - range.location,
              !replacement.unicodeScalars.contains(where: { $0.value < 32 && $0.value != 9 }) else { throw invalid }
        let ids = object.paragraphs[paragraph]
        let strings = ids.map { sheet.runs[$0].text }
        guard !ids.isEmpty, strings.joined().utf16.elementsEqual(original.utf16) else { throw invalid }
        var offset = 0
        var active: Int?
        for (i, str) in strings.enumerated() {
            let length = str.utf16.count
            let end = offset + length
            defer { offset = end }
            let lower = max(offset, range.location), upper = min(end, NSMaxRange(range))
            let insert = range.length == 0 && active == nil && range.location >= offset &&
                (range.location < end || i == ids.count - 1)
            guard insert || lower < upper else { continue }
            let local = NSRange(location: lower - offset, length: upper - lower)
            let value = (str as NSString).replacingCharacters(in: local, with: active == nil ? replacement : "")
            sheet.runs[ids[i]].node.setText(value)
            if active == nil { active = ids[i] }
        }
        guard let active else { throw invalid }
        changed.insert(paths[index])
        return active
    }
}
