import XCTest
@testable import OmniKit

/// The watcher batch that never finished (index.md): a batch of millions of gone paths was
/// cancelled by the event wait limit before it reached a file, put back whole, and classified again
/// by every retry. A cancelled batch now settles what it found gone with nothing left to do, and
/// sorting the gone paths is one pass over their bytes.
final class WatcherBacklogTests: XCTestCase {
    private func folder(_ name: String) throws -> (root: URL, db: URL) {
        var r = FileManager.default.temporaryDirectory.appendingPathComponent("\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: r, withIntermediateDirectories: true)
        if let rp = realpath(r.path, nil) { r = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let db = r.deletingLastPathComponent().appendingPathComponent("\(name)-db-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: true)
        let root = r
        addTeardownBlock { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: db) }
        return (root, db)
    }

    /// A batch cancelled after it sorted its gone paths: the ones with no rows are settled, the
    /// file and the folder whose rows the cancel kept are not, and those rows are still there.
    /// Before, nothing was settled: the app put every gone path back.
    func testACancelledBatchSettlesGonePathsWithNothingLeft() throws {
        let (root, db) = try folder("backlog")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("old/deep"), withIntermediateDirectories: true)
        try "kept until the batch finishes".write(to: root.appendingPathComponent("gone.txt"), atomically: true, encoding: .utf8)
        try "a file two levels down".write(to: root.appendingPathComponent("old/deep/a.txt"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = IndexerStateTests.Fake()
        let indexer = Indexer(store: store, embedder: fake)
        let settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [root.path], settings: settings, roots: [root.path])
        let gone = root.appendingPathComponent("gone.txt").path, old = root.appendingPathComponent("old").path
        XCTAssertGreaterThan(store.chunkCount(path: gone), 0)

        // A browser cache's worth of names that came and went, never indexed; the indexed file and
        // folder deleted; one new file, whose embed cancels the batch.
        try fm.removeItem(atPath: gone)
        try fm.removeItem(atPath: old)
        let cache = (0 ..< 200).map { root.appendingPathComponent("Cache_Data/f_\(String($0, radix: 16))").path }
        let fresh = root.appendingPathComponent("fresh.txt")
        try "a save waiting behind the batch".write(to: fresh, atomically: true, encoding: .utf8)
        fake.onTexts = { _ in indexer.cancel(.pause) }
        let outcome = indexer.updateOutcome(paths: cache + [gone, old, old + "/deep", old + "/deep/a.txt", fresh.path],
                                            settings: settings, roots: [root.path])
        XCTAssertTrue(indexer.isCancelled, "the batch was not cancelled where the test needs it")
        XCTAssertTrue(Set(cache).isSubset(of: outcome.settledGone), "gone paths with no rows were not settled")
        XCTAssertTrue(outcome.settledGone.contains(old + "/deep/a.txt"), "a path under a kept folder leaves with the folder")
        XCTAssertFalse(outcome.settledGone.contains(gone), "a file whose rows the cancel kept was settled")
        XCTAssertFalse(outcome.settledGone.contains(old), "a folder whose rows the cancel kept was settled")
        XCTAssertGreaterThan(store.chunkCount(path: gone), 0, "a cancel deleted what a rename's other half may need")
        XCTAssertTrue(store.hasRowsUnder(old))

        // The batch as the app puts it back finishes the job.
        indexer.resetCancelled()
        fake.onTexts = nil
        let again = [gone, old, fresh.path]
        let done = indexer.updateOutcome(paths: again, settings: settings, roots: [root.path])
        XCTAssertFalse(indexer.isCancelled)
        XCTAssertEqual(store.chunkCount(path: gone), 0)
        XCTAssertFalse(store.hasRowsUnder(old))
        XCTAssertGreaterThan(store.chunkCount(path: fresh.path), 0)
        XCTAssertEqual(done.settledGone, [gone, old], "a finished batch settles every gone path")
    }

    /// The byte pass picks the same topmost paths as the ancestor walk it replaced (kept here as the
    /// reference): trees, roots and folders above them that absorb nothing, a trailing "/", names
    /// that are not ASCII, prefixes that are not path boundaries.
    func testTopmostMatchesTheAncestorWalk() throws {
        let (base, _) = try folder("topmost")
        let rootA = base.appendingPathComponent("a").path, rootB = base.appendingPathComponent("b/inner").path
        try FileManager.default.createDirectory(atPath: rootA, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(atPath: rootB, withIntermediateDirectories: true)
        let roots = [rootA, rootB]
        func reference(_ gone: Set<String>) -> Set<String> {
            let protected = { (p: String) in roots.contains { $0 == p || $0.hasPrefix(p + "/") } }
            let absorbing = gone.filter { !protected($0) }
            return gone.filter { p in
                var q = (p as NSString).deletingLastPathComponent
                while q.count > 1 {
                    if absorbing.contains(q) { return false }
                    q = (q as NSString).deletingLastPathComponent
                }
                return true
            }
        }
        var rng = SystemRandomNumberGenerator()
        let names = ["x", "y", "x-1", "x.txt", "é", "ü dir", "日本", "z"]
        for round in 0 ..< 40 {
            var gone = Set<String>()
            for _ in 0 ..< 60 {
                var p = [rootA, rootB, base.path, base.appendingPathComponent("b").path].randomElement(using: &rng)!
                for _ in 0 ..< Int.random(in: 0 ... 4, using: &rng) { p += "/" + names.randomElement(using: &rng)! }
                gone.insert(p)
            }
            gone.insert(rootA + "/x/")   // a trailing "/" names the folder, not something in it
            let got = Set(Indexer.vanishedTopmost(gone, roots: roots))
            XCTAssertEqual(got, reference(gone), "round \(round)")
        }
    }

    func testLastComponentIsNSStringsWithoutNSString() {
        for p in ["", "/", "//", "/a", "/a/", "a", "a/b//", "/Users/x/é/ü file.txt", "/日本/語.md", "/a/.hidden"] {
            XCTAssertEqual(Indexer.lastComponent(p), (p as NSString).lastPathComponent, p)
        }
    }

    /// The batched probe answers as the single one did: a folder whose rows are two levels down, a
    /// folder that is only a prefix of one with rows, a file, a path that never existed.
    func testFoldersWithRowsInOneCall() throws {
        let (root, db) = try folder("withrows")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("top/mid/low"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("top2"), withIntermediateDirectories: true)
        try "deep text".write(to: root.appendingPathComponent("top/mid/low/f.txt"), atomically: true, encoding: .utf8)
        try "sibling text".write(to: root.appendingPathComponent("top2/g.txt"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        indexer.update(paths: [root.path], settings: IndexSettings(enabledKinds: [.text]), roots: [root.path])
        let ask = ["top", "top/mid", "top/mid/low", "to", "top/mid/low/f.txt", "nowhere", "top2"].map { root.appendingPathComponent($0).path }
        XCTAssertEqual(store.foldersWithRows(ask), ["top", "top/mid", "top/mid/low", "top2"].map { root.appendingPathComponent($0).path })
        // Past one slice of the queue.
        let many = (0 ..< 1_500).map { root.appendingPathComponent("nowhere/\($0)").path } + [root.appendingPathComponent("top2").path]
        XCTAssertEqual(store.foldersWithRows(many), [root.appendingPathComponent("top2").path])
    }
}
