import Foundation
import MLX

/// The decision model's weights, mapped rather than read.
///
/// `Tools/decision/convert.py` writes each shard with its header padded to a page, so the whole file
/// can be handed to Metal as one buffer over the mapping: nothing is copied, the pages are the file's
/// own (clean, so macOS drops them under pressure instead of swapping them), and loading again while
/// they are still cached costs no read. Every tensor is a view into its shard's buffer.
final class DecisionWeights: @unchecked Sendable {
    /// One projection: quantized along its input axis, for MLX's `transpose: true` kernels, or plain (out, in).
    struct Matrix {
        let w: MLXArray
        let scales: MLXArray?
        let biases: MLXArray?
        let groupSize: Int
        let bits: Int

        func callAsFunction(_ x: MLXArray) -> MLXArray {
            guard let scales else { return matmul(x, w.T) }
            return quantizedMM(x, w, scales: scales, biases: biases, transpose: true, groupSize: groupSize, bits: bits)
        }

        /// One row of `x` (N, 1, in) for each expert index. `sorted`: the indices ascend, which is what
        /// lets MLX batch the rows of one expert.
        func gather(_ x: MLXArray, _ experts: MLXArray, sorted: Bool) -> MLXArray {
            guard let scales else { return gatherMM(x, w.swappedAxes(-1, -2), rhsIndices: experts, sortedIndices: sorted) }
            return gatherQuantizedMM(x, w, scales: scales, biases: biases, rhsIndices: experts, transpose: true,
                                     groupSize: groupSize, bits: bits, sortedIndices: sorted)
        }
    }

    private struct Entry { let shard: Int; let dtype: String; let shape: [Int]; let range: Range<Int> }

    /// A mapped file. Unmapped when the last array over it goes.
    final class Mapping: @unchecked Sendable {
        let base: UnsafeMutableRawPointer
        let size: Int            // of the file
        let mapped: Int          // whole pages

        init(_ url: URL) throws {
            let fd = open(url.path, O_RDONLY)
            guard fd >= 0 else { throw OmniError.model("cannot open \(url.lastPathComponent)") }
            defer { close(fd) }
            var st = stat()
            guard fstat(fd, &st) == 0, st.st_size > 8 else { throw OmniError.model("\(url.lastPathComponent) is empty") }
            size = Int(st.st_size)
            let page = Int(getpagesize())
            mapped = (size + page - 1) / page * page
            guard let p = mmap(nil, mapped, PROT_READ, MAP_SHARED, fd, 0), p != MAP_FAILED else {
                throw OmniError.model("cannot map \(url.lastPathComponent)")
            }
            base = p
        }

        deinit { munmap(base, mapped) }

        /// Read the file's pages in, in parallel. The GPU's own first touch faults them one by one.
        func warm() {
            madvise(base, mapped, MADV_WILLNEED)
            let chunk = 64 << 20, n = (size + chunk - 1) / chunk
            let sum = NSLock()
            nonisolated(unsafe) var seen: UInt64 = 0
            DispatchQueue.concurrentPerform(iterations: n) { i in
                var x: UInt64 = 0
                for at in stride(from: i * chunk, to: min((i + 1) * chunk, size), by: 16384) {
                    x &+= UInt64(base.load(fromByteOffset: at, as: UInt8.self))
                }
                sum.withLock { seen &+= x }
            }
        }
    }

    private let entries: [String: Entry]
    private let quant: [String: (groupSize: Int, bits: Int)]
    private let mappings: [Mapping]
    private let buffers: [MLXArray?]
    /// Bytes the GPU holds: every shard but the word table's.
    let gpuBytes: Int

    init(dir: URL) throws {
        let dir = dir.resolvingSymlinksInPath()
        let manifest = try DecisionModelCatalog.manifest(at: dir)
        var entries: [String: Entry] = [:]
        var quant: [String: (Int, Int)] = [:]
        var mappings: [Mapping] = []
        for (i, file) in manifest.shards.enumerated() {
            let m = try Mapping(dir.appendingPathComponent(file.name))
            guard m.size == file.bytes else { throw OmniError.model("\(file.name) is \(m.size) bytes, not \(file.bytes)") }
            mappings.append(m)
            let header = Int(m.base.loadUnaligned(as: UInt64.self).littleEndian)
            guard header > 0, header + 8 <= m.size,
                  let json = try JSONSerialization.jsonObject(with: Data(bytes: m.base + 8, count: header)) as? [String: Any] else {
                throw OmniError.model("\(file.name) has no readable header")
            }
            for (name, value) in json {
                guard let v = value as? [String: Any] else { continue }
                if name == "__metadata__" {
                    guard v["format"] as? String == DecisionModelCatalog.format else { throw OmniError.model("\(file.name) is not \(DecisionModelCatalog.format)") }
                    if let q = v["quant"] as? String, let map = try JSONSerialization.jsonObject(with: Data(q.utf8)) as? [String: [Int]] {
                        for (k, p) in map where p.count == 2 { quant[k] = (p[0], p[1]) }
                    }
                    continue
                }
                guard let dtype = v["dtype"] as? String, let shape = v["shape"] as? [Int],
                      let at = v["data_offsets"] as? [Int], at.count == 2, at[0] <= at[1], 8 + header + at[1] <= m.size else {
                    throw OmniError.model("\(file.name): bad entry \(name)")
                }
                entries[name] = Entry(shard: i, dtype: dtype, shape: shape, range: (8 + header + at[0]) ..< (8 + header + at[1]))
            }
        }
        let table = entries["embed"]?.shard
        self.entries = entries
        self.quant = quant
        self.mappings = mappings
        let gpu = mappings.indices.filter { $0 != table }
        DispatchQueue.concurrentPerform(iterations: gpu.count) { mappings[gpu[$0]].warm() }
        buffers = mappings.indices.map { i in
            guard i != table else { return nil }
            let m = mappings[i]
            return MLXArray(over: m.base, [m.mapped / 4], dtype: .uint32, keeping: m)
        }
        gpuBytes = gpu.reduce(0) { $0 + mappings[$1].size }
        eval(buffers.compactMap { $0 })
    }

    func array(_ name: String) throws -> MLXArray {
        guard let e = entries[name], let buffer = buffers[e.shard] else { throw OmniError.model("no tensor \(name)") }
        let width = e.dtype == "BF16" ? 2 : 4
        guard e.range.lowerBound % 4 == 0 else { throw OmniError.model("\(name) is not aligned") }
        let words = buffer[e.range.lowerBound / 4 ..< (e.range.upperBound + 3) / 4]
        switch e.dtype {
        case "U32": return words.reshaped(e.shape)
        case "BF16": return words.view(dtype: .bfloat16)[0 ..< e.range.count / width].reshaped(e.shape)
        default: throw OmniError.model("\(name) has dtype \(e.dtype)")
        }
    }

    func matrix(_ name: String) throws -> Matrix {
        guard let q = quant[name] else {
            return Matrix(w: try array(name), scales: nil, biases: nil, groupSize: 0, bits: 0)
        }
        return Matrix(w: try array(name + ".w"), scales: try array(name + ".scales"), biases: try array(name + ".biases"),
                      groupSize: q.groupSize, bits: q.bits)
    }

    /// The word table's rows for `ids`, times `scale` and rounded to bf16, (n, hidden). Looked up on
    /// the CPU from the mapping: the table is 1.5 GB of which a prompt reads a few hundred rows.
    func words(_ ids: [Int32], hidden: Int, scale: Float) throws -> MLXArray {
        guard let e = entries["embed"], e.dtype == "BF16", e.shape.count == 2, e.shape[1] == hidden else { throw OmniError.model("no word table") }
        defer { withExtendedLifetime(self) {} }   // whose mapping `table` points into
        let table = (mappings[e.shard].base + e.range.lowerBound).assumingMemoryBound(to: UInt16.self)
        var out = [UInt16](repeating: 0, count: ids.count * hidden)
        out.withUnsafeMutableBufferPointer { out in
            for (row, id) in ids.enumerated() where id >= 0 && Int(id) < e.shape[0] {
                let from = table + Int(id) * hidden
                for c in 0 ..< hidden {
                    // Scaled in fp32 and rounded to nearest even, as the reference does: the scale itself
                    // is 53.066, and bf16 has only 53.0.
                    let bits = (Float(bitPattern: UInt32(from[c]) << 16) * scale).bitPattern
                    out[row * hidden + c] = UInt16(truncatingIfNeeded: (bits &+ 0x7FFF &+ ((bits >> 16) & 1)) >> 16)
                }
            }
        }
        return out.withUnsafeBytes { MLXArray($0, [ids.count, hidden], type: UInt16.self) }.view(dtype: .bfloat16)
    }
}
