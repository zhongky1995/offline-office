import Foundation

struct DocumentSearchHit {
    enum Location: Equatable {
        case cell(sheet: Int, address: CellAddress)
        case slide(index: Int, run: Int?)
    }

    let location: Location
    let description: String
    let excerpt: String

    static func excerpt(in source: String, matching query: String) -> String {
        let readable = source.replacingOccurrences(of: "\r\n", with: " ")
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\t", with: " ")
        guard let range = readable.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) else {
            return String(readable.prefix(120))
        }
        let before = readable[..<range.lowerBound]
        let after = readable[range.upperBound...]
        let leading = before.suffix(32)
        let trailing = after.prefix(48)
        return (leading.count < before.count ? "…" : "") + String(leading) + String(readable[range].prefix(100))
            + String(trailing) + (trailing.count < after.count ? "…" : "")
    }
}

extension String {
    func matchesDocumentQuery(_ query: String) -> Bool {
        range(of: query, options: [.caseInsensitive, .diacriticInsensitive]) != nil
    }
}
