import CoreText
import PDFKit
import XCTest
@testable import OmniKit

/// The engine findings of the 2026-12-14 review, each as the input that showed it.
final class Review1214Tests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("review1214-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private static let dim = 32
    private func vec(_ seed: Int, dim: Int = Review1214Tests.dim) -> [Float] {
        var s = UInt64(seed &* 2_654_435_761 &+ 91)
        var v = [Float](repeating: 0, count: dim)
        for i in 0 ..< dim { s ^= s << 13; s ^= s >> 7; s ^= s << 17; v[i] = Float(s % 2048) / 1024 - 1 }
        let n = (v.reduce(0) { $0 + $1 * $1 }).squareRoot()
        return v.map { $0 / n }
    }
    private func filter(kinds: [String] = [], since: Double? = nil, until: Double? = nil) -> SearchFilter {
        var f = SearchFilter(); f.kinds = Set(kinds); f.since = since; f.until = until
        return f
    }
    private func chunks(_ p: String, _ range: Range<Int>, modified: Double) -> [IndexedChunk] {
        range.map { IndexedChunk(path: p, modified: modified, size: 4_000, kind: "text", chunkIndex: $0,
                                 snippet: "window \($0)", embedding: vec($0 + 1), chunkKey: "k\($0)") }
    }

    /// A LONG TEXT FILE IS STORED A WINDOW AT A TIME, every window but the last under a date of 0
    /// ("not finished": Indexer.storeStreamedText). The file's facts in memory were its first
    /// row's, so the 0 stayed: every hit of the file said 1970, a search by date never found it,
    /// and the next pass read the whole file again.
    func testAFileStoredAWindowAtATimeHasItsDate() throws {
        let url = dir.appendingPathComponent("index.sqlite")
        let p = "/logs/long.txt", m = 1_800_000_000.0
        do {
            let store = try VectorStore(dbURL: url)
            try store.replaceMany([(p, chunks(p, 0 ..< 2, modified: 0))])
            try store.replaceMany([(p, chunks(p, 2 ..< 4, modified: 0))], keepExisting: true)
            try store.replaceMany([(p, chunks(p, 4 ..< 6, modified: m))], keepExisting: true)
            XCTAssertEqual(store.storedFiles(paths: [p])[p]?.modified, m, "control: the database has the date")
            XCTAssertEqual(store.knownFiles()[p]?.modified, m, "the pass reads this to tell a file is unchanged")
            XCTAssertEqual(store.search(vec(1), topK: 1).first?.modified, m)
            XCTAssertEqual(store.search(vec(1), filter: self.filter(since: m - 10), topK: 3).first?.path, p,
                           "a search by date passed the file over")
            XCTAssertTrue(store.search(vec(1), filter: self.filter(until: m - 10), topK: 3).isEmpty)
            store.close()
        }
        let again = try VectorStore(dbURL: url)
        XCTAssertEqual(again.knownFiles()[p]?.modified, m, "after a relaunch")
        XCTAssertEqual(again.search(vec(1), filter: self.filter(since: m - 10), topK: 3).first?.path, p)
        again.close()
    }

    /// A date range from a served request is a number the caller chose. One past what an Int
    /// holds trapped in the conversion to the resident table's seconds, and the app was gone. The
    /// conversion is the quantized base's (a small index compares the dates themselves).
    func testADateFarOutOfRangeIsAFilterNotATrap() throws {
        let saved = VectorStore.quantBaseOverride
        VectorStore.quantBaseOverride = 3
        defer { VectorStore.quantBaseOverride = saved }
        let store = try VectorStore(dbURL: dir.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        var batch: [(path: String, chunks: [IndexedChunk])] = []
        for f in 0 ..< 20_000 {
            let p = "/b/f\(f).png"
            batch.append((p, [IndexedChunk(path: p, modified: 1_800_000_000, size: 1, kind: "image", chunkIndex: 0, snippet: "", embedding: vec(f, dim: 128))]))
        }
        try store.replaceMany(batch)
        let q = vec(7, dim: 128), p = "/b/f7.png"
        _ = store.search(q, topK: 10, markActive: false)   // the base folds every row there is
        XCTAssertGreaterThan(store.baseRowsResident, 0, "the probe: no quantized base, so the conversion never ran")
        XCTAssertEqual(store.search(q, filter: filter(since: 1_700_000_000), topK: 1, markActive: false).first?.path, p, "control")
        XCTAssertTrue(store.search(q, filter: filter(since: 1e19), topK: 3, markActive: false).isEmpty)
        XCTAssertTrue(store.search(q, filter: filter(since: .infinity), topK: 3, markActive: false).isEmpty)
        XCTAssertEqual(store.search(q, filter: filter(since: -1e19), topK: 1, markActive: false).first?.path, p)
        XCTAssertEqual(store.search(q, filter: filter(until: 1e300), topK: 1, markActive: false).first?.path, p)
        XCTAssertTrue(store.search(q, filter: filter(until: -1e300), topK: 3, markActive: false).isEmpty)
        XCTAssertEqual(store.search(q, filter: filter(kinds: ["image"], since: -1e19, until: 1e19), topK: 1, markActive: false).first?.path, p)
    }

    /// A linked Mac's answer carries each result's date as a number: one no clock holds is spelled
    /// at the nearest moment one does, not trapped on.
    func testAMomentNoClockHoldsIsSpelled() {
        let utc = TimeZone(identifier: "UTC")!
        XCTAssertEqual(ServedClock.stamp(0, zone: utc), "1970-01-01T00:00:00Z", "control")
        for epoch in [1e300, -1e300, Double.infinity, -Double.infinity, Double.nan, 9.3e18] {
            let stamp = ServedClock.stamp(epoch, zone: utc)
            XCTAssertTrue(stamp.hasSuffix("Z") && stamp.count >= 20, "\(epoch): \(stamp)")
            XCTAssertEqual(ServedClock.day(epoch, zone: utc).count >= 10, true, "\(epoch)")
        }
    }

    private func pdf(_ name: String, pages: [String]) -> URL {
        let url = dir.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        for text in pages {
            ctx.beginPDFPage(nil)
            let l = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font]))
            ctx.textPosition = CGPoint(x: 20, y: 700); CTLineDraw(l, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        return url
    }

    /// SEVERAL PAGES IN ONE ANSWER NEVER EXCEED max_chars, the break between them counted. Two
    /// pages whose lengths added up to the cap were both taken, the two-character break put the
    /// text over it, and the answer said "page 2 is cut at 100 of 102 characters": a cut that was
    /// the reader's own, with the sum of two pages given as one page's length.
    func testPagesThatFillTheCapAreNotSaidCut() throws {
        let url = pdf("two.pdf", pages: ["This is page one of the manual with enough words to count as text.",
                                         "This is page two of the manual with enough words to count as text, too.",
                                         "This is page three of the manual with enough words to count as text."])
        func read(_ page: Int, _ cap: Int) throws -> TextSlice.Slice {
            guard case .text(let s) = TextSlice.read(path: url.path, page: page, maxChars: cap) else { throw XCTSkip("not text") }
            return s
        }
        let one = try read(1, 100_000).text.count
        let first = try read(1, 1).cut?.length ?? 0, second = try read(2, 1).cut?.length ?? 0
        XCTAssertGreaterThan(first, 20); XCTAssertGreaterThan(second, 20)
        XCTAssertGreaterThan(one, first + second, "control: with room, the pages come together")
        for cap in [first + second - 1, first + second, first + second + 1] {
            let s = try read(1, cap)
            XCTAssertNil(s.cut, "cap \(cap): no page was cut")
            XCTAssertLessThanOrEqual(s.text.count, cap)
            XCTAssertEqual(s.end, 1, "cap \(cap)"); XCTAssertEqual(s.next, 2)
        }
        let both = try read(1, first + second + 2)
        XCTAssertEqual(both.end, 2); XCTAssertNil(both.cut); XCTAssertEqual(both.text.count, first + second + 2)
    }
    /// EVERY CHARACTER OF A PASSAGE IS IN A WINDOW. The last window ends at the end and starts a
    /// width before it, moved forward to just after a space when one is near: forward past where
    /// the window before it ended, when that one was cut hard, and what lay between was in no
    /// window. The passage a hit shows is its best window, so those words could never be shown.
    /// (Proofs/Omni/Tiles.lean: `current_misses` is this input, `tiles_cover` the proof for the fix.)
    func testEveryCharacterOfAPassageIsInAWindow() {
        func covered(_ text: String, width: Int) -> [Int] {
            let chars = Array(text)
            let tiles = PassageWindow.tiles(chars, width: width)
            return chars.indices.filter { i in !chars[i].isWhitespace && !tiles.contains { $0.contains(i) } }
        }
        let text = String(repeating: "a", count: 20) + "b " + String(repeating: "c", count: 18)
        XCTAssertEqual(PassageWindow.tiles(Array(text), width: 20), [0 ..< 20, 20 ..< 40])
        XCTAssertEqual(covered(text, width: 20), [])
        XCTAssertEqual(covered(String(repeating: "a", count: 15) + "b " + String(repeating: "c", count: 13), width: 15), [])
        // The same over every text of three letters and a space up to nine characters, at each width.
        var missed = 0, texts = 0
        for length in 1 ... 9 {
            for code in 0 ..< (1 << length) {
                let text = String((0 ..< length).map { code >> $0 & 1 == 1 ? " " : "x" })
                texts += 1
                for width in 1 ... 8 where !covered(text, width: width).isEmpty { missed += 1 }
            }
        }
        XCTAssertEqual(missed, 0, "of \(texts) texts")
        // A window is never longer than its width, and the last still starts after a space when it can.
        let prose = Array("one two three four five six seven eight nine ten eleven twelve")
        for width in 5 ... 30 {
            let tiles = PassageWindow.tiles(prose, width: width)
            XCTAssertTrue(tiles.allSatisfy { $0.count <= width && !$0.isEmpty }, "width \(width): \(tiles)")
        }
    }

    /// A PDF THAT IS NOT THE ONE INDEXED OPENS AT NO PAGE OF ITS OWN CHOOSING. The pages a hit can be
    /// on run from the chunk before it to the chunk after, read from what the index holds; the
    /// file replaced by a shorter one (ten pages where the index has pages 48 to 52) made that a
    /// range from 48 down to 10, which is a trap. (Proofs/Omni/PagePick.lean, `stale_locators_trap`.)
    func testAPDFShorterThanTheOneIndexedOpensAtNoPage() throws {
        let file = pdf("report.pdf", pages: (1 ... 10).map { "page \($0) of the short report" })
        let store = try VectorStore(dbURL: dir.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        try store.replace(path: file.path, chunks: [48, 50, 52].enumerated().map { i, page in
            IndexedChunk(path: file.path, modified: 1, size: 4_000, kind: "pdf", chunkIndex: i, snippet: "chunk \(i)",
                         embedding: vec(i + 1), locator: "Page \(page)", chunkKey: "k\(i)")
        })
        let embedder = EnrichmentTests.Fake()
        let query = embedder.embedText("short report", as: .query)
        XCTAssertNil(PDFPagePick.page(path: file.path, chunkIndex: 1, locator: "Page 50", query: query, store: store, embedder: embedder))
        // The first and the last chunk too: one bound comes from the file, the other from the index.
        XCTAssertNil(PDFPagePick.page(path: file.path, chunkIndex: 0, locator: "Page 48", query: query, store: store, embedder: embedder))
        XCTAssertNil(PDFPagePick.page(path: file.path, chunkIndex: 2, locator: "Page 52", query: query, store: store, embedder: embedder))
    }
    /// A FOLDER THAT IS GONE TAKES ITS ROWS WITH IT, whatever the index holds at its own path. A
    /// folder that took the place of a file of its name kept that file's row, and when the folder
    /// went the path was taken for a file that was deleted: its own row went and every row under
    /// it stayed. (Proofs/Omni/Vanished.lean, `stale_file_row_keeps_child`.)
    func testAFolderThatTookAFilesNameTakesItsRowsWithIt() throws {
        var base = dir!
        if let rp = realpath(base.path, nil) { base = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let root = base.appendingPathComponent("r", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let x = root.appendingPathComponent("x.md")
        try "x was a file of notes once".write(to: x, atomically: true, encoding: .utf8)
        try "another file, never touched".write(to: root.appendingPathComponent("keep.md"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: base.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        let settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [root.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: x.path), 0, "the bed did not index")
        // The file gives way to a folder of its name, and the watcher names what is there now.
        try FileManager.default.removeItem(at: x)
        try FileManager.default.createDirectory(at: x, withIntermediateDirectories: true)
        let y = x.appendingPathComponent("y.md")
        try "y, inside the folder that took the name".write(to: y, atomically: true, encoding: .utf8)
        indexer.update(paths: [x.path, y.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: y.path), 0, "the file in the new folder was not indexed")
        XCTAssertEqual(store.chunkCount(path: x.path), 0, "a folder holds the row of the file it took the name of")
        // The folder goes.
        try FileManager.default.removeItem(at: x)
        indexer.update(paths: [x.path, y.path], settings: settings, roots: [root.path])
        XCTAssertEqual(store.chunkCount(path: y.path), 0, "the rows under a folder that is gone stayed")
        XCTAssertFalse(store.hasRowsUnder(x.path))
        XCTAssertGreaterThan(store.chunkCount(path: root.appendingPathComponent("keep.md").path), 0)

        // The same with no event for the folder itself, only for the file in it (events are
        // dropped and merged): the file's row is still at the folder's path when the folder goes.
        let z = root.appendingPathComponent("z.md")
        try "z was a file of notes once".write(to: z, atomically: true, encoding: .utf8)
        indexer.update(paths: [z.path], settings: settings, roots: [root.path])
        try FileManager.default.removeItem(at: z)
        try FileManager.default.createDirectory(at: z, withIntermediateDirectories: true)
        let w = z.appendingPathComponent("w.md")
        try "w, inside the folder that took the name".write(to: w, atomically: true, encoding: .utf8)
        indexer.update(paths: [w.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: z.path), 0, "the probe: the file's row is not at the folder's path")
        XCTAssertGreaterThan(store.chunkCount(path: w.path), 0)
        try FileManager.default.removeItem(at: z)
        indexer.update(paths: [z.path, w.path], settings: settings, roots: [root.path])
        XCTAssertEqual(store.chunkCount(path: z.path), 0)
        XCTAssertEqual(store.chunkCount(path: w.path), 0, "the rows under a folder that is gone stayed")
        // And through the lane that removes gone paths without waiting for a pass.
        try "z again".write(to: z, atomically: true, encoding: .utf8)
        indexer.update(paths: [z.path], settings: settings, roots: [root.path])
        try FileManager.default.removeItem(at: z)
        try FileManager.default.createDirectory(at: z, withIntermediateDirectories: true)
        try "w again".write(to: w, atomically: true, encoding: .utf8)
        indexer.update(paths: [w.path], settings: settings, roots: [root.path])
        try FileManager.default.removeItem(at: z)
        _ = indexer.removeVanished([z.path, w.path], roots: [root.path])
        XCTAssertEqual(store.chunkCount(path: w.path), 0, "removeVanished left the rows under a folder that is gone")
        XCTAssertEqual(store.fileCount(underFolder: root.path), 1)
    }
    /// TWO FOLDERS THAT ARE ONE FOLDER ARE WALKED ONCE. The walk resolves each root and drops the
    /// ones inside another; two that resolve to the same path (a folder and a link to it, both
    /// added) were each kept, and every file was handed to the pass twice.
    /// (Proofs/Omni/RootScope.lean, `walkRoots_repeats`.)
    func testAFolderAndALinkToItAreWalkedOnce() throws {
        var base = dir!
        if let rp = realpath(base.path, nil) { base = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let a = base.appendingPathComponent("A", isDirectory: true), link = base.appendingPathComponent("L")
        try FileManager.default.createDirectory(at: a.appendingPathComponent("sub"), withIntermediateDirectories: true)
        for name in ["one.md", "two.md", "sub/three.md"] { try "text".write(to: a.appendingPathComponent(name), atomically: true, encoding: .utf8) }
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: a)
        func walked(_ roots: [URL]) -> [String] {
            var out: [String] = []
            let lock = NSLock()
            let crawler = FileCrawler(roots: roots, ignore: IndexSettings(enabledKinds: [.text]).ignore, enabledKinds: [.text])
            _ = crawler.walk(shouldContinue: { true }) { f in lock.withLock { out.append(f.path) } }
            return out.sorted()
        }
        let once = walked([a])
        XCTAssertEqual(once.count, 3, "the bed")
        XCTAssertEqual(walked([a, link]), once)
        XCTAssertEqual(walked([link, a]), once)
        XCTAssertEqual(walked([a, a]), once)
    }
    /// A FOLDER DELETE REMOVES THE SAME FILES FROM THE DATABASE AS FROM MEMORY. Memory counts the
    /// file at the folder's own path among them; the last transaction's SQL did not. The slices
    /// before it take that file, so the two differed only when it was stored again in between:
    /// memory then dropped rows SQLite kept, and the file came back at the next launch.
    /// (Proofs/Omni/FolderDelete.lean, `witness`.)
    func testAFolderDeleteTakesTheSameFilesFromTheDatabaseAsFromMemory() throws {
        let url = dir.appendingPathComponent("index.sqlite")
        var store: VectorStore? = try VectorStore(dbURL: url)
        let folder = "/a/b"
        try store!.replaceMany([(path: "/a/b/in.md", chunks: chunks("/a/b/in.md", 0 ..< 2, modified: 5)),
                                (path: "/a/keep.md", chunks: chunks("/a/keep.md", 2 ..< 3, modified: 5))])
        VectorStore.folderDeleteBeforeLastForTest = { [store] in
            // What was a folder is a file now, and a pass stores it while the delete runs.
            try? store!.replaceMany([(path: folder, chunks: self.chunks(folder, 3 ..< 5, modified: 6))])
        }
        XCTAssertTrue(store!.deleteUnderFolder(folder))
        XCTAssertNil(VectorStore.folderDeleteBeforeLastForTest, "the probe: the writer never ran")
        func files(_ s: VectorStore) -> Set<String> { var out = Set<String>(); s.knownFiles().forEach { p, _ in out.insert(p) }; return out }
        let inMemory = files(store!)
        store!.close(); store = nil
        let reopened = try VectorStore(dbURL: url)
        defer { reopened.close() }
        XCTAssertEqual(files(reopened), inMemory, "the database holds files memory had dropped")
        XCTAssertEqual(inMemory, ["/a/keep.md"])
    }
    /// A POSITION IS HANDED OUT ONCE. A slot given back while it was already free was freed a second
    /// time at the commit, after the allocator had handed it out in between: two contents on one
    /// vector, each scoring and returned as the other. Giving back what is free changes nothing.
    /// (Proofs/Omni/SlotAllocator.lean, `released_free_slot_allocated_twice`.)
    func testASlotGivenBackWhileFreeIsHandedOutOnce() {
        var slots = SlotAllocator(available: [5], highWater: 6)
        slots.release(5)
        let first = slots.allocate()
        slots.commit()
        let second = slots.allocate()
        XCTAssertEqual(first, 5)
        XCTAssertNotEqual(second, first, "one position for two contents")
        XCTAssertEqual(second, 6)
        // Given back after it was handed out, it is free again at the commit, once.
        slots.release(5); slots.release(5)
        slots.commit()
        XCTAssertEqual([slots.allocate(), slots.allocate()], [5, 7])
    }
    /// A LINE OF A LARGE TEXT FILE IS THE LINE THE INDEX NAMES. Past 2 MB a file is read by line from
    /// its bytes, and a line ended only at a line feed there, where the index (and the reader of a
    /// smaller file) ends one at every line break there is: a carriage return alone, a form feed,
    /// a line or paragraph separator. A hit at "Line 41,000" of such a file read as another line,
    /// or as past the end.
    func testALineOfALargeFileIsTheLineTheIndexNames() throws {
        let ends = ["\n", "\r\n", "\r", "\u{0C}", "\u{2028}", "\u{2029}", "\u{85}", "\u{0B}", "\n\r"]
        var text = ""
        var k = 0
        while text.utf8.count <= FileExtractor.maxTextBytes + 4_096 {
            text += "row \(k) of the export, with words enough to be a line é" + ends[k % ends.count]
            k += 1
        }
        text += "the last line, with no break after it"
        let url = dir.appendingPathComponent("export.log")
        try Data(text.utf8).write(to: url)
        let lines = text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init)
        func read(_ line: Int) -> TextSlice.Slice? {
            guard case .text(let s) = TextSlice.read(path: url.path, line: line, maxChars: 40) else { return nil }
            return s
        }
        for n in [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11, 500, lines.count / 2, lines.count - 1, lines.count] {
            let s = try XCTUnwrap(read(n), "line \(n) of \(lines.count)")
            XCTAssertEqual(s.start, n)
            XCTAssertEqual(s.text, String(lines[n - 1].prefix(40)), "line \(n)")
            XCTAssertEqual(s.total, lines.count, "line \(n)")
        }
        XCTAssertNil(read(lines.count + 1))
        // Several lines in one answer are the next ones, each once.
        guard case .text(let many) = TextSlice.read(path: url.path, line: 3, maxChars: 400) else { return XCTFail("not text") }
        XCTAssertGreaterThan(many.end, 4)
        // (An answer's text ends at its last line that has words: an empty last line is counted, not shown.)
        var expected = Array(lines[2 ..< many.end])
        while expected.last == "" { expected.removeLast() }
        XCTAssertEqual(many.text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map(String.init), expected)
        XCTAssertEqual(many.next, many.end + 1)
    }
    /// A READ OF SEVERAL PAGES OPENS THE PDF ONCE. Each page was read from a document opened for
    /// it, and what a document works out for one page (its fonts, its shared resources) went with
    /// it: the first 20 pages of a 41-page paper took 148 ms that way and 86 ms from one document
    /// (six real PDFs, 1.2-1.8x). Counted, not timed: a page count is what cannot pass by luck.
    func testAReadOfSeveralPagesOpensThePDFOnce() throws {
        let url = pdf("six.pdf", pages: (1 ... 6).map { "This is page \($0) of the manual with enough words to count as text." })
        let before = TextSlice.HeldPDF.opensForTest
        guard case .text(let all) = TextSlice.read(path: url.path, page: 1, maxChars: 100_000) else { return XCTFail("not text") }
        XCTAssertEqual(all.end, 6, "control: the read took every page")
        XCTAssertEqual(TextSlice.HeldPDF.opensForTest - before, 1, "one document for the six pages")
        // Pages already read are not read again, so nothing is opened for them.
        guard case .text(let again) = TextSlice.read(path: url.path, page: 2, maxChars: 100_000) else { return XCTFail("not text") }
        XCTAssertEqual(again.end, 6)
        XCTAssertEqual(TextSlice.HeldPDF.opensForTest - before, 1)
        XCTAssertTrue(again.text.hasPrefix("This is page 2")); XCTAssertTrue(all.text.contains(again.text))
        // A long read lets its document go every so many pages, and reads the same text.
        let pages = (1 ... 70).map { "Page \($0) of the long manual, with enough words to count as text." }
        let long = pdf("long.pdf", pages: pages)
        let mark = TextSlice.HeldPDF.opensForTest
        guard case .text(let whole) = TextSlice.read(path: long.path, page: 1, maxChars: 100_000) else { return XCTFail("not text") }
        XCTAssertEqual(whole.end, 70)
        XCTAssertEqual(TextSlice.HeldPDF.opensForTest - mark, 3, "70 pages, \(TextSlice.HeldPDF.pagesPerOpen) to a document")
        XCTAssertEqual(whole.text.components(separatedBy: "\n\n").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }, pages)
    }
    /// A FILE THAT CANNOT BE LOOKED AT IS NOT A FILE THAT IS GONE. The watcher's batch asked the
    /// file system about each path and took any failure for "not there": a folder whose
    /// permissions were taken away, or a share that stopped answering, lost the rows of every
    /// path an event named, and they were embedded again when it came back. Only "no such file"
    /// says a file is gone.
    func testAFileThatCannotBeLookedAtKeepsItsRows() throws {
        try XCTSkipIf(getuid() == 0, "root reads everything")
        var base = dir!
        if let rp = realpath(base.path, nil) { base = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let root = base.appendingPathComponent("r", isDirectory: true), shut = root.appendingPathComponent("shut", isDirectory: true)
        try FileManager.default.createDirectory(at: shut, withIntermediateDirectories: true)
        let inside = shut.appendingPathComponent("notes.md"), gone = root.appendingPathComponent("gone.md")
        try "notes kept in a folder that will be shut".write(to: inside, atomically: true, encoding: .utf8)
        try "a file that will really be deleted".write(to: gone, atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: base.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        let settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [root.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: inside.path), 0, "the bed did not index")
        XCTAssertGreaterThan(store.chunkCount(path: gone.path), 0, "the bed did not index")

        XCTAssertEqual(chmod(shut.path, 0), 0)
        defer { chmod(shut.path, 0o755) }
        var st = stat()
        XCTAssertNotEqual(lstat(inside.path, &st), 0, "control: the file cannot be looked at")
        XCTAssertEqual(errno, EACCES)
        try FileManager.default.removeItem(at: gone)
        indexer.update(paths: [inside.path, gone.path], settings: settings, roots: [root.path])
        XCTAssertEqual(store.chunkCount(path: gone.path), 0, "control: a deleted file's rows go")
        XCTAssertGreaterThan(store.chunkCount(path: inside.path), 0, "a file that could not be looked at lost its rows")
        // And the quick removal of what an event says is gone.
        indexer.removeVanished([inside.path], roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: inside.path), 0, "removeVanished took a file it could not look at")
    }

    /// The scan takes eight bytes at a time: every break at every place in texts of every length
    /// about that, beside characters that share a break's first byte, and nothing read past the end.
    func testALineBreakIsFoundWhereverItIs() {
        func breaks(_ s: [UInt8]) -> [[Int]] {
            let b = UnsafeMutableBufferPointer<UInt8>.allocate(capacity: s.count + 1)
            defer { b.deallocate() }
            _ = b.initialize(from: s + [0x0A])   // a break just past the end: a scan that reads there finds it
            let p = UnsafeBufferPointer(start: b.baseAddress, count: s.count)
            var out: [[Int]] = [], i = 0
            while let br = TextSlice.lineBreak(p, from: i) { out.append([br.at, br.after]); i = br.after }
            return out
        }
        let kinds = ["\n", "\u{0B}", "\u{0C}", "\r", "\r\n", "\u{85}", "\u{2028}", "\u{2029}"]
        for filler in ["x", "\u{201D}", "\u{A9}", "\u{6F6E}"] {
            let fill = Array(filler.utf8)
            for before in 0 ... 36 {
                let head = Array(repeating: fill, count: before).flatMap { $0 }
                XCTAssertEqual(breaks(head), [], "\(before) of \(filler)")
                for kind in kinds {
                    let k = Array(kind.utf8)
                    for after in [0, 1, 7, 15, 16, 17, 33] {
                        let tail = Array(repeating: fill, count: after).flatMap { $0 }
                        XCTAssertEqual(breaks(head + k + tail), [[head.count, head.count + k.count]], "\(before) \(filler), \(k), \(after)")
                    }
                }
            }
        }
    }
}
