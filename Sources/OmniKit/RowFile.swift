import Foundation

/// The store's row table in a file beside the index (`.rows`): an open copies it, where asking the database for every
/// row took 24 s at 10.7M. A cache; the database stays the truth, and a file of another generation is not taken.
///
/// SECTIONS. Each holds the bytes of one of the store's arrays, a file's facts once a file and a folder's path once a
/// folder, with room to grow into. (Until 2026-12-26 a row carried its file's facts and a file its whole path:
/// 955 MB for 10M rows and 2.7M files, 480 MB so.)
///
/// ONLY WHAT CHANGED IS WRITTEN. The next version starts as a clone of the last, blocks whose hash moved are written into
/// it, and it takes the other's name: whole at every moment, and a day's edits cost their own size, not the table's.
/// Where a volume has no clones it is written whole.
enum RowFile {
    static let magic = "omni-rows-3"
    static let block = 256 << 10
    private static let textRoom = 64 << 10   // the header's JSON; the blocks' hashes follow it

    struct Section: Codable, Equatable { var at: Int, bytes: Int, room: Int }

    struct Header: Codable {
        var magic = RowFile.magic
        var gen: Int64, dim: Int, rowCount: Int, pathCount: Int, deadCount: Int
        /// Positions in the vector file: fewer than rows once two rows share a vector.
        var vecRows: Int
        /// Which id space the records' `chunkID` is in, and with it which model the row order and the slots describe:
        /// the v4 chunk rows, or the split's contents. The two disagree for one session, the one that builds the split.
        var contentIDs: Bool
        var kinds: [String]
        var sections: [Section] = []
    }

    // MARK: Reading

    /// The header and the whole file, mapped, with its reading begun: it is read once from end to end.
    static func open(_ url: URL) -> (header: Header, file: Data)? {
        guard let header = head(url)?.header else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        for s in header.sections {
            var at = 0
            while at < s.bytes {
                var ra = radvisory(ra_offset: off_t(s.at + at), ra_count: Int32(min(s.bytes - at, 64 << 20)))
                _ = fcntl(fd, F_RDADVISE, &ra)
                at += 64 << 20
            }
        }
        guard let file = try? Data(contentsOf: url, options: .alwaysMapped), header.sections.allSatisfy({ $0.at + $0.bytes <= file.count }) else { return nil }
        return (header, file)
    }

    /// The header alone: what the file says of itself, without mapping it.
    static func header(_ url: URL) -> Header? { head(url)?.header }

    private static func head(_ url: URL) -> (header: Header, hashes: [UInt64])? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }
        guard let text = try? fh.read(upToCount: textRoom), let nl = text.firstIndex(of: 0x0A),
              let header = try? JSONDecoder().decode(Header.self, from: text[text.startIndex ..< nl]), header.magic == magic,
              header.sections.allSatisfy({ $0.at >= 0 && $0.at % block == 0 && $0.bytes >= 0 && $0.bytes <= $0.room }) else { return nil }
        let n = header.sections.reduce(0) { $0 + $1.room / block }
        guard (try? fh.seek(toOffset: UInt64(textRoom))) != nil, let raw = try? fh.read(upToCount: n * 8), raw.count == n * 8 else { return nil }
        return (header, raw.withUnsafeBytes { Array($0.bindMemory(to: UInt64.self)) })
    }

    // MARK: Writing

    /// Write `header` and its sections, `sizes` bytes each; `fill(section, from, into)` gives the bytes. Called from several
    /// threads at once. The bytes written, or nil when it could not be.
    @discardableResult
    static func write(_ header: Header, sizes: [Int], to url: URL, fill: (Int, Int, UnsafeMutableRawBufferPointer) -> Void) -> Int? {
        var header = header
        let tmp = url.appendingPathExtension("tmp")
        unlink(tmp.path)
        let last = head(url).flatMap { was in was.header.sections.count == sizes.count && zip(was.header.sections, sizes).allSatisfy { $0.room >= $1 } ? was : nil }
        let patches = last != nil && clonefile(url.path, tmp.path, 0) == 0
        var before: [UInt64]
        if patches, let last {
            header.sections = zip(last.header.sections, sizes).map { Section(at: $0.at, bytes: $1, room: $0.room) }
            before = last.hashes
        } else {
            let rooms = sizes.map { ($0 + $0 / 16 + 2 * block - 1) / block * block }
            var at = (textRoom + rooms.reduce(0, +) / block * 8 + block - 1) / block * block
            header.sections = zip(sizes, rooms).map { size, room in defer { at += room }; return Section(at: at, bytes: size, room: room) }
            before = [UInt64](repeating: 0, count: rooms.reduce(0, +) / block)
        }
        let fd = Darwin.open(tmp.path, O_RDWR | O_CREAT, 0o600)
        guard fd >= 0 else { return nil }
        var kept = false
        defer { close(fd); if !kept { unlink(tmp.path) } }
        if !patches, ftruncate(fd, off_t(header.sections.last.map { $0.at + $0.room } ?? 0)) != 0 { return nil }

        var blocks: [(section: Int, from: Int, bytes: Int, hash: Int)] = []
        var first = 0
        for (k, s) in header.sections.enumerated() {
            for (j, from) in stride(from: 0, to: s.bytes, by: block).enumerated() { blocks.append((k, from, min(block, s.bytes - from), first + j)) }
            first += s.room / block
        }
        let sections = header.sections, stripes = min(16, max(1, blocks.count))
        nonisolated(unsafe) var failed = false, wrote = [Int](repeating: 0, count: stripes)
        before.withUnsafeMutableBufferPointer { hashes in
            wrote.withUnsafeMutableBufferPointer { wrote in
                nonisolated(unsafe) let hashes = hashes, wrote = wrote, fill = fill
                DispatchQueue.concurrentPerform(iterations: stripes) { t in
                    let buffer = UnsafeMutableRawBufferPointer.allocate(byteCount: block, alignment: 64)
                    defer { buffer.deallocate() }
                    for i in stride(from: t, to: blocks.count, by: stripes) {
                        let b = blocks[i], into = UnsafeMutableRawBufferPointer(rebasing: buffer[0 ..< b.bytes])
                        fill(b.section, b.from, into)
                        let h = hash(UnsafeRawBufferPointer(into))
                        if patches, hashes[b.hash] == h { continue }
                        guard pwrite(fd, into.baseAddress, b.bytes, off_t(sections[b.section].at + b.from)) == b.bytes else { failed = true; return }
                        hashes[b.hash] = h
                        wrote[t] += b.bytes
                    }
                }
            }
        }
        guard !failed, var text = try? JSONEncoder().encode(header), text.count < textRoom else { return nil }
        text.append(0x0A)
        guard text.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, 0) }) == text.count,
              before.withUnsafeBytes({ pwrite(fd, $0.baseAddress, $0.count, off_t(textRoom)) }) == before.count * 8 else { return nil }
        // Before the name moves: after a power cut the name must not lead to blocks that were never written.
        _ = fcntl(fd, F_BARRIERFSYNC)
        guard rename(tmp.path, url.path) == 0 else { return nil }
        kept = true
        return wrote.reduce(0, +)
    }

    /// 64 bits over a block (xxHash's rounds, four lanes); never 0, which stands for "not written".
    static func hash(_ p: UnsafeRawBufferPointer) -> UInt64 {
        let p1: UInt64 = 0x9E37_79B1_85EB_CA87, p2: UInt64 = 0xC2B2_AE3D_27D4_EB4F, p3: UInt64 = 0x1656_67B1_9E37_79F9
        @inline(__always) func round(_ a: UInt64, _ w: UInt64) -> UInt64 {
            let x = a &+ w &* p2
            return ((x << 31) | (x >> 33)) &* p1
        }
        var a = p1, b = p2, c = p3, d: UInt64 = 0
        var i = 0
        let n = p.count
        while i + 32 <= n {
            a = round(a, p.loadUnaligned(fromByteOffset: i, as: UInt64.self))
            b = round(b, p.loadUnaligned(fromByteOffset: i + 8, as: UInt64.self))
            c = round(c, p.loadUnaligned(fromByteOffset: i + 16, as: UInt64.self))
            d = round(d, p.loadUnaligned(fromByteOffset: i + 24, as: UInt64.self))
            i += 32
        }
        var h = UInt64(n) &* p3
        for lane in [a, b, c, d] { h = round(h, lane) }
        while i < n { h = round(h, UInt64(p[i])); i += 1 }
        h ^= h >> 33; h = h &* p2; h ^= h >> 29; h = h &* p3; h ^= h >> 32
        return h == 0 ? 1 : h
    }
}
