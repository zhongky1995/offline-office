import AppKit
import Foundation
import PDFKit

enum LibreOffice {
    enum PreviewFormat {
        case slides, word, sheets

        var exportFilter: String {
            switch self {
            case .slides:
                return #"pdf:impress_pdf_Export:{"ExportHiddenSlides":{"type":"boolean","value":"true"},"UseLosslessCompression":{"type":"boolean","value":"true"},"ReduceImageResolution":{"type":"boolean","value":"false"}}"#
            case .sheets:
                return #"pdf:calc_pdf_Export:{"SinglePageSheets":{"type":"boolean","value":"true"},"UseLosslessCompression":{"type":"boolean","value":"true"},"ReduceImageResolution":{"type":"boolean","value":"false"}}"#
            case .word:
                return #"pdf:writer_pdf_Export:{"UseLosslessCompression":{"type":"boolean","value":"true"},"ReduceImageResolution":{"type":"boolean","value":"false"},"ExportBookmarks":{"type":"boolean","value":"true"}}"#
            }
        }
    }

    static var application: URL? {
        let paths = ["/Applications/LibreOffice.app",
                     FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications/LibreOffice.app").path]
        return paths.first(where: { FileManager.default.fileExists(atPath: $0) }).map { URL(fileURLWithPath: $0) }
            ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: "org.libreoffice.script")
    }

    static func render(_ source: URL, as format: PreviewFormat, using application: URL, draft: [String: Data] = [:]) throws -> Data {
        let manager = FileManager.default
        let workspace = manager.temporaryDirectory.appendingPathComponent("offline-office-preview-\(UUID().uuidString)", isDirectory: true)
        try manager.createDirectory(at: workspace, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: workspace) }
        let input: URL
        if draft.isEmpty {
            input = source
        } else {
            let folder = workspace.appendingPathComponent("draft", isDirectory: true)
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            input = folder.appendingPathComponent(source.lastPathComponent)
            try manager.copyItem(at: source, to: input)
            try OfficePackage.updateArchive(input, parts: draft)
        }
        let profile = workspace.appendingPathComponent("profile", isDirectory: true)
        let user = profile.appendingPathComponent("user", isDirectory: true)
        try manager.createDirectory(at: user, withIntermediateDirectories: true)
        let settings = """
            <?xml version="1.0" encoding="UTF-8"?>
            <oor:items xmlns:oor="http://openoffice.org/2001/registry">
              <item oor:path="/org.openoffice.Office.Common/Security/Scripting">
                <prop oor:name="MacroSecurityLevel" oor:op="fuse"><value>3</value></prop>
              </item>
            </oor:items>
            """
        try Data(settings.utf8).write(to: user.appendingPathComponent("registrymodifications.xcu"))
        // A private profile keeps preview generation independent of the editor already running.
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/sandbox-exec")
        process.arguments = [
            "-p", "(version 1) (allow default) (deny network-outbound (remote ip \"*:*\"))",
            application.appendingPathComponent("Contents/MacOS/soffice").path,
            "-env:UserInstallation=\(profile.absoluteString)",
            "--headless", "--nologo", "--norestore", "--convert-to",
            format.exportFilter,
            "--outdir", workspace.path, input.path
        ]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = FileHandle.nullDevice
        try process.run()
        let timeout = DispatchWorkItem {
            if process.isRunning { process.terminate() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 35, execute: timeout)
        process.waitUntilExit()
        timeout.cancel()
        let result = workspace.appendingPathComponent(source.deletingPathExtension().lastPathComponent + ".pdf")
        guard process.terminationStatus == 0, manager.fileExists(atPath: result.path) else {
            throw OfficeError("无法生成版面预览，请尝试在 LibreOffice 中打开。")
        }
        return try Data(contentsOf: result)
    }
}

final class LocalPDF {
    let url: URL
    let document: PDFDocument
    private var version: FileVersion
    private let hasSignatureField: Bool

    init(_ url: URL) throws {
        self.url = url
        version = try FileVersion(url)
        guard let document = PDFDocument(data: try Data(contentsOf: url)), !document.isLocked, document.pageCount > 0 else {
            throw OfficeError("无法打开 PDF。加密或需要密码的 PDF 请先在预览中打开。")
        }
        self.document = document
        hasSignatureField = (0..<document.pageCount).contains { index in
            document.page(at: index)?.annotations.contains { $0.widgetFieldType == .signature } == true
        }
    }

    var canComment: Bool { document.allowsCommenting && !document.isEncrypted && !hasSignatureField }
    var canAssemble: Bool { document.allowsDocumentAssembly && !document.isEncrypted && !hasSignatureField }

    func addHighlight(_ selection: PDFSelection) throws {
        guard canComment else { throw OfficeError("该 PDF 的批注受限。") }
        var added = false
        for line in selection.selectionsByLine() {
            for page in line.pages where page.document === document {
                let bounds = line.bounds(for: page)
                guard !bounds.isEmpty, !bounds.isNull else { continue }
                let annotation = PDFAnnotation(bounds: bounds, forType: .highlight, withProperties: nil)
                annotation.color = NSColor.systemYellow.withAlphaComponent(0.48)
                page.addAnnotation(annotation)
                added = true
            }
        }
        guard added else { throw OfficeError("请先在 PDF 中选择要高亮的文字。") }
    }

    func addNote(_ contents: String, page: PDFPage) throws {
        guard canComment, page.document === document else { throw OfficeError("该 PDF 的批注受限。") }
        let crop = page.bounds(for: .cropBox)
        let existing = page.annotations.filter { $0.type == "Text" }.count
        let offset = CGFloat(existing % 10) * 22
        let bounds = CGRect(x: crop.minX + 14 + offset, y: crop.maxY - 36, width: 20, height: 20)
        let annotation = PDFAnnotation(bounds: bounds, forType: .text, withProperties: nil)
        annotation.iconType = .note
        annotation.contents = contents
        annotation.color = .systemYellow
        page.addAnnotation(annotation)
    }

    func merge(_ urls: [URL]) throws {
        guard canAssemble else { throw OfficeError("该 PDF 的页面编辑受限。") }
        var insertions: [PDFPage] = []
        for url in urls {
            let input = try LocalPDF(url)
            guard input.canAssemble else { throw OfficeError("“\(url.lastPathComponent)”的页面复制受限。") }
            for index in 0..<input.document.pageCount {
                guard let page = input.document.page(at: index)?.copy() as? PDFPage else {
                    throw OfficeError("无法复制“\(url.lastPathComponent)”的第 \(index + 1) 页。")
                }
                insertions.append(page)
            }
        }
        for page in insertions { document.insert(page, at: document.pageCount) }
    }

    func save() throws {
        guard let data = document.dataRepresentation(),
              let written = PDFDocument(data: data), written.pageCount == document.pageCount else {
            throw OfficeError("无法生成有效的 PDF，原文件仍完整保留。")
        }
        version = try replaceOriginal(url, expected: version) { draft in
            try data.write(to: draft)
        }
    }
}
