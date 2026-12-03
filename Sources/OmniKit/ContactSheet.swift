import Foundation
import CoreGraphics
import CoreText

/// SEVERAL PICTURES AS ONE (docs/notes/index.md, "A sheet of the pictures"): a search whose
/// results are pictures answered with one picture of them all, laid out in columns as a wall of
/// tiles, each tile under a label at its top left corner: its result's number, then its name and
/// what it is. The label is over the picture and not on it: a number set on a corner hides
/// whatever is there, and a picture cut to its content begins at its corner.
///
/// An agent that searches pictures mostly does not know what is there: it wants to see the
/// answer, pick a few numbers, and read those (`read_file`). One sheet is one image in its
/// context where ten thumbnails were ten, and it shows every result of the page, not the first ten.
///
/// A TILE SHOWS WHAT THE PICTURE SHOWS, NOT ITS MARGINS (`content`): a window on an empty desktop,
/// a page with a paragraph at its top, an object on a white ground are cut to what is there, and
/// the tile takes that shape. A tile is small; what is blank in the picture is the first thing
/// it can do without.
///
/// A TILE IS NEVER SMALLER THAN IT CAN BE READ, NOR LARGER THAN ITS PICTURE (notes/index.md, "The
/// sheet, after three agents used it"): a page of results that five columns cannot hold goes on
/// several sheets (`sheets`), and a picture of a few dozen pixels is drawn at no more than twice
/// them (`enlarged`), its tile as short as that leaves it.
///
/// In four steps, the first and the third for several pictures at once: where each picture's
/// content is (`content`), where each tile goes (`sheets`, pure: the tiles' shapes in, their
/// places out), each picture scaled to its tile (`cut`), the sheet (`draw`).
public enum ContactSheet {
    public struct Tile: Sendable {
        /// The result's number in the answer, the first thing in the tile's label.
        public let number: Int
        /// The picture's own size, for the tile's shape. 0 x 0 when it is not known: a square.
        public let width: Int, height: Int
        /// The file's own width in pixels (`width` may be a smaller copy's): what the tile's
        /// picture is enlarged from, and no more than `enlarged` times. 0: no limit (a PDF's page
        /// is drawn at any size; a size the index does not know).
        public let ownWidth: Int
        /// The part of the picture that shows something, as shares of its width and height from
        /// the top left (`content(of:)`). The whole of it by default.
        public let content: CGRect
        /// After the number in the tile's label: a name; where in the file the picture is ("Page
        /// 3"), which the name gives way to; and what it is (parts two spaces apart: a date, a
        /// size), which gives way a part at a time, from its end, when the tile is narrow.
        public let name: String, place: String, detail: String
        /// The name is a file's: too long, it keeps its start and its extension. Otherwise (a
        /// window's title) its start.
        public let nameIsFile: Bool

        public init(number: Int, width: Int, height: Int, ownWidth: Int = 0, content: CGRect = CGRect(x: 0, y: 0, width: 1, height: 1),
                    name: String = "", place: String = "", detail: String = "", nameIsFile: Bool = true) {
            self.number = number; self.width = width; self.height = height; self.name = name; self.detail = detail
            self.content = content; self.nameIsFile = nameIsFile; self.place = place; self.ownWidth = ownWidth
        }

        /// How tall the tile's picture is for its width. The shape of what the picture shows,
        /// between `shortest` and `tallest`: a line at the top of a page is shown with the page
        /// under it, a scrolled page by its top. Shorter than `shortest` when the whole picture
        /// is (a word mark of 128 x 32, a panorama): its tile is that strip, down to `thinnest`,
        /// and no side of it is cut to make a taller one.
        var shape: Double {
            guard width > 0, height > 0, content.width > 0, content.height > 0 else { return 1 }
            let whole = Double(height) / Double(width)
            let shown = Double(height) * Double(content.height) / (Double(width) * Double(content.width))
            return min(max(shown, min(ContactSheet.shortest, whole), ContactSheet.thinnest), ContactSheet.tallest)
        }

        /// The widest the tile's picture is drawn: `enlarged` times the file's pixels across what
        /// it shows.
        var widest: Int {
            guard ownWidth > 0, content.width > 0 else { return .max }
            return max(ContactSheet.least, Int((Double(ownWidth) * Double(content.width) * ContactSheet.enlarged).rounded()))
        }
    }

    public struct Layout: Sendable, Equatable {
        public let width: Int, height: Int
        public let columns: Int
        /// A column's width: the width of a tile's label, and of its picture unless the picture
        /// has too few pixels for it (`Tile.widest`).
        public let tileWidth: Int
        /// Each tile's picture on the sheet, from the top left, in the order given.
        public let frames: [CGRect]
        /// The height of the label over each picture.
        public let labelHeight: Int
    }

    /// One sheet of an answer's pictures: which of the tiles are on it, and where.
    public struct Sheet: Sendable, Equatable {
        public let tiles: Range<Int>
        public let layout: Layout
    }

    // MARK: Which results

    /// A result a sheet can show: an image, or a scan's page.
    public static func isPicture(_ hit: SearchHit) -> Bool {
        hit.fileKind == FileKind.image.rawValue || hit.fileKind == FileKind.scan.rawValue
    }

    /// Which results of a page go on a sheet, by their place in it. `wanted`: include_images as
    /// the caller gave it; not given, the pictures come by themselves when half the results or
    /// more are pictures. All of them was the rule at first, and a search for a receipt whose
    /// ten results were seven pictures and three chat logs came back as names and tags: whoever
    /// looks for a picture mostly does not say `kinds`, the thing may be a PDF or a mail as well.
    /// `pictures`: they are wanted at all; one alone is not a sheet, and comes as itself where
    /// the surface has a way.
    public static func plan(_ hits: [SearchHit], wanted: Bool?) -> (pictures: Bool, onSheet: [Int]) {
        let media = hits.indices.filter { isPicture(hits[$0]) }
        let pictures = wanted ?? (!media.isEmpty && media.count * 2 >= hits.count)
        return (pictures, pictures && media.count >= 2 ? media : [])
    }

    // MARK: Where each tile goes

    /// The sheet's width: the long edge a model takes without scaling it down (1,568 px on the
    /// models before the high-resolution ones, which see a square sheet at about 1,092).
    public static let width = 1568
    static let gap = 8
    /// The most columns a sheet has: tiles 304 wide. At six (252) two frames of one window could
    /// not be told apart and at seven (215) a picture with words in it could not be read (three
    /// agents, 2026-12-03); what five columns cannot hold goes on the next sheet.
    static let mostColumns = 5
    /// A tile is as tall as what its picture shows, between a third of its width (three lines at
    /// the top of a page) and one and a half times it (a whole page of text; a scrolled page is
    /// cut to that at its top). A strip thinner than a sixteenth is cut at its middle.
    static let shortest = 1.0 / 3, tallest = 1.5, thinnest = 1.0 / 16
    /// A picture is drawn at no more than this many times its own pixels: a 52 x 36 mark across a
    /// 382-pixel column was seven times itself, a blur the size of a photograph. And at no fewer
    /// than `least` pixels across, whatever it has.
    static let enlarged = 2.0, least = 32

    /// One sheet: as few columns as keep it no taller than `maxHeight` (so the tiles are as large
    /// as they can be) and no wider than its widest picture can fill, each tile under the
    /// leftmost of the short columns, which keeps the numbers running left to right and down.
    /// With `mostColumns` when nothing fits: `sheets` asks first.
    public static func layout(_ tiles: [Tile], width: Int = ContactSheet.width, maxHeight: Int = ContactSheet.width) -> Layout {
        let n = tiles.count
        guard n > 0 else { return Layout(width: width, height: 0, columns: 0, tileWidth: 0, frames: [], labelHeight: 0) }
        func column(_ columns: Int) -> Int { (width - (columns + 1) * gap) / columns }
        func place(columns: Int) -> Layout {
            let tile = column(columns)
            let label = labelHeight(tileWidth: tile)
            var bottoms = [Int](repeating: gap, count: columns)
            var frames: [CGRect] = []
            frames.reserveCapacity(n)
            for t in tiles {
                // The leftmost column that is about as short as the shortest: the shortest alone
                // sent the numbers right to left whenever columns differed by a line of text. A
                // column with nothing in it comes before any: under a mark 36 pixels tall the
                // first column was still about as short, and 2 went under 1 beside four empty ones.
                let least = bottoms.min() ?? gap
                let c = bottoms.firstIndex { $0 == gap } ?? bottoms.firstIndex { $0 <= least + tile / 3 } ?? 0
                let w = min(tile, t.widest)
                let h = max(1, Int((Double(w) * t.shape).rounded()))
                frames.append(CGRect(x: gap + c * (tile + gap), y: bottoms[c] + label, width: w, height: h))
                bottoms[c] += label + h + gap
            }
            return Layout(width: width, height: bottoms.max() ?? 0, columns: columns, tileWidth: tile, frames: frames, labelHeight: label)
        }
        // No column wider than the widest picture can fill: six marks are a row, not two columns
        // of white with a mark at the head of each.
        let widest = tiles.map(\.widest).max() ?? .max
        var fewest = n <= 1 ? 1 : 2
        while fewest < mostColumns, column(fewest) > widest { fewest += 1 }
        for columns in fewest ... mostColumns {
            let made = place(columns: columns)
            if made.height <= maxHeight { return made }
        }
        return place(columns: mostColumns)
    }

    /// The sheets of an answer's pictures: as few as hold them (`layout`, no taller than
    /// `maxHeight`), the tiles in their order and as many on one sheet as on the next, so a
    /// sheet's numbers are one stretch of the answer's. Three rows of the tallest tiles fit five
    /// columns, so a sheet holds fifteen at the least and fifty pictures take four at the most.
    public static func sheets(_ tiles: [Tile], width: Int = ContactSheet.width, maxHeight: Int = ContactSheet.width) -> [Sheet] {
        let n = tiles.count
        guard n > 0 else { return [] }
        for count in 1 ... max(1, n / 2) {
            var made: [Sheet] = []
            var start = 0
            for s in 0 ..< count {
                let size = n / count + (s < n % count ? 1 : 0)
                let one = layout(Array(tiles[start ..< start + size]), width: width, maxHeight: maxHeight)
                guard one.height <= maxHeight else { break }
                made.append(Sheet(tiles: start ..< start + size, layout: one))
                start += size
            }
            if made.count == count { return made }
        }
        // A width or a height nothing fits: one sheet, as tall as it comes.
        return [Sheet(tiles: 0 ..< n, layout: layout(tiles, width: width, maxHeight: maxHeight))]
    }

    /// The label's text size for a tile's width, and the label's height with it.
    static func textSize(_ tile: Int) -> Int { min(22, max(13, tile / 14)) }
    static func labelHeight(tileWidth: Int) -> Int { textSize(tileWidth) + 10 }

    /// The long edge to make each of `count` pictures at, before any of it is cut: about twice
    /// what its tile will be wide, so that a picture cut to a part of itself still fills it. No
    /// tile is narrower than five columns make it, however many pictures there are.
    public static func pictureEdge(count: Int) -> Int {
        count <= 4 ? width : count <= 9 ? 1200 : count <= 16 ? 960 : 768
    }

    /// That edge for a picture of a known size. One taller than a tile shows (`tallest`) is cut
    /// to its top, and its long edge is the side that is cut: made at the plain edge, a scrolled
    /// page of 1,170 x 6,000 came 150 pixels wide for a tile of 304. Its width is what the tile
    /// needs, so its long edge is that much more, up to four times.
    public static func pictureEdge(count: Int, width: Int, height: Int) -> Int {
        let edge = pictureEdge(count: count)
        guard width > 0, height > 0 else { return edge }
        let tall = Double(height) / Double(width) / tallest
        return tall <= 1 ? edge : Int((Double(edge) * min(tall, 4)).rounded())
    }

    // MARK: What a picture shows

    /// Two samples further apart than this, in any channel, differ. At 16 a sidebar's dim names
    /// on a dark window read as nothing, and the trim went through their first letters.
    static let flat: Int = 8
    /// A line that differs from the margin along no more than this share of the picture's side
    /// carries nothing: a menu bar's clock over half a screen of nothing, a rule, a page number.
    /// One line of text, not two: at 0.04 an editor's two longest lines lost their ends.
    static let sparse = 0.02
    /// And what one side may lose that way, of all the changes in the picture.
    static let spare = 0.02
    /// How much plain margin, of the side, must follow a run of such lines for the run to go.
    static let clear = 0.03
    /// A line that differs from the margin along this much of itself is not the margin crossed
    /// by something: it is another surface (a window after the desktop round it).
    static let other = 0.9
    /// How many surfaces a side may cross: the desktop, a window's edge as it reads small (a
    /// line of both), the window, a pane in it.
    static let surfaces = 4
    /// The least of a picture a tile shows: content smaller than this both ways (one word on a
    /// page) is shown with this much of the page round it, not enlarged past reading.
    static let leastShare = 0.2

    /// WHERE THE PICTURE IS, inside its own edges, as shares of its width and height from the top
    /// left. Read small (`readAt` on the long edge: the question is where there is nothing, and
    /// noise averages out), a row or a column is taken off an edge while it shows nothing:
    ///
    /// - it is THE MARGIN SO FAR (what the lines that went before it were, the picture's first
    ///   line to begin with): a margin, a letterbox bar, an empty desktop, a soft backdrop. Or
    ///   the margin crossed by something thin (`sparse` of the side) with margin alone after it
    ///   (`clear`): the clock over the empty half of a screen, a page's number under an empty page.
    ///   What a side loses of the picture this way is counted, and stops at `spare` of the
    ///   picture's changes, so a chart's thin line and a scatter of points are not eaten from
    ///   their edges. Never the end of a line of text: content follows that, not margin; or
    /// - it is ANOTHER SURFACE altogether: a window's edge, whose empty page is the margin from
    ///   there on. A few to a side; a side that keeps crossing them is a barcode's stripes.
    ///
    /// Rows, then columns, and again until none goes: the desktop round a window first, then the
    /// window's own empty page. A little is kept round what is found (a twenty-fifth of the
    /// picture). A photograph is all content, less a soft sky; a picture with nothing in it keeps
    /// its whole.
    public static func content(of image: CGImage, readAt: Int = 384) -> CGRect {
        let whole = CGRect(x: 0, y: 0, width: 1, height: 1)
        let long = max(image.width, image.height)
        guard long >= 16 else { return whole }
        let k = min(1, Double(readAt) / Double(long))
        let w = max(8, Int((Double(image.width) * k).rounded())), h = max(8, Int((Double(image.height) * k).rounded()))
        var bytes = [UInt8](repeating: 0, count: w * h * 4)
        let drawn = bytes.withUnsafeMutableBytes { p -> Bool in
            guard let space = CGColorSpace(name: CGColorSpace.sRGB),
                  let cg = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4, space: space,
                                     bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return false }
            cg.interpolationQuality = .medium
            cg.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            return true
        }
        guard drawn else { return whole }
        // Row 0 of the bytes is the picture's top row. How much there is in the picture: the
        // samples that differ from the one to their right, and from the one under them.
        var acrossAll = 0, downAll = 0
        bytes.withUnsafeBufferPointer { b in
            func differ(_ p: Int, _ q: Int) -> Bool {
                abs(Int(b[p]) - Int(b[q])) > flat || abs(Int(b[p + 1]) - Int(b[q + 1])) > flat || abs(Int(b[p + 2]) - Int(b[q + 2])) > flat
            }
            for y in 0 ..< h {
                for x in 0 ..< w {
                    let o = (y * w + x) * 4
                    if x + 1 < w, differ(o, o + 4) { acrossAll += 1 }
                    if y + 1 < h, differ(o, o + w * 4) { downAll += 1 }
                }
            }
        }
        guard acrossAll + downAll > 0 else { return whole }
        var x0 = 0, x1 = w, y0 = 0, y1 = h          // half open
        // The four sides as they are taken in: top, bottom, left, right. `margin`: what the lines
        // that went from a side were, sample by sample (it follows a backdrop that shades slowly;
        // the picture's first line starts it). A line is measured against that, not against the
        // line next to it: by its neighbour alone a solid bar went from its end, each column of
        // it being the next one again.
        let px = bytes                                // read only from here on
        let length = [w, w, h, h], start = [0, w * 3, 2 * w * 3, (2 * w + h) * 3]
        let margin = UnsafeMutablePointer<UInt8>.allocate(capacity: (2 * w + 2 * h) * 3)
        defer { margin.deallocate() }
        /// What a side has lost of the picture, and how many times its margin became another surface.
        var lost = [0, 0, 0, 0], crossed = [0, 0, 0, 0]
        // May a side take another surface for its margin? Not once it has turned out striped.
        var open = [true, true, true, true]
        var striped: Int?
        /// The sides as they start: each one's margin is the picture's own first line there.
        func begin() {
            (x0, x1, y0, y1) = (0, w, 0, h)
            lost = [0, 0, 0, 0]; crossed = [0, 0, 0, 0]; striped = nil
            px.withUnsafeBufferPointer { b in
                for k in 0 ..< 4 {
                    let base = [0, (h - 1) * w * 4, 0, (w - 1) * 4][k], step = k < 2 ? 4 : w * 4
                    for i in 0 ..< length[k] {
                        let o = base + i * step, m = start[k] + i * 3
                        margin[m] = b[o]; margin[m + 1] = b[o + 1]; margin[m + 2] = b[o + 2]
                    }
                }
            }
        }
        /// What the line at the edge of side `k` is: the margin so far (and how much of it is
        /// not: `apart`), another surface, or neither, and it stays. Its samples are at `base` +
        /// i * `step`, i their place along the side. `inRun`: lines crossed by something have gone
        /// before it and are not yet known to be margin (`take`).
        /// - The margin so far but for `sparse` of the side, the side having that much of the
        ///   picture's changes (`all`) to spare.
        /// - Another surface altogether (`other` of it differs): a window's edge after the
        ///   desktop, whose own empty page is the margin from here on. A side that crosses more
        ///   than `surfaces` of them is not in margins at all (a barcode's stripes, a chart's
        ///   bars): `striped`, and the picture is taken again with this rule off for that side.
        enum Line { case margin(apart: Int), surface, stays }
        func line(_ k: Int, range: Range<Int>, all: Int, base: Int, step: Int, inRun: Bool) -> Line {
            px.withUnsafeBufferPointer { b in
                let m0 = start[k]
                func apart(_ i: Int) -> Bool {
                    let o = base + i * step, m = m0 + i * 3
                    return abs(Int(b[o]) - Int(margin[m])) > flat || abs(Int(b[o + 1]) - Int(margin[m + 1])) > flat
                        || abs(Int(b[o + 2]) - Int(margin[m + 2])) > flat
                }
                var n = 0
                for i in range where apart(i) { n += 1 }
                var surface = false
                // Against the picture's whole side, not what is left of it: the clock is as thin
                // whatever has gone from under it.
                if Double(n) <= Double(length[k]) * sparse {
                    guard Double(lost[k] + n) <= Double(all) * spare else { return .stays }
                    lost[k] += n
                } else if open[k], !inRun, Double(n) >= Double(range.count) * other {
                    guard crossed[k] < surfaces else { striped = k; return .stays }
                    crossed[k] += 1
                    surface = true
                } else { return .stays }
                // The margin is this line now, when the line is margin and nothing else: a
                // backdrop that shades slowly is followed. Not while something crosses it: the
                // soft edge of the clock's letters led the margin away a step at a time, and the
                // empty screen after the clock was no longer it.
                if surface || n == 0 {
                    for i in range {
                        let o = base + i * step, m = m0 + i * 3
                        margin[m] = b[o]; margin[m + 1] = b[o + 1]; margin[m + 2] = b[o + 2]
                    }
                }
                return surface ? .surface : .margin(apart: n)
            }
        }
        /// Side `k` taken in as far as it goes; whether it moved. A run of lines that are the
        /// margin CROSSED BY SOMETHING goes only when margin alone follows it, `clear` of the side:
        /// the clock, then the empty half of the screen; a page's number, then the empty page.
        /// When what follows is content, the run was that content's own edge (the end of a
        /// paragraph's longest line, the first letters of a heading wider than what is under it),
        /// and the side goes back to before it.
        func take(_ k: Int) -> Bool {
            var moved = false
            var before: (edge: Int, lost: Int, crossed: Int)?         // the margin itself does not move in a run
            var blank = 0
            let needed = max(2, Int((Double(length[k]) * clear).rounded()))
            while striped == nil, k < 2 ? y1 - y0 > 2 : x1 - x0 > 2 {
                let edge = [y0, y1 - 1, x0, x1 - 1][k]
                // In a run a surface does not count: a run, then a window, is not margin after it.
                let what = k < 2 ? line(k, range: x0 ..< x1, all: downAll, base: edge * w * 4, step: 4, inRun: before != nil)
                                 : line(k, range: y0 ..< y1, all: acrossAll, base: edge * 4, step: w * 4, inRun: before != nil)
                switch what {
                case .stays: break
                case .surface: blank = 0
                case .margin(let apart) where apart > 0:
                    // As the side was before this line: `line` has counted it already.
                    if before == nil { before = (edge, lost[k] - apart, crossed[k]) }
                    blank = 0
                case .margin:
                    blank += 1
                    if blank >= needed { before = nil }
                }
                if case .stays = what { break }
                switch k { case 0: y0 += 1; case 1: y1 -= 1; case 2: x0 += 1; default: x1 -= 1 }
                if before == nil { moved = true }
            }
            if let b = before, striped == nil {
                switch k { case 0: y0 = b.edge; case 1: y1 = b.edge + 1; case 2: x0 = b.edge; default: x1 = b.edge + 1 }
                lost[k] = b.lost; crossed[k] = b.crossed
            }
            return moved
        }
        // Rows, then columns, and again until none goes. Taken again from the start when a side
        // turns out striped (at most once a side), and once more, with no surfaces at all, when
        // everything went: a solid mark alone on a page is a surface with nothing in it.
        while true {
            begin()
            var went = true
            while went, striped == nil {
                went = false
                for k in 0 ..< 4 where take(k) { went = true }
            }
            if let k = striped { open[k] = false; continue }
            if x1 - x0 <= 2 || y1 - y0 <= 2, open.contains(true) { open = [false, false, false, false]; continue }
            break
        }
        // Nothing anywhere: two rows or two columns are left, and say nothing.
        guard x1 - x0 > 2, y1 - y0 > 2 else { return whole }
        // A little kept round it; and what is small both ways grown to the least share, about
        // its own middle. (Small one way only is a strip: the tile's shape gives it its room.)
        func span(_ lo: Int, _ hi: Int, of all: Int, least: Double) -> (Double, Double) {
            let margin = max(1, all / 25)
            var a = Double(max(0, lo - margin)), b = Double(min(all, hi + margin))
            let least = Double(all) * least
            if b - a < least {
                let mid = (a + b) / 2
                a = max(0, mid - least / 2); b = min(Double(all), a + least); a = max(0, b - least)
            }
            return (a / Double(all), (b - a) / Double(all))
        }
        var (x, cw) = span(x0, x1, of: w, least: 0), (y, ch) = span(y0, y1, of: h, least: 0)
        if cw < leastShare, ch < leastShare {
            (x, cw) = span(x0, x1, of: w, least: leastShare); (y, ch) = span(y0, y1, of: h, least: leastShare)
        }
        return CGRect(x: x, y: y, width: cw, height: ch)
    }

    /// The part of a picture drawn in a tile of shape `tall` (its height for its width): the
    /// picture's content, widened or deepened with what lies round it until it has the tile's
    /// shape, so nothing of the content is cut for the shape's sake; cut only when the picture
    /// itself has no more to give (a long page keeps its top, a strip thinner than `thinnest` its
    /// middle), and the tile says so at that edge (`cut`). In the picture's pixels, from the top
    /// left.
    static func part(of tile: Tile, in size: CGSize, tall: Double) -> CGRect {
        let W = Double(size.width), H = Double(size.height)
        var x = Double(tile.content.minX) * W, y = Double(tile.content.minY) * H
        var w = Double(tile.content.width) * W, h = Double(tile.content.height) * H
        guard w > 0, h > 0, tall > 0 else { return CGRect(x: 0, y: 0, width: W, height: H) }
        if h / w < tall {
            // Too wide for the tile: deeper, about the content's middle, as far as the picture goes.
            let want = min(H, w * tall), mid = y + h / 2
            y = min(max(0, mid - want / 2), H - want); h = want
            if h / w < tall { let keep = h / tall; x += (w - keep) / 2; w = keep }       // still too wide: its middle
        } else if h / w > tall {
            let want = min(W, h / tall), mid = x + w / 2
            x = min(max(0, mid - want / 2), W - want); w = want
            if h / w > tall { h = w * tall }                                             // still too tall: its top
        }
        return CGRect(x: x, y: y, width: w, height: h)
    }

    // MARK: Drawing

    /// A tile's picture as the sheet shows it: the part of `image` (at any size) the tile shows
    /// (`part`), scaled to the tile's `frame`. Scaling a picture down is most of what drawing a
    /// sheet costs, and this is the part of it that can be done for several tiles at once: any thread.
    public static func cut(_ image: CGImage, for tile: Tile, frame: CGRect) -> CGImage? {
        let w = Int(frame.width), h = Int(frame.height)
        guard w > 0, h > 0, image.width > 0, image.height > 0, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        cg.setFillColor(grey(0.9))                       // under a picture with nothing somewhere (a window's shadow)
        cg.fill(CGRect(x: 0, y: 0, width: w, height: h))
        cg.interpolationQuality = .high
        let size = CGSize(width: image.width, height: image.height)
        let shown = part(of: tile, in: size, tall: Double(h) / Double(w))
        // The whole picture placed so that the part shown lies on the tile; the context's edge does the rest.
        let k = CGFloat(w) / shown.width
        cg.draw(image, in: CGRect(x: -shown.minX * k, y: CGFloat(h) + shown.minY * k - size.height * k, width: size.width * k, height: size.height * k))
        // WHERE THE CONTENT GOES ON PAST THE TILE, the tile fades out: a scrolled page under its
        // top, a strip beside its middle. A word mark cut to "ORSCH" with nothing to say so read
        // as a picture that lacks letters. (Margins left out are not a cut, and fade nothing.)
        let content = CGRect(x: tile.content.minX * size.width, y: tile.content.minY * size.height,
                             width: tile.content.width * size.width, height: tile.content.height * size.height)
        let slack = max(1, 1 / k)            // a pixel of the tile
        /// Over how much of the tile an edge fades: a fifth of the tile's short side, and no more
        /// than what the cut hides (a page a twentieth too tall loses a line to it, not ten).
        func band(hidden: CGFloat) -> CGFloat { min(40, max(6, CGFloat(min(w, h)) / 5), hidden * k) }
        func fade(in rect: CGRect, from: CGPoint, to: CGPoint) {
            guard let ramp = CGGradient(colorsSpace: space, colors: [grey(1, alpha: 0), grey(1, alpha: 0.92)] as CFArray, locations: [0, 1]) else { return }
            cg.saveGState(); cg.clip(to: rect)
            cg.drawLinearGradient(ramp, start: from, end: to, options: [])
            cg.restoreGState()
        }
        let W = CGFloat(w), H = CGFloat(h)
        if content.maxY - shown.maxY > slack {
            let b = band(hidden: content.maxY - shown.maxY)
            fade(in: CGRect(x: 0, y: 0, width: W, height: b), from: CGPoint(x: 0, y: b), to: .zero)
        }
        if shown.minX - content.minX > slack {
            let b = band(hidden: shown.minX - content.minX)
            fade(in: CGRect(x: 0, y: 0, width: b, height: H), from: CGPoint(x: b, y: 0), to: .zero)
        }
        if content.maxX - shown.maxX > slack {
            let b = band(hidden: content.maxX - shown.maxX)
            fade(in: CGRect(x: W - b, y: 0, width: b, height: H), from: CGPoint(x: W - b, y: 0), to: CGPoint(x: W, y: 0))
        }
        return cg.makeImage()
    }

    /// The sheet, from pictures at any size: each is cut for its tile here, one after another.
    /// nil draws the tile empty, its number and name still there.
    public static func render(_ tiles: [Tile], layout: Layout, picture: (Int) -> CGImage?) -> CGImage? {
        guard layout.frames.count == tiles.count else { return nil }
        return draw(tiles, layout: layout, cut: { i in picture(i).flatMap { cut($0, for: tiles[i], frame: layout.frames[i]) } })
    }

    /// The sheet, from pictures already cut for their tiles (`cut(_:for:frame:)`).
    public static func draw(_ tiles: [Tile], layout: Layout, cut: (Int) -> CGImage?) -> CGImage? {
        guard layout.height > 0, layout.frames.count == tiles.count, let space = CGColorSpace(name: CGColorSpace.sRGB),
              let cg = CGContext(data: nil, width: layout.width, height: layout.height, bitsPerComponent: 8, bytesPerRow: 0, space: space,
                                 bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        let H = CGFloat(layout.height)
        cg.setFillColor(grey(1))
        cg.fill(CGRect(x: 0, y: 0, width: layout.width, height: layout.height))
        cg.interpolationQuality = .high
        let size = CGFloat(textSize(layout.tileWidth)), label = CGFloat(layout.labelHeight)
        for (i, t) in tiles.enumerated() {
            let f = layout.frames[i]
            // Core Graphics counts from the bottom left; the layout from the top left.
            let box = CGRect(x: f.minX, y: H - f.maxY, width: f.width, height: f.height)
            if let image = cut(i) { cg.draw(image, in: box) } else { cg.setFillColor(grey(0.9)); cg.fill(box) }
            cg.setStrokeColor(grey(0, alpha: 0.18))
            cg.setLineWidth(1)
            cg.stroke(box.insetBy(dx: 0.5, dy: 0.5))

            // The label over the picture, from its top left corner: the number on a dark plate,
            // then the name, then what it is while there is room for it.
            // As wide as the column, whatever the picture is: a mark of 104 pixels keeps its name.
            let strip = CGRect(x: box.minX, y: box.maxY, width: CGFloat(layout.tileWidth), height: label)
            let digits = line("\(t.number)", size: size, bold: true, gray: 1)
            let dw = CGFloat(CTLineGetTypographicBounds(digits, nil, nil, nil))
            let plate = CGRect(x: strip.minX, y: strip.minY + 2, width: max(dw + size * 0.7, label - 2), height: label - 2)
            cg.setFillColor(grey(0.12))
            cg.fill(plate)
            let baseline = plate.minY + (plate.height - size * 0.72) / 2
            cg.textPosition = CGPoint(x: plate.midX - dw / 2, y: baseline)
            CTLineDraw(digits, cg)
            var x = plate.maxX + size * 0.4
            let room = Double(strip.maxX - x)
            guard room > Double(size) * 2, !t.name.isEmpty || !t.place.isEmpty || !t.detail.isEmpty else { continue }
            // The place is kept whole and the name makes room for it, down to half the label.
            let place = t.place.isEmpty ? nil : line(t.place, size: size * 0.86, bold: false, gray: 0.4)
            var placed = place.map { CTLineGetTypographicBounds($0, nil, nil, nil) + Double(size) * 0.6 } ?? 0
            if placed > room / 2 { placed = 0 }
            let name = fitted(line(t.name, size: size, bold: true, gray: 0.1), width: room - placed, cut: t.nameIsFile ? .middle : .end)
            cg.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(name, cg)
            x += CGFloat(CTLineGetTypographicBounds(name, nil, nil, nil)) + size * 0.6
            if let place, placed > 0 {
                cg.textPosition = CGPoint(x: x, y: baseline)
                CTLineDraw(place, cg)
                x += CGFloat(placed)
            }
            // What it is, as many of its parts as fit whole: half a date says nothing.
            let left = Double(strip.maxX - x)
            var shown = "", parts = t.detail.components(separatedBy: "  ").filter { !$0.isEmpty }[...]
            while let next = parts.first {
                let more = shown.isEmpty ? next : shown + "  " + next
                guard CTLineGetTypographicBounds(line(more, size: size * 0.86, bold: false, gray: 0.4), nil, nil, nil) <= left else { break }
                shown = more; parts = parts.dropFirst()
            }
            guard !shown.isEmpty else { continue }
            cg.textPosition = CGPoint(x: x, y: baseline)
            CTLineDraw(line(shown, size: size * 0.86, bold: false, gray: 0.4), cg)
        }
        return cg.makeImage()
    }

    /// A grey in the sheet's own colour space (a generic grey is another gamma).
    private static func grey(_ white: CGFloat, alpha: CGFloat = 1) -> CGColor { CGColor(srgbRed: white, green: white, blue: white, alpha: alpha) }

    private static func line(_ text: String, size: CGFloat, bold: Bool, gray: CGFloat) -> CTLine {
        let font = CTFontCreateUIFontForLanguage(bold ? .emphasizedSystem : .system, size, nil) ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        let attributes: [CFString: Any] = [kCTFontAttributeName: font, kCTForegroundColorAttributeName: grey(gray)]
        return CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, text as CFString, attributes as CFDictionary))
    }

    /// The line cut to a width with an ellipsis: a name in its middle (its start and its
    /// extension say most), anything else at its end.
    private static func fitted(_ whole: CTLine, width: Double, cut: CTLineTruncationType) -> CTLine {
        guard CTLineGetTypographicBounds(whole, nil, nil, nil) > width else { return whole }
        let runs = CTLineGetGlyphRuns(whole) as? [CTRun]
        let attributes = runs?.first.map { CTRunGetAttributes($0) } ?? ([:] as CFDictionary)
        let dots = CTLineCreateWithAttributedString(CFAttributedStringCreate(nil, "\u{2026}" as CFString, attributes))
        return CTLineCreateTruncatedLine(whole, width, cut, dots) ?? whole
    }
}
