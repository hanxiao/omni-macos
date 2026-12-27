import Foundation
import os
import OmniKit

/// Which surface a served request arrived on. The history row is marked from this, so an agent's
/// tool call and a script's REST call are distinguishable after the fact.
/// Where a served search came from, for the history drawer's mark: REST, an MCP client, or the
/// `omni` command line (an MCP call that arrived over the app's own socket).
/// `intent`: Shortcuts, Siri and Spotlight, through App Intents (App/Intents).
enum ServedSurface: String, Sendable { case rest, mcp, cli, intent }

/// Blocking engine, store and file work for served requests, OFF the Swift concurrency pool.
///
/// Every request runs as a Task, and every backend call blocks: the query embed waits on the GPU
/// gate, the search on the store queue, a passage on the file. The pool is as wide as the Mac has
/// cores, so enough concurrent requests blocked every pool thread and then nothing ran - including
/// the continuations those requests needed to finish. Measured on the eval testbed: 8 clients 34.9
/// searches/s, 32 clients 21.2/s with `initialize` stalled 9.9 s, 64 clients 4.5/s with every
/// request ~21 s. The same failure as 0.17.2's removal tasks (index.md, "The deleted tree that
/// stopped every Task"), from the other side.
///
/// An OperationQueue rather than a global dispatch queue: a waiting operation holds no thread, where
/// a global queue answers blocked work by spawning more threads. Four at once - the GPU and the store
/// serialise the expensive parts anyway, and four keeps the CPU-only parts (grouping, encoding the
/// answer, reading files) overlapped without letting a burst of agents occupy every core.
/// AN APP ANSWERING ANOTHER IS NOT IDLE. macOS puts one whose window nobody looks at to sleep in all but name (App Nap): some
/// 30 s in the background and its work goes to the efficiency cores with its timers put off, and an agent's searches come
/// exactly then. Held from a request until ten seconds after the last one; the Mac itself may still go to sleep.
enum ServedAwake {
    private struct Held: @unchecked Sendable { var token: (any NSObjectProtocol)?; var until = DispatchTime.now() }
    private static let held = OSAllocatedUnfairLock(initialState: Held())
    private static let rest = 10.0

    static func stay() {
        let first = held.withLock { h -> Bool in
            h.until = .now() + rest
            guard h.token == nil else { return false }
            h.token = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep, reason: "Answering a search")
            return true
        }
        if first { look() }
    }

    private static func look() {
        let until = held.withLock { $0.until }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: until) {
            let over = held.withLock { h -> Bool in
                guard h.until <= .now() else { return false }
                if let t = h.token { ProcessInfo.processInfo.endActivity(t) }
                h.token = nil
                return true
            }
            if !over { look() }
        }
    }
}

enum ServedWork {
    static let queue = make("omni.served-work", 4)
    /// EMBEDDINGS ASKED FOR IN BULK HAVE A QUEUE OF THEIR OWN. A call can bring 2,048 texts, and an
    /// ingest script with four in flight held every place on the other: a search, a `read_file` or a
    /// linked Mac waited there for as long as those took, before its turn on the GPU, where it does
    /// go first, came into it. Two, so one call is prepared while the other has the GPU.
    static let bulk = make("omni.served-bulk", 2)

    private static func make(_ name: String, _ width: Int) -> OperationQueue {
        let q = OperationQueue()
        q.name = name
        q.maxConcurrentOperationCount = width
        q.qualityOfService = .userInitiated
        return q
    }

    static func run<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { c in queue.addOperation { c.resume(returning: work()) } }
    }

    /// `bytes`: the request's body. A question or a few texts go with the searches, or one line to embed
    /// would wait for two calls of 2,048. `ServedClient.current` is the caller there too, whom long
    /// work asks after (embedBatch).
    static func runEmbeddings<T: Sendable>(_ bytes: Int, _ work: @escaping @Sendable () -> T) async -> T {
        let client = ServedClient.current
        return await withCheckedContinuation { c in
            (bytes > 32_768 ? bulk : queue).addOperation { c.resume(returning: ServedClient.$current.withValue(client) { work() }) }
        }
    }

    static func run<T: Sendable>(_ work: @escaping @Sendable () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { c in queue.addOperation { c.resume(with: Result { try work() }) } }
    }
}

/// A decoded JSON request (`[String: Any]` and its id) carried onto the served work queue. Read-only
/// once parsed, so handing it to the one thread that runs the tool is safe; the type system cannot
/// see that through `Any`.
struct ReadOnlyRequest: @unchecked Sendable {
    let id: Any
    let args: [String: Any]
}

/// The only seam between the HTTP serving layer and the engine/store. Adapters call
/// these three members; nothing else in Serving touches OmniKit directly.
protocol ServingBackend: Sendable {
    var dim: Int { get }
    var modelName: String { get }
    /// Embed a batch of texts. `query == true` routes through the high-priority query
    /// path; otherwise the low-priority passage (indexing) path. Output order matches input.
    func embedBatch(_ texts: [String], query: Bool) -> [[Float]]
    /// Semantic search: embeds `query` at high priority and scores against the store.
    func search(_ query: String, topK: Int, filter: SearchFilter, surface: ServedSurface) -> [SearchHit]
    /// The same search, and the query's vector, so a caller that goes on to pick passages does not
    /// embed the query a second time.
    func searchReturningVector(_ query: String, topK: Int, filter: SearchFilter, surface: ServedSurface) -> ([SearchHit], [Float])
    /// The files a filter keeps, newest first, with no query: what a search answers when it is
    /// given a time range alone. Nothing is embedded, and it is not recorded as a search.
    func list(filter: SearchFilter, topK: Int) -> [SearchHit]
    /// How many screenshots Omni took in the filter's range that `list` left out (it lists them only
    /// when their folder is named), up to `cap`.
    func shotsLeftOut(filter: SearchFilter, cap: Int) -> Int
    /// The best of a file's other chunks for the query at `locator`, among its `among` best: a
    /// picture's text ("Text") when its picture won, a page's words when that page's picture won.
    func textChunk(of path: String, vector: [Float], besides chunk: Int, at locator: String, among: Int) -> ChunkHit?
    /// For each hit, the part of its chunk that matches `query`, at most `width` characters: the
    /// whole chunk when it fits, else its best window (PassageWindow). nil where there is no text to
    /// recover (media, a file changed since it was indexed) - the caller shows the stored snippet.
    /// `waits`: whether a document whose words must be drawn first (Numbers) is read now, as
    /// `search_inline` does for the files it was given, or behind this request, as `search` does.
    /// `pinned`: the hits that keep to the page their locator names (PassageRecovery.passages).
    func passages(for hits: [(path: String, chunk: Int, locator: String)], query: String, vector: [Float]?, width: Int, waits: Bool,
                  pinned: Set<Int>) -> [Passage?]
    /// Rank passages WITHIN an explicit set of files/folders. Embeds `query` (high priority)
    /// and scores against the already-indexed chunk vectors of those paths only. `tooBroad`: the
    /// scope holds more passages than one call ranks, and nothing was ranked.
    func searchInline(_ query: String, paths: [String], topK: Int, surface: ServedSurface) -> (hits: [InlineChunkHit], tooBroad: Bool)
    /// Where `phrase` occurs, exactly, in the text of the indexed files those paths name - the same
    /// scope as `searchInline` - with the first `keep` places and every match counted.
    func findPhrase(_ phrase: String, paths: [String], keep: Int) -> PhraseHits
    /// Index status for an explicit set of absolute file paths: which are indexed, as what kind,
    /// at which stored (modified, size) signature, with how many chunks. Read-only SQLite
    /// metadata lookups; never touches the engine or the vector data.
    func fileStatus(paths: [String]) -> [String: FileIndexStatus]
    /// Content-identity keys (dedup sidecar) for the given paths, with the sidecar's modified
    /// stamp so callers can apply the lockstep staleness rule. Same key = byte-identical content.
    func contentKeys(paths: [String]) -> [String: (key: String, modified: Double)]
    /// Mean-pooled unit vectors per path - what duplicate grouping compares. Optional on the
    /// protocol so a stub backend need not synthesize embeddings.
    func pooledVectors(paths: [String]) -> [String: [Float]]
    /// Tags already generated at index time for the given paths. Read-only, no GPU. A key is
    /// present only for indexed MEDIA rows; an empty array means indexed media with no tags yet.
    func storedTags(paths: [String]) -> [String: [String]]
    /// Whether on-demand tagging can run right now: vision loaded AND a tagger attached (the label
    /// cache is built asynchronously after launch, and the user can switch tagging off entirely).
    var canTag: Bool { get }
    /// Compute tags for already-decoded images, WITHOUT folding them into the corpus prior.
    /// `crops[i]` carries image i's CWR crops for HQ refinement (empty = base quality).
    /// Returns one tag list per input, input order preserved; nil when tagging is unavailable.
    func tagImages(_ raws: [OmniVisionPreprocess.RawPatches],
                   crops: [[OmniVisionPreprocess.RawPatches]], topK: Int) -> [[String]]?
}

/// Wraps OmniEngine + VectorStore. @unchecked Sendable is justified: every member it
/// touches is documented thread-safe (engine via its NSCondition run() gate, store via
/// its serial DispatchQueue), and this struct adds no mutable state of its own. It is
/// called directly from the connection's detached Task (off the main actor). The engine's
/// gate yields passage work to queries, so serving never deadlocks with indexing and
/// introduces no new locks.
struct EngineServingBackend: ServingBackend, @unchecked Sendable {
    /// The relevance floor served results must clear, in text-score units. Same default and same
    /// per-kind scaling as the window, so an agent and a human asking one question see one answer.
    /// OFF, for the reason recorded on AppModel.defaultMinScore: a floor high enough to trim
    /// anything also empties ordinary queries. A caller that wants one passes `min_score`.
    /// Mirrors the window's Relevance choice, so one floor governs both surfaces. Seeded from
    /// AppModel.defaultMinScore and kept in step by its didSet; an explicit `min_score` in a
    /// request still wins over it.
    nonisolated(unsafe) static var minScore = 0.0   // AppModel.defaultMinScore (main-actor isolated)

    let engine: OmniEngine
    let store: VectorStore
    let modelName: String
    /// Recovers chunk text for `passages`; nil until the indexer exists.
    var passageRecovery: PassageRecovery? = nil
    /// Called with the query text of every served search. Set by ServingController; it hops to the
    /// main actor itself, because this type is called from a connection's detached Task.
    ///
    /// Hooked HERE rather than in the adapters because every route that runs a search - /v1/search
    /// and the MCP search tool alike - converges on `search` below. An adapter-level hook would
    /// have to be added again for each new provider, and forgotten once.
    var onSearch: (@Sendable (String, ServedSurface) -> Void)? = nil

    /// Queries embedded for a client go in groups of this size, one forward pass each, ahead of
    /// indexing. Passages go the indexer's way (OmniEngine.embedBulk): by length and 8 wide they are
    /// a third faster than 48 as they came, and a search beside them waits 20 ms and not 363
    /// (v5.1 Small, `omni-verify servedembed`).
    private let groupCap = 48

    var dim: Int { engine.dim }

    func embedBatch(_ texts: [String], query: Bool) -> [[Float]] {
        guard !texts.isEmpty else { return [] }
        // For a caller that left, the rest stays empty: nobody reads the answer. Only a long call is
        // watched, because a watched one gives up its kept-alive connection (HTTPServer).
        let client = texts.count > 96 ? ServedClient.current : nil
        client?.watch()
        guard query else { return engine.embedBulk(texts, isCancelled: { client?.hasLeft == true }) }
        var out: [[Float]] = []
        out.reserveCapacity(texts.count)
        var i = 0
        while i < texts.count {
            let end = min(i + groupCap, texts.count)
            if client?.hasLeft == true { out += Array(repeating: [], count: texts.count - i); break }
            out.append(contentsOf: engine.embedTextBatch(Array(texts[i..<end]), as: .query))
            i = end
        }
        return out
    }

    func search(_ query: String, topK: Int, filter: SearchFilter, surface: ServedSurface) -> [SearchHit] {
        searchReturningVector(query, topK: topK, filter: filter, surface: surface).0
    }

    func searchReturningVector(_ query: String, topK: Int, filter: SearchFilter, surface: ServedSurface) -> ([SearchHit], [Float]) {
        let vec = engine.embedQuery(query)
        onSearch?(query, surface)
        // The clipboard history is the user's alone: no served surface returns it.
        var filter = filter
        filter.excludeFolders.append(AppModel.clipboardDirectory.path)
        let hits = store.search(vec, filter: filter, topK: topK, textQuery: query)
        // The SAME cut the window applies, so an agent and a human asking one question see one
        // answer. Per kind, because the score scale is per kind - see VectorStore.relevanceFloor.
        let floor = filter.minScore ?? Self.minScore
        guard floor > 0 else { return (hits, vec) }
        return (hits.filter { Double($0.score) / $0.lift >= VectorStore.relevanceFloor($0, base: floor) }, vec)
    }

    func list(filter: SearchFilter, topK: Int) -> [SearchHit] { Self.list(store, filter: filter, topK: topK) }

    func shotsLeftOut(filter: SearchFilter, cap: Int) -> Int {
        let shots = AppModel.screenshotsDirectory.path
        guard !filter.folderPrefixes.contains(where: { $0 == shots || $0.hasPrefix(shots + "/") }) else { return 0 }
        var f = filter
        f.folderPrefix = shots
        f.excludeFolders.removeAll { $0 == shots }
        return store.listMatching(filter: f, topK: cap).count
    }

    func textChunk(of path: String, vector: [Float], besides chunk: Int, at locator: String, among: Int) -> ChunkHit? {
        // A picture's text rows are located "Text" (Indexer.extraChunks); its picture rows are not.
        // A document's page has one picture row, the one that won, so its other rows there are words.
        store.rankChunks(vector, path: path, topK: among).first { $0.chunkIndex != chunk && $0.locator == locator && !$0.snippet.isEmpty }
    }

    /// The files last modified in the filter's range. One for this Mac's surfaces and for a linked
    /// Mac that asks (LinkResponder).
    static func list(_ store: VectorStore, filter: SearchFilter, topK: Int) -> [SearchHit] {
        var filter = filter
        filter.excludeFolders.append(AppModel.clipboardDirectory.path)
        // A SCREENSHOT IS DATED AT THE MOMENT IT SHOWS, so every one Omni took in a range is a
        // file modified in it, and a list of what changed then would be mostly pictures of the
        // screen. Left out unless the caller names their folder.
        let shots = AppModel.screenshotsDirectory.path
        if !filter.folderPrefixes.contains(where: { $0 == shots || $0.hasPrefix(shots + "/") }) {
            filter.excludeFolders.append(shots)
        }
        // The window's own listing (a filter with an empty search box): one row a file, newest first.
        return store.listMatching(filter: filter, topK: topK)
    }

    func passages(for hits: [(path: String, chunk: Int, locator: String)], query: String, vector: [Float]?, width: Int, waits: Bool,
                  pinned: Set<Int>) -> [Passage?] {
        guard let recovery = passageRecovery, width > 0, !hits.isEmpty else { return hits.map { _ in nil } }
        let t0 = omniPerfEnabled ? Date() : nil
        let q = vector ?? engine.embedQuery(query)
        var windows = 0
        let out = recovery.passages(hits, query: q, width: width, budgetMs: PassageRecovery.servedBudgetMs, shed: true, drawnLater: !waits, pinned: pinned) { ws in
            windows += ws.count
            var vecs: [[Float]] = []
            var i = 0
            while i < ws.count {   // a forward per group, as embedBatch groups a client's batch
                let end = min(i + groupCap, ws.count)
                vecs += engine.embedPassages(Array(ws[i ..< end]), waiting: true)
                i = end
            }
            return vecs
        }
        if let t0 {
            omniPerfLog(String(format: "passages hits=%d shown=%d windows=%d total=%.0fms",
                               hits.count, out.compactMap { $0 }.count, windows, -t0.timeIntervalSinceNow * 1000))
        }
        return out
    }

    /// A FOLDER IS READ AT MOST THIS FAR: each file's text is read for the phrase, so a scope of
    /// thousands of files would hold the served queue for seconds. The answer says how far it got.
    static let maxPhraseFiles = 400

    func findPhrase(_ phrase: String, paths: [String], keep: Int) -> PhraseHits {
        // A screenshot Omni took keeps no text to read the phrase in (its words are indexed for
        // search, a few lines a chunk): counted and named, never counted against the cap.
        let all = store.indexedFiles(under: paths, excluding: AppModel.unsharedFolders).sorted()
        let files = all.filter { !ScreenShots.isShotPath($0) }
        let settings = passageRecovery?.currentSettings ?? IndexSettings()
        let searched = Array(files.prefix(Self.maxPhraseFiles))
        // By file, in parallel (each opens its own document); merged in path order.
        let found = UnsafeMutableBufferPointer<TextSlice.Found>.allocate(capacity: max(1, searched.count))
        defer { found.deallocate() }
        DispatchQueue.concurrentPerform(iterations: searched.count) { i in
            (found.baseAddress! + i).initialize(to: TextSlice.find(phrase, path: searched[i], keep: keep, settings: settings))
        }
        var out = PhraseHits(filesInScope: files.count)
        out.shots = all.count - files.count
        for i in searched.indices {
            switch found[i] {
            case .matches(let ms, let total, let partial):
                out.filesSearched += 1
                if total > 0 { out.filesWithMatches += 1; out.total += total }
                for m in ms where out.places.count < keep { out.places.append((searched[i], m.locator, m.context)) }
                if partial { out.partial.append(searched[i]) }
            case .scanned: out.scans += 1
            case .media, .unreadable: out.skipped += 1
            }
        }
        if !searched.isEmpty { found.baseAddress!.deinitialize(count: searched.count) }
        return out
    }

    /// RECORDED TOO. Ranking passages within named files is a search the user did not type, which
    /// is the whole of what the history switch covers - it was simply the one route that never
    /// called back, so an agent reading inside files left no trace in the sidebar at all.
    func searchInline(_ query: String, paths: [String], topK: Int, surface: ServedSurface) -> (hits: [InlineChunkHit], tooBroad: Bool) {
        let vec = engine.embedQuery(query)
        onSearch?(query, surface)
        // The clipboard history is under the home folder, so a scope of `~` covers it: held back
        // here as `search` holds it back, whatever the scope names.
        return store.rankChunksInScope(vec, paths: paths, excluding: AppModel.unsharedFolders, topK: topK)
    }

    /// NO SERVED SURFACE ANSWERS FOR THE CLIPBOARD HISTORY, by any route. `search` and `read_file`
    /// held it back; the tools that take paths answered for whatever path they were given, so a
    /// clip's kind, size, tags and content key were one `file_status` away. Every by-path read
    /// goes through this.
    private static func served(_ paths: [String]) -> [String] {
        paths.contains(where: AppModel.isUnshared) ? paths.filter { !AppModel.isUnshared($0) } : paths
    }

    func fileStatus(paths: [String]) -> [String: FileIndexStatus] {
        store.fileStatus(paths: Self.served(paths))
    }

    func contentKeys(paths: [String]) -> [String: (key: String, modified: Double)] {
        store.contentKeys(paths: Self.served(paths))
    }

    func pooledVectors(paths: [String]) -> [String: [Float]] {
        store.pooledVectors(paths: Self.served(paths))
    }

    func storedTags(paths: [String]) -> [String: [String]] {
        store.storedTags(paths: Self.served(paths))
    }

    var canTag: Bool { engine.supportsImages && engine.tagger != nil }

    func tagImages(_ raws: [OmniVisionPreprocess.RawPatches],
                   crops: [[OmniVisionPreprocess.RawPatches]], topK: Int) -> [[String]]? {
        // Read the tagger ONCE into a local: the property can change identity mid-request when the
        // user switches model or toggles tagging off (AppModel.ensureTagger), and the score rows
        // must be finalized against the very matrix that produced them.
        guard !raws.isEmpty, let tagger = engine.tagger else { return nil }
        guard let scores = engine.embedImagesTagScores(raws, tagger: tagger) else { return nil }
        guard scores.count == raws.count else { return nil }

        // HQ refinement: score every crop of the batch, then reduce each image's rows to its
        // per-label max. Same geometry and same reduction the indexer's HQ path uses, so a tag
        // computed here matches the tag the index would store for that image.
        let v = tagger.labels.count
        var cropMax = [[Float]?](repeating: nil, count: raws.count)
        let flat = crops.flatMap { $0 }
        if !flat.isEmpty, let cropScores = engine.embedImagesTagScores(flat, tagger: tagger) {
            var off = 0
            for i in 0 ..< raws.count where i < crops.count && !crops[i].isEmpty {
                let count = crops[i].count
                defer { off += count }
                guard off + count <= cropScores.count else { continue }
                cropMax[i] = OmniTagger.cropMaxRow(cropScores[off ..< off + count], labelCount: v)
            }
        }
        // accumulatePrior: false - see OmniTagger.finalize. Serving must never fold a caller's
        // image into the user's corpus prior, which freezes permanently after 64 images.
        return scores.enumerated().map {
            tagger.finalize($0.element, cropMax: cropMax[$0.offset], topK: topK, accumulatePrior: false)
        }
    }
}

// MARK: - Duplicate grouping for served results

extension ServingBackend {
    /// Group a served result page exactly as the app's UI does - same ResultGrouping, same
    /// thresholds and guards - so an agent and a human looking at the same query see the same
    /// notion of "these are the same file". Grouping is post-hoc here too: the search itself is
    /// untouched, and `flat` is returned in rank order with each representative first.
    ///
    /// Returns the representatives plus, per representative, the copies it stands for. Callers
    /// that pass `enabled: false` get every hit back as its own group, which is the pre-grouping
    /// behaviour byte-for-byte.
    func groupedResults(_ hits: [SearchHit], enabled: Bool, limit: Int) -> [ResultGroup] {
        guard enabled, hits.count > 1 else {
            return Array(hits.prefix(limit)).map { ResultGroup(members: [$0], reason: .single) }
        }
        let paths = hits.map(\.path)
        let groups = ResultGrouping.group(hits: hits,
                                          vectors: pooledVectors(paths: paths),
                                          contentKeys: contentKeys(paths: paths),
                                          nearEnabled: true)
        return Array(groups.prefix(limit))
    }
}

/// `findPhrase`'s answer: the first places a phrase occurs and how many there are in all.
struct PhraseHits {
    var places: [(path: String, locator: String, context: String)] = []
    var total = 0
    var filesWithMatches = 0
    var filesSearched = 0
    var filesInScope = 0
    /// Scanned PDFs: their text is OCR, not something the index read from the file.
    var scans = 0
    /// Screenshots Omni took in scope, not searched.
    var shots = 0
    var skipped = 0
    /// Files searched only as far as `TextSlice.find`'s byte limit.
    var partial: [String] = []
}
