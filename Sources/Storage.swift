import Foundation
import CryptoKit
import Darwin

struct OfficeError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

struct FileVersion: Equatable {
    private let identifier: UInt64
    private let date: Date
    private let size: UInt64
    private let digest: SHA256.Digest

    init(_ url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.type] as? FileAttributeType == .typeRegular,
              let identifier = attributes[.systemFileNumber] as? NSNumber,
              let date = attributes[.modificationDate] as? Date,
              let size = attributes[.size] as? NSNumber else {
            throw OfficeError("请选择普通的本地文件。")
        }
        self.identifier = identifier.uint64Value
        self.date = date
        self.size = size.uint64Value
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var hash = SHA256()
        while let chunk = try file.read(upToCount: 1_048_576), !chunk.isEmpty {
            hash.update(data: chunk)
        }
        digest = hash.finalize()
    }
}

func replaceOriginal(_ url: URL, expected: FileVersion, rewrite: (URL) throws -> Void) throws -> FileVersion {
    let manager = FileManager.default
    let directory = url.deletingLastPathComponent()
        .appendingPathComponent(".offline-office-\(UUID().uuidString)", isDirectory: true)
    try manager.createDirectory(at: directory, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    defer { try? manager.removeItem(at: directory) }
    let draft = directory.appendingPathComponent(url.lastPathComponent)
    guard try FileVersion(url) == expected else {
        throw OfficeError("原文件已在其他程序中更改。请保留当前编辑，并关闭后重新打开最新版本再修改。")
    }
    try manager.copyItem(at: url, to: draft)
    try rewrite(draft)
    let version = try FileVersion(draft)
    guard try FileVersion(url) == expected else {
        throw OfficeError("保存期间原文件发生了变化，当前编辑仍保留在窗口中。")
    }
    guard rename(draft.path, url.path) == 0 else {
        throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }
    return version
}

func localCommand(_ executable: String, _ arguments: [String], directory: URL? = nil,
                  limit: Int = 32 * 1024 * 1024) throws -> Data {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: executable)
    task.arguments = arguments
    task.currentDirectoryURL = directory
    task.standardOutput = output
    task.standardError = FileHandle.nullDevice
    try task.run()
    var result = Data()
    do {
        while let chunk = try output.fileHandleForReading.read(upToCount: 64 * 1024), !chunk.isEmpty {
            guard result.count + chunk.count <= limit else {
                throw OfficeError("文件部件超出可处理大小。")
            }
            result.append(chunk)
        }
    } catch {
        if task.isRunning { task.terminate() }
        task.waitUntilExit()
        throw error
    }
    task.waitUntilExit()
    guard task.terminationStatus == 0 else {
        throw OfficeError("无法读取或写入该文件。请确认文件未加密且有读写权限。")
    }
    return result
}

final class OfficePackage {
    let url: URL
    private(set) var entries: Set<String>
    private var overlay: [String: Data] = [:]
    // Undo after saving the first comment must also remove its new package
    // parts, otherwise the deleted conversation remains in the ZIP.
    private(set) var removed: Set<String> = []
    func hasPart(_ path: String) -> Bool {
        overlay[path] != nil || (entries.contains(path) && !removed.contains(path))
    }
    private var cache: NSCache<NSString, NSData>

    private static func newCache() -> NSCache<NSString, NSData> {
        let result = NSCache<NSString, NSData>()
        result.totalCostLimit = 8 * 1024 * 1024
        return result
    }

    // Edits and history share the archive on disk, with only changed parts in memory.
    // Keep the version from open/save so a restore never bypasses conflict checks.
    init(base: OfficePackage, parts: [String: Data], removed: Set<String> = []) {
        url = base.url
        version = base.version
        cache = base.cache
        entries = base.entries
        overlay = parts
        self.removed = removed.intersection(entries).subtracting(parts.keys)
    }

    func diskData(_ path: String) throws -> Data {
        try Self.extract(path, from: url)
    }

    private var version: FileVersion

    init(_ url: URL) throws {
        self.url = url
        cache = Self.newCache()
        version = try FileVersion(url)
        let data = try localCommand("/usr/bin/unzip", ["-Z", "-1", url.path], limit: 8 * 1024 * 1024)
        guard let listing = String(data: data, encoding: .utf8) else {
            throw OfficeError("无法读取 Office 文件目录。")
        }
        let names = listing.split(separator: "\n").map(String.init)
        entries = Set(names)
        guard entries.count == names.count, entries.contains("_rels/.rels") else {
            throw OfficeError("该文件不是可编辑的 Office Open XML 文档。")
        }
    }

    var signed: Bool { entries.contains(where: { $0.lowercased().hasPrefix("_xmlsignatures/") }) }

    struct Snapshot {
        let url: URL
        let version: FileVersion
        let parts: [String: Data]
        let removed: Set<String>

        func write(to draft: URL) throws {
            guard try FileVersion(url) == version else { throw OfficeError("原文件已在其他程序中更改。") }
            try FileManager.default.copyItem(at: url, to: draft)
            guard try FileVersion(url) == version else { throw OfficeError("读取期间原文件发生了变化。") }
            try OfficePackage.updateArchive(draft, parts: parts, removed: removed)
        }
    }

    func snapshot(updating parts: [String: Data]) -> Snapshot {
        let merged = overlay.merging(parts) { _, new in new }
        return Snapshot(url: url, version: version, parts: merged, removed: removed.subtracting(merged.keys))
    }

    private static func validPart(_ path: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_./- ")
        return path == "[Content_Types].xml" || (!path.hasPrefix("/") && !path.hasPrefix("-")
            && !path.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
            && path.unicodeScalars.allSatisfy(allowed.contains))
    }

    private static func extract(_ path: String, from archive: URL) throws -> Data {
        let pattern = path == "[Content_Types].xml" ? #"\[Content_Types\].xml"# : path
        return try localCommand("/usr/bin/unzip", ["-p", archive.path, pattern])
    }

    func data(_ path: String) throws -> Data {
        guard hasPart(path), Self.validPart(path) else {
            throw OfficeError("Office 文件缺少所需部件，或使用了不受支持的部件名称。")
        }
        if let data = overlay[path] { return data }
        if let data = cache.object(forKey: path as NSString) { return data as Data }
        let data = try diskData(path)
        if data.count < 2 * 1024 * 1024 { cache.setObject(data as NSData, forKey: path as NSString, cost: data.count) }
        return data
    }

    // Foundation can replay entity offsets at the wrong byte after multibyte
    // text. Let it decode and re-escape entities instead of reusing offsets.
    static let xmlOptions: XMLNode.Options = [
        XMLNode.Options.nodePreserveAll.subtracting([.nodePreserveEntities, .nodePreserveCharacterReferences]),
        .nodeLoadExternalEntitiesNever
    ]

    func xml(_ path: String) throws -> XMLDocument {
        let document = try XMLDocument(data: data(path), options: Self.xmlOptions)
        guard document.dtd == nil, document.rootElement() != nil else {
            throw OfficeError("该 XML 部件无法安全编辑。")
        }
        return document
    }

    func mainPart(type: String) throws -> String {
        let relations = try relationships(for: "")
        guard let main = relations.values.first(where: { $0.type.hasSuffix("/officeDocument") }),
              main.path.hasPrefix(type + "/") else {
            throw OfficeError("文件内容与扩展名不匹配。")
        }
        return main.path
    }

    struct Relation {
        let path: String
        let type: String
    }

    static func relationshipPath(_ part: String) -> String {
        let segments = part.split(separator: "/").map(String.init)
        return (Array(segments.dropLast()) + ["_rels", (segments.last ?? "") + ".rels"]).joined(separator: "/")
    }

    func relationships(for part: String, optional: Bool = false) throws -> [String: Relation] {
        let folder = Array(part.split(separator: "/").dropLast().map(String.init))
        let relationPath = Self.relationshipPath(part)
        if optional && !hasPart(relationPath) { return [:] }
        let document = try xml(relationPath)
        var result: [String: Relation] = [:]
        for child in document.rootElement()?.namedChildren("Relationship") ?? [] {
            guard child.attr("TargetMode") != "External",
                  let id = child.attr("Id"), let type = child.attr("Type"),
                  let target = child.attr("Target")?.removingPercentEncoding,
                  let path = Self.resolve(target, folder: folder) else { continue }
            result[id] = Relation(path: path, type: type)
        }
        return result
    }

    private static func resolve(_ target: String, folder: [String]) -> String? {
        guard !target.contains(":"), !target.contains("#"), !target.contains("?") else { return nil }
        var parts = target.hasPrefix("/") ? [] : folder
        for part in target.split(separator: "/").map(String.init) {
            switch part {
            case ".": continue
            case "..":
                guard !parts.isEmpty else { return nil }
                parts.removeLast()
            default: parts.append(part)
            }
        }
        return parts.joined(separator: "/")
    }

    func save(_ documents: [String: XMLDocument], binaries: [String: Data] = [:]) throws {
        guard !signed else { throw OfficeError("该 Office 文件带有数字签名，仅支持阅读。") }
        let draftParts = snapshot(updating: documents.mapValues(\.xmlData).merging(binaries) { xml, _ in xml })
        let parts = draftParts.parts
        guard !parts.isEmpty else { return }
        for (path, data) in parts where path.hasSuffix(".xml") || path.hasSuffix(".rels") {
            let parser = XMLParser(data: data)
            parser.shouldResolveExternalEntities = false
            guard parser.parse(), parser.parserError == nil else {
                throw OfficeError("无法验证 \(path) 的 XML 格式，原文件未被覆盖。")
            }
        }
        version = try replaceOriginal(url, expected: version) { draft in
            try Self.updateArchive(draft, parts: parts, removed: draftParts.removed)
        }
        // A slide prefetch from the previous archive may still be finishing.
        // Keep it from inserting stale bytes into the new version's cache.
        cache = Self.newCache()
        entries.subtract(draftParts.removed)
        removed.removeAll()
        entries.formUnion(parts.keys)
        overlay.removeAll()
    }

    static func updateArchive(_ archive: URL, parts: [String: Data], removed: Set<String> = []) throws {
        if !removed.isEmpty {
            guard removed.allSatisfy({ validPart($0) && $0.hasPrefix("word/") && parts[$0] == nil }) else {
                throw OfficeError("无法安全撤销 Word 审阅部件。")
            }
            _ = try localCommand("/usr/bin/zip", ["-dq", archive.path] + removed.sorted())
        }
        guard !parts.isEmpty else { return }
        let staging = archive.deletingLastPathComponent()
            .appendingPathComponent("parts-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: staging) }
        let paths = parts.keys.sorted()
        for path in paths {
            guard validPart(path), let data = parts[path], data.count <= 32 * 1024 * 1024 else {
                throw OfficeError("保存内容超过可处理范围。")
            }
            let output = staging.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
            try data.write(to: output)
        }
        _ = try localCommand("/usr/bin/zip", ["-q", archive.path] + paths, directory: staging)
        for path in paths {
            guard try extract(path, from: archive) == parts[path] else {
                throw OfficeError("文件部件保存验证失败。")
            }
        }
    }

}

extension XMLNode {
    var tag: String { localName ?? name ?? "" }
}

extension XMLElement {
    var elements: [XMLElement] { (children ?? []).compactMap { $0 as? XMLElement } }
    func namedChildren(_ name: String) -> [XMLElement] { elements.filter { $0.tag == name } }
    func child(_ name: String) -> XMLElement? { elements.first { $0.tag == name } }
    func attr(_ name: String) -> String? { attribute(forName: name)?.stringValue }
    var relationshipID: String? {
        attr("r:id") ?? attributes?.first { $0.tag == "id" && ($0.uri?.hasSuffix("/relationships") ?? false) }?.stringValue
    }
    func setAttr(_ name: String, _ value: String) {
        if let attribute = attribute(forName: name) {
            attribute.stringValue = value
        } else {
            addAttribute(XMLNode.attribute(withName: name, stringValue: value) as! XMLNode)
        }
    }
    func newChild(_ name: String) -> XMLElement {
        let qualified = prefix.map { $0.isEmpty ? name : "\($0):\(name)" } ?? name
        return XMLElement(name: qualified)
    }
    func insert(_ element: XMLElement, before next: XMLElement?) {
        if let next { insertChild(element, at: next.index) } else { addChild(element) }
    }
    func setText(_ value: String) {
        stringValue = value
        if value != value.trimmingCharacters(in: .whitespacesAndNewlines) {
            setAttr("xml:space", "preserve")
        }
    }
}
