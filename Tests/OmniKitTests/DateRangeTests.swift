import XCTest
@testable import OmniKit

/// The search box's dates: exact, as an agent's `modified_after` always was. Before, `after:60d` was the
/// past year and a date was dropped without a word.
final class DateRangeTests: XCTestCase {
    private func at(_ y: Int, _ m: Int, _ d: Int) -> Double {
        var c = Calendar(identifier: .gregorian); c.timeZone = .current
        return c.date(from: DateComponents(year: y, month: m, day: d))!.timeIntervalSince1970
    }
    private var now: Double { Date().timeIntervalSince1970 }

    func testATimeBackFromNowIsThatLong() throws {
        for (text, days) in [("60d", 60.0), ("1d", 1), ("2w", 14), ("3m", 90), ("1y", 365), ("week", 7)] {
            let r = try XCTUnwrap(DateRange.typed(on: nil, after: text, before: nil), text)
            XCTAssertEqual(try XCTUnwrap(r.since), now - days * 86_400, accuracy: 61, text)
            XCTAssertNil(r.until)
        }
        XCTAssertEqual(DateRange.typed(on: nil, after: "week", before: nil), .week, "the menu shows a preset typed as one")
    }

    func testDates() throws {
        let r = try XCTUnwrap(DateRange.typed(on: nil, after: "2026-09", before: "2026-11-15"))
        XCTAssertEqual(r.since, at(2026, 9, 1)); XCTAssertEqual(r.until, at(2026, 11, 15))
        XCTAssertEqual(DateRange.typed(on: nil, after: "2026", before: nil)?.since, at(2026, 1, 1))
        XCTAssertEqual(DateRange.typed(on: nil, after: "2026/11/01", before: nil)?.since, at(2026, 11, 1))
        XCTAssertEqual(DateRange.typed(on: nil, after: "2026-11-10T13:00:00Z", before: nil)?.since, 1_794_315_600)
        // A day, a month or a year of its own, to its end.
        let day = try XCTUnwrap(DateRange.typed(on: "2026-12-31", after: nil, before: nil))
        XCTAssertEqual(day.since, at(2026, 12, 31)); XCTAssertEqual(day.until, at(2027, 1, 1))
        XCTAssertEqual(DateRange.typed(on: "2026-02", after: nil, before: nil)?.until, at(2026, 3, 1))
    }

    /// What cannot be read is no filter: half a date while it is typed, a month of 13, a word.
    func testWhatIsNotADateIsNone() {
        for text in ["20", "2026-1x", "2026-13", "2026-02-30", "soon", "", "0d", "-3d", "d", "99999999d", "11-01"] {
            XCTAssertNil(DateRange.typed(on: nil, after: text, before: nil), text)
        }
        XCTAssertEqual(DateRange.typed(on: nil, after: "soon", before: "2026-11")?.since, nil)
        XCTAssertEqual(DateRange.typed(on: nil, after: "soon", before: "2026-11")?.until, at(2026, 11, 1))
    }

    /// History keeps `rawValue` and the box is written from `qualifiers`: both read back as the range.
    func testItReadsBack() throws {
        for r in DateRange.presets + [DateRange.typed(on: nil, after: "60d", before: nil), .typed(on: nil, after: "2026-09", before: "2w"),
                                      .typed(on: nil, after: nil, before: "2026-11"), .typed(on: "2026-10", after: nil, before: nil)].compactMap({ $0 }) {
            XCTAssertEqual(DateRange(rawValue: r.rawValue), r)
            var on: String?, after: String?, before: String?
            for q in SearchQueryParser.parse(r.qualifiers).qualifiers {
                if q.key == "date" { on = q.value } else if q.key == "after" { after = q.value } else if q.key == "before" { before = q.value }
            }
            XCTAssertEqual(DateRange.typed(on: on, after: after, before: before), r, r.qualifiers)
        }
        XCTAssertNil(DateRange(rawValue: "whatever an older Omni wrote"))
        XCTAssertEqual(DateRange.typed(on: nil, after: "60d", before: nil)?.title, "Past 60 Days")
    }
}
