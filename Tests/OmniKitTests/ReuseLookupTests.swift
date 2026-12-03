import XCTest
@testable import OmniKit

/// The reuse lookup (`vectorsForContentKeys`) answers the same whether its keys' pages were read
/// on the warmer's lanes first (PageWarmer.warm(contentKeys:)) or not, and the lanes run exactly
/// when the sample reads as cold.
final class ReuseLookupTests: XCTestCase {
    private let dim = 64

    private func tempDB() -> URL {
        let d = FileManager.default.temporaryDirectory.appendingPathComponent("reuselookup-\(UUID().uuidString)", isDirectory: true)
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

    private func key(_ i: Int) -> String { String(format: "%016x", 0xA000_0000 + i) }

    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        var d: Float = 0, na: Float = 0, nb: Float = 0
        for i in 0 ..< min(a.count, b.count) { d += a[i] * b[i]; na += a[i] * a[i]; nb += b[i] * b[i] }
        return d / (na * nb).squareRoot()
    }

    func testTheLookupIsTheSameWarmedOrNot() throws {
        let s = try VectorStore(dbURL: tempDB())
        defer { s.close() }
        try s.replaceMany((0 ..< 300).map { f in
            let path = "/reuse/d\(f % 7)/note \(f).md"
            return (path, (0 ..< 2).map { j in
                IndexedChunk(path: path, modified: 2, size: 9, kind: "text", chunkIndex: j, snippet: "passage \(j) of \(f)",
                             embedding: unit(f * 2 + j), chunkKey: key(f * 2 + j))
            })
        })
        // Every stored key, keys the index does not hold, an empty one and a repeated one, in an
        // order that is not the order they were written in.
        var keys = (0 ..< 600).map(key) + (0 ..< 40).map { key(10_000 + $0) } + ["", key(5), key(5), ""]
        keys = keys.enumerated().sorted { ($0.offset &* 7919) % 643 < ($1.offset &* 7919) % 643 }.map(\.element)

        let saved = VectorStore.PageWarmer.residentKeyNanos
        defer { VectorStore.PageWarmer.residentKeyNanos = saved }
        VectorStore.PageWarmer.residentKeyNanos = .max / 8       // no sample reads as cold
        let before = s.warmedKeysForTest
        let alone = s.vectorsForContentKeys(keys, dim: dim)
        XCTAssertEqual(s.warmedKeysForTest, before, "a sample at the resident speed went on to the lanes")
        VectorStore.PageWarmer.residentKeyNanos = 0              // every sample does
        let warmed = s.vectorsForContentKeys(keys, dim: dim)
        // Counted where a lane's statement stepped: the keys past the sample, less the two empty.
        let empties = keys.dropFirst(VectorStore.PageWarmer.keySample).filter(\.isEmpty).count
        XCTAssertEqual(s.warmedKeysForTest, before + keys.count - VectorStore.PageWarmer.keySample - empties,
                       "a cold sample did not send the rest of the keys to the lanes")

        XCTAssertEqual(alone.count, 600)
        XCTAssertEqual(alone, warmed)
        for i in [0, 5, 7, 311, 599] {
            XCTAssertGreaterThan(cosine(try XCTUnwrap(alone[key(i)]), unit(i)), 0.9999, "key \(i) is not the vector written under it")
        }
        XCTAssertNil(alone[""])
        XCTAssertNil(alone[key(10_003)])

        // After writes the lanes opened before: a file written again under new keys, one deleted.
        let again = "/reuse/d5/note 12.md"
        try s.replaceMany([(again, [IndexedChunk(path: again, modified: 3, size: 9, kind: "text", chunkIndex: 0, snippet: "new",
                                                  embedding: unit(77_000), chunkKey: key(77_000))])])
        s.deletePaths(["/reuse/d6/note 20.md"])
        let ask = [key(77_000), key(24), key(25), key(40), key(41), key(2), key(3), key(4), key(6), key(8), key(9), key(10)]
        VectorStore.PageWarmer.residentKeyNanos = .max / 8
        let alone2 = s.vectorsForContentKeys(ask, dim: dim)
        VectorStore.PageWarmer.residentKeyNanos = 0
        let warmed2 = s.vectorsForContentKeys(ask, dim: dim)
        XCTAssertEqual(alone2, warmed2)
        XCTAssertGreaterThan(cosine(try XCTUnwrap(alone2[key(77_000)]), unit(77_000)), 0.9999)
        XCTAssertGreaterThan(cosine(try XCTUnwrap(alone2[key(2)]), unit(2)), 0.9999)
        // The contents the rewrite and the delete let go are still answered, from the vectors a
        // write keeps (keepReleasedLocked), with the key index holding none of them.
        for i in [24, 25, 40, 41] {
            XCTAssertGreaterThan(cosine(try XCTUnwrap(alone2[key(i)], "key \(i) was let go and not kept"), unit(i)), 0.9999)
        }
    }

    /// A handful of keys is the sample itself: nothing goes on to the lanes, cold or not.
    func testAFewKeysAreTheSample() throws {
        let s = try VectorStore(dbURL: tempDB())
        defer { s.close() }
        try s.replaceMany((0 ..< 20).map { f in
            let path = "/reuse/few/note \(f).md"
            return (path, [IndexedChunk(path: path, modified: 2, size: 9, kind: "text", chunkIndex: 0, snippet: "p \(f)",
                                        embedding: unit(f), chunkKey: key(f))])
        })
        let saved = VectorStore.PageWarmer.residentKeyNanos
        defer { VectorStore.PageWarmer.residentKeyNanos = saved }
        VectorStore.PageWarmer.residentKeyNanos = 0
        let got = s.vectorsForContentKeys((0 ..< VectorStore.PageWarmer.keySample).map(key), dim: dim)
        XCTAssertEqual(got.count, VectorStore.PageWarmer.keySample)
        XCTAssertEqual(s.warmedKeysForTest, 0)
    }
}
