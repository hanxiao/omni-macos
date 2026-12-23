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
        XCTAssertTrue(Set(cache).isSubset(of: outcome.settled), "gone paths with no rows were not settled")
        XCTAssertTrue(outcome.settled.contains(old + "/deep/a.txt"), "a path under a kept folder leaves with the folder")
        XCTAssertFalse(outcome.settled.contains(gone), "a file whose rows the cancel kept was settled")
        XCTAssertFalse(outcome.settled.contains(old), "a folder whose rows the cancel kept was settled")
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
        XCTAssertTrue(done.settled.isSuperset(of: [gone, old]), "a finished batch settles every gone path")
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

    /// Every folder at or under `top` and every file, as an install's events name them.
    private func events(_ top: URL) -> [String] {
        [top.path] + ((FileManager.default.enumerator(atPath: top.path)?.allObjects as? [String]) ?? []).map { top.path + "/" + $0 }
    }

    /// The folders whose `.omniignore` a walk reported: which folders were walked, and how often.
    private final class Walks: @unchecked Sendable {
        private let lock = NSLock(); private var seen: [String: Int] = [:]
        func note(_ dir: String) { lock.withLock { seen[dir, default: 0] += 1 } }
        func count(_ dir: String) -> Int { lock.withLock { seen[dir] ?? 0 } }
    }

    /// An install inside an excluded folder: each of its folders is an event of its own, and the walk
    /// of one had only the rules below it to go by, so it read all of it. A folder beside it is walked,
    /// the control, and only once although three of its folders were named.
    func testAnExcludedTreeIsNotWalkedAndAnotherOnlyOnce() throws {
        let (root, db) = try folder("excluded")
        let fm = FileManager.default
        for top in ["node_modules", "src"] {
            let deep = root.appendingPathComponent("\(top)/a/b/c")
            try fm.createDirectory(at: deep, withIntermediateDirectories: true)
            try "nothing\n".write(to: deep.appendingPathComponent(OmniIgnore.fileName), atomically: true, encoding: .utf8)
            try "words in \(top)".write(to: deep.appendingPathComponent("doc.txt"), atomically: true, encoding: .utf8)
        }
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        let walks = Walks()
        indexer.onPolicyFile = { walks.note($0) }
        var settings = IndexSettings(enabledKinds: [.text])
        settings.ignore = OmniIgnore(text: "node_modules/\n", bases: [root.path])
        let batch = events(root.appendingPathComponent("node_modules")) + events(root.appendingPathComponent("src"))
        let outcome = indexer.updateOutcome(paths: batch, settings: settings, roots: [root.path])
        let out = root.appendingPathComponent("node_modules/a/b/c").path, src = root.appendingPathComponent("src/a/b/c").path
        XCTAssertEqual(walks.count(out), 0, "a folder inside an excluded one was walked")
        XCTAssertEqual(walks.count(src), 1, "a tree was walked once for each of its folders")
        XCTAssertEqual(store.chunkCount(path: out + "/doc.txt"), 0)
        XCTAssertGreaterThan(store.chunkCount(path: src + "/doc.txt"), 0)
        XCTAssertTrue(Set(events(root.appendingPathComponent("node_modules"))).isSubset(of: outcome.settled))
    }

    /// A batch that changes may not wait for is cancelled again and again. Each one has to leave less to
    /// do: what was looked at and is current is not queued again, and a walked folder comes back as the
    /// files it still owes. Cancelled here at every first embed, as an endless stream of saves would.
    func testEveryCancelledBatchLeavesLessToDo() throws {
        let (root, db) = try folder("shrinks")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("old"), withIntermediateDirectories: true)
        let current = (0 ..< 60).map { root.appendingPathComponent("old/n\($0).txt") }
        for (i, f) in current.enumerated() { try "note \(i) already in the index".write(to: f, atomically: true, encoding: .utf8) }
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = IndexerStateTests.Fake()
        let indexer = Indexer(store: store, embedder: fake)
        let settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [root.path], settings: settings, roots: [root.path])

        let incoming = root.appendingPathComponent("copied/in")
        try fm.createDirectory(at: incoming, withIntermediateDirectories: true)
        let fresh = (0 ..< 700).map { incoming.appendingPathComponent("f\($0).txt") }
        for (i, f) in fresh.enumerated() { try "a copied file, number \(i)".write(to: f, atomically: true, encoding: .utf8) }
        fake.onTexts = { _ in indexer.cancel(.pause) }
        var pending = Set(current.map(\.path) + [root.appendingPathComponent("copied").path, incoming.path])
        var sizes: [Int] = []
        for _ in 0 ..< 40 where !pending.isEmpty {
            indexer.resetCancelled()
            let outcome = indexer.updateOutcome(paths: Array(pending), settings: settings, roots: [root.path])
            guard indexer.isCancelled else { pending = []; break }
            pending.subtract(outcome.settled); pending.formUnion(outcome.owed)
            XCTAssertTrue(pending.isDisjoint(with: current.map(\.path)), "a current file was queued again")
            XCTAssertFalse(pending.contains(incoming.path), "a folder already walked was queued again")
            if let last = sizes.last { XCTAssertLessThan(pending.count, last, "a cancelled batch came back as large as it went") }
            sizes.append(pending.count)
        }
        XCTAssertTrue(pending.isEmpty, "never finished: \(sizes)")
        XCTAssertGreaterThan(sizes.count, 1, "nothing was cancelled, so nothing was tested")
        for f in fresh { XCTAssertGreaterThan(store.chunkCount(path: f.path), 0, f.lastPathComponent) }
    }

    /// What a cancelled batch's folder still owes comes back as paths, and goes after what an event names: a
    /// save made meanwhile is embedded first, as when the folder itself came back.
    func testASaveGoesAheadOfWhatAFolderStillOwes() throws {
        let (root, db) = try folder("order")
        let fm = FileManager.default
        try fm.createDirectory(at: root.appendingPathComponent("in"), withIntermediateDirectories: true)
        for i in 0 ..< 300 { try "moved in, number \(i)".write(to: root.appendingPathComponent("in/f\(i).txt"), atomically: true, encoding: .utf8) }
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let fake = IndexerStateTests.Fake()
        let indexer = Indexer(store: store, embedder: fake)
        let settings = IndexSettings(enabledKinds: [.text])
        fake.onTexts = { _ in indexer.cancel(.pause) }
        let cut = indexer.updateOutcome(paths: [root.appendingPathComponent("in").path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(cut.owed.count, 200, "nothing was owed, so nothing was tested")
        let save = root.appendingPathComponent("save.txt")
        try "the save made meanwhile".write(to: save, atomically: true, encoding: .utf8)
        indexer.resetCancelled()
        nonisolated(unsafe) var seen: [String] = []
        let lock = NSLock()
        fake.onTexts = { t in lock.withLock { seen += t } }
        _ = indexer.updateOutcome(paths: cut.owed + [save.path], later: Set(cut.owed), settings: settings, roots: [root.path])
        let at = try XCTUnwrap(seen.firstIndex { $0.contains("the save made meanwhile") })
        XCTAssertLessThan(at, 100, "the save waited behind the folder")   // the first window's batches go by length
    }

    /// A folder the user added inside an excluded one is walked for itself: the walk of what holds them
    /// both stops at the excluded folder.
    func testAnAddedFolderBelowAnExcludedOneIsWalkedForItself() throws {
        let (root, db) = try folder("added")
        let top = root.appendingPathComponent("top"), mine = top.appendingPathComponent("out/mine")
        try FileManager.default.createDirectory(at: mine, withIntermediateDirectories: true)
        try "kept, though what holds it is not".write(to: mine.appendingPathComponent("k.txt"), atomically: true, encoding: .utf8)
        try "beside it".write(to: top.appendingPathComponent("out/x.txt"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        var settings = IndexSettings(enabledKinds: [.text])
        settings.ignore = OmniIgnore(text: "out/\n", bases: [root.path], kept: [root.path, mine.path])
        _ = indexer.updateOutcome(paths: [top.path, mine.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: mine.appendingPathComponent("k.txt").path), 0)
        XCTAssertEqual(store.chunkCount(path: top.appendingPathComponent("out/x.txt").path), 0)
    }

    /// A file indexed before its folder was excluded leaves on its next event, though nothing in there
    /// is looked at on the disk any more.
    func testAnIndexedFileInAFolderNowExcludedLeaves() throws {
        let (root, db) = try folder("nowout")
        let file = root.appendingPathComponent("out/x.txt")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "indexed before the rule".write(to: file, atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        var settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [file.path], settings: settings, roots: [root.path])
        XCTAssertGreaterThan(store.chunkCount(path: file.path), 0)
        settings.ignore = OmniIgnore(text: "out/\n", bases: [root.path])
        XCTAssertTrue(indexer.update(paths: [file.path], settings: settings, roots: [root.path]))
        XCTAssertEqual(store.chunkCount(path: file.path), 0)
    }

    /// The batch's answer is the single path's: inside an excluded folder exactly when the rules say so
    /// of the folder that holds it. With a folder added below an excluded one, which stays in.
    func testInsideAnExcludedFolderAgreesWithTheRules() {
        let root = "/r/home", kept = "/r/home/Library/Mobile"
        let rules = OmniIgnore(text: ".*\nnode_modules/\nLibrary/\n!keep.d/\n/only/here/\n", bases: [root], kept: [root, kept])
        let inside = rules.liesInExcludedFolder(roots: [root])
        var rng = SystemRandomNumberGenerator()
        let names = ["a", "b", ".git", "node_modules", "Library", "Mobile", "only", "here", "keep.d", "x.txt"]
        for _ in 0 ..< 4_000 {
            var folder = [root, kept].randomElement(using: &rng)!
            for _ in 0 ..< Int.random(in: 0 ... 5, using: &rng) { folder += "/" + names.randomElement(using: &rng)! }
            let want = folder != root && folder != kept && rules.isIgnoredIncludingAncestors(folder, isDir: true, root: root)
            XCTAssertEqual(inside(folder + "/f.txt", false), want, folder)
            // The folder that holds an added one is not dropped: it can be renamed, or its events lost.
            XCTAssertEqual(inside(folder, true), want && !(kept + "/").hasPrefix(folder + "/"), folder)
        }
        XCTAssertFalse(inside(kept, false), "the added folder's own event (a rename) comes from inside the excluded one")
        XCTAssertFalse(inside("/r/home/Library", true), "a rescan of what holds an added folder")
        XCTAssertFalse(inside("/r", true), "a folder above a root holds it")
        XCTAssertFalse(inside("/elsewhere/node_modules/x", false), "a path under no root")
        XCTAssertFalse(inside(root + "/node_modules", false), "the excluded folder itself is an event of its parent's")
    }
}
