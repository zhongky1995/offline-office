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

func run() throws {
    let folder = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
    let spreadsheet = folder.appendingPathComponent("样例.xlsx")
    let slides = folder.appendingPathComponent("样例.pptx")
    let pdf = folder.appendingPathComponent("批注样例.pdf")
    let extra = folder.appendingPathComponent("附页.pdf")
    let workbook = try Workbook(spreadsheet)
    let first = try workbook.worksheet(0)
    let a1 = CellAddress("A1")!
    let b1 = CellAddress("B1")!
    let c1 = CellAddress("C1")!
    let d1 = CellAddress("D1")!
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
    if let application = LibreOffice.application {
        let layoutData = try LibreOffice.render(spreadsheet, as: .sheets, using: application)
        let sheetLayout = PDFDocument(data: layoutData)
        try check(sheetLayout?.pageCount == 2, "one rendered page per spreadsheet sheet")
        let gridText = sheetLayout?.page(at: 0)?.string ?? ""
        try check(gridText.contains("12.50%") && gridText.contains("2025-12-11") && gridText.contains("$120.00"),
                  "LibreOffice layout displays saved number formatting")
        let output = try LibreOffice.render(slides, as: .slides, using: application)
        let preview = PDFDocument(data: output)
        try check(preview?.pageCount == 2, "LibreOffice preview count")
        try check(preview?.page(at: 0)?.string?.contains("已更新") ?? false, "LibreOffice opened changed presentation")
        let imagePresentation = try Presentation(slides)
        let shared = try imagePresentation.imageData(slide: 0, picture: 0)
        try check(shared != nil && shared == (try? imagePresentation.imageData(slide: 1, picture: 0)), "PPT shared image fixture")
        let image = try SlideImage(folder.appendingPathComponent("替换图.jpg"))
        try imagePresentation.replaceImage(slide: 0, picture: 0, with: image)
        try imagePresentation.move(from: 0, to: 1)
        try imagePresentation.save()
        let reordered = try Presentation(slides)
        let imageA = try reordered.imageData(slide: 0, picture: 0)
        let imageB = try reordered.imageData(slide: 1, picture: 0)
        try check(imageA == shared && imageB == image.data, "replacing shared image must keep untouched slide intact")
        let graphicTypes = try reordered.package.xml("[Content_Types].xml")
        try check(graphicTypes.rootElement()?.namedChildren("Override").contains { $0.attr("ContentType") == "image/jpeg" } == true,
                  "PPT replacement declared JPEG content type")
        let reorderedData = try LibreOffice.render(slides, as: .slides, using: application)
        let reorderedPdf = PDFDocument(data: reorderedData)
        try check(reorderedPdf?.page(at: 0)?.string?.contains("保留的页面") == true
                    && reorderedPdf?.page(at: 1)?.string?.contains("已更新") == true, "reordered PDF pages")
        for name in ["阅读样例.docx", "阅读样例.doc"] {
            let word = folder.appendingPathComponent(name)
            let before = try FileVersion(word)
            let renderedWord = try LibreOffice.render(word, as: .word, using: application)
            let wordPreview = PDFDocument(data: renderedWord)
            try check(wordPreview?.pageCount == 2, "\(name): page count")
            try check(wordPreview?.page(at: 0)?.string?.contains("Local Word preview") ?? false, "\(name): text extraction")
            try check(wordPreview?.page(at: 1)?.string?.contains("Second page text") ?? false, "\(name): second page")
            try check(wordPreview?.page(at: 0)?.string?.contains("Layout sample header") ?? false, "\(name): page header")
            try check(wordPreview?.page(at: 0)?.string?.contains("Table cell") ?? false, "\(name): table text")
            if name.hasSuffix("docx") {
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
        let draftWord = try LibreOffice.render(docx, as: .word, using: application, draft: editor.previewParts)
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
        let edited = try LibreOffice.render(docx, as: .word, using: application)
        let editedPage = PDFDocument(data: edited)?.page(at: 0)?.string ?? ""
        try check(editedPage.contains("Project Direct & Review") && editedPage.contains("Mixed Color"), "edited Word preview")
        print("Word: DOC and DOCX rendered headings, table, header and image; direct text and selected formatting persisted")
    } else {
        throw OfficeError("LibreOffice missing for end-to-end preview")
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
    try check(Set(names) == Set(["样例.xlsx", "样例.pptx", "批注样例.pdf", "附页.pdf", "阅读样例.docx", "阅读样例.doc", "替换图.png", "替换图.jpg"]), "unexpected file copies")
    print("PDF: native highlight, note and merge persisted; no extra local file copies")
}

do {
    try run()
} catch {
    FileHandle.standardError.write(Data((error.localizedDescription + "\n").utf8))
    exit(1)
}
