import Foundation
import JavaScriptCore
import Darwin

enum LegacyOffice: String {
    case excel = "xlsx"
    case word = "docx"

    init?(_ source: URL) {
        switch source.pathExtension.lowercased() {
        case "xls", "xlt": self = .excel
        case "doc", "dot": self = .word
        default: return nil
        }
    }

    var warning: String {
        switch self {
        case .excel: return "保留原件。请核对复杂公式和样式，图表、图片和宏可能丢失。"
        case .word: return "保留原件。请核对分页、图片和表格。旧版批注和修订可能丢失。"
        }
    }

    // Stage the conversion beside the requested file and check it with the actual
    // editor. RENAME_EXCL also protects a file created while the import is running.
    func createCopy(of source: URL, at destination: URL) throws {
        let fm = FileManager.default
        guard LegacyOffice(source) == self, destination.pathExtension.lowercased() == rawValue,
              !fm.fileExists(atPath: destination.path) else {
            throw OfficeError("请选择未使用的 .\(rawValue) 文件名。原文件和已有副本均不会被覆盖。")
        }
        let original = try FileVersion(source)
        let data: Data
        switch self {
        case .excel: data = try Self.convertSpreadsheet(source)
        case .word: data = try OfficeLayout.Input.legacyWord(source)
        }
        let temp = destination.deletingLastPathComponent()
            .appendingPathComponent(".coffice-\(UUID().uuidString).\(rawValue)")
        try data.write(to: temp, options: .withoutOverwriting)
        defer { try? fm.removeItem(at: temp) }
        switch self {
        case .excel: _ = try Workbook(temp).worksheet(0)
        case .word: _ = try WordDocument(temp)
        }
        guard try FileVersion(source) == original else { throw OfficeError("原文件已改变，请重新打开后再转换。") }
        guard renamex_np(temp.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
            throw OfficeError("无法保存副本，请检查文件名或目录写入权限。")
        }
    }

    static func spreadsheetContext() throws -> JSContext {
        guard let script = Bundle.main.url(forResource: "xlsx.full.min.js", withExtension: "gz", subdirectory: "LegacyExcel"),
              let code = String(data: try localCommand("/usr/bin/gzip", ["-dc", script.path], limit: 2_000_000), encoding: .utf8),
              let context = JSContext() else { throw OfficeError("未能加载旧版 Excel 导入组件。") }
        // Bare JavaScriptCore, without a browser, filesystem or networking bridge.
        context.evaluateScript(code)
        guard context.exception == nil else { throw OfficeError("无法初始化旧版 Excel 导入组件。") }
        return context
    }

    private static func convertSpreadsheet(_ url: URL) throws -> Data {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let limit = 32 * 1024 * 1024
        guard let bytes = try file.read(upToCount: limit + 1), bytes.count <= limit else {
            throw OfficeError("仅支持转换 32 MB 以内的非空 XLS 文件。")
        }
        // Avoid silently importing an arbitrary renamed binary as a one-column CSV.
        let compound = bytes.starts(with: [0xD0,0xCF,0x11,0xE0,0xA1,0xB1,0x1A,0xE1])
        let biff = bytes.count >= 8 && bytes[0] == 9 && [0,2,4,8].contains(bytes[1])
        guard compound || biff else { throw OfficeError("未识别为旧版 Excel 二进制工作簿。请检查实际格式。") }
        let context = try spreadsheetContext()
        context.setObject(bytes.base64EncodedString(), forKeyedSubscript: "input" as NSString)
        let result = context.evaluateScript("""
            (function () {
                const book = XLSX.read(input, {type: 'base64', cellFormula: true, cellNF: true,
                    cellStyles: true, cellHTML: false, cellText: false, bookVBA: false});
                if (!book.SheetNames.length) return null;
                let area = 0;
                for (const name of book.SheetNames) {
                    const sheet = book.Sheets[name];
                    if (!sheet || sheet['!type']) return null;
                    if (!sheet['!ref']) continue;
                    const range = XLSX.utils.decode_range(sheet['!ref']);
                    area += (range.e.r - range.s.r + 1) * (range.e.c - range.s.c + 1);
                    if (area > 10000000) return null;
                }
                return XLSX.write(book, {type: 'base64', bookType: 'xlsx', compression: true});
            })()
            """)
        guard context.exception == nil, let result, result.isString,
              let encoded = result.toString(), let output = Data(base64Encoded: encoded) else {
            throw OfficeError("无法转换此工作簿。请检查是否加密、损坏、含特殊工作表或范围过大。原件未修改。")
        }
        return output
    }
}
