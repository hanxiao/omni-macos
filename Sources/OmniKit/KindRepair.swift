import Foundation
import SQLite3

/// THE KIND CODES A REBUILD WROTE IN THE ORDER IT MET THEM, READ BACK (issue #37).
///
/// A kind's code is a storage format: text 0, image 1, scan 2, video 3, audio 4
/// (`StoreSchema.knownKinds`), on the file row, the content row and its snippet row. From schema v4
/// (2026-08-11) to 0.26.0 `wipeChunks` emptied the store's kind maps and did not fill them again, so the
/// rebuild that followed numbered the kinds in the order it met them and wrote those numbers. The store
/// agreed with itself for as long as the row sidecar carried that numbering from one launch to the
/// next. The first open that read the rows from SQLite read them by the table, a picture as text, and
/// from then on new rows were written by the table beside the old ones.
///
/// WHAT IS KNOWN OF SUCH AN INDEX, and nothing else is used:
///   - A wipe leaves no row, so every row is from after it, and they are two runs: the rows numbered as
///     met, then the rows numbered by the table. Nothing goes back from the second to the first.
///   - A content's id is larger than every id in the table when it is written. So the first run is the
///     ids up to some point and the second run the ids past it.
///   - The first run's numbering is one to one: a kind that is met takes the next free number. So does
///     the empty name a hole in the vector file is held under in memory, which no row is written with:
///     five kinds and that one make the numbers 0 to 5, where the table's are 0 to 4.
///   - A file's name says what its first chunk is (`evidence`), the rule the crawl sorts files by. A
///     healthy index of 680,000 files and 12.5 million occurrences has no exception to it.
///   - A file row's kind is its first chunk's, and a snippet row's is its content's (the same index: none).
///
/// From these the first run's reading of each number is PROVED or it is not. A row that can be read one
/// way only is rewritten. A row that can still be read two ways is not guessed: every file that holds it
/// loses its rows, and the next pass reads the file again. An index the two runs do not explain is left
/// exactly as it is.
///
/// WHEN. The whole question costs 0.85 s on an index of 680,000 files with its pages in memory and 9.4 s
/// with none (a seek for each file's first chunk), so it does not hold an open. The first open by this
/// build reads the file rows alone (`fileRowsRefused`: 0.25 s there, 1.3 s cold, once): a file row its
/// name refuses is the damage nearly every such index shows, and that open repairs it. An index whose
/// file rows are all in order is asked the whole question later, beside the app's work and through a
/// connection of its own (`detect`); damage found there, in contents alone, is repaired by the next open.
enum KindRepair {
    static let kinds = StoreSchema.knownKinds
    /// Every kind: a name that says nothing.
    static let any: UInt8 = 0b11111
    /// The numbers a first run can have written: one more than the table has, since the empty name a
    /// hole is held under took a number in its turn too.
    static let codes = kinds.count + 1
    @inline(__always) static func bit(_ code: Int) -> UInt8 { code >= 0 && code < kinds.count ? 1 << UInt8(code) : 0 }

    /// Whether a numbering (a name per code) is the table's wherever it names a kind of the table.
    static func agrees(_ numbering: [String]) -> Bool {
        for (code, name) in numbering.enumerated() {
            if let fixed = kinds.firstIndex(of: name) { if fixed != code { return false } } else if code < kinds.count { return false }
        }
        return true
    }

    // MARK: What a name proves

    /// The kinds a file's chunks can be, by its name: its first chunk and the rest. A picture's first
    /// chunk is the picture, and what follows is the text read off it; a film's is the film, then more
    /// of it and its soundtrack; a recording is a recording throughout; a PDF, a deck or a document
    /// holds words and pages drawn as pictures, in any order. A text file's first chunk is text, and
    /// so is the rest, which is not claimed: asking it would read every occurrence the index has, and
    /// the first chunk of each file has already said what its number means.
    static func evidence(forExtension raw: String) -> (first: UInt8, rest: UInt8) {
        let ext = raw.lowercased()
        guard let kind = FileExtractor.kind(forExtension: ext) else { return (any, any) }
        switch kind {
        case .image: return (bit(1), bit(0))
        case .video: return (bit(3), bit(3) | bit(4))
        case .audio: return (bit(4), bit(4))
        case .text:
            if FileExtractor.textExtensions.contains(ext) { return (bit(0), any) }
            return (bit(0) | bit(2), bit(0) | bit(2))
        case .scan: return (any, any)
        }
    }

    // MARK: The first run's numbering

    /// The kinds each number can have stood for in the first run, given what the names allow it
    /// (`nil`: no row of the first run carries that number): the union over every one-to-one reading.
    /// `nil` when no reading fits at all.
    static func readings(_ allowed: [UInt8?]) -> [UInt8]? {
        let codes = allowed.indices.filter { allowed[$0] != nil }
        var union = [UInt8](repeating: 0, count: allowed.count)
        var pick = [Int](repeating: -1, count: allowed.count)
        var found = false
        func go(_ i: Int, _ used: UInt8) {
            if i == codes.count {
                found = true
                for c in codes { union[c] |= bit(pick[c]) }
                return
            }
            let c = codes[i]
            for name in kinds.indices where (allowed[c] ?? 0) & bit(name) != 0 && used & bit(name) == 0 {
                pick[c] = name
                go(i + 1, used | bit(name))
            }
        }
        go(0, 0)
        return found ? union : nil
    }

    struct Plan: Equatable {
        /// The last content id proved to be of the first run.
        var through: Int64
        /// Per number: the kinds the first run can have meant by it. One bit: proved.
        var reading: [UInt8]
        /// Per number: whether a content up to `through` carries it.
        var present: [Bool]
        /// Contents whose kind stays open (in `temp.kind_amb`), and the rows the names refuse.
        var open = 0, refused = 0

        /// What a number can have meant in the first run, also one no proved row carries: any kind
        /// the proved numbers have not taken.
        func candidates(_ code: Int) -> UInt8 {
            guard code >= 0, code < KindRepair.codes else { return 0 }
            if present[code] { return reading[code] }
            var taken: UInt8 = 0
            for c in 0 ..< KindRepair.codes where present[c] && reading[c].nonzeroBitCount == 1 { taken |= reading[c] }
            return KindRepair.any & ~taken
        }
        /// The table's code for a proved number, nil while it is open.
        func proved(_ code: Int) -> Int? {
            guard code >= 0, code < KindRepair.codes, present[code], reading[code].nonzeroBitCount == 1 else { return nil }
            return reading[code].trailingZeroBitCount
        }
    }

    enum Verdict: Equatable {
        /// No row a name refuses: every code reads by the table.
        case clean
        /// Rows a name refuses that two runs do not explain. Nothing is changed.
        case unexplained(String)
        case damaged(Plan)
    }

    struct Outcome: Equatable {
        var contents = 0, files = 0, reread = 0
    }

    // MARK: SQLite

    @discardableResult
    private static func run(_ db: OpaquePointer?, _ sql: String) -> Bool { sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK }

    /// Each row of a query to `row`; false when the statement could not be made or ended in an error.
    private static func each(_ db: OpaquePointer?, _ sql: String, _ binds: [Int64] = [], _ row: (OpaquePointer?) -> Bool = { _ in true }) -> Bool {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK else { return false }
        for (i, v) in binds.enumerated() { sqlite3_bind_int64(st, Int32(i + 1), v) }
        while true {
            let rc = sqlite3_step(st)
            if rc == SQLITE_DONE { return true }
            guard rc == SQLITE_ROW else { return false }
            if !row(st) { return true }
        }
    }

    private static func scalar(_ db: OpaquePointer?, _ sql: String, _ binds: [Int64] = []) -> Int64? {
        var out: Int64?
        guard each(db, sql, binds, { st in
            if sqlite3_column_type(st, 0) != SQLITE_NULL { out = sqlite3_column_int64(st, 0) }
            return false
        }) else { return nil }
        return out
    }

    /// `temp.kind_ev`: what each file's name proves, for the files whose name proves anything.
    static func buildEvidence(_ db: OpaquePointer?) -> Bool {
        guard run(db, "DROP TABLE IF EXISTS temp.kind_ev;"),
              run(db, "CREATE TEMP TABLE kind_ev(file_id INTEGER PRIMARY KEY, first INTEGER NOT NULL, rest INTEGER NOT NULL);")
        else { return false }
        var ins: OpaquePointer?
        defer { sqlite3_finalize(ins) }
        guard sqlite3_prepare_v2(db, "INSERT INTO temp.kind_ev(file_id, first, rest) VALUES(?,?,?);", -1, &ins, nil) == SQLITE_OK else { return false }
        var byExtension: [String: (first: UInt8, rest: UInt8)] = [:]
        var ok = true
        let read = each(db, "SELECT id, name FROM files ORDER BY id;") { st in
            guard let ext = pathExtension(st, 1) else { return true }
            let ev: (first: UInt8, rest: UInt8)
            if let known = byExtension[ext] { ev = known } else { ev = evidence(forExtension: ext); byExtension[ext] = ev }
            guard ev.first != any || ev.rest != any else { return true }
            sqlite3_reset(ins)
            sqlite3_bind_int64(ins, 1, sqlite3_column_int64(st, 0))
            sqlite3_bind_int(ins, 2, Int32(ev.first))
            sqlite3_bind_int(ins, 3, Int32(ev.rest))
            if sqlite3_step(ins) != SQLITE_DONE { ok = false; return false }
            return true
        }
        return read && ok
    }

    /// THE FILE ROWS ALONE: how many carry a code their own name refuses (a file row's kind is its first
    /// chunk's). One read of `files`, nothing joined and nothing written.
    static func fileRowsRefused(_ db: OpaquePointer?) -> (files: Int, refused: Int)? {
        var byExtension: [String: UInt8] = [:]
        var files = 0, refused = 0
        guard each(db, "SELECT name, kind FROM files;", [], { st in
            files += 1
            guard let ext = pathExtension(st, 0) else { return true }
            let first: UInt8
            if let known = byExtension[ext] { first = known } else { first = evidence(forExtension: ext).first; byExtension[ext] = first }
            if first != any, first & bit(Int(sqlite3_column_int64(st, 1))) == 0 { refused += 1 }
            return true
        }) else { return nil }
        return (files, refused)
    }

    /// The extension of the name in a column, as the crawl reads it: past the last dot, and none for a
    /// name that begins with its only dot.
    private static func pathExtension(_ st: OpaquePointer?, _ column: Int32) -> String? {
        guard let name = sqlite3_column_text(st, column) else { return nil }
        let n = Int(sqlite3_column_bytes(st, column))
        var dot = n - 1
        while dot > 0, name[dot] != 0x2E { dot -= 1 }
        guard dot > 0, dot < n - 1 else { return nil }
        return String(decoding: UnsafeBufferPointer(start: name + dot + 1, count: n - dot - 1), as: UTF8.self)
    }

    /// THE WHOLE QUESTION AS A YES OR A NO: whether any row, a file's or a content's, carries a code its
    /// name refuses. Through a connection of its own that cannot write (the temporary table is its
    /// own), so the store's queue never waits for it. nil: not answered (the index moved, a lock).
    static func detect(dbURL: URL) -> Bool? {
        var db: OpaquePointer?
        defer { sqlite3_close(db) }
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return nil }
        sqlite3_busy_timeout(db, 2000)
        guard run(db, "BEGIN;") else { return nil }
        defer { run(db, "ROLLBACK;") }
        guard let rows = fileRowsRefused(db) else { return nil }
        if rows.refused > 0 { return true }
        guard buildEvidence(db), let contents = refused(db) else { return nil }
        return contents.count > 0
    }

    /// The occurrences a name speaks of, a first chunk and the rest apart so that each is a seek:
    /// the file's evidence, the content, its stored code. CROSS JOIN: SQLite keeps that order, from the
    /// files with evidence inwards, and never walks every occurrence of the index to find them.
    private static let spokenOf = [
        "temp.kind_ev e CROSS JOIN occurrence o ON o.file_id = e.file_id AND o.ordinal = 0 CROSS JOIN chunk c ON c.id = o.chunk_id WHERE 1",
        "temp.kind_ev e CROSS JOIN occurrence o ON o.file_id = e.file_id AND o.ordinal > 0 CROSS JOIN chunk c ON c.id = o.chunk_id WHERE e.rest != \(any)",
    ]
    private static let evidenceColumn = ["e.first", "e.rest"]

    /// The rows a name refuses when read by the table: how many, and the largest content id among them.
    static func refused(_ db: OpaquePointer?) -> (count: Int, last: Int64)? {
        var count = 0
        var last: Int64 = 0
        for (i, from) in spokenOf.enumerated() {
            let sql = "SELECT count(*), max(c.id) FROM \(from) AND (c.kind > 4 OR c.kind < 0 OR (\(evidenceColumn[i]) >> c.kind) & 1 = 0);"
            guard each(db, sql, [], { st in
                count += Int(sqlite3_column_int64(st, 0))
                if sqlite3_column_type(st, 1) != SQLITE_NULL { last = max(last, sqlite3_column_int64(st, 1)) }
                return false
            }) else { return nil }
        }
        return (count, last)
    }

    /// Reads the index and says what it is. Writes nothing but temporary tables (`kind_ev`, and for a
    /// damaged index `kind_amb`: the contents whose kind stays open).
    static func examine(_ db: OpaquePointer?) -> Verdict? {
        // The `kinds` table is the fixed one: a name or a number of its own is a later build's.
        var table: [Int: String] = [:]
        guard each(db, "SELECT code, name FROM kinds;", [], { st in
            if let name = sqlite3_column_text(st, 1) { table[Int(sqlite3_column_int64(st, 0))] = String(cString: name) }
            return true
        }) else { return nil }
        for (code, name) in table where code < 0 || code >= kinds.count || kinds[code] != name {
            return .unexplained("the kinds table names \(name) at \(code)")
        }
        guard buildEvidence(db), let refusedRows = refused(db), let fileRows = fileRowsRefused(db) else { return nil }
        guard refusedRows.count > 0 || fileRows.refused > 0 else { return .clean }
        // A code past what a first run can have written is no kind this build knows, and nothing here can read it.
        for t in ["chunk", "files", "chunk_snippet"] {
            guard let strange = scalar(db, "SELECT count(*) FROM \(t) WHERE kind < 0 OR kind >= \(codes);") else { return nil }
            if strange > 0 { return .unexplained("\(strange) rows of \(t) carry a code no rebuild wrote") }
        }
        // THE LAST CONTENT PROVED TO BE OF THE FIRST RUN: the last one a name refuses when it is read by
        // the table, or the last with the one number the table never writes.
        guard let past = scalar(db, "SELECT COALESCE(max(id), 0) FROM chunk WHERE kind >= \(kinds.count);") else { return nil }
        let through = max(refusedRows.last, past)
        // File rows their names refuse, and not one content: no first run is proved, so nothing says
        // which contents a numbering would apply to. (A first run's file row and its first chunk carry
        // the same number, and are refused together.)
        guard through > 0 else { return .unexplained("\(fileRows.refused) file rows refused by their names, and no content") }

        // What the first run's rows allow each number.
        var allowed = [UInt8?](repeating: nil, count: codes)
        guard each(db, "SELECT DISTINCT kind FROM chunk WHERE id <= ?;", [through], { st in
            allowed[Int(sqlite3_column_int64(st, 0))] = any
            return true
        }) else { return nil }
        for (i, from) in spokenOf.enumerated() {
            let sql = "SELECT c.kind, \(evidenceColumn[i]) FROM \(from) AND c.id <= ? GROUP BY 1, 2;"
            guard each(db, sql, [through], { st in
                let code = Int(sqlite3_column_int64(st, 0))
                if code >= 0, code < codes { allowed[code] = (allowed[code] ?? any) & UInt8(truncatingIfNeeded: sqlite3_column_int64(st, 1)) }
                return true
            }) else { return nil }
        }
        guard let reading = readings(allowed) else {
            return .unexplained("\(refusedRows.count + fileRows.refused) rows refused by their names, and no numbering reads them")
        }
        var plan = Plan(through: through, reading: reading, present: allowed.map { $0 != nil }, refused: refusedRows.count + fileRows.refused)

        // The contents whose kind stays open.
        guard run(db, "DROP TABLE IF EXISTS temp.kind_amb;"),
              run(db, "CREATE TEMP TABLE kind_amb(chunk_id INTEGER PRIMARY KEY);") else { return nil }
        let unproved = (0 ..< codes).filter { plan.present[$0] && plan.proved($0) == nil }
        if !unproved.isEmpty {
            let list = unproved.map(String.init).joined(separator: ",")
            guard each(db, "INSERT INTO temp.kind_amb SELECT id FROM chunk WHERE id <= ? AND kind IN (\(list));", [through]) else { return nil }
        }
        // PAST THE LAST PROVED ROW OF THE FIRST RUN, up to the first row proved to be of the second: a
        // content there is of either run. One whose number means the same in both is settled; any
        // other is open. Contents in id order, each with what every file that holds it says.
        var ins: OpaquePointer?
        defer { sqlite3_finalize(ins) }
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO temp.kind_amb(chunk_id) VALUES(?);", -1, &ins, nil) == SQLITE_OK else { return nil }
        var current: Int64 = -1, code = 0
        var says = any
        var ok = true, secondRun = false
        func settle() {
            guard current >= 0, !secondRun else { return }
            let firstRun = plan.candidates(code) & says
            if firstRun == 0 { secondRun = true; return }
            if firstRun == bit(code) { return }
            sqlite3_reset(ins)
            sqlite3_bind_int64(ins, 1, current)
            if sqlite3_step(ins) != SQLITE_DONE { ok = false }
        }
        let stream = """
            SELECT c.id, c.kind, CASE WHEN e.file_id IS NULL THEN \(any) WHEN o.ordinal = 0 THEN e.first ELSE e.rest END
              FROM chunk c LEFT JOIN occurrence o ON o.chunk_id = c.id LEFT JOIN temp.kind_ev e ON e.file_id = o.file_id
             WHERE c.id > ? ORDER BY c.id;
            """
        guard each(db, stream, [through], { st in
            let id = sqlite3_column_int64(st, 0)
            if id != current {
                settle()
                if secondRun || !ok { return false }
                current = id
                code = Int(sqlite3_column_int64(st, 1))
                says = any
            }
            says &= UInt8(truncatingIfNeeded: sqlite3_column_int64(st, 2))
            return true
        }) else { return nil }
        settle()
        guard ok, let open = scalar(db, "SELECT count(*) FROM temp.kind_amb;") else { return nil }
        plan.open = Int(open)
        return .damaged(plan)
    }

    /// One statement that reads a kind column by one numbering and writes it by another, every row at
    /// once: a swap needs both halves in the same statement.
    private static func rewriteSQL(_ table: String, _ map: [Int: Int], where clause: String = "") -> String? {
        let moved = map.filter { $0.key != $0.value }.sorted { $0.key < $1.key }
        guard !moved.isEmpty else { return nil }
        let cases = moved.map { "WHEN \($0.key) THEN \($0.value)" }.joined(separator: " ")
        let list = moved.map { String($0.key) }.joined(separator: ",")
        return "UPDATE \(table) SET kind = CASE kind \(cases) ELSE kind END WHERE kind IN (\(list))\(clause.isEmpty ? "" : " AND \(clause)");"
    }

    /// Files whose first chunk's kind is not the file row's: the invariant the repair ends on.
    private static let firstChunkDiffers = """
        files f CROSS JOIN occurrence o ON o.file_id = f.id AND o.ordinal = 0 CROSS JOIN chunk c ON c.id = o.chunk_id WHERE f.kind != c.kind
        """

    /// Writes what `examine` proved, inside the caller's transaction, which then asks `endsClean`. nil:
    /// a statement failed (no room on the disk, a read that did not come back), and the caller rolls
    /// back and stamps nothing, so that the next open asks again.
    /// `dropUnowned` is the store's SQL that takes out the contents of `temp.kind_aff` nothing points at.
    static func apply(_ plan: Plan, _ db: OpaquePointer?, dropUnowned: [String]) -> Outcome? {
        var out = Outcome()
        var map: [Int: Int] = [:]
        for c in 0 ..< codes { if let to = plan.proved(c) { map[c] = to } }
        // 1. The first run's contents, by the numbering proved for them.
        if let sql = rewriteSQL("chunk", map, where: "id <= \(plan.through)") {
            guard run(db, sql) else { return nil }
            out.contents = Int(sqlite3_changes(db))
        }
        // 2. The files that hold a content whose kind stays open.
        guard run(db, "DROP TABLE IF EXISTS temp.kind_drop;"),
              run(db, "CREATE TEMP TABLE kind_drop(file_id INTEGER PRIMARY KEY);"),
              run(db, "INSERT OR IGNORE INTO temp.kind_drop SELECT file_id FROM occurrence WHERE chunk_id IN (SELECT chunk_id FROM temp.kind_amb);")
        else { return nil }
        // 3. A file row is its first chunk's kind. Where they differ the row is the first run's, and
        //    its number must be able to have meant that kind; a row that cannot is read again. The
        //    files are joined to their first chunks once, into a table the rest is asked of.
        guard run(db, "DROP TABLE IF EXISTS temp.kind_first;"),
              run(db, "CREATE TEMP TABLE kind_first(file_id INTEGER PRIMARY KEY, was INTEGER NOT NULL, kind INTEGER NOT NULL);"),
              run(db, "INSERT INTO temp.kind_first SELECT f.id, f.kind, c.kind FROM \(firstChunkDiffers) AND f.id NOT IN (SELECT file_id FROM temp.kind_drop);"),
              run(db, "DROP TABLE IF EXISTS temp.kind_fix;"),
              run(db, "CREATE TEMP TABLE kind_fix(file_id INTEGER PRIMARY KEY, kind INTEGER NOT NULL);") else { return nil }
        var pairs: [(file: Int, chunk: Int)] = []
        guard each(db, "SELECT was, kind FROM temp.kind_first GROUP BY 1, 2;", [], { st in
            pairs.append((Int(sqlite3_column_int64(st, 0)), Int(sqlite3_column_int64(st, 1))))
            return true
        }) else { return nil }
        for p in pairs {
            let fits = plan.candidates(p.file) & bit(p.chunk) != 0
            let pick = "SELECT file_id\(fits ? ", kind" : "") FROM temp.kind_first WHERE was = \(p.file) AND kind = \(p.chunk)"
            guard run(db, "INSERT OR IGNORE INTO temp.\(fits ? "kind_fix" : "kind_drop") \(pick);") else { return nil }
        }
        // 4. A file row with no first chunk (a long file part-way, a file with no rows yet): its name
        //    and its number together, or it is read again.
        var rowsAlone: [(id: Int64, code: Int, says: UInt8)] = []
        let alone = """
            SELECT f.id, f.kind, COALESCE(e.first, \(any)) FROM files f LEFT JOIN temp.kind_ev e ON e.file_id = f.id
             WHERE NOT EXISTS (SELECT 1 FROM occurrence o WHERE o.file_id = f.id AND o.ordinal = 0)
               AND f.id NOT IN (SELECT file_id FROM temp.kind_drop);
            """
        guard each(db, alone, [], { st in
            rowsAlone.append((sqlite3_column_int64(st, 0), Int(sqlite3_column_int64(st, 1)), UInt8(truncatingIfNeeded: sqlite3_column_int64(st, 2))))
            return true
        }) else { return nil }
        var put: OpaquePointer?, drop: OpaquePointer?
        defer { sqlite3_finalize(put); sqlite3_finalize(drop) }
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO temp.kind_fix(file_id, kind) VALUES(?,?);", -1, &put, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO temp.kind_drop(file_id) VALUES(?);", -1, &drop, nil) == SQLITE_OK else { return nil }
        for r in rowsAlone {
            let can = (bit(r.code) | plan.candidates(r.code)) & r.says
            if can == bit(r.code) { continue }
            let st = can.nonzeroBitCount == 1 ? put : drop
            sqlite3_reset(st)
            sqlite3_bind_int64(st, 1, r.id)
            if can.nonzeroBitCount == 1 { sqlite3_bind_int(st, 2, Int32(can.trailingZeroBitCount)) }
            guard sqlite3_step(st) == SQLITE_DONE else { return nil }
        }
        guard run(db, "UPDATE files SET kind = (SELECT kind FROM temp.kind_fix x WHERE x.file_id = files.id) WHERE id IN (SELECT file_id FROM temp.kind_fix);")
        else { return nil }
        out.files = Int(sqlite3_changes(db))
        // 5. The files to read again leave as a deleted file leaves: their pointers, the contents
        //    nothing else points at, their content key, their row. The next pass finds them new.
        guard let reread = scalar(db, "SELECT count(*) FROM temp.kind_drop;") else { return nil }
        out.reread = Int(reread)
        if reread > 0 {
            var statements = [
                "DROP TABLE IF EXISTS temp.kind_aff;",
                "CREATE TEMP TABLE kind_aff(chunk_id INTEGER PRIMARY KEY);",
                "INSERT OR IGNORE INTO temp.kind_aff SELECT chunk_id FROM occurrence WHERE file_id IN (SELECT file_id FROM temp.kind_drop);",
                "DELETE FROM occurrence WHERE file_id IN (SELECT file_id FROM temp.kind_drop);",
            ]
            statements += dropUnowned
            statements += [
                "DELETE FROM dedup WHERE file_id IN (SELECT file_id FROM temp.kind_drop);",
                "DELETE FROM files WHERE id IN (SELECT file_id FROM temp.kind_drop);",
            ]
            for sql in statements where !run(db, sql) { return nil }
        }
        // 6. A snippet row's kind is its content's: written with it, so rewritten as it was (step 1),
        //    and then whatever still differs takes its content's. WITHOUT THE LABELS' INDEX, which is
        //    partial by code: a first run that numbered text 1, 2 or 3 put every text snippet in it,
        //    and taking them out one by one was 38 of the repair's 44 s on 6.9 million contents.
        //    Dropped and made again inside the transaction, over the rows that then belong in it.
        guard run(db, "DROP INDEX IF EXISTS idx_snip_label;") else { return nil }
        if let sql = rewriteSQL("chunk_snippet", map, where: "chunk_id <= \(plan.through)") {
            guard run(db, sql) else { return nil }
        }
        guard run(db, """
            UPDATE chunk_snippet SET kind = (SELECT c.kind FROM chunk c WHERE c.id = chunk_snippet.chunk_id)
             WHERE EXISTS (SELECT 1 FROM chunk c WHERE c.id = chunk_snippet.chunk_id AND c.kind != chunk_snippet.kind);
            """),
              run(db, StoreSchema.snippetLabelIndexSQL()) else { return nil }
        return out
    }

    /// THE PROOF THAT A REPAIR IS OVER, asked of the index inside the same transaction: no name refuses
    /// a row, every file row is its first chunk's kind, and no number is left that the table does not
    /// have. False rolls the repair back. nil: not answered, which is no verdict on the index.
    static func endsClean(_ db: OpaquePointer?) -> Bool? {
        guard let left = refused(db), let rows = fileRowsRefused(db),
              let differ = scalar(db, "SELECT count(*) FROM \(firstChunkDiffers);") else { return nil }
        var strange: Int64 = 0
        for t in ["chunk", "files", "chunk_snippet"] {
            guard let n = scalar(db, "SELECT count(*) FROM \(t) WHERE kind < 0 OR kind >= \(kinds.count);") else { return nil }
            strange += n
        }
        return left.count == 0 && rows.refused == 0 && differ == 0 && strange == 0
    }

    /// THE WHOLE INDEX BY ONE KNOWN NUMBERING: the row sidecar's, when the sidecar is the rows' (its
    /// generation is the index's). Then no open has read these rows by the table yet, every one of
    /// them is the first run's, and the header names that run's numbering outright. Every kind column
    /// in `tables` is rewritten, inside the caller's transaction; nil rolls it back. It may not leave
    /// more rows refused by their names than it found.
    static func rewriteAll(_ db: OpaquePointer?, numbering: [String], tables: [String], withEvidence: Bool) -> Outcome? {
        var map: [Int: Int] = [:]
        var unwritten: [Int] = []
        for (code, name) in numbering.enumerated() {
            if let fixed = kinds.firstIndex(of: name) { map[code] = fixed } else { unwritten.append(code) }
        }
        guard Set(map.values).count == map.count else { return nil }
        // A number the header gives to no kind (the empty name of a hole) is on no row, and no row
        // carries a number the header does not have.
        let none = unwritten.isEmpty ? "" : " OR kind IN (\(unwritten.map(String.init).joined(separator: ",")))"
        for t in tables {
            guard scalar(db, "SELECT count(*) FROM \(t) WHERE kind < 0 OR kind >= \(numbering.count)\(none);") == 0 else { return nil }
        }
        var before = 0
        if withEvidence {
            guard buildEvidence(db), let r = refused(db) else { return nil }
            before = r.count
        }
        var out = Outcome()
        // The labels' index is partial by code and is made again over the rewritten rows (`apply`, step 6).
        let labels = tables.contains("chunk_snippet")
        if labels { guard run(db, "DROP INDEX IF EXISTS idx_snip_label;") else { return nil } }
        for t in tables {
            guard let sql = rewriteSQL(t, map) else { continue }
            guard run(db, sql) else { return nil }
            if t == "chunk" { out.contents = Int(sqlite3_changes(db)) }
            if t == "files" { out.files = Int(sqlite3_changes(db)) }
        }
        if labels { guard run(db, StoreSchema.snippetLabelIndexSQL()) else { return nil } }
        if withEvidence {
            guard let after = refused(db), after.count <= before else { return nil }
        }
        return out
    }
}

extension VectorStore {
    /// What the kind check says of an index, through a connection that cannot write: the verdict, what
    /// a repair would rewrite and read again, and what each step took (`omni-verify kindcheck`).
    public static func kindCodesReport(dbURL: URL, rehearse: Bool = false) -> [String] {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, rehearse ? SQLITE_OPEN_READWRITE : SQLITE_OPEN_READONLY, nil) == SQLITE_OK else { return ["cannot open \(dbURL.path)"] }
        defer { sqlite3_close(db) }
        var out: [String] = []
        func count(_ sql: String) -> Int64 {
            var st: OpaquePointer?
            defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { return -1 }
            return sqlite3_column_int64(st, 0)
        }
        func text(_ sql: String) -> String? {
            var st: OpaquePointer?
            defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(db, sql, -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW,
                  let c = sqlite3_column_text(st, 0) else { return nil }
            return String(cString: c)
        }
        out.append("files \(count("SELECT count(*) FROM files;")), contents \(count("SELECT count(*) FROM chunk;")), occurrences \(count("SELECT count(*) FROM occurrence;"))")
        let gen = text("SELECT value FROM meta WHERE key = 'mutation_gen';") ?? "none"
        let side = dbURL.deletingLastPathComponent().appendingPathComponent(dbURL.lastPathComponent + ".rows")
        if let h = RowFile.header(side) {
            out.append("row sidecar: generation \(h.gen) (index \(gen)), kinds \(h.kinds)\(KindRepair.agrees(h.kinds) ? "" : " NOT THE TABLE'S")")
        } else {
            out.append("row sidecar: none (index generation \(gen))")
        }
        out.append("checked before: \(text("SELECT value FROM meta WHERE key = 'kinds_checked';") ?? "no")")
        var t = CFAbsoluteTimeGetCurrent()
        func lap(_ what: String) {
            let now = CFAbsoluteTimeGetCurrent()
            out.append(String(format: "%@: %.0f ms", what, (now - t) * 1000)); t = now
        }
        // One transaction, as the open path's is: a temporary table written a row a commit is not what is timed.
        guard sqlite3_exec(db, rehearse ? "BEGIN IMMEDIATE;" : "BEGIN;", nil, nil, nil) == SQLITE_OK else { return out + ["the index is in use"] }
        defer { sqlite3_exec(db, "ROLLBACK;", nil, nil, nil) }
        if rehearse, let h = RowFile.header(side), String(h.gen) == gen, !KindRepair.agrees(h.kinds) {
            let tables = ["files", "chunk", "chunk_snippet", "chunks", "chunk_text"].filter {
                count("SELECT count(*) FROM sqlite_master WHERE type = 'table' AND name = '\($0)';") > 0
            }
            let done = KindRepair.rewriteAll(db, numbering: h.kinds, tables: tables, withEvidence: tables.contains("chunk"))
            lap(done.map { "REHEARSED by the sidecar's numbering, and rolled back: \($0.contents) contents and \($0.files) files rewritten" }
                ?? "REHEARSED by the sidecar's numbering: refused, nothing would change")
            return out
        }
        guard let rows = KindRepair.fileRowsRefused(db) else { return out + ["the files could not be read"] }
        lap("file rows refused by their names: \(rows.refused) (the first open's check)")
        guard KindRepair.buildEvidence(db) else { return out + ["the files could not be read"] }
        lap("names read (\(count("SELECT count(*) FROM temp.kind_ev;")) files say something)")
        guard let refused = KindRepair.refused(db) else { return out + ["the occurrences could not be read"] }
        lap("rows refused by their names: \(refused.count)")
        guard let verdict = KindRepair.examine(db) else { return out + ["the index could not be examined"] }
        lap("examined")
        switch verdict {
        case .clean: out.append("VERDICT clean: every code reads by the table")
        case .unexplained(let why): out.append("VERDICT unexplained, nothing would change: \(why)")
        case .damaged(let plan):
            let names = KindRepair.kinds
            let reading = (0 ..< KindRepair.codes).filter { plan.present[$0] }.map { c -> String in
                let can = names.indices.filter { plan.reading[c] & KindRepair.bit($0) != 0 }.map { names[$0] }
                return "\(c) = \(can.joined(separator: " or "))"
            }
            out.append("VERDICT damaged: first run through content \(plan.through), numbered \(reading.joined(separator: ", "))")
            let moved = (0 ..< KindRepair.codes).filter { plan.proved($0) != nil && plan.proved($0) != $0 }.map(String.init).joined(separator: ",")
            let rewrite = moved.isEmpty ? 0 : count("SELECT count(*) FROM chunk WHERE id <= \(plan.through) AND kind IN (\(moved));")
            let reread = count("SELECT count(DISTINCT file_id) FROM occurrence WHERE chunk_id IN (SELECT chunk_id FROM temp.kind_amb);")
            out.append("would rewrite \(rewrite) contents; \(plan.open) contents stay open, in \(reread) files to read again")
            if rehearse {
                t = CFAbsoluteTimeGetCurrent()
                let done = KindRepair.apply(plan, db, dropUnowned: kindRepairDropSQL)
                lap(done.map { "REHEARSED, and rolled back: \($0.contents) contents and \($0.files) files rewritten, \($0.reread) files to read again" }
                    ?? "REHEARSED: a statement failed, nothing would change and the next open would ask again")
                if done != nil {
                    let clean = KindRepair.endsClean(db)
                    lap(clean == true ? "and the index asked again: no row refused" : "AND THE INDEX ASKED AGAIN: NOT CLEAN, the app would roll this back and leave the index as it is")
                }
            }
        }
        return out
    }
}
