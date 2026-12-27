import Compression
import CryptoKit
import Foundation

/// A model's file as it travels: the same bytes, a third fewer of them.
///
/// Weights do not compress as they are: a 16-bit number is a byte that repeats itself (sign and exponent) beside one that is
/// close to noise. Put apart, the first shrinks to a third and the second not at all: 1,895 MB of Nano is 1,268, and
/// comes out bit for bit what went in, so no vector and no index can tell. (8 bits a weight would be 1,000 MB and another model:
/// its own parity to prove, at cosine 0.99987 for the audio tower where these bytes give 0.99996.)
///
/// `OMNIPCK1`, the length of a JSON header, the header, and then its blocks: each `block` bytes of the file, `lanes` streams of
/// every other byte, LZMA, or as they are where that does not shrink them. A block stands alone, so they open on every core.
public enum ModelPack {
    private static let magic = Array("OMNIPCK1".utf8)

    private struct Header: Codable {
        var bytes: Int64, sha256: String
        var block = 4 << 20, lanes: Int
        var sizes: [Int] = []       // of each lane of each block, as stored; `raw` where it is as long as it was
    }

    /// `lanes`: 2 for weights stored in 16 bits, 1 for text.
    public static func pack(_ file: URL, to out: URL, lanes: Int = 2) throws {
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        var h = Header(bytes: Int64(data.count), sha256: hex(SHA256.hash(data: data)), lanes: lanes)
        let blocks = (data.count + h.block - 1) / h.block
        var parts = [[UInt8]](repeating: [], count: blocks * lanes)
        data.withUnsafeBytes { raw in
            parts.withUnsafeMutableBufferPointer { parts in
                nonisolated(unsafe) let raw = raw, parts = parts
                let block = h.block
                DispatchQueue.concurrentPerform(iterations: blocks) { b in
                    let from = b * block, n = min(block, raw.count - from)
                    for l in 0 ..< lanes {
                        let lane = stride(from: from + l, to: from + n, by: lanes).map { raw[$0] }
                        parts[b * lanes + l] = squeeze(lane) ?? lane
                    }
                }
            }
        }
        h.sizes = parts.map(\.count)
        let json = try JSONEncoder().encode(h)
        FileManager.default.createFile(atPath: out.path, contents: nil)
        let fh = try FileHandle(forWritingTo: out)
        defer { try? fh.close() }
        try fh.write(contentsOf: magic + withUnsafeBytes(of: UInt32(json.count).littleEndian) { Array($0) })
        try fh.write(contentsOf: json)
        for p in parts { try fh.write(contentsOf: p) }
    }

    /// The file that was packed, at `target`, whole and checked, or an error and nothing there.
    public static func unpack(_ pack: URL, to target: URL) throws {
        let data = try Data(contentsOf: pack, options: .alwaysMapped)
        func damaged() -> OmniError { .model("\(pack.lastPathComponent) arrived damaged; try again") }
        guard data.count > 12, Array(data.prefix(8)) == magic else { throw damaged() }
        let length = Int(data.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 8, as: UInt32.self).littleEndian })
        guard 12 + length <= data.count, let h = try? JSONDecoder().decode(Header.self, from: data[12 ..< 12 + length]),
              1 ... 16 ~= h.lanes, 1 ... 1 << 28 ~= h.block, 0 ... 1 << 40 ~= h.bytes, h.sizes.allSatisfy({ 0 ... h.block ~= $0 }) else { throw damaged() }
        let bytes = Int(h.bytes), blocks = (bytes + h.block - 1) / h.block
        guard h.sizes.count == blocks * h.lanes, 12 + length + h.sizes.reduce(0, +) == data.count else { throw damaged() }
        var at = [12 + length]
        for s in h.sizes { at.append(at.last! + s) }

        let partial = target.appendingPathExtension("unpacking")
        try? FileManager.default.removeItem(at: partial)
        let fd = open(partial.path, O_RDWR | O_CREAT, 0o644)
        guard fd >= 0 else { throw OmniError.model("\(target.lastPathComponent) could not be written") }
        var kept = false
        defer { close(fd); if !kept { try? FileManager.default.removeItem(at: partial) } }
        nonisolated(unsafe) var bad = false, full = false
        data.withUnsafeBytes { raw in
            nonisolated(unsafe) let raw = raw
            let at = at
            DispatchQueue.concurrentPerform(iterations: blocks) { b in
                let from = b * h.block, n = min(h.block, bytes - from)
                let whole = UnsafeMutableRawBufferPointer.allocate(byteCount: n, alignment: 64), lane = UnsafeMutableRawBufferPointer.allocate(byteCount: n, alignment: 64)
                defer { whole.deallocate(); lane.deallocate() }
                for l in 0 ..< h.lanes {
                    let k = b * h.lanes + l, want = (n - l + h.lanes - 1) / h.lanes
                    let stored = UnsafeRawBufferPointer(rebasing: raw[at[k] ..< at[k + 1]])
                    if stored.count == want { lane.copyMemory(from: stored) } else {
                        guard compression_decode_buffer(lane.baseAddress!.assumingMemoryBound(to: UInt8.self), n, stored.baseAddress!.assumingMemoryBound(to: UInt8.self),
                                                        stored.count, nil, COMPRESSION_LZMA) == want else { bad = true; return }
                    }
                    for i in 0 ..< want { whole[l + i * h.lanes] = lane[i] }
                }
                if pwrite(fd, whole.baseAddress, n, off_t(from)) != n { full = true }
            }
        }
        if full { throw OmniError.model("no room on this disk for \(target.lastPathComponent)") }
        guard !bad, try ReleaseDownloader.sha256(partial) == h.sha256 else { throw damaged() }
        guard rename(partial.path, target.path) == 0 else { throw OmniError.model("\(target.lastPathComponent) could not be put in place") }
        kept = true
    }

    /// nil where it does not get shorter.
    private static func squeeze(_ b: [UInt8]) -> [UInt8]? {
        guard b.count > 64 else { return nil }
        var out = [UInt8](repeating: 0, count: b.count - 1)
        let n = compression_encode_buffer(&out, out.count, b, b.count, nil, COMPRESSION_LZMA)
        return n > 0 ? Array(out.prefix(n)) : nil
    }

    private static func hex(_ d: SHA256.Digest) -> String { d.map { String(format: "%02x", $0) }.joined() }
}

/// THE PART THAT HEARS IS A FILE OF ITS OWN. The audio tower is two thirds of Nano and two fifths of Small, and only a recording
/// or a film's sound asks for it: everybody downloaded it before the first search. It is fetched once a folder holds something
/// to listen to (OmniEngine.lacksAudioPart).
public enum ModelParts {
    public static let model = "model.safetensors", audio = "audio.safetensors"
    static func hears(_ tensor: String) -> Bool { tensor.hasPrefix("audio_tower.") || tensor.hasPrefix("audio_projector.") }

    /// One model file as two, tensors copied byte for byte.
    public static func split(_ file: URL, into dir: URL) throws {
        let data = try Data(contentsOf: file, options: .alwaysMapped)
        let length = Int(data.withUnsafeBytes { $0.loadUnaligned(as: UInt64.self).littleEndian })
        guard var head = try JSONSerialization.jsonObject(with: data[8 ..< 8 + length]) as? [String: Any] else { throw OmniError.model("not a safetensors file") }
        let meta = head.removeValue(forKey: "__metadata__")
        for (name, wanted) in [(model, false), (audio, true)] {
            // Largest first, and what is no multiple of four bytes last: a tensor is used where it lies (ModelFile.array).
            var at = 0, out: [String: Any] = [:], order: [(from: Int, bytes: Int)] = []
            if let meta { out["__metadata__"] = meta }
            let mine = head.compactMap { k, v -> (String, [String: Any], Int, Int)? in
                guard hears(k) == wanted, let v = v as? [String: Any], let o = v["data_offsets"] as? [Int], o.count == 2 else { return nil }
                return (k, v, o[0], o[1] - o[0])
            }.sorted { ($0.3 % 4 == 0 ? 0 : 1, -$0.3, $0.0) < ($1.3 % 4 == 0 ? 0 : 1, -$1.3, $1.0) }
            for (k, v, from, bytes) in mine {
                out[k] = ["dtype": v["dtype"]!, "shape": v["shape"]!, "data_offsets": [at, at + bytes]]
                order.append((from, bytes))
                at += bytes
            }
            var json = try JSONSerialization.data(withJSONObject: out, options: [.sortedKeys, .withoutEscapingSlashes])
            json.append(Data(repeating: 0x20, count: (16_384 - (8 + json.count) % 16_384) % 16_384))   // the tensors begin at a page
            let target = dir.appendingPathComponent(name)
            FileManager.default.createFile(atPath: target.path, contents: nil)
            let fh = try FileHandle(forWritingTo: target)
            defer { try? fh.close() }
            try fh.write(contentsOf: withUnsafeBytes(of: UInt64(json.count).littleEndian) { Data($0) })
            try fh.write(contentsOf: json)
            for t in order {
                for a in stride(from: 0, to: t.bytes, by: 64 << 20) {
                    try fh.write(contentsOf: data[8 + length + t.from + a ..< 8 + length + t.from + min(t.bytes, a + 64 << 20)])
                }
            }
        }
    }
}
