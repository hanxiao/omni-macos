import AppKit
import Foundation
import OmniKit
import PDFKit
import SwiftUI
import UniformTypeIdentifiers

/// Drives one OCR run: loads the model on demand, renders page thumbnails, streams a page's
/// Markdown as it decodes, and keeps the finished pages addressable.
///
/// Pages decode in GROUPS, sized to the machine by `OCRBatchPlan` and overridable in Settings.
/// Every page in a group streams, so a group is not a batch job with a progress bar: the reader
/// still watches text arrive on the page they are on. The process pool is not used here - it holds
/// one copy of the weights per worker, so it is a win only on a machine that did not need one.
///
/// ## Why page text lives outside `pages`
///
/// Streaming rewrites the visible page's Markdown 24 times a second. If that string lived in the
/// `Page` struct, every one of those writes would touch `pages` - and under Observation that
/// invalidates every view that reads `pages`, which is the whole thumbnail rail. A 200-page
/// document would rebuild 200 rows 24 times a second to show text in a completely different view.
/// `texts` is a parallel array so the hot write touches only what actually displays it; `pages`
/// changes two or three times per page, when its state does.
@MainActor
@Observable
final class OCRSession {

    /// The session the window owns, for `PerfScript`'s OCR steps.
    private(set) static weak var current: OCRSession?
    init() { if Self.current == nil { Self.current = self } }

    enum Phase: Equatable {
        case empty
        case needsModel
        case loading
        case running
        case finished
        case failed(String)
    }

    /// `stopped` is a page the run never reached: still in the document, no longer in the queue.
    /// Without it, stopping left pages `.pending` and the next drop's run walked the queue from the
    /// beginning - so dropping one new file quietly resumed the document someone had just stopped
    /// and did the new one after it.
    ///
    /// `closed` is a page of a tab that was closed. Its id stays (`closeDocument`), and it counts for
    /// nothing: marked `.failed` it stayed in the readout's total, which said "40 of 43".
    enum PageState: Equatable { case pending, running, done, failed, stopped, closed }

    /// One dropped file. A multi-page PDF is ONE tab whose pages run continuously inside it;
    /// several files are several tabs, the way Preview opens them.
    struct Document: Identifiable, Equatable {
        let id: Int
        var name: String
        var pageIDs: [Int]
    }

    enum Source: Equatable {
        case none
        case file(URL)
        case pdfPage(URL, Int)
    }

    /// Everything about a page EXCEPT its text - see the note on `texts` above.
    struct Page: Identifiable, Equatable {
        let id: Int                    // 0-based index within the run
        var label: String              // "Page 3" or a file name for image drops
        /// What the navigator prints under the thumbnail. A page rail is already a list of pages,
        /// so it says "3" the way Preview's does; `label` stays the spoken form.
        var caption: String = ""
        var thumbnail: NSImage?
        /// Where the page came from, so Quick Look can show the original at full size.
        var source: Source = .none
        var state: PageState = .pending
        /// Came back from the transcript cache rather than from a decode. The counters below are
        /// zero for such a page and must not be read as a measurement of anything.
        var restored: Bool = false
        /// The decode was cut short by a stop, so the text is however far it got. Kept on screen,
        /// never written to the cache - see `cacheStore`.
        var truncatedByStop: Bool = false
        /// Which drop this page arrived in. The readout counts within a batch, so opening a second
        /// file does not renumber the run the reader is watching.
        var batch: Int = 0
        var tokens: Int = 0
        var seconds: Double = 0
        var tokensPerSecond: Double = 0
    }

    /// Tunables the OCR settings tab writes and a run reads.
    ///
    /// Defaults are the measured ones, not conservative guesses: k = 3 is the peak of the
    /// speculation curve (173/196/200/199/190/183 tok/s at k = 1..6) and the loop guard is what
    /// stops a degraded page decoding to the token budget. The settings exist so those can be
    /// checked on a particular document, not because another value is expected to be better.
    enum Settings {
        static var draftLength: Int {
            get {
                let stored = UserDefaults.standard.integer(forKey: "omni.ocr.draftLength")
                return stored == 0 ? 3 : min(max(stored, 1), 8)
            }
            set { OmniPrefs.set(newValue, forKey: "omni.ocr.draftLength") }
        }

        static var loopGuard: Bool {
            get { UserDefaults.standard.object(forKey: "omni.ocr.loopGuard") as? Bool ?? true }
            set { OmniPrefs.set(newValue, forKey: "omni.ocr.loopGuard") }
        }

        /// How many pages decode together. 0 means "as many as this Mac can hold".
        ///
        /// Measured on a 40-page scan: 194 aggregate tok/s one page at a time, 295 at 11 pages,
        /// 401 at 32. A width below 8 is a LOSS - a narrow batch gives up speculative decoding and
        /// the routed experts have not started to amortise yet - so Automatic never picks one, but
        /// an explicit choice is honoured as asked, including 1 for the page-at-a-time path.
        static var batchWidth: Int {
            get {
                let stored = UserDefaults.standard.integer(forKey: "omni.ocr.batchWidth")
                return stored <= 0 ? 0 : min(stored, 32)
            }
            set { OmniPrefs.set(newValue, forKey: "omni.ocr.batchWidth") }
        }

        /// Always the model's own prompt. `nil` is what `transcribeAuto` expects for it.
        ///
        /// THE PROMPT IS NOT A SETTING. It was an editable box until measurement showed the model
        /// does not act on what is in it: jina-ocr-v1 is trained with one assigned prompt per
        /// dataset over a fixed set of tasks, so an instruction it was not trained on falls back to
        /// full-page parsing. Five prompts were tried on two documents - translate to English,
        /// plain text with no Markdown, title only, tables only, and the default with its own table
        /// line changed from HTML to Markdown. None changed the task; the strongest effect was a
        /// 3094 to 2828 byte drift with the page still fully transcribed.
        ///
        /// A stored value from the old box is deliberately not read. Honouring it with no UI left
        /// would perturb decoding invisibly, with no way to get back to the default.
        static var prompt: String? { nil }
    }

    /// How the transcription is displayed. Lives here rather than in the view so it survives
    /// toggling back to search: `OCRView` is torn down when the mode flips, and any `@State` in it
    /// goes with it.
    enum ViewMode: String, CaseIterable, Identifiable {
        // Source, formatted, both - in that order, because that is the order of the work: read
        // what the model wrote, check how it sets, put them side by side when they disagree.
        case raw, rendered, split, triple
        var id: String { rawValue }
        var label: String {
            switch self {
            case .raw: return String(localized: "Raw Text", comment: "OCR toolbar, View picker: show the transcription as its Markdown source")
            case .rendered: return String(localized: "Markdown", comment: "OCR toolbar, View picker: show the transcription as formatted Markdown")
            case .split: return String(localized: "Dual", comment: "OCR toolbar, View picker: source and formatted text side by side (two panes)")
            case .triple: return String(localized: "Page, Source, Markdown", comment: "OCR toolbar, View picker: three panes side by side, the page's picture, the source and the formatted text")
            }
        }
        var symbol: String {
            switch self {
            // A matched semantic triple: plain text, rich text, a split. The raw pane shows the
            // document's plain-text source, not a code listing, so `</>` was the wrong idea.
            case .raw: return "doc.plaintext"
            case .rendered: return "doc.richtext"
            case .split: return "rectangle.split.2x1"
            case .triple: return "rectangle.split.3x1"
            }
        }
    }

    private(set) var phase: Phase = .empty
    private(set) var pages: [Page] = [] {
        didSet {
            syncSources(states: oldValue)
            if hasPages == pages.isEmpty { hasPages = !pages.isEmpty }
            syncCompleted()
        }
    }
    /// `!pages.isEmpty`, for the window: reading `pages` to ask that re-ran the whole window body
    /// - and rebuilt the OCR workspace under it - on every page state change and thumbnail.
    private(set) var hasPages = false
    private(set) var documents: [Document] = [] { didSet { syncCompleted() } }
    /// Which tab is on screen. Follows the file being transcribed until the user picks one.
    /// The id of the tab on screen, never its index. The two used to be conflated: the tab bar
    /// passed `doc.id` to functions that indexed `documents` with it, so once a close made the
    /// two diverge, clicking one tab brought up another.
    private(set) var selectedDocumentID = 0 { didSet { syncCompleted() } }
    private(set) var userPinnedDocument = false
    /// Decoded Markdown per page, parallel to `pages`.
    private(set) var texts: [String] = [] { didSet { syncSources(texts: oldValue) } }
    /// The tab on screen, for the toolbar and the share sheet. Stored and set by `open`, it followed
    /// the last drop and named a file other than the one being read.
    var documentName: String { visibleDocument?.name ?? "" }

    /// Source first. What comes out of a transcription run is Markdown, and the thing a person
    /// wants from it is usually that text - the formatted view is the check, not the product.
    var mode: ViewMode = .raw
    /// Drives Quick Look. On the session rather than in a view because the page navigator and the
    /// preview now live in different views - see the inspector's placement in ContentView.
    var previewing: URL?
    /// The user's revision of a document's Markdown, once they have made one, and how it stands
    /// against the pages and against a file. One value, because this is the only copy of what they
    /// typed: reopening the document restores the model's text from the cache, not theirs, so Close,
    /// Start Over and Quit have to be able to ask whether anything would be lost.
    ///
    /// Keyed by TAB, not by page. The panes render one continuous document, so the thing a person
    /// edits and the thing they copy are the same string; a per-page dictionary would mean the raw
    /// pane showed a document that no single buffer corresponded to. Per tab because tabs are now
    /// how documents accumulate - a single buffer would have shown one tab's edit under another's
    /// name the moment a second file was dropped.
    private struct TranscriptEdit {
        var text: String
        /// Split on its page rules, so the panes do not re-split on every frame.
        var sections: [String]
        /// The pages `text` already contains: every page that was done when it was last written.
        /// A page that finishes AFTER the edit (a stopped page clicked back into the queue) is not
        /// in it, and used to be invisible - in the panes, in Copy and in Save - because the edit
        /// was the whole document. Such pages follow the edit instead, in page order.
        var base: Set<Int>
        /// What the tab read before the first keystroke. Typed back to this, nothing would be lost.
        let original: String
        /// What Save last wrote. Copy and Share are not a save: nothing says they arrived anywhere.
        var saved: String?
        var isUnsaved: Bool { text != original && text != saved }
    }
    private var edits: [Int: TranscriptEdit] = [:] { didSet { syncCompleted() } }

    var documentEdit: String? { visibleDocument.flatMap { edits[$0.id]?.text } }
    private var editSections: [String] { visibleDocument.flatMap { edits[$0.id]?.sections } ?? [] }

    /// Pages of the visible tab that are not in its edit, in the form `sectionIDs` lists pages.
    private var pagesAfterEdit: [Int] {
        guard let doc = visibleDocument, let base = edits[doc.id]?.base else { return [] }
        return doc.pageIDs.filter { id in
            guard !base.contains(id), pages.indices.contains(id) else { return false }
            switch pages[id].state {
            case .done: return true
            case .running: return !texts[id].isEmpty
            case .failed, .pending, .stopped, .closed: return false
            }
        }
    }

    /// Whether any open tab holds an edit nothing has saved. For the quit path, which has to ask
    /// before it exits (`reviewUnsavedEdits`).
    var hasUnsavedEdits: Bool { documents.contains { hasUnsavedEdit($0.id) } }
    private func hasUnsavedEdit(_ id: Int) -> Bool { edits[id]?.isUnsaved ?? false }

    /// A question about unsaved edits is on screen.
    @ObservationIgnored private(set) var reviewingEdits = false

    /// The standard save prompt, for every tab in `ids` (nil: all of them) that would lose an edit,
    /// one at a time and each brought forward so the reader sees what they are being asked about.
    /// `done(true)` means all were answered, by a save or by Don't Save, and those edits are gone;
    /// Cancel at the prompt or at the save panel is `done(false)` with nothing changed.
    func reviewUnsavedEdits(in ids: [Int]? = nil, then done: @escaping @MainActor (Bool) -> Void) {
        guard !reviewingEdits else { return done(false) }
        reviewingEdits = true
        let left = (ids ?? documents.map(\.id)).filter(hasUnsavedEdit)
        reviewNext(left[...], discarding: []) { [weak self] proceed in
            self?.reviewingEdits = false
            done(proceed)
        }
    }

    private func reviewNext(_ left: ArraySlice<Int>, discarding: [Int],
                            _ done: @escaping @MainActor (Bool) -> Void) {
        guard let id = left.first else {
            for id in discarding { edits[id] = nil }
            return done(true)
        }
        guard let doc = documents.first(where: { $0.id == id }) else {
            return reviewNext(left.dropFirst(), discarding: discarding, done)
        }
        selectDocument(id: id)
        let alert = NSAlert()
        alert.messageText = String(localized: "Do you want to save the changes you made to \u{201C}\(doc.name)\u{201D}?", comment: "Alert on closing an edited transcription: the system's standard save question. Placeholder: the document's file name")
        alert.informativeText = String(localized: "Your changes will be lost if you don\u{2019}t save them.", comment: "Alert on closing an edited transcription, second line: the system's standard wording")
        alert.addButton(withTitle: String(localized: "Save\u{2026}", comment: "Button of the save-changes alert: opens the save panel"))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Button of an alert or sheet: leave things as they are"))
        let dontSave = alert.addButton(withTitle: String(localized: "Don\u{2019}t Save", comment: "Button of the save-changes alert: close and lose the edits (the system's standard wording)"))
        dontSave.keyEquivalent = "d"
        dontSave.keyEquivalentModifierMask = .command
        let answered: @MainActor (NSApplication.ModalResponse) -> Void = { [weak self] response in
            guard let self else { return done(false) }
            switch response {
            case .alertFirstButtonReturn:
                alert.window.orderOut(nil)   // one sheet at a time: the save panel goes on the same window
                self.saveVisibleDocument { saved in
                    if saved { self.reviewNext(left.dropFirst(), discarding: discarding, done) } else { done(false) }
                }
            case .alertThirdButtonReturn:
                self.reviewNext(left.dropFirst(), discarding: discarding + [id], done)
            default:
                done(false)
            }
        }
        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) {
            alert.beginSheetModal(for: window) { response in MainActor.assumeIsolated { answered(response) } }
        } else {
            answered(alert.runModal())
        }
    }

    /// The current page: what the navigator highlights and what the panes scroll to. It follows
    /// the page being decoded until the user picks one, then stays put - a document that scrolls
    /// itself out from under the reader is not readable.
    private(set) var selection: Int?
    private(set) var userPinnedSelection = false
    private var runningIndex: Int?
    private var lastDoneIndex: Int?

    /// Live figures for the floating readout.
    ///
    /// The rate is the run's AGGREGATE: every token this run has produced over the wall clock it
    /// has been decoding, which is the figure batching moves. A per-page rate would read as a
    /// collapse the moment pages decode together - one slot of 32 produces ~13 tok/s on its own
    /// while the run does 400 - and that is the same number the measurements in CLAUDE.md quote.
    private(set) var currentTokensPerSecond: Double = 0
    private var decodeStart: Date?
    private var settledTokens = 0
    private var liveTokens: [Int: Int] = [:]
    private(set) var elapsed: Double = 0
    /// Pages with text, in every tab still open. Read off the pages: a counter bumped where a page
    /// settled counted failures on one path, and never fell when a tab closed.
    private(set) var completedPages: Int = 0
    /// Whether the tab on screen has anything to give, for the toolbar and the menus that gate Copy,
    /// Save and Share on it. A stored Bool: read as a count, they re-rendered - and AppKit re-laid out
    /// the toolbar - once per page.
    private(set) var hasCompletedPages = false

    private func syncCompleted() {
        let done = pages.reduce(0) { $1.state == .done ? $0 + 1 : $0 }
        if completedPages != done { completedPages = done }
        let any = visibleDocument.map { doc in
            edits[doc.id] != nil || doc.pageIDs.contains { pages.indices.contains($0) && pages[$0].state == .done }
        } ?? false
        if hasCompletedPages != any { hasCompletedPages = any }
    }
    /// The readout is a status toast, not permanent chrome: it stays for the run and a few seconds
    /// after, then gets out of the way of the text it was reporting on.
    private(set) var readoutVisible = false
    /// Determinate progress while the OCR weights materialise, sampled the same way the launch
    /// screen samples the embedding model: live GPU allocation against the bytes the build's own
    /// manifest says it will take. Nil when there is no honest denominator, which leaves the
    /// indeterminate spinner rather than drawing a bar that is only an animation.
    private(set) var loadProgress: Double?
    /// Bumped on every streamed update. The panes follow the tail off this rather than off the
    /// text itself, so the scroller does not have to observe a string that changes 24 times a
    /// second just to know that it did.
    private(set) var streamTick = 0
    // MARK: - Find in document
    //
    // The toolbar's search field means something different here. Searching the vector index while
    // looking at a transcript is answering a question nobody asked; what a reader wants is Preview's
    // find - the matches marked where they are, and a way to step through them.

    /// The find query. Plain substring, case-insensitive: this is find-in-page, not the semantic
    /// search the same field runs everywhere else, and a reader looking for "P022" means that text.
    var find = "" {
        didSet {
            guard find != oldValue else { return }
            activeMatch = 0
            findLeads = !find.isEmpty
            rebuildMatches()
        }
    }
    /// The last thing that moved the reader was find, not a page click: the navigator marks the
    /// match's page, as Preview's sidebar does. It sat on the page the run left it at while the
    /// text jumped to a match pages away (full test 2026-11-03).
    private var findLeads = false
    /// Section id and the count of matches in it, in reading order.
    private(set) var matchSections: [Int] = []
    private(set) var matchCount = 0
    private(set) var activeMatch = 0

    /// Which section the active match is in, so the panes can scroll to it.
    var activeMatchSection: Int? {
        guard matchCount > 0, activeMatch < matchSections.count else { return nil }
        return matchSections[activeMatch]
    }

    func stepMatch(by delta: Int) {
        guard matchCount > 0 else { return }
        activeMatch = (activeMatch + delta + matchCount) % matchCount
        findLeads = true
    }

    /// Recomputed when the query changes and as sections finish, so a match in a page that is
    /// still decoding appears the moment its text does.
    func rebuildMatches() {
        guard !find.isEmpty else { matchSections = []; matchCount = 0; return }
        var sections: [Int] = []
        for id in sectionIDs {
            let text = sectionText(id)
            var from = text.startIndex
            while let r = text.range(of: find, options: .caseInsensitive, range: from ..< text.endIndex) {
                sections.append(id)
                from = r.upperBound
                if r.upperBound == text.endIndex { break }
            }
        }
        matchSections = sections
        matchCount = sections.count
        if activeMatch >= matchCount { activeMatch = 0 }
    }

    /// A problem that should not cost the user the document they are looking at - an unsupported
    /// drop, say. Shown as a transient chip; `phase` only goes to `.failed` when there is nothing
    /// left to show.
    private(set) var notice: String?
    private(set) var noticeSymbol = "exclamationmark.triangle"

    /// Pages already finished when the current run started. The readout is about the work the
    /// reader just asked for, so a document with pages transcribed earlier must not open at
    /// "2 of 3" with two of them already counted. Re-queuing a page from its thumbnail moves it
    /// out of `.done`, which drops it from here and puts it back in the count, and a file dropped
    /// mid-run was never in it - both land in the readout, which is what the reader expects.
    private var preSettled: Set<Int> = []

    private func isSettled(_ p: Page) -> Bool { p.state == .done || p.state == .failed }
    /// Finished before this run AND still finished, so not part of what is being watched.
    private func carriedOver(_ p: Page) -> Bool { isSettled(p) && preSettled.contains(p.id) }

    /// Snapshot the already-finished pages. Called as a run starts.
    private func markPreSettled() {
        preSettled = Set(pages.filter { isSettled($0) }.map(\.id))
    }

    /// What the readout counts: pages finished, over the pages THIS RUN queued. Not a range of the
    /// group in flight - a group is a decode detail, and "Pages 1-32 of 40" tells a reader nothing
    /// about how much of their document is done.
    var queueTotal: Int { pages.reduce(0) { carriedOver($1) || $1.state == .closed ? $0 : $0 + 1 } }

    var queueCompleted: Int {
        pages.reduce(0) { isSettled($1) && !carriedOver($1) ? $0 + 1 : $0 }
    }

    var progress: Double {
        let total = queueTotal
        return total == 0 ? 0 : Double(queueCompleted) / Double(total)
    }
    var isBusy: Bool { phase == .loading || phase == .running }

    /// The current page. O(1): scanning `pages` for the running page here made this O(n) per
    /// thumbnail per stream update, which is O(n^2) at 24 Hz on a long document.
    var visibleIndex: Int? {
        for candidate in [selection, runningIndex, lastDoneIndex] {
            if let candidate, pages.indices.contains(candidate) { return candidate }
        }
        return nil
    }
    var visiblePage: Page? { visibleIndex.map { pages[$0] } }

    /// One page's Markdown as the model produced it. Used by the panes, which render pages as
    /// sections of one document, and by a page's drag payload.
    func pageText(at index: Int) -> String {
        if sources.indices.contains(index) { return sources[index].text }
        return texts.indices.contains(index) ? texts[index] : ""
    }

    // MARK: - One page, observed on its own
    //
    // Observation tracks a stored property as a whole, so `texts` being a separate array (above)
    // kept streaming off the RAIL but not off the transcript: every section read `texts[id]` and
    // `pages[id].state`, and so every built section - and every thumbnail, through its drag
    // payload - was invalidated by every token of every page in flight, 24 times a second, and by
    // each thumbnail landing. Measured on a 40-page document: re-evaluating the built sections cost
    // 60-80 ms per invalidation, and the 40 thumbnails alone kept the main thread busy for three
    // seconds after the document opened. Each page's text and state are mirrored here, one
    // observable object per page, so a view that reads one page depends on that page only.
    // `texts` and `pages` stay the record; these follow them in `didSet`, and only what changed is
    // written. Pages that did not change still share their string's storage with the old array,
    // so finding the changed one is a pointer comparison per page.

    @MainActor @Observable final class SectionSource {
        fileprivate(set) var text = "" {
            didSet { if hasText == text.isEmpty { hasText = !text.isEmpty } }
        }
        fileprivate(set) var state: PageState = .pending
        /// Whether any text has arrived: flips once per page, where `text` changes per token.
        fileprivate(set) var hasText = false
    }

    @ObservationIgnored private var sources: [SectionSource] = []

    /// A page's state, depending on that page alone - for views that ask about several pages and
    /// must not re-render whenever any page's counters or thumbnail change.
    func pageState(_ index: Int) -> PageState? {
        if sources.indices.contains(index) { return sources[index].state }
        return pages.indices.contains(index) ? pages[index].state : nil
    }

    private func syncSources(texts old: [String]) {
        guard old.count == texts.count, sources.count == pages.count else { return resizeSources() }
        for i in texts.indices where i < sources.count && texts[i] != old[i] { sources[i].text = texts[i] }
    }

    private func syncSources(states old: [Page]) {
        guard old.count == pages.count, sources.count == pages.count else { return resizeSources() }
        for i in pages.indices where pages[i].state != old[i].state { sources[i].state = pages[i].state }
    }

    private func resizeSources() {
        if sources.count > pages.count { sources.removeLast(sources.count - pages.count) }
        while sources.count < pages.count { sources.append(SectionSource()) }
        for i in sources.indices {
            let text = texts.indices.contains(i) ? texts[i] : ""
            if sources[i].text != text { sources[i].text = text }
            if sources[i].state != pages[i].state { sources[i].state = pages[i].state }
        }
    }

    // MARK: - The document, as sections
    //
    // Both panes read the document through `sectionIDs` / `sectionText`, and so do Copy and Save.
    // That single source is the point: when the user edits the Markdown, the formatted view has to
    // show what they typed. Rendering pages straight from `texts` while the clipboard carried the
    // edit meant the two disagreed, silently, for exactly the person who had just made a change.
    //
    // Ids rather than an array of strings so a streamed token does not rebuild the list: the ids
    // change when a page starts or finishes, the text changes 24 times a second, and only the
    // section that draws it should see that.

    /// Sections in reading order: one per transcribed page, or - once the document has been edited
    /// - the pieces the user's own text is divided into by the page rules they left in it.
    /// Pending pages contribute nothing; rendering them would stack empty sections and their rules
    /// at the end of the document.
    var sectionIDs: [Int] {
        // Edited: its own sections, then any page finished since, as `editSections.count + page`
        // so the two ranges cannot collide.
        if documentEdit != nil {
            return Array(editSections.indices) + pagesAfterEdit.map { editSections.count + $0 }
        }
        // A page that is decoding but has produced nothing yet is NOT a section. With one page in
        // flight that was a single empty gap; with a group of eight it is eight page rules and no
        // text, which reads as a broken document rather than a starting one.
        // Through the per-page sources, and through `hasText` rather than the text: this list is
        // what the whole transcript scroller is built from, and reading `texts` here made it depend
        // on every token of every page in flight.
        return visibleDocument?.pageIDs.filter(isSection) ?? []
    }

    /// Whether `sectionIDs` has any, without building it. It stops at the first section, so a view
    /// that asks only this depends on that page: the workspace read `sectionIDs.isEmpty` and re-ran
    /// with every page's every state change, ~100 times on a 40-page scan (perf script counts,
    /// 2026-10-26).
    var hasSections: Bool {
        if documentEdit != nil { return !editSections.isEmpty || !pagesAfterEdit.isEmpty }
        return visibleDocument?.pageIDs.contains(where: isSection) ?? false
    }

    private func isSection(_ id: Int) -> Bool {
        // Read `pages` when a page has no source yet, so the dependency exists either way.
        guard sources.indices.contains(id) else { return pages.indices.contains(id) && pages[id].state == .done }
        switch sources[id].state {
        case .done, .failed: return true
        case .running: return sources[id].hasText
        case .pending, .stopped, .closed: return false
        }
    }

    /// What the navigator marks. `visibleIndex` is global, so on a tab whose pages nothing has
    /// touched it names a page in another document and the rail highlighted nothing at all; a
    /// navigator always marks the page you are on, so it falls back to this tab's first page.
    var railSelection: Int? {
        guard let doc = visibleDocument else { return nil }
        // A match's section is its page while the transcript is unedited (sectionIDs).
        if findLeads, documentEdit == nil, let m = activeMatchSection, doc.pageIDs.contains(m) { return m }
        if let index = visibleIndex, doc.pageIDs.contains(index) { return index }
        return doc.pageIDs.first
    }

    /// The name of the document being transcribed, which is not necessarily the one on screen: a
    /// file opened while a run is in flight comes forward as a tab while the run carries on behind
    /// it.
    var runningDocumentName: String {
        guard let index = runningIndex,
              let doc = documents.first(where: { $0.pageIDs.contains(index) })
        else { return documentName }
        return doc.name
    }

    var visibleDocument: Document? {
        documents.first { $0.id == selectedDocumentID } ?? documents.first
    }

    /// The pages the navigator shows: this tab's, not the whole drop's.
    var visiblePages: [Page] {
        visibleDocument.map { $0.pageIDs.compactMap { id in pages.indices.contains(id) ? pages[id] : nil } } ?? []
    }

    /// The open tabs by the file they came from.
    private func openDocumentIDs() -> [URL: Int] {
        var out: [URL: Int] = [:]
        for doc in documents {
            guard let first = doc.pageIDs.first, first < pages.count else { continue }
            switch pages[first].source {
            case .file(let url), .pdfPage(let url, _): out[url.standardizedFileURL] = out[url.standardizedFileURL] ?? doc.id
            case .none: break
            }
        }
        return out
    }

    func selectDocument(id: Int) {
        guard documents.contains(where: { $0.id == id }) else { return }
        defer { logDocumentState("after selectDocument(\(id))") }
        selectedDocumentID = id
        userPinnedDocument = true
        selection = nil
        userPinnedSelection = false
        if !find.isEmpty { rebuildMatches() }
    }

    func closeDocument(id: Int) {
        // TWO DIFFERENT SITUATIONS, and one `guard` used to treat them as the same one: a tab id
        // that is not in the list, and a tab that is the last one. Only the second means "close
        // the workspace". The first means the tab is already gone - which is what a second click
        // on a close button produces, because the first click removed the tab while the pointer
        // was still over it. So a quick double-click on one tab's close box, or two quick closes
        // in a row, wiped every other tab as well. Reported as "closing one of the OCR tabs
        // closes all of them", and it is not the count that is wrong, it is the lookup failing
        // and falling into the same branch.
        guard let index = documents.firstIndex(where: { $0.id == id }) else { return }
        guard documents.count > 1 else { clear(); return }
        guard !hasUnsavedEdit(id) else {
            reviewUnsavedEdits(in: [id]) { [weak self] proceed in if proceed { self?.closeDocument(id: id) } }
            return
        }
        edits[id] = nil
        let removed = Set(documents[index].pageIDs)
        // Only the tab's presence is removed. Its pages keep their ids so nothing that captured an
        // index - a running decode, a thumbnail render - can write into the wrong page.
        documents.remove(at: index)
        // The run is told as well as the page states: a closed tab's pages kept decoding in the
        // batch, and the tabs still open waited behind work nobody could see.
        gate.drop(removed)
        for id in removed where pages.indices.contains(id) {
            liveTokens[id] = nil
            pages[id].state = .closed
        }
        // Nothing goes on naming a page of the tab that went: arrows walked from it and found
        // nothing, and Space previewed it.
        if let page = selection, removed.contains(page) {
            selection = nil
            userPinnedSelection = false
        }
        if let page = runningIndex, removed.contains(page) {
            runningIndex = pages.indices.first { pages[$0].state == .running }
        }
        if let page = lastDoneIndex, removed.contains(page) { lastDoneIndex = nil }
        if selectedDocumentID == id {
            selectedDocumentID = documents[min(index, documents.count - 1)].id
        }
        if !find.isEmpty { rebuildMatches() }
    }

    /// Nothing on this tab is decoding or queued: a Stop, or a load that failed, left it dim.
    var isVisibleDocumentStopped: Bool {
        visibleDocument?.pageIDs.allSatisfy { let s = pageState($0); return s == .stopped || s == .closed } ?? false
    }

    /// A page of the tab on screen is decoding. Not `isBusy`: a Stop writes `.finished` at once,
    /// and the pages in flight settle a decode step later.
    var isDecodingVisibleDocument: Bool {
        visibleDocument?.pageIDs.contains { pageState($0) == .running } ?? false
    }

    /// How far through its pages a tab is, for its progress ring.
    func progress(ofDocument id: Int) -> Double? {
        guard let doc = documents.first(where: { $0.id == id }) else { return nil }
        let ids = doc.pageIDs
        guard !ids.isEmpty else { return nil }
        let done = ids.filter { pages.indices.contains($0) && pages[$0].state != .pending && pages[$0].state != .running }.count
        // A finished tab shows no ring at all. A full circle is still a progress indicator, and
        // one sitting at 100% next to a filename is a thing to read rather than an answer.
        return done == ids.count ? nil : Double(done) / Double(ids.count)
    }

    func sectionText(_ id: Int) -> String {
        if documentEdit != nil {
            return editSections.indices.contains(id) ? editSections[id]
                : pageText(at: id - editSections.count)
        }
        return pageText(at: id)
    }

    /// A section's state, for the caret and the failure note. The edit's own sections are settled
    /// text; a page that follows it is whatever that page is.
    func sectionState(_ id: Int) -> PageState {
        var page = id
        if documentEdit != nil {
            guard !editSections.indices.contains(id) else { return .done }
            page = id - editSections.count
        }
        if sources.indices.contains(page) { return sources[page].state }
        guard pages.indices.contains(page) else { return .done }
        return pages[page].state
    }

    /// Markdown for the whole document, pages separated by a rule. `---` is the source form of the
    /// divider the panes draw between pages, so what is copied matches what is read.
    /// The Markdown of the tab on screen. Per tab, not per drop: what Copy, Save and Share hand
    /// over is what the window is showing.
    var documentMarkdown: String { documentSource().text }

    /// The document as source, and where each section begins in it.
    ///
    /// The offsets are built WITH the string rather than found in it afterwards: the navigator has
    /// to be able to scroll the source to a page, and searching for the rule that separates pages
    /// would land on the first `---` a page's own content happened to contain. Once the reader has
    /// edited the document there is no such guarantee to make, so the offsets come from where the
    /// rules actually fall in what they wrote.
    func documentSource() -> (text: String, offsets: [Int: Int]) {
        let separator = "\n\n---\n\n"
        if let documentEdit {
            var offsets: [Int: Int] = [:]
            var cursor = documentEdit.startIndex
            var section = 0
            offsets[0] = 0
            while let rule = documentEdit.range(of: "\n---\n", range: cursor ..< documentEdit.endIndex) {
                section += 1
                offsets[section] = documentEdit.distance(from: documentEdit.startIndex,
                                                         to: rule.upperBound)
                cursor = rule.upperBound
            }
            var text = documentEdit
            for id in pagesAfterEdit where pages[id].state == .done {
                text += separator
                offsets[editSections.count + id] = text.count
                text += texts[id]
            }
            return (text, offsets)
        }
        var text = ""
        var offsets: [Int: Int] = [:]
        for id in visibleDocument?.pageIDs ?? [] where pages.indices.contains(id) && pages[id].state == .done {
            if !text.isEmpty { text += separator }
            offsets[id] = text.count
            text += texts[id]
        }
        return (text, offsets)
    }

    /// The key `documentSource` files a page under. Once edited its offsets are by section, not page
    /// id: page 12 of a second tab scrolled to section 12 of the edit, or nowhere past the last one.
    func sourceKey(forPage page: Int) -> Int {
        guard let doc = visibleDocument, let edit = edits[doc.id] else { return page }
        guard edit.base.contains(page) else { return edit.sections.count + page }
        return doc.pageIDs.filter(edit.base.contains).firstIndex(of: page) ?? 0
    }

    func setDocumentEdit(_ text: String) {
        guard let doc = visibleDocument else { return }
        let id = doc.id
        // The editor mounts only once this tab has nothing decoding (`isDecodingVisibleDocument`),
        // and it shows every done page, so what was just written contains all of them.
        let base = Set(doc.pageIDs.filter { pages.indices.contains($0) && pages[$0].state == .done })
        let sections = text.components(separatedBy: "\n---\n").map { $0.trimmingCharacters(in: .newlines) }
        var edit = edits[id] ?? TranscriptEdit(text: text, sections: sections, base: base, original: documentMarkdown)
        edit.text = text
        edit.sections = sections
        edit.base = base
        edits[id] = edit
        if !find.isEmpty { rebuildMatches() }
    }

    var elapsedText: String {
        let total = Int(elapsed.rounded())
        return total < 60 ? "\(total)s" : String(format: "%d:%02d", total / 60, total % 60)
    }

    /// Hooks the host uses to stand background GPU work down for the duration of a run, and to
    /// take the OCR weights in and out of the app's memory budget - see `AppModel.setOCRResident`.
    var willRun: (() -> Void)?
    var didFinishRun: (() -> Void)?
    var onModelResident: ((Bool) -> Void)?

    private var model: OCRModel?
    private var work: Task<Void, Never>?
    private var ticker: Task<Void, Never>?
    /// One per drop: a later drop must not cancel the render of an earlier document's pages.
    private var thumbs: [Task<Void, Never>] = []
    /// The decode queue, parallel to `pages`. Held here rather than captured by the run so a drop
    /// can extend it while the run is in flight.
    @ObservationIgnored private var jobs: [PageJob] = []
    private var readoutTimer: Task<Void, Never>?
    /// Bumped on every `open`/`cancel`/`clear`. Async work carries the token it started under and
    /// drops its result if the token has moved on, so a decode or a thumbnail belonging to the
    /// previous document cannot write into this one.
    private var runToken = 0
    @ObservationIgnored private var gate = OCRRunGate()
    /// The user has asked the run to hold. Pausing is not stopping: the model stays resident and
    /// the queue keeps its place, so resuming costs nothing.
    private(set) var isPaused = false
    /// The loop has actually reached a page boundary and is holding there. `isPaused` is the
    /// request; this is the state, and the difference is one page of decoding that was already
    /// under way when the button was pressed.
    private(set) var isHolding = false
    /// The pages decoding together right now, if a group is in flight. Several pages stream at
    /// once, so "the page being transcribed" is a range rather than a number and the readout and
    /// the follow both have to say so.
    /// True while a GROUP of pages is decoding together. The transcript follows differently then:
    /// every page in the group grows at once, so the tail belongs to the last of them.
    private(set) var isGroupRunning = false
    /// How many pages of the group in flight have been prefilled, so the wait can show progress
    /// instead of a label that sits still for half a minute.
    private(set) var prefilled = 0
    private(set) var prefillTarget = 0

    /// The batch is still filling, so the GPU is almost entirely prefilling and the rate is
    /// genuinely low. Worth saying: on a 32-wide batch that is ~40 s during which the readout
    /// showed "0 of N pages" at 2-4 tok/s, which is true and reads as a hung app.
    ///
    /// KEYED ON THE STATE, NOT ON THE RATE. A "below 5 tok/s" test would also fire on a page that
    /// is genuinely slow, and would then be telling the reader to wait for something that is not
    /// going to change.
    var isWarmingUp: Bool { prefillTarget > 1 && prefilled < prefillTarget }
    @ObservationIgnored private var previewCache: [Int: URL] = [:]

    /// Page images for the image column, at reading resolution.
    ///
    /// That column used to call `previewURL` from inside its view body: open the PDF, render the
    /// page at 2048px, PNG-encode it, write it to the caches directory, then hand back a file for
    /// `NSImage` to read again - all synchronous, all on the main thread. Measured at 21-30 ms per
    /// new page on an M3 Ultra, and `NSImage(contentsOf:)` decodes lazily, so the bitmap decode
    /// landed on the main thread too, during draw, where nothing was counting it.
    ///
    /// None of it has to be synchronous, and none of it has to touch the disk: the column needs an
    /// IMAGE, not a file. Quick Look still goes through `previewURL`, because Quick Look does need
    /// a file.
    private(set) var pageImages: [Int: NSImage] = [:]
    /// Bounded, because these are full-resolution: an A4 page at 2048px is ~23 MB, and a 200-page
    /// document read end to end would otherwise hold all of them.
    @ObservationIgnored private var pageImageOrder: [Int] = []
    @ObservationIgnored private static let pageImageLimit = 6
    /// Pages whose cached transcript is still being looked up. The run loop skips them, so a page
    /// that is about to be restored is not decoded in the moment before the lookup lands. Emptied
    /// by `applyCacheHits`, which then starts the run for whatever actually missed.
    @ObservationIgnored private var awaitingCache: Set<Int> = []
    /// The variant the run in flight is using, so a finished page is cached under the model that
    /// produced it rather than under whichever one happens to be installed when it lands.
    @ObservationIgnored private var runVariant: OCRModelCatalog.Variant?
    /// When the user last asked the run to hold or stop, for the gated latency lines below. The
    /// question these answer is the one a reader actually asks of a Pause button: how long after
    /// the click does anything happen.
    @ObservationIgnored private var interruptAskedAt: Date?
    @ObservationIgnored private var firstTokenPending = true
    /// Which `run` the workspace is showing.
    @ObservationIgnored private var currentRun = 0

    private func notePauseHeld() {
        guard let asked = interruptAskedAt else { return }
        interruptAskedAt = nil
        omniPerfLog(String(format: "ocr-pause-held %.0fms", -asked.timeIntervalSinceNow * 1000))
    }

    /// Called where the decode loop actually leaves, so a Stop can be timed the same way.
    private func noteRunEnded() {
        guard let asked = interruptAskedAt else { return }
        interruptAskedAt = nil
        omniPerfLog(String(format: "ocr-stop-honoured %.0fms", -asked.timeIntervalSinceNow * 1000))
    }
    /// Bumped by every drop, so pages carry the batch they came in with.
    private var batchCount = 0
    /// Never reused, unlike an index. Ids used to be `documents.count + n`, so closing a tab and
    /// dropping another handed the new one an id a surviving tab already had - and a `ForEach`
    /// keyed on a duplicate id renders and hit-tests the wrong row.
    private var documentCounter = 0

    // MARK: - Input

    /// Accept a drop of PDFs and/or images. Each file becomes a TAB.
    ///
    /// A drop onto a workspace that already holds something ADDS to it. Dropping a second file used
    /// to throw the first away, which made tabs a property of how many files happened to arrive in
    /// one gesture rather than of what is open - the opposite of how every document app on the Mac
    /// behaves, and a way to lose a finished transcript by aiming a drag badly.
    func open(urls: [URL]) {
        var seen = Set<URL>()
        var sources = urls.filter { Self.isSupported($0) && seen.insert($0.standardizedFileURL).inserted }
        guard !sources.isEmpty else {
            // Do NOT tear down a document the user is reading because they dropped the wrong file
            // on it. Only an empty workspace has nothing to lose.
            let message = Self.rejection(for: urls)
            if pages.isEmpty { phase = .failed(message) } else { post(notice: message) }
            return
        }

        guard let installed = Self.installedModel() else {
            // Not over a run: its weights are already up, and the screen this would bring up has no
            // Stop or Pause while the run carries on behind it.
            guard !isBusy else { return post(notice: String(localized: "The OCR model is not downloaded.", comment: "OCR pane, notice at the top: a file was dropped and the model that reads it is not on this Mac")) }
            if pages.isEmpty { pages = []; texts = [] }
            // Kept for when the model lands. Nothing else remembers them: the screen had no way out
            // once the download finished, and the files that brought it up were gone.
            waitingForModel += sources.filter { !waitingForModel.contains($0) }
            phase = .needsModel
            return
        }

        let adding = !pages.isEmpty
        if !adding { reset() }

        // A file that is already open comes forward in its tab, as it does in Preview. Opening it
        // again made a second tab over the same pages and queued them again (found by chaos: two
        // "Invoice (4).pdf" tabs side by side).
        if adding {
            let open = openDocumentIDs()
            if let id = sources.lazy.compactMap({ open[$0.standardizedFileURL] }).first,
               sources.allSatisfy({ open[$0.standardizedFileURL] != nil }) {
                selectDocument(id: id)
                return
            }
            sources.removeAll { open[$0.standardizedFileURL] != nil }
        }

        // Enumerate pages first so the sidebar has something to show while the model loads. A
        // 200-page PDF must not be rasterised here - only counted.
        let firstNewPage = pages.count
        batchCount += 1
        let batch = batchCount
        var enumerated: [Page] = []
        var added: [PageJob] = []
        var docs: [Document] = []
        for url in sources {
            let first = firstNewPage + enumerated.count
            if url.pathExtension.lowercased() == "pdf" {
                guard let document = PDFDocument(url: url), document.pageCount > 0 else { continue }
                for index in 0 ..< document.pageCount {
                    enumerated.append(Page(id: firstNewPage + enumerated.count,
                                           label: String(localized: "Page \(index + 1)", comment: "A page of a PDF being transcribed, by its number: the thumbnail's tooltip and spoken name"),
                                           caption: "\(index + 1)",
                                           source: .pdfPage(url, index),
                                           batch: batch))
                    added.append(.pdfPage(url: url, index: index))
                }
            } else {
                enumerated.append(Page(id: firstNewPage + enumerated.count,
                                       label: url.lastPathComponent,
                                       caption: url.lastPathComponent,
                                       source: .file(url),
                                       batch: batch))
                added.append(.image(url: url))
            }
            let last = firstNewPage + enumerated.count
            if last > first {
                documentCounter += 1
                docs.append(Document(id: documentCounter, name: url.lastPathComponent,
                                     pageIDs: Array(first ..< last)))
            }
        }
        guard !enumerated.isEmpty else {
            let message = String(localized: "Couldn\u{2019}t read any pages from that drop.", comment: "OCR pane: the dropped PDF could not be opened or has no pages")
            if adding { post(notice: message) } else { phase = .failed(message) }
            return
        }

        pages.append(contentsOf: enumerated)
        texts.append(contentsOf: Array(repeating: "", count: enumerated.count))
        jobs.append(contentsOf: added)
        documents.append(contentsOf: docs)
        // A dropped file is a file the user wants to look at, so its tab comes forward - and
        // pinning it stops the run they were already watching from pulling the view back.
        selectedDocumentID = docs.first?.id ?? documents.first?.id ?? 0
        userPinnedDocument = adding
        selection = nil
        userPinnedSelection = false
        // A workspace with pages in it is neither the prompt nor an old rejection, whatever the
        // lookup below finds and whenever it lands. Left `.empty`, the prompt showed through the
        // lookup, and stayed over a fully cached document if the answer came while out of OCR mode;
        // left `.failed`, "Nothing to transcribe" stayed beside the restored rail.
        switch phase {
        case .empty, .failed: phase = .finished
        default: break
        }
        logDocumentState("after open")

        renderThumbnails(from: firstNewPage)

        // The cache is consulted BEFORE the run starts, and the run is started from the lookup's
        // continuation. That order is what lets a document which is entirely cached come back
        // without loading four and a half gigabytes of weights to discover it has no work.
        //
        // The lookup is a file read per page, so it happens off the main actor - the pages, their
        // thumbnails and the tab are already on screen by the time it begins.
        let arrived = Array(firstNewPage ..< pages.count)
        if OCRCache.isEnabled {
            awaitingCache.formUnion(arrived)
            restoreFromCache(arrived, variant: installed.variant)
        } else if !standingDown {
            // Out of OCR mode nothing runs, as with a lookup's answer: `activate` starts these.
            startRunIfNeeded(installed, token: runToken)
        }
    }

    /// The model is on disk now, and the screen that asked for it is up: open what brought it up.
    func modelArrived() {
        guard phase == .needsModel, Self.installedModel() != nil else { return }
        let waiting = waitingForModel
        waitingForModel = []
        phase = pages.isEmpty ? .empty : .finished
        if !waiting.isEmpty { open(urls: waiting) }
    }

    /// Start the run unless there is nothing to decode.
    ///
    /// A run already in flight picks new jobs up on its own: the loop reads `jobs` by index and the
    /// array only ever grows. Only a workspace with nothing running needs starting - and only one
    /// with a page still pending needs the model.
    private func startRunIfNeeded(_ installed: InstalledModel, token: Int) {
        guard runToken == token, !isBusy else { return }
        guard pages.contains(where: { $0.state == .pending && !awaitingCache.contains($0.id) })
        else {
            // Every page came from the cache. The workspace is finished rather than idle - but a
            // failure on screen with still nothing to show stays.
            let failed: Bool = if case .failed = phase { true } else { false }
            if !pages.isEmpty, !failed || pages.contains(where: { $0.state == .done }) { phase = .finished }
            return
        }
        beginRun(installed)
    }

    private func beginRun(_ installed: InstalledModel) {
        gate = OCRRunGate()
        isPaused = false
        isHolding = false
        elapsed = 0
        resetRate()
        phase = .loading
        readoutVisible = true
        willRun?()
        run(modelDir: installed.dir, variant: installed.variant, token: runToken)
    }

    /// Look up the pages that just arrived, off the main actor, and hand what came back to
    /// `applyCacheHits`.
    private func restoreFromCache(_ ids: [Int], variant: OCRModelCatalog.Variant) {
        let epoch = documentEpoch
        let prompt = Settings.prompt ?? OCRModel.defaultPrompt
        let slug = variant.rawValue
        let t0 = omniPerfEnabled ? Date() : nil
        let wanted: [(id: Int, url: URL, page: Int?)] = ids.compactMap { id in
            guard pages.indices.contains(id) else { return nil }
            switch pages[id].source {
            case .file(let url): return (id, url, nil)
            case .pdfPage(let url, let index): return (id, url, index)
            case .none: return nil
            }
        }
        Task.detached(priority: .userInitiated) {
            var hits: [(id: Int, text: String)] = []
            for page in wanted {
                if let text = OCRCache.read(source: page.url, page: page.page,
                                            prompt: prompt, variant: slug) {
                    hits.append((page.id, text))
                }
            }
            let elapsed = t0.map { -$0.timeIntervalSinceNow * 1000 }
            await MainActor.run { [weak self] in
                if let elapsed {
                    omniPerfLog(String(format: "ocr-cache-lookup %.1fms pages=%d hits=%d",
                                       elapsed, wanted.count, hits.count))
                }
                self?.applyCacheHits(hits, of: ids, epoch: epoch)
            }
        }
    }

    /// Put the restored transcripts in, release the pages that missed, and start the run for them.
    ///
    /// NOT THE RUN TOKEN. That also moves on leaving OCR mode, and an answer dropped then left its
    /// pages held back for good: the run loop skips them, and the screen said "Preparing" until the
    /// document was closed. The pages are still there, so the answer still applies; only a new
    /// document (`reset`, whose page ids mean other pages) makes it stale.
    private func applyCacheHits(_ hits: [(id: Int, text: String)], of ids: [Int], epoch: Int) {
        guard documentEpoch == epoch else { return }
        var restored = 0
        // `.stopped` too, while the lookup was out: a Stop dims these with the rest of the queue, and
        // passing over what it found left cached pages to decode again, one click at a time.
        for hit in hits where pages.indices.contains(hit.id)
            && (pages[hit.id].state == .pending || (pages[hit.id].state == .stopped && awaitingCache.contains(hit.id))) {
            texts[hit.id] = hit.text
            pages[hit.id].state = .done
            pages[hit.id].restored = true
            lastDoneIndex = hit.id
            restored += 1
        }
        awaitingCache.subtract(ids)
        if restored > 0 {
            if !find.isEmpty { rebuildMatches() }
            post(notice: String(localized: "Restored \(restored) pages", comment: "Plural. One: \"Restored 1 page\". OCR pane, notice at the top: pages transcribed before came back from the cache"),
                 symbol: "clock.arrow.circlepath", seconds: 3)
        }
        // Away from OCR mode nothing runs: coming back starts what is left (resumeAfterStandDown).
        guard !standingDown, let installed = Self.installedModel() else { return }
        // A run still out finds these on its next look at the queue: from that look to `.finished`
        // the run loop has no suspension point, so this cannot land between them.
        startRunIfNeeded(installed, token: runToken)
    }

    /// Save a finished page's Markdown. Off the main actor because it is a file write, and skipped
    /// for a restored page, which came from there.
    private func cacheStore(_ index: Int) {
        guard OCRCache.isEnabled, pages.indices.contains(index), !pages[index].restored,
              // NEVER cache a page a STOP cut short. A cancelled row still carries the text it
              // managed to decode, and the backstop in `runGroup` settles it as `.done` rather
              // than throwing that away - which is right on screen, where the reader can see it is
              // half a page. It is wrong on disk: the cut is wherever the user happened to press
              // Stop, so caching it would serve half a page as the finished transcript for good.
              // `.cap` and `.loopGuard` are cached, because those are the model's own ends and a
              // re-run reproduces them exactly.
              !pages[index].truncatedByStop,
              let variant = runVariant ?? Self.installedModel()?.variant else { return }
        let text = texts.indices.contains(index) ? texts[index] : ""
        guard !text.isEmpty else { return }
        let source: (url: URL, page: Int?)
        switch pages[index].source {
        case .file(let url): source = (url, nil)
        case .pdfPage(let url, let page): source = (url, page)
        case .none: return
        }
        let prompt = Settings.prompt ?? OCRModel.defaultPrompt
        let slug = variant.rawValue
        Task.detached(priority: .utility) {
            OCRCache.write(text, source: source.url, page: source.page, prompt: prompt, variant: slug)
        }
    }

    /// Everything a fresh drop throws away. Bumping the token first is what stops the previous
    /// run's writes from landing in the new document.
    private func reset() {
        cancel()
        thumbs.forEach { $0.cancel() }; thumbs = []
        previewing = nil
        clearGroupFigures()
        runToken += 1
        documentEpoch += 1
        pages = []
        texts = []
        jobs = []
        documents = []
        selectedDocumentID = 0
        documentCounter = 0
        userPinnedDocument = false
        selection = nil
        userPinnedSelection = false
        runningIndex = nil
        lastDoneIndex = nil
        elapsed = 0
        resetRate()
        edits = [:]
        previewCache = [:]
        pageImages = [:]
        pageImageOrder = []
        batchCount = 0
        awaitingCache = []
        runVariant = nil
        find = ""
        notice = nil
    }

    /// What the workspace says about a group in flight. A run told to go away returns before it
    /// clears these, and a later document under the batch width would then read "Reading 3 of 8
    /// pages" and "Warming up" for its whole run.
    private func clearGroupFigures() {
        prefilled = 0
        prefillTarget = 0
        isGroupRunning = false
    }


    /// Hold the run at the next page boundary. Mid-page would be the wrong place: it pins the
    /// GPU's working set with nothing to show for it, and the half-decoded page would have to be
    /// discarded or resumed from a partial transcript.
    func pause() {
        guard isBusy else { return }
        interruptAskedAt = omniPerfEnabled ? Date() : nil
        gate.pause()
        isPaused = true
        logDocumentState("after pause")
    }

    func resume() {
        gate.resume()
        isPaused = false
        isHolding = false
    }

    /// Stop the run. The decode loop polls the gate once per step, so this actually frees the
    /// GPU instead of leaving it to grind to the token budget with nobody listening.
    ///
    /// The work task is deliberately left to wind down on its own rather than being cancelled
    /// outright: it is the only thing that can record what the interrupted page managed to decode,
    /// and killing it mid-page leaves that page stuck in `.running` with a spinner forever.
    func cancel() {
        // ONLY when there is a run to interrupt. `open()` calls `reset()` which calls this, so an
        // unconditional stamp here is set at launch and every "stop latency" it then reports is
        // really app-open-to-run-end. Three measurements were thrown away to that before the
        // arithmetic gave it up: a run reported 29.2 s for a keystroke sent at 31 s.
        if omniPerfEnabled, isBusy { interruptAskedAt = Date() }
        stoodDown = []          // an explicit Stop is not something to resume from
        gate.stop()
        isPaused = false
        isHolding = false
        ticker?.cancel(); ticker = nil
        discardQueue()
        if phase == .running || phase == .loading { phase = pages.isEmpty ? .empty : .finished }
        scheduleReadoutDismissal()
        logDocumentState("after cancel")
    }

    /// What the panes will actually draw, at a moment worth asking about. Gated on OMNI_PERF_LOG.
    ///
    /// "The text disappeared when I hit Stop, and came back after switching tabs" is not
    /// answerable from the outside: it could be the sections list, the per-page states, the texts
    /// themselves, or an edit buffer shadowing all three. This prints all four so one reproduction
    /// settles it instead of a guess per round trip.
    func logDocumentState(_ when: String) {
        guard omniPerfEnabled else { return }
        let ids = sectionIDs
        let states = visiblePages.map { page -> String in
            let id = page.id
            let st: String
            switch page.state {
            case .done: st = "done"
            case .failed: st = "failed"
            case .running: st = "running"
            case .pending: st = "pending"
            case .stopped: st = "stopped"
            case .closed: st = "closed"
            }
            return "\(id):\(st):\(texts.indices.contains(id) ? texts[id].count : -1)"
        }
        omniPerfLog("ocr-doc \(when) phase=\(phase) edit=\(documentEdit == nil ? "nil" : "\(documentEdit!.count)ch") "
                    + "tabs=\(documents.count) sections=\(ids.count) pages=[\(states.joined(separator: " "))]")
    }

    /// Transcribe one page that a stop left behind.
    ///
    /// Clicking a dim thumbnail is the natural way to ask for a page, and after a stop it is the
    /// only way: the queue does not resume itself. A run already in flight simply finds it - the
    /// loop takes the next pending page wherever it sits.
    func transcribe(_ index: Int) {
        guard pages.indices.contains(index), canAskFor(pages[index]),
              let installed = Self.installedModel() else { return }
        if pages[index].state == .done {
            // A page a Stop cut: asked for again from the start, not from where it was cut. An edit
            // made meanwhile keeps the part it holds, and the whole page follows it.
            texts[index] = ""
            pages[index].truncatedByStop = false
            if let doc = documents.first(where: { $0.pageIDs.contains(index) }) { edits[doc.id]?.base.remove(index) }
        }
        pages[index].state = .pending
        selection = index
        userPinnedSelection = true
        guard !isBusy else { return }
        beginRun(installed)
    }

    /// A page clicking asks for: one the run never reached, or one a Stop cut. A cut page's text stays
    /// in the document, but with nothing to ask with, a Stop in the first second of a page left a
    /// one-token transcript for good (the first token lands before the first check for a stop).
    private func canAskFor(_ page: Page) -> Bool {
        page.state == .pending || page.state == .stopped || (page.state == .done && page.truncatedByStop)
    }

    /// Take the pages the run never reached out of the QUEUE, not out of the document.
    ///
    /// They stay in the rail, dimmed, and clicking one asks for it - which is the only way back
    /// after a stop, because nothing resumes them on its own any more.
    private func discardQueue() {
        for index in pages.indices where pages[index].state == .pending {
            pages[index].state = .stopped
        }
    }

    /// Entering and leaving OCR mode. The model is loaded on first use and dropped on the way out,
    /// so 4.53 GB is only resident while the user is actually transcribing something.
    func activate() {
        standingDown = false
        onModelResident?(true)
        resumeAfterStandDown()
    }

    /// Out of OCR mode: nothing may start a run until `activate`.
    @ObservationIgnored private var standingDown = false
    /// Moves when the document set is thrown away, which makes a cache lookup's answer stale.
    @ObservationIgnored private var documentEpoch = 0
    /// Files dropped while the model was missing (`modelArrived`).
    @ObservationIgnored private var waitingForModel: [URL] = []

    /// Pages a STAND-DOWN left unreached - leaving OCR mode, not a Stop. Empty after an explicit
    /// Stop, which is the distinction the resume below depends on.
    @ObservationIgnored private var stoodDown: Set<Int> = []
    /// The run was on hold when OCR mode was left. Coming back holds it again: starting it up took
    /// the GPU back with nobody having asked.
    @ObservationIgnored private var stoodDownPaused = false

    func deactivate() {
        // LEAVING OCR MODE IS NOT A STOP, and until now it produced the identical state. Switching
        // to search to look something up mid-document cancelled the run and left every unreached
        // page dimmed, to be clicked back one at a time. The pages that were still queued are
        // remembered here and re-queued on the way back in.
        //
        // `isBusy` is the whole test: if the user had already stopped the run, nothing was in
        // flight and nothing is owed a resume.
        // Captured BEFORE `cancel()` - which marks these pages `.stopped` - and re-assigned after,
        // because `cancel()` deliberately clears the debt (an explicit Stop has nothing to resume).
        // With any debt still unpaid: an `activate` with the model missing left it standing.
        let owed = stoodDown.union(isBusy
            ? Set(pages.filter { $0.state == .pending || $0.state == .running }.map(\.id))
            : [])
        let awaiting = awaitingCache
        let paused = isPaused
        standingDown = true
        cancel()
        // A page still waiting on its cache lookup is not a stopped one: `cancel` dims it, and the
        // lookup's answer, which restores only what is pending, would pass it over.
        for index in pages.indices where awaiting.contains(pages[index].id) && pages[index].state == .stopped {
            pages[index].state = .pending
        }
        // Pages IN FLIGHT are settled by the run when it winds down - but the token bumped below
        // makes it drop those writes, so they sat RUNNING forever and `resumeAfterStandDown`
        // (which re-queues `.stopped` only) never took them back. They are stopped here instead.
        for index in pages.indices where owed.contains(pages[index].id) && pages[index].state == .running {
            liveTokens[index] = nil
            pages[index].state = .stopped
        }
        stoodDown = owed
        stoodDownPaused = paused
        clearGroupFigures()
        work = nil
        runToken += 1
        // Releasing 4.5 GB of weights is 80 ms of work with nothing to show for it, and it was
        // happening between the click and the next frame - measured on a 40-page transcript, where
        // toggling out of OCR mode stalled visibly. The host drops the last reference on its own
        // executor; nothing here waits on it. A served request still holding a lease keeps the
        // weights up until it is done.
        if model != nil {
            model = nil
            Task { await OCRModelHost.shared.release() }
        }
        onModelResident?(false)
    }

    /// Put a stand-down's unreached pages back in the queue and start the run again.
    ///
    /// Only the pages the stand-down itself left behind, and only those still sitting `.stopped` -
    /// so a page the user had stopped earlier stays stopped, and a page that settled with partial
    /// text keeps what it has rather than silently restarting.
    private func resumeAfterStandDown() {
        // The debt stays until it can be paid: with no model, the pages were left dim and clickable
        // for nothing, and a later `activate` with the model back had no record of them. A run
        // already out takes them where it finds them.
        guard let installed = Self.installedModel() else { return }
        let owed = stoodDown
        stoodDown = []
        let paused = stoodDownPaused
        stoodDownPaused = false
        var requeued = 0
        for index in pages.indices where owed.contains(pages[index].id) && pages[index].state == .stopped {
            pages[index].state = .pending
            requeued += 1
        }
        if requeued > 0, !paused {
            post(notice: String(localized: "Resumed \(requeued) pages", comment: "Plural. One: \"Resumed 1 page\". OCR pane, notice at the top: transcribing goes on with the pages left when the pane was last shown"),
                 symbol: "play.circle", seconds: 3)
        }
        // With what a cache lookup released while this was away. One still out starts it when it lands.
        if pages.contains(where: { $0.state == .pending && !awaitingCache.contains($0.id) }) {
            startRunIfNeeded(installed, token: runToken)
        }
        if paused, isBusy { pause() }
    }

    func clear() {
        guard !hasUnsavedEdits else {
            reviewUnsavedEdits { [weak self] proceed in if proceed { self?.clear() } }
            return
        }
        stoodDown = []
        stoodDownPaused = false
        waitingForModel = []
        // THE SAME TEARDOWN A NEW DROP DOES. This kept its own list and the list left `documents`
        // out: the closed tab stayed with page ids into the emptied `pages`, so leaving OCR mode
        // read past the end (`logDocumentState`, a crash under OMNI_PERF_LOG), and the find text
        // outlived the document (review 2026-11-02). `reset()` bumps the token first, so the old
        // run's writes cannot land in the emptied arrays.
        reset()
        work?.cancel(); work = nil
        readoutTimer?.cancel(); readoutTimer = nil
        readoutVisible = false
        phase = .empty
    }

    /// Show a page. Selecting the page that is currently decoding means "follow along again", so it
    /// releases the pin - otherwise the first click on a thumbnail permanently stops the view from
    /// tracking the run, with no way back.
    /// `asking: false` moves the reader only: arrows walking over pages a Stop cut must not decode each.
    func select(_ index: Int, asking: Bool = true) {
        // Kept: this is the instrument that found the half-second the selection used to spend
        // waiting for the double-click window to close. Silent unless `-omni.hangwatch` is on.
        UIProbe.markEventAge("CLICK.select event age")
        guard pages.indices.contains(index) else { return }
        findLeads = false
        if index == runningIndex {
            selection = nil
            userPinnedSelection = false
            return
        }
        // A page the run never reached or a Stop cut: clicking its dim thumbnail is how you ask for it.
        if asking, canAskFor(pages[index]) {
            transcribe(index)
            return
        }
        selection = index
        userPinnedSelection = true
    }

    /// True while the document tracks the page being decoded. Clicking that page's thumbnail, or
    /// the readout's jump button, turns it back on.
    var isFollowingRun: Bool { !userPinnedSelection }

    func follow() {
        selection = nil
        userPinnedSelection = false
    }

    /// The reader took over. Freeze the navigator where it is and stop the document scrolling
    /// itself: a page boundary arriving every few seconds must not move text someone is reading.
    func stopFollowing() {
        guard !userPinnedSelection else { return }
        selection = visibleIndex
        userPinnedSelection = true
    }

    func step(by delta: Int) {
        // Within the tab on screen. Page ids are global across tabs, so walking them stepped off
        // the last page of one document onto the first page of the next.
        let ids = visibleDocument?.pageIDs ?? Array(pages.indices)
        // From the page the navigator marks. `visibleIndex` is global, and on a tab it does not name
        // a page of, the walk had nowhere to start from and the arrows did nothing.
        guard let here = ids.firstIndex(of: railSelection ?? ids.first ?? 0) else { return }
        var k = here + delta
        while ids.indices.contains(k) {
            let next = ids[k]
            if pages.indices.contains(next), pages[next].state == .done || pages[next].state == .failed
                || pages[next].state == .running { select(next, asking: false); return }
            k += delta
        }
    }

    /// A transient chip. Also the place a successful action says so: an action that changes
    /// nothing on screen reads as a no-op, and confirming it by swapping a toolbar icon resizes
    /// that item and shoves its neighbours sideways for as long as the confirmation lasts.
    /// Monotonic: a bar that moves backwards reads as a bug even when every sample is honest.
    private func noteLoadProgress(_ fraction: Double) {
        guard phase == .loading else { return }
        loadProgress = max(loadProgress ?? 0, fraction)
    }

    func post(notice message: String, symbol: String = "exclamationmark.triangle",
              seconds: Double = 4) {
        notice = message
        noticeSymbol = symbol
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, self.notice == message else { return }
            self.notice = nil
        }
    }

    private func scheduleReadoutDismissal() {
        readoutTimer?.cancel()
        readoutTimer = Task { [weak self] in
            try? await Task.sleep(for: .seconds(4))
            // The check matters: cancelling makes that sleep return at once, so the run's own
            // dismissal, scheduled over Stop's, hid the readout as soon as the run wound down.
            guard !Task.isCancelled, let self, !self.isBusy else { return }
            self.readoutVisible = false
        }
    }

    // MARK: - Work

    private enum PageJob: Sendable {
        case pdfPage(url: URL, index: Int)
        case image(url: URL)
    }


    /// Decode every page that is still pending, in order.
    ///
    /// The queue is `self.jobs`, read by index rather than captured: a drop that lands while this
    /// is running appends to it and the loop picks the new pages up on its next turn, which is what
    /// lets a second file open as a tab instead of interrupting the first.
    private func run(modelDir: URL, variant installed: OCRModelCatalog.Variant, token: Int) {
        let started = Date()
        // Read once per run, so changing a setting mid-document cannot make page 12 disagree with
        // page 11 about how it was produced.
        let settings = (prompt: Settings.prompt, draftLength: Settings.draftLength,
                        loopGuard: Settings.loopGuard)
        runVariant = installed
        let gate = self.gate
        // A Stop leaves the old run winding down, and clicking a dim page in that time starts a new
        // one under the same token. What the old run does on its way out is its own: its ticker, and
        // none of the workspace's state, or it stopped the new run's clock, wrote `.finished` over
        // its `.loading` and took its readout away.
        currentRun += 1
        let thisRun = currentRun
        let tick = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.runToken == token else { return }
                if self.isBusy {
                    self.elapsed = Date().timeIntervalSince(started)
                    self.noteRate()
                }
            }
        }
        ticker = tick
        work = Task { [weak self] in
            guard let self else { return }
            // Exactly one `didFinishRun` per `willRun`, on every way out. AppModel counts runs now
            // that a served request can hold one too, and the early return below used to skip it,
            // which left indexing stood down after a stop during the model load.
            defer { self.didFinishRun?() }
            // The decode slot is shared with served requests - see OCRModelHost.
            var holdsDecode = false
            defer { if holdsDecode { Task { await OCRModelHost.shared.endDecode() } } }
            do {
                let loaded: OCRModel
                if let model = self.model {
                    loaded = model
                } else {
                    let expected = OCRModelCatalog.installedBytes(installed)
                    let baseline = omniGPUActiveMemory()
                    self.loadProgress = expected > 0 ? 0 : nil
                    let sampler = Task { [weak self] in
                        guard expected > 0 else { return }
                        while !Task.isCancelled {
                            let grown = max(0, omniGPUActiveMemory() - baseline)
                            let frac = min(0.99, Double(grown) / Double(expected))
                            await MainActor.run { self?.noteLoadProgress(frac) }
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                    }
                    defer { sampler.cancel() }
                    // From the shared host, not loaded here: a served request may already have the
                    // weights up, and two copies would not fit a 16 GB Mac.
                    loaded = try await OCRModelHost.shared.acquire(dir: modelDir)
                    self.loadProgress = nil
                    // Left OCR mode while the weights were loading: `deactivate` found no model to
                    // let go of, so the lease is returned here instead of being held out of mode.
                    guard self.runToken == token else {
                        await OCRModelHost.shared.release()
                        return
                    }
                    // A Stop during the load lets a second run start and acquire again; whichever
                    // arrives second hands its lease back, so the session holds exactly one.
                    if self.model != nil {
                        Task { await OCRModelHost.shared.release() }
                    } else {
                        self.model = loaded
                    }
                }
                guard self.runToken == token else { return }
                // A served request may be decoding; the workspace waits for it (never the reverse,
                // see OCRModelHost), still showing the loading state.
                holdsDecode = await OCRModelHost.shared.beginDecode(.session)
                guard self.runToken == token else { return }
                // The two boundaries a stop can land between: the weights are up, but no page has
                // produced a token yet. That window is the group prologue - every page of the
                // group rasterised, then `rampRows` of them prefilled - and it is the one stretch
                // of a run with no decode step to carry a cancellation check.
                omniPerfLog("ocr-model-ready")
                if self.currentRun == thisRun {
                    self.markPreSettled()
                    self.phase = .running
                }

                // One PDFDocument per file, not per page. `PDFDocument(url:)` re-parses the whole
                // cross-reference table, and doing that twice for every page of a 200-page scan is
                // pure overhead before a single pixel is rendered.
                let documents = PDFCache()

                while true {
                    if gate.isStopped || self.runToken != token { break }
                    // The next PENDING page, wherever it is - not a cursor that only moves forward.
                    // A page re-queued by clicking its thumbnail can sit behind the last one done,
                    // and a drop that lands mid-run appends ahead of it; both are just "pending".
                    guard let index = self.pages.firstIndex(where: {
                        $0.state == .pending && !self.awaitingCache.contains($0.id)
                    }), self.jobs.indices.contains(index) else { break }
                    let job = self.jobs[index]

                    // A pause holds here, between pages, and nowhere else.
                    if gate.isPaused {
                        self.notePauseHeld()
                        self.isHolding = true
                        while gate.isPaused, !gate.isStopped, self.runToken == token {
                            try? await Task.sleep(for: .milliseconds(120))
                        }
                        self.isHolding = false
                        if gate.isStopped || self.runToken != token { break }
                    }

                    // A GROUP of pages, if this Mac can hold one. Decoding pages together is
                    // faster per page than decoding them in turn (measured on a 40-page scan: 194
                    // aggregate tok/s one at a time, 295 at 11, 401 at 32) and unlike a second
                    // worker process it needs one copy of the weights, so a 16 GB laptop gets it
                    // too. `recommendedWidth` returns 1 when the machine or the document is too
                    // small, and then this falls through to the page-at-a-time path below.
                    // Only pages from ONE drop group together. The readout counts within a drop
                    // batch, so a group spanning two of them would have no honest page numbers -
                    // and a file opened mid-run is a different thing the reader dropped, not part
                    // of what they are watching. A multi-file drop is a single batch, so several
                    // files opened together still decode together.
                    let pending = self.pages.indices.filter {
                        self.pages[$0].state == .pending && !self.awaitingCache.contains($0)
                    }
                    let queued = pending.first.map { first in
                        pending.filter { self.pages[$0].batch == self.pages[first].batch }
                    } ?? []
                    let chosen = Settings.batchWidth
                    // A chosen width is honoured as asked, including 1 - the setting exists so a
                    // reader can put the machine back on the page-at-a-time path. Only Automatic
                    // consults the sizing rule, which returns 1 below the width worth batching.
                    let width = chosen > 0
                        ? min(chosen, queued.count)
                        : OCRBatchPlan.recommendedWidth(modelBytes: loaded.weightBytes,
                                                        pageCount: queued.count)
                    // BALANCED groups, not greedy ones. Greedy packing leaves a stub - 40 pages
                    // at width 32 becomes 32 and 8 - and a narrow group costs nearly as much per
                    // step as a full one, so the stub is paid for twice: once in throughput and
                    // once in the wait before its first token. Splitting evenly (20 and 20) is
                    // free on both counts: measured 401 tok/s against 399, and the wait before
                    // the first word falls from 10.0 s to 6.3 s.
                    //
                    // A NARROW OPENING group was tried for that wait and rejected: it puts words
                    // up in 1.2 s but costs 16% (399 -> 337), because a group runs as long as its
                    // longest page and a 4-page opener holding a 1309-token page decodes almost
                    // serially. Continuous batching is the fix for that, not a smaller group.
                    let groupCount = max(1, (queued.count + width - 1) / width)
                    let effective = width > 1
                        ? (queued.count + groupCount - 1) / groupCount
                        : width
                    if effective > 1 {
                        // Continuous decoding schedules ROWS, so it needs the whole queue in one
                        // call: handed a slice exactly as wide as the batch it has nothing to
                        // admit and quietly behaves like the static path.
                        let group = OCRRuntimeFlags.continuousBatch
                            ? queued : Array(queued.prefix(effective))
                        await self.runGroup(group, width: effective, model: loaded,
                                            settings: settings, documents: documents,
                                            gate: gate, token: token)
                        continue
                    }

                    self.startRateClock()
                    self.pages[index].state = .running
                    self.runningIndex = index
                    if !self.userPinnedDocument,
                       let doc = self.documents.first(where: { $0.pageIDs.contains(index) }),
                       doc.id != self.selectedDocumentID {
                        self.selectedDocumentID = doc.id
                    }
                    if !self.userPinnedSelection { self.selection = nil }

                    // The decode runs off the main actor; updates come back through a Sendable
                    // callback that hops to the main actor to touch the observable state.
                    let pageStart = Date()
                    let result: OCRModel.Result? = await Task.detached(priority: .userInitiated) {
                        guard let image = Self.load(job, documents: documents) else { return nil }
                        return try? loaded.transcribeAuto(
                            image: image,
                            prompt: settings.prompt,
                            draftLength: settings.draftLength,
                            loopGuard: settings.loopGuard,
                            onStream: { update in
                                Task { @MainActor [weak self] in
                                    // The token check is what stops a decode belonging to the
                                    // previous document from writing into this one: a detached task
                                    // is not cancelled by its parent, so it keeps streaming until
                                    // its own loop notices the stop flag.
                                    guard let self, self.runToken == token,
                                          self.texts.indices.contains(index) else { return }
                                    self.texts[index] = update.text
                                    // See the batched handler: `pages[index].tokens` is only read
                                    // once the page is `.done`, and writing it per update churns
                                    // the whole `pages` array and so the whole rail.
                                    self.liveTokens[index] = update.tokens
                                                self.noteRate()
                                    self.streamTick &+= 1
                                }
                            },
                            shouldContinue: {
                                GPUInteractive.yieldWhileBusy()
                                return !gate.isStopped && !gate.isDropped(index)
                            })
                    }.value

                    guard self.runToken == token, self.texts.indices.contains(index) else { return }
                    self.liveTokens[index] = nil
                    if gate.isDropped(index) { continue }
                    if let result, !result.text.isEmpty {
                        self.texts[index] = result.text
                        self.pages[index].truncatedByStop = result.stoppedBy == .cancelled
                        self.pages[index].tokens = result.tokens.count
                        self.pages[index].tokensPerSecond = result.decodeTokensPerSecond
                        self.pages[index].state = .done
                        self.lastDoneIndex = index
                        if !self.find.isEmpty { self.rebuildMatches() }
                        self.settledTokens += result.tokens.count
                        self.noteRate()
                        self.cacheStore(index)
                    } else {
                        self.pages[index].state = .failed
                    }
                    self.pages[index].seconds = Date().timeIntervalSince(pageStart)
                    if gate.isStopped { break }
                }
                tick.cancel()
                self.runningIndex = nil
                if omniPerfEnabled {
                    let done = self.pages.filter { $0.state == .done && !$0.restored }
                    let tokens = done.reduce(0) { $0 + $1.tokens }
                    let secs = Date().timeIntervalSince(started)
                    omniPerfLog(String(format: "ocr-run-done pages=%d tokens=%d %.1fs %.0f tok/s",
                                       done.count, tokens, secs, secs > 0 ? Double(tokens) / secs : 0))
                }
                self.noteRunEnded()
                if self.runToken == token, self.currentRun == thisRun {
                    // A Pause on the last group: the loop leaves before it reaches its hold, and the
                    // finished readout showed Resume, Stop and "Finishing this page".
                    self.isPaused = false
                    self.isHolding = false
                    self.phase = .finished
                    self.scheduleReadoutDismissal()
                }
            } catch {
                tick.cancel()
                guard self.runToken == token, self.currentRun == thisRun else { return }
                // `.failed` is for when there is nothing left to show, and its one button wipes the
                // workspace. With text on screen the document stays; the queue goes dim, and clicking
                // a page tries the load again.
                if self.pages.contains(where: { $0.state == .done }) {
                    self.discardQueue()
                    self.phase = .finished
                    self.scheduleReadoutDismissal()
                    self.post(notice: String(localized: "Couldn\u{2019}t load the OCR model.", comment: "OCR pane, notice at the top: the model's files could not be loaded into memory"))
                } else {
                    self.phase = .failed(String(localized: "Loading \(modelDir.lastPathComponent): \(String(describing: error))", comment: "OCR pane, the details under \"Couldn\u{2019}t transcribe that document\". First placeholder: the model folder's name. Second: the error as the system gives it"))
                }
            }
        }
    }

    /// Decode a group of pages together.
    ///
    /// Every page in the group streams at once - they all produce a token per step - so the
    /// workspace shows live text for whichever one the reader is on, and the rail fills in as each
    /// finishes. The group is the pause and stop boundary, the way a single page was.
    private func runGroup(_ group: [Int], width: Int, model loaded: OCRModel,
                          settings: (prompt: String?, draftLength: Int, loopGuard: Bool),
                          documents: PDFCache, gate: OCRRunGate, token: Int) async {
        startRateClock()
        prefilled = 0
        let continuous = OCRRuntimeFlags.continuousBatch
        // Static prefills every page before anything decodes, so the whole group is running and
        // the wait is worth counting. Continuous admits a few rows and grows, so pages become
        // running as they arrive and there is no long still moment to report.
        prefillTarget = continuous ? 0 : group.count
        if !continuous { for index in group { pages[index].state = .running } }
        runningIndex = group.first
        isGroupRunning = group.count > 1
        // `documents` here is the PDF cache parameter, not the tab list - hence `self`.
        if !userPinnedDocument, let first = group.first,
           let doc = self.documents.first(where: { $0.pageIDs.contains(first) }),
           doc.id != selectedDocumentID {
            selectedDocumentID = doc.id
        }
        if !userPinnedSelection { selection = nil }

        let jobs = group.map { self.jobs[$0] }
        let started = Date()
        // Positions in `results` and in every callback's `slot` are positions in `group`. A page is
        // rendered when the batch admits it, not before: rendering the whole queue up front was
        // 4.5 s before the first token on a 200-page scan, with ~1.2 GB of pixels held for the run.
        // A page that cannot be rendered finishes as `.unreadable` and the rest carry on - it used
        // to fail the group, leaving every page PENDING for the run loop to pick up again forever.
        let live = group
        let inbox = StreamInbox()
        let sources: [@Sendable () -> OCRImage?] = jobs.map { job in
            { Self.load(job, documents: documents) }
        }
        let outcome: (results: [OCRModel.Result], threw: Bool) =
            await Task.detached(priority: .userInitiated) {
            let decoded = try? loaded.transcribeBatched(
                sources: sources,
                prompt: settings.prompt,
                width: width,
                loopGuard: settings.loopGuard,
                // ONE main-actor turn per emission tick, not one per page: every live row emits on
                // the same tick, and 32 separate hops each mutating `texts` invalidated the panes 32
                // times where once carries the same text.
                onStream: { slot, update in
                    guard inbox.put(slot, update) else { return }
                    Task { @MainActor [weak self] in
                        let updates = inbox.take()
                        guard let self, self.runToken == token else { return }
                        for (slot, update) in updates where slot < live.count {
                            let index = live[slot]
                            guard self.texts.indices.contains(index),
                                  self.pages[index].state == .running else { continue }
                            self.texts[index] = update.text
                            // NOT `pages[index].tokens`: it is only read once a page is `.done`,
                            // and `settle` sets it from the final result. Writing it per update
                            // mutated the whole `pages` array 24 times a second, which invalidates
                            // every row of the rail - `PageThumb.body` was all over the profile.
                            self.liveTokens[index] = update.tokens
                        }
                        if self.firstTokenPending { self.firstTokenPending = false; omniPerfLog("ocr-first-token memoryLimit=\(omniLiveMemoryLimitMB()) MB") }
                        // Guarded: the workspace's body reads it, and this runs on every update.
                        if self.prefillTarget != 0 { self.prefillTarget = 0 }
                        self.noteRate()
                        self.streamTick &+= 1
                    }
                },
                onPrefill: { done, total in
                    Task { @MainActor [weak self] in
                        guard let self, self.runToken == token else { return }
                        self.prefilled = done
                        self.prefillTarget = total
                    }
                },
                onFinish: { slot, result in
                    // A page lands the moment ITS sequence stops, not when the group returns. Its
                    // tab ring, the rail and the counter all read the same page states, so holding
                    // ten finished pages back until the slowest one stops froze every one of them.
                    Task { @MainActor [weak self] in
                        guard let self, self.runToken == token, slot < live.count else { return }
                        let index = live[slot]
                        guard self.pages.indices.contains(index) else { return }
                        if result.stoppedBy == .unreadable {
                            self.fail(index)
                            return
                        }
                        guard self.pages[index].state == .running,
                              !result.text.isEmpty else { return }
                        self.settle(index, with: result)
                    }
                },
                onAdmit: { page in
                    // Continuous decoding brings rows in as it goes, so a page becomes running
                    // when its row is admitted rather than when the group starts.
                    Task { @MainActor [weak self] in
                        guard let self, self.runToken == token, page < live.count else { return }
                        let index = live[page]
                        guard self.pages.indices.contains(index),
                              self.pages[index].state == .pending else { return }
                        self.pages[index].state = .running
                        if self.runningIndex == nil { self.runningIndex = index }
                    }
                },
                // A pause stops ADMISSION rather than freezing mid-page: the batch drains to
                // nothing and the run loop's own hold takes over, which is the page boundary the
                // pause has always meant.
                // ADMISSION IS WHERE THE BIG SUBMISSION IS: admitting a row runs a whole page's
                // vision tower and LM prefill, ~650 ms that cannot be taken back once submitted,
                // and a query landing behind one waits it out. Holding admission while interactive
                // work is in flight is what keeps a search from queueing behind a prefill.
                shouldAdmit: { !gate.isPaused && !GPUInteractive.isBusy },
                shouldDrop: { slot in slot < live.count && gate.isDropped(live[slot]) },
                // Polled once per decode step, so this is the finest granularity the loop has.
                shouldContinue: {
                    GPUInteractive.yieldWhileBusy()
                    return !gate.isStopped
                })
            return (decoded ?? [], decoded == nil)
        }.value
        let results = outcome.results

        guard runToken == token else { return }
        for (slot, index) in live.enumerated()
        where slot < results.count && results[slot].stoppedBy == .unreadable {
            fail(index)
        }
        // A decode that threw produced nothing for the pages it never admitted; they are failures
        // too, or the loop would hand them straight back to it.
        if outcome.threw { for index in live { fail(index) } }
        let seconds = Date().timeIntervalSince(started) / Double(max(group.count, 1))
        for (slot, index) in live.enumerated() {
            guard texts.indices.contains(index) else { continue }
            // Most of these are already settled by `onFinish`; this is the backstop for a page
            // whose callback lost the race with the group returning, and for the ones that failed.
            if pages[index].state == .running {
                if slot < results.count, !results[slot].text.isEmpty {
                    settle(index, with: results[slot])
                } else {
                    liveTokens[index] = nil
                    pages[index].state = gate.isStopped ? .stopped : .failed
                }
            }
            // A page the scheduler never admitted - because the run was paused or stopped while
            // it was still queued - stays PENDING, so resuming picks it up where it was left.

            pages[index].seconds = seconds
        }
        if !find.isEmpty { rebuildMatches() }
        noteRate()
        prefillTarget = 0
        runningIndex = nil
        isGroupRunning = false
    }

    /// A page that could not be read, or whose decode failed. Never handed back to the run loop.
    private func fail(_ index: Int) {
        guard pages.indices.contains(index),
              pages[index].state == .pending || pages[index].state == .running else { return }
        liveTokens[index] = nil
        pages[index].state = .failed
    }

    /// Record a finished page: its text, its counters, and the rate they feed.
    private func settle(_ index: Int, with result: OCRModel.Result) {
        texts[index] = result.text
        pages[index].truncatedByStop = result.stoppedBy == .cancelled
        pages[index].tokens = result.tokens.count
        pages[index].tokensPerSecond = result.decodeTokensPerSecond
        pages[index].state = .done
        lastDoneIndex = index
        if completedPages == 1, let decodeStart {
            omniPerfLog(String(format: "ocr-first-page-done %.1fs", Date().timeIntervalSince(decodeStart)))
        }
        if omniPerfEnabled, let decodeStart {
            omniPerfLog(String(format: "ocr-page-done page=%d chars=%d %.2fs", index + 1, result.text.count,
                               Date().timeIntervalSince(decodeStart)))
        }
        settledTokens += result.tokens.count
        liveTokens[index] = nil
        // Following moves on with the run. In continuous decoding `runningIndex` was the group's
        // first page for the whole queue, so the transcript sat on page 1 while page 30 decoded.
        if runningIndex == index || runningIndex.map({ pages[$0].state != .running }) == true {
            runningIndex = pages.indices.first { pages[$0].state == .running }
        }
        noteRate()
        if !find.isEmpty { rebuildMatches() }
        cacheStore(index)
    }

    /// Start the rate clock at the first page's decode, not at the run's, so loading four and a
    /// half gigabytes of weights is not charged to the transcription.
    private func resetRate() {
        currentTokensPerSecond = 0
        decodeStart = nil
        settledTokens = 0
        liveTokens = [:]
    }

    private func startRateClock() {
        if decodeStart == nil { decodeStart = Date() }
    }

    private func noteRate() {
        guard let decodeStart else { return }
        let seconds = Date().timeIntervalSince(decodeStart)
        guard seconds > 0 else { return }
        currentTokensPerSecond = Double(settledTokens + liveTokens.values.reduce(0, +)) / seconds
    }

    /// Thumbnails are rendered off the main actor and land as they finish, so a long document
    /// fills its sidebar progressively instead of blocking the drop.
    ///
    /// Tied to the document, not to a run: this is the only render a page gets, so stopping the run
    /// or leaving OCR mode must not cost it, or the rail's rows stay blank until the file is reopened.
    private func renderThumbnails(from start: Int) {
        let pending = Array(jobs[start...])
        let epoch = documentEpoch
        thumbs.append(Task.detached(priority: .utility) {
            let documents = PDFCache()
            for (offset, job) in pending.enumerated() {
                let index = start + offset
                if Task.isCancelled { return }
                let image = Self.thumbnail(job, documents: documents)
                await MainActor.run { [weak self] in
                    // Without the token, a slow render from the PREVIOUS document lands on this
                    // one and the rail shows the wrong pages.
                    guard let self, self.documentEpoch == epoch,
                          self.pages.indices.contains(index) else { return }
                    self.pages[index].thumbnail = image
                }
            }
        })
    }

    private nonisolated static func thumbnail(_ job: PageJob, documents: PDFCache) -> NSImage? {
        switch job {
        case .pdfPage(let url, let index):
            guard let document = documents.document(url),
                  let cg = FileExtractor.renderPDFPage(document, index: index, maxDimension: 260)
            else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        case .image(let url):
            // Decoded AT the rail's size by ImageIO (a JPEG at a fraction of its scale), never the
            // whole picture decoded and drawn down for a sheet 132 points tall. 520 pixels is what
            // the drawn-down copy held on a Retina display.
            guard let cg = FileExtractor.loadImage(url, maxDimension: 520) else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        }
    }

    private nonisolated static func load(_ job: PageJob, documents: PDFCache) -> OCRImage? {
        switch job {
        case .pdfPage(let url, let index):
            // 200 dpi on A4's long edge: past this the tile grid does not change, so more pixels
            // only cost resampling time.
            guard let document = documents.document(url),
                  let cg = FileExtractor.renderPDFPage(document, index: index, maxDimension: 2384)
            else { return nil }
            return try? OCRPreprocess.rgb(from: cg)
        case .image(let url):
            // Oriented: a phone photo of a page must reach the model upright.
            return try? OCRPreprocess.loadOriented(contentsOf: url)
        }
    }

    // MARK: - Document actions
    //
    // These live on the session, not in the view, because both the toolbar and the File menu
    // invoke them and the menu is the only place a keyboard shortcut actually fires.

    /// Both panels are presented as SHEETS on the document's own window rather than as app-modal
    /// windows, which is how macOS attaches a file operation to the document it belongs to. Neither
    /// carries a `message`: the system dialog already says what it is, and a sentence of our own
    /// inside it is chrome the platform does not use.
    func chooseAndOpen() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        panel.canChooseDirectories = false
        // Kept in step with `isSupported` - a panel that refuses a file the drop target accepts
        // reads as a bug in the feature, not as a filter.
        panel.allowedContentTypes = [.pdf, .png, .jpeg, .tiff, .heic, .bmp, .gif, .webP, .image]
        present(panel) { [weak self] in self?.open(urls: panel.urls) }
    }

    /// What a drop or a paste onto the TRANSCRIPTION pane does. Reaching here means the payload
    /// has already been read and resolved by DropIntake; this is only the action.
    ///
    /// Turn a resolved item into an open document. Bytes and bitmaps have to become a FILE first,
    /// because everything downstream works from one - the page rasteriser, and the transcript
    /// cache's key, which is a hash of the CONTENT, so the same image pasted twice still hits the
    /// cache despite a fresh path each time.
    func accept(_ item: DroppedItem) {
        switch item {
        case .file(let url):
            open(urls: [url])
        case .imageData(let data, let ext):
            openImage(data: data, ext: ext)
        case .image(let img):
            guard let tiff = img.tiffRepresentation,
                  let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:])
            else { return reject(String(localized: "That image couldn\u{2019}t be read.", comment: "OCR pane: a pasted or dropped picture could not be decoded")) }
            openImage(data: png, ext: "png")
        case .text:
            break   // not requested: wantsText is false on every call above
        }
    }

    private func openImage(data: Data, ext: String) {
        // Its own directory so the file can carry a name worth showing in the tab, without two
        // pastes colliding on it.
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("omni-paste-\(UUID().uuidString)", isDirectory: true)
        let name = String(localized: "Pasted image", comment: "Name of the OCR tab for a picture pasted from the clipboard. It is used as a file name: no slash and no colon")
        let url = dir.appendingPathComponent("\(name).\(ext)")
        do {
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try data.write(to: url)
        } catch {
            return reject(String(localized: "Couldn\u{2019}t save the pasted image: \(error.localizedDescription)", comment: "OCR pane: a pasted picture could not be written to a temporary file. Placeholder: the system's reason"))
        }
        open(urls: [url])
    }

    /// Say why nothing happened, without tearing down a document the user is reading.
    func reject(_ message: String) {
        if pages.isEmpty { phase = .failed(message) } else { post(notice: message) }
    }

    func copyMarkdownToPasteboard() {
        OmniPasteboard.copy(documentMarkdown)
        post(notice: String(localized: "Copied", comment: "OCR pane, notice at the top after Copy Markdown: the transcription is on the clipboard"), symbol: "checkmark.circle.fill", seconds: 1.6)
    }

    func exportMarkdown() { saveVisibleDocument { _ in } }

    /// `done(true)`: written to the file the reader chose.
    private func saveVisibleDocument(then done: @escaping @MainActor (Bool) -> Void) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [Self.markdownType]
        panel.nameFieldStringValue = suggestedFileName
        present(panel, onCancel: { done(false) }) { [weak self] in
            guard let self, let url = panel.url else { return done(false) }
            do {
                try self.documentMarkdown.write(to: url, atomically: true, encoding: .utf8)
                if let id = self.visibleDocument?.id, let text = self.edits[id]?.text { self.edits[id]?.saved = text }
                done(true)
            } catch {
                self.post(notice: String(localized: "Couldn\u{2019}t save: \(error.localizedDescription)", comment: "OCR pane, notice at the top: the Markdown file could not be written. Placeholder: the system's reason"))
                done(false)
            }
        }
    }

    nonisolated static let markdownType = UTType(filenameExtension: "md") ?? .plainText

    var suggestedFileName: String {
        let base = visibleDocument?.name ?? documentName
        return (base as NSString).deletingPathExtension + ".md"
    }

    private func present(_ panel: NSSavePanel, onCancel: (() -> Void)? = nil, onOK: @escaping () -> Void) {
        guard let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }) else {
            if panel.runModal() == .OK { onOK() } else { onCancel?() }
            return
        }
        panel.beginSheetModal(for: window) { response in
            guard response == .OK else { onCancel?(); return }
            onOK()
        }
    }

    /// The file a page came from, if it has one: the image itself, or the PDF a page belongs to.
    /// What the rail's context menu acts on, so Reveal and Open mean the same here as anywhere
    /// else in the app.
    func sourceURL(for id: Int) -> URL? {
        guard pages.indices.contains(id) else { return nil }
        return Self.fileURL(of: pages[id].source)
    }

    /// The file a page came from, from the page itself - for a view that already holds the page
    /// and must not depend on the whole `pages` array to find it.
    nonisolated static func fileURL(of source: Source) -> URL? {
        switch source {
        case .none: return nil
        case .file(let url): return url
        case .pdfPage(let url, _): return url
        }
    }

    /// The page at reading resolution, or the rail's thumbnail while the full render is in
    /// flight - a page that is already on screen in the navigator should not become a blank
    /// rectangle for the time it takes to render it larger.
    func pageImage(for id: Int) -> NSImage? {
        if let ready = pageImages[id] { return ready }
        return pages.indices.contains(id) ? pages[id].thumbnail : nil
    }

    /// Renders one page off the main thread and publishes it. Driven by the view's `task(id:)`
    /// rather than from `pageImage(for:)`, so nothing is started during a view update.
    func loadPageImage(_ id: Int) async {
        guard pageImages[id] == nil, jobs.indices.contains(id) else { return }
        let job = jobs[id]
        let token = runToken
        let image = await Task.detached(priority: .userInitiated) {
            Self.fullPageImage(job, documents: PDFCache())
        }.value
        // Same guard the thumbnail render uses: a slow render from the PREVIOUS document must not
        // land on this one.
        guard runToken == token, let image, pageImages[id] == nil else { return }
        pageImages[id] = image
        pageImageOrder.removeAll { $0 == id }
        pageImageOrder.append(id)
        while pageImageOrder.count > Self.pageImageLimit {
            pageImages.removeValue(forKey: pageImageOrder.removeFirst())
        }
    }

    private nonisolated static func fullPageImage(_ job: PageJob, documents: PDFCache) -> NSImage? {
        switch job {
        case .pdfPage(let url, let index):
            guard let document = documents.document(url),
                  let cg = FileExtractor.renderPDFPage(document, index: index, maxDimension: 2048)
            else { return nil }
            return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
        case .image(let url):
            return NSImage(contentsOf: url)
        }
    }

    /// A file Quick Look can show for this page.
    ///
    /// An image drop previews the original file, at its own resolution and with its own metadata.
    /// A PDF page has no file of its own, so one is rendered once into the caches directory and
    /// reused - previewing the whole PDF instead would open it at page 1, which is the wrong page
    /// every time but the first.
    func previewURL(for id: Int) -> URL? {
        guard pages.indices.contains(id) else { return nil }
        switch pages[id].source {
        case .none:
            return nil
        case .file(let url):
            return url
        case .pdfPage(let url, let index):
            if let cached = previewCache[id] { return cached }
            guard let document = PDFDocument(url: url),
                  let cg = FileExtractor.renderPDFPage(document, index: index, maxDimension: 2048)
            else { return nil }
            let rep = NSBitmapImageRep(cgImage: cg)
            guard let data = rep.representation(using: .png, properties: [:]) else { return nil }
            let name = "\(url.deletingPathExtension().lastPathComponent)-p\(index + 1).png"
            let out = FileManager.default.temporaryDirectory
                .appendingPathComponent("omni-ocr-preview", isDirectory: true)
            try? FileManager.default.createDirectory(at: out, withIntermediateDirectories: true)
            let file = out.appendingPathComponent(name)
            guard (try? data.write(to: file)) != nil else { return nil }
            previewCache[id] = file
            return file
        }
    }

    static func isSupported(_ url: URL) -> Bool {
        ["pdf", "png", "jpg", "jpeg", "tif", "tiff", "heic", "heif", "bmp", "gif", "webp", "avif"]
            .contains(url.pathExtension.lowercased())
    }

    /// A file whose text can already be read without a model. Asked by UTType rather than by
    /// extension so a `.swift`, a `.csv` and a `.md` all answer the same way.
    static func isAlreadyText(_ url: URL) -> Bool {
        guard let type = try? url.resourceValues(forKeys: [.contentTypeKey]).contentType
        else { return false }
        return type.conforms(to: .text)
    }

    /// Why a drop was refused, in the terms the person who made it would use. Dropping a .md on
    /// an OCR pane is not a mistake about the app, it is a reasonable thing to try - so the answer
    /// is what is already true of the file, not that this pane cannot read it.
    static func rejection(for urls: [URL]) -> String {
        let text = urls.filter { isAlreadyText($0) }
        if !text.isEmpty {
            let message = text.count == 1
                ? String(localized: "\(text[0].lastPathComponent) is already text.", comment: "OCR pane, under \"Nothing to transcribe\": the dropped file needs no transcription. Placeholder: its file name")
                : String(localized: "Those files are already text.", comment: "OCR pane, under \"Nothing to transcribe\": the dropped files need no transcription")
            alreadyTextRejection = message
            return message
        }
        return String(localized: "Unsupported file type.", comment: "OCR pane: what was dropped is not a PDF or an image it can transcribe")
    }

    /// The last refusal of files that are text already. The pane asks by this and not by the words, which are in the
    /// app's language (OCRView's Failure).
    private(set) static var alreadyTextRejection: String?
}

/// Stop and pause signals the decode loop can read from its own thread. `Task.isCancelled` cannot
/// serve here: the decode runs in a detached task, which a parent's cancellation does not reach.
private final class OCRRunGate: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    private var paused = false
    var isStopped: Bool { lock.withLock { stopped } }
    var isPaused: Bool { lock.withLock { paused } }
    func stop() { lock.withLock { stopped = true; paused = false } }
    func pause() { lock.withLock { paused = true } }
    func resume() { lock.withLock { paused = false } }
    /// Pages of a closed tab. The batch drops their rows and never admits them.
    private var dropped = Set<Int>()
    func drop(_ pages: Set<Int>) { lock.withLock { dropped.formUnion(pages) } }
    func isDropped(_ page: Int) -> Bool { lock.withLock { dropped.contains(page) } }
}

/// Stream updates from the decode thread, held until the main actor takes them all at once. The
/// latest update per page wins; `put` returns true when the caller should schedule the take.
private final class StreamInbox: @unchecked Sendable {
    private let lock = NSLock()
    private var pending: [Int: OCRModel.StreamUpdate] = [:]
    private var scheduled = false
    func put(_ slot: Int, _ update: OCRModel.StreamUpdate) -> Bool {
        lock.withLock {
            pending[slot] = update
            if scheduled { return false }
            scheduled = true
            return true
        }
    }
    func take() -> [Int: OCRModel.StreamUpdate] {
        lock.withLock {
            defer { pending = [:]; scheduled = false }
            return pending
        }
    }
}

/// One `PDFDocument` per file for the lifetime of a lane. Confined to a single serial consumer;
/// the lock guards the dictionary, not concurrent rendering of one document.
private final class PDFCache: @unchecked Sendable {
    private let lock = NSLock()
    private var documents: [URL: PDFDocument] = [:]
    func document(_ url: URL) -> PDFDocument? {
        lock.withLock {
            if let hit = documents[url] { return hit }
            let opened = PDFDocument(url: url)
            documents[url] = opened
            return opened
        }
    }
}

extension OCRSession {
    struct InstalledModel { let variant: OCRModelCatalog.Variant; let dir: URL }

    /// The variant to use when several are installed: highest fidelity first, since the user who
    /// downloaded two is unlikely to want the weaker one silently chosen.
    nonisolated static func installedModel() -> InstalledModel? {
        for variant in OCRModelCatalog.Variant.allCases {
            if OCRModelCatalog.isInstalled(variant), let dir = OCRModelCatalog.installDir(for: variant) {
                return InstalledModel(variant: variant, dir: dir)
            }
        }
        return nil
    }
}


