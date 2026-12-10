import CoreText
import PDFKit
import XCTest
@testable import OmniKit

/// THE PAGE AN ANSWER IS ON. A chunk of a deck or of a report full of charts covers several pages, and
/// the passage shown of it names one: the page whose share of the chunk is closest to the query, with
/// the passage's own words starting on it.
final class PassagePageTests: XCTestCase {

    private var root: URL!
    private var db: URL!

    override func setUpWithError() throws {
        var r = FileManager.default.temporaryDirectory.appendingPathComponent("pages-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        if let rp = realpath(r.path, nil) { r = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        root = r
        db = r.deletingLastPathComponent().appendingPathComponent("pages-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: db)
    }

    /// `characters` or so of words no other salt has.
    private func prose(_ salt: String, _ characters: Int) -> String {
        let words = ["harbor", "engine", "fog", "sail", "anchor", "tide", "compass", "deck", "rope", "storm"]
        var s = "", i = 0
        while s.count < characters { s += "\(words[(i * 7) % words.count])\(salt)\(i) "; i += 1 }
        return s.trimmingCharacters(in: .whitespaces)
    }

    private func pdf(_ pages: [String], at url: URL) {
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 8, nil)
        for page in pages {
            ctx.beginPDFPage(nil)
            var y: CGFloat = 770, line = ""
            func flush() {
                let l = CTLineCreateWithAttributedString(NSAttributedString(string: line, attributes: [.init(kCTFontAttributeName as String): font]))
                ctx.textPosition = CGPoint(x: 10, y: y); CTLineDraw(l, ctx); y -= 10; line = ""
            }
            for word in page.split(separator: " ") {
                if line.count + word.count > 120 { flush() }
                line += (line.isEmpty ? "" : " ") + word
            }
            if !line.isEmpty { flush() }
            ctx.endPDFPage()
        }
        ctx.closePDF()
    }

    private let needle: ([String]) -> [[Float]] = { $0.map { $0.contains("NEEDLE") ? [1, 0] : [0, 1] } }

    // MARK: - The window on its page

    /// The page comes first and the window from it. What is embedded is each page's share once and the
    /// tiles of the page picked: no tile of another page, and none across a break.
    func testTheWindowIsOnThePageWhoseShareIsClosest() {
        let a = prose("a", 600), b = prose("b", 300) + " NEEDLE " + prose("c", 500), c = prose("d", 600)
        let text = a + "\n" + b + "\n" + c
        let pages = [0 ..< a.count + 1, a.count + 1 ..< a.count + b.count + 2, a.count + b.count + 2 ..< text.count]
        var embedded: [String] = []
        let best = PassageWindow.best([text], pages: [pages], width: 200, query: [1, 0]) { embedded += $0; return self.needle($0) }
        XCTAssertEqual(best[0].page, 1)
        XCTAssertTrue(best[0].text.contains("NEEDLE"), "picked: \(best[0].text)")
        XCTAssertTrue(b.contains(best[0].text), "the window left its page")
        XCTAssertTrue(embedded.contains(a) && embedded.contains(c), "a share was not embedded")
        for w in embedded where w != a && w != c { XCTAssertTrue(b.contains(w), "embedded off the page: \(w)") }
    }

    /// A share longer than the window is not beaten by a page of filler whose tiles happen to score: the
    /// page is decided by the shares alone.
    func testThePageIsDecidedByItsWholeShare() {
        let a = prose("a", 500), b = prose("b", 500), text = a + "\n" + b
        let best = PassageWindow.best([text], pages: [[0 ..< a.count + 1, a.count + 1 ..< text.count]], width: 200, query: [1, 0]) {
            $0.map { w in w == b ? [1, 0] : w == a ? [0.5, 0.8] : a.contains(w) ? [1, 0] : [0, 1] }
        }
        XCTAssertEqual(best[0].page, 1)
        XCTAssertTrue(b.contains(best[0].text))
    }

    /// A page with a line of the chunk on it still fills the row: it runs on into the next page, and is
    /// named by the page it starts on. The last page of a chunk shows what it has.
    func testAShortPageRunsOnIntoTheNext() {
        let a = prose("a", 400), b = "NEEDLE in a chart title", c = prose("c", 400)
        let text = a + "\n" + b + "\n" + c
        let pages = [0 ..< a.count + 1, a.count + 1 ..< a.count + b.count + 2, a.count + b.count + 2 ..< text.count]
        let best = PassageWindow.best([text], pages: [pages], width: 200, query: [1, 0], embed: needle)
        XCTAssertEqual(best[0].page, 1)
        XCTAssertTrue(best[0].text.hasPrefix(b))
        XCTAssertGreaterThan(best[0].text.count, 120)
        let end = PassageWindow.best([a + "\n" + b], pages: [[0 ..< a.count + 1, a.count + 1 ..< a.count + 1 + b.count]], width: 200, query: [1, 0], embed: needle)
        XCTAssertEqual(end[0].text, b)
        XCTAssertEqual(end[0].page, 1)
    }

    /// A text on one page, or on none, is windowed as it always was, with the same text embedded.
    func testATextOnOnePageIsWindowedAsBefore() {
        let text = prose("a", 700) + " NEEDLE " + prose("b", 700)
        var plain: [String] = [], paged: [String] = []
        let x = PassageWindow.best([text], width: 200, query: [1, 0]) { plain += $0; return self.needle($0) }
        let y = PassageWindow.best([text], pages: [[0 ..< text.count]], width: 200, query: [1, 0]) { paged += $0; return self.needle($0) }
        XCTAssertEqual(x[0], y[0].text)
        XCTAssertEqual(plain, paged)
    }

    /// What the budget is told a held chunk still costs is what it embeds, less the straddling windows;
    /// and once it has been shown, nothing.
    func testTheBudgetCountsWhatIsEmbedded() {
        let a = prose("a", 600), b = prose("b", 300) + " NEEDLE " + prose("c", 500)
        let text = a + "\n" + b, pages = [0 ..< a.count + 1, a.count + 1 ..< text.count]
        let cache = WindowVectors()
        var embedded = 0
        let told = PassageWindow.unembedded(text, pages: pages, width: 200, query: [1, 0], cache: cache)
        _ = PassageWindow.best([text], pages: [pages], width: 200, query: [1, 0], cache: cache) { embedded += $0.reduce(0) { $0 + $1.count }; return self.needle($0) }
        XCTAssertGreaterThanOrEqual(embedded, told)
        XCTAssertLessThanOrEqual(embedded, told + 2 * 200)
        XCTAssertEqual(PassageWindow.unembedded(text, pages: pages, width: 200, query: [1, 0], cache: cache), 0)
    }

    // MARK: - Where a chunk's text is

    func testAChunksPagesAreFoundByteForByte() throws {
        let url = root.appendingPathComponent("a.pdf")
        pdf((1 ... 5).map { prose("p\($0)x", 500) }, at: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let strings = (0 ..< 5).map { i -> String in let s = doc.page(at: i)!.string!; return s.hasSuffix("\n") ? s : s + "\n" }
        let chunk = String(strings[1].suffix(120)) + strings[2] + String(strings[3].prefix(90))
        let on = PassageRecovery.pages(of: chunk, in: doc, near: 3)
        XCTAssertEqual(on.map(\.page), [2, 3, 4])
        let chars = Array(chunk)
        XCTAssertEqual(on.map { String(chars[$0.range]) }, [String(strings[1].suffix(120)), strings[2], String(strings[3].prefix(90))])
        XCTAssertEqual(PassageRecovery.pages(of: "nowhere in this document", in: doc, near: 3), [])
        XCTAssertEqual(PassageRecovery.pages(of: chunk, in: doc, near: 99), [])
    }

    /// Pages that say the same thing: the one the chunk's locator names.
    func testARepeatedPageIsTheOneItsLocatorNames() throws {
        let url = root.appendingPathComponent("b.pdf"), same = prose("same", 400)
        pdf([same, prose("x", 60), same, prose("y", 60), same], at: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        var s = doc.page(at: 2)!.string!
        if !s.hasSuffix("\n") { s += "\n" }
        let chunk = s + doc.page(at: 3)!.string!.prefix(20)
        XCTAssertEqual(PassageRecovery.pages(of: chunk, in: doc, near: 3).map(\.page), [3, 4])
        // Found across its neighbours too, where the first place it occurs is another page's.
        XCTAssertEqual(PassageRecovery.pages(of: String(s.prefix(300)), in: doc, near: 5).map(\.page), [5])
    }

    /// A deck with a few words a slide puts one chunk on twenty of them.
    func testAChunkOverTwentySlides() throws {
        let url = root.appendingPathComponent("deck.pdf")
        pdf((1 ... 24).map { prose("s\($0)x", $0 == 4 ? 200 : 70) }, at: url)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        let chunk = (0 ..< 24).map { i -> String in let s = doc.page(at: i)!.string!; return s.hasSuffix("\n") ? s : s + "\n" }.joined()
        XCTAssertEqual(PassageRecovery.pages(of: chunk, in: doc, near: 4).map(\.page), Array(1 ... 24))
    }

    // MARK: - The passage of a PDF hit

    private func indexed() throws -> (Indexer, VectorStore) {
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        let indexer = Indexer(store: store, embedder: EnrichmentTests.Fake())
        let done = expectation(description: "pass")
        indexer.index(roots: [root], settings: IndexSettings()) { p in if p.done { done.fulfill() } }
        wait(for: [done], timeout: 120)
        return (indexer, store)
    }

    /// The chunk holding `words`, as a hit.
    private func hit(_ words: String, _ path: String, _ recovery: PassageRecovery, _ store: VectorStore) throws -> (path: String, chunk: Int, locator: String) {
        let rows = try XCTUnwrap(store.storedChunks(path: path)).filter { $0.kind == FileKind.text.rawValue }
        let items = rows.map { (path: path, chunk: $0.chunkIndex, locator: $0.locator) }
        return try XCTUnwrap(zip(items, recovery.texts(items)).first { $0.1?.contains(words) == true }?.0, "no chunk holds \(words)")
    }

    /// A report of short pages: a chunk is on several, its locator names one, and the passage names
    /// the one that answers, starting with that page's words.
    func testAPDFPassageNamesThePageThatAnswers() throws {
        let file = root.appendingPathComponent("report.pdf")
        pdf((1 ... 30).map { prose("p\($0)x", 180) + " MARK\($0)M " + prose("q\($0)x", 180) }, at: file)
        let (indexer, store) = try indexed()
        defer { store.close() }
        let doc = try XCTUnwrap(PDFDocument(url: file))
        var off = 0
        for n in 1 ... 30 {
            // A recovery a question: the made-up vectors it keeps are that question's.
            let recovery = PassageRecovery(indexer: indexer, store: store, settings: IndexSettings())
            let h = try hit("MARK\(n)M", file.path, recovery, store)
            func passage(pinned: Set<Int> = []) throws -> Passage {
                try XCTUnwrap(recovery.passages([h], query: [1, 0], width: 220, budgetMs: 30, shed: false, pinned: pinned) {
                    $0.map { $0.contains("MARK\(n)M") ? [1, 0] : [0, 1] }
                }[0])
            }
            let p = try passage()
            XCTAssertEqual(p.locator, "Page \(n)", "the chunk's own locator is \(h.locator)")
            XCTAssertEqual(PagePhrase.page(of: p.text, in: doc, near: n, reach: 0), n, "does not start on its page: \(p.text)")
            // A page's picture matched: that page's words, whatever else the chunk says.
            let pinned = try passage(pinned: [0])
            XCTAssertEqual(pinned.locator, h.locator)
            if h.locator != "Page \(n)" {
                off += 1
                let own = try XCTUnwrap(PDFPagePick.pageNumber(h.locator))
                XCTAssertEqual(PagePhrase.page(of: pinned.text, in: doc, near: own, reach: 0), own)
            }
        }
        XCTAssertGreaterThan(off, 10, "the fixture: most chunks must be on several pages")
    }

    /// PDFKit keeps the layout of every page read, so what is held open is bounded however much of a
    /// long document an agent goes through.
    func testALongPDFIsNotHeldPageByPage() throws {
        let file = root.appendingPathComponent("long.pdf")
        pdf((1 ... 120).map { prose("p\($0)x", 120) + " MARK\($0)M " + prose("q\($0)x", 120) }, at: file)
        let (indexer, store) = try indexed()
        defer { store.close() }
        let recovery = PassageRecovery(indexer: indexer, store: store, settings: IndexSettings())
        var most = 0
        for n in stride(from: 5, through: 115, by: 5) {
            let h = try hit("MARK\(n)M", file.path, recovery, store)
            XCTAssertNotNil(recovery.passages([h], query: [1, 0], width: 220, budgetMs: 30, shed: false) { $0.map { _ in [1, 0] } }[0])
            most = max(most, recovery.pagesHeld)
            XCTAssertLessThanOrEqual(recovery.pagesHeld, PassageRecovery.heldPages)
        }
        XCTAssertGreaterThan(most, 0, "nothing was held: the test proves nothing")
    }

    /// The sentence at the foot of one page, in a chunk mostly on the next (full test 2026-11-03).
    func testASentenceAtTheFootOfAPage() throws {
        let file = root.appendingPathComponent("book.pdf")
        pdf((1 ... 12).map { prose("p\($0)x", 2600) + " The NEEDLE\($0) keeper hid the brass telescope." }, at: file)
        let (indexer, store) = try indexed()
        defer { store.close() }
        var off = 0
        for n in 2 ... 11 {
            let recovery = PassageRecovery(indexer: indexer, store: store, settings: IndexSettings())
            let h = try hit("NEEDLE\(n) ", file.path, recovery, store)
            if h.locator != "Page \(n)" { off += 1 }
            let p = recovery.passages([h], query: [1, 0], width: 220, budgetMs: 30, shed: false) { $0.map { $0.contains("NEEDLE\(n) ") ? [1, 0] : [0, 1] } }[0]
            XCTAssertEqual(p?.locator, "Page \(n)")
        }
        XCTAssertGreaterThan(off, 0, "the fixture: some chunk must sit mostly on the page after its sentence")
    }
}

/// A PDF page as a picture, for an agent to look at (`read_file` with `region`).
final class PDFPagePictureTests: XCTestCase {

    /// A 400 x 200 page, red in its top left quarter, blue in its bottom right, white elsewhere.
    private func page(rotation: Int = 0, crop: CGRect? = nil) throws -> (PDFDocument, PDFPage) {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 400, height: 200)
        let ctx = CGContext(consumer: CGDataConsumer(data: data)!, mediaBox: &box, nil)!
        ctx.beginPDFPage(nil)
        ctx.setFillColor(CGColor(red: 1, green: 0, blue: 0, alpha: 1)); ctx.fill(CGRect(x: 0, y: 100, width: 200, height: 100))
        ctx.setFillColor(CGColor(red: 0, green: 0, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 200, y: 0, width: 200, height: 100))
        ctx.endPDFPage(); ctx.closePDF()
        let first = try XCTUnwrap(PDFDocument(data: data as Data))
        first.page(at: 0)!.rotation = rotation
        if let crop { first.page(at: 0)!.setBounds(crop, for: .cropBox) }
        let doc = try XCTUnwrap(PDFDocument(data: XCTUnwrap(first.dataRepresentation())))
        return (doc, doc.page(at: 0)!)
    }

    /// "r", "b" or "w" at a fraction of the picture, from its top left.
    private func colour(_ image: CGImage, _ x: Double, _ y: Double) -> String {
        var px = [UInt8](repeating: 0, count: image.width * image.height * 4)
        let ctx = CGContext(data: &px, width: image.width, height: image.height, bitsPerComponent: 8, bytesPerRow: image.width * 4,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: image.width, height: image.height))
        let i = (min(image.height - 1, Int(y * Double(image.height))) * image.width + min(image.width - 1, Int(x * Double(image.width)))) * 4
        return px[i] > 180 && px[i + 2] < 90 ? "r" : px[i + 2] > 180 && px[i] < 90 ? "b" : px[i] > 200 && px[i + 1] > 200 ? "w" : "?"
    }
    /// The four quarters: top left, top right, bottom left, bottom right.
    private func quarters(_ image: CGImage) -> String {
        colour(image, 0.25, 0.25) + colour(image, 0.75, 0.25) + colour(image, 0.25, 0.75) + colour(image, 0.75, 0.75)
    }

    func testAWholePageAtTheEdgeAsked() throws {
        let (_, p) = try page()
        let image = try XCTUnwrap(FileExtractor.picture(of: p, maxEdge: 800))
        XCTAssertEqual([image.width, image.height], [800, 400])
        XCTAssertEqual(quarters(image), "rwwb")
    }

    /// A part is drawn at the edge asked, from the top left, not enlarged from the page's picture.
    func testAPartOfAPage() throws {
        let (_, p) = try page()
        let topLeft = try XCTUnwrap(FileExtractor.picture(of: p, part: CGRect(x: 0, y: 0, width: 200, height: 100), maxEdge: 800))
        XCTAssertEqual([topLeft.width, topLeft.height], [800, 400])
        XCTAssertEqual(quarters(topLeft), "rrrr")
        let bottom = try XCTUnwrap(FileExtractor.picture(of: p, part: CGRect(x: 0, y: 100, width: 400, height: 100), maxEdge: 800))
        XCTAssertEqual(quarters(bottom), "wbwb")
        // No more than 600 dots an inch.
        let tiny = try XCTUnwrap(FileExtractor.picture(of: p, part: CGRect(x: 10, y: 10, width: 36, height: 18), maxEdge: 4096))
        XCTAssertEqual([tiny.width, tiny.height], [300, 150])
    }

    /// As it is shown: turned as the page says, and only what it is cropped to.
    func testATurnedAndACroppedPage() throws {
        let (_, turned) = try page(rotation: 90)
        XCTAssertEqual(FileExtractor.shownSize(turned), CGSize(width: 200, height: 400))
        let image = try XCTUnwrap(FileExtractor.picture(of: turned, maxEdge: 800))
        XCTAssertEqual([image.width, image.height], [400, 800])
        XCTAssertEqual(quarters(image), "wrbw")
        XCTAssertEqual(quarters(try XCTUnwrap(FileExtractor.picture(of: turned, part: CGRect(x: 100, y: 0, width: 100, height: 200), maxEdge: 400))), "rrrr")
        let (_, cropped) = try page(crop: CGRect(x: 200, y: 0, width: 200, height: 200))
        XCTAssertEqual(FileExtractor.shownSize(cropped), CGSize(width: 200, height: 200))
        XCTAssertEqual(quarters(try XCTUnwrap(FileExtractor.picture(of: cropped, maxEdge: 400))), "wwbb")
        let (_, both) = try page(rotation: 180, crop: CGRect(x: 200, y: 0, width: 200, height: 200))
        XCTAssertEqual(quarters(try XCTUnwrap(FileExtractor.picture(of: both, maxEdge: 400))), "bbww")
    }

    /// What was typed into a form is on the page.
    func testAFormsFieldIsDrawn() throws {
        let (doc, p) = try page()
        let field = PDFAnnotation(bounds: CGRect(x: 10, y: 10, width: 180, height: 80), forType: .widget, withProperties: nil)
        field.widgetFieldType = .text
        field.backgroundColor = .blue
        field.widgetStringValue = "typed"
        p.addAnnotation(field)
        let image = try XCTUnwrap(FileExtractor.picture(of: p, maxEdge: 800))
        XCTAssertEqual(colour(image, 0.4, 0.65), "b", "the field was not drawn")
        withExtendedLifetime(doc) {}
    }
}
