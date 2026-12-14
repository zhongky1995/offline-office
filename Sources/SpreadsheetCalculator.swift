import Foundation
import JavaScriptCore

final class SpreadsheetCalculation: Operation, @unchecked Sendable {
    typealias Updates = [String: Worksheet.Calculation]

    private let work: () throws -> Updates
    private(set) var result: Result<Updates, Error>?

    init(work: @escaping () throws -> Updates) {
        self.work = work
    }

    override func main() {
        if !isCancelled { result = Result(catching: work) }
    }
}

final class SpreadsheetCalculator {
    private let queue: OperationQueue = {
        let queue = OperationQueue()
        queue.name = "coffice Excel 重算"
        queue.maxConcurrentOperationCount = 1
        queue.qualityOfService = .userInitiated
        return queue
    }()
    private let resources: URL
    private var runtime: IronCalcRuntime?

    init(resources: URL = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources/IronCalc", isDirectory: true)) {
        self.resources = resources
    }

    func start(_ snapshot: OfficePackage.Snapshot,
               completion: @escaping (SpreadsheetCalculation) -> Void) -> SpreadsheetCalculation {
        let operation = SpreadsheetCalculation { [self] in try calculate(snapshot) }
        operation.completionBlock = { [weak operation] in
            guard let operation else { return }
            DispatchQueue.main.async { completion(operation) }
        }
        queue.addOperation(operation)
        return operation
    }

    private func calculate(_ snapshot: OfficePackage.Snapshot) throws -> SpreadsheetCalculation.Updates {
        let manager = FileManager.default
        let folder = manager.temporaryDirectory.appendingPathComponent("offline-office-calc-\(UUID().uuidString)")
        try manager.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? manager.removeItem(at: folder) }
        let input = folder.appendingPathComponent("input.xlsx")
        try snapshot.write(to: input)
        let original = try Workbook(input)
        let worksheets = try original.allSheets.map { reference -> (Workbook.Sheet, Worksheet, [CellAddress]) in
            let sheet = try original.worksheet(reference)
            return (reference, sheet, sheet.formulaCells)
        }
        guard worksheets.contains(where: { !$0.2.isEmpty }) else { return [:] }
        if original.date1904 {
            throw OfficeError("暂无法重算使用 1904 日期系统的工作簿。")
        }
        if runtime == nil { runtime = try IronCalcRuntime(resources) }
        guard let runtime else { throw OfficeError("无法加载离线计算引擎。") }
        let context = try worksheets.map { try original.calculationContext($0.0, grid: $0.1, formulas: $0.2) }
        let payload = try JSONSerialization.data(withJSONObject: context)
        let (result, issues) = try runtime.calculate(Data(contentsOf: input, options: .mappedIfSafe),
                                                      context: String(decoding: payload, as: UTF8.self),
                                                      grids: worksheets.map { $0.1 })
        let reports = Dictionary(grouping: issues, by: \.sheet)
        let output = folder.appendingPathComponent("results.xlsx")
        try result.write(to: output)
        let calculated = try Workbook(output)
        var updates: SpreadsheetCalculation.Updates = [:]
        for (reference, sheet, addresses) in worksheets where !addresses.isEmpty {
            guard let calculatedSheet = calculated.allSheets.first(where: { $0.name == reference.name }) else {
                throw OfficeError("计算结果缺少工作表“\(reference.name)”。")
            }
            updates[reference.path] = sheet.calculatedValues(from: try calculated.worksheet(calculatedSheet),
                formulas: addresses, name: reference.name, issues: reports[reference.name] ?? [])
        }
        return updates
    }
}

private final class IronCalcRuntime {
    private let js: JSContext

    init(_ resources: URL) throws {
        guard let js = JSContext() else { throw OfficeError("无法初始化 JavaScriptCore。") }
        self.js = js

        // JavaScriptCore exposes typed arrays and WASM without a web view. The generated bindings
        // also expect these two Web APIs, so use system UTF-8 conversion for just that interface.
        let encode: @convention(block) (String) -> JSValue? = { [weak js] string in
            guard let js else { return nil }
            return try? Self.makeBytes(Data(string.utf8), in: js)
        }
        let decode: @convention(block) (JSValue) -> String? = { [weak js] value in
            guard let js, let data = Self.readBytes(value, in: js) else { return nil }
            return String(data: data, encoding: .utf8)
        }
        js.setObject(encode, forKeyedSubscript: "localEncodeUTF8" as NSString)
        js.setObject(decode, forKeyedSubscript: "localDecodeUTF8" as NSString)
        try evaluate("""
        class TextEncoder { encode(text) { return localEncodeUTF8(text); } }
        class TextDecoder {
            decode(bytes) {
                if (bytes === undefined) return "";
                const text = localDecodeUTF8(bytes);
                if (text == null) throw new TypeError("Invalid UTF-8 in calculation engine");
                return text;
            }
        }
        """)

        // These two bundled files are unchanged from the pinned wasm-bindgen distribution.
        // Load the ES module as a script for JSContext and pass WASM bytes without a URL or fetch.
        let snippet = try String(contentsOf: resources.appendingPathComponent("snippets/ironcalc_base-2500202885b2b58f/inline0.js"),
                                 encoding: .utf8)
        try evaluate(Self.script(from: snippet) + "\nconst import1 = {ic_tz_parts, ic_tz_validate, ic_tz_all};")
        let binding = try String(contentsOf: resources.appendingPathComponent("wasm.js"), encoding: .utf8)
        try evaluate(Self.script(from: binding).replacingOccurrences(of: "import.meta.url", with: "undefined"))
        try evaluate(String(contentsOf: resources.appendingPathComponent("calculate.js"), encoding: .utf8))
        let module = try Data(contentsOf: resources.appendingPathComponent("wasm_bg.wasm"))
        _ = try call("loadCalculationModule", [Self.makeBytes(module, in: js)])
    }

    func calculate(_ workbook: Data, context: String, grids: [Worksheet]) throws -> (Data, [FormulaIssue]) {
        // Read original decimal literals on demand. IronCalc's display strings
        // can be rounded and duplicating every sheet in JSON is expensive.
        let literal: @convention(block) (Int32, Int32, Int32) -> String = { index, row, column in
            guard grids.indices.contains(Int(index)) else { return "?" }
            return grids[Int(index)].display(CellAddress(row: Int(row), column: Int(column)))
        }
        let result = try call("calculateWorkbook", [Self.makeBytes(workbook, in: js), context,
                                                      TimeZone.current.identifier, literal])
        guard let bytes = result.forProperty("bytes"), let data = Self.readBytes(bytes, in: js), !data.isEmpty,
              let report = result.forProperty("report")?.toString() else {
            throw OfficeError("计算引擎没有返回工作簿结果。")
        }
        return (data, try JSONDecoder().decode([FormulaIssue].self, from: Data(report.utf8)))
    }

    private static func script(from module: String) -> String {
        module.components(separatedBy: "\n").compactMap { line in
            let code = line.trimmingCharacters(in: .whitespaces)
            if code.hasPrefix("import ") || code.hasPrefix("export {") { return nil }
            return code.hasPrefix("export ") ? String(code.dropFirst("export ".count)) : line
        }.joined(separator: "\n")
    }

    private func evaluate(_ source: String) throws {
        js.evaluateScript(source)
        try checkException()
    }

    private func call(_ name: String, _ arguments: [Any]) throws -> JSValue {
        let value = js.objectForKeyedSubscript(name)?.call(withArguments: arguments)
        try checkException()
        guard let value else { throw OfficeError("离线计算引擎没有响应。") }
        return value
    }

    private func checkException() throws {
        if let exception = js.exception {
            js.exception = nil
            let message = exception.forProperty("message")?.toString() ?? exception.toString() ?? "离线计算失败。"
            throw OfficeError(String(message.prefix(180)))
        }
    }

    private static func makeBytes(_ data: Data, in js: JSContext) throws -> JSValue {
        guard let ctx = js.jsGlobalContextRef,
              let object = JSObjectMakeTypedArray(ctx, kJSTypedArrayTypeUint8Array, data.count, nil) else {
            throw OfficeError("无法传输工作簿给计算引擎。")
        }
        if !data.isEmpty {
            guard let bytes = JSObjectGetTypedArrayBytesPtr(ctx, object, nil) else {
                throw OfficeError("无法传输工作簿给计算引擎。")
            }
            data.copyBytes(to: bytes.assumingMemoryBound(to: UInt8.self), count: data.count)
        }
        return JSValue(jsValueRef: object, in: js)
    }

    private static func readBytes(_ value: JSValue, in js: JSContext) -> Data? {
        guard let ctx = js.jsGlobalContextRef, let object = JSValueToObject(ctx, value.jsValueRef, nil) else { return nil }
        let count = JSObjectGetTypedArrayByteLength(ctx, object, nil)
        if count == 0 { return Data() }
        let offset = JSObjectGetTypedArrayByteOffset(ctx, object, nil)
        guard let bytes = JSObjectGetTypedArrayBytesPtr(ctx, object, nil) else { return nil }
        return Data(bytes: bytes.advanced(by: offset), count: count)
    }
}
