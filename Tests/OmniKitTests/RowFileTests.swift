import XCTest
@testable import OmniKit

/// The row file is patched, never half written: what a version changes is all it writes, and what it says is what it holds.
final class RowFileTests: XCTestCase {
    private var dir: URL!
    private var url: URL { dir.appendingPathComponent("t.rows") }

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("rowfile-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func header(_ gen: Int64) -> RowFile.Header {
        RowFile.Header(gen: gen, dim: 8, rowCount: 1, pathCount: 1, deadCount: 0, vecRows: 1, contentIDs: true, kinds: ["text"])
    }
    private func write(_ parts: [[UInt8]], gen: Int64) -> Int? {
        RowFile.write(header(gen), sizes: parts.map(\.count), to: url) { k, from, into in
            parts[k].withUnsafeBytes { into.copyMemory(from: UnsafeRawBufferPointer(rebasing: $0[from ..< from + into.count])) }
        }
    }
    private func check(_ parts: [[UInt8]], gen: Int64, _ what: String, line: UInt = #line) {
        guard let (header, file) = RowFile.open(url) else { return XCTFail("\(what): not there", line: line) }
        XCTAssertEqual(header.gen, gen, what, line: line)
        for (k, s) in header.sections.enumerated() { XCTAssertEqual([UInt8](file[s.at ..< s.at + s.bytes]), parts[k], "\(what), section \(k)", line: line) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path + ".tmp"), what, line: line)
    }

    func testOnlyTheChangedBlocksAreWritten() throws {
        var parts = [3 * RowFile.block + 100, 0, 77].map { n in (0 ..< n).map { UInt8(truncatingIfNeeded: $0 &* 31 >> 3) } }
        XCTAssertEqual(write(parts, gen: 1), 3 * RowFile.block + 177)
        check(parts, gen: 1, "whole")
        XCTAssertEqual(write(parts, gen: 2), 0, "nothing changed")
        check(parts, gen: 2, "the same again")
        parts[0][RowFile.block + 5] ^= 1
        XCTAssertEqual(write(parts, gen: 3), RowFile.block)
        check(parts, gen: 3, "a byte")
        parts[1] = [1, 2, 3]; parts[2].removeLast(7); parts[0] += [9, 9]
        XCTAssertEqual(write(parts, gen: 4), 3 + 70 + 102)
        check(parts, gen: 4, "grown and shrunk within their room")
        parts[1] = [UInt8](repeating: 5, count: 3 * RowFile.block)
        XCTAssertEqual(write(parts, gen: 5), parts.reduce(0) { $0 + $1.count }, "past its room: laid out anew")
        check(parts, gen: 5, "laid out anew")
    }

    func testAFileThatIsNotOneIsRefused() throws {
        XCTAssertNil(RowFile.open(url))
        try Data("{\"magic\":\"omni-rows-2\",\"gen\":1}\n".utf8).write(to: url)
        XCTAssertNil(RowFile.open(url), "an older format")
        let parts = [[UInt8](repeating: 7, count: RowFile.block * 2)]
        XCTAssertNotNil(write(parts, gen: 1))
        check(parts, gen: 1, "over what was there")
        let fh = try FileHandle(forWritingTo: url)
        try fh.truncate(atOffset: UInt64(RowFile.block)); try fh.close()
        XCTAssertNil(RowFile.open(url), "cut short")
    }
}
