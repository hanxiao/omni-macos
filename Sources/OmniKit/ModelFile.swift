import Foundation
import MLX
import os

extension MLXArray {
    /// An array over memory that `owner` keeps, let go with the last array over it.
    ///
    /// mlx-swift 0.31.3 never frees what a finalizer captures (`FinalizerCaptureState` is retained for the C side and
    /// not released), so a mapping captured there outlived its model: every reload left the whole file mapped. The
    /// finalizer captures a box, and empties it.
    convenience init(over at: UnsafeMutableRawPointer, _ shape: [Int], dtype: DType, keeping owner: AnyObject, _ done: @escaping @Sendable () -> Void = {}) {
        let box = OSAllocatedUnfairLock<AnyObject?>(uncheckedState: owner)
        self.init(rawPointer: at, shape, dtype: dtype, finalizer: {
            // Out of the lock first: letting go of it runs the owner's own deinit.
            let last = box.withLockUnchecked { held in defer { held = nil }; return held }
            withExtendedLifetime(last) { done() }
        })
    }
}

/// A safetensors file mapped into memory, and its tensors as the GPU can use them where they lie.
///
/// THE WEIGHTS ARE THE FILE'S OWN PAGES. Loaded the usual way they are a second copy of a file on this disk, in
/// memory for as long as the app runs, that the system can only compress and swap: 1.7 GB for Nano, 1.27 of it the
/// audio tower, which nothing but a recording needs. A buffer over the mapping is the same bytes to every kernel,
/// is not the app's footprint, is read as it is first used, and is dropped for free when another app wants the
/// memory.
///
/// Mapped only where the file can be counted on (`canMap`): on a drive that can be pulled out, a page read after
/// it is gone ends the process.
final class ModelFile: @unchecked Sendable {
    struct Tensor { let dtype: String; let shape: [Int]; let at: Int; let bytes: Int }

    let tensors: [String: Tensor]
    private let base: UnsafeMutableRawPointer
    private let size: Int
    private static let page = Int(getpagesize())
    /// Bytes under arrays: MLX counts them as allocated, and none of them is this process's memory.
    static let viewed = OSAllocatedUnfairLock(initialState: 0)

    /// nil when it cannot be mapped or is no safetensors file.
    init?(_ file: URL) {
        guard Self.canMap(file) else { return nil }
        let fd = open(file.path, O_RDONLY)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_size > 8, let base = mmap(nil, Int(st.st_size), PROT_READ, MAP_SHARED, fd, 0), base != MAP_FAILED else { return nil }
        let size = Int(st.st_size), header = Int(base.loadUnaligned(as: UInt64.self).littleEndian)
        guard header > 0, header < size - 8,
              let json = (try? JSONSerialization.jsonObject(with: Data(bytes: base + 8, count: header))) as? [String: Any] else { munmap(base, size); return nil }
        var out: [String: Tensor] = [:]
        for (name, v) in json {
            guard let e = v as? [String: Any], let dtype = e["dtype"] as? String, let shape = e["shape"] as? [Int],
                  let at = e["data_offsets"] as? [Int], at.count == 2, at[0] <= at[1], 8 + header + at[1] <= size else { continue }
            out[name] = Tensor(dtype: dtype, shape: shape, at: 8 + header + at[0], bytes: at[1] - at[0])
        }
        tensors = out
        self.base = base; self.size = size
    }

    deinit { munmap(base, size) }

    func bytes(_ t: Tensor) -> UnsafeRawPointer { UnsafeRawPointer(base + t.at) }

    /// `name` where it lies, evaluated, or nil when it is not stored in `dtype` or not aligned for it. A buffer
    /// begins at a page, so this is one over the tensor's pages and a view of the tensor in it.
    func array(_ name: String, _ dtype: DType) -> MLXArray? {
        guard let t = tensors[name], t.bytes > 0, t.dtype == (dtype == .bfloat16 ? "BF16" : dtype == .float16 ? "F16" : ""),
              t.at % 4 == 0, t.shape.reduce(2, *) == t.bytes else { return nil }
        let from = t.at / Self.page * Self.page, end = (t.at + t.bytes + Self.page - 1) / Self.page * Self.page
        Self.viewed.withLock { $0 += end - from }
        let pages = MLXArray(over: base + from, [(end - from) / 2], dtype: dtype, keeping: self) { Self.viewed.withLock { $0 -= end - from } }
        var strides = [Int](repeating: 1, count: t.shape.count)
        for i in t.shape.indices.dropLast().reversed() { strides[i] = strides[i + 1] * t.shape[i + 1] }
        return asStrided(pages, t.shape, strides: strides, offset: (t.at - from) / 2)
    }

    /// Ask for these tensors' pages now, so that the first use is not a wait for the disk a page at a time.
    func willNeed(_ wanted: (String) -> Bool) {
        for (name, t) in tensors where wanted(name) {
            let from = t.at / Self.page * Self.page
            madvise(base + from, t.at + t.bytes - from, MADV_WILLNEED)
        }
    }

    /// A file on a disk that stays: a local volume that is neither removable nor ejectable.
    static func canMap(_ file: URL) -> Bool {
        guard let v = try? file.resolvingSymlinksInPath().resourceValues(forKeys: [.volumeIsLocalKey, .volumeIsRemovableKey, .volumeIsEjectableKey, .volumeIsInternalKey]) else { return false }
        return v.volumeIsLocal == true && v.volumeIsInternal == true && v.volumeIsRemovable != true && v.volumeIsEjectable != true
    }
}
