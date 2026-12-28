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
/// Not on a drive that can be pulled out (`ModelFile.canMap`), nor for weights merged at load: there the tensor stays.
public final class TokenTable: @unchecked Sendable {
    public let rows: Int
    public let width: Int
    private enum Source { case mapped(ModelFile, UnsafeRawPointer), tensor(MLXArray, MLXArray.MLXArrayData) }
    private let source: Source

    static let key = "language_model.embed_tokens.weight"

    /// The table of a safetensors file whose backbone is stored in bf16, the type it is computed in.
    /// nil when it is stored any other way.
    init?(_ file: ModelFile) {
        guard let t = file.tensors[Self.key], t.dtype == "BF16", t.shape.count == 2, t.bytes == t.shape[0] * t.shape[1] * 2 else { return nil }
        rows = t.shape[0]; width = t.shape[1]
        source = .mapped(file, file.bytes(t))
    }

    /// A table held as a tensor (evaluated), in whatever type the backbone is.
    init(_ tensor: MLXArray) {
        rows = tensor.dim(0); width = tensor.dim(1)
        source = .tensor(tensor, tensor.asData(access: .noCopyIfContiguous))
    }

    var isMapped: Bool { if case .mapped = source { true } else { false } }

    /// These rows, shaped [ids..., width], in the type the table is stored in.
    func take(_ ids: [Int32], shape: [Int]) -> MLXArray {
        // The mapping is this table's: held until the rows are copied.
        defer { withExtendedLifetime(self) {} }
        switch source {
        case .tensor(let t, _): return t[MLXArray(ids, shape)]
        case .mapped(_, let base):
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
        defer { withExtendedLifetime(self) {} }
        switch source {
        case .mapped(_, let base): return body(base, .bfloat16)
        case .tensor(let t, let data): return data.data.withUnsafeBytes { body($0.baseAddress!, t.dtype) }
        }
    }
}
