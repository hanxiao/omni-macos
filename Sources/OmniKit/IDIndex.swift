import Foundation
import SQLite3

/// Exact lookup of identifiers inside files: which files contain "INV-2041", "K7Q2LM",
/// "4815162342", and in which chunk first. An embedding cannot hold a code - it scores the file
/// that names it like any other - and the store keeps no full text to search (a 220-character
/// snippet a chunk), so these tokens are taken from the text as it is chunked, and kept here.
///
/// ONLY IDENTIFIERS (IDTokens), not words, and of each only a 48-bit hash: 44M of them on a real index, where a
/// code nobody ever wrote meets one by chance once in six million lookups.
///
/// KEYED BY CONTENT, not by path or file id. The content digest (the dedup key's 16 bytes)
/// survives a rename and is shared by copies, so nothing that moves or deletes files has to know
/// this index exists: a digest no current file holds resolves to nothing at lookup
/// (VectorStore.pathsForContentDigests, under content dedup's lockstep).
///
/// SORTED RUNS. What is recorded is written as a run - its hashes in order, each with the contents it is in and the
/// first chunk of each - and eight runs of a size become one of the next. A merge leaves out the contents no file holds
/// any more, so a file saved a hundred times a day leaves one record of itself, not a hundred; a hash in more than
/// `common` contents keeps that fact and no list, since it answers no lookup. Until 2026-12-26 this was an FTS5 table of
/// a document a chunk, cleared of dead contents only once they outnumbered the FILES by a fifth: on a large index
/// never. On Han's it held 783,000 contents, 497,000 of them of no file, in 5.4 GB, four fifths of it lists too long
/// to answer with (index.md, "The identifiers, in runs").
///
/// WRITES ARE QUEUED, a batch a transaction on one serial queue: the decode workers that call
/// `record` only tokenize, and never wait on SQLite or on each other. Reads flush the queue first. Merging has a queue
/// of its own and holds nothing a reader or a writer waits for longer than one batch of blocks.
///
/// A sidecar with its own connections, like the filename index: nothing here runs on the store's
/// queue, and a missing or damaged file degrades search to what it was before.
public final class IDIndex: @unchecked Sendable {
    /// Version of the token recipe (IDTokens) and of this layout. A different one drops the
    /// tables; the backfill refills them from the files.
    static let recipe = "4"
    /// A hash in more contents than this is no identifier.
    static let common = 4_000
    /// Runs of one size that become one, and what a block holds: a row of it fills a database page.
    static let fanout = 8, blockBytes = 4_040
    /// A content is recorded when its file is read and has a file to its name once the rows have landed: until this long
    /// after, nobody holding it does not mean that nobody will.
    nonisolated(unsafe) static var grace: TimeInterval = 600

    /// Which of these content digests (hex) a file holds now; nil when the store cannot say, which is not "none": a
    /// store that is closing would have had every content dropped. Asked off every lock of this index.
    var live: @Sendable ([String]) -> Set<String>? = { _ in nil }

    private let url: URL, oldURL: URL
    private let lock = NSLock()          // the writing connection
    private var db: OpaquePointer?
    private let readLock = NSLock()      // the reading one
    private var reader: OpaquePointer?
    private var old: OpaquePointer?      // the FTS5 file, until it has been taken over
    private let writes = DispatchQueue(label: "omni.idindex", qos: .utility)
    private let tending = DispatchQueue(label: "omni.idindex.merge", qos: .utility)
    private let queueLock = NSLock()     // what is queued: `pending`, `flushScheduled`
    private var pending: [(ck: String, chunks: [[UInt64]], first: Int, replace: Bool)] = []
    private var flushScheduled = false, tendScheduled = false, closing = false
    private var recent: [Int64: Date] = [:]

    init(indexURL: URL) {
        let dir = indexURL.deletingLastPathComponent(), name = indexURL.lastPathComponent
        url = dir.appendingPathComponent(name + ".terms")
        oldURL = dir.appendingPathComponent(name + ".ids")
        tending.setSpecific(key: Self.onTending, value: ObjectIdentifier(self))
    }

    deinit { for h in [db, reader, old] { if let h { sqlite3_close_v2(h) } } }

    /// What is queued written, merges and the take-over stopped and waited for, the file closed; nothing opens it again.
    ///
    /// NOBODY ELSE MAY OPEN IT BEFORE. An index opened beside one whose merge was still going dropped that merge's unfinished
    /// table as one no run is of, gave its number to a run of its own, and had the merge write into it and drop it: contents
    /// recorded, with nothing in them, for good. Never on the store's queue, which a merge asks what is held.
    func close() {
        flush()
        lock.withLock {
            closing = true
            if let o = taking { sqlite3_interrupt(o) }
        }
        // From a merge itself, when it held the store's last reference: it stops by itself, and `deinit` follows.
        guard DispatchQueue.getSpecific(key: Self.onTending) != ObjectIdentifier(self) else { return }
        writes.sync {}
        tending.sync {}
        lock.withLock { readLock.withLock {
            Self.exec(db, "PRAGMA wal_checkpoint(TRUNCATE);")
            for h in [reader, old, db] { if let h { sqlite3_close_v2(h) } }
            db = nil; reader = nil; old = nil
        } }
    }
    private static let onTending = DispatchSpecificKey<ObjectIdentifier>()
    private var taking: OpaquePointer?   // the take-over's own connection, to interrupt it

    // MARK: - The file

    private static func open(_ url: URL, _ flags: Int32) -> OpaquePointer? {
        var h: OpaquePointer?
        guard sqlite3_open_v2(url.path, &h, flags | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else { sqlite3_close(h); return nil }
        sqlite3_busy_timeout(h, 2_000)
        return h
    }

    @discardableResult
    private static func exec(_ h: OpaquePointer?, _ sql: String) -> Bool { sqlite3_exec(h, sql, nil, nil, nil) == SQLITE_OK }

    /// The rows of a query as integers, blobs and text left out.
    private static func ints(_ h: OpaquePointer?, _ sql: String) -> [[Int64]] {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(h, sql, -1, &st, nil) == SQLITE_OK else { return [] }
        var out: [[Int64]] = []
        while sqlite3_step(st) == SQLITE_ROW { out.append((0 ..< sqlite3_column_count(st)).map { sqlite3_column_int64(st, $0) }) }
        return out
    }

    private static func meta(_ h: OpaquePointer?, _ k: String) -> String? {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(h, "SELECT v FROM meta WHERE k = '\(k)';", -1, &st, nil) == SQLITE_OK, sqlite3_step(st) == SQLITE_ROW else { return nil }
        return sqlite3_column_text(st, 0).map { String(cString: $0) }
    }

    private static func setMeta(_ h: OpaquePointer?, _ k: String, _ v: String) -> Bool {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(h, "INSERT OR REPLACE INTO meta(k, v) VALUES('\(k)', ?);", -1, &st, nil) == SQLITE_OK else { return false }
        sqlite3_bind_text(st, 1, v, -1, SQLITE_TRANSIENT)
        return sqlite3_step(st) == SQLITE_DONE
    }

    /// Opened on first use. False if the file cannot be opened: lookups then find nothing, and search is what it was
    /// before this existed.
    private func openLocked() -> Bool {
        if db != nil { return true }
        guard !closing, let h = Self.open(url, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) else { return false }
        // Free pages go back in slices (`trim`). Before the first table, or it does nothing.
        Self.exec(h, "PRAGMA auto_vacuum=INCREMENTAL; PRAGMA journal_mode=WAL; PRAGMA synchronous=NORMAL; PRAGMA cache_size=-2000;")
        Self.exec(h, "CREATE TABLE IF NOT EXISTS meta(k TEXT PRIMARY KEY, v TEXT NOT NULL);")
        if Self.meta(h, "recipe") != Self.recipe {
            for r in Self.tables(h) { Self.exec(h, "DROP TABLE r\(r);") }
            Self.exec(h, "DROP TABLE IF EXISTS contents; DROP TABLE IF EXISTS runs; DELETE FROM meta;")
            Self.exec(h, "INSERT INTO meta(k, v) VALUES('recipe', '\(Self.recipe)');")
        }
        // contents: every content read, with or without identifiers (the backfill's "done"), and how many chunks of it.
        // Its ids are never given twice (`next`): a run may still name one that is gone.
        Self.exec(h, """
            CREATE TABLE IF NOT EXISTS contents(id INTEGER PRIMARY KEY, ck BLOB NOT NULL UNIQUE, n INTEGER NOT NULL);
            CREATE TABLE IF NOT EXISTS runs(id INTEGER PRIMARY KEY, bytes INTEGER NOT NULL);
            """)
        if FileManager.default.fileExists(atPath: oldURL.path) {
            old = Self.open(oldURL, SQLITE_OPEN_READWRITE)
            if let o = old, Self.meta(o, "recipe")?.hasPrefix("3-") == true {
                if Self.meta(h, "next") == nil { _ = Self.setMeta(h, "next", "\((Self.ints(o, "SELECT max(id) FROM keys;").first?.first ?? 0) + 1)") }
            } else { dropOldLocked() }
        }
        // A merge that was cut off left a table no run is of.
        let runs = Set(Self.ints(h, "SELECT id FROM runs;").map { $0[0] })
        for r in Self.tables(h) where !runs.contains(r) { Self.exec(h, "DROP TABLE r\(r);") }
        db = h
        reader = Self.open(url, SQLITE_OPEN_READWRITE)
        if old != nil { tendSoonLocked() }
        return true
    }

    private static func tables(_ h: OpaquePointer?) -> [Int64] {
        ints(h, "SELECT CAST(substr(name, 2) AS INTEGER) FROM sqlite_master WHERE type = 'table' AND name GLOB 'r[0-9]*';").map { $0[0] }
    }

    private func dropOldLocked() {
        if let o = old { sqlite3_close_v2(o) }
        old = nil
        for s in ["", "-wal", "-shm"] { try? FileManager.default.removeItem(atPath: oldURL.path + s) }
    }

    // MARK: - Hashes and runs

    static func hash(_ token: String) -> UInt64 {
        var token = token
        return token.withUTF8 { hash($0) }
    }

    /// The top 48 bits of a 64-bit hash of the bytes, ASCII letters as lowercase.
    static func hash(_ b: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var h: UInt64 = 0xCBF2_9CE4_8422_2325
        for c in b { h = (h ^ UInt64(IDTokens.lower(c))) &* 0x100_0000_01B3 }
        h ^= h >> 33; h = h &* 0xFF51_AFD7_ED55_8CCD; h ^= h >> 33; h = h &* 0xC4CE_B9FE_1A85_EC53; h ^= h >> 33
        return h >> 16
    }

    /// One content holding a hash, and the first chunk of it that does.
    struct Place: Equatable { var content: Int64, chunk: UInt32 }

    /// A run's blocks as they are made. Each is a row (its first hash, its bytes); in it, a hash after another as the
    /// difference to the one before, the number of its contents (0: more than `common`), and those, by difference, each
    /// with its chunk.
    struct Blocks {
        private(set) var done: [(first: UInt64, bytes: [UInt8])] = []
        private(set) var bytes = 0
        private var open: [UInt8] = [], first: UInt64 = 0, last: UInt64 = 0

        static func put(_ v: UInt64, _ to: inout [UInt8]) {
            var v = v
            while v >= 0x80 { to.append(UInt8(truncatingIfNeeded: v) | 0x80); v >>= 7 }
            to.append(UInt8(v))
        }

        mutating func add(_ h: UInt64, _ places: some Collection<Place>, common: Bool = false) {
            var body: [UInt8] = []
            Self.put(common ? 0 : UInt64(places.count), &body)
            if !common {
                var at: Int64 = 0
                for p in places { Self.put(UInt64(p.content - at), &body); Self.put(UInt64(p.chunk), &body); at = p.content }
            }
            if !open.isEmpty, open.count + body.count + 8 > IDIndex.blockBytes { close() }
            if open.isEmpty { first = h; last = h }
            Self.put(h - last, &open)
            open += body
            last = h
        }

        mutating func close() {
            guard !open.isEmpty else { return }
            bytes += open.count
            done.append((first, open))
            open = []
        }

        mutating func take() -> [(first: UInt64, bytes: [UInt8])] { defer { done = [] }; return done }
    }

    /// Reads a block hash by hash.
    struct Cursor {
        private var bytes: [UInt8], at = 0
        private(set) var hash: UInt64
        private(set) var places: [Place] = []
        private(set) var isCommon = false

        init(first: UInt64, bytes: [UInt8]) { hash = first; self.bytes = bytes }

        private mutating func get() -> UInt64 {
            var v: UInt64 = 0, shift: UInt64 = 0
            while at < bytes.count, shift < 64 {
                let b = bytes[at]
                at += 1
                v |= UInt64(b & 0x7F) << shift
                if b < 0x80 { break }
                shift += 7
            }
            return v
        }

        /// The next hash and where it is; false at the end. `until`: places are read only from that hash on.
        mutating func next(until: UInt64 = 0) -> Bool {
            guard at < bytes.count else { return false }
            hash &+= get()
            let n = Int(clamping: get())
            isCommon = n == 0
            places.removeAll(keepingCapacity: true)
            var content: Int64 = 0
            for _ in 0 ..< n where at < bytes.count {
                content &+= Int64(bitPattern: get())
                let chunk = UInt32(truncatingIfNeeded: get())
                if hash >= until { places.append(Place(content: content, chunk: chunk)) }
            }
            return true
        }
    }

    /// Each content once, in order, with the first of its chunks.
    private static func merged(_ places: [Place]) -> [Place] {
        var out: [Place] = []
        for p in places.sorted(by: { ($0.content, $0.chunk) < ($1.content, $1.chunk) }) where out.last?.content != p.content { out.append(p) }
        return out
    }

    private func write(_ blocks: [(first: UInt64, bytes: [UInt8])], to run: Int64) -> Bool {
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "INSERT INTO r\(run)(h, b) VALUES(?, ?);", -1, &st, nil) == SQLITE_OK else { return false }
        for b in blocks {
            sqlite3_reset(st)
            sqlite3_bind_int64(st, 1, Int64(b.first))
            guard b.bytes.withUnsafeBytes({ sqlite3_bind_blob(st, 2, $0.baseAddress, Int32($0.count), SQLITE_STATIC); return sqlite3_step(st) }) == SQLITE_DONE else { return false }
        }
        return true
    }

    /// A table for a new run. Not one of `runs` yet: until it is, nobody reads it and the next open drops it.
    private func newRunLocked() -> Int64? {
        let id = (Self.tables(db).max() ?? 0) + 1
        return Self.exec(db, "CREATE TABLE r\(id)(h INTEGER PRIMARY KEY, b BLOB NOT NULL);") ? id : nil
    }

    // MARK: - Recording

    /// The identifiers of one content, chunk by chunk from `firstChunk` (`chunks[i]` is chunk
    /// `firstChunk + i`), as hashes. `replace` starts the content over; a long file read a window at a time
    /// adds its later windows with `replace: false`. Queued: returns at once.
    public func record(contentKey ck: String, hashes: [[UInt64]], firstChunk: Int = 0, replace: Bool = true) {
        // A LOCK OF ITS OWN, not the connection's: `drain` holds that one while it writes, and a caller that
        // waited for it queued one content at a time, each a run of its own. The benchmark's store, 100,000
        // of them one after another, made runs faster than merges took them away and did not finish.
        queueLock.withLock {
            pending.append((ck, hashes, firstChunk, replace))
            guard !flushScheduled else { return }
            flushScheduled = true
            writes.async { [weak self] in self?.drain() }
        }
    }

    public func record(contentKey ck: String, chunks: [[String]], firstChunk: Int = 0, replace: Bool = true) {
        record(contentKey: ck, hashes: chunks.map { $0.map(Self.hash) }, firstChunk: firstChunk, replace: replace)
    }

    /// Everything queued, written: what a reader waits for.
    public func flush() { writes.sync { drain() } }

    private func drain() {
        let batch = queueLock.withLock { () -> [(ck: String, chunks: [[UInt64]], first: Int, replace: Bool)] in
            flushScheduled = false
            defer { pending = [] }
            return pending
        }
        guard !batch.isEmpty else { return }
        lock.withLock {
            guard openLocked(), Self.exec(db, "BEGIN IMMEDIATE;") else { return }
            if !storeLocked(batch) { Self.exec(db, "ROLLBACK;"); return }
            Self.exec(db, "COMMIT;")
            if Self.dueForMerge(Self.ints(db, "SELECT id, bytes FROM runs;")) != nil { tendSoonLocked() }
        }
    }

    private func storeLocked(_ batch: [(ck: String, chunks: [[UInt64]], first: Int, replace: Bool)]) -> Bool {
        var get: OpaquePointer?, put: OpaquePointer?, grow: OpaquePointer?
        defer { [get, put, grow].forEach { sqlite3_finalize($0) } }
        guard sqlite3_prepare_v2(db, "SELECT id, n FROM contents WHERE ck = ?;", -1, &get, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO contents(id, ck, n) VALUES(?, ?, ?);", -1, &put, nil) == SQLITE_OK,
              sqlite3_prepare_v2(db, "UPDATE contents SET n = n + ? WHERE id = ?;", -1, &grow, nil) == SQLITE_OK else { return false }
        var next = Self.meta(db, "next").flatMap { Int64($0) } ?? 1
        let before = next
        var rows: [(hash: UInt64, place: Place)] = []
        for item in batch {
            let ck = StoreSchema.hexToBytes(item.ck)
            func bind(_ st: OpaquePointer?, _ i: Int32) { ck.withUnsafeBytes { _ = sqlite3_bind_blob(st, i, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) } }
            sqlite3_reset(get); bind(get, 1)
            var id: Int64?
            if sqlite3_step(get) == SQLITE_ROW {
                // Copies of a file are the same content: read again as it was, there is nothing to add.
                if item.replace, sqlite3_column_int64(get, 1) == item.chunks.count {
                    recent[sqlite3_column_int64(get, 0)] = Date()
                    continue
                }
                if !item.replace { id = sqlite3_column_int64(get, 0) }
            }
            sqlite3_reset(get)
            if let id {
                sqlite3_reset(grow); sqlite3_bind_int64(grow, 1, Int64(item.chunks.count)); sqlite3_bind_int64(grow, 2, id)
                guard sqlite3_step(grow) == SQLITE_DONE else { return false }
            } else {
                // Cut otherwise than before, its chunks have other numbers: a new id, and the old one is nobody's.
                id = next
                next += 1
                sqlite3_reset(put); sqlite3_bind_int64(put, 1, id!); bind(put, 2); sqlite3_bind_int64(put, 3, Int64(item.chunks.count))
                guard sqlite3_step(put) == SQLITE_DONE else { return false }
            }
            recent[id!] = Date()
            for (i, chunk) in item.chunks.enumerated() {
                for h in chunk { rows.append((h, Place(content: id!, chunk: UInt32(clamping: item.first + i)))) }
            }
        }
        if next != before {
            let since = Int64(Self.meta(db, "since") ?? "0") ?? 0
            guard Self.setMeta(db, "next", "\(next)"), Self.setMeta(db, "since", "\(since + next - before)") else { return false }
        }
        guard !rows.isEmpty else { return true }
        rows.sort { ($0.hash, $0.place.content, $0.place.chunk) < ($1.hash, $1.place.content, $1.place.chunk) }
        var blocks = Blocks(), i = 0
        while i < rows.count {
            var j = i, places: [Place] = []
            while j < rows.count, rows[j].hash == rows[i].hash {
                if places.last?.content != rows[j].place.content { places.append(rows[j].place) }
                j += 1
            }
            blocks.add(rows[i].hash, places)
            i = j
        }
        blocks.close()
        guard let run = newRunLocked(), write(blocks.done, to: run) else { return false }
        return Self.exec(db, "INSERT INTO runs(id, bytes) VALUES(\(run), \(blocks.bytes));")
    }

    // MARK: - Merging

    /// The runs to make one of: `fanout` of about the same size, the smallest first.
    static func dueForMerge(_ runs: [[Int64]]) -> [Int64]? {
        var by: [Int: [Int64]] = [:]
        for r in runs { by[Int(log2(Double(max(r[1], Int64(blockBytes))) / Double(blockBytes)) / 3), default: []].append(r[0]) }
        return by.filter { $0.value.count >= fanout }.min { $0.key < $1.key }?.value
    }

    private func tendSoonLocked() {
        guard !tendScheduled else { return }
        tendScheduled = true
        tending.async { [weak self] in
            guard let self else { return }
            self.takeOver()
            while true {
                let due: [Int64]? = self.lock.withLock {
                    let due = self.closing || self.db == nil ? nil : Self.dueForMerge(Self.ints(self.db, "SELECT id, bytes FROM runs;"))
                    if due == nil { self.tendScheduled = false }
                    return due
                }
                guard let due, self.merge(due) else { break }
            }
            self.lock.withLock { self.tendScheduled = false }
            self.trim()
        }
    }

    /// The pages merges have freed given back to the disk, a few at a time, while they are more than an eighth of the file.
    private func trim() {
        while lock.withLock({ () -> Bool in
            guard !closing, db != nil, let free = Self.ints(db, "PRAGMA freelist_count;").first?.first, let all = Self.ints(db, "PRAGMA page_count;").first?.first,
                  free > 1_000, free > all / 8 else { return false }
            return Self.exec(db, "PRAGMA incremental_vacuum(2000);") && (Self.ints(db, "PRAGMA freelist_count;").first?.first ?? free) < free
        }) {}
        lock.withLock { _ = Self.exec(db, "PRAGMA wal_checkpoint(PASSIVE);") }
    }

    /// Runs `ids` as one, without what no file holds. The sources are only read and nobody else drops them, so nothing is
    /// held while it goes but, for a batch of blocks at a time, the connection they are read on or written to.
    private func merge(_ ids: [Int64], all: Bool = false) -> Bool {
        final class Source {
            let run: Int64
            var after: Int64 = -1, blocks: ArraySlice<(first: UInt64, bytes: [UInt8])> = [], cursor: Cursor?
            init(_ run: Int64) { self.run = run }
        }
        /// A run that could not be read is not one that has ended: the merge is given up, and its runs stay.
        var unread = false
        func refill(_ s: Source) {
            guard !lock.withLock({ closing }) else { unread = true; return }
            s.blocks = readLock.withLock {
                var st: OpaquePointer?, out: [(first: UInt64, bytes: [UInt8])] = []
                defer { sqlite3_finalize(st) }
                guard sqlite3_prepare_v2(reader, "SELECT h, b FROM r\(s.run) WHERE h > ? ORDER BY h LIMIT 32;", -1, &st, nil) == SQLITE_OK else { unread = true; return [] }
                sqlite3_bind_int64(st, 1, s.after)
                var rc = sqlite3_step(st)
                while rc == SQLITE_ROW { out.append((UInt64(sqlite3_column_int64(st, 0)), Self.blob(st, 1))); rc = sqlite3_step(st) }
                if rc != SQLITE_DONE { unread = true }
                return out[...]
            }
            if let last = s.blocks.last { s.after = Int64(last.first) }
        }
        func advance(_ s: Source) -> Bool {
            while true {
                if s.cursor?.next() == true { return true }
                if s.blocks.isEmpty { refill(s) }
                guard let b = s.blocks.popFirst() else { s.cursor = nil; return false }
                s.cursor = Cursor(first: b.first, bytes: b.bytes)
            }
        }
        guard let out = lock.withLock({ () -> Int64? in
            // Here and not as it goes: what comes in from now on must still be known when this is done.
            recent = recent.filter { -$0.value.timeIntervalSinceNow < Self.grace }
            return db == nil ? nil : newRunLocked()
        }) else { return false }
        var sources = ids.map(Source.init).filter { advance($0) }
        let alive = Alive(self)
        var blocks = Blocks()
        while let h = sources.map({ $0.cursor!.hash }).min() {
            var places: [Place] = [], common = false, from = 0
            for s in sources where s.cursor!.hash == h { places += s.cursor!.places; common = common || s.cursor!.isCommon; from += 1 }
            if from > 1 { places = Self.merged(places) }
            if !common {
                guard let held = alive.only(places) else { return abandon(out) }
                places = held
                common = places.count > Self.common
            }
            if common || !places.isEmpty { blocks.add(h, places, common: common) }
            sources = sources.filter { $0.cursor!.hash != h || advance($0) }
            if unread { break }
            if blocks.done.count >= 512 { guard put(blocks.take(), out) else { return abandon(out) } }
        }
        blocks.close()
        guard !unread, put(blocks.take(), out), !all || alive.rest() else { return abandon(out) }
        let gone = alive.gone
        let done: Bool = lock.withLock {
            // One that was let go and has come back while this went on would have a record and nothing in it: not this time.
            guard !gone.contains(where: { recent[$0] != nil }), Self.exec(db, "BEGIN IMMEDIATE;") else { return false }
            let list = ids.map(String.init).joined(separator: ",")
            var ok = Self.exec(db, "DELETE FROM runs WHERE id IN (\(list));")
            ok = ok && (blocks.bytes == 0 || Self.exec(db, "INSERT INTO runs(id, bytes) VALUES(\(out), \(blocks.bytes));"))
            for at in stride(from: 0, to: gone.count, by: 500) where ok {
                ok = Self.exec(db, "DELETE FROM contents WHERE id IN (\(gone[at ..< min(gone.count, at + 500)].map(String.init).joined(separator: ",")));")
            }
            guard ok, Self.exec(db, "COMMIT;") else { Self.exec(db, "ROLLBACK;"); return false }
            return true
        }
        guard done else { return abandon(out) }
        for r in blocks.bytes == 0 ? ids + [out] : ids { lock.withLock { _ = Self.exec(db, "DROP TABLE r\(r);") } }
        return true
    }

    private func abandon(_ run: Int64) -> Bool {
        lock.withLock { _ = Self.exec(db, "DROP TABLE r\(run);") }
        return false
    }

    private func put(_ blocks: [(first: UInt64, bytes: [UInt8])], _ run: Int64) -> Bool {
        lock.withLock {
            guard !closing, Self.exec(db, "BEGIN IMMEDIATE;") else { return false }
            guard write(blocks, to: run) else { Self.exec(db, "ROLLBACK;"); return false }
            return Self.exec(db, "COMMIT;")
        }
    }

    private static func blob(_ st: OpaquePointer?, _ i: Int32) -> [UInt8] {
        guard let p = sqlite3_column_blob(st, i) else { return [] }
        return Array(UnsafeRawBufferPointer(start: p, count: Int(sqlite3_column_bytes(st, i))))
    }

    /// Whether a file holds a content, asked of the store once for each content a merge meets.
    private final class Alive {
        private unowned let index: IDIndex
        private var known: [UInt8] = []    // by id: not asked, held, gone
        init(_ index: IDIndex) { self.index = index }

        /// The contents met that no file holds.
        var gone: [Int64] { known.indices.filter { known[$0] == 2 }.map(Int64.init) }

        /// The places in contents a file holds, or nil when that cannot be known.
        func only(_ places: [Place]) -> [Place]? {
            if let top = places.last?.content, top >= known.count { known += [UInt8](repeating: 0, count: Int(top) + 4_096 - known.count) }
            let new = places.filter { known[Int($0.content)] == 0 }.map(\.content)
            if !new.isEmpty { guard ask(new) else { return nil } }
            return places.filter { known[Int($0.content)] == 1 }
        }

        /// Asked with the ones that follow it: contents are met in any order, and a question each would be a hold of the
        /// store's queue each.
        private func ask(_ ids: [Int64]) -> Bool {
            let hi = min(ids[0] + 1_000, Int64(known.count) - 1)
            return settle(ids, index.contents(ids[0], hi, and: ids.filter { $0 > hi }))
        }

        /// Everything recorded that no run has named: contents without identifiers, which only a sweep meets.
        func rest() -> Bool {
            let top = index.readLock.withLock { IDIndex.ints(index.reader, "SELECT max(id) FROM contents;").first?.first ?? 0 }
            if top >= known.count { known += [UInt8](repeating: 0, count: Int(top) + 1 - known.count) }
            return stride(from: Int64(0), through: top, by: 1_000).allSatisfy { settle([], index.contents($0, $0 + 999, and: [])) }
        }

        /// AN ANSWER STANDS FOR THE WHOLE MERGE. Asked again with a later range, a content whose file had come back meanwhile
        /// went from gone to held: what had been left out of it by then was lost, and its record said it was all there.
        private func settle(_ ids: [Int64], _ found: [(id: Int64, ck: String)]?) -> Bool {
            guard let rows = found?.filter({ known.indices ~= Int($0.id) && known[Int($0.id)] == 0 }) else { return false }
            let fresh = index.lock.withLock { Set(index.recent.keys) }
            let unsure = rows.filter { !fresh.contains($0.id) }
            var held = Set<String>()
            for at in stride(from: 0, to: unsure.count, by: 1_000) {
                guard let some = index.live(unsure[at ..< min(unsure.count, at + 1_000)].map(\.ck)) else { return false }
                held.formUnion(some)
            }
            for i in ids where known[Int(i)] == 0 { known[Int(i)] = 2 }   // no such content any more, or:
            for r in rows { known[Int(r.id)] = fresh.contains(r.id) || held.contains(r.ck) ? 1 : 2 }
            return true
        }
    }

    /// nil: they could not be read, which is not "none".
    private func contents(_ lo: Int64, _ hi: Int64, and more: [Int64]) -> [(id: Int64, ck: String)]? {
        readLock.withLock {
            var st: OpaquePointer?, one: OpaquePointer?, out: [(id: Int64, ck: String)] = []
            defer { sqlite3_finalize(st); sqlite3_finalize(one) }
            guard sqlite3_prepare_v2(reader, "SELECT id, ck FROM contents WHERE id BETWEEN ? AND ?;", -1, &st, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(reader, "SELECT id, ck FROM contents WHERE id = ?;", -1, &one, nil) == SQLITE_OK else { return nil }
            sqlite3_bind_int64(st, 1, lo); sqlite3_bind_int64(st, 2, hi)
            var rc = sqlite3_step(st)
            while rc == SQLITE_ROW { out.append((sqlite3_column_int64(st, 0), StoreSchema.hex(Self.blob(st, 1)))); rc = sqlite3_step(st) }
            guard rc == SQLITE_DONE else { return nil }
            for i in more {
                sqlite3_reset(one)
                sqlite3_bind_int64(one, 1, i)
                rc = sqlite3_step(one)
                if rc == SQLITE_ROW { out.append((i, StoreSchema.hex(Self.blob(one, 1)))) } else if rc != SQLITE_DONE { return nil }
            }
            return out
        }
    }

    /// Everything as one run: what no file holds is gone. Merges see to that for what is written again; this is for what was
    /// deleted, once an eighth as many contents have come in as there are, or `now`. Returns at once.
    public func sweep(now: Bool = false) {
        flush()
        tending.async { [weak self] in
            guard let self else { return }
            let runs: [Int64] = self.lock.withLock {
                guard self.openLocked() else { return [] }
                let since = Int(Self.meta(self.db, "since") ?? "0") ?? 0, held = Int(Self.ints(self.db, "SELECT count(*) FROM contents;").first?.first ?? 0)
                return now || since > held / 8 + 100 ? Self.ints(self.db, "SELECT id FROM runs;").map { $0[0] } : []
            }
            guard !runs.isEmpty, self.merge(runs, all: true) else { return }
            self.lock.withLock { _ = Self.setMeta(self.db, "since", "0") }
            self.trim()
        }
    }

    // MARK: - Reading

    /// The backfill has read every text file the index held when it finished. Files indexed since
    /// are recorded as they are read, so it never needs to run again for this sidecar; a new one
    /// (lost, or a new recipe) starts without the mark.
    public var backfilled: Bool {
        get { flush(); return lock.withLock { openLocked() && (Self.meta(db, "backfilled") == "1" || old != nil && Self.meta(old, "backfilled") == "1") } }
        set { flush(); lock.withLock { if openLocked() { _ = Self.setMeta(db, "backfilled", newValue ? "1" : "0") } } }
    }

    /// Contents already read (whatever they held), of the given ones: what the backfill skips.
    public func recorded(_ keys: [String]) -> Set<String> {
        flush()
        return lock.withLock {
            guard openLocked(), !keys.isEmpty else { return [] }
            var out = Set<String>(), st: OpaquePointer?, was: OpaquePointer?
            defer { sqlite3_finalize(st); sqlite3_finalize(was) }
            guard sqlite3_prepare_v2(db, "SELECT 1 FROM contents WHERE ck = ?;", -1, &st, nil) == SQLITE_OK else { return [] }
            if old != nil { sqlite3_prepare_v2(old, "SELECT 1 FROM keys WHERE ck = ?;", -1, &was, nil) }
            for k in keys {
                sqlite3_reset(st)
                StoreSchema.hexToBytes(k).withUnsafeBytes { _ = sqlite3_bind_blob(st, 1, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
                if sqlite3_step(st) == SQLITE_ROW { out.insert(k); continue }
                guard was != nil else { continue }
                sqlite3_reset(was)
                sqlite3_bind_text(was, 1, k, -1, SQLITE_TRANSIENT)
                if sqlite3_step(was) == SQLITE_ROW { out.insert(k) }
            }
            return out
        }
    }

    /// Contents holding EVERY one of `tokens` (each in any of its chunks), with the first chunk the
    /// first token is in. Capped: a token in hundreds of files is not a lookup any more. Files, not versions of them: a
    /// note saved two hundred times is one.
    public func lookup(_ tokens: [String], limit: Int = 200) -> [(contentKey: String, chunk: Int)] {
        var hashes: [UInt64] = []
        for t in tokens { let h = Self.hash(t); if !hashes.contains(h) { hashes.append(h) } }
        guard !hashes.isEmpty else { return [] }
        flush()
        guard lock.withLock({ openLocked() }) else { return [] }
        let before = inOld(tokens, limit: limit)
        let found: [(ck: String, chunk: Int)] = readLock.withLock {
            // One look at the file: a merge may put another run in the place of these meanwhile.
            guard Self.exec(reader, "BEGIN;") else { return [] }
            defer { Self.exec(reader, "COMMIT;") }
            var by: [OpaquePointer?] = []
            defer { by.forEach { sqlite3_finalize($0) } }
            for r in Self.ints(reader, "SELECT id FROM runs;") {
                var st: OpaquePointer?
                if sqlite3_prepare_v2(reader, "SELECT h, b FROM r\(r[0]) WHERE h <= ? ORDER BY h DESC LIMIT 1;", -1, &st, nil) == SQLITE_OK { by.append(st) }
            }
            var all: [Int64: UInt32]?
            for h in hashes {
                var places: [Place] = []
                for st in by {
                    sqlite3_reset(st)
                    sqlite3_bind_int64(st, 1, Int64(h))
                    guard sqlite3_step(st) == SQLITE_ROW else { continue }
                    var c = Cursor(first: UInt64(sqlite3_column_int64(st, 0)), bytes: Self.blob(st, 1))
                    while c.next(until: h), c.hash < h {}
                    guard c.hash == h else { continue }
                    if c.isCommon { return [] }
                    places += c.places
                }
                let here = Dictionary(places.map { ($0.content, $0.chunk) }, uniquingKeysWith: Swift.min)
                all = all.map { $0.filter { here[$0.key] != nil } } ?? here
                if all!.isEmpty { return [] }
            }
            var st: OpaquePointer?, out: [(ck: String, chunk: Int)] = []
            defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(reader, "SELECT ck FROM contents WHERE id = ?;", -1, &st, nil) == SQLITE_OK else { return [] }
            for (id, chunk) in all ?? [:] {
                sqlite3_reset(st)
                sqlite3_bind_int64(st, 1, id)
                if sqlite3_step(st) == SQLITE_ROW { out.append((StoreSchema.hex(Self.blob(st, 0)), Int(chunk))) }
            }
            return out
        }
        var out = Dictionary(found.map { ($0.ck, $0.chunk) }, uniquingKeysWith: Swift.min)
        for (ck, chunk) in before where out[ck] == nil { out[ck] = chunk }
        if out.count > limit, let held = live(Array(out.keys)) { out = out.filter { held.contains($0.key) } }
        return out.count > limit ? [] : out.map { ($0.key, $0.value) }
    }

    // MARK: - Taking over the FTS5 file

    /// The lookup in the file of builds up to 0.25.0, for as long as it has not been taken over.
    private func inOld(_ tokens: [String], limit: Int) -> [(String, Int)] {
        lock.withLock {
            var st: OpaquePointer?, ks: OpaquePointer?
            defer { sqlite3_finalize(st); sqlite3_finalize(ks) }
            guard let o = old, sqlite3_prepare_v2(o, "SELECT rowid FROM ids WHERE ids MATCH ? LIMIT \(4 * limit + 1);", -1, &st, nil) == SQLITE_OK,
                  sqlite3_prepare_v2(o, "SELECT ck FROM keys WHERE id = ?;", -1, &ks, nil) == SQLITE_OK else { return [] }
            var all: [Int64: Int]?
            for t in tokens {
                sqlite3_reset(st)
                sqlite3_bind_text(st, 1, "\"\(t)\"", -1, SQLITE_TRANSIENT)
                var here: [Int64: Int] = [:], rows = 0
                while sqlite3_step(st) == SQLITE_ROW {
                    let r = sqlite3_column_int64(st, 0)
                    here[r >> 20] = min(here[r >> 20] ?? .max, Int(r & 0xF_FFFF))
                    rows += 1
                }
                if rows > 4 * limit { return [] }
                all = all.map { $0.filter { here[$0.key] != nil } } ?? here
            }
            return (all ?? [:]).compactMap { id, chunk in
                sqlite3_reset(ks)
                sqlite3_bind_int64(ks, 1, id)
                return sqlite3_step(ks) == SQLITE_ROW ? sqlite3_column_text(ks, 0).map { (String(cString: $0), chunk) } : nil
            }
        }
    }

    /// The FTS5 file's postings in runs, read out of it in the order of its terms: no document is read again, and until it
    /// is done lookups ask both. Killed, it goes on after the last term it has written. Then the old file is deleted.
    private func takeOver() {
        guard let from: (after: String, begun: Bool) = lock.withLock({ old == nil ? nil : (Self.meta(db, "took") ?? "", Self.meta(db, "took") != nil) }),
              let o = Self.open(oldURL, SQLITE_OPEN_READWRITE) else { return }
        defer { lock.withLock { taking = nil }; sqlite3_close_v2(o) }
        guard lock.withLock({ if !closing { taking = o }; return !closing }) else { return }
        let t0 = Date()
        Self.exec(o, "CREATE VIRTUAL TABLE temp.v USING fts5vocab('main', 'ids', 'instance');")
        // The contents first, those a file holds: what the rest had is left behind.
        if !from.begun {
            var st: OpaquePointer?, batch: [(id: Int64, ck: String, n: Int)] = []
            defer { sqlite3_finalize(st) }
            guard sqlite3_prepare_v2(o, "SELECT id, ck, CASE chunks WHEN '' THEN 0 ELSE length(chunks) - length(replace(chunks, ',', '')) + 1 END FROM keys;", -1, &st, nil) == SQLITE_OK else { return }
            while true {
                let row = sqlite3_step(st) == SQLITE_ROW
                if row, let ck = sqlite3_column_text(st, 1) { batch.append((sqlite3_column_int64(st, 0), String(cString: ck), -1)) }
                if batch.count >= 1_000 || !row {
                    guard let held = live(batch.map(\.ck)) else { return }
                    let keep = batch.filter { held.contains($0.ck) }
                    batch = []
                    guard lock.withLock({ keepLocked(keep) }) else { return }
                }
                if !row { break }
            }
            guard lock.withLock({ Self.setMeta(db, "took", "") }) else { return }
        }
        let kept = readLock.withLock { Set(Self.ints(reader, "SELECT id FROM contents WHERE n = -1;").map { $0[0] }) }
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(o, "SELECT term, doc FROM temp.v WHERE term > ?;", -1, &st, nil) == SQLITE_OK else { return }
        sqlite3_bind_text(st, 1, from.after, -1, SQLITE_TRANSIENT)
        // One array of places and one of where each hash's are: a small array for each of 44M hashes was most of a gigabyte.
        var lists: [(hash: UInt64, from: Int, to: Int, common: Bool)] = [], flat: [Place] = []
        var term: [UInt8] = [], places: [Place] = []
        func end() {
            guard !term.isEmpty, !places.isEmpty else { return }
            let common = places.count > Self.common, from = flat.count
            if !common { flat += places }
            lists.append((term.withUnsafeBufferPointer { Self.hash($0) }, from, flat.count, common))
            places.removeAll(keepingCapacity: true)
        }
        func writeOut() -> Bool {
            lists.sort { $0.hash < $1.hash }
            var blocks = Blocks(), i = 0
            while i < lists.count {
                var j = i + 1
                while j < lists.count, lists[j].hash == lists[i].hash { j += 1 }
                let common = lists[i ..< j].contains { $0.common }
                blocks.add(lists[i].hash, j == i + 1 ? flat[lists[i].from ..< lists[i].to] : Self.merged(lists[i ..< j].flatMap { flat[$0.from ..< $0.to] })[...], common: common)
                i = j
            }
            blocks.close()
            lists.removeAll(keepingCapacity: true); flat.removeAll(keepingCapacity: true)
            let through = String(decoding: term, as: UTF8.self)
            return lock.withLock {
                guard !closing, Self.exec(db, "BEGIN IMMEDIATE;") else { return false }
                guard let run = blocks.done.isEmpty ? 0 : newRunLocked(), run == 0 || write(blocks.done, to: run),
                      run == 0 || Self.exec(db, "INSERT INTO runs(id, bytes) VALUES(\(run), \(blocks.bytes));"),
                      Self.setMeta(db, "took", through) else { Self.exec(db, "ROLLBACK;"); return false }
                return Self.exec(db, "COMMIT;")
            }
        }
        while true {
            let rc = sqlite3_step(st)
            guard rc == SQLITE_ROW || rc == SQLITE_DONE else { return }   // locked, or damaged: tried again at the next open
            if rc == SQLITE_DONE { break }
            guard let p = sqlite3_column_text(st, 0) else { continue }
            let t = UnsafeBufferPointer(start: p, count: Int(sqlite3_column_bytes(st, 0)))
            if !(t.count == term.count && memcmp(t.baseAddress!, term, t.count) == 0) {
                end()
                if flat.count + lists.count > 4_000_000 { guard writeOut() else { return } }
                term = Array(t)
            }
            let doc = sqlite3_column_int64(st, 1), content = doc >> 20
            // In a term documents come in order, so a content's first is its first chunk.
            if kept.contains(content), places.last?.content != content { places.append(Place(content: content, chunk: UInt32(doc & 0xF_FFFF))) }
        }
        end()
        guard writeOut() else { return }
        lock.withLock {
            if Self.meta(old, "backfilled") == "1" { _ = Self.setMeta(db, "backfilled", "1") }
            Self.exec(db, "DELETE FROM meta WHERE k = 'took';")
            dropOldLocked()
        }
        omniPerfLog(String(format: "identifiers taken over: %d contents in %.0f s", kept.count, -t0.timeIntervalSinceNow))
    }

    /// Contents of the FTS5 file, with its ids. How they were cut is not known (-1): read again, they are written again.
    private func keepLocked(_ rows: [(id: Int64, ck: String, n: Int)]) -> Bool {
        guard !rows.isEmpty else { return true }
        guard Self.exec(db, "BEGIN IMMEDIATE;") else { return false }
        var st: OpaquePointer?
        defer { sqlite3_finalize(st) }
        guard sqlite3_prepare_v2(db, "INSERT OR IGNORE INTO contents(id, ck, n) VALUES(?, ?, ?);", -1, &st, nil) == SQLITE_OK else { Self.exec(db, "ROLLBACK;"); return false }
        for r in rows {
            sqlite3_reset(st)
            sqlite3_bind_int64(st, 1, r.id)
            StoreSchema.hexToBytes(r.ck).withUnsafeBytes { _ = sqlite3_bind_blob(st, 2, $0.baseAddress, Int32($0.count), SQLITE_TRANSIENT) }
            sqlite3_bind_int64(st, 3, Int64(r.n))
            guard sqlite3_step(st) == SQLITE_DONE else { Self.exec(db, "ROLLBACK;"); return false }
        }
        return Self.exec(db, "COMMIT;")
    }

    /// Everything done that was asked for, merges included (tests, tools).
    public func settle() { flush(); tending.sync {} }
}

private let SQLITE_TRANSIENT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
private let SQLITE_STATIC = unsafeBitCast(0, to: sqlite3_destructor_type.self)
