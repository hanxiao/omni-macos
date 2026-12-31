import Foundation

/// The date filter of a search: a preset of the filter menu, or the range typed in the search box.
///
/// `after:` and `before:` take a time back from now (`60d`, `2w`, `3m`, `1y`, or `week`, `month`, `year`) or a
/// date (`2026-11-01`, `2026-11`, `2026`, an ISO date-time), and `date:` a day, a month or a year of its own. Kept as
/// it was typed: a time back from now is worked out at each search. Only the four presets existed
/// before, so `after:60d` was the past year and `after:2026-11-01` nothing at all, without a word; an
/// agent's `modified_after` was exact all along.
public struct DateRange: Hashable, Identifiable, Sendable {
    public static let any = DateRange(rawValue: "any", since: nil, until: nil)
    public static let week = DateRange(rawValue: "week", since: .back(7), until: nil)
    public static let month = DateRange(rawValue: "month", since: .back(30), until: nil)
    public static let year = DateRange(rawValue: "year", since: .back(365), until: nil)
    /// The filter menu's.
    public static let presets: [DateRange] = [.any, .week, .month, .year]

    /// A preset's name, or the qualifiers themselves: "after:2026-11-01 before:60d". What history keeps.
    public let rawValue: String
    private let from: Bound?, to: Bound?
    public var id: String { rawValue }

    private enum Bound: Hashable { case back(Int), at(Double) }

    private init(rawValue: String, since: Bound?, until: Bound?) { self.rawValue = rawValue; from = since; to = until }

    public init?(rawValue: String) {
        if let preset = Self.presets.first(where: { $0.rawValue == rawValue }) { self = preset; return }
        var after: String?, before: String?, on: String?
        for q in SearchQueryParser.parse(rawValue).qualifiers where !q.negated {
            switch q.key {
            case "after": after = q.value
            case "before": before = q.value
            case "date": on = q.value
            default: break
            }
        }
        guard let range = Self.typed(on: on, after: after, before: before) else { return nil }
        self = range
    }

    /// The range the box's qualifiers name; one that cannot be read is left out, and nil when that is all
    /// of them.
    public static func typed(on: String?, after: String?, before: String?) -> DateRange? {
        let a = after.flatMap { v in bound(v).map { (v.trimmingCharacters(in: .whitespaces).lowercased(), $0) } }
        let b = before.flatMap { v in bound(v).map { (v.trimmingCharacters(in: .whitespaces).lowercased(), $0) } }
        if a != nil || b != nil {
            if b == nil, let preset = presets.first(where: { $0.rawValue == a?.0 }) { return preset }
            return DateRange(rawValue: [a.map { "after:" + $0.0 }, b.map { "before:" + $0.0 }].compactMap { $0 }.joined(separator: " "),
                             since: a?.1, until: b?.1)
        }
        guard let on = on?.trimmingCharacters(in: .whitespaces).lowercased() else { return nil }
        if let preset = presets.first(where: { $0.rawValue == on }) { return preset }
        return span(on).map { DateRange(rawValue: "date:" + on, since: .at($0.start), until: .at($0.end)) }
    }

    /// As the search box spells it: `date:week`, or what was typed.
    public var qualifiers: String { Self.presets.contains(self) ? "date:" + rawValue : rawValue }

    /// As the filter menu names it, in the app's language (`bundle: .main`: see FileKind.title).
    public var title: String {
        switch rawValue {
        case "any": return String(localized: "Any Time", bundle: .main, comment: "Date filter: no limit")
        case "week": return String(localized: "Past Week", bundle: .main, comment: "Date filter")
        case "month": return String(localized: "Past Month", bundle: .main, comment: "Date filter")
        case "year": return String(localized: "Past Year", bundle: .main, comment: "Date filter")
        default: break
        }
        func day(_ t: Double) -> String { Date(timeIntervalSince1970: t).formatted(date: .abbreviated, time: .omitted) }
        switch (from, to) {
        // One day has a key of its own: where there is no catalog (a tool, a test) the plural's key is all there is.
        case (.back(1)?, nil): return String(localized: "Past Day", bundle: .main, comment: "Date filter: the last 24 hours")
        case (.back(let n)?, nil): return String(localized: "Past \(n) Days", bundle: .main, comment: "Plural. One: \"Past 1 Day\". Date filter: the last n days")
        case (_?, _?): return String(localized: "\(day(since ?? 0)) to \(day((until ?? 0) - 1))", bundle: .main, comment: "Date filter: from one day to another, e.g. \"Nov 1, 2026 to Nov 30, 2026\"")
        case (_?, nil): return String(localized: "Since \(day(since ?? 0))", bundle: .main, comment: "Date filter: from a day on, e.g. \"Since Nov 1, 2026\"")
        default: return String(localized: "Before \(day(until ?? 0))", bundle: .main, comment: "Date filter: up to a day, e.g. \"Before Nov 1, 2026\"")
        }
    }

    public var since: Double? { from.map(Self.seconds) }
    public var until: Double? { to.map(Self.seconds) }

    /// "Now" rounded down to the minute. The store caches the date mask per cutoff second, and a
    /// cutoff that moved with every keystroke rebuilt the mask on every search.
    private static func seconds(_ b: Bound) -> Double {
        switch b {
        case .at(let t): return t
        case .back(let days): return (Date().timeIntervalSince1970 / 60).rounded(.down) * 60 - Double(days) * 86_400
        }
    }

    private static func bound(_ s: String) -> Bound? {
        let v = s.trimmingCharacters(in: .whitespaces).lowercased()
        if let preset = presets.first(where: { $0.rawValue == v }) { return preset.from }
        if let unit = v.last, let days = ["d": 1, "w": 7, "m": 30, "y": 365][unit], let n = Int(v.dropLast()), n > 0, n <= 36_500 / days {
            return .back(n * days)
        }
        // A date-time only: for a day alone Foundation reads the 30th of February as the 2nd of March.
        return (span(v)?.start ?? (v.contains("t") ? time(v.uppercased()) : nil)).map(Bound.at)
    }

    /// The day, month or year a date names, in this Mac's time zone.
    private static func span(_ v: String) -> (start: Double, end: Double)? {
        let parts = v.split(whereSeparator: { $0 == "-" || $0 == "/" }).map { Int($0) }
        guard (1 ... 3).contains(parts.count), !parts.contains(nil), v.first?.isNumber == true, v.split(separator: "-").first?.count ?? 0 >= 4,
              let year = parts[0], (1_900 ... 2_200).contains(year) else { return nil }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let c = DateComponents(year: year, month: parts.count > 1 ? parts[1]! : 1, day: parts.count > 2 ? parts[2]! : 1)
        // Checked by reading it back: Foundation takes a month of 13 for January.
        guard let start = calendar.date(from: c), calendar.dateComponents([.year, .month, .day], from: start) == c,
              let end = calendar.date(byAdding: parts.count == 1 ? .year : parts.count == 2 ? .month : .day, value: 1, to: start) else { return nil }
        return (start.timeIntervalSince1970, end.timeIntervalSince1970)
    }

    /// An ISO 8601 date (local midnight) or date-time (with or without fractional seconds), as
    /// epoch seconds; nil when it is neither. The served surfaces read theirs with it too.
    public static func time(_ s: String) -> Double? {
        let text = s.trimmingCharacters(in: .whitespaces)
        let full = ISO8601DateFormatter()
        if let d = full.date(from: text) { return d.timeIntervalSince1970 }
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = full.date(from: text) { return d.timeIntervalSince1970 }
        let day = DateFormatter()
        day.calendar = Calendar(identifier: .gregorian)
        day.locale = Locale(identifier: "en_US_POSIX")
        day.timeZone = .current
        day.dateFormat = "yyyy-MM-dd"
        return day.date(from: text)?.timeIntervalSince1970
    }
}
