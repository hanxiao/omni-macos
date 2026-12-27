import Foundation

/// The resident path table, shaped the way v5 stores paths: directories once, file names once, and
/// a directory id per file.
///
/// It replaces two collections that held every path as a Swift String - `idPath: [String]` (id ->
/// path) and `pathID: [String: Int32]` (path -> id). Measured on a 2,738,897-file index: 393 MB of
/// path text held in 549 MB of String objects, plus the two collections' own storage, for a set of
/// paths that is 89 MB of names over 36 MB of directories. That is the same duplication the
/// `dirs`/`files` split removed from the database, still present in memory.
///
/// WHAT IT PRESERVES EXACTLY
///
/// Lookup is by Swift's CANONICAL string equality, not bytes, because the store depends on it:
/// `storedSpellingLocked` maps an NFC spelling from a watcher event onto the NFD bytes an older
/// build wrote, and a byte-keyed table would call that file new and index it twice. So entries are
/// hashed with Swift's own String hash (which is consistent with canonical equality by the Hashable
/// contract), and a hash match is confirmed by bytes when both sides are ASCII - where the two
/// equalities coincide - and by String comparison otherwise.
///
/// Appending a path that is already a key does not deduplicate: it adds a second id and re-points
/// the key at it, exactly what `idPath.append(p); pathID[p] = id` did. Only a sidecar install can
/// do that (internPath looks up first), and only from a table this one wrote.
///
/// WHAT IT OFFERS THAT THE OLD PAIR COULD NOT
///
/// Byte access without building a String, and a directory id per file. A folder filter becomes one
/// decision per DIRECTORY: a name cannot contain "/", so a path lies under `folder/` exactly when
/// its directory part does. On the index above that is 279,097 decisions instead of 2,738,897
/// String prefix tests.
struct PathTable: Sendable {
    // Directories: the path up to and including its last "/", interned. "" for a path with none.
    private var dirBlob: [UInt8] = []
    private var dirEnd: [UInt32] = []        // dir d spans dirBlob[dirStart(d) ..< dirEnd[d]]
    private var dirHash: [UInt64] = []
    private var dirIndex: [Int32] = []       // open addressing, id + 1, 0 = empty

    // Files: the rest of the path, and which directory it sits in.
    private var nameBlob: [UInt8] = []
    private var nameEnd: [UInt32] = []
    private var fileDir: [Int32] = []
    private var fileHash: [UInt32] = []      // the low half of Swift's canonical String hash of the full path
    private var index: [Int32] = []          // open addressing over fileHash, id + 1, 0 = empty

    /// Number of ids, including any a duplicated append left unreachable by key. `idPath.count`.
    private(set) var count = 0
    /// Number of distinct keys. `pathID.count`.
    private(set) var keyCount = 0

    init() {}

    var isEmpty: Bool { count == 0 }
    var indices: Range<Int> { 0 ..< count }
    var dirCount: Int { dirEnd.count }

    // MARK: - Reading

    @inline(__always) private func dirStart(_ d: Int) -> Int { d == 0 ? 0 : Int(dirEnd[d - 1]) }
    @inline(__always) private func dirStop(_ d: Int) -> Int { Int(dirEnd[d]) }
    @inline(__always) private func nameStart(_ i: Int) -> Int { i == 0 ? 0 : Int(nameEnd[i - 1]) }
    @inline(__always) private func nameStop(_ i: Int) -> Int { Int(nameEnd[i]) }

    /// What `id`, `equals` and a kept id are compared by. Swift's own hash, so that equal Strings have equal ones.
    @inline(__always) static func hash(_ p: String) -> UInt32 { UInt32(truncatingIfNeeded: p.hashValue) }

    /// The path for id `i`, as a new String. One allocation; use the byte accessors in loops.
    subscript(i: Int) -> String {
        let d = Int(fileDir[i])
        let ds = dirStart(d), de = dirStop(d), ns = nameStart(i), ne = nameStop(i)
        let n = (de - ds) + (ne - ns)
        return String(unsafeUninitializedCapacity: n) { buf in
            dirBlob.withUnsafeBufferPointer { db in
                _ = UnsafeMutableBufferPointer(rebasing: buf[0 ..< de - ds])
                    .initialize(from: UnsafeBufferPointer(rebasing: db[ds ..< de]))
            }
            nameBlob.withUnsafeBufferPointer { nb in
                _ = UnsafeMutableBufferPointer(rebasing: buf[de - ds ..< n])
                    .initialize(from: UnsafeBufferPointer(rebasing: nb[ns ..< ne]))
            }
            return n
        }
    }

    @inline(__always) func dirID(_ i: Int) -> Int32 { fileDir[i] }

    /// A directory's bytes, including its trailing "/".
    @inline(__always) func withDirBytes<R>(_ d: Int, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        let s = dirStart(d), e = dirStop(d)
        return dirBlob.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[s ..< e])) }
    }

    /// Every folder holding indexed files whose path ends in the components of `name` ("Edge",
    /// "Edge/deep"), whatever case: the folders an `in:` value names when it is a folder's NAME,
    /// the way the results' Folder column shows it. One pass over the directories (279k on a
    /// 2.7M-file index), comparing bytes for an ASCII name and Strings otherwise.
    func folders(named name: String) -> Set<String> {
        let parts = name.split(separator: "/").filter { !$0.isEmpty }
        guard !parts.isEmpty else { return [] }
        let needle = "/" + parts.joined(separator: "/") + "/"
        var out = Set<String>()
        if needle.utf8.allSatisfy({ $0 < 0x80 }) {
            let nb = Array(needle.lowercased().utf8)
            for d in 0 ..< dirCount {
                withDirBytes(d) { db in
                    guard db.count >= nb.count else { return }
                    var k = 0
                    while k + nb.count <= db.count {
                        var j = 0
                        while j < nb.count {
                            var c = db[k + j]
                            if c >= 0x41, c <= 0x5A { c += 0x20 }
                            if c != nb[j] { break }
                            j += 1
                        }
                        if j == nb.count {
                            out.insert(String(decoding: UnsafeBufferPointer(rebasing: db[0 ..< k + nb.count - 1]), as: UTF8.self))
                        }
                        k += 1
                    }
                }
            }
        } else {
            for d in 0 ..< dirCount {
                let dir = withDirBytes(d) { String(decoding: $0, as: UTF8.self) }
                var from = dir.startIndex
                while let r = dir.range(of: needle, options: [.caseInsensitive], range: from ..< dir.endIndex) {
                    out.insert(String(dir[..<dir.index(before: r.upperBound)]))
                    from = dir.index(after: r.lowerBound)
                }
            }
        }
        return out
    }

    /// A file's name bytes: the path after its last "/".
    @inline(__always) func withNameBytes<R>(_ i: Int, _ body: (UnsafeBufferPointer<UInt8>) -> R) -> R {
        let s = nameStart(i), e = nameStop(i)
        return nameBlob.withUnsafeBufferPointer { body(UnsafeBufferPointer(rebasing: $0[s ..< e])) }
    }

    /// Byte length of the full path.
    @inline(__always) func byteCount(_ i: Int) -> Int {
        let d = Int(fileDir[i])
        return (dirStop(d) - dirStart(d)) + (nameStop(i) - nameStart(i))
    }

    /// Does path `i` equal `s` under Swift's String equality? No allocation unless the hashes agree
    /// and one side is not ASCII.
    /// The path's hash as stored: lets a caller holding an id across a reload of the table check
    /// that the id still names the file it resolved, without building the path.
    func hashOf(_ i: Int) -> UInt32 { fileHash[i] }

    func equals(_ i: Int, _ s: String, hash: UInt32) -> Bool {
        guard fileHash[i] == hash else { return false }
        var s = s
        let fast: Bool? = s.withUTF8 { q -> Bool? in
            guard q.count == byteCount(i) else { return allASCII(q) && pathIsASCII(i) ? false : nil }
            let d = Int(fileDir[i])
            let dl = dirStop(d) - dirStart(d)
            let dirSame = dl == 0 || withDirBytes(d) { memcmp($0.baseAddress, q.baseAddress, dl) == 0 }
            let nameSame = withNameBytes(i) { nb in
                nb.isEmpty || memcmp(nb.baseAddress, q.baseAddress! + dl, nb.count) == 0
            }
            if dirSame && nameSame { return true }
            return allASCII(q) && pathIsASCII(i) ? false : nil
        }
        if let fast { return fast }
        return self[i] == s
    }

    private func pathIsASCII(_ i: Int) -> Bool {
        withDirBytes(Int(fileDir[i])) { allASCII($0) } && withNameBytes(i) { allASCII($0) }
    }

    /// `self[i] < self[j]` under Swift's String ordering, without building either String when both
    /// are ASCII - there the ordering is plain byte order. A sort comparator runs this n log n times,
    /// so building two Strings per call turned a 15 ms listing into 81 ms at 100k files.
    func less(_ i: Int, _ j: Int) -> Bool {
        if let r = asciiCompare(i, j) { return r < 0 }
        return self[i] < self[j]
    }

    /// Byte comparison of two ASCII paths: <0, 0, >0. nil when either is not ASCII.
    private func asciiCompare(_ i: Int, _ j: Int) -> Int? {
        let di = Int(fileDir[i]), dj = Int(fileDir[j])
        return dirBlob.withUnsafeBufferPointer { db -> Int? in
            nameBlob.withUnsafeBufferPointer { nb -> Int? in
                let a0 = UnsafeBufferPointer(rebasing: db[dirStart(di) ..< dirStop(di)])
                let a1 = UnsafeBufferPointer(rebasing: nb[nameStart(i) ..< nameStop(i)])
                let b0 = UnsafeBufferPointer(rebasing: db[dirStart(dj) ..< dirStop(dj)])
                let b1 = UnsafeBufferPointer(rebasing: nb[nameStart(j) ..< nameStop(j)])
                let la = a0.count + a1.count, lb = b0.count + b1.count
                @inline(__always) func at(_ x0: UnsafeBufferPointer<UInt8>, _ x1: UnsafeBufferPointer<UInt8>,
                                          _ k: Int) -> UInt8 { k < x0.count ? x0[k] : x1[k - x0.count] }
                var k = 0
                while k < la && k < lb {
                    let x = at(a0, a1, k), y = at(b0, b1, k)
                    if x >= 0x80 || y >= 0x80 { return nil }
                    if x != y { return Int(x) - Int(y) }
                    k += 1
                }
                // A common prefix: the shorter sorts first - provided neither tail is non-ASCII.
                for q in k ..< la where at(a0, a1, q) >= 0x80 { return nil }
                for q in k ..< lb where at(b0, b1, q) >= 0x80 { return nil }
                return la - lb
            }
        }
    }

    // MARK: - Lookup

    /// The id a path maps to, by canonical equality. `pathID[p]`.
    func id(_ p: String) -> Int32? {
        guard !index.isEmpty else { return nil }
        let h = Self.hash(p)
        let mask = index.count - 1
        var b = Int(h) & mask
        while true {
            let e = index[b]
            if e == 0 { return nil }
            if equals(Int(e - 1), p, hash: h) { return e - 1 }
            b = (b + 1) & mask
        }
    }

    /// The spelling stored for the key `p` matches, which may differ from `p` in normalization.
    func storedSpelling(_ p: String) -> String? { id(p).map { self[Int($0)] } }

    /// Look up, or append if absent. `internPath` without the side tables.
    mutating func intern(_ p: String) -> (id: Int32, isNew: Bool) {
        if let e = id(p) { return (e, false) }
        return (append(p), true)
    }

    // MARK: - Writing

    /// Add an id for `p` and point its key at it. Does NOT deduplicate - see the type comment.
    @discardableResult
    mutating func append(_ p: String) -> Int32 {
        let h = Self.hash(p)
        var p = p
        p.withUTF8 { q in
            // Split after the last "/": that is the directory part, the rest is the name.
            var cut = q.count
            while cut > 0, q[cut - 1] != UInt8(ascii: "/") { cut -= 1 }
            let d = internDir(UnsafeBufferPointer(rebasing: q[0 ..< cut]))
            fileDir.append(d)
            nameBlob.append(contentsOf: UnsafeBufferPointer(rebasing: q[cut ..< q.count]))
            nameEnd.append(UInt32(nameBlob.count))
        }
        let id = Int32(count)
        fileHash.append(h)
        count += 1
        if (keyCount + 1) * 10 > index.count * 7 { growIndex() }
        // Re-point an existing equal key, or claim the first empty bucket.
        let mask = index.count - 1
        var b = Int(h) & mask
        while true {
            let e = index[b]
            if e == 0 { index[b] = id + 1; keyCount += 1; break }
            if equals(Int(e - 1), p, hash: h) { index[b] = id + 1; break }
            b = (b + 1) & mask
        }
        return id
    }

    private mutating func growIndex() {
        var n = Swift.max(16, index.count * 2)
        while (keyCount + 1) * 10 > n * 7 { n *= 2 }
        var fresh = [Int32](repeating: 0, count: n)
        let mask = n - 1
        // Each bucket's CURRENT target, so a key re-pointed by a duplicate append stays re-pointed.
        for e in index where e != 0 {
            var b = Int(fileHash[Int(e - 1)]) & mask
            while fresh[b] != 0 { b = (b + 1) & mask }
            fresh[b] = e
        }
        index = fresh
    }

    private mutating func internDir(_ q: UnsafeBufferPointer<UInt8>) -> Int32 {
        let h = Self.fnv(q)
        if (dirEnd.count + 1) * 10 > dirIndex.count * 7 { growDirIndex() }
        let mask = dirIndex.count - 1
        var b = Int(h & UInt64(mask))
        while true {
            let e = dirIndex[b]
            if e == 0 { break }
            let d = Int(e - 1)
            if dirHash[d] == h, dirStop(d) - dirStart(d) == q.count,
               withDirBytes(d, { q.count == 0 || memcmp($0.baseAddress, q.baseAddress, q.count) == 0 }) {
                return Int32(d)
            }
            b = (b + 1) & mask
        }
        let d = Int32(dirEnd.count)
        dirBlob.append(contentsOf: q)
        dirEnd.append(UInt32(dirBlob.count))
        dirHash.append(h)
        dirIndex[b] = d + 1
        return d
    }

    private mutating func growDirIndex() {
        var n = Swift.max(16, dirIndex.count * 2)
        while (dirEnd.count + 1) * 10 > n * 7 { n *= 2 }
        var fresh = [Int32](repeating: 0, count: n)
        let mask = n - 1
        for d in 0 ..< dirEnd.count {
            var b = Int(dirHash[d] & UInt64(mask))
            while fresh[b] != 0 { b = (b + 1) & mask }
            fresh[b] = Int32(d) + 1
        }
        dirIndex = fresh
    }

    mutating func removeAll(keepingCapacity keep: Bool = false) {
        dirBlob.removeAll(keepingCapacity: keep); dirEnd.removeAll(keepingCapacity: keep)
        dirHash.removeAll(keepingCapacity: keep)
        nameBlob.removeAll(keepingCapacity: keep); nameEnd.removeAll(keepingCapacity: keep)
        fileDir.removeAll(keepingCapacity: keep); fileHash.removeAll(keepingCapacity: keep)
        // The indexes are cleared, not shrunk, when capacity is kept: zeroing is the reset.
        if keep {
            for i in index.indices { index[i] = 0 }
            for i in dirIndex.indices { dirIndex[i] = 0 }
        } else {
            index = []; dirIndex = []
        }
        count = 0; keyCount = 0
    }

    mutating func reserveCapacity(_ files: Int) {
        fileDir.reserveCapacity(files); fileHash.reserveCapacity(files); nameEnd.reserveCapacity(files)
    }

    // MARK: - Folder membership

    /// How "under a folder" is judged. Both exist in the store today and each call site keeps its
    /// own: the search filter and folder delete compare BYTES (the way SQLite's range scan does),
    /// while the folder counts and the folder map use Swift's `String.hasPrefix`, which is
    /// canonical and grapheme-aware.
    enum PrefixSemantics { case bytes, string }

    /// For every id: `path == folder || path` lies under `folder + "/"`, judged by `semantics`.
    /// `==` is canonical String equality in both cases, as it was at every call site.
    ///
    /// ONE DECISION PER DIRECTORY, and that is exact rather than approximate: the folder's closing
    /// "/" must fall inside the directory part, because a name contains no "/". With byte semantics
    /// that settles it. With String semantics one case remains: a file sitting DIRECTLY in the
    /// folder whose name begins with a combining mark, where the full path clusters the mark onto
    /// the "/" and `hasPrefix` says no. Those files - direct children with a non-ASCII first byte -
    /// are judged on their full String; nothing else builds one.
    func filesUnder(_ folder: String, semantics: PrefixSemantics) -> [Bool] {
        var out = [Bool](repeating: false, count: count)
        guard count > 0 else { return out }
        var m = FolderMatch(folder, semantics: semantics)
        extend(&m)
        let dirMatch = m.dirMatch, dirExact = m.dirExact, pfx = m.pfx
        for i in 0 ..< count {
            let d = Int(fileDir[i])
            var v = dirMatch[d]
            if semantics == .string, dirExact[d],
               withNameBytes(i, { !$0.isEmpty && $0[0] >= 0x80 }) {
                v = self[i].hasPrefix(pfx)
            }
            out[i] = v
        }
        if let e = m.folderID { out[Int(e)] = true }
        return out
    }

    /// `filesUnder`'s decision for one folder, KEPT: the per-directory half is made once per
    /// directory and extended as directories are added (the table only appends them), so a caller
    /// that asks about a few files at a time - the per-folder counts, fed the files whose liveness
    /// flipped - pays for those files and the new directories, not for the whole table.
    struct FolderMatch: Sendable {
        let folder: String
        let semantics: PrefixSemantics
        fileprivate let pfx: String
        fileprivate let pfxBytes: [UInt8]
        fileprivate let pfxASCII: Bool
        fileprivate var dirMatch: [Bool] = []
        fileprivate var dirExact: [Bool] = []   // the dir IS the folder
        fileprivate var folderID: Int32?        // the file whose path IS the folder
        init(_ folder: String, semantics: PrefixSemantics) {
            self.folder = folder; self.semantics = semantics
            pfx = folder + "/"
            pfxBytes = Array(pfx.utf8)
            pfxASCII = pfxBytes.allSatisfy { $0 < 0x80 }
        }
    }

    /// Bring `m` up to this table: decide the directories added since, and look the folder up as
    /// a file (it can be interned later than the match was made).
    func extend(_ m: inout FolderMatch) {
        let first = m.dirMatch.count
        if first < dirCount {
            // The loop filesUnder always ran, over the new directories only: local arrays written
            // by index, appended once.
            let pfx = m.pfx, pfxBytes = m.pfxBytes, pfxASCII = m.pfxASCII, semantics = m.semantics
            var dirMatch = [Bool](repeating: false, count: dirCount - first)
            var dirExact = [Bool](repeating: false, count: dirCount - first)
            for d in first ..< dirCount {
                let k = d - first
                withDirBytes(d) { db in
                    let bytePrefix = db.count >= pfxBytes.count
                        && memcmp(db.baseAddress, pfxBytes, pfxBytes.count) == 0
                    switch semantics {
                    case .bytes:
                        dirMatch[k] = bytePrefix
                    case .string:
                        if pfxASCII && allASCII(db) {
                            dirMatch[k] = bytePrefix
                            dirExact[k] = bytePrefix && db.count == pfxBytes.count
                        } else {
                            let ds = String(decoding: db, as: UTF8.self)
                            dirMatch[k] = ds.hasPrefix(pfx)
                            dirExact[k] = dirMatch[k] && ds == pfx
                        }
                    }
                }
            }
            m.dirMatch += dirMatch; m.dirExact += dirExact
        }
        m.folderID = id(m.folder)
    }

    /// `filesUnder(m.folder, m.semantics)[i]`, for a match extended to this table.
    @inline(__always) func contains(_ i: Int, _ m: FolderMatch) -> Bool {
        if let e = m.folderID, Int(e) == i { return true }
        let d = Int(fileDir[i])
        if m.semantics == .string, m.dirExact[d], withNameBytes(i, { !$0.isEmpty && $0[0] >= 0x80 }) {
            return self[i].hasPrefix(m.pfx)
        }
        return m.dirMatch[d]
    }

    /// Does the path end in "." + `ext`, ASCII-case-insensitively? `SearchFilter.hasExtensionCI` on
    /// the name bytes, which is the same answer: an extension cannot contain "/", so its dot and
    /// letters all sit in the name.
    func hasExtensionCI(_ i: Int, _ ext: [UInt8]) -> Bool {
        withNameBytes(i) { nb in
            guard nb.count >= ext.count + 1, nb[nb.count - ext.count - 1] == UInt8(ascii: ".") else {
                return false
            }
            let base = nb.count - ext.count
            for k in 0 ..< ext.count {
                var a = nb[base + k]; if a >= 65 && a <= 90 { a += 32 }
                var b = ext[k];       if b >= 65 && b <= 90 { b += 32 }
                if a != b { return false }
            }
            return true
        }
    }

    // MARK: - Sidecar encoding

    // MARK: - The table in a file

    /// The arrays as they are kept in the row file (`RowFile`), in this order.
    static let sectionCount = 5
    func withSection<R>(_ k: Int, _ body: (UnsafeRawBufferPointer) -> R) -> R {
        switch k {
        case 0: return dirBlob.withUnsafeBytes(body)
        case 1: return dirEnd.withUnsafeBytes(body)
        case 2: return nameBlob.withUnsafeBytes(body)
        case 3: return nameEnd.withUnsafeBytes(body)
        default: return fileDir.withUnsafeBytes(body)
        }
    }

    /// The table those sections are of. Swift's String hash is seeded anew in every process, so the paths are hashed
    /// again, on every core (2.7M: 1.06 s one after another). A path that is there twice points at its later id, as
    /// appending it did. nil when the sections do not describe one table.
    init?(sections s: [UnsafeRawBufferPointer]) {
        guard s.count == Self.sectionCount, s[1].count % 4 == 0, s[3].count % 4 == 0, s[2].count <= Int(UInt32.max), s[4].count == s[3].count else { return nil }
        dirBlob = Array(s[0]); dirEnd = Array(s[1].bindMemory(to: UInt32.self))
        nameBlob = Array(s[2]); nameEnd = Array(s[3].bindMemory(to: UInt32.self)); fileDir = Array(s[4].bindMemory(to: Int32.self))
        func rises(_ ends: [UInt32], to n: Int) -> Bool {
            var prev: UInt32 = 0, ok = true
            for e in ends { ok = ok && e >= prev; prev = e }
            return ok && Int(prev) == n
        }
        let dirs = dirEnd.count
        guard rises(dirEnd, to: dirBlob.count), rises(nameEnd, to: nameBlob.count), fileDir.allSatisfy({ $0 >= 0 && Int($0) < dirs }) else { return nil }
        count = fileDir.count
        dirHash = (0 ..< dirs).map { withDirBytes($0, Self.fnv) }
        dirIndex = []
        if dirs > 0 { growDirIndex() }

        let n = count, slab = 16_384, table = self
        fileHash = [UInt32](unsafeUninitializedCapacity: n) { out, made in
            nonisolated(unsafe) let out = out
            DispatchQueue.concurrentPerform(iterations: (n + slab - 1) / slab) { t in
                for i in t * slab ..< Swift.min(n, (t + 1) * slab) { (out.baseAddress! + i).initialize(to: Self.hash(table[i])) }
            }
            made = n
        }
        var room = 16
        while n * 10 > room * 7 { room *= 2 }
        index = [Int32](repeating: 0, count: n == 0 ? 0 : room)
        let mask = room - 1
        for i in 0 ..< n {
            var b = Int(fileHash[i]) & mask
            while true {
                let e = index[b]
                if e == 0 { index[b] = Int32(i) + 1; keyCount += 1; break }
                if fileHash[Int(e - 1)] == fileHash[i], self[Int(e - 1)] == self[i] { index[b] = Int32(i) + 1; break }
                b = (b + 1) & mask
            }
        }
    }

    /// `(self[i] as NSString).pathExtension.lowercased()`, read off the name's bytes.
    ///
    /// The index load asks this once per file - 2.7M times on a large index - and building the
    /// path String to hand to NSString was about half of the row rebuild's 2.2 s. Only a plain
    /// ASCII letters-and-digits extension is decided here; everything else (a leading dot as in
    /// `.bashrc`, a space, non-ASCII, a trailing dot) is answered by NSString itself, so the result
    /// is identical by construction. Checked against NSString on 2,739,258 real paths: 0 mismatches.
    func lowercasedExtension(_ i: Int) -> String {
        let ns = nameStart(i), ne = nameStop(i)
        let fast: String? = nameBlob.withUnsafeBufferPointer { b in
            var dot = -1
            var j = ne - 1
            while j >= ns { if b[j] == UInt8(ascii: ".") { dot = j; break }; j -= 1 }
            if dot < 0 { return "" }
            if dot == ns || dot == ne - 1 { return nil }
            var out = [UInt8](); out.reserveCapacity(ne - dot - 1)
            for k in (dot + 1) ..< ne {
                let c = b[k]
                if (c >= 48 && c <= 57) || (c >= 97 && c <= 122) { out.append(c) }
                else if c >= 65 && c <= 90 { out.append(c + 32) }
                else { return nil }
            }
            return String(decoding: out, as: UTF8.self)
        }
        return fast ?? (self[i] as NSString).pathExtension.lowercased()
    }

    // MARK: - Accounting

    /// Every byte this table holds, by capacity - which is what is resident.
    var residentBytes: Int {
        dirBlob.capacity + nameBlob.capacity
            + (dirEnd.capacity + nameEnd.capacity + fileHash.capacity) * MemoryLayout<UInt32>.stride
            + dirHash.capacity * MemoryLayout<UInt64>.stride
            + (dirIndex.capacity + index.capacity + fileDir.capacity) * MemoryLayout<Int32>.stride
    }

    /// Bytes of path text, the part a shorter path would shrink.
    var textBytes: Int { dirBlob.count + nameBlob.count }

    // MARK: - Helpers

    @inline(__always) static func fnv(_ q: UnsafeBufferPointer<UInt8>) -> UInt64 {
        var h: UInt64 = 0xcbf2_9ce4_8422_2325
        for b in q { h = (h ^ UInt64(b)) &* 0x0000_0100_0000_01b3 }
        return h
    }
}

@inline(__always) private func allASCII(_ q: UnsafeBufferPointer<UInt8>) -> Bool {
    for b in q where b >= 0x80 { return false }
    return true
}

/// A SearchFilter's PATH clauses compiled against a PathTable, answering per file id from bytes.
///
/// For code that asks about files LAZILY - the reducer tests only the files that could still make
/// the top K, which on a broad filter is a handful - where precomputing a whole [Bool] would cost
/// O(files) per query and a String per file would cost an allocation each. Compiling is
/// O(folders + tag members); each answer is a memcmp on the file's directory and an id lookup.
///
/// Exactly `SearchFilter.acceptsPath`, clause by clause: the folder clause is byte-prefix on the
/// directory part (a folder's closing "/" cannot fall in the name) plus canonical `==` resolved to
/// ids; the extension reads the name bytes; the tag sets are resolved to ids through the table's
/// canonical lookup.
struct CompiledPathFilter {
    private let table: PathTable
    private let folders: [[UInt8]]
    private let folderIDs: Set<Int32>
    private let ext: [UInt8]?
    private let extSlow: String?
    private let allow: Set<Int32>?
    private let deny: Set<Int32>?
    private let excludeFolders: [[UInt8]]
    private let excludeFolderIDs: Set<Int32>
    private let excludeExts: [[UInt8]]
    private let excludeExtsSlow: [String]
    /// False when the filter has no path clause at all, so a caller can skip asking.
    let active: Bool

    init(_ f: SearchFilter, table: PathTable) {
        self.table = table
        folders = f.folderPrefixes.map { Array(($0 + "/").utf8) }
        folderIDs = Set(f.folderPrefixes.compactMap { table.id($0) })
        if let e = f.ext, !e.isEmpty {
            if e.contains("/") { ext = nil; extSlow = e } else { ext = Array(e.utf8); extSlow = nil }
        } else { ext = nil; extSlow = nil }
        allow = f.tagAllow.map { Set($0.compactMap { table.id($0) }) }
        deny = f.tagDeny.map { Set($0.compactMap { table.id($0) }) }
        excludeFolders = f.excludeFolders.map { Array(($0 + "/").utf8) }
        excludeFolderIDs = Set(f.excludeFolders.compactMap { table.id($0) })
        let exts = f.excludeExts.filter { !$0.isEmpty }
        excludeExts = exts.filter { !$0.contains("/") }.map { Array($0.utf8) }
        excludeExtsSlow = exts.filter { $0.contains("/") }
        active = !folders.isEmpty || ext != nil || extSlow != nil || allow != nil || deny != nil
            || !excludeFolders.isEmpty || !exts.isEmpty
    }

    func accepts(_ i: Int) -> Bool {
        guard active else { return true }
        guard i >= 0, i < table.count else { return false }
        if !folders.isEmpty {
            let d = Int(table.dirID(i))
            let under = table.withDirBytes(d) { db in
                folders.contains { pb in
                    db.count >= pb.count && memcmp(db.baseAddress, pb, pb.count) == 0
                }
            }
            if !under && !folderIDs.contains(Int32(i)) { return false }
        }
        if let e = ext, !table.hasExtensionCI(i, e) { return false }
        if let e = extSlow, !SearchFilter.hasExtensionCI(table[i], e) { return false }
        if !excludeFolders.isEmpty {
            if excludeFolderIDs.contains(Int32(i)) { return false }
            let d = Int(table.dirID(i))
            let under = table.withDirBytes(d) { db in
                excludeFolders.contains { pb in
                    db.count >= pb.count && memcmp(db.baseAddress, pb, pb.count) == 0
                }
            }
            if under { return false }
        }
        for e in excludeExts where table.hasExtensionCI(i, e) { return false }
        for e in excludeExtsSlow where SearchFilter.hasExtensionCI(table[i], e) { return false }
        if let a = allow, !a.contains(Int32(i)) { return false }
        if let d = deny, d.contains(Int32(i)) { return false }
        return true
    }
}
