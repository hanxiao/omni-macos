import XCTest
import CoreGraphics
import SQLite3
@testable import OmniKit

final class IdentifierLookupTests: XCTestCase {
    func testWhatCountsAsAnIdentifier() {
        // No exceptions by shape: a date, a reading or a size is found exactly like an order number.
        for t in ["INV-2041", "K7Q2LM", "OPS-0417", "4815162342", "114-3328-9912", "YN20260815", "M-417", "kv24", "JTMRFREV0HD123456",
                  "2026-03-01", "500ml", "1280x720", "4e-06"] {
            XCTAssertTrue(IDTokens.isIdentifier(t), t)
        }
        // Not a token at all (a '.' or ':' inside), too short, or too few digits with no letter.
        for t in ["21.4C", "101.3kPa", "2026-03-01T00:00:00Z", "v1.2.3", "110-115", "2026", "hello", "abc"] {
            XCTAssertFalse(IDTokens.isIdentifier(t), t)
        }
        XCTAssertEqual(IDTokens.tokens(in: "Invoice INV-2041, see ref/ref_layer0.py and 4.28e-06."), ["inv-2041", "ref_layer0", "28e-06"])
        XCTAssertEqual(IDTokens.tokens(in: "Meeting on 2026-03-01: bring 500ml."), ["2026-03-01", "500ml"])
    }

    /// The sidecars are built with the store, not lazily: the decode workers record identifiers
    /// concurrently, and a lazy first use from two threads built two indexes and freed one under the
    /// thread still using it (EXC_BAD_ACCESS in IDIndex.deinit, a fresh store's first pass).
    func testSidecarsTakeConcurrentFirstUse() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ids-race-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try VectorStore(dbURL: dir.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        DispatchQueue.concurrentPerform(iterations: 64) { i in
            store.idIndex.record(contentKey: StoreSchema.contentDigestHex("race-\(i)"), chunks: [["inv-\(1000 + i)"]])
            _ = store.enrichLedger
        }
        store.idIndex.flush()
        XCTAssertEqual(store.idIndex.lookup(["inv-1007"]).first?.contentKey, StoreSchema.contentDigestHex("race-7"))
    }

    final class Fixed: Embedder, @unchecked Sendable {
        let dim = 8
        private func v(_ s: String) -> [Float] {
            var out = [Float](repeating: 0, count: 8)
            for (i, b) in s.utf8.enumerated() { out[i % 8] += Float(b % 13) }
            let n = out.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return n > 0 ? out.map { $0 / n } : [1, 0, 0, 0, 0, 0, 0, 0]
        }
        func embedText(_ text: String, as type: OmniInputType) -> [Float] { v(text) }
        func embedTextBatch(_ texts: [String], as type: OmniInputType) -> [[Float]] { texts.map(v) }
        func embedImage(_ image: CGImage) -> [Float]? { nil }
        func embedImages(_ raws: [OmniVisionPreprocess.RawPatches]) -> [[Float]]? { nil }
        func embedVideoFrames(_ frames: [CGImage]) -> [Float]? { nil }
        func embedAudio(_ url: URL) -> [Float]? { nil }
        func embedAudioMel(_ mel: [Float], frames: Int) -> [Float]? { nil }
        func embedAudioMelBatch(_ mels: [[Float]], frames: [Int]) -> [[Float]]? { nil }
    }

    func testALookupFindsTheFileAtItsChunkThroughRenameBackfillAndDelete() throws {
        var root = FileManager.default.temporaryDirectory.appendingPathComponent("ids-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        if let rp = realpath(root.path, nil) { root = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let db = root.deletingLastPathComponent().appendingPathComponent("ids-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: db) }
        // The code sits in the third chunk of a long note; a twin note has a near-miss code.
        let filler = (0 ..< 200).map { "Line \($0) of the weekly notes about planning and hiring." }.joined(separator: "\n")
        let note = root.appendingPathComponent("notes.txt")
        try (filler + "\nThe booking reference is ZX-90417 for the hotel.\n" + filler).write(to: note, atomically: true, encoding: .utf8)
        try (filler + "\nThe booking reference is ZX-90471 for the car.\n").write(to: root.appendingPathComponent("other.txt"), atomically: true, encoding: .utf8)
        let embedder = Fixed()
        var store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        func pass() {
            let indexer = Indexer(store: store, embedder: embedder)
            let done = expectation(description: "pass")
            indexer.index(roots: [root], settings: IndexSettings(enabledKinds: [.text])) { p in if p.done { done.fulfill() } }
            wait(for: [done], timeout: 300)
        }
        func lookup(_ q: String, filter: SearchFilter = SearchFilter()) -> [SearchHit] {
            store.search(embedder.embedText(q, as: .query), filter: filter, topK: 20, textQuery: q)
        }
        pass()
        XCTAssertNotNil(store.contentKeys(paths: [note.path])[note.path], "content keys by path read nothing (MCP content_key)")
        var hits = lookup("ZX-90417")
        XCTAssertEqual(hits.first?.path, note.path)
        XCTAssertGreaterThan(hits.first?.chunkIndex ?? 0, 0, "opened at the first chunk, not the one holding the code")
        XCTAssertNotEqual(hits.dropFirst().first?.score ?? 0, hits.first?.score ?? 0)
        XCTAssertFalse(lookup("ZX-90417", filter: { var f = SearchFilter(); f.kinds = ["image"]; return f }()).contains { $0.path == note.path }, "the kind filter was ignored")

        // The sidecar lost: the next full pass reads the identifiers back without embedding.
        store.close()
        for ext in ["terms", "terms-wal", "terms-shm"] { try? FileManager.default.removeItem(at: db.appendingPathComponent("index.sqlite.\(ext)")) }
        store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        XCTAssertNotEqual(lookup("ZX-90417").first?.path, note.path, "found without the sidecar (control)")
        pass()
        hits = lookup("ZX-90417")
        XCTAssertEqual(hits.first?.path, note.path, "the backfill did not restore the lookup")

        // Renamed: the content key goes with it.
        let renamed = root.appendingPathComponent("hotel notes.txt")
        try FileManager.default.moveItem(at: note, to: renamed)
        pass()
        XCTAssertEqual(lookup("ZX-90417").first?.path, renamed.path)

        // Deleted: nothing to find; the key resolves to no file, and a sweep drops it.
        try FileManager.default.removeItem(at: renamed)
        pass()
        XCTAssertFalse(lookup("ZX-90417").contains { $0.path == renamed.path })
        IDIndex.grace = 0
        defer { IDIndex.grace = 600 }
        store.idIndex.sweep(now: true)
        store.idIndex.settle()
        XCTAssertTrue(store.idIndex.lookup(["zx-90417"]).isEmpty, "a deleted file's identifiers survived the sweep")
        XCTAssertEqual(store.idIndex.lookup(["zx-90471"]).count, 1, "the other note's went with them")
    }
}

/// The sorted runs themselves: against a plain dictionary, over merges, dead contents, a cut and a take-over.
final class IDIndexTests: XCTestCase {
    private var dir: URL!
    private var db: URL { dir.appendingPathComponent("index.sqlite") }
    /// The contents "a file holds", as the store would say.
    private final class Held: @unchecked Sendable {
        let lock = NSLock()
        private var held = Set<String>()
        var known = true
        func set(_ f: (inout Set<String>) -> Void) { lock.withLock { f(&held) } }
        func of(_ k: [String]) -> Set<String>? { lock.withLock { known ? held.intersection(k) : nil } }
    }
    private let held = Held()

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("idindex-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        IDIndex.grace = 0
    }
    override func tearDownWithError() throws { IDIndex.grace = 600; try? FileManager.default.removeItem(at: dir) }

    /// How long the store takes to say what is held: a merge has its table by then, and waits.
    private var slow: UInt32 = 0

    private func ck(_ n: Int) -> String { StoreSchema.contentDigestHex("content-\(n)") }
    private func open() -> IDIndex {
        let i = IDIndex(indexURL: db)
        i.live = { [held, slow] in usleep(slow); return held.of($0) }
        return i
    }
    private func ints(_ sql: String, _ file: String = ".terms") -> [Int] {
        var h: OpaquePointer?, st: OpaquePointer?, out: [Int] = []
        defer { sqlite3_finalize(st); sqlite3_close(h) }
        XCTAssertEqual(sqlite3_open(db.path + file, &h), SQLITE_OK)
        XCTAssertEqual(sqlite3_prepare_v2(h, sql, -1, &st, nil), SQLITE_OK, String(cString: sqlite3_errmsg(h)))
        while sqlite3_step(st) == SQLITE_ROW { out.append(Int(sqlite3_column_int64(st, 0))) }
        return out
    }
    private func same(_ index: IDIndex, _ want: [String: [String: Int]], _ what: String, line: UInt = #line) {
        for (token, places) in want {
            let got = Dictionary(index.lookup([token]).map { ($0.contentKey, $0.chunk) }, uniquingKeysWith: { a, _ in a })
            XCTAssertEqual(got, places.count > 200 ? [:] : places, "\(what): \(token)", line: line)
        }
    }

    /// Four hundred contents recorded in batches of every size, some let go and some come again, read back after every
    /// round against what was put in; then opened again.
    func testLookupsAnswerWhatWasRecordedThroughMerges() {
        var seed: UInt64 = 7
        func roll(_ n: Int) -> Int { seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407; return Int((seed >> 33) % UInt64(n)) }
        var index = open(), want: [String: [String: Int]] = [:], texts: [Int: [[String]]] = [:], alive = Set<Int>()
        for round in 0 ..< 60 {
            for _ in 0 ..< 1 + roll(12) {
                let n = roll(400)
                let text = texts[n] ?? (0 ..< roll(5)).map { _ in (0 ..< roll(40)).map { _ in roll(3) == 0 ? "tag-\(roll(30))" : "id-\(roll(9_000))x" } }
                texts[n] = text
                alive.insert(n)
                held.set { $0.insert(ck(n)) }
                index.record(contentKey: ck(n), chunks: text)
            }
            for n in alive where roll(25) == 0 { alive.remove(n); held.set { $0.remove(ck(n)) } }
            if round % 10 == 9 { index.settle() }
            if round == 30 { index.close(); index = open() }
            want = [:]
            for n in alive { for (c, chunk) in texts[n]!.enumerated() { for t in chunk { want[t, default: [:]][ck(n)] = min(want[t]?[ck(n)] ?? .max, c) } } }
            // One that was let go may still answer until a merge has met it: its digest resolves to no file.
            for (token, places) in want where round % 6 == 5 {
                let got = Dictionary(index.lookup([token]).map { ($0.contentKey, $0.chunk) }, uniquingKeysWith: { a, _ in a })
                XCTAssertEqual(got.filter { places[$0.key] != nil }, places, "round \(round): \(token)")
            }
        }
        index.sweep(now: true)
        index.settle()
        same(index, want, "swept")
        XCTAssertEqual(ints("SELECT count(*) FROM runs;"), [1])
        XCTAssertEqual(Set(ints("SELECT count(*) FROM contents;")), [alive.count], "a content no file holds was kept")
        index.close()
        same(open(), want, "opened again")
    }

    /// A file let go and back again (a branch switched away and back) while a merge is on its way: the first question finds
    /// nobody holding its content, the next ones do. All of its identifiers are there afterwards, or it is read again.
    func testAContentBackInTheMiddleOfAMergeKeepsAllOfIt() {
        let index = IDIndex(indexURL: db), last = 299, asked = Held()
        let mine = (0 ..< 3_000).map { "mine-\($0)" }
        for n in 0 ... last { index.record(contentKey: ck(n), chunks: [n == last ? mine : (0 ..< 5).map { "part-\(n)-\($0)" }]) }
        index.settle()
        let back = ck(last)
        index.live = { [weak index] keys in
            if asked.of(["left"]) == [] { asked.set { $0.insert("left") }; return Set(keys).subtracting([back]) }
            if asked.of(["back"]) == [] {
                asked.set { $0.insert("back") }
                index?.record(contentKey: back, chunks: [mine])
                index?.flush()
            }
            return Set(keys)
        }
        index.sweep(now: true)
        index.settle()
        XCTAssertEqual(asked.of(["left", "back"]), ["left", "back"], "nothing was asked in between")
        let lost = mine.filter { index.lookup([$0]).map(\.contentKey) != [back] }
        XCTAssertEqual(lost.count, 0, "of a content whose file is there")
    }

    /// Closed with merges going and opened again at once, over and over: everything recorded is still found.
    func testClosedInTheMiddleOfItsMergesItLosesNothing() {
        slow = 20_000
        var index = open()
        for n in 0 ..< 200 {
            held.set { $0.insert(ck(n)) }
            index.record(contentKey: ck(n), chunks: (0 ..< 4).map { c in (0 ..< 60).map { "part-\(n)-\(c)-\($0)" } })
            index.flush()   // a run each: a merge is due at every eighth
            if n % 9 == 8 { index.close(); index = open() }
        }
        index.settle()
        for n in 0 ..< 200 {
            for c in 0 ..< 4 { XCTAssertEqual(index.lookup(["part-\(n)-\(c)-59"]).map { [$0.contentKey, "\($0.chunk)"] }, [[ck(n), "\(c)"]], "\(n)") }
        }
        let runs = Set(ints("SELECT id FROM runs;")), tables = Set(ints("SELECT CAST(substr(name, 2) AS INTEGER) FROM sqlite_master WHERE type = 'table' AND name GLOB 'r[0-9]*';"))
        XCTAssertEqual(runs, tables)
        index.close()
        index.record(contentKey: ck(1), chunks: [["after-1234"]])   // closed is closed
        XCTAssertTrue(index.lookup(["after-1234"]).isEmpty)
    }

    /// Both words, the first one's chunk, any letter case, and nothing for a near miss.
    /// Contents recorded faster than they are written are written together: `record` waits for no write. It took the
    /// writing connection's lock, so each came to be a run of its own and 100,000 in a row did not finish.
    func testManyRecordsInARowAreWrittenTogether() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("ids-queue-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let ids = IDIndex(indexURL: dir.appendingPathComponent("index.sqlite"))
        let n = 20_000
        let t0 = Date()
        for i in 0 ..< n { ids.record(contentKey: StoreSchema.contentDigestHex("q-\(i)"), chunks: [["inv-\(100_000 + i)"]]) }
        ids.flush()
        XCTAssertLessThan(-t0.timeIntervalSinceNow, 20)   // 0.2 s here; a run apiece was minutes
        for i in [0, 1, n / 2, n - 1] {
            XCTAssertEqual(ids.lookup(["inv-\(100_000 + i)"]).first?.contentKey, StoreSchema.contentDigestHex("q-\(i)"), "\(i)")
        }
        ids.close()
    }

    func testEveryTokenHasToBeThere() {
        let index = open()
        held.set { $0 = [ck(1), ck(2)] }
        index.record(contentKey: ck(1), chunks: [["inv-2041"], ["k7q2lm", "inv-2041"]])
        index.record(contentKey: ck(2), chunks: [["k7q2lm"]])
        XCTAssertEqual(index.lookup(["K7Q2LM", "INV-2041"]).map { [$0.contentKey, "\($0.chunk)"] }, [[ck(1), "1"]])
        XCTAssertEqual(Set(index.lookup(["k7q2lm"]).map(\.contentKey)), [ck(1), ck(2)])
        XCTAssertTrue(index.lookup(["inv-2042"]).isEmpty)
        XCTAssertTrue(index.lookup(["inv-2041", "inv-2042"]).isEmpty)
    }

    /// A note saved five hundred times is one file: its code is found, and the versions before leave no record.
    func testAFileSavedOverAndOverIsFoundAndKeptOnce() {
        let index = open()
        for n in 0 ..< 500 {
            index.record(contentKey: ck(n), chunks: [["ops-0417", "rev-\(10_000 + n)"]])
            held.set { $0 = [ck(n)] }
            index.flush()
        }
        XCTAssertTrue(index.lookup(["ops-0417"]).contains { $0.contentKey == ck(499) })
        index.settle()
        XCTAssertLessThan(ints("SELECT count(*) FROM contents;")[0], 100, "every version was kept")
    }

    /// A long file recorded a window at a time, then read again whole and cut otherwise.
    func testWindowsAddAndARereadCutOtherwiseStartsOver() {
        let index = open()
        held.set { $0 = [ck(1)] }
        index.record(contentKey: ck(1), chunks: [["aa-1001"], ["bb-1002"]])
        index.record(contentKey: ck(1), chunks: [["cc-1003", "aa-1001"]], firstChunk: 2, replace: false)
        XCTAssertEqual(index.lookup(["cc-1003"]).first?.chunk, 2)
        XCTAssertEqual(index.lookup(["aa-1001"]).first?.chunk, 0)
        index.record(contentKey: ck(1), chunks: [["bb-1002"]])
        XCTAssertEqual(index.lookup(["bb-1002"]).first?.chunk, 0)
        XCTAssertTrue(index.lookup(["cc-1003"]).isEmpty, "a chunk of the older cut")
    }

    /// The store cannot say (it is closing): nothing is dropped on that.
    func testNothingIsDroppedWhenTheStoreCannotSay() {
        let index = open()
        held.lock.withLock { held.known = false }
        for n in 0 ..< 40 { index.record(contentKey: ck(n), chunks: [["x-\(1_000 + n)"]]); index.flush() }
        index.sweep(now: true)
        index.settle()
        XCTAssertEqual(index.lookup(["x-1007"]).map(\.contentKey), [ck(7)])
        XCTAssertEqual(ints("SELECT count(*) FROM contents;"), [40])
    }

    /// The FTS5 file of builds before: answers while it is there, is taken over without its dead contents, and goes.
    func testTheOlderFileIsTakenOver() throws {
        var h: OpaquePointer?
        XCTAssertEqual(sqlite3_open(db.path + ".ids", &h), SQLITE_OK)
        func run(_ sql: String) { XCTAssertEqual(sqlite3_exec(h, sql, nil, nil, nil), SQLITE_OK, String(cString: sqlite3_errmsg(h))) }
        run("CREATE TABLE meta(k TEXT PRIMARY KEY, v TEXT NOT NULL); INSERT INTO meta VALUES('recipe','3-cd'),('backfilled','1');")
        run("CREATE TABLE keys(id INTEGER PRIMARY KEY, ck TEXT UNIQUE NOT NULL, chunks TEXT NOT NULL DEFAULT '');")
        run("CREATE VIRTUAL TABLE ids USING fts5(t, content='', contentless_delete=1, tokenize=\"unicode61 tokenchars '-_#'\");")
        run("BEGIN;")
        for n in 1 ... 3_000 {
            run("INSERT INTO keys VALUES(\(n), '\(ck(n))', '0,2');")
            run("INSERT INTO ids(rowid, t) VALUES(\(n << 20), 'doc-\(10_000 + n) seen_\(n % 40)#a');")
            run("INSERT INTO ids(rowid, t) VALUES(\(n << 20 | 2), 'doc-\(10_000 + n) all-0001 late-\(n % 7)00');")
        }
        run("COMMIT;")
        sqlite3_close(h)
        held.set { $0 = Set((1 ... 3_000).filter { $0 % 3 == 0 }.map(ck)) }
        let index = open()
        index.record(contentKey: ck(9_001), chunks: [["doc-10003", "new-7777"]])
        held.set { $0.insert(ck(9_001)) }
        XCTAssertEqual(Set(index.lookup(["doc-10003"]).map(\.contentKey)), [ck(3), ck(9_001)], "both files are asked")
        XCTAssertTrue(index.backfilled)
        index.settle()
        XCTAssertFalse(FileManager.default.fileExists(atPath: db.path + ".ids"), "the older file is still there")
        XCTAssertTrue(index.backfilled, "every text file would be read again")
        XCTAssertEqual(index.recorded([ck(3), ck(4), ck(9_001)]), [ck(3), ck(9_001)])
        XCTAssertEqual(index.lookup(["late-200", "seen_9#a"]).map(\.contentKey).sorted(),
                       (1 ... 3_000).filter { $0 % 3 == 0 && $0 % 7 == 2 && $0 % 40 == 9 }.map(ck).sorted())
        XCTAssertEqual(index.lookup(["doc-10009"]).first?.chunk, 0)
        XCTAssertTrue(index.lookup(["doc-10004"]).isEmpty)
        XCTAssertTrue(index.lookup(["all-0001"]).isEmpty, "in a thousand files: no lookup")
        index.close()
        same(open(), ["new-7777": [ck(9_001): 0]], "opened again")
    }
}
