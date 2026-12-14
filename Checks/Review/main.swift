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
open("tracked")
check(w.showReview && w.trackingWord && w.reviewItems.first?.author == "甲方","import Word tracking")
let paragraph = #"document.querySelector('p[data-review="1"]')"#
check(js("return \(paragraph).querySelector('del').dataset.old") == "30","redline deletion")
check(js("return \(paragraph).querySelector('ins').textContent") == "60","redline insertion")
w.wordCanvas?.reveal(1)
check(js("return String(\(paragraph).hasAttribute('data-focus-review'))") == "true","locate revision")
w.selectReviewView(.original)
wait("original mode") { js("return \(paragraph)?.textContent") == "验收后30日内付款。" }
w.selectReviewView(.final)
wait("final mode") { js("return \(paragraph)?.textContent") == "验收后60日内付款。" }
check(!w.isDirty,"view switches are non-destructive")
w.decideReview(w.reviewItems[0],accept:false)
check(w.reviewItems.isEmpty && w.save(),"reject and save")
check(try WordDocument(file("tracked")).cursorPage().text.string.contains("30日"),"rejection persisted")
w.undo()
check(w.reviewItems.count == 1 && w.save(),"undo saved decision")
w.closeFileWithoutPrompt()
print("Word redline selection and view switching OK")
open("edits")
w.trackWord(true)
wait("editable") { js("return String(!document.querySelector('div[inert]') && !!document.querySelector('p[data-ld]'))") == "true" }
func edit(_ a: Int, _ b: Int, _ value: String) {
    let ok = js("wordPage.place({i:1,start:\(a),end:\(b)});return String(document.execCommand('insertText',false,'\(value)'))")
    check(ok == "true","live input")
}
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
check(w.save(),"stop tracking")
let off = try WordDocument(file("edits"))
check(!off.review.tracking && off.review.items.count == 3,"stopping preserves changes")
w.closeFileWithoutPrompt()
print("Tracked typing, threaded comments, undo/redo and OOXML preservation OK")
