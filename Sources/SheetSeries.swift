import Foundation

// Infer one rule per source column for vertical fills, or per row for horizontal fills.
// Position zero is always the first seed, even when dragging up or left.
struct SheetSeries {
    typealias Entry = GridBlock.Entry
    private let generate: (Int) throws -> Entry

    func entry(at position: Int) throws -> Entry { try generate(position) }

    init?(_ entries: [Entry], date1904: Bool) {
        guard let first = entries.first else { return nil }
        let system = ExcelCalendar(date1904: date1904)
        if entries.allSatisfy({ $0.kind == .number }) {
            if let format = first.dateFormat, entries.allSatisfy({ $0.dateFormat != nil }) {
                let values = entries.compactMap { Double($0.text) }
                let days = values.compactMap(system.day)
                guard days.count == entries.count, let pattern = DateStep(days, calendar: system.calendar) else { return nil }
                let fraction = values[0] - floor(values[0])
                guard values.allSatisfy({ abs($0 - floor($0) - fraction) < 1e-9 }) else { return nil }
                generate = { position in
                    let date = try pattern.day(at: position)
                    let serial = try system.serial(date)
                    let text = fraction == 0 ? String(serial) : String(Double(serial) + fraction)
                    return Entry(text: text, kind: .number, dateFormat: format)
                }
            } else {
                guard entries.count > 1, entries.allSatisfy({ $0.dateFormat == nil }) else { return nil }
                let numbers = entries.compactMap { Decimal(string: $0.text, locale: Self.locale) }
                guard numbers.count == entries.count else { return nil }
                let start = numbers[0], step = numbers[1] - start
                guard !step.isNaN, step != 0,
                      numbers.enumerated().allSatisfy({ $0.element == start + Decimal($0.offset) * step }) else { return nil }
                generate = { position in
                    let result = start + Decimal(position) * step
                    guard !result.isNaN else { throw OfficeError("填充结果超出数字范围。") }
                    return Entry(text: NSDecimalNumber(decimal: result).stringValue, kind: .number)
                }
            }
        } else {
            // Dates entered in the grid or pasted as plain text keep their original text type.
            guard entries.allSatisfy({ $0.kind == .text }), let format = TextDate(first.text) else { return nil }
            let days = entries.compactMap { format.parse($0.text, calendar: system.calendar) }
            guard days.count == entries.count, let pattern = DateStep(days, calendar: system.calendar) else { return nil }
            generate = { position in
                Entry(text: format.string(try pattern.day(at: position), calendar: system.calendar), kind: .text)
            }
        }
    }

    private static let locale = Locale(identifier: "en_US_POSIX")
}

// Compute whole days in UTC. The 1900 system reserves serial 60 for a fictitious
// leap day; skip that serial when advancing a real Gregorian calendar date.
private struct ExcelCalendar {
    let date1904: Bool
    let calendar: Calendar

    init(date1904: Bool) {
        self.date1904 = date1904
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        calendar = cal
    }

    func day(_ value: Double) -> Date? {
        guard (0..<3_000_000).contains(value) else { return nil }
        let whole = Int(value)
        guard date1904 || (whole > 0 && whole != 60) else { return nil }
        let epoch = date1904 ? 24_107 : (whole < 60 ? 25_568 : 25_569)
        return Date(timeIntervalSince1970: Double(whole - epoch) * 86_400)
    }

    func serial(_ date: Date) throws -> Int {
        let days = Int((date.timeIntervalSince1970 / 86_400).rounded())
        let value = days + (date1904 ? 24_107 : (days + 25_569 <= 60 ? 25_568 : 25_569))
        guard value >= (date1904 ? 0 : 1) else { throw OfficeError("填充日期早于工作簿支持的起始日。") }
        return value
    }
}

private struct DateStep {
    let calendar: Calendar
    let start: Date
    let stride: Int
    let monthDay: Int?

    init?(_ dates: [Date], calendar: Calendar) {
        guard let first = dates.first else { return nil }
        self.calendar = calendar
        start = first
        if dates.count == 1 { stride = 1; monthDay = nil; return }

        // Anchor to the original day, not the previous generated date. February
        // can shorten a month without causing March and later months to drift.
        let components = dates.map { calendar.dateComponents([.year, .month, .day], from: $0) }
        let months = components.map { $0.year! * 12 + $0.month! }
        let delta = months[1] - months[0]
        if delta != 0, months.enumerated().allSatisfy({ $0.element == months[0] + $0.offset * delta }) {
            let limits = dates.map { calendar.range(of: .day, in: .month, for: $0)!.count }
            let days = components.map { $0.day! }
            let anchor = days == limits ? 31 : days.max()!
            if zip(days, limits).allSatisfy({ $0 == min(anchor, $1) }) {
                stride = delta
                monthDay = anchor
                return
            }
        }
        let interval = dates[1].timeIntervalSince(first)
        guard dates.enumerated().allSatisfy({ $0.element.timeIntervalSince(first) == Double($0.offset) * interval }) else { return nil }
        stride = Int(interval / 86_400)
        monthDay = nil
    }

    func day(at position: Int) throws -> Date {
        let error = OfficeError("填充结果超出日期范围。")
        let distance = stride * position
        let result: Date
        if let monthDay {
            guard abs(distance) < 120_000, let shifted = calendar.date(byAdding: .month, value: distance, to: start),
                  let limit = calendar.range(of: .day, in: .month, for: shifted)?.count else { throw error }
            var parts = calendar.dateComponents([.era, .year, .month], from: shifted)
            parts.day = min(monthDay, limit)
            guard let day = calendar.date(from: parts) else { throw error }
            result = day
        } else {
            guard abs(distance) < 3_660_000 else { throw error }
            result = start.addingTimeInterval(Double(distance) * 86_400)
        }
        guard calendar.component(.era, from: result) == 1, calendar.component(.year, from: result) <= 9999 else { throw error }
        return result
    }
}

private struct TextDate {
    let separator: Character
    let monthPadded: Bool
    let dayPadded: Bool

    init?(_ text: String) {
        guard (8...11).contains(text.count),
              let separator = text.dropFirst(4).first, "-/.年".contains(separator) else { return nil }
        self.separator = separator
        let fields = text.split(whereSeparator: { !$0.isNumber })
        guard fields.count == 3 else { return nil }
        let fixed = separator != "年" && fields[1].count == 2 && fields[2].count == 2
        monthPadded = fixed || fields[1].hasPrefix("0")
        dayPadded = fixed || fields[2].hasPrefix("0")
    }

    func parse(_ text: String, calendar: Calendar) -> Date? {
        guard text.count <= 11 else { return nil }
        let raw: String
        if separator == "年" {
            guard text.hasSuffix("日"), text.contains("月"), text.dropFirst(4).first == "年" else { return nil }
            raw = text.dropLast().replacingOccurrences(of: "月", with: "年")
        } else { raw = text }
        let fields = raw.split(separator: separator, omittingEmptySubsequences: false)
        guard fields.count == 3, fields[0].count == 4,
              fields.allSatisfy({ $0.allSatisfy({ $0.isASCII && $0.isNumber }) }),
              fields.dropFirst().allSatisfy({ (1...2).contains($0.count) }),
              let y = Int(fields[0]), y >= 1900, let m = Int(fields[1]), let d = Int(fields[2]),
              let date = calendar.date(from: DateComponents(year: y, month: m, day: d)) else { return nil }
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        return parts.year == y && parts.month == m && parts.day == d ? date : nil
    }

    func string(_ date: Date, calendar: Calendar) -> String {
        let parts = calendar.dateComponents([.year, .month, .day], from: date)
        let month = String(format: monthPadded ? "%02d" : "%d", parts.month!)
        let day = String(format: dayPadded ? "%02d" : "%d", parts.day!)
        if separator == "年" { return "\(parts.year!)年\(month)月\(day)日" }
        return "\(parts.year!)\(separator)\(month)\(separator)\(day)"
    }
}
