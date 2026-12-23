import Foundation
import MLX

/// The backbone's token table, a row at a time.
///
/// READ OUT OF THE MODEL'S OWN FILE AND NOT HELD BY THE GPU. It is a tenth to a fifth of the weights (197
/// MB of Nano, 311 MB of Small) and a batch reads a few hundred rows of it: loaded as a tensor it stayed in
/// memory for as long as the app ran. Mapped, its pages are the system's to drop and read back, and they
/// are not the app's footprint. The rows are the file's bytes either way, so every vector is the same
/// to the bit. The decision model's word table is read this way too (DecisionWeights).
///
/// Mapped only where the file can be counted on (`canMap`): on a drive that can be pulled out, a page
/// read after it is gone ends the process. There, and for weights merged at load, the tensor stays.
public final class TokenTable: @unchecked Sendable {
    public let rows: Int
    public let width: Int
    private enum Source { case mapped(UnsafeRawPointer), tensor(MLXArray, MLXArray.MLXArrayData) }
    private let source: Source
    private let mapping: (base: UnsafeMutableRawPointer, size: Int)?

    static let key = "language_model.embed_tokens.weight"

    /// The table of a safetensors file whose backbone is stored in bf16, the type it is computed in.
    /// nil when it cannot be mapped or is stored any other way.
    init?(file: URL) {
        guard Self.canMap(file) else { return nil }
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 8, let base = mmap(nil, Int(st.st_size), PROT_READ, MAP_PRIVATE, fd, 0), base != MAP_FAILED else { return nil }
        let size = Int(st.st_size), header = Int(base.loadUnaligned(as: UInt64.self).littleEndian)
        guard header > 0, header < size - 8,
              let json = (try? JSONSerialization.jsonObject(with: Data(bytes: base + 8, count: header))) as? [String: Any],
              let entry = json[Self.key] as? [String: Any], entry["dtype"] as? String == "BF16",
              let shape = entry["shape"] as? [Int], shape.count == 2, let at = entry["data_offsets"] as? [Int], at.count == 2,
              at[1] - at[0] == shape[0] * shape[1] * 2, 8 + header + at[1] <= size else { munmap(base, size); return nil }
        rows = shape[0]; width = shape[1]
        source = .mapped(base + 8 + header + at[0])
        mapping = (base, size)
        // The first query's rows are not each a wait for the disk.
        let page = Int(getpagesize()), from = (8 + header + at[0]) / page * page
        madvise(base + from, 8 + header + at[1] - from, MADV_WILLNEED)
    }

    /// A table held as a tensor (evaluated), in whatever type the backbone is.
    init(_ tensor: MLXArray) {
        rows = tensor.dim(0); width = tensor.dim(1)
        source = .tensor(tensor, tensor.asData(access: .noCopyIfContiguous))
        mapping = nil
    }

    deinit { if let mapping { munmap(mapping.base, mapping.size) } }

    var isMapped: Bool { mapping != nil }

    /// These rows, shaped [ids..., width], in the type the table is stored in.
    func take(_ ids: [Int32], shape: [Int]) -> MLXArray {
        switch source {
        case .tensor(let t, _): return t[MLXArray(ids, shape)]
        case .mapped(let base):
            let bytes = width * 2
            let out = UnsafeMutableRawBufferPointer.allocate(byteCount: max(ids.count * bytes, bytes), alignment: 16_384)
            for (i, id) in ids.enumerated() {
                let at = out.baseAddress! + i * bytes
                // Past the table there is no row: nothing, where a gather read whatever lay behind it.
                if id >= 0, Int(id) < rows { memcpy(at, base + Int(id) * bytes, bytes) } else { memset(at, 0, bytes) }
            }
            return MLXArray(rawPointer: out.baseAddress!, shape + [width], dtype: .bfloat16, finalizer: { out.deallocate() })
        }
    }

    /// The table's memory and type, for the Neural Engine's text path, which reads its rows on the CPU.
    func withRows<T>(_ body: (UnsafeRawPointer, DType) -> T) -> T {
        switch source {
        case .mapped(let base): return body(base, .bfloat16)
        case .tensor(let t, let data): return data.data.withUnsafeBytes { body($0.baseAddress!, t.dtype) }
        }
    }

    /// A file on a disk that stays: a local volume that is neither removable nor ejectable.
    private static func canMap(_ file: URL) -> Bool {
        guard let v = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey]) else { return false }
        return v.volumeIsLocal == true && v.volumeIsInternal == true && v.volumeIsRemovable != true && v.volumeIsEjectable != true
    }
}
