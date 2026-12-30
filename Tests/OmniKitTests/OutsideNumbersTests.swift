import XCTest
import AVFoundation
@testable import OmniKit

/// A number from outside (a file's header, a request, another Mac, a field somebody typed into) reaching a
/// conversion that is a trap for it. Each case here took the app with it before 0.25.4 (index.md, "A number from
/// outside"): there is no test of the trap itself, only of the answer that is given in its place.
final class OutsideNumbersTests: XCTestCase {

    func testAWholeNumberOfWhatIsNotOne() {
        XCTAssertEqual(Int(saturating: Double.nan), 0)
        XCTAssertEqual(Int(saturating: Double.infinity), .max)
        XCTAssertEqual(Int(saturating: -Double.infinity), .min)
        XCTAssertEqual(Int(saturating: 1e30), .max)
        XCTAssertEqual(Int(saturating: -1e30), .min)
        XCTAssertEqual(Int(saturating: Double(Int.max)), .max, "2^63 is one past the range, and the nearest Double to its end")
        XCTAssertEqual(Int(saturating: 3.7), 3)
        XCTAssertEqual(Int(saturating: -3.7), -3)
        XCTAssertEqual(Int32(saturating: 3e9), .max)
        XCTAssertEqual(UInt8(saturating: -4.0), 0)
        XCTAssertEqual(UInt8(saturating: Float(255.9)), 255)
        XCTAssertEqual(Int(saturating: CGFloat(1e23)), .max)
        XCTAssertEqual(Int(saturating: Float.nan), 0)
        for x in [0.0, 1, -1, 12_345.678, 9e15, -9e15] { XCTAssertEqual(Int(saturating: x), Int(x)) }
    }

    /// A page 3,000 times as long as it is wide rounded to no height at all, and the resample divided by it.
    func testAStripIsReadAtOnePixelNotAtNone() {
        for (w, h) in [(6000, 2), (2, 6000), (5000, 1), (1, 1), (2049, 1)] {
            let page = OCRImage(width: w, height: h, rgb: [UInt8](repeating: 200, count: w * h * 3))
            let fitted = OCRPreprocess.contain(page, size: 1024)
            XCTAssertGreaterThanOrEqual(min(fitted.width, fitted.height), 1, "\(w)x\(h)")
            XCTAssertEqual(max(fitted.width, fitted.height), 1024, "\(w)x\(h)")
            let padded = OCRPreprocess.padSquare(page, size: 1024)
            XCTAssertEqual([padded.width, padded.height], [1024, 1024], "\(w)x\(h)")
        }
        // What fitted before fits as it did: 100 x 50 to 1024 x 512.
        let plain = OCRPreprocess.contain(OCRImage(width: 100, height: 50, rgb: [UInt8](repeating: 9, count: 15_000)), size: 1024)
        XCTAssertEqual([plain.width, plain.height], [1024, 512])
    }

    /// A style below zero, a column past every sheet's, a row at the end of the integers with one after it.
    func testAWorkbookWhoseReferencesAreNoSheets() throws {
        let ss = #"xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main" xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships""#
        let rels = #"<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">"#
        let book = Self.zip([
            ("xl/workbook.xml", "<workbook \(ss)><sheets><sheet name=\"Odd\" sheetId=\"1\" r:id=\"rId1\"/></sheets></workbook>"),
            ("xl/_rels/workbook.xml.rels", rels + #"<Relationship Id="rId1" Type="x/worksheet" Target="worksheets/sheet1.xml"/></Relationships>"#),
            ("xl/styles.xml", "<styleSheet \(ss)><cellXfs><xf numFmtId=\"0\"/><xf numFmtId=\"14\"/></cellXfs></styleSheet>"),
            ("xl/worksheets/sheet1.xml", "<worksheet \(ss)><sheetData>"
                + "<row r=\"1\"><c r=\"A1\" s=\"-1\"><v>44927</v></c><c r=\"B1\" s=\"1\"><v>44927</v></c><c r=\"C1\" s=\"99\"><v>3</v></c></row>"
                + "<row r=\"2\"><c r=\"ZZZZZZZZZZZZZZZZZZZZZZZZ2\"><v>5</v></c><c><v>6</v></c></row>"
                + "<row r=\"9223372036854775807\"><c><v>7</v></c></row>"
                + "<row><c><v>8</v></c></row>"
                + "<row r=\"-4\"><c><v>9</v></c></row>"
                + "</sheetData></worksheet>"),
        ])
        let pages = try XCTUnwrap(OfficeDocument.sheets(book, maxBytes: 1 << 20))
        let cells = pages[0].rows.map { r in r.cells.map { "\(r.row):\($0.column):\($0.value)" } }
        // A reference that is no sheet's is not taken: the cell and the row are the next ones, as with none.
        XCTAssertEqual(cells, [["1:1:44927", "1:2:2023-01-01", "1:3:3"], ["2:1:5", "2:2:6"], ["3:1:7"], ["4:1:8"], ["5:1:9"]])
        XCTAssertEqual(OfficeDocument.SheetCells.column("BC12"), 55)
        XCTAssertEqual(OfficeDocument.SheetCells.column("XFD1"), 16_384)
        XCTAssertEqual(OfficeDocument.SheetCells.column(String(repeating: "Z", count: 40) + "1"), 0)
    }

    func testAScreenshotThatStatesNoDensity() {
        let none = ScreenText.readSide(width: 1920, height: 1080, dpi: nil)
        for dpi in [Double.nan, .infinity, -.infinity, 0, -72] {
            XCTAssertEqual(ScreenText.readSide(width: 1920, height: 1080, dpi: dpi), none, "\(dpi)")
        }
        XCTAssertEqual(ScreenText.readSide(width: 2880, height: 1800, dpi: 144), ScreenText.readSide(width: 1440, height: 900, dpi: 72))
    }

    /// A CAF's rate is a float in its header. At 0.01 Hz a segment was no frame long, and the file's frames were
    /// divided by none.
    func testASoundFileAtARateNoSoundHas() throws {
        func caf(_ rate: Double) throws -> URL {
            func be<T: FixedWidthInteger>(_ v: T) -> [UInt8] { withUnsafeBytes(of: v.bigEndian, Array.init) }
            let desc = be(rate.bitPattern) + Array("lpcm".utf8) + be(UInt32(0)) + be(UInt32(2)) + be(UInt32(1)) + be(UInt32(1)) + be(UInt32(16))
            let data = be(UInt32(0)) + [UInt8](repeating: 0, count: 8000)
            let bytes = Array("caff".utf8) + be(UInt16(1)) + be(UInt16(0)) + Array("desc".utf8) + be(Int64(desc.count)) + desc
                + Array("data".utf8) + be(Int64(data.count)) + data
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("rate-\(UUID().uuidString).caf")
            try Data(bytes).write(to: url)
            addTeardownBlock { try? FileManager.default.removeItem(at: url) }
            return url
        }
        // The control: the same file at a rate sound has is read, so a nil below is the rate's.
        let plain = try caf(8000)
        XCTAssertNotNil(try? AVAudioFile(forReading: plain), "the file as written here is not one AVAudioFile opens")
        XCTAssertEqual(OmniAudioPreprocess.AudioSegmentReader(url: plain)?.segmentCount, 1)
        // AVAudioFile opens this one too and says 0.01.
        let slow = try caf(0.01)
        XCTAssertEqual((try? AVAudioFile(forReading: slow))?.processingFormat.sampleRate, 0.01)
        XCTAssertNil(OmniAudioPreprocess.AudioSegmentReader(url: slow))
    }

    /// What a view holds of the map before, by place and by row, is not the next map's.
    func testADetailOfTheMapBefore() {
        var s: UInt64 = 3
        func r() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(s >> 40) / Float(1 << 24) - 0.5 }
        let small = FolderMap.make((0 ..< 12).map { ProjectionPoint(position: SIMD2(r(), r()) * 20, path: "/m/\($0).png", kind: "image") }, vectors: [], dim: 0, words: nil)
        XCTAssertEqual(small.positions.count, 12)
        XCTAssertTrue(small.places.isEmpty)
        var held = FolderMap.Detail()
        held.names = [0, 3, 41]; held.pictures = [2, 11, 12, 3999]; held.near = true
        let fits = held.fitting(small)
        XCTAssertEqual(fits.names, [])
        XCTAssertEqual(fits.pictures, [2, 11])
        XCTAssertTrue(fits.near)
        var own = FolderMap.Detail()
        own.pictures = [0, 11]
        XCTAssertEqual(own.fitting(small), own)
    }

    /// A zip of stored entries.
    private static func zip(_ files: [(String, String)]) -> Data {
        func le16(_ v: Int) -> [UInt8] { [UInt8(v & 0xFF), UInt8(v >> 8 & 0xFF)] }
        func le32(_ v: Int) -> [UInt8] { le16(v & 0xFFFF) + le16(v >> 16 & 0xFFFF) }
        var body: [UInt8] = [], central: [UInt8] = []
        for (name, text) in files {
            let n = Array(name.utf8), d = Array(text.utf8), offset = body.count
            body += le32(0x0403_4B50) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
                + le32(d.count) + le32(d.count) + le16(n.count) + le16(0) + n + d
            central += le32(0x0201_4B50) + le16(20) + le16(20) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
                + le32(d.count) + le32(d.count) + le16(n.count) + le16(0) + le16(0) + le16(0) + le16(0) + le32(0)
                + le32(offset) + n
        }
        let eocd = le32(0x0605_4B50) + le16(0) + le16(0) + le16(files.count) + le16(files.count)
            + le32(central.count) + le32(body.count) + le16(0)
        return Data(body + central + eocd)
    }
}
