import SQLite3
import XCTest
@testable import OmniKit

/// Issue #37: a forced rebuild numbered the kinds in the order it met them, wrote those numbers, and
/// the next open that read the rows from SQLite read a picture as text. The wipe is fixed
/// (`testARebuildThatMeetsAPictureFirst`), and an index those builds wrote repairs itself at open
/// (`KindRepair`). The damaged indexes here are written by the store's own writes, with the wipe as
/// 0.26.0 made it (`unseededWipeForTest`) and, for the rows a later launch added by the table, an open
/// as 0.26.0 made it (`kindRepairOffForTest`).
final class KindRepairTests: XCTestCase {
    private var dir: URL!
    private var db: URL { dir.appendingPathComponent("index.sqlite") }
    private var sidecar: URL { dir.appendingPathComponent("index.sqlite.rows") }
    private var made = 0

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("kinds-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        VectorStore.kindCheckDelay = 0.05
    }
    override func tearDown() {
        VectorStore.unseededWipeForTest = false
        VectorStore.kindRepairOffForTest = false
        VectorStore.kindCheckDelay = 20
        try? FileManager.default.removeItem(at: dir)
    }

    // MARK: Writing

    private func vector() -> [Float] {
        made += 1
        var v = [Float](repeating: 0, count: 64)
        for i in v.indices { v[i] = sinf(Float(i + 1) * Float(made) * 0.731) + 0.01 * Float(made % 7) }
        let n = sqrtf(v.reduce(0) { $0 + $1 * $1 })
        return v.map { $0 / n }
    }

    /// One file's chunks, of the kinds given in order. A `key` shared by two files is one content.
    private func chunks(_ path: String, _ kinds: [String], keys: [String?] = []) -> [IndexedChunk] {
        kinds.enumerated().map { i, kind in
            let key = i < keys.count ? keys[i] : nil
            return IndexedChunk(path: path, modified: 1_000, size: 10, kind: kind, chunkIndex: i, snippet: "\(kind) of \(path) #\(i)",
                                embedding: vector(), chunkKey: key ?? String(format: "%032x", made * 7919 + i))
        }
    }
    private func write(_ store: VectorStore, _ path: String, _ kinds: [String], keys: [String?] = []) throws {
        try store.replace(path: path, chunks: chunks(path, kinds, keys: keys))
    }

    private func open() throws -> VectorStore { try VectorStore(dbURL: db) }

    /// An index with one text file in it, wiped as 0.26.0 wiped it: what is written next is numbered as it is met.
    private func rebuiltAsBefore() throws -> VectorStore {
        let store = try open()
        try write(store, "/kr/seed.md", ["text"])
        VectorStore.unseededWipeForTest = true
        XCTAssertTrue(store.wipeChunks())
        store.compact(minFreeRatio: 0)
        return store
    }

    // MARK: Reading what SQLite holds

    private struct Stored: Equatable {
        var file: Int
        var contents: [Int] = [], snippets: [Int] = []
    }

    private func sql<T>(_ body: (OpaquePointer?) -> T) -> T {
        var h: OpaquePointer?
        XCTAssertEqual(sqlite3_open_v2(db.path, &h, SQLITE_OPEN_READWRITE, nil), SQLITE_OK)
        defer { sqlite3_close(h) }
        return body(h)
    }

    /// Every file row with the codes on it, on its contents in order and on their snippet rows.
    private func stored() -> [String: Stored] {
        sql { h in
            var out: [String: Stored] = [:]
            var st: OpaquePointer?
            let q = """
                SELECT d.path || '/' || f.name, f.kind, c.kind, s.kind FROM files f JOIN dirs d ON d.id = f.dir_id
                  LEFT JOIN occurrence o ON o.file_id = f.id LEFT JOIN chunk c ON c.id = o.chunk_id
                  LEFT JOIN chunk_snippet s ON s.chunk_id = c.id ORDER BY f.id, o.ordinal;
                """
            XCTAssertEqual(sqlite3_prepare_v2(h, q, -1, &st, nil), SQLITE_OK)
            while sqlite3_step(st) == SQLITE_ROW {
                let path = String(cString: sqlite3_column_text(st, 0))
                var row = out[path] ?? Stored(file: Int(sqlite3_column_int64(st, 1)))
                if sqlite3_column_type(st, 2) != SQLITE_NULL { row.contents.append(Int(sqlite3_column_int64(st, 2))) }
                if sqlite3_column_type(st, 3) != SQLITE_NULL { row.snippets.append(Int(sqlite3_column_int64(st, 3))) }
                out[path] = row
            }
            sqlite3_finalize(st)
            return out
        }
    }
    private func meta(_ key: String) -> String? {
        sql { h in
            var st: OpaquePointer?
            defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(h, "SELECT value FROM meta WHERE key = '\(key)';", -1, &st, nil) == SQLITE_OK,
                  sqlite3_step(st) == SQLITE_ROW else { return nil }
            return String(cString: sqlite3_column_text(st, 0))
        }
    }
    private func exec(_ statement: String) {
        sql { h in XCTAssertEqual(sqlite3_exec(h, statement, nil, nil, nil), SQLITE_OK, statement) }
    }

    private static let code = Dictionary(uniqueKeysWithValues: StoreSchema.knownKinds.enumerated().map { ($1, $0) })
    private func codes(_ kinds: [String]) -> [Int] { kinds.map { Self.code[$0]! } }

    /// Every file of `truth` is in SQLite with the table's codes: on its row (its first chunk's kind),
    /// on each content and on each snippet row. And the store, opened, says the same.
    private func assertStored(_ truth: [String: [String]], file: StaticString = #filePath, line: UInt = #line) throws {
        let rows = stored()
        XCTAssertEqual(Set(rows.keys), Set(truth.keys), file: file, line: line)
        for (path, kinds) in truth {
            guard let row = rows[path] else { continue }
            XCTAssertEqual(row.file, Self.code[kinds[0]], "file row of \(path)", file: file, line: line)
            XCTAssertEqual(row.contents, codes(kinds), "contents of \(path)", file: file, line: line)
            XCTAssertEqual(row.snippets, codes(kinds), "snippets of \(path)", file: file, line: line)
        }
        let store = try open()
        defer { store.close() }
        let status = store.fileStatus(paths: Array(truth.keys))
        for (path, kinds) in truth { XCTAssertEqual(status[path]?.kind, kinds[0], "\(path) as the store reads it", file: file, line: line) }
        for kind in StoreSchema.knownKinds {
            var filter = SearchFilter()
            filter.kinds = [kind]
            let listed = Set(store.listMatching(filter: filter, topK: 10_000).map(\.path))
            XCTAssertEqual(listed, Set(truth.filter { $0.value.contains(kind) }.keys), "files listed under \(kind)", file: file, line: line)
        }
    }

    /// Until the check that runs after an open has given its answer.
    private func waitForCheck(_ store: VectorStore, not state: String = "names") {
        let until = Date().addingTimeInterval(20)
        while store.kindsCheckedForTest == state, Date() < until { usleep(20_000) }
    }

    // MARK: The fix

    /// The report's steps, on the wipe as it is now: a rebuild whose first file is a picture.
    func testARebuildThatMeetsAPictureFirst() throws {
        for withSidecar in [true, false] {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let store = try open()
            try write(store, "/kr/first.md", ["text"])
            XCTAssertTrue(store.wipeChunks())
            store.compact(minFreeRatio: 0)
            try write(store, "/kr/test.jpg", ["image"])
            try write(store, "/kr/report.md", ["text"])
            XCTAssertEqual(store.fileStatus(paths: ["/kr/test.jpg"])["/kr/test.jpg"]?.kind, "image")
            store.close()
            if !withSidecar { try? FileManager.default.removeItem(at: sidecar) }
            XCTAssertEqual(stored()["/kr/test.jpg"], Stored(file: 1, contents: [1], snippets: [1]))
            let again = try open()
            try write(again, "/kr/later.txt", ["text"])
            again.close()
            try assertStored(["/kr/test.jpg": ["image"], "/kr/report.md": ["text"], "/kr/later.txt": ["text"]])
        }
    }

    /// The control: the wipe as it was writes the picture as 0 and the text as 1, which is what the
    /// table calls text and image. Every repair below starts from rows written this way.
    func testTheWipeAsItWasNumbersKindsAsItMeetsThem() throws {
        VectorStore.kindRepairOffForTest = true
        let store = try rebuiltAsBefore()
        try write(store, "/kr/test.jpg", ["image"])
        try write(store, "/kr/report.md", ["text"])
        XCTAssertEqual(store.fileStatus(paths: ["/kr/test.jpg"])["/kr/test.jpg"]?.kind, "image", "the open store agrees with itself")
        store.close()
        try? FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(stored()["/kr/test.jpg"], Stored(file: 0, contents: [0], snippets: [0]))
        XCTAssertEqual(stored()["/kr/report.md"], Stored(file: 1, contents: [1], snippets: [1]))
        let again = try open()   // as 0.26.0 opened it: no repair
        defer { again.close() }
        XCTAssertEqual(again.fileStatus(paths: ["/kr/test.jpg"])["/kr/test.jpg"]?.kind, "text", "and the next open reads the picture as text")
        XCTAssertEqual(again.fileStatus(paths: ["/kr/report.md"])["/kr/report.md"]?.kind, "image")
    }

    // MARK: The repair

    private let firstRun: [(path: String, kinds: [String])] = [
        ("/kr/a/photo.jpg", ["image", "text"]),            // a screenshot and the text on it
        ("/kr/a/notes.md", ["text", "text", "text"]),
        ("/kr/b/clip.mp4", ["video", "video", "audio"]),   // a film and its soundtrack
        ("/kr/b/paper.pdf", ["text", "scan", "text"]),     // words, and a page drawn as a picture
        ("/kr/b/scanned.pdf", ["scan", "scan"]),
        ("/kr/c/voice.mp3", ["audio"]),
        ("/kr/c/data.json", ["text"]),
    ]

    /// The row sidecar still names the rebuild's numbering and is the rows': every row is rewritten by it.
    func testTheSidecarsNumberingRewritesEveryRow() throws {
        let store = try rebuiltAsBefore()
        for f in firstRun { try write(store, f.path, f.kinds) }
        store.stampRowSidecarForTest()
        store.close()
        let header = try XCTUnwrap(RowFile.header(sidecar))
        XCTAssertFalse(KindRepair.agrees(header.kinds), "the sidecar names the order the kinds were met in: \(header.kinds)")
        XCTAssertEqual(stored()["/kr/a/photo.jpg"]?.file, 0)
        VectorStore.unseededWipeForTest = false

        let repaired = try open()
        XCTAssertFalse(repaired.adoptedRowSidecar, "a sidecar of the old numbering is not what the rows are any more")
        XCTAssertEqual(repaired.kindsCheckedForTest, "1")
        repaired.close()
        try assertStored(Dictionary(uniqueKeysWithValues: firstRun.map { ($0.path, $0.kinds) }))
        let third = try open()
        XCTAssertTrue(third.adoptedRowSidecar, "and the sidecar stamped after it is adopted as any other")
        third.close()
    }

    /// No sidecar (a crash, a kill): the names prove the numbering, and the first open repairs.
    func testAFirstRunAloneIsReadByItsNames() throws {
        let store = try rebuiltAsBefore()
        for f in firstRun { try write(store, f.path, f.kinds) }
        store.close()
        try FileManager.default.removeItem(at: sidecar)
        VectorStore.unseededWipeForTest = false
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        let before = meta("mutation_gen")
        let repaired = try open()
        XCTAssertEqual(repaired.kindsCheckedForTest, "1")
        repaired.close()
        XCTAssertNotEqual(meta("mutation_gen"), before, "a new generation, so no sidecar of the old rows is adopted")
        try assertStored(Dictionary(uniqueKeysWithValues: firstRun.map { ($0.path, $0.kinds) }))
    }

    /// Rows numbered as met, and beside them the rows a later launch wrote by the table: a file written
    /// again, a file removed, new files of every kind, and a new file that shares a content with an old one.
    func testTwoRunsSideBySide() throws {
        let store = try rebuiltAsBefore()
        for f in firstRun { try write(store, f.path, f.kinds, keys: f.path.hasSuffix("photo.jpg") ? ["00000000000000000000000000abc001"] : []) }
        store.close()
        try FileManager.default.removeItem(at: sidecar)
        VectorStore.unseededWipeForTest = false
        VectorStore.kindRepairOffForTest = true
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")

        let later = try open()   // as 0.26.0 opened it: the rows from SQLite, by the table
        var truth = Dictionary(uniqueKeysWithValues: firstRun.map { ($0.path, $0.kinds) })
        let secondRun: [(String, [String])] = [
            ("/kr/d/new.md", ["text", "text"]),
            ("/kr/d/copy.jpg", ["image"]),                  // the same picture as photo.jpg: one content
            ("/kr/d/film.mov", ["video", "audio"]),
            ("/kr/d/slides.pdf", ["scan", "text"]),
            ("/kr/c/voice.mp3", ["audio"]),                 // written again
            ("/kr/d/song.wav", ["audio", "audio"]),
        ]
        for (path, kinds) in secondRun {
            try write(later, path, kinds, keys: path.hasSuffix("copy.jpg") ? ["00000000000000000000000000abc001"] : [])
            truth[path] = kinds
        }
        later.deletePath("/kr/c/data.json")
        truth["/kr/c/data.json"] = nil
        later.close()
        try? FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(stored()["/kr/d/copy.jpg"], Stored(file: 1, contents: [0], snippets: [0]),
                       "a file row by the table over a content of the first run: nothing on the file row shows it")

        VectorStore.kindRepairOffForTest = false
        let repaired = try open()
        XCTAssertEqual(repaired.kindsCheckedForTest, "1")
        repaired.close()
        try assertStored(truth)
        // And once more: nothing left to find.
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        let gen = meta("mutation_gen")
        let again = try open()
        waitForCheck(again)
        XCTAssertEqual(again.kindsCheckedForTest, "1")
        again.close()
        XCTAssertEqual(meta("mutation_gen"), gen, "a second look writes nothing")
        try assertStored(truth)
    }

    /// Two numbers that no name tells apart are not guessed either. A PDF's pages are words or pictures
    /// under one number as under the other, and here nothing else carries them: no text file, and no
    /// text read off a picture. Every file holding a page of either is read again; the picture, whose
    /// number its own name proves, is rewritten.
    func testTwoNumbersNoNameTellsApartAreNotGuessed() throws {
        let store = try rebuiltAsBefore()
        try write(store, "/kr/photo.png", ["image"])             // 0, the table's text
        try write(store, "/kr/paper.pdf", ["text", "scan"])      // 1 and 2
        try write(store, "/kr/scanned.pdf", ["scan", "scan"])
        store.close()
        try FileManager.default.removeItem(at: sidecar)
        VectorStore.unseededWipeForTest = false
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        XCTAssertEqual(KindRepair.detect(dbURL: db), true)

        let repaired = try open()
        XCTAssertEqual(repaired.kindsCheckedForTest, "1")
        repaired.close()
        try assertStored(["/kr/photo.png": ["image"]])
    }

    /// A content that can still be read two ways is not guessed: its file leaves the index, and comes
    /// back by being read. Here a film's soundtrack is the last thing the first run wrote: no name
    /// speaks of it, and its number is the table's for a film.
    func testAContentThatStaysOpenSendsItsFileToBeReadAgain() throws {
        let store = try rebuiltAsBefore()
        try write(store, "/kr/notes.md", ["text"])          // 0, as in the table
        try write(store, "/kr/photo.jpg", ["image"])        // 1, as in the table
        try write(store, "/kr/clip.mp4", ["video", "audio"])   // 2 and 3: the table's scan and video
        store.close()
        try FileManager.default.removeItem(at: sidecar)
        VectorStore.unseededWipeForTest = false
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        XCTAssertEqual(stored()["/kr/clip.mp4"], Stored(file: 2, contents: [2, 3], snippets: [2, 3]))

        let repaired = try open()
        XCTAssertEqual(repaired.kindsCheckedForTest, "1")
        XCTAssertNil(repaired.fileStatus(paths: ["/kr/clip.mp4"])["/kr/clip.mp4"], "not in the index: the next pass reads it")
        try write(repaired, "/kr/clip.mp4", ["video", "audio"])   // which is this
        repaired.close()
        try assertStored(["/kr/notes.md": ["text"], "/kr/photo.jpg": ["image"], "/kr/clip.mp4": ["video", "audio"]])
        XCTAssertEqual(sql { h -> Int64 in
            var st: OpaquePointer?
            defer { sqlite3_finalize(st) }
            sqlite3_prepare_v2(h, "SELECT count(*) FROM chunk WHERE id NOT IN (SELECT chunk_id FROM occurrence);", -1, &st, nil)
            sqlite3_step(st)
            return sqlite3_column_int64(st, 0)
        }, 0, "no content left that nothing points at")
    }

    /// Every file row in order and one content of the first run kept by a later file: the open's look
    /// at the file rows finds nothing, the whole question asked afterwards does, and the next open repairs.
    func testDamageInContentsAloneIsFoundAfterTheOpenAndRepairedByTheNext() throws {
        let store = try rebuiltAsBefore()
        try write(store, "/kr/old.jpg", ["image"], keys: ["00000000000000000000000000abc002"])
        try write(store, "/kr/old.md", ["text"])
        store.close()
        try FileManager.default.removeItem(at: sidecar)
        VectorStore.unseededWipeForTest = false
        VectorStore.kindRepairOffForTest = true
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        let later = try open()
        try write(later, "/kr/same.jpg", ["image"], keys: ["00000000000000000000000000abc002"])
        later.deletePath("/kr/old.jpg")
        later.deletePath("/kr/old.md")
        try write(later, "/kr/new.md", ["text"])
        later.close()
        try? FileManager.default.removeItem(at: sidecar)
        XCTAssertEqual(stored()["/kr/same.jpg"], Stored(file: 1, contents: [0], snippets: [0]))

        VectorStore.kindRepairOffForTest = false
        let first = try open()
        XCTAssertNotEqual(first.kindsCheckedForTest, "1", "the file rows alone say nothing")
        waitForCheck(first)
        XCTAssertEqual(first.kindsCheckedForTest, "damaged")
        first.close()
        let second = try open()
        XCTAssertEqual(second.kindsCheckedForTest, "1")
        second.close()
        try assertStored(["/kr/same.jpg": ["image"], "/kr/new.md": ["text"]])
    }

    /// An index the table wrote: nothing is rewritten, not its generation either, and it is asked once.
    func testAnIndexInOrderIsLeftAsItIs() throws {
        let store = try open()
        XCTAssertEqual(store.kindsCheckedForTest, "1", "a new index has nothing to ask")
        for f in firstRun { try write(store, f.path, f.kinds) }
        store.close()
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")   // as an index an older build made
        let rows = stored(), gen = meta("mutation_gen")
        let again = try open()
        XCTAssertTrue(again.adoptedRowSidecar)
        waitForCheck(again)
        XCTAssertEqual(again.kindsCheckedForTest, "1")
        again.close()
        XCTAssertEqual(stored(), rows)
        XCTAssertEqual(meta("mutation_gen"), gen)
        try assertStored(Dictionary(uniqueKeysWithValues: firstRun.map { ($0.path, $0.kinds) }))
    }

    /// Rows a name refuses that no numbering explains (a picture's name on a row written as text, after
    /// text files written as text): not this damage, and nothing is touched.
    func testRowsNoNumberingExplainsAreLeftAlone() throws {
        let store = try open()
        try write(store, "/kr/a.md", ["text"])
        try write(store, "/kr/b.txt", ["text", "text"])
        try write(store, "/kr/odd.jpg", ["text"])
        store.close()
        exec("DELETE FROM meta WHERE key = 'kinds_checked';")
        let rows = stored(), gen = meta("mutation_gen")
        let again = try open()
        XCTAssertEqual(again.kindsCheckedForTest, "unexplained")
        again.close()
        XCTAssertEqual(stored(), rows)
        XCTAssertEqual(meta("mutation_gen"), gen)
    }

    // MARK: The numbering, as a question of its own

    func testReadings() {
        let text = KindRepair.bit(0), image = KindRepair.bit(1), scan = KindRepair.bit(2), video = KindRepair.bit(3), audio = KindRepair.bit(4)
        // A picture first, then text: each number proved by a name.
        XCTAssertEqual(KindRepair.readings([image, text, nil, nil, nil, nil]), [image, text, 0, 0, 0, 0])
        // What no name speaks of is what is left: a soundtrack's number, once the others are taken.
        XCTAssertEqual(KindRepair.readings([image, text, video, KindRepair.any, text | scan, nil]), [image, text, video, audio, scan, 0])
        // Two numbers and two kinds left for them: neither is proved.
        XCTAssertEqual(KindRepair.readings([text, image, video, KindRepair.any, KindRepair.any, nil]), [text, image, video, scan | audio, scan | audio, 0])
        // One number that two names read differently: no numbering at all.
        XCTAssertNil(KindRepair.readings([0, nil, nil, nil, nil, nil]))
        XCTAssertNil(KindRepair.readings([text, text, nil, nil, nil, nil]), "two numbers cannot both have been text")
        // The sixth number, the one a hole's empty name pushed a kind to.
        XCTAssertEqual(KindRepair.readings([text, image, nil, video, audio, text | scan]), [text, image, 0, video, audio, scan])
        XCTAssertTrue(KindRepair.agrees(["text", "image", "scan", "video", "audio", ""]))
        XCTAssertTrue(KindRepair.agrees(["text", "image"]))
        XCTAssertFalse(KindRepair.agrees(["image", "text"]))
        XCTAssertFalse(KindRepair.agrees(["text", "image", "", "video"]), "the empty name in a kind's place")
        XCTAssertFalse(KindRepair.agrees(["text", "image", "video"]))
    }

    func testWhatANameProves() {
        XCTAssertEqual(KindRepair.evidence(forExtension: "JPG").first, KindRepair.bit(1))
        XCTAssertEqual(KindRepair.evidence(forExtension: "jpg").rest, KindRepair.bit(0), "the text on a screenshot follows the picture")
        XCTAssertEqual(KindRepair.evidence(forExtension: "md").first, KindRepair.bit(0))
        XCTAssertEqual(KindRepair.evidence(forExtension: "md").rest, KindRepair.any, "not claimed: see evidence(forExtension:)")
        XCTAssertEqual(KindRepair.evidence(forExtension: "mov").first, KindRepair.bit(3))
        XCTAssertEqual(KindRepair.evidence(forExtension: "mov").rest, KindRepair.bit(3) | KindRepair.bit(4), "more of the film, and its soundtrack")
        XCTAssertEqual(KindRepair.evidence(forExtension: "flac").first, KindRepair.bit(4))
        XCTAssertEqual(KindRepair.evidence(forExtension: "flac").rest, KindRepair.bit(4))
        for ext in ["pdf", "pptx", "docx", "numbers"] {
            XCTAssertEqual(KindRepair.evidence(forExtension: ext).first, KindRepair.bit(0) | KindRepair.bit(2), ext)
            XCTAssertEqual(KindRepair.evidence(forExtension: ext).rest, KindRepair.bit(0) | KindRepair.bit(2), ext)
        }
        XCTAssertEqual(KindRepair.evidence(forExtension: "xyz").first, KindRepair.any)
    }

    // MARK: Against what was really written

    private struct Random: RandomNumberGenerator {
        var state: UInt64
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            var x = state
            x ^= x >> 33; x = x &* 0xff51afd7ed558ccd; x ^= x >> 33
            return x
        }
    }

    /// Histories at random: a rebuild that meets the kinds in any order, files of every shape, then a
    /// second run by the table that adds, rewrites, removes and shares. The test knows what every
    /// chunk really is. After the repair, every file still in the index carries the true kind on its
    /// row, its contents and its snippets; a file that is gone is one the next pass reads.
    func testRandomHistoriesAgainstTheTruth() throws {
        // KIND_ROUNDS and KIND_SEED: more histories, or other ones (3,000 rounds of each of four seeds pass).
        let env = ProcessInfo.processInfo.environment
        let rounds = env["KIND_ROUNDS"].flatMap(Int.init) ?? 60
        var rng = Random(state: env["KIND_SEED"].flatMap(UInt64.init) ?? 0x37)
        let shapes: [(ext: String, make: (inout Random) -> [String])] = [
            ("md", { r in Array(repeating: "text", count: Int.random(in: 1 ... 4, using: &r)) }),
            ("json", { _ in ["text"] }),
            ("jpg", { r in ["image"] + Array(repeating: "text", count: Int.random(in: 0 ... 2, using: &r)) }),
            ("png", { _ in ["image"] }),
            ("mp4", { r in Array(repeating: "video", count: Int.random(in: 1 ... 3, using: &r)) + Array(repeating: "audio", count: Int.random(in: 0 ... 2, using: &r)) }),
            ("mp3", { r in Array(repeating: "audio", count: Int.random(in: 1 ... 2, using: &r)) }),
            ("pdf", { r in (0 ..< Int.random(in: 1 ... 4, using: &r)).map { _ in Bool.random(using: &r) ? "text" : "scan" } }),
            ("pptx", { r in (0 ..< Int.random(in: 1 ... 3, using: &r)).map { _ in Bool.random(using: &r) ? "text" : "scan" } }),
        ]
        var repaired = 0, reread = 0, inOrder = 0, unseen = 0
        for round in 0 ..< rounds {
            try? FileManager.default.removeItem(at: dir)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            VectorStore.kindRepairOffForTest = true
            var truth: [String: [String]] = [:]
            var keysOf: [String: [String]] = [:]
            var n = 0
            func file(_ store: VectorStore, share: Bool, _ r: inout Random) throws {
                let shape = shapes.randomElement(using: &r)!
                n += 1
                let path = "/kr/r\(round)/f\(n).\(shape.ext)"
                var kinds = shape.make(&r)
                var keys: [String?] = Array(repeating: nil, count: kinds.count)
                // A content shared with a file already there: the same key, so the same kind at that place.
                if share, let other = truth.keys.sorted().randomElement(using: &r), let theirs = keysOf[other],
                   (other as NSString).pathExtension == shape.ext {
                    kinds = truth[other]!
                    keys = theirs.map { Optional($0) }
                }
                let made = chunks(path, kinds, keys: keys)
                try store.replace(path: path, chunks: made)
                truth[path] = kinds
                keysOf[path] = made.map(\.chunkKey)
            }
            // The first run: the wipe as it was, then files in any order.
            var store = try rebuiltAsBefore()
            for _ in 0 ..< Int.random(in: 1 ... 12, using: &rng) { try file(store, share: Int.random(in: 0 ..< 5, using: &rng) == 0, &rng) }
            store.close()
            VectorStore.unseededWipeForTest = false
            // One time in three the sidecar survives to the repairing open; otherwise a second run by the table.
            let sidecarKept = Int.random(in: 0 ..< 3, using: &rng) == 0
            if !sidecarKept {
                try? FileManager.default.removeItem(at: sidecar)
                if Bool.random(using: &rng) {
                    store = try open()
                    for _ in 0 ..< Int.random(in: 0 ... 10, using: &rng) {
                        switch Int.random(in: 0 ..< 6, using: &rng) {
                        case 0:
                            if let gone = truth.keys.sorted().randomElement(using: &rng) { store.deletePath(gone); truth[gone] = nil; keysOf[gone] = nil }
                        case 1:
                            if let again = truth.keys.sorted().randomElement(using: &rng) {
                                let made = chunks(again, truth[again]!)
                                try store.replace(path: again, chunks: made)
                                keysOf[again] = made.map(\.chunkKey)
                            }
                        default: try file(store, share: Int.random(in: 0 ..< 3, using: &rng) == 0, &rng)
                        }
                    }
                    store.close()
                    try? FileManager.default.removeItem(at: sidecar)
                }
            }
            exec("DELETE FROM meta WHERE key = 'kinds_checked';")
            let before = stored()
            let wrongBefore = before.filter { path, row in
                guard let kinds = truth[path] else { return true }
                return row != Stored(file: Self.code[kinds[0]]!, contents: codes(kinds), snippets: codes(kinds))
            }.count
            let seen = KindRepair.detect(dbURL: db) == true

            VectorStore.kindRepairOffForTest = false
            store = try open()
            waitForCheck(store)
            if store.kindsCheckedForTest == "damaged" { store.close(); store = try open() }
            let ended = store.kindsCheckedForTest
            store.close()
            let after = stored()
            if sidecarKept || seen {
                // Damage a header or a name shows: whatever is still in the index is right, all of it.
                XCTAssertEqual(ended, "1", "round \(round)")
                for (path, row) in after {
                    let kinds = try XCTUnwrap(truth[path], "round \(round): \(path) is in the index and was removed")
                    XCTAssertEqual(row, Stored(file: Self.code[kinds[0]]!, contents: codes(kinds), snippets: codes(kinds)), "round \(round): \(path)")
                }
                repaired += wrongBefore > 0 ? 1 : 0
                reread += truth.count - after.count
            } else {
                // No name refuses a row: nothing is written. Either nothing was wrong, or what was
                // wrong sits where no name speaks (a soundtrack, the text on a picture) and stays.
                XCTAssertEqual(ended, "1", "round \(round)")
                XCTAssertEqual(after, before, "round \(round)")
                if wrongBefore == 0 { inOrder += 1 } else { unseen += 1 }
            }
        }
        print("KindRepairTests random: \(repaired) repaired, \(reread) files to read again in all, \(inOrder) in order, \(unseen) with damage no name shows")
        XCTAssertGreaterThan(repaired, rounds / 3, "the histories must reach the repair, or this proves nothing")
    }
}
