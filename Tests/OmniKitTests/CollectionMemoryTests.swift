import XCTest
@testable import OmniKit

/// The memory a collection kept (index.md): tombstones under coverage were collected only by a
/// reclaim that waits for an idle Mac, and every collection kept the row tables at their peak.
final class CollectionMemoryTests: XCTestCase {
    private static let dim = 64
    private var savedQuant: Int?

    override func setUp() {
        super.setUp()
        savedQuant = VectorStore.quantBaseOverride
        VectorStore.quantBaseOverride = VectorStore.scanBits   // the row sidecar, and so coverage, needs it
    }

    override func tearDown() {
        VectorStore.quantBaseOverride = savedQuant
        super.tearDown()
    }

    private func vec(_ seed: Int) -> [Float] {
        var s = UInt64(seed &* 2_654_435_761 &+ 91)
        var v = [Float](repeating: 0, count: Self.dim)
        for i in 0 ..< Self.dim { s ^= s << 13; s ^= s >> 7; s ^= s << 17; v[i] = Float(s % 2048) / 1024 - 1 }
        let n = (v.reduce(0) { $0 + $1 * $1 }).squareRoot()
        return v.map { $0 / n }
    }

    private func write(_ store: VectorStore, files: Int, round: Int) throws {
        try store.replaceMany((0 ..< files).map { f in
            let p = "/c/f\(f).txt"
            return (p, (0 ..< 2).map { j in
                IndexedChunk(path: p, modified: Double(round + 1), size: 10, kind: "text", chunkIndex: j,
                             snippet: "r\(round) f\(f) c\(j)", embedding: vec(round * 100_000 + f * 2 + j),
                             chunkKey: "r\(round)-f\(f)-c\(j)")
            })
        })
    }

    /// No table holds more than twice its rows and a page's worth (fitRowTablesLocked's bound,
    /// which growth alone stays under). The fixtures collect three dead rows of every four, so a
    /// table that kept its room is at four times.
    private func assertFitted(_ m: VectorStore.SearchMemory, rows: Int, file: StaticString = #filePath, line: UInt = #line) {
        let rowStride = m.rowTable / Swift.max(1, rows)
        XCTAssertLessThanOrEqual(m.rowSlack, (rows + 4_096) * rowStride,
                                 "the row table kept the room the dead rows took", file: file, line: line)
        // fileID and occSlot are 4 bytes a row, kindCode 1.
        XCTAssertLessThanOrEqual(m.rowMirrors, 9 * (2 * rows + 4_096),
                                 "the row mirrors kept the room the dead rows took", file: file, line: line)
    }

    private func dir(_ name: String) throws -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d
    }

    /// A covered index on the split, its files written once and then `rounds` times again.
    private func coveredStore(_ name: String, files: Int, rounds: Int) throws -> VectorStore {
        let dbURL = try dir(name).appendingPathComponent("test.sqlite")
        do { let s = try VectorStore(dbURL: dbURL); try write(s, files: files, round: 0); s.close() }
        for _ in 0 ..< 4 { let s = try VectorStore(dbURL: dbURL); s.close() }
        let store = try VectorStore(dbURL: dbURL)
        if !(store.splitBuiltForTest && store.v4DroppedForTest) { _ = store.runMigrationStampsForTest() }
        XCTAssertTrue(store.splitBuiltForTest && store.v4DroppedForTest, "the fixture is not on the split")
        XCTAssertGreaterThan(store.coveredRowsForTest, 0, "the fixture has no coverage claim")
        for round in 1 ... rounds { try write(store, files: files, round: round) }
        return store
    }

    private func assertEveryFileFindsItsNewest(_ store: VectorStore, files: Int, round: Int) {
        for f in Swift.stride(from: 0, to: files, by: 97) {
            let hit = store.search(vec(round * 100_000 + f * 2), filter: SearchFilter(), topK: 1).first
            XCTAssertEqual(hit?.path, "/c/f\(f).txt")
            XCTAssertEqual(hit?.score ?? 0, 1, accuracy: 0.02, "f\(f) came back with another vector")
        }
    }

    /// A covered, split index whose files are written again and again, as an index whose files are
    /// re-read every pass is: a stamp collects the old rows with nobody idle, and the row tables and
    /// the dead-row set give their storage back. Before, under coverage, nothing collected them
    /// short of an idle reclaim, and every row written stayed in memory.
    func testUnderCoverageAStampCollectsAndTheTablesShrink() throws {
        let files = 2_000
        let store = try coveredStore("collect-cov", files: files, rounds: 3)
        defer { store.close() }
        // The store's own timer may take the collection first (it no longer waits for an idle
        // Mac); the stamp here makes sure one has had its turn.
        store.timerStampForTest()
        let after = store.residentSearchMemory()
        XCTAssertGreaterThan(store.collectionsAheadCountForTest, 0, "nothing collected the tombstones")
        XCTAssertEqual(store.count, files * 2)
        XCTAssertEqual(store.deadRowsForTest, 0)
        XCTAssertEqual(after.deadSet, 0, "the dead-row set kept its buckets")
        assertFitted(after, rows: store.count)
        assertEveryFileFindsItsNewest(store, files: files, round: 3)
        XCTAssertNil(store.coverageAudit())
        // Written again after it: the windows, the CSR and the GPU arrays the swap installed carry on.
        try write(store, files: files, round: 4)
        assertEveryFileFindsItsNewest(store, files: files, round: 4)
        XCTAssertNil(store.coverageAudit())
    }

    /// THE FOLDER MAP WALKS THE ROWS A SLICE AT A TIME, and a collection of tombstones between two
    /// slices closes the rows up without a write: the walk went on over the old row numbers, past
    /// the end of the shorter table (a trap on the store queue) or over other files' rows.
    func testACollectionBetweenTwoSlicesOfTheFolderWalkStartsItOver() throws {
        let files = 2_000
        let store = try coveredStore("collect-walk", files: files, rounds: 3)
        defer { store.close() }
        let savedSlice = VectorStore.folderWalkSliceRows, savedBudget = VectorStore.deadBudgetOverride
        defer {
            VectorStore.folderWalkSliceRows = savedSlice; VectorStore.deadBudgetOverride = savedBudget
            VectorStore.folderWalkBetweenSlicesForTest = nil
        }
        VectorStore.deadBudgetOverride = 1
        VectorStore.folderWalkSliceRows = 500
        var swapped: Bool? = nil, round = 4
        // The store's own timer may collect first (nil): then there is nothing between the slices,
        // and the round is written and walked again.
        while swapped != true, round < 10 {
            try write(store, files: files, round: round)
            VectorStore.folderWalkBetweenSlicesForTest = { swapped = store.collectAheadForTest() }
            let cut = store.vectorsUnderFolder("/c", cap: .max, landmarkCap: 8, streaming: true)
            VectorStore.folderWalkBetweenSlicesForTest = nil
            let after = store.vectorsUnderFolder("/c", cap: .max, landmarkCap: 8)
            XCTAssertEqual(cut.paths.count, files, "round \(round)")
            XCTAssertEqual(cut.paths, after.paths, "round \(round): the walk drew other rows")
            round += 1
        }
        XCTAssertEqual(swapped, true, "the probe: no collection ever landed between two slices")
        assertEveryFileFindsItsNewest(store, files: files, round: round - 1)
        XCTAssertNil(store.coverageAudit())
    }

    /// A table written while the collection was being built (here with no write gate, which the
    /// check must not rely on): the swap is refused, nothing is lost, and the next one collects.
    func testACollectionBuiltOverAChangedTableIsNotSwappedIn() throws {
        let files = 2_000
        let store = try coveredStore("collect-refused", files: files, rounds: 3)
        defer { store.close() }
        VectorStore.collectAheadMidBuildForTest = { $0.rewriteFirstRowForTest() }
        let refused = store.collectAheadForTest()
        VectorStore.collectAheadMidBuildForTest = nil
        // nil: the store's own timer collected first, and there is nothing to refuse.
        if refused != nil {
            XCTAssertEqual(refused, false, "swapped in over a table that changed")
            XCTAssertGreaterThan(store.deadRowsForTest, 0)
            XCTAssertEqual(store.count, files * 2)
            assertEveryFileFindsItsNewest(store, files: files, round: 3)
            XCTAssertNotEqual(store.collectAheadForTest(), false)
        }
        XCTAssertEqual(store.deadRowsForTest, 0)
        XCTAssertEqual(store.count, files * 2)
        assertEveryFileFindsItsNewest(store, files: files, round: 3)
        XCTAssertNil(store.coverageAudit())
    }

    /// With no coverage claim the collection is the physical compaction; it too gives the storage back.
    func testACompactionGivesTheStorageBack() throws {
        VectorStore.quantBaseOverride = savedQuant
        let store = try VectorStore(dbURL: try dir("collect-flat").appendingPathComponent("test.sqlite"))
        defer { store.close() }
        let files = 2_000
        for round in 0 ... 3 { try write(store, files: files, round: round) }
        let before = store.residentSearchMemory()
        XCTAssertGreaterThan(before.deadSet, 0, "nothing to collect")
        store.collectTombstonesForTest()
        let after = store.residentSearchMemory()
        XCTAssertEqual(after.deadSet, 0)
        assertFitted(after, rows: store.count)
        for f in Swift.stride(from: 0, to: files, by: 97) {
            XCTAssertEqual(store.search(vec(3 * 100_000 + f * 2), filter: SearchFilter(), topK: 1).first?.path, "/c/f\(f).txt")
        }
    }
}
