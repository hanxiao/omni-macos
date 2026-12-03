import Foundation
import CoreGraphics
#if canImport(OmniKit)
import OmniKit
#endif

/// `omni-verify picturevecs <model> <out.json> <folder>`: the folder's pictures indexed as the app
/// indexes them (a scratch store; a screenshot with the text read from it), and each file's
/// pooled vector as result grouping compares them (`VectorStore.pooledVectors`), written as
/// `{"files": [...], "vectors": [[...]], "rows": [...]}` for whatever is asked of them
/// afterwards. What stacks as near-identical is a question about these (ResultGrouping;
/// notes/index.md, "The sheet, after three agents used it"): copies of a picture in another
/// format or size against pictures that only look alike.
enum PictureVectors {
    static func run(_ args: [String]) async throws {
        guard args.count >= 3 else { print("usage: picturevecs <model> <out.json> <folder>"); return }
        let dir = URL(fileURLWithPath: args[2]).resolvingSymlinksInPath()
        let engine = try await OmniEngine.loadValidated(modelDir: URL(fileURLWithPath: args[0]), keepVision: true, keepAudio: false)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("picturevecs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = try VectorStore(dbURL: tmp.appendingPathComponent("index.sqlite"))
        defer { store.close() }
        let indexer = Indexer(store: store, embedder: engine)
        let t0 = Date()
        let embedded: Int = await withCheckedContinuation { done in
            let lock = NSLock()
            nonisolated(unsafe) var fired = false
            indexer.index(roots: [dir], settings: IndexSettings(enabledKinds: [.image]), force: true) { p in
                guard p.done else { return }
                lock.lock(); let go = !fired; fired = true; lock.unlock()
                if go { done.resume(returning: p.embedded) }
            }
        }
        var paths: [String] = []
        let walk = FileManager.default.enumerator(at: dir, includingPropertiesForKeys: nil)
        while let u = walk?.nextObject() as? URL { paths.append(u.path) }
        paths.sort()
        let pooled = store.pooledVectors(paths: paths)
        let names = paths.filter { pooled[$0] != nil }
        let out: [String: Any] = ["files": names, "vectors": names.map { pooled[$0]!.map { Double($0) } },
                                  "rows": names.map { store.storedChunks(path: $0)?.count ?? 0 }]
        try JSONSerialization.data(withJSONObject: out).write(to: URL(fileURLWithPath: args[1]))
        print(String(format: "picturevecs: %d pictures indexed in %.1f s, %d with text beside them, %@", embedded, -t0.timeIntervalSinceNow,
                     names.filter { (store.storedChunks(path: $0)?.count ?? 0) > 1 }.count, args[1]))
    }
}
