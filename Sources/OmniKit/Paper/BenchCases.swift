import Foundation
import Metal
import MLX

// The cases that measure what a user waits for, on generated inputs only: indexing an image,
// saving an edit, writing a large index, querying it, and searching it while it is indexed into or
// rewritten. Every input is a pure function of a seed, so two machines run the same work and their
// rows compare.

/// What one case leaves for later cases of the same run.
public final class PaperShared: @unchecked Sendable {
    private let lock = NSLock()
    private var built: BenchStore.Built?
    /// Why the store could not be written, once it has been tried: the cases on it say so instead of each trying.
    var storeFailure: String? {
        get { lock.withLock { failure } }
        set { lock.withLock { failure = newValue } }
    }
    private var failure: String?
    public init() {}
    public var builtStore: BenchStore.Built? {
        get { lock.withLock { built } }
        set { lock.withLock { built = newValue } }
    }
}

/// The large store's layout, every fact a pure function of the file index: many small text files,
/// a few long ones, an image in every eighth slot, a tenth of all passages drawn from a shared pool
/// (repeated across files, as boilerplate is), and eight top folders.
public enum BenchStore {
    public struct Layout: Sendable, Codable, Equatable {
        public var files: Int
        public var dim: Int
        public var imageEvery: Int
        public var longEvery: Int
        public var longRows: Int
        public var sharedPermille: Int
        public var topFolders: Int

        init(_ p: PaperParams) {
            files = p.int("files"); dim = p.int("dim"); imageEvery = p.int("image_every")
            longEvery = p.int("long_every"); longRows = p.int("long_rows")
            sharedPermille = p.int("shared_permille"); topFolders = p.int("top_folders")
        }

        public func isImage(_ i: Int) -> Bool { i % imageEvery == 0 }
        public func isLong(_ i: Int) -> Bool { !isImage(i) && i % longEvery == longEvery / 2 }
        public func rows(_ i: Int) -> Int {
            isImage(i) ? 1 : isLong(i) ? longRows : 1 + Int(BenchStore.mix(UInt64(i)) % 6)
        }
        public func top(_ i: Int) -> Int { (i / 7) % topFolders }
        public func topFolder(_ t: Int) -> String { "/bench/t\(t)" }
        public func path(_ i: Int) -> String {
            let ext = isImage(i) ? "png" : ["md", "txt", "swift", "json"][i % 4]
            return "\(topFolder(top(i)))/s\((i / 7 / topFolders) % 64)/f\(i).\(ext)"
        }

        /// One file's chunks. `generation` > 0 is a rewrite: every unshared passage is new content.
        public func chunks(_ i: Int, generation g: Int = 0) -> [IndexedChunk] {
            let p = path(i), kind = isImage(i) ? "image" : "text"
            return (0 ..< rows(i)).map { j in
                let h = BenchStore.mix(UInt64(i) &* 131 &+ UInt64(j) &* 7_919 &+ UInt64(g))
                let shared = !isImage(i) && Int(h % 1000) < sharedPermille
                let pool = Int((h >> 20) % 20_000)
                let key = shared ? "sh\(pool)" : "u\(i)-\(j)-\(g)"
                let vectorIndex = shared ? 900_000_000 + pool : (i &* 8_192 &+ j) &+ g &* 1_000_000_007
                return IndexedChunk(path: p, modified: Double(1_700_000_000 + i + g), size: 4_096,
                                    kind: kind, chunkIndex: j,
                                    snippet: PaperCorpus.filler(characters: 160, stream: UInt64(vectorIndex)),
                                    embedding: isImage(i) ? PaperVectors.imageRow(vectorIndex, dim: dim)
                                                          : PaperVectors.vec(vectorIndex, dim: dim),
                                    chunkKey: key)
            }
        }

        public var totalRows: Int { (0 ..< files).reduce(0) { $0 + rows($1) } }

        /// The identifier text file `i` holds in its first chunk, an invoice number as a person would
        /// type it. Images hold none.
        public func identifier(_ i: Int) -> String? { isImage(i) ? nil : "INV-\(i)" }
        /// The content key the file is recorded under, so the identifier index (keyed by content)
        /// resolves to the file as it does for an indexed one.
        public func contentKey(_ i: Int) -> String { "bench-file-\(i)" }
    }

    public struct Built: Sendable {
        public let name: String
        public let layout: Layout
        public let files: Int
        public let rows: Int
    }

    static func mix(_ x: UInt64) -> UInt64 { PaperCorpusRNG.splitmix64(x) }

    /// `files` items for replaceMany, generated in parallel: the vectors are the cost.
    static func items(_ layout: Layout, _ indices: [Int], generation: Int = 0) -> [(path: String, chunks: [IndexedChunk])] {
        var out = [(path: String, chunks: [IndexedChunk])](repeating: ("", []), count: indices.count)
        out.withUnsafeMutableBufferPointer { buf in
            nonisolated(unsafe) let slots = buf
            DispatchQueue.concurrentPerform(iterations: indices.count) { k in
                let i = indices[k]
                slots[k] = (layout.path(i), layout.chunks(i, generation: generation))
            }
        }
        return out
    }
}

public enum BenchCases {
    public static func body(for id: PaperCaseID) -> PaperCaseBody? {
        switch id {
        case .store_build: buildBody
        case .queries: queryBody
        case .search_while_indexing: loadBody
        case .search_under_writes: writesBody
        case .memory_trace: traceBody
        case .index_image: imageBody
        case .save_edit: saveBody
        case .coverage: coverageBody
        case .index_media: mediaBody
        case .accelerators: acceleratorsBody
        default: nil
        }
    }

    static let queryTexts: [String] = [
        "budget", "invoice", "red car", "meeting notes", "tax return",
        "screenshot of the login page", "quarterly revenue by region",
        "a photo taken at the beach in summer", "recipe with tomatoes and basil",
        "the contract clause about termination and notice periods",
        "diagram explaining how the system handles retries and backoff",
        "email thread about the office move scheduled for next quarter",
    ]

    /// A query's vector as a query typed for the first time gets it: by a pass through the model. The engine keeps the
    /// vectors of the texts it has seen, so from 2026-10-22 on (`bench-v11` with it) these twelve were encoded once each, and
    /// a text query was timed without its encoding, beside indexing too, where the pass is what waits.
    static func encoded(_ text: String, _ engine: OmniEngine) -> [Float] {
        engine.forgetQueryVectors()
        return engine.embedQuery(text)
    }

    // MARK: - Writing the large store

    static let buildBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        _ = try buildStore(ctx, BenchStore.Layout(ctx.params), &out)
        return out
    }

    /// The store the case is measured on: the one `store_build` wrote, or, in a run taken up after an
    /// interruption and in a run of a few cases, one written now. The same rows either way.
    static func bigStore(_ ctx: PaperContext) throws -> BenchStore.Built {
        if let built = ctx.shared.builtStore { return built }
        if let why = ctx.shared.storeFailure { throw PaperDependencyMissing("the large store could not be written: " + why) }
        let spec = PaperCaseCatalog.storeBuildSpec(scale: ctx.scale, dim: ctx.engine.dim)
        var untimed = PaperCaseOutput()
        do { return try buildStore(ctx, BenchStore.Layout(spec.params), &untimed) }
        catch let e as CancellationError { throw e }
        catch { ctx.shared.storeFailure = "\(error)"; throw PaperDependencyMissing("the large store could not be written: \(error)") }
    }

    private static func buildStore(_ ctx: PaperContext, _ layout: BenchStore.Layout,
                                   _ out: inout PaperCaseOutput) throws -> BenchStore.Built {
        let name = "bench-store.sqlite"
        ctx.fs.discard(named: name)
        let store = try ctx.fs.store(named: name)
        var files = 0, rows = 0
        let t0 = Date()
        let batch = 2_048
        while files < layout.files {
            try ctx.checkCancel()
            let next = Swift.min(layout.files, files + batch)
            let items = BenchStore.items(layout, Array(files ..< next))
            try store.replaceMany(items)
            rows += items.reduce(0) { $0 + $1.chunks.count }
            files = next
            if (files / batch) % 8 == 0 { ctx.progress("writing \(rows) rows, \(files) of \(layout.files) files") }
        }
        let writeSeconds = -t0.timeIntervalSinceNow
        // A settled index, as one is after the app has run a while: the scan base built by a search,
        // coverage claimed, the sidecars stamped by a clean close. In that order: coverage needs the
        // file-backed vectors the first fold maps, so claimed before the search it did nothing and the
        // bench-v8 store was never settled at all.
        ctx.progress("settling the store")
        let t1 = Date()
        // Identifiers, as indexing records them: each text file's content key in the dedup table and
        // its invoice number in the identifier index, keyed by that content. Untimed: the write row is
        // the vectors, and an indexed file's identifiers are read at decode, off the store's queue.
        do {
            for at in stride(from: 0, to: files, by: batch) {
                let ids = Array(at ..< Swift.min(files, at + batch)).filter { layout.identifier($0) != nil }
                store.recordContentKeys(ids.map { (layout.path($0), layout.contentKey($0), Double(1_700_000_000 + $0), 4_096) })
                for i in ids {
                    store.idIndex.record(contentKey: StoreSchema.contentDigestHex(layout.contentKey(i)),
                                         chunks: [IDTokens.tokens(in: layout.identifier(i)!)])
                }
            }
            store.idIndex.flush()
        }
        _ = store.search(PaperVectors.query(0, dim: layout.dim), filter: SearchFilter(), topK: 10)
        store.advanceCoverageToCompletion()
        // AND REPACKED, HERE. Coverage's completion owes one repack, which the store spends by
        // itself five seconds later (finishIfCoverageCompleteLocked). On this store that timer
        // raced the write: it fired inside a slow one, leaving the rows written after it unpacked
        // (2,026 MB at a million rows), and after the close of a fast one, leaving them all
        // (2,762 MB), and every case on the store measured whichever it got - bulk deletes 33%
        // slower on the second, with the same engine. Packed whole, both are 1,950 MB.
        _ = store.compact(minFreeRatio: 0)
        PaperCasesLiveSupport.stampScanTier(store, into: &out)
        store.close()
        let settleSeconds = -t1.timeIntervalSinceNow
        var bytes = 0
        if let base = try? ctx.fs.storeURL(named: name).path {
            for suffix in PaperFS.storeSuffixes {
                bytes += ((try? FileManager.default.attributesOfItem(atPath: base + suffix)[.size] as? Int) ?? 0) ?? 0
            }
        }
        let built = BenchStore.Built(name: name, layout: layout, files: files, rows: rows)
        ctx.shared.builtStore = built
        out.metrics += [
            PaperMetric("write", runs: [Double(rows) / Swift.max(writeSeconds, 0.001)], unit: .chunksPerSecond,
                        aggregate: .single, note: "seeded vectors through replaceMany, no encoder"),
            PaperMetric("rows", runs: [Double(rows)], unit: .count, aggregate: .single),
            PaperMetric("files", runs: [Double(files)], unit: .count, aggregate: .single),
            PaperMetric("write_wall", runs: [writeSeconds], unit: .seconds, aggregate: .single),
            PaperMetric("settle_wall", runs: [settleSeconds], unit: .seconds, aggregate: .single),
            PaperMetric("store_size", runs: [Double(bytes) / 1e6], unit: .megabytes, aggregate: .single),
        ]
        return built
    }

    // MARK: - Queries

    static let queryBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let built = try bigStore(ctx)
        let corpus = try PaperCasesCompute.corpus(ctx)
        let p = ctx.params
        let topK = p.int("top_k"), textQueries = p.int("text_queries")
        let layout = built.layout
        let store = try ctx.fs.store(named: built.name)
        defer { store.close() }
        warm(store, ctx, built.name)
        // EVERY SEARCH HERE MARKS THE STORE ACTIVE, as the app's do. With `markActive: false` the
        // store's upkeep could not tell anyone was searching and ran full slices in between: one
        // 280-360 ms query per series on a one-bit store (M4 Pro, M4; reproduced forced on the M3
        // Ultra) that no user typing into the app would meet.
        let engine = ctx.engine
        let share = 1.0 / 9   // of the time box, for each of the nine loops

        // THE APP'S PATH: a typed query carries its text, so after the scan the modality lift reads
        // the query's lean, the filename lookup runs when the text looks like a name, and the
        // identifier lookup when it is made of codes (VectorStore.search). The lexical channel is on
        // for the whole case, as it is in the app.
        try ctx.withArm("app") {
            out.arms.append("app")
            let build = timeMs { store.prepareLexicalIndex() }
            out.metrics.append(PaperMetric("filename_index_build", runs: [build], unit: .milliseconds, aggregate: .single))

            let cold = timeMs {
                _ = store.search(encoded(queryTexts[0], engine), topK: topK, markActive: true, textQuery: queryTexts[0])
            }
            out.metrics.append(PaperMetric("cold_first_query", runs: [cold], unit: .milliseconds, aggregate: .single))
            for i in 0 ..< p.int("warmup_queries") {
                let q = queryTexts[i % queryTexts.count]
                _ = store.search(encoded(q, engine), topK: topK, markActive: true, textQuery: q)
            }

            var endToEnd: [Double] = [], encode: [Double] = [], scan: [Double] = []
            var box = ctx.box(share)
            for i in 0 ..< textQueries {
                try ctx.checkCancel()
                guard box.more(i, of: textQueries, atLeast: 60, "text_queries") else { break }
                let q = queryTexts[i % queryTexts.count]
                var v: [Float] = []
                let e = timeMs { v = encoded(q, engine) }
                let s = timeMs { _ = store.search(v, topK: topK, markActive: true, textQuery: q) }
                encode.append(e); scan.append(s); endToEnd.append(e + s)
                if i % 25 == 0 { ctx.progress("text query \(i + 1)/\(textQueries)") }
            }
            out.metrics += PaperMetric.distribution("text_query", samples: endToEnd, unit: .milliseconds)
            out.metrics += PaperMetric.distribution("text_encode", samples: encode, unit: .milliseconds)
            out.metrics += PaperMetric.distribution("text_scan", samples: scan, unit: .milliseconds,
                                                    note: "the scan and the lookups after it, the query already encoded")

            // Filename queries: an explicit `filename:` scope, the query already encoded.
            var named: [Double] = []
            box = ctx.box(share)
            for i in 0 ..< textQueries {
                try ctx.checkCancel()
                guard box.more(i, of: textQueries, atLeast: 60, "filename_queries") else { break }
                let file = Int(BenchStore.mix(UInt64(i) &+ 77) % UInt64(Swift.max(1, built.files)))
                var f = SearchFilter(); f.filenameQuery = "f\(file)"
                let v = engine.embedQuery(queryTexts[i % queryTexts.count])
                named.append(timeMs { _ = store.search(v, filter: f, topK: topK, markActive: true) })
            }
            out.metrics += PaperMetric.distribution("filename_query", samples: named, unit: .milliseconds,
                                                    note: "search alone, the query already encoded")

            // IDENTIFIER QUERIES: an invoice number typed alone, encoded and searched as typed; the
            // identifier lookup puts the file that holds it first.
            var ident: [Double] = [], found = 0
            box = ctx.box(share)
            for i in 0 ..< p.int("identifier_queries") {
                try ctx.checkCancel()
                guard box.more(i, of: p.int("identifier_queries"), atLeast: 30, "identifier_queries") else { break }
                var file = Int(BenchStore.mix(UInt64(i) &+ 4_049) % UInt64(Swift.max(1, built.files)))
                if layout.identifier(file) == nil { file = (file + 1) % built.files }
                guard let q = layout.identifier(file) else { continue }
                var hits: [SearchHit] = []
                ident.append(timeMs { hits = store.search(encoded(q, engine), topK: topK, markActive: true, textQuery: q) })
                if hits.first?.path == layout.path(file) { found += 1 }
            }
            out.metrics += PaperMetric.distribution("identifier_query", samples: ident, unit: .milliseconds,
                                                    note: "encode and search, an identifier typed alone")
            out.facts.append(PaperFact("identifier_first_hits", "\(found)/\(ident.count)"))

            var filtered: [Double] = []
            box = ctx.box(share)
            for i in 0 ..< p.int("filtered_queries") {
                try ctx.checkCancel()
                guard box.more(i, of: p.int("filtered_queries"), atLeast: 31, "filtered_queries") else { break }
                var f = SearchFilter(); f.kinds = ["image"]
                let q = queryTexts[i % queryTexts.count]
                // Encoded and searched, as the rows it is read beside; a scan alone through v11.
                let t = timeMs { _ = store.search(encoded(q, engine), filter: f, topK: topK, markActive: true, textQuery: q) }
                if i == 0 {
                    out.metrics.append(PaperMetric("filtered_query_first", runs: [t], unit: .milliseconds,
                                                   aggregate: .single, note: "builds the mask columns"))
                } else { filtered.append(t) }
            }
            out.metrics += PaperMetric.distribution("filtered_query", samples: filtered, unit: .milliseconds,
                                                    note: "encode and search, images only")
        }

        // Find similar and a dropped file carry no text: the app searches their vector alone.
        var similar: [Double] = []
        let similarBox = ctx.box(share)
        for i in 0 ..< textQueries {
            try ctx.checkCancel()
            guard similarBox.more(i, of: textQueries, atLeast: 60, "similar_queries") else { break }
            let file = Int(BenchStore.mix(UInt64(i) &+ 991) % UInt64(Swift.max(1, built.files)))
            similar.append(timeMs {
                if let v = store.fileVector(layout.path(file)) { _ = store.search(v, topK: topK, markActive: true) }
            })
        }
        out.metrics += PaperMetric.distribution("find_similar", samples: similar, unit: .milliseconds,
                                                note: "the stored vector of a file, then search")

        let media: [(String, [URL], Bool)] = [
            ("image_query", (0 ..< corpus.spec.images).map(corpus.imageURL), true),
            ("audio_query", (0 ..< corpus.spec.audioClips).map(corpus.audioURL), false),
            ("video_query", (0 ..< corpus.spec.videoClips).map(corpus.videoURL), true),
        ]
        for (label, files, vision) in media where !files.isEmpty {
            guard vision ? engine.supportsImages : engine.supportsAudio else {
                out.facts.append(PaperFact("\(label)_status", "\(vision ? "vision" : "audio") tower not resident")); continue
            }
            let mediaBox = ctx.box(share)
            var samples: [Double] = []
            for i in 0 ..< p.int("media_queries") {
                try ctx.checkCancel()
                guard mediaBox.more(i, of: p.int("media_queries"), atLeast: 8, "\(label)s") else { break }
                var v: [Float]?
                let e = timeMs { v = engine.embedFileQuery(files[i % files.count]) }
                guard let vec = v else { continue }
                samples.append(e + timeMs { _ = store.search(vec, topK: topK, markActive: true) })
                if i % 5 == 0 { ctx.progress("\(label) \(i + 1)/\(p.int("media_queries"))") }
            }
            out.metrics += PaperMetric.distribution(label, samples: samples, unit: .milliseconds,
                                                    note: "decode, encode and search")
        }
        PaperCasesLiveSupport.stampScanTier(store, into: &out)
        return out
    }

    // MARK: - Search while indexing

    static let loadBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let built = try bigStore(ctx)
        let corpus = try PaperCasesCompute.corpus(ctx)
        let p = ctx.params
        let topK = p.int("top_k"), queries = p.int("queries")
        let store = try ctx.fs.store(named: built.name)
        defer { store.close() }
        warm(store, ctx, built.name)
        // EVERY KIND (v12), in cycles of one mix: through v11 the load was notes saved one at a time, the shortest pass
        // there is, and what a first pass over a library puts in front of a search - batches of chunks, pictures, a
        // recording, a video's frames - was never in front of one.
        let load = try IndexLoad(ctx, corpus, named: "load", mix: .every)

        // The floor: as many searches as an arm gets, at the same pace, with no indexer.
        var idle: [Double] = []
        for i in 0 ..< queries * p.int("rounds") {
            try ctx.checkCancel()
            Thread.sleep(forTimeInterval: p.double("idle_gap_s"))
            idle.append(timeMs {
                _ = store.search(encoded(queryTexts[i % queryTexts.count], ctx.engine), topK: topK, markActive: true)
            })
        }
        out.metrics += PaperMetric.distribution("idle", samples: idle, unit: .milliseconds, note: "no indexer running")

        let arms = ctx.spec.arms.map(\.id)
        var loaded: [String: [Double]] = [:]
        // What shaping costs the indexer: files it finished per second of the same window, per arm.
        var indexed: [String: (files: Int, seconds: Double)] = [:]
        out.arms = arms
        let rounds = p.int("rounds")
        // WHOLE ROUNDS, two at least: a round is every arm once, so stopping between two rounds leaves
        // the arms the same number of searches.
        let box = ctx.box()
        var round = 0
        while box.more(round, of: rounds, atLeast: 2, "rounds") {
            defer { round += 1 }
            for k in 0 ..< arms.count {
                let arm = arms[(k + round) % arms.count]   // the order rotates, so no arm always goes first
                try ctx.checkCancel()
                try ctx.withArm(arm) {
                    // THE INDEXER WRITES INTO THE STORE BEING SEARCHED (v8), a fresh copy each round.
                    // It used to write to a store of its own, which measured contention for the
                    // accelerator and left out what writes do to the store a search reads: the
                    // delta the scan has to cover and the folds that take it back (reviewers, ODI
                    // 2026).
                    let name = "load-\(arm)-\(round).sqlite"
                    try ctx.fs.clone(named: built.name, as: name)
                    let target = try ctx.fs.store(named: name)
                    defer { ctx.fs.discard(target, named: name) }
                    warm(target, ctx, name)
                    load.start(target, ctx.engine)
                    defer {
                        let did = load.stop(), prior = indexed[arm] ?? (0, 0)
                        indexed[arm] = (prior.files + did.files, prior.seconds + did.seconds)
                    }
                    Thread.sleep(forTimeInterval: 0.5)      // into its stride before the first search
                    for i in 0 ..< queries {
                        try ctx.checkCancel()
                        ctx.engine.noteInteractive()
                        Thread.sleep(forTimeInterval: p.double("debounce_s"))
                        let q = queryTexts[(round * queries + i) % queryTexts.count]
                        loaded[arm, default: []].append(timeMs {
                            _ = target.search(encoded(q, ctx.engine), topK: topK, markActive: true)
                        })
                        if i % 25 == 0 { ctx.progress("round \(round + 1)/\(rounds), \(arm): query \(i + 1)/\(queries)") }
                    }
                }
            }
        }
        for arm in arms where !(loaded[arm] ?? []).isEmpty {
            out.metrics += PaperMetric.distribution("loaded", samples: loaded[arm]!, unit: .milliseconds, arm: arm)
        }
        for arm in arms {
            guard let (files, seconds) = indexed[arm], seconds > 0 else { continue }
            out.metrics.append(PaperMetric("\(arm).index_rate", runs: [Double(files) / seconds], unit: .filesPerSecond,
                                           aggregate: .single, arm: arm,
                                           note: "files of the load's finished cycles, over the time those took, the searches running"))
        }
        // Each against whole passes: what submitting a pass a few layers at a time is worth to a search that
        // comes with no warning (an agent's, a linked Mac's), and what the typing window adds to it.
        func value(_ key: String) -> Double? { out.metrics.first { $0.key == key }?.value }
        for (arm, name) in [("layers", "layers"), ("shaped", "shaping")] {
            if let off = value("whole.index_rate"), let on = value("\(arm).index_rate"), off > 0 {
                out.metrics.append(PaperMetric.derived("\(name)_index_cost", value: 100 * (off - on) / off, unit: .percent,
                                                       from: ["whole.index_rate", "\(arm).index_rate"]))
            }
            for suffix in ["p50", "p95", "p99"] {
                guard let off = value("whole.loaded.\(suffix)"), let on = value("\(arm).loaded.\(suffix)"), off > 0 else { continue }
                out.metrics.append(PaperMetric.derived("\(name)_gain_\(suffix)", value: 100 * (off - on) / off,
                                                       unit: .percent, from: ["whole.loaded.\(suffix)", "\(arm).loaded.\(suffix)"]))
            }
        }
        return out
    }

    // MARK: - Search under bulk writes

    /// A search every `interval` on its own thread, timed from the caller's side, until stopped.
    final class Probe: @unchecked Sendable {
        private let lock = NSLock()
        private var samples: [(at: Date, ms: Double)] = []
        private var running = true
        private let done = DispatchSemaphore(value: 0)
        init(_ store: VectorStore, dim: Int, interval: Double) {
            DispatchQueue.global(qos: .userInitiated).async { [self] in
                var k = 0
                while lock.withLock({ running }) {
                    let t = Date()
                    _ = store.search(PaperVectors.query(k % 64, dim: dim), filter: SearchFilter(), topK: 10)
                    let ms = -t.timeIntervalSinceNow * 1000
                    lock.withLock { samples.append((t, ms)) }
                    k += 1
                    Thread.sleep(forTimeInterval: interval)
                }
                done.signal()
            }
        }
        func stop() -> [(at: Date, ms: Double)] {
            lock.withLock { running = false }
            done.wait()
            return lock.withLock { samples }
        }
    }

    static let writesBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let built = try bigStore(ctx)
        let p = ctx.params
        let layout = built.layout
        let interval = Double(p.int("probe_interval_ms")) / 1000
        let tail = p.double("tail_seconds")
        let spread = { (n: Int) -> [Int] in
            let n = Swift.min(n, built.files)
            return (0 ..< n).map { Int((Double($0) + 0.5) * Double(built.files) / Double(n)) }
        }
        // Each scenario is one bulk write on a fresh copy of the store, with the probe searching
        // from just before it starts until `tail` after it returns, so upkeep it leaves behind is
        // charged to it too. The reclaim follows the kind removal on the same copy, as it would in
        // the app once writes go quiet.
        let scenarios: [(String, (VectorStore) throws -> Void)] = [
            ("idle", { _ in Thread.sleep(forTimeInterval: p.double("idle_seconds")) }),
            ("reindex", { store in
                let files = spread(p.int("reindex_files"))
                let batch = p.int("reindex_batch")
                for at in stride(from: 0, to: files.count, by: batch) {
                    try store.replaceMany(BenchStore.items(layout, Array(files[at ..< Swift.min(files.count, at + batch)]),
                                                           generation: 1))
                }
            }),
            ("delete", { store in store.deletePaths(Set(spread(p.int("delete_files")).map(layout.path))) }),
            // THE SAME DELETE IN ONE PIECE, the arm without the slices: one transaction, one hold of the store's queue.
            ("delete_whole", { store in
                let saved = VectorStore.bulkSliceRowsOverride
                VectorStore.bulkSliceRowsOverride = 1 << 40
                defer { VectorStore.bulkSliceRowsOverride = saved }
                store.deletePaths(Set(spread(p.int("delete_files")).map(layout.path)))
            }),
            ("folder", { store in store.deleteUnderFolder(layout.topFolder(3)) }),
            ("kind", { store in store.deleteKinds(["image"]) }),
        ]
        for (name, op) in scenarios {
            try ctx.checkCancel()
            ctx.progress("\(name): copying the store")
            let copy = "writes-\(name).sqlite"
            try ctx.fs.clone(named: built.name, as: copy)
            let store = try ctx.fs.store(named: copy)
            defer { ctx.fs.discard(store, named: copy) }
            warm(store, ctx, copy)
            _ = store.search(PaperVectors.query(0, dim: layout.dim), filter: SearchFilter(), topK: 10)
            ctx.progress("\(name): writing with searches every \(p.int("probe_interval_ms")) ms")
            try measure(name, store, interval: interval, tail: tail, out: &out) { try op(store) }
            if name == "kind", !store.hasVectorCoverage {
                out.facts.append(PaperFact("reclaim_status", "not applicable: the store keeps exact vectors with no coverage claim"))
            } else if name == "kind" {
                // What turning a kind off leaves behind is holes; the reclaim takes them back.
                let saved = (VectorStore.holeReclaimFractionOverride, VectorStore.holeReclaimFloorOverride)
                VectorStore.holeReclaimFractionOverride = 0.000_001
                VectorStore.holeReclaimFloorOverride = 1
                defer { (VectorStore.holeReclaimFractionOverride, VectorStore.holeReclaimFloorOverride) = saved }
                // THE RECLAIM ONLY RUNS ONCE COVERAGE HAS CAUGHT UP (shouldReclaimHolesLocked), and
                // right after the removal it has not: the row read 0.00 s on a 48 GB M4 Pro, a no-op
                // timed as a reclaim. Coverage is brought up to date first, untimed, as the app's
                // stamp does in the quiet after a write; a reclaim that still declines leaves no row.
                ctx.progress("reclaim: bringing coverage up to date")
                _ = store.advanceCoverageToCompletion()
                ctx.progress("reclaim: writing with searches every \(p.int("probe_interval_ms")) ms")
                var ran = false
                try measure("reclaim", store, interval: interval, tail: tail, out: &out) { ran = store.reclaimVectorHoles() }
                out.facts.append(PaperFact("reclaim_ran", ran))
                if !ran { out.metrics.removeAll { $0.key.hasPrefix("reclaim.") } }
            }
            out.facts.append(PaperFact("\(name)_audit", store.coverageAudit() ?? "clean"))
        }
        if let whole = out.metrics.first(where: { $0.key == "delete_whole.search.max" })?.value,
           let sliced = out.metrics.first(where: { $0.key == "delete.search.max" })?.value, whole > 0 {
            out.metrics.append(PaperMetric.derived("slices_gain_max", value: 100 * (whole - sliced) / whole, unit: .percent,
                                                   from: ["delete_whole.search.max", "delete.search.max"]))
        }
        return out
    }

    private static func measure(_ name: String, _ store: VectorStore, interval: Double, tail: Double,
                                out: inout PaperCaseOutput, _ op: () throws -> Void) throws {
        let probe = Probe(store, dim: store.vectorDim, interval: interval)
        Thread.sleep(forTimeInterval: 0.5)
        let t = Date()
        var failure: Error?
        do { try op() } catch { failure = error }
        let opSeconds = -t.timeIntervalSinceNow
        Thread.sleep(forTimeInterval: tail)
        let samples = probe.stop()
        if let failure { throw failure }
        out.metrics += PaperMetric.distribution("\(name).search", samples: samples.map(\.ms), unit: .milliseconds)
        // When each began, against the write's start: with the times above, the write as a timeline.
        out.metrics.append(PaperMetric("\(name).search_at", runs: samples.map { $0.at.timeIntervalSince(t) }, unit: .seconds, aggregate: .maximum))
        if let worst = samples.map(\.ms).max() {
            out.metrics.append(PaperMetric("\(name).search.max", runs: [worst], unit: .milliseconds, aggregate: .single))
        }
        if name != "idle" {
            out.metrics.append(PaperMetric("\(name).op", runs: [opSeconds], unit: .seconds, aggregate: .single))
        }
    }

    // MARK: - Memory under a mixed workload

    /// phys_footprint every 50 ms, each sample tagged with the phase it fell in, and beside it what the
    /// process has mapped from files and in memory. The footprint is what Omni costs the Mac; the weights, the
    /// vectors and the codes are mapped (0.25), pages macOS takes back when it needs them, and are not in it.
    final class FootprintTrace: @unchecked Sendable {
        private let lock = NSLock()
        private var phase = ""
        private var samples: [(at: Date, phase: String, mb: Double, mapped: Double)] = []
        private var running = true
        private let done = DispatchSemaphore(value: 0)
        init() {
            Thread.detachNewThread { [self] in
                while lock.withLock({ running }) {
                    let m = SystemProbe.memorySplit()
                    lock.withLock { samples.append((Date(), phase, Double(m.footprint) / 1_048_576, Double(m.mapped) / 1_048_576)) }
                    Thread.sleep(forTimeInterval: 0.05)
                }
                done.signal()
            }
        }
        func enter(_ p: String) { lock.withLock { phase = p } }
        func stop() -> [(at: Date, phase: String, mb: Double, mapped: Double)] {
            lock.withLock { running = false }
            done.wait()
            return lock.withLock { samples }
        }
    }

    /// The one memory setting, moved through its range, against what the process then takes. At each value every kind of
    /// file is indexed into a copy of the million-chunk store in one batch, with a search every `search_interval_ms`
    /// beside it: does what Omni holds stay under what the setting allows, and what does more of it buy. At the value a
    /// new install has, the timeline goes on through a bulk delete and a compaction. Bounding each transient on its own
    /// does not show their sum stays under the setting (reviewers, ODI 2026).
    static let traceBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let built = try bigStore(ctx)
        let corpus = try PaperCasesCompute.corpus(ctx)
        let p = ctx.params, layout = built.layout
        let name = "trace.sqlite"
        try ctx.fs.clone(named: built.name, as: name)
        let store = try ctx.fs.store(named: name)
        defer { ctx.fs.discard(store, named: name) }
        warm(store, ctx, name)
        let sources = (0 ..< Swift.min(p.int("text_files"), corpus.spec.textFiles)).map(corpus.textFileURL)
            + (0 ..< corpus.spec.images).map(corpus.imageURL)
            + (0 ..< corpus.spec.audioClips).map(corpus.audioURL)
            + (0 ..< corpus.spec.videoClips).map(corpus.videoURL)
        // New files each time, as beside every load: IndexLoad.
        var tree = try ctx.fs.scratch(named: "trace-files")
        if let rp = realpath(tree.path, nil) { tree = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }

        // At rest as a running app is: one search has built what a scan reads, and the memory follower has had a tick
        // to count it.
        _ = store.search(PaperVectors.query(0, dim: layout.dim), filter: SearchFilter(), topK: 10)
        let engine = ctx.engine, topK = p.int("top_k")
        let interval = Double(p.int("search_interval_ms")) / 1000
        let half = Double(ctx.memoryBytes) / 1_048_576 / 2
        let shipped = p.int("shipped_mb")
        // ONCE UNMEASURED: the first pass wakes the towers, compiles their kernels and embeds the tags' vocabulary, and all of
        // that stays. Left in, it was counted against whichever setting came first.
        ctx.progress("indexing every kind once, not measured")
        let first = try IndexLoad.copies(sources, in: tree, named: "first")
        ctx.withArm("load") { _ = Indexer(store: store, embedder: engine).update(paths: first, settings: .profiling, force: true) }
        try ctx.checkCancel()

        // The shipped value last: its timeline goes on into the delete, which changes the store.
        let settings = p.ints("headroom_mb").filter { $0 != shipped } + [shipped]
        defer { ctx.setHeadroom(nil) }

        for mb in settings {
            try ctx.checkCancel()
            let above = Double(OmniMemoryBudget.allowedAboveRest(headroom: mb * 1_000_000)) / 1_048_576, files = try IndexLoad.copies(sources, in: tree, named: "h\(mb)")
            ctx.setHeadroom(mb * 1_000_000)
            // AT REST AS THE APP RESTS: past the five idle seconds after which it drops its buffer cache and the labels'
            // matrix (OmniEngine.indexingIdle). And without what the cases before this one freed and the allocator keeps, which is
            // the benchmark's: after ten of them the process read 896 MB, and 494 with this case alone.
            engine.indexingIdle()
            Thread.sleep(forTimeInterval: OmniEngine.idleTrimSeconds + 1)
            omniClearGPUCache()
            malloc_zone_pressure_relief(nil, 0)
            // Omni itself offers no more than keeps it within half of the Mac's memory (AppModel.maxHeadroomGB).
            let now = Double(SystemProbe.footprintBytes()) / 1_048_576
            guard mb == shipped || now + Double(omniWorkingFloorBytes + mb * 1_000_000) / 1_048_576 <= half else {
                out.facts.append(PaperFact("h\(mb)_status", "more than Omni offers on this Mac")); continue
            }
            let trace = FootprintTrace(), began = Date(), without = ctx.memory?.zeroSeconds ?? 0
            var samples: [(at: Date, phase: String, mb: Double, mapped: Double)]?
            defer { if samples == nil { _ = trace.stop() } }
            trace.enter("idle")
            Thread.sleep(forTimeInterval: 1)

            let indexAt = -began.timeIntervalSinceNow
            trace.enter("index")
            let stop = PaperFlag(), searching = DispatchSemaphore(value: 0)
            DispatchQueue.global(qos: .userInitiated).async {
                var k = 0
                while !stop.isOn {
                    if k % 4 == 3, let v = store.fileVector(layout.path(Int(BenchStore.mix(UInt64(k)) % UInt64(Swift.max(1, built.files))))) {
                        _ = store.search(v, topK: topK, markActive: true)
                    } else {
                        _ = store.search(encoded(queryTexts[k % queryTexts.count], engine), topK: topK, markActive: true)
                    }
                    k += 1
                    Thread.sleep(forTimeInterval: interval)
                }
                searching.signal()
            }
            let indexer = Indexer(store: store, embedder: engine)
            let tokens0 = engine.tokensProcessed, t0 = Date()
            do {
                defer { stop.turnOn(); searching.wait() }
                ctx.progress("indexing every kind with \(String(format: "%.1f", Double(mb) / 1000)) GB of headroom")
                let watch = DispatchSource.makeTimerSource(queue: .global(qos: .utility))
                watch.schedule(deadline: .now() + 0.1, repeating: 0.1)
                watch.setEventHandler { @Sendable in if ctx.isCancelled { indexer.cancel() } }
                watch.resume()
                defer { watch.cancel() }
                ctx.withArm("load") { _ = indexer.update(paths: files, settings: .profiling, force: true) }
            }
            try ctx.checkCancel()
            let indexSeconds = -t0.timeIntervalSinceNow
            out.metrics.append(PaperMetric("h\(mb).index", runs: [Double(files.count) / indexSeconds], unit: .filesPerSecond, aggregate: .single))
            out.facts.append(PaperFact("h\(mb)_tokens", engine.tokensProcessed - tokens0))
            // macOS out of memory takes the headroom, as in the app: this value was then not the one measured.
            if let taken = ctx.memory?.zeroSeconds, taken > without { out.facts.append(PaperFact("h\(mb)_without_headroom_s", String(format: "%.0f", taken - without))) }

            var compactAt: Double?
            if mb == shipped {
                compactAt = -began.timeIntervalSinceNow
                trace.enter("compact")
                ctx.progress("deleting and compacting")
                let n = Swift.min(p.int("delete_files"), built.files)
                let t1 = Date()
                store.deletePaths(Set((0 ..< n).map { layout.path(Int((Double($0) + 0.5) * Double(built.files) / Double(n))) }))
                _ = store.compact(minFreeRatio: 0.05)
                out.metrics.append(PaperMetric("compact_wall", runs: [-t1.timeIntervalSinceNow], unit: .seconds, aggregate: .single))
            }
            let taken = trace.stop()
            samples = taken

            func peak(_ phase: String?) -> Double { taken.filter { phase == nil || $0.phase == phase }.map(\.mb).max() ?? 0 }
            let rest = peak("idle"), allowed = rest + above
            out.metrics += [
                PaperMetric("h\(mb).rest", runs: [rest], unit: .megabytes, aggregate: .single),
                PaperMetric("h\(mb).peak", runs: [peak("index")], unit: .megabytes, aggregate: .single),
                PaperMetric("h\(mb).allowed", runs: [allowed], unit: .megabytes, aggregate: .single,
                            note: "at rest, and the limits the setting gives the arrays, the decoded media and the page cache"),
            ]
            // The timeline, a sample every tenth of a second or as many as make 600.
            let every = Swift.max(2, taken.count / 600)
            let thin = stride(from: 0, to: taken.count, by: every).map { i in taken[i ..< Swift.min(i + every, taken.count)].max { $0.mb < $1.mb }! }
            out.metrics.append(PaperMetric("h\(mb).trace", runs: thin.map(\.mb), unit: .megabytes, aggregate: .maximum))
            out.metrics.append(PaperMetric("h\(mb).trace_at", runs: thin.map { $0.at.timeIntervalSince(began) }, unit: .seconds, aggregate: .maximum))
            guard mb == shipped else { continue }
            out.metrics.append(PaperMetric("trace_mapped", runs: thin.map(\.mapped), unit: .megabytes, aggregate: .maximum))
            for phase in ["idle", "index", "compact"] {
                out.metrics.append(PaperMetric("\(phase).peak", runs: [peak(phase)], unit: .megabytes, aggregate: .single,
                                               note: "highest phys_footprint while \(phase == "idle" ? "nothing ran" : phase + " ran")"))
                out.metrics.append(PaperMetric("\(phase).mapped", runs: [taken.filter { $0.phase == phase }.map(\.mapped).max() ?? 0],
                                               unit: .megabytes, aggregate: .single,
                                               note: "file pages mapped and in memory beside it, which macOS takes back when it needs them"))
            }
            out.metrics += [
                PaperMetric("peak", runs: [peak(nil)], unit: .megabytes, aggregate: .single),
                PaperMetric("budget", runs: [allowed], unit: .megabytes, aggregate: .single),
                PaperMetric.derived("peak_over_budget", value: peak(nil) - allowed, unit: .megabytes, from: ["peak", "budget"],
                                    note: "above zero: the process went past what the setting promises"),
                PaperMetric("index_at", runs: [indexAt], unit: .seconds, aggregate: .single),
                PaperMetric("compact_at", runs: [compactAt ?? 0], unit: .seconds, aggregate: .single),
            ]
        }
        out.facts.append(PaperFact("indexed_files", sources.count))
        return out
    }

    // MARK: - Every file searchable

    /// A folder of notes with a few long files spread among them, indexed from empty twice: by turns, as Omni does (the
    /// first 64 KB of each file, the rest after everybody's), and each file whole before the next. The share of files
    /// that can be found, as the pass goes on. The mix is a real library's (9.1 million chunks of text): 1.8% of the files
    /// run past their first turn, and what lies past it is 47% of all chunks.
    static let coverageBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let corpus = try PaperCasesCompute.corpus(ctx)
        let p = ctx.params
        var root = try ctx.fs.scratch(named: "coverage")
        if let rp = realpath(root.path, nil) { root = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        let fm = FileManager.default
        let short = Swift.min(p.int("short_files"), corpus.spec.textFiles), long = p.int("long_files"), total = short + long
        var texts: [URL] = []
        for i in 0 ..< short {
            let dst = root.appendingPathComponent("n\(i).md")
            try fm.copyItem(at: corpus.textFileURL(i), to: dst)
            texts.append(dst)
        }
        for j in 0 ..< long {
            let dst = root.appendingPathComponent("l\(j).md")
            try PaperCorpus.filler(characters: p.int("long_bytes"), stream: 0xC0FE_0000 &+ UInt64(j)).write(to: dst, atomically: true, encoding: .utf8)
            texts.insert(dst, at: Swift.min(texts.count, Int((Double(j) + 0.5) * Double(total) / Double(long))))
        }
        // Read in this order: the newest first.
        let now = Date()
        for (i, url) in texts.enumerated() { try fm.setAttributes([.modificationDate: now.addingTimeInterval(-60 * Double(i + 1))], ofItemAtPath: url.path) }

        final class Marks: @unchecked Sendable { let lock = NSLock(); var points: [(t: Double, n: Int)] = [] }
        let saved = Indexer.firstWindowBytes
        defer { Indexer.firstWindowBytes = saved }
        out.arms = ["turns", "whole"]
        for arm in out.arms {
            try ctx.checkCancel()
            Indexer.firstWindowBytes = arm == "turns" ? saved : Int.max
            let name = "coverage-\(arm).sqlite"
            let store = try ctx.fs.store(named: name)
            defer { ctx.fs.discard(store, named: name) }
            let indexer = Indexer(store: store, embedder: ctx.engine), marks = Marks(), t0 = Date()
            ctx.progress(arm == "turns" ? "indexing by turns" : "indexing each file whole")
            indexer.index(roots: [root], settings: .paper, force: false) { prog in
                let t = -t0.timeIntervalSinceNow
                marks.lock.withLock { if prog.embedded > (marks.points.last?.n ?? 0) { marks.points.append((t, prog.embedded)) } }
            }
            let pass = -t0.timeIntervalSinceNow, points = marks.lock.withLock { marks.points }
            out.metrics += [
                PaperMetric("\(arm).pass", runs: [pass], unit: .seconds, aggregate: .single, arm: arm),
                PaperMetric("\(arm).at", runs: points.map { 100 * $0.t / pass }, unit: .percent, aggregate: .maximum, arm: arm, note: "of the pass"),
                PaperMetric("\(arm).searchable", runs: points.map { 100 * Double($0.n) / Double(total) }, unit: .percent, aggregate: .maximum, arm: arm, note: "of the files"),
            ]
            for share in [50, 90, 100] {
                guard let hit = points.first(where: { $0.n * 100 >= share * total }) else { continue }
                out.metrics.append(PaperMetric("\(arm).searchable_\(share)", runs: [100 * hit.t / pass], unit: .percent, aggregate: .single, arm: arm, note: "of the pass"))
            }
        }
        out.facts.append(PaperFact("files", total))
        let sizes = texts.map { (try? fm.attributesOfItem(atPath: $0.path)[.size] as? Int) ?? 0 }
        out.facts.append(PaperFact("past_first_turn_pct", String(format: "%.0f", 100 * Double(sizes.map { max(0, $0 - saved) }.reduce(0, +)) / Double(max(1, sizes.reduce(0, +))))))
        return out
    }

    // MARK: - Another app on the GPU

    /// Another app's GPU work, in this process on its own Metal queue (as a second app's would be,
    /// beside MLX's): a fixed compute kernel committed once a frame at `hz`, sized on this Mac to
    /// `busyFraction` of a frame when it runs alone. Each frame's time is from commit to completion,
    /// what the app waits for; a frame past the period is a missed frame.
    final class GPUApp: @unchecked Sendable {
        private let queue: MTLCommandQueue
        private let pipeline: MTLComputePipelineState
        private let buffer: MTLBuffer
        private let threads = 1 << 18
        private var iterations: UInt32 = 64
        let period: Double
        private let lock = NSLock()
        private var frames: [Double] = []
        private var running = false
        private var done = DispatchSemaphore(value: 0)

        static let source = """
        #include <metal_stdlib>
        using namespace metal;
        kernel void spin(device float *b [[buffer(0)]], constant uint &n [[buffer(1)]],
                         uint id [[thread_position_in_grid]]) {
            float x = b[id];
            for (uint i = 0; i < n; i++) { x = fma(x, 0.999f, 0.001f); }
            b[id] = x;
        }
        """

        init?(hz: Int) {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
                  let library = try? device.makeLibrary(source: Self.source, options: nil),
                  let fn = library.makeFunction(name: "spin"),
                  let pipeline = try? device.makeComputePipelineState(function: fn),
                  let buffer = device.makeBuffer(length: (1 << 18) * 4, options: .storageModeShared) else { return nil }
            self.queue = queue; self.pipeline = pipeline; self.buffer = buffer
            period = 1.0 / Double(hz)
        }

        /// One frame, committed and waited for: milliseconds from commit to completion.
        private func frame(_ n: UInt32) -> Double {
            guard let cb = queue.makeCommandBuffer(), let enc = cb.makeComputeCommandEncoder() else { return 0 }
            var count = n
            enc.setComputePipelineState(pipeline)
            enc.setBuffer(buffer, offset: 0, index: 0)
            enc.setBytes(&count, length: 4, index: 1)
            let width = pipeline.maxTotalThreadsPerThreadgroup
            enc.dispatchThreads(MTLSize(width: threads, height: 1, depth: 1),
                                threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
            enc.endEncoding()
            let t = Date()
            cb.commit()
            cb.waitUntilCompleted()
            return -t.timeIntervalSinceNow * 1000
        }

        /// Size the frame to `targetMs` on this Mac, alone: double the work until a frame takes the
        /// target, then bisect, each step the median of five frames.
        @discardableResult
        func calibrate(targetMs: Double) -> (iterations: UInt32, ms: Double) {
            func median(_ n: UInt32) -> Double { (0 ..< 5).map { _ in frame(n) }.sorted()[2] }
            _ = frame(64)
            var lo: UInt32 = 1, hi: UInt32 = 64
            while median(hi) < targetMs, hi < (1 << 24) { lo = hi; hi *= 2 }
            for _ in 0 ..< 12 where hi - lo > 1 {
                let mid = lo + (hi - lo) / 2
                if median(mid) < targetMs { lo = mid } else { hi = mid }
            }
            iterations = hi
            return (hi, median(hi))
        }

        func start() {
            lock.withLock { frames = []; running = true }
            done = DispatchSemaphore(value: 0)
            let n = iterations, period = period
            Thread.detachNewThread { [self] in
                Thread.current.qualityOfService = .userInteractive
                var next = Date()
                while lock.withLock({ running }) {
                    let ms = frame(n)
                    lock.withLock { frames.append(ms) }
                    next = next.addingTimeInterval(period)
                    let wait = next.timeIntervalSinceNow
                    if wait > 0 { Thread.sleep(forTimeInterval: wait) } else { next = Date() }
                }
                done.signal()
            }
        }

        func stop() -> [Double] {
            lock.withLock { running = false }
            done.wait()
            return lock.withLock { frames }
        }
    }

    // MARK: - Index one image

    static let imageBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let corpus = try PaperCasesCompute.corpus(ctx)
        let images = (0 ..< corpus.spec.images).map(corpus.imageURL)
        let rounds = ctx.params.int("rounds")
        let arms = ["tags_off", "tags_on"]
        let savedTagger = ctx.engine.tagger
        defer { ctx.engine.tagger = savedTagger }
        if savedTagger == nil { out.facts.append(PaperFact("tags_on_status", "no tagger attached")) }
        var stores: [String: VectorStore] = [:], indexers: [String: Indexer] = [:]
        defer { for arm in arms { if let st = stores[arm] { ctx.fs.discard(st, named: "image-\(arm).sqlite") } } }
        for arm in arms {
            let st = try ctx.fs.store(named: "image-\(arm).sqlite")
            stores[arm] = st
            indexers[arm] = Indexer(store: st, embedder: ctx.engine)
        }
        // ALTERNATED image by image, the order flipping each image (bench-v10): both arms index the
        // same image back to back, so what else the Mac does falls on both alike. Through v9 every
        // tags-off image came before every tags-on one.
        var samples: [String: [Double]] = [:], paired: [Double] = []
        let box = ctx.box()
        rounds: for r in 0 ..< rounds {
            for (i, url) in images.enumerated() {
                guard box.more(r * images.count + i, of: rounds * images.count, atLeast: 24, "images") else { break rounds }
                var pair: [String: Double] = [:]
                for arm in ((i + r) % 2 == 0 ? arms : arms.reversed()) {
                    try ctx.checkCancel()
                    ctx.engine.tagger = arm == "tags_on" ? savedTagger : nil
                    let t = ctx.withArm(arm) { timeMs { indexers[arm]!.update(paths: [url.path], settings: .paperMedia, force: true) } }
                    samples[arm, default: []].append(t)
                    pair[arm] = t
                }
                if let off = pair["tags_off"], let on = pair["tags_on"], off > 0 { paired.append(100 * (on - off) / off) }
                if i % 8 == 0 { ctx.progress("round \(r + 1), image \(i + 1)/\(images.count)") }
            }
        }
        for arm in arms where !(samples[arm] ?? []).isEmpty {
            out.arms.append(arm)
            out.metrics += PaperMetric.distribution("index_image", samples: samples[arm]!, unit: .milliseconds, arm: arm)
        }
        // PAIRED: each image's own tags-on time against its tags-off time, the median over images.
        // Image times fall in two clusters (large and small pictures), and a median of either arm
        // sits between them: the two arms' medians read 15.2 and 22.8 ms in one run for a cost the
        // paired median puts at a few percent (bench-v10, M3 Ultra).
        if !paired.isEmpty {
            out.metrics.append(PaperMetric("tag_overhead_p50", runs: paired, unit: .percent, aggregate: .median,
                                           note: "median over images of each image's tags-on time against its tags-off time"))
        }
        return out
    }

    // MARK: - Save one edit

    static let saveBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let corpus = try PaperCasesCompute.corpus(ctx)
        let minBytes = ctx.params.int("min_bytes")
        let picks = Array((0 ..< corpus.spec.textFiles).filter { PaperCorpus.textFileBytes($0) >= minBytes }
            .prefix(ctx.params.int("files")))
        let arms = ["reuse_off", "reuse_on"]
        var files: [String: [URL]] = [:], stores: [String: VectorStore] = [:], indexers: [String: Indexer] = [:]
        defer { for arm in arms { if let st = stores[arm] { ctx.fs.discard(st, named: "save-\(arm).sqlite") } } }
        // Each arm its own copies and its own store, indexed once under its levers.
        for arm in arms {
            try ctx.withArm(arm) {
                var dir = try ctx.fs.scratch(named: "save-\(arm)")
                if let rp = realpath(dir.path, nil) { dir = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
                var copies: [URL] = []
                for i in picks {
                    let dst = dir.appendingPathComponent("s\(i).md")
                    try FileManager.default.copyItem(at: corpus.textFileURL(i), to: dst)
                    copies.append(dst)
                }
                let st = try ctx.fs.store(named: "save-\(arm).sqlite")
                let indexer = Indexer(store: st, embedder: ctx.engine)
                indexer.index(roots: [dir], settings: .paper, force: false) { _ in }
                files[arm] = copies; stores[arm] = st; indexers[arm] = indexer
            }
        }
        // ALTERNATED file by file, the order flipping each file (bench-v10): the same edit is saved
        // under both arms back to back, so a burst from another app falls on both. Through v9 every
        // reuse-off save came before every reuse-on one.
        var samples: [String: [Double]] = [:]
        let box = ctx.box()
        for k in 0 ..< picks.count {
            guard box.more(k, of: picks.count, atLeast: 30, "saves") else { break }
            for arm in (k % 2 == 0 ? arms : arms.reversed()) {
                try ctx.checkCancel()
                let url = files[arm]![k]
                guard let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                try (text + "\nappended line for the save measurement\n").write(to: url, atomically: true, encoding: .utf8)
                let t = ctx.withArm(arm) { timeMs { indexers[arm]!.update(paths: [url.path], settings: .paper) } }
                samples[arm, default: []].append(t)
            }
            if k % 10 == 0 { ctx.progress("save \(k + 1)/\(picks.count)") }
        }
        for arm in arms where !(samples[arm] ?? []).isEmpty {
            out.arms.append(arm)
            out.metrics += PaperMetric.distribution("save", samples: samples[arm]!, unit: .milliseconds, arm: arm)
        }
        for suffix in ["p50", "p95", "p99"] {
            guard let off = out.metrics.first(where: { $0.key == "reuse_off.save.\(suffix)" })?.value,
                  let on = out.metrics.first(where: { $0.key == "reuse_on.save.\(suffix)" })?.value, off > 0 else { continue }
            out.metrics.append(PaperMetric.derived("reuse_gain_\(suffix)", value: 100 * (off - on) / off, unit: .percent,
                                                   from: ["reuse_off.save.\(suffix)", "reuse_on.save.\(suffix)"]))
        }
        return out
    }

    /// Read the vector file through, as the app does at launch (prefetchVectorFile), before timing
    /// anything on a store just opened. A copy of a store is a new file to the page cache, and on a
    /// one-bit store every search reads its candidates' exact vectors from that file: without this
    /// the idle probe on a copy ran 50-70 ms against 5.7 ms on the store itself (M3 Ultra forced to
    /// the replica), and every under-load row on a replica Mac measured a cold cache no running app
    /// has. The rest of the store's files are read through too (v7): with only the vector file warm
    /// the hits' rows came off the drive, idle 12.0 ms and the delete row's p50 13.9; warm, 9.9 and
    /// 4.8 (M3 Ultra forced to the replica, back to back).
    static func warm(_ store: VectorStore, _ ctx: PaperContext, _ name: String) {
        _ = store.prefetchVectorFile(until: Date().addingTimeInterval(120), keepGoing: { !ctx.isCancelled }, progress: { _ in })
        guard let base = try? ctx.fs.storeURL(named: name).path else { return }
        // ONE buffer, read(2) into it. This was FileHandle.read(upToCount:), whose Data is
        // autoreleased and never drained on a case's thread: every byte read stayed resident.
        // Footprint went from 2.7 GB to 31.6 GB over one run (search under writes alone +19.8 GB);
        // with the buffer, 2.7 to 5.4. On a 16 GB Mac that is a run stopped for swap.
        let size = 8 << 20
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: size, alignment: 16_384)
        defer { buffer.deallocate() }
        for suffix in PaperFS.storeSuffixes where !ctx.isCancelled {
            let fd = open(base + suffix, O_RDONLY)
            guard fd >= 0 else { continue }
            defer { close(fd) }
            while !ctx.isCancelled, read(fd, buffer, size) > 0 {}
        }
    }

    static func timeMs(_ body: () -> Void) -> Double {
        let t = Date()
        body()
        return -t.timeIntervalSinceNow * 1000
    }
}

/// Helpers the store-facing cases share.
enum PaperCasesLiveSupport {
    static func stampScanTier(_ store: VectorStore, into out: inout PaperCaseOutput) {
        let bits = store.baseModeBits
        out.facts.append(PaperFact("scan_base_bits", bits))
        out.facts.append(PaperFact("scan_representation",
                                   bits == 0 ? "exact-bf16" : (bits == 1 ? "sign-replica" : "affine-\(bits)bit")))
        out.facts.append(PaperFact("rows_total", store.count))
        out.facts.append(PaperFact("candidates", VectorStore.candidateCount(topK: VectorStore.shippedTopK)))
        out.facts.append(PaperFact("memory_cap_mb", OmniMemoryBudget.capBytes / 1_000_000))
    }
}

final class PaperCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var n = 0
    var value: Int { lock.lock(); defer { lock.unlock() }; return n }
    func add() { lock.lock(); n += 1; lock.unlock() }
}

final class PaperFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    var isOn: Bool { lock.lock(); defer { lock.unlock() }; return on }
    func turnOn() { lock.lock(); on = true; lock.unlock() }
}
