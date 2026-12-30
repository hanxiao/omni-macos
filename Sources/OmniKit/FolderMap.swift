import Accelerate
import Foundation
import NaturalLanguage

/// THE FOLDER MAP AS A MAP: land where files are, the empty sea between them taken out, and a name on
/// each place that says what is there. From a finished projection (`ProjectionEngine`) and the vectors
/// it was laid out from; no file is read and nothing is embedded.
///
/// One density field does all of it. Files are spread over a grid with a Gaussian; what is above the
/// shore is land. Pieces of land are islands: the layout keeps what is near what INSIDE one, and the
/// distance between two says nothing, so they are moved together until they nearly touch. The field's
/// peaks are places, as far as they stand out of their surroundings (a peak whose saddle to a higher one is nearly
/// as high as itself is part of it: persistence, no count of clusters to choose).
public struct FolderMap: Sendable {
    public struct Place: Sendable {
        /// What sets its files apart from the folder's others, in one word of the model's own vocabulary.
        public var name: String
        public var at: SIMD2<Float>
        public var files: Int
        /// Rows of the projection that are most what the place's name says, the most so first (a few of them).
        public var middle: [Int32]
        /// The first of them with a picture to show, over the place's name; -1 with none.
        public var picture: Int32 = -1
        /// 0 for the places of the whole map; each step on, places half as wide, for a map zoomed in that far.
        public var level: Int
    }
    /// Row-aligned with the projection it was made from.
    public let positions: [SIMD2<Float>]
    /// The whole map's first, and within a level the largest first.
    public let places: [Place]
    /// The files as they come into view when there is room for some only: the middles of the places, then all in
    /// an order that has nothing to do with where they are, so that any first part of it is spread as the files are.
    public let order: [Int32]
    /// Files with a picture to show: an image, a video, a scanned page.
    public let pictured: [Bool]
    /// The step of the zoom from which a file's picture is shown; 255 for a file without one. Worked out once for the
    /// whole map, each step keeping the pictures of the one before: chosen afresh at each, a picture went as
    /// another that came before it in the order found room beside it.
    let from: [UInt8]
    /// The field, `side * side` rows from the top, 1 at the shore; and the square of the layout it covers.
    public let field: [Float]
    /// The files' own square, for the camera.
    public let bounds: (center: SIMD2<Float>, extent: SIMD2<Float>)
    public let side: Int
    public let origin: SIMD2<Float>
    public let extent: Float

    public static let side = 320
    /// The Gaussian's width and the shore's height, as shares of the map's width and of one file's peak.
    static let spread: Float = 0.013
    static let shore: Float = 0.45
    /// Least height of a peak over its saddle for a place of its own: this share of itself, and more than chance puts
    /// there. A height is a count of files, and a count of n is uncertain by its root: an even crowd has peaks too.
    static let standout: Float = 0.3
    static let chance: Float = 1.5
    /// A height of 1 in files: the shore's.
    static func filesAtShore(_ n: Int) -> Float { shore * max(1, (Float(n) / 2_000).squareRoot()) }
    public static let levels = 3
    /// How near the best word a whole one must come to stand for a stump.
    static let nearly: Float = 0.8
    /// Fewest files a place is named for.
    static let fewest = 4

    // MARK: The field

    struct Grid {
        var origin: SIMD2<Float>, extent: Float
        var cell: Float { extent / Float(FolderMap.side) }
        func index(_ p: SIMD2<Float>) -> (Int, Int) {
            let s = FolderMap.side
            return (min(s - 1, max(0, Int((p.x - origin.x) / cell))), min(s - 1, max(0, Int((p.y - origin.y) / cell))))
        }
    }

    /// The square around the points with room for the shore.
    static func grid(_ pts: [SIMD2<Float>]) -> Grid {
        var mn = SIMD2<Float>(repeating: .greatestFiniteMagnitude), mx = -mn
        for p in pts where p.x.isFinite && p.y.isFinite { mn = pointwiseMin(mn, p); mx = pointwiseMax(mx, p) }
        guard mn.x <= mx.x else { return Grid(origin: .zero, extent: 1) }
        let e = max(mx.x - mn.x, mx.y - mn.y, 1e-4) * (1 + 8 * spread)
        return Grid(origin: (mn + mx) / 2 - SIMD2(repeating: e / 2), extent: e)
    }

    /// Files spread over the grid; 1 is the shore. Many files lift it: the shore of a folder of 200,000 would
    /// otherwise be drawn around every stray one of them.
    static func field(_ pts: [SIMD2<Float>], _ g: Grid, spread: Float = FolderMap.spread) -> [Float] {
        let s = side
        var a = [Float](repeating: 0, count: s * s)
        for p in pts where p.x.isFinite && p.y.isFinite {
            // Bilinear, so that a file moves the field as it moves and not a cell at a time.
            let x = min(Float(s - 2), max(0, (p.x - g.origin.x) / g.cell - 0.5)), y = min(Float(s - 2), max(0, (p.y - g.origin.y) / g.cell - 0.5))
            let i = Int(x), j = Int(y), u = x - Float(i), v = y - Float(j)
            a[j * s + i] += (1 - u) * (1 - v); a[j * s + i + 1] += u * (1 - v)
            a[(j + 1) * s + i] += (1 - u) * v; a[(j + 1) * s + i + 1] += u * v
        }
        let sigma = spread * Float(s), r = Int((3 * sigma).rounded(.up))
        var k = (-r ... r).map { exp(-Float($0 * $0) / (2 * sigma * sigma)) }
        var b = [Float](repeating: 0, count: s * s)
        // Peak of one file is 1 before the shore's scale.
        a.withUnsafeMutableBufferPointer { ap in b.withUnsafeMutableBufferPointer { bp in
            var src = vImage_Buffer(data: ap.baseAddress!, height: vImagePixelCount(s), width: vImagePixelCount(s), rowBytes: s * 4)
            var dst = vImage_Buffer(data: bp.baseAddress!, height: vImagePixelCount(s), width: vImagePixelCount(s), rowBytes: s * 4)
            let n = UInt32(2 * r + 1)
            vImageConvolve_PlanarF(&src, &dst, nil, 0, 0, &k, 1, n, 0, vImage_Flags(kvImageBackgroundColorFill))
            vImageConvolve_PlanarF(&dst, &src, nil, 0, 0, &k, n, 1, 0, vImage_Flags(kvImageBackgroundColorFill))
        } }
        var level = 1 / filesAtShore(pts.count)
        vDSP_vsmul(a, 1, &level, &b, 1, vDSP_Length(s * s))
        return b
    }

    // MARK: Islands

    /// Cells of land by island, largest first, and each cell's island (-1: sea).
    static func islands(_ f: [Float]) -> (cells: [[Int32]], of: [Int32]) {
        let s = side
        var of = [Int32](repeating: -1, count: s * s), out: [[Int32]] = []
        var stack: [Int32] = []
        for start in 0 ..< s * s where f[start] >= 1 && of[start] < 0 {
            let id = Int32(out.count); var cells: [Int32] = []
            of[start] = id; stack = [Int32(start)]
            while let c = stack.popLast() {
                cells.append(c)
                let x = Int(c) % s, y = Int(c) / s
                for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)] where nx >= 0 && ny >= 0 && nx < s && ny < s {
                    let n = ny * s + nx
                    if f[n] >= 1, of[n] < 0 { of[n] = id; stack.append(Int32(n)) }
                }
            }
            out.append(cells)
        }
        let order = out.indices.sorted { out[$0].count != out[$1].count ? out[$0].count > out[$1].count : $0 < $1 }
        var rank = [Int32](repeating: 0, count: out.count)
        for (r, i) in order.enumerated() { rank[i] = Int32(r) }
        for i in of.indices where of[i] >= 0 { of[i] = rank[Int(of[i])] }
        return (order.map { out[$0] }, of)
    }

    /// Turned so that its long side lies across, as a window is wider than it is tall. A projection has no up.
    static func levelled(_ pts: [SIMD2<Float>]) -> [SIMD2<Float>] {
        let ok = pts.filter { $0.x.isFinite && $0.y.isFinite }
        guard ok.count > 2 else { return pts }
        let m = ok.reduce(SIMD2<Float>.zero, +) / Float(ok.count)
        var xx: Float = 0, xy: Float = 0, yy: Float = 0
        for p in ok { let d = p - m; xx += d.x * d.x; xy += d.x * d.y; yy += d.y * d.y }
        let a = 0.5 * atan2(2 * xy, xx - yy), c = cos(a), s = sin(a)
        return pts.map { p in
            guard p.x.isFinite, p.y.isFinite else { return .zero }
            let d = p - m
            return SIMD2(c * d.x + s * d.y, -s * d.x + c * d.y)
        }
    }

    /// The islands moved together: each from where it lies straight toward the largest, as far as it goes with
    /// `gap` cells of sea left around it, the nearest first. Points move with their island.
    static func gathered(_ pts: [SIMD2<Float>], gap: Int = 7) -> [SIMD2<Float>] {
        let s = side, g = grid(pts), f = field(pts, g)
        let (cells, of) = islands(f)
        guard cells.count > 1 else { return pts }
        // Work in cells on a larger canvas: an island can end up outside the old square.
        let big = s * 2, pad = s / 2
        var taken = [Bool](repeating: false, count: big * big)
        func center(_ c: [Int32]) -> SIMD2<Float> {
            var m = SIMD2<Float>.zero
            for i in c { m += SIMD2(Float(Int(i) % s), Float(Int(i) / s)) }
            return m / Float(c.count)
        }
        func put(_ c: [Int32], _ d: SIMD2<Int>) {
            for i in c {
                let x = Int(i) % s + d.x + pad, y = Int(i) / s + d.y + pad
                for yy in max(0, y - gap) ... min(big - 1, y + gap) { for xx in max(0, x - gap) ... min(big - 1, x + gap) { taken[yy * big + xx] = true } }
            }
        }
        func free(_ edge: [Int32], _ d: SIMD2<Int>) -> Bool {
            for i in edge {
                let x = Int(i) % s + d.x + pad, y = Int(i) / s + d.y + pad
                if x < 0 || y < 0 || x >= big || y >= big || taken[y * big + x] { return false }
            }
            return true
        }
        let home = center(cells[0])
        var shift = [SIMD2<Int>](repeating: .zero, count: cells.count)
        put(cells[0], .zero)
        let order = (1 ..< cells.count).sorted { a, b in
            let da = center(cells[a]) - home, db = center(cells[b]) - home
            return (da * da).sum() < (db * db).sum()
        }
        for i in order {
            let c = center(cells[i]), way = home - c, steps = max(1, Int((way * way).sum().squareRoot()))
            // Its own shore is enough to test with, and its size bounds the work.
            let edge = cells[i].filter { v in
                let x = Int(v) % s, y = Int(v) / s
                return x == 0 || y == 0 || x == s - 1 || y == s - 1 || of[Int(v) - 1] != of[Int(v)] || of[Int(v) + 1] != of[Int(v)]
                    || of[Int(v) - s] != of[Int(v)] || of[Int(v) + s] != of[Int(v)]
            }
            // Straight for home; where that way is taken, along the coast, a cell across or a cell down.
            var best = SIMD2<Int>.zero
            for _ in 0 ..< 2 * steps {
                let left = way - SIMD2(Float(best.x), Float(best.y)), far = max(abs(left.x), abs(left.y))
                guard far >= 1 else { break }
                let one = SIMD2(Int((left.x / far).rounded()), Int((left.y / far).rounded()))
                let across = SIMD2(one.x, 0), down = SIMD2(0, one.y)
                let tries = abs(left.x) >= abs(left.y) ? [one, across, down] : [one, down, across]
                guard let step = tries.first(where: { $0 != .zero && free(edge, best &+ $0) }) else { break }
                best = best &+ step
            }
            shift[i] = best
            put(cells[i], best)
        }
        return pts.map { p in
            let (x, y) = g.index(p), id = of[y * s + x]
            guard id > 0 else { return p }
            let d = shift[Int(id)]
            return p + SIMD2(Float(d.x), Float(d.y)) * g.cell
        }
    }

    // MARK: Places

    /// Each cell of land's peak, peaks that do not stand out joined to the one they lean on. Highest first.
    static func peaks(_ f: [Float], files: Int) -> (peaks: [Int32], of: [Int32]) {
        let s = side, unit = filesAtShore(files)
        func least(_ top: Float) -> Float { max(standout * top, chance * (top * unit).squareRoot() / unit) }
        let land = f.indices.filter { f[$0] >= 1 }.sorted { f[$0] != f[$1] ? f[$0] > f[$1] : $0 < $1 }
        var root = [Int32](repeating: -1, count: s * s)
        func find(_ i: Int32) -> Int32 {
            var r = i
            while root[Int(r)] != r { root[Int(r)] = root[Int(root[Int(r)])]; r = root[Int(r)] }
            return r
        }
        for c in land {
            let x = c % s, y = c / s
            var high: Int32 = -1
            var around: [Int32] = []
            for dy in -1 ... 1 { for dx in -1 ... 1 where dx != 0 || dy != 0 {
                let nx = x + dx, ny = y + dy
                guard nx >= 0, ny >= 0, nx < s, ny < s, root[ny * s + nx] >= 0 else { continue }
                let r = find(Int32(ny * s + nx))
                if !around.contains(r) { around.append(r) }
                if high < 0 || f[Int(r)] > f[Int(high)] { high = r }
            } }
            guard high >= 0 else { root[c] = Int32(c); continue }
            root[c] = high
            for r in around where r != high && f[Int(r)] - f[c] < least(f[Int(r)]) { root[Int(r)] = high }
        }
        var of = [Int32](repeating: -1, count: s * s), ids: [Int32: Int32] = [:], tops: [Int32] = []
        for c in land {
            let r = find(Int32(c))
            if ids[r] == nil { ids[r] = Int32(tops.count); tops.append(r) }
            of[c] = ids[r]!
        }
        return (tops, of)
    }

    /// The map of a projection. `vectors` are the first files' (the landmarks): what a place is about is asked of
    /// those among its files. `words` names the places; without it there are none.
    public static func make(_ projection: [ProjectionPoint], vectors: [Float], dim: Int, words: OmniTagger?) -> FolderMap {
        let at = gathered(levelled(projection.map(\.position)))
        let g = grid(at), land = field(at, g)
        let shown: Set<String> = [FileKind.image.rawValue, FileKind.video.rawValue, FileKind.scan.rawValue]
        let pictured = projection.map { shown.contains($0.kind) }
        var places: [Place] = []
        if let words, words.dim == dim, dim > 0 {
            for level in 0 ..< levels {
                let f = level == 0 ? land : field(at, g, spread: spread / Float(1 << level))
                places += named(at, pictured: pictured, g, f, level: level, vectors: vectors, dim: dim, words: words)
            }
        }
        var mn = SIMD2<Float>(repeating: .greatestFiniteMagnitude), mx = -mn
        for p in at { mn = pointwiseMin(mn, p); mx = pointwiseMax(mx, p) }
        let bounds = at.isEmpty ? (SIMD2<Float>.zero, SIMD2<Float>.one) : ((mn + mx) / 2, pointwiseMax(mx - mn, SIMD2(repeating: 1e-3)))
        var first: [Int32] = [], seen = Set<Int32>()
        for p in places { for r in p.middle where seen.insert(r).inserted { first.append(r) } }
        let rest = (0 ..< Int32(at.count)).filter { !seen.contains($0) }.map { (UInt32(bitPattern: $0) &* 2_654_435_769, $0) }.sorted { $0.0 < $1.0 }.map(\.1)
        let order = first + rest
        return FolderMap(positions: at, places: places, order: order, pictured: pictured, from: steps(at, order, pictured, g),
                         field: land, bounds: bounds, side: side, origin: g.origin, extent: g.extent)
    }

    /// How far apart pictures are at a step, as a share of the map: a zoom of 1.4 a step.
    private static func apart(_ step: Int) -> Float { 0.16 * pow(2, -Float(step) / 2) }
    private static let lastStep = 22

    /// The picture in each cell of a step's grid, -1 for none. THE LAST STEPS' GRIDS ARE NEARLY ALL EMPTY: the cells
    /// are a quarter as wide with every four steps, and two pictures close together wait to the last one, whose grid
    /// is 18,000 cells a side. As arrays the steps of ANY folder's map were 2.6 GB written and 1.3 GB held at once
    /// (2.5 with two files at one place), 0.7 s for 300 files. Past a million cells a grid is kept by cell.
    private struct Cells {
        private var all: [Int32]
        private var some: [Int: Int32] = [:]
        init(_ count: Int, holding files: Int) {
            all = count <= 1 << 20 ? [Int32](repeating: -1, count: count) : []
            if all.isEmpty { some.reserveCapacity(files) }
        }
        subscript(i: Int) -> Int32 {
            get { all.isEmpty ? some[i] ?? -1 : all[i] }
            set { if all.isEmpty { some[i] = newValue } else { all[i] = newValue } }
        }
    }

    private static func steps(_ at: [SIMD2<Float>], _ order: [Int32], _ pictured: [Bool], _ g: Grid) -> [UInt8] {
        var out = [UInt8](repeating: 255, count: at.count), shown: [Int32] = [], waiting = order.filter { pictured[Int($0)] }
        for step in 0 ... lastStep where !waiting.isEmpty {
            // A cell holds one picture at most, so what is too near a file is in the cells around its own.
            let gap = apart(step) * g.extent, cell = gap / Float(2).squareRoot(), n = Int((g.extent / cell).rounded(.up)) + 1
            var grid = Cells(n * n, holding: shown.count + waiting.count)
            func place(_ r: Int32) -> (Int, Int) {
                let p = (at[Int(r)] - g.origin) / cell
                return (min(n - 1, max(0, Int(saturating: p.x))), min(n - 1, max(0, Int(saturating: p.y))))
            }
            for r in shown { let (x, y) = place(r); grid[y * n + x] = r }
            var left: [Int32] = []
            left.reserveCapacity(waiting.count)
            for r in waiting {
                let (x, y) = place(r), p = at[Int(r)]
                var clear = true
                search: for yy in max(0, y - 2) ... min(n - 1, y + 2) { for xx in max(0, x - 2) ... min(n - 1, x + 2) {
                    let q = grid[yy * n + xx]
                    if q >= 0 { let d = at[Int(q)] - p; if d.x * d.x + d.y * d.y < gap * gap { clear = false; break search } }
                } }
                if clear { grid[y * n + x] = r; out[Int(r)] = UInt8(step); shown.append(r) } else { left.append(r) }
            }
            waiting = left
        }
        for r in waiting { out[Int(r)] = UInt8(lastStep + 1) }
        return out
    }

    // MARK: What a view of it shows

    public struct Detail: Sendable, Equatable {
        /// Into `places`.
        public var names: [Int] = []
        /// Rows drawn as their picture (or, near enough, their icon).
        public var pictures: [Int32] = []
        /// Near enough to tell every file apart: each picture has its file's name under it.
        public var near = false
        public init() {}

        /// As much of it as is `map`'s. A detail names places and rows by their number in the map it was worked out
        /// for, and a view holds it a moment into the next map: SwiftUI runs `onChange` after the body that saw the
        /// change, so the map of a folder with no places was drawn once with the names of the folder before it.
        public func fitting(_ map: FolderMap) -> Detail {
            let places = map.places.indices, rows = map.positions.indices
            guard !names.allSatisfy(places.contains) || !pictures.allSatisfy({ rows.contains(Int($0)) }) else { return self }
            var d = self
            d.names = names.filter(places.contains)
            d.pictures = pictures.filter { rows.contains(Int($0)) }
            return d
        }
    }

    /// The level whose places a map zoomed in this far names.
    public static func level(zoom: Double) -> Int { zoom < 1.9 ? 0 : zoom < 4 ? 1 : 2 }

    /// WHAT THERE IS ROOM FOR in the part of the map between `lo` and `hi`, at `scale` points a unit: names first, the
    /// larger place first, then pictures at least `gap` apart that do not lie on a name.
    /// `size`: a place's width and height in points, its picture and its name together. `near`: at most this many
    /// files in view and each gets its icon and name.
    public func detail(lo: SIMD2<Float>, hi: SIMD2<Float>, scale: Float, level: Int, gap: Float = 60, near: Int = 48, most: Int = 160,
                       size: (Place) -> SIMD2<Float>) -> Detail {
        var out = Detail()
        guard scale > 0, scale.isFinite else { return out }
        func inside(_ p: SIMD2<Float>) -> Bool { p.x >= lo.x && p.y >= lo.y && p.x <= hi.x && p.y <= hi.y }
        var count = 0
        for p in positions where inside(p) { count += 1; if count > near { break } }
        out.near = count <= near
        var rects: [(c: SIMD2<Float>, h: SIMD2<Float>)] = []   // in points
        for (i, p) in places.enumerated() where p.level == level && inside(p.at) {
            let c = p.at * scale, h = size(p) / 2
            if rects.contains(where: { abs($0.c.x - c.x) < $0.h.x + h.x + 6 && abs($0.c.y - c.y) < $0.h.y + h.y + 4 }) { continue }
            rects.append((c, h)); out.names.append(i)
        }
        let own = Set(out.names.map { places[$0].picture }), half = gap * 0.34
        func onName(_ c: SIMD2<Float>) -> Bool { rects.contains { abs($0.c.x - c.x) < $0.h.x + half && abs($0.c.y - c.y) < $0.h.y + half } }
        guard !out.near else {
            // Few enough for all of them, a picture with its name under it needing the room of both.
            var taken: [SIMD2<Float>] = []
            for r in order where inside(positions[Int(r)]) && !own.contains(r) {
                let c = positions[Int(r)] * scale
                if onName(c) || taken.contains(where: { abs($0.x - c.x) < gap * 1.7 && abs($0.y - c.y) < gap * 1.2 }) { continue }
                taken.append(c); out.pictures.append(r)
            }
            return out
        }
        // The last step whose pictures are far enough apart here.
        let step = (2 * log2(0.16 * extent * scale / gap)).rounded(.down)
        guard step >= 0 else { return out }
        let upTo = UInt8(min(step, Float(Self.lastStep + 1)))
        for r in order where from[Int(r)] <= upTo && inside(positions[Int(r)]) && !own.contains(r) && !onName(positions[Int(r)] * scale) {
            out.pictures.append(r)
            if out.pictures.count >= most { break }
        }
        return out
    }

    /// The places of one field, largest first, each with its name.
    private static func named(_ at: [SIMD2<Float>], pictured: [Bool], _ g: Grid, _ f: [Float], level: Int, vectors: [Float], dim: Int, words: OmniTagger) -> [Place] {
        let s = side, (tops, of) = peaks(f, files: at.count)
        var files = [Int](repeating: 0, count: tops.count)
        let peak: [Int32] = at.map { p in
            let (x, y) = g.index(p), k = of[y * s + x]
            if k >= 0 { files[Int(k)] += 1 }
            return k
        }
        let order = tops.indices.filter { files[$0] >= fewest }.sorted { files[$0] != files[$1] ? files[$0] > files[$1] : $0 < $1 }
        var rank = [Int32](repeating: -1, count: tops.count)
        for (r, i) in order.enumerated() { rank[i] = Int32(r) }
        let place = peak.map { $0 < 0 ? $0 : rank[Int($0)] }
        var out = order.map { i -> Place in
            let c = Int(tops[i])
            return Place(name: "", at: g.origin + SIMD2(Float(c % s) + 0.5, Float(c / s) + 0.5) * g.cell, files: files[i], middle: [], level: level)
        }
        let (names, said) = name(place, places: out.count, vectors: vectors, dim: dim, words: words)
        // How much each of the files asked is what its place's name says. Not how much it is like the others there:
        // the picture nearest the middle of a place of animals, called "Bears", was an elephant.
        var near = [[(Float, Int32)]](repeating: [], count: out.count)
        vectors.withUnsafeBufferPointer { v in said.withUnsafeBufferPointer { a in
            for i in 0 ..< min(place.count, v.count / dim) where place[i] >= 0 {
                var c: Float = 0
                vDSP_dotpr(v.baseAddress! + i * dim, 1, a.baseAddress! + Int(place[i]) * dim, 1, &c, vDSP_Length(dim))
                near[Int(place[i])].append((c, Int32(i)))
            }
        } }
        for k in out.indices {
            out[k].name = names[k]
            let best = near[k].sorted { $0.0 != $1.0 ? $0.0 > $1.0 : $0.1 < $1.1 }
            out[k].middle = best.prefix(12).map(\.1)
            out[k].picture = best.first { pictured[Int($0.1)] }?.1 ?? -1
        }
        return out.filter { !$0.name.isEmpty }
    }

    /// WHAT A PLACE IS ABOUT, in one word: the word nearest to what its files have in common and the folder's do
    /// not. The mean of its files' vectors less the mean over the places, against the words of the model's own
    /// vocabulary embedded by the model (`OmniTagger`): no list of topics, no language singled out by a rule. A
    /// word already used on its level, or its synonym, is left to the larger place; the levels choose apart, so
    /// a place looked at from nearer keeps its name. With each name's own vector, a row a place.
    static func name(_ place: [Int32], places n: Int, vectors: [Float], dim: Int, words: OmniTagger) -> (names: [String], said: [Float]) {
        guard n > 0, words.dim == dim else { return (Array(repeating: "", count: n), Array(repeating: 0, count: n * max(0, dim))) }
        var mean = [Float](repeating: 0, count: n * dim), count = [Float](repeating: 0, count: n)
        let rows = min(place.count, vectors.count / dim)
        vectors.withUnsafeBufferPointer { v in mean.withUnsafeMutableBufferPointer { m in
            for i in 0 ..< rows where place[i] >= 0 {
                let k = Int(place[i])
                vDSP_vadd(v.baseAddress! + i * dim, 1, m.baseAddress! + k * dim, 1, m.baseAddress! + k * dim, 1, vDSP_Length(dim))
                count[k] += 1
            }
        } }
        func unit(_ x: ArraySlice<Float>) -> [Float] {
            let l = x.reduce(0) { $0 + $1 * $1 }.squareRoot()
            return l > 0 ? x.map { $0 / l } : Array(x)
        }
        var all = [Float](repeating: 0, count: dim)
        for k in 0 ..< n where count[k] > 0 {
            let u = unit(mean[k * dim ..< (k + 1) * dim])
            for d in 0 ..< dim { mean[k * dim + d] = u[d]; all[d] += u[d] }
        }
        let known = Float(max(1, count.filter { $0 > 0 }.count))
        for d in 0 ..< dim { all[d] /= known }
        if known > 1 { for k in 0 ..< n where count[k] > 0 {
            for d in 0 ..< dim { mean[k * dim + d] -= all[d] }
            let u = unit(mean[k * dim ..< (k + 1) * dim]); for d in 0 ..< dim { mean[k * dim + d] = u[d] }
        } }
        let scores = words.cosines(mean, rows: n)   // [n, V]
        let whole = NLEmbedding.wordEmbedding(for: .english)
        var used: [[Float]] = [], out = [String](repeating: "", count: n), said = [Float](repeating: 0, count: n * dim)
        for k in 0 ..< n where count[k] > 0 {
            let of = Array(scores[k * words.labels.count ..< (k + 1) * words.labels.count])
            let free = OmniTagger.topIndices(of, k: 40).filter { w in
                let row = words.row(w)
                return !used.contains { zip($0, row).reduce(0) { $0 + $1.0 * $1.1 } >= 0.6 }
            }
            guard let best = free.first else { continue }
            // THE START OF A WORD IS NOT A NAME. The vocabulary is a tokenizer's: "countert" is in it, of "countertop",
            // and lies where the whole word would. macOS knows which are words; the nearest of those is taken when
            // it says nearly as much. A place of code has none, and keeps "sqlite".
            let w = free.first { of[$0] >= Self.nearly * of[best] && (whole?.contains(words.labels[$0]) ?? true) } ?? best
            let row = words.row(w)
            used.append(row); out[k] = words.labels[w]
            said.replaceSubrange(k * dim ..< (k + 1) * dim, with: row)
        }
        return (out, said)
    }
}

private func pointwiseMin(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> { SIMD2(min(a.x, b.x), min(a.y, b.y)) }
private func pointwiseMax(_ a: SIMD2<Float>, _ b: SIMD2<Float>) -> SIMD2<Float> { SIMD2(max(a.x, b.x), max(a.y, b.y)) }
