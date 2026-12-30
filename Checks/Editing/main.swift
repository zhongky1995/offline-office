import WebKit
import JavaScriptCore
import AppKit
import PDFKit
import SwiftUI

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let excel = dir.appendingPathComponent("样例.xlsx")
let docx = dir.appendingPathComponent("阅读样例.docx")
let w = Workspace()
func expect(_ condition: Bool, _ message: String) {
    guard condition else { print("FAILED", message, w.message, w.calculationMessage); exit(1) }
}
func cell(_ label: String) -> CellAddress { CellAddress(label)! }
func read(_ label: String) -> String { w.sheet!.display(cell(label)) }
func book(_ label: String) throws -> CellValue { try Workbook(excel).worksheet(0).value(cell(label)) }
func ready() {
    let limit = Date().addingTimeInterval(20)
    while w.calculationMessage.contains("正在") && Date() < limit { RunLoop.current.run(until: Date().addingTimeInterval(0.02)) }
    expect(!w.calculationMessage.contains("未更新"), "offline recalculation")
}
func testExplicitCalculation() throws {
    let sample = dir.appendingPathComponent("stale.xlsx")
    try FileManager.default.copyItem(at: excel, to: sample)
    let stale = try Workbook(sample)
    try stale.edit(cell("B1"), sheet: 0, text: "41", kind: .number)
    try stale.save()
    w.open(sample)
    expect(read("C1") == "24" && !w.isDirty, "open prior cache")
    w.refreshFormulas()
    expect(w.save(), "save pending manual calculation")
    let saved = try Workbook(sample).worksheet(0)
    expect(saved.display(cell("C1")) == "82" && saved.value(cell("C1")).formula == "B1*2", "manual cache persisted")
    w.undo()
    expect(read("C1") == "24" && w.isDirty, "undo refresh")
    w.undo(true)
    w.refreshFormulas()
    ready()
    expect(read("C1") == "82" && !w.isDirty, "identical cache stays clean")
    w.closeFileWithoutPrompt()
    print("Excel explicit recalculation OK")
}
try testExplicitCalculation()

func testCalculationReport() throws {
    w.open(dir.appendingPathComponent("扩展公式.xlsx"))
    w.refreshFormulas()
    ready()
    expect(w.formulaIssues.count == 3 && read("E1") == "777", "unavailable formula preserves caches")
    w.selectFormulaIssue(w.formulaIssues.first { $0.sheet == "汇总" }!)
    expect(w.index == 1 && w.address.label == "A1" && w.selectedFormulaIssue?.keep == true, "jump to dependency")
    w.selectCell(cell("B1"))
    w.draftText = "=SUM(报价表[金额])"
    w.draftKind = .formula
    w.applyDraft()
    ready()
    expect(read("B1") == "500" && w.formulaIssues.count == 3, "independent edit")
    w.closeFileWithoutPrompt()
    expect(w.formulaIssues.isEmpty, "report reset")
    print("Excel formula report navigation and isolated edits OK")
}
try testCalculationReport()

func testLegacyImport() throws {
    let source = dir.appendingPathComponent("原件.XLS")
    let output = dir.appendingPathComponent("副本.xlsx")
    let legacy = try LegacyOffice.spreadsheetContext()
    let encoded = legacy.evaluateScript("""
        const book = XLSX.utils.book_new();
        XLSX.utils.book_append_sheet(book, XLSX.utils.aoa_to_sheet([['中文',12]]), '费用');
        XLSX.utils.book_append_sheet(book, XLSX.utils.aoa_to_sheet([['另一张表']]), '附表');
        XLSX.write(book, {bookType:'biff8',type:'base64'})
        """)!.toString()!
    try Data(base64Encoded: encoded)!.write(to: source)
    let version = try FileVersion(source)
    let reader = Workspace()
    reader.open(source)
    expect(reader.legacyFormat == .excel && !reader.isDirty && !reader.canEdit, "read only legacy XLS")
    var opened: [URL] = []
    reader.openDocuments = { opened = $0 }
    reader.convertLegacy(to: output)
    waitFor { !reader.convertingLegacy }
    expect(opened == [output] && reader.legacyFormat == .excel, "copy opens separately")
    let book = try Workbook(output)
    expect(book.sheets.count == 2 && book.sheets[1].name == "附表", "XLS sheet names")
    expect(try book.worksheet(0).display(cell("A1")) == "中文", "XLS Unicode")
    try book.edit(cell("B1"), sheet: 0, text: "28", kind: .number)
    try book.save()
    expect(try Workbook(output).worksheet(0).display(cell("B1")) == "28", "save converted XLSX")
    let saved = try FileVersion(output)
    expect((try? LegacyOffice.excel.createCopy(of: source, at: output)) == nil, "refuse overwrite")
    expect(try FileVersion(output) == saved, "existing copy intact")
    expect(try FileVersion(source) == version, "XLS original intact")
    reader.closeFileWithoutPrompt()

    let doc = dir.appendingPathComponent("阅读样例.doc")
    let wordCopy = dir.appendingPathComponent("可编辑.docx")
    let old = try FileVersion(doc)
    try LegacyOffice.word.createCopy(of: doc, at: wordCopy)
    let word = try WordDocument(wordCopy)
    expect(try word.replace("Project Alpha", with: "Project Beta", all: false) == 1, "edit converted Word")
    try word.save()
    expect(try WordDocument(wordCopy).selections(matching: "Project Beta", allowMixedStyles: true).count == 1, "save converted DOCX")
    expect(try FileVersion(doc) == old, "DOC original intact")
    let invalid = dir.appendingPathComponent("损坏.xls")
    let failed = dir.appendingPathComponent("损坏.xlsx")
    try Data("invalid".utf8).write(to: invalid)
    expect((try? LegacyOffice.excel.createCopy(of: invalid, at: failed)) == nil, "reject invalid XLS")
    expect(!FileManager.default.fileExists(atPath: failed.path), "no output after failure")
    print("Legacy XLS/DOC offline import, original protection and editable copies OK")
}
try testLegacyImport()

func testDocumentWindows() throws {
    let documents = DocumentWindows()
    let a = dir.appendingPathComponent("左.xlsx")
    let b = dir.appendingPathComponent("右.xlsx")
    for url in [a, b] { try FileManager.default.copyItem(at: excel, to: url) }
    documents.showWindow()
    let first = documents.windows[0]
    let left = first.workspace
    left.requestOpen([a, b])
    expect(documents.windows.count == 2 && left.url?.lastPathComponent == a.lastPathComponent, "reuse empty window")
    let second = documents.windows.first { $0 !== first }!
    let right = second.workspace
    left.selectCell(cell("B1"))
    left.draftKind = .number
    left.draftText = "71"
    left.applyDraft()
    left.toggleFocus()
    right.selectCell(cell("B1"))
    right.draftKind = .number
    right.draftText = "31"
    let link = dir.appendingPathComponent("链接.xlsx")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
    right.requestOpen([a, link, b])
    expect(documents.windows.count == 2 && left.isDirty && right.hasDraft, "reopening keeps edits in both windows")
    expect(left.isFocused && !right.isFocused, "independent panel state")
    expect(right.save() && !right.isDirty && left.isDirty, "save just one window")
    expect(try Workbook(a).worksheet(0).display(cell("B1")) == "12", "untouched file on disk")
    expect(try Workbook(b).worksheet(0).display(cell("C1")) == "62", "second workbook recalculated")
    left.undo()
    expect(left.sheet?.display(cell("B1")) == "12" && right.sheet?.display(cell("B1")) == "31", "independent undo")
    second.performClose(nil)
    expect(documents.windows.count == 1 && documents.windows.first === first && left.canRedo, "close just one document")
    left.undo(true)
    expect(left.save(), "save after closing peer")
    expect(try Workbook(a).worksheet(0).display(cell("C1")) == "142", "first workbook recalculated")
    first.performClose(nil)
    expect(documents.windows.isEmpty, "all windows closed")
    documents.open([a])
    expect(documents.windows.count == 1 && documents.windows[0].workspace !== left, "open again without a window")
    documents.windows[0].performClose(nil)
    print("Independent document windows OK")
}
try testDocumentWindows()

func testGrid() throws {
    let sample = dir.appendingPathComponent("grid.xlsx")
    try FileManager.default.copyItem(at: excel, to: sample)
    w.open(sample)
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 694), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    win.contentView = NSHostingView(rootView: WorkspaceView(workspace: w))
    w.window = win
    func pause() {
        win.contentView!.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    }
    func findTable(_ view: NSView) -> SheetGrid.GridTable? {
        if let table = view as? SheetGrid.GridTable { return table }
        for child in view.subviews { if let table = findTable(child) { return table } }
        return nil
    }
    pause()
    guard let table = findTable(win.contentView!) else { fatalError("missing table") }
    let initial = table.enclosingScrollView!.frame.size
    w.selectCell(cell("B2"))
    w.extendSelection(to: cell("C2"))
    let selection = w.selection
    w.toggleInspector()
    pause()
    expect(!w.inspectorVisible && w.panels.toolbar && table.enclosingScrollView!.frame.width > initial.width + 240, "hide Excel inspector")
    w.toggleToolbar()
    pause()
    expect(table.enclosingScrollView!.frame.height > initial.height + 100, "hide Excel toolbars")
    w.toggleToolbar()
    w.setFullScreen(true)
    pause()
    expect(w.isFocused && !w.panels.toolbar && !w.inspectorVisible, "full screen focuses document")
    w.openFind()
    pause()
    expect(w.showFind && w.inspectorVisible, "Excel search temporarily shows results")
    w.closeFind()
    expect(!w.inspectorVisible, "search restores hidden sidebar")
    w.setFullScreen(false)
    pause()
    expect(!w.isFocused && !w.inspectorVisible && w.panels.toolbar, "restore normal layout")
    w.toggleInspector()
    w.toggleFocus()
    w.setFullScreen(true)
    w.toggleFocus()
    w.setFullScreen(false)
    expect(w.isFocused && !w.inspectorVisible && !w.panels.toolbar, "restore pre-existing focus")
    w.toggleFocus()
    pause()
    expect(table === findTable(win.contentView!) && w.selection == selection && !w.isDirty, "same grid and selection")
    expect(w.inspectorVisible && w.panels.toolbar && table.enclosingScrollView!.frame.size == initial, "restore grid size")
    print("Excel sidebar, toolbars, focus, search and full screen restoration OK")
    func mouse(_ type: NSEvent.EventType, _ col: Int, _ row: Int, _ count: Int = 1, _ grip: Bool = false, option: Bool = false) {
        guard let table = findTable(win.contentView!) else { fatalError("missing current grid") }
        let box = table.frameOfCell(atColumn: col, row: row)
        let p = table.convert(NSPoint(x: grip ? box.maxX - 4 : box.midX, y: grip ? box.maxY - 4 : box.midY), to: nil)
        let event = NSEvent.mouseEvent(with: type, location: p, modifierFlags: option ? [.option] : [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
        if type == .leftMouseDown { table.mouseDown(with: event) }
        else if type == .leftMouseUp { table.mouseUp(with: event) }
        else { table.mouseDragged(with: event) }
        pause()
    }
    func edit(_ col: Int, _ row: Int, _ value: String) -> NSTextView {
        mouse(.leftMouseDown, col, row)
        mouse(.leftMouseUp, col, row)
        mouse(.leftMouseDown, col, row, 2)
        mouse(.leftMouseUp, col, row, 2)
        guard let text = win.firstResponder as? NSTextView, text.isFieldEditor else { fatalError("no field editor") }
        text.insertText(value, replacementRange: NSRange(location: 0, length: text.string.utf16.count))
        pause()
        expect(w.draftText == value, "live typing")
        return text
    }
    func startTyping(_ col: Int, _ row: Int, _ char: String, _ key: UInt16) -> NSTextView {
        mouse(.leftMouseDown, col, row)
        mouse(.leftMouseUp, col, row)
        expect(win.firstResponder === table, "click selects without editing")
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, characters: char, charactersIgnoringModifiers: char, isARepeat: false, keyCode: key)!
        table.keyDown(with: event)
        pause()
        guard let input = win.firstResponder as? NSTextView, input.isFieldEditor else { fatalError("type to replace") }
        expect(w.draftText == char && input.string == char, "first key replaces original value")
        return input
    }
    let replaced = startTyping(2, 1, "7", 26)
    replaced.insertText("8", replacementRange: replaced.selectedRange())
    replaced.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    pause()
    expect(read("B2") == "78" && w.address.label == "B3", "number overwrite and enter")
    w.undo()
    pause()
    expect(read("B2") == "120", "undo typed replacement")
    let cancelled = startTyping(3, 0, "9", 25)
    cancelled.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    pause()
    expect(!w.hasDraft && w.sheet!.value(cell("C1")).formula == "B1*2", "escape preserves formula")
    let equals = startTyping(3, 0, "=", 24)
    equals.insertText("ROWS(A1:A3)", replacementRange: equals.selectedRange())
    equals.doCommand(by: #selector(NSResponder.insertTab(_:)))
    pause()
    expect(read("C1") == "3" && w.address.label == "D1", "type formula and tab")
    w.undo()
    pause()
    expect(w.sheet!.value(cell("C1")).formula == "B1*2", "undo typed formula")
    let a = edit(2, 1, "145")
    a.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    pause()
    expect(w.address.label == "B3" && read("B2") == "145", "return commits")
    let invalid = edit(3, 0, "=SUM(B2")
    invalid.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    expect(w.hasDraft && w.sheet!.value(cell("C1")).formula == "B1*2", "invalid formula leaves original intact")
    invalid.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    pause()
    let b = edit(3, 0, "=B2+$B$3")
    b.doCommand(by: #selector(NSResponder.insertTab(_:)))
    pause()
    expect(w.address.label == "D1" && read("C1") == "225", "tab, formula")
    let c = edit(1, 1, "撤销输入")
    c.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    pause()
    expect(read("A2") == "华东" && !w.hasDraft, "escape")
    _ = edit(1, 1, "区域1")
    mouse(.leftMouseDown, 2, 2)
    mouse(.leftMouseDragged, 1, 1)
    mouse(.leftMouseUp, 1, 1)
    expect(read("A2") == "区域1" && w.selection.label == "A2:B3", "click commits and reverse drag")
    expect((table.view(atColumn: 1, row: 1, makeIfNecessary: false) as? SheetGrid.GridLabel)?.inRange == true, "highlight")
    expect(win.firstResponder === table && table.responds(to: #selector(NSText.copy(_:))) && table.responds(to: #selector(NSText.paste(_:))), "grid clipboard responder")
    let board = NSPasteboard.withUniqueName()
    defer { board.releaseGlobally() }
    w.copyCells(to: board)
    expect(board.string(forType: .string) == "区域1\t145\n华南\t80", "TSV")
    mouse(.leftMouseDown, 5, 4)
    mouse(.leftMouseUp, 5, 4)
    w.pasteCells(from: board)
    pause()
    expect(read("F6") == "区域1" && read("G7") == "80", "paste rectangle")
    mouse(.leftMouseDown, 2, 1)
    mouse(.leftMouseDragged, 3, 0)
    mouse(.leftMouseUp, 3, 0)
    table.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 1, windowNumber: win.windowNumber, context: nil, characters: "\u{7f}", charactersIgnoringModifiers: "\u{7f}", isARepeat: false, keyCode: 51)!)
    expect(read("B1").isEmpty && read("B2").isEmpty && w.sheet!.value(cell("C1")).formula == nil, "delete rectangle")
    w.undo()
    expect(read("B2") == "145" && read("C1") == "225", "single undo")
    w.undo(true)
    expect(read("B2").isEmpty, "single redo")
    w.undo()
    pause()
    w.selectCell(cell("C1"))
    w.copyCells(to: board)
    w.selectCell(cell("H5"))
    w.extendSelection(to: cell("H6"))
    w.pasteCells(from: board)
    expect(w.sheet!.value(cell("H6")).formula == "G7+$B$3" && read("H6") == "160", "relative formula paste")
    pause()
    _ = edit(1, 0, "0012")
    expect(w.save(), "save active editor")
    pause()
    let saved = try Workbook(sample).worksheet(0)
    expect(saved.display(cell("A1")) == "0012" && saved.display(cell("H6")) == "160", "reopen saved values")
    expect(saved.cellStyle(cell("A1")).fill != nil && saved.cellStyle(cell("B1")).number == 2, "styles after undo and save")
    expect(win.firstResponder === table, "save returns focus to grid")
    w.selectCell(cell("B3"))
    w.extendSelection(to: cell("B6"))
    w.copyCells(to: board)
    expect(try ClipboardGrid.rows(from: board.string(forType: .string)!) == [["80"], [""], [""]], "copy skips hidden row")
    try w.sheet!.edit(cell("C4"), text: "隐藏", kind: .text)
    board.clearContents()
    board.setString("007", forType: .string)
    w.selectCell(cell("C6"))
    w.extendSelection(to: cell("D7"))
    w.pasteCells(from: board)
    expect(read("C6") == "007" && read("D7") == "007", "fill selection, preserve leading zeros")
    w.selectCell(cell("C3"))
    w.extendSelection(to: cell("D6"))
    w.clearCells()
    expect(read("D3").isEmpty && read("C6").isEmpty && read("C4") == "隐藏", "clear visible only")
    w.closeFileWithoutPrompt()
    let styledFile = dir.appendingPathComponent("format.xlsx")
    try FileManager.default.copyItem(at: excel, to: styledFile)
    w.open(styledFile)
    pause()
    func style(_ label: String) -> SheetCellStyle { w.sheet!.cellStyle(cell(label)) }
    w.selectCell(cell("A1"))
    w.extendSelection(to: cell("C3"))
    let originalStyle = style("C1")
    for change in [SheetFormat.family("Helvetica"), .size(13), .bold(true), .italic(true), .underline(true),
                   .textColor("145342"), .fill("CCFBF1"), .horizontal("center"), .vertical("center"),
                   .wrap(true), .border(.all), .number(.decimal)] {
        w.formatCells(change)
    }
    pause()
    expect(style("C1").typeface.bold && style("A1").typeface.family == "Helvetica", "format entire range")
    expect(style("B2").wrap && style("B2").vertical == "center" && style("C3").horizontal == .center, "alignment and empty cell")
    expect(style("B1").edges.count == 4 && style("C1").number == 2 && style("A1").typeface.underlined, "borders and number")
    expect(style("D1").typeface.family == originalStyle.typeface.family && style("D1").fill == nil, "unselected style not mutated")
    expect(w.sheet!.value(cell("C1")).formula == "B1*2" && read("B1") == "12", "data intact")
    expect(w.save(), "save format")
    w.undo()
    expect(style("C1").number == 0 && style("C1").edges.count == 4, "undo style after save")
    w.undo(true)
    expect(style("C1").number == 2 && !w.isDirty, "redo style")
    pause()
    mouse(.leftMouseDown, 3, 0)
    mouse(.leftMouseUp, 3, 0)
    expect(w.selection.label == "C1", "choose fill source")
    mouse(.leftMouseDown, 3, 0, 1, true)
    mouse(.leftMouseDragged, 3, 2)
    expect(read("C2").isEmpty, "preview does not change data")
    mouse(.leftMouseUp, 3, 2)
    expect(read("C2") == "240" && read("C3") == "160" && w.selection.label == "C1:C3", "drag handle and calculate")
    expect(w.sheet!.value(cell("C2")).formula == "B2*2", "drag translation")
    w.undo()
    expect(read("C2").isEmpty && read("C3").isEmpty, "undo whole fill")
    w.undo(true)
    expect(read("C3") == "160", "redo fill")
    pause()
    w.selectCell(cell("C2"))
    w.extendSelection(to: cell("C3"))
    pause()
    mouse(.leftMouseDown, 3, 2, 1, true)
    mouse(.leftMouseDragged, 4, 2)
    mouse(.leftMouseUp, 4, 2)
    expect(read("D2") == "480" && read("D3") == "320", "multi-cell source horizontal drag")
    expect(style("D2").number == 10 && style("D3").number == 164, "destination styles survive fill")
    w.formatCells(.number(.currency))
    w.formatCells(.border(.thick))
    expect(w.selectedGridText.contains("¥") && w.selectedGridText.contains("240.00"), "currency display")
    expect(style("C2").edges["left"]?.style == "thick" && style("C2").edges["right"]?.style == "thin", "outside edges")
    expect(w.save(), "save fill")
    let fresh = try Workbook(styledFile).worksheet(0)
    expect(fresh.value(cell("D3")).formula == "C3*2" && fresh.display(cell("D3")) == "320", "saved formula/result")
    expect(fresh.cellStyle(cell("C2")).typeface.italic && fresh.cellStyle(cell("D3")).edges["bottom"]?.style == "thick", "styles saved")
    expect(fresh.cellStyle(cell("B1")).typeface.color != nil && fresh.cellStyle(cell("C2")).fill != nil, "colors saved")
    print("Excel format and fill handle OK")
    w.closeFileWithoutPrompt()
    let paintFile = dir.appendingPathComponent("paint.xlsx")
    try FileManager.default.copyItem(at: excel, to: paintFile)
    w.open(paintFile)
    pause()
    w.toggleFormatPainter()
    expect(!w.isDirty && w.formatPainter != nil, "arming brush does not edit")
    mouse(.leftMouseDown, 3, 0)
    mouse(.leftMouseDragged, 4, 2)
    expect(style("C1").fill == nil && !w.isDirty, "paint only on mouse up")
    mouse(.leftMouseUp, 4, 2)
    expect(w.formatPainter == nil && style("C1").typeface.bold && style("D3").fill != nil, "one-shot brush across range")
    expect(style("C2").horizontal == .center && style("D2").edges["bottom"]?.style == "thick", "paint alignment and border")
    expect(w.sheet!.value(cell("C1")).formula == "B1*2" && read("C1") == "24" && read("D3") == "46002", "paint leaves formulas and raw dates alone")
    expect(w.save(), "save painted cells")
    let painted = try Workbook(paintFile).worksheet(0)
    expect(painted.cellStyle(cell("C1")).fill != nil && painted.value(cell("C1")).formula == "B1*2", "paint round trip")
    w.undo()
    expect(style("C1").fill == nil && style("D3").number == 164, "undo an entire stroke after save")
    w.undo(true)
    expect(style("C1").fill != nil && !w.isDirty, "redo paint after save")
    w.selectCell(cell("B1"))
    w.extendSelection(to: cell("B2"))
    w.toggleFormatPainter()
    w.toggleFormatPainter(continuous: true)
    w.selectSheet(1)
    pause()
    mouse(.leftMouseDown, 1, 0)
    mouse(.leftMouseUp, 1, 0)
    expect(w.formatPainter?.continuous == true && w.selection.label == "A1:A2", "multi-cell stamp across sheets")
    expect(style("A1").number == 2 && style("A2").number == 165 && read("A1") == "保留内容", "custom format on second sheet")
    w.selectSheet(0)
    pause()
    mouse(.leftMouseDown, 3, 1)
    mouse(.leftMouseDragged, 5, 4)
    mouse(.leftMouseUp, 5, 4)
    expect(style("C2").number == 2 && style("D3").number == 165 && style("F6").number == 165, "repeat pattern over visible cells")
    expect(style("C4").number == 0 && style("E3").number == 0, "skip hidden rows and columns")
    let escape = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: win.windowNumber, context: nil, characters: "\u{1b}", charactersIgnoringModifiers: "\u{1b}", isARepeat: false, keyCode: 53)!
    findTable(win.contentView!)!.keyDown(with: escape)
    expect(w.formatPainter == nil, "escape stops continuous paint")
    w.selectCell(cell("B1"))
    w.extendSelection(to: cell("B2"))
    w.toggleFormatPainter()
    let pattern = w.formatPainter!.pattern
    expect((try? pattern.destination(GridSelection(cell("XFD1048576")))) == nil, "reject partial out-of-bounds stamp")
    let other = try Workbook(excel)
    expect((try? other.format(GridSelection(cell("A1")), sheet: 0, change: .paint(pattern))) == nil, "never reuse workbook-local IDs in another file")
    w.closeFileWithoutPrompt()
    expect(w.formatPainter == nil, "no brush after close")
    print("Excel format painter OK")

    let seriesFile = dir.appendingPathComponent("series.xlsx")
    try FileManager.default.copyItem(at: excel, to: seriesFile)
    w.open(seriesFile)
    pause()
    board.clearContents()
    board.setString("1\t45322\n2\t45351", forType: .string)
    w.selectCell(cell("A6"))
    w.pasteCells(from: board)
    w.selectCell(cell("B6"))
    w.extendSelection(to: cell("B7"))
    w.formatCells(.number(.date))
    w.selectCell(cell("A6"))
    w.extendSelection(to: cell("B7"))
    pause()
    mouse(.leftMouseDown, 2, 5, 1, true)
    mouse(.leftMouseDragged, 2, 8)
    expect(read("A8").isEmpty && read("B8").isEmpty, "series preview does not edit")
    mouse(.leftMouseUp, 2, 8)
    expect(read("A8") == "3" && read("A10") == "5" && read("B10") == "45443", "numeric and monthly handle")
    expect(w.save(), "save date sequence")
    let loaded = try Workbook(seriesFile).worksheet(0)
    expect(loaded.gridDisplay(cell("B10"), style: loaded.cellStyle(cell("B10"))).text == "2024-05-31", "saved month-end format")
    w.undo()
    expect(read("A8").isEmpty && read("B10").isEmpty && style("B10").number == 0, "one undo after save")
    w.undo(true)
    expect(read("B10") == "45443" && style("B10").number == 164 && !w.isDirty, "series redo")
    w.selectCell(cell("A6"))
    w.extendSelection(to: cell("B7"))
    pause()
    mouse(.leftMouseDown, 2, 5, 1, true, option: true)
    mouse(.leftMouseDragged, 2, 8, option: true)
    mouse(.leftMouseUp, 2, 8, option: true)
    expect(read("A10") == "1" && read("B10") == "45322", "option-drag repeats seeds")
    print("Excel handle series, save and history OK")
    w.closeFileWithoutPrompt()
    w.window = nil
    win.contentView = nil
    print("Excel grid OK")
}
try testGrid()

func testGridPanes() throws {
    let sample = dir.appendingPathComponent("panes.xlsx")
    try FileManager.default.copyItem(at: excel, to: sample)
    w.open(sample)
    let win = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1090, height: 694), styleMask: [.titled, .resizable], backing: .buffered, defer: false)
    win.contentView = NSHostingView(rootView: WorkspaceView(workspace: w))
    w.window = win
    func pause() {
        win.contentView!.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.12))
    }
    func findTable(_ view: NSView) -> SheetGrid.GridTable? {
        if let table = view as? SheetGrid.GridTable { return table }
        for child in view.subviews { if let table = findTable(child) { return table } }
        return nil
    }
    pause()
    guard let table = findTable(win.contentView!) else { fatalError("missing table") }
    let clipboard = NSPasteboard.withUniqueName()
    defer { clipboard.releaseGlobally() }
    clipboard.clearContents()
    let records = (12...85).map { row in (1...14).map { col in "R\(row)·\(col)" }.joined(separator: "\t") }.joined(separator: "\n")
    clipboard.setString(records, forType: .string)
    w.selectCell(cell("F12"))
    w.pasteCells(from: clipboard)
    clipboard.clearContents()
    clipboard.setString((12...85).map { "条目\($0)" }.joined(separator: "\n"), forType: .string)
    w.selectCell(cell("A12"))
    w.pasteCells(from: clipboard)
    clipboard.clearContents()
    clipboard.setString((1...14).map { "项目\($0)" }.joined(separator: "\t"), forType: .string)
    w.selectCell(cell("F1"))
    w.pasteCells(from: clipboard)
    ready()
    w.selectCell(cell("A6"))
    w.typeInCell("合并表头 · 客户列表")
    expect(w.finishCellEdit(), "enter header")
    w.extendSelection(to: cell("D7"))
    w.mergeCells()
    w.formatCells(.horizontal("center"))
    w.formatCells(.vertical("center"))
    w.formatCells(.fill("CCFBF1"))
    w.setFreeze(.both)
    pause()
    let clip = table.enclosingScrollView!.contentView
    func scroll(_ x: CGFloat, _ y: CGFloat) {
        clip.scroll(to: NSPoint(x:x, y:y))
        table.enclosingScrollView!.reflectScrolledClipView(clip)
        pause()
    }
    func click(_ x: CGFloat, _ y: CGFloat, count: Int = 1) {
        let point = table.convert(NSPoint(x:x,y:y), to: nil)
        let event = NSEvent.mouseEvent(with: .leftMouseDown, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber, context: nil, eventNumber: 1, clickCount: count, pressure: 1)!
        table.mouseDown(with: event)
        table.mouseUp(with: event)
        pause()
    }
    let c7 = table.frameOfCell(atColumn: 3, row: 5)
    click(c7.midX,c7.midY,count:2)
    expect(w.address.label == "A6" && (win.firstResponder as? NSTextView)?.isFieldEditor == true, "merged editor")
    let input = win.firstResponder as! NSTextView
    input.insertText("新的合并表头", replacementRange: NSRange(location: 0, length: input.string.utf16.count))
    pause()
    input.doCommand(by: #selector(NSResponder.insertNewline(_:)))
    pause()
    expect(w.address.label == "A8" && read("A6") == "新的合并表头", "enter skips merged rows")
    w.selectCell(cell("H17"))
    pause()
    scroll(390,300)
    let port = SheetGrid.PaneGeometry(table).viewport
    expect(abs((table.headerView?.visibleRect.minX ?? 0) - port.minX) < 1, "column header scroll offset")
    click(port.minX+90, port.minY+16)
    expect(w.address.label == "A1" && clip.bounds.minX > 300 && clip.bounds.minY > 200, "frozen corner")
    let h22 = table.frameOfCell(atColumn: 7, row: 20)
    click(h22.midX, port.minY+15)
    expect(w.address.label == "H1" && clip.bounds.minY > 200, "pinned header")
    click(port.minX+90,h22.midY)
    expect(w.address.label == "A22" && clip.bounds.minX > 300, "pinned column")
    w.setZoom(125)
    pause()
    let zoomPort = SheetGrid.PaneGeometry(table).viewport
    click(zoomPort.minX+90, zoomPort.minY+20)
    expect(w.address.label == "A1", "zoomed corner")
    w.setZoom(100)
    w.freezeAtSelection()
    expect(w.sheet!.frozen == .both, "A1 does not clear panes")
    w.selectCell(cell("C5"))
    w.freezeAtSelection()
    pause()
    let expectedWidth = w.sheet!.columnWidth(1) * 0.75
    expect(abs(table.tableColumns[1].width - expectedWidth) <= 1,"grid matches printed column width")
    let custom = SheetFreeze(rows: 4, columns: 2)
    expect(w.sheet!.frozen == custom, "freeze above and left")
    w.undo()
    expect(w.sheet!.frozen == .both, "undo freeze")
    w.undo(true)
    pause()
    expect(w.sheet!.frozen == custom, "redo freeze")
    // The H column must be visible to the right of the two pinned columns.
    let fixedWidth = table.rect(ofColumn:2).maxX
    scroll(h22.midX - fixedWidth - 24,300)
    let multi = SheetGrid.PaneGeometry(table)
    expect(h22.midX > multi.viewport.minX + multi.width && h22.midX < multi.viewport.maxX,
           "H2 clear of the frozen columns")
    expect(multi.rowCount == 3 && multi.columnCount == 2, "hidden row 4 does not occupy space")
    expect(multi.displayed(table.frameOfCell(atColumn: 3, row: 3)) == nil, "C5 hidden behind both dividers")
    let b2 = table.frameOfCell(atColumn: 2, row: 1)
    let x = multi.viewport.minX + b2.midX, y = multi.viewport.minY + b2.midY
    click(x, y, count: 2)
    expect(w.address.label == "B2" && clip.bounds.minX > 300 && clip.bounds.minY > 200, "multi-row corner")
    guard let edit = win.firstResponder as? NSTextView, edit.isFieldEditor else { fatalError("frozen cell editor") }
    edit.doCommand(by: #selector(NSResponder.cancelOperation(_:)))
    pause()
    click(h22.midX, y)
    expect(w.address.label == "H2" && clip.bounds.minY > 200, "multi-row header")
    click(x, h22.midY)
    expect(w.address.label == "B22" && clip.bounds.minX > 300, "multi-column header")
    click(h22.midX, h22.midY)
    expect(w.address.label == "H22", "scrollable body")
    w.selectCell(cell("AC22"))
    pause()
    expect(table.handler?.address(row: 20, column: 2) == cell("B22") &&
           table.handler?.address(row: 20, column: 5) == cell("AC22"), "column page keeps both fixed columns")
    w.selectCell(cell("B22"))
    w.extendSelection(to: cell("AC22"))
    expect(!w.selection.multiple && w.columnStart > 1, "no selections across undisplayed columns")
    w.selectCell(cell("C5"))
    pause()
    expect(w.save(), "save frozen panes")
    let again = try Workbook(sample).worksheet(0)
    expect(again.frozen == custom && again.mergedRange(at: cell("D7"))?.label == "A6:D7", "round trip")
    w.selectCell(cell("D7"))
    w.mergeCells(unmerge: true)
    expect(w.sheet!.mergedRange(at: cell("C6")) == nil && read("A6") == "新的合并表头", "unmerge keeps value")
    w.undo()
    expect(w.sheet!.mergedRange(at: cell("C6")) != nil, "undo unmerge")
    w.undo(true)
    w.selectCell(cell("F1"))
    w.freezeAtSelection()
    pause()
    let leftOnly = SheetGrid.PaneGeometry(table)
    expect(leftOnly.columnCount == 4 && leftOnly.rowCount == 0, "hidden E and first row selection")
    w.selectCell(cell("A4")) // hidden row, selection must stay at F1
    expect(w.address.label == "F1", "cannot target a hidden row")
    w.selectCell(cell("A3"))
    w.freezeAtSelection()
    pause()
    let topOnly = SheetGrid.PaneGeometry(table)
    expect(topOnly.rowCount == 2 && topOnly.columnCount == 0, "first column freezes only rows")
    w.selectCell(cell("XFD85"))
    w.freezeAtSelection()
    pause()
    let oversized = SheetGrid.PaneGeometry(table)
    expect(oversized.columnCount == 0 && oversized.rowCount == 0 && w.sheet!.frozen.boundary == cell("XFD85"),
           "oversized panes leave a scrollable viewport")
    w.setFreeze(.none)
    expect(w.sheet!.frozen.isEmpty, "unfreeze")
    // Text can cross the split, but the adjacent cells remain independent.
    w.selectCell(cell("B8"))
    let title = "年度项目进度汇总和阶段交付工作安排"
    w.typeInCell(title)
    expect(w.finishCellEdit(), "enter overflowing text")
    w.selectCell(cell("C8"))
    w.formatCells(.fill("F0FDF4"))
    w.selectCell(cell("D9"))
    w.freezeAtSelection()
    pause()
    scroll(0,0)
    guard let surface = clip.subviews.compactMap({ $0 as? SheetGrid.GridSurface }).first else {
        fatalError("missing frozen surface")
    }
    func span() -> SheetGrid.TextSpan? {
        surface.spans.spans(6,in:table,sheet:w.sheet!,zoom:1).first { $0.column == 2 }
    }
    let split = SheetGrid.PaneGeometry(table)
    let c8 = table.frameOfCell(atColumn:3,row:6)
    let d8 = table.frameOfCell(atColumn:4,row:6)
    expect(span()?.box.maxX == d8.maxX && d8.maxX > split.width, "styled blank and overflow beyond frozen columns, stop at hidden E")
    expect(surface.spans.spans(7,in:table,sheet:w.sheet!,zoom:1).isEmpty, "explicit multiline text stays in its cell")
    click(c8.midX + split.viewport.minX, c8.midY + split.viewport.minY)
    expect(w.address == cell("C8") && read("C8").isEmpty && read("B8") == title, "overflow does not merge cells")
    w.typeInCell("0")
    expect(w.finishCellEdit(), "enter zero in neighbour")
    pause()
    expect(span() == nil, "zero blocks overflow")
    w.undo()
    pause()
    expect(span()?.box.maxX == d8.maxX, "undo clears cached overflow layout")
    w.selectCell(cell("C8"))
    w.typeInCell("=\"\"")
    expect(w.finishCellEdit(), "empty-string formula")
    ready()
    pause()
    expect(span() == nil, "blank formula is occupied")
    w.selectCell(cell("C8"))
    w.clearCells()
    w.selectCell(cell("B8"))
    w.formatCells(.wrap(true))
    pause()
    expect(span() == nil, "wrapped text stays inside original cell")
    w.formatCells(.wrap(false))
    w.setFreeze(.none)
    pause()
    expect(span()?.box.maxX == d8.maxX, "overflow with no frozen panes")
    w.closeFileWithoutPrompt()
    w.window = nil
    win.contentView = nil
    print("panes OK")
}
try testGridPanes()

let original = try FileVersion(excel)
let x = try Workbook(excel)
try x.edit(cell("C2"), sheet: 0, text: "=B2+$B$1", kind: .formula)
try x.edit(cell("C3"), sheet: 0, text: "=B3+$B$1", kind: .formula)
try x.edit(cell("B2"), sheet: 1, text: "=SUM('费用'!$B$2:B3)", kind: .formula)
let sorted = try x.applying(.sort(first: 2, last: 3, column: 2, ascending: true), sheet: 0)
let grid = try sorted.worksheet(0)
expect(grid.display(cell("A2")) == "华南" && grid.display(cell("B3")) == "120", "numeric sort with complete rows")
expect(grid.value(cell("C2")).formula == "B2+$B$1", "relative sort")
let added = try sorted.applying(.rows(3, 1), sheet: 0).applying(.columns(2, 1), sheet: 0)
expect(try added.worksheet(1).value(cell("B2")).formula == "SUM('费用'!$C$2:C4)", "cross-sheet range")
expect(try added.worksheet(0).value(cell("D4")).formula == "C4+$C$1", "absolute adjustment")
expect(try added.worksheet(0).merges.first?.1.label == "C6", "merge expanded")
let deleted = try added.applying(.columns(2, -1), sheet: 0).applying(.rows(3, -1), sheet: 0)
expect(try deleted.worksheet(1).value(cell("B2")).formula == "SUM('费用'!$B$2:B3)", "delete range")
expect((try? deleted.applying(.columns(2, -1), sheet: 0)) == nil, "refuse dangling references")
expect(try FileVersion(excel) == original, "transaction isolation")
expect(try SheetChange.rows(2,1).translate(#"IF(A2="A2",LOG10(B4),'其他'!A2)"#, local: true, target: "费用") ==
       #"IF(A3="A2",LOG10(B5),'其他'!A2)"#, "formula strings and function names")
expect((try? FormulaEdit.validate("=SUM(A1")) == nil, "invalid formula")
print("Structural edits OK")
w.open(excel)
w.selectCell(cell("C1"))
expect(w.draftKind == .formula && w.draftText == "=B1*2", "formula editor")
w.draftText = "=SUM(B2:B3)"
w.applyDraft()
ready()
expect(read("C1") == "200", "edited formula")
w.changeSheet(.sort(first: 2, last: 3, column: 2, ascending: true))
w.changeSheet(.rows(3,1))
expect(w.save(), "save")
expect(try book("C1").formula == "SUM(B2:B4)", "save changed references")
w.undo()
expect(w.isDirty && read("B3") == "120", "undo after save")
w.undo()
expect(read("B2") == "120", "undo sort")
w.undo()
expect(w.draftText == "=B1*2", "undo formula")
expect(w.save(), "save restored")
expect(try book("C1").formula == "B1*2", "undo persisted")
w.undo(true)
ready()
expect(read("C1") == "200", "redo after save")
w.undo(true)
w.undo(true)
expect(w.save(), "save again")
expect(try book("C1").text == "200", "recalculated results saved")
w.selectCell(cell("B2"))
w.draftText = "13"
w.applyDraft()
w.undo()
expect(!w.isDirty && read("B2") == "80", "undo pending calculation")
w.draftText = "23"
w.applyDraft()
expect(!w.canRedo, "branch clears redo")
w.closeFileWithoutPrompt()
print("Excel history OK")

func waitFor(_ condition: () -> Bool) {
    let limit = Date().addingTimeInterval(15)
    while !condition() && Date() < limit { RunLoop.main.run(until: Date().addingTimeInterval(0.03)) }
    expect(condition(), "timed out waiting for live editing")
}
func js(_ script: String, _ args: [String: Any] = [:]) -> String {
    var value: String?
    let view = w.wordCanvas?.view ?? w.slideCanvas!.view
    view.callAsyncJavaScript(script, arguments: args, in: nil, in: .defaultClient) { result in
        switch result {
        case .success(let data): value = data as? String ?? ""
        case .failure(let error): print(error); exit(1)
        }
    }
    waitFor { value != nil }
    return value!
}
func pause(_ seconds: Double) { RunLoop.main.run(until: Date().addingTimeInterval(seconds)) }
let win = NSWindow(contentRect: NSRect(x: 0,y: 0,width: 920,height: 740), styleMask: [.titled], backing: .buffered, defer: false)
func openPaper(_ url: URL) {
    w.open(url)
    guard let canvas = w.wordCanvas else { print("missing Word canvas"); exit(1) }
    win.contentView = canvas.view
    waitFor { w.wordPageCount > 0 || w.wordCanvas == nil }
    expect(w.wordCanvas != nil, "live pages did not load")
}
openPaper(docx)
w.showReview = true
w.toggleFocus()
expect(!w.inspectorVisible && !w.panels.toolbar && w.wordCanvas != nil, "Word focus")
w.toggleFocus()
expect(w.showReview && w.panels.toolbar, "Word review restored")
w.showReview = false
expect(w.wordPageCount == 2, "preserve manual page break")
let paper = js("""
    const pages = [...document.querySelectorAll("section.docx")];
    return JSON.stringify([pages.length,document.images.length,
        [...document.querySelectorAll("p[data-ld]")].map(p=>[p.dataset.ld,p.textContent]),
        document.querySelector("footer")?.textContent]);
""")
expect(paper.hasPrefix("[2,1,"), "image retained on original page")
expect(paper.contains("Table cell") && paper.contains("Project Alpha"), "editable paragraph identity")
func typeText(_ i: Int, _ start: Int, _ end: Int, _ replacement: String) {
    let result = js("""
        wordPage.place({i,start,end});
        const ok = value === "\\n"
            ? !document.activeElement.dispatchEvent(new InputEvent("beforeinput",{inputType:"insertParagraph",bubbles:true,cancelable:true}))
            : document.execCommand("insertText",false,value);
        return JSON.stringify([ok,wordPage.selection(),document.activeElement.textContent.slice(0,50)]);
    """, ["i":i,"start":start,"end":end,"value":replacement])
    expect(result.hasPrefix("[true,"), "input delivered")
}
// Click an inline editable span, not the enclosing paragraph or image.
let imagePage = w.wordCanvas!.view
let imageBytes = try WordDocument(docx).package.data("word/media/sample.png")
let pointJSON = js("""
    const host = document.querySelector('[data-ld="6"][data-part="1"]');
    if (!host || host.textContent !== "图片后" || document.querySelector('img')?.isContentEditable) return "[]";
    host.scrollIntoView({block:"center"});
    const r = host.getBoundingClientRect();
    return JSON.stringify([r.left + 1, r.top + r.height/2]);
""")
let xy = try JSONDecoder().decode([CGFloat].self,from:Data(pointJSON.utf8))
expect(xy.count == 2,"text and image in one run")
pause(0.25)
let location = imagePage.convert(CGPoint(x:xy[0]*imagePage.pageZoom,y:xy[1]*imagePage.pageZoom),to:nil)
win.makeFirstResponder(imagePage)
for kind in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
    let mouse = NSEvent.mouseEvent(with:kind,location:location,modifierFlags:[],
        timestamp:ProcessInfo.processInfo.systemUptime,windowNumber:win.windowNumber,context:nil,
        eventNumber:1,clickCount:1,pressure:1)!
    if kind == .leftMouseDown { imagePage.mouseDown(with:mouse) } else { imagePage.mouseUp(with:mouse) }
    pause(0.1)
}
expect(js("return document.activeElement.dataset.part") == "1","click next to inline picture")
if let input = imagePage as? NSTextInputClient {
    let insertion = NSRange(location:NSNotFound,length:0)
    input.setMarkedText("xin",selectedRange:NSRange(location:3,length:0),replacementRange:insertion)
    pause(0.1)
    input.insertText("新",replacementRange:insertion)
}
waitFor { w.isDirty }
expect(w.save(),"IME after picture")
let editedImage = try WordDocument(docx)
expect(try editedImage.package.data("word/media/sample.png") == imageBytes &&
    editedImage.cursorPage().lines[6].regions.map(\.text) == ["图片前","新图片后"],"image and both labels preserved")
w.undo()
waitFor { !w.isDirty || js("return document.querySelector('[data-ld=\"6\"][data-part=\"1\"]')?.textContent") == "图片后" }
expect(w.save(),"save restored picture caption")
print("Word single click and Chinese input after inline picture OK")
typeText(1, 3, 5, "编辑🌱")
waitFor { w.isDirty }
typeText(2, 9, 13, "新项目")
typeText(4, 0, 10, "单元格")
typeText(3, 0, 11, "混合样式")
expect(w.save(), "save directly from live page")
let reopened = try WordDocument(docx)
let saved = reopened.cursorPage().text.string
expect(!reopened.documentXML.contains("__ld_"), "no layout markers saved")
expect(saved.contains("第一页编辑🌱") && saved.contains("Project A新项目") && saved.contains("单元格") && saved.contains("混合样式"), "edited DOCX text persisted")
expect(!reopened.selections(matching: "Project A新项目", allowMixedStyles: false).isEmpty,"bold retained")
w.undo()
pause(0.6)
expect(js("return document.querySelector('p[data-ld=\"3\"]').textContent") == "Mixed Color", "undo on page")
w.undo(true)
pause(0.6)
expect(!w.isDirty && js("return document.querySelector('p[data-ld=\"3\"]').textContent") == "混合样式", "redo on page")
w.findText = "单元格"
w.find()
waitFor { w.findCount == 1 }
w.closeFind()
let paperWidthJS = "return String(document.querySelector('section.docx').getBoundingClientRect().width)"
let initialWidth = Double(js(paperWidthJS))!
w.setZoom(140)
expect(w.wordCanvas!.view.pageZoom == 1 && abs(Double(js(paperWidthJS))! / initialWidth - 1.4) < 0.001,
       "magnify paper without changing WebKit layout")
w.setZoom(100)
typeText(1, 7, 7, "\n")
pause(0.85)
expect(w.save(), "save after paragraph break")
expect(try WordDocument(docx).cursorPage().text.string.contains("第一页编辑🌱\n\nProject"), "new paragraph")
_ = js("wordPage.place({i:1,start:0,end:3}); return JSON.stringify(wordPage.selection())")
waitFor { w.hasPDFSelection }
w.editWordSelection(.bold)
pause(0.65)
expect(w.save(), "save bold")
let updated = try WordDocument(docx)
expect(updated.documentXML.contains("<w:b") && updated.cursorPage().text.string.contains("第一页"), "format saved")
expect(js("return getComputedStyle(document.querySelector('p[data-ld=\\\"1\\\"] span')).fontWeight") == "700", "bold on page")
w.toggleWordNavigation()
waitFor { w.preview != nil && !w.previewBusy }
expect(w.preview?.pageCount == w.wordPageCount && w.canExportWordPDF, "PDF pages and export")
w.closeFileWithoutPrompt()
openPaper(dir.appendingPathComponent("长文.docx"))
let pagesBefore = w.wordPageCount
typeText(2,0,0,String(repeating:"中文分页实测 ",count:750))
waitFor { w.wordPageCount > pagesBefore }
expect(js("return JSON.stringify(wordPage.selection())").contains("\"end\":5250"), "caret after pagination")
expect(w.save(), "long page save")
let pagesAfter = w.wordPageCount
w.closeFileWithoutPrompt()
openPaper(dir.appendingPathComponent("长文.docx"))
expect(w.wordPageCount == pagesAfter, "pagination preserved after reopen")
w.closeFileWithoutPrompt()
print("Word live page editing, formatting, search and history OK")
let pptx = dir.appendingPathComponent("样例.pptx")
let liveDeck = dir.appendingPathComponent("画布编辑.pptx")
try FileManager.default.copyItem(at: pptx, to: liveDeck)
w.open(liveDeck)
w.toggleFocus()
expect(!w.inspectorVisible && !w.panels.navigation && !w.panels.toolbar, "PPT focus")
w.toggleFocus()
expect(w.inspectorVisible && w.panels.navigation && w.panels.toolbar, "PPT restored")
guard let canvas = w.slideCanvas else { throw OfficeError("missing slide editor") }
win.contentView = canvas.view
waitFor { !w.previewBusy }
expect(w.slideCanvas != nil, "live slide failed to render")
func testOverview() {
    waitFor { w.slideImages[0] != nil }
    let panels = w.panels
    expect(w.slideKey("ArrowLeft") && w.index == 0, "stop at slide 1")
    w.toggleSlideOverview()
    waitFor { w.overviewColumns > 1 }
    waitFor { js("return String([...document.querySelectorAll('#slides button>div')].filter(x=>x.shadowRoot?.querySelector('svg')).length)") == "2" }
    expect(w.slideOverview && !w.inspectorVisible && !w.canZoom, "thumbnail overview")
    expect(js("return document.querySelector('#slides button>div').shadowRoot.textContent").contains("方案摘要"), "actual slide thumbnail")
    w.slideKey("ArrowRight")
    expect(w.overviewIndex == 1 && w.index == 0, "move focus without opening")
    w.slideKey("Escape")
    expect(!w.slideOverview && w.index == 0 && w.panels == panels, "escape restores layout")
    w.toggleSlideOverview()
    w.slideKey("ArrowRight")
    w.slideKey("Enter")
    waitFor { !w.previewBusy }
    expect(!w.slideOverview && w.index == 1 && !w.isDirty, "enter opens selected slide")
    w.toggleSlideOverview()
    _ = js("document.querySelector('#slides button').click()")
    waitFor { !w.slideOverview && !w.previewBusy && w.index == 0 }
    _ = js("""
        const p = document.querySelector('p[data-edit]');
        p.focus();
        p.dispatchEvent(new KeyboardEvent("keydown",{key:"ArrowRight",bubbles:true}));
        p.blur();
        document.body.dispatchEvent(new KeyboardEvent("keydown",{key:"ArrowDown",bubbles:true,shiftKey:true}));
    """)
    pause(0.12)
    expect(w.index == 0 && !w.isDirty, "no navigation while editing or selecting text")
    _ = js("document.body.dispatchEvent(new KeyboardEvent('keydown',{key:'ArrowRight',bubbles:true}))")
    waitFor { w.index == 1 && !w.previewBusy }
    w.slideKey("ArrowDown")
    expect(w.index == 1, "stop at last page")
    w.slideKey("ArrowUp")
    waitFor { !w.previewBusy }
    expect(w.index == 0 && !w.isDirty, "slide keys do not edit document")
    for i in 1...9 { w.selectSlide(i % 2) }
    waitFor { !w.previewBusy }
    expect(w.index == 1 && js("return document.querySelector('#paper').textContent").contains("保留的页面"),
           "rapid jumps finish on the requested page")
    w.selectSlide(0)
    waitFor { !w.previewBusy }
    print("PPTX thumbnail overview, keyboard, click, escape and caret isolation OK")
}
testOverview()
func slideMouse(_ selector: String, dx: CGFloat = 0, dy: CGFloat = 0) throws {
    let view = canvas.view
    let point = js("""
        const rect = document.querySelector(selector).getBoundingClientRect();
        const x = selector === "p[data-edit]" ? rect.left+1 : rect.left+rect.width/2;
        return JSON.stringify([x,rect.top+rect.height/2]);
    """, ["selector": selector])
    let coords = try JSONDecoder().decode([CGFloat].self, from: Data(point.utf8))
    let start = view.convert(CGPoint(x: coords[0], y: coords[1]), to: nil)
    win.makeFirstResponder(view)
    for kind in [NSEvent.EventType.leftMouseDown, .leftMouseDragged, .leftMouseUp] {
        if kind == .leftMouseDragged && dx == 0 && dy == 0 { continue }
        let p = kind == .leftMouseDown ? start : CGPoint(x: start.x+dx, y: start.y-dy)
        let event = NSEvent.mouseEvent(with: kind, location: p, modifierFlags: [],
                                       timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: win.windowNumber,
                                       context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!
        switch kind {
        case .leftMouseDown: view.mouseDown(with: event)
        case .leftMouseDragged: view.mouseDragged(with: event)
        default: view.mouseUp(with: event)
        }
        pause(0.09)
    }
}
try slideMouse("p[data-edit]")
if let client = canvas.view as? NSTextInputClient {
    let insertion = NSRange(location: NSNotFound, length: 0)
    client.setMarkedText("zhong", selectedRange: NSRange(location: 5, length: 0), replacementRange: insertion)
    pause(0.1)
    client.insertText("中", replacementRange: insertion)
}
waitFor { w.isDirty }
expect(w.slide!.runs[0].text.contains("中") && w.slide!.runs[1].text == " · 保留格式", "inline IME and adjacent run")
try slideMouse("#border .grip", dx: 20, dy: 15)
try slideMouse("#border [data-edge=e]", dx: -57)
let textFrame = w.slide!.pageObjects[0].frame!
expect(textFrame[0] > 700000 && textFrame[1] > 1000000 && textFrame[2] < 7500000 && textFrame[3] == 1000000,
       "move and resize box")
w.setZoom(125)
pause(0.15)
try slideMouse("image", dx: 54, dy: 41)
let moved = w.slide!.pageObjects[1].frame!
expect(abs(moved[0] - 1248640) < 100 && abs(moved[1] - 2816560) < 100, "zoom-independent EMU positions")
try slideMouse("#border [data-edge=se]", dx: 27, dy: 27)
let resized = w.slide!.pageObjects[1].frame!
expect(resized[2] > moved[2] && resized[2] == resized[3], "image aspect ratio")
w.toggleSlideOverview()
waitFor { w.slideOverview && !w.previewBusy && js("return document.querySelector('#slides button>div')?.shadowRoot?.textContent || ''").contains("中") }
w.slideKey("Escape")
expect(w.save(), "save canvas")
let roundtrip = try Presentation(liveDeck)
let firstSlide = try roundtrip.slide(0)
expect(firstSlide.pageObjects.map(\.frame) == [textFrame,resized], "saved frames")
expect(firstSlide.runs[0].text.contains("中") && firstSlide.document.xmlString.contains("4000"), "text and font persisted")
let secondSlide = try roundtrip.slide(1)
expect(secondSlide.pageObjects[1].frame == [700000,2400000,1500000,1500000], "shared picture position isolated")
expect(try roundtrip.imageData(slide: 0, picture: 0) == roundtrip.imageData(slide: 1, picture: 0), "original media unchanged")
w.undo()
waitFor { !w.previewBusy }
expect(w.slide!.pageObjects[1].frame == moved, "one undo per drag")
w.undo(true)
waitFor { !w.previewBusy }
expect(w.slide!.pageObjects[1].frame == resized && !w.isDirty, "redo after save")
w.closeFileWithoutPrompt()
win.contentView = nil
print("PowerPoint inline text, coordinates, zoom, resize, save and history OK")
w.open(pptx)
let oldText = w.draftText
w.draftText = "演示稿编辑"
w.applyDraft()
w.moveSlide(1)
expect(w.index == 1 && w.save(), "slide move")
w.undo()
w.undo()
expect(w.draftText == oldText && w.index == 0, "slide undo")
w.undo(true)
expect(w.draftText == "演示稿编辑", "slide redo")
w.closeFileWithoutPrompt()
print("PowerPoint history OK")

let pdfURL = dir.appendingPathComponent("批注样例.pdf")
w.open(pdfURL)
w.toggleInspector()
w.toggleFocus()
expect(!w.inspectorVisible && !w.panels.toolbar, "PDF focus")
w.toggleFocus()
expect(w.inspectorVisible && w.panels.toolbar, "PDF notes restored")
let pdfView = DocumentPDFView()
pdfView.document = w.readablePDF
w.pdfView = pdfView
pdfView.setCurrentSelection(w.readablePDF!.findString("Local", withOptions: []).first!, animate: false)
w.highlight()
expect(w.save(), "save highlight")
let annotated = w.readablePDF!.page(at: 0)!.annotations.count
w.undo()
expect(w.readablePDF!.page(at: 0)!.annotations.count < annotated && w.isDirty, "undo PDF")
w.undo(true)
expect(w.readablePDF!.page(at: 0)!.annotations.count == annotated && !w.isDirty, "redo PDF")
w.closeFileWithoutPrompt()
print("PDF history OK")

func exportedPDF() throws -> PDFDocument {
    waitFor { w.canExportPDF }
    var result: Result<Data,Error>?
    w.generatePDF { result = $0 }
    waitFor { result != nil }
    let data = try result!.get()
    guard let pdf = PDFDocument(data:data) else { throw OfficeError("Invalid export") }
    return pdf
}

func testPDFExports() throws {
    for ext in ["xlsx","pptx"] {
        let url = dir.appendingPathComponent("中文导出."+ext)
        let version = try FileVersion(url)
        w.open(url)
        let slides = ext == "pptx"
        if slides { win.contentView = w.slideCanvas!.view }
        waitFor { !w.previewBusy }
        let pdf = try exportedPDF()
        expect(pdf.pageCount == 2, "all slides or all worksheet pages")
        for (i, phrase) in ["接口变化，又到付款日。","甲方与乙方"].enumerated() {
            let hits = pdf.findString(phrase,withOptions:[])
            expect(hits.count == 1 && hits[0].string == phrase && hits[0].pages[0] === pdf.page(at:i),
                   "exact PDFKit selection on page \(i+1) in \(ext)")
        }
        expect(pdf.page(at:1)?.string?.contains("窗口") == true, "second page glyph map")
        if slides {
            // Compare slide-relative strokes, not screen pixels at the current zoom.
            let pens = """
                const root = thumb ? document.querySelector('#slides button>div')?.shadowRoot : document.querySelector('#paper');
                const lines = [...(root?.querySelectorAll("line[marker-end]") || [])];
                if (lines.length !== 2) return "missing";
                const pen = line => [Number(line.getAttribute('stroke-width')), ...line.getAttribute('stroke-dasharray').split(/[ ,]+/).map(Number)];
                const a = pen(lines[0]), b = pen(lines[1]);
                return String(b[0] === 2 && b.length === 3 && a.every((x,i)=>Math.abs(x*635-b[i])<0.001));
                """
            expect(js(pens, ["thumb":false]) == "true", "mirrored nested group pen and dash lengths")
            w.toggleSlideOverview()
            waitFor { js(pens, ["thumb":true]) == "true" }
            w.toggleSlideOverview()
            // A giant arrow can leave every string searchable while hiding the text.
            let page = pdf.page(at:0)!
            let bitmap = NSBitmapImageRep(data: page.thumbnail(of:NSSize(width:480,height:270), for:.mediaBox).tiffRepresentation!)!
            var green = 0
            for y in stride(from:0,to:bitmap.pixelsHigh,by:6) {
                for x in stride(from:0,to:bitmap.pixelsWide,by:6) {
                    if let c = bitmap.colorAt(x:x,y:y)?.usingColorSpace(.sRGB), c.greenComponent - c.redComponent > 0.45 {
                        green += 1
                    }
                }
            }
            expect(green < bitmap.pixelsHigh * bitmap.pixelsWide / 3600, "PDF arrows do not obscure slide")
            let metrics = #"""
            const svg = document.querySelector('#paper svg'), p = svg.querySelector('[data-edit]');
            const range = document.createRange();range.selectNodeContents(p);
            const lines = new Set([...range.getClientRects()].map(r=>Math.round((r.top-p.getBoundingClientRect().top)/svg.getBoundingClientRect().width*100)));
            return JSON.stringify([svg.style.width,p.offsetWidth,p.offsetHeight,lines.size]);
            """#
            let initial = js(metrics)
            for z in [60,140,200,100] {
                w.setZoom(z)
                expect(js(metrics) == initial,"slide line breaks unchanged at \(z)%")
                let width = Double(js("return String(document.querySelector('#paper svg').getBoundingClientRect().width)"))!
                expect(abs(width - pdf.page(at:0)!.bounds(for:.mediaBox).width * Double(z)/100) < 1,"slide PDF width")
            }
            let title = "工作方向目标汇总"
            expect(pdf.findString(title,withOptions:[]).first?.string == title, "bold CJK literal PDF text, including 工 and 目")
            w.selectSlide(1)
            waitFor { !w.previewBusy }
            let checks = #"""
            const shape = id=>document.querySelector('#paper [data-pptx-shape-id="'+id+'"]');
            const short = shape(10).querySelector('span'), long = shape(11).querySelector('span');
            const rows = span=>{
                const r = document.createRange(); r.selectNodeContents(span);
                return new Set([...r.getClientRects()].map(b=>Math.round(b.top))).size;
            };
            const line = shape(9).querySelector("line"), m = line.getCTM();
            const pen = Number(line.getAttribute("stroke-width"))/line.ownerSVGElement.getCTM().a;
            return String(rows(short)===1 && rows(long)===2 && short.style.fontFamily.includes("微软雅黑") &&
                Number(long.style.lineHeight)>1 && short.style.opacity==="0.5" && short.style.color==="rgb(34, 51, 68)" &&
                Math.abs(Math.hypot(m.a,m.b)*pen-2)<0.001 && Math.abs(Math.hypot(m.c,m.d)*pen-2)<0.001);
            """#
            expect(js(checks) == "true", "CJK wrap, font, color, alpha and nonuniform arrow scaling")
            w.selectSlide(0)
            waitFor { !w.previewBusy }
            w.moveSlide(1)
            expect(!w.canExportPDF && w.save(),"save changed page order before exporting")
            let reordered = try exportedPDF()
            expect(reordered.page(at:0)?.string?.contains("窗口") == true,"export latest order")
        } else {
            expect(pdf.string?.contains("$120.00") == true && pdf.string?.contains("200") == false,"sheet values and hidden row")
            w.toggleSheetLayout()
            waitFor { !w.previewBusy }
            let preview = try exportedPDF()
            expect(preview.string == pdf.string && preview.string == w.preview?.string,"grid and preview export agree")
            w.selectSheet(1)
            let other = try exportedPDF()
            expect(other.pageCount == 1 && other.string?.contains("保留内容") == true && other.string?.contains("接口") == false,
                   "only the selected worksheet")
            expect(try FileVersion(url) == version,"export did not modify workbook")
        }
        w.closeFileWithoutPrompt()
        win.contentView = nil
    }
    print("Excel and PPT PDF export, pagination, zoom, exact Chinese selection and search OK")
}
try testPDFExports()
