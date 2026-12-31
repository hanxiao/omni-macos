import Foundation
import SwiftUI
import AppKit
import CryptoKit
import MLX
import os
import OmniKit
import OmniLink
import Photos

enum ResultViewMode: String, CaseIterable { case list, grid }

/// The only indexing states the user sees: idle, indexing, paused.
enum IndexState { case idle, indexing, paused }

/// A past search shown in the sidebar History. Bookmarked items are pinned and never auto-pruned.
/// The filter/sort context is captured so re-running a history item restores exactly that search.
/// Where a remembered search came from. A served search is one an agent or script sent over the
/// HTTP/MCP server, not something the user typed - worth telling apart in the sidebar, and worth
/// being able to switch off separately.
/// `serving` is the REST surface, `mcp` an agent's tool call, `cli` the `omni` command line. Separate
/// cases because the sidebar marks them differently and a reader should be able to tell an agent
/// apart from a script.
enum HistorySource: String, Codable, Sendable { case app, serving, mcp, cli }

/// The search history's saves: one at a time on its own queue, each of the newest list. A save
/// asked for while one is waiting replaces it, so a burst of searches is one write.
final class HistorySaver: @unchecked Sendable {
    private let queue = DispatchQueue(label: "omni.history.save", qos: .utility)
    private let lock = NSLock()
    private var pending: (items: [HistoryItem], file: URL)?   // guarded by lock
    private var lastWrite: TimeInterval = 0                    // guarded by lock

    /// What the last save cost, encode and write: 30 ms at 10,000 searches, 289 ms at 100,000.
    var lastWriteSeconds: TimeInterval { lock.withLock { lastWrite } }

    func save(_ items: [HistoryItem], to file: URL) {
        lock.lock()
        let queued = pending != nil
        pending = (items, file)
        lock.unlock()
        if !queued { queue.async { self.write() } }
    }

    /// Waits for every save asked for so far, on the caller's thread.
    func flush() { queue.sync { self.write() } }

    private func write() {
        lock.lock()
        let job = pending
        pending = nil
        lock.unlock()
        let start = Date()
        guard let job, let data = try? JSONEncoder().encode(job.items) else { return }
        try? FileManager.default.createDirectory(at: job.file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try? data.write(to: job.file, options: .atomic)
        let took = -start.timeIntervalSinceNow
        lock.withLock { lastWrite = took }
    }
}

struct HistoryItem: Codable, Sendable, Identifiable, Equatable {
    var query: String { didSet { refold() } }   // semantic (embedding) text, or "" for a file query
    var bookmarked: Bool
    var lastUsed: Date
    var kinds: [String] = []          // FileKind rawValues
    var folder: String? = nil         // restrict-to-folder path
    var ext: String = ""              // extension filter
    var dateRange: String = "any"     // DateRange.rawValue
    var sortOrder: String = "relevance" // SortOrder rawValue
    // The literal search-box text the user typed, including any `key:value` qualifiers. Optional so
    // history saved before the query language decodes unchanged (it falls back to `query`).
    var rawQuery: String? = nil { didSet { refold() } }
    /// `displayText` lowercased, in memory only (not in CodingKeys). The suggestions, the bookmark
    /// mark and the served-search merge compare this, so none of them lowercases every row of an
    /// uncapped history on each keystroke or request: 1 us a row, 95 ms at 100k rows.
    private(set) var folded = ""
    private mutating func refold() { folded = displayText.lowercased() }

    init(query: String, bookmarked: Bool, lastUsed: Date, kinds: [String] = [], folder: String? = nil,
         ext: String = "", dateRange: String = "any", sortOrder: String = "relevance", rawQuery: String? = nil) {
        self.query = query; self.bookmarked = bookmarked; self.lastUsed = lastUsed; self.kinds = kinds
        self.folder = folder; self.ext = ext; self.dateRange = dateRange; self.sortOrder = sortOrder
        self.rawQuery = rawQuery
        refold()
    }

    private enum CodingKeys: String, CodingKey {
        case query, bookmarked, lastUsed, kinds, folder, ext, dateRange, sortOrder, rawQuery, filePath, similar, source
    }

    /// Every field after the first three is optional on the way in, so a row written by any earlier
    /// version reads back rather than failing the whole list.
    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        query = try c.decode(String.self, forKey: .query)
        bookmarked = try c.decode(Bool.self, forKey: .bookmarked)
        lastUsed = try c.decode(Date.self, forKey: .lastUsed)
        kinds = try c.decodeIfPresent([String].self, forKey: .kinds) ?? []
        folder = try c.decodeIfPresent(String.self, forKey: .folder)
        ext = try c.decodeIfPresent(String.self, forKey: .ext) ?? ""
        dateRange = try c.decodeIfPresent(String.self, forKey: .dateRange) ?? "any"
        sortOrder = try c.decodeIfPresent(String.self, forKey: .sortOrder) ?? "relevance"
        rawQuery = try c.decodeIfPresent(String.self, forKey: .rawQuery)
        filePath = try c.decodeIfPresent(String.self, forKey: .filePath)
        similar = try c.decodeIfPresent(Bool.self, forKey: .similar) ?? false
        source = try c.decodeIfPresent(String.self, forKey: .source) ?? HistorySource.app.rawValue
        refold()
    }
    // File-query fields (all optional/defaulted so existing persisted JSON decodes unchanged).
    var filePath: String? = nil       // set when the query is a file
    var similar: Bool = false         // doc-vs-doc "find similar" vs query-by-file
    /// Defaulted, so every history item written before serving was remembered decodes unchanged.
    var source: String = HistorySource.app.rawValue
    var isServed: Bool { source != HistorySource.app.rawValue }
    var isMCP: Bool { source == HistorySource.mcp.rawValue }
    var isCLI: Bool { source == HistorySource.cli.rawValue }
    // The string the user actually typed/sees (with qualifiers) drives display, identity, and dedup.
    var displayText: String { rawQuery ?? query }
    // Namespaced so a file path can never collide with a text query of the same string. id is
    // runtime-only (computed, not encoded), so changing the scheme is safe.
    //
    // SERVED SEARCHES GET THEIR OWN NAMESPACE, so the same text arriving from an agent and from the
    // search box are two rows rather than one that keeps changing its icon under the user.
    var id: String {
        if let p = filePath { return "file:\(p)" }
        return isServed ? "serving:\(displayText)" : "query:\(displayText)"
    }
    var isFile: Bool { filePath != nil }
    /// What the SIDEBAR shows. The qualifiers are deliberately not in it.
    ///
    /// A recents list reading `cat in:/Users/hanxiao/Documents/embedding-inversion type:image
    /// tag:holiday` is mostly path, and mostly the SAME path on every row - the one part that
    /// carries no information about which search it was. Only the words the reader typed go here.
    ///
    /// Nothing about replay changes: `displayText` still carries the full query (and `id` is
    /// derived from it, so identity and dedup are untouched), the stored filter fields still
    /// restore on click, and the row's tooltip still shows the whole thing.
    var displayLabel: String {
        if isFile { return (filePath! as NSString).lastPathComponent }
        let parsed = SearchQueryParser.parse(displayText)
        let text = parsed.semanticText.trimmingCharacters(in: .whitespaces)
        if !text.isEmpty { return text }
        // A pure-filter search has no words to show. Name it by its VALUES rather than falling
        // back to the raw string: "Documents, image" beats "in:/Users/.../Documents type:image",
        // and a path shows its last component for the same reason the field's chip does.
        let values = parsed.qualifiers.map { q in
            (q.negated ? "-" : "") + (q.key == "in" ? SpecialFolder.name(forPath: q.value) : q.value)
        }
        return values.isEmpty ? displayText : values.joined(separator: ", ")
    }

    /// Identity for DEDUP: what this search IS, independent of how it was spelled.
    ///
    /// `in:/Users/x model` and `in:"/Users/x" model` are the same search - the parser returns the
    /// same `semanticText` and the same qualifiers for both (verified) - but `displayText`, and so
    /// `id`, differ. The recorder used to dedup on the exact string, so typing a query unquoted
    /// left a second row beside the canonical one the box rewrites to.
    var canonicalKey: String {
        if let p = filePath { return "file:\(p)" }
        let parsed = SearchQueryParser.parse(displayText)
        let quals = parsed.qualifiers
            .map { "\($0.negated ? "-" : "")\($0.key):\($0.value)" }
            .sorted().joined(separator: " ")
        return (isServed ? "serving:" : "query:") + parsed.semanticText.lowercased() + "\u{1}" + quals
    }

    /// Whether this search carries any filter at all - the sidebar shows a quiet glyph for it,
    /// because the qualifiers themselves are no longer in the label.
    var isFiltered: Bool {
        !isFile && !SearchQueryParser.parse(displayText).qualifiers.isEmpty
    }

    /// The chip a past search's SUGGESTION carries after its label, written the way the field's
    /// own chip writes it: its folder ("in:Documents"), else its first filter ("type:image", "+1"
    /// for more). Selecting it replays those filters, so the suggestion says which. The sidebar
    /// row shows no scope (Han, 2026-11-05).
    /// Nil for a file, an unfiltered search, or a pure-filter search, whose label already IS its
    /// values (repeating them would just stutter).
    var scopeChip: String? {
        guard !isFile else { return nil }
        let parsed = SearchQueryParser.parse(displayText)
        if let folder = parsed.qualifiers.first(where: { $0.key == "in" && !$0.negated }) {
            let leaf = SpecialFolder.name(forPath: folder.value)
            guard !leaf.isEmpty, leaf != displayLabel else { return nil }
            // Middle-elided, for the same reason the search field's chip is: the generated folders in
            // this tree differ only in their SUFFIX, so a tail truncation renders siblings identically.
            return "in:" + AppModel.SearchToken.elided(leaf)
        }
        // A pure-filter search already reads as its values; the words are what a filter qualifies.
        guard !parsed.semanticText.trimmingCharacters(in: .whitespaces).isEmpty,
              let first = parsed.qualifiers.first else { return nil }
        let chip = AppModel.SearchToken(key: first.key, value: first.value, negated: first.negated).label
        return parsed.qualifiers.count > 1 ? chip + " +\(parsed.qualifiers.count - 1)" : chip
    }
}

/// When a search enters History. Mirrors how macOS apps treat recents - automatic, on explicit
/// submit, or only when the user deliberately saves one (Smart-Folder style).
/// Opt-in memory tracing (`OMNI_MEM_LOG=1`), read once. Gates both the app-lifetime sampler in
/// AppModel and the Settings pane's own tick line, so "is the monitor running right now" is an
/// observable fact rather than an assumption about SwiftUI's view lifetime.
let omniMemLogEnabled = ProcessInfo.processInfo.environment["OMNI_MEM_LOG"] == "1"

enum HistoryMode: String, CaseIterable, Identifiable {
    case auto, onSubmit, manual
    var id: String { rawValue }
    var title: String {
        switch self {
        case .auto: return String(localized: "Automatically", comment: "Settings > General > Add searches to history: every search is added")
        case .onSubmit: return String(localized: "When I press Return", comment: "Settings > General > Add searches to history: only a search confirmed with the Return key")
        case .manual: return String(localized: "Only when I bookmark", comment: "Settings > General > Add searches to history: only a search the user bookmarks")
        }
    }
}

enum SortOrder: String, CaseIterable, Identifiable {
    case relevance, name, kind, folder, dateModified
    var id: String { rawValue }
    var title: String {
        switch self {
        case .relevance: return String(localized: "Relevance", comment: "View > Sort By menu and the toolbar's sort menu, one way to order the results: how well a file matches the search")
        case .name: return String(localized: "Name", comment: "View > Sort By menu and the toolbar's sort menu, one way to order the results: the file's name")
        case .kind: return String(localized: "Kind", comment: "View > Sort By menu and the toolbar's sort menu, one way to order the results: the file's kind (image, video, text...)")
        case .folder: return String(localized: "Folder", comment: "View > Sort By menu and the toolbar's sort menu, one way to order the results: the folder a file is in")
        case .dateModified: return String(localized: "Date Modified", comment: "View > Sort By menu and the toolbar's sort menu, one way to order the results: by the date a file last changed, as the Finder names it")
        }
    }
    /// The direction a first click on its column header gives: names A to Z, the rest best,
    /// newest or largest first - Finder's rule.
    var ascendingFirst: Bool { self == .name || self == .kind || self == .folder }
}

@MainActor
@Observable
final class AppModel {
    /// `failed` carries WHICH half could not start. A store failure - the index needs disk space to
    /// finish its one-time upgrade, say - used to render as "Omni can't load its model" with a
    /// button to go pick a model folder, which is the wrong diagnosis and a remedy that cannot help.
    /// `repairingIndex` holds the index's files from the moment a refusal is seen until the repair's
    /// own reopen: `waitingForIndex` means a retry is asleep and any bootstrap may run, which is what a
    /// repair must never see beside it (recoverIndex).
    enum Phase: Equatable { case loadingModel, noModel, ready, failed(String), waitingForIndex(String), repairingIndex, indexNewer }

    /// Determinate launch progress (0...1) while phase == .loadingModel; nil once ready/failed
    /// (or before bootstrap has begun). Combined 50/50 from the store's row-load fraction and the
    /// engine's GPU materialization fraction - both real measurements (see bootstrap) - and, when the
    /// launch reads the vector file ahead, that load takes 0.8 of the bar and the read 0.2. Monotonic:
    /// only ever moves forward within one launch.
    ///
    /// NIL ALSO MEANS "NO HONEST TOTAL", and the launch screen then shows the indeterminate bar.
    /// The engine half is a fraction of a denominator read off the filesystem before loading
    /// starts; when that denominator cannot be established there is no position to draw, and a bar
    /// placed anyway is just an animation that happens to look like information. A spinner says "I
    /// am working and I do not know how long", which is the truth in that case.
    var loadingProgress: Double? = nil
    @ObservationIgnored private var storeLoadFrac = 0.0
    @ObservationIgnored private var engineLoadFrac = 0.0
    /// Denominator for the engine half, or nil when it could not be read - see expectedGPULoadBytes.
    @ObservationIgnored private var engineTotalBytes: Int? = nil
    /// The bar may APPROACH but never REACH the end while work is still running. The engine
    /// denominator is an estimate: it counts the weights and the persisted quant replica, but a
    /// store that materializes a bf16 base instead has no replica to count, so the real allocation
    /// can exceed it and the fraction clamps to 1. A bar sitting at exactly 100% through live work
    /// is the same defect this screen already had once, so the ceiling keeps it visibly short until
    /// the work is genuinely finished and the screen goes away.
    private static let launchBarCeiling = 0.99
    private func noteStoreLoadFrac(_ f: Double) { storeLoadFrac = max(storeLoadFrac, min(1, f)); refreshLoadingProgress() }
    private func noteEngineLoadFrac(_ f: Double) { engineLoadFrac = max(engineLoadFrac, min(1, f)); refreshLoadingProgress() }
    private func refreshLoadingProgress() {
        // No trustworthy denominator: leave it nil so the screen stays indeterminate.
        guard phase == .loadingModel, engineTotalBytes != nil else { return }
        // The index and the model load together; reading the vectors ahead comes after both. Its
        // slice is only reserved when the launch will actually do it.
        let load = 0.5 * storeLoadFrac + 0.5 * engineLoadFrac
        let combined = min(Self.launchBarCeiling, warmPlanned ? 0.8 * load + 0.2 * warmFrac : load)
        let before = loadingProgress ?? 0
        loadingProgress = max(before, combined)
        if omniPerfEnabled, Int(combined * 10) > Int(before * 10) {
            omniPerfLog(String(format: "launch bar %.0f%% (index %.0f%%, model %.0f%%, read %.0f%%)",
                               combined * 100, storeLoadFrac * 100, engineLoadFrac * 100, warmFrac * 100))
        }
    }
    @ObservationIgnored private var warmFrac = 0.0
    @ObservationIgnored private var warmPlanned = false
    private func noteWarmFrac(_ f: Double) { warmFrac = max(warmFrac, min(1, f)); refreshLoadingProgress() }
    /// The last stage of a launch: reading the vector file so the first search does not page it in.
    private(set) var warmingIndex = false
    /// How long a launch waits for that read before going ready anyway. It then carries on in the
    /// background. A launch that blocked on warm-up without a bound is what looked hung on an M2.
    private static let warmBudget: TimeInterval = 4
    /// Whether this Mac should read the vector file ahead at all: only when it fits comfortably in
    /// memory. Where it does not, the pages would be evicted again before the first search.
    private static func shouldPrefetchVectors(bytes: Int) -> Bool {
        bytes > 0 && bytes <= Int(ProcessInfo.processInfo.physicalMemory) / 4
    }
    /// Total GPU bytes this launch will materialize: the weights file. The denominator for the engine-side fraction.
    ///
    /// Nil when the weights cannot be sized. Returning 0 and letting the caller `max(1, ...)` it
    /// made the fraction `min(1, bytes / 1)`, i.e. 100% on the first sample - a full bar before any
    /// work had happened. An unknown total is not a total of one.
    private static func expectedGPULoadBytes(modelDir: URL) -> Int? {
        func size(_ url: URL) -> Int? {
            ((try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? Int).flatMap { $0 > 0 ? $0 : nil }
        }
        return size(modelDir.appendingPathComponent("model.safetensors"))
    }

    /// Close the open index before anything works on its files directly (repair, delete, move):
    /// the store holds the vector file's exclusive lock until close(), and a pass still running
    /// would keep writing to files being rewritten underneath it.
    private func releaseOpenIndex() {
        indexer?.cancel()
        indexer = nil
        indexGen += 1
        indexState = .idle
        serving.detach()
        link.responder.detach()
        link.served.embeds(with: nil)
        store?.close()
        store = nil
    }

    /// THE INDEX NEVER ASKS THE USER TO REPAIR IT. A refusal the data does not explain (the
    /// vector file held by another process, a volume not mounted, no room for an upgrade) waits
    /// and retries on its own. A refusal the data does explain is repaired when the repair is
    /// provable (VectorStore.repairIndex), and rebuilt from the user's files when it is not: the
    /// index is derived state, so a rebuild loses nothing but time, and a guess could hand rows
    /// their neighbour's vector without an error.
    private var indexRetryDelay: Double = 2
    private var indexRecoveryTried = false

    private func waitForIndex(_ why: String) {
        phase = .waitingForIndex(why)
        let delay = indexRetryDelay
        indexRetryDelay = min(30, indexRetryDelay * 2)
        Task {
            try? await Task.sleep(for: .seconds(delay))
            guard case .waitingForIndex = self.phase else { return }
            await self.bootstrap()
        }
    }

    private func recoverIndex(_ why: String) {
        guard let url = try? Self.indexURL() else { phase = .failed(why); return }
        // ONE REPAIR, AND NOTHING BESIDE IT. This wrote `.waitingForIndex`, the case a sleeping retry
        // tests, and the failed bootstrap's coalesced rerun ran at once: its open hit the same
        // refusal and started a second repair, which found the first had set indexRecoveryTried and
        // deleted the files. Reproduced with an index the repair could fix: `index rebuilt from
        // files`, every file embedded again. Every bootstrap now returns while this phase holds
        // (the repair's own reopen reads whatever they asked for), so no store opens against files
        // being repaired or deleted, and deleteIndexFiles never runs under an open store.
        phase = .repairingIndex
        releaseOpenIndex()
        Task {
            if let ms = Self.testArgument("repairDelayMs") as? String, let n = Int(ms) { try? await Task.sleep(for: .milliseconds(n)) }
            let outcome = await Task.detached(priority: .userInitiated) { VectorStore.repairIndex(at: url) }.value
            omniPerfLog("index repair outcome: \(outcome)")
            Self.testRefusalsLeft -= 1   // a refused index opens once a repair has run, and refuses until then
            switch outcome {
            case .repaired(let what) where !self.indexRecoveryTried:
                self.indexRecoveryTried = true
                omniPerfLog("index repaired: \(what)")
            case .nothingToDo where !self.indexRecoveryTried:
                // The bookkeeping is consistent, so what refused may not be the data: open once more.
                self.indexRecoveryTried = true
                omniPerfLog("index refused with consistent bookkeeping: \(why)")
            default:
                // Not provable, or still refusing after a repair: rebuild from the user's files.
                self.indexRecoveryTried = false
                let freed = await Task.detached(priority: .userInitiated) { VectorStore.deleteIndexFiles(at: url) }.value
                omniPerfLog("index rebuilt from files (freed \(freed) bytes): \(why)")
            }
            self.phase = .loadingModel
            await self.bootstrap()
        }
    }

    /// OFF by default. Stated in TEXT-score units when set - `VectorStore.relevanceFloor` scales it
    /// per kind, because a text query scores a photo on a different scale than a document.
    ///
    /// It shipped ON at 0.60 for one commit and that was wrong. The calibration behind 0.60 used
    /// queries built from documents' own text, which score far higher against this corpus than
    /// anything a person types: median top score 0.828 for those against 0.633 for real prose
    /// queries, a gap of 0.2 that the calibration set could not show. Measured against twelve
    /// ordinary queries on a live index, a 0.60 floor removed 74% of all results and returned
    /// NOTHING AT ALL for three of them ("vector index design" tops out at 0.590).
    ///
    /// And a floor cannot do the job it was wanted for anyway. The complaint that started this was
    /// junk base64 scoring 0.625 - which is ABOVE the best hit of legitimate queries like "swift
    /// concurrency" (0.562). No absolute cutoff separates those, because they are not separated on
    /// this axis. Junk needs path and content rules; this control is for a user who wants a
    /// stricter list, which is why it stays, with a picker, off.
    /// The default relevance floor: "All" (0). "Only strong matches" (0.5) in the filter menu is the
    /// other choice, a per-KIND floor (`VectorStore.relevanceFloor` scales it by the modality's own
    /// score range), not a flat cosine.
    ///
    /// OFF BY DEFAULT AGAIN (Han, 2026-10-16). On the labeled eval (Nano, the 115 queries whose
    /// answer is in the top 40) a 0.5 floor hid the answer for 27, 13 of them at rank 1 - "day trip
    /// to see the great buddha" at 0.48, a lecture's moment, a video's soundtrack. The weaker-match
    /// fold, which came after the floor went back to 0.5, keeps the list short instead: 4.2 of 120
    /// hits shown per query, 2 answers folded (roadmap.md, "The default floor").
    static let defaultMinScore = 0.0

    /// Cosine similarity is -1...1; the UI presents it as a 0...100% relevance, clamping the
    /// (rare, semantically-opposite) negative scores to 0. Filtering uses this same clamped
    /// value so the threshold matches what the user sees and never reads "below 0%".
    static func relevance(_ score: Float) -> Double { Double(max(0, min(1, score))) }

    var phase: Phase = .loadingModel
    /// The semantic (embedding) query - the free-text remainder after `key:value` qualifiers are
    /// stripped out by `applyParsedQuery`. This is what actually gets embedded and searched.
    var query: String = "" { didSet { refreshSearchFlags() } }
    /// The literal search-box text (what the user typed, qualifiers and all). `.searchable` binds to
    /// this; `query` is derived from it. Programmatic changes here are reflected in the field but do
    /// NOT re-parse (only user edits, routed through `applyParsedQuery`, do).
    var rawQuery: String = "" {
        didSet {
            refreshSearchFlags()
            // The box moved on from the row clicked: that query typed again later is a new search.
            if let run = lastHistoryRunQuery, run != rawQuery { lastHistoryRunQuery = nil }
        }
    }
    /// Whether the typeahead/autocomplete dropdown may open. True only while the user is editing the
    /// box directly; cleared on any PROGRAMMATIC box change (history replay, filter-menu sync, folder
    /// map) so restoring a query's text doesn't pop the suggestions. The `.searchable` suggestions
    /// closure reads this and returns nothing when false.
    var suggestionsAllowed = false
    /// A file used as the query (any modality - the embedding space is shared). When set, the active
    /// query is this file, not `query`. `similar` = doc-vs-doc "find similar" vs query-by-file.
    // `transient` marks a query whose file is an ephemeral temp copy (a dragged/pasted bitmap with no
    // real file on disk): the chip and search work as usual, but it is kept out of persisted History,
    // whose UUID temp path would never dedup and would dangle once the OS purges the temp dir.
    struct FileQuery: Equatable {
        var url: URL; var kind: FileKind; var similar: Bool
        var fromHistory: Bool = false; var transient: Bool = false
        /// The INDEXED path this query came from, when it came from one. Usually the same as
        /// `url.path`, but a Photos asset is materialised to a temp file first, so the file the
        /// user picked and the file we embed have different paths and only this knows the former.
        var sourcePath: String? = nil
        /// Pasted from the clipboard (Cmd-V into the window). The clip holding the same content
        /// is then not a result: it would always rank first, at the query's own score.
        var fromPasteboard: Bool = false
    }
    var fileQuery: FileQuery? = nil { didSet { refreshSearchFlags() } }
    /// Set by the paste command while the pasteboard is turned into a query.
    @ObservationIgnored var pastingFromClipboard = false
    /// Presented by the sidebar, triggered from anywhere that can add a source (see SourcePicker).
    var showPhotoPicker = false
    var showPhotoDenied = false
    var queryError: String? = nil   // a file query that couldn't be embedded (decode/missing)
    var rawResults: [SearchHit] = [] {   // kind/folder/ext/date filtered, score-sorted
        didSet {
            let has = !rawResults.isEmpty
            if has != hasResults {
                hasResults = has
                // The result controls arrive with the first results and then STAY (Han,
                // 2026-11-03): a box cleared and typed into again, or cleared and left, no longer
                // takes them out and puts them back. Each insertion was SwiftUI building and AppKit
                // tiling three toolbar items, ~185 ms of main thread over two frames; kept, a search
                // from an empty box costs 297 -> 110 ms (perf-script steps, interleaved). Before the
                // first search the toolbar is as it was. (A second's linger came first: journey
                // blocks over 100 ms 22.7 -> 19.7 a run; a clear then a pause still paid in full.)
                if has, !sortViewShown {
                    // Arriving: a frame later, and the sort/view group a frame after that (see
                    // resultControlsShown). Each re-reads the state, so a clear in between wins.
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
                        guard let self, self.hasResults else { return }
                        if !self.resultControlsShown { self.resultControlsShown = true }
                        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(16)) { [weak self] in
                            guard let self, self.hasResults, !self.sortViewShown else { return }
                            self.sortViewShown = true
                        }
                    }
                }
            }
            recomputeResults()
        }
    }
    /// `!rawResults.isEmpty`, STORED and written only when it changes. The window and the menu bar
    /// ask only this, and each new result set is a new array: reading `rawResults` itself re-ran
    /// them on every search (~500 ms of main thread per result set, measured).
    private(set) var hasResults = false
    /// The toolbar's result controls have appeared: set ONE FRAME after the first results, and kept
    /// (see `rawResults`). In the same display cycle that laid the results out, inserting them was one
    /// main-thread block of ~145-185 ms, 40% of it the toolbar building and tiling three items
    /// (testing.md, "UI stress"). Apart, the results draw first and the controls arrive in the next.
    private(set) var resultControlsShown = false
    /// And the sort/view group one cycle after the filter menu: SwiftUI builds each item's menus and
    /// segmented control as it appears, ~60-75 ms apiece, and together they were one ~146 ms block.
    private(set) var sortViewShown = false
    var searching = false {
        // A stats refresh skipped for this search is owed, and the one-shot callers (pass end,
        // tag batch, purge, folder removal) have no next tick to pay it - see refreshIndexStats.
        didSet {
            if oldValue, !searching, statsRefreshOwed, let store { statsRefreshOwed = false; refreshIndexStats(store) }
        }
    }
    @ObservationIgnored private var statsRefreshOwed = false
    /// The query text the currently displayed results actually correspond to. Lets the UI tell
    /// "results not ready for what you just typed" apart from "this query genuinely has no matches",
    /// so it never flashes "No matches" during the debounce/search window.
    private(set) var resolvedQuery = ""
    var selection: String? {           // the ACTIVE result path - drives Quick Look, Open, arrow nav
        didSet {
            // If Quick Look is already open, follow the selection like Finder does - arrowing
            // through results updates the live preview instead of leaving it on the old file.
            // Symmetric on purpose: the rule used to fire only when the selection MOVED, so every
            // path that nils it (a new query, clearing the file query, trashing the row, pruning to
            // the visible list) left the panel previewing a file that is no longer in the list -
            // and left previewURL non-nil, which re-opened the panel by itself the next time a
            // presenter mounted. Following the selection to nil closes it instead, in one place.
            if previewURL != nil {
                if let p = selection { showPreview(path: p) } else { previewURL = nil }
            }
            refreshSelectionOrdered()
            // A PDF hit's page (PDFPagePick), then its open-at-page phrase, worked out before the
            // open asks for them.
            if let p = selection, p != oldValue, searchHit(for: p) != nil {
                pickPage(for: p) { [weak self] in
                    if let h = self?.searchHit(for: p) { OpenAtHit.prefetch(p, locator: h.locator, snippet: h.snippet) }
                }
            }
        }
    }

    /// The search hit behind a result path, when it is one of the current results.
    func searchHit(for path: String) -> SearchHit? { rawResults.first { $0.path == path } }

    /// Open a result where it matched - a PDF at its page, a text file at its line - when the
    /// opening app can be told (OpenAtHit, issue #26); anything else opens as it always did.
    func openResult(_ path: String) {
        if RemotePath.isRemote(path) { openRemote(path); return }
        CloudStatus.watchDownload(path)
        if searchHit(for: path) != nil {
            pickPage(for: path) { [weak self] in
                guard let h = self?.searchHit(for: path) else { return }
                OpenAtHit.open(path, locator: h.locator, snippet: h.snippet)
            }
        } else {
            PhotoActions.open(path)
        }
    }

    /// WHICH PAGE A PDF HIT IS ON, for this query (PDFPagePick): a chunk spread over pages - a whole
    /// short PDF is one - showed and opened at the page holding most of it, whatever was asked. Picked
    /// when the row is selected or opened, once a result set; the hit's locator takes the page, so the
    /// row, Quick Look and the open agree. `then` runs on the main actor when the page is settled.
    private var pagePicked: Set<String> = []
    private var pagePickToken = ""
    private func pickPage(for path: String, then: @escaping @MainActor () -> Void) {
        guard path.lowercased().hasSuffix(".pdf"), !RemotePath.isRemote(path), let h = searchHit(for: path),
              h.locator.hasPrefix("Page "), let store, let engine, let qv = lastQueryVector else { then(); return }
        // The row's passage already names its page: the page of the words on screen is the one to open.
        guard passagePages["\(path)\u{1}\(h.chunkIndex)"] == nil else { then(); return }
        let pageVectors = passageRecovery?.windowVectors
        if pagePickToken != resultsToken { pagePickToken = resultsToken; pagePicked = [] }
        guard pagePicked.insert(path).inserted else { then(); return }
        let token = resultsToken
        Task.detached(priority: .userInitiated) { [weak self] in
            let page = FileExtractor.isDataless(path) ? nil
                : PDFPagePick.page(path: path, chunkIndex: h.chunkIndex, locator: h.locator, query: qv, store: store,
                                   embedder: engine, cache: pageVectors)
            await MainActor.run {
                if let self, let page, self.resultsToken == token,
                   let i = self.rawResults.firstIndex(where: { $0.path == path }), self.rawResults[i].locator != "Page \(page)" {
                    self.rawResults[i].locator = "Page \(page)"
                }
                then()
            }
        }
    }
    /// THE LINE UNDER A TEXT RESULT IS THE PART THAT MATCHED. The stored snippet is a chunk's first
    /// 220 characters, so the row showed the top of a ~1,800-character chunk whatever the query was
    /// about. Once a result set lands, the top text hits' chunks are recovered from their files
    /// (PassageRecovery: exact, key-checked) and each row takes the window of its chunk closest to
    /// the query (PassageWindow) - the same answer the served search gives an agent. Off the main
    /// actor, one result set at a time on its own queue, a newer one superseding; cached per query,
    /// so a live refresh while indexing re-applies the passages instead of flicking back to the
    /// stored opening. Open-at-the-match reads the snippet too, and is better for it: the phrase it
    /// hands Preview is now the matching one.
    @ObservationIgnored private var passageCache: [String: String] = [:]
    /// The page each PDF row's passage starts on (`Passage.locator`), by the same key: the row
    /// shows, opens and previews the page of the words it shows.
    @ObservationIgnored private var passagePages: [String: String] = [:]
    @ObservationIgnored private var passageCacheQuery = ""
    private static let passageQueue = DispatchQueue(label: "omni.result-passages", qos: .userInitiated)
    private static let latestPassageJob = OSAllocatedUnfairLock(initialState: 0)
    @ObservationIgnored private var passageJob = 0
    /// Rows the passage fill covers per result set: about two screens of the list.
    static let passageRows = 24

    func withPassages(_ hits: [SearchHit], resolved: String) -> [SearchHit] {
        if passageCacheQuery != resolved { passageCacheQuery = resolved; passageCache = [:]; passagePages = [:] }
        guard !passageCache.isEmpty else { return hits }
        return hits.map { h in
            let key = "\(h.path)\u{1}\(h.chunkIndex)"
            guard let t = passageCache[key] else { return h }
            let page = passagePages[key]
            guard h.snippet != t || (page != nil && h.locator != page) else { return h }
            var h = h; h.snippet = t
            if let page { h.locator = page }
            return h
        }
    }



    private func fillPassages(_ hits: [SearchHit], resolved: String) {
        guard let recovery = passageRecovery, let engine, let qv = lastQueryVector else { return }
        let width = Indexer.defaultSnippetLength
        let todo = hits.prefix(Self.passageRows).filter {
            $0.fileKind == FileKind.text.rawValue && !RemotePath.isRemote($0.path)
                && passageCache["\($0.path)\u{1}\($0.chunkIndex)"] == nil
        }
        guard !todo.isEmpty else { return }
        passageJob += 1
        let job = passageJob
        Self.latestPassageJob.withLock { $0 = job }
        let items = todo.map { (path: $0.path, chunk: $0.chunkIndex, locator: $0.locator) }
        // Once the user has stopped: instant search lands a result set per word, and only the one
        // they stop on is worth reading files for. 200 ms fired between words at typing speed (a
        // word every ~0.5 s) and re-rendered the list for each - +4-10% main-thread CPU over a typing
        // run; at 600 ms the passages arrive just after the pause, once per query.
        Self.passageQueue.asyncAfter(deadline: .now() + .milliseconds(600)) { [weak self] in
            // Superseded while it waited: a newer result set has its own job queued behind this one.
            let current = { Self.latestPassageJob.withLock({ $0 }) == job }
            guard current() else { return }
            // A forward of 16 windows at a time on the low lane, checking between them: a new search
            // stops this one within one short forward.
            let found = recovery.passages(items, query: qv, width: width, budgetMs: PassageRecovery.rowsBudgetMs, shed: false) { windows in
                var vecs: [[Float]] = []
                var i = 0
                while i < windows.count {
                    guard current() else { return nil }
                    let end = min(i + 16, windows.count)
                    vecs += engine.embedPassages(Array(windows[i ..< end]), waiting: false)
                    i = end
                }
                return vecs
            }
            guard current(), found.contains(where: { $0 != nil }) else { return }
            // An excerpt from inside the chunk reads as continued, as Mail and Spotlight show one.
            let out = zip(items, found).compactMap { it, p in
                p.map { (it, $0.opensChunk ? $0.text : "\u{2026}" + $0.text, $0.locator) }
            }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    guard let self, self.passageCacheQuery == resolved else { return }
                    for (it, text, page) in out {
                        let key = "\(it.path)\u{1}\(it.chunk)"
                        self.passageCache[key] = AppModel.oneLine(text)
                        if let page { self.passagePages[key] = page }
                    }
                    let updated = self.withPassages(self.rawResults, resolved: resolved)
                    if updated != self.rawResults { self.rawResults = updated }
                }
            }
        }
    }

    /// A passage on one line, the way the stored snippet is.
    nonisolated static func oneLine(_ s: String) -> String {
        s.split(whereSeparator: { $0.isNewline || $0 == "\t" }).joined(separator: " ")
    }

    /// The full multi-selection (result paths). `selection` is the active item within it; the set
    /// drives the row highlight and a multi-path copy. A plain click collapses both to one item.
    var selectedPaths: Set<String> = [] { didSet { refreshSelectionOrdered() } }
    /// Anchor for shift-click range selection (the last item picked by a plain or Cmd click).
    private var selectionAnchor: String?
    var previewURL: URL?               // drives Quick Look; set from the Space key and the menu
    private var lastQueryVector: [Float]?

    // MARK: - Folder embedding visualization (additive; never touches search/index state)
    /// The folder whose embedding map is being shown (sidebar selection). nil = no viz.
    var selectedFolderForViz: URL? = nil
    /// The settled 2D projection (raw coords); carries the per-point path/kind for hover + legend.
    /// Set once when the fit finishes (the UI shows the final layout, not an animation).
    private(set) var folderProjection: [ProjectionPoint] = []
    /// Where they are on the map, row by row, and what is on it.
    private(set) var folderMap: FolderMap?
    /// Embedding-space kNN graph for the current projection (row-major [count*k], nearest first) and
    /// its k. Reused by the click-to-highlight-neighbors UI - no recompute. Empty for tiny folders.
    private(set) var folderKNN: [Int32] = []
    private(set) var folderKNNk: Int = 0
    /// Bumped every time a new layout lands in `folderProjection`. The view keys its GPU buffer
    /// rebuild on this (file count alone is ambiguous - two folders can have the same count).
    private(set) var projectionGeneration = 0
    /// True while a projection fit is running (drives the spinner). False once the final layout lands.
    var folderProjectionFitting = false
    private var projectionTask: Task<Void, Never>?
    private var projectionCache: [URL: ProjectionResult] = [:]   // final layout + kNN per folder URL
    private var projectionTotals: [URL: Int] = [:]               // total files under each cached folder (for "N of M")
    private var projectionCacheOrder: [URL] = []                 // LRU order, oldest first
    private let projectionCacheCap = 6                           // bound: each entry is N points + N*k kNN
    /// Byte ceiling on retained layouts, on top of the entry count. Six entries is not a bound on
    /// anything real: a layout costs (points + k neighbors) per FILE, so six small folders retain a
    /// few MB and six 250k-file folders retain ~100x that. Scaled off the user's memory cap like
    /// every other budget here, with a floor so a tiny cap still keeps one map cached.
    private var projectionCacheByteBudget: Int {
        let capGB = Double(OmniMemoryBudget.capBytes) / 1_000_000_000
        return max(32 << 20, Int(capGB * 0.02 * 1_073_741_824))
    }
    /// Retained size of one layout: the point cloud plus its neighbor graph. Path/kind strings are
    /// not counted - those String instances are the store's own row strings, shared not copied.
    private static func projectionBytes(_ r: ProjectionResult) -> Int {
        r.points.count * MemoryLayout<ProjectionPoint>.stride + r.knn.count * MemoryLayout<Int32>.stride
            + (r.map.map { $0.positions.count * 13 + $0.field.count * 4 } ?? 0)   // a position, a place in the order, a flag
    }
    private var folderMapRefitPending = false                    // map refit deferred until the folder stops indexing
    /// Files under the currently shown folder before map subsampling (caption shows "N of M" when M > N).
    private(set) var folderProjectionTotal = 0

    /// Refit the embedding map for the selected folder if a refit was deferred while it indexed, now
    /// that no pass touches it. Called from index/reconcile completions.
    private func refitFolderMapIfPending() {
        guard folderMapRefitPending, let url = selectedFolderForViz,
              indexState != .indexing, !activeRoots.contains(url.path), !folderProjectionFitting else { return }
        folderMapRefitPending = false
        selectFolderForVisualization(url)
    }

    /// Insert a fitted layout, evicting the least-recently-used folder over the cap. Browsing many large
    /// folders otherwise retained every one's full point cloud + kNN graph for the whole session.
    private func cacheProjection(_ url: URL, _ result: ProjectionResult, total: Int) {
        if projectionCache[url] == nil { projectionCacheOrder.append(url) }
        else { touchProjection(url) }
        projectionCache[url] = result
        projectionTotals[url] = total
        // Evict oldest-first until BOTH bounds hold. Never down to zero: the last entry is the
        // folder on screen, whose points `folderProjection` is holding anyway - dropping it would
        // free nothing and cost a refit on the next glance.
        var held = projectionCache.values.reduce(0) { $0 + Self.projectionBytes($1) }
        let budget = projectionCacheByteBudget
        while projectionCacheOrder.count > 1,
              projectionCacheOrder.count > projectionCacheCap || held > budget {
            let evict = projectionCacheOrder.removeFirst()
            if let r = projectionCache[evict] { held -= Self.projectionBytes(r) }
            projectionCache[evict] = nil   // re-fit on return is debounced + GPU-gated; map only, never retrieval
            projectionTotals[evict] = nil
        }
    }

    /// Drop every cached layout except the folder currently selected. Called when the map stops
    /// being on screen (the user typed a query, or picked a non-folder view): browsing folders is
    /// how the cache fills, and once the map is gone the browse history is retained for a return
    /// that may never come. The SELECTED folder is kept because clearing the query is meant to put
    /// its map straight back with no refit - that promise is the whole reason the cache exists.
    func trimProjectionCacheToCurrent() {
        let keep = selectedFolderForViz
        guard projectionCacheOrder.contains(where: { $0 != keep }) else { return }
        for u in projectionCacheOrder where u != keep { projectionCache[u] = nil; projectionTotals[u] = nil }
        projectionCacheOrder.removeAll { $0 != keep }
    }
    private func touchProjection(_ url: URL) {
        if let i = projectionCacheOrder.firstIndex(of: url) { projectionCacheOrder.append(projectionCacheOrder.remove(at: i)) }
    }
    /// Collapse near-identical results (not just byte-identical copies) into one stack. Defaults
    /// ON. Byte-identical collapsing is not optional - it can only ever be right - but the near
    /// tier is a judgement call on a similarity threshold, so it stays escapable.
    var groupNearDuplicates: Bool = UserDefaults.standard.object(forKey: "omni.groupNearDuplicates") as? Bool ?? true {
        didSet {
            guard oldValue != groupNearDuplicates else { return }
            OmniPrefs.set(groupNearDuplicates, forKey: "omni.groupNearDuplicates")
            // Turning the near tier ON needs vectors that were never fetched; reload, don't just
            // recompute against an empty cache.
            loadGroupingInputs(for: rawResults, token: resultsToken)
            recomputeResults()
        }
    }
    /// LANDMARK budget for the folder map: the rows the quadratic layout work (UMAP kNN + force,
    /// PCA SVD) runs on. The kNN GEMM is O(L^2 * dim) and builds large distance tiles, so leaving L
    /// unbounded is what lets a big folder lag or freeze a low-RAM Mac. Files beyond the budget are
    /// no longer dropped - they are PLACED relative to the landmark layout (linear, memory-bounded
    /// tiles), so every file still gets a dot (up to mapTotalPointCap).
    var mapPointBudget: Int {
        let capGB = Double(OmniMemoryBudget.capBytes) / 1_000_000_000
        let bytesPerPoint = Double(max(256, engineDim) * 4 * 5)   // X + centered copy + transient temps
        let n = Int(capGB * 0.12 * 1_073_741_824 / bytesPerPoint) // give the map ~12% of the cap
        // The ceiling scales with the USER'S cap (anchored so the default 6 GB keeps the tuned 15k), since the kNN
        // tiles + force buffers are what the cap is bounding: quadratic in landmarks (~0.3s at 15k / 2s at 60k on
        // an M3 Ultra, ~10x that on a base M-series GPU).
        let ceiling = max(5_000, min(60_000, Int(capGB / 6.0 * 15_000)))
        return max(2_000, min(n, ceiling))
    }

    /// Ceiling on TOTAL dots in the map (landmarks + placed rest). Placement cost is linear and its
    /// GEMM is tiled, so this bound is about what the map RETAINS per dot, not the layout math.
    ///
    /// It used to be dominated by the store pull: the whole folder's vectors came back as one
    /// [n*dim] host buffer, 3 KB per file, which is why the bound sat at ~126k files on the default
    /// 6 GB cap and a 259k-file home folder drew fewer than half its files ("N of M"). The pull now
    /// streams (FolderVectors.tile), so that term is gone and what is left is the per-dot state that
    /// genuinely stays alive: the projection points, the neighbour graph, the view's position/colour
    /// arrays and the Metal buffers - measured at ~176 B/dot in UMAP mode, ~20x smaller. At the
    /// default cap that puts the ceiling past 2M files, i.e. every file on any realistic index, while
    /// still scaling down for someone who has pinned the cap low.
    var mapTotalPointCap: Int {
        let capGB = Double(OmniMemoryBudget.capBytes) / 1_000_000_000
        // points(40) + kNN k=15(60) + view positions/colours(40) + Metal buffers(24) + path/kind refs(32)
        let bytesPerPoint = 176.0
        let n = Int(capGB * 0.06 * 1_073_741_824 / bytesPerPoint)
        return max(mapPointBudget, n)
    }

    var canIndex: Bool { phase == .ready && !(crawlRoots.isEmpty && photoSources.isEmpty) }

    // MARK: - Selected-result actions (shared by the context menu, the File menu, and key handlers)

    var hasSelection: Bool { selection != nil }

    /// Every selected result path in result order (falls back to the active item).
    /// The selection in RESULT order, for menu items that act on all of it. Public twin of
    /// `selectedPathsOrdered`, which is private because it is also the share sheet's input; a menu
    /// needs the same list to count and label itself ("Transcribe 3 Items"). Non-contiguous
    /// selections work by construction - this filters `results` by membership, so it never assumes
    /// the selected rows are adjacent.
    var selectedPathsForMenu: [String] { selectedPathsOrdered }

    private var selectedPathsOrdered: [String] { selectionOrdered }
    /// The selection in result order, STORED. Derived from `results` on every read, it made the
    /// Share button, its tooltip and the File menu depend on every new result set, selection or
    /// not. Recomputed when the selection or the results change, and written only when it differs.
    private(set) var selectionOrdered: [String] = []
    private func refreshSelectionOrdered() {
        let ordered = selectedPaths.isEmpty ? [] : results.filter { selectedPaths.contains($0.path) }.map(\.path)
        let next = ordered.isEmpty ? (selection.map { [$0] } ?? []) : ordered
        if next != selectionOrdered { selectionOrdered = next }
        let menu = MenuSelection(
            hasSelection: selection != nil,
            count: next.count,
            pathsCount: selectedPaths.count,
            trashCount: selectedPaths.reduce(0) { $0 + (ResultPath.isVirtual($1) ? 0 : 1) },
            transcribable: Transcribe.candidates(next).count,
            taggable: selectionIsTaggable,
            enclosingFolder: selection.flatMap { ResultPath.isVirtual($0) ? nil : ($0 as NSString).deletingLastPathComponent },
            reveal: PhotoActions.revealTitle(paths: next),
            removal: next.contains { !ResultPath.isVirtual($0) } ? .trash : (next.contains(where: ResultPath.isShot) ? .delete : .none))
        if menu != menuSelection { menuSelection = menu }
    }

    /// What the menu bar and the toolbar SHOW about the selection, stored and written only when it
    /// changes. They used to read the selection itself, so every arrow press rebuilt the whole menu
    /// bar three times over (selection, selectedPaths, the ordered list - one notification each):
    /// ~115 ms of the ~280 a press cost, measured. Moving between two files of the same kind in the
    /// same folder changes nothing here, and so touches neither. Whatever needs the actual paths
    /// (an action, the share picker) reads them when it runs.
    struct MenuSelection: Equatable {
        var hasSelection = false
        /// The selection in result order (falls back to the active item), as Share and Open count it.
        var count = 0
        /// `selectedPaths.count`: what "Copy N Paths" names.
        var pathsCount = 0
        /// The files among them, which "Move N Items to Trash" names: what goes to the Trash.
        var trashCount = 0
        var transcribable = 0
        var taggable = false
        /// The active item's folder, nil for a Photos asset. Whether it can be ignored also depends
        /// on the roots, which `canIgnoreFolder` reads when the menu is built.
        var enclosingFolder: String?
        /// "Show in Finder", or where a selection that is no file on this Mac is shown.
        var reveal = String(localized: "Show in Finder", comment: "File menu: shows the selected file in the Finder")
        /// What Command-Delete does to the selection: its files go to the Trash, and nothing else
        /// of it is touched; shots alone, which are no files, are deleted once confirmed; a Photos
        /// asset or a linked Mac's file, nothing.
        enum Removal { case trash, delete, none }
        /// The start is what an empty selection reads, as every field's is: a start of its own was
        /// a change at the first search, the menu bar's body once more (ui.md, "Titles by selection").
        var removal = Removal.none
        var removalTitle: String {
            removal == .delete ? String(localized: "Delete\u{2026}", comment: "File menu and a result's context menu: deletes the selected screenshots after a confirmation")
                : (trashCount > 1 ? String(localized: "Move \(trashCount) Items to Trash", comment: "File menu and a result's context menu, as the Finder words it; the number is 2 or more files")
                   : String(localized: "Move to Trash", comment: "File menu and a result's context menu, as the Finder words it: one file"))
        }
    }
    private(set) var menuSelection = MenuSelection()

    /// `canIgnoreEnclosingFolder` for a folder already known (see `MenuSelection.enclosingFolder`).
    func canIgnoreFolder(_ folder: String) -> Bool { !roots.contains { $0.path == folder } }
    /// Every selected result as a file URL, in result order (falls back to the active item). The
    /// share picker shares the whole selection, the same set Open/Reveal/Copy/Trash act on.
    var selectedURLsOrdered: [URL] { selectedPathsOrdered.filter { !RemotePath.isRemote($0) }.map { URL(fileURLWithPath: $0) } }
    /// Open every selected result - Finder opens a whole selection on Return / double-click.
    /// A Photos asset opens in Photos.app; there is nothing else to open it with.
    func openSelected() { for p in selectedPathsOrdered { openResult(p) } }
    /// Reveal every selected result, all highlighted in one window (in Photos for an asset).
    func revealSelected() { PhotoActions.reveal(paths: selectedPathsOrdered) }
    func findSimilarSelected() { if let p = selection { searchBySimilar(to: p) } }

    /// Search by a result, whichever kind it is. A Photos asset has to be written out first - the
    /// query path embeds a FILE - so this is async; a plain file runs straight through, and so does
    /// a shot of the screen history, by its path: the search takes the vector the index holds.
    func searchBySimilar(to path: String) {
        if RemotePath.isRemote(path) { searchBySimilarRemote(path); return }
        if !PhotoLibrary.isPhotoPath(path) {
            setFileQuery(URL(fileURLWithPath: path), similar: true, sourcePath: path); return
        }
        Task { @MainActor in
            guard let url = await PhotoActions.materialized(path) else {
                queryError = String(localized: "That photo couldn\u{2019}t be read from your Photos library.", comment: "Shown in place of results when a search by a photo could not start")
                return
            }
            // The temp export is what gets embedded; `path` is the photos:// row in the index, and
            // it is that row which must not come back as its own answer.
            setFileQuery(url, similar: true, sourcePath: path)
        }
    }

    /// Quick Look a result. A Photos asset or a shot of the screen history is written to a temp
    /// file first (Quick Look needs a real file), which is why this is not just a `previewURL` write.
    func showPreview(path: String) {
        if RemotePath.isRemote(path) { previewRemote(path); return }
        if !PhotoLibrary.isPhotoPath(path), !ResultPath.isShot(path) {
            let url = URL(fileURLWithPath: path)
            showPreview(url)
            // At the page or moment that matched, once the panel has the file (Moment).
            if let h = searchHit(for: path) { Moment.applyToQuickLook(url, locator: h.locator) }
            return
        }
        previewRequest &+= 1
        let request = previewRequest
        Task { @MainActor in
            var fake: URL?
            if let file = Self.testArgument("photoPreviewFile") as? String {   // an export that takes a while, with no library
                try? await Task.sleep(for: .seconds(1)); fake = URL(fileURLWithPath: file)
            }
            guard let url = await (fake == nil ? PhotoActions.materialized(path) : fake), previewRequest == request else { return }
            showPreview(url)
        }
    }
    /// Move files to the Trash (reversible). Drops them from the visible results at once; the index
    /// catches the deletion through the file-system watcher.
    /// Bumped whenever something removes files behind a browser's back - a trash, an ignore rule.
    /// The browsers keep their own `entries`, which `rawResults` pruning does not touch, so without
    /// this a trashed file stayed on screen until the next indexing refresh (up to 30 s away).
    private(set) var browserReloadTick = 0
    /// What the folder browser last put on screen (folder, row paths). Written only under
    /// OMNI_PERF_LOG, for the perf script's `dumpui`, which compares it with the disk.
    @ObservationIgnored var browserListingForPerf: (folder: String, paths: [String]) = ("", [])
    func requestBrowserReload() { browserReloadTick &+= 1 }

    /// After a watcher reconcile: reload the folder on screen if any changed path is in it, is it,
    /// or is above it (a rename or move of an ancestor). The browser otherwise only polls while a
    /// pass runs, and a reconcile finishes in milliseconds - measured by a chaos run, the listing
    /// never reloaded through 150 changes inside the folder on screen.
    private func reloadBrowserIfTouched(_ paths: [String]) {
        // Recents lists the newest index stamps, and every reconcile writes some.
        if filterRecents { requestBrowserReload(); return }
        guard let shown = filterFolder?.path else { return }
        let inside = shown + "/"
        if paths.contains(where: { $0 == shown || $0.hasPrefix(inside) || shown.hasPrefix($0 + "/") }) {
            requestBrowserReload()
        }
    }

    func moveToTrash(_ paths: [String]) {
        // A Photos asset is not a file Omni may move: deleting it means deleting it from the
        // library (and from every synced device). That belongs in Photos.app, not here.
        // A shot of the screen history is no file either, and is Omni's own: deleted, once
        // confirmed, when shots are all that is selected. Beside files it is left where it is, as
        // a Photos asset is: "Move 3 Items to Trash" moves three files and deletes nothing.
        let shots = paths.filter(ResultPath.isShot)
        let paths = paths.filter { !ResultPath.isVirtual($0) }   // nor a linked Mac's file
        guard !paths.isEmpty else {
            if !shots.isEmpty { deleteScreenshots(atPaths: shots) }
            return
        }
        let set = Set(paths)
        NSWorkspace.shared.recycle(paths.map { URL(fileURLWithPath: $0) }, completionHandler: nil)
        rawResults.removeAll { set.contains($0.path) }
        requestBrowserReload()          // the browsers hold their own rows; prune those too
        selectedPaths.subtract(set)
        if let s = selection, set.contains(s) { selection = selectedPaths.first }
        if let a = selectionAnchor, set.contains(a) { selectionAnchor = nil }
        // Drop them from the index now, off the main actor, so a later search can't resurface a
        // trashed file before the file-system watcher reconciles the deletion. deletePaths rebuilds
        // the in-memory search index for the batch and is idempotent, so the watcher's eventual pass
        // over the same paths is a harmless no-op. .userInitiated (not background) so it lands before
        // the user's next query - the store's serial queue then orders it ahead of that search.
        if let store {
            Task.detached(priority: .userInitiated) {
                store.deletePaths(set)
                await MainActor.run { self.refreshIndexStats(store) }
            }
        }
    }
    /// Move the whole current selection to the Trash.
    func moveSelectedToTrash() { moveToTrash(selectedPathsOrdered) }
    /// Copy every selected path (in result order, newline-separated). Falls back to the active item.
    func copySelectedPaths() {
        let ordered = results.filter { selectedPaths.contains($0.path) }.map { $0.path }
        let paths = ordered.isEmpty ? (selection.map { [$0] } ?? []) : ordered
        guard !paths.isEmpty else { return }
        // A shot by its link, which an agent pasted it gives to read_file: its path is no file.
        OmniPasteboard.copy(paths.map(ScreenShots.served).joined(separator: "\n"))
    }

    // MARK: - Result selection (single + multi)

    /// What a drag that starts on `path` carries, Finder's rule: the whole selection, in result
    /// order, when `path` is part of it; otherwise `path` alone, which becomes the selection.
    func dragPaths(for path: String) -> [String] {
        if selectedPaths.contains(path) || selection == path, !selectionOrdered.isEmpty { return selectionOrdered }
        selectSingle(path)
        return [path]
    }

    /// Command-C on selected files, Finder-style: the files themselves, so a paste in a Finder
    /// folder copies them, plus their paths as text for a paste into a text field. Copy Path
    /// (Option-Command-C) stays text-only, like Finder's Copy as Pathname.
    func copySelectedFiles() {
        let paths = selectionOrdered
        guard !paths.isEmpty else { return }
        if paths.count == 1, LinkedPlaces.of(paths[0])?.kind == "clipboard" { copyRemoteClip(paths[0]); return }
        let text = paths.map(ScreenShots.served).joined(separator: "\n")
        let shots = paths.filter(ResultPath.isShot)
        guard !shots.isEmpty else {
            OmniPasteboard.copyFiles(paths.filter { !ResultPath.isVirtual($0) }.map { URL(fileURLWithPath: $0) }, text: text)
            return
        }
        // A shot is copied as the picture file it is written out to; off the main thread.
        Task { @MainActor in
            let files = await Task.detached(priority: .userInitiated) {
                paths.compactMap { p in
                    ResultPath.isShot(p) ? ShotActions.file(p) : ResultPath.isVirtual(p) ? nil : URL(fileURLWithPath: p)
                }
            }.value
            OmniPasteboard.copyFiles(files, text: text)
        }
    }

    /// Make `path` the sole selection - a plain click or an arrow-key move.
    func selectSingle(_ path: String) {
        selection = path; selectedPaths = [path]; selectionAnchor = path
    }
    /// Select every file in a stack at once, with the representative active. The members are not
    /// rows of `results` (only the representative is), so this is the one way to get a whole stack
    /// into the selection - which every multi-item action then treats like any Finder multi-select.
    func selectPaths(_ paths: [String]) {
        guard let first = paths.first else { return }
        selectedPaths = Set(paths); selection = first; selectionAnchor = first
    }
    /// Cmd-click: add/remove `path`; it becomes the active item (or hands off when removed).
    func toggleSelection(_ path: String) {
        if selectedPaths.contains(path) {
            selectedPaths.remove(path)
            if selection == path { selection = selectedPaths.first }
        } else {
            selectedPaths.insert(path); selection = path
        }
        selectionAnchor = path
    }
    /// Shift-click: select the contiguous range (in result order) from the anchor to `path`.
    func extendSelection(to path: String) {
        let r = results
        guard let anchor = selectionAnchor ?? selection,
              let a = r.firstIndex(where: { $0.path == anchor }),
              let b = r.firstIndex(where: { $0.path == path }) else { selectSingle(path); return }
        selectedPaths = Set(r[(a <= b ? a...b : b...a)].map { $0.path })
        selection = path                       // keep the anchor; the clicked end is now active
    }
    /// Apply a rubber-band (marquee) drag's hit set as the live selection. Called on every drag tick,
    /// so it is cheap and idempotent. Keeps `selection` (the active item that drives Quick Look and a
    /// following shift-click) on a member of the set - the existing active item if it is still inside
    /// the rectangle, else the topmost hit in result order - and pins the anchor there too.
    func applyMarqueeSelection(_ paths: Set<String>) {
        // Called on every drag tick; an unchanged set must not notify every row and the menu bar.
        if selectedPaths != paths { selectedPaths = paths }
        if selection == nil || !paths.contains(selection!) {
            selection = results.first { paths.contains($0.path) }?.path
        }
        selectionAnchor = selection
    }
    /// Select every result (Cmd-A / context menu).
    func selectAllResults() {
        let r = results
        guard !r.isEmpty else { return }
        selectedPaths = Set(r.map { $0.path })
        if selection == nil { selection = r.first?.path }
        selectionAnchor = selection
    }

    // MARK: - Back / forward navigation (Finder-style session history)

    /// One stop in this session's view trail: a search (the text-box string OR a file query) plus the
    /// result that was active there. Filters and sort are encoded as qualifiers inside `rawQuery`, so
    /// restoring the box restores them too. Not persisted - this is the back/forward trail for the
    /// current session only, distinct from the sidebar's recents/bookmarks.
    struct NavEntry: Equatable {
        var rawQuery: String          // text-box string ("" when fileQuery is set)
        var fileQuery: FileQuery?     // a file / find-similar query, if that's the active mode
        var selection: String?        // the active result path at this stop
        /// Identity of the SEARCH alone (ignoring which result was selected within it).
        var searchKey: String { fileQuery.map { "f|\($0.url.path)|\($0.similar)" } ?? "q|\(rawQuery)" }
    }
    // The trail is bookkeeping no view reads, so it is NOT observed: every search appends to
    // `navBack` and clears `navForward`, and an observed array notifies on every write - `removeAll()`
    // on an empty one included - which re-ran the toolbar and rebuilt the whole menu bar on every
    // result set. Views read `canGoBack` / `canGoForward`, stored and written only when they flip.
    @ObservationIgnored private var navBack: [NavEntry] = [] {
        didSet { if canGoBack != !navBack.isEmpty { canGoBack = !navBack.isEmpty } }
    }
    @ObservationIgnored private var navForward: [NavEntry] = [] {
        didSet { if canGoForward != !navForward.isEmpty { canGoForward = !navForward.isEmpty } }
    }
    @ObservationIgnored private var navCurrent: NavEntry?
    // The searchToken of the in-flight back/forward re-run, or nil when not navigating. Tying it to the
    // token (not a bare bool) closes a race: if the user starts a new search before the navigated one
    // settles, search() bumps searchToken, the nav search's continuation bails its `token == searchToken`
    // guard and never reaches applyResults - so a bare flag would leak true and corrupt the trail. With a
    // token, applyResults only consumes the nav restore when the SETTLING search is the navigated one.
    @ObservationIgnored private var navApplyingToken: Int?
    @ObservationIgnored private var pendingNavSelection: String?    // selection to restore once that navigated search settles

    private(set) var canGoBack = false
    private(set) var canGoForward = false

    /// The view the user is looking at right now, or nil if the box is empty (nothing to record).
    private func currentNavEntry() -> NavEntry? {
        if let fq = fileQuery { return NavEntry(rawQuery: "", fileQuery: fq, selection: selection) }
        guard !rawQuery.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return NavEntry(rawQuery: rawQuery, fileQuery: nil, selection: selection)
    }

    /// Record the current view as a new stop. No-op mid-navigation or when nothing changed. Starting a
    /// new search here clears the forward trail (you branched) - exactly like a browser or Finder.
    func captureNavStop() {
        guard navApplyingToken == nil, let entry = currentNavEntry() else { return }
        if let cur = navCurrent {
            if cur == entry { return }
            navBack.append(cur)
            if navBack.count > 100 { navBack.removeFirst(navBack.count - 100) }   // bound the trail
        }
        navCurrent = entry
        navForward.removeAll()
    }

    /// Browse into a folder (or out of browsing, with nil). The browsed folder IS `filterFolder`:
    /// it already scopes the search through `folderPrefix`, already writes `in:"<path>"` into the
    /// box, and that box string is what a `NavEntry` carries - so back and forward walk folders
    /// without a second history. Selecting a folder used to only draw its embedding map, which
    /// left the search unscoped and told a reader nothing about the folder's contents.
    func enterFolder(_ url: URL?) {
        linkedScope = nil
        showsClipboardOff = false
        if showsScreenshotsOff { showsScreenshotsOff = false }
        selectFolderForVisualization(nil)        // browsing takes the empty-result region
        browsedPhotoSource = nil                 // one browser at a time
        setFilterRecentsQuietly(false)           // the assignment below rewrites the box once
        if !filterFolderNames.isEmpty {          // an `in:name` scope is a folder scope too: it stayed beside this one
            suppressFilterEffects = true
            filterFolderNames = []
            suppressFilterEffects = false
        }
        filterFolder = url                       // re-runs the search and rewrites the box
        captureNavStop()
    }

    /// The folder whose listing is ON SCREEN, which is not always the one that was asked for.
    ///
    /// The toolbar title used to read `filterFolder` - set synchronously the instant a sidebar row
    /// is clicked - while the listing arrives a query later. On a big folder that gap is hundreds
    /// of milliseconds, and the title changing first tells the reader they are already somewhere
    /// they are not. The browser publishes what it has actually rendered; the title follows THAT.
    var browsingFolderShown: URL? = nil

    /// The Photos source currently being browsed, or nil.
    ///
    /// Its own property rather than a value in `filterFolder`, which is a `URL`: a photo source is
    /// addressed by a synthetic key (`photos://all`), and `URL(string:)?.path` throws that away -
    /// it is a host, not a path. The store's `folderPrefix` is a plain String prefix test, so the
    /// key works there directly.
    var browsedPhotoSource: PhotoLibrary.Source? = nil

    /// Browse a Photos source. Selecting one used to do NOTHING - the sidebar's `onChange` handled
    /// `.folder` and let `.photos` fall through - so the row highlighted and the pane did not move.
    func enterPhotoSource(_ source: PhotoLibrary.Source) {
        linkedScope = nil
        showsClipboardOff = false
        if showsScreenshotsOff { showsScreenshotsOff = false }
        selectFolderForVisualization(nil)
        setFilterRecentsQuietly(false)
        filterFolder = nil                 // the browsers share one region; the last click wins
        browsedPhotoSource = source
    }

    /// `in:Recents`: the search is scoped to the `recentsLimit` files indexed most recently, the way
    /// `filterFolders` scopes it to folders - and like the browsed folder, it is also what puts the
    /// Recents listing on screen when there is no query. A smart folder: replayed from history it
    /// searches whatever is recent then, not what was recent when it was saved.
    var filterRecents = false {
        didSet {
            // As `filterFolders`: this Mac's Recents and a linked Mac are two different places.
            if filterRecents, linkedScope != nil { linkedScope = nil }
            if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) }
        }
    }

    private func setFilterRecentsQuietly(_ on: Bool) {
        guard filterRecents != on else { return }
        suppressFilterEffects = true
        filterRecents = on
        suppressFilterEffects = false
    }

    /// How many files Recents lists (Settings > History > Index): 100, 500 or 1000.
    static let recentsLimits = [100, 500, 1000]
    var recentsLimit: Int = {
        let v = UserDefaults.standard.integer(forKey: "omni.recentsLimit")
        return AppModel.recentsLimits.contains(v) ? v : 100
    }() {
        didSet {
            OmniPrefs.set(recentsLimit, forKey: "omni.recentsLimit")
            if filterRecents, hasQuery { search() }   // a different Recents is a different scope
        }
    }

    /// Browse Recents, which also scopes the search to it (`in:Recents` in the box), exactly as
    /// entering a folder does. Removing the chip searches everything.
    func enterRecents() {
        linkedScope = nil
        showsClipboardOff = false
        if showsScreenshotsOff { showsScreenshotsOff = false }
        selectFolderForVisualization(nil)
        browsedPhotoSource = nil
        suppressFilterEffects = true
        filterFolders = []
        suppressFilterEffects = false
        filterRecents = true               // rewrites the box and re-runs a query that is there
        captureNavStop()
    }

    // MARK: - Clipboard history (docs/clipboard.md)

    /// Where clips are written: Omni's Application Support folder, or beside the index for a run
    /// isolated by `-omni.dbDir`, so a test never writes into the user's history.
    /// Fixed for the process: it depends only on launch arguments.
    nonisolated static let clipboardDirectory: URL = {
        if isolatedByLaunchArgument, let index = try? indexURL() {
            return index.deletingLastPathComponent().appendingPathComponent("Clipboard", isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Omni/Clipboard", isDirectory: true)
    }()

    @ObservationIgnored private lazy var clipboardHistory = ClipboardHistory(directory: Self.clipboardDirectory)
    @ObservationIgnored private var clipboardMonitor: ClipboardMonitor?
    @ObservationIgnored private var clipboardPruneTimer: Timer?

    /// Capture is opt-in; a user who never turned it on has no clipboard folder at all.
    var clipboardEnabled: Bool = UserDefaults.standard.bool(forKey: "omni.clipboard.enabled")

    var clipboardRetentionDays: Int = {
        let d = UserDefaults.standard
        return d.object(forKey: "omni.clipboard.retentionDays") == nil ? 30 : d.integer(forKey: "omni.clipboard.retentionDays")
    }() {
        didSet {
            if !isIsolatedRun { OmniPrefs.set(clipboardRetentionDays, forKey: "omni.clipboard.retentionDays") }
            pruneClipboard()
        }
    }

    /// Whether the clipboard folder exists. It is crawled while it does, on or off, so deleting a
    /// clip in the browser or by retention always reaches the index.
    private(set) var clipboardFolderExists = FileManager.default.fileExists(atPath: AppModel.clipboardDirectory.path)

    /// The Clipboard row was clicked while there is nothing to show: capture off and no clips.
    var showsClipboardOff = false

    /// The roots of a pass: the folders the watcher follows, and the screenshots, which no folder
    /// holds (the indexer asks the screen history for them: ScreenShots).
    /// `roots` stays the user's folders alone, which is what the sidebar, Settings, the Go menu
    /// and the served root check list.
    var crawlRoots: [URL] {
        var all = watchedRoots
        if screenshotsRootExists { all.append(Self.screenshotsDirectory) }
        return all
    }

    /// The folders the indexer crawls and the watcher follows: the user's, plus the clipboard history.
    private var watchedRoots: [URL] {
        var all = roots
        if clipboardFolderExists { all.append(Self.clipboardDirectory) }
        return all
    }

    /// Clips on disk. STORED, and recounted off the main thread when it can have changed: counting
    /// lists the folder, 7 ms at 3,000 clips, and the sidebar row's context menu - which macOS builds
    /// on every render - reads it twice.
    private(set) var clipboardClipCount = 0
    /// The clip holding what is on the clipboard now, if it was recorded.
    var clipboardCurrentPath: String? { clipboardMonitor?.current?.url.path }

    var clipboardHasClips: Bool { (folderFileCounts[Self.clipboardDirectory.path] ?? 0) > 0 || clipboardClipCount > 0 }

    /// Recount the clips on disk. Called where the folder changes: launch, a stored clip, Clear,
    /// retention, and whenever the indexed count under the folder moves (which is how a clip deleted
    /// in the browser or the Finder reaches it).
    private func recountClipboard() {
        let history = clipboardHistory
        Task.detached(priority: .utility) {
            let n = history.count
            await MainActor.run { if self.clipboardClipCount != n { self.clipboardClipCount = n } }
        }
    }

    /// Launch: resume capture if it is on, and apply retention.
    func startClipboard() {
        if clipboardEnabled { startClipboardMonitor() }
        pruneClipboard()
        recountClipboard()
        clipboardPruneTimer?.invalidate()
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pruneClipboard() }
        }
        RunLoop.main.add(t, forMode: .common)
        clipboardPruneTimer = t
    }

    func setClipboardEnabled(_ on: Bool) {
        guard on != clipboardEnabled else { return }
        clipboardEnabled = on
        if !isIsolatedRun { OmniPrefs.set(on, forKey: "omni.clipboard.enabled") }
        if on {
            try? FileManager.default.createDirectory(at: Self.clipboardDirectory, withIntermediateDirectories: true)
            startClipboardMonitor()
            refreshClipboardFolder()
            if showsClipboardOff { showsClipboardOff = false; enterFolder(Self.clipboardDirectory) }
        } else {
            clipboardMonitor?.stop()
            clipboardMonitor = nil
        }
    }

    private func startClipboardMonitor() {
        guard clipboardMonitor == nil else { return }
        let m = ClipboardMonitor(history: clipboardHistory)
        m.onStored = { [weak self] _ in self?.refreshClipboardFolder(); self?.recountClipboard() }
        m.start()
        clipboardMonitor = m
    }

    /// The folder appeared or went away: the watcher and the next pass follow it.
    private func refreshClipboardFolder() {
        let exists = FileManager.default.fileExists(atPath: Self.clipboardDirectory.path)
        guard exists != clipboardFolderExists else { return }
        clipboardFolderExists = exists
        restartWatcher()
        if exists { requestIndexPass() }
    }

    private func pruneClipboard() {
        let days = clipboardRetentionDays, history = clipboardHistory
        guard days > 0 else { return }
        Task.detached(priority: .utility) {
            if history.prune(olderThanDays: days) > 0 { await MainActor.run { self.recountClipboard() } }
        }
    }

    /// Delete every clip, its rows with it. The watcher would remove the rows as the files go, but
    /// not once the folder has left the crawl, so they are deleted here the way a removed folder's
    /// are.
    func clearClipboardHistory() {
        let dir = Self.clipboardDirectory
        let history = clipboardHistory
        let recreate = clipboardEnabled
        clipboardClipCount = 0
        // Delete and recreate IN ORDER, on one task. With the delete detached and the recreate on the
        // main thread, the delete usually ran second and left capture on with no folder.
        //
        // The rows go in the same task, after the files and before the folder is recreated, and
        // NOT behind a running pass. They used to be queued as a folder removal with a discarding
        // cancel, which threw away the pass's finished batch and re-walked every folder. Nothing
        // can put them back: with capture on the folder is watched and its delete events remove
        // any row a pass stores for a clip it read first; with capture off no pass walks it.
        let store = self.store
        Task.detached(priority: .userInitiated) {
            try? history.clear()
            store?.deleteUnderFolder(dir.path)
            if recreate { try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
            await MainActor.run {
                self.recountClipboard()
                if let store, self.store === store {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                }
            }
        }
        if !clipboardEnabled {
            clipboardFolderExists = false
            restartWatcher()
        }
    }

    /// A QUERY MADE FROM THE CLIPBOARD IS NEVER ANSWERED BY ITS OWN CLIP. Pasting text into the box
    /// or an image into the window searches with exactly what the newest clip holds, so that clip
    /// would rank first at the query's own score, above the document the text was copied from.
    /// Excluded: the clip of the current clipboard content, when the query is a paste or its text
    /// is that clip's text. Compared against what the monitor stored, never by reading the
    /// pasteboard again, which macOS may gate behind a prompt.
    private func clipboardSelfPath(resolved: String) -> String? {
        guard let current = clipboardMonitor?.current else { return nil }
        if let fq = fileQuery { return fq.fromPasteboard ? current.url.path : nil }
        guard let text = current.text else { return nil }
        func norm(_ s: String) -> String {
            s.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        }
        return norm(text) == norm(resolved) ? current.url.path : nil
    }

    /// The Clipboard row: browse the folder, or show that capture is off when there is nothing to
    /// browse.
    func enterClipboard() {
        // SCOPED EITHER WAY. With capture off this used to clear the scope and only raise the
        // off screen, so the row stayed selected while a query searched EVERYTHING - session logs
        // under ~/.openclaw answering a search "in" the Clipboard. Scoped to the folder, a query
        // finds what the clipboard holds, which is nothing.
        enterFolder(Self.clipboardDirectory)
        if !(clipboardEnabled || clipboardHasClips) { showsClipboardOff = true }
    }

    // MARK: - Screenshots (docs/screenshots.md)

    /// A folder of Omni's own: under Application Support, or beside the index for a run isolated by
    /// `-omni.dbDir`. Fixed for the process.
    private nonisolated static func ownFolder(_ name: String) -> URL {
        if isolatedByLaunchArgument, let index = try? indexURL() {
            return index.deletingLastPathComponent().appendingPathComponent(name, isDirectory: true)
        }
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? URL(fileURLWithPath: NSTemporaryDirectory())
        return support.appendingPathComponent("Omni/" + name, isDirectory: true)
    }

    /// The pictures written for a drag out of the timeline. An isolated run's are its own: they are
    /// removed with their shots, and the temporary folder is the user's Omni's too.
    nonisolated static let shotDragDirectory = isolatedByLaunchArgument ? ownFolder("omni-shots")
        : FileManager.default.temporaryDirectory.appendingPathComponent("omni-shots", isDirectory: true)

    /// Every shot, as video. Omni's own data: never crawled.
    nonisolated static let screenHistoryDirectory = ownFolder("Screen History")
    /// The benchmark's: a run as far as it got, the last finished report, and reports on their way (ProfilingService).
    nonisolated static let benchmarkDirectory = ownFolder("Benchmark")
    /// One for the process: the recorder writes it, the indexer, the timeline and the served
    /// surfaces read it. Known to the indexer from its first use (ScreenShots), which is before any
    /// pass can name its root.
    nonisolated static let screenHistory: ScreenHistory = {
        let history = ScreenHistory(history: screenHistoryDirectory, stills: ownFolder("Screenshots"))
        ScreenShots.add(history)
        return history
    }()
    /// THE ROOT THE INDEXED SHOTS ARE UNDER, each at the path its picture file had until 0.20.2
    /// (`<root>/<day>/<day time> <App> - <Title>.heic`). No folder is there: a shot's picture is
    /// its frame in the screen history, and becomes a file only when it is dragged out or exported.
    nonisolated static let screenshotsDirectory = URL(fileURLWithPath: screenHistory.root, isDirectory: true)

    /// What no linked Mac is given: the clipboard history, which no served surface returns. The
    /// screenshots are served like the user's files, to this Mac's agents and to linked Macs (Han,
    /// 2026-11-10).
    nonisolated static let unsharedFolders = [clipboardDirectory.path]
    nonisolated static func isUnshared(_ path: String) -> Bool {
        unsharedFolders.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    /// An isolated run carries the app's bundle id, and with it the app's Screen Recording grant:
    /// it reads the setting and records the real screen only when its own arguments say so
    /// (`-omni.screenshots.enabled`, `-omni.screenshots.capture`). Its shots are fed (`shotfeed`).
    private nonisolated static func screenshotsArgument(_ key: String) -> Bool? {
        guard isolatedByLaunchArgument else { return nil }
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        return (args[key] as? NSString)?.boolValue ?? false
    }
    private nonisolated static let screenshotsMayCapture = screenshotsArgument("omni.screenshots.capture") ?? true

    @ObservationIgnored private var screenRecorder: ScreenRecorder?
    @ObservationIgnored private var screenshotsPruneTimer: Timer?

    /// Recording is opt-in; a user who never turned it on has neither folder.
    var screenshotsEnabled: Bool = AppModel.screenshotsArgument("omni.screenshots.enabled")
        ?? UserDefaults.standard.bool(forKey: "omni.screenshots.enabled")

    var screenshotsRetentionDays: Int = {
        let d = UserDefaults.standard
        return d.object(forKey: "omni.screenshots.retentionDays") == nil ? 30 : d.integer(forKey: "omni.screenshots.retentionDays")
    }() {
        didSet {
            if !isIsolatedRun { OmniPrefs.set(screenshotsRetentionDays, forKey: "omni.screenshots.retentionDays") }
            pruneScreenshots()
        }
    }

    /// Apps never recorded, by bundle id: their windows are left out of every shot, and no shot is
    /// taken while one of them is in front (ScreenRecorder.setExcluded). Omni is one of them from
    /// the start, shown in the list like any other (Han, 2026-11-16): its own results would
    /// otherwise be found again by the picture of them.
    var screenshotsExcludedApps: [String] = AppModel.storedExcludedApps() {
        didSet {
            guard screenshotsExcludedApps != oldValue else { return }
            if !isIsolatedRun { OmniPrefs.set(screenshotsExcludedApps, forKey: "omni.screenshots.excludedApps") }
            screenRecorder?.setExcluded(Set(screenshotsExcludedApps))
        }
    }

    /// A list in the app's settings; a comma-separated argument for an isolated run.
    /// A list saved before Omni was in it gains Omni once (`excludedAppsHasOmni`); taken out after
    /// that, it stays out.
    private nonisolated static func storedExcludedApps() -> [String] {
        let defaults = UserDefaults.standard
        let stored = defaults.object(forKey: "omni.screenshots.excludedApps")
        let own = Bundle.main.bundleIdentifier ?? "io.hanxiao.omni"
        var list = (stored as? [String])
            ?? (stored as? String)?.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty } ?? []
        if !defaults.bool(forKey: "omni.screenshots.excludedAppsHasOmni") {
            if !list.contains(own) { list.insert(own, at: 0) }
            if !isolatedByLaunchArgument {
                OmniPrefs.set(list, forKey: "omni.screenshots.excludedApps")
                OmniPrefs.set(true, forKey: "omni.screenshots.excludedAppsHasOmni")
            }
        }
        return list
    }

    func excludeFromScreenshots(_ app: URL) {
        guard let id = Bundle(url: app)?.bundleIdentifier, !screenshotsExcludedApps.contains(id) else { return }
        screenshotsExcludedApps.append(id)
    }

    /// Bytes the screen history takes. STORED: finding out walks a folder
    /// (`refreshScreenshotsDiskUse`, asked for by Settings and after anything that deletes).
    private(set) var screenshotsDiskBytes: Int?

    func refreshScreenshotsDiskUse() {
        let history = Self.screenHistory
        Task.detached(priority: .utility) {
            let bytes = history.diskUse()
            await MainActor.run { if self.screenshotsDiskBytes != bytes { self.screenshotsDiskBytes = bytes } }
        }
    }

    /// A root of every pass while there is a screen history, recording on or off, so a shot that
    /// retention took leaves the index. STORED: finding out asks the disk.
    private(set) var screenshotsRootExists = AppModel.screenHistoryOnDisk()

    private nonisolated static func screenHistoryOnDisk() -> Bool {
        FileManager.default.fileExists(atPath: screenHistoryDirectory.path) || screenHistory.stillsPending
    }

    /// The Screenshots row was clicked while there is nothing to show: recording off and no shots.
    var showsScreenshotsOff = false

    /// What macOS allows, as the recorder last found it. nil until it has looked.
    private(set) var screenshotsAccess: Bool?

    /// Why recording is on, allowed, and storing nothing: what the recorder was last told by the
    /// system or the disk, two looks in a row. nil while it works.
    private(set) var screenshotsFailure: String?

    /// The history holds at least one shot. STORED: finding out lists a folder.
    private(set) var screenshotsHasShots = false

    /// Moves when the history changes (a shot stored, retention, Clear). The timeline reloads on it.
    private(set) var screenshotsRevision = 0

    /// Launch: take in what 0.20.2 left, resume recording if it is on, and apply retention.
    func startScreenshots() {
        takeInScreenshotFiles()
        if screenshotsEnabled { startScreenRecorder() }
        pruneScreenshots()
        refreshScreenshotsHasShots()
        screenshotsPruneTimer?.invalidate()
        let t = Timer(timeInterval: 3600, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.pruneScreenshots() }
        }
        RunLoop.main.add(t, forMode: .common)
        screenshotsPruneTimer = t
    }

    func setScreenshotsEnabled(_ on: Bool) {
        guard on != screenshotsEnabled else { return }
        screenshotsEnabled = on
        if !isIsolatedRun { OmniPrefs.set(on, forKey: "omni.screenshots.enabled") }
        if on {
            try? FileManager.default.createDirectory(at: Self.screenHistoryDirectory, withIntermediateDirectories: true)
            // macOS asks the user once, in its own dialog. From an isolated run only when its
            // arguments let it record the real screen. Off the main thread: the call asks a system
            // service.
            if Self.screenshotsMayCapture { DispatchQueue.global(qos: .userInitiated).async { _ = CGRequestScreenCaptureAccess() } }
            startScreenRecorder()
            refreshScreenshotsRoot()
            if showsScreenshotsOff { showsScreenshotsOff = false }
        } else {
            screenRecorder?.stop()
            screenRecorder = nil
            if screenshotsAccess != nil { screenshotsAccess = nil }
            if screenshotsFailure != nil { screenshotsFailure = nil }
        }
    }

    private func makeScreenRecorder() -> ScreenRecorder {
        ScreenRecorder(history: Self.screenHistory, excluded: Set(screenshotsExcludedApps),
                       onStored: { [weak self] stored in self?.screenshotsStored(stored) },
                       onAccess: { [weak self] allowed in
                           guard let self, self.screenshotsAccess != allowed else { return }
                           self.screenshotsAccess = allowed
                       },
                       onFailure: { [weak self] failure in
                           guard let self, self.screenshotsEnabled, self.screenshotsFailure != failure else { return }
                           self.screenshotsFailure = failure
                       })
    }

    /// `shotdecline:<seconds>` (perf script).
    func perfDeclineScreenshots(retryAfter: Double) { screenRecorder?.declineForScript(retryAfter: retryAfter) }

    /// `shotfail:<text>` (perf script).
    func perfFailScreenshots(_ text: String) { screenRecorder?.failForScript(text) }

    private func startScreenRecorder() {
        guard screenRecorder == nil else { return }
        let r = makeScreenRecorder()
        if Self.screenshotsMayCapture { r.start() }
        screenRecorder = r
    }

    /// Shots were stored. The ones to index go to the indexer by their paths, through the queue a
    /// changed file's path takes: no folder is watched for them.
    private func screenshotsStored(_ stored: [ScreenHistory.Recorded]) {
        if !screenshotsHasShots { screenshotsHasShots = true }
        screenshotsRevision += 1
        let paths = stored.compactMap(\.path)
        guard !paths.isEmpty else { return }
        refreshScreenshotsRoot()
        handleFSChange(paths)
    }

    /// The screen history appeared or went away: the passes' roots follow it.
    private func refreshScreenshotsRoot() {
        let exists = Self.screenHistoryOnDisk()
        guard exists != screenshotsRootExists else { return }
        screenshotsRootExists = exists
        restartWatcher()
    }

    @ObservationIgnored private var takingInScreenshotFiles = false
    private static let screenshotFilesQueue = DispatchQueue(label: "omni.screenshots.files", qos: .utility)

    /// THE UPDATE FROM 0.20.2, which kept a picture file beside the video for every indexed shot:
    /// each shot takes its file's path as its own and the files are deleted (ScreenHistory.
    /// migrateStills). At every launch, files or none, since a launch killed after the folder was
    /// set aside has only that to finish. Until it is done no pass removes a shot's row; a pass
    /// that starts meanwhile asks again here, and one follows when it is done, for the shots whose
    /// files were gone.
    private func takeInScreenshotFiles() {
        guard !takingInScreenshotFiles else { return }
        takingInScreenshotFiles = true
        let history = Self.screenHistory
        Self.screenshotFilesQueue.async {
            let t0 = Date()
            let result = history.migrateStills()
            let line: String? = switch result {
            case .none: nil
            case .done(let kept, let dropped): String(format: "shot-files taken in kept=%d dropped=%d ms=%.0f", kept, dropped, Date().timeIntervalSince(t0) * 1000)
            case .failed(let why): "shot-files not taken in: \(why)"
            }
            if let line { omniPerfLog(line); Self.rootLog.info("\(line, privacy: .public)") }
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    self.takingInScreenshotFiles = false
                    self.refreshScreenshotsRoot()
                    if case .done = result {
                        self.refreshScreenshotsHasShots()
                        if self.screenshotsDiskBytes != nil { self.refreshScreenshotsDiskUse() }
                        self.requestIndexPass()
                    }
                }
            }
        }
    }

    private func refreshScreenshotsHasShots() {
        let history = Self.screenHistory
        Task.detached(priority: .utility) {
            let has = !history.isEmpty
            await MainActor.run {
                guard self.screenshotsHasShots != has else { return }
                self.screenshotsHasShots = has
                self.link.responder.placesMayHaveMoved()
            }
        }
    }

    private func pruneScreenshots() {
        let days = screenshotsRetentionDays, history = Self.screenHistory
        guard days > 0 else { return }
        let store = self.store, queries = unsavedQueryImages
        Task.detached(priority: .utility) {
            let cutoff = Date().timeIntervalSince1970 - Double(days) * 86_400
            ShotDragFile.forget([(0, cutoff)], queries: queries)
            guard let paths = history.prune(olderThan: cutoff) else { return }
            // The rows by path through the sliced delete, as a deleted span's go.
            if !paths.isEmpty { store?.deletePaths(Set(paths)) }
            omniPerfLog("shot-prune paths=\(paths.count)")
            await MainActor.run {
                self.screenshotsRevision += 1
                self.refreshScreenshotsHasShots()
                self.refreshScreenshotsRoot()
                if self.screenshotsDiskBytes != nil { self.refreshScreenshotsDiskUse() }
                if let store, self.store === store, !paths.isEmpty {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                }
            }
        }
    }

    /// Delete every shot: the history and the rows of the indexed ones, in order on one task, as
    /// Clear does for the clipboard.
    func clearScreenshots() {
        let dir = Self.screenshotsDirectory, history = Self.screenHistory
        let store = self.store, queries = unsavedQueryImages
        if screenshotsHasShots { screenshotsHasShots = false }
        Task.detached(priority: .userInitiated) {
            history.clear()
            ShotDragFile.forget([(0, .greatestFiniteMagnitude)], queries: queries)
            store?.deleteUnderFolder(dir.path)
            await MainActor.run {
                self.screenshotsRevision += 1
                self.refreshScreenshotsRoot()
                if self.screenshotsDiskBytes != nil { self.refreshScreenshotsDiskUse() }
                if let store, self.store === store {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                }
            }
        }
    }

    /// Delete the shots of a span, on one display or (nil) on all: the history first, then the
    /// rows of the indexed ones, in order on one task. The rows go by path through the sliced
    /// delete (`deletePaths`), as a file moved to the Trash does.
    func deleteScreenshots(from: Double, to: Double, display: UInt32?) {
        deleteScreenshots([(from, to, display)])
    }

    /// Delete the shots behind results, asked for from a result's menu or with Command-Delete.
    /// Nothing brings a shot back, so it asks first, as the timeline's Delete does.
    /// `confirmed`: the perf script's, which has nobody to answer.
    func deleteScreenshots(atPaths paths: [String], confirmed: Bool = false) {
        let history = Self.screenHistory
        Task { @MainActor in
            let shots = await Task.detached(priority: .userInitiated) { paths.compactMap { history.shot(atPath: $0) } }.value
            guard let first = shots.first else { return }
            let alert = NSAlert()
            if shots.count == 1 {
                alert.messageText = String(localized: "Delete this screenshot?", comment: "Alert before one screenshot of the screen history is deleted")
                alert.informativeText = Date(timeIntervalSince1970: first.time).formatted(date: .abbreviated, time: .standard)
            } else {
                alert.messageText = String(localized: "Delete \(shots.count) screenshots?", comment: "Alert before several screenshots of the screen history are deleted; the number is 2 or more")
            }
            alert.addButton(withTitle: String(localized: "Delete", comment: "Alert button: deletes the screenshots"))
            alert.addButton(withTitle: String(localized: "Cancel", comment: "Alert button"))
            alert.buttons.first?.hasDestructiveAction = true
            if !confirmed {   // not inside this job: ModalPrompt
                guard await ModalPrompt.response(alert) == .alertFirstButtonReturn else { return }
            }
            let gone = Set(paths)
            selectedPaths.subtract(gone)
            if let s = selection, gone.contains(s) { selection = selectedPaths.first }
            if let a = selectionAnchor, gone.contains(a) { selectionAnchor = nil }
            deleteScreenshots(shots.map { ($0.time, $0.time, $0.display) })
        }
    }

    private func deleteScreenshots(_ spans: [(from: Double, to: Double, display: UInt32?)]) {
        let history = Self.screenHistory, store = self.store, queries = unsavedQueryImages
        Task.detached(priority: .userInitiated) {
            let t0 = Date()
            // ALL THE SPANS IN ONE DELETE: a segment is written again once, however many of the
            // selected shots are in it. One at a time, forty results of one hour wrote that hour's
            // segment again forty times (ScreenHistory.delete(_:)).
            let deleted = history.delete(spans.map { ScreenHistory.Span(from: $0.from, to: $0.to, display: $0.display) })
            ShotDragFile.forget(spans.map { ($0.from, $0.to) }, queries: queries)
            let t1 = Date()
            if !deleted.paths.isEmpty { store?.deletePaths(Set(deleted.paths)) }
            omniPerfLog(String(format: "shot-delete shots=%d paths=%d lost=%d history_ms=%.0f rows_ms=%.0f", deleted.shots,
                               deleted.paths.count, deleted.lost, t1.timeIntervalSince(t0) * 1000, Date().timeIntervalSince(t1) * 1000))
            guard deleted.shots > 0 || !deleted.paths.isEmpty else { return }
            await MainActor.run {
                self.screenshotsRevision += 1
                self.refreshScreenshotsHasShots()
                if self.screenshotsDiskBytes != nil { self.refreshScreenshotsDiskUse() }
                if let store, self.store === store, !deleted.paths.isEmpty {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                }
            }
        }
    }

    nonisolated static func openScreenRecordingSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    /// The Screenshots row: the timeline, or that recording is off when there is nothing to show.
    /// Scoped to the folder either way, as the Clipboard row is.
    func enterScreenshots() {
        enterFolder(Self.screenshotsDirectory)
        if !(screenshotsEnabled || screenshotsHasShots) { showsScreenshotsOff = true }
    }

    /// The shot the timeline is to open at, held until the timeline takes it.
    @ObservationIgnored private var screenshotTarget: ScreenHistory.Shot?
    /// Moves when a target is set: a timeline already on screen goes there.
    var screenshotTargetTick = 0
    /// The same for a linked Mac's timeline: the shot's path there.
    @ObservationIgnored var linkedShotTarget: String?

    func takeScreenshotTarget() -> ScreenHistory.Shot? {
        defer { screenshotTarget = nil }
        return screenshotTarget
    }

    /// Open or Reveal on a shot's result: the timeline at that moment. A shot has no file for
    /// another app to open or for Finder to show. The lookup may read a segment's table, so it is
    /// off the main thread.
    func showScreenshot(_ path: String) {
        let history = Self.screenHistory
        Task { @MainActor in
            let shot = await Task.detached(priority: .userInitiated) { history.shot(atPath: path) }.value
            screenshotTarget = shot
            clearSearch()
            enterScreenshots()
            if shot != nil { screenshotTargetTick &+= 1 }
            omniPerfLog("shot-show found=\(shot != nil) path=\((path as NSString).lastPathComponent.prefix(19))")
        }
    }

    /// Record a prepared session instead of the screen (the `shotfeed` script step): PNG frames in
    /// name order, 5 s apart, the first `hoursAgo` back from now. `<n>[!] <App> - <Title>.png`; a
    /// "!" after the number marks the shot the user stopped on.
    func feedScreenshots(from dir: URL, hoursAgo: Double, apart: Double = 0) {
        try? FileManager.default.createDirectory(at: Self.screenHistoryDirectory, withIntermediateDirectories: true)
        refreshScreenshotsRoot()
        let recorder = screenRecorder ?? makeScreenRecorder()
        recorder.feed(dir, start: Date().timeIntervalSince1970 - hoursAgo * 3600, apart: apart) { stored, indexed in
            omniPerfLog("shotfeed stored=\(stored) indexed=\(indexed)")
        }
    }

    /// The newest `limit` files by index time, off the main thread on the browse connection.
    func recentFiles(limit: Int = 100) async -> [VectorStore.IndexedChild] {
        guard let store else { return [] }
        return await Task.detached(priority: .userInitiated) { store.recentlyIndexed(limit: limit) }.value
    }

    /// The contents of a Photos source, newest first.
    ///
    /// `listMatching` and not a search: browsing is a LISTING, there is no query vector, and it
    /// already orders by mtime with path as the deterministic tiebreak. Capped, because a library
    /// can hold tens of thousands of assets and every hit carries a filled snippet.
    func photoSourceHits(_ source: PhotoLibrary.Source, cap: Int = 1000) async -> [SearchHit] {
        guard let store else { return [] }
        var f = SearchFilter()
        f.folderPrefix = source.key
        return await Task.detached(priority: .userInitiated) {
            store.listMatching(filter: f, topK: cap)
        }.value
    }

    /// What the folder browser lists: the children of `folder` the INDEX knows about, never the
    /// raw directory. Runs the pass on a detached worker because it walks the whole live-file
    /// table, which is 2.6M entries on this machine.
    func indexedChildren(of folder: URL) async -> (files: [URL], folders: [URL]) {
        guard let store else { return ([], []) }
        let path = folder.path
        return await Task.detached(priority: .userInitiated) {
            let found = store.indexedChildren(ofFolder: path)
            return (found.files.map { URL(fileURLWithPath: $0) },
                    found.folders.map { URL(fileURLWithPath: $0) })
        }.value
    }

    /// Clear the search: text, chips, every filter, and the results. Bound to Escape.
    ///
    /// One call, because there is one query: the chips, the qualifier bar and the store filter are
    /// all projections of `rawQuery`, so clearing has to go through the same door a parse does or
    /// the projections survive their source. `applyParsedQuery("")` is that door.
    func clearSearch() {
        fileQuery = nil
        queryError = nil
        literalQuery = false
        applyParsedQuery("")      // rawQuery, semantic text, chips and every filter field at once
        rawResults = []
        searchToken += 1          // an in-flight search cannot repopulate the list behind us
        searching = false
    }

    /// The folder browser's rows, with the facts its columns show. Off the main actor.
    func indexedChildrenDetailed(of folder: URL, aggregates: Bool = true) async -> [VectorStore.IndexedChild] {
        guard let store else { return [] }
        let path = folder.path
        return await Task.detached(priority: .userInitiated) {
            store.indexedChildrenDetailed(ofFolder: path, aggregates: aggregates)
        }.value
    }

    /// The subfolder counts the listing deliberately skipped, fetched second. See
    /// `indexedChildrenDetailed(ofFolder:aggregates:)` for why they are split.
    func folderCounts(under folder: URL) async -> [String: (count: Int, newest: Double, oldest: Double)] {
        guard let store else { return [:] }
        let path = folder.path
        return await Task.detached(priority: .utility) { store.folderCounts(under: path) }.value
    }

    /// Indexed folders matching what has been typed into Go to Folder.
    func indexedFolders(matching needle: String) async -> [URL] {
        guard let store, needle.count >= 2 else { return [] }
        return await Task.detached(priority: .userInitiated) {
            store.indexedFolders(matching: needle).map { URL(fileURLWithPath: $0) }
        }.value
    }

    /// The folder one level up from whatever is being browsed - Finder's Enclosing Folder. Nil at a
    /// root, because going above an indexed root lands somewhere with nothing in it.
    var enclosingFolder: URL? {
        guard let folder = filterFolder, !roots.contains(folder) else { return nil }
        let parent = folder.deletingLastPathComponent()
        return parent.path == "/" || parent == folder ? nil : parent
    }

    /// Content tags for the rows the Tags column is showing. Only called when it is on.
    ///
    /// FOLDER-SCOPED, not a path list: `browseTags` is one statement on the store's read-only
    /// connection, where `storedTags(paths:)` is a prepared lookup per file on the writer's serial
    /// queue. With the column on, that lookup ran on every folder switch and waited behind whatever
    /// the indexer was writing - the same wait the listing itself was moved off.
    func tags(inFolder folder: URL) async -> [String: [String]] {
        guard let store else { return [:] }
        let path = folder.path
        return await Task.detached(priority: .userInitiated) { store.browseTags(inFolder: path) }.value
    }

    /// Draw the embedding map for ANY folder, in the layout the caller picked.
    ///
    /// The map is not a property of the indexed ROOTS - `VectorStore.vectorsUnderFolder` takes a
    /// path PREFIX, so it has always been recursive and has always worked for a subfolder. All
    /// that was missing was a way to ask for one.
    ///
    /// `filterFolder` is cleared first: browsing WINS the empty-result region (`showsFolderBrowser` is checked
    /// before `showsFolderViz`), so a map asked for while a folder is browsed would fit and never be seen.
    ///
    /// It deliberately does NOT touch the sidebar selection. Selecting a folder means BROWSE, and
    /// the selection change would call `enterFolder` straight back over the map.
    func showMap(of url: URL) {
        // Every browser that comes before the map on the pane goes with the folder scope, or the fit
        // runs on the GPU unseen behind Recents, a Photos source or a linked Mac.
        linkedScope = nil
        browsedPhotoSource = nil
        setFilterRecentsQuietly(false)
        filterFolder = nil
        selectFolderForVisualization(url)
    }

    /// One active filter, shown as a chip inside the search field. A PROJECTION of
    /// `activeQualifiers`, never a second source of truth: the canonical query string stays the
    /// one thing history and back/forward replay, and the chips are how it is read and edited.
    struct SearchToken: Identifiable, Hashable {
        let key: String        // canonical qualifier key: type, ext, in, date, score, sort...
        let value: String
        let negated: Bool
        var id: String { "\(negated ? "-" : "")\(key):\(value)" }

        /// The KEY has to be in the text. A chip renders as a plain capsule - SwiftUI drops the
        /// `systemImage` from a token's `Label` on macOS, measured - so nothing else says whether
        /// `image` means `type:image` or a tag called "image". No space after the colon, and a
        /// path shows its last component only, because the field's width is fixed (see CLAUDE.md:
        /// the toolbar will not grow on Tahoe) and every character costs one of the query's.
        var label: String {
            let shown = key == "in" ? SpecialFolder.name(forPath: value) : value
            return "\(negated ? "-" : "")\(key):\(SearchToken.elided(shown))"
        }

        /// Long values are elided in the MIDDLE, and the string is cut here rather than left to
        /// the chip.
        ///
        /// Two reasons it cannot be left alone. SwiftUI truncates a token at the TAIL when it runs
        /// out of room, and the tail is exactly where a generated folder tree carries its meaning:
        /// this index holds six siblings named
        /// `defense_yiyic_sentiment140_1k_..._epsilon0.05_delta0.0001`, differing only after
        /// character 90, so all six render as the same `in:defense_yiyic_sentiment...` chip and
        /// the reader cannot tell which folder the search is scoped to. And the field's width is
        /// fixed (the toolbar will not grow on Tahoe), so a 112-character name would otherwise eat
        /// the whole box. `truncationMode(.middle)` on the token's `Text` is not the fix - a token
        /// chip already drops the `systemImage` off a `Label`, so its content modifiers are not
        /// something to rely on.
        static func elided(_ s: String, max n: Int = 24) -> String {
            guard s.count > n else { return s }
            let head = (n - 1) / 2 + (n - 1) % 2
            return s.prefix(head) + "\u{2026}" + s.suffix(n - 1 - head)
        }
        var queryText: String { "\(negated ? "-" : "")\(key):\(AppModel.quoteIfNeeded(value))" }
    }

    /// Typing that has not finished a word. The text is taken VERBATIM as the semantic query and
    /// the existing chips are kept: nothing is promoted until a space or Return ends the word, so
    /// `type:i` stays correctable instead of becoming a chip made from half a word. `rawQuery` is
    /// still kept canonical, because that string is what history and back/forward replay.
    func setSemanticText(_ text: String) {
        engine?.noteInteractive()
        query = text
        let parts = searchTokens.map(\.queryText) + (text.isEmpty ? [] : [text])
        rawQuery = parts.joined(separator: " ")
        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { literalQuery = false }
    }

    /// Re-parse what is in the box, promoting any finished qualifier to a chip. Used when a word
    /// ends and on Return.
    func promoteQualifiers() { applyParsedQuery(rawQuery) }

    /// The filters, as chips for the search field. STORED, not computed: the token field mutates
    /// the collection it is bound to and keeps state beside it, so a projection recomputed on
    /// every read desynchronises it - the chips vanished the moment the reader typed after them.
    /// Kept in step with `activeQualifiers`, which remains the source of truth.
    private(set) var searchTokens: [SearchToken] = []

    private func syncSearchTokens() {
        let next = activeQualifiers.map { SearchToken(key: $0.key, value: $0.value, negated: $0.negated) }
        if next != searchTokens { searchTokens = next }
    }

    /// Deleting a chip in the field clears that filter. Rebuilds the canonical query from the
    /// chips that survived plus the semantic text and re-parses it, rather than reaching into the
    /// individual filter properties - one path in, one path out, and the round trip stays the
    /// thing history replays.
    func setSearchTokens(_ kept: [SearchToken]) {
        // Only a REMOVAL is a user action. The field writes the collection back on its own account
        // as it re-renders, and treating an echo as an edit rebuilt the query from stale state.
        guard kept.count < searchTokens.count else { return }
        let parts = kept.map(\.queryText) + (query.isEmpty ? [] : [query])
        applyParsedQuery(parts.joined(separator: " "))
        search()
    }

    func goBack() {
        guard let prev = navBack.popLast() else { return }
        if let cur = navCurrent { navForward.append(cur) }
        applyNavEntry(prev)
    }

    func goForward() {
        guard let next = navForward.popLast() else { return }
        if let cur = navCurrent { navBack.append(cur) }
        applyNavEntry(next)
    }

    private func applyNavEntry(_ entry: NavEntry) {
        navApplyingToken = nil; pendingNavSelection = nil   // drop any prior pending restore
        browsedPhotoSource = nil   // a stop names no source, and that pane outranks the folder it names
        let sameSearch = navCurrent?.searchKey == entry.searchKey
        navCurrent = entry
        if sameSearch {
            // Same result set is already on screen - just restore the selection within it.
            if let sel = entry.selection, results.contains(where: { $0.path == sel }) {
                selection = sel; selectedPaths = [sel]; selectionAnchor = sel
            } else {
                selection = nil; selectedPaths = []; selectionAnchor = nil
            }
            return
        }
        // A different search - re-run it; the selection is restored when ITS results settle (applyResults).
        pendingNavSelection = entry.selection
        if let fq = entry.fileQuery {
            // fromHistory: don't re-record. The rest as it was: without sourcePath a Photos Find
            // Similar came back with the asset as its own top answer.
            setFileQuery(fq.url, similar: fq.similar, fromHistory: true, transient: fq.transient,
                         sourcePath: fq.sourcePath, fromPasteboard: fq.fromPasteboard)
            // setFileQuery early-returns (file missing/unreadable/unsupported) without running a search;
            // there's nothing to settle, so don't arm the pending restore (would otherwise leak).
            guard fileQuery != nil else { pendingNavSelection = nil; return }
        } else {
            fileQuery = nil; queryError = nil
            applyParsedQuery(entry.rawQuery)
            search()
        }
        // Consume the restore only when the search just launched here settles (search() bumped the token).
        // A stop with nothing to search (a folder's listing, an empty box) settles nothing: armed
        // anyway, the token blocked captureNavStop, and the next folder entered was not recorded and
        // left Forward in place until some text search settled.
        if searching { navApplyingToken = searchToken } else { pendingNavSelection = nil }
    }
    /// Search by a file (any modality - the embedding space is shared). Owned by the model so the
    /// File menu and the toolbar button trigger the same panel.
    func searchByFilePanel() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = Verb.search
        if panel.runModal() == .OK, let url = panel.url { setFileQuery(url) }
    }
    /// Show Quick Look for `url`, or dismiss it when nil.
    ///
    /// The write is deferred to the next main-queue turn ON PURPOSE, and every menu path must go
    /// through here. Opening the panel from inside a menu action crashes in _QuickLook_SwiftUI: the
    /// SwiftUI presenter calls -[QLPreviewPanel _openWithEffect:] while the menu is still tracking,
    /// the panel reloads with nothing to show, sets currentPreviewItemIndex to NSNotFound, and the
    /// KVO handler inside the shim traps on that value (EXC_BREAKPOINT, macOS 26.5.1). Measured, not
    /// guessed: a row context menu and the View menu both crash on the first click, the space bar
    /// never does, and the space bar is the one path that already runs off the menu's turn.
    func showPreview(_ url: URL?) {
        previewRequest &+= 1   // whatever an export still running was for, this is newer
        if let url { CloudStatus.watchDownload(url.path) }   // Quick Look downloads, as in Finder
        Task { @MainActor [weak self] in self?.previewURL = url }
    }
    /// So a Photos export that ends after the panel was dismissed or moved on does not open it late.
    @ObservationIgnored private var previewRequest = 0
    /// Finder-style toggle: dismiss the preview if open, else preview the current selection.
    ///
    /// Written DIRECTLY, not through showPreview: the space bar arrives on an ordinary runloop turn,
    /// where the panel opens cleanly, and deferring it there measurably reintroduces the crash the
    /// deferral exists to prevent in menus. Only menu-invoked previews need the hop.
    func toggleQuickLook() {
        previewRequest &+= 1
        if previewURL != nil { previewURL = nil; return }
        if let p = selection { showPreview(path: p) }
    }

    /// Matching passages (ranked chunks) of a file for the current query. Runs off the main actor:
    /// rankChunks does a queue.sync linear scan over all rows, which would stall the UI on a large
    /// index when a row is expanded.
    /// A file's best chunks for the query, each shown by its passage: the window of it closest to
    /// the query, on the page that window is on - what the row itself shows for its top chunk. The
    /// stored opening of a chunk is its first 220 characters, so the panel showed the top of each
    /// chunk and the matched sentence never appeared (full test 2026-11-03). Within the rows' budget;
    /// a chunk past it keeps its opening.
    func passages(for path: String) async -> [ChunkHit] {
        if RemotePath.isRemote(path) { return await passagesRemote(path) }
        guard let store, let v = lastQueryVector else { return [] }
        let recovery = passageRecovery, engine = engine
        return await Task.detached(priority: .userInitiated) {
            let ranked = store.rankChunks(v, path: path)
            guard let recovery, let engine, !ranked.isEmpty else { return ranked }
            let items = ranked.map { (path: path, chunk: $0.chunkIndex, locator: $0.locator) }
            let found = recovery.passages(items, query: v, width: Indexer.defaultSnippetLength,
                                          budgetMs: PassageRecovery.rowsBudgetMs, shed: false) {
                engine.embedPassages($0, waiting: true)
            }
            return ranked.indices.map { i in
                guard let p = found[i] else { return ranked[i] }
                return ChunkHit(chunkIndex: ranked[i].chunkIndex, score: ranked[i].score,
                                snippet: AppModel.oneLine(p.opensChunk ? p.text : "\u{2026}" + p.text),
                                locator: p.locator ?? ranked[i].locator)
            }
        }.value
    }

    var indexState: IndexState = .idle
    var isIndexing: Bool { indexState == .indexing }
    var isPaused: Bool { indexState == .paused }
    /// Indexing has started but nothing has been processed yet - still crawling folders, or
    /// compiling the model's GPU kernels on first run (slow on smaller Macs, instant on a Mac
    /// Studio). The UI shows "Preparing" here so a 0-progress bar does not look stuck.
    /// Not a pass that goes on from a pause: it says from the start how long is left.
    var isPreparing: Bool { indexState == .indexing && progress.scanned == 0 && progress.secondsLeft == nil }
    /// A full pass stopped to take in file events and goes on when they are in (finishPass). To anyone
    /// looking it is still indexing: an upgrade with hours to go read "Up to date" at every pause.
    var passGoesOn: Bool { indexState == .idle && restartAfterPause && fsReconcileInFlight }
    /// Any embedding work in flight: a full index pass or a background FSEvents reconcile. The
    /// throughput readout follows this, not just the full pass.
    var isWorking: Bool { indexState == .indexing || !activeRoots.isEmpty }
    var progress = IndexProgress()
    var indexedFiles = 0 {
        didSet { if hasIndexedFiles != (indexedFiles > 0) { hasIndexedFiles = indexedFiles > 0 } }
    }
    /// `indexedFiles > 0`, stored and written when it flips. The toolbar, the menu bar and every
    /// sidebar row only ask whether there is an index; reading the count itself rebuilt all of them
    /// on each 1.5 s stats tick of an indexing pass (measured: the whole menu bar 11 times in 10 s).
    private(set) var hasIndexedFiles = false
    var indexedChunks = 0
    /// Live embedding throughput during indexing (smoothed): files (embeds) per second and
    /// tokens (backbone sequence positions) per second. Both exactly measured.
    var filesPerSec: Double = 0
    var tokensPerSec: Double = 0
    /// Whether the progress sheet shows the live elapsed line.
    var profilingShowsTiming = false

    // MARK: - Benchmark (Settings > Performance > Benchmark this Mac)

    /// Deliberately not the profiling flags. The two runs must never overlap and each refuses while
    /// the other is up; one shared flag would make that unprovable, and the paper run's progress
    /// carries per-case state a 30-second dataset pass has no use for.
    var isPaperRunning = false
    /// The benchmark has the engine with every part and on the GPU, whatever the settings say (PaperBenchmark.benchmarkEngine).
    @ObservationIgnored var benchmarkHoldsEngine = false
    var paperCancel: CancelFlag?
    /// Phase label, shown only when there is no timing line yet ("Preparing...", "Cancelling...").
    var paperPhase = ""
    /// The running case and its own sub-progress: "p06 search under indexing - arm 2 of 2".
    var paperDetail = ""
    /// Machine condition while it runs, shown only when it is worth seeing (non-nominal thermal
    /// state, or swap that actually grew).
    var paperEnvLine = ""
    /// "case 6 of 13" - the counter, next to the elapsed clock.
    var paperCaseLine = ""
    /// Completed budget weight over total. No ETA: case durations vary too much across machines for
    /// a budget-derived estimate to be anything but a lie.
    var paperFraction: Double? = nil
    var paperStartedAt: Date? = nil
    /// The last run's report, the text that was rendered from it, and where it was auto-saved.
    /// Kept after the sheet closes: minutes of measurement must survive an accidental Done.
    var lastPaperReport: PaperReport?
    var lastPaperReportText = ""
    var lastPaperReportURL: URL?
    /// A run that was interrupted or cancelled, to go on with: "7 of 16 done" beside Continue.
    struct BenchmarkBegun: Equatable { var done: Int; var of: Int }
    var benchmarkBegun: BenchmarkBegun?
    /// Runs that have come to an end since launch, and why the last one could not run or stopped: for `omni benchmark`,
    /// which follows a run from outside.
    @ObservationIgnored var benchmarkEnded: (count: Int, failure: String?) = (0, nil)
    /// The running case's title, without its sub-progress.
    @ObservationIgnored var paperTitle = ""
    func cancelPaperRun() {
        paperCancel?.on = true
        paperPhase = "Cancelling\u{2026}"
        // The elapsed clock keeps running (progress updates stop at the cancel, and a frozen sheet
        // is what makes people force-quit mid-benchmark), so the cancel state goes where the case
        // counter was, and the detail line says what the wait actually is: MLX work is not
        // interruptible, so acknowledging takes one indivisible unit - a gemv, or one file's embed.
        paperCaseLine = "cancelling"
        paperDetail = "finishing the current step; what is done is kept"
    }
    /// The loaded engine, for the paper run only. `engine` stays private - nothing outside AppModel
    /// touches it. The suite runs on this one whenever it has every part the suite measures
    /// (`benchmarkEngine`).
    var paperEngine: OmniEngine? { engine }
    /// Paths the paper run's filesystem refuses to open, in either direction (equal, parent, or
    /// child). The index file, its containing folder (which holds every sidecar), and the live
    /// store's own URL if the user moved the database elsewhere.
    var paperProtectedIndexURLs: [URL] {
        var urls: [URL] = []
        if let index = try? Self.indexURL() { urls += [index, index.deletingLastPathComponent()] }
        if let db = store?.dbURL { urls += [db, db.deletingLastPathComponent()] }
        return urls
    }
    /// Stop / rebuild the FSEvents watcher around a paper run. The watcher is the one producer that
    /// can start embedding work with no user action, and the suite moves process-wide levers, so a
    /// reconcile firing mid-run would embed the user's files under a benchmark arm.
    func stopWatcherForPaperRun() { watcher?.stop(); watcher = nil }
    func restartWatcherForPaperRun() { restartWatcher() }
    /// True while ANY embed pipeline owns the Indexer, not just the visible full pass. A watcher
    /// reconcile and a tag-backfill batch hold `fsReconcileInFlight` WITHOUT ever setting
    /// `indexState`, so a run that waited on `indexState` alone left one of them writing the USER's
    /// store for the whole run - under the suite's process-wide levers, and with the run's own
    /// measurements sharing the GPU with it.
    var isIndexWorkInFlight: Bool {
        indexState == .indexing || !activeRoots.isEmpty || fsReconcileInFlight
    }
    /// Re-kick everything the run's `!isPaperRunning` guards DEFERRED rather than dropped: folder
    /// removals, a queued full pass, added-folder catch-ups, buffered FS events and the tag
    /// backfill, in the app's own fixed priority. Called on every exit path of the run (completion,
    /// cancel, failure, refusal) with `isPaperRunning` already false.
    ///
    /// Without this, only `if wasIndexing { startIndexing() }` ran, so with the index idle at the
    /// start nothing re-drained: a file deleted during a run kept its rows until some later full
    /// pass, which is a user-visible regression that outlives the run (measured, reproduced twice).
    func resumeAfterPaperRun(wasIndexing: Bool) {
        // A pass that was running when the run started is expressed as the same deferred restart
        // the rest of the app uses, so it drains in priority order (removals first) instead of
        // racing them.
        if wasIndexing { restartAfterPause = true }
        flushHeldRemovals()
        // The part of the model that hears, when the run fetched it.
        if lacksAudioPart, ModelDownloader.hasAudio(in: URL(fileURLWithPath: modelPath)) { Task { await reconcileTowers() } }
        guard let store else { return }
        drainDeferredAfterPass(store)
        // Results shown on screen may have gone stale: every background refresh was suppressed for
        // the duration (a search re-reads the user's store under whatever levers were pinned).
        refreshSearchAfterBackgroundChange()
    }

    /// The one sheet the main window presents, as a route rather than two independent booleans.
    /// Stacking a second `.sheet` on the same view is a known presentation race, and the progress
    /// sheet has to hand over to the result sheet without both being on screen.
    enum SheetRoute: Identifiable, Equatable {
        case progress
        /// Run id only: identity for the presentation, the report itself stays on the model.
        case paperResult(String)
        /// Link a Mac (docs/notes/link.md).
        case link
        var id: String {
            switch self {
            case .progress: "progress"
            case .paperResult(let runId): "paper:" + runId
            case .link: "link"
            }
        }
    }
    var activeSheet: SheetRoute?
    /// Whether a finished benchmark's results are sent to hanxiao.io/omni. OFF UNTIL TURNED ON
    /// (Han, 2026-12-02: opt-in, never opt-out): the switch in the Benchmark section is the only
    /// thing that sets it, and nothing asks.
    var shareProfilingResults: Bool = ProfilingService.uploadsEnabled {
        didSet {
            guard shareProfilingResults != oldValue else { return }
            ProfilingService.setShareEnabled(shareProfilingResults)
            if !shareProfilingResults { ProfilingService.shared.dropWaiting() }
        }
    }

    // MARK: - Developer mode (About Omni: five clicks on the logo)

    /// What Settings shows only to someone who went looking: the Benchmark section of the
    /// Performance pane (Han, 2026-12-02). Off on every install. Five clicks in a row on the About
    /// window's logo turn it on, five more turn it off, and the About window's version line says so.
    var developerMode: Bool = UserDefaults.standard.bool(forKey: AppModel.developerModeKey) {
        didSet { if developerMode != oldValue { OmniPrefs.set(developerMode, forKey: Self.developerModeKey) } }
    }
    static let developerModeKey = "omni.developerMode"
    /// Clicks on the logo that count as one row: how many, and how far apart at most.
    static let developerModeClicks = 5
    static let developerModeClickGap: TimeInterval = 1.5
    @ObservationIgnored private var logoClicks = 0
    @ObservationIgnored private var lastLogoClick = Date.distantPast

    /// A click on the About window's logo. The fifth of a row (each within `developerModeClickGap`
    /// of the one before) switches the mode; a pause starts the count again.
    /// Returns how many it makes.
    func logoClicked(at now: Date = Date()) -> Int {
        logoClicks = now.timeIntervalSince(lastLogoClick) <= Self.developerModeClickGap ? logoClicks + 1 : 1
        lastLogoClick = now
        guard logoClicks % Self.developerModeClicks == 0 else { return logoClicks }
        developerMode.toggle()
        NSHapticFeedbackManager.defaultPerformer.perform(.levelChange, performanceTime: .default)
        omniPerfLog("developer mode \(developerMode ? "on" : "off")")
        return logoClicks
    }
    /// Past searches shown in the sidebar: bookmarks, and recents for as long as Settings > History
    /// keeps them, with NO COUNT CAP (Han, 2026-10-25). NEWEST FIRST by `lastUsed`, always: every
    /// write keeps that order (`placeHistory`), so nothing that reads the list sorts it - the prune,
    /// the day folders and the suggestions each stay cheap at 100k rows (`historybench`).
    private(set) var searchHistory: [HistoryItem] = [] {
        didSet {
            historyRevision &+= 1
            if !historyEditIsServed { bookmarksRevision &+= 1; servedKeys = nil }
            refreshSearchFlags()
        }
    }
    @ObservationIgnored private var historyRevision = 0
    /// Moves only when a change could touch a bookmark: an agent's search never does, so a stream
    /// of them does not rebuild `bookmarkKeys` each time.
    @ObservationIgnored private var bookmarksRevision = 0
    /// Set around the served-search writes, which keep `servedKeys` themselves.
    @ObservationIgnored private var historyEditIsServed = false
    /// The served rows' `folded` texts: whether a served search is already a row, without a walk.
    /// nil after any other change, rebuilt at the next served search.
    @ObservationIgnored private var servedKeys: Set<String>?
    /// Where history lived until 0.19.5: one UserDefaults blob, read once to move it to `historyFile`.
    private let legacyHistoryKey = "omni.searchHistory"
    /// Settings > History > Keep history for: Forever.
    static let keepHistoryForever = Int.max
    /// When searches enter History (Settings > History). Default: automatic, as before.
    var historyMode: HistoryMode = .auto {
        didSet { OmniPrefs.set(historyMode.rawValue, forKey: "omni.historyMode") }
    }
    /// Whether searches that arrive over the HTTP/MCP server are remembered too.
    ///
    /// SEPARATE from historyMode on purpose. That setting is about when a search the user is TYPING
    /// settles enough to keep - "automatically", "when I press Return" - and none of those states
    /// exist for a request that arrives whole over a socket. So this is its own switch rather than
    /// a fourth case of a question that does not apply.
    var saveServingHistory: Bool = true {
        didSet { OmniPrefs.set(saveServingHistory, forKey: "omni.saveServingHistory") }
    }
    /// Recent (non-bookmarked) searches older than this many days are pruned; `keepHistoryForever`
    /// prunes nothing. Default 31 (about a month), so the sidebar's day buckets - Yesterday,
    /// Previous 7 Days, Previous 30 Days - actually fill in. Users who picked a window keep it.
    var historyRetentionDays: Int = 31 {
        didSet {
            OmniPrefs.set(historyRetentionDays, forKey: "omni.historyRetentionDays")
            pruneHistory(); persistHistory()
        }
    }
    private var applyingParsedQuery = false      // suppress per-filter searches while applying a parsed query string
    /// Treat the box text literally: embed the whole raw string (qualifiers included) and apply no
    /// box-derived filters. Toggled from the qualifier bar; resets when the box is emptied.
    var literalQuery: Bool = false
    /// Qualifiers parsed from the current box text, for the feedback bar. Empty in literal mode.
    private(set) var activeQualifiers: [ParsedQuery.Qualifier] = []
    /// Does the box text SPELL a qualifier, whatever mode we are in? `activeQualifiers` cannot
    /// answer this: literal mode empties it by definition, so the one control that escapes literal
    /// mode would vanish the moment it was used. Maintained in `applyParsedQuery`, the single door
    /// every query change goes through, so no view has to re-parse to lay itself out.
    private(set) var rawQueryHasQualifiers = false
    // Text query vectors are kept by the engine (OmniEngine.cachedQueryVector), shared with served
    // and linked searches.
    /// File-as-query embed cache (path + mtime + mode keyed). A re-run file query (history click,
    /// re-pick of the same file) otherwise re-decodes and re-embeds the file every time - up to
    /// seconds for a video/PDF. The mtime in the key makes edits invalidate naturally. Small cap:
    /// file queries are rare next to text queries. Cleared on model reload with the text cache.
    private var fileQueryEmbedCache: [String: [Float]] = [:]
    private var fileQueryEmbedOrder: [String] = []
    private let fileQueryEmbedCap = 32
    private var lastHistoryRunQuery: String?     // the query just launched from history (don't re-record it)
    private var rateLastEmbedded = 0
    private var rateLastTokens = 0
    private var rateLastTime: CFAbsoluteTime = 0
    private var rateTimer: Timer?
    var modelPath = ""
    var supportsImages = false
    var audioSupported = false

    var roots: [URL] = []
    /// Apple Photos slices the user chose to index (see PhotoLibrary). Deliberately NOT in `roots`:
    /// they are not filesystem paths, so they must never reach the FSEvents watcher, the root
    /// canonicalizer, or anything that stats a path. Everything past the crawl treats them as roots.
    var photoSources: [PhotoLibrary.Source] = []
    /// Photos authorization as of the last time it was asked. Drives the sidebar's add flow.
    var photoAccess: PHAuthorizationStatus = PhotoLibrary.authorization
    var settings = IndexSettings.default
    /// In-memory text of the central `.omniignore` (gitignore syntax) - the single source of truth for
    /// the crawl's EXCLUDE policy. Migrated on first launch from the legacy kind/extension settings plus
    /// the well-known noise dirs (see `OmniIgnore.synthesize`). Handed to the indexer via effectiveSettings.
    private(set) var ignoreText: String = ""
    /// Compiled form of `ignoreText`.
    private(set) var ignore = OmniIgnore.hiddenOnly { didSet { let rules = ignore; watchRules.withLock { $0 = rules } } }
    /// `ignore` for the watcher's queue, which drops what happens inside an excluded folder there.
    @ObservationIgnored private let watchRules = OSAllocatedUnfairLock(initialState: OmniIgnore.hiddenOnly)
    /// Whether a `.bak` from the last Apply exists (drives the Revert button). Cached so the Settings
    /// preview - re-rendered every keystroke - doesn't do FileManager IO (a mkdir + stat) per character.
    private(set) var ignoreHasBackup = false
    var indexedKinds: Set<String> = []
    var indexedExts: [String] = []
    var folderFileCounts: [String: Int] = [:]
    /// Roots with an in-flight background reconcile (FSEvents add/change/remove). Drives
    /// an indeterminate progress ring on that folder in the sidebar.
    var activeRoots: Set<String> = []

    /// Folders the user paused: excluded from every index pass and from live reconcile, so
    /// indexing moves on to the other folders. Already-indexed files stay searchable. Persisted.
    var pausedRoots: Set<String> = []
    /// When a folder is paused/resumed mid-pass, cancel and restart re-scoped to the unpaused roots.
    private var restartAfterPause = false
    /// A full pass holds watcher events until it ends, which on a first index of a big folder is
    /// hours: a file saved in a folder the pass had already crawled waited for all of it. When
    /// events have waited `fsWaitLimit`, the pass is paused (keeping its work), the events are
    /// reconciled, and the pass resumes. A resume re-walks the tree but skips every unchanged file:
    /// ~3 us a file (`omni-verify passbench`: 0.07 s at 20k, 0.30 s at 100k), so ~8 s on a
    /// 2.7M-file index. The limit is 20x that, floor 30 s, so the restarts stay near 5% of a pass.
    /// (A picture is ~10 us while a model upgrade reads media again: `passbench ... upgrade`.)
    private var fsEventsWaitingSince: Date? = nil
    private var fsDrainThenResume = false
    private var fsWaitLimit: TimeInterval { Swift.max(30, Double(indexedFiles) * 60e-6) }
    /// Monotonic index-pass token. Bumped whenever a pass starts or is superseded (model/db switch). A
    /// pass's progress/completion callback bails when its captured token != indexGen, so an orphaned pass
    /// (e.g. switched model mid-index) cannot clobber the live pass's state, stats, or store.
    private var indexGen = 0
    /// Roots added while a pass was already running; the running pass's completion catches them up, so
    /// we never run a second concurrent index() on the same Indexer.
    /// Roots added but not yet crawled: catch-up passes serialize on one Indexer, so a folder added
    /// while anything else is indexing waits here. READ BY THE UI - a queued folder has no progress
    /// and no rows, so without this both views fell through to its stored count, which is a truthful
    /// `0` that reads as "this folder is empty" for a folder nothing has looked at yet.
    private(set) var pendingCatchUpRoots: [URL] = []
    /// The Photos twin of the above: sources added (or re-queued by a library change) but not yet
    /// enumerated. Same serialization on the one Indexer.
    private(set) var pendingCatchUpPhotos: [PhotoLibrary.Source] = []
    /// Live Photos-library change subscription (the FSEvents watcher cannot see inside the library).
    fileprivate var photoObserver: PhotoChangeObserver?
    fileprivate var photoChangeDebounce: DispatchWorkItem?

    func isFolderPaused(_ url: URL) -> Bool { isFolderPaused(path: url.path) }
    /// A file path inside a folder whose indexing is paused. A PAUSE IS A SOURCE'S: a pass leaves
    /// out the paused folders among its roots and tests no path under them, so a folder that was
    /// paused and then covered by one added above it is indexed as part of that one (its sidebar
    /// row says so). Its key stays in `pausedRoots`, for when it is a source again, and asked by
    /// prefix alone it dropped every file event inside the folder: a save there was not indexed
    /// until the next full pass.
    private func isUnderPausedFolder(_ p: String) -> Bool {
        guard !pausedRoots.isEmpty else { return false }
        return pausedRoots.contains { key in
            (p == key || p.hasPrefix(key + "/")) && roots.contains { $0.path == key }
        }
    }
    /// By root KEY - a folder path, or a `photos://` source key. Pausing means the same for both:
    /// indexing skips it, its already-indexed rows stay searchable.
    func isFolderPaused(path: String) -> Bool { pausedRoots.contains(path) }

    /// "Index now, under the settings that are current" - for the policy changes that widen what
    /// is indexable (a modality switched on, an extension cap raised, dataless files included).
    ///
    /// A bare startIndexing() is wrong for those: its first guard returns silently when a pass is
    /// already running, and that pass is carrying the OLD settings snapshot - so the newly allowed
    /// files are not picked up by it, and the request that would have picked them up has been
    /// dropped. They appear whenever some later pass happens to run, which from the user's side
    /// looks like the setting did nothing.
    ///
    /// Re-scoping a running pass is what setFolderPaused already does for the same reason, and the
    /// restart is incremental - files already done are mtime-skipped - so the cost is the crawl,
    /// not the embedding.
    func requestIndexPass() {
        if indexState == .indexing {
            restartAfterPause = true
            indexer?.cancel(.pause)
        } else {
            startIndexing()
        }
    }

    func setFolderPaused(_ url: URL, _ paused: Bool) { setFolderPaused(path: url.path, paused) }

    func setFolderPaused(path: String, _ paused: Bool) {
        if paused { pausedRoots.insert(path) } else { pausedRoots.remove(path) }
        OmniPrefs.set(Array(pausedRoots), forKey: "omni.pausedRoots")
        if indexState == .indexing {
            // Re-scope the running pass. Restart is incremental (mtime-skips done files), so the
            // still-active folders pick up where they left off and the paused one is left as-is.
            restartAfterPause = true
            indexer?.cancel()
        } else if paused, activeRoots.contains(path) {
            // A catch-up or a watcher reconcile is working in it - the first index of a folder
            // just added runs as a catch-up, for hours on a big one, and pausing it did nothing.
            // .pause keeps what is embedded; the catch-up's completion leaves paused folders out
            // of its re-queue, and resuming starts a pass that picks the folder up again.
            indexer?.cancel(.pause)
        } else if !paused {
            startIndexing()   // resuming while idle: kick a pass to catch the folder up
        }
    }

    /// Add a folder to the search scope instead of replacing it (issue #18).
    ///
    /// `enterFolder` REPLACES the scope, because browsing means "I am looking at this folder now".
    /// Scoping is the other intent: two project folders under one indexed root, searched together.
    /// Adding a folder already covered by one in the scope is a no-op - the answer would not
    /// change, and a chip for it would suggest it narrowed something.
    /// Whether adding this folder would change the scope at all. Only an EXACT repeat is refused.
    ///
    /// It used to refuse anything already covered by a scoped ancestor, which reads correct and
    /// blocks the whole point of issue #18: browsing a root scopes that root, so every child was
    /// "already covered" and the item vanished from exactly the menu where someone picking two
    /// child folders would look for it.
    func canAddFolderToScope(_ url: URL) -> Bool {
        !filterFolders.contains { $0.path == url.path }
    }

    func addFolderToScope(_ url: URL) {
        guard canAddFolderToScope(url) else { return }
        // Drop scoped ANCESTORS as well as descendants. Adding a child of something already scoped
        // is how you narrow from "this whole tree" to "these two folders underneath it" - keeping
        // the parent would leave the scope covering everything and make the add do nothing at all.
        var next = filterFolders.filter {
            !url.path.hasPrefix($0.path + "/") && !$0.path.hasPrefix(url.path + "/")
        }
        next.append(url)
        filterFolders = next
    }

    /// The configured root that `path` lives under, if any.
    func rootKey(for path: String) -> String? {
        if let key = PhotoLibrary.sourceKey(ofPath: path) {
            return photoSources.contains { $0.key == key } ? key : nil
        }
        return crawlRoots.first { path == $0.path || path.hasPrefix($0.path + "/") }?.path
    }

    /// `rootKey(for:)` FOR A BATCH: the folders spelled once, not once a path. Asked a path at a
    /// time, the list of folders is built and each folder's path made again for every path:
    /// 200,000 queued paths against five folders held the main thread 783 ms at the start of
    /// their batch (the filter, then the folders touched), and 12 ms asked this way.
    private func rootKeyLookup() -> (String) -> String? {
        let paths = crawlRoots.map(\.path), prefixes = paths.map { $0 + "/" }
        let sources = Set(photoSources.map(\.key))
        return { path in
            if let key = PhotoLibrary.sourceKey(ofPath: path) { return sources.contains(key) ? key : nil }
            for i in paths.indices where path == paths[i] || path.hasPrefix(prefixes[i]) { return paths[i] }
            return nil
        }
    }

    // Search filters + presentation. NOT persisted across launches: a filter is a refinement of a live
    // query, and restoring a bare filter (e.g. "type:image") into an otherwise-empty box on launch
    // pre-fills the search and pops the suggestions dropdown for no query - a confusing cold start. A
    // past filtered search is still re-runnable from History, which is where cross-launch recall lives.
    // didSets fire a search/recompute, EXCEPT while restoring a history item or applying a parsed query
    // string (both set several filters at once, then run a single search themselves).
    // A menu change writes the filter into the box string (syncBoxFromFilters) so the box stays the
    // single source of truth. score/sort are client-side post-filters -> reshape results, don't re-search.
    var filterKinds: Set<FileKind> = [] { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    /// The folders a search is scoped to. SEVERAL, since issue #18: with one indexed root you could
    /// scope to that root or to a single folder under it, never to two siblings, because adding the
    /// children as roots does not help - the parent subsumes them.
    ///
    /// Browsing still uses exactly one (see `filterFolder` and `showsFolderBrowser`): a browser
    /// showing two folders at once is a different feature, and the empty-result region has room for
    /// one listing.
    var filterFolders: [URL] = [] {
        didSet {
            // A folder on this Mac and a linked Mac are two different places: scoping to one leaves the other.
            if !filterFolders.isEmpty, linkedScope != nil { linkedScope = nil }
            if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) }
        }
    }

    /// The single-folder spelling. Browsing, the breadcrumb and every "am I in a folder" check read
    /// this; assigning it REPLACES the whole scope, which is what entering a folder means.
    var filterFolder: URL? {
        get { filterFolders.first }
        set { filterFolders = newValue.map { [$0] } ?? [] }
    }
    var filterExt: String = "" { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    /// `-in:` folders and `-ext:` extensions (comma-separated, like `-tag:`): files there never
    /// appear. Both were parsed and then dropped, so `-in:~/Library` - the FAQ's own example of an
    /// exclusion - scoped the search TO ~/Library, and `-ext:pdf` meant `ext:pdf`.
    var filterFoldersExclude: [URL] = [] { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    /// `in:` / `-in:` values that name a folder by its NAME ("Edge", "Edge/deep") rather than a
    /// path or a root: the store resolves them at search time to every indexed folder so named
    /// (SearchFilter.folderNames). Kept as typed; the box spells them back the same way.
    var filterFolderNames: [String] = [] { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    var filterFolderNamesExclude: [String] = [] { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    var filterExtExclude: String = "" { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    /// Explicit `filename:` intent. Not a filter - it does not exclude anything - but a request for
    /// the filename channel to lead the ranking. Kept beside the filters because it arrives through
    /// the same qualifier grammar.
    var filterFilename: String = "" { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    /// Content-tag filter (`tag:bear`, comma-separated any-of; exclude via `-tag:x`). Matched
    /// whole-tag against the generated media tag snippets, resolved store-side.
    var filterTags: String = "" { didSet { refreshSearchFlags(); if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    var filterTagsExclude: String = "" { didSet { refreshSearchFlags(); if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    var dateRange: DateRange = .any { didSet { if !suppressFilterSearch { syncBoxFromFilters(reSearch: true) } } }
    var minScore: Double = defaultMinScore {
        didSet {
            EngineServingBackend.minScore = minScore   // one floor, window and server
            if !suppressFilterSearch { syncBoxFromFilters(reSearch: false) }
        }
    }
    var sortOrder: SortOrder = .relevance {
        didSet {
            if oldValue != sortOrder { sortAscending = sortOrder.ascendingFirst }
            if !suppressFilterSearch { syncBoxFromFilters(reSearch: false) }
        }
    }
    /// The direction of `sortOrder`, reversed by a second click on its column header.
    var sortAscending = false { didSet { if oldValue != sortAscending { recomputeResults() } } }

    /// A click on the search list's column header: sort by it, or reverse it.
    func sortResults(by order: SortOrder) {
        if sortOrder == order { sortAscending.toggle() } else { sortOrder = order }
    }
    private var suppressFilterEffects = false   // set while bulk-clearing filters for the folder map
    private var suppressFilterSearch: Bool { applyingParsedQuery || suppressFilterEffects }

    var viewMode: ResultViewMode = .list {
        // Not from an isolated run: a recording script's `view:list` used to land in the user's own
        // settings, and their next launch opened in list view.
        didSet { if Self.persistsUIState { OmniPrefs.set(viewMode.rawValue, forKey: "omni.viewMode") } }
    }

    // Indexing performance settings.
    /// Set only while `loadPerf()` is assigning, and read by `persistPerf()`.
    ///
    /// Every one of the eleven perf properties persists the WHOLE set from its `didSet`. Without
    /// this flag the FIRST assignment of a load wrote the other ten back out at their in-memory
    /// defaults, over the user's stored values, and the rest of the load then read those defaults
    /// back - so only the first key survived a relaunch and the other ten silently reset every
    /// launch. The load must not write.
    private var isLoadingPerf = false
    var maxImageDimension: Int = 1568 { didSet { persistPerf() } }
    var maxVideoFrames: Int = 32 { didSet { persistPerf() } }
    /// Longest text slice (characters) embedded as one chunk.
    var maxTextChunkChars: Int = 1800 { didSet { persistPerf() } }
    /// The memory setting: HEADROOM on top of what has to be resident - the model and the index -
    /// not a total (see omniSetMemoryHeadroom; issue #27). More is faster; zero still works.
    /// nil until the user moves it: then it follows the model (defaultHeadroomGB).
    var memoryHeadroomChoiceGB: Double? = nil { didSet { persistPerf(); applyMemoryLimit() } }
    var memoryHeadroomGB: Double {
        get { memoryHeadroomChoiceGB ?? defaultHeadroomGB }
        set { memoryHeadroomChoiceGB = newValue }
    }
    /// The smallest headroom that indexes as fast as more, which grows with the model: its
    /// batches' working set does. Measured on 11,640 files of every kind, with the 1 GB working
    /// floor and 512 MB cache floor (omniWorkingFloorBytes, omniCacheFloorBytes):
    ///   nano (2.3 GB):  0.5 GB 145-146 s CPU 2:32 peak 5.3 | 1 GB 143 s 2:26 6.1 | 1.5 GB 141 s 2:17 6.7
    ///   small (4.4 GB): 0 GB 429 s 3:53 6.0 | 1.5 GB 414 s 2:58 8.8 | 3 GB 409 s 2:54 9.7
    /// Within 2% of the fastest: nano 1 GB, small 1.5 GB - by the model, not by its measured size,
    /// which moves with the towers loaded (nano read 1.93 GB in one run, 2.28 in another, and a
    /// third of either rounds to a different half-GB).
    var defaultHeadroomGB: Double { modelVariant == .nano ? 1.0 : 1.5 }
    /// MLX bytes that are resident at rest - the weights and the index's GPU base - measured after
    /// the model has loaded and warmed (measureResidentMemory). nil until then.
    @ObservationIgnored private var residentMLXBytes: Int?
    /// The part of residentMLXBytes that is the model, so the index's share can follow its growth.
    @ObservationIgnored private var engineRestBytes: Int?
    /// The footprint that is neither MLX nor the index: the app itself. Measured at rest; the
    /// value before that is the measured figure on a real index (648 MB).
    @ObservationIgnored private var appBaselineBytes = 650_000_000
    /// Model + index + the app's own baseline + the working floor: what Omni needs before any
    /// headroom, which the headroom ceiling is computed against. 0 until measured.
    private(set) var requiredMemoryBytes = 0
    /// Model + index alone - what Settings names, matching its breakdown's Model and Index
    /// slices. The app's own baseline moves with what the UI holds, and a caption that included
    /// it disagreed with the "using" bar right above it.
    private(set) var modelIndexBytes = 0
    /// The most headroom that keeps Omni within half of physical memory, so the setting can never
    /// be what pushes the Mac into swap. The same half the old total cap's ceiling used.
    var maxHeadroomGB: Double {
        let required = Double(requiredMemoryBytes > 0 ? requiredMemoryBytes
                              : (engineTotalBytes ?? 0) + appBaselineBytes + omniWorkingFloorBytes)
        let fits = max(0, ((physicalMemoryGB * 0.5 - required / 1_000_000_000) * 2).rounded(.down) / 2)
        return min(Self.headroomUsefulCeilingGB, fits)
    }
    /// PAST THIS, HEADROOM BUYS NOTHING. 3 GB is where the last budgets that measured any value
    /// saturate (the image batch's 8,192 tokens, SQLite's page cache); what still grows past it was
    /// measured flat or worse, only bigger: 10,000 text files 34 s at 1.5 and 3 GB, 33 s at 6 GB
    /// (peak 3.7 -> 5.8 GB); a long scan 7-10 s at 1.5, 3 and 9 GB (peak 4.5 -> 7.8 GB); a
    /// 60,000-file folder map 627 ms at 1.5, 557 at 3, 778 at 6, 1,092 at 12, 1,711 at 21 GB (more
    /// landmarks, every file placed either way; peak to 10 GB).
    static let headroomUsefulCeilingGB = 3.0
    /// The headroom actually applied: the setting, held under maxHeadroomGB - and none at all
    /// while macOS reports memory pressure (see memoryPressureChanged).
    var effectiveHeadroomGB: Double { memoryPressureActive ? 0 : min(memoryHeadroomGB, maxHeadroomGB) }
    /// macOS has reported memory pressure and it has not been normal for `pressureSettle` since.
    private(set) var memoryPressureActive = false
    @ObservationIgnored private var pressureSource: DispatchSourceMemoryPressure?
    @ObservationIgnored private var pressureRelief: Task<Void, Never>?
    private static let pressureSettle: Duration = .seconds(30)
    var physicalMemoryGB: Double { Double(omniPhysicalMemory()) / 1_000_000_000 }

    // The loaded embedding model: its size and its generation (read from its config.json).
    var modelVariant: ModelVariant = .small
    var modelGeneration: ModelGeneration = .current
    var loadedModel: EmbeddingModel { EmbeddingModel(modelVariant, modelGeneration) }
    /// What an older generation is offered in Settings: the current one, at the same size.
    var modelUpgrade: EmbeddingModel? { modelGeneration < .current ? EmbeddingModel(modelVariant, .current) : nil }
    /// What Settings offers: the current generation's two sizes, and an older model while it is the one loaded.
    var modelChoices: [EmbeddingModel] {
        let now = [ModelVariant.nano, .small].map { EmbeddingModel($0, .current) }
        return now.contains(loadedModel) ? now : [loadedModel] + now
    }

    // The three models' downloads. The embedding model is the one Omni cannot start without; the OCR
    // and decision models are fetched only when asked for.
    let embeddingDownload = ModelDownload()
    let ocrDownload = ModelDownload()
    let decisionDownload = ModelDownload()
    /// The decision model (jina-decision-v1) is on disk, whole.
    private(set) var decisionInstalled = false

    /// Content area shows the OCR workspace instead of search results. Not persisted: it is a
    /// mode you step into for a task, and a relaunch should land back in search.
    var ocrMode = false { didSet { if oldValue != ocrMode, omniPerfEnabled { omniPerfLog("mode ocr=\(ocrMode)") } } }
    /// Whether the window's sidebar is showing, mirrored from ContentView's split state so the View
    /// menu can say Show Sidebar or Hide Sidebar, as Finder's does.
    var sidebarShown = true

    // Optional OCR model (jina-ocr-v1). Separate from the embedding variants in every way that
    // matters: a different model family, ~4 GB, not on the indexing path, and NEVER fetched
    // unless the user asks for it. Nothing in launch or indexing touches these.
    var ocrInstalled: [OCRModelCatalog.Variant] = []
    @ObservationIgnored private var ocrFolderWatch: DispatchSourceFileSystemObject?
    @ObservationIgnored private var ocrRefreshPending = false

    // The index is always kept fresh in the background (FSEvents).
    private var watcher: FSWatcher?
    // File-system changes that arrive while a full index is running are buffered here and
    // drained when it completes, so they are never lost (and omni.fsEventId is not advanced
    // past unprocessed work).
    private var pendingFSPaths = Set<String>()
    /// Of those, the files a cancelled batch's folders still owe (Indexer.UpdateOutcome.owed): they go
    /// after what events name, as they did when the walk found them. In one set with it, a save waited
    /// for half of the folder being moved in.
    @ObservationIgnored private var owedFSPaths = Set<String>()
    private var pendingFSEventId: UInt64 = 0
    /// A background FSEvents reconcile is running. New file events buffer into pendingFSPaths instead of
    /// spawning a second overlapping update() - during a write storm (git checkout, npm install, sync)
    /// that otherwise stacks N reconciles all fighting the GPU gate on a slow Mac.
    private var fsReconcileInFlight = false

    // Folders removed while a full pass is running. The pass holds an old roots snapshot and
    // keeps re-inserting these files, so we defer the vector delete until it stops, then restart.
    private var pendingRootRemovals = Set<String>()

    /// A bookmark per added folder, keyed by its path. A bookmark resolves by file id, so it finds
    /// the folder again after a rename or a move on the same volume - which is how a renamed root
    /// is followed instead of being left as a missing folder beside a new, unindexed one.
    @ObservationIgnored private var folderBookmarks: [String: Data] =
        (UserDefaults.standard.dictionary(forKey: "omni.folderBookmarks") as? [String: Data]) ?? [:]
    private static let folderBookmarksKey = "omni.folderBookmarks"

    /// `.omniignore` files inside indexed folders, by folder, with the text last read from each
    /// (issue #23). Compiled into `ignore` after the central policy; see `OmniIgnore.scoped`.
    private(set) var folderPolicies: [String: String] = [:]
    private static let folderPoliciesKey = "omni.folderPolicies"
    /// Folders whose policy changed while a pass was running. Pruned once it has stopped, so
    /// nothing it indexed under the old rules survives.
    @ObservationIgnored private var policyPruneDirs = Set<String>()
    /// The same for a central rule whose hold timed out, or one found owed at open: everything.
    @ObservationIgnored private var policyPruneAll = false
    /// Kinds whose purge is owed and has not run: its hold timed out, or it was found owed at open.
    @ObservationIgnored private var kindPurgesOwed = Set<String>()
    /// Deletes decided with no store open, in the preferences until one opens.
    @ObservationIgnored private var owedBeforeOpen = Set(UserDefaults.standard.stringArray(forKey: AppModel.owedBeforeOpenKey) ?? [])
    private static let owedBeforeOpenKey = "omni.owedBeforeOpen"

    private func oweBeforeOpen(_ keys: [String]) {
        owedBeforeOpen.formUnion(keys)
        OmniPrefs.set(Array(owedBeforeOpen), forKey: Self.owedBeforeOpenKey)
    }

    /// One entry of `owed_removals`: a delete the user's change decided, kept beside the rows until
    /// it has run. A new rule or a switched-off kind is saved with its delete still to come, and
    /// nothing else ever comes back for it: the next launch sees the rule equal to itself, and no
    /// pass removes a file a rule matches by name or a kind it does not crawl. So the key goes in
    /// BEFORE the rule is saved. Killed between the two, what is owed is a delete by the rules in
    /// force, which then finds nothing.
    ///
    /// A plain key is a folder or Photos source, as it always was. Each key is idempotent, and an
    /// older build reads the prefixed ones as folders with no rows and settles them.
    enum OwedDelete: Hashable {
        case folder(String)
        case moved(old: String, new: String)
        /// What the rules in force exclude: under this folder, or everywhere with nil.
        case prune(String?)
        case kind(String)

        static let movedPrefix = "moved:", prunePrefix = "prune:", kindPrefix = "kind:", pruneEverywhere = "prune:*"
        init(key: String) {
            if key == Self.pruneEverywhere { self = .prune(nil) }
            else if key.hasPrefix(Self.prunePrefix) { self = .prune(String(key.dropFirst(Self.prunePrefix.count))) }
            else if key.hasPrefix(Self.kindPrefix) { self = .kind(String(key.dropFirst(Self.kindPrefix.count))) }
            else if key.hasPrefix(Self.movedPrefix) {
                let parts = key.dropFirst(Self.movedPrefix.count).split(separator: "\u{0}", maxSplits: 1).map(String.init)
                self = .moved(old: parts.first ?? "", new: parts.count > 1 ? parts[1] : "")
            } else { self = .folder(key) }
        }
        var key: String {
            switch self {
            case .folder(let k): k
            case .moved(let old, let new): Self.movedPrefix + old + "\u{0}" + new
            case .prune(let dir): dir.map { Self.prunePrefix + $0 } ?? Self.pruneEverywhere
            case .kind(let k): Self.kindPrefix + k
            }
        }
    }

    // Index-time minimum thresholds (0 = no minimum).
    var minImageDimension: Int = 0 { didSet { persistPerf() } }
    var minAudioSeconds: Double = 0 { didSet { persistPerf() } }
    var minVideoSeconds: Double = 0 { didSet { persistPerf() } }
    var minTextChars: Int = 0 { didSet { persistPerf() } }
    /// Dataless (iCloud/FileProvider-evicted) files: skip (default - no surprise downloads; they
    /// index when materialized) or download-and-index. Switching TO download kicks an incremental
    /// pass so previously skipped files get picked up without waiting for the next reconcile.
    var skipDatalessFiles: Bool = true {
        didSet {
            guard oldValue != skipDatalessFiles else { return }
            persistPerf()
            if !skipDatalessFiles { requestIndexPass() }
        }
    }
    /// Read-through with the download handed back once indexed (IndexSettings.evictDownloaded).
    var evictDownloadedFiles: Bool = false {
        didSet { if oldValue != evictDownloadedFiles { persistPerf() } }
    }

    /// Long logs and data files read to the end (IndexSettings.readLongDataFiles). Off by default.
    /// Either way a change re-reads them once - to the end, or back to 2 MB - via the long-text
    /// policy key, which the next full pass checks.
    var readLongDataFiles: Bool = false {
        didSet {
            guard oldValue != readLongDataFiles else { return }
            persistPerf()
            requestIndexPass()
        }
    }

    /// About how long indexing has left (IndexCosts), nil while it cannot be priced. A full pass
    /// carries one figure; folder-add passes only their roots' own, and the last of them to finish
    /// is the answer - so it is nil unless every active root has one.
    var indexTimeLeft: Double? {
        if isIndexing || passGoesOn { return progress.secondsLeft }
        let rs = activeRoots.compactMap { progress.perRoot[$0] }.filter { $0.done < $0.total || $0.total == 0 }
        guard !rs.isEmpty else { return nil }
        let left = rs.compactMap(\.secondsLeft)
        return left.count == rs.count ? left.max() : nil
    }

    // MARK: - Where the model runs

    /// The Neural Engine or the GPU for every model Omni runs to index and search - text, images,
    /// video, audio, tags (OmniEngine.setComputeUnit). Every install starts on the GPU; a new one
    /// chooses on the screen after the download (the GPU preselected: Han, 2026-10-23).
    var computeUnit: OmniEngine.ComputeUnit = .gpu {
        didSet {
            guard oldValue != computeUnit else { return }
            OmniPrefs.set(computeUnit.rawValue, forKey: "omni.computeUnit")
            applyComputeUnit()
        }
    }
    /// `preparing`: the one-time build on this Mac (or the programs' load at launch), how far and
    /// what it does. Indexing waits for it; a search meanwhile embeds its query on the GPU.
    enum NeuralEngineStatus: Equatable { case off, preparing(OmniEngine.NeuralEngineBuild), ready, unavailable }
    private(set) var neuralEngineStatus: NeuralEngineStatus = .off {
        didSet { if case .preparing = oldValue, !neuralEngineBuilding { neuralEngineStandDownLifted() } }
    }
    /// INDEXING STANDS DOWN WHILE THE NEURAL ENGINE IS PREPARED, as it does for an OCR run: in that
    /// mode Omni does not race the GPU, and the encoders are on the GPU until the programs are ready
    /// - measured, the first 7 s of a launch embedded text there (and a one-time build's minutes).
    /// Searches still answer meanwhile. The pass (or the catch-up, the watcher's changes, the tag
    /// backfill) comes back when the Neural Engine is ready, or on the GPU if it cannot be.
    private var indexingPausedForANE = false
    private func neuralEngineStandDownLifted() {
        if indexingPausedForANE {
            indexingPausedForANE = false
            startIndexing()
        }
        catchUpPendingRoots()
        drainPendingFSChanges()
        scheduleTagBackfill()
    }
    var neuralEngineBuilding: Bool { if case .preparing = neuralEngineStatus { return true } else { return false } }
    /// READY PER KIND (Han, 2026-10-24): a build moves text over first, then images and recordings,
    /// then video (OmniEngine.NeuralEnginePhase). Indexing waits for the text phase only; the pass
    /// leaves the kinds not in yet for the pass their phase starts (Indexer.deferredKinds); the tag
    /// backfill waits for images.
    @ObservationIgnored private var anePhase: OmniEngine.NeuralEnginePhase = .none
    private var neuralEngineHoldsText: Bool { neuralEngineBuilding && anePhase < .text }
    private var neuralEngineHoldsMedia: Bool { neuralEngineBuilding && anePhase < .media }
    private func neuralEnginePhaseReached(_ phase: OmniEngine.NeuralEnginePhase) {
        anePhase = phase
        switch phase {
        case .text:
            neuralEngineStandDownLifted()
        case .media, .video:
            // The files earlier passes left: a pass now, or one more after the one running.
            let index = { [weak self] in
                guard let self else { return }
                if self.indexState == .indexing { self.restartAfterPause = true } else { self.startIndexing() }
                if phase == .media { self.scheduleTagBackfill() }
            }
            // A fresh index's tagger waited for this phase to seed its prior on the Neural Engine
            // (ensureTagger): attached first, so the images this pass indexes are tagged. One
            // still setting up is waited for, not restarted (its label cache may be half built).
            guard phase == .media, imageTagsEnabled, let engine, engine.tagger == nil else { index(); return }
            Task {
                if let running = self.taggerSetupTask { _ = await running.value }
                if self.engine === engine, engine.tagger == nil { await self.ensureTagger() }
                index()
            }
        case .none:
            break
        }
    }
    /// The choice screen after a first download, shown once.
    private(set) var computeChoicePending = false
    /// This Mac and this model can run the text model on the Neural Engine (macOS 15, a program
    /// for the model).
    var neuralEngineAvailable: Bool { engine?.neuralEngineAvailable ?? false }

    /// The first launch with this setting: no choice stored yet. An index on disk means an install
    /// from before it, which is not asked; none means a new one, asked once the model is in. Both
    /// start on the GPU.
    private func loadComputeUnit() {
        if let raw = UserDefaults.standard.string(forKey: "omni.computeUnit"), let u = OmniEngine.ComputeUnit(rawValue: raw) {
            computeUnit = u
            computeChoicePending = UserDefaults.standard.bool(forKey: "omni.computeChoicePending")
            return
        }
        let existing = (try? Self.indexURL()).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
        computeUnit = .gpu
        computeChoicePending = !existing
        OmniPrefs.set(computeUnit.rawValue, forKey: "omni.computeUnit")
        OmniPrefs.set(computeChoicePending, forKey: "omni.computeChoicePending")
    }

    func finishComputeChoice(_ unit: OmniEngine.ComputeUnit) {
        computeUnit = unit
        computeChoicePending = false
        OmniPrefs.set(false, forKey: "omni.computeChoicePending")
    }

    /// Hand the loaded engine its unit, off the main actor. The text program is written from the
    /// engine's own weights the first time and its shortest length compiled (Nano ~7 s, Small ~27 s);
    /// every other size compiles the first time something needs it.
    func applyComputeUnit() {
        guard let engine, !benchmarkHoldsEngine else { return }   // the benchmark's is on the GPU; giveEngineBack comes here after it
        aneBuildGeneration += 1   // a build still running for the other setting stops at its next step
        let unit = computeUnit
        guard unit == .neuralEngine else {
            setStoreOffGPU(false)
            _ = engine.setComputeUnit(.gpu, cache: OmniEngine.defaultANECache)
            // After the switch: from here a release still waiting for the gate stops, and one that had
            // already decided has its flag up (OmniEngine.releaseGPUTowers).
            let released = engine.gpuTowersReleased
            neuralEngineStatus = .off
            // Neural Engine mode let go of the GPU towers: load them again (the programs serve
            // images and recordings meanwhile, text is on the GPU at once).
            if released { Task { await self.reloadEngine(forGPUTowers: true) } }
            return
        }
        guard neuralEngineAvailable else { setStoreOffGPU(false); neuralEngineStatus = .unavailable; return }
        // The store's scans and the folder map leave the GPU at once (OmniCompute); indexing waits
        // for the Neural Engine (neuralEngineStandDownLifted), a query meanwhile embeds on the GPU.
        setStoreOffGPU(true)
        if engine.neuralEngineActive, engine.neuralEnginePhase == .video { anePhase = .video; neuralEngineStatus = .ready; return }
        anePhase = .none
        neuralEngineStatus = .preparing(.init(fraction: 0, stage: .writing))
        if isIndexing { indexingPausedForANE = true; pauseIndexing() }
        else if isIndexWorkInFlight { pauseIndexing() }   // the stand-down's lift takes what it re-queues
        // An isolated run keeps its programs in scratch (-omni.ane.cache.dir), like the OCR cache.
        let cache = UserDefaults.standard.string(forKey: "omni.ane.cache.dir").map { URL(fileURLWithPath: $0, isDirectory: true) }
            ?? OmniEngine.defaultANECache
        let generation = aneBuildGeneration
        let gate = AneBuildGate(generation)
        aneBuildGate = gate
        // ONE BUILD AT A TIME: a build cannot stop inside a compile, and two writing one program's
        // weight file at once would race. A new one waits for the last to wind down.
        let previous = aneBuildTask
        aneBuildTask = Task.detached(priority: .utility) { [weak self] in
            await previous?.value
            guard !gate.cancelled else { return }
            var shown: OmniEngine.NeuralEngineBuild?
            let ok = engine.setComputeUnit(.neuralEngine, cache: cache, progress: { b in
                // To whole percent and minute: @Observable notifies on every write.
                let r = OmniEngine.NeuralEngineBuild(fraction: (b.fraction * 100).rounded() / 100, stage: b.stage,
                                                     secondsLeft: b.secondsLeft.map { max(30, ($0 / 60).rounded() * 60) })
                guard r != shown else { return }
                shown = r
                Task { @MainActor in
                    guard let self, self.aneBuildGate === gate, !gate.cancelled else { return }
                    self.neuralEngineStatus = .preparing(r)
                }
            }, isCancelled: { gate.cancelled }, onPhase: { phase in
                Task { @MainActor in
                    guard let self, self.aneBuildGate === gate, !gate.cancelled, self.engine === engine else { return }
                    self.neuralEnginePhaseReached(phase)
                }
            })
            await MainActor.run {
                guard let self, self.aneBuildGate === gate, self.engine === engine, self.computeUnit == .neuralEngine else { return }
                self.neuralEngineStatus = ok ? .ready : .unavailable
                if !ok { self.setStoreOffGPU(false) }   // nothing to run on but the GPU
                self.supportsImages = engine.supportsImages
                self.audioSupported = engine.supportsAudio
            }
        }
    }
    private var aneBuildGeneration = 0 { didSet { aneBuildGate?.cancelled = true } }

    /// Move the store's scans (and the folder map) between the GPU and the CPU. The store's resident
    /// form is rebuilt for the new unit off the main actor and warmed, as at launch, so no search
    /// pays for it: on the CPU the one-bit funnel takes over from 125k rows, on this GPU from 1M.
    @discardableResult
    func setStoreOffGPU(_ off: Bool) -> Task<Void, Never>? {
        guard OmniCompute.offGPU != off else { return nil }
        OmniCompute.offGPU = off
        guard let store, let dim = engine?.dim else { return nil }
        return Task.detached(priority: .utility) {
            store.computeUnitChanged()
            _ = store.search([Float](repeating: 0, count: dim), topK: 10, markActive: false)
        }
    }
    private var aneBuildGate: AneBuildGate?
    private var aneBuildTask: Task<Void, Never>?

    /// Search-as-you-type (default). OFF = the search runs on Return only; typing still parses
    /// filters and offers suggestions. Kinder to low-end GPUs, where every keystroke's embed +
    /// scan is noticeable.
    var instantSearchEnabled: Bool = true {
        didSet { guard oldValue != instantSearchEnabled else { return }; persistPerf() }
    }

    /// Open-vocabulary image tags: newly indexed images get a content-tag snippet ("cat, couch,
    /// crib") scored during the same embedding forward pass, replacing the bare filename.
    /// Existing rows keep their snippet until their file next (re)indexes.
    var imageTagsEnabled: Bool = true {
        didSet {
            guard oldValue != imageTagsEnabled else { return }
            persistPerf()
            // Off: stop a re-tag batch before the tagger goes. Its files would otherwise re-embed
            // with no tagger and store EMPTY tags over the ones they had ("existing rows are
            // untouched either way"). Discard, so its finished images are not stored either.
            if !imageTagsEnabled, tagBackfillActive { indexer?.cancel() }
            Task { await self.ensureTagger() }
        }
    }

    // Index storage info (for the Settings > Model tab).
    var dbPath = ""
    var dbSizeBytes: Int64 = 0
    /// What the store is doing while it opens, or nil when it is not doing anything slow enough to
    /// name. ONE bar (`loadingProgress`) spans the whole launch; this only decides what the launch
    /// screen CALLS the phase it is in, so the words track the work instead of saying "loading the
    /// model" through a database rewrite.
    var storePhase: StoreOpenPhase? = nil
    /// Title for the launch screen. The store's phase when it has one, because that is the part
    /// that can take tens of seconds; the model otherwise, which is what a normal launch is doing.
    var launchTitle: String {
        if migratingIndex { return String(localized: "Moving your index", comment: "Title of the launch screen while the index is copied to another folder") }
        if warmingIndex { return String(localized: "Preparing search", comment: "Title of the launch screen while the index is read into memory") }
        switch storePhase {
        case .upgradingIndex: return String(localized: "Upgrading your index", comment: "Title of the launch screen while the index is converted to a newer format")
        case .compactingIndex: return String(localized: "Compacting your index", comment: "Title of the launch screen while unused space in the index is reclaimed")
        case .loadingIndex:   return String(localized: "Loading your index", comment: "Title of the launch screen while the index opens")
        case nil:             return String(localized: "Loading the Omni model", comment: "Title of the launch screen while the embedding model loads")
        }
    }
    var launchSymbol: String { CenteredStatus.moleSerious }
    /// One-time storage migration: rows already converted, rows total, bytes still to reclaim.
    /// nil when there is nothing to do, so a finished index shows no banner at all.
    var storageMigration: (done: Int, total: Int, bytesToReclaim: Int64)? = nil
    private func assignStorageMigration(_ m: (done: Int, total: Int, bytesToReclaim: Int64)?) {
        if storageMigration.map({ [$0.done, $0.total, Int($0.bytesToReclaim)] })
            != m.map({ [$0.done, $0.total, Int($0.bytesToReclaim)] }) {
            storageMigration = m
        }
    }
    /// The migration's progress alone, for the row that shows it. The stats tick that brings it
    /// stops with indexing, and on a new index the stamp that finishes the work lands two seconds
    /// after the last write: the row sat at "0%" until the next pass (review 2026-11-02).
    func refreshStorageMigration() async {
        guard let store else { return }
        let m = await Task.detached(priority: .utility) { store.storageMigration }.value
        assignStorageMigration(m)
    }
    /// On-disk cost per file. The index is not one file, and a single number for it reads as though
    /// it were - after the migration the database is the smallest of the three that matter.
    var diskUse: [VectorStore.DiskUse.Entry] = []
    var lastIndexed: Date?
    /// The index's on-disk format, straight from `PRAGMA user_version`. Shown in Storage so the
    /// v4 -> v5 migration has a visible finish line: 5 means it is done, anything less means it
    /// is still on the way. 0 while no index is open.
    var indexSchemaVersion: Int32 = 0
    /// SERVED SEARCH READS THIS TOO (servedIndexObsolete): between a weights change and the rebuild,
    /// the vectors are the old model's and a query is the new one's, so a served search would rank
    /// with nothing in common. The window says the index is waiting; a served search says the same.
    var indexObsolete = false { didSet { if indexObsolete != oldValue { Self.servedIndexObsolete.set(indexObsolete) } } }
    nonisolated static let servedIndexObsolete = ServingHold()
    nonisolated static let servedRebuildingMessage = "Omni is rebuilding its index for the current model; search answers again when it finishes."
    var indexStoredDim = 0                  // actual vector dim of the current index (0 if empty)
    var indexModelVariantRaw: String?       // model variant recorded when the index was built
    /// The model variant the current index was built with - recorded in meta, else inferred from the
    /// stored vector dim (768 = Nano, 1024 = Small). Used to offer "switch back" vs "reindex".
    var indexBuiltVariant: ModelVariant? {
        if let raw = indexModelVariantRaw, let v = ModelVariant(rawValue: raw) { return v }
        switch indexStoredDim { case 768: return .nano; case 1024: return .small; default: return nil }
    }
    let embeddingVersion = omniEmbeddingVersion
    /// Engine vector dimension, captured at load; used to derive the fingerprint.
    private var engineDim = 0
    /// Composite fingerprint of everything that changes which vectors land in the index:
    /// code version + model identity + dimension + enabled kinds + index-time thresholds.
    /// Computed on demand so it always reflects the current settings (changing a vector
    /// affecting setting mid-session immediately re-derives indexObsolete).
    private var fingerprint: String {
        guard !modelPath.isEmpty, engineDim > 0 else { return "" }
        return computeFingerprint(modelDir: URL(fileURLWithPath: modelPath), dim: engineDim)
    }

    private var engine: OmniEngine?
    private var store: VectorStore?
    private var indexer: Indexer?
    /// Exact chunk text for the served search's passages (and the result rows'), kept in step with
    /// the cutter settings of the latest pass by `effectiveSettings`.
    @ObservationIgnored private var passageRecovery: PassageRecovery?
    private var searchToken = 0

    /// One reading of where Omni's own memory is going. `total` is the process phys_footprint -
    /// the number Activity Monitor calls Memory - and the parts are measured, not apportioned:
    /// `model` and `cache` come from MLX, `index` from the store's resident arena + row table.
    /// `other` is the REMAINDER (UI, thumbnails, SQLite page cache, frameworks), so the parts
    /// always add up to the total exactly and no slice is ever invented.
    struct MemorySample: Equatable {
        static func == (a: MemorySample, b: MemorySample) -> Bool {
            a.total == b.total && a.model == b.model && a.cache == b.cache && a.index == b.index
                && a.other == b.other && a.indexGPU == b.indexGPU && a.indexCPU == b.indexCPU
                && a.viz == b.viz && a.indexFresh == b.indexFresh
                && a.parts.count == b.parts.count
                && zip(a.parts, b.parts).allSatisfy { $0.name == $1.name && $0.bytes == $1.bytes }
        }
        var total = 0, model = 0, cache = 0, index = 0, other = 0
        /// The Index slice split by where it lives, kept for the log and for anyone asking why a
        /// mostly-mmapped index costs RAM at all: `indexGPU` is the quantized base held as
        /// MLXArrays, `indexCPU` is the row table plus the vector arena's not-yet-folded tail.
        /// The big bf16 base is mapped from the on-disk sidecar and appears in NEITHER - clean
        /// file-backed pages cost no footprint.
        var indexGPU = 0, indexCPU = 0
        /// The store's own table-by-table accounting, biggest first. This is what turns "Other is
        /// 2.7 GB" into a list of structures a person can act on, and it is the only thing in this
        /// struct that is not a single number.
        var parts: [(name: String, bytes: Int)] = []
        /// The folder map's RETAINED state: the live layout, its kNN graph, and every layout the
        /// projection cache is holding for instant revisits. This is what the map still costs once
        /// it is drawn - roughly 100 B per dot. It is deliberately NOT the peak: showing a map also
        /// bursts through GPU tiles and (before streaming) a whole-folder vector buffer, and those
        /// are transient MLX allocations that land in `cache`/`other` while they are alive.
        ///
        /// LOG ONLY. It is a sliver next to Model and Index, so the Settings breakdown folds it into
        /// `Other` rather than spending a fifth colour on it; this stays to answer "is the map
        /// holding on to something" from OMNI_MEM_LOG without a screenshot.
        var viz = 0
        /// How long the sample took (mach + MLX counters only - the store is read off-thread).
        /// `indexFresh` is false when the store queue was busy and the previous index numbers
        /// were carried forward. Logged, never shown in the UI.
        var sampleUs = 0.0
        var indexFresh = true
    }

    /// Opt-in memory trace, same idiom as OMNI_PERF_LOG: one line every 5 s with the SAME numbers
    /// the Settings breakdown shows, so the attribution can be checked on a real index without a
    /// screenshot (and while a long index pass runs unattended). `omniMemLogEnabled` also gates the
    /// Settings sampler's own tick line, so the gating can be watched from the log rather than
    /// inferred. Launch from a terminal with
    ///   OMNI_MEM_LOG=1 /Applications/Omni.app/Contents/MacOS/Omni 2> ~/omni-mem.log
    func startMemoryLogIfRequested() {
        guard omniMemLogEnabled else { return }
        Task { [weak self] in
            while let self, !Task.isCancelled {
                let s = await self.sampleMemory()
                let mb = { (b: Int) in String(format: "%.0f", Double(b) / 1_048_576) }
                let parts = s.parts.map { "\($0.name)=\(mb($0.bytes))" }.joined(separator: " ")
                let line =
                    "[mem] total=\(mb(s.total))MB model=\(mb(s.model))MB cache=\(mb(s.cache))MB index=\(mb(s.index))MB (gpu=\(mb(s.indexGPU)) cpu=\(mb(s.indexCPU))) viz=\(mb(s.viz))MB other=\(mb(s.other))MB sample=\(String(format: "%.0f", s.sampleUs))us fresh=\(s.indexFresh ? 1 : 0)\n"
                    + "[mem-parts] \(parts)\n"
                FileHandle.standardError.write(Data(line.utf8))
                try? await Task.sleep(for: .seconds(5))
            }
        }
    }

    /// Last store reading, reused when the store queue is busy - see sampleMemory().
    @ObservationIgnored private var lastSearchMemory = VectorStore.SearchMemory()

    /// Bytes the visualization owns. Points and kNN only - the paths inside ProjectionPoint are
    /// heap strings this deliberately does not chase (they are the store's own row strings, shared
    /// not copied), so this under-reports rather than guesses. The view's own GPU/host arrays
    /// (positions, two colour buffers) belong to the SwiftUI view and are not reachable from here;
    /// they stay in `other`.
    ///
    /// The live layout is counted ONLY when it is not also in the cache: `applyProjection` assigns
    /// the cached arrays, so `folderProjection` and `projectionCache[selected]` are the same
    /// storage, and adding both reported the current folder's map at twice its size.
    private var vizBytes: Int {
        let pt = MemoryLayout<ProjectionPoint>.stride
        var n = 0
        let live = selectedFolderForViz.flatMap { projectionCache[$0] }
        if live == nil { n += folderProjection.count * pt + folderKNN.count * MemoryLayout<Int32>.stride }
        for r in projectionCache.values { n += r.points.count * pt + r.knn.count * MemoryLayout<Int32>.stride }
        return n
    }

    /// Sample the breakdown. Nothing here runs on the main actor, and nothing BLOCKS on a lock the
    /// app's real work uses: the footprint and MLX reads are mach/allocator counters (19 us for the
    /// whole sample, measured), and the one shared lock - the store queue - is taken ASYNC with a
    /// deadline. A bulk index write can own that queue for tens of ms (23 ms measured); rather than
    /// park a thread there once a second, the sample gives up and reuses the previous numbers.
    nonisolated func sampleMemory() async -> MemorySample {
        let store = await self.store
        let vizBytes = await self.vizBytes
        let previous = await self.lastSearchMemory
        let (search, fresh) = await Self.searchMemory(store, fallback: previous)
        await MainActor.run { self.lastSearchMemory = search }
        return await Task.detached(priority: .utility) {
            var s = MemorySample()
            let t0 = DispatchTime.now().uptimeNanoseconds
            s.total = SystemProbe.footprintBytes()
            s.cache = omniGPUCacheMemory()
            // The quantized base is MLXArrays, so MLX counts it as active memory - but it is the
            // INDEX, not the model. Move it across, or the Model slice absorbs 1.4 GB of search
            // data and the user is told the weights are twice their real size.
            s.indexFresh = fresh
            s.indexGPU = search.gpu - search.scanMapped
            s.indexCPU = search.cpu
            s.index = search.total
            s.parts = search.parts
            // And MLX counts what it only maps: the weights and the scan lie in their files, whose pages are the system's.
            s.model = max(0, omniGPUActiveMemory() - search.gpu - omniMappedModelBytes())
            // Clamp before subtracting: the three measured parts come from different clocks (MLX
            // can allocate between the footprint read and its own), so a momentary overshoot must
            // shrink a slice rather than produce a negative remainder that breaks the bar.
            // Measured and logged, but NOT subtracted: the breakdown does not show a Visualization
            // slice (see MemoryBreakdown.slices), so taking it out of `other` here would leave the
            // capacity bar's slices summing to less than the total it is drawn against.
            s.viz = vizBytes
            let parts = s.model + s.cache + s.index
            if parts > s.total { s.total = parts }
            s.other = s.total - parts
            s.sampleUs = Double(DispatchTime.now().uptimeNanoseconds - t0) / 1000
            return s
        }.value
    }

    /// Ask the store for its memory numbers without ever blocking on its queue. Resolves with the
    /// fresh reading if the queue answers within the deadline, otherwise with `fallback` (the
    /// previous reading) - the monitor showing one-second-stale index bytes is invisible; a
    /// stalled sampler thread during a heavy index pass is not.
    private nonisolated static func searchMemory(_ store: VectorStore?,
                                                 fallback: VectorStore.SearchMemory)
        async -> (VectorStore.SearchMemory, Bool) {
            guard let store else { return (.init(), true) }
            return await withCheckedContinuation { cont in
                let done = OSAllocatedUnfairLock(initialState: false)
                @Sendable func finish(_ m: VectorStore.SearchMemory, _ fresh: Bool) {
                    let first = done.withLock { was -> Bool in
                        if was { return false }
                        was = true
                        return true
                    }
                    if first { cont.resume(returning: (m, fresh)) }
                }
                store.residentSearchMemory { finish($0, true) }
                DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + .milliseconds(60)) {
                    finish(fallback, false)
                }
            }
    }

    /// Owns the in-process HTTP serving layer. Constructed eagerly so it can load its own
    /// "omni.serving.*" defaults in init; the engine and store are handed to it in bootstrap via
    /// attach(), which also auto-starts the server when the user had it enabled last session. The
    /// engine/store stay private - attach() is the only seam the serving layer sees.
    let serving = ServingController()
    /// Linked Macs (docs/notes/link.md): other Macs running Omni that this one searches, and that
    /// search this one. Quiet until the user links one.
    let link = LinkController()

    // Linked Macs' half of the current search (App/Link/AppModel+Link.swift).
    @ObservationIgnored var localHits: [SearchHit] = []
    @ObservationIgnored var remoteHits: [String: [SearchHit]] = [:]
    @ObservationIgnored var remoteTasks: [Task<Void, Never>] = []
    @ObservationIgnored var remoteInFlight: Set<String> = []
    /// The local half of the current search has landed (remote replies wait for it, so a fast
    /// linked Mac never shows its hits over the previous query's local ones).
    @ObservationIgnored var localLanded = false
    /// What a search scoped to a linked Mac will settle on (its resolved token).
    @ObservationIgnored var pendingResolved = ""
    /// The search is scoped to a linked Mac or one of its folders (its sidebar row).
    var linkedScope: LinkedScope? = nil
    /// A linked Mac's file being fetched to open, preview or share, and the last fetch that failed.
    var remoteOpening: String? = nil
    var remoteError: String? = nil
    /// Headers in the result list: before group N, "On <Mac>" (a linked Mac in another vector space).
    private(set) var resultSections: [Int: String] = [:]
    var currentSearchToken: Int { searchToken }
    /// When the current search started, for the perf log's search-to-results times.
    @ObservationIgnored var searchStartedAt = Date.distantPast
    var lastQueryVectorForLink: [Float]? { lastQueryVector }

    /// The live model, for the app-level quit handler (a global AppKit callback with no other seam to
    /// reach it). Weak so it never keeps the model alive.
    static weak var shared: AppModel?

    init() {
        // The store's OMNI_SEARCH_TIMING lines are `print`s; piped, stdout is block-buffered and the
        // app leaves through `_exit`, so without this they never arrive.
        if ProcessInfo.processInfo.environment["OMNI_SEARCH_TIMING"] == "1" { setvbuf(stdout, nil, _IONBF, 0) }
        omniPerfLog("launch model-init")
        Self.shared = self
        // At launch, not when Settings is opened: the workspace asks whether the OCR model is
        // installed long before anyone visits a settings tab, and a model still sitting at the old
        // path would read as missing.
        DispatchQueue.global(qos: .utility).async { OCRModelCatalog.migrateLegacyInstall() }
        watchModelFolder()
        refreshDecisionInstalled()
        loadRoots()
        loadPhotoSources()
        loadSettings()
        loadIgnore()
        loadPerf()
        loadHistory()   // the query-image sweep and the dead-recents prune run when it arrives
        watchCalendarDay()
        MainPoolDrain.install()
        if let raw = UserDefaults.standard.string(forKey: "omni.historyMode"), let m = HistoryMode(rawValue: raw) { historyMode = m }
        if UserDefaults.standard.object(forKey: "omni.saveServingHistory") != nil {
            saveServingHistory = UserDefaults.standard.bool(forKey: "omni.saveServingHistory")
        }
        // Setting historyRetentionDays runs the day-based prune via didSet, so stale recents are
        // cleaned up at launch. integer(forKey:) returns 0 when unset -> keep the 31-day default.
        let retain = UserDefaults.standard.integer(forKey: "omni.historyRetentionDays")
        if retain > 0 { historyRetentionDays = retain } else { pruneHistory(); persistHistory() }
        if let raw = UserDefaults.standard.string(forKey: "omni.viewMode"), let m = ResultViewMode(rawValue: raw) { viewMode = m }
        omniPerfLog("launch model-init done")
        // The model's load, begun now: bootstrap is asked for here but runs once AppKit has finished
        // launching, ~230 ms on, and takes this load when it asks for the same (OmniEngine.loadAhead).
        if !UserDefaults.standard.bool(forKey: "omni.forceOnboarding") {
            let towers = enabledKindTowers, validate = computeUnit != .neuralEngine
            OmniEngine.loadAhead {
                Self.resolvedModelDir().map { .init(modelDir: $0, keepVision: towers.vision, keepAudio: towers.audio, validateMedia: validate) }
            }
        }
        Task { await bootstrap() }
        if Self.testArgument("bootstrapTwice") != nil { Task { await bootstrap() } }   // a Settings switch during the load
        PerfScript.runIfRequested(self)
    }

    /// THE SHARED TEMPORARY DIRECTORY IS SWEPT ONLY BY THE INSTANCE THAT STAYS. This ran from init, and
    /// the App struct builds the model before applicationWillFinishLaunching (logged: model built,
    /// then will-finish), so a redundant launch that was about to exit first deleted the staging
    /// folders of the instance it was deferring to: everything of theirs is older than its launch.
    /// From applicationDidFinishLaunching, which a redundant launch never reaches. Not from a run
    /// isolated by `-omni.dbDir` either: beside the user's Omni, it is that same second process.
    func sweepTemporaryFilesOnce() {
        guard !Self.isolatedByLaunchArgument else { return }
        omniPerfLog("launch temp sweep")
        Self.sweepDroppedImageTemps()
        // Reclaim the stores a paper run left behind if it was killed mid-run. Off the main thread:
        // it is a $TMPDIR scan and can delete hundreds of MB. Unconditional by design - the gate
        // being closed is exactly the case where nothing else would ever clean up.
        DispatchQueue.global(qos: .utility).async { PaperFS.sweepAbandonedRuns() }
    }

    /// Reclaim leftover staging temp dirs from previous sessions. Two kinds, and both are written
    /// by the same gesture at different ends: `omni-drop-` is a file-promise receive dir (a browser
    /// drag that materializes a file), `omni-paste-` is where pasted image BYTES become a file the
    /// transcription pane can open. Neither is needed across launches, and nothing deletes them
    /// mid-session, so they accumulate - four of them turned up in a single afternoon of testing
    /// the paste path, which is how the second prefix got here.
    private static let stagingTempPrefixes = ["omni-drop-", "omni-paste-"]

    ///
    /// OFF THE MAIN THREAD. It lists the whole temporary directory, which is shared with every other
    /// process of the user's and can hold tens of thousands of entries: 50,793 on the development
    /// Mac, where the listing cost 2.3 s of the launch before the index had even started to open.
    /// Because it now runs alongside this session, it only removes what is OLDER than the launch -
    /// a file dropped in the first seconds must not be swept out from under the search it started.
    private static func sweepDroppedImageTemps() {
        let launched = Date()
        let prefixes = stagingTempPrefixes
        DispatchQueue.global(qos: .utility).async {
            let tmp = FileManager.default.temporaryDirectory
            guard let entries = try? FileManager.default.contentsOfDirectory(
                at: tmp, includingPropertiesForKeys: [.creationDateKey]) else { return }
            for url in entries where prefixes.contains(where: url.lastPathComponent.hasPrefix) {
                let created = (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate
                if let created, created >= launched { continue }
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// Reclaim query-image dirs not referenced by a bookmark. A dropped/pasted image search keeps its
    /// bytes under query-images/<hash>/ so an explicit bookmark survives launches; everything else was
    /// a one-off lookup and is removed on the next launch. Runs after loadHistory (needs the bookmarks).
    private func sweepUnsavedQueryImages() {
        for sub in unsavedQueryImages { try? FileManager.default.removeItem(at: sub) }
    }

    /// Drop non-bookmarked file recents that point at a gone *ephemeral* file - the dropped/pasted-image
    /// recents older versions wrote under a since-deleted temp/query-images path. Scoped to those paths
    /// on purpose: a missing real file is left alone (it may just be on an unmounted volume right now),
    /// and bookmarks are always kept.
    private func pruneDeadFileRecents() {
        let tmp = FileManager.default.temporaryDirectory.path
        let before = searchHistory.count
        searchHistory.removeAll { item in
            guard !item.bookmarked, item.isFile, let p = item.filePath,
                  !FileManager.default.fileExists(atPath: p) else { return false }
            return p.hasPrefix(tmp) || p.contains("/omni-drop-") || Self.isQueryImage(URL(fileURLWithPath: p))
        }
        if searchHistory.count != before { persistHistory() }
    }

    // MARK: - The calendar day

    /// TODAY, AS THE WINDOW WORDS IT: the start of the current day in the Mac's calendar and time
    /// zone. Observed, and moved when the day turns (`watchCalendarDay`). Whatever says "Today" or
    /// "Yesterday", opens a folder because it is recent or folds one because it is old reads this
    /// and never `Date()`: a body that asks the clock is not run again when the clock moves. Omni
    /// left running over midnight went on calling yesterday's searches "Today", and the next
    /// search then made a second "Today" above it, since a day's row is drawn from its date and
    /// its date had not changed (Han, 2026-11-30).
    private(set) var calendarDay = Calendar.current.startOfDay(for: Date())
    /// `dayturn:<n>` (perf script): the day, n days on from the clock's.
    @ObservationIgnored private var dayOffsetForScript = 0
    @ObservationIgnored private var dayObservers: [NSObjectProtocol] = []

    /// The system says when the day turns (also after a sleep through midnight, on waking), when
    /// the clock is set and when the time zone moves; it promises no exact time for the first, so
    /// the day is read again whenever Omni comes to the front.
    private func watchCalendarDay() {
        guard dayObservers.isEmpty else { return }
        let center = NotificationCenter.default
        let sources: [(NotificationCenter, Notification.Name)] = [
            (center, .NSCalendarDayChanged), (center, .NSSystemClockDidChange), (center, .NSSystemTimeZoneDidChange),
            (center, NSApplication.didBecomeActiveNotification),
            (NSWorkspace.shared.notificationCenter, NSWorkspace.didWakeNotification),
        ]
        for (from, name) in sources {
            dayObservers.append(from.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.refreshCalendarDay() }
            })
        }
    }

    private func refreshCalendarDay() {
        let cal = Calendar.current
        let today = cal.startOfDay(for: cal.date(byAdding: .day, value: dayOffsetForScript, to: Date()) ?? Date())
        guard today != calendarDay else { return }
        calendarDay = today
        omniPerfLog("calendar-day " + SidebarFolds.dayKey(today))
        // What the new day makes too old leaves now, not at the next search.
        let before = searchHistory.count
        pruneHistory()
        if searchHistory.count != before { persistHistory() }
    }

    /// `dayturn:<n>` (perf script): the day turns n times, told as the system tells it.
    func turnDayForScript(_ days: Int) {
        dayOffsetForScript += days
        NotificationCenter.default.post(name: .NSCalendarDayChanged, object: nil)
    }

    // MARK: - Search history

    /// The sidebar's Bookmarks section, most recently used first.
    var historyBookmarks: [HistoryItem] {
        searchHistory.filter { $0.bookmarked }.sorted { $0.lastUsed > $1.lastUsed }
    }

    /// The sidebar's History section: one folder per calendar day over the last `historyDayFolders`
    /// days, then one per calendar MONTH (Han, 2026-10-26: with history kept forever a folder a day
    /// was 365 rows a year, and the sidebar's List diffs with the square of its rows). Newest first,
    /// each as its range of `searchHistory` - the list is newest first, so a day or a month is one
    /// run of it, found by bisection, and only an OPEN folder's rows are ever copied out
    /// (`historyItems(in:)`). Built once per change of the list, and again when the day turns.
    var historyDays: [(day: Date, range: Range<Int>, month: Bool)] {
        let items = searchHistory
        let cal = Calendar.current
        let today = calendarDay
        if daysCache.revision == historyRevision, daysCache.today == today { return daysCache.days }
        let cutoff = cal.date(byAdding: .day, value: -(Self.historyDayFolders - 1), to: today) ?? today
        var days: [(day: Date, range: Range<Int>, month: Bool)] = []
        var i = 0
        while i < items.count {
            let used = items[i].lastUsed
            let month = used < cutoff
            let start = month ? (cal.dateInterval(of: .month, for: used)?.start ?? cal.startOfDay(for: used))
                              : cal.startOfDay(for: used)
            var lo = i + 1, hi = items.count
            while lo < hi { let m = (lo + hi) / 2; if items[m].lastUsed >= start { lo = m + 1 } else { hi = m } }
            if items[i ..< lo].contains(where: { !$0.bookmarked }) { days.append((start, i ..< lo, month)) }
            i = lo
        }
        daysCache = (historyRevision, today, days)
        return days
    }
    /// Days shown one folder each, today included; older searches fold by month.
    static let historyDayFolders = 30
    @ObservationIgnored private var daysCache: (revision: Int, today: Date, days: [(day: Date, range: Range<Int>, month: Bool)])
        = (-1, .distantPast, [])

    /// The recent searches of one day folder.
    func historyItems(in range: Range<Int>) -> [HistoryItem] {
        searchHistory[range.clamped(to: searchHistory.indices)].filter { !$0.bookmarked }
    }

    /// Put `item` where its `lastUsed` belongs in the newest-first list - the front, for anything
    /// used just now, unless the clock went back.
    private func placeHistory(_ item: HistoryItem) {
        var lo = 0, hi = searchHistory.count
        while lo < hi { let m = (lo + hi) / 2; if searchHistory[m].lastUsed > item.lastUsed { lo = m + 1 } else { hi = m } }
        searchHistory.insert(item, at: lo)
    }

    /// Row `i`, changed by `edit` and used just now: taken out and put back at the front.
    private func touchHistory(at i: Int, _ edit: (inout HistoryItem) -> Void) {
        var item = searchHistory.remove(at: i)
        edit(&item)
        item.lastUsed = Date()
        placeHistory(item)
    }

    /// Snapshot of the active filters + sort, stored with a recorded query and restored on re-run.
    private func currentSearchContext() -> (kinds: [String], folder: String?, ext: String, dateRange: String, sort: String) {
        (filterKinds.map { $0.rawValue }, filterFolder?.path, filterExt, dateRange.rawValue, sortOrder.rawValue)
    }

    /// Debounced recorder (driven by ContentView at ~2x the search box's debounce, so only settled
    /// queries land). Skips the query that was just launched from a history click (no re-record), and
    /// collapses live-typed prefixes so "ca" -> "cat" leaves only "cat".
    func recordCurrentSearchToHistory(viaSubmit: Bool = false) {
        // Honor the History recording mode: auto records on the typing debounce or on submit;
        // onSubmit records only when the user pressed Return; manual records nothing automatically.
        switch historyMode {
        case .auto: break
        case .onSubmit: if !viaSubmit { return }
        case .manual: return
        }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // Need semantic text to embed (q), and skip the item just launched from a history click.
        guard q.count >= 2, raw != lastHistoryRunQuery else { return }
        let ctx = currentSearchContext()
        let incoming = HistoryItem(query: q, bookmarked: false, lastUsed: Date(), rawQuery: raw)
        let lower = incoming.folded
        // Identity/dedup/prefix-collapse use the full typed string (qualifiers included), so
        // "type:pdf budget" and "budget" are distinct entries and live-typed prefixes still collapse.
        // Typed rows only: an agent's search is never a prefix someone was typing.
        if searchHistory.contains(where: { isLiveTypedPrefix($0, of: lower) }) {
            searchHistory.removeAll { isLiveTypedPrefix($0, of: lower) }
        }
        // Canonical, not the literal string: see `HistoryItem.canonicalKey`. The parse runs only on
        // rows with the same words; every typed row has its semantic text in `query`.
        let incomingKey = incoming.canonicalKey
        let qLower = q.lowercased()
        if let i = searchHistory.firstIndex(where: { !$0.isFile && !$0.isServed && $0.query.utf8.count == q.utf8.count
            && $0.query.lowercased() == qLower && $0.canonicalKey == incomingKey }) {
            touchHistory(at: i) {
                $0.query = q; $0.rawQuery = raw
                $0.kinds = ctx.kinds; $0.folder = ctx.folder
                $0.ext = ctx.ext; $0.dateRange = ctx.dateRange; $0.sortOrder = ctx.sort
            }
        } else {
            var item = incoming
            item.kinds = ctx.kinds; item.folder = ctx.folder; item.ext = ctx.ext
            item.dateRange = ctx.dateRange; item.sortOrder = ctx.sort
            placeHistory(item)
        }
        pruneHistory()
        persistHistory()
    }

    private func isLiveTypedPrefix(_ item: HistoryItem, of lower: String) -> Bool {
        !item.bookmarked && !item.isFile && !item.isServed && !item.folded.isEmpty
            && item.folded.utf8.count < lower.utf8.count && lower.hasPrefix(item.folded)
    }

    /// Remember a search that arrived over the server. Called from the serving backend, which runs
    /// off the main actor, so the hop happens at the call site.
    ///
    /// Deliberately NOT routed through recordCurrentSearchToHistory: that one reads the search box,
    /// the active filters and the typing state, none of which describe a request that arrived over a
    /// socket. It also collapses live-typed prefixes ("ca" -> "cat"), which would silently eat an
    /// agent's genuinely distinct queries.
    func recordServedSearch(_ raw: String, surface: ServedSurface = .rest) {
        guard saveServingHistory else { return }
        let q = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard q.count >= 2 else { return }
        let source: String = switch surface {
            case .rest: HistorySource.serving.rawValue
            case .mcp: HistorySource.mcp.rawValue
            case .cli: HistorySource.cli.rawValue
            case .intent: HistorySource.serving.rawValue
        }
        var item = HistoryItem(query: q, bookmarked: false, lastUsed: Date(), rawQuery: q)
        item.source = source
        let key = item.folded
        // TAKEN OUT while it changes. Copied out with `servedKeys` still holding it, the set was
        // shared, so the insert below copied all of it - every served query in the history, per
        // search: half the main thread at 75,000 (2026-12-13, ui.md "The History an agent filled
        // in a day").
        var keys = servedKeys.take() ?? Set(searchHistory.lazy.filter(\.isServed).map(\.folded))
        historyEditIsServed = true
        defer { historyEditIsServed = false }
        if keys.contains(key), let i = searchHistory.firstIndex(where: { $0.isServed && $0.folded == key }) {
            // The same text can arrive first over REST and later from an agent. The row keeps one
            // identity (both are `serving:` ids) and takes the surface that used it last, so the
            // mark tracks where the query is actually coming from. A bookmarked row keeps its text,
            // so the bookmarks are unchanged.
            touchHistory(at: i) { $0.source = source }
        } else {
            placeHistory(item)
            keys.insert(key)
        }
        servedKeys = keys
        // The in-memory insert is immediate, so the sidebar updates live. The prune and the save
        // are not: per request they are fine at human typing speed and wasteful at agent speed.
        scheduleServedHistoryFlush()
    }

    private var servedFlushScheduled = false

    /// Coalesce the prune+persist behind a burst of served searches. ARM-ONCE, not a debounce: a
    /// sustained stream of requests would push a reset-on-each-call deadline out for ever, which is
    /// the same trap the coverage stamp fell into.
    ///
    /// PACED BY WHAT A SAVE COSTS. Every save writes the whole history, which has no count cap, so
    /// a fixed 2 s under a steady stream of agents' searches is the whole file every 2 s: 28 MB
    /// each time at 100,000 searches. The wait is 20 times the last save (the folder browser's
    /// rule for a listing it follows), never under 2 s nor over a minute; a quit saves at once.
    private func scheduleServedHistoryFlush() {
        guard !servedFlushScheduled else { return }
        servedFlushScheduled = true
        let wait = min(60, max(2, 20 * Self.historySaver.lastWriteSeconds))
        Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000))
            guard let self else { return }
            self.servedFlushScheduled = false
            self.pruneHistory()
            self.persistHistory()
        }
    }

    /// Re-run a history item: restore its filters + sort (without firing a search per change), set the
    /// query, and search once. Marked so the debounced recorder won't re-record it. Returns false if
    /// it couldn't run (e.g. a file query whose file is gone) so the caller can drop the selection.
    @discardableResult
    func runHistoryQuery(_ item: HistoryItem) -> Bool {
        if item.isFile, let path = item.filePath, !ShotActions.exists(path) {
            queryError = String(localized: "\((path as NSString).lastPathComponent) no longer exists.",
                                comment: "Shown in place of results when a past search by a file is run again and the file is gone; the placeholder is the file's name")
            return false   // keep current results; don't blow them away (caller clears the selection)
        }
        if item.isFile, let path = item.filePath {
            restoreRecordedFilters(item)
            setFileQuery(URL(fileURLWithPath: path), similar: item.similar, fromHistory: true,
                         sourcePath: path)
        } else {
            // The item's canonical query string IS its full state (query + every filter as a qualifier),
            // so a single parse restores the search AND the UI selectors - no separate filter fields,
            // no leak. (Old items predating the query language fall back to their plain text; any filter
            // they had only via the menu is dropped, which is the intended cleanup.)
            let raw = item.displayText   // rawQuery ?? query - the full query-language string
            fileQuery = nil
            literalQuery = false                  // replay always starts in parse mode
            applyParsedQuery(raw)                  // sets rawQuery + all filters + semantic query + qualifier bar
            // The guard has to hold the CANONICAL string, not the one stored on the item.
            // `applyParsedQuery` rewrites the box - `in:/Users/x model` comes back as
            // `in:"/Users/x" model` - so guarding on `raw` compared an unquoted string against a
            // quoted one, never matched, and every click on a history row recorded a second,
            // quoted twin of the row that was clicked.
            lastHistoryRunQuery = rawQuery
            // A click is a single deliberate action - don't make it eat the typing debounce (180ms
            // of dead time before an often-cached, ~20ms search). Rapid click-through still
            // coalesces: search() cancels the previous in-flight work and the searchToken guard
            // drops any superseded result.
            search()
        }
        return true
    }

    /// A file entry replays under the filters it was RECORDED with, and nothing else. A text entry
    /// gets this from its string - every filter is a qualifier in it - but a file entry carries its
    /// filters beside the path, and they were stored and never read back: the replay ran under
    /// whatever was set at the time of the click (a file query saved in one folder came back with
    /// 34 results in another, against the 25 it was saved with).
    private func restoreRecordedFilters(_ item: HistoryItem) {
        showsClipboardOff = false
        if showsScreenshotsOff { showsScreenshotsOff = false }
        browsedPhotoSource = nil
        selectFolderForVisualization(nil)
        suppressFilterEffects = true
        resetAllFilters()
        filterKinds = Set(item.kinds.compactMap(FileKind.init(rawValue:)))
        filterFolders = item.folder.map { [URL(fileURLWithPath: $0, isDirectory: true)] } ?? []
        filterExt = item.ext
        dateRange = DateRange(rawValue: item.dateRange) ?? .any
        sortOrder = SortOrder(rawValue: item.sortOrder) ?? .relevance
        suppressFilterEffects = false
    }

    /// Record a file query (path-keyed dedup), storing the active filter/sort context.
    private func recordFileQueryToHistory(_ fq: FileQuery) {
        if historyMode == .manual { return }   // manual: only explicit bookmarks enter History
        let ctx = currentSearchContext()
        let path = fq.url.path
        if let i = searchHistory.firstIndex(where: { $0.filePath == path }) {
            touchHistory(at: i) {
                $0.similar = fq.similar
                $0.kinds = ctx.kinds; $0.folder = ctx.folder
                $0.ext = ctx.ext; $0.dateRange = ctx.dateRange; $0.sortOrder = ctx.sort
            }
        } else {
            var item = HistoryItem(query: "", bookmarked: false, lastUsed: Date(),
                                   kinds: ctx.kinds, folder: ctx.folder, ext: ctx.ext,
                                   dateRange: ctx.dateRange, sortOrder: ctx.sort)
            item.filePath = path; item.similar = fq.similar
            placeHistory(item)
        }
        pruneHistory()
        persistHistory()
    }

    func toggleHistoryBookmark(_ item: HistoryItem) {
        guard let i = historyIndex(of: item) else { return }
        touchHistory(at: i) { $0.bookmarked.toggle() }
        persistHistory()
    }

    func removeHistory(_ item: HistoryItem) {
        guard let i = historyIndex(of: item) else { return }
        searchHistory.remove(at: i)
        persistHistory()
    }

    /// Drop a whole date group at once - what the trash on a sidebar section header does.
    func removeHistory(_ items: [HistoryItem]) {
        let ids = Set(items.map(\.id)), texts = Set(items.map(\.displayText))
        guard !ids.isEmpty else { return }
        searchHistory.removeAll { texts.contains($0.displayText) && ids.contains($0.id) }
        persistHistory()
    }

    /// A whole day's folder (or a month's), FOUND NOW BY ITS DAY. The row is drawn with the range
    /// its searches had in the list then, and its menu stays up while searches are still
    /// recorded (an agent's, served): one more at the front and that range named the last search
    /// of the day after and left this day's oldest behind.
    func removeHistory(day: Date, month: Bool) {
        guard let folder = historyDays.first(where: { $0.day == day && $0.month == month }) else { return }
        removeHistory(historyItems(in: folder.range))
    }

    /// Where `item` is now: found by what identifies it, without building every row's `id`.
    private func historyIndex(of item: HistoryItem) -> Int? {
        if let p = item.filePath { return searchHistory.firstIndex { $0.filePath == p } }
        let key = item.folded, served = item.isServed, text = item.displayText
        return searchHistory.firstIndex {
            $0.filePath == nil && $0.isServed == served && $0.folded.utf8.count == key.utf8.count && $0.displayText == text
        }
    }

    // MARK: - Bookmark / clear (the explicit, mode-independent entry points)

    /// Is the search currently shown already saved as a bookmark?
    private(set) var currentSearchIsBookmarked = false

    /// Is there a search to act on (text typed or a file query active)?
    private(set) var hasActiveSearch = false

    /// STORED, and written only when they change (with `hasQuery`). They were computed from `rawQuery`, and the menu
    /// bar reads both, so every keystroke re-ran the app's whole `.commands` block - the menu bar
    /// rebuilt once a character. Stored flags that keep their value notify nobody.
    private func refreshSearchFlags() {
        let raw = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let active = fileQuery != nil || !raw.isEmpty
        if active != hasActiveSearch { hasActiveSearch = active }
        let any = fileQuery != nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !filterTags.isEmpty || !filterTagsExclude.isEmpty
        if any != hasQuery { hasQuery = any }
        // Runs on every keystroke and every change of the history: read against the bookmarks
        // alone, which `bookmarkKeys` keeps per change of the list.
        let marked: Bool
        if let fq = fileQuery {
            marked = bookmarkKeys.paths.contains(fq.url.path)
        } else if raw.isEmpty {
            marked = false
        } else {
            marked = bookmarkKeys.texts.contains(raw.lowercased())
        }
        if marked != currentSearchIsBookmarked { currentSearchIsBookmarked = marked }
    }

    /// The bookmarked searches' texts (lowercased) and files, rebuilt only when the list changed.
    private var bookmarkKeys: (texts: Set<String>, paths: Set<String>) {
        if bookmarkCache.revision != bookmarksRevision {
            var texts = Set<String>(), paths = Set<String>()
            let h = searchHistory
            for i in h.indices where h[i].bookmarked {
                if let p = h[i].filePath { paths.insert(p) } else { texts.insert(h[i].folded) }
            }
            bookmarkCache = (bookmarksRevision, texts, paths)
        }
        return (bookmarkCache.texts, bookmarkCache.paths)
    }
    @ObservationIgnored private var bookmarkCache: (revision: Int, texts: Set<String>, paths: Set<String>) = (-1, [], [])

    var recentHistoryCount: Int { searchHistory.lazy.filter { !$0.bookmarked }.count }
    var bookmarkCount: Int { searchHistory.lazy.filter { $0.bookmarked }.count }

    /// Toolbar action: bookmark the current search, or remove the bookmark if it already is one.
    /// The single entry point into History when the mode is `.manual`; a quick "save this" otherwise.
    func toggleBookmarkCurrentSearch() {
        let ctx = currentSearchContext()
        if let fq = fileQuery {
            let path = fq.url.path
            if let i = searchHistory.firstIndex(where: { $0.filePath == path }) {
                if fq.transient {
                    // An image search lives in History only as a bookmark; unbookmarking removes it
                    // outright (its durable bytes are reclaimed next launch) rather than demoting it to
                    // a recent, which would show a generic, soon-dangling "Dropped image" entry.
                    searchHistory.remove(at: i)
                } else {
                    touchHistory(at: i) { $0.bookmarked.toggle() }
                }
            } else {
                var item = HistoryItem(query: "", bookmarked: true, lastUsed: Date(),
                                       kinds: ctx.kinds, folder: ctx.folder, ext: ctx.ext,
                                       dateRange: ctx.dateRange, sortOrder: ctx.sort)
                item.filePath = path; item.similar = fq.similar
                placeHistory(item)
            }
            persistHistory(); return
        }
        let raw = rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty else { return }
        let lower = raw.lowercased()
        if let i = searchHistory.firstIndex(where: { !$0.isFile && $0.folded.utf8.count == lower.utf8.count && $0.folded == lower }) {
            touchHistory(at: i) { $0.bookmarked.toggle() }
        } else {
            let item = HistoryItem(query: q, bookmarked: true, lastUsed: Date(),
                                   kinds: ctx.kinds, folder: ctx.folder, ext: ctx.ext,
                                   dateRange: ctx.dateRange, sortOrder: ctx.sort, rawQuery: raw)
            placeHistory(item)
        }
        persistHistory()
    }

    /// Past searches whose text contains `typed` (not equal to it), bookmarks first, then newest: the
    /// search field's suggestions. The list is newest first, so the walk stops at the `limit`-th match;
    /// each row is a byte search of its `folded` text, not a lowercasing.
    func historyMatches(_ typed: String, limit: Int = 5) -> [HistoryItem] {
        let needle = Array(typed.lowercased().utf8)
        guard !needle.isEmpty else { return [] }
        let h = searchHistory
        return needle.withUnsafeBufferPointer { n -> [HistoryItem] in
            func matches(_ i: Int) -> Bool {
                guard h[i].folded.utf8.count > n.count, h[i].filePath == nil else { return false }
                var text = h[i].folded
                return text.withUTF8 { memmem($0.baseAddress, $0.count, n.baseAddress, n.count) != nil }
            }
            var out: [HistoryItem] = []
            for pass in 0 ..< 2 {   // bookmarks first, then the rest
                for i in h.indices where h[i].bookmarked == (pass == 0) && matches(i) {
                    out.append(h[i])
                    if out.count == limit { return out }
                }
            }
            return out
        }
    }

    /// N synthetic searches over a year, newest first: four in five from agents, the rest typed, some
    /// with qualifiers, one in fifty bookmarked. `historybench` times the paths that walk them;
    /// `seedhistory` (perf script) leaves them in place so the UI is measured at that size.
    static func syntheticHistory(_ n: Int, now: Date, bookmarkEvery: Int = 50) -> [HistoryItem] {
        (0 ..< n).map { i in
            var item = HistoryItem(query: "", bookmarked: i % bookmarkEvery == 7 % bookmarkEvery,
                                   lastUsed: now.addingTimeInterval(-Double(i) * 365 * 86_400 / Double(max(n, 1))))
            if i % 5 == 0 {
                let raw = i % 10 == 0 ? "type:pdf budget review \(i)" : "kitchen renovation quote \(i)"
                item.query = SearchQueryParser.parse(raw).semanticText; item.rawQuery = raw
            } else {
                let raw = "agent query \(i) Dell BNY Jina Omni POC benchmark 完成 结论 \(i % 977)"
                item.query = raw; item.rawQuery = raw; item.source = HistorySource.mcp.rawValue
            }
            return item
        }
    }

    /// `seedhistory:N[:M]` (perf script): the sidebar at that size, one search in M bookmarked (50).
    /// An isolated run never writes it.
    func seedHistory(_ n: Int, bookmarkEvery: Int = 50) {
        searchHistory = Self.syntheticHistory(n, now: Date(), bookmarkEvery: max(1, bookmarkEvery))
    }

    /// `historybench:N` (perf script): the time of every path that walks a history of N synthetic
    /// searches (`syntheticHistory`), on the app's own code. The real history is put back after; an isolated run
    /// never writes it.
    func runHistoryBench(_ n: Int) {
        let saved = searchHistory, savedRaw = rawQuery, savedQuery = query
        let now = Date()
        func seed() -> [HistoryItem] { Self.syntheticHistory(n, now: now) }
        func ms(_ reps: Int = 5, setup: () -> Void = {}, _ body: () -> Void) -> Double {
            var t: [Double] = []
            for _ in 0 ..< reps { setup(); let s = Date(); body(); t.append(-s.timeIntervalSinceNow * 1000) }
            return t.sorted()[t.count / 2]
        }
        searchHistory = seed()
        var data = Data()
        let encode = ms { data = (try? JSONEncoder().encode(searchHistory)) ?? Data() }
        // The launch read (off the main actor since the history went uncapped): decode and order.
        let load = ms(3) { _ = ((try? JSONDecoder().decode([HistoryItem].self, from: data)) ?? []).sorted { $0.lastUsed > $1.lastUsed } }
        let days = ms(setup: { historyRevision &+= 1 }) { _ = historyDays }
        let suggestMiss = ms { _ = historyMatches("zzqx") }
        let suggestHit = ms { _ = historyMatches("kitchen") }
        let flags = ms { rawQuery = "kitchen renovation quote 5"; rawQuery = "kitchen renovation quote 15" }
        let servedNew = ms(20) { recordServedSearch("bench served \(UUID().uuidString)", surface: .mcp) }
        let servedSame = ms(20) { recordServedSearch("agent query 1 Dell BNY Jina Omni POC benchmark 完成 结论 1", surface: .mcp) }
        let seeded = seed()
        let typed = ms(5, setup: {
            searchHistory = seeded
            let raw = "bench typed \(UUID().uuidString.prefix(8))"
            rawQuery = raw; query = raw; lastHistoryRunQuery = nil
        }) { recordCurrentSearchToHistory(viaSubmit: true) }
        let prune = ms(3, setup: { searchHistory = seeded }) { pruneHistory() }
        omniPerfLog(String(format: "historybench n=%d bytes=%d encode=%.1fms load=%.1fms days=%.1fms suggest-miss=%.1fms "
                           + "suggest-hit=%.1fms flags=%.1fms served-new=%.2fms served-same=%.2fms typed=%.1fms prune=%.1fms",
                           n, data.count, encode, load, days, suggestMiss, suggestHit, flags, servedNew, servedSame, typed, prune))
        searchHistory = saved; rawQuery = savedRaw; query = savedQuery
    }

    /// Clear recent searches. Bookmarks are explicit saves, not history, so they are kept.
    func clearSearchHistory() {
        searchHistory.removeAll { !$0.bookmarked }
        persistHistory()
    }

    /// Keep every bookmark; drop non-bookmarked recents older than the retention window. No count
    /// cap, and with "Forever" nothing at all. Written only when something goes: the list is
    /// observed, and an equal write still redraws the sidebar.
    private func pruneHistory() {
        guard historyRetentionDays != Self.keepHistoryForever else { return }
        let cutoff = Date().addingTimeInterval(-Double(historyRetentionDays) * 86_400)
        guard searchHistory.contains(where: { !$0.bookmarked && $0.lastUsed < cutoff }) else { return }
        searchHistory.removeAll { !$0.bookmarked && $0.lastUsed < cutoff }
    }

    /// UI state that a TEST must not write into the real install.
    ///
    /// `-omni.dbDir` and `-omni.roots` isolate a UI-test run because they are launch arguments, and
    /// the ARGUMENT domain shadows reads without ever being written back. Search history and photo
    /// sources are not launch arguments: they are encoded blobs the app SAVES, and a save lands in
    /// the app's own persistent domain no matter what the argument domain says. So every UI-test run
    /// was reading the developer's real history into its sidebar and appending its own test queries
    /// to it - verified by dumping the accessibility tree mid-run, where the suite's "porsche
    /// quarterly revenue" sat among real searches.
    ///
    /// The flag is checked once: it is a launch argument, so it cannot change during a session.
    private static let ephemeralUIState =
        UserDefaults.standard.bool(forKey: "omni.ephemeralUIState")

    /// `history.json` in Application Support/Omni. Its own file, not UserDefaults: uncapped, the list
    /// is 28 MB at 100k searches, and every save would rewrite the app's whole preferences domain.
    nonisolated static func historyFileURL() -> URL? {
        if let path = historyFileArgument { return URL(fileURLWithPath: path) }
        return try? FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Omni", isDirectory: true).appendingPathComponent("history.json")
    }

    /// `-omni.historyFile <path>`: a test's own history file, which an isolated run reads AND
    /// writes - the one way to check saving, the move from UserDefaults and the quit flush
    /// without touching the user's.
    nonisolated static let historyFileArgument: String? = {
        let path = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.historyFile"] as? String
        return path?.isEmpty == false ? path : nil
    }()

    /// Saves, one at a time and off the main actor, always of the newest list. Encoding 100k
    /// searches took 289 ms, which on the main actor was a stall at every save.
    private static let historySaver = HistorySaver()
    /// Nothing is saved while `.reading`, or an empty list would overwrite the file during the launch
    /// read. `.failed`: the file is there and could not be read or moved aside, so nothing is saved
    /// this session. A read that fails is not an empty history: this read as one, the next search
    /// wrote over the file, and the sweep below deleted every bookmarked query image.
    private enum HistoryLoad { case reading, live, failed }
    @ObservationIgnored private var historyLoad = HistoryLoad.reading

    private func persistHistory() {
        // An isolated run (`-omni.dbDir` as a launch argument) READS the user's history, so a perf
        // script can replay it, and never writes it: a test's searches used to land in the real
        // sidebar.
        guard Self.savesHistory, historyLoad == .live, let file = Self.historyFileURL() else { return }
        Self.historySaver.save(searchHistory, to: file)
    }

    private static var savesHistory: Bool {
        !ephemeralUIState && (!isolatedByLaunchArgument || historyFileArgument != nil)
    }

    /// The quit path: what is pending is written before the process exits.
    func flushHistoryForQuit() {
        persistHistory()
        Self.historySaver.flush()
    }

    /// Read off the main actor; the sidebar fills in when it arrives. Until 0.19.5 the history was
    /// a UserDefaults blob: read once, collapsed (`canonicalized`), written to the file, and removed.
    private func loadHistory() {
        guard !Self.ephemeralUIState else { historyLoad = .live; return }
        Self.readHistory(file: Self.historyFileURL(), legacy: UserDefaults.standard.data(forKey: legacyHistoryKey)) { [weak self] items, migrated, unreadable in
            DispatchQueue.main.async { MainActor.assumeIsolated { self?.adoptLoadedHistory(items, migrated: migrated, unreadable: unreadable) } }
        }
    }

    /// `unreadable`: the file exists and did not read. Nil when it read or was not there; true when it
    /// could not be moved aside either.
    nonisolated private static func readHistory(file: URL?, legacy: Data?, done: @escaping @Sendable ([HistoryItem], Bool, Bool?) -> Void) {
        DispatchQueue.global(qos: .userInitiated).async {
            var items: [HistoryItem] = [], migrated = false, unreadable: Bool? = nil
            if let file, let data = try? Data(contentsOf: file), let saved = try? JSONDecoder().decode([HistoryItem].self, from: data) {
                items = saved
            } else {
                if let file, FileManager.default.fileExists(atPath: file.path) {
                    // Kept, under a name nothing writes: it may be a disk fault or an outside edit that
                    // can still be put right, and it is the user's.
                    let aside = file.appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
                    let moved = (try? FileManager.default.moveItem(at: file, to: aside)) != nil
                    unreadable = !moved
                    omniPerfLog("history unreadable, \(moved ? "moved aside to \(aside.lastPathComponent)" : "left in place; not saving this session")")
                }
                if let legacy, let saved = try? JSONDecoder().decode([HistoryItem].self, from: legacy) {
                    items = canonicalized(saved); migrated = true
                }
            }
            items.sort { $0.lastUsed > $1.lastUsed }
            done(items, migrated, unreadable)
        }
    }

    private func adoptLoadedHistory(_ items: [HistoryItem], migrated: Bool, unreadable: Bool?) {
        // A search recorded while the file was read is newer than anything in it.
        var merged = items
        if !searchHistory.isEmpty {
            let ids = Set(searchHistory.map(\.id))
            merged = (searchHistory + merged.filter { !ids.contains($0.id) }).sorted { $0.lastUsed > $1.lastUsed }
        }
        historyLoad = unreadable == true ? .failed : .live
        searchHistory = merged
        // Both need the bookmarks: before the read they would see none, and after a failed read too.
        if unreadable == nil { sweepUnsavedQueryImages() }
        pruneDeadFileRecents()
        pruneHistory()
        guard Self.savesHistory else { return }
        if migrated {
            flushHistoryForQuit()
            // The blob goes only from the real install's own preferences, once the file holds it.
            if Self.persistsUIState, let file = Self.historyFileURL(), FileManager.default.fileExists(atPath: file.path) {
                OmniPrefs.remove(legacyHistoryKey)
            }
        } else if searchHistory.count != items.count {
            persistHistory()
        }
    }

    /// Collapse rows that are the SAME search written two ways.
    ///
    /// `applyParsedQuery` canonicalises the box - `in:/Users/x model` comes back as
    /// `in:"/Users/x" model` - and `HistoryItem.id` is derived from the raw text, so before the
    /// re-record guard was fixed every click on a history row left a quoted twin beside the
    /// original. Both rows replay identically and render identically; they were just two spellings.
    /// Re-parsing each one and keying on the canonical form merges them, newest `lastUsed` winning,
    /// and a bookmark on either survives.
    nonisolated private static func canonicalized(_ items: [HistoryItem]) -> [HistoryItem] {
        var seen: [String: Int] = [:]          // canonical key -> index into out
        var out: [HistoryItem] = []
        for item in items {
            guard !item.isFile else { out.append(item); continue }
            let key = item.canonicalKey
            guard let i = seen[key] else {
                seen[key] = out.count
                out.append(item)
                continue
            }
            if item.lastUsed > out[i].lastUsed {
                var keep = item
                keep.bookmarked = keep.bookmarked || out[i].bookmarked
                out[i] = keep
            } else if item.bookmarked {
                out[i].bookmarked = true
            }
        }
        return out
    }

    // MARK: - Derived results

    /// Hits fetched per search. Deliberately larger than what the list shows: duplicate collapsing
    /// removes rows AFTER the store has ranked them, and without headroom a query whose top slots
    /// are copies of one file would end up with fewer distinct results than the user asked for.
    /// Measured on a 212k-file index: 9.8% of top-60 slots were byte-identical copies of an earlier
    /// hit, up to 33% on one query.
    /// One definition, in OmniKit, because the paper suite has to ask for the same number the
    /// interface asks for: the shortlist width is derived from it.
    nonisolated static let searchTopK = VectorStore.shippedTopK

    /// Results above the relevance threshold, sorted by the chosen order. Memoized: recomputed only
    /// when an input (rawResults / minScore / sortOrder) changes, not on every render. The frequent
    /// indexing updates never touch these, so the results list is never re-filtered/sorted then.
    ///
    /// `results` holds one hit per GROUP - the representative - so every existing consumer
    /// (selection, keyboard navigation, counts, the File menu, Quick Look) keeps working on a flat
    /// list of files and needs no notion of stacks. `groups` carries the members for the views that
    /// render them.
    private(set) var results: [SearchHit] = []
    /// `!results.isEmpty`, stored and written only when it changes: the window chooses between the
    /// list and its empty states on this, and reading `results` for it re-ran the window with every
    /// result set, two or three times a search while typing (perf script counts, 2026-10-26).
    private(set) var hasListedResults = false
    private(set) var groups: [ResultGroup] = []
    /// Hits not on the list: under the strong-matches floor (`minScore`) or folded as weaker matches
    /// of this query (`VectorStore.weakFold`). The footer's "Show N Weaker Matches" brings them back.
    private(set) var hiddenWeaker: Int = 0
    /// The ones under the floor alone: the button lowers the floor only when it is hiding something.
    private var hiddenByFloor = 0
    /// This query's weaker matches are on the list (the footer button). A new query folds them again.
    var showWeakMatches = false {
        didSet { if oldValue != showWeakMatches { recomputeResults() } }
    }
    /// Paths of stacks the user expanded, kept across recomputes so typing does not re-collapse a
    /// stack the user opened. Keyed by representative path.
    var expandedStacks: Set<String> = []

    /// The hit for any rendered path, representative or opened copy. Keyboard disclosure needs the
    /// row's chunkCount, and looking that up in `results` alone silently did nothing on a copy.
    func renderedHit(_ path: String) -> SearchHit? {
        if let h = results.first(where: { $0.path == path }) { return h }
        for g in groups where g.isStack && expandedStacks.contains(g.id) {
            if let h = g.members.first(where: { $0.path == path }) { return h }
        }
        return nil
    }

    /// EVERY path the results area can show right now: the representatives, plus the copies of any
    /// stack the user has opened. The single source of truth for "is this row on screen", used by
    /// selection pruning, by the passages cache, and by the popover presentation guard - each of
    /// which silently did the wrong thing for an opened copy when it tested `results` alone.
    var renderedPaths: Set<String> {
        var live = Set(results.map(\.path))
        guard !expandedStacks.isEmpty else { return live }
        for g in groups where g.isStack && expandedStacks.contains(g.id) { live.formUnion(g.paths) }
        return live
    }

    /// Duplicate collapsing for the current result page. Pure lookup plus arithmetic: one indexed
    /// SQLite read for the content keys, one pooled-vector read off the resident base, one GEMM.
    /// Nothing here re-runs the search or touches the ranking.
    private func collapse(_ hits: [SearchHit]) -> [ResultGroup] {
        guard hits.count > 1, !groupingKeys.isEmpty || !groupingVectors.isEmpty else {
            return hits.map { ResultGroup(members: [$0], reason: .single) }
        }
        let groups = ResultGrouping.group(hits: hits, vectors: groupingVectors, contentKeys: groupingKeys,
                                          nearEnabled: groupNearDuplicates)
        guard !groupingCopies.isEmpty else { return groups }
        // An exact stack takes the copies its pool left out: the same bytes (key and size), found
        // the same way, so each is its representative at another path.
        let shown = Set(hits.map(\.path))
        return groups.map { g in
            guard g.reason == .exact, let key = groupingKeys[g.representative.path]?.key,
                  let all = groupingCopies[key] else { return g }
            let rep = g.representative
            let more = all.filter { !shown.contains($0.path) && $0.size == rep.size }
                .map { rep.copy(at: $0.path, modified: $0.modified, size: $0.size) }
            guard !more.isEmpty else { return g }
            var g = g; g.members += more.sorted { $0.path < $1.path }
            return g
        }
    }

    private func recomputeResults() {
        // EVERY ASSIGNMENT BELOW IS GUARDED. This runs twice per search - when the hits land and
        // again when `loadGroupingInputs` brings the grouping keys - and on every live refresh of
        // the same query, and an @Observable property notifies on every write, equal or not. Each
        // unguarded pass re-rendered the results list and every visible row for nothing.
        var above = rawResults.filter {
            Self.relevance(Float(Double($0.score) / $0.lift)) >= VectorStore.relevanceFloor($0, base: minScore)
        }
        if hiddenByFloor != rawResults.count - above.count { hiddenByFloor = rawResults.count - above.count }
        // WEAKER MATCHES FOLD, on the relevance order the store produced and before any sort, one
        // vector space at a time: a linked Mac in another space scores on its own scale, and its
        // best hit would otherwise decide what is weak on this Mac.
        if !showWeakMatches, above.count > 1 {
            var spaces: [String: [Int]] = [:]
            for (i, h) in above.enumerated() { spaces[isGroupedRemote(h.path) ?? "", default: []].append(i) }
            var weak = Set<Int>()
            for idx in spaces.values {
                for (j, w) in VectorStore.weakFold(idx.map { above[$0] }).enumerated() where w { weak.insert(idx[j]) }
            }
            if !weak.isEmpty { above = above.enumerated().filter { !weak.contains($0.offset) }.map(\.element) }
        }
        let hidden = rawResults.count - above.count
        if hiddenWeaker != hidden { hiddenWeaker = hidden }
        // Collapse duplicates BEFORE sorting, on the relevance order the store produced: grouping is
        // anchor-first, and the anchor must be the best-ranked member, not whichever file happens to
        // sort first by name. Grouping only ever runs over hits that already passed the threshold,
        // so a copy below the cut can never resurrect its stack.
        let collapsed = collapse(above)
        var ordered: [ResultGroup]
        // Each order in its own direction; ties keep the relevance order the store produced.
        func text(_ g: ResultGroup) -> String {
            let p = g.representative.path as NSString
            switch sortOrder {
            case .kind: return g.representative.fileKind
            case .folder: return (p.deletingLastPathComponent as NSString).lastPathComponent
            default: return p.lastPathComponent
            }
        }
        switch sortOrder {
        case .relevance:
            ordered = sortAscending ? collapsed.reversed() : collapsed
        case .name, .kind, .folder:
            ordered = collapsed.enumerated().sorted { a, b in
                let c = text(a.element).localizedStandardCompare(text(b.element))
                return c == .orderedSame ? a.offset < b.offset : (c == .orderedAscending) == sortAscending
            }.map(\.element)
        case .dateModified:
            ordered = collapsed.enumerated().sorted { a, b in
                let x = a.element.representative.modified, y = b.element.representative.modified
                return x == y ? a.offset < b.offset : (x < y) == sortAscending
            }.map(\.element)
        }
        // A linked Mac in another vector space: its hits stay a group of their own, after this
        // Mac's, in every sort order - scores from two different models do not rank against each
        // other. Each group opens with a header naming the Mac.
        var sections: [Int: String] = [:]
        if !remoteHits.isEmpty {
            var main: [ResultGroup] = [], blocks: [String: [ResultGroup]] = [:], order: [String] = []
            for g in ordered {
                if let p = isGroupedRemote(g.representative.path) {
                    if blocks[p] == nil { order.append(p) }
                    blocks[p, default: []].append(g)
                } else {
                    main.append(g)
                }
            }
            if !blocks.isEmpty {
                var out = main
                for p in order {
                    // No header when that Mac's group is the whole list because the search is scoped to it.
                    if !(out.isEmpty && order.count == 1 && linkedScope?.peer == p) { sections[out.count] = link.name(of: p) }
                    out += blocks[p] ?? []
                }
                ordered = out
            }
        }
        if resultSections != sections { resultSections = sections }
        if groups != ordered { groups = ordered }
        let reps = ordered.map(\.representative)
        if results != reps {
            results = reps; refreshSelectionOrdered()
            if hasListedResults == reps.isEmpty { hasListedResults = !reps.isEmpty }
        }
        // Drop expansion state for stacks that no longer exist, so the set cannot grow unbounded
        // across a session of typing.
        if !expandedStacks.isEmpty {
            let live = Set(groups.filter(\.isStack).map(\.id))
            if !expandedStacks.isSubset(of: live) { expandedStacks.formIntersection(live) }
        }
        // Prune the selection to what is actually rendered, HERE, where `results` is derived, rather
        // than only where a search settles. The visible set shrinks from several publishes that are
        // not a search: raising the relevance threshold from the filter menu or a `score:` qualifier
        // (minScore's didSet calls recomputeResults directly, with no search and no selection
        // bookkeeping), a sort change, a trashed row, an emptied box. A selection that survives its
        // own row leaves the File menu, Space, Return and Move to Trash acting on a file the user
        // cannot see, and moveSelection's index lookup fails and jumps back to result 0.
        guard !selectedPaths.isEmpty || selection != nil || selectionAnchor != nil else { return }
        let live = renderedPaths
        // The active item hands off to a surviving member of the selection, exactly as moveToTrash
        // has always done - with a single selected row that set is now empty, so it clears.
        if !selectedPaths.isSubset(of: live) { selectedPaths.formIntersection(live) }
        if let s = selection, !live.contains(s) { selection = selectedPaths.first }
        if let a = selectionAnchor, !live.contains(a) { selectionAnchor = nil }
    }

    /// True while a non-empty query's results are not yet ready (debouncing or searching). The UI
    /// shows a calm "Searching" state during this window instead of prematurely saying "No matches".
    var isResolving: Bool {
        if let fq = fileQuery { return searching || resolvedQuery != fileToken(fq.url) }
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        // With instant search OFF, typed-but-unsubmitted text is a deliberate rest state, not a
        // pending search - without this the empty-state spinner would spin forever.
        guard instantSearchEnabled || searching else { return false }
        // A standalone tag browse ("tag:beard" with no text) is a query search() explicitly
        // supports, but its semantic text is empty by construction, so keying on `q` alone
        // reported "not resolving" for the whole run: no spinner, and on an empty result the pane
        // fell through to the no-query branch, which with a folder selected replaces an ACTIVE
        // search with the folder map. Its settled token is the raw box string, not `q`.
        if q.isEmpty {
            guard !filterTags.isEmpty || !filterTagsExclude.isEmpty else { return false }
            return searching || resolvedQuery != rawQuery
        }
        return searching || resolvedQuery != q
    }

    /// Re-run the visible query after background index changes (a pass, a reconcile, a retag
    /// batch). Gated so instant-search-OFF never embeds a half-typed, never-submitted query:
    /// refresh only what the user actually searched or what instant search would have searched
    /// anyway.
    private func refreshSearchAfterBackgroundChange() {
        // !isPaperRunning: a search re-reads the USER's store under whatever levers the suite has
        // pinned, and a dirty base would be REBUILT - and its quant sidecar persisted - at the
        // arm's forced bits, which outlives the run. resumeAfterPaperRun re-runs this once the
        // levers are back.
        guard !isPaperRunning else { return }
        // `query` is only the active query in ONE of the three modes search() supports: a file
        // query puts its subject in `fileQuery` and forces `query` to "", and a standalone tag
        // browse has an empty `query` by construction. Keying the guard on `query` alone therefore
        // dropped the refresh for both, and a find-similar or `tag:` result set sat frozen through
        // indexing, reconciles and retag batches - never picking up new files, never losing deleted
        // ones - while a text query on the same screen refreshed every pass.
        guard fileQuery != nil || !query.isEmpty || !filterTags.isEmpty || !filterTagsExclude.isEmpty else { return }
        // The instant-search rest state applies to what was TYPED. The token the displayed results
        // carry is `query` for a text search and the raw box string for a tag-only browse; a file
        // query is always explicit, so it refreshes either way.
        if fileQuery == nil, !instantSearchEnabled {
            guard (query.isEmpty ? rawQuery : query) == resolvedQuery else { return }
        }
        scheduleSearch(background: true)
    }

    /// A refresh the index asked for, not the user (`refreshSearchAfterBackgroundChange`): it keeps
    /// the Recents the search started with (`recentsScope`, SearchFilter.recentsPaths).
    @ObservationIgnored private var backgroundRefreshPending = false
    /// The Recents a user's search started with, by what that search was (query and filters).
    @ObservationIgnored private var recentsScope: (sig: String, paths: Set<String>)?

    var filtersActive: Bool {
        !filterKinds.isEmpty || !filterFolders.isEmpty || filterRecents
            || !filterExt.isEmpty || !filterTags.isEmpty || !filterTagsExclude.isEmpty
            || !filterExtExclude.isEmpty || !filterFoldersExclude.isEmpty
            || !filterFolderNames.isEmpty || !filterFolderNamesExclude.isEmpty
            || dateRange != .any
            || minScore != Self.defaultMinScore
    }

    // MARK: - Settings persistence

    private func loadSettings() {
        if let raw = UserDefaults.standard.array(forKey: "omni.indexKinds") as? [String] {
            settings.enabledKinds = Set(raw.compactMap { FileKind(rawValue: $0) })
        }
        if let raw = UserDefaults.standard.array(forKey: "omni.disabledExtensions") as? [String] {
            settings.disabledExtensions = Set(raw)
        }
        if let raw = UserDefaults.standard.array(forKey: "omni.kindOrder") as? [String] {
            var order = raw.compactMap { FileKind(rawValue: $0) }
            // indexable, not allCases: 'scan' is extraction-time only and must never grow a
            // File Types row (the order list feeds that UI).
            for k in FileKind.indexable where !order.contains(k) { order.append(k) }   // keep all four
            settings.kindOrder = order.filter { FileKind.indexable.contains($0) }
        }
        if let raw = UserDefaults.standard.array(forKey: "omni.pausedRoots") as? [String] {
            pausedRoots = Set(raw)
        }
    }

    // MARK: - Ignore policy (.omniignore)

    /// The central policy file, in the fixed app-support dir (NOT the custom db volume - the exclude
    /// policy is app-level, not tied to where the vectors live).
    ///
    /// An isolated run (`-omni.dbDir` as a launch argument: tests, benchmarks) keeps its own policy
    /// beside its index, so it can neither read nor rewrite the user's.
    static func ignoreFileURL() -> URL? {
        let fm = FileManager.default
        if isolatedByLaunchArgument,
           let dir = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.dbDir"] as? String {
            try? fm.createDirectory(atPath: dir, withIntermediateDirectories: true)
            return URL(fileURLWithPath: dir).appendingPathComponent(".omniignore")
        }
        guard let base = try? fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Omni", isDirectory: true) else { return nil }
        try? fm.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent(".omniignore")
    }

    /// Load the policy file at launch. If absent, migrate: synthesize it from the legacy
    /// kind/extension settings (+ seeded noise dirs) and write it. The synthesized policy excludes
    /// exactly what the old crawl excluded, so the first pass after upgrade prunes/indexes nothing new.
    private func loadIgnore() {
        let defaults = UserDefaults.standard
        if let url = Self.ignoreFileURL(), let text = try? String(contentsOf: url, encoding: .utf8) {
            ignoreText = text
            // Defaults shipped after this file was seeded, added once. A rule the user later
            // deletes stays deleted: the version is recorded, so this never runs again.
            // One step per version, each run once: re-running an earlier step would put back a
            // default the user deleted since.
            // AN ISOLATED RUN IS CURRENT unless a test says otherwise (`-omni.ignoreDefaultsVersion N`
            // to exercise an upgrade). Its policy file lives beside its index, but the version came
            // from the user's own defaults - which an isolated run never writes - so every isolated
            // launch after the first re-ran the last step and pruned with ITS roots: on a benchmark
            // clone opened with no folders, 800,000 of 2.68M files, hidden-root contents included.
            let passed = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)[Self.ignoreDefaultsKey]
            let version = Self.isolatedByLaunchArgument && passed == nil
                ? Self.ignoreDefaultsVersion : defaults.integer(forKey: Self.ignoreDefaultsKey)
            var merged = text
            if version < 2 { merged = OmniIgnore.withAddedDefaults(merged) }
            if version < 3 {
                merged = OmniIgnore.withAddedDefaults(merged, OmniIgnore.addedDefaultsV3)
                merged = OmniIgnore.withHiddenRule(merged)
                // The grammar became git's in full: a relative pattern that matched nothing may
                // match now, so what it excludes is pruned once.
                ignorePrunePending = true
            }
            if merged != text { ignoreText = merged; saveIgnoreText(); ignorePrunePending = true }
        } else {
            ignoreText = OmniIgnore.synthesize(enabledKinds: settings.enabledKinds, disabledExtensions: settings.disabledExtensions)
            saveIgnoreText()
        }
        // AT ONCE, WITH THE PRUNE OWED (oweBeforeOpen). Held back until the prune ended, a quit in
        // between replayed the merge at the next launch and put back a default the user had deleted;
        // recorded with nothing owed, a store that then refused to open never ran the prune at all.
        recordIgnoreDefaultsVersion()
        loadFolderPolicies()
        if ignorePrunePending { oweBeforeOpen([OwedDelete.prune(nil).key]); ignorePrunePending = false }
        ignore = compiledIgnore(ignoreText)
        ignoreHasBackup = Self.ignoreFileURL().map { FileManager.default.fileExists(atPath: $0.appendingPathExtension("bak").path) } ?? false   // one stat at launch, then cached
    }

    private static let ignoreDefaultsKey = "omni.ignoreDefaultsVersion"
    private func recordIgnoreDefaultsVersion() {
        if !Self.isolatedByLaunchArgument {
            OmniPrefs.set(Self.ignoreDefaultsVersion, forKey: Self.ignoreDefaultsKey)
        }
    }
    /// 2: OmniIgnore.addedDefaults. 3: the hidden-name rule as a line in the file, the full
    /// gitignore grammar (issue #24) and OmniIgnore.addedDefaultsV3.
    private static let ignoreDefaultsVersion = 3
    /// The policy gained rules at launch; loadIgnore owes the indexed files they exclude.
    @ObservationIgnored private var ignorePrunePending = false

    /// Drop every indexed file the policy excludes, then give back the space. Folder rules count:
    /// a file under an excluded folder is excluded (see OmniIgnore.excludesIndexedFile).
    private func pruneExcluded(_ store: VectorStore, policy: OmniIgnore, under folders: [String]? = nil,
                               then: (@MainActor () -> Void)? = nil) {
        Task { await pruneExcludedNow(store, policy: policy, under: folders); then?() }
    }

    /// The prune itself, awaitable: Settings runs it with indexing stopped (applyIgnoreText).
    private func pruneExcludedNow(_ store: VectorStore, policy: OmniIgnore, under folders: [String]? = nil) async {
        let rootPaths = crawlRoots.map(\.path)
        await Task.detached(priority: .utility) {
            let t0 = Date()
            let excluded = policy.excludesIndexedFile(roots: rootPaths)
            // `under`: a folder's own policy changed, and nothing outside that folder can have.
            let drop = store.knownFiles().compactMap { path, _ -> String? in
                if let folders, !folders.contains(where: { RootScope.covers($0, path) }) { return nil }
                return excluded(path) ? path : nil
            }
            let tScan = -t0.timeIntervalSinceNow
            // One call: deletePaths slices itself, releasing the store queue every ~100 ms.
            let tb = Date()
            store.deletePaths(Set(drop))
            let tDel = -tb.timeIntervalSinceNow
            let tc = Date()
            if !drop.isEmpty {
                store.compact()
                store.prepareLexicalIndex()   // the filename channel stops naming the dropped files
            }
            omniPerfLog(String(format: "ignore-prune files=%d scan=%.1fs delete=%.1fs compact=%.1fs total=%.1fs",
                               drop.count, tScan, tDel, -tc.timeIntervalSinceNow, -t0.timeIntervalSinceNow))
            await MainActor.run {
                if !drop.isEmpty {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                    self.requestBrowserReload()
                }
            }
        }.value
    }

    /// The policy the crawl runs on: the central file, its relative patterns applied under every
    /// folder that is crawled, then every folder's own `.omniignore` rewritten to apply under that
    /// folder only. Parents before children, so a deeper folder's rule is the later one and wins,
    /// as it does in git.
    private func compiledIgnore(_ central: String) -> OmniIgnore {
        var folderRules = ""
        for dir in folderPolicies.keys.sorted() {
            let rules = OmniIgnore.scoped(folderPolicies[dir] ?? "", to: dir)
            if !rules.isEmpty { folderRules += rules + "\n" }
        }
        return OmniIgnore(text: central, bases: ignoreBases, folderRules: folderRules, kept: addedFolders.map(\.path))
    }

    /// Every spelling of every crawled folder: FSEvents and the crawl report real paths
    /// (`/private/var/...`, a symlinked root's target), and a relative rule has to match either.
    private var ignoreBases: [String] {
        Array(Set(crawlRoots.flatMap { u -> [String] in
            [u.path, (realpath(u.path, nil).map { p in defer { free(p) }; return String(cString: p) }) ?? u.path]
        })).sorted()
    }

    /// The crawled folders changed: a relative rule now applies under a different set of folders.
    private func recompileIgnoreForRoots() {
        let next = compiledIgnore(ignoreText)
        if next != ignore { ignore = next }
    }

    /// The folder policies known last session, re-read from disk. One that changed or vanished
    /// while Omni was closed owes a prune: the launch pass indexes what a dropped rule lets back
    /// in, but it never removes what a new rule excludes.
    private func loadFolderPolicies() {
        let stored = (UserDefaults.standard.dictionary(forKey: Self.folderPoliciesKey) as? [String: String]) ?? [:]
        var current: [String: String] = [:]
        // Against the central rules: the folder rules are what is being loaded.
        let excluded = OmniIgnore(text: ignoreText).excludesFolder(roots: crawlRoots.map(\.path))
        for dir in stored.keys where !excluded(Substring(dir)) {
            if let text = try? String(contentsOfFile: dir + "/" + OmniIgnore.fileName, encoding: .utf8) {
                current[dir] = text
            }
        }
        folderPolicies = current
        if current != stored {
            ignorePrunePending = true
            saveFolderPolicies()
        }
    }

    private func saveFolderPolicies() {
        guard !isIsolatedRun else { return }
        OmniPrefs.set(folderPolicies, forKey: Self.folderPoliciesKey)
    }

    /// Built in a nonisolated helper so the closure is not main-actor isolated: the crawl calls it
    /// from its worker threads.
    nonisolated private static func policyFileReporter(_ model: AppModel) -> @Sendable (String) -> Void {
        { [weak model] dir in Task { @MainActor in model?.reloadFolderPolicies([dir]) } }
    }

    /// Re-read the `.omniignore` of these folders - found by a crawl, or named by a watcher event -
    /// and apply what changed. A folder outside every root, or inside Omni's own data (the central
    /// file lives there), is not a folder policy.
    func reloadFolderPolicies(_ dirs: Set<String>) {
        let own = Self.ownDataPaths()
        // NOT INSIDE AN EXCLUDED FOLDER. The crawl never enters one, so a policy there can never
        // apply - but the WATCHER still names it, and every `.omniignore` that appeared under, say,
        // `.build/` was registered and listed in Settings. A folder that becomes excluded loses its
        // entry the next time it is named.
        let excluded = ignore.excludesFolder(roots: crawlRoots.map(\.path))
        var next = folderPolicies
        for dir in dirs {
            guard rootKey(for: dir) != nil, !dir.contains("\n"),
                  !own.contains(where: { RootScope.covers($0, dir) }) else { continue }
            if excluded(Substring(dir)) { next[dir] = nil; continue }
            next[dir] = try? String(contentsOfFile: dir + "/" + OmniIgnore.fileName, encoding: .utf8)
        }
        guard next != folderPolicies else { return }
        let changed = dirs.filter { next[$0] != folderPolicies[$0] }
        folderPolicies = next
        let before = ignore
        ignore = compiledIgnore(ignoreText)
        guard ignore != before, let store else {
            if ignore != before { oweBeforeOpen(changed.map { OwedDelete.prune($0).key }) }
            saveFolderPolicies()
            return
        }
        Self.rootLog.info("folder policy changed in \(changed.count, privacy: .public) folder(s)")
        // Owed before the policy is saved; see OwedDelete.
        let owed = changed.map { OwedDelete.prune($0).key }
        Task.detached(priority: .utility) {
            store.oweRemoval(owed)
            await MainActor.run { self.saveFolderPolicies() }
        }
        policyPruneDirs.formUnion(changed)
        // Re-crawling the folders indexes what a dropped rule lets back in. Dated like any event, or
        // the wait limit does not see them behind a long pass.
        pendingFSPaths.formUnion(changed)
        if fsEventsWaitingSince == nil { fsEventsWaitingSince = Date() }
        // A benchmark too: it owns the store and the levers, and the watcher can be back on before
        // it ends (a followed folder restarts it). Its resume runs the chain that prunes.
        if isIndexWorkInFlight || isPaperRunning {
            // The pass in flight carries the old rules. A full pass is restarted on the new ones;
            // the prune waits until it has stopped (drainIdleUpkeep), so nothing it wrote under the
            // old rules in the meantime survives.
            if indexState == .indexing { restartAfterPause = true; indexer?.cancel(.pause) }
            return
        }
        let dirsNow = Array(policyPruneDirs)
        policyPruneDirs.removeAll()
        runOwedPrune(store, under: dirsNow) {
            if self.indexState != .indexing && self.activeRoots.isEmpty && !self.fsReconcileInFlight {
                self.drainPendingFSChanges()
            }
        }
    }

    /// Prune by the rules in force and settle what that was owed - unless the same scope was owed
    /// again meanwhile, by a change this prune did not see.
    private func runOwedPrune(_ store: VectorStore, under dirs: [String]?, covering: Set<String> = [],
                              then: (@MainActor () -> Void)? = nil) {
        pruneExcluded(store, policy: ignore, under: dirs) { [weak self] in
            guard let self else { return }
            var settled = (dirs.map(Set.init) ?? covering).subtracting(self.policyPruneDirs).map { OwedDelete.prune($0).key }
            if dirs == nil, !self.policyPruneAll { settled.append(OwedDelete.prune(nil).key) }
            Task.detached(priority: .utility) { store.settleRemoval(settled) }
            then?()
        }
    }

    @ObservationIgnored private var ignoreApplySeq = 0

    private func saveIgnoreText() {
        guard let url = Self.ignoreFileURL() else { return }
        try? ignoreText.write(to: url, atomically: true, encoding: .utf8)
    }

    /// Live dry-run of an in-progress edit in Settings > Content, computed over the CURRENT index
    /// (an honest "of your indexed files, this many will be removed"). `nil` when no edit is pending.
    struct IgnorePreview: Sendable, Equatable {
        var kept: Int
        var removed: Int
        var samples: [String]   // a handful of currently-indexed paths the edit would exclude
        var danger: String?     // set when the edit looks destructive (removes most of the index / a whole root)
        /// The editor text this was computed for. The preview and the draft it describes are
        /// published by different events - the draft on every keystroke, this 350ms and a full
        /// index scan later - and a recompute deliberately leaves the previous result on screen,
        /// so without a correlation key the bar reads as the blast radius of text that is no
        /// longer in the editor. The sequence token solves the other half (a late result winning
        /// over a newer one); it cannot tell the caller WHICH text the displayed numbers describe.
        var forText: String
    }
    private(set) var ignorePreview: IgnorePreview?
    private var ignorePreviewSeq = 0

    /// Whether the editor text differs from the applied policy (drives the Apply button's enabled state).
    func ignoreTextIsDirty(_ text: String) -> Bool { text != ignoreText }

    /// Recompute the preview for a candidate policy against the current index. Sequenced so only the
    /// latest keystroke's result is published; runs off the main actor (the index can hold 100k+ paths).
    func previewIgnore(_ text: String) {
        guard text != ignoreText else { ignorePreview = nil; return }
        ignorePreviewSeq += 1
        let seq = ignorePreviewSeq
        // No index open means nothing to scan: an answer, or the pane says "Calculating..." for good.
        guard let store else {
            ignorePreview = IgnorePreview(kept: 0, removed: 0, samples: [], danger: nil, forText: text)
            return
        }
        let candidate = compiledIgnore(text)
        let rootPaths = crawlRoots.map { $0.path }
        Task.detached(priority: .userInitiated) {
            // Iterated, not materialised: a path String exists only while it is being tested.
            var kept = 0, removed = 0, samples: [String] = []
            let excluded = candidate.excludesIndexedFile(roots: rootPaths)
            store.knownFiles().forEach { path, _ in
                if excluded(path) {
                    removed += 1
                    if samples.count < 12 { samples.append(path) }
                } else { kept += 1 }
            }
            let danger = Self.ignoreDanger(removed: removed, total: kept + removed, roots: rootPaths, candidate: candidate)
            let preview = IgnorePreview(kept: kept, removed: removed, samples: samples.sorted(), danger: danger, forText: text)
            await MainActor.run {
                guard seq == self.ignorePreviewSeq else { return }   // a newer edit superseded this
                self.ignorePreview = preview
            }
        }
    }

    /// Heuristic danger flags: removing most of the index, or excluding a whole indexed root.
    private nonisolated static func ignoreDanger(removed: Int, total: Int, roots: [String], candidate: OmniIgnore) -> String? {
        if total > 0 && removed >= total {
            return String(localized: "This removes every indexed file.", comment: "Warning under the ignore rules in Settings > Files, before they are applied")
        }
        for r in roots where candidate.isIgnored(r, isDir: true) {
            return String(localized: "This excludes an entire indexed folder: \(SpecialFolder.name(forPath: r)).",
                          comment: "Warning under the ignore rules in Settings > Files; the placeholder is the folder's name")
        }
        if total > 0 {
            let pct = Int((Double(removed) / Double(total)) * 100)
            if pct >= 50 {
                return String(localized: "This removes \(pct)% of indexed files (\(removed) of \(total)).",
                              comment: "Warning under the ignore rules in Settings > Files; a percentage, then the files removed and the files indexed")
            }
        }
        return nil
    }

    /// Apply an edited policy: back up the old file (one-step Revert), prune now-excluded files from the
    /// index, persist the new text, then kick an incremental pass to index anything the policy now allows.
    func applyIgnoreText(_ newText: String) {
        if let url = Self.ignoreFileURL(), FileManager.default.fileExists(atPath: url.path) {
            let bak = url.appendingPathExtension("bak")
            try? FileManager.default.removeItem(at: bak)
            try? FileManager.default.copyItem(at: url, to: bak)
            ignoreHasBackup = true
        }
        let new = compiledIgnore(newText)
        let changed = new != ignore
        ignoreText = newText
        ignore = new
        ignorePreview = nil
        guard changed, let store else {
            if changed { oweBeforeOpen([OwedDelete.prune(nil).key]) }
            saveIgnoreText()
            return
        }
        // With indexing stopped: a pass that started on the old rules would add back files the new
        // rules exclude. The pass that resumes afterwards picks up what the new rules allow.
        let owed = OwedDelete.prune(nil).key
        ignoreApplySeq += 1
        let seq = ignoreApplySeq
        Task {
            await Task.detached(priority: .userInitiated) { store.oweRemoval([owed]) }.value
            self.saveIgnoreText()   // after the key; see OwedDelete
            // A writer past the hold's minute: the chain that writer ends with runs it instead.
            var ran = false
            let stopped = await self.withIndexingStopped {
                await self.pruneExcludedNow(store, policy: self.ignore)
                ran = true
            }
            // The key is one for every Apply: only the newest one's prune has covered them all.
            if ran, seq == self.ignoreApplySeq { await Task.detached(priority: .utility) { store.settleRemoval([owed]) }.value }
            if !stopped {
                self.policyPruneAll = true
                self.drainIdleUpkeep(store)
            }
        }
    }


    /// Whether a result's enclosing folder can be one-click ignored. False when the folder IS an
    /// indexed root: excluding a whole root is "remove the folder" (a sidebar action with its own
    /// confirmation), not a quiet ignore rule from a context menu.
    func canIgnoreEnclosingFolder(ofPath path: String) -> Bool {
        // A Photos asset has no enclosing folder to exclude - the level above it is one asset's
        // identifier, and .omniignore is a filesystem policy. Removing a Photos source is the
        // sidebar's job, exactly as removing a root is.
        guard !ResultPath.isVirtual(path) else { return false }
        let folder = (path as NSString).deletingLastPathComponent
        return !roots.contains { $0.path == folder }
    }

    /// Context-menu action: exclude a search result's ENCLOSING FOLDER from indexing. Appends an
    /// absolute, directory-only pattern (`/abs/path/`) to .omniignore and routes it through
    /// applyIgnoreText - the same path as the Settings editor - so it is backed up (one-step
    /// Revert), pruned from the index, persisted, visible in Settings > Content, and followed by an
    /// incremental pass. No-op if the pattern is already present or the folder is an indexed root.
    func ignoreEnclosingFolder(ofPath path: String) {
        guard canIgnoreEnclosingFolder(ofPath: path) else { return }
        let pattern = (path as NSString).deletingLastPathComponent + "/"
        let present = ignoreText.split(separator: "\n", omittingEmptySubsequences: true)
            .contains { $0.trimmingCharacters(in: .whitespaces) == pattern }
        guard !present else { return }
        var text = ignoreText
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        applyIgnoreText(text + pattern + "\n")
    }

    /// Whether a FOLDER (as opposed to a result's enclosing folder) can be excluded. A root is
    /// removed, not ignored - that is the sidebar's job and it has its own consequences.
    func canIgnoreFolder(_ url: URL) -> Bool {
        !roots.contains(url) && !PhotoLibrary.isPhotoPath(url.path)
    }

    /// Exclude this folder itself from indexing, through the same `.omniignore` path as
    /// `ignoreEnclosingFolder`: backed up (one-step Revert), pruned from the index, persisted,
    /// visible in Settings > Content, and followed by an incremental pass.
    ///
    /// This is what "Remove from Omni" means for a folder that is not a root. Removing a root drops
    /// a folder the user added; there is no such record for a subfolder, so the equivalent - stop
    /// covering it, and drop what is already indexed under it - is an ignore rule.
    func ignoreFolder(_ url: URL) {
        guard canIgnoreFolder(url) else { return }
        let pattern = url.path + "/"
        let present = ignoreText.split(separator: "\n", omittingEmptySubsequences: true)
            .contains { $0.trimmingCharacters(in: .whitespaces) == pattern }
        guard !present else { return }
        var text = ignoreText
        if !text.isEmpty, !text.hasSuffix("\n") { text += "\n" }
        applyIgnoreText(text + pattern + "\n")
    }

    /// Restore the policy from the `.bak` written by the last Apply, and re-apply it.
    func revertIgnore() {
        guard let url = Self.ignoreFileURL(),
              let text = try? String(contentsOf: url.appendingPathExtension("bak"), encoding: .utf8) else { return }
        applyIgnoreText(text)
    }

    /// The modality order shown (and dragged) in the Content tab; drives indexing order.
    var kindOrder: [FileKind] { settings.kindOrder }

    func moveKind(fromOffsets source: IndexSet, toOffset destination: Int) {
        settings.kindOrder.move(fromOffsets: source, toOffset: destination)
        persistKindOrder()
    }

    /// Move `kind` to just before `target` (drag-and-drop reorder; `.onMove` is unreliable in a
    /// grouped Form on macOS, so the UI uses explicit draggable/dropDestination).
    func moveKind(_ kind: FileKind, before target: FileKind) {
        guard kind != target, let from = settings.kindOrder.firstIndex(of: kind) else { return }
        settings.kindOrder.remove(at: from)
        let to = settings.kindOrder.firstIndex(of: target) ?? settings.kindOrder.count
        settings.kindOrder.insert(kind, at: to)
        persistKindOrder()
    }

    private func persistKindOrder() {
        OmniPrefs.set(settings.kindOrder.map { $0.rawValue }, forKey: "omni.kindOrder")
    }

    // MARK: - Modality on/off (coarse filter; ignore rules apply after)

    /// Towers the loaded engine must keep for the enabled modalities. Vision serves BOTH image and
    /// video; audio is its own tower. A turned-off tower is dropped at load so it never sits in VRAM.
    private var enabledKindTowers: (vision: Bool, audio: Bool) {
        if benchmarkHoldsEngine { return (true, true) }
        return (vision: settings.enabledKinds.contains(.image) || settings.enabledKinds.contains(.video),
         audio: settings.enabledKinds.contains(.audio))
    }

    func kindEnabled(_ k: FileKind) -> Bool { settings.enabledKinds.contains(k) }

    /// Pending modality turn-off awaiting the user's purge/keep choice (drives the Content dialog).
    var pendingDisable: PendingDisable?
    struct PendingDisable: Identifiable, Equatable {
        let kind: FileKind; let count: Int
        var id: String { kind.rawValue }
    }

    /// Entry point for the Content tab toggle. Turning a kind OFF while it has indexed files asks
    /// first (purge vs keep); turning ON applies immediately and indexes the newly included files.
    func toggleKind(_ k: FileKind, on: Bool) async {
        kindToggleSeq += 1
        if on { applyKind(k, on: true, purge: false); return }
        // Count this kind's indexed files OFF the main actor: fileCount(kind:) is a queue.sync linear
        // scan over the whole in-memory row set, which would stall the UI on a large index.
        // Text governs the scan rows too (scanned PDFs live under the Text toggle), so its
        // count - and the purge below - must cover both kinds.
        let store = self.store
        let kinds = k == .text ? [k.rawValue, FileKind.scan.rawValue] : [k.rawValue]
        let seq = kindToggleSeq
        let count = await Task.detached { store?.fileCount(kinds: kinds) ?? 0 }.value
        // The count runs on the store's contended serial queue, and the row keeps rendering ON for
        // its whole duration (enabledKinds is untouched until applyKind runs), which invites a
        // second tap. Publishing pendingDisable unconditionally on resume then raised a "stop
        // indexing images?" dialog for a kind the user had just switched back ON, and answering it
        // purged every row of an enabled kind. A later toggle - in either direction - wins.
        guard seq == kindToggleSeq else { return }
        if count > 0 { pendingDisable = PendingDisable(kind: k, count: count) }   // ask; dialog calls applyKind
        else { applyKind(k, on: false, purge: false) }
    }

    /// Bumped by every kind toggle and every commit, so a count that lands after the user changed
    /// their mind is dropped instead of resurrecting a decision they reversed.
    private var kindToggleSeq = 0

    private var modalityReloadTask: Task<Void, Never>?

    /// Commit a modality change: update the set, optionally purge its embeddings, reload the engine
    /// only when the tower requirement changed (to free/load VRAM), and reindex when turning one on.
    func applyKind(_ k: FileKind, on: Bool, purge: Bool) {
        kindToggleSeq += 1   // a commit settles the question: an in-flight count must not reopen it
        pendingDisable = nil
        let oldTowers = enabledKindTowers
        settings.set(k, on)
        func saveKinds() {
            if !isIsolatedRun {   // a test toggling a kind must not change the user's own setting
                OmniPrefs.set(settings.enabledKinds.map { $0.rawValue }, forKey: "omni.indexKinds")
            }
        }
        if on { clearKindExcludesFromIgnore(k) }       // make the toggle authoritative over legacy excludes
        // scan rows are governed by Text; one deleteKinds pass = one scan + one compaction.
        let kinds = k == .text ? [k.rawValue, FileKind.scan.rawValue] : [k.rawValue]
        let owed = kinds.map { OwedDelete.kind($0).key }
        if !on, purge, let store {
            // deleteKind is a SQL DELETE + O(N) in-place row compaction; run it off the main actor like
            // every other index mutation, then refresh stats back on the main actor.
            // Under a hold: a pass that started with this kind on would put the rows straight back.
            Task {
                await Task.detached(priority: .userInitiated) { store.oweRemoval(owed) }.value
                saveKinds()   // after the key; see OwedDelete
                var ran = false
                let stopped = await self.withIndexingStopped {
                    await Task.detached(priority: .utility) { store.deleteKinds(kinds); store.settleRemoval(owed) }.value
                    ran = true
                }
                if !stopped, !ran {
                    self.kindPurgesOwed.formUnion(kinds)
                    self.drainIdleUpkeep(store)
                    return
                }
                // Not the stats alone: purged files stayed in the results on screen and in the
                // browser until the restarted pass ended, which on a first index is hours.
                self.afterBulkDelete(store)
            }
        } else {
            if !on, purge { oweBeforeOpen(owed) }
            saveKinds()
        }
        if enabledKindTowers != oldTowers {
            // Debounce so a burst of toggles coalesces into ONE action that reads the FINAL modality
            // set. A pure DROP (the final set needs no tower the engine dropped) is done IN PLACE by
            // setTowers - no safetensors reload, no old+new double-resident burst, ~10x faster (F11).
            // ENABLE (a tower the live engine does not hold) still needs a full reload to read the
            // absent bytes; bootstrap also picks up the newly enabled files.
            modalityReloadTask?.cancel()
            modalityReloadTask = Task { [weak self] in
                try? await Task.sleep(for: .milliseconds(250))
                guard !Task.isCancelled, let self else { return }
                // A NEW task, so the next toggle's cancel() ends only the debounce. Run in this one,
                // the reconcile inherited that cancel: every Task.sleep in the indexing hold
                // returned at once, the minute's wait for the writers ran out in about a second,
                // and the engine just loaded was thrown away - measured on the live clone as a
                // reload "not installed" 1.2 s into the hold, then loaded again.
                Task { await self.reconcileTowers() }
            }
        } else if on {
            requestIndexPass()   // tower already resident; just crawl the now-included files
        }
    }

    /// Make the live engine's resident towers match `enabledKindTowers`, converging even if the user
    /// toggles again mid-operation. A pure DROP is done in place (setTowers: ~10x faster than a reload,
    /// no old+new double-resident burst); anything needing an ABSENT tower's bytes does a full reload
    /// (bootstrap). The in-place drop runs off the main actor and is NOT cancellable, so after it we
    /// RE-READ the live settings and recurse if they diverged - otherwise a drop-then-reenable burst
    /// could leave a modality removed while settings say enabled. (self-review fix for F11)
    /// SINGLE-FLIGHT. Every tower toggle used to start its own chain, and each chain ended by
    /// calling itself again, so a burst slower than the debounce ran several chains at once: on a
    /// clone of the live index, switching image, video and audio back on 0.3 s apart loaded the
    /// model three times (audio=false, then audio=true twice). Now one loop runs; a call that
    /// arrives while it runs only marks it dirty, and the loop re-reads the settings until they
    /// and the engine agree.
    private var towersReconciling = false
    private var towersAgain = false
    private static let towerRetryDelay: Double = 30
    func reconcileTowers() async {
        if towersReconciling { towersAgain = true; return }
        towersReconciling = true
        defer { towersReconciling = false }
        repeat {
            towersAgain = false
            await reconcileTowersOnce()
        } while towersAgain
    }

    private func reconcileTowersOnce() async {
        guard let engine = self.engine else { await self.bootstrap(); return }
        let towers = self.enabledKindTowers
        // Without its part for sound a reload would bring none either: that is a download (downloadAudioPart).
        let hears = engine.supportsAudio || engine.lacksAudioPart && !ModelDownloader.hasAudio(in: URL(fileURLWithPath: modelPath))
        if towers.vision == engine.supportsImages && towers.audio == hears { return }   // converged
        let needsAbsentTower = (towers.vision && !engine.supportsImages) || (towers.audio && !hears)
        if needsAbsentTower {
            // Check again only after a load that worked: a model that fails to load would otherwise
            // be retried in a loop. The old engine keeps serving; the next toggle tries again.
            if await reloadEngine() { towersAgain = true }
            return
        }
        // Pure drop: setTowers is synchronous GPU work, so run it off the main actor.
        await Task.detached(priority: .userInitiated) { engine.setTowers(keepVision: towers.vision, keepAudio: towers.audio) }.value
        self.supportsImages = engine.supportsImages
        self.audioSupported = engine.supportsAudio
        self.requestIndexPass()        // crawl any files the surviving towers now cover
        towersAgain = true             // settings may have changed during the off-actor drop
    }

    /// Load the model again with the towers the enabled kinds need, against the index that is
    /// already open. Indexing is stopped and waited for, the new engine replaces the old one under
    /// the indexer, serving and search, and indexing resumes to pick up the newly included files.
    /// Search keeps answering on the old engine while the new one loads.
    private var engineReloading = false
    /// A tower toggle refused because a reload was running: that reload read its towers before the
    /// toggle, and nothing else looked again when it ended.
    @ObservationIgnored private var towersChangedDuringReload = false
    @discardableResult
    func reloadEngine(forGPUTowers: Bool = false) async -> Bool {
        // A reload for the GPU towers that a switch back to the Neural Engine overtook: the engine in
        // hand still has the programs as its towers, and a second model would only be loaded, checked
        // on the GPU and set up for the Neural Engine again (Small: longer than a quick switch back).
        func overtaken() -> Bool { forGPUTowers && computeUnit == .neuralEngine }
        if engineReloading, !forGPUTowers { towersChangedDuringReload = true }
        guard !overtaken(), !engineReloading, let store, !modelPath.isEmpty else { return false }
        engineReloading = true
        var installed = false, holdTimedOut = false
        defer {
            engineReloading = false
            let again = towersChangedDuringReload
            towersChangedDuringReload = false
            if again || (installed && forGPUTowers) { Task { await self.reconcileTowers() } }
            // Not installed because a writer outlasted the hold: the toggle still stands.
            if holdTimedOut {
                Task {
                    try? await Task.sleep(for: .seconds(Self.towerRetryDelay))
                    await self.reconcileTowers()
                }
            }
        }
        let dir = URL(fileURLWithPath: modelPath)
        // A switch of model or index during the load: what was loaded is no longer what the app is
        // on, and installing it put the old model under a store stamped for the new one.
        let requestedModel = modelPath
        func superseded() -> Bool { modelPath != requestedModel || self.store !== store }
        let towers = enabledKindTowers
        let loaded: OmniEngine
        do {
            loaded = try await OmniEngine.loadValidated(modelDir: dir, keepVision: towers.vision, keepAudio: towers.audio,
                                                        validateMedia: computeUnit != .neuralEngine || benchmarkHoldsEngine)
        } catch {
            omniPerfLog("engine reload failed: \(error)")
            return false   // the old engine keeps working
        }
        if overtaken() { omniPerfLog("engine reload dropped: back on the Neural Engine"); return false }
        if superseded() { omniPerfLog("engine reload dropped: the model or index changed"); return false }
        // THE LABEL CACHE BEFORE THE HOLD. `ensureTagger` inside the hold built it when it was missing
        // (another model, a new label list), and indexing stood stopped for the whole build, seconds,
        // only to load it at the end. Built here, the hold finds it and only loads it. Not in Neural
        // Engine mode, where the labels wait for the engine the hold installs (`ensureTagCache`).
        if imageTagsEnabled, loaded.supportsImages, !OmniCompute.offGPU,
           let cacheDir = try? Self.indexURL().deletingLastPathComponent() {
            let t0 = Date()
            _ = await Task.detached(priority: .utility) { await Self.ensureTagCache(engine: loaded, cacheDir: cacheDir) }.value
            omniPerfLog(String(format: "engine reload: label cache ready before the hold in %.1fs", -t0.timeIntervalSinceNow))
            if overtaken() || superseded() { return false }
        }
        // The swap happens only if the writers stopped. Reporting a reload that was not installed
        // sent the reconcile loop round again against the engine it had meant to replace.
        var droppedWhileStopping = false
        let tHold = Date()
        let swapped = await withIndexingStopped {
            // Checked again: the wait for the writers can be as long as the load.
            if superseded() { droppedWhileStopping = true; return }
            self.engine = loaded
            self.clearQueryEmbedCache()
            self.applyComputeUnit()
            let indexer = Indexer(store: store, embedder: loaded)
            store.mediaGeneration = loaded.generation   // the scale its media rows are lifted by (kindScale)
            indexer.onPolicyFile = Self.policyFileReporter(self)
            self.wire(indexer, to: loaded)
            self.indexer = indexer
            self.passageRecovery = PassageRecovery(indexer: indexer, store: store, settings: self.effectiveSettings())
            self.serving.attach(engine: loaded, store: store, modelName: "omni-\(self.modelVariant.rawValue)",
                                passages: self.passageRecovery)
            self.attachLink(engine: loaded, store: store)
            self.supportsImages = loaded.supportsImages
            self.audioSupported = loaded.supportsAudio
            await self.ensureTagger()
            omniPerfLog(String(format: "engine reload: indexing held %.1fs", -tHold.timeIntervalSinceNow))
        }
        guard swapped, !droppedWhileStopping else {
            omniPerfLog("engine reload not installed: " + (swapped ? "the model or index changed" : "indexing did not stop"))
            holdTimedOut = !swapped
            return false
        }
        installed = true
        omniPerfLog("engine reloaded vision=\(loaded.supportsImages) audio=\(loaded.supportsAudio)")
        Task {
            await Task.detached(priority: .utility) { loaded.warmText() }.value
            // A tower on or off moves what is resident; measure once the old engine has let go.
            try? await Task.sleep(for: .seconds(1))
            await self.measureResidentMemory()
        }
        return true
    }

    /// Re-enabling a modality should fully include it again, so drop a leftover `*.ext` exclude block a
    /// prior version synthesized for this kind when it was off. Strip ONLY when EVERY one of the kind's
    /// extensions is present as a bare glob (the synthesized signature); a user's hand-typed subset
    /// (e.g. a single `*.gif`) is left intact, so we never delete an intentional rule.
    private func clearKindExcludesFromIgnore(_ k: FileKind) {
        let globs = Set(FileExtractor.extensions(for: k).map { "*.\($0)" })
        guard !globs.isEmpty else { return }
        let present = Set(ignoreText.components(separatedBy: "\n").map { $0.trimmingCharacters(in: .whitespaces) })
        guard globs.isSubset(of: present) else { return }   // not the full synthesized block: leave user rules alone
        let kept = ignoreText.components(separatedBy: "\n")
            .filter { !globs.contains($0.trimmingCharacters(in: .whitespaces)) }
            .joined(separator: "\n")
        if kept != ignoreText { applyIgnoreText(kept) }
    }

    private func loadPerf() {
        loadComputeUnit()
        // See `isLoadingPerf`. The single write at the end is what still seeds a first launch, and
        // the one-time move from the old total cap to headroom.
        isLoadingPerf = true
        defer { isLoadingPerf = false; persistPerf() }
        let d = UserDefaults.standard
        if d.object(forKey: "omni.maxImageDim") != nil { maxImageDimension = max(512, d.integer(forKey: "omni.maxImageDim")) }
        if d.object(forKey: "omni.maxVideoFrames") != nil {
            // Snap legacy picker values (3/9/18) to the nearest current option so the picker
            // never shows an empty selection.
            let stored = max(1, d.integer(forKey: "omni.maxVideoFrames"))
            maxVideoFrames = [6, 16, 32].min(by: { abs($0 - stored) < abs($1 - stored) }) ?? 32
        }
        if d.object(forKey: "omni.maxTextChunkChars") != nil { maxTextChunkChars = max(200, d.integer(forKey: "omni.maxTextChunkChars")) }
        if d.object(forKey: "omni.memoryHeadroomGB") != nil {
            memoryHeadroomChoiceGB = max(0, d.double(forKey: "omni.memoryHeadroomGB"))
        } else if d.object(forKey: "omni.maxMemoryGB") != nil {
            // FROM THE OLD TOTAL CAP, keeping what it did: the batch budgets of a total C were those
            // of headroom C - 3, so 6 GB -> 3 GB of headroom is the same batching. A cap at or
            // below 3 GB - the 1 GB of issue #27 - becomes zero headroom; "Unlimited" (0) becomes
            // the most that fits, which maxHeadroomGB then holds it to.
            // The old default was WRITTEN on every first launch, so a stored value equal to this
            // Mac's old default was never anybody's choice: it gets the new default, not 3 GB.
            let old = d.double(forKey: "omni.maxMemoryGB")
            let oldDefault = min(6, max(2, (physicalMemoryGB * 0.4).rounded()))
            if old != oldDefault {
                memoryHeadroomChoiceGB = old > 0 ? max(0, old - Double(omniBudgetBaseBytes) / 1_000_000_000) : 64
            }   // else: never chosen - the default, which follows the model
        }
        if d.object(forKey: "omni.minImageDim") != nil { minImageDimension = max(0, d.integer(forKey: "omni.minImageDim")) }
        if d.object(forKey: "omni.minAudioSec") != nil { minAudioSeconds = max(0, d.double(forKey: "omni.minAudioSec")) }
        if d.object(forKey: "omni.minVideoSec") != nil { minVideoSeconds = max(0, d.double(forKey: "omni.minVideoSec")) }
        if d.object(forKey: "omni.minTextChars") != nil { minTextChars = max(0, d.integer(forKey: "omni.minTextChars")) }
        if d.object(forKey: "omni.skipDataless") != nil { skipDatalessFiles = d.bool(forKey: "omni.skipDataless") }
        evictDownloadedFiles = d.bool(forKey: "omni.evictDownloaded")
        if d.object(forKey: "omni.readLongDataFiles") != nil { readLongDataFiles = d.bool(forKey: "omni.readLongDataFiles") }
        if d.object(forKey: "omni.imageTags") != nil { imageTagsEnabled = d.bool(forKey: "omni.imageTags") }
        if d.object(forKey: "omni.instantSearch") != nil { instantSearchEnabled = d.bool(forKey: "omni.instantSearch") }
    }
    private func persistPerf() {
        guard !isLoadingPerf else { return }
        OmniPrefs.set(maxImageDimension, forKey: "omni.maxImageDim")
        OmniPrefs.set(maxVideoFrames, forKey: "omni.maxVideoFrames")
        OmniPrefs.set(maxTextChunkChars, forKey: "omni.maxTextChunkChars")
        // Only a choice is stored; the default is recomputed for whatever model is loaded.
        if let choice = memoryHeadroomChoiceGB { OmniPrefs.set(choice, forKey: "omni.memoryHeadroomGB") }
        else { OmniPrefs.remove("omni.memoryHeadroomGB") }
        OmniPrefs.set(minImageDimension, forKey: "omni.minImageDim")
        OmniPrefs.set(minAudioSeconds, forKey: "omni.minAudioSec")
        OmniPrefs.set(minVideoSeconds, forKey: "omni.minVideoSec")
        OmniPrefs.set(minTextChars, forKey: "omni.minTextChars")
        OmniPrefs.set(skipDatalessFiles, forKey: "omni.skipDataless")
        OmniPrefs.set(evictDownloadedFiles, forKey: "omni.evictDownloaded")
        OmniPrefs.set(readLongDataFiles, forKey: "omni.readLongDataFiles")
        OmniPrefs.set(imageTagsEnabled, forKey: "omni.imageTags")
        OmniPrefs.set(instantSearchEnabled, forKey: "omni.instantSearch")
    }

    // MARK: - Filters

    func clearFilters() {
        suppressFilterEffects = true
        resetAllFilters()
        suppressFilterEffects = false
        syncBoxFromFilters(reSearch: true)   // drop all qualifiers from the box, then search once
    }
    /// "Show N Weaker Matches": unfold this query's weaker matches, and lower the floor if it is
    /// hiding some too.
    func showWeakerMatches() {
        showWeakMatches = true
        if hiddenByFloor > 0 { minScore = 0 }
    }

    // MARK: - Query language

    /// Parse the raw search-box text into the semantic (embedding) query plus `key:value` qualifiers,
    /// and apply the qualifiers to the existing filters. Sets state only - the caller runs the
    /// (debounced) search. The box "owns only what it mentions": a filter the box previously set but
    /// no longer names is cleared, while a filter set via the toolbar menu is left untouched.
    func applyParsedQuery(_ raw: String) {
        // Tell the engine the user is interacting NOW (this runs on every keystroke, ~180ms before the
        // debounced search). The indexer then shrinks + gates its forwards per-batch before the search's
        // embed takes the GPU gate, so the search preempts sooner instead of waiting behind a full
        // in-flight indexing flush. Cheap (one lock); the gate-window cap bounds the in-flight flush.
        engine?.noteInteractive()
        // EVERY WRITE HERE IS GUARDED. An @Observable property notifies on every write, equal or
        // not, and this runs on every search and every keystroke: the toolbar and the filter menu
        // read these, and the unguarded writes rebuilt them twice per search for nothing.
        assign(\.rawQuery, raw)
        assign(\.suggestionsAllowed, false)   // programmatic box write by default; `typed` re-arms it for real typing
        if raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { assign(\.literalQuery, false) }
        // minScore and sortOrder are CLIENT-SIDE post-filters whose only publish path is
        // recomputeResults, reached through their didSets - which the suppression below turns off.
        // The suppression is right for the re-search dimensions (one search instead of eight), but
        // it left the derived list to be repaired by the FOLLOWING search's rawResults, a different
        // signal that does not always come: with instant search off, editing the qualifiers of a
        // non-empty box changes these two in the model and schedules no search at all, so deleting
        // `score:70%` cleared the chip while the list kept showing the 3 rows that passed the old
        // threshold, under a footer offering the 57 it was still hiding.
        let priorMinScore = minScore, priorSortOrder = sortOrder
        applyingParsedQuery = true
        defer {
            applyingParsedQuery = false
            if minScore != priorMinScore || sortOrder != priorSortOrder { recomputeResults() }
        }

        // The box string is the SINGLE source of truth for filters: a clean slate every time, then
        // exactly what the string names. (No menu-vs-box ownership - a menu change rewrites the
        // string via syncBoxFromFilters, so a filter only ever exists if the string spells it out.
        // This is what makes each history item self-contained and kills cross-query filter leaks.)
        // Built in locals from the defaults and written once each, only where it changed: a reset
        // followed by a re-set wrote every filter twice per keystroke even when nothing moved.
        var kinds: Set<FileKind> = [], ext = "", filename = "", tags = "", tagsExclude = ""
        var extExclude = "", foldersExclude: [URL] = [], names: [String] = [], namesExclude: [String] = []
        var date = DateRange.any, score = Self.defaultMinScore, sort = SortOrder.relevance
        func commitFilters(folders: [URL], recents: Bool) {
            assign(\.filterKinds, kinds); assign(\.filterExt, ext); assign(\.filterFolders, folders)
            assign(\.filterExtExclude, extExclude); assign(\.filterFoldersExclude, foldersExclude)
            assign(\.filterFolderNames, names); assign(\.filterFolderNamesExclude, namesExclude)
            assign(\.filterFilename, filename); assign(\.filterRecents, recents)
            assign(\.filterTags, tags); assign(\.filterTagsExclude, tagsExclude)
            assign(\.dateRange, date); assign(\.minScore, score); assign(\.sortOrder, sort)
        }

        // Literal mode: embed the whole string verbatim, no qualifiers, no filters.
        guard !literalQuery else {
            commitFilters(folders: [], recents: false)
            assign(\.activeQualifiers, [])
            assign(\.rawQueryHasQualifiers, !SearchQueryParser.parse(raw).qualifiers.isEmpty)
            syncSearchTokens()
            assign(\.query, raw)
            return
        }
        let parsed = SearchQueryParser.parse(raw)
        assign(\.activeQualifiers, parsed.qualifiers)
        assign(\.rawQueryHasQualifiers, !parsed.qualifiers.isEmpty)
        syncSearchTokens()
        var includeKinds: Set<FileKind> = []
        var excludeKinds: Set<FileKind> = []
        var sawType = false
        // Staged, then assigned ONCE below: `filterFolders` re-runs the search in its didSet, so
        // appending per qualifier would fire a search per `in:` and each intermediate one would be
        // scoped to fewer folders than the user asked for.
        var folders: [URL] = []
        var recents = false
        var on: String?, after: String?, before: String?
        for qual in parsed.qualifiers {
            switch qual.key {
            case "type":
                sawType = true
                let kinds = qual.value.split(separator: ",").compactMap { Self.mapKind(String($0)) }
                if qual.negated { excludeKinds.formUnion(kinds) } else { includeKinds.formUnion(kinds) }
            case "tag":
                // Accumulate like type: does - "tag:beach tag:sunset" means any-of, matching
                // what the qualifier chips display (last-one-wins would silently drop chips).
                if qual.negated {
                    tagsExclude = tagsExclude.isEmpty ? qual.value : tagsExclude + "," + qual.value
                } else {
                    tags = tags.isEmpty ? qual.value : tags + "," + qual.value
                }
            case "ext":
                if qual.negated {
                    // Accumulates like -tag:, so "-ext:log -ext:tmp" and "-ext:log,tmp" are the same.
                    let more = qual.value.split(separator: ",").map { Self.bareExtension(String($0)) }.filter { !$0.isEmpty }
                    let have = extExclude.split(separator: ",").map(String.init)
                    extExclude = (have + more.filter { !have.contains($0) }).joined(separator: ",")
                } else {
                    ext = Self.bareExtension(qual.value)
                }
            // ACCUMULATES, like `tag:` above and unlike every other qualifier: `in:A in:B` means
            // both folders. Last-one-wins silently dropped A, which is the shape of issue #18.
            case "in":
                // A value that is neither a path nor a root's name is a folder's name, for the store.
                let name = Self.folderName(qual.value)
                if qual.negated {
                    if qual.value.lowercased() != "recents" {
                        for url in resolveFolders(qual.value) where !foldersExclude.contains(url) { foldersExclude.append(url) }
                        if let name, resolveFolders(qual.value).isEmpty, !namesExclude.contains(name) { namesExclude.append(name) }
                    }
                } else if qual.value.lowercased() == "recents" { recents = true }
                else {
                    for url in resolveFolders(qual.value) where !folders.contains(url) { folders.append(url) }
                    if let name, resolveFolders(qual.value).isEmpty, !names.contains(name) { names.append(name) }
                }
            case "filename": filename = qual.negated ? "" : qual.value
            case "date": if !qual.negated { on = qual.value }
            case "after": if !qual.negated { after = qual.value }
            case "before": if !qual.negated { before = qual.value }
            case "score": if let s = Self.mapScore(qual.value) { score = s }
            case "sort": if let so = Self.mapSort(qual.value) { sort = so }
            default: break
            }
        }
        if let d = DateRange.typed(on: on, after: after, before: before) { date = d }
        if sawType {
            // Scanned PDFs are a sub-kind of text documents: type:text keeps matching them
            // (pre-scan-kind indexes stored them as text, and history/saved queries must not
            // silently lose results), and -type:text drops them too. Naming scan explicitly
            // always wins: "type:text -type:scan" = text only, "type:scan -type:text" = scans.
            let explicitScan = includeKinds.contains(.scan)
            if includeKinds.contains(.text) { includeKinds.insert(.scan) }
            if excludeKinds.contains(.text), !explicitScan { excludeKinds.insert(.scan) }
            if !includeKinds.isEmpty { kinds = includeKinds.subtracting(excludeKinds) }
            else if !excludeKinds.isEmpty { kinds = Set(FileKind.allCases).subtracting(excludeKinds) }  // -type:x = all but x
        }
        commitFilters(folders: folders, recents: recents)
        assign(\.query, parsed.semanticText)
    }

    /// Reset every filter dimension to its default (caller holds the applyingParsedQuery guard).
    private func resetAllFilters() {
        filterKinds = []; filterExt = ""; filterFolders = []; filterFilename = ""; filterRecents = false
        filterTags = ""; filterTagsExclude = ""; filterExtExclude = ""; filterFoldersExclude = []
        filterFolderNames = []; filterFolderNamesExclude = []
        dateRange = .any; minScore = Self.defaultMinScore; sortOrder = .relevance
    }

    /// A filter changed via the toolbar menu: rewrite the search box from the current semantic query +
    /// the full filter state, so the box stays the single source of truth (and history captures it),
    /// then run. `reSearch` false for the client-side post-filters (score/sort), which only reshape the
    /// already-fetched results - keeping the query-embedding cache and avoiding a needless re-search.
    private func syncBoxFromFilters(reSearch: Bool) {
        engine?.noteInteractive()   // a filter-menu change is interactive too; signal before the search
        literalQuery = false
        rawQuery = serializeSearch(semantic: query)
        suggestionsAllowed = false   // a filter-menu change rewrites the box; don't pop the dropdown for it
        activeQualifiers = SearchQueryParser.parse(rawQuery).qualifiers
        syncSearchTokens()
        if reSearch { search() } else { recomputeResults() }
    }

    /// Render the current semantic query + filter state as a canonical query-language string. The
    /// inverse of `applyParsedQuery`: `parse(serializeSearch(q)))` restores the same filters.
    private func serializeSearch(semantic: String) -> String {
        var parts: [String] = []
        let s = semantic.trimmingCharacters(in: .whitespacesAndNewlines)
        if !s.isEmpty { parts.append(s) }
        if !filterKinds.isEmpty {
            // Canonical inverse of applyParsedQuery's text-superset expansion, so the box reads
            // naturally and EVERY kind state round-trips through history replay:
            //   {text, scan}  -> "type:text"            (parse re-expands to both)
            //   {text}        -> "type:text -type:scan" (an explicit scan exclusion must survive)
            //   {scan}        -> "type:scan"
            var kinds = filterKinds
            var neg = ""
            if kinds.contains(.text) {
                if kinds.contains(.scan) { kinds.remove(.scan) } else { neg = " -type:scan" }
            }
            parts.append("type:" + kinds.map { $0.rawValue }.sorted().joined(separator: ",") + neg)
        }
        if !filterTags.isEmpty { parts.append("tag:" + Self.quoteIfNeeded(filterTags)) }
        if !filterTagsExclude.isEmpty { parts.append("-tag:" + Self.quoteIfNeeded(filterTagsExclude)) }
        if !filterExt.isEmpty { parts.append("ext:" + filterExt) }
        if !filterExtExclude.isEmpty { parts.append("-ext:" + filterExtExclude) }
        if !filterFilename.isEmpty { parts.append("filename:" + Self.quoteIfNeeded(filterFilename)) }
        if filterRecents { parts.append("in:Recents") }
        for f in filterFolders { parts.append("in:" + Self.quoteIfNeeded(f.path)) }
        for f in filterFoldersExclude { parts.append("-in:" + Self.quoteIfNeeded(f.path)) }
        for n in filterFolderNames { parts.append("in:" + Self.quoteIfNeeded(n)) }
        for n in filterFolderNamesExclude { parts.append("-in:" + Self.quoteIfNeeded(n)) }
        if dateRange != .any { parts.append(dateRange.qualifiers) }
        if minScore != Self.defaultMinScore { parts.append("score:\(Int((minScore * 100).rounded()))%") }
        if sortOrder != .relevance { parts.append("sort:" + (sortOrder == .name ? "name" : "date")) }
        return parts.joined(separator: " ")
    }
    nonisolated static func quoteIfNeeded(_ s: String) -> String {
        // A value without whitespace is read verbatim by the parser's bare branch, so leave it as-is.
        // A value WITH whitespace must be quoted - and then any inner quote/backslash must be escaped,
        // because the parser unescapes inside quotes (\" and \\). Otherwise the round-trip is asymmetric
        // and a folder path like /Users/me/My "Project"/x is silently truncated on history replay.
        guard s.contains(where: { $0.isWhitespace }) else { return s }
        let escaped = s.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        return "\"\(escaped)\""
    }

    /// Search for a passage of PROSE - a selection lifted out of a transcript, not a typed query.
    ///
    /// LITERAL, not parsed. A sentence taken from a document is full of colons, quotes and
    /// newlines, and the query language would read "Figure 3: results" as a qualifier and
    /// `in:memory` as a folder scope. Literal mode embeds the string verbatim, which is what
    /// "search for this text" means to the person who selected it.
    ///
    /// Normalised first: newlines and runs of whitespace collapse to single spaces, because a
    /// selection spanning a line break carries the layout of the page it came from and not the
    /// meaning. Capped at 512 characters - the encoder truncates long inputs anyway, and a whole
    /// paragraph is a worse query than its first sentences.
    func searchForText(_ raw: String) {
        let cleaned = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline })
            .joined(separator: " ")
            .prefix(512)
        guard !cleaned.isEmpty else { return }
        ocrMode = false            // back to the results, which is where the answer will appear
        fileQuery = nil
        literalQuery = true
        applyParsedQuery(String(cleaned))
        search()
    }

    /// Toggle literal mode: embed the box text as-is (ignoring qualifiers) vs parse it as a query
    /// language. Re-applies and searches. No-op for a file query.
    func toggleLiteralQuery() {
        guard fileQuery == nil, hasActiveSearch else { return }
        literalQuery.toggle()
        applyParsedQuery(rawQuery)
        search()
    }

    // MARK: - Query-side embedding cache

    /// Cleared whenever the model is (re)loaded, since the vectors are model-specific. Text query
    /// vectors need no clearing here: they live in the engine a reload replaces.
    func clearQueryEmbedCache() {
        fileQueryEmbedCache.removeAll(); fileQueryEmbedOrder.removeAll()
    }

    private func cacheFileQueryVector(_ key: String, _ v: [Float]) {
        if fileQueryEmbedCache[key] == nil {
            fileQueryEmbedOrder.append(key)
            if fileQueryEmbedOrder.count > fileQueryEmbedCap {
                fileQueryEmbedCache[fileQueryEmbedOrder.removeFirst()] = nil
            }
        }
        fileQueryEmbedCache[key] = v
    }

    private static func mapKind(_ s: String) -> FileKind? {
        switch s.trimmingCharacters(in: .whitespaces).lowercased() {
        case "image", "images", "img", "photo", "photos", "picture", "pictures": return .image
        case "video", "videos", "movie", "movies", "clip", "clips": return .video
        case "audio", "sound", "music", "song", "songs": return .audio
        case "text", "txt", "doc", "docs", "document", "documents": return .text
        case "scan", "scans", "scanned", "scanpdf", "scannedpdf", "scanned-pdf": return .scan
        default: return nil
        }
    }

    private static func mapScore(_ s: String) -> Double? { ScoreQualifier.parse(s) }

    private static func mapSort(_ s: String) -> SortOrder? {
        switch s.trimmingCharacters(in: .whitespaces).lowercased() {
        case "relevance", "score", "best": return .relevance
        case "name", "title", "alpha": return .name
        case "date", "datemodified", "modified", "recent", "newest": return .dateModified
        default: return nil
        }
    }

    /// "pdf", ".pdf" and "PDF" name the same extension.
    private static func bareExtension(_ s: String) -> String {
        let t = s.trimmingCharacters(in: .whitespaces)
        return t.hasPrefix(".") ? String(t.dropFirst()) : t
    }

    /// An `in:` value's folders: an indexed folder by the name the sidebar shows it under (the
    /// root's own URL, so the scope is that row's), else the value as a path. Neither - a folder's
    /// own name - is none here: `folderName` hands it to the store.
    private func resolveFolders(_ s: String) -> [URL] {
        let named = SearchQueryParser.folderPaths(named: s, roots: roots.map { ($0.path, SpecialFolder.name(for: $0)) })
        if !named.isEmpty {
            return named.map { p in roots.first { $0.path == p } ?? URL(fileURLWithPath: p, isDirectory: true) }
        }
        var p = s.trimmingCharacters(in: .whitespaces)
        guard p.hasPrefix("/") || p == "~" || p.hasPrefix("~/") else { return [] }
        if p.hasPrefix("~") { p = (p as NSString).expandingTildeInPath }
        return [URL(fileURLWithPath: p)]
    }

    /// An `in:` value that is not a path: a folder's name, or a root's (resolveFolders takes those).
    nonisolated static func folderName(_ s: String) -> String? {
        let t = s.trimmingCharacters(in: .whitespaces)
        guard !t.isEmpty, !t.hasPrefix("/"), !t.hasPrefix("~") else { return nil }
        return t
    }

    private func currentFilter() -> SearchFilter {
        var f = SearchFilter()
        f.kinds = Set(filterKinds.map { $0.rawValue })
        f.folderPrefixes = filterFolders.map(\.path)
        // The source on screen scopes a query as a browsed folder does ("Search in This Source"). Not
        // in the box, so its own key here: the listing used it (photoSourceHits) and a search did not.
        if let browsedPhotoSource, filterFolders.isEmpty, filterFolderNames.isEmpty { f.folderPrefixes = [browsedPhotoSource.key] }
        f.recentsLimit = filterRecents ? recentsLimit : nil
        f.ext = filterExt.isEmpty ? nil : filterExt
        f.excludeExts = filterExtExclude.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        f.excludeFolders = filterFoldersExclude.map(\.path)
        f.folderNames = filterFolderNames
        f.excludeFolderNames = filterFolderNamesExclude
        f.filenameQuery = filterFilename.isEmpty ? nil : filterFilename
        f.since = dateRange.since
        f.until = dateRange.until
        // Terms only; the store resolves them to path sets on its own queue (cached), so no
        // snippet scan ever runs on the main thread.
        f.tagTerms = filterTags.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        f.tagExcludeTerms = filterTagsExclude.split(separator: ",").map(String.init).filter { !$0.isEmpty }
        return f
    }

    // MARK: - Model dir

    func setModelDir(_ url: URL) {
        OmniPrefs.hold(url.path, forKey: "omni.modelDir")
        retryBootstrap()
    }
    func retryBootstrap() {
        guard phase != .repairingIndex else { return }   // its reopen reads the setting just saved
        phase = .loadingModel
        Task { await bootstrap() }
    }

    private nonisolated static func resolvedModelDir() -> URL? {
        if let saved = UserDefaults.standard.string(forKey: "omni.modelDir") {
            let u = URL(fileURLWithPath: saved)
            let fm = FileManager.default
            // Require a COMPLETE model, not just weights, so a partial saved dir doesn't load and
            // then fail with missingConfig.
            let complete = ["model.safetensors", "config.json", "tokenizer.json"]
                .allSatisfy { fm.fileExists(atPath: u.appendingPathComponent($0).path) }
            if complete { return u }
        }
        return ModelLocator.resolve()
    }

    // MARK: - Bootstrap

    /// The OCR model is loaded on demand and does NOT live inside the memory cap.
    ///
    /// The cap exists to bound what the app holds all the time - the embedding towers and the
    /// index's working set. The OCR model is neither: it is 4.53 GB that appears when the user
    /// turns OCR on and goes away when they turn it off. Charging it to that budget was measured,
    /// on the same pages of the same PDF, to cost more than half the throughput:
    ///
    ///     6 GB cap (the default)    92 / 136 / 101 tok/s
    ///     cap lifted while loaded  193 / 257 / 204 tok/s
    ///     the same model, no app   201 / 271 / 215 tok/s
    ///
    /// MLX spends the difference evicting and re-allocating: the weights alone are most of a 6 GB
    /// budget whose buffer cache is a quarter of it, so nearly every step misses.
    private var indexingPausedForOCR = false

    /// Power and schedule (PowerPolicy): while held, the big work waits - a full pass and a folder's
    /// first index - and resumes on its own when the hold lifts. The watcher's few-file updates go on.
    let power = PowerPolicy()
    private(set) var powerHold: PowerHold?
    private var indexingPausedForPower = false

    /// The hold, when big work is actually waiting on it - what Settings says instead of "Up to date".
    var powerWaiting: PowerHold? {
        guard let powerHold, indexingPausedForPower || !pendingCatchUpRoots.isEmpty || indexState == .paused else { return nil }
        return powerHold
    }

    private func powerChanged(_ hold: PowerHold?) {
        powerHold = hold
        if hold != nil {
            // Stand down the way an OCR run does: a pause keeps every file already embedded. A
            // catch-up re-queues itself, and the lift below takes it. A watcher reconcile goes on
            // (see above): stopped and marked, it earned a full pass at the lift for a few files.
            if isIndexing {
                indexingPausedForPower = true
                pauseIndexing()
            } else if !activeRoots.isEmpty, !fsReconcileInFlight {
                pauseIndexing()
            }
        } else {
            if indexingPausedForPower {
                indexingPausedForPower = false
                startIndexing()
            }
            catchUpPendingRoots()
        }
    }
    private var ocrHoldsMemory = false
    enum OCRHolder: Hashable { case session, served, decision }
    private var ocrResidentHolders: Set<OCRHolder> = []
    @ObservationIgnored private var residentMeasureOwed = false   // see measureResidentMemory
    /// Runs in flight: the workspace's, plus one per served decode. `ocrRunActive` is their OR.
    private var ocrRuns = 0

    /// Called when OCR mode is entered and left. Entering lifts the compute cap (the reclaimable
    /// buffer cache stays bounded); leaving restores it and drops the weights' buffers, so the
    /// 4.53 GB is actually returned rather than lingering in MLX's cache.
    ///
    /// TWO HOLDERS: the workspace (entering and leaving OCR mode) and `OCRModelHost` (weights
    /// resident for a served request). The cap comes back only when neither holds it, or a served
    /// request finishing would put the cap back under a workspace that is still transcribing.
    func setOCRResident(_ resident: Bool, holder: OCRHolder = .session) {
        if resident { ocrResidentHolders.insert(holder) } else { ocrResidentHolders.remove(holder) }
        let held = !ocrResidentHolders.isEmpty
        guard held != ocrHoldsMemory else { return }
        ocrHoldsMemory = held
        if held {
            omniSetOCRMemory()
        } else {
            applyMemoryLimit()
            // At rest, or a batch's buffers count as what must stay.
            if residentMeasureOwed {
                Task {
                    while isIndexWorkInFlight { try? await Task.sleep(for: .seconds(5)) }
                    if residentMeasureOwed { await measureResidentMemory() }
                }
            }
            // Off the main thread for the same reason the weights are: reclaiming the buffer cache
            // is measurable work and the click that asked for it is not waiting on the result.
            DispatchQueue.global(qos: .utility).async { MLX.Memory.clearCache() }
        }
    }
    /// True for the whole of an OCR run. A one-shot `pauseIndexing()` is not enough: a run
    /// usually starts at launch, BEFORE the crawl has begun, so there is nothing to pause yet and
    /// indexing simply starts a moment later and runs underneath it. The flag is what keeps it
    /// stood down for the duration.
    private(set) var ocrRunActive = false

    /// The cancel is deliberately not awaited. A run that blocked until the indexer had left MLX
    /// would sit there doing nothing; instead OCR starts immediately - slower while the pass winds
    /// down - and reaches full speed the moment it does.
    func beginOCRRun() {
        ocrRuns += 1
        ocrRunActive = true
        if isIndexing {
            indexingPausedForOCR = true
            pauseIndexing()
        } else if isIndexWorkInFlight, !tagBackfillActive {
            // A catch-up or a reconcile goes the same way: each re-queues its work, refused until
            // endOCRRun takes it back. Testing isIndexing alone left one running beside the run.
            pauseIndexing()
        }
        yieldRetagToSearch()   // a tag batch in flight gives the GPU back too; its files re-queue
    }

    /// THREE THINGS RESUME, not one. Indexing is only the path that was actually paused; the
    /// catch-up queue and the watcher's buffered changes were REFUSED while the run held the GPU,
    /// and nothing else would come back for them - a Photos change debounce or a file edit during a
    /// transcription would otherwise sit in its buffer until the next unrelated trigger.
    func endOCRRun() {
        ocrRuns = max(0, ocrRuns - 1)
        guard ocrRuns == 0 else { return }
        ocrRunActive = false
        // The cache limit bounds a run; this returns what it left behind once none is decoding.
        DispatchQueue.global(qos: .utility).async { omniClearGPUCache() }
        if indexingPausedForOCR {
            indexingPausedForOCR = false
            startIndexing()
        }
        if omniPerfEnabled { omniPerfLog("gpu-standdown lifted (ocr run ended)") }
        catchUpPendingRoots()
        drainPendingFSChanges()
        scheduleTagBackfill()
    }

    private func applyMemoryLimit(force: Bool = false) {
        // THE BENCHMARK OWNS MEMORY WHILE IT RUNS. It applies a fixed headroom and follows its own
        // stores (PaperSuite's memory follower); the stats tick following the user's index, or a
        // settings change, would put the user's headroom back under a case. The run's own restore
        // passes `force` on the way out.
        if isPaperRunning && !force { return }
        // NOT WHILE OCR HOLDS THE MEMORY. bootstrap() and loadPerf() both apply the user's cap, and
        // when OCR mode was entered first - a launch straight into OCR, a relaunch restoring it -
        // they put the 6 GB cap back underneath the run, which then spent its time in MLX's
        // over-the-limit backpressure: 40 pages in 136.9 s against 57.0 s, a race whose outcome
        // flipped with the compiler (Xcode 26.6 lost it every time, 26.2 happened not to).
        // setOCRResident(false) restores the user's cap when OCR lets go.
        if ocrHoldsMemory { omniSetOCRMemory(); return }
        // Until the resident set has been measured, the weights file plus the index's quant replica
        // (what has to load), and before even that is known, half of RAM - never a limit the
        // weights themselves would be loaded against.
        let resident = residentMLXBytes ?? engineTotalBytes ?? Int(omniPhysicalMemory() / 2)
        omniSetMemoryHeadroom(Int(effectiveHeadroomGB * 1_000_000_000), residentBytes: resident)
    }

    /// THE SYSTEM, NOT A FORMULA, SAYS WHEN MEMORY IS SHORT. The ceiling keeps Omni within half of
    /// RAM, but what else is running is not Omni's to know; macOS reports pressure as it happens.
    /// Warning or critical: give back everything above what must be resident - the buffer cache
    /// at once, headroom to zero (smaller batches, no cache) - so Omni is not the process that
    /// pushes the Mac into swap. Normal again for 30 s: the setting returns. Indexing goes on
    /// throughout, at the zero-headroom speed, which is its slowest and still works.
    func watchMemoryPressure() {
        guard pressureSource == nil else { return }
        pressureSource = Self.makePressureWatch { [weak self] event in
            let raw = event.rawValue   // the event type is not Sendable; its bits are
            Task { @MainActor in self?.memoryPressureChanged(DispatchSource.MemoryPressureEvent(rawValue: raw)) }
        }
    }

    /// Built outside the main actor and handed a @Sendable callback, like makeFolderWatch: a
    /// DispatchSource handler written in a @MainActor scope traps in Swift 6 off the main queue.
    private nonisolated static func makePressureWatch(
        _ onEvent: @escaping @Sendable (DispatchSource.MemoryPressureEvent) -> Void
    ) -> DispatchSourceMemoryPressure {
        let source = DispatchSource.makeMemoryPressureSource(eventMask: [.normal, .warning, .critical],
                                                             queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { onEvent(source.data) }
        source.resume()
        return source
    }

    func memoryPressureChanged(_ event: DispatchSource.MemoryPressureEvent) {
        if event.contains(.warning) || event.contains(.critical) {
            pressureRelief?.cancel(); pressureRelief = nil
            omniPerfLog("memory pressure \(event.contains(.critical) ? "critical" : "warning"): headroom 0, cache cleared")
            if !memoryPressureActive { memoryPressureActive = true; applyMemoryLimit() }
            omniClearGPUCache()
            // The two models kept for the next request, 4.5 and 14.6 GB, if nobody is using them.
            Task { await DecisionModelHost.shared.dropIfIdle(); await OCRModelHost.shared.dropIfIdle() }
        } else if memoryPressureActive, pressureRelief == nil {
            pressureRelief = Task { [weak self] in
                try? await Task.sleep(for: Self.pressureSettle)
                guard let self, !Task.isCancelled else { return }
                self.pressureRelief = nil
                self.memoryPressureActive = false
                omniPerfLog("memory pressure normal: headroom back to \(self.effectiveHeadroomGB) GB")
                self.applyMemoryLimit()
            }
        }
    }

    /// For the paper run's restore, which pins absolute caps of its own while it runs.
    func reapplyMemorySetting() { applyMemoryLimit(force: true) }

    /// Measure what is resident, at rest: after the model has loaded and warmed, and after an
    /// engine reload. MLX's active bytes then are the weights and the index's GPU base; the
    /// footprint beyond MLX and the index is the app itself.
    private func measureResidentMemory() async {
        // NOT WITH ANOTHER MODEL'S WEIGHTS UP: MLX's active bytes would take the OCR or decision
        // model for part of this one, and Settings and the headroom would go by that until the next
        // relaunch. Measured when they go (setOCRResident); before anything was measured, a number
        // too high is still better than none.
        residentMeasureOwed = ocrHoldsMemory
        if ocrHoldsMemory, residentMLXBytes != nil { return }
        let store = self.store
        let (search, _) = await Self.searchMemory(store, fallback: lastSearchMemory)
        let active = omniGPUActiveMemory()
        let cache = omniGPUCacheMemory()
        let footprint = SystemProbe.footprintBytes()
        engineRestBytes = max(0, active - search.gpu)
        residentMLXBytes = active
        appBaselineBytes = max(200_000_000, footprint - (active - search.scanMapped - omniMappedModelBytes()) - cache - search.cpu)
        // AND THE WORKING FLOOR. MLX's limit is resident + floor + headroom (omniSetMemoryHeadroom),
        // so one batch's floor is always on top of the headroom the user sees. Left out of what Omni
        // needs, the process ran up to 1 GB past what Settings said it would (2026-10-09, memory trace).
        requiredMemoryBytes = active + search.cpu + appBaselineBytes + omniWorkingFloorBytes
        modelIndexBytes = active + search.cpu
        omniPerfLog(String(format: "memory resident: mlx=%.0fMB (model %.0f, index gpu %.0f) index cpu=%.0fMB app=%.0fMB required=%.0fMB headroom=%.1fGB (max %.1f)",
                           Double(active) / 1e6, Double(engineRestBytes ?? 0) / 1e6, Double(search.gpu) / 1e6,
                           Double(search.cpu) / 1e6, Double(appBaselineBytes) / 1e6, Double(requiredMemoryBytes) / 1e6,
                           effectiveHeadroomGB, maxHeadroomGB))
        applyMemoryLimit()
    }

    /// The index grows as it indexes, and its GPU base is resident too: follow it, so MLX's limit
    /// never falls under what is already loaded. Called from the stats tick with the store's own
    /// numbers; a change under 64 MB is not worth re-applying.
    private func followIndexMemory(gpu: Int, cpu: Int) {
        guard let engineRest = engineRestBytes else { return }
        let resident = engineRest + gpu
        if let r = residentMLXBytes, abs(r - resident) < 64_000_000 { return }
        residentMLXBytes = resident
        let required = resident + cpu + appBaselineBytes + omniWorkingFloorBytes
        if requiredMemoryBytes != required { requiredMemoryBytes = required }
        if modelIndexBytes != resident + cpu { modelIndexBytes = resident + cpu }
        applyMemoryLimit()
    }

    /// Another embedding model, after a yes: the current one for an older generation, or the other
    /// size. What is indexed again is said, since that is the cost. At the same size only the pictures
    /// and sounds are (Indexer.Rereads, `media`): v5.1 keeps v5's text space, and the old vectors answer
    /// meanwhile. The other size is other vectors altogether, and the index is made again.
    func chooseModel(_ to: EmbeddingModel, on window: NSWindow? = NSApp.keyWindow) {
        guard to != loadedModel, !embeddingDownload.running else { return }
        Task {
            // With recordings or videos in the index the part for sound follows at once.
            let store = self.store
            let hears = await Task.detached { (store?.fileCount(kinds: [FileKind.audio.rawValue, FileKind.video.rawValue]) ?? 0) > 0 }.value
            self.askToChoose(to, hears: hears, on: window)
        }
    }

    private func askToChoose(_ to: EmbeddingModel, hears: Bool, on window: NSWindow?) {
        guard to != loadedModel, !embeddingDownload.running else { return }
        let there = ModelLocator.resolve(to, ownOnly: true) != nil
        // Back to the size the index was built with, before it was made again: nothing is lost by it.
        let back = indexObsolete && to.variant == indexBuiltVariant
        if back, there { return switchModel(to) }
        let a = NSAlert()
        let upgrade = to.variant == modelVariant
        a.messageText = upgrade
            ? String(localized: "Upgrade to \(to.shortName)?", comment: "Alert title before the embedding model is replaced by its newer generation; the placeholder is the model's short name, e.g. v5.1-omni-nano")
            : String(localized: "Switch to \(to.shortName)?", comment: "Alert title before the embedding model is replaced by its other size; the placeholder is the model's short name, e.g. v5.1-omni-small")
        // Whole texts, one key each: what is said is two sentences at most, and a language sets them together its own way.
        let size = there ? nil : ByteSize.file(to.variant.downloadBytes - ModelDownloader.begun(to.variant) + (hears ? to.variant.audioBytes : 0))
        if upgrade {
            a.informativeText = size.map { String(localized: "Downloads \($0). Pictures, videos and recordings are indexed again. Text stays, and search keeps working.",
                                                  comment: "Alert text before a model upgrade that needs a download; the placeholder is the download's size, e.g. 1.2 GB") }
                ?? String(localized: "Pictures, videos and recordings are indexed again. Text stays, and search keeps working.", comment: "Alert text before a model upgrade")
        } else if !back {
            a.informativeText = size.map { String(localized: "Downloads \($0). Everything is indexed again. Search finds files as they are done.",
                                                  comment: "Alert text before a switch to the other model size that needs a download; the placeholder is the download's size, e.g. 1.2 GB") }
                ?? String(localized: "Everything is indexed again. Search finds files as they are done.", comment: "Alert text before a switch to the other model size")
        } else {
            a.informativeText = size.map { String(localized: "Downloads \($0).", comment: "Alert text before a model is fetched again; the placeholder is the download's size, e.g. 1.2 GB") } ?? ""
        }
        a.addButton(withTitle: upgrade ? String(localized: "Upgrade", comment: "Alert button (verb): replaces the embedding model by its newer generation")
                                       : String(localized: "Switch", comment: "Alert button (verb): changes to the other embedding model"))
        a.addButton(withTitle: String(localized: "Cancel", comment: "Alert button"))
        // A sheet on the window the choice was made in, as the update prompt is.
        let answer: (NSApplication.ModalResponse) -> Void = { r in if r == .alertFirstButtonReturn { self.switchModel(to) } }
        if let window { a.beginSheetModal(for: window, completionHandler: answer) } else { answer(a.runModal()) }
    }

    /// Onto Omni's own copy of it, downloaded unless it is there. Never one in a Hugging Face cache,
    /// which may be on a drive that is not always there.
    private func switchModel(_ to: EmbeddingModel) {
        guard !embeddingDownload.running else { return }
        if let dir = ModelLocator.resolve(to, ownOnly: true) { setModelDir(dir) } else { downloadModel(to.variant) }
    }

    /// What an earlier attempt at this size left, for the first-run screen's button.
    func refreshEmbeddingBegun(_ v: ModelVariant) { embeddingDownload.refresh { ModelDownloader.begun(v) } }

    /// Download the current generation of `variant` and load it when it is all there.
    func downloadModel(_ variant: ModelVariant) {
        guard let dest = ModelDownloader.installDir(for: EmbeddingModel(variant, .current)) else { return }
        embeddingDownload.start(ModelDownloader(), leftover: { ModelDownloader.begun(variant) }) { d, note in
            try await d.download(variant: variant, to: dest, onProgress: note)
        } finished: { self.setModelDir(dest) }
    }

    /// The part of the model that hears (ModelParts), fetched by itself the first time a folder holds a recording or a film:
    /// those files wait for it (OmniEngine.deferredKinds) and nothing else does. Cancelled, it is not asked for again before the
    /// next launch, but from Settings.
    let audioDownload = ModelDownload()
    private(set) var lacksAudioPart = false
    @ObservationIgnored private var audioPartRefused = false

    func somethingToHear() {
        guard lacksAudioPart, !audioPartRefused, !audioDownload.running else { return }
        downloadAudioPart()
    }

    func downloadAudioPart() {
        guard lacksAudioPart, !audioDownload.running, !modelPath.isEmpty else { return }
        let dir = URL(fileURLWithPath: modelPath), variant = modelVariant
        audioPartRefused = true   // until it is there
        audioDownload.start(ModelDownloader(), leftover: { ModelDownloader.begunAudio(in: dir) }) { d, note in
            try await d.downloadAudio(variant: variant, to: dir, onProgress: note)
        } finished: {
            self.audioPartRefused = false
            Task { await self.reconcileTowers() }   // and the reload's pass takes the files that waited
        }
    }

    /// What an indexer needs to know of the engine it works with.
    private func wire(_ indexer: Indexer, to engine: OmniEngine) {
        indexer.deferredKinds = { [weak engine] in engine?.deferredKinds ?? [] }
        if engine.lacksAudioPart {
            let told = OSAllocatedUnfairLock(initialState: false)   // once an engine: a library of recordings leaves each of them
            indexer.onLeft = { kind in
                guard kind == .audio || kind == .video, !told.withLock({ let was = $0; $0 = true; return was }) else { return }
                Task { @MainActor in AppModel.shared?.somethingToHear() }
            }
        }
        if lacksAudioPart != engine.lacksAudioPart { lacksAudioPart = engine.lacksAudioPart }
    }

    // MARK: - The OCR and decision models (optional add-ons)

    /// Refresh which OCR variants are on disk. Called from Settings and the OCR workspace, after a
    /// download, and when the watched Application Support folder changes (modelFolderChanged, a
    /// watch installed at launch). It stats a handful of files, so an add-on nobody enabled costs
    /// next to nothing.
    func refreshOCRInstalled() {
        Task.detached {
            OCRModelCatalog.migrateLegacyInstall()
            let installed = OCRModelCatalog.installedVariants()
            await MainActor.run { if self.ocrInstalled != installed { self.ocrInstalled = installed } }
        }
        ocrDownload.refresh { OCRModelDownloader.begun(.balanced) }
    }

    func downloadOCRModel() {
        guard let dest = OCRModelCatalog.installDir(for: .balanced) else { return }
        ocrDownload.start(OCRModelDownloader(), leftover: { OCRModelDownloader.begun(.balanced) }) { d, note in
            try await d.download(variant: .balanced, to: dest, onProgress: note)
        } finished: { self.refreshOCRInstalled() }
    }

    func refreshDecisionInstalled() {
        Task.detached {
            let there = DecisionModelCatalog.isInstalled()
            DecisionServing.available = there && DecisionModelCatalog.runsHere
            await MainActor.run { if self.decisionInstalled != there { self.decisionInstalled = there } }
        }
        decisionDownload.refresh { DecisionModelDownloader.begun() }
    }

    func downloadDecisionModel() {
        guard let dest = DecisionModelCatalog.installDir else { return }
        decisionDownload.start(DecisionModelDownloader(), leftover: { DecisionModelDownloader.begun() }) { d, note in
            try await d.download(to: dest, onProgress: note)
        } finished: { self.refreshDecisionInstalled() }
    }

    /// Notice the model folder being emptied from the Finder.
    ///
    /// There is no Remove button: deleting four gigabytes is something a person does where they can
    /// see what they are deleting, and an app that offers its own button then has to be trusted to
    /// have used it. Watching the folder means the settings row is right either way. Debounced,
    /// because the index database lives in the same folder and writes to it continuously.
    private func watchModelFolder() {
        guard ocrFolderWatch == nil,
              let base = try? FileManager.default.url(for: .applicationSupportDirectory,
                                                      in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
        else { return }
        ocrFolderWatch = Self.makeFolderWatch(
            base.appendingPathComponent("Omni", isDirectory: true).path) {
                Task { @MainActor in AppModel.shared?.modelFolderChanged() }
            }
    }

    /// `nonisolated` on purpose: a dispatch source's handler runs on its own queue, and a closure
    /// written inside a `@MainActor` method inherits that isolation - which makes the runtime
    /// assert it is on the main queue the first time the handler fires, and crash.
    private nonisolated static func makeFolderWatch(
        _ path: String, onChange: @escaping @Sendable () -> Void
    ) -> DispatchSourceFileSystemObject? {
        let descriptor = open(path, O_EVTONLY)
        guard descriptor >= 0 else { return nil }
        let source = DispatchSource.makeFileSystemObjectSource(
            fileDescriptor: descriptor, eventMask: [.write, .delete, .rename],
            queue: DispatchQueue.global(qos: .utility))
        source.setEventHandler { onChange() }
        source.setCancelHandler { close(descriptor) }
        source.resume()
        return source
    }

    private func modelFolderChanged() {
        guard !ocrRefreshPending else { return }
        ocrRefreshPending = true
        Task { @MainActor in
            try? await Task.sleep(for: .seconds(1))
            self.ocrRefreshPending = false
            self.refreshOCRInstalled()
            self.refreshDecisionInstalled()
        }
    }

    /// One bootstrap at a time: a model switch and a finished download landing together used to
    /// load two engines at once. A call that arrives while one runs is coalesced into one rerun.
    private var bootstrapRunning = false
    private var bootstrapAgain = false

    private func bootstrap() async {
        if phase == .repairingIndex { return }   // its reopen comes when it ends; see recoverIndex
        if bootstrapRunning { bootstrapAgain = true; return }
        bootstrapRunning = true
        defer {
            bootstrapRunning = false
            OmniEngine.discardLoadAhead()   // taken by the load, or no load came for it
            if bootstrapAgain { bootstrapAgain = false; Task { await self.bootstrap() } }
        }
        omniPerfLog("launch bootstrap")
        applyMemoryLimit()
        startMemoryLogIfRequested()
        watchMemoryPressure()
        power.onChange = { [weak self] hold in self?.powerChanged(hold) }
        power.start()
        watchActivationForDeniedRoots()
        // A model/db switch tears the old engine down: stop any in-flight label-cache build on
        // it (buildCache checks cancellation per batch) and drop the stale re-tag queue (it
        // belongs to the old store; new searches against the new store re-fill it).
        taggerSetupTask?.cancel()
        taggerSetupTask = nil
        retagKickTask?.cancel()
        retagKickTask = nil
        pendingRetag.removeAll()
        retagSeen.removeAll()
        explicitRetag.removeAll(); explicitRetagSince = nil
        // Resolve the model dir off the main actor: it stats candidate dirs including the hardcoded
        // external model volume, which blocks for seconds if that USB volume is mounted-but-spun-down.
        // A test seam, the same shape as `-omni.ocrOpen`: launch arguments land in NSUserDefaults'
        // ARGUMENT domain, so this cannot be set by accident and cannot persist. It is the only way
        // to reach the first-run screen on a machine that already has the model - short of hiding
        // the user's copy of it.
        if UserDefaults.standard.bool(forKey: "omni.forceOnboarding") { phase = .noModel; return }
        guard let (dir, found) = await Task.detached(priority: .userInitiated, operation: {
            Self.resolvedModelDir().map { ($0, EmbeddingModel.read(modelDir: $0)) }
        }).value
        else { phase = .noModel; return }
        omniPerfLog("launch model-dir")
        modelPath = dir.path
        // A folder that does not say (a hand-made copy): its size from its path, v5 as before v5.1.
        modelVariant = found?.variant ?? (dir.path.contains("nano") ? .nano : .small)
        modelGeneration = found?.generation ?? .v5
        // REAL launch progress, not an animation: the store reports its row-load fraction directly,
        // and the engine side is MLX's live GPU allocation against the total bytes KNOWN up front
        // (the weights file).
        storeLoadFrac = 0; engineLoadFrac = 0; warmFrac = 0
        engineTotalBytes = Self.expectedGPULoadBytes(modelDir: dir)
        residentMLXBytes = nil; engineRestBytes = nil
        requiredMemoryBytes = 0   // the old model's; Settings falls back to what is about to load
        applyMemoryLimit()   // against what is about to load, not the half-of-RAM placeholder
        warmPlanned = (try? Self.indexURL()).map { idx in
            let vecs = idx.deletingLastPathComponent().appendingPathComponent(idx.lastPathComponent + ".vecs")
            let bytes = ((try? FileManager.default.attributesOfItem(atPath: vecs.path)[.size]) as? Int) ?? 0
            return Self.shouldPrefetchVectors(bytes: bytes)
        } ?? false
        // nil until there is something real to show: with no denominator the screen stays on the
        // indeterminate bar rather than starting a determinate one at zero and never moving it.
        loadingProgress = engineTotalBytes == nil ? nil : 0
        let progressSampler = Task { [weak self, gpuTotal = engineTotalBytes] in
            guard let gpuTotal else { return }   // nothing to divide by; the spinner covers this launch
            while !Task.isCancelled {
                let frac = min(1, Double(omniGPUActiveMemory()) / Double(gpuTotal))
                await MainActor.run { self?.noteEngineLoadFrac(frac) }
                try? await Task.sleep(nanoseconds: 200_000_000)
            }
        }
        defer { progressSampler.cancel(); loadingProgress = nil }
        do {
            // Load the store (CPU: reads the index into memory) concurrently with the engine (IO/GPU:
            // weights + tokenizer) - they're independent, so overlap removes the store load from the
            // critical path. VectorStore/OmniEngine are Sendable; neither touches MainActor state here.
            //
            // ONE OPEN STORE PER INDEX. A rerun against the index that is already open (a tower
            // switched on in Settings, a model switch) keeps that store: a second VectorStore on the
            // same files cannot take the vector file's exclusive lock, which the first one holds
            // until close(), so it refused to open and the index showed the repair screen until a
            // relaunch. Only a different index is opened fresh.
            let indexURL = try Self.indexURL()
            if Self.testRefusalsLeft > 0 {
                omniPerfLog("test seam: refusing this open")
                throw OmniError.store("test refusal")
            }
            let reuse = self.store.flatMap { $0.dbURL.standardizedFileURL == indexURL.standardizedFileURL ? $0 : nil }
            async let storeC: VectorStore = {
                if let reuse { return reuse }
                return try VectorStore(dbURL: indexURL, onLoadProgress: { [weak self] f in
                    Task { @MainActor in self?.noteStoreLoadFrac(f) }
                }, onPhase: { [weak self] p in
                    Task { @MainActor in self?.storePhase = p }
                })
            }()
            // loadValidated self-tests the media embedding path and reloads weights if the first
            // (cold) load hit the MLX uninitialized-memory NaN, so media indexes reliably. Only load
            // the towers for enabled modalities so a turned-off kind never occupies VRAM.
            let towers = enabledKindTowers
            async let engineC: OmniEngine = {
                let e = try await OmniEngine.loadValidated(modelDir: dir, keepVision: towers.vision, keepAudio: towers.audio,
                                                           validateMedia: computeUnit != .neuralEngine)
                omniPerfLog("launch engine done")
                return e
            }()
            let store = try await storeC
            if Self.testFailEngineLoad { omniPerfLog("test seam: engine load fails"); throw CocoaError(.fileReadCorruptFile) }
            omniPerfLog("launch store-open")
            await MainActor.run { self.storePhase = nil }   // store done; only the model can be left
            let engine = try await engineC
            if let ms = Self.testArgument("bootstrapLoadDelayMs") as? String, let n = Int(ms) { try? await Task.sleep(for: .milliseconds(n)) }
            omniPerfLog("launch engine-loaded")
            // On a model/db switch, close the PREVIOUS store off the main actor: dropping its last ref
            // here would run a synchronous WAL checkpoint(TRUNCATE) + sqlite_close in deinit on @MainActor
            // (disk IO, worse on a slow/external volume). oldIndexer is kept alive in the task so its
            // store ref does not drop the old store before close() runs on the store's own serial queue.
            let oldStore = self.store
            let oldIndexer = self.indexer
            // Model/db SWITCH while a pass may be running: cancel the old pass and supersede it (bump
            // indexGen so its completion callback bails) BEFORE swapping, and reset the index state
            // machine. Otherwise the orphaned pass keeps embedding on the old engine, writes into the
            // just-closed old store, and its lingering .indexing state makes the post-swap rebuild a
            // no-op. (First bootstrap: indexer is nil, so this is a no-op.)
            if oldIndexer != nil {
                // Wait for the old pass to STOP before the swap: cancel() only asks, and a pass still
                // embedding on the old engine would go on writing to a store it no longer owns, or,
                // with the store reused, race the pass the new engine starts on the same one.
                indexingHolds += 1
                oldIndexer?.cancel()
                await waitUntilIndexWorkStops(seconds: 60)
                // NOT PAST A RUN THAT IS STILL OUT. A pass that outlasted the wait kept writing, and
                // the new pipeline started beside it on a reused store. A run comes back (a cancel
                // reaches it at its next batch, a stuck read gives up), and until it does the
                // switch waits. Flags with no run behind them are leaks (see the drain watchdog),
                // cleared below, so they are not waited for.
                //
                // THE ONE EXCEPTION, A RUN THAT CAN NO LONGER WRITE. update() stats and crawls on its
                // own thread with no such guard, so a dead network volume held the switch on the
                // loading screen for as long as the volume hung: for ever. Still in that stage a
                // minute after its cancel, it has stored nothing and will store nothing when it
                // returns (Indexer.resolvingUpdatePaths), so it is let go.
                if runsOutstanding > 0 { omniPerfLog("switch waiting for \(runsOutstanding) index run(s) to stop") }
                while runsOutstanding > 0 {
                    if oldIndexer?.resolvingUpdatePaths == true {
                        abandonStuckUpdateRun()
                        break
                    }
                    await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { c.resume() }
                    }
                }
                indexingHolds -= 1
                indexGen += 1
                // The user's Pause outlives a switch: `.idle` here left every path that tests the
                // state free to run under it, while the menu still offered Resume.
                indexState = userPaused ? .paused : .idle
                restartAfterPause = false
                pendingRootRemovals.removeAll()
                pendingCatchUpRoots.removeAll()
                activeRoots.removeAll()
            }
            self.store = store
            self.engine = engine
            self.applyComputeUnit()
            // Tell the OCR batch planner what this model is holding. Metal's working set is a
            // device capability, not a live figure, so the planner would otherwise size a batch
            // as if these weights were not resident.
            OCRBatchPlan.coresidentBytes = engineTotalBytes ?? 0
            self.clearQueryEmbedCache()   // cached query vectors are model-specific
            self.indexer = Indexer(store: store, embedder: engine)
            store.mediaGeneration = engine.generation   // the scale its media rows are lifted by (kindScale)
            self.indexer?.onPolicyFile = Self.policyFileReporter(self)
            if let indexer = self.indexer { self.wire(indexer, to: engine) }
            // Hand the live engine and store to the serving layer. attach() swaps in the new
            // backend and reconciles: it auto-starts the server if serving was enabled last
            // session, and on a variant switch (bootstrap reruns) it replaces the backend under
            // any in-flight server. modelName is reported by /health and /v1/models.
            // Served searches land in History like the user's own, subject to their own switch.
            // Set before attach(), so a server that auto-starts inside it is already wired.
            self.serving.onServedSearch = { [weak self] q, surface in self?.recordServedSearch(q, surface: surface) }
            self.serving.sources = self.makeSourcesControl()
            self.attachLink(engine: engine, store: store)
            // A served OCR request holds the same two things a workspace run does: the lifted
            // memory cap while the weights are up, and indexing stood down while it decodes.
            // POSTED, NOT AWAITED: a served request must not wait on the main thread, which a
            // folder-access prompt can hold for as long as nobody answers it. The main queue is
            // FIFO, so an end is never applied before the start it closes.
            Task {
                await OCRModelHost.shared.setHooks(.init(
                    resident: { on in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated { AppModel.shared?.setOCRResident(on, holder: .served) }
                        }
                    },
                    running: { on in
                        DispatchQueue.main.async {
                            MainActor.assumeIsolated {
                                if on { AppModel.shared?.beginOCRRun() } else { AppModel.shared?.endOCRRun() }
                            }
                        }
                    }))
                // The decision model's weights want the same lifted cap. Indexing is not stood down for
                // it: an answer is one burst of a fraction of a second (docs/DECISION.md, "Beside
                // indexing").
                await DecisionModelHost.shared.setResidentHook { on in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated { AppModel.shared?.setOCRResident(on, holder: .decision) }
                    }
                }
            }
            EngineServingBackend.minScore = self.minScore   // one floor, window and server
            self.passageRecovery = self.indexer.map { PassageRecovery(indexer: $0, store: store, settings: self.effectiveSettings()) }
            self.serving.attach(engine: engine, store: store, modelName: "omni-\(modelVariant.rawValue)",
                                passages: self.passageRecovery)
            if let oldStore, oldStore !== store { Task.detached(priority: .utility) { _ = oldIndexer; oldStore.close() } }
            self.supportsImages = engine.supportsImages
            self.audioSupported = engine.supportsAudio
            self.engineDim = engine.dim
            // DECIDED HERE, before the store is ready and before anything can write it: the launch
            // pass that follows wipes an index found obsolete, and stamps whatever it runs on.
            if let indexer = self.indexer {
                vectorSpaceDiffers = await Self.vectorSpaceDiffers(
                    store: store, engine: engine, indexer: indexer, fingerprint: fingerprint,
                    legacyFingerprint: legacyFingerprint, variant: modelVariant.rawValue,
                    settings: effectiveSettings())
            }
            refreshIndexStats(store)
            // READ THE VECTORS AHEAD, as the last part of the launch bar. See
            // VectorStore.prefetchVectorFile: the first search otherwise pays for faulting in the
            // rows it touches (877 ms against 143 ms measured on a 10 GB file, which reads in 1.45 s).
            // Bounded by `warmBudget` and skipped where the file would not stay cached, so this can
            // lengthen a launch by a few seconds at most and never on a small Mac.
            if warmPlanned, Self.shouldPrefetchVectors(bytes: store.vectorFileBytes) {
                warmingIndex = true
                let deadline = Date().addingTimeInterval(Self.warmBudget)
                let tWarm = Date()
                let report: @Sendable (Double) -> Void = { [weak self] f in
                    Task { @MainActor in self?.noteWarmFrac(f) }
                }
                let finished = await Task.detached(priority: .userInitiated) {
                    store.prefetchVectorFile(until: deadline, progress: report)
                }.value
                omniPerfLog(String(format: "launch vectors read %.0fms finished=%@",
                                   -tWarm.timeIntervalSinceNow * 1000, finished ? "yes" : "no"))
                if !finished {
                    // What was read is cached; re-reading it is fast, so just start over quietly.
                    Task.detached(priority: .utility) {
                        _ = store.prefetchVectorFile(until: .distantFuture) { _ in }
                    }
                }
                warmingIndex = false
            }
            // Warm the text-query Metal kernels + the compiled query graph + the GPU reduce/base-fold
            // in the BACKGROUND, and go .ready immediately - do NOT await it.
            //
            // WHERE THE TIME ACTUALLY GOES, measured on this box (omni-verify warmbench, 4.5M rows):
            // the Metal compile is 4 ms - the kernels ship precompiled in default.metallib, so all a
            // process does is build pipeline states. (On a Mac whose Metal cache has seen them. MLX
            // builds its indexing, sort and elementwise kernels from source at first use, and with
            // that cache empty the scan's cost 0.6 s: VectorStore.warmScan.)
            // The base fold is 621 ms with the bf16 sidecar
            // cold and 17 ms once the OS page cache holds it, i.e. it is 6.9 GB of file-backed pages
            // being faulted in, not GPU work. That is why it is per-launch and why it hurts a small
            // Mac: 6.9 GB does not stay cached next to a 1.9 GB model on 8-16 GB, so the fault is
            // paid again and again. Gating .ready behind it made launch look hung on an M2
            // (regressed in 0.3.8). So .ready does not wait for this warm-up, on any machine, high-
            // or low-end alike. The first user query still lands on warm kernels:
            // warmText grabs the serialized GPU gate within milliseconds of launch - long before a human
            // can click into the search box and submit a query - so a query fired during startup queues
            // behind the in-flight warm and runs on the now-compiled kernels instead of cold-compiling.
            // markActive: false: warm the reduce + base fold without faking a search-active window.
            let warm = Task.detached(priority: .userInitiated) {
                // Neural Engine mode warms its own query length (setComputeUnit); the GPU's text
                // kernels are not warmed for a GPU it does not use.
                if !OmniCompute.offGPU { engine.warmText() }
                omniPerfLog("launch warm-text")
                // An index with nothing in it yet has nothing to warm on: the store then makes this
                // search behind its first rows, so a new index's first search is not the one that
                // builds the scan's kernels.
                if !store.warmScan() { store.warmScanOnFirstRows() }
                omniPerfLog("launch warm-search")
                // Filename channel: derived from paths already in the store, so it needs no
                // re-index. Built here, off the main actor and off the store's serial queue, and
                // skipped entirely when already current. Search works without it; it just cannot
                // answer a filename until this returns.
                await MainActor.run { [weak self] in self?.refreshFilenameIndex(store) }
            }
            self.phase = .ready
            indexRetryDelay = 2
            indexRecoveryTried = false
            omniPerfLog("launch ready")
            removeUpgradedModel(loaded: dir)
            // Deletes held by this switch's hold, or a move's: for a paused folder nothing else
            // comes back for them, and the file stayed searchable until the next Resume.
            flushHeldRemovals()
            startQueuedRemovals()
            // A tower switched on after this load read them. The toggle's own reload can finish
            // first, and this install then replaced its engine with one that has no such tower.
            if enabledKindTowers != towers { Task { await self.reconcileTowers() } }
            // A folder renamed or moved while Omni was closed. No pass of its own: the launch pass
            // below covers the new path, while the old rows are still there to reuse.
            followMovedFolders(kick: false)
            finishOwedRemovals(store)
            startClipboard()
            startScreenshots()
            restartWatcher()
            // Off the main thread: it lists the shared temporary directory, which measured 2.7 s of
            // main-thread block at 50k entries - the stall every launch showed right after ready.
            // It skips this session's own export folder, so running alongside the session is safe.
            Task.detached(priority: .utility) { PhotoLibrary.cleanExportScratch(); ShotActions.cleanScratch() }
            startPhotoLibraryObserver()
            // Reclaim space left by a previously-emptied or heavily-pruned index. compact()
            // self-skips unless a large fraction of the file is free, so a healthy index is
            // untouched; a mostly-empty one compacts fast (cost scales with live data).
            Task.detached {
                // Two different reclaims. compact() handles the ordinary case (a pruned index with
                // free pages). reclaimAfterCoverageMigration handles the one the free-page gate
                // cannot see: migrating off the duplicate vectors rewrites rows shorter without
                // freeing a single page, so it is owed a repack that no ratio would ever trigger.
                var freed = store.removeLegacyFiles()
                freed += store.reclaimAfterCoverageMigration()
                // The launch check may have declined (not enough disk at the time), or the waste
                // may cross the line during a long session - a reconcile clears blobs for hours.
                freed += store.reclaimHollowDatabase()
                freed += store.compact(minFreeRatio: 0.5)
                if freed > 0 { await MainActor.run { self.refreshIndexStats(store) } }
            }
            // Indexing is invisible to the user: kick a background pass on every launch so the
            // index catches up (finishes an interrupted crawl, picks up files added while the
            // app was closed, rebuilds after a model switch) and stays current. It is
            // incremental - already-embedded, unchanged files are skipped by mtime, so a
            // complete index just does a quick crawl and stops. The flow is: add folders, search.
            // Deferred behind the warm-up so the cold compile + first base-fold never contends with the
            // launch index pass for the GPU - that contention is what made the pre-0.3.8 fire-and-forget
            // warm slow and could leave the first query cold. On a fast GPU the warm-up finishes in ~1s,
            // so this is effectively immediate; on a slow GPU indexing (invisible background work) simply
            // starts a few seconds later, which is strictly better than racing the compile.
            Task {
                await warm.value
                await self.measureResidentMemory()
                // Attach (or build once) the image tagger BEFORE the launch pass, so a first
                // index tags images on the way in. Cache hit = milliseconds; the one-time build
                // just delays the invisible background pass, never readiness.
                await self.ensureTagger()
                if self.canIndex { self.startIndexing() }
            }
        } catch {
            if self.dbPath.isEmpty { self.dbPath = (try? Self.indexURL())?.path ?? "" }
            self.storePhase = nil   // a throw from the open skips the line that clears it
            switch error {
            case OmniError.storeUnavailable(let why), OmniError.storeNeedsSpace(let why):
                omniPerfLog("bootstrap index unavailable: \(why)")
                waitForIndex(why)
            case OmniError.storeNewer:
                self.phase = .indexNewer
            case OmniError.store(let why):
                omniPerfLog("bootstrap index refused: \(why)")
                recoverIndex(why)
            default:
                self.phase = .failed("\(error)")
                stopOldPipelineAfterFailedLoad()
            }
        }
    }

    /// The reconcile or tag batch running now. A run let go by abandonStuckUpdateRun finds this moved
    /// on when it finally returns, hands its paths back, and touches nothing else: the flags it would
    /// clear belong to whatever runs by then.
    @ObservationIgnored private var updateRunID: UInt64 = 0

    private func abandonStuckUpdateRun() {
        omniPerfLog("switch stopped waiting for a run stuck reading its paths")
        Self.rootLog.error("index switch: a reconcile is stuck reading its paths; going on without it")
        updateRunID &+= 1
        runsOutstanding -= 1
        fsReconcileInFlight = false
        tagBackfillActive = false
        reconcilingPaths.removeAll()
        reconcilingNames.removeAll()
        reconcileToken &+= 1
        if reconcileShowsProgress { reconcileShowsProgress = false }
    }

    /// A switch that could not load its model. The failure screen is up and Retry loads afresh, so
    /// nothing goes on under it: the old engine kept indexing, and any new pass would have stamped
    /// the new model's name on what the old one embedded (modelPath moves before the load).
    private func stopOldPipelineAfterFailedLoad() {
        guard indexer != nil else { return }
        indexingHolds += 1
        Task {
            indexer?.cancel()
            await waitUntilIndexWorkStops(seconds: 60)
            indexingHolds -= 1
            guard case .failed = phase else { return }   // Retry got there first and owns the pipeline
            watcher?.stop(); watcher = nil
            releaseOpenIndex()
            engine = nil
        }
    }

    /// The embedding code and the dimension. Decode-quality knobs (maxImageDimension,
    /// maxVideoFrames), enabled kinds and index-time thresholds deliberately do NOT belong here -
    /// they change which files are included, not the space, and are reconciled without a wipe.
    ///
    /// THE MODEL IS NOT IN IT ANY MORE. It was named by model.safetensors' size and date, and a
    /// stamp that disagreed flagged the index obsolete - which the launch pass then WIPED and
    /// re-embedded, unasked. A re-download (the merged release weights are a different file of the
    /// same vector space), a copy that does not keep dates, anything that rewrote the file did it:
    /// measured, `touch` on the weights and a relaunch re-embedded a 5,000-file index from zero.
    /// Whether the weights changed is now asked of the weights themselves: see vectorSpaceDiffers.
    private func computeFingerprint(modelDir: URL, dim: Int) -> String {
        [embeddingVersion, "dim\(dim)"].joined(separator: "|")
    }

    /// The stamp every release before the probe wrote, for recognising an index it left unchanged.
    private var legacyFingerprint: String {
        guard !modelPath.isEmpty, engineDim > 0 else { return "" }
        let sf = URL(fileURLWithPath: modelPath).appendingPathComponent("model.safetensors")
        let attrs = try? FileManager.default.attributesOfItem(atPath: sf.path)
        let size = (attrs?[.size] as? Int64) ?? 0
        let mtime = Int((attrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0)
        return [embeddingVersion, "dim\(engineDim)", "model\(size)-\(mtime)"].joined(separator: "|")
    }

    /// Set at bootstrap: the loaded weights do not produce this index's vectors.
    @ObservationIgnored private var vectorSpaceDiffers = false

    /// What the probe text is embedded as. Changing it changes every stored probe's meaning, so it
    /// does not change.
    nonisolated static let vectorSpaceProbeText = "Omni vector space probe: a quiet harbor at dawn, invoices and recipes."
    nonisolated static let vectorSpaceProbeKey = "space_probe"

    nonisolated static func encodeProbe(_ v: [Float]) -> String {
        v.withUnsafeBufferPointer { Data(buffer: $0) }.base64EncodedString()
    }
    nonisolated static func decodeProbe(_ s: String) -> [Float]? {
        guard let d = Data(base64Encoded: s), d.count % 4 == 0, !d.isEmpty else { return nil }
        return d.withUnsafeBytes { Array($0.bindMemory(to: Float.self)) }
    }

    /// Do the loaded weights embed differently from the ones that built this index?
    ///
    /// The index keeps a PROBE: one fixed text embedded by the weights that indexed it, written at
    /// every pass start. Same weights reproduce it (cosine >= 0.999 allows a toolchain's rounding);
    /// other weights do not. An index from before the probe existed is proven instead: unchanged
    /// stamp -> same; otherwise some of its own files are re-embedded and compared with what is
    /// stored (Indexer.sameVectorSpace), and only a clear difference makes it obsolete. Anything
    /// else - same, or nothing conclusive - is adopted: the probe and the new stamp are written,
    /// and nothing is re-embedded. A wipe needs evidence.
    nonisolated static func vectorSpaceDiffers(store: VectorStore, engine: OmniEngine, indexer: Indexer,
                                               fingerprint fp: String, legacyFingerprint legacy: String,
                                               variant: String, settings: IndexSettings) async -> Bool {
        await Task.detached(priority: .userInitiated) { () -> Bool in
            guard store.count > 0, !fp.isEmpty else { return false }
            let probe = engine.vectorSpaceProbe(vectorSpaceProbeText)
            func adopt(_ why: String) -> Bool {
                store.metaSet(vectorSpaceProbeKey, encodeProbe(probe))
                store.metaSet("embedding_version", fp)
                rootLog.info("index adopted for the loaded model: \(why, privacy: .public)")
                omniPerfLog("vector-space adopted: \(why)")
                return false
            }
            if let saved = store.metaGet(vectorSpaceProbeKey).flatMap(decodeProbe) {
                guard saved.count == probe.count else { return false }   // a dim change; refreshIndexStats owns it
                var dot: Float = 0, na: Float = 0, nb: Float = 0
                for i in 0 ..< probe.count { dot += saved[i] * probe[i]; na += saved[i] * saved[i]; nb += probe[i] * probe[i] }
                let cos = dot / max((na * nb).squareRoot(), 1e-12)
                omniPerfLog(String(format: "vector-space probe cosine %.6f", cos))
                if cos >= 0.999 { return false }
                if cos < 0.9 {
                    rootLog.info("loaded weights embed differently (probe cosine \(cos, privacy: .public))")
                    return true
                }
                // MOVED, NOT GONE: one text is not enough to wipe an index on. A toolchain or MLX
                // update can shift numerics by itself (CLAUDE.md), and a probe that drifted to
                // 0.998 would otherwise rebuild every user's index on upgrade. The files decide.
                if indexer.sameVectorSpace(settings: settings) == false {
                    rootLog.info("probe moved (\(cos, privacy: .public)) and the files do not match: index is obsolete")
                    omniPerfLog("vector-space differs: probe moved and re-embedded files do not match")
                    return true
                }
                return adopt(String(format: "probe moved to %.4f but the files still match", cos))
            }
            // No probe: written by a release before it.
            let stamped = store.metaGet("embedding_version")
            if stamped == legacy { return adopt("stamp unchanged") }
            // A different embedding version or dimension is not this question; refreshIndexStats
            // compares those parts of the stamp itself.
            guard let stamped, stamped == fp || stamped.hasPrefix(fp + "|") else { return false }
            switch indexer.sameVectorSpace(settings: settings) {
            case true?: return adopt("re-embedded files match their stored vectors")
            case false?:
                rootLog.info("re-embedded files do not match their stored vectors: index is obsolete")
                omniPerfLog("vector-space differs: re-embedded files do not match")
                return true
            case nil:
                // Nothing conclusive. KEPT: a wipe needs evidence, and "could not compare" is not
                // evidence - it re-embedded a 310k-file index in a test where the model's folder
                // name made the variant label disagree.
                return adopt("nothing conclusive to compare; kept")
            }
        }.value
    }

    /// Recompute the visible index stats. The work (allIndexStats / per-folder counts iterate the
    /// whole in-memory row set - hundreds of thousands of rows on a large index) runs OFF the main
    /// thread; only the small result assignment hops back to the main actor. Doing it on the main
    /// thread is what hung the app during a fast crawl of a large index.
    /// Bring the filename channel up to the store. It was built at launch and never again, so a
    /// file indexed during a session could not be found by its name until the next launch - and
    /// that launch then rebuilt all 2.7M names (~60 s, the channel off throughout). The store
    /// now DIFFS (`LexicalIndex.refreshIncrementally`, ~1.4 s at 2.7M files, a no-op when the
    /// stamp matches). One refresh at a time; a request during one runs exactly one more after it.
    @ObservationIgnored private var filenameRefreshRunning = false
    @ObservationIgnored private var filenameRefreshAgain = false
    @ObservationIgnored private var filenameRefreshedAt = Date.distantPast
    private func refreshFilenameIndex(_ store: VectorStore) {
        if filenameRefreshRunning { filenameRefreshAgain = true; return }
        filenameRefreshRunning = true
        filenameRefreshedAt = Date()
        Task.detached(priority: .utility) { [weak self] in
            store.prepareLexicalIndex()
            await MainActor.run {
                guard let self else { return }
                self.filenameRefreshRunning = false
                // The store open now: the first caller's may have been switched away meanwhile.
                if self.filenameRefreshAgain, let current = self.store { self.filenameRefreshAgain = false; self.refreshFilenameIndex(current) }
            }
        }
    }

    /// File events have waited `fsWaitLimit` behind a full pass or a catch-up: pause it (keeping
    /// its work), reconcile them, resume. A catch-up had no limit at all - a save waited for the
    /// whole first index of a folder added beside it - and the check ran only from progress
    /// callbacks, which one long video or scan holds off; the rate sampler's 0.6 s timer calls it
    /// too. A watcher reconcile as well (a 20,000-file drag-in held a save for 95 s): it re-queues
    /// with the waiting events, and update() takes the files named by events before the ones it
    /// crawls, so the save goes first and the drag-in resumes with what it had stored kept.
    private func enforceEventWaitLimit() {
        let catchUp = !activeRoots.isEmpty && !fsReconcileInFlight && indexState != .indexing
        let reconcile = fsReconcileInFlight && !tagBackfillActive
        // Not while the enrichment finishes a file that a cancel cut short before: begun again it
        // would be cut again, at every pass (Indexer.finishingOneFile; one file, three minutes at most).
        let eventsDue = !pendingFSPaths.isEmpty
            && (fsEventsWaitingSince.map { -$0.timeIntervalSinceNow > fsWaitLimit } ?? false)
            && indexer?.finishingOneFile != true
        let tagsDue = explicitTagsCanRun
            && (explicitRetagSince.map { -$0.timeIntervalSinceNow > Self.explicitRetagWait } ?? false)
        // A request is outstanding only while the indexer is still cancelled. One left set with no
        // cancel behind it - a catch-up that finished just as it landed, a cancel the next run's
        // reset cleared - turned this check off until some full pass happened to end.
        let requested = fsDrainThenResume && indexer?.isCancelled == true
        guard !userPaused, isIndexing || catchUp || reconcile, !requested, !restartAfterPause,
              eventsDue || tagsDue else { return }
        fsDrainThenResume = true
        indexer?.cancel(.pause)
    }

    private func refreshIndexStats(_ store: VectorStore) {
        // A long pass (a first index of a home folder runs for hours) has no completion to hang the
        // filename refresh on, so the stats tick does it at most once a minute while files land.
        // Any long write, not only a full pass: a catch-up of a new folder runs for as long.
        if isIndexWorkInFlight, -filenameRefreshedAt.timeIntervalSinceNow > 60 { refreshFilenameIndex(store) }
        enforceEventWaitLimit()
        // A search in flight is about to queue on the store's serial queue; indexSummary's full row
        // scan in front of it would add tens of ms to that query's tail on a large index. Deferred
        // to the search's end, not dropped: a pass completion has no next tick to catch up on.
        if searching { statsRefreshOwed = true; return }
        let rootPaths = crawlRoots.map(\.path) + photoSources.map(\.key)
        let fp = fingerprint
        let dimReady = engineDim > 0
        Task.detached(priority: .utility) {
            let tStat = omniPerfEnabled ? Date() : nil
            let summary = store.indexSummary(folders: rootPaths)   // one pass + one lock for stats AND per-folder counts
            if let tStat { omniPerfLog(String(format: "stat-tick=%.0fms", -tStat.timeIntervalSinceNow * 1000)) }
            let stats = (fileCount: summary.fileCount, chunkCount: summary.chunkCount, kinds: summary.kinds, exts: summary.exts)
            let folders = summary.folderCounts
            let size = store.sizeBytes()
            let searchMem = store.residentSearchMemory()   // the index's resident share; see followIndexMemory
            let path = store.dbURL.path
            let lastTs = store.metaGet("last_indexed").flatMap { Double($0) }
            let migration = store.storageMigration
            let disk = store.diskUse().entries
            let schema = store.schemaVersion
            let stampedVersion = store.metaGet("embedding_version")
            let storedDim = store.vectorDim   // ACTUAL stored vector dim - ground truth
            let builtVariant = store.metaGet("index_model_variant")
            await MainActor.run {
                // ASSIGNED ONLY WHEN CHANGED, all of them. This runs every 1.5 s while indexing and an
                // @Observable property notifies on every write, so each tick re-rendered the toolbar,
                // the filter menu and the window around the results - usually to show the same
                // numbers - and a search typed during indexing competed with it.
                self.assign(\.indexSchemaVersion, schema)
                self.followIndexMemory(gpu: searchMem.gpu, cpu: searchMem.cpu)
                self.assign(\.indexStoredDim, storedDim)
                self.assign(\.indexModelVariantRaw, builtVariant)
                self.assign(\.indexedFiles, stats.fileCount)
                self.assign(\.indexedChunks, stats.chunkCount)
                self.assign(\.indexedKinds, stats.kinds)
                self.assign(\.indexedExts, stats.exts.sorted())
                // Invalidate any cached embedding-map layout for a folder whose indexed file count
                // changed (its vectors moved), so the next selection refits instead of showing stale.
                for (path, count) in folders where self.folderFileCounts[path] != count {
                    // A Photos source is not a folder: it has no filesystem URL and no folder map.
                    if PhotoLibrary.isPhotoPath(path) { continue }
                    let u = URL(fileURLWithPath: path)
                    self.projectionCache[u] = nil
                    self.projectionCacheOrder.removeAll { $0 == u }
                    // Don't eager-refit a folder whose count keeps changing because it is actively
                    // indexing/reconciling - the fit could never settle (120ms + full scan + GPU PCA
                    // every 1.5s). Mark it stale; it refits once when that folder's pass completes (and
                    // an idle folder still refits immediately).
                    if self.selectedFolderForViz?.path == path, !self.folderProjectionFitting {
                        if self.indexState == .indexing || self.activeRoots.contains(path) {
                            self.folderMapRefitPending = true
                        } else {
                            self.selectFolderForVisualization(self.selectedFolderForViz)
                        }
                    }
                }
                let clipKey = Self.clipboardDirectory.path
                let clipMoved = self.folderFileCounts[clipKey] != folders[clipKey]
                self.assign(\.folderFileCounts, folders)
                if clipMoved { self.recountClipboard() }
                self.link.responder.placesMayHaveMoved()
                self.refreshDeniedRoots()
                self.assign(\.dbPath, path)
                self.assign(\.dbSizeBytes, size)
                self.assignStorageMigration(migration)
                self.assign(\.diskUse, disk)
                if let lastTs { self.assign(\.lastIndexed, Date(timeIntervalSince1970: lastTs)) }
                // Require engineDim > 0: before the engine reports its dimension the fingerprint is
                // "...|dim0|model0-0", which would spuriously flag obsolete and wipe a valid index.
                let hasIndex = dimReady && stats.fileCount > 0
                // A dim mismatch between the loaded model and the stored vectors is AUTHORITATIVE: you
                // cannot search a 768-dim index with a 1024-dim model (store.search returns nothing).
                // This is immune to a stale/wrong meta fingerprint (which had recorded the wrong dim).
                let dimMismatch = hasIndex && storedDim > 0 && storedDim != self.engineDim
                // Only trust the string fingerprint for same-dim changes when its encoded dim agrees
                // with reality - otherwise a stale "dim1024" stamp on a 768 index would wrongly flag a
                // matching model obsolete and wipe the index.
                let stringTrustworthy = stampedVersion?.contains("dim\(self.engineDim)") == true
                // The code and dimension parts of the stamp; the WEIGHTS are vectorSpaceDiffers,
                // decided at bootstrap by what they produce, not by the file's size and date.
                let stringMismatch = hasIndex && stringTrustworthy
                    && !(stampedVersion == fp || stampedVersion?.hasPrefix(fp + "|") == true)
                let spaceMismatch = hasIndex && self.vectorSpaceDiffers
                self.assign(\.indexObsolete, dimMismatch || stringMismatch || spaceMismatch)
            }
        }
    }

    /// Write only a changed value: an @Observable property notifies its readers on every write.
    private func assign<T: Equatable>(_ key: ReferenceWritableKeyPath<AppModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    nonisolated static func indexURL() throws -> URL {
        let fm = FileManager.default
        // User-chosen database folder wins, so the index can live on another volume.
        if let custom = UserDefaults.standard.string(forKey: "omni.dbDir"), !custom.isEmpty {
            let dir = URL(fileURLWithPath: custom)
            // A volume not mounted, a folder not writable just now: nothing is wrong with the index,
            // so the open waits and tries again. As any other error this read as "Omni can't load its
            // model", with a button to go and pick one.
            do { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
            catch {
                throw OmniError.storeUnavailable(String(localized: "The index\u{2019}s folder can\u{2019}t be reached right now.",
                                                        comment: "Shown on the waiting screen at launch when the folder chosen for the index is on a volume that is not mounted or cannot be written"))
            }
            return dir.appendingPathComponent("index.sqlite")
        }
        let base = try fm.url(for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true)
            .appendingPathComponent("Omni", isDirectory: true)
        try fm.createDirectory(at: base, withIntermediateDirectories: true)
        return base.appendingPathComponent("index.sqlite")
    }

    /// MOVE the index to a user-chosen folder, rather than just repointing at it.
    ///
    /// Order matters and is the whole point: check access and space FIRST, copy second, switch the
    /// setting only once every file has landed and verified, and reload last. The previous version
    /// set the preference and re-bootstrapped, so choosing a new folder silently abandoned the
    /// existing index - on this machine 21 GB - and started reindexing millions of files from
    /// scratch, with no way back to the old copy from inside the app.
    ///
    /// The old copy is LEFT IN PLACE. Deleting tens of gigabytes on the user's behalf, immediately
    /// after a move they can still be verifying, is not something to do silently; the caller is
    /// told where it is.
    @discardableResult
    func moveDatabaseDir(to url: URL) async -> String? {
        let src = (try? Self.indexURL())?.deletingLastPathComponent()
            ?? URL(fileURLWithPath: dbPath).deletingLastPathComponent()
        if phase == .repairingIndex {
            return String(localized: "The index is being checked. Try again in a moment.", comment: "Alert text: why the index was not moved to another folder")
        }
        let files = IndexRelocation.files(in: src)
        let payload = IndexRelocation.byteSize(of: files)
        if let refusal = IndexRelocation.refusal(from: src, to: url, payload: payload) { return refusal }

        // Nothing may be reading or writing the store while its files are copied: a half-copied
        // sqlite + mmapped vector sidecar is a corrupt index, not a slow one.
        migratingIndex = true
        defer { migratingIndex = false }
        indexingHolds += 1                   // blocks new passes until the copy is done
        indexer?.cancel()
        // isIndexWorkInFlight, not isIndexing: a watcher reconcile, a tag batch or a folder
        // catch-up never sets indexState, and each writes the store. Still busy after a minute:
        // refuse rather than copy under a live writer.
        await waitUntilIndexWorkStops(seconds: 60)
        if isIndexWorkInFlight {
            indexingHolds -= 1
            return String(localized: "Indexing did not stop in time. Try again in a moment.", comment: "Alert text: why the index was not moved to another folder")
        }
        // THE WINDOW SAYS SO. The phase stayed `.ready` over a nil store: a query spun with nothing
        // to answer it, and a folder listed empty, for as long as the copy took.
        phase = .loadingModel
        releaseOpenIndex()

        let copied: Result<Void, Error> = await Task.detached(priority: .userInitiated) {
            if let ms = Self.testArgument("moveDelayMs") as? String, let n = Int(ms) { usleep(UInt32(n) * 1000) }
            do { try IndexRelocation.copy(from: src, to: url); return .success(()) }
            catch { return .failure(error) }
        }.value

        migratingIndex = false   // the reopen below has its own titles
        indexingHolds -= 1
        switch copied {
        case .failure(let error):
            // The setting was never changed, so reopening puts things back exactly as they were.
            phase = .loadingModel
            await bootstrap()
            return String(localized: "The index couldn\u{2019}t be moved: \(error.localizedDescription)",
                          comment: "Alert text after a failed move of the index; the placeholder is the system's description of the error")
        case .success:
            OmniPrefs.set(url.path, forKey: "omni.dbDir")
            link.reopenAfterIndexMove()   // its folder moved too; see IndexRelocation.companionFolders
            phase = .loadingModel
            await bootstrap()
            return nil
        }
    }

    /// True while the index files are being copied - search, indexing and serving are all down.
    private(set) var migratingIndex = false

    /// Omni's own copies of the old generation, once Omni's own copy of the current one has loaded:
    /// nothing offers them any more. Read off the folders, not remembered from the upgrade, so a quit
    /// between the download and the load does not leave gigabytes behind. Never a folder the user chose
    /// or a Hugging Face cache; the current generation's other size stays, to switch back to.
    private func removeUpgradedModel(loaded: URL) {
        guard modelGeneration == .current,
              ModelDownloader.installDir(for: loadedModel)?.standardizedFileURL.path == loaded.standardizedFileURL.path else { return }
        Task.detached(priority: .utility) {
            for v in ModelVariant.allCases {
                guard let old = ModelDownloader.installDir(for: EmbeddingModel(v, .v5)), FileManager.default.fileExists(atPath: old.path) else { continue }
                do { try FileManager.default.removeItem(at: old) }
                catch { Self.rootLog.error("could not remove the upgraded model at \(old.path, privacy: .public): \(error.localizedDescription, privacy: .public)") }
            }
        }
    }

    // MARK: - Roots

    /// Roots macOS denied Omni access to (TCC). A denied folder enumerates as empty, which the
    /// crawler's error handler hides - previously it just showed "0 files" forever. Detected by a
    /// direct directory read: denial surfaces as NSCocoaErrorDomain 257 (permission).
    var deniedRoots: Set<String> = []
    private var deniedRootsObserver: NSObjectProtocol?
    /// Installed once at bootstrap: the badge's help text sends users to System Settings, so
    /// re-probe when they come back instead of waiting for the next stats refresh.
    func watchActivationForDeniedRoots() {
        guard deniedRootsObserver == nil else { return }
        deniedRootsObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification, object: nil, queue: .main) { _ in
            Task { @MainActor in
                self.refreshDeniedRoots()
                // Coming back from the Finder is when a folder has just been renamed there.
                if self.store != nil { self.followMovedFolders() }
                // ... and when a file was downloaded or had its download removed there.
                CloudStatus.shared.refresh()
            }
        }
    }
    private func refreshDeniedRoots() {
        let candidates = roots.filter { (folderFileCounts[$0.path] ?? 0) == 0 }.map(\.path)
        guard !candidates.isEmpty || !deniedRoots.isEmpty else { return }
        Task.detached(priority: .utility) {
            let denied = Set(candidates.filter(Self.isDeniedFolder))
            // Guarded: this runs on every stats tick, and the sidebar reads it.
            await MainActor.run { if self.deniedRoots != denied { self.deniedRoots = denied } }
        }
    }
    /// Whether macOS refuses to list this folder: its open, or its first read, fails with EPERM or
    /// EACCES (what Foundation reports as NSFileReadNoPermissionError). One buffer of entries at
    /// most and never the whole listing, which `contentsOfDirectory` read every 1.5 s for each
    /// root with no file indexed yet, a large folder on a network share among them.
    private nonisolated static func isDeniedFolder(_ path: String) -> Bool {
        guard let dir = opendir(path) else { return errno == EPERM || errno == EACCES }
        defer { closedir(dir) }
        errno = 0
        return readdir(dir) == nil && (errno == EPERM || errno == EACCES)
    }

    /// AN EMPTY STORED LIST IS A DECISION, NOT AN ABSENCE. This tested `!stored.isEmpty`, so a
    /// user who removed every folder was indistinguishable from one who had never had any, and the
    /// else branch below re-seeded the defaults - they came back on every launch, for good
    /// (issue #21: "I removed the starting folders. I restart, they are back."). Presence of the
    /// KEY is the test; its contents are the answer, empty included.
    ///
    /// NOTHING IS SEEDED ON A FIRST LAUNCH EITHER. Adding Documents, Downloads and Desktop for
    /// someone who has not asked costs three macOS permission prompts before they have seen the
    /// app work, and starts indexing folders they may never want indexed. The sidebar opens empty
    /// with one "Add..." in it, and the user says which folders Omni may read.
    private func loadRoots() {
        // MIGRATION, in the order the keys appeared. `omni.addedFolders` is the source of truth
        // now; before it there was `omni.roots` (the crawl set) and briefly `omni.coveredFolders`
        // beside it. Seeding from both loses nothing for anyone upgrading.
        let d = UserDefaults.standard
        addedFolders = RootSeed.folders(
            stored: d.array(forKey: "omni.addedFolders") as? [String],
            legacyRoots: (d.array(forKey: "omni.roots") as? [String]) ?? [],
            legacyCovered: (d.array(forKey: "omni.coveredFolders") as? [String]) ?? []
        ).map { URL(fileURLWithPath: $0) }
        recomputeRoots()
    }

    /// Has the user given Omni anywhere to look yet? Folders OR a photo library - either one means
    /// the app has work to do and the empty state should stop asking.
    var hasSources: Bool { !addedFolders.isEmpty || !photoSources.isEmpty || clipboardEnabled || screenshotsEnabled }

    private func saveRoots() {
        guard !isIsolatedRun else { return }   // see isIsolatedRun
        OmniPrefs.set(roots.map { $0.path }, forKey: "omni.roots")
    }

    /// ONE STORED LIST, TWO DERIVED ONES. `addedFolders` is what the user actually chose, in the
    /// order they chose it; `roots` (the crawl set) and `coveredFolders` are both COMPUTED from it.
    ///
    /// They used to be two stored lists that had to be kept in agreement, and they did not stay in
    /// agreement: removing a parent dropped it from `roots` and deleted every vector beneath it
    /// while the folders it had covered stayed in the sidebar, now naming nothing indexed. A
    /// derived value cannot desync from its source, which is the only reason that class of bug is
    /// gone rather than patched.
    ///
    /// It also makes promotion free: remove the parent and its children simply become roots again,
    /// because `RootScope.canonical` no longer has a reason to drop them.
    private(set) var addedFolders: [URL] = []

    /// Folders a broader root covers. Indexed - by that root - and scopable, but not crawl roots.
    var coveredFolders: [URL] { addedFolders.filter { u in !roots.contains(u) } }

    /// The user's folders nested by containment, for the sidebar. See `RootScope.tree`.
    var folderTree: [RootScope.Node] { RootScope.tree(addedFolders) }

    /// Is this folder a crawl root, or one a broader root covers? The row reads differently for
    /// each: a root has a pass of its own to report on, a covered folder has none.
    func isCrawlRoot(_ url: URL) -> Bool { roots.contains(url) }

    /// An isolated run must not write the developer's folder list.
    ///
    /// `-omni.dbDir` means the caller brought its own index, and `-omni.roots` seeds the folders
    /// from the ARGUMENT domain - which is read-only and never written back. Persisting was not:
    /// recomputeRoots saved those scratch paths straight into the real `io.hanxiao.omni` domain and
    /// overwrote the real folder list. The same shape as the search-history leak, one key later,
    /// and the same fix: an isolated session reads settings and writes none.
    ///
    /// THE ARGUMENT DOMAIN, NOT THE KEY. This asked whether `omni.dbDir` was SET, and Settings >
    /// Storage writes that exact key to the persistent domain when the user moves their index. So
    /// moving the index turned every session that followed into an "isolated run" permanently:
    /// saveAddedFolders and saveRoots became no-ops, every folder added after that was forgotten
    /// on quit, and the user re-added them at every launch. That is issue #21, and it is why the
    /// reporter's own account pairs "I moved my location for the index" with "adding 30-40 folders
    /// every time you start". A launch argument lands in NSArgumentDomain and a setting does not,
    /// which is the difference the check has to read.
    nonisolated static var isolatedByLaunchArgument: Bool {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        return !((args["omni.dbDir"] as? String)?.isEmpty ?? true)
    }
    private var isIsolatedRun: Bool { Self.isolatedByLaunchArgument }

    /// Whether another process was started on an index of its own (`-omni.dbDir` among its
    /// arguments, read from the kernel). The single-instance guard asks: such a run shares nothing
    /// with this one, and a launch that stood down for it left the Mac with no Omni at all
    /// (2026-11-12: the relaunch after an update quit for a test instance, which then went away).
    /// False when the arguments cannot be read.
    nonisolated static func isIsolatedRun(pid: pid_t) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return false }
        var bytes = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &bytes, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return false }
        let argc = Int(bytes.withUnsafeBytes { $0.loadUnaligned(as: Int32.self) })
        // The executable's path, zero padding, then argc strings; the environment after them is not read.
        var at = MemoryLayout<Int32>.size
        while at < size, bytes[at] != 0 { at += 1 }
        while at < size, bytes[at] == 0 { at += 1 }
        var args: [String] = []
        while at < size, args.count < argc {
            var end = at
            while end < size, bytes[end] != 0 { end += 1 }
            args.append(String(decoding: bytes[at ..< end], as: UTF8.self))
            at = end + 1
        }
        guard let i = args.firstIndex(of: "-omni.dbDir"), i + 1 < args.count else { return false }
        return !args[i + 1].isEmpty
    }
    /// Whether UI state (sidebar folds, history) may be written back: never from a test or an
    /// isolated run, which read the user's state and must not change it.
    static var persistsUIState: Bool { !ephemeralUIState && !isolatedByLaunchArgument }

    private func saveAddedFolders() {
        guard !isIsolatedRun else { return }
        OmniPrefs.set(addedFolders.map { $0.path }, forKey: "omni.addedFolders")
    }

    /// The single place `roots` is derived. Every mutation of `addedFolders` goes through here.
    private func recomputeRoots() {
        addedFolders = dedupeKeepingOrder(resolvedRoots(addedFolders))
        roots = RootScope.canonical(addedFolders)
        IndexedRoots.current = roots.map(\.path)
        saveAddedFolders()
        saveRoots()
        refreshFolderBookmarks()
    }

    private func dedupeKeepingOrder(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        return urls.filter { seen.insert($0.path).inserted }
    }
    /// The root that actually indexes a covered folder, for the row's tooltip.
    func rootCovering(_ url: URL) -> URL? { RootScope.rootCovering(url, in: roots) }
    /// Drop a covered folder from the list. It is not a root, so there is nothing to un-index -
    /// this only forgets the shortcut.
    func removeCoveredFolder(_ url: URL) {
        addedFolders.removeAll { $0 == url }
        recomputeRoots()
        recompileIgnoreForRoots()   // it was an ignore floor (OmniIgnore.kept)
    }

    // MARK: - Serving: what Omni indexes, over the API

    /// THE API IS THE SIDEBAR. Every closure here calls the very method the sidebar button calls -
    /// addRoots, addPhotoSources, setFolderPaused, removeRoot, removePhotoSource - so an
    /// API-managed source is canonicalized, persisted, watched, queued and preempted identically,
    /// and there is no second implementation of "add a folder" to keep in step with the first.
    ///
    /// The sources closures hop to the main actor: the serving layer calls them from a connection's
    /// detached Task, and all of this state is main-actor-isolated. The linked ones do not: a default
    /// search asks every linked Mac, and those answers are read from the link's own thread-safe state
    /// (LinkServed), so a served search never waits for the main thread.
    private func makeSourcesControl() -> SourcesControl {
        // The app's state from the main actor, and the Photos albums that could still be added from
        // the served queue. Listing them asks Photos for every album's count (30 ms measured on one
        // library), and `list_sources` did that ON THE MAIN THREAD: each call held the window for
        // as long. PhotoKit's fetches need no main thread.
        let fetch: @Sendable () async -> SourcesSnapshot = {
            let state = await MainActor.run { AppModel.shared.map { ($0.sourcesSnapshot(), Set($0.photoSources.map(\.id))) } }
            guard let state else { return .empty }
            var snap = state.0
            let added = state.1
            if snap.photosAuthorized {
                snap.albums = await ServedWork.run {
                    PhotoLibrary.albums().filter { !added.contains($0.id) }
                        .map { ServedAlbum(id: $0.id, title: $0.title, count: $0.count, smart: $0.isSmart) }
                }
            }
            return snap
        }
        // What a search and file_status read, at most a second old: the sources and the index's
        // state. No search reads the albums.
        let recent = RecentValue<SourcesSnapshot> { await MainActor.run { AppModel.shared?.sourcesSnapshot() ?? .empty } }
        let linked = link.served
        return SourcesControl(
            snapshot: fetch,
            recentSnapshot: { await recent.get() },
            addFolder: { p in await MainActor.run { AppModel.shared?.apiAddFolder(p) ?? .fail("Omni is not ready") } },
            addAlbum: { a in await MainActor.run { AppModel.shared?.apiAddAlbum(a) ?? .fail("Omni is not ready") } },
            setPaused: { k, on in await MainActor.run { AppModel.shared?.apiSetPaused(k, on) ?? .fail("Omni is not ready") } },
            remove: { k in await MainActor.run { AppModel.shared?.apiRemove(k) ?? .fail("Omni is not ready") } },
            linkedSearch: { q, f, k, macs, explicit in
                await linked.servedSearch(q, filter: f, topK: k, macs: macs, explicit: explicit)
            },
            linkedFetch: { mac, path in await linked.servedFetch(mac, path: path) }
        )
    }

    /// The sources and the index's state. The Photos albums that could be added are not app state:
    /// `list_sources` and the sources routes fill them in off the main actor (makeSourcesControl).
    private func sourcesSnapshot() -> SourcesSnapshot {
        // Named apart from `progress` itself - a local function shadowing the property made the
        // property unreachable from inside it.
        func rootProgress(_ key: String) -> (done: Int, total: Int) {
            guard let rp = progress.perRoot[key] else { return (0, 0) }
            return (rp.done, rp.total)
        }
        let folders = roots.map { url -> ServedSource in
            let p = rootProgress(url.path)
            return ServedSource(key: url.path, kind: "folder", name: url.lastPathComponent,
                                paused: isFolderPaused(path: url.path),
                                indexing: activeRoots.contains(url.path) || (isIndexing && !isFolderPaused(path: url.path)),
                                queued: isFolderQueued(url),
                                indexedFiles: folderFileCounts[url.path] ?? 0,
                                done: p.done, total: p.total)
        }
        let photos = photoSources.map { src -> ServedSource in
            let p = rootProgress(src.key)
            return ServedSource(key: src.key, kind: "photos", name: src.title,
                                paused: isFolderPaused(path: src.key),
                                indexing: activeRoots.contains(src.key) || (isIndexing && !isFolderPaused(path: src.key)),
                                queued: isPhotoSourceQueued(src),
                                indexedFiles: folderFileCounts[src.key] ?? 0,
                                done: p.done, total: p.total)
        }
        var snap = SourcesSnapshot(sources: folders + photos, albums: [],
                                   photosAuthorized: PhotoLibrary.isAuthorized,
                                   indexing: isIndexing || !activeRoots.isEmpty)
        // Paused with no stand-down to lift it: File > Resume Indexing is what continues it.
        snap.paused = userPaused || (indexState == .paused && !indexStandingDown)
        snap.heldBy = fsChangesHeldBy
        snap.waitingChanges = pendingFSPaths.count
        snap.waitingSince = pendingFSPaths.isEmpty ? nil : fsEventsWaitingSince
        snap.waiting = [pendingFSPaths, reconcilingPaths]
        snap.ignore = ignore
        return snap
    }

    private func apiAddFolder(_ raw: String) -> SourceMutation {
        let path = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDir) else {
            return .fail("no such folder: \(path)")
        }
        guard isDir.boolValue else { return .fail("not a folder: \(path)") }
        // Readability is checked HERE rather than left to the crawl: a folder Omni cannot open
        // would be added, persisted, and then sit at zero forever with the reason nowhere visible.
        guard FileManager.default.isReadableFile(atPath: path) else {
            return .fail("Omni cannot read \(path). Grant access under Privacy & Security > Files and Folders.")
        }
        let url = URL(fileURLWithPath: path)
        let canonical = (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path
        // TOO BROAD FOR ONE SOURCE. "/" was accepted, became the only crawl root, swallowed every
        // folder the user had added, and its removal then handed the home folder the job - whose
        // default hidden-name rule dropped a 180,911-file `.openclaw` the user had added by name.
        // An agent wants a folder; these are the disk, its system areas and the whole home.
        if Self.tooBroadToIndex(canonical) {
            return .fail("\(path) is too broad to index as one source: it holds system and app data and the folders already added. Add the folders inside it instead, such as ~/Documents.")
        }
        let coveredBy = RootScope.rootCovering(URL(fileURLWithPath: canonical), in: roots)
        addRoots([url])
        // Kept as the user's folder (it stays when the parent is removed), but it starts nothing:
        // say so, rather than "now indexing <parent>".
        if let parent = coveredBy, parent.path != canonical {
            var m = SourceMutation.ok(parent.path)
            m.note = "\(canonical) is already indexed as part of \(parent.path); nothing new to index"
            return m
        }
        // The key the caller must use afterwards is the CANONICAL one (symlinks resolved, and the
        // folder may have been absorbed by a parent root that was already there).
        let key = roots.first { $0.path == url.path }?.path
            ?? rootKey(for: (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? path)
        guard let key else { return .fail("\(path) is already covered by an indexed parent folder") }
        return .ok(key)
    }

    /// The volume root, the folders that hold every user's or every app's files, and the home
    /// folder itself. Refused over the API only: the sidebar's Add is a person choosing.
    nonisolated static func tooBroadToIndex(_ path: String) -> Bool {
        let p = path.count > 1 && path.hasSuffix("/") ? String(path.dropLast()) : path
        let system: Set<String> = ["/", "/Users", "/Volumes", "/System", "/Library", "/Applications", "/private",
                                   "/usr", "/opt", "/bin", "/sbin", "/etc", "/var", "/tmp", "/cores"]
        return system.contains(p) || p == NSHomeDirectory() || p == "/System/Volumes/Data"
    }

    private func apiAddAlbum(_ id: String) -> SourceMutation {
        guard PhotoLibrary.isAuthorized else {
            return .fail("Omni does not have access to your Photos library. Grant it in the app (sidebar > Add photos), or under Privacy & Security > Photos.")
        }
        let source: PhotoLibrary.Source
        if id == PhotoLibrary.Source.allID {
            source = .all
        } else if let album = PhotoLibrary.albums().first(where: { $0.id == id }) {
            source = PhotoLibrary.Source(id: album.id, title: album.title)
        } else {
            return .fail("no album with id \(id) (list them with GET /v1/sources)")
        }
        addPhotoSources([source])
        // Absorbed by the whole library rather than added? Say so instead of reporting a key the caller
        // will not find in the next listing.
        guard photoSources.contains(where: { $0.id == source.id }) else {
            return .fail("\(source.title) is already covered by \(PhotoLibrary.Source.all.title)")
        }
        return .ok(source.key)
    }

    private func apiSetPaused(_ key: String, _ paused: Bool) -> SourceMutation {
        guard knownSourceKey(key) else { return .fail("no indexed source with key \(key)") }
        setFolderPaused(path: key, paused)
        return .ok(key)
    }

    private func apiRemove(_ key: String) -> SourceMutation {
        guard knownSourceKey(key) else { return .fail("no indexed source with key \(key)") }
        if let src = photoSources.first(where: { $0.key == key }) {
            removePhotoSource(src)
        } else {
            removeRoot(URL(fileURLWithPath: key))
        }
        return .ok(key)
    }

    /// Is this the key of something Omni currently indexes? Guards the mutating calls so a typo
    /// silently does nothing instead of, say, pausing a key nothing owns.
    private func knownSourceKey(_ key: String) -> Bool {
        roots.contains { $0.path == key } || photoSources.contains { $0.key == key }
    }

    // MARK: - Apple Photos sources

    private func loadPhotoSources() {
        guard !Self.ephemeralUIState else { return }   // see ephemeralUIState
        guard let data = UserDefaults.standard.data(forKey: "omni.photoSources"),
              let saved = try? JSONDecoder().decode([PhotoLibrary.Source].self, from: data) else { return }
        photoSources = canonicalizePhotoSources(saved)
    }
    private func savePhotoSources() {
        guard !Self.ephemeralUIState, !Self.isolatedByLaunchArgument else { return }
        OmniPrefs.set(try? JSONEncoder().encode(photoSources), forKey: "omni.photoSources")
    }

    /// The folder rule, for Photos: the whole library contains every album, so selecting it absorbs them
    /// exactly as an ancestor folder absorbs a nested one. Without this an asset in a selected album
    /// would be indexed twice under two keys - correct, but paid for twice on disk.
    private func canonicalizePhotoSources(_ sources: [PhotoLibrary.Source]) -> [PhotoLibrary.Source] {
        var seen = Set<String>()
        let unique = sources.filter { seen.insert($0.id).inserted }
        return unique.contains(where: \.isAll) ? [.all] : unique
    }

    /// Ask for library access if it has not been decided yet. Returns whether Omni can read it.
    @discardableResult
    func ensurePhotoAccess() async -> Bool {
        if PhotoLibrary.isAuthorized { photoAccess = PhotoLibrary.authorization; return true }
        // .notDetermined is the only status a request can move; asking again once denied silently
        // returns the same answer, so the UI sends the user to System Settings instead.
        guard PhotoLibrary.authorization == .notDetermined else {
            photoAccess = PhotoLibrary.authorization
            return false
        }
        let answer = await PhotoLibrary.requestAuthorization()
        // TRUST THE STATUS, NOT THE REPLY. A request made while ANOTHER TCC prompt is already on
        // screen (the folder-access prompts Omni raises at launch) comes straight back `.denied`
        // without the system having asked the user or recorded anything - the live status is still
        // `.notDetermined`, and clicking again works. Reporting that as a refusal sends the user to
        // System Settings to undo a decision nobody made. Observed, not theorised: it is what the
        // first run of this flow did.
        photoAccess = PhotoLibrary.authorization == .notDetermined ? .notDetermined : answer
        return PhotoLibrary.isAuthorized
    }

    /// Are the modalities a Photos library actually contains turned on? A library holds nothing but
    /// images and videos, so with both off, adding a source would index exactly zero assets and
    /// look broken.
    var photoKindsEnabled: Bool { kindEnabled(.image) || kindEnabled(.video) }

    func addPhotoSources(_ sources: [PhotoLibrary.Source]) {
        // Turning them on is what the user just asked for by adding a photo library, and the toggle
        // is only ever moved in the permissive direction here - a modality the user switched off
        // stays off everywhere else, and nothing already indexed is touched.
        if !photoKindsEnabled {
            applyKind(.image, on: true, purge: false)
            applyKind(.video, on: true, purge: false)
        }
        let merged = canonicalizePhotoSources(photoSources + sources)
        let new = merged.filter { m in !photoSources.contains { $0.id == m.id } }
        // Adding the whole library drops the albums it absorbs: their rows are now unreachable from any
        // source, so remove them the same way removePhotoSource would.
        let dropped = photoSources.filter { old in !merged.contains { $0.id == old.id } }
        guard !new.isEmpty || !dropped.isEmpty else { return }
        photoSources = merged
        savePhotoSources()
        for d in dropped { deleteRowsUnder(d.key) }
        startPhotoLibraryObserver()
        indexNewSourcesFirst { self.pendingCatchUpPhotos.append(contentsOf: new) }
    }

    func removePhotoSource(_ source: PhotoLibrary.Source) {
        guard photoSources.contains(where: { $0.id == source.id }) else { return }
        photoSources.removeAll { $0.id == source.id }
        pendingCatchUpPhotos.removeAll { $0.id == source.id }
        if pausedRoots.remove(source.key) != nil {
            OmniPrefs.set(Array(pausedRoots), forKey: "omni.pausedRoots")
        }
        savePhotoSources()
        if photoSources.isEmpty { stopPhotoLibraryObserver() }
        deleteRowsUnder(source.key)
    }

    /// Drop every row under a root key, deferring when a pass is mid-flight - the same contract
    /// removeRoot uses, and for the same reason: deleting now would only race the pass's re-insert.
    private func deleteRowsUnder(_ key: String) {
        guard let store else { return }
        if indexState == .indexing || !activeRoots.isEmpty || fsReconcileInFlight {
            pendingRootRemovals.insert(key)
            Task.detached(priority: .utility) { store.oweRemoval([key]) }
            indexer?.cancel()
            return
        }
        dropFolders([key], store: store, oweFirst: true) {}
    }

    /// Folders whose rows are being deleted now, and the deletes still running with their compaction.
    /// A pass that starts on one of these folders reads its files as unchanged from rows about to
    /// go, and the delete then takes "anything indexed meanwhile": a folder added back while its
    /// delete ran kept no rows at all until the next launch. So what overlaps waits for the delete,
    /// and the benchmark waits for the VACUUM behind it.
    @ObservationIgnored private var folderDropsRunning = Set<String>()
    @ObservationIgnored private var bulkDeletesRunning = 0
    @ObservationIgnored private var passAfterFolderDrop = false
    var bulkDeleteInFlight: Bool { bulkDeletesRunning > 0 }

    private func overlapsFolderDrop(_ path: String) -> Bool {
        folderDropsRunning.contains { RootScope.covers($0, path) || RootScope.covers(path, $0) }
    }

    /// The one way a removed source's rows leave: deleted, shown as gone, compacted, then whatever
    /// the delete held back. `then` runs with nothing of this delete left.
    private func dropFolders(_ folders: [String], store: VectorStore, oweFirst: Bool, then: @escaping @MainActor () -> Void) {
        let keep = roots.map(\.path)
        folderDropsRunning.formUnion(folders)
        bulkDeletesRunning += 1
        Task.detached {
            if oweFirst { store.oweRemoval(folders) }   // VectorStore.owedRemovals; the drop settles it
            for path in folders { Self.dropRemovedFolder(path, keeping: keep, store: store) }
            await MainActor.run { self.folderDropsRunning.subtract(folders) }
            await self.afterBulkDelete(store)
            store.compact()
            await MainActor.run {
                self.bulkDeletesRunning -= 1
                then()
                if self.passAfterFolderDrop { self.passAfterFolderDrop = false; self.startIndexing() }
                self.drainDeferredAfterPass(store)   // a source added back meanwhile
            }
        }
    }

    /// The library changed under us (a photo imported on the iPhone, an edit, a deletion). FSEvents
    /// cannot see any of it - the bytes are inside a package Photos owns - so PhotoKit's own change
    /// notification takes its place. The response is deliberately the SAME as a folder catch-up:
    /// re-enumerate the sources, which is incremental (unchanged assets are skipped on mtime) and
    /// sweeps rows for assets that are gone.
    static let photoLog = Logger(subsystem: "io.hanxiao.omni", category: "photos")

    private func startPhotoLibraryObserver() {
        guard photoObserver == nil, PhotoLibrary.isAuthorized, !photoSources.isEmpty else { return }
        Self.photoLog.info("live library updates on for \(self.photoSources.count, privacy: .public) source(s)")
        let obs = PhotoChangeObserver { [weak self] in
            Task { @MainActor in self?.photoLibraryDidChange() }
        }
        PHPhotoLibrary.shared().register(obs)
        photoObserver = obs
    }
    private func stopPhotoLibraryObserver() {
        guard let obs = photoObserver else { return }
        PHPhotoLibrary.shared().unregisterChangeObserver(obs)
        photoObserver = nil
    }
    private func photoLibraryDidChange() {
        guard !indexWritesBlocked, !indexObsolete, !photoSources.isEmpty else { return }
        // Coalesce: an import or an iCloud sync fires this repeatedly, and each pass would otherwise
        // re-enumerate the whole library. One pass, 5 s after the last change.
        photoChangeDebounce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self, !self.indexWritesBlocked else { return }
                let queued = Set(self.pendingCatchUpPhotos.map(\.id))
                self.pendingCatchUpPhotos.append(contentsOf: self.photoSources.filter { !queued.contains($0.id) })
                self.catchUpPendingRoots()
            }
        }
        photoChangeDebounce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: work)
    }

    private func resolvedRoots(_ roots: [URL]) -> [URL] {
        roots.map { url in
            (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath
                .map { URL(fileURLWithPath: $0) } ?? url
        }
    }

    /// Is this folder waiting for its turn to be crawled? Distinct from `activeRoots`, which means
    /// a pass is running for it: both should read as "working", neither as a count.
    /// What the folder browser should draw beside a row, mirroring the sidebar's pie.
    ///
    /// `.fraction` only where a real one exists - a root has a `perRoot` clock, a SUBFOLDER of one
    /// does not, and inventing a per-subtree percentage would be a made-up number. A subfolder of a
    /// root that is indexing gets the ring with no wedge, which is the same thing the sidebar draws
    /// for a root that is queued or still being counted: work is happening in here, no count yet.
    enum BrowseProgress: Equatable {
        /// This folder's own clock - it is an indexed root.
        case fraction(Double)
        /// The clock of the root whose pass is filling this folder, and that root's path.
        case borrowed(root: String, fraction: Double)
        case indeterminate

        /// What `CloudSyncPie` wants: a wedge, or nil for the ring alone.
        var wedge: Double? {
            switch self {
            case .fraction(let f):       return f
            case .borrowed(_, let f):    return f
            case .indeterminate:         return nil
            }
        }
        var help: String {
            switch self {
            case .fraction(let f):
                return String(localized: "Indexing - \(Int(f * 100))%", comment: "Tooltip of the progress pie beside a folder in the folder browser; the number is a percentage")
            case .borrowed(let r, let f):
                return String(localized: "Indexing \((r as NSString).lastPathComponent) - \(Int(f * 100))%",
                              comment: "Tooltip of the progress pie beside a subfolder in the folder browser; the name of the indexed folder it is in, then a percentage")
            case .indeterminate:
                return String(localized: "Indexing\u{2026}", comment: "Tooltip of the progress ring beside a folder in the folder browser, when no percentage is known")
            }
        }
    }

    /// Root keys with a pass in flight right now. `activeRoots` alone is NOT the answer: it is
    /// empty during a background reconcile, where the only evidence is a `perRoot` clock that has
    /// not reached its total - which is why the browser's live refresh at first never fired on a
    /// folder whose sidebar row was visibly showing a pie. Same rule the sidebar's `isActive` uses.
    /// Folder roots only; a `photos://` key is not a path and can never contain one.
    private var workingRootPaths: [String] {
        var keys = activeRoots
        if isIndexing { keys.formUnion(progress.perRoot.keys) }
        return keys.filter { key in
            guard !key.hasPrefix("photos://") else { return false }
            // FINISHED WINS: a root keeps its key until the whole batch completes.
            if let rp = progress.perRoot[key], rp.total > 0, rp.done >= rp.total { return false }
            return true
        }
    }

    /// Nil when nothing is indexing under `path`, which is the common case and must stay cheap:
    /// this is asked once per visible row.
    func browseProgress(forFolder path: String) -> BrowseProgress? {
        if pausedRoots.contains(path) { return nil }
        if let rp = progress.perRoot[path] {
            if rp.total > 0, rp.done >= rp.total { return nil }
            return rp.total > 0 ? .fraction(rp.fraction) : .indeterminate
        }
        // By path, not `URL(fileURLWithPath:)`: that stats the path, and the browser asks this for
        // every subfolder twice a second.
        if pendingCatchUpRoots.contains(where: { $0.path == path }) { return .indeterminate }
        return nil
    }

    /// False when no folder can have a ring: nothing queued, no root clock short of its total,
    /// nothing active. The same inputs `browseProgress` and `enclosingRootProgress` read, so while
    /// this is false both answer nil for every path and the browser can skip asking.
    var mayHaveBrowseProgress: Bool {
        !pendingCatchUpRoots.isEmpty || !workingRootPaths.isEmpty
            || progress.perRoot.contains { $0.value.total == 0 || $0.value.done < $0.value.total }
    }

    /// The clock of the root whose pass is filling `path` - what a SUBFOLDER's ring shows.
    ///
    /// A subfolder has no clock of its own and one cannot be invented: the index knows how many
    /// files it HAS under a folder, never how many it is going to get, so any per-folder percentage
    /// would be a made-up denominator. What is real, and is the thing actually determining when
    /// that folder stops filling, is the progress of the pass covering it - the same number the
    /// sidebar draws on its root. So a growing subfolder borrows it, and the tooltip says whose it
    /// is rather than implying the folder itself is that far along.
    func enclosingRootProgress(forFolder path: String) -> (root: String, fraction: Double?)? {
        let prefixed = path + "/"
        for root in workingRootPaths where prefixed.hasPrefix(root + "/") {
            guard let rp = progress.perRoot[root], rp.total > 0 else { return (root, nil) }
            return (root, rp.fraction)
        }
        return nil
    }

    /// True while anything at or under `path` is being indexed - the browser polls its listing only
    /// then, so an idle window costs nothing.
    func isIndexingUnder(folder path: String) -> Bool {
        let prefixed = path + "/"
        for root in workingRootPaths {
            if path == root || prefixed.hasPrefix(root + "/") || root.hasPrefix(prefixed) { return true }
        }
        return false
    }

    func isFolderQueued(_ url: URL) -> Bool { pendingCatchUpRoots.contains(url) }
    /// The same question for a Photos source.
    func isPhotoSourceQueued(_ source: PhotoLibrary.Source) -> Bool {
        pendingCatchUpPhotos.contains { $0.id == source.id }
    }

    /// Add one or more roots. Dropping several folders at once (or the file panel returning many)
    /// canonicalizes + persists + rebuilds the FSEvents watcher ONCE for the whole batch, then queues
    /// them for a single serialized catch-up - instead of N watcher rebuilds and N concurrent crawls.
    func addRoots(_ urls: [URL]) {
        let resolved = resolvedRoots(urls)
        let known = Set(addedFolders.map(\.path))
        let new = resolved.filter { !known.contains($0.path) }
        guard !new.isEmpty else { return }
        // Removed during a pass and added back before the pass stopped: its rows are still there and
        // are wanted. Taken off the queue, not deleted and embedded again.
        let back = new.map(\.path).filter { pendingRootRemovals.remove($0) != nil }
        if !back.isEmpty, let store { Task.detached(priority: .utility) { store.settleRemoval(back) } }
        let rootsBefore = Set(roots.map(\.path))
        addedFolders += new
        recomputeRoots()
        restartWatcher()   // once
        // Only the folders that actually became CRAWL roots are queued. A folder a broader root
        // already covers needs no pass of its own - its files are indexed by that root - and
        // queueing it would crawl the same tree twice, which is the thing canonicalization exists
        // to prevent.
        let toCrawl = roots.filter { !rootsBefore.contains($0.path) }
        guard !toCrawl.isEmpty else { return }
        // FSEvents only sees future changes, so pre-existing files would never be indexed without a
        // manual reindex. Queue the new roots and kick the catch-up, which runs ONE pass at a time so
        // we never start concurrent index() calls racing the same Indexer.
        indexNewSourcesFirst { self.pendingCatchUpRoots.append(contentsOf: toCrawl) }
    }

    /// PUT A JUST-ADDED SOURCE AT THE FRONT OF THE QUEUE.
    ///
    /// A catch-up waits for whatever is already running, which is correct and, on a large index,
    /// indistinguishable from a hang: the user drops a folder in and its sidebar row sits at an
    /// indeterminate ring for as long as a 2.6M-file pass takes. Nothing is broken, but nothing
    /// says so either, and "did it even register my folder?" is the reasonable conclusion.
    ///
    /// So a full pass is RE-SCOPED rather than waited on - cancel it and start again with the new
    /// source included. The wave consumer round-robins across every root, so the new one starts
    /// filling its ring within seconds of being added, next to the roots that are still going. The
    /// restart is incremental (already-embedded files are skipped on mtime), so the cost is the
    /// crawl, not the embedding - the same trade setFolderPaused already makes to re-scope a pass.
    ///
    /// The queue is only used when nothing big is running; the restarted pass covers the new source
    /// itself, and queueing it as well would just add a redundant no-op catch-up behind it.
    private func indexNewSourcesFirst(_ queue: () -> Void) {
        if indexState == .indexing {
            restartAfterPause = true
            indexer?.cancel(.pause)
        } else {
            queue()
            catchUpPendingRoots()
        }
    }

    /// Index the roots queued by addRoot, one incremental catch-up pass at a time. Runs only when no
    /// other index pass (full, catch-up, or reconcile) is in flight - the in-flight one's completion
    /// re-invokes this, so passes serialize on the single Indexer. Obsolete index skips it (the pending
    /// full reindex covers the new folders).
    private func catchUpPendingRoots() {
        // !fsReconcileInFlight: a watcher reconcile or a tag-backfill batch owns the Indexer right
        // now (it holds that flag WITHOUT populating activeRoots) - launching index() here would
        // run two embed pipelines on one Indexer and wipe the in-flight one's cancel flag. The
        // reconcile/backfill completion re-enters drainDeferredAfterPass, which calls back here.
        // !isPaperRunning: the paper suite moves process-wide levers (tail rows, chunk cache, the
        // can't-win gate), so a pass starting mid-run would embed the user's files under a
        // benchmark arm. The run's completion resumes indexing, which re-enters here.
        // !ocrRunActive: this path calls indexer.index() DIRECTLY, so the stand-down in
        // startIndexing does not cover it. The pending roots are kept and endOCRRun kicks this
        // again - see the note there.
        if ocrRunActive, !(pendingCatchUpRoots.isEmpty && pendingCatchUpPhotos.isEmpty), omniPerfEnabled {
            omniPerfLog("gpu-standdown catch-up held roots=\(pendingCatchUpRoots.count) (ocr run active)")
        }
        if !(pendingCatchUpRoots.isEmpty && pendingCatchUpPhotos.isEmpty) { armDrainWatchdog() }
        // indexState != .paused: indexing is paused as a whole, and a Photos change arriving then
        // started a catch-up anyway. Resume's pass drains the queue.
        guard !userPaused, !indexWritesBlocked, !isPaperRunning, !indexObsolete, !ocrRunActive, !neuralEngineHoldsText, powerHold == nil,
              indexState != .indexing, indexState != .paused, activeRoots.isEmpty,
              !fsReconcileInFlight,
              let indexer, let store, !(pendingCatchUpRoots.isEmpty && pendingCatchUpPhotos.isEmpty) else { return }
        // Not a paused folder: resuming it starts a pass, which covers it.
        // A source whose delete is still running stays queued; that delete's end comes back here.
        let batch = pendingCatchUpRoots.filter { roots.contains($0) && !pausedRoots.contains($0.path) && !overlapsFolderDrop($0.path) }
        pendingCatchUpRoots.removeAll { !(roots.contains($0) && overlapsFolderDrop($0.path)) }
        let photoBatch = pendingCatchUpPhotos.filter { p in
            photoSources.contains { $0.id == p.id } && !pausedRoots.contains(p.key)
        }
        pendingCatchUpPhotos.removeAll()
        guard !batch.isEmpty || !photoBatch.isEmpty else { return }
        let settings = effectiveSettings()
        let keys = batch.map { $0.path } + photoBatch.map(\.key)
        let gen = indexGen
        for k in keys { activeRoots.insert(k); progress.perRoot[k] = RootProgress() }   // drive the pies from 0
        // Throughput in Settings, and the timer that enforces the event wait limit.
        startRateSampler()
        runsOutstanding += 1
        // Cleared here, at the commit, like startIndexing: from this line the pass counts as running
        // (activeRoots), and a removal or a Pause that cancels it before the task below gets a thread
        // must stand. index() clearing it erased those.
        indexer.resetCancelled()
        Task.detached(priority: .utility) {
            var progressClock = 0.0, statsClock = 0.0
            indexer.index(roots: batch, photos: photoBatch, settings: settings, force: false, cancelClearedByCaller: true) { p in
                let now = CFAbsoluteTimeGetCurrent()
                // PUBLISHED AT MOST ~12 TIMES A SECOND, as the full pass publishes (startIndexing).
                // onProgress fires every ten scanned files, and this pass posted a main-actor task
                // for each one: over a folder of unchanged files that is thousands a second, each
                // writing observed state.
                guard p.done || now - progressClock >= 0.08 else { return }
                progressClock = now
                // Time-gate the stats refresh (was every 24 scanned files = dozens of full-store scans/sec
                // on a fast crawl of a large index), matching the main pass's 1.5s cadence.
                let doStats = p.done || now - statsClock >= 1.5
                if doStats { statsClock = now }
                Task { @MainActor in
                    let live = (gen == self.indexGen)   // superseded by a full reindex / model switch?
                    if live {
                        for k in keys { if let rp = p.perRoot[k] { self.progress.perRoot[k] = rp } }
                        // The file in flight, which the folder browser uses to put its ring on the
                        // subfolder being walked. The full pass assigns the whole `IndexProgress`;
                        // this one merges field by field and simply never carried it, so the ring
                        // was dead during exactly the pass that adds a new folder.
                        self.progress.currentPath = p.currentPath
                        if doStats { self.refreshIndexStats(store) }
                    }
                    if p.done {
                        self.runsOutstanding -= 1
                        // Always release this pass's activeRoots keys, even when superseded - else they
                        // leak and catchUpPendingRoots (gated on activeRoots.isEmpty) wedges forever.
                        for k in keys { self.activeRoots.remove(k); self.progress.perRoot[k] = nil }
                        guard live else { return }   // a newer pass owns state/stats now
                        if p.cancelled {
                            // The cancel came from a deferred removal or a queued full pass, and this
                            // pass may have stopped before finishing its roots. Re-queue the survivors
                            // (incremental, so already-embedded files are skipped on the re-run).
                            self.pendingCatchUpRoots.append(contentsOf: batch.filter {
                                self.roots.contains($0) && !self.pausedRoots.contains($0.path)
                            })
                            self.pendingCatchUpPhotos.append(contentsOf: photoBatch.filter { p in
                                self.photoSources.contains { $0.id == p.id }
                            })
                        }
                        // As the full pass does: the filename index learns the new folder's names
                        // (it was refreshed only by a full pass or a reconcile, so files added by a
                        // catch-up could not be found by name until one ran), and the browser gets
                        // one reload after the last write, which its polling can miss.
                        if p.embedded > 0 || !p.cancelled { self.markIndexed(store) }
                        self.requestBrowserReload()
                        self.refreshIndexStats(store)
                        self.refreshSearchAfterBackgroundChange()
                        // Paused to let waiting file events in (enforceEventWaitLimit): those
                        // first. The catch-up resumes from the reconcile's completion.
                        if p.cancelled, self.fsDrainThenResume {
                            self.fsDrainThenResume = false
                            self.drainPendingFSChanges()
                        }
                        self.drainDeferredAfterPass(store)   // removals/restart/catch-ups/FS queued mid-pass
                        self.refitFolderMapIfPending()
                    }
                }
            }
        }
    }
    func removeRoot(_ url: URL) {
        // OUT OF THE USER'S LIST, and `roots` follows. A folder this one was covering becomes a
        // crawl root again all by itself, because RootScope no longer has a reason to drop it -
        // that promotion used to not happen at all, so removing a parent left its children in the
        // sidebar naming files that had just been deleted from the index.
        let rootsBefore = Set(roots.map(\.path))
        addedFolders.removeAll { $0 == url }
        recomputeRoots()
        // Promoted by this removal: under the folder being removed, and a root only now. Their
        // rows are kept (dropRemovedFolder); they get a catch-up pass for what the parent excluded.
        let promoted = roots.filter { !rootsBefore.contains($0.path) && RootScope.covers(url.path, $0.path) }
        if filterFolder == url { filterFolder = nil }
        if pausedRoots.remove(url.path) != nil {
            OmniPrefs.set(Array(pausedRoots), forKey: "omni.pausedRoots")
        }
        saveRoots()
        restartWatcher()
        // A FOLDER FOLLOWED HERE AND REMOVED BEFORE ITS MOVE WAS SETTLED ENDS THE MOVE. Its batch
        // may still be waiting (behind a pass, the user's Pause, an OCR run), and the batch takes a
        // move's new path whatever folder it is in (drainPendingFSChanges: a paused folder's move
        // has to go through). Left queued, it indexed the folder at the path it had just been
        // removed from, under no source: searchable until the next launch swept it. The rows at
        // the old path are a removed folder's now and go with this one's, unless a source holds
        // that path again.
        let ended = folderMoves.filter { $0.new == url.path }
        folderMoves.removeAll { $0.new == url.path }
        let endedKeys = ended.map(\.owedKey)
        let gone = [url.path] + ended.map(\.old).filter { old in !roots.contains { RootScope.covers($0.path, old) } }
        guard let store else { return }
        if indexState == .indexing || !activeRoots.isEmpty || fsReconcileInFlight {
            // A pass is mid-flight with the old root set (full, catch-up, OR fs-reconcile - all
            // re-insert vectors); deleting now just races its re-insertion. Defer the delete and
            // cancel - the pass's completion drops the vectors once it has stopped, then resumes.
            pendingRootRemovals.formUnion(gone)
            // Owed in the index from now, in case the app quits before the pass winds down. The
            // move's own key after it: between the two, a quit finds both and ends the move again.
            Task.detached(priority: .utility) {
                store.oweRemoval(gone)
                if !endedKeys.isEmpty { store.settleRemoval(endedKeys) }
            }
            indexer?.cancel()
        } else {
            // Drop that folder's vectors so removed folders stop appearing in results, then
            // reclaim the disk space those rows held (SQLite keeps freed pages until VACUUM).
            dropFolders(gone, store: store, oweFirst: true) {
                self.requeuePromoted(promoted)
                if !endedKeys.isEmpty { Task.detached(priority: .utility) { store.settleRemoval(endedKeys) } }
            }
        }
    }

    /// What the user sees after a bulk delete (a folder removed, a kind purged): the counts, the
    /// results on screen, the filename index and the browser. For a folder, BEFORE the compaction
    /// that follows: the VACUUM rewrites the whole database on the store queue, and the removed
    /// folder's files stayed on screen and in the counts until it had finished.
    private func afterBulkDelete(_ store: VectorStore) {
        refreshIndexStats(store)
        refreshSearchAfterBackgroundChange()
        refreshFilenameIndex(store)   // its names would hold places in the filename tier
        requestBrowserReload()
    }

    // MARK: - Folders that were renamed or moved (issue #23)

    /// Follow every added folder that is no longer at its path to wherever its bookmark says it
    /// went. Renaming or moving an indexed folder in the Finder used to leave the sidebar pointing
    /// at a path that no longer existed; the only way on was to add the new one, which indexed it
    /// as new, and removing the old one first deleted the vectors that could have been reused.
    ///
    /// Moved to the Trash is not a move: that folder is on its way out, and it stays a missing
    /// folder, exactly as before. A volume that is not mounted is not resolved (`withoutMounting`),
    /// so an unplugged disk is still a missing root whose rows are kept.
    ///
    /// `kick` is false at launch, where the launch pass covers the new root anyway.
    func followMovedFolders(kick: Bool = true) {
        let fm = FileManager.default
        var moves: [(from: URL, to: URL)] = []
        for old in addedFolders where !fm.fileExists(atPath: old.path) {
            guard let mark = folderBookmarks[old.path],
                  let found = Self.resolvedBookmarkPath(mark), found != old.path,
                  !Self.isInTrash(found) else { continue }
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: found, isDirectory: &isDir), isDir.boolValue else { continue }
            moves.append((old, URL(fileURLWithPath: found)))
        }
        for m in moves { relocateFolder(from: m.from, to: m.to, kick: kick) }
    }

    /// One folder, from where it was to where it is now. Its place in the list, its paused state and
    /// a search scoped to it all move with it.
    ///
    /// NOTHING IS RE-EMBEDDED, AND NOTHING IS REWRITTEN IN PLACE. The store keys rows by path and
    /// its path table only ever appends, so the rows are not renamed. Instead both paths go to the
    /// watcher's reconcile as ONE batch, which is exactly the shape of a rename inside a root:
    /// `update()` crawls and indexes the new path first, while the old rows are still there, so
    /// content dedup hands each file the vectors it already has (the substitution a copied file
    /// gets), and only then deletes under the old path, which no root protects any more. What
    /// that costs is reading and hashing the files, not the GPU.
    ///
    /// A catch-up pass for the new root with the old one's delete queued behind it looks the same
    /// and is not: nothing ties the two together, and at launch a watcher replay's reconcile can
    /// finish, and run that delete, before the launch pass has reached the new path. One batch
    /// cannot be split that way - and a cancelled batch deletes nothing (see `update()`) and is
    /// re-queued whole. A paused folder is carried too: the batch reuses what was embedded.
    private func relocateFolder(from old: URL, to new: URL, kick: Bool) {
        guard let i = addedFolders.firstIndex(of: old) else { return }
        Self.rootLog.info("folder moved: \(old.path, privacy: .public) -> \(new.path, privacy: .public)")
        if addedFolders.contains(new) { addedFolders.remove(at: i) } else { addedFolders[i] = new }
        if let mark = folderBookmarks.removeValue(forKey: old.path) { folderBookmarks[new.path] = mark }
        if pausedRoots.remove(old.path) != nil {
            pausedRoots.insert(new.path)
            OmniPrefs.set(Array(pausedRoots), forKey: "omni.pausedRoots")
        }
        let scope = filterFolders.map { f -> URL in
            guard RootScope.covers(old.path, f.path) else { return f }
            return URL(fileURLWithPath: new.path + String(f.path.dropFirst(old.path.count)))
        }
        if scope != filterFolders { filterFolders = scope }
        recomputeRoots()
        restartWatcher()
        let move = FolderMove(old: old.path, new: new.path)
        queueFolderMove(move)
        if let store { Task.detached(priority: .utility) { store.oweRemoval([move.owedKey]) } }
        guard kick else { return }   // launch: drained with the watcher's first batch or after the launch pass
        // A PASS WALKING THE OLD PATH MAKES WAY. What it has not reached is gone from under it, and
        // what it read as missing is what the batch has to reuse: the batch takes the new path, the
        // pass comes back on the new roots.
        if indexState == .indexing || (!activeRoots.isEmpty && !fsReconcileInFlight) {
            fsDrainThenResume = true
            indexer?.cancel(.pause)
        } else if !fsReconcileInFlight {
            drainPendingFSChanges()
        }
    }

    /// A folder followed to its new path, from the moment the list changes until a reconcile has
    /// indexed the new path and only then deleted under the old one: the order that re-embeds nothing
    /// (`relocateFolder`). The removal lane leaves these paths alone (`movedFolderOwns`): it reads
    /// the roots after the move, so the old path was no longer protected and its rows went before
    /// the reconcile could reuse them. Measured, 400 files renamed: work=400 dedup=0, 34,770 tokens.
    ///
    /// DURABLE (`owedKey`): the new list is saved at once, and the old path is in no list after
    /// that, so a quit before the batch ended left its rows searchable for good.
    private struct FolderMove: Equatable {
        let old: String, new: String
        /// In `owed_removals` beside plain folder keys, kept apart by the prefix. NUL because a path
        /// cannot hold one. An older build reads it as a folder with no rows, and settles it.
        var owedKey: String { OwedDelete.moved(old: old, new: new).key }
    }
    @ObservationIgnored private var folderMoves: [FolderMove] = []

    private func queueFolderMove(_ move: FolderMove) {
        if !folderMoves.contains(move) { folderMoves.append(move) }
        pendingFSPaths.formUnion([move.new, move.old])
        // Dated like any event: with no date the wait limit could not see it, and the move waited
        // for the running pass's clean end.
        if fsEventsWaitingSince == nil { fsEventsWaitingSince = Date() }
        armDrainWatchdog()
    }

    /// A path whose rows a move's reconcile still needs: the old path, what is under it, or a folder
    /// above it (renaming a root's parent reports the parent).
    private func movedFolderOwns(_ path: String) -> Bool {
        folderMoves.contains { RootScope.covers($0.old, path) || RootScope.covers(path, $0.old) }
    }

    /// The batch that held these moves finished: the new path is indexed, the old rows gone. Unless
    /// a new folder took the old path meanwhile: then the batch had no gone path to delete under,
    /// and those rows, in no source now, are deleted as a removed folder's are.
    private func settleFolderMoves(in batch: [String], store: VectorStore) {
        guard !folderMoves.isEmpty else { return }
        let done = folderMoves.filter { batch.contains($0.old) || batch.contains($0.new) }
        guard !done.isEmpty else { return }
        folderMoves.removeAll { done.contains($0) }
        let keys = done.map(\.owedKey)
        Task.detached(priority: .utility) { store.settleRemoval(keys) }
        let stranded = done.map(\.old).filter { !batch.contains($0) && rootKey(for: $0) == nil }
        if !stranded.isEmpty { dropFolders(stranded, store: store, oweFirst: true) {} }
    }

    nonisolated static let rootLog = Logger(subsystem: "io.hanxiao.omni", category: "roots")

    nonisolated static func isInTrash(_ path: String) -> Bool {
        path.contains("/.Trash/") || path.hasSuffix("/.Trash") || path.contains("/.Trashes/")
    }

    /// Where a bookmark points now, canonical like every stored root path; nil if it no longer
    /// resolves or its volume is not mounted.
    nonisolated static func resolvedBookmarkPath(_ data: Data) -> String? {
        var stale = false
        guard let url = try? URL(resolvingBookmarkData: data, options: [.withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else { return nil }
        return (try? url.resourceValues(forKeys: [.canonicalPathKey]))?.canonicalPath ?? url.path
    }

    /// Keep one bookmark per added folder, made while the folder is still where the list says it
    /// is. Off the main thread: resolving and creating bookmarks is file-system work, once per
    /// folder, and the list can hold dozens.
    private func refreshFolderBookmarks() {
        let folders = addedFolders.map(\.path)
        let known = folderBookmarks
        let persist = !isIsolatedRun
        Task.detached(priority: .utility) {
            let next = Self.bookmarks(for: folders, known: known)
            await MainActor.run {
                guard self.addedFolders.map(\.path) == folders, next != self.folderBookmarks else { return }
                self.folderBookmarks = next
                if persist { OmniPrefs.set(next, forKey: Self.folderBookmarksKey) }
            }
        }
    }

    /// A folder that is present keeps its bookmark only while the bookmark still resolves to it:
    /// a folder deleted and recreated under the same name is a different folder, and following
    /// the old bookmark would chase the deleted one. A folder that is missing keeps what it had -
    /// that bookmark is how it is found again.
    nonisolated private static func bookmarks(for folders: [String], known: [String: Data]) -> [String: Data] {
        var next: [String: Data] = [:]
        for path in folders {
            guard FileManager.default.fileExists(atPath: path) else {
                if let mark = known[path] { next[path] = mark }
                continue
            }
            if let mark = known[path], resolvedBookmarkPath(mark) == path { next[path] = mark; continue }
            if let mark = try? URL(fileURLWithPath: path).bookmarkData(
                options: [], includingResourceValuesForKeys: nil, relativeTo: nil) {
                next[path] = mark
            }
        }
        return next
    }

    /// The prune owed by a folder policy that changed while a pass was running, once nothing is
    /// indexing: run earlier, it races the pass that is still writing under the old rules.
    private func drainIdleUpkeep(_ store: VectorStore) {
        guard !policyPruneDirs.isEmpty || policyPruneAll || !kindPurgesOwed.isEmpty,
              !indexWritesBlocked, !isPaperRunning, indexState == .idle,
              activeRoots.isEmpty, !fsReconcileInFlight, !restartAfterPause, pendingFSPaths.isEmpty
        else { return }
        if policyPruneAll {
            policyPruneAll = false
            let covered = policyPruneDirs   // everywhere covers them
            policyPruneDirs.removeAll()
            runOwedPrune(store, under: nil, covering: covered)
        } else if !policyPruneDirs.isEmpty {
            let dirs = Array(policyPruneDirs)
            policyPruneDirs.removeAll()
            runOwedPrune(store, under: dirs)
        }
        if !kindPurgesOwed.isEmpty {
            let owed = kindPurgesOwed
            kindPurgesOwed.removeAll()
            // Only a kind still off: switched back on since, its rows are wanted again.
            let off = owed.filter { raw in FileKind(rawValue: raw).map { !kindEnabled($0.governing) } ?? true }
            let keys = owed.map { OwedDelete.kind($0).key }
            Task {
                await Task.detached(priority: .utility) {
                    if !off.isEmpty { store.deleteKinds(Array(off)) }
                    store.settleRemoval(keys)
                }.value
                if !off.isEmpty { self.afterBulkDelete(store) }
            }
        }
    }

    /// Folders that became roots because the root covering them was removed. The delete took their
    /// vectors with it, so they need a pass; queued rather than started, like any other new source.
    /// A removed folder's files out of the index - EXCEPT those under a folder that is still a
    /// root. Removing a parent promotes the folders the user added beneath it, and those keep
    /// their rows: they used to be deleted with everything else and then crawled and embedded again
    /// from nothing, which for a home folder with Documents and Downloads under it is hours of GPU
    /// for files that never changed. The promoted roots still get a catch-up pass
    /// (`requeuePromoted`), which skips every file it already has and picks up only what the
    /// parent's rules had excluded.
    ///
    /// With nothing to keep it is the folder delete it always was. Otherwise the files go through
    /// `deletePaths`, the sliced delete, as the ignore-rule prune does. This also covers "/", which
    /// `deleteUnderFolder` refuses as a whole-index wipe.
    ///
    /// Settles the removal the index was owed (VectorStore.owedRemovals) once the rows are gone.
    nonisolated static func dropRemovedFolder(_ folder: String, keeping roots: [String], store: VectorStore) {
        if let ms = testArgument("dropDelayMs") as? String, let n = Int(ms) { usleep(UInt32(n) * 1000) }
        let keep = roots.filter { $0 != folder && RootScope.covers(folder, $0) }
        // Settled only if it happened: another process holding the lock past the wait left the rows,
        // and settling then kept them searchable for good. Still owed, the next open tries again.
        guard !keep.isEmpty else {
            if store.deleteUnderFolder(folder) { store.settleRemoval([folder]) }
            return
        }
        var drop = Set<String>()
        store.knownFiles().forEach { path, _ in
            if RootScope.covers(folder, path), !keep.contains(where: { RootScope.covers($0, path) }) { drop.insert(path) }
        }
        if store.deletePaths(drop) { store.settleRemoval([folder]) }
    }

    /// Removals a quit, a crash or an update's relaunch cut short (VectorStore.owedRemovals), finished
    /// at open as the removal would have finished them. A key inside a source again (added back
    /// before its delete ran) is that source's and keeps its rows. Not deferred behind a pass as
    /// removeRoot's delete is: no pass crawls what is no source, so there is no re-insert to race.
    private func finishOwedRemovals(_ store: VectorStore) {
        let keep = roots.map(\.path), photos = Set(photoSources.map(\.key))
        let carried = Array(owedBeforeOpen)
        let cover = strayCover
        Task.detached(priority: .utility) {
            await owed()
            // After what was owed: a removal cut short is a delete under way, not a stray.
            if let cover, Self.sweepStrays(store, covered: cover) { await self.afterBulkDelete(store) }
        }
        @Sendable func owed() async {
            if !carried.isEmpty {
                store.oweRemoval(carried)
                await MainActor.run {
                    self.owedBeforeOpen.subtract(carried)
                    OmniPrefs.set(Array(self.owedBeforeOpen), forKey: Self.owedBeforeOpenKey)
                }
            }
            var all = store.owedRemovals
            guard !all.isEmpty else { return }
            // A MOVE TO A FOLDER THAT IS NO SOURCE ANY MORE (removed before the move's batch ran,
            // and the app quit before the removal had settled it: removeRoot) is not replayed: its
            // batch would index the folder where it was removed. Its old rows are a removed
            // folder's, and go below as one.
            var endedKeys: [String] = [], endedOld: [String] = []
            for key in all {
                guard case .moved(let old, let new) = OwedDelete(key: key),
                      !keep.contains(where: { RootScope.covers($0, new) }), !keep.contains(where: { RootScope.covers($0, old) })
                else { continue }
                endedKeys.append(key); endedOld.append(old)
            }
            if !endedKeys.isEmpty {
                omniPerfLog("owed at open: \(endedKeys.count) move(s) to a folder no longer a source, old rows removed")
                store.oweRemoval(endedOld)
                store.settleRemoval(endedKeys)
                all = store.owedRemovals
            }
            let others = all.map(OwedDelete.init(key:)).filter { if case .folder = $0 { return false } else { return true } }
            if !others.isEmpty { await MainActor.run { self.resumeOwedDeletes(others, store: store) } }
            let owed = all.filter { if case .folder = OwedDelete(key: $0) { return true } else { return false } }
            guard !owed.isEmpty else { return }
            let back = owed.filter { k in photos.contains(k) || keep.contains { RootScope.covers($0, k) } }
            store.settleRemoval(back)
            let drop = owed.filter { !back.contains($0) }
            omniPerfLog("owed removals at open: \(drop.count) to finish, \(back.count) added back")
            guard !drop.isEmpty else { return }
            for k in drop { Self.dropRemovedFolder(k, keeping: keep, store: store) }
            await self.afterBulkDelete(store)
            store.compact()
        }
    }

    /// Every folder whose rows are the index's own, in every spelling a stored path can carry: the
    /// user's folders (the paused and the unmounted with them), the clipboard history and the
    /// screenshots whether or not they are in use, and both ends of a move still in flight, whose
    /// old rows the new path is waiting to reuse. nil with no folders at all: a list that could not
    /// be read is no reason to empty the index (VectorStore.strays).
    private var strayCover: [String]? {
        guard !roots.isEmpty else { return nil }
        func real(_ p: String) -> String { realpath(p, nil).map { r in defer { free(r) }; return String(cString: r) } ?? p }
        var all = watcherRootPaths
        for own in [Self.clipboardDirectory.path, Self.screenshotsDirectory.path] { all += [own, real(own)] }
        all += (addedFolders + pendingCatchUpRoots).flatMap { [$0.path, real($0.path)] }
        all += folderMoves.flatMap { [$0.old, $0.new] }
        all += pausedRoots
        return Array(Set(all))
    }

    /// ROWS OUTSIDE EVERY SOURCE LEAVE AT OPEN (issue #34, StrayScan). A symlink inside a folder was
    /// walked at its target, and the target's files indexed under their own paths: under no source,
    /// so no pass ever looked at them again and no sidebar row could remove them, and they were
    /// searched and served for good. The watcher no longer does that; this is for the indexes it
    /// did it to, and for whatever else leaves a row outside the folders. The whole look on 2.7M
    /// files: 0.16 ms at the median, 34 ms the first time after a cold open (`mutbench --crud
    /// strays`). What a removal or a move still owes is left to them.
    nonisolated static func sweepStrays(_ store: VectorStore, covered: [String]) -> Bool {
        let owed = store.owedRemovals.flatMap { key -> [String] in
            switch OwedDelete(key: key) {
            case .folder(let folder): [folder]
            case .moved(let old, let new): [old, new]
            case .prune, .kind: []
            }
        }
        let strays = store.strays(outside: covered + owed)
        guard !strays.isEmpty else { return false }
        omniPerfLog("rows outside every source at open: \(strays.folders.count) folder(s), \(strays.files.count) file(s)")
        rootLog.notice("removing rows outside every source: \(strays.folders.count, privacy: .public) folder(s), \(strays.files.count, privacy: .public) file(s)")
        for folder in strays.folders { store.deleteUnderFolder(folder) }
        if !strays.files.isEmpty { store.deletePaths(Set(strays.files)) }
        return true
    }

    /// The rest of what was owed at open, each as it would have gone on: a move's batch, after the
    /// launch pass, and the prunes and purges at the first idle moment.
    private func resumeOwedDeletes(_ owed: [OwedDelete], store: VectorStore) {
        omniPerfLog("owed at open: \(owed.map(\.key).joined(separator: ", ").replacingOccurrences(of: "\u{0}", with: " -> "))")
        var settled: [String] = []
        for item in owed {
            switch item {
            case .moved(let old, let new):
                // Inside a source again: those rows are that source's. Anything else goes through the
                // batch, whose end also deals with a new folder at the old path (settleFolderMoves).
                if roots.contains(where: { RootScope.covers($0.path, old) }) {
                    settled.append(item.key)
                } else {
                    queueFolderMove(FolderMove(old: old, new: new))
                }
            case .prune(let dir):
                if let dir { policyPruneDirs.insert(dir) } else { policyPruneAll = true }
            case .kind(let k):
                kindPurgesOwed.insert(k)
            case .folder:
                break
            }
        }
        if !settled.isEmpty { Task.detached(priority: .utility) { store.settleRemoval(settled) } }
        drainIdleUpkeep(store)
    }

    private func requeuePromoted(_ promoted: [URL]) {
        guard !promoted.isEmpty else { return }
        indexNewSourcesFirst { self.pendingCatchUpRoots.append(contentsOf: promoted) }
    }

    // MARK: - Search

    /// A query is active if there's typed text, a file subject, OR a standalone tag browse. The tag
    /// dimension counts because search() treats it as a query in its own right (`tag:beard` with no
    /// text lists every match); without it an active, empty tag search read as "no query at all",
    /// which suppressed the spinner and, with a folder selected, handed the pane to the folder map.
    /// Stored for the reason `hasActiveSearch` is: the window's body reads it, and computed from
    /// `query` it re-rendered the window on every keystroke. See `refreshSearchFlags`.
    private(set) var hasQuery = false
    /// Stable resolvedQuery token for a file subject (distinct from any typed text).
    private func fileToken(_ url: URL) -> String { "\u{0000}file:\(url.path)" }

    /// Use a file as the query (any supported modality). `similar` = doc-vs-doc "find similar".
    func setFileQuery(_ url: URL, similar: Bool = false, fromHistory: Bool = false,
                      transient: Bool = false, sourcePath: String? = nil, fromPasteboard: Bool = false) {
        // Both guards clear rather than stamp: a file token published with no fileQuery behind it
        // claims the displayed (empty) results belong to a query that was never adopted, so
        // isResolving compared that token against the still-present typed text, and a later,
        // successful retry of the SAME file settled onto the token already there - read as a
        // refresh, not a new query, so it kept the old selection and recorded no history stop.
        // A shot of the screen history is its path: the search takes the vector the index holds.
        if !FileManager.default.isReadableFile(atPath: url.path), !(ResultPath.isShot(url.path) && ShotActions.exists(url.path)) {
            queryError = FileManager.default.fileExists(atPath: url.path)
                ? String(localized: "\(url.lastPathComponent) can\u{2019}t be read (permission denied).",
                         comment: "Shown in place of results when the file to search by cannot be opened; the placeholder is the file's name")
                : String(localized: "\(url.lastPathComponent) no longer exists.",
                         comment: "Shown in place of results when the file to search by is gone; the placeholder is the file's name")
            fileQuery = nil; rawResults = []; resolvedQuery = ""
            return
        }
        guard let kind = FileExtractor.kind(for: url) else {
            queryError = String(localized: "\(url.lastPathComponent) isn\u{2019}t a searchable file type.",
                                comment: "Shown in place of results when the file to search by is of a kind Omni does not read; the placeholder is the file's name")
            fileQuery = nil; rawResults = []; resolvedQuery = ""
            return
        }
        query = ""; rawQuery = ""        // the text field empties; the chip represents the query
        // A file query searches everywhere this Mac can reach, linked Macs included.
        if linkedScope != nil { linkedScope = nil }
        // Tag qualifiers live ONLY in the query language - with the box emptied they must not
        // silently keep constraining this file's results (a leftover tag:beard filtered a
        // photo's similar-search down to beard-tagged files). The other filter dimensions keep
        // their long-standing carryover: the toolbar can still drive them during a file query.
        if !filterTags.isEmpty || !filterTagsExclude.isEmpty {
            suppressFilterEffects = true
            filterTags = ""; filterTagsExclude = ""
            suppressFilterEffects = false
            // The chip goes with the filter. Left behind, the next typed word wrote it back into the
            // box, and the next parse revived the filter.
            activeQualifiers.removeAll { $0.key == "tag" }
            syncSearchTokens()
        }
        // A query image (a dropped/pasted bitmap under query-images) is ephemeral regardless of how we
        // got here - fresh search, re-search, or a history re-run - so detect it by path. That keeps it
        // out of recents and routes its bookmark toggle to remove-not-demote, consistently.
        let ephemeral = transient || Self.isQueryImage(url)
        fileQuery = FileQuery(url: url, kind: kind, similar: similar, fromHistory: fromHistory,
                              transient: ephemeral, sourcePath: sourcePath, fromPasteboard: fromPasteboard)
        search()
    }

    func clearFileQuery() {
        fileQuery = nil; queryError = nil
        rawResults = []; resolvedQuery = ""; selection = nil; selectedPaths = []; selectionAnchor = nil
        // The other exit from a file query - typing the box empty - refits the map here, and
        // starting the file query is what cancelled the fit in the first place (search() cancels
        // it AFTER selectFolderForVisualization has already emptied folderProjection). Clearing via
        // the chip's X skipped this, so the map came straight back with an empty projection and
        // showed "No files to map" for a fully indexed folder until it was reselected.
        refitFolderVizIfNeeded()
    }

    /// Run a text search programmatically - a dragged or pasted text string. Mirrors a typed query:
    /// drop any file query, parse the string into the semantic query + qualifiers (which also fills
    /// the search box via rawQuery), and search immediately.
    func searchByText(_ text: String) {
        let t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.isEmpty, phase == .ready else { return }
        fileQuery = nil; queryError = nil
        suggestionsAllowed = false        // programmatic, not a keystroke: keep the typeahead closed
        applyParsedQuery(t)               // sets rawQuery (the search box) + filters + semantic query
        search()
    }

    /// Search by an image given as raw bytes - a dragged or pasted bitmap that is NOT a file on disk
    /// (e.g. an image dragged or copied from a browser). Writes it to a uniquely-named temp file with
    /// a friendly name (the file-query chip shows that name) and runs the standard file-query path.
    func searchByImage(data: Data, suggestedExtension ext: String = "png", name: String = "Dropped image", similar: Bool = false) {
        guard phase == .ready else { return }
        guard let base = Self.queryImagesDir else {
            queryError = String(localized: "Couldn\u{2019}t read the dropped image.", comment: "Shown in place of results when a picture dropped or pasted into the window could not be searched by")
            return
        }
        do {
            // Content-addressed: the same image always maps to one dir, so re-searching it dedups and
            // an explicit bookmark of it survives launches. setFileQuery marks it transient (out of
            // recents); sweepUnsavedQueryImages reclaims it next launch unless a bookmark keeps it.
            let dir = base.appendingPathComponent(Self.sha256Hex(data), isDirectory: true)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = dir.appendingPathComponent("\(name).\(ext)")
            if !FileManager.default.fileExists(atPath: url.path) { try data.write(to: url) }
            setFileQuery(url, similar: similar, transient: true, fromPasteboard: pastingFromClipboard)
        } catch {
            queryError = String(localized: "Couldn\u{2019}t read the dropped image.", comment: "Shown in place of results when a picture dropped or pasted into the window could not be searched by")
        }
    }

    /// Search by a shot the index does not hold, or by a part of one.
    func searchByPicture(_ file: ShotDragFile) {
        Task { @MainActor in
            guard let url = await file.ready(), let png = try? Data(contentsOf: url) else {
                queryError = String(localized: "Couldn\u{2019}t read that picture.", comment: "Shown in place of results when a screenshot, or a part of one, could not be searched by")
                return
            }
            searchByImage(data: png, name: url.deletingPathExtension().lastPathComponent, similar: true)
        }
    }

    /// The folders of pictures searched by that no bookmark names.
    private var unsavedQueryImages: [URL] {
        guard let dir = Self.queryImagesDir, let all = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { return [] }
        let kept = Set(searchHistory.compactMap { $0.bookmarked ? $0.filePath : nil }
            .map { (($0 as NSString).deletingLastPathComponent as NSString).lastPathComponent })
        return all.filter { !kept.contains($0.lastPathComponent) }
    }

    /// Durable, content-addressed store for query images. A dropped/pasted image search keeps its
    /// bytes here (under <sha256>/) so re-searching dedups and a bookmark survives launches; anything
    /// not referenced by a bookmark is reclaimed at the next launch by sweepUnsavedQueryImages().
    private static var queryImagesDir: URL? {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: true) else { return nil }
        let dir = base.appendingPathComponent("Omni/query-images", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// True if `url` lives under the query-images store - i.e. it is an ephemeral dropped/pasted image,
    /// not a real file on disk. Does not create the directory.
    static func isQueryImage(_ url: URL) -> Bool {
        guard let base = try? FileManager.default.url(
            for: .applicationSupportDirectory, in: .userDomainMask, appropriateFor: nil, create: false) else { return false }
        return url.path.hasPrefix(base.appendingPathComponent("Omni/query-images").path + "/")
    }

    private static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Search by an NSImage (a dragged/pasted bitmap from a browser or another app). Re-encodes to
    /// PNG (lossless from the decoded bitmap) and runs the image-bytes path.
    func searchByImage(_ image: NSImage) {
        guard let tiff = image.tiffRepresentation, let rep = NSBitmapImageRep(data: tiff),
              let png = rep.representation(using: .png, properties: [:]) else {
            queryError = String(localized: "Couldn\u{2019}t read that image.", comment: "Shown in place of results when a picture dragged or pasted from another app could not be searched by"); return
        }
        searchByImage(data: png)
    }

    /// Anything the index can embed is something to search BY.
    static let searchableFile: (URL) -> Bool = { FileExtractor.kind(for: $0) != nil }

    /// What a drop or a paste onto the SEARCH pane does. The transcription pane has its own
    /// (OCRSession.accept); everything before this point - reading the pasteboard, the flavor
    /// ladder, the promise and download paths - is shared (DropIntake, DropRouter).
    ///
    /// A real FILE beats bitmap bytes because an image file copied in Finder embeds better than a
    /// re-encoded snapshot of it; DropIntake already orders them that way.
    func accept(_ item: DroppedItem) {
        switch item {
        case .file(let url): setFileQuery(url)
        case .imageData(let d, let ext): searchByImage(data: d, suggestedExtension: ext)
        case .image(let img): searchByImage(img)
        case .text(let s): searchByText(s)
        }
    }

    /// Show the embedding map for `url` (or clear it when nil). Pulls per-file vectors off-thread,
    /// then runs ProjectionEngine through the low-priority GPU gate, streaming animation snapshots
    /// into `folderProjection` on the main actor. Cancels any in-flight fit (cancel-on-change) and
    /// reuses a cached final layout instantly. Purely additive: never embeds, scores, or indexes.
    func selectFolderForVisualization(_ url: URL?) {
        projectionTask?.cancel(); projectionTask = nil
        selectedFolderForViz = url
        folderProjection = []; folderMap = nil; folderKNN = []; folderKNNk = 0; folderProjectionFitting = false
        // Announce the emptying on the same signal the view rebuilds its point cloud from. A real
        // folder switch is covered by selectedFolderForViz above, but a refit of the SAME folder
        // (a deferred post-index refit) changes neither the folder nor the
        // generation, so nothing the view watches published and it kept drawing the previous
        // layout's dots over a projection that is now empty: hover and click hit-test against
        // folderProjection and silently did nothing for the length of the fit.
        projectionGeneration &+= 1
        guard let url, let engine, let store else { return }
        // Deliberately does NOT clear the query or filters: sidebar selection must never destroy
        // typed search state (no native sidebar does). The map surfaces via precedence the moment
        // the search is cleared (see showsFolderViz) - which is also what the comment there
        // already promised.
        if let cached = projectionCache[url] {   // instant (LRU touch)
            touchProjection(url); applyProjection(cached); folderProjectionTotal = projectionTotals[url] ?? cached.points.count; return
        }
        folderProjectionFitting = true
        projectionFitID &+= 1
        let fit = projectionFitID
        let folder = url.path
        // The quadratic layout runs on a memory-budgeted LANDMARK sample (mapPointBudget); the rest
        // of the files are placed relative to it in linear, tiled passes, so every file gets a dot
        // up to mapTotalPointCap. Neither bound ever shifts search results (which always use the
        // full index).
        let mapCap = mapPointBudget
        let totalCap = mapTotalPointCap
        let proj = ProjectionEngine(engine: engine)
        let words = engine.tagger   // names the places; without tags the map has none
        // The fit runs on a detached utility worker (off the main actor), bridged through a one-shot
        // AsyncStream so cancelling this @MainActor task terminates the stream and cancels the worker
        // (onTermination) - preserving cancel-on-change. The worker captures only Sendable values
        // (store/proj/folder), never self, so it satisfies Swift 6 strict concurrency.
        // store.vectorsUnderFolder is the read-only data pull (never embeds); proj.project does the
        // gated GPU work and yields only the settled layout.
        projectionTask = Task { [weak self] in
            // Stream carries (layout, total-files-under-folder) so the caption can say "N of M" when the
            // folder was subsampled to the memory budget - total is the pre-sample distinct count.
            let stream = AsyncStream<(ProjectionResult, Int)> { continuation in
                // .userInitiated, not .utility: DispatchQueue.sync runs the block on the CALLING
                // thread, so a utility worker put the entire vectorsUnderFolder pull - and every
                // host-side copy inside project() - on the EFFICIENCY cluster. On this dev box that
                // is invisible; on a 4P+4E MacBook it is most of why the map feels slow, and the
                // user is watching a spinner for it. GPU priority is a separate knob: the fit still
                // runs behind runLowPriorityGPU, so this cannot let the map jump ahead of a search.
                let worker = Task.detached(priority: .userInitiated) {
                    // Settle briefly first: clicking folders back-and-forth cancels this task before the
                    // scan starts, so we don't enqueue an uncancellable full vectorsUnderFolder scan per
                    // click on the shared serial store queue. Short enough to feel instant for a single
                    // click (the scan+PCA itself is ~100-290ms in Release), long enough to coalesce a
                    // machine-gun click-through to just the folder the selection lands on.
                    try? await Task.sleep(for: .milliseconds(120))
                    if Task.isCancelled { continuation.finish(); return }
                    let tPull = Date()
                    // Streaming: the pull returns the landmark rows plus a tile closure, and the
                    // rest of the vectors are fetched one placement tile at a time inside the fit.
                    // Byte-identical rows either way (omni-verify foldermapbench OMNI_MAP_VERIFY=1);
                    // what changes is that the pull no longer holds n*dim floats, and no longer
                    // holds the store lock for one multi-second block that every interactive search
                    // queues behind - measured 1858 ms -> 74 holds of ~6 ms on a 259k-file folder.
                    let data = store.vectorsUnderFolder(folder, cap: totalCap, landmarkCap: mapCap, streaming: true)
                    omniPerfLog(String(format: "map pull=%.0fms n=%d of %d landmarks=%d dim=%d",
                                       -tPull.timeIntervalSinceNow * 1000, data.count, data.total,
                                       data.landmarkCount, data.dim))
                    if Task.isCancelled { continuation.finish(); return }
                    let tFit = Date()
                    var fitted = await proj.project(data)
                    let tMap = Date()
                    if !Task.isCancelled, !fitted.points.isEmpty {
                        fitted.map = FolderMap.make(fitted.points, vectors: data.vectors, dim: data.dim, words: words)
                    }
                    omniPerfLog(String(format: "map fit=%.0fms places=%.0fms pts=%d", tMap.timeIntervalSince(tFit) * 1000,
                                       -tMap.timeIntervalSinceNow * 1000, fitted.points.count))
                    continuation.yield((fitted, data.total))
                    continuation.finish()
                }
                continuation.onTermination = { _ in worker.cancel() }
            }
            var result = ProjectionResult(points: [], knn: [], k: 0)
            var total = 0
            for await (snap, t) in stream { if Task.isCancelled { break }; result = snap; total = t }
            // The fit's own id, not just the folder: a refit of the same folder cancels this one, and
            // its end cleared the flag under the fit now running: no spinner, and a search could no
            // longer cancel it.
            guard let self, self.selectedFolderForViz?.path == folder, self.projectionFitID == fit else { return }
            if !result.points.isEmpty { self.cacheProjection(url, result, total: total); self.applyProjection(result); self.folderProjectionTotal = total }
            self.folderProjectionFitting = false
        }
    }

    /// Publish a finished projection (points + kNN graph) so the view rebuilds.
    private func applyProjection(_ r: ProjectionResult) {
        folderProjection = r.points
        folderMap = r.map
        folderKNN = r.knn
        folderKNNk = r.k
        projectionGeneration &+= 1
    }

    /// Cancel an in-flight folder-map fit so its low-priority GPU work stops competing with search and
    /// indexing. The folder stays selected (and any cached layout is kept), so clearing the query
    /// returns to the map - refitting only if the fit was interrupted before it finished.
    func cancelFolderVizFit() {
        guard folderProjectionFitting else { return }   // nothing running (already cached/done/idle)
        projectionTask?.cancel(); projectionTask = nil
        folderProjectionFitting = false
    }

    /// Re-run the folder map when returning from a search to a still-selected folder whose fit was
    /// cancelled mid-flight (a completed/cached layout is reused instantly inside the call).
    func refitFolderVizIfNeeded() {
        if let url = selectedFolderForViz, folderProjection.isEmpty, !folderProjectionFitting {
            selectFolderForVisualization(url)
        }
    }

    // MARK: - Typing

    /// A key pressed in the search box: parse it into the semantic query and its qualifiers, apply the filters, clear a
    /// file query if real text was typed, and search once the hand rests. The box binds to the RAW typed string.
    func typed(_ typed: String) {
        if !suggestionsAllowed { suggestionsAllowed = true }   // this fires only on real keystrokes (the .searchable set:), so arm the dropdown
        // The field holds the SEMANTIC text; finished filters live beside it as chips. A qualifier
        // becomes a chip only once a space ends it - mid-word, `type:i` has to stay editable text
        // or the chip is made from half a word and cannot be corrected.
        let before = query
        setSemanticText(typed)
        // ONLY when a finished word really is a qualifier. Re-parsing on every space also
        // re-normalises the text, which swallowed the space itself and ran the next word into the
        // last one: "a very long" typed straight through arrived as "averylong".
        if SearchQueryParser.hasFinishedQualifier(typed, previous: before) {
            promoteQualifiers()
            // The parse joins words with one space and drops a trailing one. The space just typed
            // is kept, or the next word runs into the last: "photos type:image " then "beach". Not
            // twice: plain-text mode keeps the box verbatim, its space included.
            if typed.last?.isWhitespace ?? false, let end = query.last, !end.isWhitespace { setSemanticText(query + " ") }
        }
        if !query.isEmpty, fileQuery != nil { fileQuery = nil; queryError = nil }
        // Instant search off: typing still parses filters and pops suggestions, but the search
        // itself waits for Return (.onSubmit) - kinder to low-end GPUs. Clearing the box always
        // runs (its empty-query path clears the stale results); auto-history records only what
        // actually searched (Return records via onSubmit).
        let cleared = typed.trimmingCharacters(in: .whitespaces).isEmpty
        if fileQuery == nil, instantSearchEnabled || cleared {
            keyAt = Date()
            if instantSearchEnabled { embedAhead() }
            scheduleSearch(after: typingPause)
        }
        if instantSearchEnabled { scheduleHistoryRecord() }
    }

    /// How long the hand has to rest before the list changes. It was 180 ms on every Mac, with nothing done meanwhile. The
    /// words are embedded as they come (`embedAhead`), so what is left to wait for is the hand; and a list redrawn at each key
    /// is only worth it on a Mac that has drawn it by the next one: one and a half times what drawing one takes here, measured.
    private var typingPause: Int { Int(min(180, max(60, drawTime * 1_500))) }
    @ObservationIgnored private var drawTime = 0.05
    @ObservationIgnored private var keyAt: Date?

    /// The vector of what is in the box, made while it is still being typed: the search finds it held. One at a time, the newest
    /// words next, so a fast hand or a busy GPU leaves out the words in between rather than queuing them.
    private func embedAhead() {
        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let engine, !q.isEmpty, engine.cachedQueryVector(q) == nil else { aheadOf = nil; return }
        aheadOf = q
        guard !aheadRuns else { return }
        aheadRuns = true
        Task.detached(priority: .userInitiated) { [weak self] in
            while let q = await self?.nextAhead() { _ = engine.embedQuery(q) }
        }
    }
    @ObservationIgnored private var aheadOf: String?
    @ObservationIgnored private var aheadRuns = false
    private func nextAhead() -> String? {
        defer { aheadOf = nil }
        if aheadOf == nil { aheadRuns = false }
        return aheadOf
    }

    /// From here to the end of this turn of the run loop, with SwiftUI's update and the commit in it: what a new list costs.
    private func timeTheDrawing() {
        let from = Date(), key = keyAt
        keyAt = nil
        let end = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 2_000_001) { [weak self] _, _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                let took = -from.timeIntervalSinceNow
                self.drawTime = self.drawTime * 0.8 + min(took, self.drawTime * 2) * 0.2   // one slow picture is not the Mac
                if omniPerfEnabled, let key {
                    omniPerfLog(String(format: "typed-to-drawn %.0fms (drawing %.0f, pause now %d)", -key.timeIntervalSinceNow * 1000, took * 1000, self.typingPause))
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), end, .commonModes)
    }

    /// Auto-record (history mode .auto) only after the query has been settled for 3s, so a search has
    /// to be one the user actually dwelled on - quick type-and-click-through queries aren't stored.
    /// Cancelled on every keystroke, so it only fires once typing stops. (No effect in .onSubmit /
    /// .manual modes, which record on Return / the bookmark button instead.)
    private func scheduleHistoryRecord() {
        historyDebounce?.cancel()
        historyDebounce = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { self?.recordCurrentSearchToHistory() }
        }
    }
    @ObservationIgnored private var historyDebounce: Task<Void, Never>?

    @ObservationIgnored private var projectionFitID = 0
    @ObservationIgnored private var searchDebounce: Task<Void, Never>?
    /// The in-flight search's worker. Cancelled when a newer search starts so a superseded query
    /// (rapid history/folder/typing switching) skips its remaining embed + store scan instead of
    /// running to completion and only having its result dropped. Without this, fast switching on a
    /// slow Mac queues N embeds + N scans and the wanted search waits behind all the stale ones.
    private var searchWorkTask: Task<Void, Never>?

    /// Debounced search: clicking through history items (or any rapid trigger) coalesces to a single
    /// search instead of enqueuing a full `store.search` scan per click on the shared serial store queue.
    /// `background`: the index asked, not the user. Set as the debounce fires and not before: set
    /// earlier, a search the user started inside the debounce read it and counted as a refresh.
    func scheduleSearch(after ms: Int = 180, background: Bool = false) {
        searchDebounce?.cancel()
        searchDebounce = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(ms))
            guard !Task.isCancelled, let self else { return }
            self.backgroundRefreshPending = background
            self.search()
        }
    }

    /// Identity of the result set now on screen: the resolved query PLUS the filters that produced
    /// it. resolvedQuery alone is not that identity - a toolbar filter change replaces every row
    /// while leaving the semantic text untouched, so anything gated on resolvedQuery treats a
    /// wholly new result set as a refresh of the old one. Kept separate from resolvedQuery rather
    /// than folded into it because isResolving compares resolvedQuery against the semantic text and
    /// would spin forever against a different key space.
    private(set) var resultsToken: String = ""

    private func filterSignature() -> String {
        [filterKinds.map(\.rawValue).sorted().joined(separator: ","),
         filterFolder?.path ?? "", filterExt, filterFilename, filterTags, filterTagsExclude,
         filterExtExclude, filterFoldersExclude.map(\.path).joined(separator: ">"),
         filterFolderNames.joined(separator: ">"), filterFolderNamesExclude.joined(separator: ">"),
         dateRange.rawValue, String(sortOrder.hashValue)].joined(separator: "\u{1}")
    }

    /// Inputs duplicate collapsing needs, fetched ONCE per result set off the main actor and
    /// cached here. Both store calls take the store queue, which a bulk index write can hold for
    /// tens of ms; recomputeResults runs on the main actor on every keystroke, every threshold
    /// nudge and every sort change, so it must never touch the store itself.
    @ObservationIgnored private var groupingKeys: [String: (key: String, modified: Double)] = [:]
    @ObservationIgnored private var groupingVectors: [String: [Float]] = [:]
    /// Every copy on this Mac of a content key two or more hits share, as the search's filter allows
    /// (`VectorStore.copies`): an exact stack holds them all, not only the ones in the result pool.
    @ObservationIgnored private var groupingCopies: [String: [(path: String, modified: Double, size: Int)]] = [:]

    /// Load the collapsing inputs for `hits` on a background task, then republish the derived
    /// results. Called after the hits themselves are on screen: grouping is a refinement of a list
    /// the user can already read, never a gate in front of it.
    /// Pooled vectors already fetched, by path. Typing walks overlapping result sets - "beach",
    /// "beach s", "beach su" mostly return the SAME files - so without this every keystroke re-reads
    /// vectors the model already has, on the serial store queue that search itself runs on. Bounded
    /// and cleared wholesale rather than aged: an entry is only stale if the file was re-indexed,
    /// and a search after that re-fetches the paths it actually needs anyway.
    @ObservationIgnored private var vectorCache: [String: [Float]] = [:]
    /// 600 x 768 floats = ~1.8 MB. Sized against what typing actually touches (a query page is at
    /// most `searchTopK` files and successive prefixes overlap heavily), NOT against the index -
    /// this is a keystroke cache, and the app just spent a release making its memory legible.
    private static let vectorCacheLimit = 600

    private func loadGroupingInputs(for hits: [SearchHit], token: String) {
        // A linked Mac's file has no row in this store; copies are only stacked within this Mac.
        let hits = hits.filter { !RemotePath.isRemote($0.path) }
        guard let store, hits.count > 1 else { groupingKeys = [:]; groupingVectors = [:]; groupingCopies = [:]; return }
        let paths = hits.map(\.path)
        let wantNear = groupNearDuplicates
        var scope = currentFilter()
        scope.excludeFolders.append(AppModel.clipboardDirectory.path)
        let filter = scope
        // A file can only group with one of the SAME kind and extension (the clustering's own
        // guards), so a hit whose (kind, ext) bucket has no other member can never be part of a
        // stack and its vector is never read. Exact, not heuristic - it applies the guard earlier -
        // and on a mixed result page it removes most of the fetch.
        var bucket: [String: Int] = [:]
        func key(_ h: SearchHit) -> String { h.kind + "\u{1}" + (h.path as NSString).pathExtension.lowercased() }
        for h in hits { bucket[key(h), default: 0] += 1 }
        let groupable = hits.filter { bucket[key($0), default: 0] > 1 }.map(\.path)
        // Only the paths whose vectors are not already cached reach the store.
        let cached = vectorCache
        let missing = wantNear ? groupable.filter { cached[$0] == nil } : []
        Task { [weak self] in
            let loaded = await Task.detached(priority: .userInitiated) { () -> ([String: (key: String, modified: Double)], [String: [Float]], Double, Double, [String: [(path: String, modified: Double, size: Int)]]) in
                let t0 = DispatchTime.now().uptimeNanoseconds
                let keys = store.contentKeys(paths: paths)
                let t1 = DispatchTime.now().uptimeNanoseconds
                let vecs = missing.isEmpty ? [:] : store.pooledVectors(paths: missing)
                let t2 = DispatchTime.now().uptimeNanoseconds
                // Only a key two hits share can stack; its copies outside the pool are one indexed read.
                var seen: [String: Int] = [:]
                for k in keys.values { seen[k.key, default: 0] += 1 }
                let shared = seen.filter { $0.value > 1 }.map(\.key)
                let copies = shared.isEmpty ? [:] : store.copies(ofContentKeys: shared, filter: filter)
                return (keys, vecs, Double(t1 - t0) / 1e6, Double(t2 - t1) / 1e6, copies)
            }.value
            if omniMemLogEnabled {
                FileHandle.standardError.write(Data(String(format: "[group] paths=%d missing=%d keys=%.1fms vectors=%.1fms\n",
                                                          paths.count, missing.count, loaded.2, loaded.3).utf8))
            }
            await MainActor.run {
                guard let self, self.resultsToken == token else { return }   // superseded search
                self.groupingKeys = loaded.0
                self.groupingCopies = loaded.4
                self.vectorCache.merge(loaded.1) { _, new in new }
                // Over the cap, keep exactly the current page rather than dropping everything:
                // wholesale clearing throws away the vectors the very next keystroke needs.
                if self.vectorCache.count > Self.vectorCacheLimit {
                    let keep = Set(paths)
                    self.vectorCache = self.vectorCache.filter { keep.contains($0.key) }
                }
                self.groupingVectors = wantNear
                    ? Dictionary(uniqueKeysWithValues: paths.compactMap { p in self.vectorCache[p].map { (p, $0) } })
                    : [:]
                self.recomputeResults()
            }
        }
    }

    /// Search-completion bookkeeping shared by the text and file-query paths. A genuinely NEW
    /// query starts clean - the selection clears so the list reads top-down from the best hit -
    /// while a refresh of the SAME query (live re-runs while indexing) keeps the selection if
    /// its row survived, so a watcher tick never yanks the user's focus.
    private func applyResults(_ hits: [SearchHit], resolved: String) {
        var hits = hits
        if let own = clipboardSelfPath(resolved: resolved) { hits.removeAll { $0.path == own } }
        // This Mac's half, kept apart so linked Macs' replies can be merged in as they land.
        localHits = hits
        localLanded = true
        hits = withPassages(combinedHits(), resolved: resolved)
        let isNewQuery = resolvedQuery != resolved
        if isNewQuery, showWeakMatches { showWeakMatches = false }   // a new query folds its weaker matches
        if omniPerfEnabled {
            omniPerfLog(String(format: "results n=%d was=%d new=%@ view=%@ sidebar=%@ local=%d since-search=%.1fms",
                               hits.count, rawResults.count, isNewQuery ? "true" : "false", viewMode.rawValue,
                               sidebarShown ? "true" : "false", localHits.count, -searchStartedAt.timeIntervalSinceNow * 1000))
        }
        // A live refresh that found exactly what is on screen changes nothing; see recomputeResults.
        if rawResults != hits { timeTheDrawing(); rawResults = hits }
        if resolvedQuery != resolved { resolvedQuery = resolved }
        let token = resolved + "\u{1}" + filterSignature()
        if resultsToken != token { resultsToken = token }
        loadGroupingInputs(for: hits, token: resultsToken)
        enqueueRetagCandidates(hits)
        fillPassages(hits, resolved: resolved)
        if isNewQuery {
            // Guarded: clearing an already-empty selection still notifies, and the menu bar reads it.
            if selection != nil { selection = nil }
            if !selectedPaths.isEmpty { selectedPaths = [] }
            if selectionAnchor != nil { selectionAnchor = nil }
        } else {
            // A live refresh of the same query keeps the selection, minus any rows that vanished.
            // Tested against `results`, the collection the list actually renders, not the raw store
            // output: `results` drops every hit under minScore, so with a relevance threshold set a
            // path can be in `hits` and absent from the list. rawResults' didSet has already
            // recomputed `results` above, so it is current here.
            if let sel = selection, !results.contains(where: { $0.path == sel }) { selection = nil }
            let live = Set(results.map { $0.path })
            if !selectedPaths.isSubset(of: live) { selectedPaths.formIntersection(live) }
            if let a = selectionAnchor, !live.contains(a) { selectionAnchor = nil }
        }
        // Back/forward integration. When THIS settling search is the navigated one (its token matches),
        // restore the remembered selection and don't record a stop. Otherwise it's an ordinary/superseding
        // search: drop any stale nav-pending (the navigated search was cancelled before it settled) and
        // record a stop, which branches the forward trail. Matching on searchToken (not a bare flag) is
        // what makes a new search started mid-navigation behave correctly instead of corrupting the trail.
        if let nt = navApplyingToken, nt == searchToken {
            // `results`, not `hits`, for the same reason as above, and so this copy of the rule
            // agrees with the one in applyNavEntry: restoring a stop whose remembered file scores
            // below the threshold used to assign a selection that is not in the rendered list, so
            // no row highlighted, scrollTo was a silent no-op on an id the ForEach does not carry,
            // and Return / Move to Trash then acted on an invisible file.
            if let sel = pendingNavSelection, results.contains(where: { $0.path == sel }) {
                selection = sel; selectedPaths = [sel]; selectionAnchor = sel
            }
            pendingNavSelection = nil
            navApplyingToken = nil
        } else if isNewQuery {
            if navApplyingToken != nil { navApplyingToken = nil; pendingNavSelection = nil }
            captureNavStop()
        }
    }

    /// The engine and store go to Linked Macs too: this Mac answers linked Macs' searches with them,
    /// and its index's space probe decides which linked Macs' scores mix with its own.
    func attachLink(engine: OmniEngine, store: VectorStore) {
        link.startIfItCanNow()   // the index folder may have been unavailable until now
        link.responder.attach(engine: engine, store: store, modelName: "omni-\(modelVariant.rawValue)")
        link.served.embeds { engine.embedQuery($0) }
        link.onPeerReady = { [weak self] _ in
            guard let self, self.hasQuery || self.fileQuery != nil else { return }
            self.search()
        }
        link.onPeerGone = { [weak self] id in
            guard let self, self.linkedScope?.peer == id else { return }
            self.leaveLinkedScope()   // unlinked from the other Mac's side: the scope has nothing left to be
        }
        Task { [link] in
            let probe = await Task.detached(priority: .utility) { LinkResponder.probe(engine) }.value
            link.localSpace = (engine.dim, probe, engine.generation)
            link.localSpaceChanged()
        }
    }

    /// Drop this Mac's folder and Recents scopes without re-running anything; the box follows.
    func clearLocalScopeQuietly() {
        guard !filterFolders.isEmpty || !filterFolderNames.isEmpty || filterRecents else { return }
        suppressFilterEffects = true
        filterFolders = []
        filterFolderNames = []
        filterRecents = false
        suppressFilterEffects = false
        syncBoxFromFilters(reSearch: false)
    }

    /// No results and no resolved query: the browser takes the pane.
    func clearResultsQuietly() {
        if !rawResults.isEmpty { rawResults = [] }
        if !resolvedQuery.isEmpty { resolvedQuery = "" }
    }

    /// Settle a search scoped to a linked Mac on whatever it answered.
    func applyScopedResults() {
        applyResults([], resolved: pendingResolved)
    }

    func search() {
        searchDebounce?.cancel()   // a direct search supersedes any pending debounced one
        searchWorkTask?.cancel()   // and supersedes the previous in-flight search's embed + store scan
        // No store (an index move): the worker just cancelled would have cleared `searching`, and it
        // stayed true, which holds back the stats and the tag batches.
        guard let engine, let store else {
            if searching { searching = false }
            return
        }
        let background = backgroundRefreshPending
        backgroundRefreshPending = false
        yieldRetagToSearch()       // background tag refinement gets fully out of a query's way
        // A real query is taking the GPU: cancel any in-flight folder-map fit so it doesn't compete
        // with the embed/search. The folder stays selected; clearing the query returns to the map.
        if fileQuery != nil || !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            cancelFolderVizFit()
        }
        if queryError != nil { queryError = nil }   // a no-op write still re-renders the window
        var scoped = currentFilter()
        if filterRecents {
            let sig = (fileQuery?.url.path ?? query) + "\u{1}" + filterSignature() + "\u{1}\(recentsLimit)"
            if background, let s = recentsScope, s.sig == sig {
                scoped.recentsPaths = s.paths
            } else if !background {
                let limit = recentsLimit
                Task.detached(priority: .utility) { [weak self] in
                    let paths = store.recentPaths(limit: limit)
                    await MainActor.run { self?.recentsScope = (sig, paths) }
                }
            }
        }
        let filter = scoped
        searchToken += 1
        let token = searchToken
        searchStartedAt = Date()
        resetRemote()

        // File-as-query: embed the file off-thread (high priority inside the engine), then search.
        if let fq = fileQuery {
            searching = true
            let url = fq.url, similar = fq.similar, maxImg = maxImageDimension, maxVid = maxVideoFrames
            // A FILE USED AS THE QUERY IS NEVER ITS OWN ANSWER. Find similar on an indexed file
            // searches with that file's own stored vector, so it returns at cosine 1.0 - a row that
            // tells the user what they just right-clicked, in the one slot the best other match
            // should occupy. Both paths that can name an indexed file supply it (the menu action
            // and a history replay), so the two can no longer disagree about whether it appears.
            let selfPaths = Set([fq.sourcePath, url.path].compactMap { $0 })
            // Re-embed cache: a re-run file query (history click, same file re-picked) otherwise
            // decodes + embeds the file again - up to seconds for a video/PDF. Keyed on mtime so an
            // edited file re-embeds. The stored-vector path (`similar` on an indexed file) is already
            // instant and stays uncached.
            let mtime = (try? url.resourceValues(forKeys: [.contentModificationDateKey]))?
                .contentModificationDate?.timeIntervalSince1970 ?? 0
            let cacheKey = "\(url.path)|\(mtime)|\(similar)|\(maxImg)|\(maxVid)"
            let cachedVec = fileQueryEmbedCache[cacheKey]
            searchWorkTask = Task.detached(priority: .userInitiated) {
                if Task.isCancelled { return }
                // "Find similar" on an indexed file (every search result is one) reuses its STORED
                // vector - the exact indexed representation - so it always finds the file itself and
                // cannot diverge from how the indexer parsed it. Falls back to re-embedding (with the
                // index-matching extractor) for an external, not-yet-indexed file.
                let tVec = DispatchTime.now().uptimeNanoseconds
                let stored = similar ? store.fileVector(url.path) : nil
                if omniMemLogEnabled, similar {
                    FileHandle.standardError.write(Data(String(format: "[similar] fileVector=%.1fms hit=%@\n",
                        Double(DispatchTime.now().uptimeNanoseconds - tVec) / 1e6,
                        stored == nil ? "miss" : "stored").utf8))
                }
                // A shot the index holds no vector of: its frame, written out.
                let file = stored == nil && cachedVec == nil && ResultPath.isShot(url.path) ? ShotActions.file(url.path) ?? url : url
                let vec = stored ?? cachedVec
                    ?? engine.embedFileQuery(file, asDocument: similar, maxImageDimension: maxImg, maxVideoFrames: maxVid)
                if Task.isCancelled { return }   // superseded while embedding: don't run the store scan
                // Run the vector search OFF the main actor (matches the text path); doing it inside
                // MainActor.run stalled the UI per file query, especially on a large index.
                let tScan = DispatchTime.now().uptimeNanoseconds
                let hits = vec.map { h in
                    store.search(h, filter: filter, topK: Self.searchTopK)
                        .filter { !selfPaths.contains($0.path) }
                }
                if omniMemLogEnabled, similar {
                    FileHandle.standardError.write(Data(String(format: "[similar] storeSearch=%.1fms hits=%d\n",
                        Double(DispatchTime.now().uptimeNanoseconds - tScan) / 1e6, hits?.count ?? -1).utf8))
                }
                await MainActor.run {
                    guard token == self.searchToken else { return }
                    self.searching = false
                    // Arm the GPU buffer-cache trim after this search's GPU work. The MLX cache
                    // fills from search (the file embed + the store matmul), and was previously
                    // armed ONLY by an indexing pass - so a search-only session (the steady state
                    // once the index is built) never reclaimed it and the footprint sat at the
                    // cache limit (up to half the memory budget) all session. On a low-RAM Mac that
                    // is real memory pressure. It now reclaims ~OMNI_IDLE_TRIM s after the user stops.
                    self.engine?.indexingIdle()
                    guard let vec, let hits else {
                        let recording = FileExtractor.kind(forExtension: url.pathExtension) == .audio
                        if recording { self.downloadAudioPart() }
                        self.queryError = recording && self.audioDownload.running
                            ? String(localized: "Omni is downloading its audio part. Try again when it is here.",
                                     comment: "Shown in place of results when a recording is searched by before the part of the model that hears has been downloaded")
                            : String(localized: "Couldn\u{2019}t read \(url.lastPathComponent) as a query.",
                                     comment: "Shown in place of results when the file to search by could not be read; the placeholder is the file's name")
                        self.rawResults = []; self.resolvedQuery = self.fileToken(url)
                        return
                    }
                    if stored == nil { self.cacheFileQueryVector(cacheKey, vec) }
                    self.lastQueryVector = vec
                    // Linked Macs with this Mac's model search with the same vector; the others embed
                    // the picture themselves.
                    self.fanOutRemote(text: nil, file: fq, vector: vec, filter: filter, token: token)
                    self.applyResults(hits, resolved: self.fileToken(url))
                    // Re-running from history must not reorder it; a transient temp-file image must
                    // not enter History at all (its UUID path never dedups and soon dangles).
                    if !fq.fromHistory && !fq.transient { self.recordFileQueryToHistory(fq) }
                }
            }
            return
        }

        let q = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !q.isEmpty else {
            // A standalone tag filter ("tag:beard" with no search text) is the natural way to
            // browse a tag: list every match, newest first, instead of an empty screen.
            if !filterTags.isEmpty || !filterTagsExclude.isEmpty {
                searching = true
                searchWorkTask = Task.detached(priority: .userInitiated) {
                    if Task.isCancelled { return }
                    let hits = store.listMatching(filter: filter, topK: Self.searchTopK)
                    await MainActor.run {
                        guard token == self.searchToken else { return }
                        self.applyResults(hits, resolved: self.rawQuery)
                        self.searching = false
                    }
                }
                return
            }
            rawResults = []; resolvedQuery = ""; searching = false
            refitFolderVizIfNeeded()   // empty box + a folder still selected -> back to its map
            return
        }
        searching = true
        // Scoped to a linked Mac: nothing to search here; its reply is the whole result set.
        if linkedScope != nil {
            pendingResolved = q
            localHits = []; localLanded = true
            fanOutRemote(text: q, vector: engine.cachedQueryVector(q), filter: filter, token: token)
            if remoteInFlight.isEmpty { searching = false; applyScopedResults() }   // that Mac is offline
            return
        }
        // Linked Macs search in parallel with this one, each on its own index and GPU; one in the
        // same space gets the vector too when this Mac already holds it.
        let cached = engine.cachedQueryVector(q)
        fanOutRemote(text: q, vector: cached, filter: filter, token: token)
        // Cached query vector: skip the GPU embed entirely (instant, and no contention with indexing).
        if let cached {
            searchWorkTask = Task.detached(priority: .userInitiated) {
                if Task.isCancelled { return }   // superseded before the scan started: skip it
                let hits = store.search(cached, filter: filter, topK: Self.searchTopK, textQuery: q)
                await MainActor.run {
                    guard token == self.searchToken else { return }
                    self.lastQueryVector = cached
                    self.applyResults(hits, resolved: q)
                    self.searching = false
                    self.engine?.indexingIdle()   // arm the buffer-cache trim (see file-query path)
                }
            }
            return
        }
        let indexingNow = indexState == .indexing || !activeRoots.isEmpty   // snapshot for the perf log
        searchWorkTask = Task.detached(priority: .userInitiated) {
            if Task.isCancelled { return }
            // Sync-fused when available: the store's single eval drives the query forward, the
            // scan, and the reduce in one GPU round-trip; the vector reads back for free after.
            let vec: [Float]
            let hits: [SearchHit]
            let tSearch = omniPerfEnabled ? Date() : nil
            let generation = engine.encoderGeneration
            if let g = engine.queryVectorGraph(q) {
                if let tSearch { omniPerfLog(String(format: "search query-graph %.0fms", -tSearch.timeIntervalSinceNow * 1000)) }
                if Task.isCancelled { return }
                (hits, vec) = store.search(queryGraph: g, filter: filter, topK: Self.searchTopK, textQuery: q)
                engine.rememberQueryVector(q, vec, since: generation)
            } else {
                vec = engine.embedQuery(q)   // high priority: jumps ahead of indexing
                if Task.isCancelled { return }   // superseded while embedding: don't run the store scan
                hits = store.search(vec, filter: filter, topK: Self.searchTopK, textQuery: q)
            }
            if let tSearch { omniPerfLog(String(format: "search total=%.0fms indexing=%@ hits=%d", -tSearch.timeIntervalSinceNow * 1000, indexingNow ? "YES" : "no", hits.count)) }
            await MainActor.run {
                guard token == self.searchToken else { return }
                self.lastQueryVector = vec
                self.applyResults(hits, resolved: q)
                self.searching = false
                self.engine?.indexingIdle()   // arm the buffer-cache trim (see file-query path)
            }
        }
    }

    // MARK: - Indexing

    /// All settings the indexer needs (modalities + perf + thresholds).
    private func effectiveSettings() -> IndexSettings {
        var s = settings
        s.ignore = ignore   // single source of truth for what the crawl excludes
        s.ownDataPaths = Self.ownDataPaths()
        s.ownDataExceptions = [Self.clipboardDirectory.path, Self.screenshotsDirectory.path]
        s.maxImageDimension = maxImageDimension
        s.maxVideoFrames = maxVideoFrames
        s.maxCharsPerChunk = maxTextChunkChars
        s.minImageDimension = minImageDimension
        s.minAudioSeconds = minAudioSeconds
        s.minVideoSeconds = minVideoSeconds
        s.minTextChars = minTextChars
        s.skipDataless = skipDatalessFiles
        s.evictDownloaded = evictDownloadedFiles
        s.readLongDataFiles = readLongDataFiles
        s.imageTags = imageTagsEnabled
        passageRecovery?.setSettings(s)
        return s
    }

    /// Directories that belong to OMNI, which the crawl must never enter, wherever the user has
    /// put them.
    ///
    /// Computed per pass rather than cached: the index folder and the model folder are both
    /// relocatable from Settings, so a value captured at launch would be wrong the moment someone
    /// moved one - which is exactly the case this exists for.
    ///
    /// The model folder is the one that bites. It holds `tokenizer.json`, 16 MB of vocabulary JSON,
    /// which is indexable text: point the model download at anywhere inside an indexed folder and
    /// Omni chunks its own tokenizer into the index and hands it back as results. The index folder
    /// escaped only because `.sqlite`, `.vecs`, `.quant` and `.rows` happen not to be indexable
    /// extensions, which is luck rather than a decision, so it is listed too.
    ///
    /// The whole Application Support folder goes in as well, because everything else Omni writes
    /// lives under it by default - the tag cache, query images, OCR transcripts, the OCR model.
    static func ownDataPaths() -> [String] {
        var out: [String] = []
        if let index = try? indexURL().deletingLastPathComponent() { out.append(index.path) }
        if let model = UserDefaults.standard.string(forKey: "omni.modelDir"), !model.isEmpty {
            out.append(model)
        }
        if let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first {
            out.append(support.appendingPathComponent("Omni").path)
        }
        return out
    }

    // MARK: - Image tagger (open-vocabulary tags from the same model)

    /// Label-cache path: next to the index (follows the custom database folder), one per
    /// vector dim so Nano and Small each get a cache built by their own text tower.
    /// Keyed by the WEIGHTS as well as the width (OmniTagger.modelIdentity): two checkpoints of one
    /// width embed labels differently. Off the main thread - it reads ~1 MB of the model.
    /// And by the LABEL LIST (OmniTagger.labels): a cache's rows line up with the list it was built
    /// from, so a new list is a new cache.
    nonisolated static func tagCacheURL(in dir: URL, dim: Int, modelDir: URL, labels: [String]) throws -> URL {
        guard let id = OmniTagger.modelIdentity(modelDir: modelDir) else {
            throw OmniError.store("model weights unreadable")
        }
        return dir.appendingPathComponent("tags-d\(dim)-\(id)-\(OmniTagger.labelsFingerprint(labels)).cache")
    }
    /// The width-only name of early releases; removed when a cache is built.
    nonisolated static func legacyTagCacheURL(in dir: URL, dim: Int) -> URL {
        dir.appendingPathComponent("tags-d\(dim).cache")
    }

    /// In-flight label-cache build/attach; superseded (cancelled) by any newer ensureTagger call
    /// and by bootstrap, so a stale build can neither re-attach after the user toggled tagging
    /// off nor keep embedding on a torn-down engine across a model/db switch. The generation
    /// counter tells a finished call whether ITS task is still the tracked one (Task itself is
    /// not Equatable), so it never clears a newer call's handle.
    private var taggerSetupTask: Task<OmniTagger?, Never>?
    private var taggerSetupGen: UInt64 = 0

    /// Make the engine's tagger match the toggle. Detach is immediate. Attach loads the label
    /// cache - building it once if missing (~25k gated vocab words through the passage encoder;
    /// seconds on a fast GPU, under a minute on a low-end one, all through the engine's normal
    /// low-priority gate so searches preempt between batches) - seeds the base-rate prior with
    /// procedural neutral images, and only THEN publishes the tagger (an unseeded tagger visible
    /// to an in-flight media flush would store permanent junk tags). The attach itself re-checks
    /// the toggle and engine identity on the main actor. Runs before the launch index pass so
    /// first-indexed images get tags rather than waiting for their next content change.
    func ensureTagger() async {
        taggerSetupTask?.cancel()   // supersede an older build (toggle flips, model switch)
        taggerSetupTask = nil
        taggerSetupGen += 1
        let gen = taggerSetupGen
        guard let engine else { return }
        guard imageTagsEnabled else { engine.tagger = nil; return }
        guard engine.supportsImages, engine.tagger == nil,
              let cacheDir = try? Self.indexURL().deletingLastPathComponent() else { return }
        let modelDir = engine.modelDir
        // The detached task builds/loads and SEEDS the tagger but never touches self; the
        // attach happens back on the main actor below, with the world re-checked.
        let task = Task.detached(priority: .utility) { () -> OmniTagger? in
            guard let url = await Self.ensureTagCache(engine: engine, cacheDir: cacheDir) else { return nil }
            guard !Task.isCancelled, let tagger = OmniTagger(cacheURL: url, dim: engine.dim) else { return nil }
            // BEFORE publishing - see doc comment. Not yet in Neural Engine mode before its image
            // model is in: attached when it is (neuralEnginePhaseReached), ahead of the images.
            guard engine.seedTaggerPrior(tagger) else {
                omniPerfLog("[tags] prior waits for the Neural Engine's image model")
                return nil
            }
            return tagger
        }
        taggerSetupTask = task
        let built = await task.value
        if taggerSetupGen == gen { taggerSetupTask = nil }
        // Publish only if THIS call is still the current one (gen), the toggle is still on, and
        // the engine was not swapped by a model/db switch while the cache built.
        guard let built, taggerSetupGen == gen, imageTagsEnabled, self.engine === engine else { return }
        engine.tagger = built
    }

    /// The label cache for `engine`'s model, built from it when missing. Nil when there are no labels
    /// or the build was cancelled.
    nonisolated static func ensureTagCache(engine: OmniEngine, cacheDir: URL) async -> URL? {
        let modelDir = engine.modelDir
        let labels = OmniTagger.gatedLabels(modelDir: modelDir)
        guard !labels.isEmpty, let url = try? Self.tagCacheURL(in: cacheDir, dim: engine.dim, modelDir: modelDir, labels: labels) else { return nil }
        let fm = FileManager.default
        if !fm.fileExists(atPath: url.path) {
            // A cache for this width under another name - the width-only one of early
            // releases, other weights, another label list - is superseded: derived, rebuilt
            // from the model in seconds, and 40-50 MB with its prior. (The width-only cache was
            // once adopted under the keyed name; its labels are not this list's.)
            let legacy = Self.legacyTagCacheURL(in: cacheDir, dim: engine.dim).lastPathComponent
            let prefix = "tags-d\(engine.dim)-"
            for n in (try? fm.contentsOfDirectory(atPath: cacheDir.path)) ?? []
            where (n.hasPrefix(prefix) && (n.hasSuffix(".cache") || n.hasSuffix(".prior")))
                || n == legacy || n == (legacy as NSString).deletingPathExtension + ".prior" {
                try? fm.removeItem(at: cacheDir.appendingPathComponent(n))
            }
            // Neural Engine mode does not race the GPU: the labels go through the Neural Engine
            // once it is ready, not the GPU while it prepares (1.3 s of GPU time at a launch
            // on a new index, measured). Once per index.
            while OmniCompute.offGPU, !engine.neuralEngineActive, !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
            }
            let t0 = Date()
            guard OmniTagger.buildCache(labels: labels, embedder: engine, to: url,
                                        isCancelled: { Task.isCancelled }) else { return nil }
            omniPerfLog(String(format: "[tags] label cache built in %.1fs", -t0.timeIntervalSinceNow))
        }
        return url
    }

    // MARK: - Live updates (FSEvents)

    /// The FSEvents checkpoint lives in the user's defaults - UNLESS this launch was pointed at
    /// another index with `-omni.dbDir` on the command line, which every test and dev run does and
    /// the installed app never does. A launch argument overrides what is READ, not where a write
    /// goes, so those runs advanced the real app's checkpoint past events it had never processed: on
    /// its next launch it resumed from the test's position and never saw the changes in between
    /// (found 2026-09-23, an hour of test runs had moved it). Such a run keeps its own, in memory.
    private static let eventCheckpointIsShared =
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.dbDir"] == nil
    @ObservationIgnored private var sessionEventCheckpoint: String?
    private var eventCheckpoint: String? {
        get { Self.eventCheckpointIsShared ? UserDefaults.standard.string(forKey: "omni.fsEventId") : sessionEventCheckpoint }
        set {
            if Self.eventCheckpointIsShared { OmniPrefs.set(newValue, forKey: "omni.fsEventId") }
            else { sessionEventCheckpoint = newValue }
        }
    }

    private func restartWatcher() {
        // Every change to the crawled folders passes through here.
        recompileIgnoreForRoots()
        watcher?.stop(); watcher = nil
        // The screenshots are a root with no folder: nothing to watch, their paths come from the
        // recorder (screenshotsStored).
        let watched = watchedRoots
        guard engine != nil, !watched.isEmpty else { return }
        let since = eventCheckpoint.flatMap { UInt64($0) }
        // Omni's own files - the index, its WAL, the tag cache, OCR transcripts - are never
        // indexed, and a write to them under a watched folder was an event like any other. Real
        // paths, as FSEvents reports them. The clipboard history is user content and stays.
        func real(_ p: String) -> String {
            realpath(p, nil).map { r in defer { free(r) }; return String(cString: r) } ?? p
        }
        let own = Self.ownDataPaths().map(real)
        let ownExceptions = [real(Self.clipboardDirectory.path)]
        let rules = watchRules, rootPaths = watcherRootPaths
        let w = FSWatcher(paths: watched.map { $0.path }, since: since) { [weak self] paths, flags in
            // NOTHING INSIDE AN EXCLUDED FOLDER GOES ANY FURTHER. An `npm install` or a build is a
            // hundred thousand paths the index has no use for, and each went through the main
            // thread's sets, the queue and the reconcile to be refused at its end. Not a policy
            // file: one in a folder that has become excluded is taken off the list by it.
            let excluded = rules.withLock { $0 }.liesInExcludedFolder(roots: rootPaths)
            let renamed = flags.renamed, rescan = flags.rescan.filter { !excluded($0, true) }
            // Sorted into present and gone HERE, on the watcher's queue: a drag-in reports
            // thousands of paths and the main thread should not stat them.
            var here: [String] = [], gone: [String] = []
            for p in paths {
                if excluded(p, false), !p.hasSuffix("/" + OmniIgnore.fileName) { continue }
                if own.contains(where: { p == $0 || p.hasPrefix($0 + "/") }),
                   !ownExceptions.contains(where: { p == $0 || p.hasPrefix($0 + "/") }) { continue }
                if Darwin.access(p, F_OK) == 0 {
                    // A directory whose permissions or times changed: update() would crawl all of
                    // it; see FSWatcher.Flags.metadataOnlyDirs.
                    if !flags.metadataOnlyDirs.contains(p) { here.append(p) }
                } else { gone.append(p) }
            }
            if !rescan.isEmpty { Task { @MainActor in self?.rescanRoots(touchedBy: rescan) } }
            guard !here.isEmpty || !gone.isEmpty else { return }
            // Which gone paths may be deleted at once. A rename inside the folders reports both
            // halves, renamed, in this one callback, and the new half copies its vectors from the
            // old half's rows - so while anything was renamed IN, a renamed-away path waits for
            // update(). A removed path, or a move out of the folders (the Trash), never has a half
            // that needs it.
            let renamedIn = here.contains { renamed.contains($0) }
            let removable = renamedIn ? gone.filter { !renamed.contains($0) } : gone
            let names = Set(here.lazy.map { Indexer.lastComponent($0) })   // see arrivingNames
            let present = here, vanished = gone
            Task { @MainActor in self?.handleFSChange(present, vanished: vanished, removable: removable, arriving: names) }
        }
        w.start()
        watcher = w
    }

    private func handleFSChange(_ rawPaths: [String], vanished rawVanished: [String] = [], removable: [String] = [],
                                arriving: Set<String> = []) {
        guard indexer != nil, store != nil else { return }
        // An obsolete index is in a different vector space (e.g. just switched models): writing
        // new-dimension vectors into it would fail the store's dimension guard. Skip background
        // updates until the user reindexes, which wipes and rebuilds in the new space.
        guard !indexObsolete else { return }
        // A folder's own `.omniignore` changed: not a file to index, a change of rules.
        let policyDirs = Set((rawPaths + rawVanished)
            .filter { $0.hasSuffix("/" + OmniIgnore.fileName) }
            .map { ($0 as NSString).deletingLastPathComponent })
        if !policyDirs.isEmpty { reloadFolderPolicies(policyDirs) }
        // A folder the user added, or one above it, is gone: it may have been renamed or moved.
        if rawVanished.contains(where: { v in addedFolders.contains { RootScope.covers(v, $0.path) } }) {
            followMovedFolders()
        }
        // Drop changes inside paused folders - pausing means "stop indexing this folder".
        func wanted(_ p: String) -> Bool {
            !isUnderPausedFolder(p)
        }
        // NOT HELD BACK. A rename's two halves arrive in one watcher callback, and a reconcile embeds
        // before it deletes, so the new path finds the old rows. Measured with 60 images landing
        // during each rename: the renamed files all deduped. A delay here only kept deleted files
        // searchable longer.
        // NOT filtered by `wanted`, and before the guard below: pausing a folder stops indexing
        // it, not forgetting what was deleted from it. Removing a row needs no model, and a deleted
        // file in a paused folder stayed searchable and counted for as long as it stayed paused.
        arrivingNames.formUnion(arriving)
        removeVanishedNow(removable.filter { !movedFolderOwns($0) })
        let paths = (rawPaths + rawVanished).filter(wanted)
        guard !paths.isEmpty else { return }
        // Always buffer, then kick a reconcile only if none is running. A full index drains the buffer
        // when it finishes (startIndexing); an in-flight reconcile re-drains when it finishes. This
        // coalesces a storm into back-to-back single batches instead of overlapping update() tasks.
        pendingFSPaths.formUnion(paths)
        if !owedFSPaths.isEmpty { owedFSPaths.subtract(paths) }   // changed since: its own event now
        if fsEventsWaitingSince == nil { fsEventsWaitingSince = Date() }
        if let eid = watcher?.latestEventId() { pendingFSEventId = max(pendingFSEventId, eid) }
        armDrainWatchdog()
        // activeRoots covers the catch-up pass too: kicking update() while a catch-up index() runs
        // would overlap two pipelines on the same Indexer. The catch-up's completion re-drains.
        if indexState != .indexing && activeRoots.isEmpty && !fsReconcileInFlight { drainPendingFSChanges() }
    }

    /// A watcher reconcile has been running long enough to show; see drainPendingFSChanges.
    var reconcileShowsProgress = false
    @ObservationIgnored private var reconcileToken: UInt64 = 0

    /// Names of present paths the watcher reported that no reconcile has finished with: queued
    /// (`arrivingNames`) and in the running batch (`reconcilingNames`). Indexer.removeVanished
    /// leaves a gone path with one of these names to the reconcile - it may be a copy's source.
    @ObservationIgnored private var arrivingNames = Set<String>()
    @ObservationIgnored private var reconcilingNames = Set<String>()
    /// The running reconcile's batch, so file_status can say a file is being indexed right now.
    @ObservationIgnored private var reconcilingPaths = Set<String>()

    /// Why queued file changes are not being indexed, in a few words, or nil when nothing should
    /// hold them (a drain takes them next, or one is running). What list_sources and file_status
    /// report, so an agent can tell "not on this Mac" from "waiting", and the watchdog's test.
    var fsChangesHeldBy: String? {
        if userPaused { return "indexing is paused in Omni" }
        if ocrRunActive { return "an OCR run is using the GPU" }
        if neuralEngineHoldsText { return "the Neural Engine (ANE) is being prepared" }
        // Only what a power hold does hold: a pass and a catch-up. File changes go on under one.
        if let powerHold, indexingPausedForPower || !pendingCatchUpRoots.isEmpty || !pendingCatchUpPhotos.isEmpty {
            return powerHold.servedReason
        }
        if isPaperRunning { return "the benchmark is running" }
        // The weights' space too (decided at bootstrap, until the pass that rewrites the index
        // starts): the drain refuses under it, and unnamed here the watchdog read the queue as
        // dropped and ran the chain again at every look, for nothing.
        if indexObsolete || vectorSpaceDiffers { return "the index is waiting to be rebuilt for the current model" }
        if pendingCatchUpRoots.contains(where: { overlapsFolderDrop($0.path) }) { return "a removed folder is still being deleted" }
        if indexWritesBlocked { return "a maintenance step is holding indexing" }
        if indexState == .paused { return "indexing is paused in Omni" }
        return nil
    }

    @ObservationIgnored private var drainWatchdogArmed = false

    /// THE CHECK THAT THE QUEUE MOVES, while anything is queued: a look every 30 s. Two things it
    /// must never see on two looks in a row:
    ///
    /// - work queued (file changes, a folder to catch up) with nothing running and nothing holding
    ///   it (`fsChangesHeldBy`). Every completion runs the deferred chain, so this is a chain that
    ///   was dropped; the watchdog runs it.
    /// - a flag claiming work in flight (`indexState == .indexing`, `activeRoots`,
    ///   `fsReconcileInFlight`) with no launched run outstanding. Nothing will ever clear it, and
    ///   every drain gates on it. Cleared, then the chain runs. Only on that proof: clearing a
    ///   flag whose run is still alive would put two pipelines on one Indexer.
    ///
    /// Each is logged when it fires; neither should, and a log line is how the next case is found.
    /// The index that paused itself (index.md) went unseen for hours because nothing looked.
    private func armDrainWatchdog() {
        guard !drainWatchdogArmed else { return }
        drainWatchdogArmed = true
        Task { @MainActor [weak self] in
            var idleSince: Date?, orphanedSince: Date?
            while true {
                try? await Task.sleep(for: .seconds(30))
                guard let self, self.lookAtQueue(idleSince: &idleSince, orphanedSince: &orphanedSince) else { break }
            }
            self?.drainWatchdogArmed = false
        }
    }

    /// The watchdog's positive control (PerfScript `stall:queue:<path>` / `stall:flag`): the two
    /// states it exists to catch, made on purpose. `queue` leaves a change queued with no drain
    /// behind it, as a dropped chain would; `flag` sets the reconcile flag with no run behind it.
    /// Each must be logged and cleared within a minute, or the watchdog is not watching.
    func makeStallForWatchdog(_ kind: String, path: String) {
        if kind == "flag" {
            fsReconcileInFlight = true
        } else {
            pendingFSPaths.insert(path)
            if fsEventsWaitingSince == nil { fsEventsWaitingSince = Date() }
        }
        armDrainWatchdog()
    }

    /// One look. True while there is something left to watch.
    private func lookAtQueue(idleSince: inout Date?, orphanedSince: inout Date?) -> Bool {
        guard let store, !isTerminating else { return false }
        let claimsWork = isIndexWorkInFlight
        if claimsWork, runsOutstanding == 0 {
            if let t = orphanedSince, -t.timeIntervalSinceNow >= 25 {
                let what = "state=\(indexState) roots=\(activeRoots.count) reconcile=\(fsReconcileInFlight)"
                Self.rootLog.error("index watchdog: \(what, privacy: .public) with no run outstanding; cleared")
                omniPerfLog("index-watchdog orphaned \(what)")
                if indexState == .indexing { indexState = .idle }
                for k in activeRoots { progress.perRoot[k] = nil }
                activeRoots.removeAll()
                fsReconcileInFlight = false
                tagBackfillActive = false
                reconcilingPaths.removeAll()
                reconcileToken &+= 1
                if reconcileShowsProgress { reconcileShowsProgress = false }
                orphanedSince = nil
                restartOrPark(store)
            } else if orphanedSince == nil {
                orphanedSince = Date()
            }
        } else {
            orphanedSince = nil
        }
        let queued = !pendingFSPaths.isEmpty || !pendingCatchUpRoots.isEmpty || !pendingCatchUpPhotos.isEmpty
        guard queued else { return false }
        if !isIndexWorkInFlight, fsChangesHeldBy == nil {
            if let t = idleSince, -t.timeIntervalSinceNow >= 25 {
                let what = "changes=\(pendingFSPaths.count) catchups=\(pendingCatchUpRoots.count + pendingCatchUpPhotos.count)"
                Self.rootLog.error("index watchdog: \(what, privacy: .public) queued with nothing running or holding them; draining")
                omniPerfLog("index-watchdog stalled \(what)")
                idleSince = nil
                drainDeferredAfterPass(store)
            } else if idleSince == nil {
                idleSince = Date()
            }
        } else {
            idleSince = nil
        }
        return true
    }
    /// FSEvents could not say what changed under these paths (events coalesced or dropped, or a
    /// watched root deleted, moved, unmounted or mounted again), so a file deleted there produced
    /// no event and stayed searchable until the next launch. Walk every folder they touch: a
    /// catch-up removes what is gone, as the launch pass does, and skips what is unchanged
    /// (~3 us a file). A root that is not there is left alone - its rows are kept while it is
    /// missing, and it reports a root change again when it comes back.
    private func rescanRoots(touchedBy paths: Set<String>) {
        func real(_ p: String) -> String {
            realpath(p, nil).map { r in defer { free(r) }; return String(cString: r) } ?? p
        }
        let hit = crawlRoots.filter { r in
            let spellings = [r.path, real(r.path)]
            return !pausedRoots.contains(r.path)
                && Darwin.access(r.path, F_OK) == 0
                && !pendingCatchUpRoots.contains(r)
                && paths.contains { p in spellings.contains { RootScope.covers($0, p) || RootScope.covers(p, $0) } }
        }
        guard !hit.isEmpty else { return }
        Self.rootLog.info("watcher could not report changes under \(paths.sorted().joined(separator: ", "), privacy: .public); rescanning \(hit.count) folder(s)")
        pendingCatchUpRoots.append(contentsOf: hit)
        catchUpPendingRoots()
    }

    /// Deletes that arrived while index writes were blocked; see removeVanishedNow.
    @ObservationIgnored private var heldRemovals = Set<String>()
    private func flushHeldRemovals() {
        guard !heldRemovals.isEmpty, !indexWritesBlocked, !isPaperRunning else { return }
        let paths = Array(heldRemovals); heldRemovals.removeAll()
        removeVanishedNow(paths)
    }

    /// The roots in every spelling a watcher path can carry: FSEvents reports real paths
    /// (/private/var/..., a symlinked root's target), and a root that matched neither would lose
    /// update()'s root protections.
    private var watcherRootPaths: [String] {
        Array(Set(crawlRoots.flatMap { u -> [String] in
            [u.path, u.resolvingSymlinksInPath().path, (realpath(u.path, nil).map { p in defer { free(p) }; return String(cString: p) }) ?? u.path]
        }))
    }

    /// A DELETE DOES NOT WAIT FOR THE INDEXING IN FRONT OF IT. Watcher events queue behind a running
    /// pass (up to fsWaitLimit) or reconcile (all of it), and a deleted folder stayed searchable and
    /// counted in the sidebar for that long: 31 s behind a pass, 95 s behind a 20,000-file drag-in.
    /// Removing rows needs only the store, so it runs at once. The paths stay queued as well: a
    /// writer that decoded a file before it went may store it again, and the reconcile that drains
    /// the queue removes that row, as it always did.
    ///
    /// ONE AT A TIME, OFF THE SWIFT CONCURRENCY POOL. Each watcher callback started its own
    /// detached task, and a removal blocks on the store queue and the write gate. A deleted 74k-file
    /// tree reported over many callbacks blocked all 32 of the pool's threads behind the one removal
    /// that held the queue, so no Task could run anywhere in the app: the MCP server accepted
    /// connections and never answered `initialize`. Callbacks that arrive while a removal runs
    /// are queued and taken together by the next one, which also lets classifyVanished fold a
    /// tree's directories into their topmost.
    private func removeVanishedNow(_ paths: [String]) {
        guard !paths.isEmpty else { return }
        queuedRemovals.formUnion(paths)
        startQueuedRemovals()
    }

    @ObservationIgnored private var queuedRemovals = Set<String>()
    @ObservationIgnored private var removalRunning = false
    private static let removalQueue = DispatchQueue(label: "omni.removals", qos: .userInitiated)

    private func startQueuedRemovals() {
        guard !removalRunning, !queuedRemovals.isEmpty else { return }
        // Held, not dropped: a hold (model swap, purge) or a paper run must see no writer, and
        // the paths' only other way out was the reconcile after the full pass the hold restarts -
        // a minute of hold plus fsWaitLimit. Released at the end of either (flushHeldRemovals).
        if indexWritesBlocked || isPaperRunning {
            heldRemovals.formUnion(queuedRemovals); queuedRemovals.removeAll(); return
        }
        guard let indexer, let store else { return }
        // Queued before the move was seen: the reconcile holding the old path takes these too.
        let paths = Array(queuedRemovals.filter { !movedFolderOwns($0) }); queuedRemovals.removeAll()
        guard !paths.isEmpty else { return }
        let rootPaths = watcherRootPaths
        let arriving = [arrivingNames, reconcilingNames]
        removalRunning = true
        Self.removalQueue.async {
            let removed = indexer.removeVanished(paths, roots: rootPaths, arriving: arriving)
            Task { @MainActor in
                self.removalRunning = false
                if removed > 0, self.store === store {
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                    self.reloadBrowserIfTouched(paths)
                }
                self.startQueuedRemovals()
            }
        }
    }

    /// Stamp "now" as the last time the index was brought current - persisted and reflected live.
    /// Called from both the full pass and the background reconcile, since both keep the index up
    /// to date; otherwise the value would freeze whenever a long pass is interrupted or only
    /// background reconciles run.
    private func markIndexed(_ store: VectorStore) {
        let now = Date()
        lastIndexed = now   // reflect in the UI immediately
        refreshFilenameIndex(store)
        // Persist OFF the main actor: metaSet is queue.sync on the shared serial store queue, and this
        // fires from every pass/reconcile completion - on @MainActor it stalls the UI behind any
        // in-flight search/scan. last_indexed is display-only, so deferred ordering is harmless.
        Task.detached(priority: .utility) { store.metaSet("last_indexed", "\(now.timeIntervalSince1970)") }
    }

    /// Start or resume indexing. Indexing is incremental - already-embedded files are
    /// skipped by modification time, so resuming simply continues where it left off.
    func startIndexing() {
        // The user paused: only their Resume (resumeIndexing) starts a pass again.
        guard !userPaused else { return }
        // An OCR run owns the GPU while it lasts; see beginOCRRun. endOCRRun kicks this again.
        guard !ocrRunActive else { indexingPausedForOCR = true; return }
        guard !neuralEngineHoldsText else { indexingPausedForANE = true; return }
        guard powerHold == nil else { indexingPausedForPower = true; return }
        guard !indexWritesBlocked, let indexer, let store, indexState != .indexing else { return }
        // 0.20.2's picture files not taken in yet (a launch that could not): asked again, and this
        // pass leaves the shots' rows as they are.
        if Self.screenHistory.stillsPending { takeInScreenshotFiles() }
        // !isPaperRunning: same reason as catchUpPendingRoots - the suite owns the engine and the
        // levers for the duration. REMEMBERED, not dropped: a Reindex/Update/Resume that arrives
        // during a benchmark run (the menu item and the Settings buttons stay live) would otherwise
        // silently do nothing, and the run's resume drains restartAfterPause exactly as a paused
        // pass's completion does.
        guard !isPaperRunning else { restartAfterPause = true; return }
        // A catch-up pass (added folders) or FS reconcile is mid-flight on the SAME Indexer: starting
        // a full pass now would run two passes concurrently (shared `cancelled` flag, double
        // embedding, racing reconciles). Cancel it and defer; its completion drains the flag.
        guard activeRoots.isEmpty, !fsReconcileInFlight else {
            restartAfterPause = true
            indexer.cancel(.pause)
            return
        }
        // Paused folders are excluded from the pass; if every folder is paused (or there are
        // none), there is nothing to index.
        let activeRootsToIndex = crawlRoots.filter { !pausedRoots.contains($0.path) }
        let activePhotoSources = photoSources.filter { !pausedRoots.contains($0.key) }
        // Remembered for the delete's end, and not as restartAfterPause: the chain would hand that
        // straight back here, and round again. See folderDropsRunning.
        guard !activeRootsToIndex.contains(where: { overlapsFolderDrop($0.path) }) else { passAfterFolderDrop = true; return }
        guard !activeRootsToIndex.isEmpty || !activePhotoSources.isEmpty else {
            // Nothing to index is not a pause: left `.paused`, the state would hold every file event
            // and catch-up back until some later pass.
            if indexState == .paused { indexState = .idle }
            return
        }
        // An out-of-date index is in a different vector space: rebuild it, don't top up.
        // vectorSpaceDiffers too: it is decided at bootstrap, while indexObsolete is assigned by
        // the stats refresh, which the launch pass can start ahead of - and that pass would then
        // stamp an index full of the old weights' vectors as the new ones'.
        let force = indexObsolete || vectorSpaceDiffers
        vectorSpaceDiffers = false   // what this pass writes is the loaded weights' space
        let probeEngine = engine
        let fp = fingerprint
        let variant = modelVariant.rawValue
        if force {
            // Reset the visible counts to 0 directly; the actual wipe runs off the main actor below.
            indexedFiles = 0; indexedChunks = 0; indexedKinds = []; rawResults = []; vectorCache.removeAll()
            indexStoredDim = 0
        }
        // Stamp the fingerprint at the START so a paused/partial index is not later mis-flagged obsolete.
        indexObsolete = false
        indexModelVariantRaw = variant
        indexState = .indexing
        // The pass walks every unpaused root, so a catch-up queued for one is covered by it - and
        // left queued, its completion would restart the pass to walk it again (Resume after a
        // paused catch-up, a rescan queued before the pass).
        pendingCatchUpRoots.removeAll { activeRootsToIndex.contains($0) }
        pendingCatchUpPhotos.removeAll { p in activePhotoSources.contains { $0.id == p.id } }
        indexGen += 1; let gen = indexGen
        // One that goes on from a pause keeps what was said of it until its own first word: only a
        // paused pass ends with time left (Indexer.PausedWork).
        var fresh = IndexProgress()
        if progress.cancelled, !force { (fresh.secondsLeft, fresh.timeDone, fresh.currentPath) = (progress.secondsLeft, progress.timeDone, progress.currentPath) }
        progress = fresh
        startRateSampler()
        // The pass is committed: clear any STALE cancel left by a deferred removal/restart chain.
        // Without this, the pre-flight isCancelled check below reads the old cancel and aborts this
        // pass as ".paused" - the app then sits idle with roots queued forever. From here on, a
        // cancel means "pause/supersede THIS pass", which that check exists to honor.
        indexer.resetCancelled()
        let roots = activeRootsToIndex
        let photos = activePhotoSources
        let settings = effectiveSettings()
        runsOutstanding += 1
        Task.detached(priority: .utility) {
            // Index-lifecycle store writes OFF the main actor: wipeChunks (a multi-GB buffer free + a
            // 100k-400k-key path-set clear), the force-path VACUUM, and the two metaSet stamps are all
            // queue.sync on the single serial store queue - on @MainActor they blocked the UI behind any
            // in-flight search/scan/VACUUM. Sequenced at the head of this task, before index(), so the
            // FIFO order vs the index's own writes is unchanged. Vectors/recall identical.
            if force {
                // Until it happens or the pass is stopped: a pass over a wipe that did not happen
                // serves the old vectors until each file comes round again.
                while !store.wipeChunks(), !indexer.isCancelled {}
                store.compact(minFreeRatio: 0)   // reclaim the wiped index's pages
                await MainActor.run { self.refreshIndexStats(store) }   // now reads the empty store -> 0
            }
            // Pause/supersede during the (possibly long) force-wipe prelude, before any embed: index()
            // would otherwise reset cancelled=false and run the whole pass ignoring the Pause.
            //
            // ENDED LIKE ANY CANCELLED PASS, through finishPass. This set `.paused` by itself, which
            // is right only for the user's Pause: the events wait limit pauses a pass to let waiting
            // file events in, and when that landed here - a restart right after a long reconcile,
            // with the events that arrived during it already overdue - the request to drain them
            // was never served and the index stayed paused for good.
            let liveGen = await MainActor.run { self.indexGen }
            if indexer.isCancelled || gen != liveGen {
                var stopped = IndexProgress()
                stopped.done = true
                stopped.cancelled = true
                await MainActor.run {
                    self.runsOutstanding -= 1
                    guard gen == self.indexGen else { return }
                    self.finishPass(stopped, store: store, settings: settings)
                }
                return
            }
            store.metaSet("embedding_version", fp)
            store.metaSet("index_model_variant", variant)
            // The weights' own signature beside the stamp; see vectorSpaceDiffers.
            if let probeEngine {
                store.metaSet(Self.vectorSpaceProbeKey,
                              Self.encodeProbe(probeEngine.vectorSpaceProbe(Self.vectorSpaceProbeText)))
            }
            // Coalesce UI updates by wall-clock time. onProgress fires per ~10 scanned files;
            // on a fast crawl of a large index that floods the main actor (thousands of observed-property
            // writes + O(n) stats), which hangs the app and kills the Pause button. Publish the
            // progress at most ~12x/sec and the heavy stats at most ~every 1.5s. (These clocks are
            // local to this single producer thread, so no cross-actor isolation is involved.)
            var progressClock = 0.0, statsClock = 0.0
            // cancelClearedByCaller: reset above, at the commit. A cancel since then is for this pass.
            indexer.index(roots: roots, photos: photos, settings: settings, force: force, cancelClearedByCaller: true) { p in
                let now = CFAbsoluteTimeGetCurrent()
                guard p.done || now - progressClock >= 0.08 else { return }
                progressClock = now
                let doStats = p.done || now - statsClock >= 1.5
                if doStats { statsClock = now }
                Task { @MainActor in
                    if p.done { self.runsOutstanding -= 1 }
                    // A superseded pass (model/db switch, or a newer startIndexing) must not touch live
                    // state, stats, or the now-swapped store. Its token is stale -> drop everything.
                    guard gen == self.indexGen else { return }
                    self.progress = p
                    // Refresh the visible stats periodically so the file count, embeddings,
                    // and per-folder counts tick up live in the sidebar and Settings.
                    if doStats { self.refreshIndexStats(store) }
                    if p.done { self.finishPass(p, store: store, settings: settings) }
                }
            }
        }
    }

    /// A full pass has ended: finished, cancelled, or stopped in its prelude before index() ran.
    /// Every one of those ends here, so whatever was queued behind the pass is served the same way.
    private func finishPass(_ p: IndexProgress, store: VectorStore, settings: IndexSettings) {
        // Any pass that embedded files - even one later cancelled by a pause or
        // folder-removal restart - updated the index just now; a clean finish with
        // nothing left to do also confirms it is current as of now.
        if p.embedded > 0 || !p.cancelled { self.markIndexed(store) }
        // The browser follows a pass by polling (followIndexing), and its last
        // poll can land before the pass's last write: settle it once here.
        self.requestBrowserReload()
        // A paper run cancelled this pass to quiesce the app. Leave every deferred
        // request QUEUED - this is the one completion that acts on them without
        // going through drainDeferredAfterPass, and its removals branch would run a
        // delete + VACUUM on the user's store under the suite's levers. The run's
        // resume drains all three in the same priority order.
        if self.isPaperRunning {
            self.indexState = p.cancelled ? .paused : .idle
            self.refreshIndexStats(store)
            return
        }
        // Deferred-recovery is keyed on WHAT was queued (removals / a paused-folder
        // restart / added roots), NOT on p.cancelled: a folder removed or paused in the
        // exact instant the pass finished naturally would otherwise strand its request.
        let removed = self.pendingRootRemovals; self.pendingRootRemovals.removeAll()
        let wantRestart = self.restartAfterPause; self.restartAfterPause = false
        let caughtUp = self.pendingCatchUpRoots; self.pendingCatchUpRoots.removeAll()
        let wantFSDrain = self.fsDrainThenResume; self.fsDrainThenResume = false
        if !removed.isEmpty {
            // Drop the removed folders' vectors now the pass stopped re-inserting them,
            // reclaim disk, then resume indexing what remains. Whatever remains: this asked
            // `roots`, which holds neither Photos sources nor the clipboard, so with one folder
            // beside those the rest of the pass was simply abandoned, with nothing queued for the
            // watchdog to see. startIndexing is what knows there is nothing to index.
            self.indexState = .idle
            dropFolders(Array(removed), store: store, oweFirst: false) { self.restartOrPark(store) }
            return
        }
        if wantFSDrain, p.cancelled, !self.pendingFSPaths.isEmpty {
            // Paused only to let waiting watcher events in. Reconcile them now; the
            // reconcile's completion (drainDeferredAfterPass) resumes the pass, which
            // also covers anything else queued meanwhile (added roots, a restart).
            self.indexState = .idle
            self.restartAfterPause = true
            self.refreshIndexStats(store)
            self.drainPendingFSChanges()
            if !self.fsReconcileInFlight {   // it could not start: resume at once
                self.restartAfterPause = false
                self.restartOrPark(store)
            }
            return
        }
        if wantFSDrain, p.cancelled, self.explicitRetagSince != nil {
            // Paused for tags the user asked for: run them, then resume.
            self.indexState = .idle
            self.restartAfterPause = true
            self.pendingCatchUpRoots.append(contentsOf: caughtUp)
            self.refreshIndexStats(store)
            self.drainDeferredAfterPass(store)
            return
        }
        if wantRestart || !caughtUp.isEmpty || (wantFSDrain && p.cancelled) {
            // A folder was paused/resumed, or roots were added, mid-pass: restart
            // re-scoped to the current unpaused roots (incremental, so the rest resume).
            self.indexState = .idle
            self.refreshIndexStats(store)
            self.restartOrPark(store)   // covers any added roots
            return
        }
        self.indexState = .idle
        self.refreshIndexStats(store)
        self.refreshSearchAfterBackgroundChange()
        // CANCELLED WITH NOTHING QUEUED is not the end of the work: either the user paused it, or a
        // stand-down did (an OCR run, a power hold, a hold), or whatever cancelled it asked for a
        // restart that arrived while this pass was still winding down and was dropped. The first
        // two park; the last used to park too, for good.
        if p.cancelled {
            self.restartOrPark(store)
            self.refitFolderMapIfPending()
            return
        }
        // A full pass has now walked every root it was given: what it left out (a paused folder, one
        // it could not read) still owes the one-time re-reads.
        let notWalked = self.crawlRoots.map(\.path).filter { self.pausedRoots.contains($0) }
        Task.detached(priority: .utility) {
            Indexer.stampRereads(store: store, settings: settings, progress: p, notWalked: notWalked)
        }
        // The whole deferred chain, not just the watcher queue: a Photos library
        // change during the pass queues a catch-up that only this chain starts, and
        // with no file event pending nothing else ever did - the library sat at
        // "Waiting to be indexed" and its deletions stayed searchable.
        self.drainDeferredAfterPass(store)
        self.refitFolderMapIfPending()
    }

    /// The next pass, or why there is none. Parks at `.paused` for the user's Pause, or for a
    /// stand-down that will restart indexing when it lifts (startIndexing records it for that).
    /// With neither, whatever is queued runs now: nothing may wait on a pass that is not coming.
    private func restartOrPark(_ store: VectorStore) {
        // Parked for the user's Pause, unless a pass is out: its state is its own until it ends.
        // Written over with `.paused` (a folder's drop ending during an Update the user then
        // paused), Resume started a second pass beside the first (RunState.lean, `ce3_two_runs`).
        if userPaused { if indexState != .indexing { indexState = .paused }; return }
        startIndexing()
        if indexState == .indexing { return }
        if indexStandingDown { indexState = .paused; return }
        indexState = .idle
        // A catch-up or reconcile in flight took the restart (restartAfterPause): its completion
        // serves it, and the chain from here would only hand it straight back.
        guard activeRoots.isEmpty, !fsReconcileInFlight else { return }
        drainDeferredAfterPass(store)
    }

    /// Smoothed embedding throughput, sampled on a timer from the engine's cumulative token count.
    /// Unlike the old progress-callback rate, this also covers the background FSEvents reconcile,
    /// which does real embedding but never enters a full index pass. files/sec needs the per-file
    /// `embedded` count that only the full pass reports, so a reconcile shows tok/s alone.
    private func startRateSampler() {
        rateLastTokens = engine?.tokensProcessed ?? 0
        rateLastEmbedded = progress.embedded
        rateLastTime = CFAbsoluteTimeGetCurrent()
        filesPerSec = 0; tokensPerSec = 0
        guard rateTimer == nil else { return }
        rateTimer = Timer.scheduledTimer(withTimeInterval: 0.6, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.sampleRate() }
        }
    }

    /// When a watcher reconcile last refreshed the stats; see sampleRate.
    @ObservationIgnored private var reconcileStatsClock: CFAbsoluteTime = 0

    private func sampleRate() {
        // A reconcile too: one of only vanished paths touches no root, and with the sampler gone it
        // had no wait limit and no stats tick for the rest of its run.
        guard isWorking || fsReconcileInFlight else { stopRateSampler(); return }
        let now = CFAbsoluteTimeGetCurrent()
        enforceEventWaitLimit()
        // A pass refreshes the stats from its progress callback; a watcher reconcile has none, so
        // the sidebar counts held still for the whole of one (95 s for a 20,000-file drag-in) and
        // jumped at the end. Same 1.5 s cadence as the pass.
        if fsReconcileInFlight, indexState != .indexing, now - reconcileStatsClock >= 1.5, let store {
            reconcileStatsClock = now
            refreshIndexStats(store)
        }
        let dt = now - rateLastTime
        guard dt >= 0.4 else { return }
        let tokens = engine?.tokensProcessed ?? 0
        let dToks = tokens - rateLastTokens
        let dFiles = progress.embedded - rateLastEmbedded
        rateLastTime = now; rateLastTokens = tokens; rateLastEmbedded = progress.embedded
        // Hold the last rate through brief gaps (batch flushes, decode) rather than blinking to 0.
        if dToks > 0 { let r = Double(dToks) / dt; tokensPerSec = tokensPerSec == 0 ? r : tokensPerSec * 0.5 + r * 0.5 }
        if dFiles > 0 { let r = Double(dFiles) / dt; filesPerSec = filesPerSec == 0 ? r : filesPerSec * 0.5 + r * 0.5 }
    }

    private func stopRateSampler() {
        rateTimer?.invalidate(); rateTimer = nil
        filesPerSec = 0; tokensPerSec = 0
    }

    /// Drain work that was deferred while a catch-up pass or FS reconcile ran, in fixed priority:
    /// folder removals first (the pass that re-inserted their vectors has stopped), then a deferred
    /// full pass (modality/ignore change or resume queued via restartAfterPause), then queued
    /// catch-up roots, then buffered FS events. Each step that starts a new pass owns the rest of
    /// the chain through its own completion handler, so passes never overlap.
    private func drainDeferredAfterPass(_ store: VectorStore) {
        guard !indexWritesBlocked else { return }   // quitting: don't re-kick a pass that would re-enter MLX
        // !isPaperRunning: every branch below writes to the USER's store (a delete + VACUUM, a full
        // pass, a reconcile, a tag batch) while the suite holds process-wide levers, and the VACUUM
        // branch is not covered by the per-producer guards because it sets no in-flight flag. Each
        // queue is preserved untouched here, and the run's resumeAfterPaperRun re-enters this in
        // the same priority order.
        guard !isPaperRunning else { return }
        // WHAT WAS PUT OFF UNTIL THE RUN STOPPED IS TAKEN UP WHEN NO RUN IS OUT, whoever calls. This
        // is reached from every completion - a pass, a catch-up, a reconcile, a tag batch, a
        // folder's drop - and one of them can end while another is still out: a folder removed
        // while idle finishes its drop during the pass that a second removal is waiting on, and
        // this took the second folder's rows out under a pass still storing them (they stayed, in
        // a folder that is not indexed); a restart asked for was spent on a pass already running
        // and lost. Each run that is out comes back here when it ends, its own flag cleared first,
        // so the last one to end takes the queue. (Proofs/Omni/RunState.lean: the traces are
        // `ce1_removal_races_pass`, `ce2_restart_lost`, `ce3b_two_runs`; with this guard and
        // `restartOrPark`'s, `fixed_removals_wait`, `fixed_restart_kept`, `fixed_one_run`.)
        guard !isIndexWorkInFlight else { return }
        let removed = pendingRootRemovals
        pendingRootRemovals.removeAll()
        if !removed.isEmpty {
            dropFolders(Array(removed), store: store, oweFirst: false) {}   // its end continues the chain
            return
        }
        // Tags the user asked for, before the restart that would hold them for a whole pass. The
        // batch's completion comes back here and the chain carries on.
        if explicitRetagSince != nil {
            scheduleTagBackfill()
            if tagBackfillActive { return }
        }
        if restartAfterPause {
            restartAfterPause = false
            restartOrPark(store)
            return
        }
        catchUpPendingRoots()
        if indexState != .indexing && activeRoots.isEmpty && !fsReconcileInFlight {
            drainPendingFSChanges()
        }
        drainIdleUpkeep(store)
        // Lowest priority in the chain: with all real work drained and the pipelines idle,
        // re-tag the next batch of already-indexed media that still carries filename snippets.
        if indexState != .indexing, activeRoots.isEmpty, !fsReconcileInFlight {
            scheduleTagBackfill()
        }
    }

    // MARK: - Lazy tag backfill (untagged media that APPEAR IN SEARCH RESULTS get re-tagged)

    /// Media files seen in search results whose snippet is still filename-derived (indexed
    /// before tagging existed), waiting for a background re-tag. Fed by applyResults; consumed
    /// in small batches when the app is otherwise idle. Deliberately NOT a whole-index crawl:
    /// new files tag at index time, and old files earn a re-tag by actually surfacing in a
    /// search - cost tracks what the user looks at, not the corpus size.
    private var pendingRetag: [String] = []
    /// Everything enqueued this session, so a file whose re-tag yields no tags (e.g. its
    /// forward is non-finite and the finiteness guard rejects it) is not retried every search.
    private var retagSeen = Set<String>()
    private var tagBackfillActive = false
    /// Files the user asked to tag (Generate Tags), not yet in a batch, and since when. Unlike the
    /// lazy re-tag these do not wait for idle: past `explicitRetagWait` the running pass,
    /// catch-up or reconcile pauses for them (enforceEventWaitLimit). Before, the request sat
    /// behind a whole first index with nothing to show for it.
    @ObservationIgnored private var explicitRetag = Set<String>()
    @ObservationIgnored private var explicitRetagSince: Date?
    private static let explicitRetagWait: TimeInterval = 3
    /// Set when a user search cancels an in-flight retag batch: the completion re-queues the
    /// batch instead of dropping it.
    private var tagBackfillYieldedToSearch = false
    private var retagKickTask: Task<Void, Never>?
    private static let tagBackfillBatch = 8
    private static let retagQueueCap = 512

    /// A user search takes absolute priority over background tag refinement: cancel the
    /// in-flight retag batch (its files re-queue and finish later, at true idle). The engine
    /// gate already limits a query's wait to ~one image/crop forward; this stops the retag from
    /// consuming GPU BETWEEN keystrokes too, which measurably dragged search on low-end Macs.
    private func yieldRetagToSearch() {
        guard tagBackfillActive, !tagBackfillYieldedToSearch else { return }
        tagBackfillYieldedToSearch = true
        // .pause: the retag is yielding the GPU, not narrowing the index, so anything it has
        // already embedded is kept rather than re-embedded on the way back.
        indexer?.cancel(.pause)   // safe: the retag holds the only in-flight pipeline (guards ensure it)
    }

    /// True when the tagger is attached and ready - drives the context menu's Generate Tags item.
    var canGenerateTags: Bool { imageTagsEnabled && engine?.tagger != nil }

    /// Whether anything SELECTED is worth tagging. Media only - a text file's snippet is a real
    /// excerpt and tags would be a downgrade, which is why the context menu has always hidden the
    /// item for one. The File menu checked only `canGenerateTags`, so with a .txt selected it
    /// offered Generate Tags and would have run it.
    var selectionIsTaggable: Bool {
        let paths = selectedPathsForMenu
        guard !paths.isEmpty else { return false }
        return paths.contains { path in
            guard let kind = FileExtractor.kind(forExtension: (path as NSString).pathExtension)
            else { return false }
            return taggableKinds.contains(kind.rawValue)
        }
    }

    /// Explicit "Generate Tags" from the results context menu: (re)tag these files with the HQ
    /// crop refinement, regardless of their current snippet - unlike the lazy backfill, an
    /// explicit request also regenerates existing tags. Media only (a text file's snippet is a
    /// real excerpt; tags would be a downgrade). Jumps the front of the retag queue and starts
    /// immediately - the user is looking at these rows waiting for them to update.
    func requestTags(_ paths: [String]) {
        guard canGenerateTags else { return }
        let media: Set<String> = [FileKind.image.rawValue, FileKind.scan.rawValue, FileKind.video.rawValue]
        // The kind from the results when the path is one, else from its extension: the folder
        // browser, Recents and the map offer Generate Tags too, and with no search there are no
        // results to look it up in - every path was dropped and the item did nothing.
        // Never a Photos asset: update() re-embeds files by path, and an asset has no file, so it
        // read as deleted and its rows were dropped. A shot of the screen history has no file
        // either, and update() knows its path (ScreenShots.presence).
        let byPath = Dictionary(rawResults.map { ($0.path, $0.kind) }, uniquingKeysWith: { a, _ in a })
        let mediaPaths = paths.filter { p in
            (!ResultPath.isVirtual(p) || ResultPath.isShot(p)) && retagAllowed(p)
                && media.contains(byPath[p] ?? FileExtractor.kind(forExtension: (p as NSString).pathExtension)?.rawValue ?? "")
        }
        guard !mediaPaths.isEmpty else { return }
        pendingRetag.removeAll { mediaPaths.contains($0) }
        pendingRetag.insert(contentsOf: mediaPaths, at: 0)
        retagSeen.formUnion(mediaPaths)   // the lazy enqueue must not re-add them this session
        explicitRetag.formUnion(mediaPaths)
        if explicitRetagSince == nil { explicitRetagSince = Date() }
        retagKickTask?.cancel()
        retagKickTask = nil
        scheduleTagBackfill()
    }

    /// Under a live, unpaused root. A path whose root was removed or paused must not be re-embedded:
    /// update(force:) would re-INSERT rows deleteUnderFolder just removed, resurrecting the folder in
    /// search results.
    private func retagAllowed(_ p: String) -> Bool {
        rootKey(for: p) != nil && !PhotoLibrary.isPhotoPath(p)
            && !isUnderPausedFolder(p)
    }

    /// A tag batch could run if the pass made way for it. What a pass cannot clear by stopping (tags
    /// off, no tagger, the image functions still compiling, an index waiting to be rebuilt) must not
    /// count as a request that is due: the pass would be cancelled for it every few seconds.
    private var explicitTagsCanRun: Bool {
        imageTagsEnabled && engine?.tagger != nil && !neuralEngineHoldsMedia && !indexObsolete
    }

    /// Queue the untagged media among these search hits for a background re-tag, and arm a
    /// short debounce so the work starts after the user stops typing (each keystroke's results
    /// pass through here). Cheap: a few string checks over <= 60 hits on the main actor.
    private func enqueueRetagCandidates(_ hits: [SearchHit]) {
        guard imageTagsEnabled, engine?.tagger != nil else { return }
        let media: Set<String> = [FileKind.image.rawValue, FileKind.scan.rawValue, FileKind.video.rawValue]
        var added = false
        for h in hits where media.contains(h.kind)
            && (!ResultPath.isVirtual(h.path) || ResultPath.isShot(h.path))   // see requestTags
            && pendingRetag.count < Self.retagQueueCap
            && !retagSeen.contains(h.path)
            && OmniTagger.nameDerivedSnippet(h.snippet, path: h.path) {
            retagSeen.insert(h.path)
            pendingRetag.append(h.path)
            added = true
        }
        // Re-arm the kick whenever there is queued work, not only on new additions - a batch
        // that yielded to a search re-queues its files and relies on THIS to resume later.
        guard added || !pendingRetag.isEmpty else { return }
        retagKickTask?.cancel()
        retagKickTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(3))   // let the query settle first
            guard !Task.isCancelled else { return }
            self?.scheduleTagBackfill()
        }
    }

    /// Re-embed the next batch of queued media through the normal reconcile pipeline
    /// (`update(force:)` with the content-dedup shortcut bypassed), which rewrites their rows
    /// with tagged snippets. Runs ONLY when nothing else is: it takes the same
    /// fsReconcileInFlight slot as a watcher reconcile, so FS events buffer during a batch and
    /// real work always wins between batches. The GPU work itself is the engine's normal
    /// low-priority gate - an interactive search preempts per image.
    private func scheduleTagBackfill() {
        // !ocrRunActive, !indexObsolete: the same stand-downs the watcher
        // drain and the catch-up pass observe. This calls indexer.update() directly too, so it
        // took the GPU from a transcription and wrote into an index waiting to be rebuilt.
        guard !userPaused, !indexWritesBlocked, !isPaperRunning, !ocrRunActive, !neuralEngineHoldsMedia, !indexObsolete,
              imageTagsEnabled, !tagBackfillActive, !searching,
              indexState != .indexing, indexState != .paused,
              activeRoots.isEmpty, !fsReconcileInFlight, pendingFSPaths.isEmpty || explicitRetagSince != nil,
              let engine, engine.tagger != nil, let indexer, let store else { return }
        // Revalidate against LIVE roots: see retagAllowed.
        pendingRetag.removeAll { !retagAllowed($0) }
        // WITH THE REQUEST THEY BELONG TO. A pruned path's explicit request stayed set with nothing
        // to serve it, and enforceEventWaitLimit then cancelled every later pass for it, for good.
        explicitRetag.formIntersection(pendingRetag)
        if explicitRetag.isEmpty { explicitRetagSince = nil }
        guard !pendingRetag.isEmpty else { return }
        let batch = Array(pendingRetag.prefix(Self.tagBackfillBatch))
        pendingRetag.removeFirst(batch.count)
        let batchExplicit = explicitRetag.intersection(batch)
        explicitRetag.subtract(batch)
        if explicitRetag.isEmpty { explicitRetagSince = nil }
        var s = effectiveSettings()
        s.forceFreshEmbed = true   // dedup would hand a file its own untagged rows back
        s.hqMediaTags = true       // CWR 5-crop refinement: these are files the user is looking at
        indexer.resetCancelled()
        tagBackfillActive = true
        tagBackfillYieldedToSearch = false
        fsReconcileInFlight = true
        // WITH the roots, as the watcher reconcile passes them. Without them update() tested every
        // ancestor of a path against the ignore rules, down to "/", so a file under a folder named
        // Library, build or Caches ABOVE the indexed folder (iCloud Drive, the clipboard history)
        // read as ignored and was deleted from the index by the re-tag meant to improve it.
        let rootPaths = watcherRootPaths
        runsOutstanding += 1
        updateRunID &+= 1
        let runID = updateRunID
        Task.detached(priority: .utility) {
            indexer.update(paths: batch, settings: s, force: true, roots: rootPaths)
            let stopped = indexer.isCancelled
            // Which of the lazily queued files got their tags before any cancel: a picture's row
            // whose snippet no longer comes from its name. An explicit request had tags already,
            // so only its own completion could tell; it goes back whole.
            let tagged = Set(batch.filter { p in
                !batchExplicit.contains(p) && (store.storedChunks(path: p)?.first.map { !OmniTagger.nameDerivedSnippet($0.snippet, path: p) } ?? false)
            })
            await MainActor.run {
                guard runID == self.updateRunID else { return }   // let go by a switch; it dropped the queue
                self.runsOutstanding -= 1
                self.fsReconcileInFlight = false
                self.tagBackfillActive = false
                // ANY cancel, not only a search's: an Update Index, a kind switched, a hold or a
                // removal took a Generate Tags request with it, silently, and retagSeen kept the
                // lazy route from ever coming back for those files.
                if self.tagBackfillYieldedToSearch || stopped {
                    // The batch was cancelled to give a search the GPU: put back at the front the
                    // files it had not finished (the ones it did are tagged and stay done), and
                    // let the post-search enqueue path re-arm the kick.
                    self.tagBackfillYieldedToSearch = false
                    let unfinished = batch.filter { !tagged.contains($0) }
                    self.pendingRetag.removeAll { batch.contains($0) }
                    self.pendingRetag.insert(contentsOf: unfinished, at: 0)
                    // Still the user's request, not the lazy kind.
                    if !batchExplicit.isEmpty {
                        self.explicitRetag.formUnion(batchExplicit)
                        if self.explicitRetagSince == nil { self.explicitRetagSince = Date() }
                    }
                    // Work that queued behind the batch (file events, added or removed folders)
                    // goes now. Only the other branch drained it, so after a batch gave way to a
                    // search nothing ran until the next file event - a removed folder stayed
                    // searchable, a new one unindexed, a save unseen, for as long as that took.
                    self.drainDeferredAfterPass(store)
                } else {
                    self.refreshIndexStats(store)
                    // The re-tagged rows are already in the store: refresh the live results so
                    // the tags the user just "requested" by searching appear without another
                    // keystroke. The browser's Tags column too: it reads the rows, not the results.
                    self.refreshSearchAfterBackgroundChange()
                    self.reloadBrowserIfTouched(batch)
                    // Anything that queued while the batch ran (FS events, root changes) drains
                    // first; the chain's tail re-enters here for the next batch once idle again.
                    self.drainDeferredAfterPass(store)
                }
            }
        }
    }

    private func drainPendingFSChanges() {
        // !isPaperRunning: the watcher is stopped for the run, but events buffered before it was
        // stopped must stay buffered - a reconcile shares the Indexer and the levers with the suite.
        // !ocrRunActive for the same reason as catchUpPendingRoots: this calls indexer.update()
        // directly and never passes through startIndexing's stand-down. The `indexState != .paused`
        // check below does NOT cover an OCR run - beginOCRRun only pauses when indexing is already
        // running, and a run "usually starts at launch, BEFORE the crawl has begun", so the state
        // is .idle and a watcher event walks straight into the GPU alongside the transcription.
        // The paths stay buffered; endOCRRun drains them.
        if ocrRunActive, !pendingFSPaths.isEmpty, omniPerfEnabled {
            omniPerfLog("gpu-standdown fs-drain held paths=\(pendingFSPaths.count) (ocr run active)")
        }
        // !userPaused: the state can read .idle under the user's Pause (a pass winding down just
        // now, a switch), and only their Resume starts anything.
        guard !userPaused, !indexWritesBlocked, !isPaperRunning, !ocrRunActive, !neuralEngineHoldsText, !vectorSpaceDiffers,
              !pendingFSPaths.isEmpty, !fsReconcileInFlight, let indexer, let store else { return }
        // Globally paused: keep the events buffered (resume's pass completion re-drains them).
        // Running update() now would also hit the stale cancel and silently DROP the batch.
        // NOT WHEN IT IS PARKED FOR POWER. On battery, in Low Power Mode or hot, the big work
        // waits and "the watcher's few-file updates go on" (powerChanged). They did when the hold
        // began with nothing running, where the state stays idle, and not when it stopped a pass,
        // which parks `.paused`: a file saved on battery was then not indexed until the Mac was
        // plugged in. Every other stand-down and the user's Pause are refused above, and the
        // cancel that parked the pass is reset below.
        guard indexState != .paused || powerHold != nil else { return }
        // A PASS STILL OWNS THE INDEXER, running or winding down from a cancel: its completion drains
        // these. An OCR run ending or a Neural Engine stand-down lifting reaches here with the pass
        // not yet back, and the reset below cleared the cancel under it: its walkers already stopped,
        // it read as finished and swept every file they had not reached out of the index.
        guard indexState != .indexing, activeRoots.isEmpty else { return }
        indexer.resetCancelled()   // a stale cancel from a removal/restart chain must not kill this batch
        // Only what still belongs to an indexed, unpaused folder - or is gone, since deleting its
        // rows is the only work left for it. A folder removed or paused while its events waited
        // (behind a pass, a pause, an OCR run) kept them here, and update() re-embedded the files
        // of a removed folder: a path under no root passes its admission gate, and no later pass
        // looks outside its own roots, so they stayed searchable and counted for good.
        // String checks first: the stat is only for the few that fail them, never per queued path
        // on the main thread.
        // A move's new path even if its folder is paused, and the files in it a cancelled batch still
        // owes: the batch only reuses what was embedded, and with the old path going through alone a
        // paused folder lost its rows.
        let keyOf = rootKeyLookup()
        var touched = Set<String>()   // the folders this batch is in, for their rings
        let drained = Array(pendingFSPaths.filter { p in
            let key = keyOf(p)
            guard (key != nil && !isUnderPausedFolder(p))
                || Darwin.access(p, F_OK) != 0 || folderMoves.contains(where: { RootScope.covers($0.new, p) }) else { return false }
            if let key { touched.insert(key) }
            return true
        })
        pendingFSPaths.removeAll()
        let later = owedFSPaths.intersection(drained); owedFSPaths.removeAll()
        reconcilingNames = arrivingNames; arrivingNames.removeAll()
        guard !drained.isEmpty else { fsEventsWaitingSince = nil; reconcilingNames.removeAll(); return }
        let waitedSince = fsEventsWaitingSince ?? Date()
        fsEventsWaitingSince = nil
        reconcilingPaths = Set(drained)
        let eid = pendingFSEventId; pendingFSEventId = 0
        let settings = effectiveSettings()
        activeRoots.formUnion(touched)
        fsReconcileInFlight = true
        startRateSampler()   // show throughput during the background reconcile too, not only full passes
        // A reconcile that is still running after 2 s is shown as work in progress: "Updating..."
        // in Settings, which read per-folder progress, and a finished pass leaves every folder at
        // done == total, so a 95 s drag-in said "Up to date" and offered "Update", which cancelled
        // it. Not sooner: a save's reconcile is over before it is seen. The sidebar shows the
        // folder's count, which the stats tick keeps climbing (a reconcile has no total for a ring).
        reconcileToken &+= 1
        let token = reconcileToken
        Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard let self, self.fsReconcileInFlight, self.reconcileToken == token else { return }
            if !self.reconcileShowsProgress { self.reconcileShowsProgress = true }
        }
        let rootPaths = watcherRootPaths
        runsOutstanding += 1
        updateRunID &+= 1
        let runID = updateRunID
        Task.detached(priority: .utility) {
            let outcome = indexer.updateOutcome(paths: drained, later: later, settings: settings, roots: rootPaths)
            let changed = outcome.changed, settled = outcome.settled, owed = outcome.owed
            let cancelled = indexer.isCancelled
            await MainActor.run {
                guard runID == self.updateRunID else {   // let go by a switch: abandonStuckUpdateRun
                    let keyOf = self.rootKeyLookup()
                    self.pendingFSPaths.formUnion((drained + owed).filter {
                        !settled.contains($0) && (keyOf($0) != nil || Darwin.access($0, F_OK) != 0)
                    })
                    self.owedFSPaths.formUnion(owed)
                    self.fsEventsWaitingSince = self.fsEventsWaitingSince ?? waitedSince
                    if let store = self.store { self.drainDeferredAfterPass(store) }
                    return
                }
                // A cancelled batch (a folder removal or a restart chain) did not finish: put its
                // paths back and keep the checkpoint, or its edits stay stale until next launch.
                // Paths no longer under a root are dropped, so a removed folder is not re-indexed.
                if cancelled {
                    // A path that is gone is kept even outside every root: its only work is deleting
                    // rows, which is what a moved folder's old path is waiting for. Not one the batch
                    // settled, and with the files it still owes (Indexer.UpdateOutcome): each retry
                    // is smaller than the last, or a batch longer than the wait limit never ends.
                    let keyOf = self.rootKeyLookup()
                    self.pendingFSPaths.formUnion((drained + owed).filter {
                        !settled.contains($0) && (keyOf($0) != nil || Darwin.access($0, F_OK) != 0)
                    })
                    self.owedFSPaths.formUnion(owed)
                    // Still waiting since they first arrived. Re-queued with no date, they were
                    // invisible to the events wait limit and sat behind the whole next pass.
                    self.fsEventsWaitingSince = min(self.fsEventsWaitingSince ?? waitedSince, waitedSince)
                    self.pendingFSEventId = max(self.pendingFSEventId, eid)
                    self.arrivingNames.formUnion(self.reconcilingNames)   // queued again with them
                    self.fsDrainThenResume = false   // the drain below takes the waiting events
                } else {
                    if eid > 0 { self.eventCheckpoint = String(eid) }
                    self.settleFolderMoves(in: drained, store: store)
                }
                self.runsOutstanding -= 1
                self.reconcilingPaths.removeAll()
                self.reconcilingNames.removeAll()
                self.reconcileToken &+= 1
                if self.reconcileShowsProgress { self.reconcileShowsProgress = false }
                self.activeRoots.subtract(touched)
                // ONLY WHEN IT CHANGED SOMETHING. markIndexed writes the index's meta table, and
                // with the index inside a watched folder (a moved index, a home-folder root) that
                // write was the next event: a reconcile every ~1.5 s for as long as the app ran,
                // each rescanning the stats and re-running the search (measured, 40 a minute idle).
                if changed || cancelled {
                    self.markIndexed(store)   // a reconcile brought the index current just now
                    self.refreshIndexStats(store)
                    self.refreshSearchAfterBackgroundChange()
                    self.reloadBrowserIfTouched(drained)
                }
                self.fsReconcileInFlight = false
                // Work queued while this reconcile ran (folder removals, a deferred full pass,
                // added roots, more FS events) drains in one place, in fixed priority.
                self.drainDeferredAfterPass(store)
                self.refitFolderMapIfPending()
            }
        }
    }

    /// Pause indexing. Files embedded so far are kept; resume continues from there.
    /// .pause, so a batch the tower has already finished is stored rather than thrown away.
    /// This is the call an OCR run makes, which is the most frequent cancel in the app.
    func pauseIndexing() { indexer?.cancel(.pause) }

    /// Something writing the index that the user can pause: a full pass, a folder's catch-up, or a
    /// watcher reconcile. The menu item and Settings asked `isIndexing` alone, so the first index
    /// of a newly added folder - a catch-up, for hours on a big one - could not be paused at all.
    var canPauseIndexing: Bool { isIndexing || !activeRoots.isEmpty || fsReconcileInFlight }

    /// The user's Pause. A full pass pauses itself on completion; a catch-up or reconcile does not
    /// (its completion re-queues and restarts it), so the state is set here, which is what every
    /// restart path checks. Resume is startIndexing, whose pass covers the queued folders.
    func userPauseIndexing() {
        if isIndexing { userPaused = true; pauseIndexing(); return }
        guard canPauseIndexing else { return }
        userPaused = true
        indexState = .paused
        indexer?.cancel(.pause)
    }

    /// The user's Resume, Update, Index and Reindex. The only way out of the user's Pause: every
    /// other caller of startIndexing is a restart the app makes on its own (an OCR run ending, a
    /// power hold lifting, a hold released, a deferred chain), and those leave a paused index
    /// paused.
    func resumeIndexing() {
        userPaused = false
        startIndexing()
    }

    /// The user's Pause, as distinct from a stand-down (an OCR run, a power hold, a hold taken by
    /// withIndexingStopped, the benchmark) that resumes by itself. A cancelled pass used to end
    /// `.paused` whatever had cancelled it, so a restart that arrived while the pass was still
    /// winding down (startIndexing returns while the state is still `.indexing`) was dropped and
    /// the index stayed paused for good: no file event drained, no folder caught up, nothing said
    /// why. Seen on a real Mac after an afternoon of agent traffic (index.md, "The index that
    /// paused itself").
    private(set) var userPaused = false
    /// Index runs launched and not yet back on the main actor: the full pass (counted from before
    /// its prelude), a catch-up, a watcher reconcile, a tag batch. The proof the watchdog needs:
    /// with none outstanding, a flag that claims work in flight is one nothing will ever clear.
    @ObservationIgnored private var runsOutstanding = 0
    /// `.paused` with neither the user's Pause nor a stand-down behind it: nothing will ever lift it,
    /// and a folder added later is refused by it. Each place that lets a hold go checks this.
    private var parkedWithNoOwner: Bool { indexState == .paused && !userPaused && !indexStandingDown }
    /// A stand-down holding indexing that will restart it when it lifts.
    private var indexStandingDown: Bool {
        ocrRunActive || neuralEngineHoldsText || powerHold != nil || indexWritesBlocked || isPaperRunning
    }

    /// Set once the app is terminating so no new index pass starts after quiesceForQuit. Without it,
    /// quiesceForQuit's cancel() could be undone by the next pass's resetCancelled() (a catch-up or
    /// FS-reconcile re-kicked from a completion) re-entering MLX during the few milliseconds before
    /// the process exits. The guarded entry points below all early-return while this is true.
    private var isTerminating = false
    /// Holds taken by withIndexingStopped. While any is held, nothing starts writing the index.
    private var indexingHolds = 0
    private var indexWritesBlocked: Bool { isTerminating || indexingHolds > 0 }

    /// Stop every writer of the index (the pass, a watcher reconcile, a tag batch, a folder
    /// catch-up), run `body` with none of them running and none able to start, then resume
    /// indexing. For changes that must not race a pass: a model swap, a purge, a prune. False,
    /// without running `body`, when the writers had not stopped after a minute.
    /// Poll until no writer is running, or the time is up. NOT Task.sleep: inside a cancelled task
    /// that returns at once, and a wait that is a correctness guard must not be shortened by
    /// whoever cancelled its caller.
    private func waitUntilIndexWorkStops(seconds: Double) async {
        let deadline = Date().addingTimeInterval(seconds)
        while isIndexWorkInFlight, Date() < deadline {
            await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) { c.resume() }
            }
        }
    }

    @discardableResult
    private func withIndexingStopped(_ body: () async -> Void) async -> Bool {
        indexingHolds += 1
        defer {
            indexingHolds -= 1
            if indexingHolds == 0 {
                flushHeldRemovals()
                if canIndex { startIndexing() } else {
                    // The last source went during the hold: no pass is coming to end the park, and
                    // the removal that waited behind this hold is all that is left to run.
                    if parkedWithNoOwner { indexState = .idle }
                    if phase == .ready, !isIndexWorkInFlight, let store { drainDeferredAfterPass(store) }
                }
            }
        }
        indexer?.cancel()
        // isIndexWorkInFlight, not isIndexing: a watcher reconcile, a tag batch or a folder
        // catch-up never sets indexState, and each writes the store.
        await waitUntilIndexWorkStops(seconds: 60)
        guard !isIndexWorkInFlight else {
            omniPerfLog("indexing hold timed out: state=\(indexState) roots=\(activeRoots.count) reconcile=\(fsReconcileInFlight)")
            return false
        }
        await body()
        return true
    }

    /// Stop indexing for a quit and stamp the row sidecar (bounded at 5 s). The quit handler
    /// (AppDelegate.applicationShouldTerminate) then calls `_exit(0)` immediately, which skips
    /// MLX's C++ teardown altogether, so nothing waits for the indexing worker to leave MLX.
    func quiesceForQuit() {
        isTerminating = true
        indexer?.cancel()
        // A clean quit: a long read in flight is not what stopped the app (ExtractionQuarantine).
        indexer?.quarantine.clearJournal()
        store?.flushIdentifiersBeforeExit(timeout: 2)
        serving.shutdown()      // the CLI socket file goes with the app (a crash leaves it; launch clears it)
        // See VectorStore.stampRowSidecarBeforeExit: without it, the next launch of a large index
        // that was being written to reads every row out of SQLite.
        let t0 = Date()
        let finished = store?.stampRowSidecarBeforeExit(timeout: 5) ?? true
        omniPerfLog(String(format: "quit row-stamp %.0fms finished=%@", -t0.timeIntervalSinceNow * 1000,
                           finished ? "yes" : "no"))
    }

    // MARK: - Profiling

    static var appVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }
}

// MARK: - Test seams

/// What PerfScript and the `-omni.test.*` launch arguments reach: states too narrow to hit by hand,
/// made on purpose. Launch arguments live in the argument domain, so nothing a user can set.
extension AppModel {
    nonisolated static func testArgument(_ name: String) -> Any? {
        UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.test." + name]
    }
    static var testRefusalsLeft: Int = (testArgument("refuseOpen") as? String).flatMap(Int.init) ?? 0
    static var testFailEngineLoad = false

    /// The rest of the window's state, for PerfScript's `dumpui`.
    func perfDump() -> [String: Any] {
        [
            "phase": "\(phase)",
            "navBack": navBack.map { $0.fileQuery?.url.path ?? $0.rawQuery },
            "navForward": navForward.map { $0.fileQuery?.url.path ?? $0.rawQuery },
            "navCurrent": navCurrent.map { $0.fileQuery?.url.path ?? $0.rawQuery } ?? "",
            "searching": searching,
            "fileQueryPath": fileQuery?.url.path ?? "",
            "fileQuerySource": fileQuery?.sourcePath ?? "",
            "browsedPhotoSource": browsedPhotoSource?.key ?? "",
            "filterFolderNames": filterFolderNames,
            "filterTags": filterTags,
            "chips": searchTokens.map(\.queryText),
            "pendingFS": Array(pendingFSPaths),
            "pendingCatchUp": pendingCatchUpRoots.map(\.path),
            "heldBy": fsChangesHeldBy ?? "",
            "userPaused": userPaused,
            "indexState": "\(indexState)",
            "supportsImages": supportsImages,
            "audioSupported": audioSupported,
            "kinds": settings.enabledKinds.map(\.rawValue),
            "activeRoots": Array(activeRoots),
            "reconcile": fsReconcileInFlight,
            "runsOutstanding": runsOutstanding,
            "historyCount": searchHistory.count,
            "lastHistoryRunQuery": lastHistoryRunQuery ?? "",
            "fitting": folderProjectionFitting,
            "paperPhase": paperPhase,
            "developerMode": developerMode,
            "shareResults": shareProfilingResults,
            "owed": store?.owedRemovals ?? [],
            "roots": roots.map(\.path),
            "recentsSig": recentsScope?.sig ?? "",
            "previewURL": previewURL?.path ?? "",
            "pendingRetag": pendingRetag,
            "explicitRetag": Array(explicitRetag),
            "storePhase": storePhase.map { "\($0)" } ?? "",
        ]
    }

    /// `testseam:<name>[:<arg>]`.
    func perfSeam(_ raw: String) {
        let parts = raw.split(separator: ":", maxSplits: 1).map(String.init)
        let arg = parts.count > 1 ? parts[1] : ""
        switch parts.first ?? "" {
        case "enginefail": Self.testFailEngineLoad = arg == "on"
        case "obsolete": indexObsolete = arg == "on"   // what a weights change does until the rebuild starts
        case "localnet":   // what the browser reports with Local Network access denied (no TCC prompt to answer)
            link.discoveryIssueForTest = arg == "off" ? nil : LinkNode.localNetworkDenied
        case "mapreset":   // no cached layout, so the next selection fits
            let u = URL(fileURLWithPath: arg, isDirectory: true)
            projectionCache[u] = nil; projectionCacheOrder.removeAll { $0 == u }
        case "bgrefresh": refreshSearchAfterBackgroundChange()   // what a reconcile's end does
        case "updateindex": resumeIndexing()   // Update Index
        case "previewphoto": showPreview(path: "photos://x/y/z.png")
        case "previewnil": showPreview(nil as URL?)
        case "gentagscancel":   // Generate Tags on every picture, then Update Index before the batch has started
            let names = (try? FileManager.default.contentsOfDirectory(atPath: arg)) ?? []
            requestTags(names.filter { $0.hasSuffix(".png") }.sorted().map { arg + "/" + $0 })
            resumeIndexing()
        case "searchgone":   // a search in flight, then the store goes away and another search arrives
            query = arg; rawQuery = arg
            search()
            let open = store
            store = nil
            search()
            store = open
        case "reloadgpu": Task { await self.reloadEngine(forGPUTowers: true) }   // what leaving the Neural Engine runs
        case "overdue":   // file events that have waited past the limit
            pendingFSPaths.insert(arg)
            fsEventsWaitingSince = Date(timeIntervalSinceNow: -3600)
        case "overduepause":   // the limit's cancel, then the user's Pause, in one turn
            pendingFSPaths.insert(arg)
            fsEventsWaitingSince = Date(timeIntervalSinceNow: -3600)
            userPauseIndexing()
            enforceEventWaitLimit()
        case "paperhold":   // what the benchmark's flag and its resume do, without its run
            isPaperRunning = arg == "on"
            if arg != "on" { resumeAfterPaperRun(wasIndexing: false) }
        case "hangcrawl": indexer?.crawlHangForTest = Double(arg)
        case "holdfor":   // a writer that outlasts the hold: every Apply and purge sees a run still out
            fsReconcileInFlight = true; runsOutstanding += 1
            let s = Double(arg) ?? 90
            DispatchQueue.main.asyncAfter(deadline: .now() + s) {
                MainActor.assumeIsolated {
                    self.fsReconcileInFlight = false; self.runsOutstanding -= 1
                    if let store = self.store { self.drainDeferredAfterPass(store) }
                }
            }
        default: omniPerfLog("testseam: unknown \(raw)")
        }
    }
}

/// PhotoKit's change notification needs an NSObject; AppModel is an @Observable class that cannot
/// be one. A one-line shim keeps the model free of the inheritance.
final class PhotoChangeObserver: NSObject, PHPhotoLibraryChangeObserver {
    private let onChange: @Sendable () -> Void
    init(onChange: @escaping @Sendable () -> Void) { self.onChange = onChange }
    func photoLibraryDidChange(_ changeInstance: PHChange) { onChange() }
}
