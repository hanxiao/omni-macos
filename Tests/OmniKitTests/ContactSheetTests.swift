import XCTest
import CoreText
import CoreGraphics
@testable import OmniKit

/// The sheet a search of pictures answers with: where its tiles go, and that each picture is
/// drawn in its own, under its number.
final class ContactSheetTests: XCTestCase {
    private func tiles(_ shapes: [(Int, Int)]) -> [ContactSheet.Tile] {
        shapes.enumerated().map { ContactSheet.Tile(number: $0.offset + 1, width: $0.element.0, height: $0.element.1, name: "IMG_\($0.offset).heic", detail: "2026-11-30") }
    }

    /// A mix as an answer has it: screens, photos held upright and on their side, a panorama, a
    /// scrolled page, one of no known size.
    private func mixed(_ n: Int) -> [ContactSheet.Tile] {
        let kinds = [(1920, 1080), (4032, 3024), (3024, 4032), (512, 512), (6000, 1500), (1170, 6000), (0, 0), (2560, 1440)]
        return tiles((0 ..< n).map { kinds[($0 * 5 + $0 / 3) % kinds.count] })
    }

    func testEveryTileIsOnASheetAndNoneOverAnother() {
        for n in [1, 2, 3, 5, 10, 24, 37, 50] {
            let set = mixed(n)
            let sheets = ContactSheet.sheets(set)
            // Every tile once, in its order, a sheet's tiles one stretch of them.
            XCTAssertEqual(sheets.flatMap { Array($0.tiles) }, Array(0 ..< n), "\(n) pictures")
            for sheet in sheets {
                let layout = sheet.layout
                XCTAssertEqual(layout.frames.count, sheet.tiles.count)
                XCTAssertEqual(layout.width, ContactSheet.width)
                XCTAssertLessThanOrEqual(layout.height, ContactSheet.width, "\(n) pictures: no taller than wide")
                XCTAssertLessThanOrEqual(layout.columns, ContactSheet.mostColumns)
                let whole = CGRect(x: 0, y: 0, width: layout.width, height: layout.height)
                // A tile is its label, as wide as its column, and the picture under it.
                let label = CGFloat(layout.labelHeight)
                XCTAssertGreaterThan(label, 0)
                let boxes = layout.frames.map { CGRect(x: $0.minX, y: $0.minY - label, width: CGFloat(layout.tileWidth), height: $0.height + label) }
                for (i, box) in boxes.enumerated() {
                    XCTAssertTrue(whole.contains(box), "\(n) pictures: tile \(i + 1) is on the sheet")
                    XCTAssertEqual(Int(layout.frames[i].width), layout.tileWidth, "a picture with pixels enough is as wide as its column")
                    let shape = layout.frames[i].height / layout.frames[i].width
                    XCTAssertGreaterThanOrEqual(shape, 0.24); XCTAssertLessThanOrEqual(shape, 1.51)
                    for j in boxes.indices where j < i { XCTAssertFalse(box.intersects(boxes[j]), "\(n) pictures: tiles \(j + 1) and \(i + 1)") }
                }
            }
        }
    }

    /// The tiles are as large as the sheet allows: one column fewer would not fit.
    func testAsFewColumnsAsFit() {
        XCTAssertEqual(ContactSheet.layout(tiles([(1920, 1080), (1920, 1080)])).columns, 2)
        XCTAssertEqual(ContactSheet.layout(tiles(Array(repeating: (1920, 1080), count: 4))).columns, 2)
        for n in [9, 12, 20] {
            let set = tiles(Array(repeating: (512, 512), count: n))
            let layout = ContactSheet.layout(set)
            XCTAssertGreaterThan(layout.columns, 2)
            XCTAssertLessThanOrEqual(layout.height, ContactSheet.width)
            // The same pictures a column narrower, laid out with no limit, are taller than the sheet may be.
            let rows = Int((Double(n) / Double(layout.columns - 1)).rounded(.up))
            let wider = (ContactSheet.width - layout.columns * ContactSheet.gap) / (layout.columns - 1)
            XCTAssertGreaterThan(rows * (wider + ContactSheet.labelHeight(tileWidth: wider) + ContactSheet.gap), ContactSheet.width, "\(n) pictures")
        }
    }

    /// Pictures of one shape are numbered along the rows.
    func testNumbersRunAlongTheRowsAndThenDown() {
        let layout = ContactSheet.layout(tiles(Array(repeating: (512, 512), count: 12)))
        for (i, f) in layout.frames.enumerated() {
            XCTAssertEqual(Int(f.minX), ContactSheet.gap + (i % layout.columns) * (layout.tileWidth + ContactSheet.gap), "tile \(i + 1)")
            if i >= layout.columns { XCTAssertGreaterThan(f.minY, layout.frames[i - layout.columns].maxY) }
        }
    }

    /// WHAT FIVE COLUMNS CANNOT HOLD GOES ON THE NEXT SHEET, as many on one as on the next: no
    /// tile is narrower than 304 however many pictures there are, and no sheet is added that the
    /// pictures do not need.
    func testMoreThanASheetHoldsGoesOnSeveral() {
        // Thirty squares: twenty to a sheet (four rows of five), so two sheets of fifteen.
        let thirty = ContactSheet.sheets(tiles(Array(repeating: (512, 512), count: 30)))
        XCTAssertEqual(thirty.map(\.tiles), [0 ..< 15, 15 ..< 30])
        XCTAssertEqual(thirty.map(\.layout.columns), [5, 5])
        XCTAssertGreaterThan(ContactSheet.layout(tiles(Array(repeating: (512, 512), count: 30))).height, ContactSheet.width, "one sheet would not hold them")
        // Twenty fit one, and stay on one.
        XCTAssertEqual(ContactSheet.sheets(tiles(Array(repeating: (512, 512), count: 20))).count, 1)
        // Fifty pages as tall as a phone's scrolled screen, the tallest tiles there are: three
        // rows of five to a sheet, so four sheets, and never more for fifty pictures.
        let fifty = ContactSheet.sheets(tiles(Array(repeating: (1170, 6000), count: 50)))
        XCTAssertEqual(fifty.map(\.tiles.count), [13, 13, 12, 12])
        for sheet in fifty {
            XCTAssertLessThanOrEqual(sheet.layout.height, ContactSheet.width)
            XCTAssertEqual(sheet.layout.tileWidth, 304)
        }
        // Thirty screens are short enough for one.
        XCTAssertEqual(ContactSheet.sheets(tiles(Array(repeating: (1920, 1080), count: 30))).count, 1)
    }

    /// A PICTURE OF A FEW DOZEN PIXELS IS NOT DRAWN ACROSS A COLUMN: at no more than twice its own
    /// pixels, its tile as short as that leaves it and its label still as wide as the column.
    func testASmallPictureIsDrawnAtNoMoreThanTwiceItsPixels() throws {
        func tile(_ n: Int, _ w: Int, _ h: Int) -> ContactSheet.Tile { .init(number: n, width: w, height: h, ownWidth: w, name: "picture \(n).png") }
        let set = [tile(1, 4032, 3024), tile(2, 52, 36), tile(3, 72, 72), tile(4, 128, 32), tile(5, 1920, 1080), tile(6, 168, 2400)]
        let layout = ContactSheet.layout(set)
        XCTAssertEqual(layout.frames.map { Int($0.width) }, [layout.tileWidth, 104, 144, 256, layout.tileWidth, 336])
        XCTAssertEqual(layout.frames.map { Int($0.height) }[1 ... 3], [72, 144, 64], "each its own shape, the word mark's four to one")
        XCTAssertEqual(Int(layout.frames[5].height), 504, "a long page: one and a half times as tall as wide")
        // A part of a picture is that many of its pixels.
        let part = ContactSheet.Tile(number: 1, width: 300, height: 300, ownWidth: 300, content: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        XCTAssertEqual(part.widest, 300)
        // Nothing but small ones: a row of them, not two columns of white with a mark at the head of each.
        let marks = ContactSheet.layout((1 ... 6).map { tile($0, 52, 36) })
        XCTAssertEqual(marks.columns, ContactSheet.mostColumns)
        XCTAssertEqual(marks.frames.prefix(5).map { Int($0.minX) }, (0 ..< 5).map { ContactSheet.gap + $0 * (marks.tileWidth + ContactSheet.gap) }, "the first row along, before any is under another")
        XCTAssertEqual(Int(marks.frames[5].minX), ContactSheet.gap)
        XCTAssertEqual(marks.height, ContactSheet.gap + 2 * (marks.labelHeight + 72 + ContactSheet.gap), "two rows of marks, each as tall as its mark")
        // The label is the column's: the name is written past a picture 104 pixels wide.
        let sheet = try XCTUnwrap(ContactSheet.render(set, layout: layout) { _ in nil })
        let bytes = try samples(sheet)
        let f = layout.frames[1], y = Int(f.minY) - layout.labelHeight / 2
        XCTAssertTrue((Int(f.maxX) + 8 ..< Int(f.minX) + layout.tileWidth).contains { bytes[(y * sheet.width + $0) * 4] < 120 }, "the name runs on past the picture")
        // No size known (a PDF's page, drawn at any size): the column's width.
        XCTAssertEqual(Int(ContactSheet.layout([.init(number: 1, width: 52, height: 36), .init(number: 2, width: 52, height: 36)]).frames[0].width), 772)
    }

    // MARK: Which results

    private func hit(_ path: String, _ kind: FileKind) -> SearchHit {
        SearchHit(path: path, score: 0.5, snippet: "", kind: kind.rawValue, chunkIndex: 0, modified: 0)
    }

    /// Not asked either way: the sheet comes by itself when half the results or more are
    /// pictures. Asked for: the pictures among the results, at their own places. Refused: never.
    /// And one picture is not a sheet.
    func testWhichResultsGoOnTheSheet() {
        let pictures = [hit("/a.heic", .image), hit("/b.pdf", .scan), hit("/c.png", .image)]
        let half = [hit("/a.heic", .image), hit("/notes.md", .text), hit("/c.png", .image), hit("/talk.m4a", .audio)]
        let few = [hit("/a.heic", .image), hit("/notes.md", .text), hit("/c.png", .image), hit("/talk.m4a", .audio), hit("/log.jsonl", .text)]
        XCTAssertEqual(ContactSheet.plan(pictures, wanted: nil).onSheet, [0, 1, 2])
        XCTAssertTrue(ContactSheet.plan(pictures, wanted: nil).pictures)
        // Seven pictures and three chat logs: a search for a picture by someone who gave no kind.
        let receipts = (0 ..< 10).map { [2, 5, 8].contains($0) ? hit("/chat \($0).jsonl", .text) : hit("/\($0).png", .image) }
        XCTAssertEqual(ContactSheet.plan(receipts, wanted: nil).onSheet, [0, 1, 3, 4, 6, 7, 9])
        XCTAssertEqual(ContactSheet.plan(half, wanted: nil).onSheet, [0, 2], "half of them")
        XCTAssertEqual(ContactSheet.plan(few, wanted: nil).onSheet, [], "two of five: a search of documents")
        XCTAssertFalse(ContactSheet.plan(few, wanted: nil).pictures)
        XCTAssertEqual(ContactSheet.plan(few, wanted: true).onSheet, [0, 2])
        XCTAssertEqual(ContactSheet.plan(pictures, wanted: false).onSheet, [])
        XCTAssertFalse(ContactSheet.plan(pictures, wanted: false).pictures)
        XCTAssertFalse(ContactSheet.plan(receipts, wanted: false).pictures)
        let one = ContactSheet.plan([hit("/a.heic", .image)], wanted: nil)
        XCTAssertTrue(one.pictures); XCTAssertEqual(one.onSheet, [])
        XCTAssertFalse(ContactSheet.plan([], wanted: nil).pictures)
        XCTAssertFalse(ContactSheet.plan([hit("/notes.md", .text), hit("/log.txt", .text)], wanted: nil).pictures)
        // A screenshot found by its text is a picture still; a deck found by a slide's picture is a document.
        XCTAssertTrue(ContactSheet.isPicture(hit("/shot.png", .text)))
        XCTAssertFalse(ContactSheet.isPicture(hit("/deck.pptx", .scan)))
    }

    // MARK: What a picture shows

    /// A picture drawn by `draw` into sRGB, its top left at the top left.
    private func picture(_ width: Int, _ height: Int, _ draw: (CGContext) -> Void) -> CGImage {
        let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        cg.translateBy(x: 0, y: CGFloat(height)); cg.scaleBy(x: 1, y: -1)
        draw(cg)
        return cg.makeImage()!
    }
    private func fill(_ cg: CGContext, _ white: CGFloat, _ rect: CGRect) {
        cg.setFillColor(CGColor(srgbRed: white, green: white, blue: white, alpha: 1)); cg.fill(rect)
    }
    /// Bars of ink where lines of text would be.
    private func lines(_ cg: CGContext, in rect: CGRect) {
        var y = rect.minY
        while y + 10 <= rect.maxY { fill(cg, 0.1, CGRect(x: rect.minX, y: y, width: rect.width * (0.6 + 0.4 * CGFloat(Int(y) % 3) / 2), height: 10)); y += 22 }
    }
    /// Something everywhere: no row and no column of it is one colour.
    private func busy(_ cg: CGContext, in rect: CGRect) {
        var seed: UInt64 = 99
        var y = rect.minY
        while y < rect.maxY {
            var x = rect.minX
            while x < rect.maxX {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                fill(cg, CGFloat(seed >> 40 & 255) / 255, CGRect(x: x, y: y, width: 16, height: 16)); x += 16
            }
            y += 16
        }
    }

    /// A window in the middle of an empty desktop, a few lines at the top of its empty page: what
    /// is shown is the lines, not the desktop, not the window's blank page.
    func testAWindowOnAnEmptyDesktopIsCutToItsLines() {
        let text = CGRect(x: 240, y: 180, width: 360, height: 90)
        let image = picture(1280, 800) { cg in
            self.fill(cg, 0.88, CGRect(x: 0, y: 0, width: 1280, height: 800))
            self.fill(cg, 1, CGRect(x: 160, y: 100, width: 960, height: 600))
            self.lines(cg, in: text)
        }
        let found = self.found(in: image)
        XCTAssertTrue(found.insetBy(dx: -6, dy: -6).contains(text), "the lines are all in it: \(found)")
        XCTAssertLessThan(found.width, 520, "the desktop and the blank page beside them are not")
        XCTAssertLessThan(found.height, 260)
    }

    /// Where a picture's content was found, in its own pixels.
    private func found(in image: CGImage) -> CGRect {
        let box = ContactSheet.content(of: image), w = CGFloat(image.width), h = CGFloat(image.height)
        return CGRect(x: box.minX * w, y: box.minY * h, width: box.width * w, height: box.height * h)
    }

    /// A full screen: a menu bar across its top (its menus at the left, its clock at the far
    /// right), a dim list down its left side, code in its left half and upper half, and nothing
    /// else. The clock does not keep the empty right half, and the list's first letters stay.
    func testAScreenUnderAMenuBarLosesItsEmptyHalf() {
        let code = "let found = self.found(in: image), box = ContactSheet.content(of: image), w = CGFloat(image.width), h = CGFloat(image.height)"
        var longest: CGFloat = 0
        let image = picture(1920, 1080) { cg in
            self.fill(cg, 0.11, CGRect(x: 0, y: 0, width: 1920, height: 1080))
            _ = self.write(cg, "Editor   File   Edit   View   Navigate   Product   Window   Help", at: CGPoint(x: 30, y: 17), size: 13, white: 0.85)
            _ = self.write(cg, "Tue 10 Nov 16:06", at: CGPoint(x: 1780, y: 17), size: 13, white: 0.85)
            for i in 0 ..< 12 { _ = self.write(cg, ["AppModel", "Sidebar", "ContentView", "Indexer"][i % 4] + ".swift", at: CGPoint(x: 24, y: 80 + i * 22), size: 12, white: 0.45) }
            for i in 0 ..< 24 {
                longest = max(longest, self.write(cg, String(code.prefix(30 + (i * 37) % 90)), at: CGPoint(x: 250, y: 70 + i * 20), size: 13, white: 0.8))
            }
        }
        let found = self.found(in: image)
        XCTAssertLessThan(found.minX, 26, "the list's first letters: \(found)")
        XCTAssertGreaterThan(found.maxX, longest - 8, "the longest line of code, to its end at \(longest)")
        XCTAssertLessThan(found.maxX, longest + 200, "not the empty half, whatever the clock")
        XCTAssertLessThan(found.maxY, 640)
    }

    /// Real letters (bars of ink are not text: nothing changes along a bar). Returns where the line ends.
    private func write(_ cg: CGContext, _ string: String, at p: CGPoint, size: CGFloat, white: CGFloat) -> CGFloat {
        let font = CTFontCreateUIFontForLanguage(.system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: CGColor(srgbRed: white, green: white, blue: white, alpha: 1)]
        let line = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, string as CFString, attributes as CFDictionary))
        cg.textMatrix = CGAffineTransform(scaleX: 1, y: -1)        // the picture is drawn from its top
        cg.textPosition = p
        CTLineDraw(line, cg)
        return p.x + CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    /// A chart is a thin line and some points on an empty ground: every column of it is nearly
    /// its neighbour again, and none of it is margin.
    func testAChartsLineAndAScatterOfPointsAreNotEatenFromTheirEdges() {
        let line = picture(1200, 800) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1200, height: 800))
            cg.setStrokeColor(CGColor(srgbRed: 0.1, green: 0.3, blue: 0.8, alpha: 1)); cg.setLineWidth(4)
            cg.move(to: CGPoint(x: 120, y: 640))
            for i in 1 ... 24 { cg.addLine(to: CGPoint(x: 120 + i * 40, y: 640 - i * 18 + (i % 3) * 30)) }
            cg.strokePath()
        }
        var found = self.found(in: line)
        XCTAssertLessThan(found.minX, 150, "the line's start: \(found)"); XCTAssertGreaterThan(found.maxX, 1050, "and its end")
        var seed: UInt64 = 7
        func next() -> Int { seed = seed &* 6364136223846793005 &+ 1442695040888963407; return Int(seed >> 33) }
        let points = (0 ..< 60).map { _ in CGPoint(x: 150 + next() % 900, y: 100 + next() % 600) }
        let scatter = picture(1200, 800) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1200, height: 800))
            for p in points { self.fill(cg, 0.1, CGRect(x: p.x - 4, y: p.y - 4, width: 8, height: 8)) }
        }
        found = self.found(in: scatter)
        let kept = points.filter { found.contains($0) }.count
        XCTAssertGreaterThanOrEqual(kept, 57, "nearly every point: \(kept) of 60 in \(found)")
    }

    /// Solid shapes are flat inside, and are not margin for it: a chart's bars (the first the
    /// tallest, nothing before it), and a barcode's stripes beside a few lines.
    func testBarsAndStripesAreNotTakenForAnEmptySurface() {
        let bars = (0 ..< 8).map { CGRect(x: 160 + $0 * 110, y: 100 + $0 * 55, width: 70, height: 560 - $0 * 55) }
        let chart = picture(1200, 800) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1200, height: 800))
            for bar in bars { cg.setFillColor(CGColor(srgbRed: 0.2, green: 0.45, blue: 0.85, alpha: 1)); cg.fill(bar) }
        }
        var found = self.found(in: chart)
        XCTAssertTrue(found.insetBy(dx: -4, dy: -4).contains(bars.reduce(bars[0]) { $0.union($1) }), "every bar: \(found)")
        XCTAssertLessThan(found.width, 1000, "and not the page round them")

        var stripes = CGRect.null
        let label = picture(1200, 600) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1200, height: 600))
            var x = 120, seed: UInt64 = 5
            while x < 520 {
                seed = seed &* 6364136223846793005 &+ 1442695040888963407
                let wide = 6 + Int(seed >> 60)
                let bar = CGRect(x: x, y: 150, width: wide, height: 300)
                self.fill(cg, 0, bar); stripes = stripes.union(bar)
                x += wide + 6 + Int(seed >> 58 & 7)
            }
            for i in 0 ..< 4 { _ = self.write(cg, "Parcel 4471-88 to Lake Pier 4, berth 12", at: CGPoint(x: 620, y: 220 + i * 50), size: 24, white: 0.1) }
        }
        found = self.found(in: label)
        XCTAssertTrue(found.insetBy(dx: -4, dy: -4).contains(stripes), "the stripes: \(found) holds \(stripes)")
        XCTAssertGreaterThan(found.maxX, 1000, "and the lines beside them")
    }

    /// A page: a paragraph at its top, its number at its foot, nothing between. The number does
    /// not keep the empty page. And the paragraph's one longest line keeps its last letters.
    func testAPageNumberDoesNotKeepAnEmptyPageNorALongLineLoseItsEnd() {
        let longest = CGRect(x: 150, y: 260, width: 900, height: 12)
        let image = picture(1240, 1754) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1240, height: 1754))
            for i in 0 ..< 14 { self.fill(cg, 0.1, CGRect(x: 150, y: 160 + i * 25, width: 700 + (i * 53) % 120, height: 12)) }
            self.fill(cg, 0.1, longest)
            self.fill(cg, 0.1, CGRect(x: 610, y: 1660, width: 20, height: 12))                      // the page's number
        }
        let found = self.found(in: image)
        XCTAssertLessThan(found.maxY, 700, "not the empty page: \(found)")
        XCTAssertGreaterThanOrEqual(found.maxX, longest.maxX, "the longest line whole")
        XCTAssertLessThan(found.minX, 150); XCTAssertLessThan(found.minY, 160)
    }

    /// One line over a picture narrower than it (a flyer's sentence over its photograph): the
    /// line's first and last letters are the content's edge, however much else the picture holds.
    func testALineWiderThanWhatIsUnderItKeepsItsEnds() {
        var end: CGFloat = 0
        let image = picture(1240, 1754) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1240, height: 1754))
            end = self.write(cg, "New in store from March. Ask our staff for a free sample.", at: CGPoint(x: 150, y: 200), size: 30, white: 0.1)
            self.busy(cg, in: CGRect(x: 360, y: 500, width: 480, height: 640))
        }
        let found = self.found(in: image)
        XCTAssertLessThanOrEqual(found.minX, 150, "its first letter: \(found)")
        XCTAssertGreaterThanOrEqual(found.maxX, end, "its last, at \(end)")
        XCTAssertLessThan(found.maxY, 1300, "and not the empty foot of the page")
    }

    /// A window on a soft backdrop (a desktop picture that shades from one colour to another):
    /// the backdrop is no one colour, and it is still what is round the window.
    func testAWindowOnASoftBackdropIsCutToTheWindow() {
        let window = CGRect(x: 400, y: 250, width: 1100, height: 600)
        let image = picture(1920, 1080) { cg in
            let colours = [CGColor(srgbRed: 0.1, green: 0.2, blue: 0.5, alpha: 1), CGColor(srgbRed: 0.6, green: 0.3, blue: 0.5, alpha: 1)] as CFArray
            let shade = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB), colors: colours, locations: [0, 1])!
            cg.drawLinearGradient(shade, start: .zero, end: CGPoint(x: 1920, y: 1080), options: [])
            self.fill(cg, 0.97, window)
            self.busy(cg, in: window.insetBy(dx: 40, dy: 40))
        }
        let found = self.found(in: image)
        XCTAssertTrue(found.insetBy(dx: -2, dy: -2).contains(window.insetBy(dx: 40, dy: 40)), "\(found)")
        XCTAssertLessThan(found.width, 1300); XCTAssertLessThan(found.height, 760)
    }

    /// One word in the middle of a page is not a tile of that word: some of the page stays round it.
    func testContentSmallBothWaysKeepsSomeOfThePageRoundIt() {
        let image = picture(1000, 1000) { cg in
            self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1000, height: 1000))
            self.fill(cg, 0.1, CGRect(x: 480, y: 495, width: 40, height: 10))
        }
        let box = ContactSheet.content(of: image)
        XCTAssertEqual(Double(box.width), ContactSheet.leastShare, accuracy: 0.02); XCTAssertEqual(Double(box.height), ContactSheet.leastShare, accuracy: 0.02)
        XCTAssertEqual(Double(box.midX), 0.5, accuracy: 0.02); XCTAssertEqual(Double(box.midY), 0.5, accuracy: 0.02)
    }

    func testAPhotographIsAllContentAndAFlatPictureKeepsItsWhole() {
        let photo = picture(800, 600) { self.busy($0, in: CGRect(x: 0, y: 0, width: 800, height: 600)) }
        let all = ContactSheet.content(of: photo)
        XCTAssertGreaterThan(all.width, 0.97); XCTAssertGreaterThan(all.height, 0.97)
        let flat = picture(800, 600) { self.fill($0, 0.5, CGRect(x: 0, y: 0, width: 800, height: 600)) }
        XCTAssertEqual(ContactSheet.content(of: flat), CGRect(x: 0, y: 0, width: 1, height: 1))
    }

    /// Black bars over and under a picture go; its sides, which have none, stay.
    func testBarsOverAndUnderAPictureAreCut() {
        let image = picture(1600, 900) { cg in
            self.fill(cg, 0, CGRect(x: 0, y: 0, width: 1600, height: 900))
            self.busy(cg, in: CGRect(x: 0, y: 160, width: 1600, height: 576))
        }
        // To within the little that is kept round what is found.
        let box = ContactSheet.content(of: image)
        XCTAssertGreaterThan(box.width, 0.97)
        XCTAssertEqual(box.minY * 900, 160, accuracy: 45)
        XCTAssertEqual(box.maxY * 900, 736, accuracy: 45)
    }

    /// A tile has the shape of what its picture shows, and the part drawn in it is all of that:
    /// widened or deepened with what lies round it, never cut for the shape's sake while the
    /// picture has more to give.
    func testTheTileTakesTheContentsShapeAndShowsAllOfIt() {
        // A square picture whose content is a wide strip near its top.
        let strip = CGRect(x: 0.1, y: 0.1, width: 0.8, height: 0.08)
        let tile = ContactSheet.Tile(number: 1, width: 1000, height: 1000, content: strip)
        let layout = ContactSheet.layout([tile, tile])
        XCTAssertEqual(Double(layout.frames[0].height), Double(layout.tileWidth) * ContactSheet.shortest, accuracy: 1, "a strip: the shortest tile there is")
        let part = ContactSheet.part(of: tile, in: CGSize(width: 1000, height: 1000), tall: ContactSheet.shortest)
        XCTAssertEqual(Double(part.height / part.width), ContactSheet.shortest, accuracy: 0.001)
        XCTAssertTrue(part.insetBy(dx: -0.5, dy: -0.5).contains(CGRect(x: 100, y: 100, width: 800, height: 80)), "all of the strip: \(part)")
        XCTAssertTrue(CGRect(x: 0, y: 0, width: 1000, height: 1000).contains(part))
        // A panorama has no more height to give: its middle. A long page no more width: its top.
        let wide = ContactSheet.part(of: .init(number: 1, width: 6000, height: 1500), in: CGSize(width: 6000, height: 1500), tall: 0.5)   // a tile half as tall as wide
        XCTAssertEqual([wide.minY, wide.height, wide.width, wide.midX], [0, 1500, 3000, 3000])
        let long = ContactSheet.part(of: .init(number: 1, width: 1170, height: 6000), in: CGSize(width: 1170, height: 6000), tall: 1.5)
        XCTAssertEqual([long.minX, long.minY, long.width, long.height], [0, 0, 1170, 1755])
    }

    /// A PICTURE THAT IS A STRIP KEEPS ITS SIDES: a word mark of 128 x 32 was cut to the middle of
    /// its word for a tile a third as tall as wide. Its tile is the strip. Only one thinner than a
    /// sixteenth is cut, at its middle.
    func testAStripIsShownWholeInATileOfItsShape() {
        let mark = ContactSheet.Tile(number: 1, width: 128, height: 32)
        XCTAssertEqual(mark.shape, 0.25)
        XCTAssertEqual(ContactSheet.part(of: mark, in: CGSize(width: 128, height: 32), tall: mark.shape), CGRect(x: 0, y: 0, width: 128, height: 32))
        let panorama = ContactSheet.Tile(number: 2, width: 6000, height: 1500)
        XCTAssertEqual(ContactSheet.part(of: panorama, in: CGSize(width: 6000, height: 1500), tall: panorama.shape), CGRect(x: 0, y: 0, width: 6000, height: 1500))
        // A line at the top of a page still takes the page under it, as far as a third.
        let line = ContactSheet.Tile(number: 3, width: 1000, height: 1400, content: CGRect(x: 0.1, y: 0.05, width: 0.8, height: 0.03))
        XCTAssertEqual(line.shape, ContactSheet.shortest)
        // And a strip whose words are narrower than it is the words, at the strip's height.
        let narrow = ContactSheet.Tile(number: 4, width: 400, height: 100, content: CGRect(x: 0.25, y: 0, width: 0.5, height: 1))
        XCTAssertEqual(narrow.shape, 0.5)
        let rule = ContactSheet.Tile(number: 5, width: 4000, height: 40)
        XCTAssertEqual(rule.shape, ContactSheet.thinnest)
        let shown = ContactSheet.part(of: rule, in: CGSize(width: 4000, height: 40), tall: rule.shape)
        XCTAssertEqual([shown.midX, shown.width, shown.height], [2000, 640, 40])
    }

    /// WHERE THE CONTENT GOES ON PAST THE TILE, THE TILE FADES: under a scrolled page's top, beside
    /// a rule's middle. Margins left out fade nothing, and a picture shown whole has every edge.
    func testACutEdgeFadesAndAWholeOneDoesNot() throws {
        func red(_ image: CGImage, _ x: Int, _ y: Int) throws -> Int {
            let bytes = try samples(image)
            return Int(bytes[(y * image.width + x) * 4])
        }
        let dark = solid(0.2, width: 200, height: 1000)
        let page = ContactSheet.Tile(number: 1, width: 200, height: 1000)
        let cut = try XCTUnwrap(ContactSheet.cut(dark, for: page, frame: CGRect(x: 0, y: 0, width: 300, height: 450)))
        XCTAssertEqual(try red(cut, 150, 10), 51, accuracy: 2, "its top as it is")
        XCTAssertEqual(try red(cut, 150, 400), 51, accuracy: 2)
        XCTAssertGreaterThan(try red(cut, 150, 448), 200, "its foot fades: the page goes on")
        XCTAssertEqual(try red(cut, 2, 200), 51, accuracy: 2, "its sides are its own")
        let rule = ContactSheet.Tile(number: 2, width: 4000, height: 40)
        let ends = try XCTUnwrap(ContactSheet.cut(solid(0.2, width: 4000, height: 40), for: rule, frame: CGRect(x: 0, y: 0, width: 320, height: 20)))
        XCTAssertGreaterThan(try red(ends, 0, 10), 200); XCTAssertGreaterThan(try red(ends, 319, 10), 200)
        XCTAssertEqual(try red(ends, 160, 10), 51, accuracy: 2)
        // Whole: a photograph in a tile of its shape, and a window cut to its content.
        let whole = try XCTUnwrap(ContactSheet.cut(solid(0.2, width: 400, height: 300), for: .init(number: 3, width: 400, height: 300), frame: CGRect(x: 0, y: 0, width: 200, height: 150)))
        for (x, y) in [(1, 1), (198, 1), (1, 148), (198, 148)] { XCTAssertEqual(try red(whole, x, y), 51, accuracy: 2) }
        let window = ContactSheet.Tile(number: 4, width: 400, height: 400, content: CGRect(x: 0.25, y: 0.25, width: 0.5, height: 0.5))
        let inside = try XCTUnwrap(ContactSheet.cut(solid(0.2, width: 400, height: 400), for: window, frame: CGRect(x: 0, y: 0, width: 200, height: 200)))
        for (x, y) in [(1, 1), (198, 1), (1, 198), (198, 198)] { XCTAssertEqual(try red(inside, x, y), 51, accuracy: 2) }
    }

    /// A picture taller than a tile shows is made with the width its tile needs: its long edge is
    /// the side that is cut.
    func testATallPictureIsMadeWideEnoughForItsTile() {
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30), 768)
        XCTAssertEqual(ContactSheet.pictureEdge(count: 50), 768, "no tile is narrower past thirty")
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30, width: 4032, height: 3024), 768)
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30, width: 3024, height: 4032), 768)
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30, width: 1000, height: 3000), 1536, "twice as tall as a tile shows")
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30, width: 168, height: 24_000), 3072, "and no more than four times")
        XCTAssertEqual(ContactSheet.pictureEdge(count: 30, width: 0, height: 0), 768)
    }

    /// The red samples of a drawn sheet, its top row first.
    private func samples(_ sheet: CGImage) throws -> [UInt8] {
        var bytes = [UInt8](repeating: 0, count: sheet.width * sheet.height * 4)
        try bytes.withUnsafeMutableBytes { p in
            let cg = try XCTUnwrap(CGContext(data: p.baseAddress, width: sheet.width, height: sheet.height, bitsPerComponent: 8, bytesPerRow: sheet.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            cg.draw(sheet, in: CGRect(x: 0, y: 0, width: sheet.width, height: sheet.height))
        }
        return bytes
    }

    /// A scan's page is in its label however long the file's name is and however narrow the
    /// tile: the name gives way to it. What else it is (a date) does not get that.
    func testAPageStaysInTheLabelOfANarrowTile() throws {
        let long = "Minutes of the annual general meeting of the Riverside Sports Club 2026.pdf"
        func sheet(place: String, detail: String) throws -> (CGImage, ContactSheet.Layout) {
            let tiles = (1 ... 10).map { ContactSheet.Tile(number: $0, width: 800, height: 800, name: long, place: place, detail: detail) }
            let layout = ContactSheet.layout(tiles, width: 1000, maxHeight: 700)
            return (try XCTUnwrap(ContactSheet.render(tiles, layout: layout) { _ in nil }), layout)
        }
        let (plain, layout) = try sheet(place: "", detail: "")
        let (paged, _) = try sheet(place: "Page 12", detail: "")
        let (dated, _) = try sheet(place: "", detail: "2026-11-30")
        XCTAssertLessThan(layout.tileWidth, 260, "narrow tiles")
        let a = try samples(plain), b = try samples(paged), c = try samples(dated)
        let f = layout.frames[0], y = Int(f.minY) - layout.labelHeight / 2
        func differs(_ p: [UInt8], _ q: [UInt8], from: CGFloat, to: CGFloat) -> Int {
            (Int(from) ..< Int(to)).filter { abs(Int(p[(y * plain.width + $0) * 4]) - Int(q[(y * plain.width + $0) * 4])) > 40 }.count
        }
        XCTAssertGreaterThan(differs(a, b, from: f.midX, to: f.maxX), 3, "the page is written at the label's end")
        XCTAssertEqual(differs(a, c, from: f.minX, to: f.maxX), 0, "a date does not move the name")
    }

    /// The pictures cut for their tiles ahead of the draw (as the app does it, several at a time)
    /// make the sheet that drawing them one after another makes, sample for sample.
    func testPicturesCutAheadDrawTheSameSheet() throws {
        let pictures = (0 ..< 9).map { i in
            picture(600 + i * 40, 400 + (i % 3) * 200) { cg in
                self.fill(cg, 1, CGRect(x: 0, y: 0, width: 1200, height: 1200))
                self.busy(cg, in: CGRect(x: 80 + i * 10, y: 60, width: 300, height: 200 + i * 20))
            }
        }
        let tiles = pictures.enumerated().map { i, p in
            ContactSheet.Tile(number: i + 1, width: p.width, height: p.height, content: ContactSheet.content(of: p), name: "picture \(i + 1).png")
        }
        let layout = ContactSheet.layout(tiles)
        let one = try XCTUnwrap(ContactSheet.render(tiles, layout: layout, picture: { pictures[$0] }))
        let cuts = pictures.enumerated().map { i, p in ContactSheet.cut(p, for: tiles[i], frame: layout.frames[i]) }
        XCTAssertEqual(cuts.compactMap { $0 }.count, 9)
        for (i, c) in cuts.enumerated() { XCTAssertEqual(CGSize(width: c!.width, height: c!.height), layout.frames[i].size, "cut to its tile's size") }
        let two = try XCTUnwrap(ContactSheet.draw(tiles, layout: layout, cut: { cuts[$0] }))
        XCTAssertEqual(try samples(one), try samples(two))
    }

    private func solid(_ gray: CGFloat, width: Int, height: Int) -> CGImage {
        let cg = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpace(name: CGColorSpace.sRGB)!,
                           bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        cg.setFillColor(CGColor(srgbRed: gray, green: gray, blue: gray, alpha: 1)); cg.fill(CGRect(x: 0, y: 0, width: width, height: height))
        return cg.makeImage()!
    }

    /// Each picture is drawn in its own tile, whatever its shape, with its number's plate over
    /// its top left corner; a picture that could not be made leaves its tile empty and numbered.
    func testEachPictureIsDrawnInItsTileUnderItsNumber() throws {
        let set = mixed(10)
        let layout = ContactSheet.layout(set)
        let grays: [CGFloat] = (0 ..< 10).map { 0.25 + CGFloat($0) * 0.06 }
        let sheet = try XCTUnwrap(ContactSheet.render(set, layout: layout) { i in
            i == 6 ? nil : self.solid(grays[i], width: max(set[i].width, 64) / 8, height: max(set[i].height, 64) / 8)
        })
        XCTAssertEqual([sheet.width, sheet.height], [layout.width, layout.height])
        var bytes = [UInt8](repeating: 0, count: sheet.width * sheet.height * 4)
        try bytes.withUnsafeMutableBytes { p in
            let cg = try XCTUnwrap(CGContext(data: p.baseAddress, width: sheet.width, height: sheet.height, bitsPerComponent: 8, bytesPerRow: sheet.width * 4,
                                             space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue))
            cg.draw(sheet, in: CGRect(x: 0, y: 0, width: sheet.width, height: sheet.height))
        }
        func gray(_ x: CGFloat, _ y: CGFloat) -> Int { Int(bytes[(Int(y) * sheet.width + Int(x)) * 4]) }
        let label = CGFloat(layout.labelHeight)
        for (i, f) in layout.frames.enumerated() {
            // The picture, every corner of it: nothing is set on it. (A scrolled page is cut at
            // its foot, which fades: testACutEdgeFadesAndAWholeOneDoesNot.)
            let foot: CGFloat = set[i].height > set[i].width * 2 ? 60 : 4
            for (x, y) in [(f.minX + 4, f.minY + 4), (f.maxX - 4, f.minY + 4), (f.midX, f.midY), (f.minX + 4, f.maxY - foot)] {
                if i == 6 { XCTAssertEqual(gray(x, y), 230, accuracy: 3, "an empty tile") }
                else { XCTAssertEqual(gray(x, y), Int((grays[i] * 255).rounded()), accuracy: 3, "tile \(i + 1) holds its own picture") }
            }
            // Over it, from its top left corner: the number's dark plate, then the name's ink on white.
            XCTAssertLessThan(gray(f.minX + 3, f.minY - label / 2), 70, "tile \(i + 1): the number's plate")
            let row = (0 ..< Int(f.width)).map { gray(f.minX + CGFloat($0), f.minY - label / 2) }
            XCTAssertTrue(row.dropFirst(Int(label) + 4).contains { $0 < 120 }, "tile \(i + 1): its name is written")
            XCTAssertTrue(row.contains { $0 > 250 })
        }
    }
}
