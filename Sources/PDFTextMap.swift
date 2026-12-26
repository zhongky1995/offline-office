import Foundation
import CoreGraphics
import CoreText

/// Correct the text layer of a freshly generated Quartz PDF only. Never
/// rewrite an imported PDF, its drawing commands, or the embedded font.
enum PDFTextMap {
    // Quartz sometimes chooses a radical when several scalars share a glyph.
    // Match the actual font, not the radical's name or Unicode decomposition.
    // In Songti SC, for example, U+2F1C shares the glyph for 口, not 又.
    private static func substitutions(fontName: String, source: Set<UInt16>) -> [UInt16:UInt16] {
        let font = CTFontCreateWithName(fontName as CFString, 12, nil)
        guard CTFontCopyPostScriptName(font) as String == fontName else { return [:] }
        let radicals = Array(UInt16(0x2E80)...0x2FDF)
        let codes = Array(source) + radicals
        var glyphs = [CGGlyph](repeating: 0, count: codes.count)
        CTFontGetGlyphsForCharacters(font, codes, &glyphs, codes.count)
        var characters = [CGGlyph:UInt16]()
        for (code,glyph) in zip(codes,glyphs).prefix(source.count) where glyph != 0 {
            // Ambiguous in this document, including a literal radical.
            characters[glyph] = characters[glyph] == nil ? code : 0
        }
        var result = [UInt16:UInt16]()
        for (code,glyph) in zip(radicals,glyphs.suffix(radicals.count)) {
            if let char = characters[glyph], char >= 0x3400 { result[code] = char }
        }
        return result
    }

    private static func corrected(_ data: Data, using replacements: [UInt16:UInt16]) -> Data? {
        guard !replacements.isEmpty, let text = String(data:data, encoding:.ascii) else { return nil }
        var lines = text.components(separatedBy:"\n")
        var changed = false, ranges = false, singles = false
        for i in lines.indices {
            let line = lines[i]
            if line.hasSuffix(" beginbfrange") { ranges = true; continue }
            if line.hasSuffix(" beginbfchar") { singles = true; continue }
            if line == "endbfrange" || line == "endbfchar" { singles = false; ranges = false; continue }
            guard ranges || singles else { continue }
            let fields = line.split(whereSeparator:{ $0 == "<" || $0 == ">" || $0.isWhitespace })
            // Only individual mappings. Never shift a range or a ligature.
            guard (ranges && fields.count == 3 && fields[0] == fields[1]) || (singles && fields.count == 2),
                  let last = fields.last, last.count == 4, let code = UInt16(last,radix:16),
                  let replacement = replacements[code], let start = line.lastIndex(of:"<") else { continue }
            lines[i] = String(line[..<start]) + String(format:"<%04X>",replacement)
            changed = true
        }
        return changed ? Data(lines.joined(separator:"\n").utf8) : nil
    }

    struct Characters {
        fileprivate var values = Set<UInt16>()

        mutating func add(_ string: String) {
            for code in string.utf16 {
                switch code {
                case 0x2E80...0x2FDF, 0x3400...0x9FFF, 0xF900...0xFAFF: values.insert(code)
                default: break
                }
            }
        }
    }

    private struct FontUse {
        let name: String
        let map: Data
        var pages: [Int]
    }

    // WebKit may draw translucent text inside a Form XObject. Its fonts
    // need not appear in the page's own resource dictionary.
    private static func fontDictionaries(_ page: CGPDFDictionaryRef) -> [CGPDFDictionaryRef] {
        var pending = [page], visited = Set<CGPDFDictionaryRef>()
        var result = [CGPDFDictionaryRef]()
        while let item = pending.popLast() {
            var resources, fonts, objects: CGPDFDictionaryRef?
            guard CGPDFDictionaryGetDictionary(item,"Resources",&resources), let resources,
                  visited.insert(resources).inserted else { continue }
            if CGPDFDictionaryGetDictionary(resources,"Font",&fonts), let fonts { result.append(fonts) }
            guard CGPDFDictionaryGetDictionary(resources,"XObject",&objects), let objects else { continue }
            CGPDFDictionaryApplyBlock(objects, { _,object,_ in
                var stream: CGPDFStreamRef?
                var kind: UnsafePointer<CChar>?
                if CGPDFObjectGetValue(object,.stream,&stream), let stream,
                   let form = CGPDFStreamGetDictionary(stream),
                   CGPDFDictionaryGetName(form,"Subtype",&kind), let kind, String(cString:kind) == "Form" {
                    pending.append(form)
                }
                return true
            },nil)
        }
        return result
    }

    static func repair(_ data: Data, pages: [Characters]) -> Data {
        guard pages.contains(where: { !$0.values.isEmpty }),
              let provider = CGDataProvider(data:data as CFData),
              let pdf = CGPDFDocument(provider), pdf.numberOfPages == pages.count,
              let index = QuartzIndex(data) else { return data }
        // A worksheet can share one subset across many pages. Resolve it
        // only after collecting all its uses, including literal radicals.
        var uses = [Int:FontUse]()
        for i in pages.indices {
            guard let page = pdf.page(at:i+1), let dictionary = page.dictionary else { continue }
            for fonts in fontDictionaries(dictionary) {
                CGPDFDictionaryApplyBlock(fonts, { _,object,_ in
                    var font: CGPDFDictionaryRef?
                    var name: UnsafePointer<CChar>?
                    var stream: CGPDFStreamRef?
                    var format = CGPDFDataFormat.raw
                    guard CGPDFObjectGetValue(object,.dictionary,&font), let font,
                          CGPDFDictionaryGetName(font,"BaseFont",&name), let name,
                          CGPDFDictionaryGetStream(font,"ToUnicode",&stream), let stream else { return true }
                    let base = String(cString:name)
                    guard let id = index.maps[base], let suffix = base.split(separator:"+").last,
                          !suffix.hasPrefix(".") else { return true }
                    if uses[id] != nil {
                        if uses[id]?.pages.last != i { uses[id]?.pages.append(i) }
                    } else if let bytes = CGPDFStreamCopyData(stream,&format) as Data? {
                        uses[id] = FontUse(name:String(suffix),map:bytes,pages:[i])
                    }
                    return true
                },nil)
            }
        }
        var updates = [Int:Data]()
        for (indices, group) in Dictionary(grouping:uses, by:{ $0.value.pages }) {
            var source = pages[indices[0]].values
            for i in indices.dropFirst() { source.formUnion(pages[i].values) }
            guard !source.isEmpty else { continue }
            var cache = [String:[UInt16:UInt16]]()
            for (id,use) in group {
                let replacements = cache[use.name] ?? substitutions(fontName:use.name,source:source)
                cache[use.name] = replacements
                updates[id] = corrected(use.map,using:replacements)
            }
        }
        return index.appending(updates,to:data)
    }

    // Core Graphics decodes the CMaps but does not expose indirect object
    // numbers. Read only the classic, single-section xref emitted by our own
    // CGContext. Unknown layouts are left intact. Never scan binary streams.
    private struct QuartzIndex {
        let offset: Int
        let trailer: String
        var maps = [String:Int]()

        private static func fontFields(_ object: Data) -> [Substring]? {
            var depth = 0
            var fields: [Substring] = []
            for token in String(decoding: object, as: UTF8.self).split(whereSeparator: \.isWhitespace) {
                if token == "<<" { depth += 1 }
                else if token == ">>" {
                    depth -= 1
                    if depth == 0 { return fields }
                    if depth < 0 { return nil }
                } else if depth == 1 { fields.append(token) }
            }
            return nil
        }

        init?(_ data: Data) {
            guard let start = data.range(of:Data("startxref\n".utf8),options:.backwards)?.lowerBound,
                  let n = String(decoding:data[start...],as:UTF8.self).split(separator:"\n").dropFirst().first,
                  let xref = Int(n), xref > 0, xref < start else { return nil }
            let table = String(decoding:data[xref..<start],as:UTF8.self)
            let lines = table.split(separator:"\n")
            guard lines.count > 3, lines[0] == "xref", lines[1].hasPrefix("0 "),
                  let count = Int(lines[1].dropFirst(2)), count > 0, count <= lines.count - 3,
                  lines[count+2] == "trailer", let header = table.range(of:"trailer\n<<"),
                  let end = table.range(of:">>",options:.backwards), header.upperBound < end.lowerBound else { return nil }
            offset = xref
            trailer = String(table[header.upperBound..<end.lowerBound])
            guard !trailer.contains("/Prev"), trailer.contains("/Root") else { return nil }
            var ambiguous = Set<String>()
            for id in 1..<count {
                let entry = lines[id+2]
                guard let pos = Int(entry.prefix(10)), pos > 0, pos < xref else { continue }
                let prefix = "\(id) 0 obj\n<< /Type /Font "
                guard data[pos...].starts(with:prefix.utf8) else { continue }
                // Type 1 fonts may put an inline /Encoding dictionary and a
                // long /Differences array before /ToUnicode. Stopping at the
                // first ">" truncates the font, leaving bold CJK text broken.
                guard let end = data.range(of:Data("\nendobj".utf8), in:pos..<min(xref,pos+65536)),
                      let fields = Self.fontFields(data[pos..<end.lowerBound]) else { continue }
                guard let font = fields.firstIndex(of:"/BaseFont"), font+1 < fields.count,
                      let ref = fields.firstIndex(of:"/ToUnicode"), ref+3 < fields.count,
                      fields[ref+2] == "0", fields[ref+3] == "R",
                      let object = Int(fields[ref+1]), (1..<count).contains(object),
                      let at = Int(lines[object+2].prefix(10)), at > 0, at < xref,
                      data[at...].starts(with:"\(object) 0 obj\n<< /Length ".utf8) else { continue }
                let key = String(fields[font+1].dropFirst())
                if maps.updateValue(object,forKey:key) != nil { ambiguous.insert(key) }
            }
            for key in ambiguous { maps.removeValue(forKey:key) }
        }

        func appending(_ updates: [Int:Data], to data: Data) -> Data {
            guard !updates.isEmpty else { return data }
            var result = data
            var xref = "xref\n"
            for (id,bytes) in updates.sorted(by:{ $0.key < $1.key }) {
                xref += "\(id) 1\n" + String(format:"%010lld 00000 n \n",Int64(result.count))
                result.append(contentsOf:"\(id) 0 obj\n<< /Length \(bytes.count) >>\nstream\n".utf8)
                result.append(bytes)
                result.append(contentsOf:"\nendstream\nendobj\n".utf8)
            }
            let tail = xref + "trailer\n<<\(trailer) /Prev \(offset) >>\nstartxref\n\(result.count)\n%%EOF\n"
            result.append(contentsOf:tail.utf8)
            return result
        }
    }
}
