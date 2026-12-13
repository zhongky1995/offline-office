import AppKit
import Foundation
import PDFKit

final class LocalPDF {
    let url: URL
    private(set) var document: PDFDocument

    func restore(_ data: Data) throws {
        guard let value = PDFDocument(data: data), value.pageCount > 0 else { throw OfficeError("无法恢复 PDF。") }
        document = value
    }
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
