import Foundation

// The twelve cases, as data.
//
// Ids, budgets, arms, sizes and RAM tiers live here and nowhere else, so "what does this suite
// measure and how big is it" is one file rather than twelve function bodies. The measurement code
// reads its sizes back out of `PaperContext.params`; nothing is hard-coded twice.
//
// Two rules shape every number below:
//
//  - UNIVERSAL means identical on every machine, so the rows merge freely. TIERED means a
//    prefix-chain ladder whose common rungs merge and whose extra rungs are extras for big
//    machines. Only scan_ladder and select are tiered, and only above their universal prefix.
//  - Every size that costs bulk memory is justified by exact arithmetic (see `scanPeakMB`), not by
//    an estimate, because the target machine is an 8 GB laptop and the failure mode is swapping,
//    which does not look like a failure - it looks like a slower design.

/// The pinned memory cap, as a class. Rows merge only within a class: OmniKit derives image-patch
/// packing, audio batch size, the decode byte gate, `scanPageGroup`, the SQLite page cache and the
/// quant-base policy from the CAP, not from physical RAM, so two machines with different caps did
/// not run the same code. Pinning 6 GB on an 8 GB machine is precisely how you wedge it.
public enum PaperCapClass: String, Sendable, Codable {
    case cap3 = "CAP-3"
    case cap6 = "CAP-6"

    public var capBytes: Int {
        switch self {
        case .cap3: 3_000_000_000
        case .cap6: 6_000_000_000
        }
    }

    /// The headroom the run applies, as the shipped app applies the user's setting. The nano model's
    /// default (AppModel.defaultHeadroomGB, 1 GB) at 16 GB and above; half of it below, where the
    /// app's own ceiling (half of physical memory) leaves less.
    public var headroomBytes: Int {
        switch self {
        case .cap3: 500_000_000
        case .cap6: 1_000_000_000
        }
    }

    public static func forMachine(memoryBytes: Int) -> PaperCapClass {
        PaperCaseCatalog.gibibytes(memoryBytes) < PaperCaseCatalog.tier16GiB ? .cap3 : .cap6
    }
}

public enum PaperCaseID: String, Sendable, Codable, CaseIterable {
    case canary, index_text, index_media, save_edit, store_build, queries
    case search_while_indexing, search_under_writes, prune_fold, scan_ladder, memory_trace, accelerators
    // The same on every Mac, or a fact about the code: run by name, on one Mac (machineIndependent).
    case coverage, index_image, tail_rows, attention, recall, recall_scale, select, compaction, delete_cost
}

/// One arm of a case: a name that appears in every key the arm produced, plus the levers it moves.
/// An arm with an empty lever set is a parameter arm (a dtype, a selection algorithm, a per-call
/// setting) rather than a global one; it still gets a name so its numbers can never be confused.
public struct PaperArm: Sendable {
    public let id: String
    public let levers: PaperLeverSet
    public init(_ id: String, _ levers: PaperLeverSet = PaperLeverSet()) {
        self.id = id; self.levers = levers
    }
}

public struct PaperCaseSpec: Sendable {
    public let id: PaperCaseID
    public let title: String
    /// The paper deliverable this case exists for, carried into the export's human summary.
    public let deliverable: String
    /// The case's TIME BOX: past it a loop of samples stops once it has what a number needs (PaperTimeBox).
    /// Not a limit on the case, which always comes to its end.
    public let budgetSeconds: Double
    public let arms: [PaperArm]
    /// Already scaled by the run's `--scale`.
    public let params: PaperParams
    /// Exact peak of the case's own bulk allocations, MB. nil where the case's peak is dominated by
    /// the model's activations rather than by anything the harness sizes, in which case no memory
    /// gate is applied (guessing a number there would be worse than not gating).
    public let arithmeticPeakMB: Double?
    public let requiresVisionTower: Bool
    /// The thermal canary runs first AND last; the runner invokes the body twice and merges.
    public let runsAtBothEnds: Bool
    /// Metric key whose first-to-last change is the thermal drift stamp.
    public let driftMetricKey: String?

    public func arm(_ id: String) -> PaperArm? { arms.first { $0.id == id } }
    /// Its share of the progress bar: the seconds it takes on the M3 Ultra.
    var weight: Double { PaperCaseCatalog.typicalSeconds[id] ?? 20 }
}

public enum PaperCaseCatalog {
    /// Suite identity and schema. Bumped deliberately; two exports that disagree never merge.
    /// v2 adds the live-corpus family (p13-p18) and the p50/p95/p99 distribution contract, so a v1
    /// export has no rows for either and must not be merged with one that does.
    /// v3 changes what is measured, not only how much of it, so a v2 export must not merge with a
    /// v3 one: the coarse tier is the shipped sign code rather than the retired 4-bit replica, the
    /// shortlist is the shipped width rather than the harness's own, reuse is three separable layers
    /// rather than one lever, and every case that touches the store records the representation it
    /// actually ran under.
    /// v4 is the Settings benchmark: every case runs on generated data (the live family is gone),
    /// and the export carries the task table.
    /// v5 corrects two of its rows: per-file reuse turns both reuse layers off in its off arm (v4
    /// left the cross-file one on and compared reuse with reuse), and shaping interleaves 400
    /// searches an arm (v4's 120 in sequence swung from +55% to -104% between two runs).
    /// v6 measures stores as a running app has them: the vector file read through after every
    /// open (a copied store is cold to the page cache, and a one-bit store's searches read from
    /// it: 50-70 ms idle against 5.7), and every search marking the store active, so upkeep yields
    /// as it does to a user typing. Deletion runs the shipped arm first; scan speedup is a row per size.
    /// v7 reads every file of a store through, not only the vector file (the hits' rows were cold:
    /// the delete row's p50 13.9 ms against 4.8 warm), and gates memory on what the kernel counts as
    /// available, so a 16 GB Mac no longer skips search under writes after the query case.
    /// v8 answers the ODI 2026 reviews and runs on 16 GB Macs: the indexer in search-while-indexing
    /// writes into the store being searched and its throughput is reported per arm; a mixed-workload
    /// memory trace against the cap; recall of the shipped point up to 8 million rows; the attention
    /// points carry their spread. The read-through no longer leaks what it reads, the run stops on
    /// paging rather than swap growth, and the memory gate uses measured peaks.
    /// v9 is measured as the app runs and checks itself: memory is the app's headroom over what is
    /// resident, following the open stores, and the memory trace is held to that promise; the run
    /// keeps the display awake, probes the clock after every case and reports a slowed case as
    /// throttled; a case that measured nothing is never "ok". Cases whose numbers are the same on
    /// every Mac (tail rows, recall at scale, compaction, deletion cost) run only when named.
    /// v10 measures beside whatever the machine is doing (Han, 2026-10-16): no idle gaps, no gate on
    /// free memory, swap or heat, no throttled exclusion; every case records the other processes'
    /// CPU and GPU, swap reads, pressure, thermal state, power and clock, and a case leaves a Mac only
    /// when its measured peak cannot fit that Mac's physical memory. Queries take the app's whole
    /// path (modality lift, filename and identifier lookup), with an identifier row and a row for a
    /// query that leans toward images; new cases time when every file is searchable against the
    /// whole pass, and what Omni and another GPU app do to each other.
    ///
    /// v11 packs the million-row store before the cases on it run (BenchCases.buildBody). Under
    /// v10 it was whatever the store's own repack timer left, which the write's speed decided:
    /// 2,026 MB, or 2,762 MB once the write got faster, and bulk changes a third slower on that one.
    ///
    /// v12 comes to its end on every Mac and leaves no cell empty: no case budget and no cap on the run (time
    /// boxes with a floor), a failed case tried again, one the Mac slept through measured again, and a run
    /// that was interrupted taken up where it stopped. Every Mac measures the same sizes: with the
    /// weights and the vectors mapped (0.25) the largest rung needs no more than the smallest did.
    ///
    /// AND IT WAS DESIGNED AGAIN FROM THE CLAIMS DOWN (docs/BENCHMARK.md): which claim of Omni's design a case is
    /// evidence for, what one cell of it holds, and whether a table or a plot says it. New: every kind's
    /// throughput through the app's own pass (`index_media`), the memory setting moved through its range
    /// (`memory_trace`), a bulk delete with and without its slices, and the GPU against the Neural Engine on every Mac,
    /// power included (`accelerators`). Work beside a search is every kind of file, new ones each time
    /// (IndexLoad). The score bound and the fold are measured on the funnel they serve. What says the same on
    /// every Mac left the run each Mac makes (machineIndependent).
    public static let suiteId = "bench-v12"
    public static let schema = 6

    /// What each case takes, for the progress bar: seconds on the M3 Ultra (bench-v12, 2026-12-27: 14.5 minutes in all).
    static let typicalSeconds: [PaperCaseID: Double] = [
        .canary: 1, .index_text: 23, .index_media: 15, .save_edit: 14, .store_build: 37, .queries: 16,
        .search_while_indexing: 235, .search_under_writes: 48, .prune_fold: 21, .scan_ladder: 111, .memory_trace: 60,
        .accelerators: 303]

    /// MLX RNG seed, reseeded before every case so a case's inputs do not depend on what ran first.
    public static let mlxSeed: UInt64 = 0x0DEC0DE

    // RAM tiers. Compared in GiB against physical memory with a small slack, because a machine
    // sold as 16 GB reports 17,179,869,184 B and there is no reason to be brittle about it.
    static let tier16GiB = 15.5
    static let tier32GiB = 31.5
    static func gibibytes(_ bytes: Int) -> Double { Double(bytes) / 1_073_741_824 }

    /// THE CAPACITY RULE. A case (or a ladder rung) runs on a Mac whose physical memory is at least
    /// twice its measured peak, and on every such Mac whatever else is open. Free memory decided this
    /// through bench-v9, and a 16 GB M2 with its owner's apps open skipped the store every query and
    /// write row needs (11 of 36 cells): a fact about that afternoon, not about the Mac. Half of
    /// physical memory leaves the model, the system and the owner's apps the other half; what they
    /// actually take is recorded per case (swap reads, pressure).
    static let capacityFraction = 0.5

    public static func fits(peakMB: Double, memoryBytes: Int) -> Bool {
        peakMB <= Double(memoryBytes) / 1_048_576 * capacityFraction
    }

    static func capacityNote(peakMB: Double, memoryBytes: Int) -> String {
        String(format: "needs %.0f MB, more than half of this Mac's %.0f GB", peakMB, gibibytes(memoryBytes))
    }

    /// The most each case allocates, MEASURED: phys_footprint every 50 ms over what the case began with, each
    /// case in a process of its own on the one-bit store every Mac below 32 GPU cores adopts (M3 Ultra forced to
    /// it, 2026-12-27, rounded up). No case needs 2.5 GB: vectors and codes are mapped since 0.25, where v11 still
    /// allowed 4.5 GB for writing the store and left an 8 GB Mac without it and all that is measured on it.
    /// Every report prints env.footprint_peak_delta_mb; one that outgrows its line here is measured again.
    static let measuredPeakMB: [PaperCaseID: Double] = [
        .index_text: 1_600, .coverage: 1_600, .save_edit: 1_600, .store_build: 1_000, .queries: 2_000,
        .search_while_indexing: 2_400, .search_under_writes: 1_200, .memory_trace: 2_300, .prune_fold: 1_000,
        .index_media: 1_800, .accelerators: 2_300,
        .recall: 1_100, .attention: 250, .select: 250]

    /// An exact scan reads the whole matrix, 1,536 bytes a row and mapped: not Omni's own memory, and still what has
    /// to be in RAM for a scan not to read the disk. Beside it 1.1 GB of its own, measured up to 2,000,000 rows.
    static func scanPeakMB(rows: Int) -> Double { Double(rows) * 1_536 / 1e6 + 1_200 }

    /// Scan-latency ladder (scan_ladder): four sizes on every Mac, and one more where there are 32 GB for it.
    public static func scanLadder(memoryBytes: Int) -> [Int] {
        [125_000, 250_000, 500_000, 1_000_000] + (gibibytes(memoryBytes) >= tier32GiB ? [2_000_000] : [])
    }

    /// Selection ladder (select). Selection works on the score vector, not on the matrix, so its rungs
    /// cost 4 B/row rather than 3,072 and the ladder can go an order of magnitude further.
    public static let selectLadder = [250_000, 1_000_000, 4_000_000]

    /// Every case, in RUN ORDER.
    ///
    /// Ordering rules, in priority:
    ///  1. The thermal canary first, so the drift stamp brackets everything.
    ///  2. Then cheapest and most chip-diagnostic (the SDPA curve), so a cancel on a slow machine
    ///     still yields something citable.
    ///  3. Then the rest in dependency-free numeric order, with the optional media case last
    ///     because it is the one that may not run at all.
    ///  4. The live family last of all. It reads the user's own index, and a case that samples a
    ///     home directory is the one most likely to run long or find nothing, so nothing the paper
    ///     needs for its ablation tables sits behind it.
    /// The runner appends the canary's closing invocation itself.
    /// A subset to run, for working on one case headless (`omni-verify bench --only a,b`). The
    /// report names it, so a partial run is never mistaken for the full table. nil runs them all.
    nonisolated(unsafe) public static var onlyCases: Set<PaperCaseID>? = nil

    /// `modelDim`: the engine's width. The shared store the query and write rows search with the
    /// engine's own query vectors is built at it; at a fixed 768 every Small search (1,024) was a
    /// dimension mismatch answered empty at once, and Small's query rows read 0.01 ms.
    public static func specs(memoryBytes: Int, scale: Double = 1.0, modelDim: Int = 768) -> [PaperCaseSpec] {
        // MEMORY FIRST, as soon as there is an index to hold: every other case leaves the allocator in pieces, 50 to 150 MB
        // of them each, and a process at rest read 717 MB after six cases for what one that had run none held in 520
        // (2026-12-27). Then what a user sees, then what each mechanism is worth. The Neural Engine last: it compiles, and on
        // a Mac without one it is half a case.
        let all = [canary(scale), storeBuildSpec(scale: scale, dim: modelDim), memoryTrace(scale), indexPass(scale), indexMedia(scale),
                   saveEdit(scale), queries(scale), searchWhileIndexing(scale),
                   searchUnderWrites(scale), gate(scale), scan(memoryBytes, scale), accelerators(scale),
                   coverage(scale), indexImage(scale), textLever(scale), sdpa(scale), recall(scale), recallScale(scale),
                   select(scale), compact(scale), deleteCost(scale)]
        guard let only = onlyCases else { return all.filter { !machineIndependent.contains($0.id) } }
        return all.filter { only.contains($0.id) }
    }

    /// Cases that say the same on every Mac, so a run of them per machine adds minutes and no information. Measured
    /// on four and five Macs in bench-v8 to v11 (spread across machines, max-min over mean): compaction's bounded peak
    /// 0.0% and saving 2.6% (memory arithmetic), the deletion slopes 13% compacting and 23% marked dead around 3.3x and
    /// 1.3x, tail-row narrowing 5.6-6.7%, tags 0.4-3.3% of an image, recall 0.0% (seeded vectors: a property of the
    /// code), every file searchable after 48% of the pass on all five (the order's doing and the library's, not the
    /// Mac's). Attention against sequence length is about the hardware and not about Omni, and the two-level selection
    /// is a sentence. They run only when named (`omni-verify bench --only`).
    public static let machineIndependent: Set<PaperCaseID> =
        [.coverage, .index_image, .tail_rows, .attention, .recall, .recall_scale, .select, .compaction, .delete_cost]

    /// The shipped shortlist width, from the shipped top-k and the shipped tier. The suite measures
    /// this rather than a width of its own: C is what decides how much the exact stage sees, so a
    /// harness that picks its own top-k is measuring a different funnel and reporting it as this one.
    public static var shippedCandidates: Int { VectorStore.candidateCount(topK: VectorStore.shippedTopK) }

    // MARK: - The cases

    private static func sdpa(_ scale: Double) -> PaperCaseSpec {
        // The six sizes ARE the figure's x-axis, so they never scale: a smoke run shrinks the timed
        // iterations instead, which changes the confidence of each point and not which points exist.
        let p = PaperParams([
            PaperParameter("sizes", .ints([256, 512, 1000, 1272, 2000, 4888])),
            PaperParameter("heads", .int(12)),
            PaperParameter("head_dim", .int(64)),
            // 60 timed calls after a wall-clock warm-up, per point. 20 calls behind a single warm-up
            // call left the short points timing the GPU's clock ramp: the same M3 Ultra read 1.15 and
            // 2.03 at n=1272 in two runs, and the M4 Pro's n=1000 point had an interquartile range of
            // 142% of its median (bench-v8). The canary already warms by wall clock for this reason.
            PaperParameter("iters", .int(60), scaling: .scaled(minimum: 3)),
            PaperParameter("warmup_iters", .int(1)),
            PaperParameter("warmup_ms", .int(250)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .attention, title: "Fused attention curve",
            deliverable: "Attention kernel time against sequence length, bf16, fp16 and fp32 operands",
            budgetSeconds: 90,
            arms: [PaperArm("steel_bf16"), PaperArm("steel_fp16"), PaperArm("steel_fp32")],
            params: p,
            // Three n=4888 fp32 tensors of 12x64 heads are ~15 MB each, plus the fused output. Well
            // under any gate, and no store is built, so the case is never memory-blocked.
            arithmeticPeakMB: 80,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func textLever(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("chunks_per_rep", .int(192), scaling: .scaled(minimum: 16)),
            PaperParameter("text_batch_size", .int(16)),
            PaperParameter("staging_window_batches", .int(6)),
            // Interleaved pairs, not two blocks: a block layout attributes any thermal ramp during
            // the case to whichever arm ran second.
            PaperParameter("rep_pairs", .int(3), scaling: .scaled(minimum: 1)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .tail_rows, title: "Tail-row narrowing",
            deliverable: "Mechanisms table, tail-row narrowing: throughput with and without it",
            budgetSeconds: 150,
            arms: [PaperArm("tail_off", PaperLeverSet(tailRows: false)),
                   PaperArm("tail_on", PaperLeverSet(tailRows: true))],
            params: p, arithmeticPeakMB: nil,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func indexPass(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("text_files", .int(600), scaling: .scaled(minimum: 24)),
            PaperParameter("wide_files", .int(4000), scaling: .scaled(minimum: 100)),
            PaperParameter("text_batch_size", .int(16)),
            PaperParameter("max_chars_per_chunk", .int(1800)),
            PaperParameter("passes", .texts(["fresh"])),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .index_text, title: "Index text files",
            deliverable: "Task table, text indexing: throughput, accelerator occupancy and peak memory",
            budgetSeconds: 330,
            // Dedup is pinned on for the whole suite rather than being an arm here: the corpus is
            // generated with repeated paragraphs on purpose and the off arm would measure the
            // generator, not the indexer.
            arms: [], params: p, arithmeticPeakMB: nil,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func gate(_ scale: Double) -> PaperCaseSpec {
        let base = scaledInt(200_000, scale, minimum: 5_000)
        let delta = scaledInt(40_000, scale, minimum: 1_000)
        let p = PaperParams([
            PaperParameter("base_rows", .int(200_000), scaling: .scaled(minimum: 5_000)),
            PaperParameter("delta_rows", .int(40_000), scaling: .scaled(minimum: 1_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("queries", .int(30), scaling: .scaled(minimum: 5)),
            PaperParameter("chunks_per_file", .int(4)),
            PaperParameter("quiet_seconds", .double(4), unit: .seconds),
            PaperParameter("fold_rounds", .int(3), scaling: .scaled(minimum: 1)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .prune_fold, title: "Score bound and idle fold",
            deliverable: "Mechanisms table, score bound and idle fold",
            budgetSeconds: 260,
            // Both pairs run against ONE store, toggled between query sets: rebuilding per arm would
            // spend the budget on inserts and would not even be the same rows.
            //
            // ON THE ONE-BIT FUNNEL ON EVERY MAC (v12), the path both serve. Left to the ship policy, 240,000 rows
            // are scanned exactly on a wide GPU, where neither has work to save: 0% and 0% on an M3 Ultra, against 27
            // to 30% and 27 to 32% on the same Mac's funnel (2026-12-27).
            arms: [PaperArm("build", PaperLeverSet(quantBase: .bits(1))),
                   PaperArm("cantwin_off", PaperLeverSet(cantWinGate: false, quantBase: .bits(1))),
                   PaperArm("cantwin_on", PaperLeverSet(cantWinGate: true, quantBase: .bits(1))),
                   PaperArm("idlefold_off", PaperLeverSet(idleFold: false, quantBase: .bits(1))),
                   PaperArm("idlefold_on", PaperLeverSet(idleFold: true, quantBase: .bits(1)))],
            params: p, arithmeticPeakMB: measuredPeakMB[.prune_fold],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func scan(_ memoryBytes: Int, _ scale: Double) -> PaperCaseSpec {
        let ladder = scanLadder(memoryBytes: memoryBytes)
        let scaledLadder = ladder.map { scaledInt($0, scale, minimum: 5_000) }
        let p = PaperParams([
            PaperParameter("ladder", .ints(ladder), scaling: .scaled(minimum: 5_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("queries_per_rung", .int(40), scaling: .scaled(minimum: 5)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .scan_ladder, title: "Exact and one-bit scans",
            deliverable: "Scan latency against index size, exact and one-bit funnel",
            budgetSeconds: 360,
            // Every representation is forced, never auto-selected: the ship policy's boundary is a
            // function of the memory CAP and of the row count, so auto would put two machines'
            // same-sized rungs in different representations and the rows would silently not be the
            // same measurement.
            //
            // TWO ARMS: the exact scan, and the tier that ships. A third arm at the width this
            // suite used to carry would spend wall clock on every machine to document a change,
            // which is a fact about how the system got here rather than about what it is. Where the
            // width itself has to be justified, recall does it as a design space rather than as a
            // history: recall against latency at both widths, on one machine, once.
            //
            // Each arm pins its own candidate width, because `candidateCount` doubles C for the
            // sign tier and reads the SHIPPED tier rather than the forced one.
            arms: [PaperArm("bf16", PaperLeverSet(quantBase: .bits(0), bitCandidateMultiplier: 1)),
                   PaperArm("bit1", PaperLeverSet(quantBase: .bits(1), bitCandidateMultiplier: 2))],
            params: p,
            // The SMALLEST rung: each rung is gated again on its own as the case reaches it, so a
            // Mac that cannot hold the top rung still measures the ones it can.
            arithmeticPeakMB: scanPeakMB(rows: scaledLadder.min() ?? 0),
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// recall. Accuracy and latency of the coarse tier on ONE grid.
    ///
    /// The paper's accuracy table compares one tier at one shortlist width, which answers "is the
    /// funnel as accurate as the exact scan" and cannot answer the question the design decision
    /// actually turned on: at a fixed latency, is it better to scan a wider code or to scan a
    /// narrower one and rescore more of it. Measuring recall and latency at every (bits, C) point
    /// puts both arms on one frontier, and the frontier is the transferable result: it is about
    /// coarse-then-exact retrieval under a memory budget, not about this encoder or this machine.
    ///
    /// Recall is against an exact fp32 top-10 over the same rows, computed on the host, so the
    /// reference cannot inherit an error from the tier being judged.
    /// The shipped point of the recall grid at growing sizes, each gated on the machine's memory.
    private static func recallScale(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("ladder", .ints([1_000_000, 2_000_000, 4_000_000, 8_000_000]), scaling: .scaled(minimum: 20_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("queries", .int(64), scaling: .scaled(minimum: 8)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .recall_scale, title: "Coarse tier accuracy as the index grows",
            deliverable: "Recall of the shipped point at 1, 2, 4 and 8 million rows, as far as memory allows",
            budgetSeconds: 1_200,
            arms: [], params: p,
            // The smallest rung; each rung is gated again on its own.
            arithmeticPeakMB: scanPeakMB(rows: scaledInt(1_000_000, scale, minimum: 20_000)),
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func recall(_ scale: Double) -> PaperCaseSpec {
        let rows = 500_000
        let shipped = shippedCandidates
        let p = PaperParams([
            PaperParameter("rows", .int(rows), scaling: .scaled(minimum: 20_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("bits", .ints([1, 3])),
            // Candidate MULTIPLIERS, not free widths: C is reachable only through the setting the
            // product exposes, and 2 is what ships, so the shipped point is on the frontier by
            // construction rather than interpolated onto it.
            PaperParameter("candidates", .ints([1, 2, 4])),
            PaperParameter("queries", .int(64), scaling: .scaled(minimum: 8)),
            PaperParameter("shipped_candidates", .int(shipped)),
            PaperParameter("shipped_top_k", .int(VectorStore.shippedTopK)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .recall, title: "Coarse tier accuracy against latency",
            deliverable: "Recall against latency over (tier, shortlist), with the shipped point on the grid",
            budgetSeconds: 600,
            arms: [],
            params: p,
            arithmeticPeakMB: measuredPeakMB[.recall],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// p21. What a deletion costs, and whether it depends on the size of the index.
    ///
    /// The design says removing a row moves no other row, which is why saving one edited file does
    /// not cost more as the corpus grows. That is a claim about a slope, and the paper asserts it
    /// without measuring it. Two index sizes are the minimum that can measure a slope at all.
    private static func deleteCost(_ scale: Double) -> PaperCaseSpec {
        let big = 500_000
        let p = PaperParams([
            PaperParameter("ladder", .ints([big / 4, big]), scaling: .scaled(minimum: 10_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("deletes", .int(40), scaling: .scaled(minimum: 5)),
            PaperParameter("compact_deletes", .int(10), scaling: .scaled(minimum: 3)),
            PaperParameter("chunks_per_file", .int(4)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .delete_cost, title: "Deletion cost against index size",
            deliverable: "Deletion cost against index size, compacting and marked dead",
            budgetSeconds: 300,
            arms: [PaperArm("tombstone_off", PaperLeverSet(tombstones: false)),
                   PaperArm("tombstone_on", PaperLeverSet(tombstones: true))],
            params: p,
            arithmeticPeakMB: scanPeakMB(rows: 2 * scaledInt(big, scale, minimum: 10_000)),
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func select(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("ladder", .ints(selectLadder), scaling: .scaled(minimum: 10_000)),
            // The SHIPPED width. At 4096 the case measured a shortlist the product does not build,
            // and, worse, one below the row count at which the shipped two-level form engages, so
            // the arm that ships could not have appeared even if it had been included.
            PaperParameter("candidates", .int(shippedCandidates)),
            PaperParameter("two_level_floor_rows", .int(128 * shippedCandidates)),
            PaperParameter("reps", .int(20), scaling: .scaled(minimum: 3)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .select, title: "Top-k selection floor",
            deliverable: "Top-C selection, the shipped two-level form against one argpartition",
            budgetSeconds: 90,
            // `two_level` is the shipped algorithm and was missing: the case compared the framework
            // primitive against two strategies the product rejected, so its four arms did not
            // include the one that runs. `strided_max` stays as the hard floor any selection has to
            // beat; one of the two rejected two-stage arms pays for the new one.
            arms: [PaperArm("argpartition"), PaperArm("two_level")],
            // Selection works on the score vector: 4 B/row, so even the 4M rung is single-digit MB.
            params: p, arithmeticPeakMB: nil,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func compact(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("rows", .int(120_000), scaling: .scaled(minimum: 5_000)),
            PaperParameter("dim", .int(768)),
            PaperParameter("snippet_chars", .int(200)),
            PaperParameter("deleted_fraction", .double(0.40)),
            PaperParameter("sample_interval_ms", .int(2), unit: .milliseconds),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .compaction, title: "Compaction peak",
            deliverable: "Compaction peak memory, bounded and unbounded page cache",
            budgetSeconds: 240,
            arms: [PaperArm("smallcache_off", PaperLeverSet(vacuumSmallCache: false)),
                   PaperArm("smallcache_on", PaperLeverSet(vacuumSmallCache: true))],
            // The one entry that is not pure row arithmetic: this case is dominated by the SQLite
            // file and the VACUUM transient rather than by resident vectors.
            params: p, arithmeticPeakMB: 250,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func canary(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("n", .int(1272)),
            PaperParameter("heads", .int(12)),
            PaperParameter("head_dim", .int(64)),
            PaperParameter("iters", .int(20), scaling: .scaled(minimum: 3)),
            PaperParameter("dtype", .text("bf16")),
            // Deliberately NOT scaled: a smoke run needs the clock ramp covered just as much as a
            // full one, and the drift stamp is the one number a scaled run still has to be right
            // about. See PaperCasesCompute.canary for what this is worth in measured terms.
            PaperParameter("warmup_ms", .int(500)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .canary, title: "Clock speed",
            deliverable: "Thermal-drift stamp bracketing the whole suite",
            // Per INVOCATION: this case runs twice, so it costs twice this much.
            budgetSeconds: 20,
            arms: [], params: p, arithmeticPeakMB: 40,
            requiresVisionTower: false, runsAtBothEnds: true, driftMetricKey: "canary")
    }

    // MARK: - The live family
    //
    // Sample counts here are set by what a percentile needs, not by what a mean needs: 240 text
    // queries put the p99 at the 238th sorted sample rather than at the maximum. The media counts
    // are lower because each one decodes a file and runs a tower, and PaperMetric.distribution
    // withholds a p99 it cannot support rather than printing the maximum under that name.

    private static func saveEdit(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            // 110, so the nearest-rank p99 is the 109th sample rather than the maximum. Drawn from
            // the generated text files of at least 8 KiB, so every file holds several chunks and a
            // save has an unchanged prefix to reuse.
            PaperParameter("files", .int(110), scaling: .scaled(minimum: 10)),
            PaperParameter("min_bytes", .int(8_192)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .save_edit, title: "Save one edit",
            deliverable: "Task table, save row: the marginal cost of one edit, per-file reuse on and off",
            budgetSeconds: 240,
            // BOTH reuse layers move together. With only `chunkCache` off, the cross-file cache still
            // handed back every unchanged chunk, and the two arms saved in the same 7.3 ms (M3
            // Ultra, 0.15.9): the row compared reuse with reuse. `contentDedup` stays on: it skips
            // byte-identical files, and an edited file is never one.
            arms: [PaperArm("reuse_off", PaperLeverSet(chunkCache: false, globalChunkReuse: false)),
                   PaperArm("reuse_on", PaperLeverSet(chunkCache: true, globalChunkReuse: true))],
            params: p, arithmeticPeakMB: 1_500,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// Throughput by kind, pictures, sound and video: text's is `index_text`.
    private static func indexMedia(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([PaperParameter("passes", .int(5), scaling: .scaled(minimum: 1))]).scaled(by: scale)
        return PaperCaseSpec(
            id: .index_media, title: "Index pictures, sound and video",
            deliverable: "Cost table, indexing rows: pictures a second, seconds of sound and of video indexed in one",
            budgetSeconds: 180, arms: [], params: p, arithmeticPeakMB: measuredPeakMB[.index_media],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func indexImage(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            // Every generated image twice per arm: 96 samples, the p99 withheld below 100.
            PaperParameter("rounds", .int(2), scaling: .scaled(minimum: 1)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .index_image, title: "Index one image",
            deliverable: "Task table, image-index rows, tagging off and on",
            budgetSeconds: 240,
            arms: [PaperArm("tags_off"), PaperArm("tags_on")],
            params: p, arithmeticPeakMB: nil,
            requiresVisionTower: true, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// The store every query and write row runs on, built once per run from seeded vectors. Its
    /// shape is a personal index's: many small files, a few very long ones, images among them, a
    /// share of passages repeated across files, and a folder tree to remove a branch of.
    static func storeBuildSpec(scale: Double, dim: Int) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("files", .int(250_000), scaling: .scaled(minimum: 4_000)),
            PaperParameter("dim", .int(dim)),
            PaperParameter("image_every", .int(8)),
            PaperParameter("long_every", .int(5_000)),
            PaperParameter("long_rows", .int(3_000)),
            PaperParameter("shared_permille", .int(100)),
            PaperParameter("top_folders", .int(8)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .store_build, title: "Write a one-million-row index",
            deliverable: "Task table, bulk write row; the store the query and write rows use",
            budgetSeconds: 420,
            arms: [], params: p,
            arithmeticPeakMB: measuredPeakMB[.store_build],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func queries(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("text_queries", .int(240), scaling: .scaled(minimum: 20)),
            PaperParameter("warmup_queries", .int(8)),
            PaperParameter("filtered_queries", .int(120), scaling: .scaled(minimum: 10)),
            PaperParameter("identifier_queries", .int(120), scaling: .scaled(minimum: 10)),
            PaperParameter("media_queries", .int(24), scaling: .scaled(minimum: 4)),
            PaperParameter("top_k", .int(VectorStore.shippedTopK)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .queries, title: "Queries",
            deliverable: "Task table, query rows: filename, text (encode and search), identifier, filtered, find similar, media",
            budgetSeconds: 480,
            // THE APP'S PATH (v10): the filename and identifier lookups and the modality lift run
            // after the scan as they do in the app, so the lexical channel is on for every query row.
            // Through v9 the suite pinned it off and the text row timed the dense scan alone.
            arms: [PaperArm("app", PaperLeverSet(lexical: true))], params: p, arithmeticPeakMB: nil,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// When a file can first be found, by turns and with each file read whole: BenchCases.coverageBody.
    private static func coverage(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("short_files", .int(600), scaling: .scaled(minimum: 24)),
            PaperParameter("long_files", .int(11), scaling: .scaled(minimum: 2)),
            // Long enough that 47% of the text lies past the first turn, as in the library: these notes are longer
            // than its files, so its own 256 KB would leave 39%.
            PaperParameter("long_bytes", .int(328 * 1024)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .coverage, title: "Every file searchable",
            deliverable: "Coverage figure: the share of files that can be found against the share of the pass, by turns and file by file",
            budgetSeconds: 300,
            arms: [PaperArm("turns"), PaperArm("whole")], params: p, arithmeticPeakMB: nil,
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// The GPU against the Neural Engine, and what another app notices of either: BenchCases.acceleratorsBody.
    private static func accelerators(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("text_files", .int(240), scaling: .scaled(minimum: 24)),
            PaperParameter("rounds", .int(3), scaling: .scaled(minimum: 1)),
            PaperParameter("power_rounds", .int(2), scaling: .scaled(minimum: 1)),
            PaperParameter("power_seconds", .double(9), unit: .seconds, scaling: .scaled(minimum: 3)),
            PaperParameter("rest_seconds", .double(4), unit: .seconds, scaling: .scaled(minimum: 2)),
            PaperParameter("searches", .int(150), scaling: .scaled(minimum: 10)),
            PaperParameter("debounce_s", .double(0.18), unit: .seconds),
            PaperParameter("frame_hz", .int(60)),
            PaperParameter("busy_fraction", .double(0.25)),
            PaperParameter("phase_seconds", .double(6), unit: .seconds, scaling: .scaled(minimum: 2)),
            PaperParameter("top_k", .int(VectorStore.shippedTopK)),
        ]).scaled(by: scale)
        // Reuse and the skip of identical files off, as beside every load: the work must reach the encoder each time.
        let load = PaperLeverSet(chunkCache: false, contentDedup: false, globalChunkReuse: false)
        return PaperCaseSpec(
            id: .accelerators, title: "GPU and Neural Engine (ANE)",
            deliverable: "Accelerator table: throughput, energy, a search beside indexing and another app's frames, with the encoder on each",
            budgetSeconds: 480,
            arms: [PaperArm("gpu", load), PaperArm("ne", load)], params: p,
            arithmeticPeakMB: measuredPeakMB[.accelerators],
            requiresVisionTower: true, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func searchWhileIndexing(_ scale: Double) -> PaperCaseSpec {
        // INTERLEAVED, 300 searches an arm (400 of two arms through v11): four rounds, the arm order rotating each round. At 120
        // searches an arm, run back to back, p99 was the second-largest sample and the arm that drew
        // two stray 30-70 ms searches lost: shaping read +55% on one M3 Ultra run and -104% on the
        // next. Three hundred puts p99 at the third-largest, and rounds spread drift over the arms.
        let p = PaperParams([
            PaperParameter("rounds", .int(4), scaling: .scaled(minimum: 1)),
            PaperParameter("queries", .int(75), scaling: .scaled(minimum: 10)),
            PaperParameter("top_k", .int(VectorStore.shippedTopK)),
            PaperParameter("debounce_s", .double(0.18), unit: .seconds),
            PaperParameter("idle_gap_s", .double(0.05), unit: .seconds),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .search_while_indexing, title: "Search while indexing",
            deliverable: "Task table, search-while-indexing rows: the idle floor, shaping, and what shaping costs the indexer",
            budgetSeconds: 600,
            // REUSE OFF IN BOTH ARMS (v8). The load re-indexes the same files, and with the chunk
            // cache and cross-file reuse on, every pass after the first took its vectors from the
            // store: 1,650 files/s with the encoder all but idle, so neither the shaping it was
            // there to provoke nor the throughput it costs was measured against real work. Nor are identical
            // files skipped (v12): the pictures and clips of the load come round unchanged.
            //
            // THREE ARMS (v12). Every search announces itself 180 ms ahead in all of them, as a key pressed
            // does; `whole` submits each pass in one piece and takes no notice, `layers` submits a few layers
            // at a time and hands over between them, still taking no notice (which is what a served search
            // gets, that nobody announces), and `shaped` is what ships: smaller batches and shorter groups
            // from the announcement on. Two arms with the layers on in both measured the window alone and
            // called it shaping.
            arms: [PaperArm("whole", PaperLeverSet(adaptiveBatch: false, chunkCache: false, contentDedup: false, globalChunkReuse: false, layerPace: false)),
                   PaperArm("layers", PaperLeverSet(adaptiveBatch: false, chunkCache: false, contentDedup: false, globalChunkReuse: false, layerPace: true)),
                   PaperArm("shaped", PaperLeverSet(adaptiveBatch: true, chunkCache: false, contentDedup: false, globalChunkReuse: false, layerPace: true))],
            params: p,
            arithmeticPeakMB: measuredPeakMB[.search_while_indexing],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// The memory setting moved through its range, and the process against it: BenchCases.traceBody.
    private static func memoryTrace(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("text_files", .int(200), scaling: .scaled(minimum: 20)),
            PaperParameter("delete_files", .int(50_000), scaling: .scaled(minimum: 800)),
            PaperParameter("search_interval_ms", .int(100), unit: .milliseconds),
            // The slider's range (AppModel.headroomUsefulCeilingGB), and where a new install has it.
            PaperParameter("headroom_mb", .ints([0, 1_000, 2_000, 3_000])),
            PaperParameter("shipped_mb", .int(1_000)),
            PaperParameter("top_k", .int(VectorStore.shippedTopK)),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .memory_trace, title: "Memory at each setting",
            deliverable: "Memory figure: the process against what the setting allows, over its range and over time",
            budgetSeconds: 900,
            arms: [PaperArm("load", PaperLeverSet(chunkCache: false, contentDedup: false, globalChunkReuse: false))], params: p,
            arithmeticPeakMB: measuredPeakMB[.memory_trace],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    /// Searches every 50 ms on a copy of the store while one bulk write runs on it: what a user
    /// typing feels while files change, a folder is removed, or a kind is turned off.
    private static func searchUnderWrites(_ scale: Double) -> PaperCaseSpec {
        let p = PaperParams([
            PaperParameter("reindex_files", .int(5_000), scaling: .scaled(minimum: 200)),
            PaperParameter("reindex_batch", .int(256)),
            PaperParameter("delete_files", .int(50_000), scaling: .scaled(minimum: 800)),
            PaperParameter("probe_interval_ms", .int(50), unit: .milliseconds),
            PaperParameter("idle_seconds", .double(5), unit: .seconds),
            PaperParameter("tail_seconds", .double(3), unit: .seconds),
        ]).scaled(by: scale)
        return PaperCaseSpec(
            id: .search_under_writes, title: "Search during bulk changes",
            deliverable: "Bulk change table: how long each takes and the longest a search waits, and one of them without slices",
            budgetSeconds: 600,
            arms: [], params: p,
            arithmeticPeakMB: measuredPeakMB[.search_under_writes],
            requiresVisionTower: false, runsAtBothEnds: false, driftMetricKey: nil)
    }

    private static func scaledInt(_ v: Int, _ scale: Double, minimum: Int) -> Int {
        scale == 1.0 ? v : max(minimum, Int((Double(v) * scale).rounded()))
    }
}
