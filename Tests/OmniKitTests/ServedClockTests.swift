import XCTest
@testable import OmniKit

/// A served date is spelled by hand (ServedClock). It is the text Foundation's formatters write.
final class ServedClockTests: XCTestCase {
    private let zones = ["America/Los_Angeles", "Europe/Berlin", "Asia/Shanghai", "UTC", "Asia/Kolkata", "Australia/Lord_Howe",
                         "America/St_Johns", "Pacific/Chatham", "Asia/Kathmandu", "Pacific/Kiritimati"]

    func testAStampIsWhatTheISOFormatterWrites() throws {
        var checked = 0
        for id in zones {
            let zone = try XCTUnwrap(TimeZone(identifier: id))
            let f = ISO8601DateFormatter()
            f.timeZone = zone
            f.formatOptions = [.withInternetDateTime]
            var e = 1_500_000_000.0
            while e < 1_900_000_000 {
                // On the second, inside it, and either side of where the formatter rounds up.
                for frac in [0.0, 0.25, 0.4994, 0.4996, 0.999, 0.9994, 0.9996] {
                    XCTAssertEqual(ServedClock.stamp(e + frac, zone: zone), f.string(from: Date(timeIntervalSince1970: e + frac)), "\(id) \(e + frac)")
                    checked += 1
                }
                e += 2_711_003.7
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
        XCTAssertEqual(ServedClock.stamp(1_794_312_987, zone: try XCTUnwrap(TimeZone(identifier: "Europe/Berlin"))), "2026-11-10T13:16:27+01:00")
        XCTAssertEqual(ServedClock.stamp(1_794_312_987, zone: try XCTUnwrap(TimeZone(identifier: "UTC"))), "2026-11-10T12:16:27Z")
    }

    func testADayIsWhatADateFormatterWrites() throws {
        var checked = 0
        for id in zones {
            let zone = try XCTUnwrap(TimeZone(identifier: id))
            let f = DateFormatter()
            f.locale = Locale(identifier: "en_US_POSIX")
            f.timeZone = zone
            f.dateFormat = "yyyy-MM-dd"
            var e = 1_500_000_000.0
            while e < 1_900_000_000 {
                // The moment itself, and around the midnight of its day on that clock.
                let midnight = (e / 86_400).rounded(.down) * 86_400 - Double(zone.secondsFromGMT(for: Date(timeIntervalSince1970: e)))
                for x in [e, midnight - 1, midnight - 0.0006, midnight - 0.0004, midnight, midnight + 0.0004, midnight + 86_399.9996] {
                    XCTAssertEqual(ServedClock.day(x, zone: zone), f.string(from: Date(timeIntervalSince1970: x)), "\(id) \(x)")
                    checked += 1
                }
                e += 2_711_003.7
            }
        }
        XCTAssertGreaterThan(checked, 10_000)
    }
}
