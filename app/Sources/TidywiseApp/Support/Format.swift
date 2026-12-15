import Foundation

enum Format {
    /// The interface is English, so dates and numbers are formatted to match – whatever the system language.
    static let locale = Locale(identifier: "en_US")
    /// Whole numbers with English grouping: 3,314.
    static let integer = IntegerFormatStyle<Int>.number.locale(locale)

    private static let isoWithZone: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime]
        return f
    }()

    private static let isoLocal: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd'T'HH:mm:ss"
        return f
    }()

    private static let relative: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Format.locale
        f.unitsStyle = .full
        return f
    }()

    static func date(_ s: String?) -> Date? {
        guard let s, !s.isEmpty else { return nil }
        if let local = localDate(s) { return local }
        return isoWithZone.date(from: s) ?? isoLocal.date(from: String(s.prefix(19)))
    }

    /// “2026-12-15T15:19:04” in local time – how the CLI writes every timestamp. Read by hand: the formatters
    /// take about fifty times as long, and one refresh reads thousands of these. The hour that happens twice
    /// when summer time ends is read as the first of the two (as Python reads it), and a time the clocks
    /// skipped in spring as the moment they jumped to; the formatters decide both the other way round.
    private static func localDate(_ s: String) -> Date? {
        var utf8 = s.utf8.makeIterator()
        func digits(_ n: Int) -> Int32? {
            var value: Int32 = 0
            for _ in 0..<n {
                guard let c = utf8.next(), c >= 48, c <= 57 else { return nil }
                value = value * 10 + Int32(c - 48)
            }
            return value
        }
        func skip(_ a: UInt8, _ b: UInt8? = nil) -> Bool {
            guard let c = utf8.next() else { return false }
            return c == a || c == b
        }
        guard let year = digits(4), skip(45), let month = digits(2), skip(45), let day = digits(2), skip(84, 32),
              let hour = digits(2), skip(58), let minute = digits(2), skip(58), let second = digits(2) else { return nil }
        guard (1...12).contains(month), (1...31).contains(day), hour < 24, minute < 60, second < 61 else { return nil }
        // A fraction of a second may follow; a time zone means it isn't local time – the formatters handle that.
        if let next = utf8.next() {
            guard next == 46 else { return nil }
            while let c = utf8.next() { guard c >= 48, c <= 57 else { return nil } }
        }
        var t = tm()
        t.tm_year = year - 1900
        t.tm_mon = month - 1
        t.tm_mday = day
        t.tm_hour = hour
        t.tm_min = minute
        t.tm_sec = second
        t.tm_isdst = -1
        let seconds = mktime(&t)
        return seconds == -1 ? nil : Date(timeIntervalSince1970: TimeInterval(seconds))
    }

    static func relative(_ date: Date?) -> String {
        guard let date else { return "–" }
        if abs(date.timeIntervalSinceNow) < 10 { return "just now" }
        return relative.localizedString(for: date, relativeTo: .now)
    }

    private static let shortRel: RelativeDateTimeFormatter = {
        let f = RelativeDateTimeFormatter()
        f.locale = Format.locale
        f.unitsStyle = .abbreviated
        return f
    }()

    /// Short for tables: “5 hr. ago”
    static func shortRelative(_ date: Date?) -> String {
        guard let date else { return "–" }
        if abs(date.timeIntervalSinceNow) < 60 { return "now" }
        return shortRel.localizedString(for: date, relativeTo: .now)
    }

    static func bytes(_ n: Int64) -> String {
        n.formatted(.byteCount(style: .memory).locale(locale))
    }

    /// Size on disk as Finder shows it (1 GB = 1000 MB).
    static func fileSize(_ n: Int64) -> String {
        n.formatted(.byteCount(style: .file).locale(locale))
    }

    static func number(_ x: Double, digits: Int = 1) -> String {
        x.formatted(.number.precision(.fractionLength(digits)).locale(locale))
    }

    static func duration(ms: Double) -> String {
        ms >= 1000 ? "\(number(ms / 1000)) s" : "\(Int(ms)) ms"
    }
}
