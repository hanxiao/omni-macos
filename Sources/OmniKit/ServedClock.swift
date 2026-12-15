import Foundation

/// A MOMENT AS A SERVED ANSWER SPELLS IT, WITHOUT A FORMATTER.
///
/// Every result a served search writes carries a date, and a screenshot's row five moments (when
/// it was taken, the stretch of work around it, the range to ask for the files changed then).
/// Each was spelled by a formatter made for the call: an ISO8601DateFormatter 185 µs, a
/// DateFormatter 39 µs. Thirty screenshots in an answer were about 30 ms of dates, where the
/// search itself is 4. Spelled from the clock's fields it is 4 µs and 2 µs, and the same text:
/// to the formatters' own rounding (to the millisecond, then down to the second), over 1.6 million
/// moments on nine time zones for the stamp and 1.2 million around every midnight for the day
/// (ServedClockTests holds a sample of both).
public enum ServedClock {
    /// The fields of `epoch` on `zone`'s clock, and the zone's seconds from UTC at that moment.
    public static func fields(_ epoch: Double, zone: TimeZone)
        -> (year: Int, month: Int, day: Int, hour: Int, minute: Int, second: Int, offset: Int) {
        // A MOMENT NO CLOCK HOLDS IS SPELLED AT THE NEAREST ONE THAT DOES (years 0 to 9999). A linked
        // Mac's answer carries each result's date as a number, and `time_t(_:)` traps on one past
        // what an Int holds or on one that is no number (review 2026-12-14).
        let epoch = epoch.isNaN ? 0 : Swift.max(-62_167_219_200, Swift.min(253_402_300_799, epoch))
        let offset = zone.secondsFromGMT(for: Date(timeIntervalSince1970: epoch))
        var t = time_t(((epoch * 1000).rounded() / 1000).rounded(.down)) + offset
        var c = tm()
        gmtime_r(&t, &c)
        return (Int(c.tm_year) + 1900, Int(c.tm_mon) + 1, Int(c.tm_mday), Int(c.tm_hour), Int(c.tm_min), Int(c.tm_sec), offset)
    }

    /// ISO 8601 to the second with the zone's offset, "2026-11-10T13:16:27+01:00" and "...Z" at
    /// UTC: what ISO8601DateFormatter writes with `.withInternetDateTime`.
    public static func stamp(_ epoch: Double, zone: TimeZone = NSTimeZone.default) -> String {
        let c = fields(epoch, zone: zone)
        let head = String(format: "%04d-%02d-%02dT%02d:%02d:%02d", c.year, c.month, c.day, c.hour, c.minute, c.second)
        guard c.offset != 0 else { return head + "Z" }
        let off = abs(c.offset)
        return head + String(format: "%@%02d:%02d", c.offset < 0 ? "-" : "+", off / 3600, off / 60 % 60)
    }

    /// "2026-11-10" on the app's clock: what a DateFormatter writes for "yyyy-MM-dd".
    public static func day(_ epoch: Double, zone: TimeZone = NSTimeZone.default) -> String {
        let c = fields(epoch, zone: zone)
        return String(format: "%04d-%02d-%02d", c.year, c.month, c.day)
    }
}
