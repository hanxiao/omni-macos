import SwiftUI
import AppKit
import QuickLook
import OmniKit
import OmniLink

struct ResultsList<Footer: View>: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(OCRSession.self) private var ocr: OCRSession
    @ViewBuilder var footer: Footer
    /// Read from the model, not passed in: a parameter made every new result set render the list
    /// twice - once because the argument changed and once because the model it observes did.
    private var results: [SearchHit] { model.results }
    @State private var expanded: Set<String> = []
    @State private var passagesCache: [String: [ChunkHit]] = [:]
    @State private var gridWidth: CGFloat = 0
    /// Grid counterpart of the list's inline expansion: the path whose passages popover is open.
    @State private var passagesPopover: String?
    /// The list's columns (its header's right-click menu), and where the rows' last one ends.
    @ObservedObject private var columns = BrowserColumnSettings.search
    @State private var rowCellsMaxX: CGFloat = 0
    /// One name shared by the frame reporters, the drag gesture, and the rubber-band overlay. The list
    /// and gallery are never on screen together, so reusing the string is safe. The realized-item frames
    /// themselves live as @State INSIDE the marquee modifier - they refresh on every scroll tick
    /// (viewport-relative), so keeping them out of this view's body avoids re-evaluating the whole
    /// list/gallery on scroll just to track rectangles only a drag ever reads.
    private let marqueeSpace = "omni.results.viewport"

    private func toggle(_ path: String) {
        // Animated: the chevron rotation and the panel's insertion/removal track this mutation.
        withAnimation(.easeOut(duration: 0.18)) {
            if expanded.contains(path) { expanded.remove(path) }
            else { expanded.insert(path); fetchPassages(path) }
        }
    }

    /// Open/close a stack. Selection deliberately stays on the representative: opening a stack
    /// reveals copies, it does not change what the user has chosen.
    private func toggleStack(_ id: String) {
        withAnimation(.easeOut(duration: 0.18)) {
            if model.expandedStacks.contains(id) { model.expandedStacks.remove(id) }
            else { model.expandedStacks.insert(id) }
        }
    }

    private func fetchPassages(_ path: String) {
        guard passagesCache[path] == nil else { return }
        // Re-validate after the await, against the LIVE model. passages(for:) ranks against the
        // query vector that was current when it started, and the rank runs on the store's serial
        // queue behind indexing and search, so a background refresh landing inside that window is
        // ordinary. The cache is cleared by a different handler than the one that fills it, and
        // nothing orders the two: without this guard the task resumes and writes the OLD query's
        // ranking into the just-cleared dictionary, where the `passagesCache[path] == nil`
        // short-circuit above then serves it until the next results change.
        let token = model.resolvedQuery
        Task {
            let ranked = await model.passages(for: path)
            // renderedPaths: an opened COPY is a live row, and testing `results` alone threw its
            // ranking away on arrival - the panel then sat on "Ranking passages..." forever,
            // because the cache entry it waits for was never written.
            guard model.resolvedQuery == token, model.renderedPaths.contains(path) else { return }
            passagesCache[path] = ranked
        }
    }

    var body: some View {
        Group {
            switch model.viewMode {
            case .list: listView
            case .grid: gridView
            }
        }
        // The presenter sits on the view that owns the results, not on the whole pane. Hoisting it
        // to ContentView (so the folder map could share it) put it above the focused view instead
        // of on it, and from there a menu-invoked preview re-entered the panel's own open. The map
        // carries its own presenter for its dot menu; the two views are never mounted together, so
        // there is still exactly one in the hierarchy at any time.
        //
        // The setter DROPS a write that changes nothing. While it opens the panel,
        // _QuickLook_SwiftUI writes the current item back through this binding, and publishing that
        // no-op write re-fires the value action, re-entering -[QLPreviewPanel _openWithEffect:]
        // while the panel's item list is momentarily empty; the shim then indexes that empty list
        // and traps (EXC_BREAKPOINT, macOS 26.5.1).
        .quickLookPreview(Binding(get: { model.previewURL },
                                  set: { if $0 != model.previewURL { model.previewURL = $0 } }))
        // The keyboard, Finder's content-view rules in both layouts: see ContentKeyMonitor.
        .background(ContentKeyMonitor(nav: { keyNav }, isPreviewOpen: { model.previewURL != nil }))
        // Passages are ranked against the CURRENT query vector, so the QUERY is what invalidates
        // them - not the path list, which is a different publish and decoupled in both directions.
        // It changes constantly under an unchanged query (every background index pass, a trashed
        // row, "show N more matches"), and each one wiped a still-valid cache and closed an open
        // panel; and it can come back byte-identical across a genuinely NEW query (a small or
        // filtered index whose hits all fit under topK, in a content-derived sort order), which
        // left the cache holding a ranking computed against the previous query's vector.
        //
        // Every write below is guarded: a state write re-renders the list and each visible row, and
        // these fire on every result arrival while typing - three unconditional writes here were two
        // extra passes over every row per search, on a panel state that was almost always empty.
        .onChange(of: model.resolvedQuery) { _, _ in
            if !expanded.isEmpty { expanded = [] }
            if !passagesCache.isEmpty { passagesCache = [:] }
            if passagesPopover != nil { passagesPopover = nil }
        }
        // A row that vanished under the SAME query takes its own state with it, and nothing else's:
        // the remaining panels are still ranked against the query that is still on screen.
        .onChange(of: results.map(\.path)) { _, _ in
            // renderedPaths, not the representative list: a copy inside an OPEN stack is on screen
            // and its passages panel must survive a re-rank exactly like any other row's.
            let live = model.renderedPaths
            if !expanded.isSubset(of: live) { expanded.formIntersection(live) }
            if let p = passagesPopover, !live.contains(p) { passagesPopover = nil }
        }
    }

    // MARK: - List

    // A plain scroll of rows (not a `List`), so selection, click, double-click, right-click, and
    // arrow-key navigation behave EXACTLY like the gallery. `List(selection:)` showed the system
    // grey highlight (only accent while focused) and would not take arrow keys once the rows had
    // their own tap gestures - this drives all of it explicitly instead.
    private var listView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                // No inter-row spacing: the alternating bands have to MEET, the way a native list's
                // do. With a 2pt gap the stripes read as separate cards rather than as a ruled
                // table, which is the whole point of them.
                LazyVStack(spacing: 0) {
                    ForEach(Array(model.groups.enumerated()), id: \.element.id) { index, group in
                        let hit = group.representative
                        VStack(spacing: 0) {
                            // A linked Mac whose scores do not rank against this Mac's: its group
                            // opens with its name (AppModel.recomputeResults).
                            if let title = model.resultSections[index] { ResultSectionHeader(title: title) }
                            ResultRow(hit: hit,
                                      selected: model.selectedPaths.contains(hit.path),
                                      // Only multi-chunk files (long docs, multi-page PDFs) have a
                                      // per-chunk breakdown; a single-embedding file gets no chevron.
                                      expandable: hit.chunkCount > 1,
                                      expanded: expanded.contains(hit.path),
                                      onToggle: { toggle(hit.path) },
                                      // Stack: the row stands for `count` files. The badge is its own
                                      // control so it never fights the passages chevron next to it.
                                      stack: group.isStack ? (group.count, group.reason) : nil,
                                      stackOpen: model.expandedStacks.contains(group.id),
                                      onToggleStack: { toggleStack(group.id) },
                                      columns: columns.visible)
                                .equatable()
                                .reportsCellsMaxX($rowCellsMaxX)
                                // LEADING, WHATEVER THE COLUMNS ADD UP TO. A row wider than the list
                                // was centred, so the overflow went half under the floating sidebar:
                                // the disclosure triangles sat against its edge (1,036pt of default
                                // columns in a 1,280pt window's 988pt list). Now the extra goes off
                                // the trailing edge, as a too-narrow Finder list does. NO LEAST
                                // WIDTH either: a row as wide as its columns made the stack wider
                                // than the scroll view, which centred it again (BrowserHeader, #31).
                                .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                // Rows drag files OUT of the app from their icon and name (see
                                // FileDrag). Never back in: an in-app drag was easy to misclick onto
                                // the search drop target, so inside Omni the drag offers nothing.
                                .contentShape(Rectangle())
                                // Every other row on the system's own alternating colour - the same
                                // banding `alternatingRowBackgrounds()` gives the browsers, which
                                // this view cannot use because it is a ScrollView, not a List (see
                                // the note above). Under the selection fill, never over it.
                                // SAME SHAPE AS THE SELECTION, which sits on top of it: the band
                                // was a plain rect while the selection is a rounded one, so a grey
                                // row and the blue row below it had visibly different corners.
                                // (The folder browser keeps SQUARE full-bleed bands on purpose -
                                // that is what Finder's list draws, and it is a Finder surface.
                                // This list is ours, with tall thumbnail rows, and the mismatch
                                // reads as a mistake rather than as a table.)
                                .background(index.isMultiple(of: 2)
                                            ? Color.clear
                                            : Color(nsColor: .alternatingContentBackgroundColors[1]),
                                            in: RoundedRectangle(cornerRadius: BrowserMetrics.selectionRadius))
                                .resultClick { handleTap(hit.path) }
                                .simultaneousGesture(TapGesture(count: 2).onEnded { open(hit.path) })
                                .lazyContextMenu(armed: model.selectedPaths.contains(hit.path)) { menu(hit) }
                                .reportResultFrame(hit.path, in: marqueeSpace, view: "list")
                            // chunkCount guard: if a reindex turned the file single-chunk while its
                            // path sat in `expanded` (same result set, so the reset below does not
                            // fire), the chevron is gone - don't strand an open expansion either.
                            if expanded.contains(hit.path), hit.chunkCount > 1 {
                                PassagesView(passages: passagesCache[hit.path],
                                             fileName: (hit.path as NSString).lastPathComponent,
                                             path: hit.path, kind: hit.fileKind)
                                    .padding(10)
                                    // A flat elevated fill, not vibrancy: blur belongs on sidebars and
                                    // popovers; this excerpt card sits inside the opaque scrolling
                                    // content where text must stay crisp and high-contrast.
                                    .background(Color(.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    .padding(.leading, BrowserMetrics.rowLead + BrowserMetrics.icon + BrowserMetrics.iconGap)
                                    .padding(.trailing, 12)
                                    .padding(.bottom, 8)
                                    .transition(.opacity)
                            }
                            // The stack, opened: its other copies as ordinary rows, indented under
                            // the one that represents them. They are full rows on purpose - every
                            // per-file action (open, Quick Look, reveal, trash) works on a copy
                            // exactly as it does on any other result.
                            if group.isStack, model.expandedStacks.contains(group.id) {
                                ForEach(group.members.dropFirst(), id: \.path) { member in
                                    // Level 2. A copy is a whole result, so it keeps its OWN
                                    // per-chunk disclosure: stack open -> copy row -> that copy's
                                    // matching passages. The chevron, the cache and the fetch are
                                    // the same ones the representative uses (all keyed by path),
                                    // so nothing here is a parallel implementation.
                                    VStack(spacing: 0) {
                                        ResultRow(hit: member,
                                                  selected: model.selectedPaths.contains(member.path),
                                                  expandable: member.chunkCount > 1,
                                                  expanded: expanded.contains(member.path),
                                                  onToggle: { toggle(member.path) },
                                                  columns: columns.visible)
                                            .equatable()
                                            .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                                            .contentShape(Rectangle())
                                            .resultClick { handleTap(member.path) }
                                            .simultaneousGesture(TapGesture(count: 2).onEnded { open(member.path) })
                                            .lazyContextMenu(armed: model.selectedPaths.contains(member.path)) { menu(member) }
                                            .reportResultFrame(member.path, in: marqueeSpace, view: "list")
                                        if expanded.contains(member.path), member.chunkCount > 1 {
                                            PassagesView(passages: passagesCache[member.path],
                                                         fileName: (member.path as NSString).lastPathComponent,
                                                         path: member.path, kind: member.kind)
                                                .padding(10)
                                                .background(Color(.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                                // Indented one level deeper than the representative's
                                                // panel, so the nesting is legible at a glance.
                                                .padding(.leading, BrowserMetrics.rowLead + BrowserMetrics.icon + BrowserMetrics.iconGap)
                                                .padding(.trailing, 12)
                                                .padding(.bottom, 8)
                                                .transition(.opacity)
                                        }
                                    }
                                    .padding(.leading, BrowserMetrics.icon)
                                    .id(member.path)
                                    .transition(.opacity)
                                }
                            }
                        }
                        .id(hit.path)
                    }
                    footer
                }
                .padding(.horizontal, Design.gapLarge)
                .padding(.vertical, 8)
            }
            // Keys: ContentKeyMonitor on the body. Right/left disclose/collapse the selected
            // row's passages - the Finder list-view convention for expandable rows.
            // The SCROLL EDGE under the column header (SoftTopScrollEdge). Applied to the scroll
            // view ITSELF, which is what the modifier looks for.
            .modifier(SoftTopScrollEdge(underHeader: true))
            // Keep the selected row on screen as it moves (so arrowing past the fold scrolls).
            .onChange(of: model.selection) { _, sel in
                guard let sel else { return }
                // anchor nil = minimal scroll to visible (Finder/Mail behavior); centering on every
                // arrow press made keyboard navigation jumpy.
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(sel, anchor: nil) }
            }
            .marqueeSelect(space: marqueeSpace)
            // THE BROWSERS' HEADER: same component, same geometry, its columns this list's own.
            .columnHeader {
                BrowserHeader(columns: columns.visible, sort: headerSort, ascending: model.sortAscending,
                              rowCellsMaxX: rowCellsMaxX, click: clickHeader,
                              nameMinWidth: ResultRow.nameMinWidth) { columnMenu }
            }
            // A new result set gets a NEW scroll view, which is what puts the top matches on screen,
            // and the only thing that does: a new scroll view starts at the top. (It also used to be
            // followed by a scroll to the first row on the next turn, a second layout of every
            // visible row for nothing: ~30 ms a result set, measured.) Scrolling the existing one to its first row is not enough: switching sets
            // while scrolled (typing a query, or replaying one from the sidebar) keeps the content
            // offset, and the lazy stack re-fills at that offset with the new rows, so the list
            // opened somewhere down the middle of results the user had never seen. The identity is
            // the result-set token, so a same-query refresh from live indexing does NOT rebuild and
            // does not throw away a scroll position the user chose.
            .id(model.resultsToken)
        }
    }

    /// The results' sort as the header shows it: a column, or Name.
    private var headerSort: BrowserSort {
        switch model.sortOrder {
        case .name: return .name
        case .kind: return .column(.kind)
        case .folder: return .column(.folder)
        case .dateModified: return .column(.dateModified)
        case .relevance: return .column(.relevance)
        }
    }

    /// A header click sorts the results by that column, where the results can be sorted by it.
    private func clickHeader(_ target: BrowserSort) {
        let order: SortOrder?
        switch target {
        case .name: order = .name
        case .column(.kind): order = .kind
        case .column(.folder): order = .folder
        case .column(.dateModified): order = .dateModified
        case .column(.relevance): order = .relevance
        default: order = nil
        }
        if let order { model.sortResults(by: order) }
    }

    @ViewBuilder private var columnMenu: some View {
        ForEach(BrowserColumn.searchChoices) { col in
            Toggle(col.title, isOn: Binding(get: { columns.isOn(col) }, set: { _ in columns.toggle(col) }))
        }
    }

    // MARK: - Gallery

    private let gridMin: CGFloat = 172
    private var gridColumns: Int {
        GridColumns.count(width: gridWidth, minimum: gridMin, spacing: Design.gapLarge)
    }

    /// The rows in the order they are drawn: each result, then an opened stack's other copies.
    private var navPaths: [SearchHit] {
        var out: [SearchHit] = []
        for g in model.groups {
            out.append(g.representative)
            if g.isStack, model.expandedStacks.contains(g.id) { out.append(contentsOf: g.members.dropFirst()) }
        }
        return out
    }

    private var keyNav: KeyNav? {
        let hits = navPaths
        guard !hits.isEmpty else { return nil }
        let grid = model.viewMode == .grid
        return KeyNav(
            count: hits.count,
            active: model.selection.flatMap { sel in hits.firstIndex { $0.path == sel } },
            columns: grid ? gridColumns : 1,
            name: { (hits[$0].path as NSString).lastPathComponent },
            select: { i, extend in
                if extend { model.extendSelection(to: hits[i].path) } else { model.selectSingle(hits[i].path) }
            },
            open: { model.openSelected() },
            disclose: grid ? nil : { right in
                // renderedHit, not `results`: an opened COPY discloses its passages too.
                guard let sel = model.selection else { return true }
                if right, !expanded.contains(sel), (model.renderedHit(sel)?.chunkCount ?? 0) > 1 { toggle(sel) }
                if !right, expanded.contains(sel) { toggle(sel) }
                return true
            },
            quickLook: { model.toggleQuickLook() })
    }

    /// The grid in runs that share a header: one run with none, unless a linked Mac in another
    /// vector space has a group of its own (AppModel.resultSections).
    private struct GridSection { let start: Int; let title: String?; let groups: ArraySlice<ResultGroup> }
    private var gridSections: [GridSection] {
        let groups = model.groups
        let starts = ([0] + model.resultSections.keys.filter { $0 > 0 && $0 < groups.count }).sorted()
        return starts.enumerated().map { i, start in
            let end = i + 1 < starts.count ? starts[i + 1] : groups.count
            return GridSection(start: start, title: model.resultSections[start], groups: groups[start ..< end])
        }
    }

    @ViewBuilder private func gridCell(_ group: ResultGroup) -> some View {
        let hit = group.representative
        ResultGridItem(hit: hit, selected: model.selectedPaths.contains(hit.path),
                       stack: group.isStack ? (group.count, group.reason) : nil,
                       stackOpen: model.expandedStacks.contains(group.id),
                       onToggleStack: { toggleStack(group.id) })
            .equatable()
            // The whole cell is the drag handle, as in Finder's icon view; a drag
            // that starts in the gaps between cells draws a marquee.
            .fileDragSource { [model, path = hit.path] in model.dragPaths(for: path) }
            // Make the whole cell tappable, not just the opaque thumbnail/label - without
            // this, clicking the transparent padding around a small item did nothing.
            // (The list row already has this; the grid relied on .draggable's hit area,
            // which was removed.)
            .contentShape(Rectangle())
            .resultClick { handleTap(hit.path) }
            .simultaneousGesture(TapGesture(count: 2).onEnded { open(hit.path) })
            .lazyContextMenu(armed: model.selectedPaths.contains(hit.path)) { menu(hit) }
            .reportResultFrame(hit.path, in: marqueeSpace, view: "grid")
            // The grid's counterpart of the list's inline expansion: a popover
            // anchored to the cell (the Photos/Finder info pattern - cells stay
            // uniform, the breakdown floats with system vibrancy). Passages are
            // fetched BEFORE presenting (see the menu action): swapping a loading
            // placeholder for the loaded view would animate an NSPopover window
            // resize mid-presentation, which crashes AppKit (NSMoveHelper SEGV).
            .popover(isPresented: Binding(
                get: { passagesPopover == hit.path },
                set: { if !$0 { passagesPopover = nil } }
            ), arrowEdge: .bottom) {
                ScrollView {
                    PassagesView(passages: passagesCache[hit.path],
                                 fileName: (hit.path as NSString).lastPathComponent,
                                 path: hit.path, kind: hit.fileKind)
                        .padding(12)
                }
                .frame(width: 380)
                .frame(maxHeight: 320)
            }
            .id(hit.path)
        // An opened stack spills its copies into the grid as ordinary cells right
        // after the one that represents them - the gallery stays a uniform grid
        // (no cell grows, nothing reflows around a panel), and every copy is a
        // full-sized, selectable, openable result.
        if group.isStack, model.expandedStacks.contains(group.id) {
            ForEach(group.members.dropFirst(), id: \.path) { member in
                ResultGridItem(hit: member, selected: model.selectedPaths.contains(member.path))
                    .contentShape(Rectangle())
                    .resultClick { handleTap(member.path) }
                    .simultaneousGesture(TapGesture(count: 2).onEnded { open(member.path) })
                    .lazyContextMenu(armed: model.selectedPaths.contains(member.path)) { menu(member) }
                    .reportResultFrame(member.path, in: marqueeSpace, view: "grid")
                    // Level 2 in the gallery: a copy opens its own passages popover,
                    // anchored to its own cell, exactly like the representative.
                    .popover(isPresented: Binding(
                        get: { passagesPopover == member.path },
                        set: { if !$0 { passagesPopover = nil } }
                    ), arrowEdge: .bottom) {
                        ScrollView {
                            PassagesView(passages: passagesCache[member.path],
                                         fileName: (member.path as NSString).lastPathComponent,
                                         path: member.path, kind: member.kind)
                                .padding(12)
                        }
                        .frame(width: 380)
                        .frame(maxHeight: 320)
                    }
                    .id(member.path)
                    .transition(.opacity)
            }
        }
    }

    private var gridView: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: gridMin, maximum: 220), spacing: Design.gapLarge)], spacing: Design.gapLarge) {
                    ForEach(gridSections, id: \.start) { section in
                        Section {
                            ForEach(section.groups) { group in gridCell(group) }
                        } header: {
                            if let title = section.title {
                                ResultSectionHeader(title: title).padding(.top, section.start == 0 ? 0 : 8)
                            }
                        }
                    }
                }
                // The width the GRID is given, not the scroll view's: a visible scroller takes its
                // width from here, and the column count must be the one laid out.
                .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { w in
                    if abs(w - gridWidth) > 0.5 { gridWidth = w }
                }
                .padding(Design.gapLarge)
                footer
            }
            // Keys: ContentKeyMonitor on the body, moving by the columns the grid really has.
            .modifier(SoftTopScrollEdge())
            // Keep the selected cell on screen as arrow keys move it (matches the list view).
            .onChange(of: model.selection) { _, sel in
                guard let sel else { return }
                // anchor nil = minimal scroll to visible (Finder/Mail behavior); centering on every
                // arrow press made keyboard navigation jumpy.
                withAnimation(.easeOut(duration: 0.12)) { proxy.scrollTo(sel, anchor: nil) }
            }
            .marqueeSelect(space: marqueeSpace)
            // A new result set gets a NEW scroll view, which is what puts the top matches on screen,
            // and the only thing that does: a new scroll view starts at the top. (It also used to be
            // followed by a scroll to the first row on the next turn, a second layout of every
            // visible row for nothing: ~30 ms a result set, measured.) Scrolling the existing one to its first row is not enough: switching sets
            // while scrolled (typing a query, or replaying one from the sidebar) keeps the content
            // offset, and the lazy stack re-fills at that offset with the new rows, so the list
            // opened somewhere down the middle of results the user had never seen. The identity is
            // the result-set token, so a same-query refresh from live indexing does NOT rebuild and
            // does not throw away a scroll position the user chose.
            .id(model.resultsToken)
        }
    }

    @ViewBuilder private func menu(_ hit: SearchHit) -> some View {
        // NOTE: no side effects in this builder - macOS evaluates context-menu builders eagerly
        // during row rendering, so a "select on menu open" hack here thrashed the selection on
        // every results render. Instead each ACTION selects the row it acts on. (Shortcut chords are
        // display-only hints: a chord declared inside a context menu never fires on macOS, so the
        // real key handling lives on the Edit/File menus.)
        let path = hit.path
        let count = model.selectedPaths.count
        // Right-clicking a row that is part of a multi-selection acts on the WHOLE selection (Finder
        // behavior); only the actions that extend to many are shown - the single-item ones (Quick
        // Look, passages, Find similar, Ignore folder) are hidden so the menu stays coherent.
        // Tahoe (macOS 26) context menus carry a leading SF Symbol per item; we icon EVERY item so the
        // menu reads consistently (a half-iconed menu looks broken). On macOS 14/15 the system renders
        // these Labels text-only, so this degrades cleanly. Symbols track Finder's conventions.
        if count > 1, model.selectedPaths.contains(path) {
            Button { model.openSelected() } label: { Label("Open", systemImage: "arrow.up.forward.app") }
                .keyboardShortcut("o", modifiers: .command)
            // The whole selection, in result order, each file its own tab in the workspace. Absent
            // when nothing in the selection is a PDF or an image.
            let transcribable = Transcribe.candidates(model.selectedPathsForMenu)
            if !transcribable.isEmpty {
                Button { Transcribe.send(transcribable, model: model, ocr: ocr) } label: {
                    Label(Transcribe.title(transcribable.count), systemImage: "text.viewfinder")
                }
            }
            // (Re)generate content tags for the selected media - explicit request, HQ quality.
            // Read HERE, in the multi-selection branch only. It scans `rawResults`, and reading that
            // from every row's menu - which macOS builds eagerly - re-rendered every visible row
            // whenever a search's hits changed below the threshold, i.e. on almost every keystroke.
            let selectionHasMedia = model.rawResults.contains {
                model.selectedPaths.contains($0.path) && taggableKinds.contains($0.kind)
            }
            if model.canGenerateTags, selectionHasMedia {
                Divider()
                Button { model.requestTags(Array(model.selectedPaths)) } label: { Label("Generate Tags", systemImage: "tag") }
            }
            Divider()
            Button { model.revealSelected() } label: { Label(PhotoActions.revealTitle(paths: model.selectionOrdered), systemImage: "folder") }
                .keyboardShortcut("r", modifiers: [.command, .shift])
            Button { model.copySelectedPaths() } label: { Label("Copy \(count) Paths", systemImage: "doc.on.doc") }
                .keyboardShortcut("c", modifiers: [.command, .option])
            // Native macOS share picker (AirDrop, Mail, Messages, ...) over the whole selection.
            // A shot of the screen history has no file for a ShareLink to hold: the picker, which
            // writes them out when it opens.
            if model.selectedPaths.contains(where: ResultPath.isShot) {
                Button { SelectionShare.present(model.selectedURLsOrdered) } label: { Label("Share\u{2026}", systemImage: "square.and.arrow.up") }
            } else {
                ShareLink(items: model.selectedURLsOrdered) { Label("Share\u{2026}", systemImage: "square.and.arrow.up") }
            }
            Divider()
            Button { model.selectAllResults() } label: { Label("Select All", systemImage: "checkmark.circle") }
                .keyboardShortcut("a", modifiers: .command)
            Divider()
            if model.menuSelection.removal != .none {
                Button(role: .destructive) { model.moveSelectedToTrash() } label: { Label(model.menuSelection.removalTitle, systemImage: "trash") }
                    .keyboardShortcut(.delete, modifiers: .command)
            }
        } else {
            // Stack actions, above the per-file ones. Everything else in this menu acts on the
            // REPRESENTATIVE only - a collapsed stack is one file as far as opening, previewing and
            // trashing go - so the two stack-wide actions are stated explicitly with their count.
            // Deleting copies you cannot see is exactly the mistake this wording exists to prevent.
            let stack = model.groups.first(where: { $0.id == path && $0.isStack })
            if let group = stack {
                Button { toggleStack(group.id) } label: {
                    Label(group.reason.foldTitle(group.count - 1, open: model.expandedStacks.contains(group.id)),
                          systemImage: "square.stack.3d.down.right")
                }
                Button { model.selectPaths(group.paths) } label: {
                    Label("Select All \(group.count)", systemImage: "checkmark.circle")
                }
                Divider()
            }
            // The shared per-file menu (App/FileMenu.swift): the folder and Photos browsers show
            // exactly these items, in this order. Only what is specific to a ranked result list
            // stays here - the stack block above, and the passages slot below.
            FileMenuItems(path: path, kind: hit.fileKind, showsSelectAll: true,
                          trashAll: stack.map { g in (g.reason.trashAllTitle(g.count), { model.moveToTrash(g.paths) }) }) {
                // Per-chunk breakdown (pages of a PDF, passages of a long doc) - only for files
                // that actually have several chunks. The list expands inline; the grid opens a
                // popover.
                if hit.chunkCount > 1 {
                    switch model.viewMode {
                    case .list:
                        Button { toggle(path) } label: {
                            Label(expanded.contains(path) ? "Hide Matching Passages" : "Show Matching Passages",
                                  systemImage: "text.alignleft")
                        }
                    case .grid:
                        Button {
                            // Load first, present after: the popover must mount at its final size
                            // (see the crash note at the .popover site). Both writes are
                            // re-validated against the LIVE model after the rank's await, for the
                            // same reason fetchPassages is: the results can be replaced while the
                            // store's serial queue works through it, and presenting then either
                            // showed the previous query's passages or anchored the popover to a
                            // cell that no longer exists, which presents nothing and leaves the
                            // state pointing at a dead path.
                            Task {
                                let token = model.resolvedQuery
                                let ranked = passagesCache[path] == nil ? await model.passages(for: path) : nil
                                guard model.resolvedQuery == token,
                                      model.renderedPaths.contains(path) else { return }
                                if let ranked { passagesCache[path] = ranked }
                                passagesPopover = path
                            }
                        } label: { Label("Show Matching Passages", systemImage: "text.alignleft") }
                    }
                }
            }
        }
    }

    private func open(_ path: String) { model.openResult(path) }

    /// Click selection with Finder modifiers: Cmd toggles a row, Shift extends the range from the
    /// anchor, plain click replaces the selection.
    private func handleTap(_ path: String) {
        ContentKeyMonitor.takeKeyboard()
        let m = NSEvent.modifierFlags
        if m.contains(.command) { model.toggleSelection(path) }
        else if m.contains(.shift) { model.extendSelection(to: path) }
        else { model.selectSingle(path) }
        // A click is a deliberate navigation - record it as a back/forward stop. Arrow-key moves
        // (moveSelection) deliberately don't, so browsing the list doesn't flood the trail.
        model.captureNavStop()
    }
}

/// ALWAYS EQUAL: the list has no inputs of its own. The window re-renders for many reasons that are
/// not the results - a search starting and finishing, the stats of a running index, the query
/// itself - and each time it built a new list whose footer closure SwiftUI cannot compare, so the
/// list and every visible row (each with an eagerly built context menu) re-ran: ~2 ms a row, 50 rows
/// in a tall window. Everything the list shows is read from the model inside its own body, so
/// observation re-renders it exactly when one of those values changes. THE FOOTER TOO: it has to be
/// a view that reads the model itself (`ResultsFooter`). One built from values in the caller's body
/// is frozen at the values the list was created with, since a new list is never taken.
/// A context menu that is built once the pointer has been over its row, not for every visible row
/// on every render.
///
/// macOS evaluates a `.contextMenu` builder eagerly, as part of rendering the view it is attached to,
/// so each result row paid for building its whole menu - Open, Quick Look, Transcribe, Find Similar,
/// Reveal and the rest - on every redraw, whether anyone right-clicked or not. Measured on a
/// 2.7M-file index while typing: dropping the menus entirely took the stalls from 12.0 s to 10.7 s.
///
/// Right-clicking a row needs the pointer on it, which arms it first, and an armed row stays armed
/// - disarming on exit could rebuild the menu while it is open. `armed` covers the ways a menu is
/// asked for without hovering: VoiceOver, and a selected row (keyboard and other assistive routes).
struct LazyContextMenu<Menu: View>: ViewModifier {
    let armed: Bool
    @ViewBuilder let menu: () -> Menu
    @State private var hovered = false
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver

    func body(content: Content) -> some View {
        content
            .onHover { if $0, !hovered { hovered = true } }
            .contextMenu { if hovered || armed || voiceOver { menu() } }
    }
}

extension View {
    func lazyContextMenu<Menu: View>(armed: Bool, @ViewBuilder _ menu: @escaping () -> Menu) -> some View {
        modifier(LazyContextMenu(armed: armed, menu: menu))
    }
}

/// Rows and cells compare by what they SHOW. Their closures are left out: they capture only the
/// row's path and group id, which `hit` and the stack already carry. Without this SwiftUI cannot tell
/// an unchanged row from a changed one - closures do not compare - so every update of the list
/// re-ran every visible row: ~150 row bodies per live refresh while indexing, measured, on rows
/// whose file had not moved. A row still re-renders on its own when something it reads changes.
extension ResultRow: Equatable {
    nonisolated static func == (a: ResultRow, b: ResultRow) -> Bool {
        a.hit == b.hit && a.selected == b.selected && a.expandable == b.expandable
            && a.expanded == b.expanded && a.stack?.count == b.stack?.count
            && a.stack?.reason == b.stack?.reason && a.stackOpen == b.stackOpen && a.columns == b.columns
    }
}

extension ResultGridItem: Equatable {
    nonisolated static func == (a: ResultGridItem, b: ResultGridItem) -> Bool {
        a.hit == b.hit && a.selected == b.selected && a.stack?.count == b.stack?.count
            && a.stack?.reason == b.stack?.reason && a.stackOpen == b.stackOpen
    }
}

extension ResultsList: Equatable {
    nonisolated static func == (a: ResultsList, b: ResultsList) -> Bool { true }
}

struct ResultRow: View {
    let hit: SearchHit
    var selected: Bool = false
    @Environment(AppModel.self) private var model: AppModel
    @Environment(\.controlActiveState) private var controlActive
    var expandable: Bool = false
    var expanded: Bool = false
    var onToggle: (() -> Void)? = nil
    /// Non-nil when this row stands for a stack of duplicates: (member count, why they grouped).
    var stack: (count: Int, reason: ResultGroup.Reason)? = nil
    var stackOpen: Bool = false
    var onToggleStack: (() -> Void)? = nil
    /// The display name, taken from the STRING. `URL(fileURLWithPath:)` stats the path to decide
    /// whether it is a directory, and this is read from `body` - on a row whose file lives on a
    /// network share that is a blocking round trip on the main thread (7 ms warm, seconds cold),
    /// paid again for every row on every redraw. NSString does it purely lexically.
    private var fileName: String { ResultPath.name(hit.path, modified: hit.modified, today: ResultPath.showsShot(hit.path) ? model.calendarDay : .distantPast) }
    /// Emphasized = selected AND the window is key: the state that earns the solid accent fill and
    /// white text. A non-key window falls back to the unemphasized grey, like every native list.
    private var emphasized: Bool { selected && controlActive == .key }

    /// The columns this row lays out, the header's own (BrowserColumnSettings.search).
    var columns: [BrowserColumn] = BrowserColumn.searchDefault
    /// The least the name gets, the header's too (BrowserHeader.nameMinWidth).
    static let nameMinWidth: CGFloat = 180

    /// ONE LINE, IN COLUMNS, as the folder browser draws a file: the same header, slots and metrics
    /// (BrowserHeader, ColumnSlot, BrowserMetrics), so a search and a folder read as one kind of
    /// list. What matched and where are columns of their own (Match, Position), not a second and
    /// third line under the name. The passages disclosure sits in the row's leading inset, where
    /// Finder draws its disclosure triangle.
    var body: some View {
        HStack(spacing: 0) {
            Group {
                if expandable {
                    Button { onToggle?() } label: {
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9, weight: .semibold))
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                            .foregroundStyle(.secondary)
                            .frame(width: BrowserMetrics.rowLead, height: BrowserMetrics.rowHeight)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("Matching passages  \u{2192}")
                    .accessibilityLabel(expanded ? "Hide matching passages" : "Show matching passages")
                } else {
                    Color.clear
                }
            }
            .frame(width: BrowserMetrics.rowLead)
            // The icon and the name are the drag handles, as in Finder's list view: a drag that
            // starts there lifts the files, one that starts anywhere else in the row draws a marquee.
            Thumbnail(path: hit.path, side: BrowserMetrics.icon, corner: 3)
                .padding(.trailing, BrowserMetrics.iconGap)
                .fileDragSource { [model, path = hit.path] in model.dragPaths(for: path) }
            HStack(spacing: 4) {
                Text(fileName).lineLimit(1).truncationMode(ResultPath.showsShot(hit.path) ? .tail : .middle)
                    .fileDragSource { [model, path = hit.path] in model.dragPaths(for: path) }
                CloudBadge(path: hit.path)
                if let peer = RemotePath.peer(of: hit.path) {
                    // A linked Mac's file: that Mac's computer, as its sidebar row draws it.
                    Image(systemName: LinkedMacIcon.symbol(model.link.model(of: peer)))
                        .foregroundStyle(.secondary)
                        .help("On \(model.link.name(of: peer))")
                }
                if let stack { stackBadge(stack) }
            }
            .frame(minWidth: Self.nameMinWidth, maxWidth: .infinity, alignment: .leading)
            ForEach(columns) { col in
                cell(col)
                    .font(.callout.monospacedDigit())
                    .foregroundStyle(emphasized ? AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) : AnyShapeStyle(.secondary))
                    .lineLimit(1)
                    .modifier(ColumnSlot(col: col, alignment: col.alignment))
            }
        }
        .padding(.trailing, BrowserMetrics.rowTrail)
        .frame(minHeight: BrowserMetrics.rowHeight + 4)
        // Native list selection (Finder, Mail): the SOLID emphasized accent fill with white text when
        // the window is key, the system's unemphasized grey (with normal label text) when it is not -
        // the cue for where keyboard input lands. White text comes from driving the whole row's
        // foreground to the selection text color, so the secondary/tertiary metadata derive their
        // translucent-white tints from it automatically.
        //
        // SAME RADIUS AS EVERY OTHER LIST (`BrowserMetrics.selectionRadius`, Finder's 4). This was
        // 12 - derived from the thumbnail's corners rather than from the selection - which made a
        // result row's highlight visibly rounder than the same highlight in the folder browser one
        // click away. A taller row is not a reason to round differently.
        .foregroundStyle(emphasized ? AnyShapeStyle(Color(nsColor: .alternateSelectedControlTextColor)) : AnyShapeStyle(.primary))
        .background(
            selected ? (controlActive == .key
                ? Color(nsColor: .selectedContentBackgroundColor)
                : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)) : .clear,
            in: RoundedRectangle(cornerRadius: BrowserMetrics.selectionRadius)
        )
        // NOTHING ON A RESULT ROW WAS VISIBLE TO ACCESSIBILITY, which is why the chaos suites can
        // click rows all day and never notice that the click did not select one. The identifier
        // names the row; the trait is the assertion surface.
        // `.accessibilityElement(children: .contain)` is what makes the row QUERYABLE. An
        // identifier on a composed view does not create an element on its own, so the identifier
        // existed and matched nothing - the test waited four minutes and skipped against a
        // perfectly healthy app. `.contain` keeps the labels inside reachable.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("result.row")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

extension ResultRow {
    /// One column's value. Blank, not "--", where a fact does not apply (a document's duration):
    /// a results list mixes kinds, and a column of dashes reads as missing data.
    @ViewBuilder func cell(_ col: BrowserColumn) -> some View {
        switch col {
        case .match:
            Text(hit.matchReason)
        case .excerpt:
            Text(hit.showsTags || hit.snippet == fileName ? "" : hit.snippet)
        case .tags:
            Text(hit.showsTags && hit.snippet != fileName ? hit.snippet : "")
        case .kind:
            Text(FileKind(rawValue: hit.fileKind)?.singular ?? "")
        case .folder:
            // The folder's name, as Recents shows it; the whole location on hover.
            let location = PhotoActions.location(hit.path, sources: model.photoSources)
            Text((location as NSString).lastPathComponent).help(location)
        case .dimensions:
            Text(verbatim: hit.width > 0 && hit.height > 0 ? "\(hit.width.formatted())\u{00D7}\(hit.height.formatted())" : "")
        case .duration:
            Text(hit.duration > 0 ? formatDuration(hit.duration) : "")
        case .size:
            Text(hit.size > 0 ? ByteSize.file(hit.size) : "")
        case .dateModified:
            Text(hit.modified > 0 ? Date(timeIntervalSince1970: hit.modified).formatted(date: .abbreviated, time: .shortened) : "")
        case .dateIndexed, .dateAdded, .filesIndexed:
            Text(verbatim: "")
        case .relevance:
            Text(scoreText(hit.score))
        }
    }
}

/// The matching passages (chunks) of a file, each shown as an excerpt with a fade at its foot
/// to signal there is more text after it in the file (#31: a fade at the top too made the first
/// line hard to read; the text before a passage is what its locator already points at). A chunk's
/// locator ("Page 3", "Line 1240") leads the excerpt; for scanned-PDF pages the snippet is
/// just the file name, so the locator + score carry the row alone.
/// Chrome-free (rows only): the list wraps it in an inline card, the grid in a popover.
/// `passages == nil` means STILL LOADING (the rank runs async on the store queue) - render a quiet
/// placeholder, never "No passages": conflating the two flashed the empty state for the fetch's
/// duration before the real rows swapped in.
struct PassagesView: View {
    /// A stored snippet is the chunk's first `defaultSnippetLength` characters, cut wherever that
    /// fell: "executed in p" (review 2026-11-01). At the cap it ends before its last word when that
    /// word runs to the cut; the fade below already says there is more. Words by the system's word
    /// breaks, not spaces: Chinese and Japanese have none between words, and cut at the last space a
    /// 220-character Chinese snippet with one early space showed its first three characters. A
    /// snippet that is one word stays whole. Shorter snippets are the whole chunk and stay as they
    /// are. Display only: open-at-passage reads the snippet itself. Cached: the word breaks cost
    /// 16 us for an English snippet and 183 us for a Chinese one, and the view re-renders per hover.
    static func wholeWords(_ snippet: String) -> String {
        guard snippet.count >= Indexer.defaultSnippetLength else { return snippet }
        if let hit = wholeWordsCache.object(forKey: snippet as NSString) { return hit as String }
        var last: Range<String.Index>?
        snippet.enumerateSubstrings(in: snippet.startIndex ..< snippet.endIndex,
                                    options: [.byWords, .reverse, .substringNotRequired]) { _, r, _, stop in
            last = r; stop = true
        }
        var out = snippet
        if let r = last, r.upperBound == snippet.endIndex {
            let kept = snippet[..<r.lowerBound]
            if let end = kept.lastIndex(where: { !$0.isWhitespace }) { out = String(kept[...end]) }
        }
        wholeWordsCache.setObject(out as NSString, forKey: snippet as NSString)
        return out
    }
    private static let wholeWordsCache: NSCache<NSString, NSString> = {
        let c = NSCache<NSString, NSString>(); c.countLimit = 512; return c
    }()

    let passages: [ChunkHit]?
    var fileName: String = ""
    var path: String = ""
    var kind: String = ""
    /// The passage under the pointer (a highlight says a passage opens on its own, #31), and the one
    /// being opened (a spinner until its app has the file).
    @State private var hovered: ChunkHit.ID?
    @State private var opening: ChunkHit.ID?
    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(passages ?? []) { p in
                HStack(alignment: .top, spacing: 8) {
                    RoundedRectangle(cornerRadius: 1.5).fill(.quaternary).frame(width: 3)
                    // Visual match evidence where the file has it: the video frame at the
                    // segment's stored timestamp, the rendered page for a PDF chunk.
                    if !path.isEmpty, ChunkPreview.expects(path: path, kind: kind, locator: p.locator) {
                        ChunkThumb(path: path, kind: kind, locator: p.locator)
                    }
                    VStack(alignment: .leading, spacing: 2) {
                        if !p.locator.isEmpty {
                            Text(Locator.display(p.locator)).font(.caption2.weight(.medium)).foregroundStyle(.tertiary)
                        }
                        if !p.snippet.isEmpty, p.snippet != fileName {
                            Text(Self.wholeWords(p.snippet))
                                .font(.body).foregroundStyle(.secondary)
                                .lineLimit(3)
                                // The fade signals there is more text before/after the excerpt -
                                // applied to the excerpt only so the locator stays crisp.
                                .mask(LinearGradient(stops: [
                                    .init(color: .black, location: 0),
                                    .init(color: .black, location: 0.78),
                                    .init(color: .clear, location: 1),
                                ], startPoint: .top, endPoint: .bottom))
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    if opening == p.id {
                        ProgressView().controlSize(.mini)
                    } else {
                        Text(scoreText(p.score)).font(.caption2.monospacedDigit()).foregroundStyle(.tertiary)
                    }
                }
                .padding(.vertical, 4).padding(.horizontal, 6)
                .background(RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(hovered == p.id && !path.isEmpty ? AnyShapeStyle(.quaternary) : AnyShapeStyle(.clear)))
                // A PASSAGE OPENS WHERE IT IS (#26): double-click opens the file at this passage's
                // page or line, not the file's top hit. Hovering works the PDF phrase out first.
                .contentShape(Rectangle())
                // Simultaneous, as on the rows, so the list's marquee still sees a drag that starts here.
                .simultaneousGesture(TapGesture(count: 2).onEnded {
                    guard !path.isEmpty else { return }
                    opening = p.id
                    OpenAtHit.open(path, locator: p.locator, snippet: p.snippet) { if opening == p.id { opening = nil } }
                })
                .onHover { inside in
                    if inside { hovered = p.id } else if hovered == p.id { hovered = nil }
                    if inside, !path.isEmpty { OpenAtHit.prefetch(path, locator: p.locator, snippet: p.snippet) }
                }
            }
            if let passages, passages.isEmpty {
                Text("No passages").font(.caption).foregroundStyle(.tertiary)
            } else if passages == nil {
                // Loading: keep the card's footprint stable with a quiet placeholder row.
                HStack(spacing: 6) {
                    ProgressView().controlSize(.small)
                    Text("Ranking passages\u{2026}").font(.caption).foregroundStyle(.tertiary)
                }
            }
        }
    }
}

struct ResultGridItem: View {
    @Environment(AppModel.self) private var model: AppModel
    let hit: SearchHit
    let selected: Bool
    /// Non-nil when this cell stands for a stack of duplicates.
    var stack: (count: Int, reason: ResultGroup.Reason)? = nil
    var stackOpen: Bool = false
    var onToggleStack: (() -> Void)? = nil
    @Environment(\.controlActiveState) private var controlActive
    /// Lexical, not filesystem - see the note on ResultRow.fileName.
    private var fileName: String { ResultPath.name(hit.path, modified: hit.modified, today: ResultPath.showsShot(hit.path) ? model.calendarDay : .distantPast) }

    var body: some View {
        VStack(spacing: 6) {
            StackedThumbnail(path: hit.path, side: 128, corner: Design.corner,
                             depth: stack.map { min(2, $0.count - 1) } ?? 0)
                .overlay {
                    // Badges over imagery: a material, not glass - they are content (see mediaBadge).
                    Group {
                        ZStack {
                            Text(scoreText(hit.score)).font(.caption2.monospacedDigit()).foregroundStyle(.primary)
                                .padding(.horizontal, 5).padding(.vertical, 2)
                                .mediaBadge().padding(5)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
                            // A linked Mac's file: a computer badge (the list row names the Mac).
                            if let peer = RemotePath.peer(of: hit.path) {
                                Image(systemName: LinkedMacIcon.symbol(LinkController.shared.model(of: peer)))
                                    .font(.caption2).foregroundStyle(.primary)
                                    .help(LinkController.shared.name(of: peer))
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .mediaBadge().padding(5)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                            }
                            // Match position inside the file (page/line), mirroring the score chip.
                            if !hit.locator.isEmpty {
                                Text(Locator.display(hit.locator)).font(.caption2.monospacedDigit()).foregroundStyle(.primary)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .mediaBadge().padding(5)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomLeading)
                            }
                            // Stack count, bottom-trailing so it never collides with the locator or
                            // the score. Pressing it opens the stack, exactly like the list badge.
                            if let stack {
                                Button { onToggleStack?() } label: {
                                    HStack(spacing: 3) {
                                        Image(systemName: stackOpen ? "chevron.down" : "square.stack.3d.down.right.fill")
                                        Text(stack.count.formatted()).monospacedDigit()
                                    }
                                    .font(.caption2)
                                    .foregroundStyle(.primary)
                                    .padding(.horizontal, 5).padding(.vertical, 2)
                                    .mediaBadge()
                                    .contentShape(Capsule())
                                }
                                .buttonStyle(.plain)
                                .padding(5)
                                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
                                .help(stack.reason == .exact
                                      ? "\(stack.count) identical copies"
                                      : "\(stack.count) near-identical files")
                            }
                        }
                    }
                }
            // STRICT GRID ALIGNMENT (Finder convention): every cell reserves the same label
            // footprint - exactly two caption lines for the name and one caption2 line for the info -
            // whether or not the content fills it. Without this, 1-line names and caption-less text
            // files made cells shorter, and LazyVGrid centers short cells in the row slot, so
            // thumbnails floated at different heights across a row. The hidden template sets the slot
            // height (layout-robust, no hardcoded points) while the visible name keeps hugging its
            // selection capsule - reservesSpace on the Text itself would stretch the capsule over the
            // empty reserved line. Top-aligned, like Finder: the name starts right under the icon.
            ZStack(alignment: .top) {
                Text(verbatim: "X\nX").font(.caption).padding(.vertical, 1).hidden()
                // Finder's icon view: the cloud mark follows the name, inside its capsule.
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(fileName).font(.caption).lineLimit(2)
                        .multilineTextAlignment(.center)
                    CloudBadge(path: hit.path, tint: selected && controlActive == .key
                               ? AnyShapeStyle(.white) : AnyShapeStyle(.secondary))
                }
                    .foregroundStyle(selected && controlActive == .key ? .white : .primary)
                    .padding(.horizontal, 6).padding(.vertical, 1)
                    .background(selected ? (controlActive == .key
                        ? Color(nsColor: .selectedContentBackgroundColor)
                        : Color(nsColor: .unemphasizedSelectedContentBackgroundColor)) : .clear, in: Capsule())
                    .frame(maxWidth: 150)
            }
            // The snippet - for media, the content tags ("cat, couch, crib"); for text, the matching
            // excerpt. The list row shows it, so the grid does too; without it a gallery of photos
            // was the one view where tagging produced nothing visible. Same reserve-the-line trick as
            // the name above, so cells without a snippet keep the row's thumbnails aligned.
            ZStack {
                Text(verbatim: "0").font(.caption2).hidden()
                if !hit.snippet.isEmpty, hit.snippet != fileName {
                    Text(hit.snippet).font(.caption2).foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.tail)
                        .multilineTextAlignment(.center)
                        .frame(maxWidth: 150)
                }
            }
            ZStack {
                Text(verbatim: "0").font(.caption2).hidden()
                MediaInfoLabel(path: hit.path, kind: hit.fileKind, width: hit.width, height: hit.height, duration: hit.duration, separator: false)
                    .font(.caption2).foregroundStyle(.tertiary)
            }
        }
        .padding(8)
        // Native selection: a translucent accent fill behind the whole cell (thumbnail + label),
        // the way Finder and Photos indicate selection - not a hard ring hugging the image.
        // Unemphasized grey when the window is not key; radius concentric with the 8pt thumbnail
        // corners across the 8pt padding.
        .background(
            selected ? (controlActive == .key
                ? Color(nsColor: .selectedContentBackgroundColor).opacity(0.18)
                : Color(nsColor: .unemphasizedSelectedContentBackgroundColor).opacity(0.8)) : .clear,
            in: RoundedRectangle(cornerRadius: Design.corner + 8, style: .continuous)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("result.item")
        .accessibilityAddTraits(selected ? [.isSelected] : [])
    }
}

extension ResultGroup.Reason {
    /// "Show 3 Copies", or "Show 3 Similar Files": what is not byte for byte the same is not a copy, least of all
    /// on the way to the Trash. A whole sentence for each, so a language puts the count and the verb where it does.
    func foldTitle(_ n: Int, open: Bool) -> String {
        switch (self == .exact, open) {
        case (true, true): return String(localized: "Hide \(n) Copies", comment: "Plural. One: \"Hide 1 Copy\". Context menu of a stacked result: fold the stack of byte-identical copies again")
        case (true, false): return String(localized: "Show \(n) Copies", comment: "Plural. One: \"Show 1 Copy\". Context menu of a stacked result: unfold the byte-identical copies under it")
        case (false, true): return String(localized: "Hide \(n) Similar Files", comment: "Plural. One: \"Hide 1 Similar File\". Context menu of a stacked result: fold the stack of near-identical files again")
        case (false, false): return String(localized: "Show \(n) Similar Files", comment: "Plural. One: \"Show 1 Similar File\". Context menu of a stacked result: unfold the near-identical files under it")
        }
    }

    /// "Move All 3 Copies to Trash": the whole stack, of two files or more.
    func trashAllTitle(_ n: Int) -> String {
        self == .exact
            ? String(localized: "Move All \(n) Copies to Trash", comment: "Context menu of a stacked result: every byte-identical copy in the stack; the count is 2 or more")
            : String(localized: "Move All \(n) Similar Files to Trash", comment: "Context menu of a stacked result: every near-identical file in the stack; the count is 2 or more")
    }
}

/// The count control on a stacked row: "3 copies" / "3 similar", clickable to open the stack.
/// A button rather than a label - the count is the ONLY affordance that says other files are here,
/// so it has to be the thing you press. Kept out of the passages chevron's way on the trailing edge.
extension ResultRow {
    @ViewBuilder func stackBadge(_ stack: (count: Int, reason: ResultGroup.Reason)) -> some View {
        Button { onToggleStack?() } label: {
            HStack(spacing: 3) {
                Image(systemName: stackOpen ? "chevron.down" : "square.stack.3d.down.right.fill")
                    .font(.caption2)
                Text(stack.reason == .exact ? "\(stack.count) copies" : "\(stack.count) similar",
                     comment: "Badge on a result that stands for a stack: how many byte-identical copies, or how many near-identical files, it holds (2 or more)")
                    .font(.caption).monospacedDigit()
            }
            .padding(.horizontal, 6).padding(.vertical, 1)
            .background(.quaternary, in: Capsule())
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        // Drawn exactly as before, but it must not make the title line taller. A stack forms when
        // the grouping inputs land, AFTER the row is on screen, and the badge grew that row from 61
        // to 63 pt. A lazy stack's rows must not change size after they appear (WWDC26 session
        // 321); this one was the only row that did, and a chaos run hung in lazy-stack placement.
        .padding(.vertical, -2)
        .help(stack.reason == .exact
              ? "\(stack.count) identical copies"
              : "\(stack.count) near-identical files")
    }
}

/// A thumbnail that reads as a pile when it stands for more than one file: `depth` cards peeking
/// out behind the real one, offset down-right like a Dock stack. Purely decorative - the cards are
/// the same rounded shape as the thumbnail so the pile keeps its silhouette at any size.
struct StackedThumbnail: View {
    let path: String
    let side: CGFloat
    var corner: CGFloat = 6
    /// 0 = a plain thumbnail (no pile drawn at all).
    var depth: Int = 0

    var body: some View {
        ZStack(alignment: .topLeading) {
            ForEach(Array((0 ..< depth).reversed()), id: \.self) { i in
                let step = CGFloat(i + 1) * (side > 60 ? 5 : 3)
                RoundedRectangle(cornerRadius: corner, style: .continuous)
                    .fill(Color(nsColor: .windowBackgroundColor))
                    .overlay(RoundedRectangle(cornerRadius: corner, style: .continuous)
                        .strokeBorder(.primary.opacity(0.14), lineWidth: 1))
                    .frame(width: side, height: side)
                    .offset(x: step, y: step)
                    .shadow(color: .black.opacity(0.10), radius: 1, y: 0.5)
            }
            Thumbnail(path: path, side: side, corner: corner)
        }
        // Reserve the pile's overhang so a stacked row is not wider than its neighbours.
        .padding(.trailing, depth > 0 ? CGFloat(depth) * (side > 60 ? 5 : 3) : 0)
    }
}

/// In-memory cache for the on-disk fallback below, so re-scrolling a result list never re-reads the
/// same file's header. Only legacy indexes (created before metadata was stored) ever hit this.
final class MediaInfoCache: @unchecked Sendable {
    static let shared = MediaInfoCache()
    private let cache = NSCache<NSString, NSString>()
    init() { cache.countLimit = 4096 }
    func get(_ key: String) -> String? { cache.object(forKey: key as NSString) as String? }
    func set(_ key: String, _ value: String) { cache.setObject(value as NSString, forKey: key as NSString) }
}

/// Original resolution (images) or duration (audio/video). Prefers the value captured at index time
/// (zero disk access); only older indexes that predate stored metadata fall back to reading the file
/// once, off the main thread and cached, so scrolling stays smooth.
struct MediaInfoLabel: View {
    let path: String
    let kind: String
    var width: Int = 0
    var height: Int = 0
    var duration: Double = 0
    var separator: Bool
    @State private var loaded: String?

    private var stored: String? {
        switch FileKind(rawValue: kind) {
        case .image: return (width > 0 && height > 0) ? "\(width)\u{00D7}\(height)" : nil
        case .video, .audio: return duration > 0 ? formatDuration(duration) : nil
        default: return nil
        }
    }
    // scan excluded like text: a scanned-PDF row has no media header to read, so the legacy
    // disk fallback would spawn a wasted task per row.
    // A Photos row is excluded too: its dimensions/duration are always stored, and the fallback
    // would try to read a header from a path that is not a file.
    private var isMedia: Bool {
        !ResultPath.isVirtual(path) && (FileKind(rawValue: kind).map { $0 != .text && $0 != .scan } ?? false)
    }

    var body: some View {
        if let text = stored ?? loaded {
            HStack(spacing: 5) {
                Text(text)
                if separator { Text(verbatim: "\u{00B7}") }
            }
        } else if isMedia {
            // Legacy row with no stored metadata: read the header once, cached.
            Color.clear.frame(width: 0, height: 0).task(id: path) { loaded = await Self.load(path: path, kind: kind) }
        }
    }

    private static func load(path: String, kind: String) async -> String? {
        if let cached = MediaInfoCache.shared.get(path) { return cached }
        let result = await Task.detached(priority: .utility) { () -> String? in
            let url = URL(fileURLWithPath: path)
            switch FileKind(rawValue: kind) {
            case .image:
                if let s = FileExtractor.imagePixelSize(url) { return "\(s.width)\u{00D7}\(s.height)" }
            case .video, .audio:
                if let d = FileExtractor.mediaDuration(url) { return formatDuration(d) }
            default:
                return nil
            }
            return nil
        }.value
        if let result { MediaInfoCache.shared.set(path, result) }
        return result
    }
}

private func formatDuration(_ seconds: Double) -> String {
    let s = Int(saturating: seconds.rounded())
    let h = s / 3600, m = (s % 3600) / 60, sec = s % 60
    return h > 0 ? String(format: "%d:%02d:%02d", h, m, sec) : String(format: "%d:%02d", m, sec)
}

struct KindGlyph: View {
    let kind: String
    var body: some View {
        if let k = FileKind(rawValue: kind), k != .text {
            Image(systemName: k.symbol)
        }
    }
}

private func scoreText(_ score: Float) -> String { Amount.percent(Double(score)) }



// MARK: - Marquee (rubber-band) selection

/// Frames of the realized result rows/cells, keyed by path, gathered in the scroll viewport's
/// coordinate space. Each item publishes its own frame; the modifier reduces them into one map.
/// Where the visible result rows are, for the marquee to hit-test against. A reference, written by
/// the rows and read only while a band is being dragged, so recording a frame tells SwiftUI nothing.
///
/// IT WAS A PREFERENCE, and that could hang the app. Each row published its frame through a
/// `GeometryReader` preference while a marquee was active, and inside a lazy stack those values never
/// settled: the stack re-placed its rows, the frames changed, the preference changed, the stack
/// re-placed. A chaos run caught it twice with the main thread in LazyVStack placement and
/// `ResultItemFramesKey` in every sample until XCUITest gave up on the app; a click whose mouse-up
/// never arrived was enough to leave the marquee active. `onGeometryChange` writes straight here.
@MainActor final class ResultFrames {
    var frames: [String: CGRect] = [:]
    /// The selection a Shift/Cmd drag extends, captured as the drag starts.
    var base: Set<String> = []
}

private struct ResultFramesKey: EnvironmentKey { static let defaultValue: ResultFrames? = nil }

private extension EnvironmentValues {
    var resultFrames: ResultFrames? {
        get { self[ResultFramesKey.self] }
        set { self[ResultFramesKey.self] = newValue }
    }
}

@MainActor enum RowHeightProbe { static var first: [String: Int] = [:]; static var logged = Set<String>() }

private struct ReportResultFrame: ViewModifier {
    @Environment(\.resultFrames) private var frames
    let path: String
    let space: String
    /// "list" or "grid": the same file is a different row in each, and a switch is not a resize.
    let view: String

    func body(content: Content) -> some View {
        content
            .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .named(space)) }) { [frames, path, view] r in
                frames?.frames[path] = r
                // A row that changes size after it appears unsettles the lazy stack (see stackBadge);
                // OMNI_PERF_LOG names any that do, once each.
                if omniPerfEnabled {
                    let h = Int(r.height.rounded()), key = view + "|" + path
                    if let old = RowHeightProbe.first[key], old != h, RowHeightProbe.logged.insert(key).inserted {
                        omniPerfLog("row-height-changed \(view) \(old)->\(h) \((path as NSString).lastPathComponent)")
                    } else if RowHeightProbe.first[key] == nil { RowHeightProbe.first[key] = h }
                }
            }
            // A row the lazy stack let go of is not where it last was.
            .onDisappear { [frames, path] in frames?.frames[path] = nil }
    }
}

private struct ResultClick: ViewModifier {
    let action: () -> Void
    func body(content: Content) -> some View {
        content.simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .onEnded { v in
                    if max(abs(v.translation.width), abs(v.translation.height)) < MarqueeSelect.clickSlop {
                        action()
                    }
                })
    }
}

private extension View {
    /// Replaces `onTapGesture` on a result row. See `ResultClick`.
    func resultClick(_ action: @escaping () -> Void) -> some View { modifier(ResultClick(action: action)) }

    func reportResultFrame(_ path: String, in space: String, view: String) -> some View {
        modifier(ReportResultFrame(path: path, space: space, view: view))
    }

    func marqueeSelect(space: String) -> some View {
        modifier(MarqueeSelect(space: space))
    }
}

/// Finder-style rubber-band selection: a left-button click-drag over the results draws a rectangle and
/// selects every item it touches. On macOS a click-drag does NOT scroll (the wheel/trackpad do), so the
/// drag is free to mean "marquee" without fighting the scroll view. minimumDistance keeps a plain click
/// a click - the row's own tap still fires - and see `marqueeThreshold` for why 6 points was not
/// enough of it. Holding Shift or Command adds to the existing selection.
private struct MarqueeSelect: ViewModifier {
    @Environment(AppModel.self) private var model
    let space: String
    // The row frames live in a reference (`ResultFrames`) the rows write and only a drag reads, never
    // in view state: see ResultFrames for the hang a preference-based version of this caused.
    /// WHERE A CLICK STOPS AND A RUBBER BAND STARTS, and it is one number so the two can never
    /// both claim a gesture or both refuse it. See `ResultClick` for the bug this is half of.
    ///
    /// The cost of 16 rather than the 6 this shipped with is that the rubber band appears after a
    /// slightly longer movement. Nothing is lost when it does: the rectangle is drawn from
    /// `startLocation`, so it already covers everything the pointer crossed on the way.
    static let clickSlop: CGFloat = 16
    @State private var box = ResultFrames()
    /// GESTURE state, not view state: SwiftUI resets it when the drag ends AND when it is cancelled.
    /// It was `@State` cleared in `onEnded`, which a cancelled gesture never calls.
    @GestureState private var rect: CGRect?

    private static func band(_ v: DragGesture.Value) -> CGRect {
        let o = v.startLocation
        return CGRect(x: min(o.x, v.location.x), y: min(o.y, v.location.y),
                      width: abs(v.location.x - o.x), height: abs(v.location.y - o.y))
    }

    func body(content: Content) -> some View {
        content
            // Applied to the content, so it reaches the rows inside it.
            .environment(\.resultFrames, box)
            .coordinateSpace(name: space)
            .overlay(alignment: .topLeading) {
                if let rect {
                    // The native macOS rubber-band is a NEUTRAL translucent grey, not the accent: a
                    // Finder marquee sampled on white measured fill = grey 230 (label @ 0.10) and border
                    // = grey 170 (label @ 0.33). Driving both off labelColor reproduces those exactly in
                    // light mode and inverts to the same faint-white rectangle in dark, like the system.
                    Rectangle()
                        .fill(Color(nsColor: .labelColor).opacity(0.1))
                        .overlay(Rectangle().strokeBorder(Color(nsColor: .labelColor).opacity(0.33), lineWidth: 1))
                        .frame(width: rect.width, height: rect.height)
                        .offset(x: rect.minX, y: rect.minY)
                        .allowsHitTesting(false)
                }
            }
            // SIMULTANEOUS, not `.gesture`: every row carries its own DragGesture (ResultClick's
            // click, minimum distance 0), and a child's gesture outranks a parent's plain one, so a
            // drag that started on a row - which is nearly every drag, rows fill the list - never
            // reached the marquee at all. Dead since ResultClick shipped (0.14.5 included); found
            // by FileDragUITests. Running alongside the row's click is what clickSlop was written
            // for: under it the click acts, from it the band does. A drag from a file's icon or name
            // lifts the file at 4 pt (FileDrag), before this one starts, and it stands down for it.
            .simultaneousGesture(
                DragGesture(minimumDistance: MarqueeSelect.clickSlop, coordinateSpace: .named(space))
                    .updating($rect) { [box, model] v, state, _ in
                        guard !FileDrag.isActive else { return }
                        if state == nil {
                            let m = NSEvent.modifierFlags
                            box.base = (m.contains(.shift) || m.contains(.command)) ? model.selectedPaths : []
                        }
                        state = Self.band(v)
                    }
                    .onChanged { [box] v in
                        guard !FileDrag.isActive else { return }
                        let r = Self.band(v)
                        let hit = Set(box.frames.compactMap { $0.value.intersects(r) ? $0.key : nil })
                        model.applyMarqueeSelection(box.base.union(hit))
                    }
            )
    }
}


/// The top scroll-edge effect on Tahoe, nothing before it. `.soft` lets content blur under the
/// toolbar's Liquid Glass rather than clip at its boundary; on macOS 27 the system decides (its
/// automatic style is the harder edge a window title over the content needs: HIG, Scroll views,
/// 2026-06), as it does for the other galleries. A list under a pinned column header
/// takes `.automatic` instead, the HIG's style for pinned table headers ("a more opaque visual
/// separation"): under `.soft` the row scrolled beneath the header stayed legible through its
/// titles, "note-02683.txt" behind "Name" in light and dark (full test 2026-11-03, three arms side
/// by side: automatic leaves a faint blur, hard an opaque band).
///
/// `underTitle` is for text that scrolls under the document's NAME, the transcription panes. There
/// macOS 27's automatic style draws nothing (nor does `.soft`): the page ran at full strength through
/// "report.pdf" and the toolbar's buttons. The hard edge is the one that separates them; pictured in
/// all four views, light and dark, 2026-12-23. Tahoe's panes stay as they are.
struct SoftTopScrollEdge: ViewModifier {
    var underHeader = false
    var underTitle = false
    func body(content: Content) -> some View {
        if #available(macOS 27.0, *), underTitle {
            content.scrollEdgeEffectStyle(.hard, for: .top)
        } else if underTitle {
            content
        } else if #available(macOS 26.0, *) {
            content.scrollEdgeEffectStyle(underHeader || ProcessInfo.processInfo.operatingSystemVersion.majorVersion >= 27 ? .automatic : .soft, for: .top)
        } else {
            content
        }
    }
}

/// The start of a linked Mac's own group in the results: its name (docs/notes/link.md).
struct ResultSectionHeader: View {
    let title: String
    var body: some View {
        HStack(spacing: 6) {
            Text(title).fontWeight(.semibold).foregroundStyle(.secondary)
            Spacer()
        }
        .font(.callout)
        .padding(.horizontal, 10)
        .padding(.top, 10)
        .padding(.bottom, 4)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityAddTraits(.isHeader)
    }
}


extension SearchHit {
    /// WHY IT MATCHED, AND WHERE, in the words a person uses (Han's P2: "a reason on each result").
    /// The chunk that won says most of it - a video's frame or its soundtrack, a picture or the
    /// words read from it, a page or a line - and the store says the rest: a file found by its
    /// name, or by an identifier it contains (`via`).
    var matchReason: String {
        switch via {
        case .name: return String(localized: "File name", comment: "Match column of a result: the file was found by its name")
        case .identifier(let id): return String(localized: "Contains \(id)", comment: "Match column of a result: the file contains this identifier, e.g. \"Contains INV-2041\"")
        case .content: break
        }
        // The place as the index keeps it ("Page 3", "4:00"), in the app's language. One sentence with it, never a
        // word and the place side by side: a language orders them.
        let place = Locator.display(locator)
        switch kind {
        // A video of one segment (up to 4 minutes) is embedded whole, so its match has no moment:
        // "Video", not "Frame", which read as one particular frame. Longer ones match a segment.
        case FileKind.video.rawValue:
            return locator.isEmpty ? String(localized: "Video", comment: "Match column of a result: a short video matched as a whole")
                                   : String(localized: "Frame at \(place)", comment: "Match column of a result: what is seen in a video matched at this time, e.g. \"Frame at 4:00\"")
        case FileKind.audio.rawValue:
            if fileKind == FileKind.video.rawValue {
                return locator.isEmpty ? String(localized: "Speech", comment: "Match column of a result: what is said in a video matched")
                                       : String(localized: "Speech at \(place)", comment: "Match column of a result: what is said in a video matched at this time, e.g. \"Speech at 4:00\"")
            }
            return locator.isEmpty ? String(localized: "Audio", comment: "Match column of a result: a recording's sound matched")
                                   : String(localized: "Audio at \(place)", comment: "Match column of a result: a recording's sound matched at this time, e.g. \"Audio at 4:00\"")
        case FileKind.image.rawValue:
            // A shot is a frame of the screen recording, not a picture file.
            if ResultPath.showsShot(path) { return String(localized: "Screen recording", comment: "Match column of a result: a frame of Omni's screenshot history matched by what it shows") }
            return locator.isEmpty ? String(localized: "Picture", comment: "Match column of a result: an image matched by what it shows") : place
        case FileKind.scan.rawValue:
            // A deck's slide or a workbook's sheet found by its picture: where, as its text says it.
            if fileKind == FileKind.text.rawValue { return locator.isEmpty ? String(localized: "Page", comment: "Match column of a result: a document's page matched by its picture") : place }
            if locator.isEmpty { return String(localized: "Scanned page", comment: "Match column of a result: a scanned page matched by its picture") }
            // A scan's place is a page of its PDF ("Page 3", as the index keeps it).
            if let page = ChunkPreview.pageIndex(fromLocator: locator) {
                return String(localized: "Scanned page \(page + 1)", comment: "Match column of a result: this page of a scanned PDF matched by its picture, e.g. \"Scanned page 3\"")
            }
            return place
        default:
            if fileKind == FileKind.image.rawValue {
                return ResultPath.showsShot(path) ? String(localized: "Words on screen", comment: "Match column of a result: text read from a screenshot of the screen history matched")
                                                  : String(localized: "Words in the image", comment: "Match column of a result: text read from a picture matched")
            }
            return locator.isEmpty ? String(localized: "Text", comment: "Match column of a result: the file's text matched, with no particular place") : place
        }
    }

    /// The snippet is a picture's or a video frame's tags, not a passage.
    var showsTags: Bool { kind == FileKind.image.rawValue || kind == FileKind.video.rawValue || kind == FileKind.scan.rawValue }
}
