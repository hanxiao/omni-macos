import CoreText
import PDFKit
import XCTest
@testable import OmniKit

/// `read_file`'s reader: a stretch of what the index read from a file, by page, line or character,
/// and an honest answer when there is no text (a scan, media) or the ask is past the end.
final class TextSliceTests: XCTestCase {
    private var dir: URL!

    override func setUpWithError() throws {
        dir = FileManager.default.temporaryDirectory.appendingPathComponent("slice-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: dir) }

    private func slice(_ o: TextSlice.Outcome, file: StaticString = #filePath, line: UInt = #line) throws -> TextSlice.Slice {
        guard case .text(let s) = o else { XCTFail("not text: \(o)", file: file, line: line); throw XCTSkip() }
        return s
    }

    func testLinesOfATextFile() throws {
        let url = dir.appendingPathComponent("a.log")
        try (1 ... 500).map { "line number \($0)" }.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let s = try slice(TextSlice.read(path: url.path, line: 100, maxChars: 60))
        XCTAssertEqual(s.unit, "line"); XCTAssertEqual(s.start, 100); XCTAssertEqual(s.total, 500)
        XCTAssertTrue(s.text.hasPrefix("line number 100\nline number 101"))
        XCTAssertEqual(s.next, s.end + 1)
        let tail = try slice(TextSlice.read(path: url.path, line: 499, maxChars: 4000))
        XCTAssertEqual(tail.end, 500); XCTAssertNil(tail.next)
        guard case .unreadable(let why) = TextSlice.read(path: url.path, line: 501, maxChars: 100) else { return XCTFail("past the end read") }
        XCTAssertTrue(why.contains("500 lines"))
    }

    /// Windows line ends ("\r\n", one Character in Swift): lines numbered as the index numbers them,
    /// so a hit's "Line 857" is the line read_file reads.
    func testLinesOfAFileWithWindowsLineEnds() throws {
        let url = dir.appendingPathComponent("orders.csv")
        try ("Order,City\r\n" + (2 ... 900).map { "ORD-\($0),City \($0 % 7)" }.joined(separator: "\r\n") + "\r\n")
            .write(to: url, atomically: true, encoding: .utf8)
        let s = try slice(TextSlice.read(path: url.path, line: 857, maxChars: 60))
        XCTAssertEqual(s.start, 857)
        XCTAssertTrue(s.text.hasPrefix("ORD-857,City 3\nORD-858,"), s.text)
    }

    /// Past the 2 MB extraction cap: the index streams such a file to its end, so a search can name
    /// a line the extractor's text never reaches. Read straight from the mapped bytes instead.
    func testLinesOfAFilePastTheExtractionCap() throws {
        let url = dir.appendingPathComponent("big.txt")
        let lines = (1 ... 60_000).map { String(format: "%06d sensor reading within normal range", $0) }
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(try FileManager.default.attributesOfItem(atPath: url.path)[.size] as! Int, FileExtractor.maxTextBytes)
        let s = try slice(TextSlice.read(path: url.path, line: 55_000, maxChars: 200))
        XCTAssertTrue(s.text.hasPrefix("055000 sensor"), s.text)
        XCTAssertEqual(s.total, 60_000)
        XCTAssertEqual(s.start, 55_000)
        guard case .unreadable = TextSlice.read(path: url.path, line: 60_001, maxChars: 100) else { return XCTFail("past the end read") }
    }

    func testCharactersOfAConvertedDocument() throws {
        let url = dir.appendingPathComponent("memo.rtf")
        let body = (0 ..< 200).map { "Clause \($0) of the agreement." }.joined(separator: " ")
        let attr = NSAttributedString(string: body)
        try attr.data(from: NSRange(location: 0, length: attr.length),
                      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: url)
        let s = try slice(TextSlice.read(path: url.path, offset: 100, maxChars: 50))
        XCTAssertEqual(s.unit, "character"); XCTAssertEqual(s.start, 100); XCTAssertEqual(s.end, 150)
        XCTAssertEqual(s.next, 150)
        XCTAssertTrue(body.contains(s.text))
    }

    func testPagesOfAPDFAndAScan() throws {
        let url = dir.appendingPathComponent("doc.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        for p in 1 ... 4 {
            ctx.beginPDFPage(nil)
            let l = CTLineCreateWithAttributedString(NSAttributedString(string: "This is page \(p) of the manual with enough words to count as text.",
                                                                        attributes: [.init(kCTFontAttributeName as String): font]))
            ctx.textPosition = CGPoint(x: 20, y: 700); CTLineDraw(l, ctx)
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let s = try slice(TextSlice.read(path: url.path, page: 3, maxChars: 80))
        XCTAssertEqual(s.unit, "page"); XCTAssertEqual(s.start, 3); XCTAssertEqual(s.end, 3); XCTAssertEqual(s.total, 4)
        XCTAssertTrue(s.text.contains("page 3"))
        XCTAssertEqual(s.next, 4)
        XCTAssertNil(s.cut, "a page that fits is not cut")
        let cut = try slice(TextSlice.read(path: url.path, page: 3, maxChars: 20))
        XCTAssertEqual(cut.text.count, 20)
        XCTAssertEqual(cut.cut?.length, s.text.count, "a page cut at the cap says how long it is")
        guard case .unreadable(let why) = TextSlice.read(path: url.path, page: 5, maxChars: 80) else { return XCTFail("page 5 of 4 was read") }
        XCTAssertTrue(why.contains("past the end"), why)
        // Each page starts where the running count says: the same number `text.count` gave.
        guard case .pagedText(let text, let starts)? = try? FileExtractor.extract(url) else { return XCTFail("not paged text") }
        XCTAssertEqual(starts.count, 4)
        let doc = try XCTUnwrap(PDFDocument(url: url))
        for (i, start) in starts.enumerated() {
            let page = doc.page(at: i)?.string ?? ""
            XCTAssertTrue(String(text.dropFirst(start)).hasPrefix(page), "page \(i + 1) starts at \(start)")
        }

        let scan = dir.appendingPathComponent("scan.pdf")
        let c2 = CGContext(scan as CFURL, mediaBox: &box, nil)!
        c2.beginPDFPage(nil); c2.setFillColor(gray: 0.2, alpha: 1); c2.fill(CGRect(x: 50, y: 50, width: 200, height: 100)); c2.endPDFPage()
        c2.closePDF()
        guard case .scanned(let n) = TextSlice.read(path: scan.path, maxChars: 100) else { return XCTFail("a scan read as text") }
        XCTAssertEqual(n, 1)
    }

    // MARK: - An exact phrase (search_inline's `exact`)

    private func matches(_ f: TextSlice.Found, file: StaticString = #filePath, line: UInt = #line) throws -> ([TextSlice.Match], Int) {
        guard case .matches(let ms, let total, _) = f else { XCTFail("no matches outcome: \(f)", file: file, line: line); throw XCTSkip() }
        return (ms, total)
    }

    /// Any case, any spacing between the words - a phrase broken across a line is still one phrase -
    /// located by the file's own line, every match counted and the first kept.
    func testAPhraseInATextFileAcrossALineBreak() throws {
        let url = dir.appendingPathComponent("notes.md")
        var lines = (1 ... 300).map { "Line \($0) says nothing in particular." }
        lines[120] = "The tenant pays a Security"
        lines[121] = "Deposit of 4,700 dollars before moving in."
        lines[250] = "A second security deposit clause, for the garage."
        try lines.joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let (ms, total) = try matches(TextSlice.find("security   deposit", path: url.path, keep: 1))
        XCTAssertEqual(total, 2)
        XCTAssertEqual(ms.count, 1, "only the first is kept")
        XCTAssertEqual(ms[0].locator, "Line 121")
        XCTAssertTrue(ms[0].context.contains("Security Deposit of 4,700"), ms[0].context)
        let (none, zero) = try matches(TextSlice.find("security bond", path: url.path, keep: 5))
        XCTAssertEqual(zero, 0); XCTAssertTrue(none.isEmpty)
    }

    func testAPhraseInAPDFByPageAndInAConvertedDocumentByCharacter() throws {
        let url = dir.appendingPathComponent("lease.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let ctx = CGContext(url as CFURL, mediaBox: &box, nil)!
        let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
        for p in 1 ... 4 {
            ctx.beginPDFPage(nil)
            let lines = p == 3 ? ["Clause 9. The landlord returns the", "security deposit within thirty days."]
                               : ["Page \(p) of the lease covers ordinary matters at some length."]
            for (k, text) in lines.enumerated() {
                let l = CTLineCreateWithAttributedString(NSAttributedString(string: text, attributes: [.init(kCTFontAttributeName as String): font]))
                ctx.textPosition = CGPoint(x: 20, y: 700 - CGFloat(k) * 14); CTLineDraw(l, ctx)
            }
            ctx.endPDFPage()
        }
        ctx.closePDF()
        let (ms, total) = try matches(TextSlice.find("returns the security deposit", path: url.path, keep: 5))
        XCTAssertEqual(total, 1); XCTAssertEqual(ms.first?.locator, "Page 3")

        let rtf = dir.appendingPathComponent("memo.rtf")
        let body = String(repeating: "Ordinary words fill the memo here. ", count: 40) + "Invoice INV-2041 remains unpaid."
        let attr = NSAttributedString(string: body)
        try attr.data(from: NSRange(location: 0, length: attr.length),
                      documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: rtf)
        let (rm, rt) = try matches(TextSlice.find("inv-2041", path: rtf.path, keep: 5))
        XCTAssertEqual(rt, 1)
        let offset = try XCTUnwrap(Int(rm.first?.locator.replacingOccurrences(of: "character ", with: "") ?? ""))
        guard case .text(let s) = TextSlice.read(path: rtf.path, offset: offset, maxChars: 8) else { return XCTFail("read at the offset") }
        XCTAssertEqual(s.text, "INV-2041", "the offset is the one read_file reads from")
    }

    /// No spaces to split on: the phrase is matched as written. And a long data file is searched as
    /// far as the index reads it - its 2 MB cut - not past.
    func testAChinesePhraseAndTheCutOfALongDataFile() throws {
        let zh = dir.appendingPathComponent("纪要.txt")
        try (String(repeating: "会议讨论了预算。", count: 50) + "数据检索系统的设计与实现。").write(to: zh, atomically: true, encoding: .utf8)
        XCTAssertEqual(try matches(TextSlice.find("检索系统", path: zh.path, keep: 5)).1, 1)

        let log = dir.appendingPathComponent("agent.log")
        var rows = (0 ..< 60_000).map { "\($0) step ok, nothing to report today" }
        rows[100] = "NEEDLE-BEFORE-THE-CUT"
        let text = rows.joined(separator: "\n") + "\nNEEDLE-PAST-THE-CUT\n"
        try text.write(to: log, atomically: true, encoding: .utf8)
        XCTAssertGreaterThan(text.utf8.count, FileExtractor.maxTextBytes)
        XCTAssertEqual(try matches(TextSlice.find("needle-past-the-cut", path: log.path, keep: 5)).1, 0, "past the cut the index never read")
        let (before, n) = try matches(TextSlice.find("needle-before-the-cut", path: log.path, keep: 5))
        XCTAssertEqual(n, 1); XCTAssertEqual(before.first?.locator, "Line 101")
    }

    func testAPhraseIsNotLookedForInScansOrMedia() throws {
        let scan = dir.appendingPathComponent("scan.pdf")
        var box = CGRect(x: 0, y: 0, width: 612, height: 792)
        let c = CGContext(scan as CFURL, mediaBox: &box, nil)!
        c.beginPDFPage(nil); c.setFillColor(gray: 0.2, alpha: 1); c.fill(CGRect(x: 50, y: 50, width: 200, height: 100)); c.endPDFPage()
        c.closePDF()
        guard case .scanned = TextSlice.find("anything", path: scan.path, keep: 5) else { return XCTFail("a scan was searched") }
        guard case .media = TextSlice.find("anything", path: dir.appendingPathComponent("x.mp3").path, keep: 5) else { return XCTFail("audio was searched") }
    }

    /// A line longer than the cap is said cut, with the offset that reads on; never a silent
    /// 200 characters of an 6,000-character line with `next` on the line after it.
    func testALineLongerThanTheCapIsSaidCut() throws {
        let url = dir.appendingPathComponent("min.js")
        let long = (0 ..< 1000).map { "token\($0)" }.joined(separator: ";")
        try ["first line", long, "third line"].joined(separator: "\n").write(to: url, atomically: true, encoding: .utf8)
        let s = try slice(TextSlice.read(path: url.path, line: 2, maxChars: 200))
        XCTAssertEqual(s.text, String(long.prefix(200)))
        XCTAssertEqual(s.next, 3)
        XCTAssertEqual(s.cut?.length, long.count)
        let resume = try XCTUnwrap(s.cut?.resume)
        XCTAssertEqual(resume, "first line".count + 1 + 200)
        let rest = try slice(TextSlice.read(path: url.path, offset: resume, maxChars: 300))
        XCTAssertEqual(rest.text, String(long.dropFirst(200).prefix(300)), "the offset goes on from the cut")
        // A slice of whole lines is not a cut.
        XCTAssertNil(try slice(TextSlice.read(path: url.path, line: 1, maxChars: 10)).cut)
        // The caller that did not choose a cap gets the line whole.
        let whole = try slice(TextSlice.read(path: url.path, line: 2, maxChars: 200, wholeUnitUpTo: 20000))
        XCTAssertEqual(whole.text, long)
        XCTAssertNil(whole.cut)
        XCTAssertEqual(whole.next, 3)
    }

    /// The same file is extracted once while it does not change, and again when it does.
    func testAnUnchangedFileIsReadOnce() throws {
        let url = dir.appendingPathComponent("memo.rtf")
        func write(_ body: String) throws {
            let attr = NSAttributedString(string: body)
            try attr.data(from: NSRange(location: 0, length: attr.length),
                          documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]).write(to: url)
        }
        try write("The first version of the memo.")
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertTrue(try slice(TextSlice.read(path: url.path, offset: 0, maxChars: 100)).text.contains("first version"))
        let modified = (attrs[.modificationDate] as! Date).timeIntervalSince1970, size = attrs[.size] as! Int
        guard case .text(let kept)? = TextSlice.recentReads.get(url.path, modified: modified, size: size) else { return XCTFail("not kept") }
        XCTAssertTrue(kept.text.contains("first version"))
        try write("A second and longer version of the memo, saved over the first.")
        XCTAssertTrue(try slice(TextSlice.read(path: url.path, offset: 0, maxChars: 100)).text.contains("second and longer"), "a changed file is read again")
    }

    /// A PDF's pages and a text file's lines are worked out once while the file does not change:
    /// the same answers on a second read, by page and by character both, and new ones after a save.
    func testPagesAndLinesAreKeptBetweenReads() throws {
        let pdf = dir.appendingPathComponent("kept.pdf")
        func writePDF(_ word: String) {
            var box = CGRect(x: 0, y: 0, width: 612, height: 792)
            let ctx = CGContext(pdf as CFURL, mediaBox: &box, nil)!
            let font = CTFontCreateWithName("Helvetica" as CFString, 10, nil)
            for p in 1 ... 3 {
                ctx.beginPDFPage(nil)
                let l = CTLineCreateWithAttributedString(NSAttributedString(string: "The \(word) edition, page \(p), with enough words to count as text.",
                                                                            attributes: [.init(kCTFontAttributeName as String): font]))
                ctx.textPosition = CGPoint(x: 20, y: 700); CTLineDraw(l, ctx)
                ctx.endPDFPage()
            }
            ctx.closePDF()
        }
        writePDF("first")
        let once = try slice(TextSlice.read(path: pdf.path, page: 2, maxChars: 80))
        let again = try slice(TextSlice.read(path: pdf.path, page: 2, maxChars: 80))
        XCTAssertEqual(once.text, again.text); XCTAssertEqual(again.total, 3); XCTAssertEqual(again.next, 3)
        XCTAssertTrue(again.text.contains("first edition, page 2"))
        // By character, the same file's whole text; then by page again.
        XCTAssertTrue(try slice(TextSlice.read(path: pdf.path, offset: 0, maxChars: 400)).text.contains("first edition, page 1"))
        XCTAssertTrue(try slice(TextSlice.read(path: pdf.path, page: 3, maxChars: 80)).text.contains("page 3"))
        writePDF("second and longer")
        XCTAssertTrue(try slice(TextSlice.read(path: pdf.path, page: 2, maxChars: 80)).text.contains("second and longer edition, page 2"),
                      "a changed PDF is read again")

        let log = dir.appendingPathComponent("kept.log")
        try (1 ... 300).map { "entry \($0)" }.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let a = try slice(TextSlice.read(path: log.path, line: 120, maxChars: 40))
        let b = try slice(TextSlice.read(path: log.path, line: 120, maxChars: 40))
        XCTAssertEqual(a.text, b.text); XCTAssertEqual(b.start, 120); XCTAssertEqual(b.total, 300)
        XCTAssertTrue(b.text.hasPrefix("entry 120"))
        XCTAssertEqual(try slice(TextSlice.read(path: log.path, line: 121, maxChars: 40)).text.components(separatedBy: "\n").first, "entry 121")
        try (1 ... 450).map { "record \($0), rewritten" }.joined(separator: "\n").write(to: log, atomically: true, encoding: .utf8)
        let c = try slice(TextSlice.read(path: log.path, line: 120, maxChars: 40))
        XCTAssertEqual(c.total, 450, "a changed file is split again")
        XCTAssertTrue(c.text.hasPrefix("record 120"))
    }

    func testMediaAndMissingFiles() throws {
        guard case .media("image") = TextSlice.read(path: dir.appendingPathComponent("x.png").path, maxChars: 100) else { return XCTFail() }
        guard case .unreadable = TextSlice.read(path: dir.appendingPathComponent("gone.txt").path, maxChars: 100) else { return XCTFail() }
        guard case .unreadable = TextSlice.read(path: dir.appendingPathComponent("x.zzz").path, maxChars: 100) else { return XCTFail() }
    }
}
