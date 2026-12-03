import XCTest
@testable import OmniKit

/// The read-ahead a search's gather asks for (Vec16Buffer.readAhead): reads are started where the
/// page cache has none of the rows, and nothing is asked where it holds them.
final class VectorReadAheadTests: XCTestCase {
    private let dim = 768

    /// Whether every one of `rows` has its first page in the page cache.
    private func resident(_ buf: Vec16Buffer, _ rows: [Int32]) -> Bool {
        let page = Int(getpagesize())
        return buf.withUnsafeBufferPointer { p in
            guard let base = p.baseAddress else { return false }
            let raw = UnsafeMutableRawPointer(mutating: UnsafeRawPointer(base))
            var state: CChar = 0
            for r in rows {
                let off = (Int(r) * dim * 2) & ~(page - 1)
                if mincore(raw + off, page, &state) != 0 || Int32(state) & MINCORE_INCORE == 0 { return false }
            }
            return true
        }
    }

    func testReadsAreStartedOnlyWhereThePageCacheHasNone() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("omni-readahead-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        // 96 MB of rows, written and synced, then cloned: a clone is another file to the page
        // cache, so none of its pages are there, though the bytes on disk are the same.
        let rowCount = 65_536, elems = rowCount * dim
        let src = dir.appendingPathComponent("rows.src"), dst = dir.appendingPathComponent("rows.vecs")
        FileManager.default.createFile(atPath: src.path, contents: nil)
        let h = try FileHandle(forWritingTo: src)
        var block = [UInt16](repeating: 0, count: 1024 * dim)
        for b in 0 ..< rowCount / 1024 {
            for i in 0 ..< block.count { block[i] = UInt16(truncatingIfNeeded: b &* 31 &+ i) }
            try block.withUnsafeBytes { try h.write(contentsOf: Data($0)) }
        }
        try h.synchronize(); try h.close()
        guard clonefile(src.path, dst.path, 0) == 0 else { throw XCTSkip("no clones on this volume") }

        let buf = Vec16Buffer()
        XCTAssertTrue(buf.mapPersistent(url: dst, tailSlackElements: 0, adoptElements: elems))
        defer { buf.releaseAll() }
        let rows = (0 ..< 512).map { Int32($0 * 127 + 5) }   // one row in 127: every one its own page
        XCTAssertFalse(resident(buf, rows), "a new clone's pages were already in the page cache: the test has no cold file to read")

        XCTAssertTrue(rows.withUnsafeBufferPointer { buf.readAhead(rows: $0, rowElems: dim) }, "a cold sample starts the reads")
        // The reads were started, not waited for: every row is there shortly, untouched by us.
        let deadline = Date().addingTimeInterval(10)
        while !resident(buf, rows), Date() < deadline { usleep(2_000) }
        XCTAssertTrue(resident(buf, rows), "the rows' pages never arrived: the advice read nothing")
        // And the bytes are the file's.
        buf.withUnsafeBufferPointer { p in
            let r = Int(rows[100]), b = r / 1024, i = (r % 1024) * dim
            XCTAssertEqual(p[r * dim], UInt16(truncatingIfNeeded: b &* 31 &+ i))
        }
        XCTAssertFalse(rows.withUnsafeBufferPointer { buf.readAhead(rows: $0, rowElems: dim) }, "a resident sample starts nothing")

        // Rows the file does not back, in any order, and no rows: no reads, no fault.
        let past = [Int32(rowCount + 9), Int32(rowCount * 4), 3, Int32(rowCount - 1)]
        _ = past.withUnsafeBufferPointer { buf.readAhead(rows: $0, rowElems: dim) }
        XCTAssertFalse([Int32]().withUnsafeBufferPointer { buf.readAhead(rows: $0, rowElems: dim) })
    }

    func testAHeapBufferAsksNothing() {
        let buf = Vec16Buffer()
        buf.append(contentsOf: [UInt16](repeating: 7, count: 4 * dim))
        XCTAssertFalse([Int32(0), 1, 2, 3].withUnsafeBufferPointer { buf.readAhead(rows: $0, rowElems: dim) })
    }
}
