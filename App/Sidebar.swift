import SwiftUI
import AppKit
import OmniKit
import OmniLink

/// One selectable row in the sidebar - a folder, or a history query - so both participate in the
/// List's native selection (focus highlight, arrow keys, Delete).
enum SidebarSelection: Hashable {
    case recents
    case folder(URL)
    case photos(String)   // a Photos source, by its root key
    case clipboard
    case screenshots
    case history(String)
    /// A linked Mac (by peer id), or a folder it shares (docs/notes/link.md).
    case linkedMac(String)
    case linkedFolder(String, String)
}

/// Drops the List's own background on Tahoe so the window's sidebar material is what shows.
private struct SidebarMaterial: ViewModifier {
    func body(content: Content) -> some View {
        if #available(macOS 26.0, *) {
            content.scrollContentBackground(.hidden)
        } else {
            content
        }
    }
}

/// FINDER'S TAHOE SELECTION, measured side by side on one display: a light grey rounded fill
/// (239 on the 250 sidebar, where AppKit's own is 220) with the row's icon AND title in the accent
/// colour, where ours kept them black and grey. AppKit's highlight is switched off on this outline
/// view (SidebarHighlightOff) and the row draws Finder's instead, so the pill does not change with
/// keyboard focus the way AppKit's does - Finder's never does either.
private struct SidebarSelectionKey: EnvironmentKey { static let defaultValue: SidebarSelectionFlags? = nil }
private struct SidebarRowSelectedKey: EnvironmentKey { static let defaultValue = false }
extension EnvironmentValues {
    fileprivate var sidebarSelection: SidebarSelectionFlags? {
        get { self[SidebarSelectionKey.self] } set { self[SidebarSelectionKey.self] = newValue }
    }
    /// True inside the selected row: its icon and title take the accent colour.
    fileprivate var sidebarRowSelected: Bool {
        get { self[SidebarRowSelectedKey.self] } set { self[SidebarRowSelectedKey.self] = newValue }
    }
}

/// Which row is selected, as ONE FLAG PER ROW. The selection itself in the environment made every row
/// depend on it, so a click re-ran every row's modifier and the whole history section: 462 rows and
/// a 150 ms stall with 20,000 searches in History (perf script, 2026-10-26). A row observes its own
/// flag, and a selection change touches the two rows whose flag flips.
@MainActor final class SidebarSelectionFlags {
    @MainActor @Observable final class Flag { var on = false }
    private var flags: [SidebarSelection: Flag] = [:]
    private var current: SidebarSelection?

    func flag(_ tag: SidebarSelection) -> Flag {
        if let f = flags[tag] { return f }
        let f = Flag(); f.on = tag == current
        flags[tag] = f
        return f
    }

    func select(_ tag: SidebarSelection?) {
        guard tag != current else { return }
        if let old = current { flags[old]?.on = false }
        current = tag
        if let tag { flags[tag]?.on = true }
    }
}

private struct SidebarRow: ViewModifier {
    let tag: SidebarSelection
    @Environment(\.sidebarSelection) private var selection
    func body(content: Content) -> some View {
        let on = selection?.flag(tag).on ?? false
        content
            .environment(\.sidebarRowSelected, on)
            .tag(tag)
            .listRowBackground(SidebarPill(on: on).padding(.horizontal, 10))
    }
}

/// The selected row's fill. ON macOS 27 THE SYSTEM'S OWN SIDEBAR CHANGED: a darker neutral pill, a black
/// semi-bold title, and every row's icon in the accent colour, all of it quieter in a window at the
/// back. Its values, read off a plain `List` on 27.2: 222 on 240 and 84 on 50, 235 on 244 and 66 on
/// 49 at the back. Still drawn here, because SwiftUI's pill turns into a solid accent bar the moment
/// the list has the keyboard, on 27 as on Tahoe, and Finder's never does.
private struct SidebarPill: View {
    let on: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.controlActiveState) private var active
    var body: some View {
        RoundedRectangle(cornerRadius: 8).fill(on ? Color.primary.opacity(strength) : .clear)
    }
    private var strength: Double {
        guard #available(macOS 27.0, *) else { return scheme == .dark ? 0.10 : 0.045 }
        return switch (scheme == .dark, active == .inactive) {
        case (false, false): 0.075
        case (false, true): 0.037
        case (true, false): 0.166
        case (true, true): 0.083
        }
    }
}

extension View {
    fileprivate func sidebarRow(_ tag: SidebarSelection) -> some View { modifier(SidebarRow(tag: tag)) }
    /// The selected row's icon and title: the accent colour, laid on the pill with a plus-darker
    /// blend in light mode. That is Finder's sidebar vibrancy, and what makes its blue (0,104,236)
    /// rather than the flat accent (0,122,255) - 122+239-255 and 255+239-255 over its 239 pill.
    /// On macOS 27 a title stays black and is semi-bold instead (SidebarPill).
    @ViewBuilder fileprivate func sidebarTint(_ on: Bool, else other: some ShapeStyle) -> some View {
        if #available(macOS 27.0, *) { modifier(SidebarTitle27(on: on, other: AnyShapeStyle(other))) }
        else { modifier(SidebarTint(on: on, other: AnyShapeStyle(other))) }
    }
    /// A row's icon: with the title before macOS 27, in the accent colour on every row there.
    @ViewBuilder fileprivate func sidebarIcon(_ on: Bool, else other: some ShapeStyle) -> some View {
        if #available(macOS 27.0, *) { modifier(SidebarIcon27()) }
        else { modifier(SidebarTint(on: on, other: AnyShapeStyle(other))) }
    }
}

private struct SidebarTitle27: ViewModifier {
    let on: Bool
    let other: AnyShapeStyle
    @Environment(\.controlActiveState) private var active
    func body(content: Content) -> some View {
        content.fontWeight(on ? .semibold : nil)
            .foregroundStyle(active == .inactive ? AnyShapeStyle(.secondary) : other)
    }
}

private struct SidebarIcon27: ViewModifier {
    @Environment(\.controlActiveState) private var active
    func body(content: Content) -> some View {
        content.foregroundStyle(active == .inactive ? AnyShapeStyle(.secondary) : AnyShapeStyle(.tint))
    }
}

private struct SidebarTint: ViewModifier {
    let on: Bool
    let other: AnyShapeStyle
    @Environment(\.colorScheme) private var scheme
    func body(content: Content) -> some View {
        content
            .foregroundStyle(on ? AnyShapeStyle(.tint) : other)
            .blendMode(on && scheme == .light ? .plusDarker : .normal)
    }
}

/// Turns AppKit's selection highlight off on the sidebar's table; SidebarRow draws it. Attached as
/// the List's background, so the nearest table above it is the sidebar's own - the walk goes up one
/// container at a time and takes the first table inside it. Re-applied on update: SwiftUI can
/// rebuild the table when the section structure changes (nested vs flat folders).
private struct SidebarHighlightOff: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { NSView() }
    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            var container = view.superview
            while let c = container {
                if let table = Self.firstTable(in: c) {
                    if table.selectionHighlightStyle != .none { table.selectionHighlightStyle = .none }
                    return
                }
                container = c.superview
            }
        }
    }
    private static func firstTable(in root: NSView) -> NSTableView? {
        if let t = root as? NSTableView { return t }
        for sub in root.subviews { if let t = firstTable(in: sub) { return t } }
        return nil
    }
}

struct Sidebar: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var dropTargeted = false
    @State private var selection: SidebarSelection?
    /// The rows' view of `selection` (SidebarSelectionFlags), the same reference for the view's life.
    /// Made on first use, not as the state's initial value: an initial value is built on EVERY init
    /// of this view, and a new object there makes each re-creation by the window a changed view, so
    /// the sidebar re-ran with every window render (18 times while typing a sentence, 2026-10-26).
    @State private var selectionFlags: SidebarSelectionFlags?
    /// A row marked because the scope came back to its place (Back, a typed `in:`), not clicked:
    /// the place is already on screen, so the click's work (enter it, a navigation stop) is skipped.
    @State private var markedOnly: SidebarSelection?
    /// The row was taken off because the scope moved away from it (reconcileSelection). Nobody picked
    /// "nothing", so the selection handler has nothing to do: it cleared the map, which is how
    /// Show Map on a selected folder wiped itself one update later.
    @State private var unmarkedOnly = false
    @State private var folds = SidebarFolds.load()


    /// A crawl root reports on its own pass; a folder a broader root covers has no pass to report
    /// on, so it gets the quieter row. Both are selectable, both browse, and both carry the folder
    /// context menu - which is what keeps "Add to Search Scope" reachable for a nested folder.
    /// Extracted from `body`: with the folder row, its four badge states and the shared
    /// context menu all inline, the whole `List` stopped type-checking in reasonable time.
    /// `open` is set for a folder with folders added inside it.
    @ViewBuilder private func folderRow(_ url: URL, depth: Int, open: Binding<Bool>?) -> some View {
        Group {
            if model.isCrawlRoot(url) {
                FolderRow(url: url, open: open,
                          deselect: { if selection == .folder(url) { selection = nil } })
            } else {
                CoveredFolderRow(url: url, open: open)
            }
        }
        .padding(.leading, CGFloat(depth) * 8)   // a linked Mac's folders sit 8 in, and so does each level here
    }

    /// The folder tree as the rows on screen: depth first, a folded folder's descendants left out.
    private struct VisibleFolder: Identifiable {
        let url: URL
        let depth: Int
        let hasChildren: Bool
        var id: String { url.path }
    }

    private var visibleFolders: [VisibleFolder] {
        var out: [VisibleFolder] = []
        func walk(_ nodes: [RootScope.Node], _ depth: Int) {
            for n in nodes {
                let kids = n.children ?? []
                out.append(VisibleFolder(url: n.url, depth: depth, hasChildren: !kids.isEmpty))
                if !kids.isEmpty, !folds.collapsed.contains("folder:" + n.url.path) { walk(kids, depth + 1) }
            }
        }
        walk(model.folderTree, 0)
        return out
    }

    /// ONE section holding both. They are the same thing to the user - places Omni indexes - and
    /// splitting them cost two headers and two "Add" rows to carry, on this machine, six folders
    /// and one photo library.
    ///
    /// "Index", singular, because there IS one: a single store that these folders and this photo
    /// library all feed. "Indices" would promise several. "Folders" was wrong once a photo library
    /// sat in the list, and "Sources" named the inputs where the user's question is what is IN the
    /// thing they search.
    ///
    /// Still assembled from extracted properties, not inlined: two badge-heavy row sets in one
    /// `List` literal is what exceeded the type checker before, and merging the SECTIONS does not
    /// change that.
    @ViewBuilder private var sourcesSection: some View {
            Section(isExpanded: $folds.section("Index")) {
                // NESTED, the way Finder's sidebar nests: the user's folders are a tree - a parent
                // and the folders they added inside it - and a flat list could not say so.
                //
                // FLAT ROWS AND A TRAILING CHEVRON, like a History day and a linked Mac, not an
                // OutlineGroup. Its disclosure triangle sat LEFT of the folder icon, out of line with
                // every other fold in this sidebar, and a List that has drawn one keeps a triangle
                // column for every row - the reason History and Linked Macs were built flat. The
                // children are indented under their parent; the fold state is in SidebarFolds.
                ForEach(visibleFolders) { f in
                    folderRow(f.url, depth: f.depth, open: f.hasChildren ? $folds.section("folder:" + f.url.path) : nil)
                        .sidebarRow(.folder(f.url))
                }
                photoRows
                // One "Add", and one PICKER behind it - see pickFolder. Whether the place is a
                // folder or the photo library falls out of what was selected.
                // The same icon column as every row above it (a 16pt slot, 7pt to the title): a
                // `Label` lays its icon out on its own metrics and sat a few points to the right.
                Button { SourcePicker.add(to: model) } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "plus").frame(width: 16)
                        Text("Add\u{2026}")
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                SidebarHeader("Index")
            }
    }

    /// Extracted for the same reason the folder rows are: two badge-heavy row sets in one `List`
    /// literal exceeded the type checker.
    @ViewBuilder private var photoRows: some View {
        ForEach(model.photoSources) { source in
            PhotoSourceRow(source: source,
                           deselect: { if selection == .photos(source.key) { selection = nil } })
            .sidebarRow(.photos(source.key))
        }
    }

    /// The three sections. Split from `body` because the modifier chain below plus three
    /// badge-heavy sections in one literal exceeded the type checker.
    private var list: some View {
        List(selection: $selection) {
            // FIRST AND ALWAYS, above every header, where Finder puts its own Recents - a new
            // install with nothing indexed has the row too, and it says so. Clipboard is the other
            // smart folder, so it sits beside Recents rather than among the user's sources.
            RecentsRow().sidebarRow(.recents)
            ClipboardRow().sidebarRow(.clipboard)
            ScreenshotsRow().sidebarRow(.screenshots)

            sourcesSection

            LinkedMacsSection(folds: $folds)

            // Past searches, grouped by time. Extracted into its own view so it re-renders only when
            // searchHistory changes - NOT on every indexing-progress publish (~12x/sec), which would
            // otherwise re-run the historyGroups date-bucketing on the main thread and jank the sidebar.
            HistorySections(folds: $folds)
        }
    }

    var body: some View {
        list
            .listStyle(.sidebar)
            .environment(\.sidebarSelection, selectionFlags)
            .onChange(of: selection, initial: true) { _, sel in
                let flags = selectionFlags ?? SidebarSelectionFlags()
                flags.select(sel)
                if selectionFlags == nil { selectionFlags = flags }
            }
            .background(SidebarHighlightOff())
        // Let the window's own sidebar material show through instead of the List's opaque fill.
        // The trailing inspector gets that for free because the system draws its background; a
        // sidebar List paints its own on top of it, which is what made this column read as a flat
        // panel next to a translucent one.
        //
        // Gated to macOS 26 for the same reason `toolbar(removing: .title)` is: Tahoe is the only
        // system this was looked at on, and the sidebar is chrome that has broken here before.
        .modifier(SidebarMaterial())
        // Selecting a history row runs it (native "smart folder" behavior). Folder selection just
        // highlights (folders are acted on via context menu / Delete).
        .onChange(of: folds) { _, f in f.save() }
        .onChange(of: selection) { _, sel in
            let unmarked = unmarkedOnly
            unmarkedOnly = false
            if let marked = markedOnly {
                markedOnly = nil
                if marked == sel { return }
            }
            if unmarked, sel == nil { return }
            if case .history(let id) = sel, let item = model.searchHistory.first(where: { $0.id == id }) {
                // If it couldn't run (e.g. a file query whose file is gone), drop the selection so the
                // row isn't left stuck-highlighted and a re-click still fires.
                if !model.runHistoryQuery(item) { selection = nil }
            }
            // Folder selection BROWSES that folder (precedence-gated in ContentView so an active
            // query/results always win) and scopes the search to it. Any other selection clears the
            // map; it must NOT clear the folder filter, because a history row applies its own
            // filters first and clearing here would wipe them straight back out.
            if case .folder(let url) = sel { model.enterFolder(url) }
            else if sel == .recents { model.enterRecents() }
            else if case .linkedMac(let id) = sel { model.enterLinkedMac(id) }
            else if case .linkedFolder(let id, let key) = sel { model.enterLinkedMac(id, folder: key) }
            else if sel == .clipboard { model.enterClipboard() }
            else if sel == .screenshots { model.enterScreenshots() }
            else if case .photos(let key) = sel,
                    let source = model.photoSources.first(where: { $0.key == key }) {
                // Was missing entirely: `.photos` fell into the else below, so clicking a photo
                // source highlighted the row and moved nothing.
                model.enterPhotoSource(source)
            } else { model.selectFolderForVisualization(nil) }
        }
        // Editing the query by hand invalidates a selected saved search: deselect (Finder drops
        // the smart-folder highlight the same way). This also fixes a dead click - selection is
        // sticky, so re-clicking the still-selected row never fired onChange and the results
        // stayed on the typed query.
        //
        // Keep the highlight in sync with the ACTIVE query (text or file). When the active query no
        // longer matches the selected history row, drop the selection - otherwise the row stays
        // "stuck" selected and clicking it again is a no-op (no selection change = no re-run), which
        // is why re-running a file history item sometimes did nothing.
        //
        // Watched from a child view: an `.onChange(of: model.rawQuery)` here makes the sidebar's
        // own body read the query, so it re-rendered on every keystroke.
        .background(RawQueryWatcher { raw in
            if case .history(let id) = selection,
               let item = model.searchHistory.first(where: { $0.id == id }),
               item.displayText != raw {
                deselectQuietly()
            }
            reconcileSelection()
        })
        .onChange(of: model.fileQuery) { _, _ in reconcileSelection() }
        // Leaving a linked Mac's scope (its chip, another row, a folder here) drops its highlight, and
        // the place gone to there by anything but its row (the chip, the listing, a shot's Open) takes it.
        .onChange(of: model.linkedScope) { _, scope in
            switch selection {
            case .linkedMac(let id) where scope?.peer != id || scope?.folder != nil: deselectQuietly()
            case .linkedFolder(let id, let key) where scope?.peer != id || scope?.folder != key: deselectQuietly()
            default: break
            }
            if scope != nil { reconcileSelection() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfSidebarSelect)) { perfSelect($0.object) }
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfLinkFold)) { note in
            if let id = note.object as? String { $folds.section("mac:" + id).wrappedValue.toggle() }
        }
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfHistoryFold)) { note in
            // The n-th History folder, newest first, as a click on its row would; -k the k-th month.
            guard let n = note.object as? Int else { return }
            let all = model.historyDays
            let pick = n >= 0 ? (all.indices.contains(n) ? all[n] : nil)
                              : all.filter(\.month).dropFirst(-n - 1).first
            if let d = pick { $folds.day(d.day, month: d.month, today: model.calendarDay).wrappedValue.toggle() }
        }
        .sheet(isPresented: Binding(get: { model.showPhotoPicker }, set: { model.showPhotoPicker = $0 })) { PhotoSourcePicker() }
        // The system's alert, not a sheet laid out by hand: macOS places the title and the buttons,
        // and where they go moves with each release (on 27.2: the title centred, the buttons stacked
        // at full width; the hand-laid sheet had a centred title over trailing buttons).
        .alert("No access to Photos", isPresented: Binding(get: { model.showPhotoDenied }, set: { model.showPhotoDenied = $0 })) {
            Button("Open Privacy Settings") {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Photos") {
                    NSWorkspace.shared.open(url)
                }
            }
            // "Not Now", not "Cancel": nothing is being cancelled, macOS already recorded the decision.
            Button("Not Now", role: .cancel) {}
        }
        .onDeleteCommand {
            switch selection {
            case .photos(let key):
                if let s = model.photoSources.first(where: { $0.key == key }) {
                    selection = nil
                    model.removePhotoSource(s)
                }
            case .folder(let url):
                selection = nil
                model.removeRoot(url)
            case .history(let id):
                if let item = model.searchHistory.first(where: { $0.id == id }) { model.removeHistory(item) }
                selection = nil
            case .recents, .clipboard, .screenshots, .linkedMac, .linkedFolder, .none: break   // unlinking asks first: Settings or the row's menu
            }
        }
        // Drag a folder in from Finder to add it as a search root - the most natural gesture on
        // macOS, alongside the existing Add Folder button.
        .dropDestination(for: URL.self) { urls, _ in
            guard !FileDrag.isActive else { return false }   // Omni's own drag: see FileDrag
            let dirs = urls.filter { $0.hasDirectoryPath }
            model.addRoots(dirs)
            return !dirs.isEmpty
        } isTargeted: { dropTargeted = $0 && !FileDrag.isActive }
        .overlay {
            if dropTargeted {
                DropRing()
            }
        }
    }

    /// PerfScript's sidebar steps: a row clicked, or the selection logged.
    private func perfSelect(_ object: Any?) {
        if let text = object as? String {
            if text.hasPrefix("photos:") { selection = .photos(String(text.dropFirst(7))) }
            omniPerfLog("sidebar selection=\(selection.map { "\($0)" } ?? "nil") scope=\(model.filterFolders.map(\.path)) recents=\(model.filterRecents)")
            return
        }
        guard let i = object as? Int else { return }
        if i == -1 { selection = .recents }
        else if i == -2 { selection = .clipboard }
        else if i == -3 { selection = .screenshots }
        else if i <= -100, model.searchHistory.indices.contains(-100 - i) { selection = .history(model.searchHistory[-100 - i].id) }
        else if model.roots.indices.contains(i) { selection = .folder(model.roots[i]) }
    }

    /// A folder has background work when it is mid full-index or mid live reconcile of
    /// file-system changes.

    /// Drop the history selection when it no longer matches the active query (text or file), so the
    /// row isn't left stuck-selected (which would make a re-click a no-op).
    private func reconcileSelection() {
        // A PLACE'S ROW IS SELECTED WHILE THE SEARCH IS SCOPED TO EXACTLY THAT PLACE, as Finder's
        // sidebar marks the folder the window shows. Clearing the box (or a subfolder entered from
        // the browser) left the row highlighted, and a click on a selected row changes nothing, so
        // it was dead until another row was clicked (review 2026-11-02). And marked again when the
        // scope comes back to it, as Back from a subfolder does in Finder.
        let scope = model.filterFolders.map(\.path)
        switch selection {
        case .folder(let url) where scope != [url.path]: deselectQuietly()
        case .clipboard where scope != [AppModel.clipboardDirectory.path]: deselectQuietly()
        case .screenshots where scope != [AppModel.screenshotsDirectory.path]: deselectQuietly()
        case .recents where !model.filterRecents: deselectQuietly()
        case .photos(let key) where model.browsedPhotoSource?.key != key: deselectQuietly()
        default: break
        }
        if selection == nil, model.fileQuery == nil {
            var place: SidebarSelection?
            if let source = model.browsedPhotoSource { place = .photos(source.key) }
            else if let linked = model.linkedScope { place = linked.folder.map { .linkedFolder(linked.peer, $0) } ?? .linkedMac(linked.peer) }
            else if model.filterRecents { place = scope.isEmpty ? .recents : nil }
            else if scope == [AppModel.clipboardDirectory.path] { place = .clipboard }
            else if scope == [AppModel.screenshotsDirectory.path] { place = .screenshots }
            else if scope.count == 1, let root = model.roots.first(where: { $0.path == scope[0] }) { place = .folder(root) }
            if let place { markedOnly = place; selection = place }
            return
        }
        guard case .history(let id) = selection else { return }
        // Match HistoryItem.id, which keys text items on the full typed string (rawQuery), not the
        // semantic remainder - otherwise a query with qualifiers would never match its own row.
        let q = model.rawQuery.trimmingCharacters(in: .whitespacesAndNewlines)
        // Must use the SAME namespaced scheme as HistoryItem.id ("file:<path>" / "query:<text>"),
        // otherwise the active id never matches and the row is wrongly deselected on every change.
        // A served row re-runs as an ordinary query, so its id ("serving:x") never equals the
        // active one ("query:x") and the row would deselect the instant it was clicked. Both
        // spellings of the same text count as active.
        var active: Set<String> = []
        if let fq = model.fileQuery { active.insert("file:\(fq.url.path)") }
        else if !q.isEmpty { active.insert("query:\(q)"); active.insert("serving:\(q)") }
        if !active.contains(id) { deselectQuietly() }
    }

    /// The row stops being lit because the scope moved on. Not a click: the handler below `selection`
    /// must not act on it, or it clears the map that Show Map has just put up.
    private func deselectQuietly() {
        unmarkedOnly = true
        selection = nil
    }

    /// Ask for library access (once), then offer the picker - or, if macOS already said no, the
    /// only thing that can change that answer.

}

/// The past-searches sections of the sidebar. A separate view so SwiftUI Observation re-renders it only
/// when `searchHistory` changes, not on every indexing-progress publish the parent Index section
/// reads - keeping the day grouping off the 12x/sec progress path.
///
/// Bookmarks, then History: one row per day that has searches, like Finder's own folders. Today
/// and yesterday start open, older days closed, and a day the user opens or closes stays that way.
private struct HistorySections: View {
    @Environment(AppModel.self) private var model: AppModel
    @Binding var folds: SidebarFolds

    var body: some View {
        let bookmarks = model.historyBookmarks
        if !bookmarks.isEmpty {
            Section(isExpanded: $folds.section("Bookmarks")) {
                // Not `if case` on a Row: an `if` is a view that may be no row, so the List walked
                // every bookmark to find any row below them (see the History rows).
                ForEach(bookmarks.map { Mark(id: $0.id.hashValue, item: $0) }) { mark in
                    historyRow(mark.item).sidebarRow(.history(mark.item.id))
                }
            } header: {
                SidebarHeader("Bookmarks")
            }
        }
        let days = model.historyDays
        // The day the rows are worded for: read here, so the section is drawn again when it turns.
        let today = model.calendarDay
        if !days.isEmpty {
            Section(isExpanded: $folds.section("History")) {
                // FLAT ROWS, not a DisclosureGroup. A disclosure triangle anywhere in the List makes
                // it reserve a triangle column for every row, which moved Recents, Clipboard and the
                // folders off the edge Finder puts its own rows on. The folder row toggles on a click
                // instead, and its searches are indented under it.
                //
                // AND ONE VIEW PER ELEMENT. Each day used to emit its own row and then, when open, a
                // ForEach of its searches, so the elements were different numbers of rows, and the
                // sidebar's List diffs by walking them from the start for every row: ~100 ms for each
                // change at 20,000 searches, once per batch of an agent's searches (2026-10-26). The
                // days and the open days' searches are one flat list. Past 30 days a folder is a
                // month (AppModel.historyDays).
                //
                // AND ONE VIEW TYPE, a day's or a search's alike. A `switch` here made each element
                // one of two types, and then the List cannot count its rows without visiting them:
                // it walked the elements from the first to reach each row it diffed, so a change
                // cost the square of the open days' searches. An agent's day is one folder, open:
                // 8,000 searches today kept the main thread busy for good, and a file event waited
                // minutes for it (2026-12-13, docs/notes/ui.md "The History an agent filled in a
                // day"). The switch sits inside one HStack; what the List reads off a row - its tag
                // and background - is outside it, the same type on every row.
                ForEach(rows(days, today: today)) { row in
                    HStack(spacing: 0) {
                        switch row.kind {
                        case .day(let day, let range, let month): dayRow(day, range, month: month, today: today)
                        case .search(let item): historyRow(item, indent: true)
                        }
                    }
                    .sidebarRow(row.selection)
                    .selectionDisabled(row.isDay)   // a day folds and unfolds; it is never selected
                }
            } header: {
                SidebarHeader("History")
            }
        }
    }

    /// The id is STORED, and a number: the List's diff looks every row's id up many times over (it
    /// walks the rows from the start for each one), so an id worked out on demand (a day's date
    /// formatted) was most of its time, and a string id was hashed each time, Unicode-normalised for
    /// the CJK in agents' queries. The hash of the row's string id, taken once per render.
    private struct Row: Identifiable {
        enum Kind { case day(Date, Range<Int>, month: Bool), search(HistoryItem) }
        let id: Int
        let kind: Kind
        /// Every row carries a tag, so that every row is the same type. A day's names no search
        /// (`selectionDisabled` keeps it from being selected anyway).
        let selection: SidebarSelection
        init(id: String, kind: Kind) {
            self.id = id.hashValue; self.kind = kind
            if case .search(let item) = kind { selection = .history(item.id) } else { selection = .history(id) }
        }
        var isDay: Bool { if case .day = kind { true } else { false } }
    }

    /// A bookmark's row; the id stored, for the reason Row's is.
    private struct Mark: Identifiable {
        let id: Int
        let item: HistoryItem
    }

    private func rows(_ days: [(day: Date, range: Range<Int>, month: Bool)], today: Date) -> [Row] {
        var rows: [Row] = []
        rows.reserveCapacity(days.count)
        for d in days {
            let key = SidebarFolds.key(d.day, month: d.month)
            rows.append(Row(id: "day:" + key, kind: .day(d.day, d.range, month: d.month)))
            if folds.isOpen(d.day, month: d.month, today: today) {
                rows += model.historyItems(in: d.range).map { Row(id: $0.id, kind: .search($0)) }
            }
        }
        return rows
    }

    private func dayRow(_ day: Date, _ range: Range<Int>, month: Bool, today: Date) -> some View {
        let open = $folds.day(day, month: month, today: today)
        return Button { withAnimation(.snappy(duration: 0.2)) { open.wrappedValue.toggle() } } label: {
            DayRow(day: day, month: month, today: today, open: open.wrappedValue)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityValue(open.wrappedValue ? "Expanded" : "Collapsed")
        .contextMenu {
            Button(role: .destructive) { model.removeHistory(day: day, month: month) } label: {
                Label("Remove from History", systemImage: "trash")
            }
        }
    }

    private func historyRow(_ item: HistoryItem, indent: Bool = false) -> some View {
        HoverRow { hovered in HistoryRowLabel(item: item, hovered: hovered) }
            .padding(.leading, indent ? 8 : 0)   // half an icon in from the day: enough to read as inside it
            .help(item.isFile ? (item.filePath ?? item.displayLabel) : item.displayText)
            .contextMenu {
                Button { model.toggleHistoryBookmark(item) } label: {
                    Label(item.bookmarked ? "Remove Bookmark" : "Bookmark Search",
                          systemImage: item.bookmarked ? "star.slash" : "star")
                }
                Divider()
                Button(role: .destructive) { model.removeHistory(item) } label: {
                    Label("Remove from History", systemImage: "trash")
                }
            }
    }
}

/// One search in the History section. ITS OWN VIEW so the selected tint comes from the row's own
/// flag (`sidebarRowSelected`, set by `sidebarRow`) and not from the section, which would re-run
/// every row on every click.
private struct HistoryRowLabel: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.sidebarRowSelected) private var on
    let item: HistoryItem
    let hovered: Bool

    var body: some View {
        HStack(spacing: 7) {
            // A bookmark draws exactly like the search it was: the Bookmarks header
            // already says what a star would.
            if item.isFile, let p = item.filePath {
                // A file query: show its thumbnail (falls back to a generic icon if the
                // file is gone, so deleted files degrade gracefully).
                Thumbnail(path: p, side: 16, corner: 3)
            } else if item.isMCP {
                // An agent's tool call, marked with the protocol's own mark rather than
                // a globe: the globe says the query crossed a socket, which is true of
                // every served row and therefore tells the reader nothing.
                MCPMark().sidebarIcon(on, else: Color.secondary).frame(width: 16, height: 16)
            } else if item.isCLI {
                // The `omni` command line: an agent or a person in a shell.
                Image(systemName: "terminal").sidebarIcon(on, else: Color.secondary).frame(width: 16)
            } else if item.isServed {
                // The REST surface: a script or a curl, not an agent.
                Image(systemName: "network").sidebarIcon(on, else: Color.secondary).frame(width: 16)
            } else {
                Image(systemName: "magnifyingglass").sidebarIcon(on, else: Color.secondary).frame(width: 16)
            }
            // THE WORDS ALONE: no scope after them ("Clipboard", a folder, "type:image"). Han,
            // 2026-11-05: a label repeating the filter is noise; the glyph below says a row is
            // filtered and the whole query is on hover.
            Text(item.displayLabel).lineLimit(1).truncationMode(item.isFile ? .middle : .tail)
                .sidebarTint(on, else: .primary)
                .layoutPriority(1)       // the words the reader typed survive; the glyph gives way first
            Spacer(minLength: 0)
            if hovered {
                // Under the pointer the trailing glyph gives way to Remove from
                // History, drawn with the trash its context menu and the day's use:
                // one action, one icon, wherever it appears.
                Button { model.removeHistory(item) } label: {
                    Image(systemName: "trash").foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Remove from History")
            } else if item.isFiltered {
                // The one trailing glyph. A file row has none: its thumbnail already says what
                // the file is (Han, 2026-11-05). A filtered search does, since the label drops
                // the qualifiers and without it a filtered search and a bare one look identical.
                // `tag:` keeps its own glyph; anything else gets the generic filter mark.
                let tagged = SearchQueryParser.parse(item.displayText)
                    .qualifiers.contains { $0.key == "tag" }
                Image(systemName: tagged ? "tag" : "line.3.horizontal.decrease")
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
    }
}

/// A row that knows whether the pointer is over it. Its own view, so a hover redraws one row and
/// not the whole History section.
private struct HoverRow<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var hovered = false
    var body: some View { content(hovered).onHover { hovered = $0 } }
}

/// A section title in Finder's colour. A sidebar List draws its headers a step lighter than Finder
/// does (171 against Finder's 112 on a light sidebar, measured side by side); Finder's is the
/// secondary label colour, the same grey as the row icons.
private struct SidebarHeader: View {
    let title: LocalizedStringKey
    init(_ title: LocalizedStringKey) { self.title = title }
    var body: some View { Text(title).foregroundStyle(.secondary) }
}

/// A day in the History section: a calendar, named the way Finder dates things. Under the pointer it
/// shows a chevron, the same mark a section header shows.
struct DayRow: View {
    let day: Date
    /// A month folder: past 30 days History folds by month.
    var month = false
    /// The day the title is worded from (AppModel.calendarDay). A STORED INPUT, not `Date()` read
    /// in the body: a row is drawn again only when what it is given changes, and a day's own date
    /// does not change when it stops being today.
    let today: Date
    let open: Bool

    /// All in the system's locale: "Today" and "Yesterday" come from the relative formatter, and
    /// the format styles pick the field order and names ("Thu, Oct 1", "Do., 1. Okt.").
    private static let relative: DateFormatter = {
        let f = DateFormatter()
        f.dateStyle = .medium
        f.timeStyle = .none
        f.doesRelativeDateFormatting = true
        return f
    }()

    /// What a History folder is called on the day `today`. Also what `dumpui` reports.
    static func title(_ day: Date, month: Bool, today: Date) -> String {
        let cal = Calendar.current
        if month {
            // "September" this year, "September 2025" before it, in the system's locale.
            return cal.isDate(day, equalTo: today, toGranularity: .year)
                ? day.formatted(.dateTime.month(.wide)) : day.formatted(.dateTime.month(.wide).year())
        }
        // The formatter words a date against the clock's own day: it is given the clock's today or
        // yesterday, for the day that is `today`'s.
        if let back = SidebarFolds.daysBack(day, from: today), back <= 1,
           let same = cal.date(byAdding: .day, value: -back, to: Date()) { return relative.string(from: same) }
        let sameYear = cal.isDate(day, equalTo: today, toGranularity: .year)
        return sameYear ? day.formatted(.dateTime.weekday(.abbreviated).month(.abbreviated).day())
                        : day.formatted(.dateTime.month(.abbreviated).day().year())
    }

    private var title: String { Self.title(day, month: month, today: today) }

    var body: some View {
        let _ = UIProbe.count("body.DayRow")
        HStack(spacing: 7) {
            // A calendar, not a folder: folders in this sidebar are real ones on disk, and a day
            // of searches is not one.
            Image(systemName: "calendar").foregroundStyle(.secondary).frame(width: 16)
            // Explicit: a sidebar List draws a row it cannot select dimmed, like a disabled one.
            Text(title).foregroundStyle(.primary)
            Spacer(minLength: 0)
            if hovered {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    .frame(width: 16)
            }
        }
        .onHover { hovered = $0 }
    }

    @State private var hovered = false
}

/// Which sidebar sections and History days are folded, kept across launches. An isolated or
/// UI-test run reads the user's folds and never writes them back.
struct SidebarFolds: Codable, Equatable {
    var collapsed: Set<String> = []
    /// Days opened or closed by hand, by "yyyy-MM-dd". A day nobody touched is open when it is
    /// today or yesterday, closed otherwise - so an old day closes by itself without being stored.
    var days: [String: Bool] = [:]

    private static let key = "omni.sidebarFolds"

    static func load() -> SidebarFolds {
        guard let data = UserDefaults.standard.data(forKey: key),
              let folds = try? JSONDecoder().decode(SidebarFolds.self, from: data) else { return SidebarFolds() }
        return folds
    }

    @MainActor func save() {
        guard AppModel.persistsUIState else { return }
        // A day over a year old is dropped rather than kept forever.
        var kept = self
        let cutoff = Self.dayKey(Calendar.current.date(byAdding: .day, value: -400, to: Date()) ?? .distantPast)
        kept.days = days.filter { $0.key >= cutoff }
        if let data = try? JSONEncoder().encode(kept) { OmniPrefs.set(data, forKey: Self.key) }
    }

    static func dayKey(_ day: Date) -> String {
        let c = Calendar.current.dateComponents([.year, .month, .day], from: day)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    /// A day's key, or a month's ("yyyy-MM"): both live in `days`, and never collide.
    static func key(_ day: Date, month: Bool) -> String {
        guard month else { return dayKey(day) }
        let c = Calendar.current.dateComponents([.year, .month], from: day)
        return String(format: "%04d-%02d", c.year ?? 0, c.month ?? 0)
    }

    /// A folder nobody touched: today and yesterday open, every other day and every month closed.
    /// `today` is AppModel.calendarDay, which moves when the day turns.
    func isOpen(_ day: Date, month: Bool = false, today: Date) -> Bool {
        if let set = days[Self.key(day, month: month)] { return set }
        guard !month else { return false }
        return Self.daysBack(day, from: today).map { $0 <= 1 } ?? false
    }

    /// How many calendar days `day` lies before `today`: 0 today, 1 yesterday. nil for a later day.
    static func daysBack(_ day: Date, from today: Date) -> Int? {
        let cal = Calendar.current
        guard let n = cal.dateComponents([.day], from: cal.startOfDay(for: day), to: cal.startOfDay(for: today)).day, n >= 0 else { return nil }
        return n
    }
}

extension Binding where Value == SidebarFolds {
    func section(_ name: String) -> Binding<Bool> {
        Binding<Bool>(get: { !wrappedValue.collapsed.contains(name) },
                      set: { open in
                          if open { wrappedValue.collapsed.remove(name) } else { wrappedValue.collapsed.insert(name) }
                      })
    }
    func day(_ day: Date, month: Bool = false, today: Date) -> Binding<Bool> {
        Binding<Bool>(get: { wrappedValue.isOpen(day, month: month, today: today) },
                      set: { wrappedValue.days[SidebarFolds.key(day, month: month)] = $0 })
    }
}

/// One indexed root. Its own `View` because the badge column has four states and the row carries
/// the shared folder menu: inline in `Sidebar.body` the whole `List` literal stopped type-checking
/// in reasonable time, and splitting the sections alone was not enough.
/// The badge questions the sidebar asks of a ROOT KEY - a folder path for a folder, a `photos://`
/// key for a Photos source. Free-standing because the folder row is now its own `View` (the inline
/// version stopped type-checking) and both it and `Sidebar` need the same answers.
@MainActor
enum RootIndexState {
    static func isActive(_ model: AppModel, _ url: URL) -> Bool { isActive(model, key: url.path) }
    static func isFinished(_ model: AppModel, _ url: URL) -> Bool { isFinished(model, key: url.path) }
    static func activeFraction(_ model: AppModel, _ url: URL) -> Double? { activeFraction(model, key: url.path) }

    /// The same four questions, asked of a ROOT KEY - which is a folder path for a folder and a
    /// `photos://` key for a Photos source. The progress map has always been keyed by string; only
    /// these helpers assumed the string was a path.
    static func isActive(_ model: AppModel, key: String) -> Bool {
        // FINISHED WINS over "the pass is still running". A root keeps its activeRoots key until the
        // whole batch completes, so a folder that finished first used to sit at a FULL pie until its
        // siblings caught up - a 100% pie says nothing its file count does not say better, and it
        // read as stuck. The pie is for work in flight; the number is for work done.
        if let rp = model.progress.perRoot[key], rp.total > 0, rp.done >= rp.total { return false }
        if model.activeRoots.contains(key) { return true }
        // total == 0 means the walk has not finished counting this root yet - which, with a
        // streaming crawl, is most of the pass. Requiring total > 0 made the rings disappear for
        // exactly the period they exist to cover.
        if model.isIndexing, let rp = model.progress.perRoot[key] {
            return rp.total == 0 || rp.done < rp.total
        }
        return false
    }

    /// A root whose own pass has finished, even though the batch it rode in on has not.
    static func isFinished(_ model: AppModel, key: String) -> Bool {
        guard let rp = model.progress.perRoot[key] else { return false }
        return rp.total > 0 && rp.done >= rp.total
    }

    /// Real clock progress for a folder being indexed (full index or a freshly added root),
    /// or nil for a brief background reconcile (FSEvents) where there is no countable total.
    static func activeFraction(_ model: AppModel, key: String) -> Double? {
        if let rp = model.progress.perRoot[key], rp.total > 0 { return rp.fraction }
        return nil
    }

    /// Tooltip for the progress pie: "Indexing 1,234 / 5,678 files" when a total is known,
    /// otherwise a plain "Indexing" for the brief reconcile case.
    static func indexingHelp(_ model: AppModel, _ url: URL) -> String {
        if let rp = model.progress.perRoot[url.path], rp.total > 0 {
            return String(localized: "Indexing \(rp.done.formatted()) / \(rp.total.formatted()) files",
                          comment: "Tooltip of a folder in the sidebar while it is indexed: files done / files in all")
        }
        if model.isFolderQueued(url) { return String(localized: "Waiting to be indexed", comment: "Tooltip of a folder or Photos source in the sidebar that is queued") }
        return String(localized: "Counting files\u{2026}", comment: "Tooltip of a folder in the sidebar before its total is known")
    }

    /// Tooltip for a Photos row. The folder twin falls back to the folder's PATH when idle; a
    /// source has none, so it falls back to what it is - an empty help string draws an empty
    /// tooltip, which reads as a glitch.
}

/// One Photos source. Its own `View` for the same reason `FolderRow` is: the badge column has four
/// states and the inline version put the whole `List` past the type checker's budget.
private struct PhotoSourceRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel
    let source: PhotoLibrary.Source
    let deselect: () -> Void

    private var photoHelp: String {
        if model.isFolderPaused(path: source.key) || model.userPaused { return String(localized: "Paused", comment: "Tooltip of a folder or Photos source in the sidebar whose indexing is paused") }
        if let rp = model.progress.perRoot[source.key], rp.total > 0, rp.done < rp.total {
            return String(localized: "Indexing \(rp.done.formatted()) / \(rp.total.formatted()) items",
                          comment: "Tooltip of a Photos source in the sidebar while it is indexed: photos and videos done / in all")
        }
        if model.isPhotoSourceQueued(source) { return String(localized: "Waiting to be indexed", comment: "Tooltip of a folder or Photos source in the sidebar that is queued") }
        if RootIndexState.isActive(model, key: source.key) { return String(localized: "Counting items\u{2026}", comment: "Tooltip of a Photos source in the sidebar before its total is known") }
        return source.isAll ? String(localized: "Apple Photos library", comment: "Tooltip of the sidebar row for the whole Photos library")
                            : String(localized: "Apple Photos album", comment: "Tooltip of the sidebar row for one Photos album")
    }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: source.isAll ? "photo.on.rectangle.angled" : "rectangle.stack")
                .sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text(source.shownTitle).lineLimit(1).truncationMode(.middle)
                .sidebarTint(selected, else: .primary)
            Spacer()
            if model.isFolderPaused(path: source.key) || model.userPaused {   // as FolderRow
                if let c = model.folderFileCounts[source.key], c > 0 {
                    Text(c.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
                // A WARNING, not a transport control. `pause.circle` read as a button that would
                // resume the pass; it is a state badge, and the state it reports is "this is not
                // being kept up to date". Finder marks a sidebar item that needs attention with
                // the same outline triangle in the same trailing column.
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else if (RootIndexState.isActive(model, key: source.key) || model.isPhotoSourceQueued(source)) && !RootIndexState.isFinished(model, key: source.key),
                      let fraction = RootIndexState.activeFraction(model, key: source.key) {
                CloudSyncPie(fraction: fraction)
            } else if (RootIndexState.isActive(model, key: source.key) || model.isPhotoSourceQueued(source)) && !RootIndexState.isFinished(model, key: source.key) {
                // As FolderRow: the count it has while there is no fraction to draw.
                if model.hasIndexedFiles, let c = model.folderFileCounts[source.key], c > 0 {
                    Text(c.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else if model.hasIndexedFiles, let c = model.folderFileCounts[source.key] {
                Text(c.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(c == 0 ? .tertiary : .secondary)
            }
        }
        .help(photoHelp)
        // Shaped like the folder menu above - Open first, then the source-specific
        // actions - without pretending a Photos source is a folder: it has no path to
        // copy, no subtree to map, and Finder cannot reveal it.
        .contextMenu {
            Button { model.enterPhotoSource(source) } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            Button { model.enterPhotoSource(source); SearchFieldFocus.focus() } label: {
                Label("Search in This Source", systemImage: "magnifyingglass")
            }
            Divider()
            // By bundle id, not by path: /System/Applications is Apple's to rearrange,
            // and a hardcoded path silently stops working when they do.
            Button {
                if let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.apple.Photos") {
                    NSWorkspace.shared.openApplication(at: app, configuration: NSWorkspace.OpenConfiguration())
                }
            } label: { Label("Open in Photos", systemImage: "photo.on.rectangle.angled") }
            Divider()
            if model.isFolderPaused(path: source.key) {
                Button { model.setFolderPaused(path: source.key, false) } label: {
                    Label("Resume Indexing", systemImage: "play.circle")
                }
            } else {
                Button { model.setFolderPaused(path: source.key, true) } label: {
                    Label("Pause Indexing", systemImage: "pause.circle")
                }
            }
            Divider()
            Button(role: .destructive) { deselect(); model.removePhotoSource(source) } label: {
                Label("Remove from Omni", systemImage: "trash")
            }
        }
    }
}

/// A folder the user added that a broader root now indexes.
///
/// Dimmed and badge-less on purpose: it has no pass of its own, so a progress ring or a pause
/// control here would be describing the parent's state under this folder's name. What it keeps is
/// the thing that makes it worth listing - selecting it browses it, and its context menu still
/// offers "Add to Search Scope", which is how several folders get searched at once.
/// The clipboard history: a folder of clips, drawn after the Photos rows. Always present, so
/// capture can be found and turned on from here.
private struct ClipboardRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel

    private var key: String { AppModel.clipboardDirectory.path }

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "list.clipboard").sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text("Clipboard").sidebarTint(selected, else: .primary)
            Spacer()
            if model.clipboardEnabled, RootIndexState.isActive(model, key: key), !RootIndexState.isFinished(model, key: key),
               let fraction = RootIndexState.activeFraction(model, key: key) {
                CloudSyncPie(fraction: fraction)
            } else if model.hasIndexedFiles, let c = model.folderFileCounts[key], c > 0 {
                Text(c.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(model.clipboardEnabled ? .secondary : .tertiary)
            }
        }
        .help(model.clipboardEnabled ? "" : "Off")
        .contextMenu {
            Button { model.enterClipboard() } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            if model.clipboardEnabled || model.clipboardHasClips {
                Button { model.enterClipboard(); SearchFieldFocus.focus() } label: {
                    Label("Search in Clipboard", systemImage: "magnifyingglass")
                }
            }
            Divider()
            Toggle(isOn: Binding(get: { model.clipboardEnabled }, set: { model.setClipboardEnabled($0) })) {
                Label("Save Clipboard History", systemImage: "list.clipboard")
            }
            if model.clipboardFolderExists {
                Button { NSWorkspace.shared.activateFileViewerSelecting([AppModel.clipboardDirectory]) } label: {
                    Label("Show in Finder", systemImage: "folder")
                }
            }
            if model.clipboardHasClips {
                Divider()
                Button(role: .destructive) { ClipboardClear.confirm(model) } label: {
                    Label("Clear Clipboard History\u{2026}", systemImage: "trash")
                }
            }
        }
    }
}

/// The screen history: always present, like the Clipboard row, so recording can be found and
/// turned on from here. The count is the shots the index holds.
private struct ScreenshotsRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel

    private var key: String { AppModel.screenshotsDirectory.path }

    private var help: String {
        if !model.screenshotsEnabled { return String(localized: "Off", comment: "Tooltip of the Screenshots or Clipboard row in the sidebar: recording is turned off") }
        if model.screenshotsAccess == false { return String(localized: "Screen recording denied", comment: "Tooltip of the Screenshots row in the sidebar: macOS refused the permission") }
        return model.screenshotsFailure ?? ""
    }

    var body: some View {
        let _ = UIProbe.count("body.ScreenshotsRow")
        HStack(spacing: 7) {
            Image(systemName: "camera.viewfinder").sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text("Screenshots").sidebarTint(selected, else: .primary)
            Spacer()
            let denied = model.screenshotsEnabled && model.screenshotsAccess == false
            if model.screenshotsEnabled, RootIndexState.isActive(model, key: key), !RootIndexState.isFinished(model, key: key),
               let fraction = RootIndexState.activeFraction(model, key: key) {
                CloudSyncPie(fraction: fraction)
            } else if model.hasIndexedFiles, let c = model.folderFileCounts[key], c > 0 {
                Text(c.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(model.screenshotsEnabled && !denied ? .secondary : .tertiary)
            }
            // Recording is on and macOS says no: the badge a folder macOS denied has, to the pane
            // that allows it. The shots already held stay on the timeline, so the place cannot say it.
            if denied {
                Button { AppModel.openScreenRecordingSettings() } label: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Allow Screen Recording")
            } else if model.screenshotsEnabled, model.screenshotsFailure != nil {
                // On, allowed, and nothing is being stored: the same badge, its reason the tooltip.
                Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
            }
        }
        .help(help)
        .contextMenu {
            Button { model.enterScreenshots() } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            if model.screenshotsEnabled || model.screenshotsHasShots {
                Button { model.enterScreenshots(); SearchFieldFocus.focus() } label: {
                    Label("Search in Screenshots", systemImage: "magnifyingglass")
                }
            }
            Divider()
            Toggle(isOn: Binding(get: { model.screenshotsEnabled }, set: { model.setScreenshotsEnabled($0) })) {
                Label("Record Screenshots", systemImage: "camera.viewfinder")
            }
            if model.screenshotsHasShots {
                Divider()
                Button(role: .destructive) { ScreenshotsClear.confirm(model) } label: {
                    Label("Clear Screenshots\u{2026}", systemImage: "trash")
                }
            }
        }
    }
}

/// Finder's Recents row: its `clock` symbol, its name.
private struct RecentsRow: View {
    @Environment(\.sidebarRowSelected) private var selected

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "clock").sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text("Recents").sidebarTint(selected, else: .primary)
            Spacer()
        }
    }
}

private struct CoveredFolderRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel
    let url: URL
    var open: Binding<Bool>? = nil
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: "folder").sidebarIcon(selected, else: .tertiary).frame(width: 16)
            Text(SpecialFolder.name(for: url)).lineLimit(1).truncationMode(.middle)
                .sidebarTint(selected, else: .secondary)
            Spacer()
            if let open, hovered || !open.wrappedValue { FoldChevron(open: open) }
        }
        .onHover { hovered = $0 }
        .help(model.rootCovering(url).map { "Indexed as part of \(SpecialFolder.name(for: $0))" }
              ?? "Indexed by a folder above it")
        .contextMenu {
            FolderMenuItems(url: url)
            Divider()
            // NOT "Remove from Omni". This is not a root, so there is nothing to un-index - the
            // parent still covers these files. It only forgets the shortcut.
            Button { model.removeCoveredFolder(url) } label: {
                Label("Remove from Sidebar", systemImage: "trash")
            }
        }
    }
}

private struct FolderRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel
    let url: URL
    /// Set when folders were added inside this one: the row folds them.
    var open: Binding<Bool>? = nil
    /// Let the sidebar drop a selection pointing at this row, just before it is removed.
    let deselect: () -> Void
    @State private var hovered = false

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: SpecialFolder.symbol(for: url))
                .sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text(SpecialFolder.name(for: url)).lineLimit(1).truncationMode(.middle)
                .sidebarTint(selected, else: .primary)
            Spacer()
            if let open, hovered || !open.wrappedValue {
                // The fold chevron takes the badge column under the pointer and while folded, as on
                // a linked Mac; the count is back when the pointer leaves an open folder.
                FoldChevron(open: open)
            } else if model.isFolderPaused(url) || model.userPaused {
                // Paused: indexing skips this folder - this one, or every folder while the user has
                // paused indexing (File > Pause Indexing), which said so nowhere in the window: a
                // folder stopped a third of the way in read as done (full test 2026-11-03). Show
                // the count it already has, plus a glyph so the stopped state is unambiguous.
                if model.hasIndexedFiles, let c = model.folderFileCounts[url.path], c > 0 {
                    Text(c.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.tertiary)
                }
                // A WARNING, not a transport control. `pause.circle` read as a button that would
                // resume the pass; it is a state badge, and the state it reports is "this is not
                // being kept up to date". Finder marks a sidebar item that needs attention with
                // the same outline triangle in the same trailing column.
                Image(systemName: "exclamationmark.triangle").foregroundStyle(.secondary)
            } else if (RootIndexState.isActive(model, url) || model.isFolderQueued(url)) && !RootIndexState.isFinished(model, url),
                      let fraction = RootIndexState.activeFraction(model, url) {
                // iCloud-Drive-style transfer indicator: a pie that fills as this folder is indexed.
                CloudSyncPie(fraction: fraction)
            } else if (RootIndexState.isActive(model, url) || model.isFolderQueued(url)) && !RootIndexState.isFinished(model, url) {
                // Working with no k of n to draw: a background update, a folder queued or paused
                // part-way. The count it already has, if any - it climbs with the stats tick. Not a
                // "0": for a freshly added folder that reads as "nothing in here". This used to be
                // an empty pie, which draws nothing, so the row went blank mid-work.
                if model.hasIndexedFiles, let c = model.folderFileCounts[url.path], c > 0 {
                    Text(c.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                }
            } else if model.deniedRoots.contains(url.path) {
                // macOS denied Omni access (TCC): without this badge the folder just
                // showed "0" forever with no explanation or recovery path.
                Button {
                    NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_FilesAndFolders")!)
                } label: {
                    Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.yellow)
                }
                .buttonStyle(.plain)
                .help("No permission")
            } else if model.hasIndexedFiles, let c = model.folderFileCounts[url.path] {
                // Once anything is indexed, show every folder's real count - a
                // plain "0" is an unambiguous "nothing here yet" rather than blank.
                Text(c.formatted())
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(c == 0 ? .tertiary : .secondary)
            }
        }
        .onHover { hovered = $0 }
        // While this folder indexes, the row tooltip shows live progress;
        // otherwise the full path (useful when the name is truncated).
        .help(model.isFolderPaused(url) || model.userPaused ? String(localized: "Paused", comment: "Tooltip of a folder or Photos source in the sidebar whose indexing is paused")
              : ((RootIndexState.isActive(model, url) || model.isFolderQueued(url)) && !RootIndexState.isFinished(model, url) ? RootIndexState.indexingHelp(model, url) : url.path))
        // Native source-list management: right-click to act. IDENTICAL to the menu the browser
        // gives a folder - one builder, no list of items kept in step by hand; the root-only
        // actions live inside it and appear because this folder IS a root. It used to offer
        // neither Open, nor a scoped search, nor Copy path, and none of its items carried a symbol.
        .contextMenu {
            FolderMenuItems(url: url, willRemove: deselect)
        }
    }
}

/// The sidebar's fold control: a History day's and a linked Mac's chevron, in the trailing column,
/// so every fold in the sidebar lines up in one vertical line.
private struct FoldChevron: View {
    @Binding var open: Bool
    var body: some View {
        Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
            Image(systemName: open ? "chevron.down" : "chevron.right")
                .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                .frame(width: 16, height: 16).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(open ? "Hide Folders" : "Show Folders")
    }
}

/// iCloud-Drive-style transfer indicator. Matches Finder's sidebar pie: a faint monochrome
/// ring with a grey pie (secondary label color, NOT accent) that fills clockwise from the top
/// in step with real progress - Apple: "changes gradually from clear to dark to indicate the
/// progress of a file transfer". `fraction == nil` is the brief, uncountable reconcile case,
/// where the platform's standard indeterminate spinner is used instead of a fake sweep.
struct CloudSyncPie: View {
    let fraction: Double?
    /// Secondary on a normal surface; white on a selected row, where a grey pie on the accent fill
    /// is all but invisible - the same swap the row's labels make.
    var tint: Color = .secondary

    /// WHOLE PERCENT, rounded down. Progress is published up to 12 times a second and each new value
    /// started the wedge's 0.2 s animation again, so a pie was never still while indexing, and its
    /// frames were most of the main thread's work with the window idle (Time Profiler, 2026-10-26).
    /// At 16 pt a percent is under a pixel of the rim; a pie that has not moved a percent is the same
    /// view, and SwiftUI skips it.
    init(fraction: Double?, tint: Color = .secondary) {
        self.fraction = fraction.map { ($0 * 100).rounded(.down) / 100 }
        self.tint = tint
    }

    var body: some View {
        // NOTHING UNTIL THERE IS SOMETHING TO SHOW. `nil` means queued behind another pass, or
        // still being counted - there is no k of n yet - and this used to draw the ring anyway,
        // on the argument that one element cannot drift out of step with two. That argument was
        // about the wrong risk: an empty ring in the column where progress lives does not read as
        // "no number yet", it reads as 0% AND STUCK, and on a big folder it sits there saying so
        // for as long as the count takes. Absence is the honest state; the ring arrives with its
        // first real wedge.
        //
        // The same rule the browse view already states for a different empty ring: "an empty ring
        // that never fills is not progress."
        if let fraction {
            ZStack {
                Circle().strokeBorder(tint.opacity(0.4), lineWidth: 1)
                PieWedge(fraction: max(0.03, min(1, fraction)))
                    .fill(tint)
                    .padding(1)
                    .animation(.easeInOut(duration: 0.2), value: fraction)
            }
            // A solid hover target so the .help tooltip fires anywhere over the glyph (the shapes
            // alone leave transparent gaps), and no accessibilityHidden - which would drop the
            // help. Inside the branch: with no ring there is nothing to hover, and a 16pt
            // invisible hit area in a row that shows nothing would swallow clicks meant for it.
            .frame(width: 16, height: 16)
            .contentShape(Rectangle())
        }
    }
}

/// A pie slice from 12 o'clock, sweeping clockwise for `fraction` of the circle.
struct PieWedge: Shape {
    var fraction: Double
    var animatableData: Double {
        get { fraction }
        set { fraction = newValue }
    }
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let c = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) / 2
        p.move(to: c)
        p.addArc(center: c, radius: r,
                 startAngle: .degrees(-90),
                 endAngle: .degrees(-90 + 360 * fraction),
                 clockwise: false)
        p.closeSubpath()
        return p
    }
}

/// Calls `action` when the typed query changes, from a view of its own so the view that owns it
/// does not re-render on every keystroke just to watch it.
private struct RawQueryWatcher: View {
    @Environment(AppModel.self) private var model
    let action: (String) -> Void
    var body: some View {
        Color.clear.frame(width: 0, height: 0)
            .onChange(of: model.rawQuery) { _, raw in action(raw) }
            // Leaving a Photos source can leave the box as it was.
            .onChange(of: model.browsedPhotoSource?.key) { _, _ in action(model.rawQuery) }
            // The sidebar is rebuilt on the way back from OCR mode, and its row with it.
            .onAppear { action(model.rawQuery) }
    }
}

/// Linked Macs (docs/notes/link.md): each Mac, its status, and the folders it shares, nested under
/// it the way Finder nests a server's volumes. Absent until a Mac is linked; File > Link a Mac
/// starts the first one.
private struct LinkedMacsSection: View {
    @Environment(AppModel.self) private var model: AppModel
    @Binding var folds: SidebarFolds
    @State private var confirmUnlink: LinkPeer?

    var body: some View {
        let link = model.link
        if !link.peers.isEmpty {
            Section(isExpanded: $folds.section("Linked Macs")) {
                ForEach(link.peers) { p in
                    // Each Mac folds like a History day: flat rows, no disclosure triangle (one
                    // would indent every row in the List), state kept in SidebarFolds.
                    let open = $folds.section("mac:" + p.id)
                    let folders = link.isOnline(p.id) && p.theyAllowSearch ? (link.sources[p.id] ?? []) : []
                    LinkedMacRow(peer: p, open: open, folds: !folders.isEmpty, unlink: { confirmUnlink = p })
                        .sidebarRow(.linkedMac(p.id))
                    if open.wrappedValue {
                        ForEach(folders) { src in
                            LinkedFolderRow(peer: p.id, source: src)
                                .padding(.leading, 8)
                                .sidebarRow(.linkedFolder(p.id, src.key))
                        }
                    }
                }
                Button { link.openWindow() } label: {
                    HStack(spacing: 7) {
                        Image(systemName: "plus").frame(width: 16)
                        Text("Link a Mac\u{2026}")
                        Spacer()
                    }
                    .foregroundStyle(.secondary)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            } header: {
                SidebarHeader("Linked Macs")
            }
            .onReceive(NotificationCenter.default.publisher(for: AppDelegate.dismissSheetsForQuit)) { _ in confirmUnlink = nil }
            .confirmationDialog(confirmUnlink.map { "Unlink \u{201C}\($0.name)\u{201D}?" } ?? "", isPresented: Binding(
                get: { confirmUnlink != nil }, set: { if !$0 { confirmUnlink = nil } })) {
                Button("Unlink", role: .destructive) {
                    if let p = confirmUnlink {
                        if model.linkedScope?.peer == p.id { model.leaveLinkedScope() }
                        link.unlink(p.id)
                    }
                }
            }
        }
    }
}

private struct LinkedMacRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel
    let peer: LinkPeer
    @Binding var open: Bool
    /// It has folders to fold.
    let folds: Bool
    let unlink: () -> Void
    @State private var hovered = false

    var body: some View {
        let link = model.link
        let online = link.isOnline(peer.id)
        HStack(spacing: 7) {
            Image(systemName: LinkedMacIcon.symbol(peer.model))
                .sidebarIcon(selected, else: .secondary).frame(width: 16)
            // Unreachable (offline, or not sharing): dimmed, the way Finder dims what it cannot reach.
            Text(peer.name).lineLimit(1).truncationMode(.middle)
                .sidebarTint(selected, else: online && peer.theyAllowSearch ? AnyShapeStyle(.primary) : AnyShapeStyle(.tertiary))
            Spacer()
            if link.state(peer.id) == .connecting {
                ProgressView().controlSize(.mini)
            } else if folds && (hovered || !open) {
                // The day row's chevron: under the pointer, and kept while folded so a folded
                // Mac reads as having more.
                Button { withAnimation(.snappy(duration: 0.2)) { open.toggle() } } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                        .frame(width: 16, height: 16).contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel(open ? "Hide Folders" : "Show Folders")
            }
        }
        .onHover { hovered = $0 }
        .help(LinkedMacIcon.status(link, peer))
        .contextMenu {
            Button { model.enterLinkedMac(peer.id); SearchFieldFocus.focus() } label: {
                Label("Search \(peer.name)", systemImage: "magnifyingglass")
            }
            if !online {
                Button { link.retry(peer.id) } label: { Label("Reconnect", systemImage: "arrow.clockwise") }
            }
            Divider()
            Toggle(isOn: Binding(get: { peer.allowSearch }, set: { link.setAllowSearch(peer.id, $0) })) {
                Label("Allow Searching This Mac", systemImage: "magnifyingglass")
            }
            Toggle(isOn: Binding(get: { peer.allowFetch }, set: { link.setAllowFetch(peer.id, $0) })) {
                Label("Allow Opening Files", systemImage: "doc")
            }
            .disabled(!peer.allowSearch)
            Toggle(isOn: Binding(get: { peer.allowClipboard == true }, set: { link.setAllowClipboard(peer.id, $0) })) {
                Label("Allow Clipboard History", systemImage: "list.clipboard")
            }
            .disabled(!peer.allowSearch)
            Toggle(isOn: Binding(get: { peer.allowElsewhere == true }, set: { link.setAllowElsewhere(peer.id, $0) })) {
                Label("Allow from Other Networks", systemImage: "network")
            }
            .disabled(!peer.allowSearch)
            Divider()
            Button(role: .destructive, action: unlink) {
                Label("Unlink\u{2026}", systemImage: "trash")
            }
        }
    }
}

private struct LinkedFolderRow: View {
    @Environment(\.sidebarRowSelected) private var selected
    @Environment(AppModel.self) private var model: AppModel
    let peer: String
    let source: LinkWire.Source

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: source.symbol)
                .sidebarIcon(selected, else: .secondary).frame(width: 16)
            Text(source.name).lineLimit(1).truncationMode(.middle)
                .sidebarTint(selected, else: .primary)
            Spacer()
            if source.files > 0 {
                Text(source.files.formatted()).font(.caption.monospacedDigit()).foregroundStyle(.secondary)
            }
        }
        .help(source.isOwn ? "" : source.key)
        .contextMenu {
            Button { model.enterLinkedMac(peer, folder: source.key) } label: {
                Label("Open", systemImage: "arrow.up.forward.app")
            }
            Button { model.enterLinkedMac(peer, folder: source.key); SearchFieldFocus.focus() } label: {
                Label(source.isOwn ? "Search in \(source.name)" : "Search in This Folder", systemImage: "magnifyingglass")
            }
        }
    }
}
