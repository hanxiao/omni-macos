import XCTest
@testable import OmniKit

/// Interns rows described the way a reader thinks of them - path, kind, chunk, modified - into the
/// store's shape: a 24-byte `Row` of ids plus the per-file tables it indexes. Ids are dense by first
/// appearance, which is how the store assigns them, so a test's hand-written `fileID` still matches.
/// `modified` is per FILE, as it is in the schema (`files.modified`), so the last value given for a
/// path is the one every chunk of it reads.
struct Corpus {
    var idPath: [String] = [], idKind: [String] = []
    var meta: [VectorStore.FileMeta] = []
    private var pid: [String: Int32] = [:], kid: [String: UInt8] = [:]
    mutating func add(path: String, kind: String, chunkIndex: Int, modified: Double) -> VectorStore.Row {
        let f: Int32
        if let e = pid[path] { f = e } else {
            f = Int32(idPath.count); pid[path] = f; idPath.append(path); meta.append(.init())
        }
        meta[Int(f)] = .init(modified: modified)
        let k: UInt8
        if let e = kid[kind] { k = e } else { k = UInt8(idKind.count); kid[kind] = k; idKind.append(kind) }
        return VectorStore.Row(fid: f, kc: k, chunkIndex: chunkIndex)
    }
    var tables: VectorStore.RowTables {
        var t = PathTable()
        for p in idPath { t.append(p) }
        return .init(paths: t, idKind: idKind, fileMeta: meta)
    }
}

/// Differential + corner-case tests for the Fix #2 search reducer (`reduceTopK`), proving it returns
/// results identical to the original string-keyed best-per-path loop (`reduceTopKReference`), plus
/// the CRUD corner cases from the perf-plan checklist that touch the base/delta + fileID machinery.
final class VectorStoreReducerTests: XCTestCase {
    /// One row, one vector - the mapping every case below assumes, and what the store holds until
    /// contents are shared.
    private func identity(_ n: Int) -> [Int32] { (0 ..< n).map(Int32.init) }


    // Small reproducible RNG (Date/Math.random-free, deterministic across runs).
    struct XorShift {
        var s: UInt64
        init(_ seed: UInt64) { s = seed == 0 ? 0x9E3779B97F4A7C15 : seed }
        mutating func next() -> UInt64 { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return s }
        mutating func f01() -> Float { Float(next() >> 40) / Float(1 << 24) }                 // [0,1)
        mutating func int(_ n: Int) -> Int { n <= 0 ? 0 : Int(next() % UInt64(n)) }
    }

    private static let kinds = ["text", "image", "audio", "video"]
    private static let exts = ["txt", "png", "md"]

    /// Build a synthetic multichunk corpus exactly as VectorStore would: files inserted in order, so
    /// fileID is dense by first-appearance (id == file index). Returns rows + row-aligned fileID.
    private func makeCorpus(files F: Int, maxChunks: Int, rng: inout XorShift) -> ([VectorStore.Row], [Int32], Int, VectorStore.RowTables) {
        var cb = Corpus()
        var rows: [VectorStore.Row] = []
        var fileID: [Int32] = []
        for f in 0 ..< F {
            let kind = Self.kinds[f % 4]
            let ext = Self.exts[f % 3]
            let path = "/d\(f % 7)/file\(f).\(ext)"
            let modified = Double(rng.int(1000))
            let chunks = 1 + rng.int(maxChunks)
            for c in 0 ..< chunks {
                rows.append(cb.add(path: path, kind: kind, chunkIndex: c, modified: modified))
                fileID.append(Int32(f))
            }
        }
        return (rows, fileID, F, cb.tables)
    }

    private func randomFilter(_ rng: inout XorShift) -> SearchFilter {
        var filter = SearchFilter()
        if rng.int(3) == 0 {                                  // ~1/3: kind filter
            var ks = Set<String>()
            for k in Self.kinds where rng.int(2) == 0 { ks.insert(k) }
            filter.kinds = ks
        }
        if rng.int(4) == 0 { filter.folderPrefix = "/d\(rng.int(7))" }
        if rng.int(4) == 0 { filter.ext = Self.exts[rng.int(3)] }
        if rng.int(4) == 0 { filter.since = Double(rng.int(1000)) }
        return filter
    }

    private func key(_ h: SearchHit) -> String {
        "\(h.path)|\(h.score)|\(h.chunkIndex)|\(h.snippet)|\(h.kind)|\(h.modified)"
    }

    /// Core differential gate: with DISTINCT scores (no ties), the new reducer must be byte-identical
    /// to the reference - same files, same order, same per-file winner chunk/metadata - under every
    /// filter and topK. 2000 randomized trials.
    func testReducerMatchesReferenceRandomized() {
        var rng = XorShift(0xCAFEF00D)
        let topKs = [1, 5, 10, 40, 50, 200]
        for trial in 0 ..< 2000 {
            let F = 1 + rng.int(400)
            let (rows, fileID, fc, tables) = makeCorpus(files: F, maxChunks: 12, rng: &rng)
            let n = rows.count
            // Distinct scores: a permutation-ish unique value per row (no exact ties).
            var scores = [Float](repeating: 0, count: n)
            for i in 0 ..< n { scores[i] = Float(i) * 1.0009 + rng.f01() * 0.4 }
            // shuffle the score-to-row assignment so winners aren't always the last chunk
            for i in stride(from: n - 1, to: 0, by: -1) { let j = rng.int(i + 1); scores.swapAt(i, j) }
            let filter = randomFilter(&rng)
            let topK = topKs[rng.int(topKs.count)]

            let got = VectorStore.reduceTopK(scores: scores, fileID: fileID, occSlot: identity(fileID.count), fileCount: fc, rows: rows, tables: tables, filter: filter, topK: topK)
            let want = VectorStore.reduceTopKReference(scores: scores, rows: rows, tables: tables, filter: filter, topK: topK)

            // The kind-code fast path (dense per-row UInt8 + intern table, used by the store for
            // `type:` filters) must produce the identical result as the string-compare fallback.
            var kindID: [String: UInt8] = [:]
            let kindCode: [UInt8] = rows.map { r in
                if let id = kindID[tables.kind(r)] { return id }
                let id = UInt8(kindID.count); kindID[tables.kind(r)] = id; return id
            }
            let gotKC = VectorStore.reduceTopK(scores: scores, fileID: fileID, occSlot: identity(fileID.count), fileCount: fc, rows: rows, tables: tables,
                                               filter: filter, topK: topK, kindCode: kindCode, kindID: kindID)
            XCTAssertEqual(gotKC.map(key), want.map(key), "trial \(trial): kind-code path")

            XCTAssertEqual(got.count, want.count, "trial \(trial): count")
            XCTAssertEqual(got.map(key), want.map(key), "trial \(trial): F=\(F) n=\(n) topK=\(topK) filter kinds=\(filter.kinds) prefix=\(String(describing: filter.folderPrefix)) ext=\(String(describing: filter.ext)) since=\(String(describing: filter.since))")
            // invariants
            XCTAssertEqual(got.map(\.path).count, Set(got.map(\.path)).count, "distinct files")
            XCTAssertEqual(got.map(\.score), got.map(\.score).sorted(by: >), "sorted desc")
        }
    }

    /// Tombstoned rows are skipped, through the flat mask the reducer fills from the set: the same
    /// winners as the reference over a corpus whose dead rows cannot score.
    func testTombstonedRowsAreSkipped() {
        var rng = XorShift(0xDEADF00D)
        for trial in 0 ..< 400 {
            let F = 1 + rng.int(200)
            let (rows, fileID, fc, tables) = makeCorpus(files: F, maxChunks: 12, rng: &rng)
            let n = rows.count
            var scores = [Float](repeating: 0, count: n)
            for i in 0 ..< n { scores[i] = Float(i) * 1.0009 + rng.f01() * 0.4 }
            for i in stride(from: n - 1, to: 0, by: -1) { let j = rng.int(i + 1); scores.swapAt(i, j) }
            var dead = Set<Int32>()
            for i in 0 ..< n where rng.int(5) == 0 { dead.insert(Int32(i)) }
            dead.insert(Int32(n + 3))   // a tombstone past the rows is ignored
            var masked = scores
            for d in dead where Int(d) < n { masked[Int(d)] = .nan }
            let filter = randomFilter(&rng)
            let topK = [1, 10, 50][rng.int(3)]
            let got = VectorStore.reduceTopK(scores: scores, fileID: fileID, occSlot: identity(fileID.count), fileCount: fc,
                                             rows: rows, tables: tables, filter: filter, topK: topK, dead: dead)
            let want = VectorStore.reduceTopKReference(scores: masked, rows: rows, tables: tables, filter: filter, topK: topK)
            XCTAssertEqual(got.map(key), want.map(key), "trial \(trial): n=\(n) dead=\(dead.count)")
            XCTAssertFalse(got.contains { h in dead.contains { Int($0) < n && tables.path(rows[Int($0)]) == h.path && rows[Int($0)].chunkIndex == h.chunkIndex } },
                           "trial \(trial): a tombstoned row won")
        }
    }

    /// Ties ACROSS files at the top-K boundary: result count and the multiset of returned scores must
    /// match the reference (the exact set of boundary files may differ - both use an unstable sort).
    func testReducerTiesAcrossFilesBoundary() {
        var cb = Corpus()
        // 6 single-chunk files, scores: three at 0.9, three at 0.5. topK=2 straddles the 0.9 tie.
        var rows: [VectorStore.Row] = []; var fileID: [Int32] = []
        let s: [Float] = [0.9, 0.9, 0.9, 0.5, 0.5, 0.5]
        for f in 0 ..< 6 { rows.append(cb.add(path: "/p\(f).txt", kind: "text", chunkIndex: 0, modified: 0)); fileID.append(Int32(f)) }
        for topK in 1 ... 6 {
            let got = VectorStore.reduceTopK(scores: s, fileID: fileID, occSlot: identity(fileID.count), fileCount: 6, rows: rows, tables: cb.tables, filter: .init(), topK: topK)
            let want = VectorStore.reduceTopKReference(scores: s, rows: rows, tables: cb.tables, filter: .init(), topK: topK)
            XCTAssertEqual(got.count, want.count, "topK=\(topK) count")
            XCTAssertEqual(got.map(\.score).sorted(by: >), want.map(\.score).sorted(by: >), "topK=\(topK) score multiset")
            XCTAssertEqual(Set(got.map(\.path)).count, got.count, "distinct files")
        }
    }

    /// Tie WITHIN a file: multiple chunks at the same max score must pick the lowest chunk index,
    /// matching the reference's first-seen semantics.
    func testReducerTieWithinFilePicksLowestChunk() {
        var cb = Corpus()
        var rows: [VectorStore.Row] = []; var fileID: [Int32] = []
        for c in 0 ..< 5 { rows.append(cb.add(path: "/only.txt", kind: "text", chunkIndex: c, modified: 0)); fileID.append(0) }
        let s: [Float] = [0.3, 0.9, 0.9, 0.9, 0.2]   // max 0.9 first at chunk index 1
        let got = VectorStore.reduceTopK(scores: s, fileID: fileID, occSlot: identity(fileID.count), fileCount: 1, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        let want = VectorStore.reduceTopKReference(scores: s, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        XCTAssertEqual(got.count, 1)
        XCTAssertEqual(got.first?.chunkIndex, want.first?.chunkIndex)
        XCTAssertEqual(got.first?.chunkIndex, 1, "lowest-index chunk at the max score wins")
    }

    /// NaN/inf scores are skipped identically; a file whose only chunks are NaN is absent.
    func testReducerSkipsNonFinite() {
        var cb = Corpus()
        var rows: [VectorStore.Row] = []; var fileID: [Int32] = []
        for f in 0 ..< 3 { for c in 0 ..< 2 { rows.append(cb.add(path: "/f\(f).txt", kind: "text", chunkIndex: c, modified: 0)); fileID.append(Int32(f)) } }
        let s: [Float] = [.nan, .infinity, 0.7, 0.6, .nan, .nan]   // f0: NaN/inf, f1: 0.7/0.6, f2: NaN/NaN
        let got = VectorStore.reduceTopK(scores: s, fileID: fileID, occSlot: identity(fileID.count), fileCount: 3, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        let want = VectorStore.reduceTopKReference(scores: s, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        XCTAssertEqual(got.map(key), want.map(key))
        XCTAssertEqual(got.count, 1, "only f1 has a finite score")
        XCTAssertEqual(got.first?.path, "/f1.txt")
    }

    /// `since` is a property of the FILE: `modified` lives in `files`, so every chunk of a file
    /// carries the same value and the filter keeps or drops the file whole.
    ///
    /// This used to feed one file two chunks with DIFFERENT modified times and check that the
    /// passing chunk won. That input cannot occur - the loaders read `files.modified`, and replace()
    /// drops a file's old rows before appending its new ones - and since rows stopped carrying
    /// per-file facts it cannot even be written down. What can occur is asserted instead, against
    /// the reference, from both sides of the cutoff.
    func testReducerSinceFilterIsPerFile() {
        var cb = Corpus()
        var rows: [VectorStore.Row] = []; var fileID: [Int32] = []
        rows.append(cb.add(path: "/old.txt", kind: "text", chunkIndex: 0, modified: 100)); fileID.append(0)
        rows.append(cb.add(path: "/old.txt", kind: "text", chunkIndex: 1, modified: 100)); fileID.append(0)
        rows.append(cb.add(path: "/new.txt", kind: "text", chunkIndex: 0, modified: 200)); fileID.append(1)
        var filter = SearchFilter(); filter.since = 150
        let s: [Float] = [0.9, 0.8, 0.1]   // the old file scores higher and must still be dropped whole
        let got = VectorStore.reduceTopK(scores: s, fileID: fileID, occSlot: identity(fileID.count), fileCount: 2, rows: rows, tables: cb.tables, filter: filter, topK: 10)
        let want = VectorStore.reduceTopKReference(scores: s, rows: rows, tables: cb.tables, filter: filter, topK: 10)
        XCTAssertEqual(got.map(key), want.map(key))
        XCTAssertEqual(got.map(\.path), ["/new.txt"], "every chunk of the old file is excluded, not just some")
        filter.since = 50
        let both = VectorStore.reduceTopK(scores: s, fileID: fileID, occSlot: identity(fileID.count), fileCount: 2, rows: rows, tables: cb.tables, filter: filter, topK: 10)
        XCTAssertEqual(both.map(\.path), ["/old.txt", "/new.txt"])
    }

    func testReducerEmptyAndSingle() {
        var cb = Corpus()
        XCTAssertTrue(VectorStore.reduceTopK(scores: [], fileID: [], occSlot: [], fileCount: 0, rows: [], tables: Corpus().tables, filter: .init(), topK: 10).isEmpty)
        let rows: [VectorStore.Row] = [cb.add(path: "/a.txt", kind: "text", chunkIndex: 0, modified: 0)]
        let got = VectorStore.reduceTopK(scores: [0.5], fileID: [0], occSlot: [0], fileCount: 1, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        XCTAssertEqual(got.count, 1); XCTAssertEqual(got.first?.score, 0.5)
        // topK <= 0 yields nothing
        XCTAssertTrue(VectorStore.reduceTopK(scores: [0.5], fileID: [0], occSlot: [0], fileCount: 1, rows: rows, tables: cb.tables, filter: .init(), topK: 0).isEmpty)
    }

    /// TWO ROWS, ONE VECTOR. The shape the whole redesign exists for: the same content in two
    /// files, stored once. Each file must still get a hit, both must carry that content's score,
    /// and each must name its OWN row - a reducer that indexed scores by row would read past the
    /// end of the score vector or score the wrong content entirely.
    func testASharedVectorScoresBothFilesThatHoldIt() {
        var cb = Corpus()
        let rows = [cb.add(path: "/a.txt", kind: "text", chunkIndex: 0, modified: 0),
                    cb.add(path: "/b.txt", kind: "text", chunkIndex: 0, modified: 0),
                    cb.add(path: "/b.txt", kind: "text", chunkIndex: 1, modified: 0)]
        let fileID: [Int32] = [0, 1, 1]
        let occSlot: [Int32] = [0, 0, 1]        // rows 0 and 1 share slot 0
        let scores: [Float] = [0.9, 0.2]        // ONE score per slot, not per row
        let got = VectorStore.reduceTopK(scores: scores, fileID: fileID, occSlot: occSlot,
                                         fileCount: 2, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        XCTAssertEqual(got.count, 2)
        XCTAssertEqual(got.map(\.path).sorted(), ["/a.txt", "/b.txt"])
        for h in got { XCTAssertEqual(h.score, 0.9, accuracy: 1e-6, "\(h.path) lost the shared score") }
    }

    /// A score vector SHORTER than the rows is normal once contents are shared, and must not read
    /// out of bounds or drop the rows that do resolve.
    func testAScoreVectorShorterThanTheRowsIsFine() {
        var cb = Corpus()
        let rows = (0 ..< 4).map { cb.add(path: "/f\($0).txt", kind: "text", chunkIndex: 0, modified: 0) }
        let got = VectorStore.reduceTopK(scores: [0.5], fileID: [0, 1, 2, 3], occSlot: [0, 0, 0, 0],
                                         fileCount: 4, rows: rows, tables: cb.tables, filter: .init(), topK: 10)
        XCTAssertEqual(got.count, 4)
    }
}
