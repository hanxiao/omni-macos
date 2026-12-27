import Foundation
import SQLite3

/// Filename lexical channel: a contentless FTS5 index over file BASENAMES, kept in its own sidecar
/// database with its own connection.
///
/// Why this exists. Retrieval was dense-only, and the filename was never embedded: the text path
/// embeds chunk text, and media paths embed pixels or mel frames and keep the name only as a
/// display snippet. Measured on a 993,854-chunk index, that makes an image, audio or video file
/// unretrievable by its own name at any k - 0 of 55 sampled media filenames appeared in the top 40.
/// Typed filenames overall reached the top 10 for 44.7% of queries; rare exact tokens for 22.8%.
/// Dense embeddings are weakest exactly where a file manager is used hardest.
///
/// Why basenames only. Full chunk text is not stored - the schema keeps a 220-character snippet,
/// which is 12.2% of a chunk - so a chunk-level lexical index would be mostly blind unless the
/// corpus were re-extracted, and it measured 0.75 GB against 2.41 MB for this one. The narrow index
/// is derivable entirely from data already in the store, so it needs no re-index and no migration.
///
/// Why a separate connection and file. The query must not run inside the store's serial queue: at
/// 1.19 ms p50 it would be added to the lock hold on every keystroke, on the same queue the indexer
/// writes on. A sidecar also means a corrupt or missing file degrades to dense-only rather than
/// failing the store.
final class LexicalIndex: @unchecked Sendable {
    /// OMNI_LEXICAL=0 disables the channel entirely; search then behaves exactly as before it existed.
    /// PAPER LEVER (var, not let): the paper suite pins it OFF for every vector case - the filename
    /// channel is a corpus statistic, and leaving it on would perturb the search timings it measures.
    nonisolated(unsafe) static var enabled = ProcessInfo.processInfo.environment["OMNI_LEXICAL"] != "0"

    /// Version of the TERMS this file derives from a basename. Bump it whenever that recipe
    /// changes; the sidecar then rebuilds once on the next open. It is not a schema version - the
    /// schema is unchanged - and it costs nothing but one name-index rebuild, never a re-embed.
    ///   1: basename, separator-softened, camelCase-split, extension as its own term, CJK bigrams
    ///      for runs up to 6 characters.
    ///   2: CJK bigrams for runs of any real length (the 6-character cap was a query-side guard
    ///      that never belonged on the index).
    static let termRecipe = 2

    private let url: URL
    private let lock = NSLock()
    /// Serialises refreshes. A refresh scans on its own read connection and takes `lock` only to
    /// write, so lookups wait for a write batch, never for the scan.
    private let refreshLock = NSLock()
    private var db: OpaquePointer?
    private var ready = false
    private(set) var fileCount = 0

    init(indexURL: URL) {
        self.url = indexURL.deletingLastPathComponent()
            .appendingPathComponent(indexURL.lastPathComponent + ".names")
    }

    deinit { if let db { sqlite3_close(db) } }

    /// True when FTS5 is compiled into the linked SQLite. Not guaranteed on every deployment target,
    /// so it is probed once rather than assumed; a false result leaves the channel permanently off.
    /// For the other FTS5 sidecar (IDIndex), which has the same dependency.
    static var fts5Present: Bool { fts5Available }

    private static let fts5Available: Bool = {
        var probe: OpaquePointer?
        guard sqlite3_open(":memory:", &probe) == SQLITE_OK else { return false }
        defer { sqlite3_close(probe) }
        return sqlite3_exec(probe, "CREATE VIRTUAL TABLE t USING fts5(x);", nil, nil, nil) == SQLITE_OK
    }()

    /// SQLite 3.43+: a contentless table that can delete a row by rowid alone. Without it a delete
    /// has to re-supply the exact text that was indexed - which `indexedText` derives through
    /// Swift's Unicode tables, so an OS update could make a delete miss its postings - and the
    /// sidecar can only be rebuilt whole. It cannot be combined with `columnsize=0`.
    static let contentlessDelete: Bool = {
        var probe: OpaquePointer?
        guard sqlite3_open(":memory:", &probe) == SQLITE_OK else { return false }
        defer { sqlite3_close(probe) }
        return sqlite3_exec(probe, "CREATE VIRTUAL TABLE t USING fts5(x, content='', contentless_delete=1);"
                                   + "INSERT INTO t(rowid, x) VALUES(1, 'a b');"
                                   + "DELETE FROM t WHERE rowid = 1;", nil, nil, nil) == SQLITE_OK
    }()
    /// What the `names` table was created as; a sidecar built as anything else is rebuilt once.
    static var tableLayout: String { contentlessDelete ? "cd1" : "c0" }

    /// Build or refresh the sidecar from the paths already in the store. Cheap enough to do on a
    /// background queue at open: 0.85 s and 2.41 MB for 135,943 files, measured. `stamp` is the
    /// store's mutation generation; a matching stamp means the sidecar is current and nothing runs.
    func rebuildIfStale(paths: @autoclosure () -> [String], stamp: Int64) {
        guard Self.enabled, Self.fts5Available else { return }
        refreshLock.lock(); defer { refreshLock.unlock() }
        switch prepare(stamp: stamp) {
        case .current: return
        case .incremental: refreshIncrementally(paths: paths(), stamp: stamp)
        case .full: fullRebuild(paths: paths(), stamp: stamp)
        }
    }

    /// Take in what changed since the generation this sidecar is at, and nothing else: files that came and files that went.
    /// False when it is not at `base` (a launch, a refresh that failed): then the paths are compared, all of them.
    ///
    /// Until 2026-12-26 they always were. On 2M files that is a String each, a hash, two sorts and a read of the whole table,
    /// about once a minute for as long as anything at all was saved, nearly always to find that no file had come or gone.
    ///
    /// Names of files that went are taken out some hundred at a time: finding one means reading the table through. Until then
    /// they are only left out of what `match` answers, and the stamp on disk stays at the generation it is true of.
    func refresh(added: [String], gone: [String], from base: Int64, to stamp: Int64) -> Bool {
        guard Self.enabled, Self.fts5Available else { return true }
        refreshLock.lock(); defer { refreshLock.unlock() }
        let found: [String]? = lock.withLock {
            guard ready, db != nil, current == base else { return nil }
            let new = added.filter { leaving.remove($0) == nil }
            leaving.formUnion(gone)
            if leaving.isEmpty { leavingSince = nil } else if leavingSince == nil { leavingSince = Date() }
            return new
        }
        guard let new = found else { return false }
        let t0 = Date()
        var out: [Int64] = []
        let leave = lock.withLock { leaving }
        if leave.count >= Self.leaveAtOnce || leavingSince.map({ -$0.timeIntervalSinceNow > Self.leaveAfter }) ?? false {
            out = ids(of: leave)
        }
        let done = lock.withLock { () -> Bool in
            exec("BEGIN IMMEDIATE;")
            var next = scalar("SELECT max(id) FROM pathmap;").flatMap(Int64.init) ?? 0
            guard remove(out), insert(new[...], after: &next) else { exec("ROLLBACK;"); ready = false; return false }
            if !out.isEmpty { leaving = []; leavingSince = nil }
            if leaving.isEmpty { exec("INSERT OR REPLACE INTO meta(k,v) VALUES('stamp','\(stamp)');") }
            exec("COMMIT;")
            fileCount += new.count - out.count
            current = stamp
            return true
        }
        if !new.isEmpty || !out.isEmpty {
            omniPerfLog(String(format: "lexical-refresh added=%d removed=%d waiting=%d %.0fms", new.count, out.count, leave.count, -t0.timeIntervalSinceNow * 1000))
        }
        return done
    }

    static let leaveAtOnce = 256, leaveAfter: TimeInterval = 900
    /// The generation this sidecar is at, once it has been brought there in this process.
    private var current: Int64?
    private var leaving = Set<String>(), leavingSince: Date?

    /// The rows of these paths: the table read through once, on a connection of its own, `lock` not held.
    private func ids(of paths: Set<String>) -> [Int64] {
        var rd: OpaquePointer?, st: OpaquePointer?, out: [Int64] = []
        defer { sqlite3_finalize(st); sqlite3_close(rd) }
        guard sqlite3_open_v2(url.path, &rd, SQLITE_OPEN_READONLY, nil) == SQLITE_OK,
              sqlite3_prepare_v2(rd, "SELECT id, path FROM pathmap;", -1, &st, nil) == SQLITE_OK else { return [] }
        let wanted = Set(paths.map { Self.pathHash($0.utf8) })
        while sqlite3_step(st) == SQLITE_ROW {
            guard let c = sqlite3_column_text(st, 1) else { continue }
            if wanted.contains(Self.pathHash(UnsafeBufferPointer(start: c, count: Int(sqlite3_column_bytes(st, 1))))) { out.append(sqlite3_column_int64(st, 0)) }
        }
        return out
    }

    /// Both in the caller's transaction, `lock` held.
    private func remove(_ ids: some Collection<Int64>) -> Bool {
        guard !ids.isEmpty else { return true }
        var del: OpaquePointer?, delMap: OpaquePointer?
        sqlite3_prepare_v2(db, "DELETE FROM names WHERE rowid = ?;", -1, &del, nil)
        sqlite3_prepare_v2(db, "DELETE FROM pathmap WHERE id = ?;", -1, &delMap, nil)
        defer { sqlite3_finalize(del); sqlite3_finalize(delMap) }
        for id in ids {
            sqlite3_reset(del); sqlite3_bind_int64(del, 1, id)
            sqlite3_reset(delMap); sqlite3_bind_int64(delMap, 1, id)
            guard sqlite3_step(del) == SQLITE_DONE, sqlite3_step(delMap) == SQLITE_DONE else { return false }
        }
        return true
    }

    private func insert(_ paths: some Collection<String>, after id: inout Int64) -> Bool {
        guard !paths.isEmpty else { return true }
        let T = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var ins: OpaquePointer?, insMap: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO names(rowid, name) VALUES(?,?);", -1, &ins, nil)
        sqlite3_prepare_v2(db, "INSERT INTO pathmap(id, path) VALUES(?,?);", -1, &insMap, nil)
        defer { sqlite3_finalize(ins); sqlite3_finalize(insMap) }
        for p in paths {
            id += 1
            sqlite3_reset(ins); sqlite3_bind_int64(ins, 1, id)
            sqlite3_bind_text(ins, 2, Self.indexedText(forPath: p), -1, T)
            sqlite3_reset(insMap); sqlite3_bind_int64(insMap, 1, id)
            sqlite3_bind_text(insMap, 2, p, -1, T)
            guard sqlite3_step(ins) == SQLITE_DONE, sqlite3_step(insMap) == SQLITE_DONE else { return false }
        }
        return true
    }

    private enum Plan { case current, incremental, full }

    /// Open, bring the schema to this build's shape, and decide how much work the stamp needs.
    private func prepare(stamp: Int64) -> Plan {
        lock.lock(); defer { lock.unlock() }
        if db == nil { sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil) }
        guard db != nil else { return .current }
        exec("PRAGMA journal_mode=WAL;"); exec("PRAGMA synchronous=OFF;")
        // RECLAIM ON OPEN. A passive checkpoint (which is all autocheckpoint ever runs) copies WAL
        // frames back into the database and then REUSES the file - it never shortens it. So the
        // sidecar's WAL only ever ratchets up to the largest rebuild it has ever done and stays
        // there: measured at 3.1 GB against a 171 MB database, seventeen times the size of the thing
        // it journals. TRUNCATE is the mode that actually returns the space, and it is cheap here
        // (single connection, no other reader, and the database itself is small).
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
        exec("CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);")
        // contentless (content='') plus columnsize=0: we never read the text back, only the rowid,
        // so FTS5 stores the term index and nothing else. This is what keeps it at 2.4 MB.
        // A table created by another layout (an older build, or a machine whose SQLite lacked
        // contentless_delete) is dropped and rebuilt once; the empty pathmap forces the full arm.
        if scalar("SELECT v FROM meta WHERE k='layout';") != Self.tableLayout {
            exec("DROP TABLE IF EXISTS names;")
            exec("DELETE FROM pathmap;")
        }
        exec(Self.contentlessDelete
             ? "CREATE VIRTUAL TABLE IF NOT EXISTS names USING fts5(name, content='', contentless_delete=1);"
             : "CREATE VIRTUAL TABLE IF NOT EXISTS names USING fts5(name, content='', columnsize=0);")
        exec("CREATE TABLE IF NOT EXISTS pathmap(id INTEGER PRIMARY KEY, path TEXT NOT NULL);")
        // 0.7.2 briefly wrote pathmap(id, dir_id, name) plus a dirs table. CREATE IF NOT EXISTS
        // leaves such a file alone, and every lookup below selects m.path, so it would fail for
        // good. Put the table back to the shape this code reads; the empty-pathmap arm of the
        // stamp check then rebuilds it. A sidecar from any other version has `path` and is
        // untouched by this.
        if scalar("SELECT count(*) FROM pragma_table_info('pathmap') WHERE name='path';") == "0" {
            exec("DROP TABLE IF EXISTS pathmap;")
            exec("DROP TABLE IF EXISTS dirs;")
            exec("CREATE TABLE pathmap(id INTEGER PRIMARY KEY, path TEXT NOT NULL);")
        }
        // The stamp says the PATHS are unchanged. It says nothing about whether the terms we
        // derive from them are still the ones this build wants, so a change to the term recipe
        // needs its own version or every existing sidecar keeps serving the old terms forever.
        let built = scalar("SELECT count(*) FROM pathmap;").flatMap(Int.init) ?? 0
        let sameRecipe = scalar("SELECT v FROM meta WHERE k='recipe';") == String(Self.termRecipe)
        if scalar("SELECT v FROM meta WHERE k='stamp';") == String(stamp), sameRecipe, built > 0 {
            fileCount = built
            ready = true
            current = stamp; leaving = []; leavingSince = nil
            return .current
        }
        // A changed file set is a DIFF, not a rebuild: a full rebuild is ~60 s of one core on a
        // 2.7M-file index, and every launch after a session that wrote anything paid it, with
        // filename matches missing until it finished. The full arm is for a new recipe, a new
        // layout, an empty sidecar, or a SQLite that cannot delete by rowid.
        return sameRecipe && built > 0 && Self.contentlessDelete ? .incremental : .full
    }

    private func fullRebuild(paths all: [String], stamp: Int64) {
        lock.lock(); defer { lock.unlock() }
        guard let db else { return }
        let t0 = Date()
        exec("BEGIN IMMEDIATE;")
        // RESET THE TERM INDEX THE ONLY WAY FTS5 ACCEPTS. `DELETE FROM names` fails on a
        // CONTENTLESS table - "table does not support scanning", because a plain DELETE has to
        // read each row back to know which postings to remove, and there are no rows to read. The
        // error was discarded (exec ignored its return code), so every rebuild APPENDED a second
        // full copy of the term index on top of the first; fts5 does not reject a duplicate rowid
        // on a contentless table.
        //
        // That is a correctness bug, not just a size one. `pathmap` is an ordinary table, so its
        // DELETE succeeded and its ids were reassigned by the new enumeration order - meaning a
        // surviving posting for rowid K resolved to WHATEVER FILE now holds id K. Measured on a
        // live 2,666,141-file sidecar that had rebuilt once: 90.4% of returned rows were the wrong
        // file (query "design" returning .ogg recordings), against 0.0% for the same paths built
        // fresh. The file was 984 MB against 487 MB fresh - exactly one extra copy.
        //
        // 'delete-all' is the documented reset for a contentless table and genuinely empties the
        // index, so the refill below starts clean. No schema and no file changes: a sidecar that
        // is already correct simply rebuilds as it always did.
        let reset = exec("INSERT INTO names(names) VALUES('delete-all');") && exec("DELETE FROM pathmap;")
        guard reset else {
            // FAIL CLOSED. A sidecar we could not clear would serve stale rowids, and a wrong file
            // is worse than no lexical channel at all: dense-only is exactly the pre-channel
            // behavior. Leave `ready` false and let the next open try again.
            exec("ROLLBACK;")
            ready = false
            return
        }
        var ins: OpaquePointer?, insMap: OpaquePointer?
        sqlite3_prepare_v2(db, "INSERT INTO names(rowid, name) VALUES(?,?);", -1, &ins, nil)
        sqlite3_prepare_v2(db, "INSERT INTO pathmap(id, path) VALUES(?,?);", -1, &insMap, nil)
        let T = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        for (i, p) in all.enumerated() {
            // Index the basename with its separators softened, so "OmniEngine.swift", "omni_engine"
            // and "omni-engine" all yield the same terms. The extension is kept as its own term so
            // "swift" or ".swift" matches.
            let terms = Self.indexedText(forPath: p)
            sqlite3_reset(ins); sqlite3_bind_int64(ins, 1, Int64(i + 1))
            sqlite3_bind_text(ins, 2, terms, -1, T); sqlite3_step(ins)
            sqlite3_reset(insMap); sqlite3_bind_int64(insMap, 1, Int64(i + 1))
            sqlite3_bind_text(insMap, 2, p, -1, T); sqlite3_step(insMap)
            // COMMIT IN BATCHES so the WAL cannot grow to hold the whole rebuild. One transaction
            // around 172k inserts is what produced the 3.1 GB file: FTS5 merges its b-tree several
            // times over the course of a build, and every rewrite of a page inside an open
            // transaction is another WAL frame that cannot be checkpointed until COMMIT. Committing
            // periodically lets autocheckpoint fold them back as we go.
            //
            // Safe to interrupt: `stamp` is written only at the very end, so a partial rebuild is
            // simply "stale" and the next open redoes it from the DELETEs above. `lock` is held for
            // the whole function, so no reader can observe a half-built index either.
            if (i + 1) % 20_000 == 0 { exec("COMMIT;"); exec("BEGIN IMMEDIATE;") }
        }
        sqlite3_finalize(ins); sqlite3_finalize(insMap)
        exec("INSERT OR REPLACE INTO meta(k,v) VALUES('recipe','\(Self.termRecipe)');")
        exec("INSERT OR REPLACE INTO meta(k,v) VALUES('layout','\(Self.tableLayout)');")
        exec("INSERT OR REPLACE INTO meta(k,v) VALUES('stamp','\(stamp)');")
        exec("COMMIT;")
        // And return the high-water mark to the filesystem now that the build is done, rather than
        // leaving a multi-GB file parked next to a small database until the next open.
        exec("PRAGMA wal_checkpoint(TRUNCATE);")
        // THE DATABASE FILE TOO, when the rebuild left most of it empty. The reset frees pages
        // without returning them, so a sidecar keeps its largest size for good: 1.03 GB after an
        // ignore rule dropped 2.4M of 2.7M files. Only past half free, so an ordinary rebuild
        // (which refills what it freed) never pays for a VACUUM.
        if let free = scalar("PRAGMA freelist_count;").flatMap(Int.init),
           let pages = scalar("PRAGMA page_count;").flatMap(Int.init), pages > 0, free * 2 > pages {
            exec("VACUUM;")
        }
        fileCount = all.count
        ready = true
        current = stamp; leaving = []; leavingSince = nil
        omniPerfLog(String(format: "lexical-rebuild files=%d %.2fs", all.count, -t0.timeIntervalSinceNow))
    }

    /// Bring the sidecar in line with `all` by inserting the paths it lacks and deleting the ones
    /// the store no longer has. Paths are compared by a 64-bit hash of their bytes (a collision
    /// between two live paths among millions is ~1e-7 and would only hide one name). The scan runs
    /// on a second, read-only connection without `lock`; writes take it in short batches.
    private func refreshIncrementally(paths all: [String], stamp: Int64) {
        let t0 = Date()
        var current: [(hash: UInt64, index: Int32)] = []
        current.reserveCapacity(all.count)
        for (i, p) in all.enumerated() { current.append((Self.pathHash(p.utf8), Int32(i))) }
        current.sort { $0.hash < $1.hash }

        var known: [(hash: UInt64, id: Int64)] = []
        var maxID: Int64 = 0
        var rd: OpaquePointer?
        guard sqlite3_open_v2(url.path, &rd, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else {
            sqlite3_close(rd); fullRebuild(paths: all, stamp: stamp); return
        }
        var st: OpaquePointer?
        if sqlite3_prepare_v2(rd, "SELECT id, path FROM pathmap;", -1, &st, nil) == SQLITE_OK {
            while sqlite3_step(st) == SQLITE_ROW {
                let id = sqlite3_column_int64(st, 0)
                maxID = Swift.max(maxID, id)
                guard let c = sqlite3_column_text(st, 1) else { continue }
                let bytes = UnsafeBufferPointer(start: c, count: Int(sqlite3_column_bytes(st, 1)))
                known.append((Self.pathHash(bytes), id))
            }
        }
        sqlite3_finalize(st); sqlite3_close(rd)
        known.sort { $0.hash < $1.hash }
        let tScan = -t0.timeIntervalSinceNow

        // Merge the two sorted lists. Equal hashes pair off one for one, so a duplicate on either
        // side (which a correct store never has) is still reconciled rather than kept twice.
        var gone: [Int64] = [], added: [Int32] = []
        var a = 0, b = 0
        while a < known.count || b < current.count {
            if b == current.count || (a < known.count && known[a].hash < current[b].hash) {
                gone.append(known[a].id); a += 1
            } else if a == known.count || current[b].hash < known[a].hash {
                added.append(current[b].index); b += 1
            } else { a += 1; b += 1 }
        }

        let batch = 5_000
        var ok = true
        func write(_ body: () -> Bool) {
            guard ok else { return }
            lock.lock(); defer { lock.unlock() }
            guard db != nil else { ok = false; return }
            exec("BEGIN IMMEDIATE;")
            if body() { exec("COMMIT;") } else { exec("ROLLBACK;"); ok = false }
        }
        for start in stride(from: 0, to: gone.count, by: batch) {
            write { remove(gone[start ..< Swift.min(gone.count, start + batch)]) }
        }
        var nextID = maxID
        for start in stride(from: 0, to: added.count, by: batch) {
            write { insert(added[start ..< Swift.min(added.count, start + batch)].lazy.map { all[Int($0)] }, after: &nextID) }
        }
        // Only a refresh that applied every batch is stamped current. A failed one leaves the old
        // stamp, so the next call diffs again from wherever this one stopped - each batch is a
        // whole transaction, never half a row.
        write { exec("INSERT OR REPLACE INTO meta(k,v) VALUES('stamp','\(stamp)');") }
        lock.lock()
        if ok {
            fileCount = Int(scalar("SELECT count(*) FROM pathmap;") ?? "0") ?? 0
            ready = true
            self.current = stamp; leaving = []; leavingSince = nil
        }
        lock.unlock()
        omniPerfLog(String(format: "lexical-refresh files=%d added=%d removed=%d scan=%.2fs total=%.2fs ok=%@",
                           all.count, added.count, gone.count, tScan, -t0.timeIntervalSinceNow,
                           ok ? "yes" : "no"))
    }

    /// FNV-1a over the path's bytes: stable, cheap, and computed identically from a Swift String
    /// and from SQLite's stored text, which hold the same bytes.
    static func pathHash<S: Sequence>(_ bytes: S) -> UInt64 where S.Element == UInt8 {
        var h: UInt64 = 0xcbf29ce484222325
        for b in bytes { h = (h ^ UInt64(b)) &* 0x100000001b3 }
        return h
    }

    /// The text indexed for a path: its basename with separators softened, camelCase split, and
    /// CJK runs as bigrams. Must stay a pure function of the path within one `termRecipe`.
    static func indexedText(forPath p: String) -> String {
        let base = (p as NSString).lastPathComponent
        let soft = base.map { c -> Character in
            (c.isLetter || c.isNumber) ? c : " "
        }
        var terms = String(soft)
        // camelCase and PascalCase split, so "ModelLocator" also matches "locator".
        var split = ""
        var prev: Character = " "
        for c in base {
            if c.isUppercase, prev.isLowercase || prev.isNumber { split.append(" ") }
            split.append((c.isLetter || c.isNumber) ? c : " ")
            prev = c
        }
        terms += " " + split
        // A CJK run is ONE fts5 token and the channel queries by prefix, so a word in the
        // middle of it can never match. Index short runs as bigrams too. Gate on a single
        // character scan: tokenizing every basename to find CJK cost 43 s of a 110 s rebuild
        // on a 2.66M-file corpus to serve 0.06% of it. Terms only - no schema change.
        if base.contains(where: Self.isCJK) {
            for t in Self.terms(base) {
                let bg = Self.indexBigrams(t)
                if !bg.isEmpty { terms += " " + bg.joined(separator: " ") }
            }
        }
        return terms
    }

    /// Paths whose basename matches, best first. Runs on the caller's thread against this object's
    /// own connection, never on the store's serial queue.
    func match(_ query: String, limit: Int) -> [String] {
        guard Self.enabled, ready else { return [] }
        lock.lock(); defer { lock.unlock() }
        guard let db else { return [] }
        let toks = Self.terms(query)
        guard !toks.isEmpty else { return [] }
        // OR of prefix terms: typing "omnieng" should reach OmniEngine.swift before it is complete.
        // A short CJK run is ALSO asked for as its bigrams, so a word inside a name matches; the
        // whole run is always kept, so nothing this found before can be lost.
        var expanded = toks
        for t in toks { expanded.append(contentsOf: Self.cjkBigrams(t)) }
        let expr = expanded.map { "\"\($0)\"*" }.joined(separator: " OR ")
        var st: OpaquePointer?
        let sql = """
            SELECT m.path FROM names n JOIN pathmap m ON m.id = n.rowid
            WHERE names MATCH ? ORDER BY bm25(names) LIMIT ?;
            """
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(st) }
        sqlite3_bind_text(st, 1, expr, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        sqlite3_bind_int(st, 2, Int32(limit))
        var out: [String] = []
        while sqlite3_step(st) == SQLITE_ROW {
            if let c = sqlite3_column_text(st, 0) { out.append(String(cString: c)) }
        }
        return leaving.isEmpty ? out : out.filter { !leaving.contains($0) }
    }

    /// Han, kana and hangul. These scripts write words without spaces, so a "token" produced by
    /// splitting on non-alphanumerics is a whole RUN of words, not one word.
    static func isCJK(_ c: Character) -> Bool {
        guard let v = c.unicodeScalars.first?.value, c.unicodeScalars.count == 1 else { return false }
        return (0x3400...0x4DBF).contains(v) || (0x4E00...0x9FFF).contains(v)
            || (0xF900...0xFAFF).contains(v) || (0x3040...0x30FF).contains(v)
            || (0xAC00...0xD7AF).contains(v)
    }

    /// Longest CJK run treated as a NAME rather than a sentence. Chinese prose has no spaces, so
    /// "上周的会议记录在哪里" arrives as one 10-character token; expanding that to bigrams would let
    /// prose match filenames through fragments like "的会", which is the noise the gate exists to
    /// prevent. Measured: the cap holds prose to 0 lexical hits while inner-word lookups go from
    /// 0.0% to 67.0% recall@10.
    static let maxCJKNameRun = 6

    /// Overlapping bigrams of a short CJK run, or [] for anything else - ASCII never expands.
    /// This is the QUERY side, where `maxCJKNameRun` keeps prose out (see the constant).
    static func cjkBigrams(_ token: String) -> [String] {
        guard token.count <= maxCJKNameRun else { return [] }
        return indexBigrams(token)
    }

    /// The INDEX side, with no run-length cap.
    ///
    /// `maxCJKNameRun` is a guard against a prose QUERY - one long spaceless run - reaching
    /// filenames through fragments like "的会". Applying it here too was a bug with the opposite
    /// effect: a basename run longer than six characters got no bigrams at all, so no inner word
    /// could ever reach it. "七天血压记录表" is seven, and a search for "记录" returned nothing
    /// (measured: `filename:记录` retrieved 0 candidates on a 2.68M-file index). A cap still bounds
    /// a pathological name, but at a length no real filename reaches.
    static let maxIndexedCJKRun = 40
    static func indexBigrams(_ token: String) -> [String] {
        guard token.count >= 2, token.count <= maxIndexedCJKRun, token.allSatisfy(isCJK) else { return [] }
        let a = Array(token)
        return (0..<(a.count - 1)).map { String(a[$0...($0 + 1)]) }
    }

    /// Does a query term account for a basename term? Equality for everything, plus containment
    /// between CJK runs - "记录" IS the word inside "会议记录", and without this a bigram-retrieved
    /// hit scores zero coverage in fusion and is dropped again at ranking time.
    static func termMatches(query q: String, basename b: String) -> Bool {
        if q == b { return true }
        guard q.count >= 2, q.allSatisfy(isCJK), b.allSatisfy(isCJK) else { return false }
        return b.contains(q)
    }

    /// Character count with CJK weighted double, used only by the single-token gate.
    static func weightedLength(_ s: String) -> Int {
        s.reduce(0) { $0 + (isCJK($1) ? 2 : 1) }
    }

    /// Alphanumeric terms of 2+ characters, lowercased.
    static func terms(_ s: String) -> [String] {
        s.lowercased().split(whereSeparator: { !($0.isLetter || $0.isNumber) })
            .map(String.init).filter { $0.count >= 2 }
    }

    /// Should the lexical channel speak for this query?
    ///
    /// This gate is the whole design, not a tuning knob. Measured on the live index, NO global
    /// fusion weight satisfies both query shapes: the settings that lift filename recall from 44.7%
    /// to ~99% also destroy about half of the dense top-10 on natural-language queries. Gating on
    /// query SHAPE does: the gate fired on 150/150 filename queries and 1/30 natural-language ones,
    /// which retained 9.83 of 10 dense results on average.
    ///
    /// A query looks like a filename when it carries an extension, or is one short token, or is a
    /// handful of tokens none of which is a common English word. Prose fails all three.
    static func shouldFuse(_ q: String) -> Bool {
        let t = terms(q)
        guard !t.isEmpty else { return false }
        // Extension first, and independent of length: "notes from the meeting.md" is a filename
        // even though it is six tokens and contains two stopwords. Checking length first rejected
        // those before the suffix was ever examined, which cost measured gate coverage.
        let raw = q.trimmingCharacters(in: .whitespacesAndNewlines)
        if raw.contains("."), let ext = raw.split(separator: ".").last, ext.count <= 5, ext.count >= 1,
           ext.allSatisfy({ $0.isLetter || $0.isNumber }), !raw.hasSuffix(" ") { return true }
        guard t.count <= 4 else { return false }
        // Single token: length decides. The threshold of 4 is calibrated for letters, and a CJK
        // character carries about as much as two of them - "理财", "税务局" and "肖涵" are complete,
        // specific words that the raw count rejected while "budget" passed. Weighting CJK double
        // applies the SAME threshold across scripts rather than inventing a second rule.
        if t.count == 1 { return Self.weightedLength(t[0]) >= 4 }
        return !t.contains { Self.common.contains($0) }
    }

    /// Closed-class and high-frequency words. Their presence marks prose, which the dense path
    /// already answers well and the lexical path would only disturb.
    private static let common: Set<String> = [
        "the","a","an","and","or","of","to","in","on","for","with","from","by","at","as","is","are",
        "was","were","be","been","it","this","that","these","those","what","which","who","how","why",
        "when","where","about","into","over","under","between","my","our","your","their","his","her",
        "all","any","some","no","not","do","does","did","can","could","should","would","will","shall",
        "photo","photos","picture","pictures","image","images","file","files","document","documents",
        "show","find","search","me","i","we","you","they","he","she","there","here","up","down","out",
    ]

    // MARK: - tiny helpers
    /// Returns false if SQLite rejected the statement. Discardable for the pragmas and the
    /// CREATE IF NOT EXISTS calls, where a failure is not actionable - but the rebuild's reset
    /// checks it, because a reset that silently fails corrupts every later lookup.
    @discardableResult
    private func exec(_ s: String) -> Bool { sqlite3_exec(db, s, nil, nil, nil) == SQLITE_OK }
    private func scalar(_ s: String) -> String? {
        var st: OpaquePointer?
        guard sqlite3_prepare_v2(db, s, -1, &st, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(st) }
        guard sqlite3_step(st) == SQLITE_ROW, let c = sqlite3_column_text(st, 0) else { return nil }
        return String(cString: c)
    }
}

/// Test seam: the gate is a pure function of the query string and is worth asserting on directly.
public enum LexicalIndexProbe {
    public static func shouldFuse(_ q: String) -> Bool { LexicalIndex.shouldFuse(q) }
    public static func terms(_ q: String) -> [String] { LexicalIndex.terms(q) }
    public static func cjkBigrams(_ t: String) -> [String] { LexicalIndex.cjkBigrams(t) }
    public static func termMatches(query: String, basename: String) -> Bool {
        LexicalIndex.termMatches(query: query, basename: basename)
    }
}
