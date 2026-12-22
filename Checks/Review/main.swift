import AppKit
import PDFKit
import SwiftUI
import WebKit

NSApplication.shared.setActivationPolicy(.prohibited)
let dir = URL(fileURLWithPath:CommandLine.arguments[1])
func file(_ name: String) -> URL { dir.appendingPathComponent(name+".docx") }
let w = Workspace()
func check(_ ok: Bool, _ message: String) {
    if !ok { print("FAILED",message,w.message); exit(1) }
}
func wait(_ label: String, _ test: () -> Bool) {
    let end = Date().addingTimeInterval(15)
    while !test() && Date() < end { RunLoop.main.run(until:Date().addingTimeInterval(0.03)) }
    check(test(),label)
}
func js(_ script: String) -> String {
    var value: String?
    guard let canvas = w.wordCanvas else { check(false,"missing canvas"); return "" }
    canvas.view.callAsyncJavaScript(script,arguments:[:],in:nil,in:.defaultClient) { result in
        switch result {
        case .success(let data): value = data as? String ?? ""
        case .failure(let err): print(err); exit(1)
        }
    }
    wait("JavaScript response") { value != nil }
    return value!
}
let win = NSWindow(contentRect:NSRect(x:0,y:0,width:1150,height:760),styleMask:[.titled],backing:.buffered,defer:false)
func open(_ name: String) {
    w.open(file(name))
    check(w.wordCanvas != nil,"open "+name)
    win.contentView = w.wordCanvas!.view
    wait("pages") { w.wordPageCount > 0 }
}
func render(_ file: URL, mode: ReviewView) throws -> String {
    let input = try OfficeLayout.Input(file,review:mode)
    let renderer = OfficeLayout()
    var output: Result<Data,Error>?
    renderer.render(input) { output = $0 }
    wait("PDF render") { output != nil }
    let pdf = try output!.get()
    try pdf.write(to:dir.appendingPathComponent(mode.mode+".pdf"))
    return PDFDocument(data:pdf)?.string ?? ""
}
let output = file("redline")
let original = file("base"), updated = file("next")
let versions = try [FileVersion(original),FileVersion(updated)]
let base = try WordDocument(original)
let revised = try WordDocument(updated)
let comparison = try base.compared(to:revised,author:"乙方")
try comparison.writeComparison(to:output,other:updated)
check(try [FileVersion(original),FileVersion(updated)] == versions,"input contracts untouched")
check((try? comparison.writeComparison(to:updated,other:updated)) == nil,"no overwrite")
for accept in [true,false] {
    let c = try WordDocument(output)
    check(c.review.items.count == 3 && c.review.items[0].deleted == "30" && c.review.items[2].inserted == "20%","numeric and table changes")
    while let item = c.review.items.first { try c.review.decide(item,accept:accept) }
    check(c.cursorPage().text.string == (accept ? revised : base).cursorPage().text.string, "comparison decision")
}
let reverse = try revised.compared(to:base,author:"甲方")
while let item = reverse.review.items.first { try reverse.review.decide(item,accept:true) }
check(reverse.cursorPage().text.string == base.cursorPage().text.string,"deleted paragraph")
check((try? WordDocument(file("protected"))) == nil,"protected stays read only")
let paragraphTest = try WordDocument(original)
try paragraphTest.review.setTracking(true)
let line = paragraphTest.cursorPage().lines[1]
let after = NSMaxRange(line.range)
try paragraphTest.type("\n",range:NSRange(location:after,length:0),in:paragraphTest.cursorPage())
try paragraphTest.type("新条款",range:NSRange(location:after+1,length:0),in:paragraphTest.cursorPage())
paragraphTest.review.refresh()
check(paragraphTest.review.items.first?.inserted == "新条款","track return then continued input")
try paragraphTest.review.decide(paragraphTest.review.items[0],accept:false)
check(paragraphTest.cursorPage().text.string == base.cursorPage().text.string,"reject paragraph")
let trackedTest = try WordDocument(file("tracked"))
let protectedRange = (trackedTest.cursorPage().text.string as NSString).range(of:"60")
let prior = trackedTest.documentXML
check((try? trackedTest.type("99",range:protectedRange,in:trackedTest.cursorPage())) == nil && prior == trackedTest.documentXML,"protect another reviewer's pending insertion")
print("Comparison, table cells, insert/delete paragraphs and protected files OK")
let marked = try render(output,mode:.markup)
let clean = try render(output,mode:.final)
let old = try render(output,mode:.original)
check(marked.contains("30") && marked.contains("60"),"markup PDF "+marked)
check(clean.contains("60") && !clean.contains("30") && !clean.contains("10%"),"clean PDF "+clean)
check(old.contains("30") && !old.contains("60") && !old.contains("新增"),"original "+old)
print("PDF redline / clean / original OK")
let paragraph = #"document.querySelector('p[data-review="1"]')"#
func edit(_ a: Int, _ b: Int, _ value: String) {
    let ok = js("wordPage.place({i:1,start:\(a),end:\(b)});return String(document.execCommand('insertText',false,'\(value)'))")
    check(ok == "true","live input")
}
try FileManager.default.copyItem(at: original, to: file("ordinary"))
open("objects")
func regionEdit(_ i: Int, _ start: Int, _ end: Int, _ text: String) {
    let ok = js("wordPage.place({i:\(i),start:\(start),end:\(end)});return String(wordPage.selection()?.i === \(i) && document.execCommand('insertText',false,'\(text)'))")
    check(ok == "true","edit mixed paragraph \(i)")
}
regionEdit(2,3,5,"新名称")
regionEdit(2,0,2,"左边")
regionEdit(4,2,3,"页码")
regionEdit(7,0,3,"尾段")
regionEdit(8,3,5,"公开")
regionEdit(9,3,5,"注后")
regionEdit(10,3,5,"右边")
regionEdit(11,0,2,"序号")
regionEdit(12,3,5,"日期后")
regionEdit(13,3,5,"符号后")
regionEdit(14,3,5,"分栏后")
regionEdit(15,3,5,"换行后")
regionEdit(16,3,5,"图后")
regionEdit(17,3,5,"连字符后")
regionEdit(18,2,3,"末尾")
regionEdit(19,0,2,"普通")
regionEdit(21,3,5,"新条款")
regionEdit(22,0,2,"正文")
regionEdit(22,2,2,"🌱")
regionEdit(22,4,4,"追加")
regionEdit(23,0,2,"新标签")
regionEdit(3,0,2,"前面加长")
regionEdit(3,5,7,"后面")
RunLoop.main.run(until:Date().addingTimeInterval(1.0))
check(w.isDirty && w.save(),"mixed save")
w.closeFileWithoutPrompt()
let savedRegions = try WordDocument(file("objects")).cursorPage()
let expectedRegions = [
    2:["左边","新名称"], 3:["前面加长","后面"], 4:["第","页码"], 5:["目录前"], 7:["尾段"],
    8:["可见","公开"], 9:["引用","注后"], 10:["左侧","右边"], 12:["前缀","日期后"],
    13:["甲方","符号后"], 14:["之前","分栏后"], 15:["合同","换行后"], 16:["题注","图后"],
    17:["标题","连字符后"], 18:["首","末尾"], 21:["说明","新条款"]
]
for (i,labels) in expectedRegions {
    check(savedRegions.lines[i].regions.map(\.text) == labels,"preserve both sides of object \(i)")
}
let lines = savedRegions.lines
check(lines[2].paragraph.child("r")?.child("rPr")?.child("b") != nil &&
      lines[2].paragraph.namedChildren("r").compactMap { $0.child("br")?.attributeValue("type") } == ["page"],"page break and formatting")
check(lines[3].paragraph.hasDescendant("lastRenderedPageBreak") &&
      lines[4].paragraph.namedChildren("r").compactMap { $0.child("fldChar")?.attributeValue("fldCharType") } == ["begin","separate","end"] &&
      lines[4].paragraph.stringValue?.contains(" PAGE 12") == true &&
      lines[6].paragraph.stringValue == "目录项" && !lines[6].hasText,"field codes and cached results protected")
check(lines[8].paragraph.hasDescendant("vanish") && lines[8].paragraph.stringValue?.contains("隐藏") == true &&
      lines[9].paragraph.namedChildren("r").compactMap { $0.child("footnoteReference")?.attributeValue("id") } == ["1"] &&
      lines[10].paragraph.child("sdt")?.stringValue == "锁定" &&
      lines[11].paragraph.hasDescendant("numPr") && lines[11].paragraph.stringValue == "序号条款","hidden text, footnote, control, numbering")
check(lines[12].paragraph.child("fldSimple")?.attributeValue("instr") == "DATE" && lines[12].paragraph.child("fldSimple")?.stringValue == "2026" &&
      lines[13].paragraph.hasDescendant("sym") && lines[14].paragraph.hasDescendant("br") &&
      lines[15].paragraph.hasDescendant("cr") && lines[16].paragraph.hasDescendant("pict") &&
      lines[17].paragraph.hasDescendant("noBreakHyphen") && lines[18].paragraph.hasDescendant("rPrChange") &&
      lines[19].paragraph.stringValue == "普通容器" && !lines[20].hasText && lines[20].paragraph.stringValue == "锁定容器" &&
      lines[21].paragraph.child("hyperlink")?.attributeValue("anchor") == "section1","inline objects and protected blocks retained")
check(lines[22].paragraph.child("sdt")?.child("sdtPr")?.child("id")?.attributeValue("val") == "89" &&
      lines[22].paragraph.stringValue == "正文🌱追加" && lines[23].paragraph.child("smartTag")?.stringValue == "新标签" &&
      !lines[24].hasText,"unbound controls and smart tags editable, bindings protected")
let guardDoc = try WordDocument(file("objects"))
let guardPage = guardDoc.cursorPage()
let initialXML = guardDoc.documentXML
for invalid in [guardPage.lines[2].range, guardPage.lines[6].range, guardPage.lines[20].range] {
    check((try? guardDoc.type("不可写",range:invalid,in:guardPage)) == nil && guardDoc.documentXML == initialXML,"disallow overwriting objects")
}
try guardDoc.format(.italic,range:NSRange(location:guardPage.lines[2].range.location+3,length:3),in:guardPage)
check(guardPage.lines[2].paragraph.namedChildren("r").last?.child("rPr")?.child("i") != nil && guardPage.lines[2].paragraph.hasDescendant("br"),"format after object")
open("objects")
check(js("return document.querySelector('p[data-review=\"12\"]').textContent") == "前缀2026日期后","display cached field after reopen")
check(js("return String(document.querySelectorAll('p[data-review=\"2\"]').length)") == "2","page break still displayed")
check(js("return String(!document.querySelector('p[data-review=\"6\"] [data-ld]') && !document.querySelector('p[data-ld=\"6\"]'))") == "true","TOC protected")
w.closeFileWithoutPrompt()
open("trackingObjects")
regionEdit(4,2,3,"张")
regionEdit(4,3,3,"纸")
wait("tracked edit next to field") { w.reviewItems.contains { $0.inserted == "张纸" } }
check(w.save(),"save tracked changes next to field")
w.closeFileWithoutPrompt()
let trackedField = try WordDocument(file("trackingObjects"))
check(trackedField.review.items.count == 1 && trackedField.review.items[0].deleted == "页","only text changed")
try trackedField.review.decide(trackedField.review.items[0],accept:false)
check(trackedField.cursorPage().lines[4].regions.map(\.text) == ["第","页"],"reject field-side edit")
print("Inline page breaks, fields, TOC, note references, controls, links, hidden text and revisions OK")


open("aligned")
check(js("return String(\(paragraph).isContentEditable && \(paragraph).querySelectorAll('.docx-tab-stop').length===2)") == "true","tabbed line editable")
check(js("return String(!document.querySelector('p[data-ld=\"3\"]'))") == "true","page break protected")
edit(7,9,"45")
wait("edit after two tabs") { w.isDirty }
RunLoop.main.run(until:Date().addingTimeInterval(0.9))
edit(10,12,"已核对")
check(js("wordPage.place({i:2,start:2,end:4});return String(document.execCommand('insertText',false,'附录'))") == "true","link text")
check(w.save(),"save aligned paragraph")
w.closeFileWithoutPrompt()
let aligned = try WordDocument(file("aligned"))
let text = "验收后金额\t\t45\u{2028}已核对日内付款。"
let alignedPage = aligned.cursorPage()
check(alignedPage.text.string.contains(text) && alignedPage.text.string.contains("详见附录说明"),"controls and link text round trip")
check(alignedPage.lines[2].paragraph.child("hyperlink")?.attributeValue("anchor") == "ref","preserve link destination")
let amount = NSRange(location:alignedPage.lines[1].range.location+7,length:2)
try aligned.format(.italic,range:amount,in:alignedPage)
let italic = alignedPage.lines[1].paragraph.namedChildren("r").filter { $0.child("rPr")?.child("i") != nil }
check(italic.count == 1 && WordDocument.contents(of:italic[0]) == "45","format after tabs")
try aligned.review.setTracking(true)
try aligned.type("新",range:NSRange(location:amount.location-1,length:4),in:aligned.cursorPage())
aligned.review.refresh()
check(aligned.review.items.count == 1,"review across inline controls")
try aligned.review.decide(aligned.review.items[0],accept:false)
check(aligned.cursorPage().text.string.contains(text),"reject restores tabs and soft break")
print("Word tab stops, line breaks, hyperlink text and protected page break OK")

open("ordinary")
check(!w.showReview && !w.trackingWord && w.reviewView == .final && !w.isDirty, "normal by default")
w.toggleWordReview()
w.selectReviewView(.original)
check(w.showReview && w.reviewView == .final && !w.trackingWord, "no read-only original for plain text")
w.toggleWordReview()
check(js("return String(\(paragraph).isContentEditable && !document.querySelector('del,ins'))") == "true","editable on page")
edit(3,5,"45")
wait("ordinary edit") { w.isDirty }
check(w.reviewItems.isEmpty && !w.trackingWord && w.save(), "normal save")
let ordinary = try WordDocument(file("ordinary"))
check(ordinary.review.items.isEmpty && !ordinary.review.tracking &&
      ordinary.cursorPage().text.string.contains("45日") && !ordinary.documentXML.contains("<w:ins ") &&
      !ordinary.documentXML.contains("<w:del "), "normal saved text without revision wrappers")
check(!ordinary.package.entries.contains("word/settings.xml"), "no tracking settings created")
w.closeFileWithoutPrompt()
open("ordinary")
check(!w.showReview && w.reviewView == .final && !w.trackingWord, "reopen normal")
check(js("return \(paragraph)?.textContent") == "验收后45日内付款。", "clean display after saving")
w.closeFileWithoutPrompt()
print("Ordinary Word typing and save without tracking OK")

open("tracked")
check(!w.showReview && w.trackingWord && w.reviewView == .final && w.reviewItems.first?.author == "甲方","preserve imported tracking in clean view")
check(js("return \(paragraph).textContent") == "验收后60日内付款。" &&
      js("return String(!document.querySelector('del,ins'))") == "true", "hide marks on initial display")
w.toggleWordReview()
check(w.showReview && w.reviewView == .markup, "explicit review")
wait("show redline") { js("return \(paragraph)?.querySelector('del')?.dataset.old") == "30" }
check(js("return \(paragraph).querySelector('del').dataset.old") == "30","redline deletion")
check(js("return \(paragraph).querySelector('ins').textContent") == "60","redline insertion")
w.wordCanvas?.reveal(1)
check(js("return String(\(paragraph).hasAttribute('data-focus-review'))") == "true","locate revision")
w.selectReviewView(.original)
wait("original mode") { js("return \(paragraph)?.textContent") == "验收后30日内付款。" }
check(js("return String(\(paragraph).isContentEditable)") == "false","before changes is for comparison")
w.toggleWordReview()
check(!w.showReview && w.reviewView == .final && w.trackingWord, "close review returns to clean editing")
wait("final mode") { js("return \(paragraph)?.textContent") == "验收后60日内付款。" }
check(!w.isDirty,"view switches are non-destructive")
w.decideReview(w.reviewItems[0],accept:false)
check(w.reviewItems.isEmpty && w.save(),"reject and save")
check(try WordDocument(file("tracked")).cursorPage().text.string.contains("30日"),"rejection persisted")
w.undo()
check(w.reviewItems.count == 1 && w.save(),"undo saved decision")
w.closeFileWithoutPrompt()
print("Word redline selection and view switching OK")
w.open(output)
win.contentView = w.wordCanvas!.view
w.toggleWordReview()
wait("switch on opening") { w.wordPageCount > 0 && js("return \(paragraph)?.querySelector('del')?.dataset.old") == "30" }
w.trackWord(false)
w.toggleWordReview()
check(!w.trackingWord && !w.showReview && w.reviewView == .final, "exit to normal editing")
w.closeFileWithoutPrompt()
open("tracked")
w.trackWord(false)
check(!w.trackingWord && !w.showReview && w.reviewView == .final && w.reviewItems.count == 1, "stop recording without opening sidebar")
w.closeFileWithoutPrompt()
open("edits")
w.trackWord(true)
wait("editable") { js("return String(!document.querySelector('div[inert]') && !!document.querySelector('p[data-ld]'))") == "true" }
check(w.trackingWord && w.showReview && w.reviewView == .markup, "opt in to redlining")
edit(3,5,"6"); edit(4,4,"0")
wait("recorded") { w.reviewItems.first?.inserted == "60" }
wait("reflow") { js("return \(paragraph)?.querySelector('del')?.dataset.old") == "30" }
_ = js("wordPage.place({i:1,start:3,end:5})")
wait("selected") { w.wordCanvas?.selected?.length == 2 }
w.addReviewNote("请核对账期。",range:w.wordCanvas?.selected)
check(w.reviewItems.count == 2 && w.reviewItems[1].commentID != nil,"comment selection")
w.addReviewNote("已核对。",range:nil,parent:w.reviewItems[1].commentID)
check(w.reviewItems.count == 3 && w.save(),"save tracked replacement and reply")
let saved = try WordDocument(file("edits"))
check(saved.review.tracking && saved.review.items.count == 3 && saved.review.items.last?.parentID == "0","thread and settings")
check(saved.documentXML.components(separatedBy:"<w:commentReference ").count == 3,"anchor main comment and reply")
check(try saved.package.data("word/media/kept.bin") == Data("roundtrip".utf8),"preserve unrelated parts")
w.undo(); w.undo()
check(w.reviewItems.count == 1 && w.save(),"undo saved comments")
let archive = try OfficePackage(file("edits"))
check(!archive.entries.contains("word/comments.xml") && !archive.entries.contains("word/commentsExtended.xml"),"no ghost parts")
w.undo(true); w.undo(true)
check(w.reviewItems.count == 3 && w.save(),"redo saved comments")
w.trackWord(false)
check(w.reviewView == .final && w.save(),"stop tracking and restore clean view")
let off = try WordDocument(file("edits"))
check(!off.review.tracking && off.review.items.count == 3,"stopping preserves changes")
w.closeFileWithoutPrompt()
print("Tracked typing, threaded comments, undo/redo and OOXML preservation OK")
open("edits")
check(!w.showReview && w.reviewView == .final && !w.trackingWord && w.reviewItems.count == 3, "existing history without recording")
check(js("return String(!document.querySelector('del,ins'))") == "true", "no markup by default after reopen")
let live = js("wordPage.place({i:2,start:0,end:2});return String(document.execCommand('insertText',false,'合同'))")
check(live == "true","normal input away from revision")
wait("edited without tracking") { w.isDirty }
check(w.save(), "save plain edit alongside existing revisions")
let mixed = try WordDocument(file("edits"))
check(!mixed.review.tracking && mixed.review.items.count == 3 && mixed.cursorPage().text.string.contains("合同期限"), "kept pending changes and comments")
w.closeFileWithoutPrompt()
print("Normal editing preserves previous comments and pending changes OK")

open("paper")
let verifyPaper = #"""
const pages = [...document.querySelectorAll("section.docx")];
const paragraph = document.querySelector('p[data-ld="0"]');
const leader = paragraph.querySelector('[data-leader="underscore"]');
const scale = pages[0].getBoundingClientRect().width / (595.3 / .75);
const x = (leader.getBoundingClientRect().right - paragraph.getBoundingClientRect().left) / scale;
const row = document.querySelector("tr");
return String(pages.length === 2 && Math.abs(x-400) < 1 && Math.abs(leader.offsetWidth-304) < 1 &&
    row.offsetHeight >= 38 && Math.abs(row.cells[0].offsetWidth-120) < 1 &&
    pages.every((p,i)=>p.querySelector("footer").textContent.trim() === (i+1)+"/2" &&
        p.querySelector("tr").classList.contains("ld-header") && p.offsetHeight === 1123) &&
    document.querySelector("tr[inert]") && !document.querySelector("tr[inert] [data-ld]") &&
    document.querySelectorAll("[data-ld]").length === 75);
"""#
for z in [100,60,200,140] {
    w.setZoom(z)
    check(js(verifyPaper) == "true","fixed grid, minimum row height, tabs, repeated header and page numbers at \(z)%")
}
RunLoop.main.run(until:Date().addingTimeInterval(0.7))
check(js(verifyPaper) == "true","stable after deferred WebKit tasks")
let paperPDF = try render(file("paper"),mode:.final)
check(paperPDF.contains("1/2") && paperPDF.contains("2/2"), "PDF follows paper pagination")
w.closeFileWithoutPrompt()
print("Word paper scale, tabs, fixed tables, repeated headers and fields OK")

// Inspect the actual exported file through PDFKit. Preview normalization
// would mask errors that other PDF readers and clipboard clients can see.
for mode in [ReviewView.final, .markup, .original] {
    let text = try render(file("copy"),mode:mode)
    let pdf = PDFDocument(url:dir.appendingPathComponent(mode.mode+".pdf"))!
    for phrase in ["接口变化，又到付款日。","甲方与乙方确认使用人。","又一个窗口。"] {
        check(text.contains(phrase) && pdf.findString(phrase,withOptions:[]).first?.string == phrase,
              "verbatim CJK selection and search: " + phrase)
    }
    check(!text.contains("接又"),"no radical substitution")
}
let authored = try render(file("radical"),mode:.final)
check(authored.contains("部首符号⼜"),"literal radical unchanged")
print("PDF CJK copy and search in Songti and PingFang, literal radicals and punctuation OK")
