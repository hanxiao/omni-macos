import Foundation
import MLX

/// What an indexer works through while something else is measured: files of every kind in turn, as a new library brings
/// them, in cycles that hold the same mix on every Mac. A slow Mac gets through fewer cycles in the same minute, never
/// through another mix, so a search waits behind the same kinds of work everywhere.
///
/// Every file reaches the encoder: each cycle is files the store has never held, copied under names of their own before
/// its clock starts, and the arms a load runs in turn off reuse by content. A file indexed again under its old name
/// keeps the vector of pixels that did not change, whatever is turned off, and the load was text alone from its ninth
/// cycle on.
final class IndexLoad: @unchecked Sendable {
    struct Mix: Sendable {
        var text = 16, images = 4, audio = 1, video = 1
        static let every = Mix()
        static let stills = Mix(audio: 0, video: 0)
        static let notes = Mix(text: 32, images: 0, audio: 0, video: 0)
    }
    private let dir: URL
    private let cycles: [[URL]]
    private let lock = NSLock()
    private var next = 0
    private var whole = (files: 0, seconds: 0.0)
    private var stopping = false
    private let done = DispatchSemaphore(value: 0)
    private var indexer: Indexer?

    init(_ ctx: PaperContext, _ corpus: PaperCorpus, named name: String, mix: Mix) throws {
        var dir = try ctx.fs.scratch(named: name)
        if let rp = realpath(dir.path, nil) { dir = URL(fileURLWithPath: String(cString: rp), isDirectory: true); free(rp) }
        self.dir = dir
        let spec = corpus.spec
        func some(_ n: Int, _ of: Int, _ c: Int, _ url: (Int) -> URL) -> [URL] { of > 0 ? (0 ..< n).map { url((c * n + $0) % of) } : [] }
        cycles = (0 ..< 24).map { c in
            some(mix.text, spec.textFiles, c, corpus.textFileURL) + some(mix.images, spec.images, c, corpus.imageURL)
                + some(mix.audio, spec.audioClips, c, corpus.audioURL) + some(mix.video, spec.videoClips, c, corpus.videoURL)
        }
    }

    /// Copies of `files` in a folder of their own inside `dir`: new files to an index, clones to the disk.
    static func copies(_ files: [URL], in dir: URL, named name: String) throws -> [String] {
        let to = dir.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: to, withIntermediateDirectories: true)
        return try files.enumerated().map { i, url in
            let dst = to.appendingPathComponent("\(i)-" + url.lastPathComponent)
            try FileManager.default.copyItem(at: url, to: dst)
            return dst.path
        }
    }

    /// Index cycle after cycle into `store` until `stop`.
    func start(_ store: VectorStore, _ engine: OmniEngine) {
        let indexer = Indexer(store: store, embedder: engine)
        lock.withLock { self.indexer = indexer; stopping = false; whole = (0, 0) }
        DispatchQueue.global(qos: .utility).async { [self] in
            while !lock.withLock({ stopping }) {
                let n = lock.withLock { () -> Int in defer { next += 1 }; return next }
                guard let paths = try? Self.copies(cycles[n % cycles.count], in: dir, named: "\(n)") else { break }
                let t = Date()
                indexer.update(paths: paths, settings: .profiling, force: true)
                let s = -t.timeIntervalSinceNow
                lock.withLock { if !stopping { whole.files += paths.count; whole.seconds += s } }
            }
            done.signal()
        }
    }

    /// Ended at once. What it indexed: the files of the cycles it finished, over the time those took. A cycle cut short
    /// counts for neither, or the rate of a slow Mac would depend on where the stop fell.
    func stop() -> (files: Int, seconds: Double) {
        let indexer = lock.withLock { stopping = true; return self.indexer }
        indexer?.cancel(); done.wait(); indexer?.resetCancelled()
        return lock.withLock { self.indexer = nil; return whole }
    }
}

private final class WaitedSlot<T>: @unchecked Sendable { var value: T?; var failure: (any Error)? }

extension BenchCases {
    /// `body`'s result, waited for on this thread: the suite is synchronous and loading an engine is not.
    static func waited<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let slot = WaitedSlot<T>(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do { slot.value = try await body() } catch { slot.failure = error }
            done.signal()
        }
        done.wait()
        if let failure = slot.failure { throw failure }
        return slot.value!
    }

    // MARK: - Indexing pictures, sound and video

    /// A first pass over a folder of each kind, as `index_text` is over text: decode, tower, backbone, tags and the
    /// store's write, batched as the app batches them. Pictures by the second, sound and video as seconds of it indexed
    /// in one second. Repeated on a new index while it is quick, for the median.
    static let mediaBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let corpus = try PaperCasesCompute.corpus(ctx)
        let kinds: [(String, URL, Double, PaperUnit, Bool)] = [
            ("images", corpus.imagesRoot, Double(corpus.spec.images), .imagesPerSecond, ctx.engine.supportsImages),
            ("audio", corpus.audioRoot, Double((0 ..< corpus.spec.audioClips).map(PaperCorpus.audioSeconds).reduce(0, +)), .speedup, ctx.engine.supportsAudio),
            ("video", corpus.videoRoot, Double((0 ..< corpus.spec.videoClips).map(PaperCorpus.videoSeconds).reduce(0, +)), .speedup, ctx.engine.supportsImages),
        ]
        let passes = ctx.params.int("passes")
        for (kind, root, amount, unit, able) in kinds {
            guard able else { out.facts.append(PaperFact("\(kind)_status", "its part of the model is not here")); continue }
            var rates: [Double] = []
            let box = ctx.box(1.0 / Double(kinds.count))
            for i in 0 ... passes {
                try ctx.checkCancel()
                guard box.more(i, of: passes + 1, atLeast: 2, "\(kind)_passes") else { break }
                let name = "media-\(kind).sqlite"
                let store = try ctx.fs.store(named: name)
                defer { ctx.fs.discard(store, named: name) }
                let pass = try PaperCasesCompute.runIndexPass(indexer: Indexer(store: store, embedder: ctx.engine), root: root,
                                                              settings: .profiling, force: true, label: kind, ctx: ctx)
                // The first pass wakes the tower and its kernels and is not timed.
                if i > 0, pass.wallSeconds > 0 { rates.append(amount / pass.wallSeconds) }
                if i == 0 { out.facts.append(PaperFact("\(kind)_files", pass.progress.embedded)) }
            }
            out.metrics.append(PaperMetric(kind, runs: rates, unit: unit, aggregate: .median))
        }
        return out
    }

    // MARK: - The GPU and the Neural Engine

    /// Everything one run says about where the encoder runs: the same work on the GPU and with the encoder on the Neural
    /// Engine and every scan on the CPU, arm after arm in each round. How fast text and pictures are indexed, what a
    /// million tokens cost in energy, how long a search waits beside the indexer, and what another app that draws sixty
    /// frames a second notices.
    ///
    /// On a second engine: the app's own keeps its towers and its place, and the Neural Engine's programs are compiled as
    /// this case first needs them, not all of them ahead. A Mac without them (macOS 14, Intel) measures the GPU's half.
    static let acceleratorsBody: PaperCaseBody = { ctx in
        var out = PaperCaseOutput()
        let built = try bigStore(ctx)
        let corpus = try PaperCasesCompute.corpus(ctx)
        let p = ctx.params, topK = p.int("top_k")
        let stillOff = OmniCompute.offGPU
        defer { OmniCompute.offGPU = stillOff }

        var neural: OmniEngine?
        if ctx.engine.neuralEngineAvailable {
            ctx.progress("loading the model for the ANE")
            let dir = ctx.engine.modelDir
            let own = try waited { try await OmniEngine.loadValidated(modelDir: dir, keepAudio: false, validateMedia: false) }
            own.tagger = ctx.engine.tagger
            let t = Date()
            if own.setComputeUnit(.neuralEngine, cache: try ctx.fs.scratch(named: "ane"), compileAhead: false, isCancelled: ctx.cancelled) {
                neural = own
            } else {
                try ctx.checkCancel()
                out.facts.append(PaperFact("ne_status", "its programs could not be made"))
            }
            OmniCompute.offGPU = false
            out.facts.append(PaperFact("ne_programs_s", String(format: "%.1f", -t.timeIntervalSinceNow)))
        } else {
            out.facts.append(PaperFact("ne_status", "not on this Mac"))
        }
        defer { if let neural { _ = neural.setComputeUnit(.gpu, cache: ctx.fs.scratchDir) } }
        let arms = neural == nil ? ["gpu"] : ["gpu", "ne"]
        out.arms = arms

        func on<T>(_ arm: String, _ body: (OmniEngine) throws -> T) throws -> T {
            try ctx.checkCancel()
            OmniCompute.offGPU = arm == "ne"
            defer { OmniCompute.offGPU = false }
            return try ctx.withArm(arm) { try body(arm == "ne" ? neural! : ctx.engine) }
        }

        // A tree of its own: some of the notes, all of the pictures.
        let notes = try ctx.fs.scratch(named: "accel-notes")
        for i in 0 ..< Swift.min(p.int("text_files"), corpus.spec.textFiles) {
            try FileManager.default.copyItem(at: corpus.textFileURL(i), to: notes.appendingPathComponent("n\(i).md"))
        }
        func pass(_ arm: String, _ root: URL, _ settings: IndexSettings, _ label: String) throws -> PaperCasesCompute.PaperIndexPass {
            try on(arm) { engine in
                let name = "accel-\(arm).sqlite"
                let store = try ctx.fs.store(named: name)
                defer { ctx.fs.discard(store, named: name) }
                return try PaperCasesCompute.runIndexPass(indexer: Indexer(store: store, embedder: engine), root: root, settings: settings,
                                                          force: true, label: label, ctx: ctx, engine: engine)
            }
        }

        // ONCE UNTIMED: every program an arm needs compiled (the Neural Engine), every kernel and clock awake (the GPU).
        for arm in arms {
            let t = Date()
            ctx.progress(arm == "ne" ? "compiling for the ANE, once" : "warming up")
            _ = try pass(arm, notes, .paper, "warm-up")
            _ = try pass(arm, corpus.imagesRoot, .profiling, "warm-up")
            try on(arm) { e in for q in queryTexts { _ = encoded(q, e) } }
            out.facts.append(PaperFact("\(arm)_warmup_s", String(format: "%.1f", -t.timeIntervalSinceNow), arm: arm))
        }

        // INDEXING. A pass over each tree on a new index, the arms by turns.
        var rate: [String: [Double]] = [:], images: [String: [Double]] = [:], ownGPU: [String: [Double]] = [:]
        for round in 0 ..< p.int("rounds") {
            for k in 0 ..< arms.count {
                let arm = arms[(k + round) % arms.count]
                ctx.progress("round \(round + 1): indexing on the \(arm == "ne" ? "ANE" : "GPU")")
                let g0 = SystemProbe.gpuClientTimes()
                let text = try pass(arm, notes, .paper, "text")
                let g1 = SystemProbe.gpuClientTimes()
                rate[arm, default: []].append(Double(text.tokens) / text.wallSeconds)
                if !g1.isEmpty { ownGPU[arm, default: []].append(100 * Double(SystemProbe.gpuTimeSplit(from: g0, to: g1).ownNs) / (text.wallSeconds * 1e9)) }
                let pics = try pass(arm, corpus.imagesRoot, .profiling, "images")
                images[arm, default: []].append(Double(corpus.spec.images) / pics.wallSeconds)
            }
        }
        for arm in arms {
            out.metrics.append(PaperMetric("\(arm).index_text", runs: rate[arm] ?? [], unit: .tokensPerSecond, aggregate: .median, arm: arm))
            out.metrics.append(PaperMetric("\(arm).index_images", runs: images[arm] ?? [], unit: .imagesPerSecond, aggregate: .median, arm: arm))
            if let g = ownGPU[arm] {
                out.metrics.append(PaperMetric("\(arm).own_gpu", runs: g, unit: .percent, aggregate: .median, arm: arm, note: "Omni's own time on the GPU, of the text pass"))
            }
        }

        // WHAT IT DRAWS. Text indexed without a pause for as long as the Mac's power controller, which answers once a
        // second, needs to settle and be read, with the Mac at rest before and after: what the rest of it draws moves.
        if let power = PowerProbe() {
            func middle(_ v: [Double]) -> Double { let s = v.sorted(); return s.isEmpty ? 0 : s[s.count / 2] }
            var added: [String: [Double]] = [:], perToken: [String: [Double]] = [:], rests: [Double] = []
            func rest() throws -> Double {
                try ctx.checkCancel()
                Thread.sleep(forTimeInterval: 2)
                let w = middle(power.sample(p.double("rest_seconds")) { !ctx.isCancelled })
                rests.append(w)
                return w
            }
            var before = try rest()
            for round in 0 ..< p.int("power_rounds") {
                for k in 0 ..< arms.count {
                    let arm = arms[(k + round) % arms.count]
                    ctx.progress("the power of indexing on the \(arm == "ne" ? "ANE" : "GPU")")
                    let (watts, tokens) = try on(arm) { engine -> (Double, Double) in
                        let name = "accel-power.sqlite"
                        let store = try ctx.fs.store(named: name)
                        defer { ctx.fs.discard(store, named: name) }
                        let load = try IndexLoad(ctx, corpus, named: "accel-power", mix: .notes)
                        load.start(store, engine)
                        defer { _ = load.stop() }
                        Thread.sleep(forTimeInterval: 3)
                        let t0 = Date(), n0 = engine.tokensProcessed
                        let w = middle(power.sample(p.double("power_seconds")) { !ctx.isCancelled })
                        return (w, Double(engine.tokensProcessed - n0) / -t0.timeIntervalSinceNow)
                    }
                    let after = try rest()
                    let own = Swift.max(0, watts - (before + after) / 2)
                    added[arm, default: []].append(own)
                    if tokens > 0 { perToken[arm, default: []].append(own / tokens * 1e6 / 1000) }
                    before = after
                }
            }
            out.metrics.append(PaperMetric("rest.power", runs: rests, unit: .watts, aggregate: .median, note: "the whole Mac, Omni at rest"))
            for arm in arms {
                out.metrics.append(PaperMetric("\(arm).power", runs: added[arm] ?? [], unit: .watts, aggregate: .mean, arm: arm,
                                               note: "the whole Mac while text is indexed, less at rest"))
                out.metrics.append(PaperMetric("\(arm).energy_per_mtok", runs: perToken[arm] ?? [], unit: .kilojoules, aggregate: .mean, arm: arm))
            }
        } else {
            out.facts.append(PaperFact("power_status", "this Mac's power controller did not answer"))
        }

        // A SEARCH BESIDE THE INDEXER, announced as one typed is. Notes and pictures, on both.
        for arm in arms {
            try on(arm) { engine in
                let name = "accel-load.sqlite"
                try ctx.fs.clone(named: built.name, as: name)
                let store = try ctx.fs.store(named: name)
                defer { ctx.fs.discard(store, named: name) }
                warm(store, ctx, name)
                for i in 0 ..< 4 { _ = store.search(encoded(queryTexts[i], engine), topK: topK, markActive: true) }
                let load = try IndexLoad(ctx, corpus, named: "accel-load", mix: .stills)
                load.start(store, engine)
                defer { _ = load.stop() }
                var waits: [Double] = []
                let box = ctx.box(0.25)
                for i in 0 ..< p.int("searches") {
                    try ctx.checkCancel()
                    guard box.more(i, of: p.int("searches"), atLeast: 100, "\(arm)_searches") else { break }
                    engine.noteInteractive()
                    Thread.sleep(forTimeInterval: p.double("debounce_s"))
                    waits.append(timeMs { _ = store.search(encoded(queryTexts[i % queryTexts.count], engine), topK: topK, markActive: true) })
                    if i % 20 == 0 { ctx.progress("searching beside the indexer on the \(arm == "ne" ? "ANE" : "GPU"), \(i + 1)") }
                }
                engine.endInteractive()
                out.metrics += PaperMetric.distribution("loaded", samples: waits, unit: .milliseconds, arm: arm)
            }
        }

        // ANOTHER APP THAT DRAWS: a fixed piece of GPU work sixty times a second, sized on this Mac to a quarter of a
        // frame when it has the GPU to itself. A frame past its sixtieth of a second is one its user sees missing.
        guard let app = GPUApp(hz: p.int("frame_hz")) else { out.note = "no Metal device for the other app's load"; return out }
        let sized = app.calibrate(targetMs: 1000 * app.period * p.double("busy_fraction"))
        out.facts.append(PaperFact("app_frame_alone_calibrated_ms", String(format: "%.2f", sized.ms)))
        var frames: [String: [Double]] = [:], beside: [String: (files: Int, seconds: Double)] = [:]
        let phases = ["alone"] + arms
        let seconds = p.double("phase_seconds")
        for round in 0 ..< p.int("rounds") {
            for k in 0 ..< phases.count {
                let phase = phases[(k + round) % phases.count]
                try ctx.checkCancel()
                ctx.progress("another app drawing, " + (phase == "alone" ? "alone" : "beside indexing on the " + (phase == "ne" ? "ANE" : "GPU")))
                guard phase != "alone" else {
                    app.start()
                    Thread.sleep(forTimeInterval: seconds)
                    frames["alone", default: []] += app.stop()
                    continue
                }
                try on(phase) { engine in
                    let name = "accel-app.sqlite"
                    let store = try ctx.fs.store(named: name)
                    defer { ctx.fs.discard(store, named: name) }
                    let load = try IndexLoad(ctx, corpus, named: "accel-app", mix: .stills)
                    load.start(store, engine)
                    Thread.sleep(forTimeInterval: 0.5)      // into its stride first
                    app.start()
                    let end = Date().addingTimeInterval(seconds)
                    while Date() < end, !ctx.isCancelled { Thread.sleep(forTimeInterval: 0.05) }
                    frames[phase, default: []] += app.stop()
                    let did = load.stop(), prior = beside[phase] ?? (0, 0)
                    beside[phase] = (prior.files + did.files, prior.seconds + did.seconds)
                }
            }
        }
        let periodMs = 1000 * app.period
        for phase in phases {
            guard let f = frames[phase], !f.isEmpty else { continue }
            out.metrics += PaperMetric.distribution("\(phase).frame", samples: f, unit: .milliseconds, note: "the other app's frame, commit to completion")
            out.metrics.append(PaperMetric("\(phase).missed", runs: [100 * Double(f.filter { $0 > periodMs }.count) / Double(f.count)],
                                           unit: .percent, aggregate: .single, note: "frames longer than a sixtieth of a second"))
        }
        for (arm, did) in beside where did.seconds > 0 {
            out.metrics.append(PaperMetric("\(arm).rate_beside_app", runs: [Double(did.files) / did.seconds], unit: .filesPerSecond, aggregate: .single, arm: arm))
        }
        return out
    }
}
