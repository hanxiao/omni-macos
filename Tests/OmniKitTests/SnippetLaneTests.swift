import XCTest
@testable import OmniKit

/// A search's snippets read on the lanes (VectorStore.SnippetLanes) are the snippets the store's
/// own statement reads: every hit's text and locator, whatever its kind, its path's spelling, or
/// what was written since the lanes were opened.
final class SnippetLaneTests: XCTestCase {
    private let dim = 64

    private func tempDB() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("snippetlanes-\(UUID().uuidString)", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: d) }
        return d.appendingPathComponent("index.sqlite")
    }

    private func unit(_ seed: Int) -> [Float] {
        var v = [Float](repeating: 0, count: dim)
        var s = UInt64(truncatingIfNeeded: seed &* 2_654_435_761 &+ 12345)
        var n: Float = 0
        for i in 0 ..< dim {
            s ^= s << 13; s ^= s >> 7; s ^= s << 17
            let x = Float(s >> 40) / Float(1 << 24) - 0.5
            v[i] = x; n += x * x
        }
        let inv = n > 0 ? 1 / n.squareRoot() : 0
        for i in 0 ..< dim { v[i] *= inv }
        return v
    }

    /// 300 files: text of one to three passages with locators, pictures with no snippet (their
    /// name stands in), a snippet with a quote and a newline, a name in two Unicode spellings.
    private func files(_ range: Range<Int>, tag: String = "") -> [(path: String, chunks: [IndexedChunk])] {
        range.map { f in
            if f % 7 == 3 {
                let path = "/lanes/pictures/IMG_\(f)\(tag).heic"
                return (path, [IndexedChunk(path: path, modified: 2, size: 9, kind: "image", chunkIndex: 0, snippet: "", embedding: unit(f * 31))])
            }
            let name = f % 11 == 5 ? "re\u{0301}sume\u{0301} \(f)\(tag).md" : f % 11 == 6 ? "r\u{00E9}sum\u{00E9} \(f)\(tag).md" : "note \(f)\(tag).md"
            let path = "/lanes/notes/d\(f % 9)/\(name)"
            let chunks = (0 ..< 1 + f % 3).map { j in
                IndexedChunk(path: path, modified: 2, size: 40, kind: "text", chunkIndex: j,
                             snippet: "passage \(j) of file \(f)\(tag): it's \"quoted\"\nand broken", embedding: unit(f * 31 + j),
                             locator: j == 0 ? "" : "Line \(j * 40 + 1)")
            }
            return (path, chunks)
        }
    }

    private func bothWays(_ s: VectorStore, _ q: [Float], topK: Int, file: StaticString = #filePath, line: UInt = #line) -> [SearchHit] {
        let saved = VectorStore.snippetLaneFloor
        defer { VectorStore.snippetLaneFloor = saved }
        VectorStore.snippetLaneFloor = .max
        let before = s.laneAnswersForTest
        let alone = s.search(q, filter: SearchFilter(), topK: topK)
        XCTAssertEqual(s.laneAnswersForTest, before, "under the floor a lane answered", file: file, line: line)
        VectorStore.snippetLaneFloor = 1
        let lanes = s.search(q, filter: SearchFilter(), topK: topK)
        // Every hit was a lane's answer, none the store's own statement's: the comparison below
        // is the lanes against the store, not the store against itself.
        XCTAssertEqual(s.laneAnswersForTest, before + lanes.count, "the lanes did not answer every hit", file: file, line: line)
        XCTAssertEqual(alone.count, lanes.count, file: file, line: line)
        for (a, b) in zip(alone, lanes) {
            XCTAssertEqual(a.path, b.path, file: file, line: line)
            XCTAssertEqual(a.snippet, b.snippet, "the snippet of \(a.path)", file: file, line: line)
            XCTAssertEqual(a.locator, b.locator, "the locator of \(a.path)", file: file, line: line)
            XCTAssertEqual(a.chunkIndex, b.chunkIndex, file: file, line: line)
        }
        return lanes
    }

    func testTheLanesReadWhatTheStoreReads() throws {
        let s = try VectorStore(dbURL: tempDB())
        defer { s.close() }
        try s.replaceMany(files(0 ..< 300))
        for seed in [1, 31 * 40, 31 * 122 + 1, 31 * 250 + 2] {
            let hits = bothWays(s, unit(seed), topK: 120)
            XCTAssertEqual(hits.count, 120)
            // Not an empty comparison: text hits carry their passage, pictures their name.
            XCTAssertTrue(hits.contains { $0.kind == "text" && $0.snippet.hasPrefix("passage ") && $0.snippet.contains("\"quoted\"\nand") })
            XCTAssertTrue(hits.contains { $0.kind == "image" && $0.snippet.hasPrefix("IMG_") })
            XCTAssertTrue(hits.contains { $0.locator.hasPrefix("Line ") })
        }
    }

    /// The lanes were opened before these writes: a replaced file's new words, a new file, and a
    /// deleted one are read as the store has them now.
    func testWritesAfterTheLanesOpenedAreSeen() throws {
        let s = try VectorStore(dbURL: tempDB())
        defer { s.close() }
        try s.replaceMany(files(0 ..< 200))
        _ = bothWays(s, unit(31 * 12), topK: 120)          // the lanes are open now
        try s.replaceMany(files(0 ..< 60, tag: ""))          // the same paths written again
        let rewritten = "/lanes/notes/d3/note 12.md"
        try s.replaceMany([(rewritten, [IndexedChunk(path: rewritten, modified: 5, size: 7, kind: "text", chunkIndex: 0,
                                                     snippet: "written after the lanes opened", embedding: unit(31 * 12))])])
        try s.replaceMany(files(200 ..< 260, tag: " new"))
        s.deletePaths(["/lanes/notes/d2/note 20.md"])
        let hits = bothWays(s, unit(31 * 12), topK: 120)
        XCTAssertEqual(hits.first?.path, rewritten)
        XCTAssertEqual(hits.first?.snippet, "written after the lanes opened")
        XCTAssertFalse(hits.contains { $0.path == "/lanes/notes/d2/note 20.md" })
        XCTAssertTrue(bothWays(s, unit(31 * 230), topK: 120).contains { $0.path.contains(" new") && $0.snippet.contains(" new:") })
    }

    /// A handful of hits is read by the store itself, and the lanes are never opened for it.
    func testAFewHitsStayOnTheStoresOwnStatement() throws {
        let s = try VectorStore(dbURL: tempDB())
        defer { s.close() }
        try s.replaceMany(files(0 ..< 100))
        XCTAssertEqual(VectorStore.snippetLaneFloor, 24)
        let hits = s.search(unit(31 * 50), filter: SearchFilter(), topK: 10)
        XCTAssertEqual(hits.count, 10)
        XCTAssertTrue(hits.allSatisfy { !$0.snippet.isEmpty })
        XCTAssertEqual(s.laneAnswersForTest, 0)
        // And a list's worth goes to them.
        XCTAssertEqual(s.search(unit(31 * 50), filter: SearchFilter(), topK: 60).count, 60)
        XCTAssertEqual(s.laneAnswersForTest, 60)
    }

    /// The lanes by themselves: an answer a hit, none for a row that is not there, nil once closed.
    func testALaneAnswersOnlyWhatIsThere() throws {
        let url = tempDB()
        let s = try VectorStore(dbURL: url)
        defer { s.close() }
        try s.replaceMany(files(0 ..< 40))
        let lanes = VectorStore.SnippetLanes(dbURL: url)
        let asks = [VectorStore.SnippetLanes.Ask(dir: "/lanes/notes/d1", name: "note 1.md", ordinal: 1),
                    .init(dir: "/lanes/notes/d1", name: "note 1.md", ordinal: 9),
                    .init(dir: "/lanes/nowhere", name: "none.md", ordinal: 0),
                    .init(dir: "/lanes/pictures", name: "IMG_3.heic", ordinal: 0),
                    .init(dir: "/lanes/notes/d2", name: "note 2.md", ordinal: 2)]
        let got = try XCTUnwrap(lanes.read(s.snippetSQLForTest, asks))
        XCTAssertEqual(got.map(\.found), [true, false, false, true, true])
        XCTAssertEqual(got[0].snippet, "passage 1 of file 1: it's \"quoted\"\nand broken")
        XCTAssertEqual(got[0].locator, "Line 41")
        XCTAssertEqual(got[3].snippet, "IMG_3.heic")
        XCTAssertEqual(got[4].locator, "Line 81")
        lanes.close()
        XCTAssertNil(lanes.read(s.snippetSQLForTest, asks))
    }
}
