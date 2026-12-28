import Foundation

/// One row of the benchmark table: a task a user waits for, or what one mechanism is worth.
public struct BenchRow: Sendable, Codable, Equatable, Identifiable {
    public let group: String
    public let task: String
    public let unit: String
    /// `p50`, `p95`, `p99`, `max` for a latency; `value` for a rate or a share; `op` for the seconds
    /// the write under a search row took. A Conditions row carries `cpu` and `gpu` (other processes'
    /// share, median over the group's cases), `clk` (the slowest clock, % below the run's fastest)
    /// and `swp` (MB read back from swap). A missing key is a cell the run did not produce.
    public let cells: [String: Double]
    public var id: String { group + "/" + task }
}

/// The run's metrics, read into the table the settings sheet shows, the report prints and the
/// upload carries. The table is a view over the metrics: every cell names the metric it came from,
/// so nothing here is measured or computed beyond picking one value.
public enum BenchTable {
    public static let groups = ["Indexing", "Queries", "Search under load", "Memory", "GPU and Neural Engine (ANE)", "Mechanisms",
                                "Conditions"]
    public static let latencyColumns = ["p50", "p95", "p99", "max"]

    private struct Spec {
        let group: String, task: String, unit: String
        let caseID: PaperCaseID
        let key: String
        let metricUnit: PaperUnit?
        let latency: Bool
        let opKey: String?
    }

    private static func latency(_ group: String, _ task: String, _ c: PaperCaseID, _ key: String,
                                op: String? = nil) -> Spec {
        Spec(group: group, task: task, unit: "ms", caseID: c, key: key, metricUnit: nil, latency: true, opKey: op)
    }
    private static func value(_ group: String, _ task: String, _ unit: String, _ c: PaperCaseID, _ key: String,
                              _ metricUnit: PaperUnit? = nil) -> Spec {
        Spec(group: group, task: task, unit: unit, caseID: c, key: key, metricUnit: metricUnit, latency: false, opKey: nil)
    }

    private static let specs: [Spec] = [
        value("Indexing", "Text indexing", "tokens/s", .index_text, "fresh", .tokensPerSecond),
        value("Indexing", "Image indexing", "images/s", .index_media, "images"),
        value("Indexing", "Audio indexing", "x real time", .index_media, "audio"),
        value("Indexing", "Video indexing", "x real time", .index_media, "video"),
        latency("Indexing", "Save one edit", .save_edit, "reuse_on.save"),

        latency("Queries", "Filename query", .queries, "filename_query"),
        latency("Queries", "Text query", .queries, "text_query"),
        latency("Queries", "Text query, encode", .queries, "text_encode"),
        latency("Queries", "Text query, search", .queries, "text_scan"),
        latency("Queries", "Identifier query", .queries, "identifier_query"),
        latency("Queries", "Filtered query", .queries, "filtered_query"),
        latency("Queries", "Find similar", .queries, "find_similar"),
        latency("Queries", "Image query", .queries, "image_query"),
        latency("Queries", "Audio query", .queries, "audio_query"),
        latency("Queries", "Video query", .queries, "video_query"),

        latency("Search under load", "Nothing else running", .search_while_indexing, "idle"),
        latency("Search under load", "While indexing every kind", .search_while_indexing, "shaped.loaded"),
        latency("Search under load", "While rewriting 5,000 files", .search_under_writes, "reindex.search", op: "reindex.op"),
        latency("Search under load", "While deleting 50,000 files", .search_under_writes, "delete.search", op: "delete.op"),
        latency("Search under load", "While removing a folder", .search_under_writes, "folder.search", op: "folder.op"),
        latency("Search under load", "While removing a kind", .search_under_writes, "kind.search", op: "kind.op"),
        latency("Search under load", "While reclaiming space", .search_under_writes, "reclaim.search", op: "reclaim.op"),

        value("Memory", "At rest, model and index loaded", "MB", .memory_trace, "idle.peak"),
        value("Memory", "At rest, mapped from files beside it", "MB", .memory_trace, "idle.mapped"),
        value("Memory", "Peak, indexing every kind while searching", "MB", .memory_trace, "index.peak"),
        value("Memory", "Peak, deleting and compacting", "MB", .memory_trace, "compact.peak"),
        value("Memory", "What the setting allows", "MB", .memory_trace, "budget"),

        value("GPU and Neural Engine (ANE)", "Text on the GPU", "tokens/s", .accelerators, "gpu.index_text"),
        value("GPU and Neural Engine (ANE)", "Text on the ANE", "tokens/s", .accelerators, "ne.index_text"),
        value("GPU and Neural Engine (ANE)", "Images on the GPU", "images/s", .accelerators, "gpu.index_images"),
        value("GPU and Neural Engine (ANE)", "Images on the ANE", "images/s", .accelerators, "ne.index_images"),
        value("GPU and Neural Engine (ANE)", "Energy for a million tokens, GPU", "kJ", .accelerators, "gpu.energy_per_mtok"),
        value("GPU and Neural Engine (ANE)", "Energy for a million tokens, ANE", "kJ", .accelerators, "ne.energy_per_mtok"),
        latency("GPU and Neural Engine (ANE)", "Search while indexing, GPU", .accelerators, "gpu.loaded"),
        latency("GPU and Neural Engine (ANE)", "Search while indexing, ANE", .accelerators, "ne.loaded"),
        value("GPU and Neural Engine (ANE)", "Another app's frames missed, GPU", "%", .accelerators, "gpu.missed"),
        value("GPU and Neural Engine (ANE)", "Another app's frames missed, ANE", "%", .accelerators, "ne.missed"),

        value("Mechanisms", "Layers at a time, search p99 saved", "%", .search_while_indexing, "layers_gain_p99"),
        value("Mechanisms", "Layers and shaping, search p99 saved", "%", .search_while_indexing, "shaping_gain_p99"),
        value("Mechanisms", "Layers and shaping, indexing throughput lost", "%", .search_while_indexing, "shaping_index_cost"),
        value("Mechanisms", "Slices, longest wait of a search saved", "%", .search_under_writes, "slices_gain_max"),
        value("Mechanisms", "Chunk reuse, time to save an edit saved", "%", .save_edit, "reuse_gain_p50"),
        value("Mechanisms", "Score bound, query time saved", "%", .prune_fold, "cantwin_gain"),
        value("Mechanisms", "Idle fold, query time saved", "%", .prune_fold, "idlefold_gain"),
    ]

    public static func rows(_ result: PaperSuiteResult) -> [BenchRow] {
        var out: [BenchRow] = []
        // Every case that produced numbers. None is dropped for what the machine was doing: that is
        // in the Conditions rows, next to the numbers it was measured under.
        let cases = result.cases.filter { $0.status.producedNumbers }
        func metric(_ c: PaperCaseID, _ key: String, _ unit: PaperUnit? = nil) -> PaperMetric? {
            cases.first { $0.id == c.rawValue }?.metrics.first { $0.key == key && (unit == nil || $0.unit == unit) }
        }
        for s in specs {
            var cells: [String: Double] = [:]
            if s.latency {
                for col in latencyColumns {
                    if let m = metric(s.caseID, "\(s.key).\(col)") { cells[col] = m.value }
                }
                // The worst sample. Cases that time a write emit it as its own metric; for the rest
                // it is the largest of the samples the p50 was taken over.
                if cells["max"] == nil, let worst = metric(s.caseID, "\(s.key).p50")?.runs.max() { cells["max"] = worst }
                if let op = s.opKey, let m = metric(s.caseID, op) { cells["op"] = m.value }
            } else if let m = metric(s.caseID, s.key, s.metricUnit) {
                cells["value"] = m.value
            }
            guard !cells.isEmpty else { continue }
            out.append(BenchRow(group: s.group, task: s.task, unit: s.unit, cells: cells))
        }
        // Derived rows whose metric key depends on the machine: the scan ladder's rungs.
        // One row PER SIZE, not one for each machine's largest: the ladder's top rung follows the
        // memory (500k at 16 GB, 2M at 32 GB and up), and a row named by it split the site's table
        // into half-empty rows that no two machines shared.
        if let scan = cases.first(where: { $0.id == PaperCaseID.scan_ladder.rawValue }) {
            for m in scan.metrics.filter({ $0.key.hasSuffix(".bit1_speedup") }).sorted(by: { rung($0.key) < rung($1.key) }) {
                out.append(BenchRow(group: "Mechanisms", task: "One-bit scan speedup, \(sizeLabel(rung(m.key))) rows",
                                    unit: "x", cells: ["value": m.value]))
            }
        }
        out += conditionRows(cases)
        // Grouped in the table's order, stable within a group: the derived rows above join their
        // group instead of opening a second one at the end (the site breaks groups on every change).
        let rank = Dictionary(uniqueKeysWithValues: groups.enumerated().map { ($1, $0) })
        return out.enumerated().sorted { a, b in
            let ra = rank[a.element.group] ?? groups.count, rb = rank[b.element.group] ?? groups.count
            return ra != rb ? ra < rb : a.offset < b.offset
        }.map(\.element)
    }

    /// What the machine was doing while each group's rows were measured, and over the whole run:
    /// other processes' CPU and GPU (median over the group's cases), the slowest the clock ran
    /// against the run's fastest, and what was read back from swap.
    static func conditionRows(_ cases: [PaperCaseResult]) -> [BenchRow] {
        var byGroup: [String: Set<String>] = [:]
        for s in specs { byGroup[s.group, default: []].insert(s.caseID.rawValue) }
        byGroup["Mechanisms", default: []].insert(PaperCaseID.scan_ladder.rawValue)
        func row(_ task: String, _ ids: Set<String>?) -> BenchRow? {
            let picked = cases.filter { ids == nil || ids!.contains($0.id) }
            guard !picked.isEmpty else { return nil }
            let c = PaperRunConditions(picked)
            var cells: [String: Double] = [:]
            if let v = c.backgroundCPUMedian { cells["cpu"] = v }
            if let v = c.backgroundGPUMedian { cells["gpu"] = v }
            if let v = c.clockSlowdownMax { cells["clk"] = v }
            if let v = c.swapInTotalMB { cells["swp"] = v }
            return cells.isEmpty ? nil : BenchRow(group: "Conditions", task: task, unit: "%", cells: cells)
        }
        var out: [BenchRow] = []
        for g in groups where g != "Conditions" { if let r = row(g, byGroup[g]) { out.append(r) } }
        if let r = row("Whole run", nil) { out.append(r) }
        return out
    }

    private static func sizeLabel(_ n: Int) -> String {
        n >= 1_000_000 && n % 1_000_000 == 0 ? "\(n / 1_000_000)M" : "\(n / 1000)k"
    }

    private static func rung(_ key: String) -> Int {
        guard key.hasPrefix("n"), let dot = key.firstIndex(of: ".") else { return 0 }
        return Int(key[key.index(after: key.startIndex) ..< dot]) ?? 0
    }

    // MARK: - Text

    /// The table as monospaced text: the paste-back form.
    public static func renderText(_ rows: [BenchRow]) -> String {
        func fmt(_ v: Double?) -> String {
            guard let v else { return "-" }
            if v >= 1000 { return String(format: "%.0f", v) }
            if v >= 100 { return String(format: "%.1f", v) }
            return String(format: "%.2f", v)
        }
        let taskWidth = max(40, (rows.map { $0.task.count }.max() ?? 0) + 2)
        var lines: [String] = []
        for group in groups {
            let g = rows.filter { $0.group == group }
            guard !g.isEmpty else { continue }
            lines.append("")
            lines.append(group)
            for r in g {
                let task = r.task.padding(toLength: taskWidth, withPad: " ", startingAt: 0)
                if r.group == "Conditions" {
                    lines.append("  \(task)other CPU \(fmt(r.cells["cpu"]))%  other GPU \(fmt(r.cells["gpu"]))%  "
                                 + "clock slowest \(fmt(r.cells["clk"]))% below fastest  swap read \(fmt(r.cells["swp"])) MB")
                } else if r.cells["value"] != nil {
                    lines.append("  \(task)\(fmt(r.cells["value"])) \(r.unit)")
                } else {
                    var cols = latencyColumns.map { "\($0) \(fmt(r.cells[$0]))" }.joined(separator: "  ") + " \(r.unit)"
                    if let op = r.cells["op"] { cols += String(format: "  (write %.1f s)", op) }
                    lines.append("  \(task)\(cols)")
                }
            }
        }
        return lines.joined(separator: "\n")
    }
}

/// What a run uploads, when the user has agreed to share: the hardware, the table, the indexing
/// figures under the field names the community page already aggregates by chip, and the whole report, the
/// text the result sheet shows (about 150 KB: no file, no path, no name; PaperReport's header). The
/// table is public. The report is kept 30 days for whoever runs the collector (Tools/bench/fetch-reports.sh),
/// so a table made of several Macs takes one command and not a copy from each.
public struct BenchUpload: Sendable, Codable {
    public struct Row: Sendable, Codable {
        public let g: String, t: String, u: String
        public let c: [String: Double]
    }
    public let runId: String
    public let appVersion: String
    public let datasetVersion: String
    public let model: String
    public let hardware: HardwareProfile
    public let metrics: ProfilingMetrics
    public let table: [Row]
    /// "complete", or "partial" when a case failed: that one is stored and not put into the table.
    public let status: String
    public let report: String

    public init(report: PaperReport, text: String, appVersion: String, model: String) {
        let index = report.result.cases.first { $0.id == PaperCaseID.index_text.rawValue }
        func m(_ key: String, _ unit: PaperUnit? = nil) -> Double {
            index?.metrics.first { $0.key == key && (unit == nil || $0.unit == unit) }?.value ?? 0
        }
        let files = Int(m("fresh_files")), seconds = m("fresh_wall")
        runId = report.result.runId
        self.appVersion = appVersion
        datasetVersion = PaperCaseCatalog.suiteId
        self.model = model
        hardware = HardwareProfile.collect()
        metrics = ProfilingMetrics(files: files, scanned: files, failed: 0, seconds: seconds,
                                   filesPerSec: m("fresh", .filesPerSecond), tokens: Int(m("fresh_tokens")),
                                   tokensPerSec: m("fresh", .tokensPerSecond), errorRate: 0,
                                   peakVramDeltaBytes: Int(m("fresh_peak_gpu_delta") * 1_048_576))
        status = report.result.status.rawValue
        self.report = text
        table = report.table.compactMap { r in
            let cells = r.cells.filter { $0.value.isFinite }.mapValues { ($0 * 100).rounded() / 100 }
            return cells.isEmpty ? nil : Row(g: r.group, t: r.task, u: r.unit, c: cells)
        }
    }
}
