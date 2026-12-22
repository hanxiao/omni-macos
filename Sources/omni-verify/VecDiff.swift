import Foundation
#if canImport(OmniKit)
import OmniKit
#endif

/// `omni-verify vecdiff <index A> <index B>`: the two indexes row by row - each file's chunks by
/// index, their kind, key and vector. For a migration that must leave an index as it found it, or
/// as a clean run would have left it. Two runs that batched the same files differently agree to
/// ~0.99994 a row and no digest matches (index.md, "v5.1"); `--within 0.999` fails on a row past it.
enum VecDiff {
    /// `omni-verify vecdiff <A> <B> --cross`: each file of A searched for in B by its own vector, among
    /// B's files of its kind - what one model generation's vector finds on the other's index (link.md).
    static func cross(_ a: URL, _ b: URL) throws -> Int32 {
        let sa = try VectorStore(dbURL: a), sb = try VectorStore(dbURL: b)
        defer { sa.close(); sb.close() }
        let paths = Set(sa.allIndexedPaths()).intersection(sb.allIndexedPaths()).sorted()
        func files(_ s: VectorStore) -> [String: [(path: String, v: [Float])]] {
            Dictionary(grouping: paths.compactMap { p in
                s.storedFiles(paths: [p])[p].flatMap { f in s.fileVector(p).map { (kind: f.kind, path: p, v: $0) } }
            }, by: \.kind).mapValues { $0.map { ($0.path, $0.v) } }
        }
        func cos(_ x: [Float], _ y: [Float]) -> Float {
            var d: Float = 0, n: Float = 0, m: Float = 0
            for i in 0 ..< min(x.count, y.count) { d += x[i] * y[i]; n += x[i] * x[i]; m += y[i] * y[i] }
            return d / max((n * m).squareRoot(), 1e-12)
        }
        let fa = files(sa), fb = files(sb)
        for (kind, rows) in fa.sorted(by: { $0.key < $1.key }) {
            guard let there = fb[kind] else { continue }
            var first = 0, own: [Float] = [], next: [Float] = []
            for r in rows {
                let scored = there.map { (path: $0.path, s: cos(r.v, $0.v)) }
                let mine = scored.first { $0.path == r.path }?.s ?? -1, other = scored.filter { $0.path != r.path }.map(\.s).max() ?? -1
                own.append(mine); next.append(other)
                if mine >= other { first += 1 }
            }
            print(String(format: "%-6@ itself first %d of %d, its cosine %.3f, the next file's %.3f (medians)", kind as NSString, first, rows.count,
                         own.sorted()[own.count / 2], next.sorted()[next.count / 2]))
        }
        return 0
    }

    static func run(_ a: URL, _ b: URL, within: Float = 0) throws -> Int32 {
        let sa = try VectorStore(dbURL: a), sb = try VectorStore(dbURL: b)
        defer { sa.close(); sb.close() }
        let pa = Set(sa.allIndexedPaths()), pb = Set(sb.allIndexedPaths())
        print("files: \(pa.count) / \(pb.count), only in A \(pa.subtracting(pb).count), only in B \(pb.subtracting(pa).count)")
        var identical: [String: Int] = [:], differ: [String: Int] = [:], worst: [String: Float] = [:]
        var shape = 0, keys = 0, far = 0
        for path in pa.intersection(pb).sorted() {
            let ra = (sa.storedChunks(path: path) ?? []).sorted { $0.chunkIndex < $1.chunkIndex }
            let rb = (sb.storedChunks(path: path) ?? []).sorted { $0.chunkIndex < $1.chunkIndex }
            guard ra.count == rb.count else { shape += 1; print("rows differ: \(path) \(ra.count) / \(rb.count)"); continue }
            for (x, y) in zip(ra, rb) {
                guard x.kind == y.kind, x.locator == y.locator else { shape += 1; print("row differs: \(path) #\(x.chunkIndex)"); continue }
                if x.chunkKey != y.chunkKey { keys += 1 }
                if x.embedding == y.embedding { identical[x.kind, default: 0] += 1; continue }
                differ[x.kind, default: 0] += 1
                let dot = zip(x.embedding, y.embedding).reduce(Float(0)) { $0 + $1.0 * $1.1 }
                let n = (x.embedding.reduce(0) { $0 + $1 * $1 } * y.embedding.reduce(0) { $0 + $1 * $1 }).squareRoot()
                worst[x.kind] = min(worst[x.kind] ?? 1, n > 0 ? dot / n : 0)
                if n > 0, dot / n < 0.999, far < 20 {
                    far += 1
                    print(String(format: "far: %.4f %@ #%d %@ keys %@ / %@", dot / n, path, x.chunkIndex, x.kind,
                                 String(x.chunkKey.prefix(12)), String(y.chunkKey.prefix(12))))
                }
            }
        }
        for kind in Set(identical.keys).union(differ.keys).sorted() {
            print(String(format: "%-6@ identical %6d  differ %6d  worst cosine %.6f", kind as NSString,
                         identical[kind] ?? 0, differ[kind] ?? 0, worst[kind] ?? 1))
        }
        print("rows of another shape: \(shape), other keys: \(keys)")
        return shape == 0 && pa == pb && (worst.values.min() ?? 1) >= within ? 0 : 1
    }
}
