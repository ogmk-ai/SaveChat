import Foundation

/// Parses the chat files KakaoTalk writes with its own "Export chat" feature.
/// KakaoTalk's local database is encrypted, so the export file is the reliable source.
///
/// Supported layouts (Korean and English):
/// - Mac:      CSV with a `Date,User,Message` header, e.g. `2024-01-01 15:15:00,"홍길동","안녕"`
/// - Windows:  `--------------- 2024년 1월 1일 월요일 ---------------` then `[홍길동] [오후 3:15] 안녕`
/// - iPhone:   `2024. 1. 1. 오후 3:15, 홍길동 : 안녕`
/// - Android:  `2024년 1월 1일 오후 3:15, 홍길동 : 안녕`
/// - English:  `Jan 1, 2024 at 3:15 PM, John : Hello` or `1/1/24, 3:15 PM, John : Hello`
/// Lines that don't start a new message are treated as the continuation of the previous one.
struct KakaoTalkParser {
    struct Line {
        var date: Date
        var sender: String?   // nil for system lines ("홍길동님이 들어왔습니다.")
        var text: String
    }

    struct Result {
        var title: String?
        var savedLine: String?
        var format: String
        var lines: [Line]
    }

    let timeZone: TimeZone

    private var calendar: Calendar {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = timeZone
        return c
    }

    func parse(_ raw: String) -> Result {
        let text = raw.replacingOccurrences(of: "\r\n", with: "\n").replacingOccurrences(of: "\u{FEFF}", with: "")
        let firstLine = text.split(separator: "\n", maxSplits: 1, omittingEmptySubsequences: false).first.map(String.init) ?? ""
        if firstLine.trimmingCharacters(in: .whitespaces).lowercased().hasPrefix("date,user,message") {
            return parseCSV(text)
        }
        return parseText(text)
    }

    // MARK: - Text layouts

    private static func re(_ p: String) -> NSRegularExpression {
        // Patterns are fixed in code, so a failure here is a programming error.
        try! NSRegularExpression(pattern: p, options: [])
    }

    private static let winSeparatorKo = re(#"^-{3,}\s*(\d{4})년\s*(\d{1,2})월\s*(\d{1,2})일.*-{3,}\s*$"#)
    private static let winSeparatorEn = re(#"^-{3,}\s*[A-Za-z]+,\s*([A-Za-z]+)\s+(\d{1,2}),\s*(\d{4})\s*-{3,}\s*$"#)
    private static let winMessage = re(#"^\[(.+?)\] \[(오전|오후)?\s?(\d{1,2}):(\d{2})\s?(AM|PM|am|pm)?\] ?(.*)$"#)

    // Date prefixes for the phone layouts. Groups: y, m, d, ampm-before, h, min, sec?, ampm-after
    private static let koDotted = #"(\d{4})\.\s?(\d{1,2})\.\s?(\d{1,2})\.?\s+(오전|오후)?\s?(\d{1,2}):(\d{2})(?::(\d{2}))?()"#
    private static let koWords = #"(\d{4})년\s?(\d{1,2})월\s?(\d{1,2})일\s+(오전|오후)?\s?(\d{1,2}):(\d{2})(?::(\d{2}))?()"#
    // Groups: monthName, d, y, h, min, ampm
    private static let enWords = #"([A-Z][a-z]+)\s+(\d{1,2}),\s*(\d{4}),?\s+(?:at\s+)?(\d{1,2}):(\d{2})\s?(AM|PM|am|pm)?"#
    // Groups: m, d, y, h, min, ampm
    private static let enNumeric = #"(\d{1,2})/(\d{1,2})/(\d{2,4}),?\s+(\d{1,2}):(\d{2})\s?(AM|PM|am|pm)?"#

    private static let phonePatterns: [(kind: String, message: NSRegularExpression, system: NSRegularExpression)] = [
        ("ko", re("^" + koDotted + #",\s(.+?)\s:\s(.*)$"#), re("^" + koDotted + #"[,:]\s(.*)$"#)),
        ("ko", re("^" + koWords + #",\s(.+?)\s:\s(.*)$"#), re("^" + koWords + #"[,:]\s(.*)$"#)),
        ("enWords", re("^" + enWords + #",\s(.+?)\s:\s(.*)$"#), re("^" + enWords + #"[,:]\s(.*)$"#)),
        ("enNumeric", re("^" + enNumeric + #",\s(.+?)\s:\s(.*)$"#), re("^" + enNumeric + #"[,:]\s(.*)$"#)),
    ]

    private static let titleKo = re(#"^(.+?)\s*님과 카카오톡 대화"#)
    private static let titleEn = re(#"^(?:KakaoTalk Chats with|Talk with|Chat with)\s+(.+)$"#)
    private static let savedLine = re(#"^(저장한 날짜|Date Saved|Saved on)\s*:"#)

    private static func groups(_ re: NSRegularExpression, _ s: String) -> [String?]? {
        let ns = s as NSString
        guard let m = re.firstMatch(in: s, range: NSRange(location: 0, length: ns.length)) else { return nil }
        return (0..<m.numberOfRanges).map { i in
            let r = m.range(at: i)
            return r.location == NSNotFound ? nil : ns.substring(with: r)
        }
    }

    private func parseText(_ text: String) -> Result {
        var result = Result(title: nil, savedLine: nil, format: "KakaoTalk text export", lines: [])
        var currentDay: DateComponents?

        for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
            let line = rawLine.trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if index < 4 {
                if result.title == nil, let g = Self.groups(Self.titleKo, trimmed) ?? Self.groups(Self.titleEn, trimmed) {
                    result.title = g[1]
                    continue
                }
                if Self.groups(Self.savedLine, trimmed) != nil {
                    result.savedLine = trimmed
                    continue
                }
            }

            // Windows layout: a day separator, then [name] [time] text.
            if let g = Self.groups(Self.winSeparatorKo, trimmed) {
                currentDay = DateComponents(year: Int(g[1]!), month: Int(g[2]!), day: Int(g[3]!))
                result.format = "KakaoTalk for Windows text export"
                continue
            }
            if let g = Self.groups(Self.winSeparatorEn, trimmed), let month = Self.month(g[1]!) {
                currentDay = DateComponents(year: Int(g[3]!), month: month, day: Int(g[2]!))
                result.format = "KakaoTalk for Windows text export"
                continue
            }
            if let day = currentDay, let g = Self.groups(Self.winMessage, line),
               let date = makeDate(y: day.year, m: day.month, d: day.day, h: g[3], min: g[4], sec: nil, ampm: g[2] ?? g[5]) {
                result.lines.append(Line(date: date, sender: g[1], text: g[6] ?? ""))
                continue
            }

            // Phone layouts: every line carries its full date.
            if let parsed = parsePhoneLine(line) {
                result.lines.append(parsed)
                if result.format == "KakaoTalk text export" { result.format = "KakaoTalk mobile text export" }
                continue
            }

            // A date-only line between days ("2024년 1월 1일 월요일") — skip it.
            if trimmed.isEmpty || isDayHeader(trimmed) {
                if trimmed.isEmpty, !result.lines.isEmpty, !result.lines[result.lines.count - 1].text.isEmpty {
                    // Keep blank lines inside multi-line messages; trimmed at the end.
                    result.lines[result.lines.count - 1].text += "\n"
                }
                continue
            }

            // Anything else continues the previous message.
            if !result.lines.isEmpty {
                result.lines[result.lines.count - 1].text += "\n" + line
            }
        }

        for i in result.lines.indices {
            result.lines[i].text = result.lines[i].text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return result
    }

    private static let dayHeaderKo = re(#"^\d{4}년\s?\d{1,2}월\s?\d{1,2}일\s?\S*요일$"#)
    private static let dayHeaderEn = re(#"^[A-Za-z]+day,\s+[A-Za-z]+\s+\d{1,2},\s+\d{4}$"#)

    private func isDayHeader(_ s: String) -> Bool {
        Self.groups(Self.dayHeaderKo, s) != nil || Self.groups(Self.dayHeaderEn, s) != nil
    }

    private func parsePhoneLine(_ line: String) -> Line? {
        for p in Self.phonePatterns {
            if let g = Self.groups(p.message, line), let date = phoneDate(kind: p.kind, g) {
                let n = g.count
                return Line(date: date, sender: g[n - 2], text: g[n - 1] ?? "")
            }
            if let g = Self.groups(p.system, line), let date = phoneDate(kind: p.kind, g) {
                return Line(date: date, sender: nil, text: g[g.count - 1] ?? "")
            }
        }
        return nil
    }

    private func phoneDate(kind: String, _ g: [String?]) -> Date? {
        switch kind {
        case "ko":
            return makeDate(y: g[1].flatMap { Int($0) }, m: g[2].flatMap { Int($0) }, d: g[3].flatMap { Int($0) },
                            h: g[5], min: g[6], sec: g[7], ampm: g[4])
        case "enWords":
            return makeDate(y: g[3].flatMap { Int($0) }, m: g[1].flatMap { Self.month($0) }, d: g[2].flatMap { Int($0) },
                            h: g[4], min: g[5], sec: nil, ampm: g[6])
        default:
            var year = g[3].flatMap { Int($0) }
            if let y = year, y < 100 { year = 2000 + y }
            return makeDate(y: year, m: g[1].flatMap { Int($0) }, d: g[2].flatMap { Int($0) },
                            h: g[4], min: g[5], sec: nil, ampm: g[6])
        }
    }

    private func makeDate(y: Int?, m: Int?, d: Int?, h: String?, min: String?, sec: String?, ampm: String?) -> Date? {
        guard let y, let m, let d, var hour = h.flatMap({ Int($0) }), let minute = min.flatMap({ Int($0) }) else { return nil }
        switch ampm?.lowercased() {
        case "오후", "pm": if hour < 12 { hour += 12 }
        case "오전", "am": if hour == 12 { hour = 0 }
        default: break
        }
        return calendar.date(from: DateComponents(year: y, month: m, day: d, hour: hour, minute: minute, second: sec.flatMap { Int($0) } ?? 0))
    }

    private static func month(_ name: String) -> Int? {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        let lower = name.lowercased()
        if let i = f.monthSymbols.firstIndex(where: { $0.lowercased() == lower }) { return i + 1 }
        if let i = f.shortMonthSymbols.firstIndex(where: { $0.lowercased() == lower.prefix(3) }) { return i + 1 }
        return nil
    }

    // MARK: - Mac CSV

    private func parseCSV(_ text: String) -> Result {
        var result = Result(title: nil, savedLine: nil, format: "KakaoTalk for Mac CSV export", lines: [])
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.timeZone = timeZone
        f.dateFormat = "yyyy-MM-dd HH:mm:ss"
        let f2 = DateFormatter()
        f2.locale = Locale(identifier: "en_US_POSIX")
        f2.timeZone = timeZone
        f2.dateFormat = "yyyy-MM-dd HH:mm"

        for (i, row) in Self.csvRows(text).enumerated() where i > 0 && row.count >= 3 {
            let ds = row[0].trimmingCharacters(in: .whitespaces)
            guard let date = f.date(from: ds) ?? f2.date(from: ds) else { continue }
            let user = row[1].trimmingCharacters(in: .whitespaces)
            result.lines.append(Line(date: date, sender: user.isEmpty ? nil : user, text: row[2...].joined(separator: ",")))
        }
        return result
    }

    /// RFC 4180 CSV: quoted fields may contain commas, quotes ("") and newlines.
    static func csvRows(_ text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var inQuotes = false
        var it = Array(text).makeIterator()
        var pending: Character? = nil

        func next() -> Character? {
            if let p = pending { pending = nil; return p }
            return it.next()
        }

        while let c = next() {
            if inQuotes {
                if c == "\"" {
                    if let n = next() {
                        if n == "\"" { field.append("\"") } else { inQuotes = false; pending = n }
                    } else {
                        inQuotes = false
                    }
                } else {
                    field.append(c)
                }
            } else {
                switch c {
                case "\"": inQuotes = true
                case ",": row.append(field); field = ""
                case "\n": row.append(field); rows.append(row); row = []; field = ""
                default: field.append(c)
                }
            }
        }
        if !field.isEmpty || !row.isEmpty {
            row.append(field)
            rows.append(row)
        }
        return rows
    }
}
