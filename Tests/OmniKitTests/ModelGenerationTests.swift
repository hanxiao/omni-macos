import XCTest
import CoreGraphics
import ImageIO
import UniformTypeIdentifiers
import PDFKit
@testable import OmniKit

/// A NEW MODEL GENERATION, OLDER MEDIA ROWS. v5.1 keeps v5's text space and moves its pictures and
/// sounds (index.md, "v5.1"): an index upgraded in place keeps every text vector, and each file
/// holding a picture's or a sound's rows is read again once, under keys that carry the generation.
final class ModelGenerationTests: XCTestCase {
    /// Text vectors the same in every generation, a picture's its generation's own.
    final class Fake: Embedder, @unchecked Sendable {
        let dim = 16
        private let lock = NSLock()
        private var _texts = 0, _images = 0, _generation = ModelGeneration.v5
        var texts: Int { lock.withLock { _texts } }
        var images: Int { lock.withLock { _images } }
        /// Called as a batch of pictures reaches the tower: a test stops the pass there.
        nonisolated(unsafe) var beforePictures: (() -> Void)?
        var generation: ModelGeneration {
            get { lock.withLock { _generation } }
            set { lock.withLock { _generation = newValue } }
        }
        func vec(_ text: String) -> [Float] {
            var s: UInt64 = 0xcbf2_9ce4_8422_2325
            for b in text.utf8 { s = (s ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
            var v = [Float](repeating: 0, count: dim)
            for i in 0 ..< dim { s = s &* 6364136223846793005 &+ 1442695040888963407; v[i] = Float(s >> 40) / Float(1 << 24) - 0.5 }
            let n = (v.reduce(0) { $0 + $1 * $1 }).squareRoot()
            return v.map { $0 / n }
        }
        func picture(_ g: ModelGeneration) -> [Float] { vec("picture " + g.rawValue) }
        func embedText(_ text: String, as type: OmniInputType) -> [Float] { lock.withLock { _texts += 1 }; return vec(text) }
        func embedTextBatch(_ texts: [String], as type: OmniInputType) -> [[Float]] {
            lock.withLock { _texts += texts.count }
            return texts.map(vec)
        }
        func embedImage(_ image: CGImage) -> [Float]? { picture(generation) }
        func embedImages(_ raws: [OmniVisionPreprocess.RawPatches]) -> [[Float]]? {
            beforePictures?()
            lock.withLock { _images += raws.count }
            let g = generation
            return raws.map { _ in picture(g) }
        }
        func embedVideoFrames(_ frames: [CGImage]) -> [Float]? { nil }
        func embedAudio(_ url: URL) -> [Float]? { nil }
        func embedAudioMel(_ mel: [Float], frames: Int) -> [Float]? { nil }
        func embedAudioMelBatch(_ mels: [[Float]], frames: [Int]) -> [[Float]]? { nil }
    }

    private var root: URL!, db: URL!

    override func setUpWithError() throws {
        var r = FileManager.default.temporaryDirectory.appendingPathComponent("generation-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        if let rp = realpath(r.path, nil) { r = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        root = r
        db = r.deletingLastPathComponent().appendingPathComponent("generation-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
    }

    override func tearDown() {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: db)
    }

    private func png(_ name: String, shade: CGFloat) throws -> URL {
        let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.setFillColor(CGColor(red: shade, green: 0.4, blue: 1 - shade, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 64, height: 64))
        let url = root.appendingPathComponent(name)
        let dst = CGImageDestinationCreateWithURL(url as CFURL, UTType.png.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(dst, ctx.makeImage()!, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dst))
        return url
    }

    private func pass(_ indexer: Indexer, settings: IndexSettings = IndexSettings()) -> IndexProgress {
        let done = expectation(description: "pass")
        nonisolated(unsafe) var last = IndexProgress()
        indexer.index(roots: [root], settings: settings) { p in if p.done { last = p; done.fulfill() } }
        wait(for: [done], timeout: 120)
        return last
    }

    private func cosine(_ a: [Float], _ b: [Float]) -> Float {
        zip(a, b).map(*).reduce(0, +) / ((a.map { $0 * $0 }.reduce(0, +)).squareRoot() * (b.map { $0 * $0 }.reduce(0, +)).squareRoot())
    }

    /// A file that can hold a picture or a sound keys under its generation; text does not, so an
    /// upgraded index keeps every text file's key and every copy of one still finds the other.
    func testAKeyCarriesTheGenerationOnlyWhereAPictureOrASoundCanBe() throws {
        let settings = IndexSettings()
        func key(_ name: String, _ kind: FileKind, _ g: ModelGeneration) throws -> String? {
            let url = root.appendingPathComponent(name)
            if !FileManager.default.fileExists(atPath: url.path) { try Data("bytes of \(name)".utf8).write(to: url) }
            let size = (try FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
            return Indexer.fileContentKey(CrawledFile(path: url.path, modified: 1_700_000_000, size: size), category: kind, dim: 16,
                                          chunkOverlap: 0, settings: settings, generation: g)
        }
        for (name, kind) in [("a.png", FileKind.image), ("a.mp4", .video), ("a.m4a", .audio), ("a.pdf", .text), ("a.pptx", .text), ("a.numbers", .text)] {
            let old = try XCTUnwrap(try key(name, kind, .v5)), new = try XCTUnwrap(try key(name, kind, .v5_1))
            XCTAssertNotEqual(old, new, "\(name): a v5 copy's rows would be taken for a v5.1 index")
        }
        for (name, kind) in [("a.txt", FileKind.text), ("a.md", .text), ("a.docx", .text), ("a.xlsx", .text)] {
            XCTAssertEqual(try key(name, kind, .v5), try key(name, kind, .v5_1), "\(name): text was keyed by the generation")
        }
        // v5's keys are the ones every existing index holds.
        XCTAssertEqual(ModelGeneration.v5.mediaKeyMark, "")
    }

    /// The upgrade: the pictures are embedded again, once, by the new model; the text is not read.
    /// A relaunch part-way does not embed again what is done (the campaign's start is in the index),
    /// and the pass's stamp ends the rule.
    func testAnUpgradedIndexEmbedsItsPicturesAgainOnceAndKeepsItsText() throws {
        let pictures = try (0 ..< 3).map { try png("p\($0).png", shade: CGFloat($0) / 3) }
        for i in 0 ..< 2 {
            try "Harbor note \(i): the ballast is checked on Fridays and the mast in spring.".write(
                to: root.appendingPathComponent("n\(i).txt"), atomically: true, encoding: .utf8)
        }
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        let settings = IndexSettings()
        let first = pass(Indexer(store: store, embedder: fake))
        Indexer.stampRereads(store: store, settings: settings, progress: first, notWalked: [])
        XCTAssertNil(store.metaGet(Indexer.mediaGenerationMetaKey), "a v5 index stamped as if it had been upgraded")
        XCTAssertEqual(fake.images, 3)
        let texts = fake.texts
        let stored = try XCTUnwrap(store.storedChunks(path: pictures[0].path)?.first)
        XCTAssertGreaterThan(cosine(stored.embedding, fake.picture(.v5)), 0.99)

        // The same index, unchanged, under v5 again: nothing is read.
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 5)

        // The new model.
        fake.generation = .v5_1
        let upgrade = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, 6, "every picture is embedded again, once")
        XCTAssertEqual(fake.texts, texts, "text was read again: its space is the same")
        XCTAssertEqual(upgrade.unchanged, 2)
        for p in pictures {
            let row = try XCTUnwrap(store.storedChunks(path: p.path)?.first)
            XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5_1)), 0.99, "\(p.lastPathComponent) kept a v5 vector")
        }

        // A relaunch before the stamp: what is done stays done.
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 5)
        XCTAssertEqual(fake.images, 6, "a relaunch embedded the pictures again")

        // A pass that left the pictures for later proves nothing of them.
        var deferred = upgrade
        deferred.deferredMedia = true
        Indexer.stampRereads(store: store, settings: settings, progress: deferred, notWalked: [])
        XCTAssertNil(store.metaGet(Indexer.mediaGenerationMetaKey))

        Indexer.stampRereads(store: store, settings: settings, progress: upgrade, notWalked: [])
        XCTAssertEqual(store.metaGet(Indexer.mediaGenerationMetaKey), ModelGeneration.v5_1.rawValue)
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 5)
        XCTAssertEqual(fake.images, 6)
        XCTAssertEqual(fake.texts, texts)
    }

    /// The question a pass asks of all its files at once, against the same one asked file by file: a
    /// file with a picture's rows from before, one written since, one of text alone, one whose rows
    /// were taken out, and one the index never held.
    func testWhichFilesHoldOlderPicturesIsAnsweredForManyAtOnce() throws {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        func rows(_ path: String, _ kinds: [FileKind]) -> (path: String, chunks: [IndexedChunk]) {
            (path, kinds.enumerated().map { i, k in
                IndexedChunk(path: path, modified: 1, size: 1, kind: k.rawValue, chunkIndex: i, snippet: "", embedding: fake.vec("\(path) \(i)")) })
        }
        var expected = Set<String>(), all: [String] = []
        var batch: [(path: String, chunks: [IndexedChunk])] = []
        for i in 0 ..< 3_000 {   // more than one hold of the store's queue
            let p = "/m/d\(i / 50)/f\(i)"
            all.append(p)
            switch i % 5 {
            case 0: batch.append(rows(p, [.image])); expected.insert(p)
            case 1: batch.append(rows(p, [.text, .text, .scan])); expected.insert(p)
            case 2: batch.append(rows(p, [.text]))
            case 3: batch.append(rows(p, [.audio]))   // taken out below
            default: break                            // never indexed
            }
        }
        try store.replaceMany(batch)
        store.deletePaths(Set(all.enumerated().filter { $0.offset % 5 == 3 }.map(\.element)))
        let since = Date().timeIntervalSince1970 + 60
        XCTAssertEqual(store.mediaWritten(before: since, among: all), expected)
        XCTAssertEqual(Set(all.filter { !store.mediaWritten(before: since, among: [$0]).isEmpty }), expected)
        XCTAssertEqual(store.mediaWritten(before: 1, among: all), [], "written since, and read again")
        XCTAssertEqual(store.mediaWritten(before: since, among: []), [])
    }

    /// A kind switched off with its files kept is read by no pass, so a pass cannot end the campaign
    /// for it: switched on again, its files would be unchanged and keep the old model's rows for good.
    func testAKindSwitchedOffWithItsFilesKeptHoldsTheCampaignOpen() throws {
        let pictures = try (0 ..< 2).map { try png("k\($0).png", shade: 0.2 + CGFloat($0) / 4) }
        try "Ferry timetable: the first boat leaves at six.".write(to: root.appendingPathComponent("t.txt"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        _ = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, 2)

        fake.generation = .v5_1
        var off = IndexSettings()
        off.set(.image, false)
        let held = pass(Indexer(store: store, embedder: fake), settings: off)
        XCTAssertEqual(fake.images, 2, "a kind switched off was read")
        Indexer.stampRereads(store: store, settings: off, progress: held, notWalked: [])
        XCTAssertNil(store.metaGet(Indexer.mediaGenerationMetaKey), "stamped while pictures kept v5 rows")

        // On again: each picture is read once, by the new model, and then the campaign ends.
        let on = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, 4)
        for p in pictures {
            let row = try XCTUnwrap(store.storedChunks(path: p.path)?.first)
            XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5_1)), 0.99, "\(p.lastPathComponent) kept a v5 vector")
        }
        Indexer.stampRereads(store: store, settings: IndexSettings(), progress: on, notWalked: [])
        XCTAssertEqual(store.metaGet(Indexer.mediaGenerationMetaKey), ModelGeneration.v5_1.rawValue)
    }

    /// A PDF that needs a password, holding the blank page a build from before 2026-11-03 stored for it.
    private func lockedPDF(_ name: String, store: VectorStore, fake: Fake) throws -> URL {
        let page = root.appendingPathComponent("page-\(name)")
        var box = CGRect(x: 0, y: 0, width: 200, height: 200)
        let ctx = CGContext(page as CFURL, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil); ctx.endPDFPage(); ctx.closePDF()
        let url = root.appendingPathComponent(name)
        XCTAssertTrue(try XCTUnwrap(PDFDocument(url: page)).write(to: url, withOptions: [.userPasswordOption: "secret", .ownerPasswordOption: "owner"]))
        try FileManager.default.removeItem(at: page)
        XCTAssertEqual(PDFDocument(url: url)?.isLocked, true)
        var st = stat()
        XCTAssertEqual(lstat(url.path, &st), 0)
        let modified = Double(st.st_mtimespec.tv_sec) + Double(st.st_mtimespec.tv_nsec) / 1e9
        try store.replace(path: url.path, chunks: [IndexedChunk(path: url.path, modified: modified, size: Int(st.st_size), kind: FileKind.scan.rawValue,
                                                                chunkIndex: 0, snippet: "", embedding: fake.picture(.v5), locator: "Page 1")])
        return url
    }

    /// The upgrade reads a locked PDF again and finds nothing in it: its blank page leaves, and is not
    /// carried into the new model's index as a page of the old one's.
    func testTheUpgradeRemovesTheBlankPagesOfALockedPDF() throws {
        let picture = try png("p.png", shade: 0.3)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        let locked = try lockedPDF("locked.pdf", store: store, fake: fake)
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 1, "the control: its date and size are the index's, so nothing reads it")
        XCTAssertEqual(store.chunkCount(path: locked.path), 1)

        fake.generation = .v5_1
        _ = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(store.chunkCount(path: locked.path), 0, "a locked PDF kept its blank page")
        XCTAssertEqual(store.chunkCount(path: picture.path), 1)
    }

    /// AN UPGRADE THAT ENDED BEFORE THIS WAS FIXED (0.22.0 to 0.24.0) stamped itself done with such
    /// rows left: their dates have not moved and no rule reads them. One pass asks once more, embeds
    /// nothing that is done, and the question is closed.
    func testAFinishedUpgradeIsAskedOnceMoreForWhatItLeft() throws {
        let picture = try png("p.png", shade: 0.3)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        let settings = IndexSettings()
        let locked = try lockedPDF("locked.pdf", store: store, fake: fake)
        Thread.sleep(forTimeInterval: 0.02)
        // As 0.24.0 left it.
        store.metaSet(Indexer.mediaCampaignMetaKey, "\(ModelGeneration.v5_1.rawValue) \(Date().timeIntervalSince1970)")
        store.metaSet(Indexer.mediaGenerationMetaKey, ModelGeneration.v5_1.rawValue)
        fake.generation = .v5_1
        let first = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(store.chunkCount(path: locked.path), 0, "what the upgrade left is still there")
        XCTAssertEqual(store.chunkCount(path: picture.path), 1)
        XCTAssertEqual(fake.images, 1)
        Indexer.stampRereads(store: store, settings: settings, progress: first, notWalked: [])

        // Closed: a row as old as that is not asked about again.
        let again = try lockedPDF("again.pdf", store: store, fake: fake)
        store.metaSet(Indexer.mediaCampaignMetaKey, "\(ModelGeneration.v5_1.rawValue) \(Date().timeIntervalSince1970 + 60)")
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 2)
        XCTAssertEqual(fake.images, 1)
        XCTAssertEqual(store.chunkCount(path: again.path), 1)
    }

    /// A picture that could not be read while the upgrade ran keeps its rows, and is read when it can be.
    func testAPictureNotReadDuringTheUpgradeIsStillOwed() throws {
        let picture = try png("p.png", shade: 0.3)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        let settings = IndexSettings()
        Indexer.stampRereads(store: store, settings: settings, progress: pass(Indexer(store: store, embedder: fake)), notWalked: [])
        fake.generation = .v5_1
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: picture.path)
        addTeardownBlock { try? FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: picture.path) }
        let blocked = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(store.chunkCount(path: picture.path), 1, "a picture that could not be read lost its rows")
        Indexer.stampRereads(store: store, settings: settings, progress: blocked, notWalked: [])

        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: picture.path)
        let read = pass(Indexer(store: store, embedder: fake))
        let row = try XCTUnwrap(store.storedChunks(path: picture.path)?.first)
        XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5_1)), 0.99, "it kept the old model's vector for good")
        Indexer.stampRereads(store: store, settings: settings, progress: read, notWalked: [])
        XCTAssertEqual(pass(Indexer(store: store, embedder: fake)).unchanged, 1)
        XCTAssertEqual(fake.images, 2)
    }

    /// A screenshot's picture is stored before its text, which the lane adds later. A process killed
    /// between the two left the file without text for good (the upgrade's kill probe: nine of nine
    /// screenshots read again lost it), because nothing told the enrichment. The ledger is told while
    /// the lane has work; the next process to open it looks again. A lane that drained leaves no mark.
    func testTextTheLaneOwesAtAKillIsLookedForAgain() throws {
        let shot = try png("Screenshot 2026-12-21 at 10.00.00.png", shade: 0.5)
        let dbURL = db.appendingPathComponent("index.sqlite")
        let store = try VectorStore(dbURL: dbURL)
        defer { store.close() }
        store.enrichLedger.backfilled = true
        let indexer = Indexer(store: store, embedder: Fake())
        let file = CrawledFile(path: shot.path, modified: 1_700_000_000, size: 1)
        indexer.enqueueScreenText(.init(file: file, digest: "d1", settings: IndexSettings()))
        // Killed here: the next process opens the ledger.
        XCTAssertFalse(EnrichLedger(indexURL: dbURL).backfilled, "a kill with the lane's text owed was forgotten")

        store.enrichLedger.backfilled = true
        indexer.enqueueScreenText(.init(file: file, digest: "d2", settings: IndexSettings()))
        indexer.drainScreenText()
        XCTAssertTrue(EnrichLedger(indexURL: dbURL).backfilled, "a lane that finished left the enrichment owed")
    }

    /// A v5 copy of a picture is not taken for a v5.1 file: the new file is embedded, the copy's
    /// rows stay as they are until the campaign reaches them.
    /// A pass stopped with its pictures read and not yet written (a kill, a discard) leaves no key
    /// naming the rows the files still hold: the next pass embeds them under the new model. The key
    /// recorded as the picture was consumed named its v5 rows, which carry the same date, and the next
    /// pass took them as the new content's (an upgrade killed 4 s in kept 14 photos at v5).
    func testAPassStoppedBeforeItsPicturesAreWrittenLeavesNoKeyForTheOldRows() throws {
        let pictures = try (0 ..< 3).map { try png("s\($0).png", shade: 0.1 + CGFloat($0) / 4) }
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        _ = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, 3)

        fake.generation = .v5_1
        let stopped = Indexer(store: store, embedder: fake)
        fake.beforePictures = { stopped.cancel(.discard) }
        _ = pass(stopped)
        fake.beforePictures = nil
        for p in pictures {
            let row = try XCTUnwrap(store.storedChunks(path: p.path)?.first)
            XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5)), 0.99, "the stopped pass wrote \(p.lastPathComponent)")
        }

        let before = fake.images
        _ = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, before + 3, "a picture was taken from its own old rows instead of embedded")
        for p in pictures {
            let row = try XCTUnwrap(store.storedChunks(path: p.path)?.first)
            XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5_1)), 0.99, "\(p.lastPathComponent) kept a v5 vector")
        }
    }

    func testANewCopyOfAnOldPictureIsEmbeddedByTheNewModel() throws {
        let original = try png("original.png", shade: 0.3)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = Fake()
        _ = pass(Indexer(store: store, embedder: fake))
        XCTAssertEqual(fake.images, 1)

        fake.generation = .v5_1
        let copy = root.appendingPathComponent("copy.png")
        try FileManager.default.copyItem(at: original, to: copy)
        let indexer = Indexer(store: store, embedder: fake)
        _ = indexer.update(paths: [copy.path], settings: IndexSettings(), roots: [root.path])
        let row = try XCTUnwrap(store.storedChunks(path: copy.path)?.first)
        XCTAssertGreaterThan(cosine(row.embedding, fake.picture(.v5_1)), 0.99, "the copy took the v5 original's vector")
    }
}
