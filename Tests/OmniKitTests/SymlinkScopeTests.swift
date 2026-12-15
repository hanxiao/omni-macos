import XCTest
@testable import OmniKit

/// A symlink inside an indexed folder is not a way out of it (issue #34). The crawl never followed
/// one; the watcher's path did, through stat(2): a link to a folder was walked at its target and
/// the files indexed under the target's own path, outside every folder the user chose.
final class SymlinkScopeTests: XCTestCase {
    private struct Bed { let base: URL, alpha: URL, beta: URL, store: VectorStore, indexer: Indexer, settings: IndexSettings }

    /// `alpha` is the indexed folder, `beta` beside it is not; `secret.md` is only in `beta`.
    private func bed() throws -> Bed {
        var base = FileManager.default.temporaryDirectory.appendingPathComponent("symlink-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        if let rp = realpath(base.path, nil) { base = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let alpha = base.appendingPathComponent("project-alpha", isDirectory: true)
        let beta = base.appendingPathComponent("project-beta", isDirectory: true)
        let db = base.appendingPathComponent("db", isDirectory: true)
        for d in [alpha, beta.appendingPathComponent("deep"), db] {
            try FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        }
        try "alpha's own notes".write(to: alpha.appendingPathComponent("notes.md"), atomically: true, encoding: .utf8)
        try "the membership list, only in beta".write(to: beta.appendingPathComponent("membership.md"), atomically: true, encoding: .utf8)
        try "beta's readme, two levels down".write(to: beta.appendingPathComponent("deep/README.md"), atomically: true, encoding: .utf8)
        let store = try VectorStore(dbURL: db.appendingPathComponent("index.sqlite"))
        let kept = base
        addTeardownBlock { store.close(); try? FileManager.default.removeItem(at: kept) }
        let indexer = Indexer(store: store, embedder: IndexerStateTests.Fake())
        let settings = IndexSettings(enabledKinds: [.text])
        indexer.update(paths: [alpha.path], settings: settings, roots: [alpha.path])
        XCTAssertGreaterThan(store.chunkCount(path: alpha.appendingPathComponent("notes.md").path), 0, "the bed did not index")
        return Bed(base: base, alpha: alpha, beta: beta, store: store, indexer: indexer, settings: settings)
    }

    private func assertNothingOfBeta(_ b: Bed, _ what: String, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(b.store.hasRowsUnder(b.beta.path), "\(what): the link's target was indexed under its own path", file: file, line: line)
        XCTAssertFalse(b.store.hasRowsUnder(b.alpha.appendingPathComponent("leak-link").path),
                       "\(what): the link's target was indexed under the link", file: file, line: line)
        XCTAssertEqual(b.store.fileCount(underFolder: b.alpha.path), 1, "\(what): the folder holds more than its own file", file: file, line: line)
    }

    /// The watcher reports a new link to a folder as a path that exists.
    func testALinkToAFolderIsNotWalked() throws {
        let b = try bed()
        let link = b.alpha.appendingPathComponent("leak-link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../project-beta")
        b.indexer.update(paths: [link], settings: b.settings, roots: [b.alpha.path])
        assertNothingOfBeta(b, "an event for the link")
    }

    /// A path through the link, as a caller that names files may give it.
    func testAPathThroughALinkIsNotIndexed() throws {
        let b = try bed()
        let link = b.alpha.appendingPathComponent("leak-link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../project-beta")
        b.indexer.update(paths: [link + "/membership.md", link + "/deep", link + "/deep/README.md"],
                         settings: b.settings, roots: [b.alpha.path])
        assertNothingOfBeta(b, "an event for a path through the link")
    }

    /// A link to one file outside the folder.
    func testALinkToAFileIsNotIndexed() throws {
        let b = try bed()
        let link = b.alpha.appendingPathComponent("membership-link.md").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../project-beta/membership.md")
        b.indexer.update(paths: [link], settings: b.settings, roots: [b.alpha.path])
        XCTAssertEqual(b.store.chunkCount(path: link), 0, "a link to a file outside the folder was indexed")
        assertNothingOfBeta(b, "an event for a link to a file")
    }

    /// The full pass, for the same tree: it never followed a link, and what an event indexed
    /// through one before this fix is swept by it.
    func testAFullPassKeepsToTheFolder() throws {
        let b = try bed()
        try FileManager.default.createSymbolicLink(atPath: b.alpha.appendingPathComponent("leak-link").path, withDestinationPath: "../project-beta")
        try FileManager.default.createSymbolicLink(atPath: b.alpha.appendingPathComponent("membership-link.md").path,
                                                   withDestinationPath: "../project-beta/membership.md")
        b.indexer.index(roots: [b.alpha], settings: b.settings) { _ in }
        assertNothingOfBeta(b, "a full pass")
    }

    /// A folder the user chose that is itself a link is still theirs: indexed, under the path the
    /// crawl gives its files.
    func testAnIndexedFolderThatIsALinkIsStillIndexed() throws {
        let b = try bed()
        let chosen = b.base.appendingPathComponent("chosen").path
        try FileManager.default.createSymbolicLink(atPath: chosen, withDestinationPath: "project-beta")
        b.indexer.update(paths: [chosen], settings: b.settings, roots: [chosen])
        XCTAssertGreaterThan(b.store.chunkCount(path: b.beta.appendingPathComponent("membership.md").path)
                             + b.store.chunkCount(path: chosen + "/membership.md"), 0, "a chosen folder that is a link was not indexed")
    }

    /// A folder replaced by a link to where it went (moved to another disk, a link left behind):
    /// its files are no longer the folder's, and their rows leave with the event, not at the next pass.
    func testAFolderReplacedByALinkLosesItsRows() throws {
        let b = try bed()
        let sub = b.alpha.appendingPathComponent("archive")
        try FileManager.default.createDirectory(at: sub, withIntermediateDirectories: true)
        try "an archived note".write(to: sub.appendingPathComponent("old.md"), atomically: true, encoding: .utf8)
        b.indexer.update(paths: [sub.path], settings: b.settings, roots: [b.alpha.path])
        XCTAssertGreaterThan(b.store.chunkCount(path: sub.appendingPathComponent("old.md").path), 0)
        let moved = b.base.appendingPathComponent("elsewhere")
        try FileManager.default.moveItem(at: sub, to: moved)
        try FileManager.default.createSymbolicLink(atPath: sub.path, withDestinationPath: moved.path)
        b.indexer.update(paths: [sub.path], settings: b.settings, roots: [b.alpha.path])
        XCTAssertFalse(b.store.hasRowsUnder(sub.path), "rows under a folder that is now a link were kept")
        XCTAssertFalse(b.store.hasRowsUnder(moved.path), "the link's target was indexed")
        XCTAssertEqual(b.store.fileCount(underFolder: b.alpha.path), 1)
    }

    // MARK: - Rows an older build left outside the folders (StrayScan)

    /// What an older build stored through a link: under the target's own path, under the link, and
    /// one file beside the folders. With no roots given, update() follows links as it always did.
    private func leaked() throws -> (bed: Bed, loose: String) {
        let b = try bed()
        let link = b.alpha.appendingPathComponent("leak-link").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: "../project-beta")
        let loose = b.base.appendingPathComponent("loose.md").path
        try "a file beside the folders".write(toFile: loose, atomically: true, encoding: .utf8)
        b.indexer.update(paths: [b.beta.path, loose], settings: b.settings, roots: [])
        XCTAssertTrue(b.store.hasRowsUnder(b.beta.path), "the leak was not planted")
        XCTAssertGreaterThan(b.store.chunkCount(path: loose), 0, "the loose file was not planted")
        return (b, loose)
    }

    func testStraysAreFoundOutsideTheFolders() throws {
        let (b, loose) = try leaked()
        let found = b.store.strays(outside: [b.alpha.path])
        XCTAssertEqual(found.folders, [b.beta.path], "the folder that is no source, whole")
        XCTAssertEqual(found.files, [loose], "the one file in a folder above a source")
        // Each find removed the way the app removes it, and nothing else.
        for f in found.folders { XCTAssertTrue(b.store.deleteUnderFolder(f)) }
        XCTAssertTrue(b.store.deletePaths(Set(found.files)))
        XCTAssertFalse(b.store.hasRowsUnder(b.beta.path))
        XCTAssertEqual(b.store.chunkCount(path: loose), 0)
        XCTAssertGreaterThan(b.store.chunkCount(path: b.alpha.appendingPathComponent("notes.md").path), 0, "a source's own file went")
        XCTAssertTrue(b.store.strays(outside: [b.alpha.path]).isEmpty, "something was left for a second scan")
    }

    /// Controls: nothing covered is not "everything is a stray", every source covered finds nothing,
    /// and a folder above the sources covers them all.
    func testStraysNeedSomethingCoveredAndLeaveSourcesAlone() throws {
        let (b, _) = try leaked()
        XCTAssertTrue(b.store.strays(outside: []).isEmpty, "no folders read as every row being a stray")
        XCTAssertTrue(b.store.strays(outside: ["/"]).isEmpty)
        XCTAssertTrue(b.store.strays(outside: [b.base.path]).isEmpty, "a folder above them all covers them")
        XCTAssertEqual(b.store.strays(outside: [b.beta.path]).folders, [b.alpha.path], "the other way round")
        XCTAssertEqual(b.store.strays(outside: [b.alpha.path], limit: 1).folders.count
                       + b.store.strays(outside: [b.alpha.path], limit: 1).files.count, 1, "the limit")
    }

    func testVerdicts() {
        let covered = ["/Users/x/Documents", "/Volumes/d/backup", "/Users/x/Caf\u{E9}"]
        func v(_ dir: String) -> (StrayScan.Verdict, String, Bool) {
            let s = StrayScan.verdict(dir, covered: covered); return (s.verdict, s.resume.from, s.resume.inclusive)
        }
        func check(_ dir: String, _ verdict: StrayScan.Verdict, _ from: String, _ inclusive: Bool, line: UInt = #line) {
            let got = v(dir)
            XCTAssertEqual(got.0, verdict, dir, line: line)
            XCTAssertEqual(got.1.utf8.elementsEqual(from.utf8), true, "\(dir): resumes from \(got.1)", line: line)
            XCTAssertEqual(got.2, inclusive, dir, line: line)
        }
        check("/Users/x/Documents", .covered, "/Users/x/Documents", false)          // "Documents (old)" sorts before "Documents/"
        check("/Users/x/Documents/a/b", .covered, "/Users/x/Documents0", true)       // past the whole tree
        check("/Users/x/Documents (old)/a", .folder("/Users/x/Documents (old)"), "/Users/x/Documents (old)0", true)
        check("/Users/x/Documents0", .folder("/Users/x/Documents0"), "/Users/x/Documents0", false)
        check("/Users/x/Documents0/a", .folder("/Users/x/Documents0"), "/Users/x/Documents00", true)
        check("/Users/y", .folder("/Users/y"), "/Users/y", false)                    // "/Users/y-old" is next, and is not under it
        check("/Users/x", .filesIn("/Users/x"), "/Users/x", false)                   // above a source
        check("/Users", .filesIn("/Users"), "/Users", false)
        check("/", .filesIn("/"), "/", false)
        check("/private/tmp/c/s", .folder("/private"), "/private0", true)            // the shallowest folder holding no source
        check("/Users/y/z", .folder("/Users/y"), "/Users/y0", true)
        check("/Volumes/d", .filesIn("/Volumes/d"), "/Volumes/d", false)
        check("/Volumes/e/backup", .folder("/Volumes/e"), "/Volumes/e0", true)
        // The same name in another normal form is the same folder, and is passed one directory at a time.
        check("/Users/x/Cafe\u{301}/menu", .covered, "/Users/x/Cafe\u{301}/menu", false)
        check("/Users/x/Cafe\u{301}", .covered, "/Users/x/Cafe\u{301}", false)
    }

    /// The same rule as the one that is proved. Proofs/Fixtures/StrayVerdicts.lean answers these
    /// cases with the definition Proofs/Omni/StrayScan.lean's theorems are about, a line per list of
    /// covered folders: the folders, and a digest of the verdict on every directory below.
    func testVerdictsAreTheProvedOnes() throws {
        let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("Fixtures/stray_verdicts.txt")
        let names = ["a", "a-", "a.", "a0", "ab", "b"]   // "a-" and "a." sort before "a/", "a0" and "ab" after
        let one = names.map { "/" + $0 }
        let two = one.flatMap { d in names.map { d + "/" + $0 } }
        let dirs = ["/"] + one + two + two.flatMap { d in names.map { d + "/" + $0 } }
        let lines = try String(contentsOf: url, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(lines.count, 145)
        for line in lines {
            let f = line.split(separator: "\t", omittingEmptySubsequences: false).map(String.init)
            let covered = f[0].isEmpty ? [] : f[0].components(separatedBy: ",")
            var h: UInt64 = 14695981039346656037
            func add(_ s: String) { for b in s.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 } }
            for d in dirs {
                let (verdict, resume) = StrayScan.verdict(d, covered: covered)
                switch verdict {
                case .covered: add("C\n")
                case .folder(let a): add("F" + a + "\n")
                case .filesIn(let x): add("D" + x + "\n")
                }
                add(resume.from + "\n" + (resume.inclusive ? "1\n" : "0\n"))
            }
            XCTAssertEqual(String(h), f[1], "covered \(covered)")
        }
    }

    /// The scan against the definition, on generated trees: what it removes is exactly the files
    /// of the directories no covered folder holds, whatever the names and the order of the bytes.
    func testTheScanRemovesExactlyWhatIsOutside() {
        var rng = SystemRandomNumberGenerator()
        let names = ["a", "b", "a0", "a ", "a-", "a.b", "b0", "0", "z", "a\u{E9}"]
        for round in 0 ..< 400 {
            func path(_ depth: Int) -> String { (0 ..< depth).map { _ in "/" + names.randomElement(using: &rng)! }.joined() }
            var dirs = Set((0 ..< Int.random(in: 1 ... 40, using: &rng)).map { _ in path(Int.random(in: 1 ... 4, using: &rng)) })
            if round % 5 == 0 { dirs.insert("/") }
            let covered = Array(Set((0 ..< Int.random(in: 1 ... 4, using: &rng)).map { _ in path(Int.random(in: 1 ... 3, using: &rng)) }))
            // The directory table in the order SQLite keeps it: by bytes.
            let table = dirs.sorted { $0.utf8.lexicographicallyPrecedes($1.utf8) }
            var removed = Set<String>()
            var resume = StrayScan.Resume(from: "/", inclusive: true)
            var steps = 0
            while let dir = table.first(where: { d in
                resume.inclusive ? !d.utf8.lexicographicallyPrecedes(resume.from.utf8) : resume.from.utf8.lexicographicallyPrecedes(d.utf8)
            }) {
                steps += 1
                let step = StrayScan.verdict(dir, covered: covered)
                resume = step.resume
                switch step.verdict {
                case .covered: break
                case .folder(let f):
                    // deleteUnderFolder: the folder and what is under it, by bytes.
                    for d in table where d == f || d.utf8.starts(with: (f + "/").utf8) { removed.insert(d) }
                case .filesIn(let d): removed.insert(d)
                }
                XCTAssertLessThanOrEqual(steps, table.count, "the scan met a directory twice")
                if steps > table.count { return }
            }
            let outside = Set(table.filter { d in !covered.contains { RootScope.covers($0, d) } })
            XCTAssertEqual(removed, outside, "round \(round): covered \(covered) wrongly removed \(removed.subtracting(outside).sorted()) missed \(outside.subtracting(removed).sorted())")
            if removed != outside { return }
        }
    }
}
