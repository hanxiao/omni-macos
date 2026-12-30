import XCTest
@testable import OmniKit

/// The folder map (FolderMap): land where files are, islands gathered without losing what is near what, places where
/// files are many, and what there is room for at each zoom.
final class FolderMapTests: XCTestCase {
    /// Files in round clusters: `(center, files)`.
    private func clusters(_ c: [(SIMD2<Float>, Int)], kind: String = "image") -> [ProjectionPoint] {
        var s: UInt64 = 9
        func r() -> Float { s = s &* 6364136223846793005 &+ 1442695040888963407; return Float(s >> 40) / Float(1 << 24) - 0.5 }
        return c.enumerated().flatMap { k, v in (0 ..< v.1).map { i in ProjectionPoint(position: v.0 + SIMD2(r() + r(), r() + r()), path: "/m/\(k)/\(i).png", kind: kind) } }
    }

    /// Two files at one place wait for a step fine enough to tell them apart, and there is none: one is pictured and
    /// the other never. The grids of the steps they wait through are kept by cell (as arrays they were 2.5 GB at once).
    func testTwoFilesAtOnePlaceWaitToTheLastStep() {
        var pts = clusters([([0, 0], 2000), ([70, 10], 1000)])
        pts.append(ProjectionPoint(position: pts[0].position, path: "/m/copy.png", kind: "image"))
        let m = FolderMap.make(pts, vectors: [], dim: 0, words: nil)
        XCTAssertEqual(m.positions[0], m.positions[3000])
        let pair = [m.from[0], m.from[3000]].sorted()
        XCTAssertEqual(pair[1], 23, "the second of two at one place is never apart from the first")
        XCTAssertLessThan(pair[0], 23)
        // Everything else is pictured at some step, each cell of a step holding one.
        XCTAssertEqual(m.from.filter { $0 > 23 }.count, 0)
        for step in [0, 6, 12] {
            let shown = m.from.indices.filter { m.from[$0] <= UInt8(step) }
            XCTAssertEqual(Set(shown.map { "\(m.positions[$0])" }).count, shown.count, "two pictures at one place by step \(step)")
        }
    }

    func testIslandsAreGatheredAndWhatIsNearWhatInsideOneStays() {
        let pts = clusters([([0, 0], 300), ([60, 4], 200), ([-20, 70], 120), ([90, 90], 40)])
        let m = FolderMap.make(pts, vectors: [], dim: 0, words: nil)
        XCTAssertEqual(m.positions.count, pts.count)
        XCTAssertTrue(m.places.isEmpty, "places without words to name them")
        // Closer together: the same files on a smaller map.
        let was = FolderMap.grid(pts.map(\.position)).extent
        XCTAssertLessThan(m.extent, was * 0.75, "the sea between the islands was not taken out")
        // Inside an island every distance is what it was (turned as a whole, never bent).
        var at = 0
        for n in [300, 200, 120, 40] {
            for i in stride(from: at, to: at + n - 1, by: 7) {
                let a = pts[i].position - pts[i + 1].position, b = m.positions[i] - m.positions[i + 1]
                XCTAssertEqual((a * a).sum().squareRoot(), (b * b).sum().squareRoot(), accuracy: 0.01)
            }
            at += n
        }
        // And no two islands were pushed into one.
        let (cells, _) = FolderMap.islands(FolderMap.field(m.positions, FolderMap.grid(m.positions)))
        XCTAssertEqual(cells.count, 4)
    }

    func testAPeakThatHardlyStandsOutIsPartOfTheOneBesideIt() {
        // Two towns on one island with a clear valley between them; then the same with the valley filled.
        func places(_ c: [(SIMD2<Float>, Int)]) -> Int {
            let at = clusters(c).map(\.position)
            return FolderMap.peaks(FolderMap.field(at, FolderMap.grid(at)), files: at.count).peaks.count
        }
        // A wide map, so that a cluster is a place of it and not all of it.
        let far: (SIMD2<Float>, Int) = ([40, 0], 200)
        XCTAssertEqual(places([([0, 0], 400), ([4, 0], 400), far]), 3)
        XCTAssertEqual(places([([0, 0], 400), ([0.8, 0], 400), far]), 2)
        // An even crowd has peaks by chance: they are not places.
        XCTAssertLessThanOrEqual(places([([0, 0], 4_000)]), 12, "one even crowd was cut into places: 35 before chance was reckoned with")
    }

    /// A picture that is shown stays when the map is zoomed in: nothing blinks out as the pointer turns the wheel.
    func testZoomingInTakesNoPictureAway() {
        let pts = clusters([([0, 0], 500), ([5, 5], 400), ([30, 0], 200)])
        let m = FolderMap.make(pts, vectors: [], dim: 0, words: nil)
        let half = m.bounds.extent / 2, base = 900 / max(m.bounds.extent.x, m.bounds.extent.y)
        var before = Set<Int32>()
        for z in [1, 1.41, 2, 2.83, 4] as [Float] {
            let d = m.detail(lo: m.bounds.center - half, hi: m.bounds.center + half, scale: base * z, level: 0, near: 0, most: 5_000) { _ in .zero }
            let now = Set(d.pictures)
            XCTAssertTrue(before.isSubset(of: now), "\(before.subtracting(now).count) pictures left at \(z)x")
            XCTAssertGreaterThan(now.count, before.count)
            // None on top of another.
            let at = d.pictures.map { m.positions[Int($0)] * base * z }
            for i in at.indices { for j in at.indices where j > i { let q = at[i] - at[j]; XCTAssertGreaterThanOrEqual((q * q).sum(), 59.9 * 59.9) } }
            before = now
        }
    }

    func testOnlyFilesWithAPictureAreDrawnUntilThereAreFew() {
        let notes = clusters([([0, 0], 300)], kind: "text")
        let m = FolderMap.make(notes, vectors: [], dim: 0, words: nil), all = m.bounds.extent
        let far = m.detail(lo: m.bounds.center - all, hi: m.bounds.center + all, scale: 300, level: 0) { _ in .zero }
        XCTAssertEqual(far.pictures, []); XCTAssertFalse(far.near)
        let near = m.detail(lo: m.positions[0] - 0.12, hi: m.positions[0] + 0.12, scale: 4_000, level: 2) { _ in .zero }
        XCTAssertTrue(near.near); XCTAssertTrue(near.pictures.contains(0))
    }

    func testAMapOfNothingOneFileOrAFileWithNoPosition() {
        XCTAssertTrue(FolderMap.make([], vectors: [], dim: 0, words: nil).positions.isEmpty)
        let one = FolderMap.make([ProjectionPoint(position: [3, 4], path: "/a.png", kind: "image")], vectors: [], dim: 0, words: nil)
        XCTAssertEqual(one.positions.count, 1); XCTAssertGreaterThan(one.bounds.extent.x, 0)
        let bad = FolderMap.make([ProjectionPoint(position: [.nan, 1], path: "/a", kind: "image"), ProjectionPoint(position: [1, 1], path: "/b", kind: "image"),
                                  ProjectionPoint(position: [2, 3], path: "/c", kind: "image"), ProjectionPoint(position: [5, 3], path: "/d", kind: "image")], vectors: [], dim: 0, words: nil)
        XCTAssertTrue(bad.positions.allSatisfy { $0.x.isFinite && $0.y.isFinite })
    }

    /// The name is the word nearest to what a place's files have in common and the others' do not, each word once.
    func testAPlaceIsNamedForWhatSetsItApart() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("words-\(UUID().uuidString).cache")
        defer { try? FileManager.default.removeItem(at: url); try? FileManager.default.removeItem(at: url.deletingPathExtension().appendingPathExtension("prior")) }
        /// A word is its own direction; "file" is what every file is like.
        final class Words: Embedder, @unchecked Sendable {
            static let list = ["file", "boat", "cake", "horse"]
            let dim = 4
            func vec(_ t: String) -> [Float] { var v = [Float](repeating: 0, count: 4); v[Self.list.firstIndex(of: t) ?? 0] = 1; return v }
            func embedText(_ t: String, as type: OmniInputType) -> [Float] { vec(t) }
            func embedTextBatch(_ ts: [String], as type: OmniInputType) -> [[Float]] { ts.map(vec) }
            func embedImage(_ i: CGImage) -> [Float]? { nil }
            func embedVideoFrames(_ f: [CGImage]) -> [Float]? { nil }
            func embedAudio(_ u: URL) -> [Float]? { nil }
            func embedAudioMel(_ m: [Float], frames: Int) -> [Float]? { nil }
            func embedAudioMelBatch(_ m: [[Float]], frames: [Int]) -> [[Float]]? { nil }
        }
        let words = Words()
        XCTAssertTrue(OmniTagger.buildCache(labels: Words.list, embedder: words, to: url))
        let tagger = try XCTUnwrap(OmniTagger(cacheURL: url, dim: 4))
        // Mostly "file", a little of its own thing.
        let place = (0 ..< 90).map { Int32($0 / 30) }
        let vectors: [Float] = place.flatMap { k -> [Float] in var v: [Float] = [0.9, 0, 0, 0]; v[Int(k) + 1] = 0.436; return v }
        let (names, said) = FolderMap.name(place, places: 3, vectors: vectors, dim: 4, words: tagger)
        XCTAssertEqual(names, ["boat", "cake", "horse"])
        XCTAssertEqual(said, ["boat", "cake", "horse"].flatMap { words.vec($0) }, "what a place's picture is chosen by is its name")
    }
}
