import XCTest
@testable import OmniKit

/// The benchmark leaves a case off a Mac only for that Mac's physical memory, never for what is
/// open on it (PaperCaseCatalog.fits). Through bench-v9 a 16 GB M2 with its owner's apps open
/// skipped every query and write row. Since v12 the smallest Mac there is runs every case, at the sizes every other does.
final class BenchCapacityTests: XCTestCase {
    private let gib = 1 << 30

    func testEveryCaseRunsOnAn8GBMac() {
        let memory = 8 * gib
        let specs = PaperCaseCatalog.specs(memoryBytes: memory)
        XCTAssertEqual(specs.count, 12)
        for spec in specs {
            if let peak = spec.arithmeticPeakMB {
                XCTAssertTrue(PaperCaseCatalog.fits(peakMB: peak, memoryBytes: memory),
                              "\(spec.id.rawValue) needs \(peak) MB")
            }
        }
        // Each rung of the ladder too, by the rule its body applies.
        let ladder = PaperCaseCatalog.scanLadder(memoryBytes: memory)
        XCTAssertEqual(ladder, [125_000, 250_000, 500_000, 1_000_000])
        for rows in ladder {
            XCTAssertTrue(PaperCaseCatalog.fits(peakMB: PaperCaseCatalog.scanPeakMB(rows: rows), memoryBytes: memory), "scan \(rows)")
        }
        // The same work everywhere, or two Macs' rows are not the same measurement.
        for (a, b) in zip(specs, PaperCaseCatalog.specs(memoryBytes: 512 * gib)) where a.id != .scan_ladder {
            XCTAssertEqual(a.params, b.params, a.id.rawValue)
        }
    }

    /// The progress bar's weights: a case without one would stand still.
    func testEveryCaseHasItsShareOfTheBar() {
        for spec in PaperCaseCatalog.specs(memoryBytes: 8 * gib) { XCTAssertGreaterThan(spec.weight, 0, spec.id.rawValue) }
    }

    func testTheRuleIsAboutTheMacNotTheMoment() {
        // A pure function of physical memory: the same answer however much is free.
        XCTAssertTrue(PaperCaseCatalog.fits(peakMB: 4_000, memoryBytes: 16 * gib))
        XCTAssertFalse(PaperCaseCatalog.fits(peakMB: 9_000, memoryBytes: 16 * gib))
        XCTAssertTrue(PaperCaseCatalog.fits(peakMB: 9_000, memoryBytes: 24 * gib))
    }

    /// What says the same on every Mac runs by name and never by itself.
    func testWhatIsTheSameEverywhereRunsOnlyByName() {
        let ids = Set(PaperCaseCatalog.specs(memoryBytes: 512 * gib).map(\.id))
        XCTAssertTrue(ids.isDisjoint(with: PaperCaseCatalog.machineIndependent))
        XCTAssertEqual(ids.union(PaperCaseCatalog.machineIndependent), Set(PaperCaseID.allCases))
        PaperCaseCatalog.onlyCases = [.coverage]
        defer { PaperCaseCatalog.onlyCases = nil }
        XCTAssertEqual(PaperCaseCatalog.specs(memoryBytes: 512 * gib).map(\.id), [.coverage])
    }
}
