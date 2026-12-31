import CoreText
import XCTest
@testable import OmniKit

/// A scanned PDF's text, read by Vision like a screenshot's: added beside the page pictures with
/// each page as its locator, its identifiers in the lookup - at index time for a short scan and for
/// one long enough to stream in turns, and by the enrichment for a scan indexed before this.
final class ScanTextTests: XCTestCase {
    private var root: URL!
    private var db: URL!

    override func setUpWithError() throws {
        var r = FileManager.default.temporaryDirectory.appendingPathComponent("scan-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        if let rp = realpath(r.path, nil) { r = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        root = r
        db = r.deletingLastPathComponent().appendingPathComponent("scan-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
    }
    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: db)
    }

    /// A PDF whose pages are PICTURES of text: no text layer, so the extractor calls it a scan.
    private func scan(_ pages: [[String]], name: String) -> URL {
        let url = root.appendingPathComponent(name)
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let pdf = CGContext(url as CFURL, mediaBox: &box, nil)!
        for lines in pages {
            let ctx = CGContext(data: nil, width: 1224, height: 1584, bitsPerComponent: 8, bytesPerRow: 0,
                                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
            ctx.setFillColor(.white); ctx.fill(CGRect(x: 0, y: 0, width: 1224, height: 1584))
            let attr = NSAttributedString(string: lines.joined(separator: "\n"), attributes: [.font: NSFont.systemFont(ofSize: 40)])
            let frame = CTFramesetterCreateFrame(CTFramesetterCreateWithAttributedString(attr), CFRange(location: 0, length: 0),
                                                 CGPath(rect: CGRect(x: 100, y: 100, width: 1024, height: 1384), transform: nil), nil)
            CTFrameDraw(frame, ctx)
            pdf.beginPDFPage(nil)
            pdf.draw(ctx.makeImage()!, in: box)
            pdf.endPDFPage()
        }
        pdf.closePDF()
        return url
    }

    private func pass(_ indexer: Indexer, _ settings: IndexSettings) {
        let done = expectation(description: "pass")
        indexer.index(roots: [root], settings: settings) { p in if p.done { done.fulfill() } }
        wait(for: [done], timeout: 300)
    }

    func testAScansTextIsIndexedWithItsPages() throws {
        let file = scan([["Quarterly statement", "Northwind Design Studio"],
                         ["INVOICE INV-7731", "Total due 412.50 EUR", "Payment by bank transfer"]], name: "scan-001.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        pass(Indexer(store: store, embedder: embedder), IndexSettings())
        let chunks = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertEqual(chunks.filter { $0.kind == "scan" }.count, 2, "the page pictures are kept")
        let text = chunks.filter { $0.kind == "text" }
        XCTAssertFalse(text.isEmpty, "no text read from the scan")
        XCTAssertTrue(text.allSatisfy { $0.locator.hasPrefix("Page ") })
        let invoice = try XCTUnwrap(text.first { $0.snippet.contains("INV-7731") }, text.map(\.snippet).description)
        XCTAssertEqual(invoice.locator, "Page 2", "the code is on the second page")
        let found = store.search(embedder.embedText("INV-7731", as: .query), topK: 5, textQuery: "INV-7731")
        XCTAssertEqual(found.first?.path, file.path, "the invoice number on the scan was not found")
    }

    /// Past 40 pages a scan is indexed in TURNS of pages (Indexer.mediaTurn), outside the path that
    /// hands other files to the lane: its text is queued when its last turn is stored. Added after
    /// the enrichment has finished, so nothing else could have read it.
    func testAScanIndexedInTurnsGetsItsTextWhenTheLastTurnLands() throws {
        _ = scan([["First file", "Nothing to see"]], name: "first.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        let indexer = Indexer(store: store, embedder: embedder)
        pass(indexer, IndexSettings())
        XCTAssertTrue(store.enrichLedger.backfilled)
        let pages = (1 ... 45).map { ["Ship log page \($0)", $0 == 43 ? "Spare part ALT-4471 ordered" : "Calm seas, steady wind"] }
        XCTAssertGreaterThan(pages.count, Indexer.scanPagesPerTurn, "must be long enough to take turns")
        let file = scan(pages, name: "log.pdf")
        pass(indexer, IndexSettings())
        let chunks = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertEqual(chunks.filter { $0.kind == "scan" }.count, 45)
        XCTAssertEqual(chunks.filter { $0.kind == "text" && $0.snippet.contains("ALT-4471") }.map(\.locator), ["Page 43"])
    }

    /// A RE-TAG of a scan (forceFreshEmbed + hqMediaTags) keeps its page text - short, and long
    /// enough to take turns - without reading or embedding it again (Indexer.retagStoredExtras).
    func testARetagKeepsAScansText() throws {
        let short = scan([["Quarterly statement"], ["INVOICE INV-7731", "Total due 412.50 EUR"]], name: "short.pdf")
        let pages = (1 ... 45).map { ["Ship log page \($0)", $0 == 43 ? "Spare part ALT-4471 ordered" : "Calm seas, steady wind"] }
        let long = scan(pages, name: "log.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        let indexer = Indexer(store: store, embedder: embedder)
        pass(indexer, IndexSettings())
        func text(_ f: URL) throws -> [String] {
            try XCTUnwrap(store.storedChunks(path: f.path)).filter { $0.kind == "text" }.sorted { $0.chunkIndex < $1.chunkIndex }.map(\.snippet)
        }
        let shortBefore = try text(short), longBefore = try text(long)
        XCTAssertTrue(shortBefore.joined().contains("INV-7731") && longBefore.joined().contains("ALT-4471"),
                      "no page text indexed; the test proves nothing")
        var retag = IndexSettings()
        retag.forceFreshEmbed = true
        retag.hqMediaTags = true
        indexer.resetCancelled()
        indexer.update(paths: [short.path, long.path], settings: retag, force: true, roots: [root.path])
        XCTAssertEqual(try text(short), shortBefore, "the re-tag lost or changed the short scan's text")
        XCTAssertEqual(try text(long), longBefore, "the re-tag lost or changed the long scan's text")
        XCTAssertEqual(try XCTUnwrap(store.storedChunks(path: long.path)).filter { $0.kind == "scan" }.count, 45)
    }

    /// A long scan arriving AFTER the enrichment has finished: no end-of-pass enrichment runs for
    /// it, so its text comes from the lane, queued when its last turn of pages is stored.
    func testALongScanAddedLaterGetsItsTextWithoutTheEnrichment() throws {
        _ = scan([["First file", "Nothing to see"]], name: "first.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        let indexer = Indexer(store: store, embedder: embedder)
        pass(indexer, IndexSettings())
        XCTAssertTrue(store.enrichLedger.backfilled, "the enrichment must be finished for this to test the lane")
        let pages = (1 ... 12).map { ["Survey page \($0)", $0 == 7 ? "Parcel number PAR-9902" : "Open field, no buildings"] }
        let file = scan(pages, name: "survey.pdf")
        pass(indexer, IndexSettings())
        let chunks = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertEqual(chunks.filter { $0.kind == "scan" }.count, 12)
        XCTAssertEqual(chunks.filter { $0.kind == "text" && $0.snippet.contains("PAR-9902") }.map(\.locator), ["Page 7"])
    }

    /// A scan indexed before this has its pictures and no text: the enrichment adds the text once,
    /// keeping the pictures as they were.
    func testTheEnrichmentAddsTextToAnOlderScan() throws {
        let file = scan([["Lease addendum", "Deposit reference DEP-5520"]], name: "addendum.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        var old = IndexSettings(); old.screenText = false
        pass(Indexer(store: store, embedder: embedder), old)
        let before = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertEqual(before.map(\.kind), ["scan"], "the old layout had text (control)")
        pass(Indexer(store: store, embedder: embedder), IndexSettings())
        let after = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertEqual(after.filter { $0.kind == "scan" }.first?.embedding, before.first?.embedding, "the page was embedded again")
        XCTAssertTrue(after.contains { $0.kind == "text" && $0.snippet.contains("DEP-5520") })
    }

    /// A WIPE STARTS THE LEDGER OVER. The forced rebuild wipes the index and reads every file again, and
    /// the ledger went on saying what it said of the rows that were gone: "done", and "backfilled". A
    /// file the rebuild then stored without its text (a byte-identical copy takes its twin's rows as
    /// they are, and the lane's text may not have landed on the twin yet) was never looked at again.
    /// Seen in the kinds probe (issue #37): of two copies of one scan, one without its page text after
    /// a rebuild, and for good.
    func testAWipeStartsTheLedgerOverSoTheEnrichmentLooksAgain() throws {
        let file = scan([["Lease addendum", "Deposit reference DEP-5520"]], name: "addendum.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let embedder = EnrichmentTests.Fake()
        let indexer = Indexer(store: store, embedder: embedder)
        pass(indexer, IndexSettings())
        let before = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertTrue(before.contains { $0.kind == "text" }, "the scan's text was not indexed (control)")
        XCTAssertTrue(store.enrichLedger.backfilled, "the enrichment must be finished for this to test the wipe")
        store.enrichLedger.record(["a|/x"])
        let content = try XCTUnwrap(store.contentKeys(paths: [file.path])[file.path])
        let size = try XCTUnwrap(FileManager.default.attributesOfItem(atPath: file.path)[.size] as? Int)

        XCTAssertTrue(store.wipeChunks())
        XCTAssertTrue(store.enrichLedger.done(["a|/x"]).isEmpty, "the ledger still counts a file of the wiped index done")
        XCTAssertFalse(store.enrichLedger.backfilled, "the ledger still calls the wiped index backfilled")
        // The rebuild stores the file as a copy of a twin whose text has not landed: its pictures
        // alone, with a content key (the enrichment asks that a file has one, not which). Unchanged
        // since, so only the enrichment can add the text.
        try store.replace(path: file.path, chunks: before.filter { $0.kind == "scan" })
        store.recordContentKeys([(path: file.path, key: content.key, modified: content.modified, size: size)])
        pass(indexer, IndexSettings())
        let after = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertTrue(after.contains { $0.kind == "text" && $0.snippet.contains("DEP-5520") }, "the scan stayed without its text")
    }

    /// A COPY TAKEN BEFORE ITS ORIGINAL'S TEXT IS IN. The original's key lands with its pictures, its
    /// text is added from the lane later; a copy decoded in between takes the pictures alone, and on
    /// an index whose enrichment had finished nothing looked at it again. The state in between is
    /// made by hand here: the original with its pictures alone, not in the ledger, the ledger finished.
    func testACopyTakenBeforeTheTextIsInLeavesTheEnrichmentOwed() throws {
        let file = scan([["Lease addendum", "Deposit reference DEP-5520"]], name: "addendum.pdf")
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        pass(indexer, IndexSettings())
        let before = try XCTUnwrap(store.storedChunks(path: file.path))
        XCTAssertTrue(before.contains { $0.kind == "text" }, "the scan's text was not indexed (control)")
        try store.replace(path: file.path, chunks: before.filter { $0.kind == "scan" })
        XCTAssertNotNil(store.contentKeys(paths: [file.path])[file.path], "the original lost its content key (control)")
        store.enrichLedger.startOver()
        store.enrichLedger.prepare(IndexSettings())
        store.enrichLedger.backfilled = true

        let copy = file.deletingLastPathComponent().appendingPathComponent("addendum copy.pdf")
        try FileManager.default.copyItem(at: file, to: copy)
        pass(indexer, IndexSettings())
        for path in [copy.path, file.path] {
            let rows = try XCTUnwrap(store.storedChunks(path: path))
            XCTAssertTrue(rows.contains { $0.kind == "scan" }, "\(path): no page picture")
            XCTAssertTrue(rows.contains { $0.kind == "text" && $0.snippet.contains("DEP-5520") }, "\(path) stayed without its text")
        }
        XCTAssertTrue(store.enrichLedger.backfilled, "the enrichment did not finish")
    }

    // MARK: The lane across a cancel, a long queue, and a read that does not come back

    /// Scans indexed, their text taken out again (the pictures stored, the lane still owing), and a
    /// job for each: the state a run is in when its pictures are in and the lane has work.
    private func owed(_ names: [String], store: VectorStore, indexer: Indexer) throws -> [Indexer.ScreenTextLane.Job] {
        let files = names.map { scan([["Lease addendum \($0)", "Deposit reference DEP-5520"]], name: $0) }
        pass(indexer, IndexSettings())
        return try files.map { file in
            let rows = try XCTUnwrap(store.storedChunks(path: file.path))
            XCTAssertTrue(rows.contains { $0.kind == "text" }, "the scan's text was not indexed (control)")
            try store.replace(path: file.path, chunks: rows.filter { $0.kind == "scan" })
            let f = try XCTUnwrap(store.storedFiles(paths: [file.path])[file.path])
            let digest = try XCTUnwrap(store.contentDigests(paths: [file.path])[file.path])
            return .init(file: CrawledFile(path: file.path, modified: f.modified, size: f.size), digest: digest, settings: IndexSettings())
        }
    }
    private func hasText(_ store: VectorStore, _ job: Indexer.ScreenTextLane.Job) -> Bool {
        store.storedChunks(path: job.file.path)?.contains { $0.kind == "text" && $0.snippet.contains("DEP-5520") } ?? false
    }
    private func waitUntil(_ what: String, _ seconds: TimeInterval = 20, _ done: () -> Bool) {
        let end = Date().addingTimeInterval(seconds)
        while !done(), Date() < end { Thread.sleep(forTimeInterval: 0.02) }
        XCTAssertTrue(done(), what)
    }

    /// A CANCEL KEEPS WHAT THE LANE READ AND WHAT IT HAS QUEUED. It threw both away and left the
    /// files to the enrichment, which runs when a pass ends: with a file written every 3 s no pass
    /// did, and of 429 scans none had its text after eight minutes.
    func testACancelKeepsWhatTheLaneReadAndWhatItHasQueued() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let jobs = try owed(["a.pdf", "b.pdf", "c.pdf"], store: store, indexer: indexer)
        let gate = DispatchSemaphore(value: 0)
        let real = try XCTUnwrap(indexer.screenLane.read)
        nonisolated(unsafe) var waited = false   // once: the scan that is cut comes through here again
        indexer.screenLane.read = { job in
            if job.file.path == jobs[1].file.path, !waited { waited = true; gate.wait() }
            return real(job)
        }
        for job in jobs { indexer.enqueueScreenText(job) }
        waitUntil("the first scan was not read") { indexer.screenLane.readyCount == 1 }

        indexer.cancel(.pause)
        indexer.drainScreenText()            // a cancelled run's end: nothing may be added, nothing lost
        gate.signal()                        // the read in flight stops at its next page; held, the lane begins no other
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(indexer.screenLane.readyCount, 1, "held, the lane went on reading, or lost what it had read")
        XCTAssertTrue(indexer.screenLane.hasWork(), "held, the lane lost what it had queued")
        XCTAssertFalse(jobs.contains { hasText(store, $0) }, "text was added by a cancelled run")
        XCTAssertTrue(store.enrichLedger.backfilled, "a cancel left the files to the enrichment: nothing is lost, so nothing is owed there")

        indexer.resetCancelled()
        indexer.laneRunBegins(update: false)  // the run that comes next
        indexer.drainScreenText()
        for job in jobs { XCTAssertTrue(hasText(store, job), "\(job.file.name) stayed without its text") }
        XCTAssertTrue(indexer.screenLane.isIdle)
        XCTAssertTrue(store.enrichLedger.backfilled)
    }

    /// A CANCEL THAT DISCARDS EMPTIES THE LANE, as every cancel did: what it holds is of settings,
    /// folders or an index that are no more. Those files are the enrichment's.
    func testADiscardingCancelEmptiesTheLane() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let jobs = try owed(["a.pdf", "b.pdf", "c.pdf"], store: store, indexer: indexer)
        let gate = DispatchSemaphore(value: 0)
        let real = try XCTUnwrap(indexer.screenLane.read)
        indexer.screenLane.read = { job in if job.file.path == jobs[1].file.path { gate.wait() }; return real(job) }
        for job in jobs { indexer.enqueueScreenText(job) }
        waitUntil("the first scan was not read") { indexer.screenLane.readyCount == 1 }
        XCTAssertTrue(store.enrichLedger.backfilled, "nothing is owed before the cancel (control)")

        indexer.cancel()
        XCTAssertEqual(indexer.screenLane.readyCount, 0, "what was read stayed")
        gate.signal()                        // the read in flight returns to a lane that discarded it
        Thread.sleep(forTimeInterval: 0.5)
        XCTAssertEqual(indexer.screenLane.readyCount, 0, "a read discarded in flight was kept")
        XCTAssertFalse(indexer.screenLane.hasWork(), "what was queued stayed")

        indexer.resetCancelled()
        indexer.laneRunBegins(update: false)
        indexer.drainScreenText()
        XCTAssertFalse(jobs.contains { hasText(store, $0) }, "text of a discarded lane was added")
        XCTAssertFalse(store.enrichLedger.backfilled, "the files a discard dropped were not left to the enrichment")
        XCTAssertTrue(indexer.screenLane.isIdle)
    }

    /// A SCAN CUT BETWEEN TWO PAGES GOES ON FROM THAT PAGE. A read begun again after each cancel never
    /// ended on a scan longer than the time between two (345 pages are 100 s, a cancel every 32);
    /// one that no cancel could stop made Pause wait for the whole file.
    func testAScanCutBetweenTwoPagesGoesOnFromThatPage() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let url = scan((1 ... 5).map { ["Statement page \($0)", "Reference REF-770\($0)"] }, name: "statement.pdf")
        let st = try FileManager.default.attributesOfItem(atPath: url.path)
        let file = CrawledFile(path: url.path, modified: (st[.modificationDate] as! Date).timeIntervalSince1970, size: (st[.size] as! NSNumber).intValue)
        func said(_ pieces: [TextPiece]?) -> [String]? { pieces?.map { "\($0.locator): \($0.text)" } }
        let whole = try XCTUnwrap(said(indexer.readScanText(file, settings: IndexSettings(), stop: { false })))
        XCTAssertEqual(Set(whole.map { String($0.prefix(6)) }), ["Page 1", "Page 2", "Page 3", "Page 4", "Page 5"], "the scan was not read page by page (control)")

        let partial = Indexer.ScreenTextLane.Partial()
        nonisolated(unsafe) var asked = 0
        XCTAssertNil(indexer.readScanText(file, settings: IndexSettings(), stop: { asked += 1; return asked == 4 }, partial: partial))
        XCTAssertTrue(partial.cut)
        XCTAssertEqual(partial.page, 3, "cut before the fourth page")
        XCTAssertEqual(said(partial.pieces), Array(whole.prefix(partial.pieces.count)), "the pages read before the cut")
        XCTAssertFalse(partial.pieces.isEmpty)
        // On from there: the pages it has are not read again. A mark on them shows they were kept.
        partial.pieces[0] = TextPiece(text: "kept from before the cut", locator: "Page 1")
        asked = 0
        let rest = try XCTUnwrap(said(indexer.readScanText(file, settings: IndexSettings(), stop: { asked += 1; return false }, partial: partial)))
        XCTAssertEqual(asked, 2, "pages read before the cut were read again")
        XCTAssertEqual(rest.first, "Page 1: kept from before the cut")
        XCTAssertEqual(Array(rest.dropFirst()), Array(whole.dropFirst()))

        // THE FILE WRITTEN AGAIN SINCE: begun again, and nothing of the other file's pages is kept.
        partial.pieces = [TextPiece(text: "of the file as it was", locator: "Page 1")]
        partial.page = 3
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSince1970: file.modified + 60)], ofItemAtPath: url.path)
        XCTAssertEqual(said(indexer.readScanText(file, settings: IndexSettings(), stop: { false }, partial: partial)), whole)
    }

    /// A QUEUE LONGER THAN THE LIMIT IS NOT A READ THAT DOES NOT COME BACK. The drain waited
    /// `stallLimit` for the whole lane, and a thousand pages are more than that: the lane was called
    /// stuck, what it had queued was dropped, and so was every job the process gave it afterwards.
    func testAQueueLongerThanTheLimitIsNotStuck() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let jobs = try owed(["a.pdf", "b.pdf", "c.pdf", "d.pdf", "e.pdf"], store: store, indexer: indexer)
        let real = try XCTUnwrap(indexer.screenLane.read)
        indexer.screenLane.read = { job in Thread.sleep(forTimeInterval: 0.4); return real(job) }
        indexer.stallLimit = 1               // five reads of 0.4 s and more: twice the limit, none of them past it
        for job in jobs { indexer.enqueueScreenText(job) }
        indexer.drainScreenText()
        for job in jobs { XCTAssertTrue(hasText(store, job), "\(job.file.name) was dropped from a lane that was moving") }
        XCTAssertTrue(store.enrichLedger.backfilled, "nothing was left to the enrichment")
        // And the lane takes the next job as it took these.
        try store.replace(path: jobs[0].file.path, chunks: XCTUnwrap(store.storedChunks(path: jobs[0].file.path)).filter { $0.kind == "scan" })
        indexer.enqueueScreenText(jobs[0])
        indexer.drainScreenText()
        XCTAssertTrue(hasText(store, jobs[0]), "the lane dropped a job given to it after a long drain")
    }

    /// ONE READ THAT DOES NOT COME BACK is given up with what waits behind it, left to the
    /// enrichment, and not waited for again; when it does come back the lane goes on.
    func testAReadThatDoesNotComeBackIsGivenUpAndTheLaneGoesOnAfterIt() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let jobs = try owed(["a.pdf", "b.pdf"], store: store, indexer: indexer)
        let gate = DispatchSemaphore(value: 0)
        let real = try XCTUnwrap(indexer.screenLane.read)
        indexer.screenLane.read = { job in if job.file.path == jobs[0].file.path { gate.wait() }; return real(job) }
        indexer.stallLimit = 0.5
        for job in jobs { indexer.enqueueScreenText(job) }
        let t0 = Date()
        indexer.drainScreenText()
        XCTAssertLessThan(-t0.timeIntervalSinceNow, 5, "the drain waited on a read that does not come back")
        XCTAssertFalse(store.enrichLedger.backfilled, "what was given up was not left to the enrichment")
        XCTAssertFalse(hasText(store, jobs[1]))
        let again = Date()
        indexer.drainScreenText()
        XCTAssertLessThan(-again.timeIntervalSinceNow, 0.4, "the same read was waited for again")

        gate.signal()
        waitUntil("the read that came back was not handed over") { indexer.screenLane.readyCount == 1 }
        indexer.enqueueScreenText(jobs[1])
        indexer.drainScreenText()
        XCTAssertTrue(hasText(store, jobs[0]), "the read that came back was not added")
        XCTAssertTrue(hasText(store, jobs[1]), "the lane did not go on after the read came back")
    }

    /// THE TEXT IS THE CONTENT'S: read for one file, it lands on every file that holds those bytes
    /// with its pictures alone. Such a copy was the enrichment's to find, at the end of a pass that
    /// ends; with the lane handed the original it has no other way to its text.
    func testTheLanesTextLandsOnEveryCopy() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let job = try XCTUnwrap(owed(["a.pdf"], store: store, indexer: indexer).first)
        // A copy taken now: the original's rows, which are its pictures alone, and the ledger, which
        // recorded the original when its text first landed, says there is nothing to look for.
        let copy = root.appendingPathComponent("a copy.pdf")
        try FileManager.default.copyItem(atPath: job.file.path, toPath: copy.path)
        pass(indexer, IndexSettings())
        let had = try XCTUnwrap(store.storedChunks(path: copy.path))
        XCTAssertTrue(had.contains { $0.kind == "scan" }, "the copy was not indexed (control)")
        XCTAssertFalse(had.contains { $0.kind == "text" }, "the copy has its text already: nothing is tested (control)")
        XCTAssertFalse(hasText(store, job), "the original has its text again (control)")

        indexer.enqueueScreenText(job)
        indexer.drainScreenText()
        XCTAssertTrue(hasText(store, job), "the original stayed without its text")
        let rows = try XCTUnwrap(store.storedChunks(path: copy.path))
        XCTAssertTrue(rows.contains { $0.kind == "text" && $0.snippet.contains("DEP-5520") }, "the copy stayed without its text")
        XCTAssertEqual(rows.filter { $0.kind == "scan" }.count, had.count, "the copy's pictures changed")
        XCTAssertTrue(rows.allSatisfy { $0.path == copy.path })
        let entry = EnrichLedger.key(digest: job.digest, path: copy.path, screenshot: false)
        XCTAssertEqual(store.enrichLedger.done([entry]), [entry], "the copy is not recorded: the enrichment would read it again")
        XCTAssertTrue(store.enrichLedger.backfilled)
    }

    /// A FILE IS ON THE LANE ONCE, AND A WATCHER BATCH'S FILE IS READ AHEAD OF A PASS'S BACKLOG. The
    /// enrichment hands the lane its scans at every pass's end: queued again each time, a backlog
    /// of a thousand pages was read as many times as passes ended while it lasted.
    func testAFileIsOnTheLaneOnceAndASavedFileGoesAhead() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let lane = Indexer(store: store, embedder: EnrichmentTests.Fake()).screenLane
        func job(_ name: String, modified: Double = 1) -> Indexer.ScreenTextLane.Job {
            .init(file: CrawledFile(path: root.appendingPathComponent(name).path, modified: modified, size: 1), digest: name, settings: IndexSettings())
        }
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var order: [String] = []
        lane.read = { j in
            let n = lock.withLock { order.append("\(j.file.name)@\(Int(j.file.modified))"); return order.count }
            if n == 1 { gate.wait() }
            return []
        }
        lane.add(job("a.pdf"))
        waitUntil("the first read did not begin") { lock.withLock { order.count } == 1 }
        lane.add(job("a.pdf"))                   // being read: the same reading is not queued again
        lane.add(job("b.pdf"))
        lane.add(job("c.pdf"))
        lane.add(job("b.pdf", modified: 2))      // queued: it keeps its place and takes the new job
        lane.add(job("c.pdf"))
        lane.add(job("saved.pdf"), ahead: true)  // a watcher batch's
        lane.add(job("saved.pdf"), ahead: true)
        XCTAssertTrue(lane.hasWork(aheadOnly: true))
        gate.signal()
        waitUntil("the lane did not finish") { lane.readyCount == 4 }
        XCTAssertEqual(lock.withLock { order }, ["a.pdf@1", "saved.pdf@1", "b.pdf@2", "c.pdf@1"])
        XCTAssertFalse(lane.hasWork())
        lane.add(job("a.pdf"))                   // read and not added yet: not read again
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(lane.readyCount, 4)
        lane.add(job("a.pdf", modified: 3))      // written again since: that is another reading
        waitUntil("a file written again was not read again") { lane.readyCount == 5 }
    }

    /// HELD, THE LANE CUTS THE SCAN IT IS READING AND KEEPS ITS PLACE AND ITS PAGES - also when the
    /// enrichment hands it the same file again, as it does at each pass's end.
    func testAHeldLaneKeepsTheCutScanAtTheFrontWithItsPages() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let lane = Indexer(store: store, embedder: EnrichmentTests.Fake()).screenLane
        func job(_ name: String) -> Indexer.ScreenTextLane.Job {
            .init(file: CrawledFile(path: root.appendingPathComponent(name).path, modified: 1, size: 1), digest: name, settings: IndexSettings())
        }
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var order: [String] = []
        nonisolated(unsafe) var first = true
        lane.read = { j in
            lock.withLock { order.append("\(j.file.name) from page \(j.partial.page)") }
            if lock.withLock({ defer { first = false }; return first }) { gate.wait() }
            // As a scan's read does between two pages.
            if lane.pageTurn() { j.partial.page += 2; j.partial.cut = true; return nil }
            return []
        }
        lane.add(job("long.pdf"))
        waitUntil("the read did not begin") { lock.withLock { order.count } == 1 }
        lane.add(job("next.pdf"))
        lane.hold()
        gate.signal()
        Thread.sleep(forTimeInterval: 0.3)
        XCTAssertEqual(lock.withLock { order }, ["long.pdf from page 0"], "held, the lane began another file")
        XCTAssertEqual(lane.readyCount, 0, "a cut read was handed over as if it were whole")
        XCTAssertTrue(lane.hasWork())
        lane.add(job("long.pdf"))                // the same reading, asked again: it keeps its pages
        lane.add(job("saved.pdf"), ahead: true)  // a watcher batch's file still goes first
        lane.resume()
        waitUntil("the lane did not finish") { lane.readyCount == 3 }
        XCTAssertEqual(lock.withLock { order }, ["long.pdf from page 0", "saved.pdf from page 0", "long.pdf from page 2", "next.pdf from page 0"])
    }

    /// A SAVED FILE DOES NOT WAIT FOR THE SCAN THE BACKLOG IS ON: that one stops at its next page, lets
    /// the watcher batch's file through, and goes on from the page. And a file of the backlog that
    /// a watcher batch asks for moves ahead.
    func testABacklogScanStepsAsideForASavedFile() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let lane = Indexer(store: store, embedder: EnrichmentTests.Fake()).screenLane
        func job(_ name: String) -> Indexer.ScreenTextLane.Job {
            .init(file: CrawledFile(path: root.appendingPathComponent(name).path, modified: 1, size: 1), digest: name, settings: IndexSettings())
        }
        let gate = DispatchSemaphore(value: 0)
        let lock = NSLock()
        nonisolated(unsafe) var order: [String] = []
        lane.read = { j in
            let n = lock.withLock { order.append("\(j.file.name) from page \(j.partial.page)"); return order.count }
            if n == 1 { gate.wait() }
            if lane.pageTurn() { j.partial.page += 7; j.partial.cut = true; return nil }
            return []
        }
        lane.add(job("long.pdf"))
        waitUntil("the read did not begin") { lock.withLock { order.count } == 1 }
        lane.add(job("b.pdf"))
        lane.add(job("c.pdf"))
        XCTAssertFalse(lane.hasWork(aheadOnly: true))
        lane.add(job("saved.pdf"), ahead: true)
        lane.add(job("c.pdf"), ahead: true)      // of the backlog, and saved now
        XCTAssertTrue(lane.hasWork(aheadOnly: true))
        gate.signal()
        waitUntil("the lane did not finish") { lane.readyCount == 4 }
        XCTAssertEqual(lock.withLock { order },
                       ["long.pdf from page 0", "saved.pdf from page 0", "c.pdf from page 0", "long.pdf from page 7", "b.pdf from page 0"])
        XCTAssertFalse(lane.hasWork())
    }

    /// Only "backfilled" is cleared when the enrichment's scope grows: what is done stays done.
    func testAWiderScopeKeepsTheLedger() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let ledger = store.enrichLedger
        ledger.prepare(IndexSettings())
        ledger.record(["a|/x"])
        ledger.backfilled = true
        ledger.prepare(IndexSettings())
        XCTAssertTrue(ledger.backfilled, "the same scope cleared the flag")
        XCTAssertEqual(ledger.done(["a|/x"]), ["a|/x"])
    }
}
