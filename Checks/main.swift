import AppKit
import PDFKit

func check(_ condition: Bool, _ message: String) throws {
    if !condition { throw OfficeError(message) }
}

func fails(_ work: () throws -> Void) -> Bool {
    do { try work(); return false }
    catch { return true }
}

func tryCount(_ work: () throws -> Int) -> Int { (try? work()) ?? -1 }

func checkOfflineCalculation(_ folder: URL, resources: URL) throws {
    let sample = folder.appendingPathComponent("样例.xlsx")
    let package = try OfficePackage(sample)
    let summaryPath = "xl/worksheets/sheet2.xml"
    let sourcePath = "xl/worksheets/sheet1.xml"
    let summary = try package.xml(summaryPath)
    let source = try package.xml(sourcePath)
    let row = summary.rootElement()!.child("sheetData")!.child("row")!
    let description = ##""商品数量 "&TEXT(费用!B2,"#,##0")&" 件，合计 "&B1&" 元""##
    for (address, expression) in [("B1", "SUM(费用!B1:B3)"), ("C1", "_xlfn.XLOOKUP(\"华东\",费用!A2:A3,费用!B2:B3)"),
                                  ("D1", "IF(费用!B2>130,\"更新\",\"未更新\")"),
                                  ("E1", description), ("F1", "=" + description)] {
        let cell = row.newChild("c")
        cell.setAttr("r", address)
        let formula = cell.newChild("f")
        formula.setText(expression)
        cell.addChild(formula)
        let result = cell.newChild("v")
        result.setText("0")
        cell.addChild(result)
        row.addChild(cell)
    }
    let filter = source.rootElement()!.newChild("autoFilter")
    filter.setAttr("ref", "A1:D4")
    source.rootElement()!.insert(filter, before: source.rootElement()!.child("mergeCells"))
    try package.save([summaryPath: summary, sourcePath: source])
    let version = try FileVersion(sample)
    let styles = try package.data("xl/styles.xml")
    let workbook = try Workbook(sample)
    let calculator = SpreadsheetCalculator(resources: resources)
    try workbook.edit(CellAddress("B2")!, sheet: 0, text: "140", kind: .number)
    let operation = calculator.start(workbook.package.snapshot(updating: workbook.previewParts)) { _ in }
    operation.waitUntilFinished()
    guard let result = operation.result else { throw OfficeError("缺少离线计算结果。") }
    try workbook.applyCalculation(result.get())
    let draft = try workbook.worksheet(1)
    try check(draft.value(CellAddress("B1")!).text == "232", "SUM across sheets before saving")
    try check(draft.value(CellAddress("C1")!).text == "140", "XLOOKUP")
    try check(draft.value(CellAddress("D1")!).text == "更新", "cached UTF-8 string")
    let resultPDF = try sheetPDF(workbook, 1)
    try check(resultPDF.string?.contains("232") == true && resultPDF.string?.contains("140") == true,
              "sheet preview must show recomputed cross-sheet caches before save")
    try check(try FileVersion(sample) == version, "calculation and preview must leave the original unchanged")
    try workbook.save()
    let reopened = try Workbook(sample)
    let reopenedSummary = try reopened.worksheet(1)
    try check(reopenedSummary.value(CellAddress("B1")!).text == "232", "cache persisted on reopen")
    try check(reopenedSummary.value(CellAddress("B1")!).formula == "SUM(费用!B1:B3)", "formula retained")
    for label in ["E1", "F1"] {
        let value = reopenedSummary.value(CellAddress(label)!)
        try check(value.text == "商品数量 140 件，合计 232 元" && value.formula == description,
                  "UTF-8 concatenation and a single editor equals sign in \(label)")
    }
    let saved = try FileVersion(sample)
    let invalid = OfficePackage(base: reopened.package, parts: [summaryPath: Data("<x>商品&A1</x>".utf8)])
    try check(fails { try invalid.save([:]) }, "malformed XML should block replacement")
    try check(try FileVersion(sample) == saved, "invalid XML changed the original file")
    try check(try reopened.package.data("xl/styles.xml") == styles, "style part changed")
    let savedFilter = try reopened.package.xml(sourcePath).rootElement()?.child("autoFilter")?.attr("ref")
    try check(savedFilter == "A1:D4", "filter range persisted")
    try checkDecimalArithmetic(folder, calculator)
    try checkMoreFormulas(reopened, calculator)
    try checkAdvanced(folder, calculator)
    print("XLSX: offline cross-sheet calculation, result caches, formulas, styles and filter persisted")
}

func checkDecimalArithmetic(_ folder: URL, _ calculator: SpreadsheetCalculator) throws {
    let file = folder.appendingPathComponent("decimals.xlsx")
    try FileManager.default.copyItem(at: folder.appendingPathComponent("样例.xlsx"), to: file)
    let book = try Workbook(file)
    func put(_ ref: String, _ text: String, _ sheet: Int = 1) throws {
        try book.edit(CellAddress(ref)!, sheet: sheet, text: text, kind: text.hasPrefix("=") ? .formula : .number, replaceFormula: true)
    }
    for i in 1...150 { try put("J\(i)", "0.1") }
    try put("K1", "0.1")
    try put("K2", "0.2")
    try put("K3", "=-0.3")
    try put("K4", "0.1", 0)
    try put("K5", "0.2", 0)
    try put("K6", "0.3", 0)
    try book.edit(CellAddress("K4")!, sheet: 1, text: "42", kind: .text)
    let cases = [
        ("0.1+0.2","0.3"), ("K1+K2+K3","0"), ("0.3-0.2","0.1"),
        ("SUM(J1:J150)","15"), ("SUM(K1:K6)","0"), ("SUM(费用!K4:K5)","0.3"),
        ("SUM(K1,K2)-0.3","0"), ("AVERAGE(K1:K2)","0.15"), ("SUBTOTAL(109,K1:K2)","0.3"),
        ("IF(L1=0.3,1,0)","1"), ("L1*10","3"), ("L1-0.3","0"), ("(1.2-1)*100","20"),
        ("0.1*0.2","0.02"), ("0.3/0.1","3"), ("10%+20%","0.3"),
        ("0.000000000000001+0.000000000000002","0.000000000000003"),
        ("1+0.000000000000001-1","0.000000000000001"),
        ("SUM(K1:K2,K1:K2)","0.6"), ("1/0","#DIV/0!"), ("SUM(L20:L20)","#DIV/0!"),
        ("SUMIF(K1:K2,\">0\")","0.3"), ("SUMIFS(K1:K2,K1:K2,\">0\")","0.3"),
        ("AVERAGEIF(K1:K2,\">0\")","0.15"), ("AGGREGATE(9,7,K1:K2)","0.3"),
        ("ROUND(1.005,2)","1.01"), ("ROUND(-1.005,2)","-1.01"),
        ("SUMPRODUCT(K1:K2,K1:K2)","0.05"), ("PRODUCT(K1:K2)","0.02"),
        ("IF(TRUE,K1+K2,0)","0.3"), ("SUM(K1:K2)=0.3","1")
    ]
    for (i,item) in cases.enumerated() { try put("L\(i+1)", "="+item.0) }
    try put("M1","=1/3")
    let job = calculator.start(book.package.snapshot(updating: book.previewParts)) { _ in }
    job.waitUntilFinished()
    try book.applyCalculation(job.result!.get())
    try book.save()
    let sheet = try Workbook(file).worksheet(1)
    for (i,item) in cases.enumerated() {
        let a = CellAddress("L\(i+1)")!
        let v = sheet.value(a)
        try check(v.formula == item.0, "decimal correction changed \(item.0)")
        try check(v.text == item.1, "\(item.0) cached \(v.text) instead of \(item.1)")
    }
    try check(Double(sheet.display(CellAddress("M1")!)) == 1.0 / 3, "non-terminating division")
    let a = CellAddress("L1")!
    let block = try GridBlock(sheet: sheet, selection: GridSelection(a))
    try check(block.plainText(in: sheet) == "0.3", "clipboard decimal result")
    try check(sheet.gridDisplay(a, style: sheet.cellStyle(a)).text == "0.3", "grid decimal result")
    print("XLSX: \(cases.count) decimal checks, formula retention, grid and clipboard OK")
}

func checkMoreFormulas(_ workbook: Workbook, _ calculator: SpreadsheetCalculator) throws {
    func put(_ label: String, _ value: String) throws {
        try workbook.edit(CellAddress(label)!, sheet: 1, text: value, kind: value.hasPrefix("=") ? .formula : .number, replaceFormula: true)
    }
    @discardableResult func calculate() throws -> [FormulaIssue] {
        let job = calculator.start(workbook.package.snapshot(updating: workbook.previewParts)) { _ in }
        job.waitUntilFinished()
        guard let updates = try job.result?.get() else { throw OfficeError("Missing formula results") }
        try workbook.applyCalculation(updates)
        return updates.values.flatMap(\.issues)
    }
    let sheet = try workbook.worksheet(1)
    for (i, number) in [4, 2, 8, 2].enumerated() {
        try put("A\(i+1)", String(number))
        try put("B\(i+1)", String(i + 11))
    }
    let cases: [(String, String)] = [
        ("ROWS(A1:B3)", "3"), ("COLUMNS(A1:B3)", "2"), ("ROW(A3)", "3"), ("COLUMN(B1)", "2"),
        ("ADDRESS(3,2)", "$B$3"), ("INDIRECT(\"B3\")", "13"), ("SUM(OFFSET(A1,1,0,2,1))", "10"),
        ("CHOOSE(2,7,9)", "9"), ("SWITCH(2,1,8,2,9,0)", "9"), ("LOOKUP(12,B1:B4,A1:A4)", "2"),
        ("RANK(4,A1:A4)", "2"), ("RANK.EQ(4,A1:A4)", "2"), ("RANK.AVG(2,A1:A4)", "3.5"),
        ("LARGE(A1:A4,2)", "4"), ("SMALL(A1:A4,2)", "2"), ("STDEV(A1:A4)", "2.82842712474619"),
        ("STDEV.S(A1:A4)", "2.82842712474619"), ("STDEV.P(A1:A4)", "2.44948974278318"),
        ("VAR.S(A1:A4)", "8"), ("VAR.P(A1:A4)", "6"), ("PERCENTILE.INC(A1:A4,0.5)", "3"),
        ("QUARTILE.INC(A1:A4,2)", "3"), ("SUMSQ(A1:A4)", "88"), ("MROUND(17,5)", "15"),
        ("CEILING.MATH(3.1)", "4"), ("FLOOR.MATH(3.1)", "3"), ("TRUNC(-12.34,1)", "-12.3"),
        ("QUOTIENT(17,5)", "3"), ("SIGN(-4)", "-1"), ("EVEN(3)", "4"), ("ODD(2)", "3"),
        ("EXP(0)", "1"), ("LOG(100,10)", "2"), ("LOG10(1000)", "3"), ("LN(1)", "0"),
        ("PI()", "3.141592653589793"), ("SIN(0)", "0"), ("COS(0)", "1"), ("TAN(0)", "0"),
        ("GCD(8,12)", "4"), ("LCM(8,12)", "24"), ("FACT(4)", "24"), ("COMBIN(4,2)", "6"),
        ("ISLOGICAL(TRUE)", "1"), ("ISERR(1/0)", "1"), ("ISNONTEXT(1)", "1"), ("ISODD(3)", "1"),
        ("ISEVEN(4)", "1"), ("ISFORMULA(A1)", "0"), ("ISREF(A1)", "1"), ("TYPE(A1)", "1"),
        ("N(TRUE)", "1"), ("T(\"abc\")", "abc"), ("TRUE()", "1"), ("FALSE()", "0"),
        ("XOR(TRUE,FALSE)", "1"), ("NA()", "#N/A"),
        ("EDATE(DATE(2024,1,31),1)", "45351"), ("EOMONTH(DATE(2024,2,1),0)", "45351"),
        ("YEARFRAC(DATE(2024,1,1),DATE(2025,1,1))", "1"), ("DATEDIF(DATE(2024,1,1),DATE(2024,3,1),\"m\")", "2"),
        ("DAYS360(DATE(2024,1,1),DATE(2024,3,1))", "60"), ("DATEVALUE(\"2024-01-02\")", "45293"),
        ("WEEKNUM(DATE(2024,1,1),2)", "1"), ("ISOWEEKNUM(DATE(2024,1,1))", "1"),
        ("WORKDAY(DATE(2024,1,5),1)", "45299"), ("NETWORKDAYS(DATE(2024,1,5),DATE(2024,1,9))", "3"),
        ("TIME(12,0,0)", "0.5"), ("TIMEVALUE(\"12:00\")", "0.5"), ("HOUR(0.5)", "12"),
        ("MINUTE(TIME(2,3,4))", "3"), ("SECOND(TIME(2,3,4))", "4"),
        ("CHAR(65)", "A"), ("CODE(\"A\")", "65"), ("UNICHAR(20013)", "中"), ("UNICODE(\"中\")", "20013"),
        ("REPT(\"中\",3)", "中中中"), ("PROPER(\"one two\")", "One Two"), ("CLEAN(\"a\"&CHAR(10)&\"b\")", "ab"),
        ("TEXTBEFORE(\"a-b\",\"-\")", "a"), ("TEXTAFTER(\"a-b\",\"-\")", "b"),
        ("NUMBERVALUE(\"1,234.5\")", "1234.5"), ("FIXED(12.345,2)", "12.35"),
        ("PMT(0,12,1200)", "-100"), ("PV(0,12,-100)", "1200"), ("FV(0,12,-100)", "1200"),
        ("NPV(0,A1:A4)", "16"), ("NPER(0,-100,1200)", "12")
    ]
    for (i, item) in cases.enumerated() { try put("C\(i+1)", "=" + item.0) }
    try put("D2", "=IF(COUNT(A1:A3)<ROWS(A1:A3),\"待补\",SUM(A1:A3))")
    try calculate()
    for (i, item) in cases.enumerated() {
        let value = sheet.display(CellAddress("C\(i+1)")!)
        let expected = item.1
        let correct: Bool
        if let x = Double(value), let y = Double(expected) { correct = abs(x - y) < 1e-9 }
        else { correct = value == expected }
        try check(correct, "\(item.0) got \(value), expected \(expected)")
    }
    try check(sheet.display(CellAddress("D2")!) == "14", "numeric subtotal")
    try put("A2", "")
    try calculate()
    try check(sheet.display(CellAddress("D2")!) == "待补", "missing price")
    try put("F1", "=SUBTOTAL(9,费用!B2:B4)")
    try put("F2", "=SUBTOTAL(109,费用!B2:B4)")
    try put("F3", "=AGGREGATE(14,7,费用!B2:B4,1)")
    try calculate()
    try check(sheet.display(CellAddress("F1")!) == "420" && sheet.display(CellAddress("F2")!) == "220", "manual hidden")
    let options = try workbook.worksheet(0).options(for: CellAddress("A1")!)
    try workbook.filter(options, values: ["华东"], sheet: 0)
    try calculate()
    try check(sheet.display(CellAddress("F1")!) == "340" && sheet.display(CellAddress("F2")!) == "140", "filtered totals")
    try check(sheet.display(CellAddress("F3")!) == "140", "aggregate filtered")
    try put("D3", "=IFERROR(NOT_A_FUNC(1),0)")
    let issues = try calculate()
    try check(issues.contains { $0.keep && $0.address.label == "D3" && $0.reason.contains("NOT_A_FUNC") }, "unknown diagnostic")
    print("XLSX: \(cases.count) additional functions, missing inputs and unknown function location OK")
}

func checkAdvanced(_ folder: URL, _ calculator: SpreadsheetCalculator) throws {
    let file = folder.appendingPathComponent("扩展公式.xlsx")
    var book = try Workbook(file)
    func put(_ ref: String, _ text: String, _ sheet: Int = 1) throws {
        try book.edit(CellAddress(ref)!, sheet: sheet, text: text, kind: text.hasPrefix("=") ? .formula : .number, replaceFormula: true)
    }
    func calculate() throws {
        let job = calculator.start(book.package.snapshot(updating: book.previewParts)) { _ in }
        job.waitUntilFinished()
        let updates = try job.result!.get()
        try book.applyCalculation(updates)
        let kept = updates.values.flatMap(\.issues).filter(\.keep)
        try check(Set(kept.map(\.id)) == ["数据!E1","数据!F1","汇总!A1"], "isolation: \(kept)")
    }
    func expect(_ ref: String, _ expected: String, _ sheet: Int = 1) throws {
        let value = try book.worksheet(sheet).value(CellAddress(ref)!).text
        let matches = value == expected || (Double(value).map { abs($0 - (Double(expected) ?? .infinity)) < 0.000001 } ?? false)
        try check(matches, "sheet \(sheet) \(ref) got \(value), expected \(expected)")
    }
    try put("B1","=SUM(报价表[金额])")
    try put("B2","=1/0")
    try put("B3","=IFERROR(B2,42)")
    try put("B4","=AGGREGATE(1,6,B1:B3)")
    try put("B5","=SUBTOTAL(9,报价表[金额])")
    try put("D1","3")
    try put("D2","=SEQUENCE(D1,2)")
    try put("G2","=SUM(D2#)")
    try put("G6","=N1:N4*2")
    try put("H10","=SUM(OFFSET(N1,1,0,2,1))")
    try put("H2","=FILTER(报价表[[数量]:[金额]],报价表[数量]>1)")
    try put("H6","=SORT(UNIQUE(N1:N4))")
    try put("K2","=TEXTSPLIT(\"甲,乙\",\",\")")
    try put("N1","2"); try put("N2","1"); try put("N3","2"); try put("N4","4")
    for (i,x) in [-100,60,60].enumerated() {
        try put("O\(i+1)",String(x))
        try put("P\(i+1)","=DATE(\(2024+i),1,1)")
    }
    let cases = [
        ("SUM(VSTACK(N1:N2,N3:N4))","9"), ("SUM(HSTACK(N1:N2,N3:N4))","9"),
        ("SUM(TAKE(N1:N4,2))","3"), ("SUM(DROP(N1:N4,2))","6"),
        ("SUM(CHOOSECOLS(N1:O3,2))","20"), ("SUM(CHOOSEROWS(N1:N4,2,4))","5"),
        ("COLUMNS(TRANSPOSE(N1:N4))","4"), ("ROWS(TOCOL(N1:O3))","6"), ("COLUMNS(TOROW(N1:O3))","6"),
        ("LET(price,100,qty,4,price*qty)","400"), ("WORKDAY.INTL(DATE(2026,12,11),1,1)","46370"),
        ("NETWORKDAYS.INTL(DATE(2026,12,11),DATE(2026,12,14),1)","2"), ("FORMULATEXT(B2)","=1/0"),
        ("ERROR.TYPE(B2)","2"), ("REGEXTEST(\"abc123\",\"[0-9]+\")","1"),
        ("REGEXEXTRACT(\"abc123\",\"[0-9]+\")","123"), ("REGEXREPLACE(\"abc123\",\"[0-9]+\",\"X\")","abcX"),
        ("IRR(O1:O3)","0.130662386"), ("XIRR(O1:O3,P1:P3)","0.130404004"),
        ("XNPV(0.1,O1:O3,P1:P3)","4.105043553"), ("RATE(12,-100,1000)","0.029228541"),
        ("IPMT(0.01,1,12,1000)","-10"), ("PPMT(0.01,1,12,1000)","-78.848788678"),
        ("MODE(N1:N4)","2"), ("PERCENTILE(N1:N4,0.5)","2"), ("QUARTILE(N1:N4,2)","2"),
        ("AVERAGEA(N1:N4)","2.25"), ("CEILING.PRECISE(2.1)","3"), ("FLOOR.PRECISE(2.1)","2"),
        ("INT(RAND())","0"), ("RANDBETWEEN(3,3)","3"), ("CONVERT(2,\"km\",\"m\")","2000"),
        ("SHEET()","2"), ("SHEETS()","2"), ("CELL(\"address\",B1)","$B$1"),
        ("MODE.SNGL(N1:N4)","2"), ("PERCENTILE.EXC(N1:N4,0.5)","2"), ("QUARTILE.EXC(N1:N4,2)","2"),
        ("STDEVP(N1:N4)","1.089724736"), ("VAR(N1:N4)","1.583333333"), ("VARP(N1:N4)","1.1875")
    ]
    for (i,item) in cases.enumerated() { try put("Q\(i+1)","="+item.0) }
    try calculate()
    for (i,item) in cases.enumerated() { try expect("Q\(i+1)",item.1) }
    try expect("E1","777",0); try expect("F1","888",0); try expect("A1","889")
    try expect("B1","500"); try expect("B2","#DIV/0!"); try expect("B3","42")
    try expect("B4","271"); try expect("B5","500")
    try expect("E4","6"); try expect("G2","21"); try expect("J2","400")
    try expect("G9","8"); try expect("H10","3")
    try expect("H6","1"); try expect("H8","4"); try expect("L2","乙")
    try book.save()
    book = try Workbook(file)
    try expect("E4","6")
    try check(try book.worksheet(0).value(CellAddress("C2")!).formula == "[@数量]*[@单价]", "table formula preserved")
    let savedXML = try book.package.xml("xl/worksheets/sheet2.xml").xmlString
    try check(savedXML.contains("_xlpm.price") && savedXML.contains("_xlfn.SEQUENCE(D1,2)") && savedXML.contains("_xlfn.ANCHORARRAY(D2)") &&
              savedXML.contains("_xlfn._xlws.FILTER(报价表"), "Excel storage syntax")
    try check(try book.worksheet(1).value(CellAddress("G2")!).formula == "SUM(D2#)", "spill editor syntax")
    try check(fails { try put("E3","99") }, "spill child was editable")
    try put("D1","1"); try put("A2","3",0)
    try calculate()
    try expect("B1","700"); try expect("J3","400"); try expect("E4",""); try expect("G2","3")
    try put("E3","99"); try put("D1","3")
    try calculate()
    try expect("D2","#SPILL!"); try expect("E3","99")
    try put("E3","")
    try calculate()
    try expect("E4","6")
    try put("D2","7")
    try expect("E4","")
    print("XLSX: table references, spill growth/shrink/obstruction, function values and error isolation OK")
}

func sheetPDF(_ workbook: Workbook, _ index: Int) throws -> PDFDocument {
    let snapshot = workbook.package.snapshot(updating: workbook.previewParts)
    let bytes = try SheetPreview.render(snapshot, path: workbook.sheets[index].path)
    guard let doc = PDFDocument(data: bytes), doc.pageCount > 0 else { throw OfficeError("Invalid worksheet PDF") }
    return doc
}

func checkLayout(_ url: URL) throws {
    let version = try FileVersion(url)
    let workbook = try Workbook(url)
    let initial = try sheetPDF(workbook, 0)
    let text = initial.string ?? ""
    try check(text.contains("12.50%") && text.contains("2025-12-11") && text.contains("$120.00"),
              "percentage, date and currency in preview")
    try check(text.contains("合并区") && !text.contains("200"), "merged cells and hidden rows")
    let sheet = try workbook.worksheet(0)
    let options = try sheet.options(for: CellAddress("A1")!)
    try workbook.filter(options, values: ["华东"], sheet: 0)
    try workbook.edit(CellAddress("B2")!, sheet: 0, text: "185", kind: .number)
    let filtered = try sheetPDF(workbook, 0)
    try check(filtered.string?.contains("$185.00") == true && filtered.string?.contains("2025-12-11") == false,
              "unsaved filter and edited value")
    try check(try FileVersion(url) == version, "preview must not save the working copy")

    // A 110pt merged label fits on the next page, but not in the
    // remaining 58pt here. It must not be clipped or extracted twice.
    let split = try Workbook(url)
    for (row,height) in [(1,350),(2,350),(3,50),(4,60)] {
        _ = try split.resizeRow(row,to:CGFloat(height),sheet:1)
    }
    try split.edit(CellAddress("A3")!, sheet:1, text:"Merged", kind:.text)
    try split.merge(GridSelection(CellAddress("A3")!,CellAddress("B4")!),sheet:1)
    let pages = try sheetPDF(split,1)
    try check(pages.pageCount == 2 && pages.page(at:1)?.string?.contains("Merged") == true &&
              pages.findString("Merged",withOptions:[]).count == 1, "keep merged label on one page")

    // Put a hidden sheet before the target, define a bounded print area and an explicit page break.
    let package = try OfficePackage(url)
    let main = try package.xml("xl/workbook.xml")
    let root = main.rootElement()!
    root.child("sheets")!.namedChildren("sheet")[0].setAttr("state", "hidden")
    let names = root.newChild("definedNames")
    let area = names.newChild("definedName")
    area.setAttr("name", "_xlnm.Print_Area")
    area.setAttr("localSheetId", "1")
    area.stringValue = "'另一页'!$A$1:$D$10"
    names.addChild(area)
    root.addChild(names)
    let target = try package.xml("xl/worksheets/sheet2.xml")
    let node = target.rootElement()!
    let page = node.newChild("pageSetup")
    page.setAttr("orientation", "landscape")
    page.setAttr("paperSize", "9")
    node.addChild(page)
    let breaks = node.newChild("rowBreaks")
    let brk = breaks.newChild("brk")
    brk.setAttr("id", "5")
    breaks.addChild(brk)
    node.addChild(breaks)
    let originalMain = try package.xml("xl/workbook.xml")
    let originalSheet = try package.xml("xl/worksheets/sheet2.xml")
    try package.save(["xl/workbook.xml": main, "xl/worksheets/sheet2.xml": target])
    let hidden = try Workbook(url)
    try hidden.edit(CellAddress("A7")!, sheet: 0, text: "Page2", kind: .text)
    try hidden.edit(CellAddress("A12")!, sheet: 0, text: "Outside", kind: .text)
    let printPDF = try sheetPDF(hidden, 0)
    try check(printPDF.pageCount == 2 && printPDF.page(at: 0)?.string?.contains("保留内容") == true &&
              printPDF.page(at: 1)?.string?.contains("Page2") == true && printPDF.string?.contains("Outside") == false,
              "visible sheet, print area and manual page break")
    try check(printPDF.page(at: 0)?.bounds(for: .mediaBox).width == 842, "A4 landscape width")
    try package.save(["xl/workbook.xml": originalMain, "xl/worksheets/sheet2.xml": originalSheet])
    print("XLSX: native layout, formats, unsaved data, filtered rows, hidden sheet, print area and pagination")
}

func render(_ file: URL, snapshot: OfficePackage.Snapshot? = nil) throws -> Data {
    let input = try OfficeLayout.Input(file, snapshot: snapshot, resources: URL(fileURLWithPath: CommandLine.arguments[2]))
    let renderer = OfficeLayout()
    var result: Result<Data, Error>?
    renderer.render(input) { result = $0 }
    while result == nil { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    return try result!.get()
}

func checkPanesAndMerges(_ url: URL) throws {
    let workbook = try Workbook(url)
    let sheet = try workbook.worksheet(0)
    func cell(_ text: String) -> CellAddress { CellAddress(text)! }
    func range(_ a: String, _ b: String) -> GridSelection { GridSelection(cell(a), cell(b)) }
    let original = sheet.document.xmlData
    try check(fails { try workbook.merge(range("A1", "B1"), sheet: 0) }, "merge must not discard data")
    try check(fails { try workbook.merge(range("C3", "C5"), sheet: 0) }, "merge across hidden rows")
    try check(fails { try workbook.merge(range("A5", "C5"), sheet: 0) }, "overlapping merge")
    try check(original == sheet.document.xmlData, "failed merge modified worksheet")
    try workbook.edit(cell("D8"), sheet: 0, text: "=B2*2", kind: .formula)
    try check(fails { try workbook.merge(range("C8", "D8"), sheet: 0) }, "protect secondary formula")
    try workbook.merge(range("D9", "D8"), sheet: 0)
    try check(sheet.mergedRange(at: cell("D9"))?.first == cell("D8"), "reverse range anchor")
    try workbook.merge(range("B6", "A6"), sheet: 0)
    try check(sheet.document.rootElement()?.child("mergeCells")?.attr("count") == "3", "merge count")
    try check(try workbook.unmerge(range("A5", "B6"), sheet: 0) == 2 && sheet.merges.count == 1, "remove selected merges only")
    try check(sheet.display(cell("A5")) == "合并区" && sheet.value(cell("D8")).formula == "B2*2", "retain original contents")
    try workbook.unmerge(GridSelection(cell("D9")), sheet: 0)
    try check(sheet.document.rootElement()?.child("mergeCells") == nil, "remove empty merge list")
    for (option, ref) in [(SheetFreeze.row, "A2"), (.column, "B1"), (.both, "B2"),
                          (SheetFreeze(rows: 3, columns: 2), "C4"), (SheetFreeze(rows: 3), "A4"),
                          (SheetFreeze(columns: 2), "C1"), (SheetFreeze(rows: 10, columns: 28), "AC11")] {
        try workbook.freeze(option, sheet: 0)
        let snapshot = try Workbook(package: OfficePackage(base: workbook.package, parts: workbook.previewParts))
        let restored = try snapshot.worksheet(0)
        let pane = restored.document.rootElement()?.child("sheetViews")?.child("sheetView")?.child("pane")
        try check(restored.frozen == option && pane?.attr("topLeftCell") == ref && pane?.attr("state") == "frozen", "freeze round trip")
        try check(SheetFreeze(before: cell(ref)) == option, "selection excludes boundary")
        try check(pane?.attr("xSplit") == (option.columns > 0 ? String(option.columns) : nil) &&
                  pane?.attr("ySplit") == (option.rows > 0 ? String(option.rows) : nil), "exact pane offsets")
        let selections = restored.document.rootElement()?.child("sheetViews")?.child("sheetView")?.namedChildren("selection") ?? []
        try check(selections.last?.attr("activeCell") == ref && selections.last?.attr("pane") == pane?.attr("activePane"),
                  "active pane and selection")
        if ref == "C4" {
            try check(selections.compactMap { $0.attr("sqref") } == ["C1", "A4", "C4"], "selection in each pane")
        }
        try check(try snapshot.worksheet(1).frozen.isEmpty, "other sheet not affected")
    }
    try check(fails { try workbook.freeze(SheetFreeze(rows: CellAddress.maxRow), sheet: 0) }, "reject invalid split")
    try workbook.freeze(.none, sheet: 0)
    try check(sheet.document.rootElement()?.child("sheetViews")?.child("sheetView")?.child("pane") == nil, "remove frozen pane")
    try workbook.freeze(.both, sheet: 1)
    try workbook.merge(range("A1", "D1"), sheet: 1)
    let other = try workbook.worksheet(1)
    try check(other.frozen == .both && other.merges.count == 1, "create missing views and merges")
    print("XLSX: row, column and combined freeze, merge safeguards and selective unmerge OK")
}

func checkSeries(_ url: URL) throws {
    let book = try Workbook(url)
    let sheet = try book.worksheet(0)
    func cell(_ label: String) -> CellAddress { CellAddress(label)! }
    func range(_ start: String, _ end: String) -> GridSelection { GridSelection(cell(start), cell(end)) }
    func fill(_ start: String, _ end: String, _ finish: String, repeatOnly: Bool = false) throws {
        let fill = GridFill(range(start, end), to: cell(finish), preferRows: true)!
        _ = try book.updateCells(fill.destination, pasting: fill.block(in: sheet, repeatOnly: repeatOnly), sheet: 0)
    }
    func display(_ label: String) -> String {
        let address = cell(label)
        return sheet.gridDisplay(address, style: sheet.cellStyle(address)).text
    }

    _ = try book.paste("1\t1.1\t-2\t001\n2\t1.3\t-4\t002", at: cell("A10"), sheet: 0)
    try fill("D11", "A10", "A14")
    try check(display("A12") == "3" && display("A14") == "5", "increment to five")
    try check(display("B14") == "1.9" && display("C14") == "-10" && display("D14") == "001", "decimal, decreasing, leading zeros")
    try fill("A10", "B11", "A8")
    try check(display("A8") == "-1" && display("B8") == "0.7", "reverse progression")
    try fill("A10", "A11", "A14", repeatOnly: true)
    try check(display("A14") == "1", "explicit copy")
    try fill("A10", "A10", "A14")
    try check(display("A14") == "1", "single number copied")
    _ = try book.paste("10\t13\n1\t2", at: cell("J10"), sheet: 0)
    try fill("J10", "K11", "H11")
    try check(sheet.display(cell("H10")) == "4" && display("H10") == "4.00" && display("I11") == "0", "left with independent row steps")
    _ = try book.paste("1\t3\t8", at: cell("J12"), sheet: 0)
    try fill("J12", "L12", "O12")
    try check(display("M12") == "1" && display("O12") == "8", "irregular series repeats")

    _ = try book.paste("45322\t45321\t45350\n45351\t45351\t45351", at: cell("A20"), sheet: 0)
    _ = try book.format(range("A20", "C21"), sheet: 0, change: .number(.date))
    _ = try book.format(range("A22", "C23"), sheet: 0, change: .border(.all))
    try fill("A20", "C21", "C24")
    try check(display("A22") == "2024-03-31" && display("A23") == "2024-04-30" && display("A24") == "2024-05-31", "calendar month ends")
    try check(display("B22") == "2024-03-30" && display("C22") == "2024-03-01", "short month and leap day")
    try check(sheet.cellStyle(cell("C22")).edges.count == 4 && sheet.value(cell("C22")).kind == .number, "date output keeps border and number type")
    try fill("A20", "B20", "A19", repeatOnly: true)
    try check(display("A19") == "2024-01-31", "repeat date retains date display")
    try fill("A20", "A21", "A18")
    try check(display("A18") == "2023-11-30", "reverse month end")
    try fill("C20", "C20", "C18")
    try check(display("C18") == "2024-02-26", "single date steps daily")
    _ = try book.paste("2024-02-28\t2024-03-06\n2024/1/31\t2024/2/29\n2024年2月28日\t2024年2月29日", at: cell("J20"), sheet: 0)
    try fill("J20", "K22", "N20")
    try check(display("L20") == "2024-03-13", "weekly date " + display("L20"))
    try check(display("L21") == "2024/3/31", "monthly date " + display("L21"))
    try check(display("L22") == "2024年3月1日", "Chinese date " + display("L22"))
    try book.edit(cell("A28"), sheet: 0, text: "=B1", kind: .formula)
    try check(fails { try fill("A20", "A21", "A28") }, "formula overwrite blocked")
    try check(display("A25").isEmpty && sheet.cellStyle(cell("A25")).number == 0, "failed fill is atomic")
    try book.edit(cell("B30"), sheet: 0, text: "=A30*2", kind: .formula)
    try book.edit(cell("B31"), sheet: 0, text: "=A31*2", kind: .formula)
    _ = try book.paste("1\n2", at: cell("A30"), sheet: 0)
    try fill("A30", "B31", "B33")
    try check(display("A33") == "4" && sheet.value(cell("B33")).formula == "A33*2", "formula and sequence in same block")
    let old = try book.package.xml(book.mainPath)
    let props = old.rootElement()!.newChild("workbookPr")
    props.setAttr("date1904", "1")
    old.rootElement()!.insert(props, before: old.rootElement()!.child("sheets"))
    let legacy = try Workbook(package: OfficePackage(base: book.package, parts: [book.mainPath: old.xmlData]))
    _ = try legacy.paste("43860\n43889", at: cell("A20"), sheet: 0)
    _ = try legacy.format(range("A20", "A21"), sheet: 0, change: .number(.date))
    let legacyGrid = try legacy.worksheet(0)
    let f = GridFill(range("A20", "A21"), to: cell("A22"), preferRows: true)!
    _ = try legacy.updateCells(f.destination, pasting: f.block(in: legacyGrid), sheet: 0)
    try check(legacyGrid.display(cell("A22")) == "43920", "1904 date system")
    print("XLSX: number and date series, reverse drag, repeat, mixed formulas, 1904 system and rollback")
}

func run() throws {
    NSApplication.shared.setActivationPolicy(.prohibited)
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let spreadsheet = folder.appendingPathComponent("样例.xlsx")
    let slides = folder.appendingPathComponent("样例.pptx")
    let pdf = folder.appendingPathComponent("批注样例.pdf")
    let extra = folder.appendingPathComponent("附页.pdf")
    try checkPanesAndMerges(spreadsheet)
    try checkSeries(spreadsheet)
    try checkLayout(spreadsheet)
    let workbook = try Workbook(spreadsheet)
    let first = try workbook.worksheet(0)
    let a1 = CellAddress("A1")!
    let b1 = CellAddress("B1")!
    let c1 = CellAddress("C1")!
    let d1 = CellAddress("D1")!
    let minimal = folder.appendingPathComponent("无样式.xlsx")
    let bare = try Workbook(minimal)
    let range = GridSelection(a1, d1)
    try check(try bare.format(range, sheet: 0, change: .number(.date)) == 4, "create styles")
    try check(try bare.format(range, sheet: 0, change: .number(.date)) == 0, "identical format reused")
    _ = try bare.format(range, sheet: 0, change: .fill("00BB77"))
    _ = try bare.format(range, sheet: 0, change: .fill(nil))
    _ = try bare.format(range, sheet: 0, change: .border(.all))
    _ = try bare.format(range, sheet: 0, change: .border(.none))
    try bare.save()
    let bareSheet = try Workbook(minimal).worksheet(0)
    try check(bareSheet.gridDisplay(a1, style: bareSheet.cellStyle(a1)).text == "2025-12-11" &&
              bareSheet.cellStyle(d1).fill == nil && bareSheet.cellStyle(d1).edges.isEmpty, "minimal XLSX styles persisted")
    let test = try Workbook(spreadsheet)
    let tab = try test.worksheet(0)
    let view = GridSelection(CellAddress("C3")!, CellAddress("F5")!)
    _ = try test.format(view, sheet: 0, change: .bold(true))
    try check(tab.cellStyle(CellAddress("F5")!).number == 2 && tab.cellStyle(CellAddress("F5")!).typeface.bold, "inherited column format")
    try check(!tab.cellStyle(CellAddress("E3")!).typeface.bold && !tab.cellStyle(CellAddress("C4")!).typeface.bold, "skip hidden rows and columns")
    let source = GridSelection(c1)
    let hidden = GridFill(source, to: CellAddress("C5")!, preferRows: true)!
    try check(fails { _ = try hidden.block(in: tab) }, "fill across hidden rows blocked")
    let start = CellAddress("I10")!
    try test.edit(start, sheet: 0, text: "=$A10+H$2+$C$3", kind: .formula)
    for (end, expected) in [("I8", "$A8+H$2+$C$3"), ("G10", "$A10+F$2+$C$3")] {
        let finish = CellAddress(end)!
        let fill = GridFill(GridSelection(start), to: finish, preferRows: true)!
        _ = try test.updateCells(fill.destination, pasting: fill.block(in: tab), sheet: 0)
        try check(tab.value(finish).formula == expected, "fill upward and leftward, mixed references")
    }
    print("XLSX: stylesheet creation, style reuse, visibility and reverse formula fill")
    let jump = CellAddress("AA100")!
    let otherSheet = try localCommand("/usr/bin/unzip", ["-p", spreadsheet.path, "xl/worksheets/sheet2.xml"])
    let stylesBefore = try workbook.package.data("xl/styles.xml")
    let otherSheetHits = try workbook.search("保留内容", in: 1, limit: 20)
    try check(otherSheetHits.map(\.location) == [.cell(sheet: 1, address: a1)], "search across worksheets")
    let formulaHits = try workbook.search("b1*2", in: 0, limit: 20)
    try check(formulaHits.map(\.location) == [.cell(sheet: 0, address: c1)], "search formula")
    let formattedHits = try workbook.search("12.50%", in: 0, limit: 20)
    try check(formattedHits.map(\.location) == [.cell(sheet: 0, address: CellAddress("D2")!)], "search displayed value")
    let hiddenHits = try workbook.search("200", in: 0, limit: 20)
    try check(hiddenHits.isEmpty, "search must skip hidden cells")
    let header = first.cellStyle(a1)
    try check(header.typeface.bold && header.typeface.size == 14 && header.fill != nil
              && header.edges["bottom"]?.style == "thick" && header.horizontal == .center, "sheet visual style")
    try check(first.rowHeight(1) == 32 && first.columnWidth(1) == 161 && first.isColumnHidden(5), "sheet row and column layout")
    let percent = CellAddress("D2")!
    let date = CellAddress("D3")!
    let currency = CellAddress("B2")!
    try check(first.gridDisplay(percent, style: first.cellStyle(percent)).text == "12.50%", "percent display")
    try check(first.gridDisplay(date, style: first.cellStyle(date)).text == "2025-12-11", "date display")
    try check(first.gridDisplay(currency, style: first.cellStyle(currency)).text == "$120.00", "currency display")
    try check(first.display(a1) == "原始文字" && first.value(c1).formula == "B1*2", "workbook read")
    try check(fails { try workbook.edit(c1, sheet: 0, text: "2", kind: .number) }, "formula protection")
    try check(fails { try workbook.edit(CellAddress("B5")!, sheet: 0, text: "2", kind: .number) }, "merge protection")
    try workbook.edit(a1, sheet: 0, text: " 新文本 & <标签> ", kind: .text)
    try workbook.edit(b1, sheet: 0, text: "42.5", kind: .number)
    try workbook.edit(jump, sheet: 0, text: "001", kind: .text)
    try workbook.save()
    let updated = try Workbook(spreadsheet)
    let worksheet = try updated.worksheet(0)
    try check(worksheet.display(a1) == " 新文本 & <标签> ", "spreadsheet persisted text")
    try check(worksheet.display(d1) == "原始文字", "shared string of unedited cell")
    let stylesAfter = try updated.package.data("xl/styles.xml")
    try check(stylesBefore == stylesAfter && worksheet.cellStyle(a1).fill != nil && worksheet.cellStyle(b1).number == 2,
              "original Excel formats must survive editing")
    try check(worksheet.gridDisplay(b1, style: worksheet.cellStyle(b1)).text == "42.50", "updated number has original style")
    try check(worksheet.display(b1) == "42.5" && worksheet.value(b1).kind == .number, "spreadsheet persisted number")
    try check(worksheet.value(c1).formula == "B1*2" && worksheet.display(c1) == "24", "formula XML and cached value")
    try check(worksheet.display(jump) == "001" && worksheet.value(jump).kind == .text, "spreadsheet created text cell")
    let otherAfter = try localCommand("/usr/bin/unzip", ["-p", spreadsheet.path, "xl/worksheets/sheet2.xml"])
    try check(otherSheet == otherAfter, "untouched worksheet differs")
    try updated.edit(b1, sheet: 0, text: "58", kind: .number)
    try updated.save()
    try workbook.edit(b1, sheet: 0, text: "99", kind: .number)
    try check(fails { try workbook.save() }, "external change protection")
    let conflictResult = try Workbook(spreadsheet).worksheet(0).display(b1)
    try check(conflictResult == "58", "conflict must not overwrite current file")
    let sheetEdit = try Workbook(spreadsheet)
    let filterSheet = try sheetEdit.worksheet(0)
    try check(fails { _ = try sheetEdit.paste("99\t80", at: b1, sheet: 0) }, "paste across formula must fail")
    try check(filterSheet.display(b1) == "58" && filterSheet.value(c1).formula == "B1*2", "blocked paste modified cells")
    let pasteCount = try sheetEdit.paste("001\t2.50\r\n\"line 1\nline 2\"\t=2+2\r\n", at: CellAddress("F6")!, sheet: 0)
    try check(pasteCount == 4, "paste grid dimensions")
    try check(filterSheet.display(CellAddress("F6")!) == "001" && filterSheet.value(CellAddress("F6")!).kind == .text,
              "leading-zero paste must stay text")
    try check(filterSheet.display(CellAddress("F7")!) == "line 1\nline 2" && filterSheet.value(CellAddress("G6")!).kind == .number,
              "quoted multiline paste and numeric values")
    try check(filterSheet.display(CellAddress("G7")!) == "=2+2" && filterSheet.value(CellAddress("G7")!).formula == nil,
              "pasted formula-like strings must stay literal")
    let copied = try GridBlock(sheet: filterSheet, selection: GridSelection(CellAddress("G7")!, CellAddress("F6")!))
    let plain = try ClipboardGrid.rows(from: copied.plainText(in: filterSheet))
    try check(plain == [["001", "2.50"], ["line 1\nline 2", "=2+2"]], "copy multiline cells")
    let merged = GridSelection(CellAddress("A3")!, CellAddress("B5")!)
    try check(fails { _ = try sheetEdit.updateCells(merged, pasting: nil, sheet: 0) }, "merged clear blocked")
    try check(filterSheet.display(CellAddress("A3")!) == "华南", "clear is atomic")
    try check(fails { _ = try sheetEdit.paste("1\t2", at: d1, sheet: 0) }, "hidden column protected")
    try check(filterSheet.display(d1) == "原始文字", "paste is atomic")
    let formula = try SheetChange.copiedFormula(#"=IF(A1="A1",SUM($A1:B$2),'费用'!$C$2)"#,
                                                from: c1, to: CellAddress("D3")!)
    try check(formula == #"=IF(B3="A1",SUM($A3:C$2),'费用'!$C$2)"#, "mixed references and strings")
    try check(fails { _ = try SheetChange.copiedFormula("=A1", from: c1, to: a1) }, "invalid copy offset")
    let options = try filterSheet.options(for: a1)
    try sheetEdit.filter(options, values: ["华东"], sheet: 0)
    try check(!filterSheet.isHidden(2) && filterSheet.isHidden(3) && filterSheet.isHidden(4), "filtered and manual rows")
    try check(fails { _ = try sheetEdit.paste("10", at: b1, sheet: 0) }, "guard against paste while filtered")
    try sheetEdit.save()
    let savedFilter = try Workbook(spreadsheet)
    let checkedSheet = try savedFilter.worksheet(0)
    try check(checkedSheet.hasValueFilters && checkedSheet.isHidden(3) && !checkedSheet.isHidden(2), "filter round-trip")
    let workbookXML = try savedFilter.package.xml("xl/workbook.xml")
    try check(workbookXML.rootElement()?.child("definedNames")?.child("definedName")?.stringValue == "'费用'!$A$1:$D$5",
              "standard workbook filter range")
    try savedFilter.clearFilters(sheet: 0)
    try check(!checkedSheet.isHidden(3) && checkedSheet.isHidden(4), "clear must preserve grouped manual rows")
    try savedFilter.save()
    let sizing = try Workbook(spreadsheet)
    let beforeSizingBook = try sizing.package.data("xl/workbook.xml")
    let sizedSheet = try sizing.worksheet(0)
    try check(sizedSheet.columnWidth(6) == 112 && sizedSheet.columnWidth(8) == 112, "column group fixture")
    try check(fails { _ = try sizing.resizeColumn(5, to: 140, sheet: 0) }, "hidden column must not change")
    let rowChanged = try sizing.resizeRow(2, to: 46.25, sheet: 0)
    let blankRowChanged = try sizing.resizeRow(10, to: 58, sheet: 0)
    let columnChanged = try sizing.resizeColumn(7, to: 172, sheet: 0)
    try check(rowChanged && blankRowChanged && columnChanged, "resize ordinary row, unused row and grouped column")
    try sizing.save()
    let sized = try Workbook(spreadsheet)
    let reopenedSize = try sized.worksheet(0)
    let afterSizingBook = try sized.package.data("xl/workbook.xml")
    let afterSizingStyles = try sized.package.data("xl/styles.xml")
    try check(reopenedSize.rowHeight(2) == 46.25 && reopenedSize.rowHeight(10) == 58
              && reopenedSize.rowHeight(1) == 32 && reopenedSize.isHidden(4), "saved row sizes and unaffected rows")
    try check(reopenedSize.columnWidth(7) == 172 && reopenedSize.columnWidth(6) == 112
              && reopenedSize.columnWidth(8) == 112 && reopenedSize.isColumnHidden(5), "saved width and neighboring columns")
    try check(reopenedSize.cellStyle(CellAddress("G12")!).number == 2
              && reopenedSize.cellStyle(CellAddress("H12")!).number == 2
              && beforeSizingBook == afterSizingBook && stylesBefore == afterSizingStyles,
              "sizing-only changes preserve workbook and style XML")
    let longNote = reopenedSize.value(CellAddress("F9")!).text
    try check(longNote.contains("\n第二段") && longNote.hasSuffix("完整内容结束。"), "full multiline cell value")
    print("XLSX: row and column sizes, adjacent styles, and full multiline cell content persisted")
    print("XLSX: round-trip, transactional paste, preserved formulas, saved filter and manually hidden row")

    let presentation = try Presentation(slides)
    let firstSlide = try presentation.slide(0)
    let untouched = try localCommand("/usr/bin/unzip", ["-p", slides.path, "ppt/slides/slide2.xml"])
    try check(presentation.paths.count == 2 && firstSlide.runs[0].text == "方案摘要", "presentation open")
    let acrossRuns = try presentation.search("摘要 · 保留", in: 0, limit: 20)
    try check(acrossRuns.map(\.location) == [.slide(index: 0, run: 0)], "PPT search spanning multiple text runs")
    let secondSlide = try presentation.search("保留的页面", in: 1, limit: 20)
    try check(secondSlide.map(\.location) == [.slide(index: 1, run: 0)], "PPT search locates the correct slide")
    try presentation.edit(slide: 0, run: 0, text: "已更新 & 校对")
    let editedHits = try presentation.search("已更新", in: 0, limit: 20)
    try check(editedHits.map(\.location) == [.slide(index: 0, run: 0)], "native search reads unsaved changes")
    try presentation.save()
    let rerun = try Presentation(slides).slide(0).runs
    try check(rerun[0].text == "已更新 & 校对" && rerun[1].text == " · 保留格式", "presentation text round-trip")
    let untouchedAfter = try localCommand("/usr/bin/unzip", ["-p", slides.path, "ppt/slides/slide2.xml"])
    try check(untouched == untouchedAfter, "untouched slide differs")
    do {
        let output = try render(slides)
        let preview = PDFDocument(data: output)
        try check(preview?.pageCount == 2, "offline preview count")
        try check(preview?.page(at: 0)?.string?.contains("已更新") ?? false, "preview contains changed presentation text")
        let imagePresentation = try Presentation(slides)
        let shared = try imagePresentation.imageData(slide: 0, picture: 0)
        try check(shared != nil && shared == (try? imagePresentation.imageData(slide: 1, picture: 0)), "PPT shared image fixture")
        let image = try SlideImage(folder.appendingPathComponent("替换图.jpg"))
        try imagePresentation.replaceImage(slide: 0, picture: 0, with: image)
        try imagePresentation.move(from: 0, to: 1)
        let beforeSlideSave = try FileVersion(slides)
        let draftSlides = try render(slides, snapshot: imagePresentation.previewSnapshot)
        try check(try FileVersion(slides) == beforeSlideSave, "PPT preview rewrote the original")
        try check(WordPreviewText.normalize(PDFDocument(data: draftSlides)?.page(at: 0)?.string ?? "").contains("保留的页面"),
                  "PPT reordered draft preview")
        try imagePresentation.save()
        let reordered = try Presentation(slides)
        let imageA = try reordered.imageData(slide: 0, picture: 0)
        let imageB = try reordered.imageData(slide: 1, picture: 0)
        try check(imageA == shared && imageB == image.data, "replacing shared image must keep untouched slide intact")
        let graphicTypes = try reordered.package.xml("[Content_Types].xml")
        try check(graphicTypes.rootElement()?.namedChildren("Override").contains { $0.attr("ContentType") == "image/jpeg" } == true,
                  "PPT replacement declared JPEG content type")
        let reorderedData = try render(slides)
        let reorderedPdf = PDFDocument(data: reorderedData)
        try check(WordPreviewText.normalize(reorderedPdf?.page(at: 0)?.string ?? "").contains("保留的页面")
                    && reorderedPdf?.page(at: 1)?.string?.contains("已更新") == true, "reordered PDF pages")
        for name in ["阅读样例.docx", "阅读样例.doc"] {
            let word = folder.appendingPathComponent(name)
            let before = try FileVersion(word)
            let renderedWord = try render(word)
            let wordPreview = PDFDocument(data: renderedWord)
            try check(wordPreview?.pageCount == 2, "\(name): page count")
            try check(wordPreview?.page(at: 0)?.string?.contains("Local Word preview") ?? false, "\(name): text extraction")
            try check(wordPreview?.page(at: 1)?.string?.contains("Second page text") ?? false, "\(name): second page")
            try check(wordPreview?.page(at: 0)?.string?.contains("Table cell") ?? false, "\(name): table text")
            if name.hasSuffix("docx") {
                try check(wordPreview?.page(at: 0)?.string?.contains("Layout sample header") ?? false, "DOCX: page header")
                let matches = WordPreviewText.find("第一页正文", in: wordPreview!)
                try check(matches.count == 1 && WordPreviewText.normalize(matches[0].string ?? "") == "第一页正文", "Chinese preview selection")
                try check(wordPreview?.page(at: 1)?.string?.hasSuffix("2") == true, "DOCX: page number")
                try check((wordPreview?.outlineRoot?.numberOfChildren ?? 0) >= 2, "DOCX: heading bookmarks")
                let drawing = wordPreview?.page(at: 0)?.pageRef
                let resources = drawing?.dictionary.flatMap { page -> CGPDFDictionaryRef? in
                    var resources: CGPDFDictionaryRef?
                    _ = CGPDFDictionaryGetDictionary(page, "Resources", &resources)
                    return resources
                }
                var images: CGPDFDictionaryRef?
                if let resources { _ = CGPDFDictionaryGetDictionary(resources, "XObject", &images) }
                try check(images != nil, "DOCX: embedded graphic in rendered page")
            }
            let after = try FileVersion(word)
            try check(before == after, "\(name): preview rewrote source")
        }
        let docx = folder.appendingPathComponent("阅读样例.docx")
        let editor = try WordDocument(docx)
        try check(tryCount { try editor.replace("Mixed Color", with: "Changed", all: false) } == 0, "must not cross styles")
        try check(tryCount { try editor.replace("Project Alpha", with: "Project Update & Review", all: false) } == 1,
                  "replace across adjacent runs with the same formatting")
        guard let selected = editor.selections(matching: "Update", allowMixedStyles: false).first else {
            throw OfficeError("Word selection unavailable")
        }
        try editor.update(selected, text: "Direct")
        guard let formatting = editor.selections(matching: "Direct", allowMixedStyles: true).first else {
            throw OfficeError("Word formatting selection unavailable")
        }
        try editor.apply(.italic, to: formatting)
        guard let sizeSelection = editor.selections(matching: "Direct", allowMixedStyles: true).first else {
            throw OfficeError("Word size selection unavailable")
        }
        try editor.apply(.size(18), to: sizeSelection)
        let originalWordVersion = try FileVersion(docx)
        let draftWord = try render(docx, snapshot: editor.previewSnapshot)
        let draftPage = PDFDocument(data: draftWord)?.page(at: 0)?.string ?? ""
        let beforeWordSave = try FileVersion(docx)
        try check(draftPage.contains("Project Direct & Review") && originalWordVersion == beforeWordSave,
                  "draft Word preview changed source before save")
        try editor.save()
        let wordParts = try OfficePackage(docx).xml("word/document.xml")
        let formattedRun = wordParts.rootElement()?.child("body")?.namedChildren("p").flatMap { $0.namedChildren("r") }
            .first { $0.child("t")?.stringValue == "Direct" }
        try check(formattedRun?.child("rPr")?.child("b") != nil && formattedRun?.child("rPr")?.child("i") != nil
                    && formattedRun?.child("rPr")?.child("sz")?.attr("w:val") == "36", "selected formatting in original")
        let edited = try render(docx)
        let editedPage = PDFDocument(data: edited)?.page(at: 0)?.string ?? ""
        try check(editedPage.contains("Project Direct & Review") && editedPage.contains("Mixed Color"), "edited Word preview")
        let longFile = folder.appendingPathComponent("长文.docx")
        let longPDF = PDFDocument(data: try render(longFile))!
        try check(longPDF.pageCount > 1 && longPDF.pageCount < 8, "automatic page count")
        for i in 1...80 {
            try check(WordPreviewText.find("Paragraph [\(i)]", in: longPDF).count == 1, "automatic pagination lost or duplicated paragraph \(i)")
        }
        print("Word: DOC read-only, DOCX headings, pagination, table, header, page fields, image and selection; edits persisted")
    }
    print("PPTX: slide order and independent replacement of previously shared image persisted")
    print("Search: matching sheet, cell, formula, formatted value, slide, and split text runs")

    let document = try LocalPDF(pdf)
    let page = document.document.page(at: 0)!
    let originalMediaBox = page.bounds(for: .mediaBox)
    let originalCropBox = page.bounds(for: .cropBox)
    if let selection = document.document.findString("Local", withOptions: []).first {
        try document.addHighlight(selection)
    } else {
        throw OfficeError("PDF sample selection missing")
    }
    try document.addNote("验收批注", page: page)
    try document.merge([extra])
    try document.save()
    let reopened = try LocalPDF(pdf).document
    try check(reopened.pageCount == 2, "PDF merge persisted")
    try check(reopened.page(at: 0)?.bounds(for: .mediaBox) == originalMediaBox
              && reopened.page(at: 0)?.bounds(for: .cropBox) == originalCropBox, "PDF geometry changed after saving")
    try check(reopened.page(at: 0)?.annotations.contains { $0.contents == "验收批注" } ?? false, "PDF note persisted")
    try check(reopened.page(at: 0)?.annotations.contains { $0.type == "Highlight" } ?? false, "PDF highlight persisted")
    try check(reopened.page(at: 1)?.string?.contains("Merged page") ?? false, "merged page contents")
    let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
    try check(Set(names) == Set(["样例.xlsx", "扩展公式.xlsx", "无样式.xlsx", "样例.pptx", "批注样例.pdf", "附页.pdf", "阅读样例.docx", "阅读样例.doc", "长文.docx", "替换图.png", "替换图.jpg"]), "unexpected file copies")
    print("PDF: native highlight, note and merge persisted; no extra local file copies")
}

do {
    if CommandLine.arguments.count == 4, CommandLine.arguments[2] == "--calculation-only" {
        NSApplication.shared.setActivationPolicy(.prohibited)
        try checkOfflineCalculation(URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true),
                                    resources: URL(fileURLWithPath: CommandLine.arguments[3], isDirectory: true))
    } else {
        try run()
    }
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
