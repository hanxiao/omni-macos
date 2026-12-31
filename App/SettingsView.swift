import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OmniKit

private enum SettingsTab: String, Hashable, CaseIterable {
    case general, files, capture, models, performance, storage, macs, serving

    /// The name under the tab's icon, which is the window's title while the tab is shown.
    var title: String {
        switch self {
        case .general: String(localized: "General", comment: "Settings tab: the app itself (language, search, history). One short word")
        case .files: String(localized: "Files", comment: "Settings tab: what is indexed (folders, Photos, file types, what to skip). One short word")
        case .capture: String(localized: "Capture", comment: "Settings tab, a noun: what Omni records (clipboard history, screenshots). One short word")
        case .models: String(localized: "Models", comment: "Settings tab: the AI models Omni runs. One short word")
        case .performance: String(localized: "Performance", comment: "Settings tab: speed, when to index, memory. One short word")
        case .storage: String(localized: "Storage", comment: "Settings tab: the index on disk, its size and place. One short word")
        case .macs: String(localized: "Linked Macs", comment: "Settings tab and sidebar heading: the other Macs this one searches. As short as the language allows")
        case .serving: String(localized: "Serving", comment: "Settings tab, a noun: Omni answering AI agents and other programs (MCP, HTTP, command line). One short word")
        }
    }

    var symbol: String {
        switch self {
        case .general: "gearshape"
        case .files: "folder"
        case .capture: "camera.viewfinder"
        case .models: "cpu"
        case .performance: "speedometer"
        case .storage: "externaldrive"
        case .macs: "point.3.connected.trianglepath.dotted"
        case .serving: "network"
        }
    }

    var label: some View { Label(title, systemImage: symbol) }
}

struct SettingsView: View {
    // Selection is BOUND, not left to the TabView, purely so the live memory sampler can be gated
    // on "Performance is the visible tab". A SwiftUI TabView keeps a pane alive once it has been
    // visited, so .onAppear/.task alone would keep sampling forever after one visit.
    // `-omni.openSettings <tab>`: a test seam in the launch arguments' domain (ContentView opens
    // the window), so a screenshot of a pane needs no keystrokes sent to the app.
    @State private var tab: SettingsTab = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.openSettings"]
        .flatMap { ($0 as? String).flatMap(SettingsTab.init(rawValue:)) } ?? .general

    /// AS WIDE AS ITS TABS NEED, AND NEVER UNDER 540. Eight names fit 540 points in English and in Chinese; in Spanish
    /// ("Almacenamiento", "Mac enlazados") and in German the strip folded the last two into a ">>" menu, where nobody
    /// looks for Linked Macs. The strip is its names at the toolbar's label size plus what AppKit puts round each
    /// (17 points, no tab under 46, 16 at each end: the English strip measured, 535 of its 540), so the window is as
    /// wide as that in whatever language it runs. ui.md, "Eight languages".
    static let width: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.smallSystemFontSize)
        let strip = SettingsTab.allCases.reduce(CGFloat(32)) { sum, tab in
            sum + max(46, ceil((tab.title as NSString).size(withAttributes: [.font: font]).width) + 17)
        }
        return max(540, strip)
    }()

    var body: some View {
        TabView(selection: $tab) {
            // BY WHAT SOMEONE COMES FOR (Han, 2026-12-30): the app itself, what is indexed, what is recorded, the models,
            // then the machine's side (speed, disk), then the other Macs and the agents.
            GeneralTab().tabItem { SettingsTab.general.label }
                .tag(SettingsTab.general)
            FilesTab().tabItem { SettingsTab.files.label }
                .tag(SettingsTab.files)
            CaptureTab().tabItem { SettingsTab.capture.label }
                .tag(SettingsTab.capture)
            ModelsTab().tabItem { SettingsTab.models.label }
                .tag(SettingsTab.models)
            PerformanceTab(isVisible: tab == .performance).tabItem { SettingsTab.performance.label }
                .tag(SettingsTab.performance)
            StorageTab().tabItem { SettingsTab.storage.label }
                .tag(SettingsTab.storage)
            LinkedMacsTab(isVisible: tab == .macs).tabItem { SettingsTab.macs.label }
                .tag(SettingsTab.macs)
            ServingTab().tabItem { SettingsTab.serving.label }
                .tag(SettingsTab.serving)
        }
        // Size to the selected tab rather than forcing one height across five differently sized
        // panes (the Storage tab can show an out-of-date banner plus a Model section). Keeps the
        // first section header clear of the tab strip and removes dead space on short tabs.
        // NEVER TALLER THAN THE SCREEN (#30): Performance is ~1,150 pt and a 13-inch MacBook shows
        // ~900; past the screen's usable height a pane scrolls inside the window, as in System
        // Settings.
        .frame(width: Self.width)
        .frame(maxHeight: Self.maxHeight)
        .fixedSize(horizontal: false, vertical: true)
        .background(KeepOnScreen())
        // ONE TYPE SYSTEM FOR EVERY PANE, so a new row does not invent a sixth style:
        //   row text (labels, values)            body; values .secondary
        //   detail line under a row, legends     .caption, .secondary (red/orange only for errors)
        //   section footer                       .caption, .secondary
        //   code (curl, config, ignore rules,    .callout monospaced; the serving log, dense
        //     server address)                     text, is small monospaced. Paths are NOT code
        // No weight changes and no caption2. Digits are tabular everywhere, set once here, so
        // counts and sizes that tick while indexing do not jitter.
        .monospacedDigit()
        .onReceive(NotificationCenter.default.publisher(for: .omniPerfSettingsTab)) { note in
            if let raw = note.object as? String, let t = SettingsTab(rawValue: raw) { tab = t }
        }
    }

    /// The tallest a pane may be: the main screen's usable height less the window's title bar and
    /// tab strip and a margin. `-omni.settingsScreenHeight <pt>` (launch arguments only) stands in
    /// for a smaller screen, for a screenshot of what a MacBook shows.
    static var maxHeight: CGFloat {
        let screen = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.settingsScreenHeight"]
            .flatMap { ($0 as? String).flatMap(Double.init) }.map { CGFloat($0) }
            ?? NSScreen.main?.visibleFrame.height ?? 900
        return max(400, screen - 140)
    }
}

/// THE WINDOW STAYS ON THE SCREEN when a taller pane grows it. A pane's resize keeps the window's
/// top edge, so Performance, chosen in the window as it first opens on Files, reached 147 pt below
/// the bottom of a 1,080 pt screen: its Benchmark section was off screen and no scroll could reach
/// it (review 2026-11-02). The height is capped already (#30); this moves the window up by what
/// went past the usable bottom. A move by the user is not a resize and is left alone.
private struct KeepOnScreen: NSViewRepresentable {
    func makeNSView(context: Context) -> NSView { Watcher() }
    func updateNSView(_ nsView: NSView, context: Context) {}

    final class Watcher: NSView {
        nonisolated(unsafe) private var observer: NSObjectProtocol?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let observer { NotificationCenter.default.removeObserver(observer) }
            observer = nil
            guard let window else { return }
            observer = NotificationCenter.default.addObserver(forName: NSWindow.didResizeNotification,
                                                              object: window, queue: .main) { [weak self] _ in
                // After the resize, not inside it.
                DispatchQueue.main.async { MainActor.assumeIsolated { self?.fit() } }
            }
        }

        private func fit() {
            guard let w = window, let usable = w.screen?.visibleFrame else { return }
            var f = w.frame
            guard f.minY < usable.minY else { return }
            f.origin.y = min(usable.minY, usable.maxY - f.height)
            w.setFrame(f, display: true, animate: true)
        }

        deinit { if let observer { NotificationCenter.default.removeObserver(observer) } }
    }
}

/// "about 12 min", for an IndexCosts estimate. Coarse on purpose: to the minute under ten, to five
/// under an hour, to ten past it - the estimate moves a little with every file, and a figure that
/// ticks back and forth reads as a broken clock.
enum TimeLeft {
    /// The estimate as the system writes a duration ("12 min"), nil under a minute, or "" for no estimate.
    private static func duration(_ seconds: Double) -> String? {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        if seconds < 60 { return nil }
        let m = seconds / 60
        let step = m < 10 ? 1.0 : m < 60 ? 5.0 : 10.0
        let rounded = Int((m / step).rounded() * step)
        let d = Duration.seconds(rounded * 60)
        return d.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
    }

    static func text(_ seconds: Double) -> String {
        guard let d = duration(seconds) else {
            return String(localized: "less than a minute", comment: "Time left for indexing, after a count: \"12 of 40 \u{00B7} less than a minute\"")
        }
        return d.isEmpty ? "" : String(localized: "about \(d)", comment: "Time left for indexing, after a count: \"12 of 40 \u{00B7} about 5 min\". %@ is a duration the system wrote (\"5 min\", \"1 hr, 20 min\")")
    }

    /// The same with "left", as one sentence: a language puts the word where it belongs.
    static func left(_ seconds: Double) -> String {
        guard let d = duration(seconds) else {
            return String(localized: "less than a minute left", comment: "Time left, beside a progress bar in Settings")
        }
        return d.isEmpty ? "" : String(localized: "about \(d) left", comment: "Time left, beside a progress bar in Settings. %@ is a duration the system wrote (\"5 min\", \"1 hr, 20 min\")")
    }
}

/// Live indexing status and the manual Index / Pause / Update control. It sits at the top of
/// Storage > Index, next to the file and chunk counts it is changing - one place to see what the
/// index holds and whether it is still growing.
private struct IndexStatusRow: View {
    @Environment(AppModel.self) private var model: AppModel

    /// Files still to embed before a background pass is worth drawing progress for.
    private static let worthWatching = 50

    private var overall: Double {
        if let t = model.progress.timeDone { return t }   // the bar and the time left agree
        let rs = model.progress.perRoot.values
        let total = rs.reduce(0) { $0 + $1.total }
        guard total > 0 else { return 0 }
        return Double(rs.reduce(0) { $0 + $1.done }) / Double(total)
    }

    /// Aggregate done/total across the roots being indexed (a full pass or one or more folder-adds).
    private var activeCounts: (done: Int, total: Int) {
        let rs = model.progress.perRoot.values
        return (rs.reduce(0) { $0 + $1.done }, rs.reduce(0) { $0 + $1.total })
    }

    /// The rates as separate pieces, so the caller joins them with the SAME separator as every
    /// other piece on the line. Returned joined by an "and" before, which made the last separator
    /// the odd one out.
    ///
    /// THREE DIGITS IS ONE TOO MANY on a line that also carries three counts, and the decimal is
    /// the one that earns its place least: the difference between 21.8k and 22k tokens a second is
    /// not something anybody acts on, while the width it costs is. So a value that already has two
    /// digits in front of the point drops the point.
    private static func rate(_ v: Double) -> String {
        Amount.number(v, digits: v >= 10 ? 0 : 1)
    }
    private var rateParts: [String] {
        guard model.tokensPerSec > 0 else { return [] }
        let tok = model.tokensPerSec >= 1000
            ? "\(Self.rate(model.tokensPerSec / 1000))k"
            : Amount.number(model.tokensPerSec, digits: 0)
        var out: [String] = []
        if model.filesPerSec > 0 {
            out.append(String(localized: "\(Self.rate(model.filesPerSec)) file/s", comment: "Indexing speed in Settings > Storage, short: files per second. %@ is the number (\"70\", \"3.5\")"))
        }
        out.append(String(localized: "\(tok) tok/s", comment: "Indexing speed in Settings > Storage, short: tokens per second. %@ is the number, shortened already (\"24k\", \"850\")"))
        return out
    }

    /// "922 added \u{00B7} 2,453,451 synced \u{00B7} 3,538 skipped \u{00B7} 70 file/s \u{00B7} 24k tok/s".
    ///
    /// Each count goes in as the Int itself: `String(localized:)` groups its digits for the locale,
    /// as SwiftUI's `Text("\(anInt)")` does and a plain String does not (2,453,451, not 2453451).
    private var progressCounts: String {
        var parts = [String(localized: "\(model.progress.embedded) added", comment: "Indexing progress in Settings > Storage, one of several counts on a line: files added to the index in this pass")]
        if model.progress.unchanged > 0 {
            parts.append(String(localized: "\(model.progress.unchanged) synced", comment: "Indexing progress, one of several counts on a line: files found unchanged, already in the index"))
        }
        if model.progress.skipped > 0 {
            parts.append(String(localized: "\(model.progress.skipped) skipped", comment: "Indexing progress, one of several counts on a line: files with nothing in them to index"))
        }
        if model.progress.failed > 0 {
            parts.append(String(localized: "\(model.progress.failed) failed", comment: "Indexing progress, one of several counts on a line: files that could not be read"))
        }
        parts.append(contentsOf: rateParts)
        return parts.joined(separator: " \u{00B7} ")
    }

    /// Work in progress on one line: what, how far, how long, and the way to stop it.
    private func working(_ title: String, value: Double?, left: Double?, pause: Bool = false) -> some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(title).fixedSize()
            Group { if let value { ProgressView(value: value) } else { ProgressView() } }.progressViewStyle(.linear)
            if let left { Text(TimeLeft.left(left)).foregroundStyle(.secondary).fixedSize() }
            if pause { Button("Pause") { model.userPauseIndexing() }.controlSize(.small) }
        }
    }
    /// The line under it: the numbers, and beside them what gives way first.
    private func detail(_ text: String, trailing: String) -> some View {
        HStack(spacing: 8) {
            Text(text).layoutPriority(1)
            Spacer(minLength: 0)
            Text(trailing).truncationMode(.middle)
        }
        .lineLimit(1).font(.caption).foregroundStyle(.secondary)
    }

    var body: some View {
        switch model.passGoesOn ? .indexing : model.indexState {
        case .indexing:
            VStack(alignment: .leading, spacing: 6) {
                // No file processed yet: an indeterminate bar, not a 0% one that looks frozen.
                working(model.isPreparing ? String(localized: "Preparing\u{2026}", comment: "Status beside the progress bar in Settings > Storage: the indexing pass is counting files, none read yet")
                                          : String(localized: "Indexing\u{2026}", comment: "Status beside the progress bar in Settings > Storage: files are being indexed now"),
                        value: model.isPreparing ? nil : overall,
                        left: model.isPreparing ? nil : model.indexTimeLeft, pause: true)
                if !model.isPreparing {
                    // ONE Text for the counts, not a stack of them: each piece carried its own leading
                    // "\u{00B7} ", which left every separator lopsided at caption size.
                    detail(progressCounts, trailing: (model.progress.currentPath as NSString).lastPathComponent)
                }
            }
        case .paused:
            if model.ocrRunActive, !model.userPaused {
                // Stood down for a transcription: it picks up when that ends, and Resume could do
                // nothing until then.
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text("Paused while transcribing")
                    Spacer()
                }
            } else if let hold = model.powerWaiting, !model.userPaused {
                // Held by power or the set hours, not by the user: it resumes on its own, so no Resume.
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text(hold.reason)
                    Spacer()
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle.fill").foregroundStyle(.orange)
                    Text("Paused")
                    Spacer()
                    Button("Resume") { model.resumeIndexing() }.controlSize(.small)
                }
            }
        case .idle:
            // A background reconcile of a handful of files is done before it can be read, and this
            // block appearing and vanishing under the pointer is the one thing a settings pane must
            // not do. Only a backlog worth watching gets a bar; everything smaller finishes behind
            // the "Up to date" row it would have replaced.
            if !model.activeRoots.isEmpty, activeCounts.total - activeCounts.done > Self.worthWatching {
                // A newly added folder (or a background reconcile) is embedding right now.
                // It tracks per-root totals just like a full pass, so show the same progress.
                VStack(alignment: .leading, spacing: 6) {
                    working(String(localized: "Updating\u{2026}", comment: "Status beside the progress bar in Settings > Storage: the index is catching up with new or changed files"),
                            value: activeCounts.total > 0 ? overall : nil, left: model.indexTimeLeft)
                    if activeCounts.total > 0 {
                        detail(String(localized: "\(activeCounts.done) of \(activeCounts.total) files", comment: "Under the Updating bar in Settings > Storage: files done, of files in all (always more than 50)"),
                               trailing: rateParts.joined(separator: " \u{00B7} "))
                    }
                }
            } else if model.reconcileShowsProgress {
                // A watcher reconcile (a drag-in, a big copy) has no total until it has crawled,
                // so no bar - but it is work, and "Up to date" with a live Update button that
                // would cancel it was wrong.
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Updating\u{2026}")
                    Spacer()
                    if !rateParts.isEmpty {
                        Text(rateParts.joined(separator: " \u{00B7} "))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    Button("Pause") { model.userPauseIndexing() }.controlSize(.small)
                }
            } else if let hold = model.powerWaiting {
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text(hold.reason)
                    Spacer()
                }
            } else if model.ocrRunActive {
                // Already true and previously invisible: a transcription stands indexing down for
                // its duration, so "Up to date" with a live Index button would be a lie.
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text("Paused while transcribing")
                    Spacer()
                }
            } else if model.neuralEngineBuilding {
                // Neural Engine mode does not index on the GPU: indexing waits for the programs.
                HStack(spacing: 8) {
                    Image(systemName: "pause.circle").foregroundStyle(.secondary)
                    Text("Waiting for the Neural Engine (ANE)")
                    Spacer()
                }
            } else {
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill").foregroundStyle(.green)
                    // No count here: the Indexed files row sits directly below.
                    Text(model.indexedFiles == 0 ? "Nothing indexed yet" : "Up to date")
                    Spacer()
                    Button(model.indexedFiles == 0 ? Verb.index : String(localized: "Update", comment: "Settings > Files, button beside the folders: bring the index up to date with the files (a verb; not an update of the app)")) { model.resumeIndexing() }
                        .controlSize(.small).disabled(!model.canIndex)
                }
            }
        }
    }
}

/// What Omni indexes: the folders and albums, which file types, and the rules that leave a file out. One pane for "why is
/// this file in the index, or not": the rules were a tab of their own (Content) until 2026-12-30.
private struct FilesTab: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        Form {
            Section("Folders") {
                ForEach(model.roots, id: \.self) { url in
                    HStack {
                        Image(systemName: SpecialFolder.symbol(for: url)).foregroundStyle(.secondary).frame(width: 18)
                        Text(SpecialFolder.name(for: url)).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        FolderStatus(url: url)
                    }
                }
            }

            if !model.photoSources.isEmpty {
                Section("Photos") {
                    ForEach(model.photoSources) { source in
                        HStack {
                            Image(systemName: source.isAll ? "photo.on.rectangle.angled" : "rectangle.stack")
                                .foregroundStyle(.secondary)
                            Text(source.shownTitle).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            PhotoSourceStatus(source: source)
                        }
                    }
                }
            }

            Section {
                ForEach(model.kindOrder, id: \.self) { kind in
                    orderRow(kind)
                        .draggable(kind.rawValue)
                        .dropDestination(for: String.self) { items, _ in
                            guard let raw = items.first, let dragged = FileKind(rawValue: raw) else { return false }
                            model.moveKind(dragged, before: kind)
                            return true
                        }
                }
            } header: {
                Text("File types")
            }

            // THREE POLICIES, NOT TWO (issue #29). Download and index fills the disk with every
            // file the user chose to keep in the cloud; the middle one reads each through, indexes
            // it, and hands the download straight back, so what the user kept local or in the
            // cloud is exactly as they left it. Evict is set before skip, so the pass that turning
            // skip off starts already knows to hand files back.
            Section("iCloud") {
                Picker("Files not downloaded", selection: Binding(
                    get: { model.skipDatalessFiles ? 0 : (model.evictDownloadedFiles ? 1 : 2) },
                    set: { model.evictDownloadedFiles = $0 == 1; model.skipDatalessFiles = $0 == 0 })) {
                    Text("Skip").tag(0)
                    Text("Index, then remove download").tag(1)
                    Text("Download and index").tag(2)
                }
            }

            SkipRules()
            IgnoreRules()
        }
        .formStyle(.grouped)
        // The kind on/off toggles live in THIS tab (orderRow). A confirmationDialog only presents
        // while its host view is on screen, so the disable-confirmation must be attached HERE, next
        // to the toggles - when it lived on the Content tab, disabling a kind-with-files from the
        // Files tab set pendingDisable but the dialog never showed, so applyKind was never called
        // and the toggle silently did nothing.
        .confirmationDialog(
            model.pendingDisable.map {
                String(localized: "Stop indexing \($0.kind.nameInSentence)?", comment: "Title of the dialog when a file type with indexed files is switched off in Settings > Files. %@ is the kind inside a sentence (\"images\", \"audio\")")
            } ?? "",
            isPresented: Binding(get: { model.pendingDisable != nil }, set: { if !$0 { model.pendingDisable = nil } }),
            presenting: model.pendingDisable
        ) { pd in
            Button("Remove \(pd.count) from Index", role: .destructive) { model.applyKind(pd.kind, on: false, purge: true) }
            Button("Keep in Index") { model.applyKind(pd.kind, on: false, purge: false) }
            Button("Cancel", role: .cancel) { model.pendingDisable = nil }
        } message: { pd in
            Text(Self.alreadyIndexed(pd.count, pd.kind))
        }
    }

    /// "12 image files are already indexed.": a sentence for each kind, since no language builds it from the kind's name.
    private static func alreadyIndexed(_ n: Int, _ kind: FileKind) -> String {
        switch kind {
        case .image: return String(localized: "\(n) image files are already indexed.", comment: "Plural. One: \"1 image file is already indexed.\". Message under \"Stop indexing images?\" in Settings > Files")
        case .video: return String(localized: "\(n) video files are already indexed.", comment: "Plural. One: \"1 video file is already indexed.\". Message under \"Stop indexing videos?\" in Settings > Files")
        case .audio: return String(localized: "\(n) audio files are already indexed.", comment: "Plural. One: \"1 audio file is already indexed.\". Message under \"Stop indexing audio?\" in Settings > Files")
        case .text: return String(localized: "\(n) text files are already indexed.", comment: "Plural. One: \"1 text file is already indexed.\". Message under \"Stop indexing text?\" in Settings > Files")
        case .scan: return String(localized: "\(n) scan files are already indexed.", comment: "Plural. One: \"1 scan file is already indexed.\". Message under \"Stop indexing scans?\" in Settings > Files (scans: scanned pages)")
        }
    }

    @ViewBuilder private func orderRow(_ k: FileKind) -> some View {
        // While a disable is awaiting the purge/keep dialog the kind is still in enabledKinds, so reflect
        // the pending-off state so the switch doesn't snap back to ON under the dialog.
        let on = model.kindEnabled(k) && model.pendingDisable?.kind != k
        HStack(spacing: 8) {
            // No drag grip. The whole row is the drag source (`.draggable` below), and a standing
            // `line.3.horizontal` handle is an iOS edit-mode idiom - macOS reorders rows by
            // dragging them, with nothing drawn. The footer says so.
            KindLabel(kind: k)
            Spacer()
            // Titled, then hidden: `Toggle("")` leaves VoiceOver reading an unnamed switch. And no
            // `.controlSize(.mini)` - every other switch in Settings is the default size, and two
            // switch sizes in one window is the kind of thing you see without being able to name it.
            Toggle(k.title, isOn: Binding(get: { on }, set: { v in Task { await model.toggleKind(k, on: v) } }))
                .labelsHidden().toggleStyle(.switch)
        }
        .opacity(on ? 1 : 0.55)
    }
}

/// What Omni records by itself: the clipboard and the screen. With the files until 2026-12-30; neither is one, and each
/// asks macOS for a permission of its own. No clip count or Clear here: Clear is on the sidebar row's context menu, next
/// to the clips it deletes, and the screenshots' is on theirs.
private struct CaptureTab: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        Form {
            Section("Clipboard") {
                Toggle("Save clipboard history", isOn: Binding(get: { model.clipboardEnabled },
                                                              set: { model.setClipboardEnabled($0) }))
                if model.clipboardEnabled, ClipboardMonitor.accessDenied {
                    LabeledContent("Pasting from other apps is denied") {
                        Button("Open Privacy Settings") {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Pasteboard") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                        .controlSize(.small)
                    }
                    .foregroundStyle(.secondary)
                }
                Picker("Keep content for", selection: Binding(get: { model.clipboardRetentionDays },
                                                           set: { model.clipboardRetentionDays = $0 })) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("Forever").tag(0)
                }
            }

            Section("Screenshots") {
                Toggle("Record screenshots", isOn: Binding(get: { model.screenshotsEnabled },
                                                           set: { model.setScreenshotsEnabled($0) }))
                .onAppear { model.refreshScreenshotsDiskUse() }
                if model.screenshotsEnabled, model.screenshotsAccess == false {
                    LabeledContent("Screen recording is denied") {
                        Button("Open Privacy Settings") { AppModel.openScreenRecordingSettings() }
                            .controlSize(.small)
                    }
                    .foregroundStyle(.secondary)
                } else if model.screenshotsEnabled, let failure = model.screenshotsFailure {
                    LabeledContent("Not recording") {
                        Text(failure).lineLimit(1).help(failure)
                    }
                    .foregroundStyle(.secondary)
                }
                Picker("Keep screenshots for", selection: Binding(get: { model.screenshotsRetentionDays },
                                                                  set: { model.screenshotsRetentionDays = $0 })) {
                    Text("7 days").tag(7)
                    Text("30 days").tag(30)
                    Text("90 days").tag(90)
                    Text("Forever").tag(0)
                }
                if let bytes = model.screenshotsDiskBytes {
                    LabeledContent("Space used", value: ByteSize.file(Int64(bytes)))   // the value form: see "Format" in Storage
                }
                LabeledContent("Excluded apps") {
                    Button("Add App\u{2026}") { addExcludedApps() }.controlSize(.small)
                }
                ForEach(model.screenshotsExcludedApps, id: \.self) { id in
                    ExcludedAppRow(bundleID: id) {
                        model.screenshotsExcludedApps.removeAll { $0 == id }
                    }
                }
            }
        }
        .formStyle(.grouped)
    }

    private func addExcludedApps() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = String(localized: "Add", comment: "Button of the file dialog that picks the apps to leave out of screenshots (a verb)")
        if panel.runModal() == .OK { panel.urls.forEach(model.excludeFromScreenshots) }
    }
}

/// A folder's trailing status in Settings > Files. ITS OWN VIEW BECAUSE IT READS `progress`, which
/// is written up to 12.5 times a second while indexing: read in the pane's body it ran the whole
/// pane again at that rate, every row and every excluded app's Launch Services lookup with it.
/// Here it runs this one line.
private struct FolderStatus: View {
    @Environment(AppModel.self) private var model: AppModel
    let url: URL

    var body: some View {
        let rp = model.progress.perRoot[url.path]
        if let rp, rp.total > 0, rp.done < rp.total,
           model.isIndexing || model.activeRoots.contains(url.path) {
            Text(rp.secondsLeft.map {
                String(localized: "\(rp.done) of \(rp.total) \u{00B7} \(TimeLeft.text($0))", comment: "A folder's indexing progress in Settings > Files: files done, of files in all, then the time left, translated by itself (\"about 5 min\", \"less than a minute\")")
            } ?? String(localized: "\(rp.done) of \(rp.total)", comment: "Indexing progress of a folder or an album in Settings > Files: done, of all"))
                .foregroundStyle(.secondary)
        } else if model.isPaused, model.activeRoots.contains(url.path) || model.isFolderQueued(url) {
            // Nothing is counting or coming up, so nothing spins.
            Text("Paused").foregroundStyle(.secondary)
        } else if (model.activeRoots.contains(url.path) || model.isFolderQueued(url)
                    || (model.isIndexing && (rp?.total ?? 0) == 0))
                    && !((rp?.total ?? 0) > 0 && (rp?.done ?? 0) >= (rp?.total ?? 0)) {
            // Counting, or waiting its turn behind another pass. There is no total
            // to show yet, and the stored count for a folder nothing has crawled is
            // a truthful "0 files" that reads as "this folder is empty".
            ProgressView().controlSize(.small)
                .help(model.isFolderQueued(url) ? "Waiting to be indexed" : "Counting files\u{2026}")
        } else if let c = model.folderFileCounts[url.path] {
            Text("\(c) files", comment: "Plural. One: \"1 file\". How many files of a folder are in the index, at the end of its row in Settings > Files").foregroundStyle(.secondary)
        }
    }
}

/// A Photos source's trailing status, apart for the same reason as `FolderStatus`.
private struct PhotoSourceStatus: View {
    @Environment(AppModel.self) private var model: AppModel
    let source: PhotoLibrary.Source

    var body: some View {
        let rp = model.progress.perRoot[source.key]
        if let rp, rp.total > 0, rp.done < rp.total,
           model.isIndexing || model.activeRoots.contains(source.key) {
            Text("\(rp.done) of \(rp.total)", comment: "Indexing progress of a folder or an album in Settings > Files: done, of all")
                .foregroundStyle(.secondary)
        } else if model.isPaused, model.activeRoots.contains(source.key) || model.isPhotoSourceQueued(source) {
            Text("Paused").foregroundStyle(.secondary)
        } else if (model.activeRoots.contains(source.key) || model.isPhotoSourceQueued(source))
                    && !((rp?.total ?? 0) > 0 && (rp?.done ?? 0) >= (rp?.total ?? 0)) {
            // Not a source that has finished while the rest of its batch goes on.
            ProgressView().controlSize(.small)
                .help(model.isPhotoSourceQueued(source) ? "Waiting to be indexed" : "Counting items\u{2026}")
        } else if let c = model.folderFileCounts[source.key] {
            Text("\(c) items", comment: "Plural. One: \"1 item\". How many photos and videos of a Photos album are in the index, at the end of its row in Settings > Files").foregroundStyle(.secondary)
        }
    }
}

/// An app left out of screenshots: its icon and name as the Finder shows them, or its bundle id
/// when it is no longer installed.
private struct ExcludedAppRow: View {
    let bundleID: String
    let remove: () -> Void

    /// An installed app's icon and name, found once: a Launch Services lookup, an icon and a
    /// display name are not for every pass of the pane's body. An app not installed is asked
    /// about again, so one installed meanwhile gains its name.
    @MainActor private static var known: [String: (icon: NSImage, name: String)] = [:]
    @MainActor private static func app(_ bundleID: String) -> (icon: NSImage, name: String)? {
        if let found = known[bundleID] { return found }
        // Omni itself by its own bundle: by id, Launch Services may name another copy of it.
        guard let url = bundleID == Bundle.main.bundleIdentifier
                ? Bundle.main.bundleURL : NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID) else { return nil }
        let found = (NSWorkspace.shared.icon(forFile: url.path), FileManager.default.displayName(atPath: url.path))
        known[bundleID] = found
        return found
    }

    var body: some View {
        let app = Self.app(bundleID)
        HStack(spacing: 8) {
            if let app {
                Image(nsImage: app.icon).resizable().frame(width: 20, height: 20)
            } else {
                Image(systemName: "app.dashed").frame(width: 20, height: 20).foregroundStyle(.secondary)
            }
            Text(app?.name ?? bundleID)
            Spacer()
            // `trash`, as every action that takes an entry off a list draws (ui.md, "One action,
            // one icon").
            Button(action: remove) { Image(systemName: "trash") }
                .buttonStyle(.borderless)
                .help("Remove")
                .accessibilityLabel("Remove")
        }
    }
}

/// The sizes under which a file is left out, and how much of a long one is read. Rows of the Files pane.
private struct SkipRules: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        // "Skip small files" left the direction to the reader: is 300 the floor or the ceiling?
        // The header states it, so each row is just a modality and a number and no footer is
        // needed to explain which way it cuts.
        Section("Skip files smaller than") {
            MinimumField(kind: .image, unit: MinimumField.pixels,
                         value: Binding(get: { Double(model.minImageDimension) },
                                        set: { model.minImageDimension = Int($0.rounded()) }))
            MinimumField(kind: .audio, unit: MinimumField.seconds, decimals: 1,
                         value: Binding(get: { model.minAudioSeconds }, set: { model.minAudioSeconds = $0 }))
            MinimumField(kind: .video, unit: MinimumField.seconds, decimals: 1,
                         value: Binding(get: { model.minVideoSeconds }, set: { model.minVideoSeconds = $0 }))
            MinimumField(kind: .text, unit: MinimumField.characters,
                         value: Binding(get: { Double(model.minTextChars) },
                                        set: { model.minTextChars = Int($0.rounded()) }))
        }

        // A PICKER OF THE TWO LENGTHS, not a switch with a paragraph under it saying what off
        // cuts and where: the values say it.
        Section("Long files") {
            Picker("Logs and data files", selection: Binding(get: { model.readLongDataFiles },
                                                             set: { model.readLongDataFiles = $0 })) {
                Text("First 2 MB").tag(false)
                Text("Whole file").tag(true)
            }
        }
    }
}

/// The ignore rules and the folders that have their own. Sections of the Files pane, with the editor's state: the draft
/// follows its row, not the form, since the form holds every other group of the pane as well.
private struct IgnoreRules: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var draft = ""
    @State private var loaded = false
    /// The applied rules `draft` was last in step with. This pane stays alive once visited, across
    /// the window closing, and a menu's Remove from Omni or Ignore Folder rewrites the rules behind it.
    @State private var basedOn = ""
    @State private var showSamples = false
    @State private var previewTask: Task<Void, Never>?

    private var dirty: Bool { model.ignoreTextIsDirty(draft) }

    var body: some View {
        Section {
            // ONE ROW, not two. A second row makes the Form draw a separator straight across
            // the section, between the editor and the controls that act on it - a rule with
            // nothing on either side of it worth separating.
            VStack(alignment: .leading, spacing: 8) {
                IgnoreEditor(text: $draft)
                    .frame(minHeight: 180)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(.separator))
                previewBar
            }
            .onAppear {
                if !loaded { draft = model.ignoreText; basedOn = draft; loaded = true } else { followAppliedRules() }
            }
            .onChange(of: draft) { _, newValue in schedulePreview(newValue) }
            .onChange(of: model.ignoreText) { _, _ in followAppliedRules() }
        } header: {
            Text("Ignore rules")
        }

        // The folders' own files, which the rules above do not show. Edited where they live.
        if !model.folderPolicies.isEmpty {
            Section {
                ForEach(model.folderPolicies.keys.sorted(), id: \.self) { dir in
                    FolderPolicyRow(dir: dir, rules: FolderPolicyRow.ruleCount(model.folderPolicies[dir] ?? ""))
                }
            } header: {
                Text(".omniignore files")
            }
        }
    }

    /// Bring the draft up to rules that changed behind it, keeping what was typed. Left alone, Apply
    /// wrote the old draft over the new rule and the folder a menu had just excluded was indexed again.
    private func followAppliedRules() {
        let now = model.ignoreText
        guard now != basedOn else { return }
        defer { basedOn = now }
        guard draft != basedOn else { draft = now; return }
        func lines(_ text: String) -> [String] { text.components(separatedBy: .newlines) }
        let before = Set(lines(basedOn)), after = Set(lines(now))
        var merged = lines(draft).filter { !before.contains($0) || after.contains($0) }
        merged += lines(now).filter { !before.contains($0) && !merged.contains($0) }
        draft = merged.joined(separator: "\n")
    }

    /// The published preview ONLY when it describes the text currently in the editor. The two are
    /// separate publishes: `draft` moves on every keystroke, the preview 350ms and a whole index
    /// scan later, and previewIgnore deliberately leaves the previous result up while it recomputes.
    /// Rendering it unconditionally meant the bar showed the OLD rule's numbers - and the old
    /// rule's danger banner, or no banner at all - while Apply stayed enabled the whole time, so a
    /// rule that prunes the entire index could be committed under the harmless numbers of the rule
    /// before it. Mismatched now falls through to the existing "Calculating..." branch.
    private var preview: AppModel.IgnorePreview? {
        guard let p = model.ignorePreview, p.forText == draft else { return nil }
        return p
    }

    /// Live preview of what the current ignore rules match: a danger warning plus the affected-file
    /// count, so the user sees the blast radius before saving.
    @ViewBuilder private var previewBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let d = preview?.danger {
                Label(d, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
            HStack(spacing: 12) {
                if let p = preview {
                    Text("\(p.kept.formatted()) kept")
                        .foregroundStyle(.secondary)
                    Text("\(p.removed.formatted()) removed")
                        .foregroundStyle(p.removed > 0 ? .orange : .secondary)
                    if !p.samples.isEmpty {
                        Button("Show Samples") { showSamples = true }
                            .buttonStyle(.link)
                            .popover(isPresented: $showSamples, arrowEdge: .bottom) { samplePopover(p.samples) }
                    }
                } else if dirty {
                    Text("Calculating\u{2026}").foregroundStyle(.secondary)
                } else {
                    Text("Rules applied").foregroundStyle(.secondary)
                }
                Spacer()
                Button("Import\u{2026}") { importIgnoreFile() }
                if model.ignoreHasBackup {
                    Button("Revert") {
                        model.revertIgnore()
                        draft = model.ignoreText
                        basedOn = draft
                    }
                }
                Button("Apply") {
                    previewTask?.cancel()
                    followAppliedRules()
                    basedOn = draft
                    model.applyIgnoreText(draft)
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                // isPaperRunning: applying rules deletes rows and VACUUMs the user's store from a
                // detached task, which is a write to that store while the suite holds process-wide
                // levers (vacuumSmallCache among them) - and it competes with every measurement.
                // The draft is kept, so Apply works the moment the run ends.
                .disabled(!dirty || model.isPaperRunning)
            }
        }
    }

    @ViewBuilder private func samplePopover(_ samples: [String]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Files this removes (sample)")
                .font(.caption).foregroundStyle(.secondary)
            ForEach(samples, id: \.self) { path in
                Text((path as NSString).abbreviatingWithTildeInPath)
                    .font(.caption)
                    .lineLimit(1).truncationMode(.middle)
            }
        }
        .padding(12)
        .frame(width: 360, alignment: .leading)
    }

    /// Load an ignore file from disk into the editor draft (Apply still commits it).
    private func importIgnoreFile() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = false
        panel.prompt = String(localized: "Import", comment: "Button of the file dialog that loads an ignore file into the rules editor in Settings > Files (a verb)")
        if panel.runModal() == .OK, let url = panel.url, let text = try? String(contentsOf: url, encoding: .utf8) {
            draft = text
        }
    }

    /// Debounce the dry-run so we don't query the index on every keystroke.
    private func schedulePreview(_ text: String) {
        previewTask?.cancel()
        previewTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(350))
            guard !Task.isCancelled else { return }
            model.previewIgnore(text)
        }
    }
}

/// Plain-text editor (NSTextView) for the .omniignore: monospaced, with every smart substitution
/// disabled so glob patterns are typed literally (no curly quotes, em-dashes, or autocorrect).
private struct IgnoreEditor: NSViewRepresentable {
    @Binding var text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        scroll.borderType = .noBorder
        scroll.hasVerticalScroller = true
        scroll.drawsBackground = false
        guard let tv = scroll.documentView as? NSTextView else { return scroll }
        tv.delegate = context.coordinator
        tv.font = .monospacedSystemFont(ofSize: 12, weight: .regular)
        tv.isRichText = false
        tv.isAutomaticQuoteSubstitutionEnabled = false
        tv.isAutomaticDashSubstitutionEnabled = false
        tv.isAutomaticTextReplacementEnabled = false
        tv.isAutomaticSpellingCorrectionEnabled = false
        tv.isContinuousSpellCheckingEnabled = false
        tv.isGrammarCheckingEnabled = false
        tv.allowsUndo = true
        tv.textContainerInset = NSSize(width: 6, height: 8)
        tv.drawsBackground = false
        // One rule, one line: a long one scrolls sideways, as in the serving log.
        tv.isHorizontallyResizable = true
        tv.textContainer?.widthTracksTextView = false
        tv.textContainer?.containerSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        tv.string = text
        return scroll
    }

    func updateNSView(_ nsView: NSScrollView, context: Context) {
        guard let tv = nsView.documentView as? NSTextView, tv.string != text else { return }
        tv.string = text
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    final class Coordinator: NSObject, NSTextViewDelegate {
        let parent: IgnoreEditor
        init(_ parent: IgnoreEditor) { self.parent = parent }
        func textDidChange(_ notification: Notification) {
            guard let tv = notification.object as? NSTextView else { return }
            parent.text = tv.string
        }
    }
}

private struct PerformanceTab: View {
    /// True only while THIS is the selected Settings tab - the live memory sampler's on switch.
    var isVisible: Bool
    @Environment(AppModel.self) private var model: AppModel
    /// Only for the hidden paper run: its sheet lives on the main window, which may be closed.
    @Environment(\.openWindow) private var openWindow
    /// The memory cap while the slider is being dragged. Committed once, on release: every step
    /// used to set the MLX limit and rewrite the performance settings, including steps far below
    /// what the loaded model occupies on the way to the value the user meant.
    @State private var memoryDraft: Double?
    @State private var memoryDragging = false
    /// The slider's top: the most headroom that keeps Omni within half of physical memory with the
    /// model and index it measured (AppModel.maxHeadroomGB). Half, not all: a 16 GB laptop could
    /// once be dragged to a 16 GB cap. Never below 0.5 so the control is a control.
    private var headroomCeiling: Double { max(0.5, model.maxHeadroomGB) }
    private static func gb(_ v: Double) -> String {
        Amount.gb(v, digits: v == v.rounded() ? 0 : 1)
    }
    /// The headroom beside its slider: "None", "4 GB", and " \u{00B7} default" after it while nobody has chosen.
    private static func headroomValue(_ shown: Double, isDefault: Bool) -> String {
        if shown == 0 {
            return isDefault
                ? String(localized: "None \u{00B7} default", comment: "Value beside the Indexing headroom slider in Settings > Performance: no extra memory, and that is the default")
                : String(localized: "None", comment: "Value beside the Indexing headroom slider in Settings > Performance: no extra memory for indexing")
        }
        return isDefault
            ? String(localized: "\(gb(shown)) \u{00B7} default", comment: "Value beside the Indexing headroom slider in Settings > Performance. %@ is an amount of memory (\"4 GB\"), which is the default")
            : gb(shown)
    }
    /// That value's width: the longest thing it says in this language, and 104 where that fits (English, as before).
    /// The Spanish for "1 GB, default" ended in an ellipsis at 104.
    private static func headroomValueWidth(ceiling: Double) -> CGFloat {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = [headroomValue(0, isDefault: true), headroomValue(ceiling, isDefault: true), headroomValue(max(0.5, ceiling - 0.5), isDefault: true)]
            .map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        return max(104, widest + 2)
    }
    /// A time of day for minutes after midnight, as a DatePicker binds it.
    private func hourBinding(_ key: ReferenceWritableKeyPath<PowerPolicy, Int>) -> Binding<Date> {
        Binding(get: {
            let m = model.power[keyPath: key]
            return Calendar.current.date(bySettingHour: m / 60, minute: m % 60, second: 0, of: Date()) ?? Date()
        }, set: { d in
            let c = Calendar.current.dateComponents([.hour, .minute], from: d)
            model.power[keyPath: key] = (c.hour ?? 0) * 60 + (c.minute ?? 0)
        })
    }
    var body: some View {
        Form {
            Section {
                Picker("Max image size", selection: Binding(get: { model.maxImageDimension }, set: { model.maxImageDimension = $0 })) {
                    Text("1024 px").tag(1024)
                    Text("1280 px").tag(1280)
                    Text("1568 px").tag(1568)
                    Text("2048 px").tag(2048)
                }
                Picker("Max frames per video", selection: Binding(get: { model.maxVideoFrames }, set: { model.maxVideoFrames = $0 })) {
                    Text(verbatim: "6").tag(6)
                    Text(verbatim: "16").tag(16)
                    Text(verbatim: "32").tag(32)
                }
                // "Max" stopped being true when the cutter became content-defined: the setting is
                // the TARGET a chunk lands near, and the hard ceiling is a little over twice it.
                // Under the old grid it was a literal maximum, which is why it was named that.
                Picker("Characters per chunk", selection: Binding(get: { model.maxTextChunkChars }, set: { model.maxTextChunkChars = $0 })) {
                    Text(verbatim: "1200").tag(1200)
                    Text(verbatim: "1800").tag(1800)
                    Text(verbatim: "2400").tag(2400)
                    Text(verbatim: "3600").tag(3600)
                }
            } header: {
                Text("Throughput")
            }
            Section {
                Toggle("Index on battery power", isOn: Binding(get: { model.power.indexOnBattery },
                                                               set: { model.power.indexOnBattery = $0 }))
                    .toggleStyle(.switch)
                Toggle("Index only at set hours", isOn: Binding(get: { model.power.hoursEnabled },
                                                                set: { model.power.hoursEnabled = $0 }))
                    .toggleStyle(.switch)
                if model.power.hoursEnabled {
                    HStack {
                        DatePicker("From", selection: hourBinding(\.hoursStart), displayedComponents: .hourAndMinute)
                        DatePicker("to", selection: hourBinding(\.hoursEnd), displayedComponents: .hourAndMinute)
                    }
                }
            } header: {
                Text("When to index")
            }
            Section {
                // What Omni is using first, then the room it may use on top of it.
                MemoryBreakdown(isVisible: isVisible)
                HStack(spacing: 10) {
                    Text("Indexing headroom").fixedSize()
                    Slider(value: Binding(
                        get: { min(memoryDraft ?? model.memoryHeadroomGB, headroomCeiling) },
                        set: { v in
                            // A drag holds the value until release; a keyboard or accessibility
                            // step has no release, so it applies at once. Half-GB steps.
                            let step = (v * 2).rounded() / 2
                            if memoryDragging { memoryDraft = step } else { model.memoryHeadroomGB = step }
                        }
                    ), in: 0 ... headroomCeiling, label: {
                        Text("Indexing headroom")
                    }, onEditingChanged: { editing in
                        memoryDragging = editing
                        if !editing, let v = memoryDraft {
                            memoryDraft = nil
                            if v != model.memoryHeadroomGB { model.memoryHeadroomGB = v }
                        }
                    })
                    .labelsHidden()
                    .help("None to \(Self.gb(headroomCeiling))")
                    // Locked while the paper run holds the cap. Settings is its own window, so this
                    // pane stays live behind the run's sheet: moving the slider would persist the
                    // new value and apply it, and the run's restore would then put the OLD cap back
                    // on MLX - leaving the effective cap and the one shown here disagreeing until
                    // relaunch. It also silently corrupts the run, which pins the cap as a class.
                    .disabled(model.isPaperRunning)
                    let shown = min(memoryDraft ?? model.memoryHeadroomGB, model.maxHeadroomGB)
                    let isDefault = memoryDraft == nil && model.memoryHeadroomChoiceGB == nil
                    // A width of its own: the slider under the pointer must not move with the digits.
                    Text(Self.headroomValue(shown, isDefault: isDefault))
                        .foregroundStyle(.secondary).lineLimit(1)
                        .frame(width: Self.headroomValueWidth(ceiling: headroomCeiling), alignment: .trailing)
                }
            } header: {
                Text("Memory")
            } footer: {
                // A state, when there is one. The paragraph on what headroom is went: the row is
                // named for what the memory is for, and the bar above it shows the rest.
                if model.memoryPressureActive {
                    Text("Indexing paused: memory is low").font(.caption).foregroundStyle(.secondary)
                }
            }
            // DEVELOPER MODE ONLY (Han, 2026-12-02): five clicks on the logo in About Omni. A job
            // that pins the Mac for a quarter of an hour is not a setting most people have.
            if model.developerMode {
                Section {
                    LabeledContent("Benchmark this Mac") {
                        HStack(spacing: 8) {
                            if let b = model.benchmarkBegun {
                                Text("\(b.done) of \(b.of) done").foregroundStyle(.secondary).monospacedDigit()
                                Button("Start Over") {
                                    openWindow(id: "main")
                                    Task { await model.runPaperBenchmark(fresh: true) }
                                }
                                .controlSize(.small)
                                .disabled(model.isPaperRunning || model.phase != .ready || model.neuralEngineBuilding)
                            } else {
                                Text(BenchmarkDuration.minutesLabel).foregroundStyle(.secondary)
                            }
                            if model.benchmarkBegun == nil, let r = model.lastPaperReport {
                                Button("Show Results") { model.activeSheet = .paperResult(r.result.runId) }
                                    .controlSize(.small)
                                    .disabled(model.isPaperRunning)
                            }
                            // Opens the main window FIRST: the progress sheet - and the only Cancel button
                            // the run has - is presented by ContentView, and the main window is closable
                            // while Settings stays open.
                            Button(model.benchmarkBegun == nil ? "Run Benchmark" : "Continue") {
                                openWindow(id: "main")
                                Task { await model.runPaperBenchmark() }
                            }
                            .controlSize(.small)
                            // Not during the one-time Neural Engine build: it would be measured too.
                            .disabled(model.isPaperRunning || model.phase != .ready || model.neuralEngineBuilding)
                        }
                    }
                    // OFF UNTIL TURNED ON, and nothing asks: the line under it is what the consent
                    // alert used to say, kept because it is what the switch sends and where.
                    Toggle(isOn: Binding(get: { model.shareProfilingResults }, set: { model.shareProfilingResults = $0 })) {
                        Text("Share results")
                        Text("Chip, memory, macOS version, running conditions and timings, to hanxiao.io/omni")
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("benchmark.share")
                } header: {
                    Text("Benchmark")
                }
                .task(id: model.phase) { await model.refreshBenchmarkState() }
            }
        }
        .formStyle(.grouped)
    }
}

/// Live breakdown of Omni's OWN memory - the same capacity-bar idiom System Settings > Storage
/// uses for a disk, scaled to this process instead of the machine. The whole bar is the app's
/// phys_footprint (what Activity Monitor shows for Omni), and the slices are measured parts of it,
/// so the question it answers is "where did Omni's memory go", never "how full is my Mac".
private struct MemoryBreakdown: View {
    /// Sampling runs ONLY while the Performance tab is the visible one. Not `.onAppear`: a
    /// SwiftUI TabView keeps a visited pane alive, so an appear-driven loop would keep ticking
    /// behind every other tab and after the window is closed. Nothing outside this pane - search,
    /// indexing, the main window - ever pays for the monitor.
    var isVisible: Bool
    @Environment(AppModel.self) private var model: AppModel
    @State private var sample = AppModel.MemorySample()

    /// Order matters: biggest and most stable first, catch-all last, so the bar doesn't reshuffle
    /// as values move. Grey for the remainder mirrors the free-space slice in System Settings.
    private var slices: [(name: String, color: Color, bytes: Int)] {
        // The folder map is NOT a slice here. It retains tens of MB - a sliver next to Model and
        // Index - so a fifth colour bought a legend row the eye cannot find in the bar. It stays in
        // `Other`, and `sample.viz` still carries the number for the OMNI_MEM_LOG trace.
        [(String(localized: "Model", comment: "Legend of the memory bar in Settings > Performance: the memory the embedding model takes"), .blue, sample.model),
         (String(localized: "Cache", comment: "Legend of the memory bar in Settings > Performance: memory kept for reuse while indexing"), .teal, sample.cache),
         (String(localized: "Index", comment: "Legend of the memory bar in Settings > Performance: the memory the search index takes (a noun)"), .purple, sample.index),
         (String(localized: "Other", comment: "Legend of the memory bar in Settings > Performance: everything else Omni holds"), Color(nsColor: .systemGray), sample.other)]
    }

    private func fmt(_ bytes: Int) -> String { ByteSize.memory(bytes) }

    /// The Index slice, itemised. Shown on demand rather than always: four slices answer "where did
    /// it go", and this answers the follow-up, which only some people have. The store names its own
    /// tables (VectorStore.SearchMemory) so nothing here is apportioned or guessed.
    @State private var showParts = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Omni is using")
                Spacer()
                Text(fmt(sample.total)).foregroundStyle(.secondary)
            }
            bar
            legend
            if !sample.parts.isEmpty {
                DisclosureGroup(isExpanded: $showParts) {
                    LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                        GridItem(.flexible(), alignment: .leading)], spacing: 4) {
                        ForEach(sample.parts, id: \.name) { p in
                            HStack(spacing: 5) {
                                Text(p.name)
                                Spacer(minLength: 4)
                                Text(fmt(p.bytes)).foregroundStyle(.secondary)
                            }
                        }
                    }
                    .font(.caption)
                    .padding(.top, 4)
                } label: {
                    Text("Index detail").font(.caption)
                }
            }
        }
        // Keyed on isVisible: SwiftUI cancels and restarts the task whenever it flips, so leaving
        // the tab stops the loop at the next await and re-entering starts a fresh one.
        .task(id: isVisible) {
            guard isVisible else { return }
            while !Task.isCancelled {
                sample = await model.sampleMemory()
                if omniMemLogEnabled {
                    FileHandle.standardError.write(Data("[mem-ui] tick\n".utf8))
                }
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    @ViewBuilder private var bar: some View {
        GeometryReader { geo in
            let total = max(1, sample.total)
            HStack(spacing: 0) {
                ForEach(Array(slices.enumerated()), id: \.offset) { i, s in
                    // The last slice takes whatever is left instead of its own rounded width, so
                    // four roundings can never leave a hairline gap at the trailing edge.
                    let w = i == slices.count - 1
                        ? nil
                        : (geo.size.width * CGFloat(s.bytes) / CGFloat(total)).rounded(.down)
                    Rectangle().fill(s.color)
                        .frame(width: w)
                        .frame(maxWidth: w == nil ? .infinity : nil)
                }
            }
        }
        .frame(height: 16)
        .background(Color(nsColor: .quaternaryLabelColor))
        .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
    }

    private var legend: some View {
        BreakdownLegend(items: slices.map { ($0.name, $0.color, fmt($0.bytes)) })
    }
}

/// What the colors of a breakdown's bar are: on one line where they fit, else in two columns.
private struct BreakdownLegend: View {
    let items: [(name: String, color: Color, size: String)]

    private func item(_ i: Int, spread: Bool) -> some View {
        HStack(spacing: 5) {
            Circle().fill(items[i].color).frame(width: 7, height: 7)
            Text(items[i].name)
            if spread { Spacer(minLength: 4) }
            Text(items[i].size).foregroundStyle(.secondary)
        }
    }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 0) {
                ForEach(items.indices, id: \.self) { i in
                    if i > 0 { Spacer(minLength: 10) }
                    item(i, spread: false).fixedSize()
                }
            }
            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 4) {
                ForEach(items.indices, id: \.self) { item($0, spread: true) }
            }
        }
        .font(.caption)
    }
}

/// What the index costs on disk, drawn the same way memory is - because the same mistake is
/// available in both places. "Size: 3.27 GB" reads as the whole index, and after the migration the
/// SQLite database is the SMALLEST of the three files that matter: the vectors are another 6.5 GB
/// sitting beside it. A bar makes the proportion obvious at a glance, and the legend says which
/// files would cost a reindex if lost and which the app simply rebuilds.
private struct DiskBreakdown: View {
    let entries: [VectorStore.DiskUse.Entry]

    /// Warm for the files that ARE the index, cool for everything derived from them. The split is
    /// the one fact a user needs here, so it is carried by hue rather than by a footnote.
    private func color(_ e: VectorStore.DiskUse.Entry) -> Color {
        switch e.name {
        case "Vectors":         return .orange
        case "Snippets":        return .pink
        case "Scan codes":      return .teal
        case "Filename index":  return .mint
        case "Image labels":    return .indigo
        default:                return .gray
        }
    }

    private func fmt(_ bytes: Int64) -> String { ByteSize.file(bytes) }

    /// The entry as the legend names it. The store's own names stay as they are: `color` and the store compare them.
    private func title(_ e: VectorStore.DiskUse.Entry) -> String {
        switch e.name {
        case "Vectors":         return String(localized: "Vectors", comment: "Legend of the index's size bar in Settings > Storage: the embedding vectors")
        case "Snippets":        return String(localized: "Snippets", comment: "Legend of the index's size bar in Settings > Storage: the text excerpts and file records")
        case "Scan codes":      return String(localized: "Scan codes", comment: "Legend of the index's size bar in Settings > Storage: the compact codes a search scans first (not scanned pages)")
        case "Filename index":  return String(localized: "Filename index", comment: "Legend of the index's size bar in Settings > Storage: what search by file name reads")
        case "Image labels":    return String(localized: "Image labels", comment: "Legend of the index's size bar in Settings > Storage: the vocabulary of image tags")
        default:                return e.name
        }
    }

    private var total: Int64 { max(1, entries.reduce(0) { $0 + $1.bytes }) }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Size")
                Spacer()
                Text(fmt(entries.reduce(0) { $0 + $1.bytes }))
                    .foregroundStyle(.secondary)
            }
            GeometryReader { geo in
                HStack(spacing: 0) {
                    ForEach(Array(entries.enumerated()), id: \.offset) { i, e in
                        // Last slice absorbs the rounding, so several roundings cannot leave a
                        // hairline gap at the trailing edge.
                        let w = i == entries.count - 1
                            ? nil
                            : (geo.size.width * CGFloat(e.bytes) / CGFloat(total)).rounded(.down)
                        Rectangle().fill(color(e))
                            .frame(width: w)
                            .frame(maxWidth: w == nil ? .infinity : nil)
                    }
                }
            }
            .frame(height: 16)
            .background(Color(nsColor: .quaternaryLabelColor))
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))

            BreakdownLegend(items: entries.map { (title($0), color($0), fmt($0.bytes)) })
        }
    }
}

/// A kind of file by its symbol and name, the same wherever Settings lists them. The symbol has a
/// column of its own: they are not as wide as each other, and the names started where each one ended.
private struct KindLabel: View {
    let kind: FileKind
    var body: some View {
        Label { Text(kind.title) } icon: { Image(systemName: kind.symbol).frame(width: 18) }
    }
}

/// A minimum, typed rather than chosen. These were dropdowns of four preset values, which is the
/// wrong control for a threshold: the right number depends on what someone keeps in their folders,
/// and 0 (index everything) has to be reachable in the same place as 300.
///
/// Just the field: a stepper next to it added a control for values nobody arrives at by nudging -
/// these are typed once and forgotten. The bound is one-sided, so the field clamps rather than
/// rejecting - a typed "-5" becomes 0, which is a real setting (index everything) instead of an
/// error nobody can act on.
///
/// AND IT HAS A CEILING, which nobody types on purpose: the field takes twenty digits, "1e30" and the
/// infinity sign, each a number, and the pixels and the characters are kept as an Int, which a number
/// past its range is a trap for. A billion skips every file there is, which is all that more could mean.
private struct MinimumField: View {
    let kind: FileKind
    let unit: String
    var decimals: Int = 0
    @Binding var value: Double

    static let pixels = String(localized: "px", comment: "Unit after a number field in Settings > Files, under \"Skip files smaller than\": pixels, short")
    static let seconds = String(localized: "sec", comment: "Unit after a number field in Settings > Files, under \"Skip files smaller than\": seconds, short")
    static let characters = String(localized: "chars", comment: "Unit after a number field in Settings > Files, under \"Skip files smaller than\": characters of text, short")
    /// The units' column: as wide as the longest of the three, and the 40 points the English ones were given at
    /// least. "Zeichen" took two lines in 40 points, "caracteres" three.
    static let unitWidth: CGFloat = {
        let font = NSFont.systemFont(ofSize: NSFont.systemFontSize)
        let widest = [pixels, seconds, characters].map { ceil(($0 as NSString).size(withAttributes: [.font: font]).width) }.max() ?? 0
        return max(40, widest + 2)
    }()

    static let most = 1e9
    /// What is kept of what was typed.
    static func kept(_ typed: Double) -> Double { typed.isNaN ? 0 : Swift.min(Swift.max(0, typed), most) }
    private var clamped: Binding<Double> {
        Binding(get: { Self.kept(value) }, set: { value = Self.kept($0) })
    }

    var body: some View {
        // Explicit HStack rather than LabeledContent: the label and the field are centred on each
        // other here, which a label column does not promise once the row holds a bordered control.
        HStack(alignment: .center, spacing: 6) {
            KindLabel(kind: kind)
            Spacer(minLength: 8)
            // BORDERED, AND THE STANDARD ROW HEIGHT. Both stock styles fail one of those: the
            // default draws no border (the number reads as static text, not something you can
            // type in) and .squareBorder/.roundedBorder are 45pt rows against the 37pt every
            // other row in Settings uses. A plain field in a drawn box is both.
            TextField("", value: clamped, format: .number.precision(.fractionLength(0 ... decimals)))
                .textFieldStyle(.plain)
                .multilineTextAlignment(.trailing)
                .padding(.horizontal, 6)
                .padding(.vertical, 1)
                .frame(width: 56)
                .background(RoundedRectangle(cornerRadius: 5).fill(Color(nsColor: .textBackgroundColor)))
                .overlay(RoundedRectangle(cornerRadius: 5).strokeBorder(Color(nsColor: .separatorColor)))
            // One width so the fields line up in a column ("px", "sec" and "chars" are different
            // lengths), and CENTRED in it - a leading-aligned unit sat hard against the box on one
            // row and adrift on the next. Vertical centring comes from the HStack, so the unit, the
            // number and the label all sit on one line.
            Text(unit).foregroundStyle(.secondary).lineLimit(1)
                .frame(width: Self.unitWidth, alignment: .center)
        }
    }
}

/// The language, how a search behaves, and what Omni remembers. The pane macOS apps open on: the language had no place
/// in any of the eight tabs before 2026-12-30, the two search switches sat under Performance, and History was a tab of
/// four rows.
private struct GeneralTab: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var confirmClear = false
    /// As the picker shows it: empty follows the system.
    @State private var language = AppLanguage.chosen ?? ""

    var body: some View {
        Form {
            // NO HEADER: one row, named by its own label. A language is read once, at launch, by AppKit and by every
            // formatter, so a change waits for a restart: the row under it says so and does it, with no alert.
            Section {
                Picker("Language", selection: $language) {
                    Text("System Default").tag("")
                    Divider()
                    ForEach(AppLanguage.codes, id: \.self) { Text(verbatim: AppLanguage.name($0)).tag($0) }
                }
                .onChange(of: language) { _, new in AppLanguage.choose(new.isEmpty ? nil : new) }
                .accessibilityIdentifier("settings.language")
                if AppLanguage.wouldRun(language.isEmpty ? nil : language) != AppLanguage.running {
                    LabeledContent("Takes effect when Omni restarts") {
                        Button("Restart Now") { Updater.relaunch() }
                            .controlSize(.small)
                            // Not under the benchmark: its run would end with the process.
                            .disabled(model.isPaperRunning)
                    }
                    .foregroundStyle(.secondary)
                }
            }

            Section {
                Toggle("Search as you type", isOn: Binding(
                    get: { model.instantSearchEnabled },
                    set: { model.instantSearchEnabled = $0 }
                ))
                .toggleStyle(.switch)
                // Byte-identical copies always collapse - that can only ever be right. This governs
                // the NEAR tier, which is a similarity judgement, so it stays switchable.
                Toggle("Stack near-identical results", isOn: Binding(
                    get: { model.groupNearDuplicates },
                    set: { model.groupNearDuplicates = $0 }
                ))
                .toggleStyle(.switch)
            } header: {
                Text("Search")
            }

            // What the sidebar shows of the index (Recents), then what Omni remembers of searches. No paragraphs
            // between them and no tooltip saying what a row is.
            Section("History") {
                Picker("Show recent items", selection: Binding(get: { model.recentsLimit },
                                                               set: { model.recentsLimit = $0 })) {
                    ForEach(AppModel.recentsLimits, id: \.self) { Text("\($0)").tag($0) }
                }
                Picker("Add searches to history", selection: Binding(get: { model.historyMode }, set: { model.historyMode = $0 })) {
                    ForEach(HistoryMode.allCases) { Text($0.title).tag($0) }
                }
                Toggle("Save serving history", isOn: Binding(get: { model.saveServingHistory },
                                                            set: { model.saveServingHistory = $0 }))
                Picker("Keep history for", selection: Binding(get: { model.historyRetentionDays }, set: { model.historyRetentionDays = $0 })) {
                    Text("3 days").tag(3)
                    Text("7 days").tag(7)
                    Text("14 days").tag(14)
                    Text("1 month").tag(31)
                    Text("Forever").tag(AppModel.keepHistoryForever)
                }
                // ONE ROW, and the button on the trailing edge. As two rows the Form drew a
                // separator between the count and the control that acts on it, and left the button
                // hanging on the leading edge - the only left-aligned button in Settings.
                HStack(spacing: 10) {
                    Text("Saved searches")
                    Spacer()
                    Text("\(model.recentHistoryCount) recent \u{00B7} \(model.bookmarkCount) bookmarked")
                        .foregroundStyle(.secondary)
                    Button("Clear\u{2026}", role: .destructive) { confirmClear = true }
                        .controlSize(.small)
                        .disabled(model.recentHistoryCount == 0)
                }
            }
        }
        .formStyle(.grouped)
        .onReceive(NotificationCenter.default.publisher(for: AppDelegate.dismissSheetsForQuit)) { _ in confirmClear = false }
        .confirmationDialog("Clear all recent searches?", isPresented: $confirmClear) {
            Button("Clear Search History", role: .destructive) { model.clearSearchHistory() }
            Button("Cancel", role: .cancel) {}
        }
    }
}

/// The index: what it holds, how large it is and where it is kept. The models were here too until 2026-12-30.
private struct StorageTab: View {
    @Environment(AppModel.self) private var model: AppModel
    var body: some View {
        Form {
            if model.indexObsolete {
                Section {
                    HStack(spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        Text(model.indexBuiltVariant.map {
                            String(localized: "Index made with \($0.title)", comment: "Warning at the top of Settings > Storage: the index belongs to another size of the model. %@ is that size's name (\"Nano\", \"Small\")")
                        } ?? String(localized: "Index made with an older version", comment: "Warning at the top of Settings > Storage: the index was made by an older version of Omni and is indexed again"))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        if let v = model.indexBuiltVariant {
                            // isPaperRunning: a variant switch tears the engine down and
                            // rebuilds it, and the paper run is holding that exact engine
                            // on a detached thread for up to 25 minutes.
                            Button("Switch to \(v.title)") { model.chooseModel(EmbeddingModel(v, .current)) }
                                .disabled(model.embeddingDownload.running || model.isPaperRunning)
                        }
                        Button("Reindex") { model.resumeIndexing() }
                            .disabled(model.isIndexing || !model.canIndex)
                    }
                    .controlSize(.small)
                }
            }
            Section("Index") {
                IndexStatusRow()
                LabeledContent("Indexed files", value: model.indexedFiles.formatted())
                LabeledContent("Indexed chunks", value: model.indexedChunks.formatted())
                // Only when there are some. A photo with no local copy produces no rows, no error
                // and no log line, which is indistinguishable from one that was never considered -
                // and that is why #17 went two releases without anyone being able to say how many
                // photos it was.
                if model.progress.photosNotLocal > 0 {
                    LabeledContent("Photos in iCloud only",
                                   value: model.progress.photosNotLocal.formatted())
                }
                if model.diskUse.isEmpty {
                    LabeledContent("Size", value: ByteSize.file(model.dbSizeBytes))
                } else {
                    DiskBreakdown(entries: model.diskUse)
                }
                // The size above does NOT fall while this runs, and saying so is the whole point of
                // showing it: converting a row rewrites it shorter without freeing a page, so the
                // file holds its size until the conversion finishes and the space is reclaimed in
                // one step. Without this line the number looks stuck and the work looks broken.
                if let m = model.storageMigration, m.total > 0 {
                    HStack(spacing: 10) {
                            Text("Optimizing storage").fixedSize()
                            ProgressView(value: Double(m.done), total: Double(m.total)).progressViewStyle(.linear)
                            // The backfill phase cannot know what the fold will free, and reports
                            // 0 rather than a number it would have to take back: no size then.
                            let percent = Int(Double(m.done) / Double(m.total) * 100)
                            Text(m.bytesToReclaim > 0
                                 ? String(localized: "\(percent)% \u{00B7} frees \(ByteSize.file(m.bytesToReclaim))", comment: "Beside the \"Optimizing storage\" bar in Settings > Storage: percent done, then the disk space it frees when it ends (\"40% \u{00B7} frees 1.2 GB\")")
                                 : "\(percent)%")
                                .foregroundStyle(.secondary).fixedSize()
                    }
                    // Polled while it is on screen: nothing else reports progress once indexing
                    // stops. The row goes when the work is done, and the poll with it.
                    .task {
                        while !Task.isCancelled {
                            await model.refreshStorageMigration()
                            try? await Task.sleep(for: .seconds(2))
                        }
                    }
                }
                if let last = model.lastIndexed {
                    LabeledContent("Last indexed", value: last.formatted(.relative(presentation: .named)))
                }
                // THE MIGRATION'S ONLY VISIBLE FINISH LINE. "Optimizing storage" above knows the
                // two older one-time passes and disappears when they are done - while the split
                // build, the v4 drop and the reclaim that frees the space are all still to come.
                // An index can therefore sit mid-migration for a whole session with nothing on
                // screen saying so. `user_version` is set to 5 in the same transaction that drops
                // the v4 tables, so it is the one number that means "finished" and nothing else.
                if model.indexSchemaVersion > 0 {
                    // `LabeledContent(_:value:)`, NOT the closure form. The closure form draws
                    // whatever view it is given with the default body styling, so a plain `Text`
                    // in it comes out darker and heavier than the value on every other row here -
                    // "v5" did not match "5 seconds ago" one line above it. The value initializer
                    // is what applies the platform's own value treatment, and every other row in
                    // this pane already uses it.
                    // THE VERSION, AND NOTHING ELSE. It read "v4, upgrading to v5" - a sentence
                    // in a column of values, where every neighbour is a date, a size or a count.
                    // An index still on its way to the current format shows both numbers, as values.
                    // A bare number: "v5" beside "v5.1-omni-nano" read as the model it was made with.
                    LabeledContent("Format", value: model.indexSchemaVersion >= VectorStore.currentSchemaVersion
                                   ? "\(model.indexSchemaVersion)"
                                   : "\(model.indexSchemaVersion) \u{2192} \(VectorStore.currentSchemaVersion)")
                }
                PathRow(title: String(localized: "Location", comment: "Row label in Settings: the folder something is kept in (the index, the model, the transcripts)"), path: model.dbPath) {
                    Button("Change\u{2026}") { pickDatabase() }
                        // isPaperRunning: the run captured the CURRENT index paths as the ones
                        // its filesystem must refuse to open, and a swap mid-run would move the
                        // index out from under that list.
                        .disabled(model.isPaperRunning)
                }
            }
        }
        .formStyle(.grouped)
    }
    /// Choosing a folder MOVES the index into it. It used to only repoint the setting, which
    /// silently abandoned the existing index and started reindexing from scratch - on a large
    /// library that is hours of work and tens of gigabytes left behind with nothing pointing at it.
    private func pickDatabase() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = String(localized: "Choose", comment: "Button of the file dialog that picks a folder (a verb)")
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let src = URL(fileURLWithPath: model.dbPath).deletingLastPathComponent()
        let payload = IndexRelocation.byteSize(of: IndexRelocation.files(in: src))
        // Refuse BEFORE anything is copied and before the setting is touched.
        if let refusal = IndexRelocation.refusal(from: src, to: url, payload: payload) {
            let a = NSAlert()
            a.messageText = String(localized: "Can\u{2019}t use that folder", comment: "Alert title: the folder chosen for the index or the transcripts cannot take them")
            a.informativeText = refusal
            a.runModal()
            return
        }
        let confirm = NSAlert()
        confirm.messageText = String(localized: "Move the index to \(url.lastPathComponent)?", comment: "Alert title after choosing a new folder for the index. %@ is the folder's name")
        confirm.informativeText = String(localized: "\(ByteSize.file(payload)) will be copied. The original is kept.", comment: "Alert text under \"Move the index to ...?\". %@ is a size (\"12.4 GB\")")
        confirm.addButton(withTitle: String(localized: "Move Index", comment: "Alert button: move the index to the chosen folder (a verb)"))
        confirm.addButton(withTitle: String(localized: "Cancel", comment: "Alert button"))
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        Task { @MainActor in
            if let failure = await model.moveDatabaseDir(to: url) {
                let a = NSAlert()
                a.messageText = String(localized: "The index was not moved", comment: "Alert title: moving the index to another folder failed; the reason follows")
                a.informativeText = failure
                a.runModal()
            } else {
                let a = NSAlert()
                a.messageText = String(localized: "Index moved", comment: "Alert title: the index is in its new folder now")
                a.informativeText = String(localized: "Original: \(src.path)", comment: "Alert text under \"Index moved\": where the old copy of the index was left. %@ is a folder's path")
                a.addButton(withTitle: String(localized: "OK", comment: "Alert button"))
                a.addButton(withTitle: String(localized: "Show Original", comment: "Alert button under \"Index moved\": show the old copy of the index in the Finder"))
                if a.runModal() == .alertSecondButtonReturn {
                    NSWorkspace.shared.activateFileViewerSelecting([src])
                }
            }
        }
    }
}

/// The optional OCR model, in the Storage tab beside the embedding model - it is another few
/// gigabytes in the same folder, which is where someone goes looking for them.
///
/// One build. There were three, with their sizes, throughputs and character error rates on the
/// row: numbers nobody outside this repository can act on, offering a choice whose wrong answers
/// are measurably worse (the 4-bit build scores CER 0.25 on handwriting). The app picks.
private struct OCRModelRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        // No Remove button once it is here. Deleting four gigabytes is something a person does where
        // they can see what they are deleting; the folder is watched, so this row is right whether it
        // goes from here or from the Finder.
        OptionalModelRow(title: String(localized: "OCR model", comment: "Row label in Settings > Models: the model that transcribes scanned pages"), name: "jina-ocr-v1", installed: !model.ocrInstalled.isEmpty,
                         download: model.ocrDownload) { model.downloadOCRModel() }
            .task { model.refreshOCRInstalled() }
    }
}

/// The optional decision model, below the OCR model. Off until it is downloaded, and then used only
/// by what asks for it: the `decide` tool and /v1/decisions.
private struct DecisionModelRow: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Group {
            if DecisionModelCatalog.runsHere || model.decisionInstalled {
                OptionalModelRow(title: String(localized: "Decision model", comment: "Row label in Settings > Models: the model that answers yes-or-no questions for agents"), name: DecisionModelCatalog.modelID, installed: model.decisionInstalled,
                                 download: model.decisionDownload) { model.downloadDecisionModel() }
            } else {
                LabeledContent("Decision model", value: String(localized: "Needs \(DecisionModelCatalog.minimumMemoryGB) GB of memory", comment: "Value of the Decision model row in Settings > Models on a Mac with too little memory. The number is whole gigabytes"))
            }
        }
        .task { model.refreshDecisionInstalled() }
    }
}

/// A model fetched only when asked for: its name once it is here, else the button that gets it.
private struct OptionalModelRow: View {
    let title: String
    let name: String
    let installed: Bool
    let download: ModelDownload
    let action: () -> Void

    var body: some View {
        if download.running {
            ModelDownloadProgress(title: title, download: download)
        } else if installed {
            LabeledContent(title, value: name)
        } else {
            HStack(spacing: 8) {
                Text(title)
                Spacer()
                if !download.failure.isEmpty {
                    Text(download.failure).font(.caption).foregroundStyle(.red).lineLimit(1).help(download.failure)
                }
                Button(download.begun > 0 ? "Resume" : "Download", action: action).controlSize(.small)
            }
        }
    }
}

/// The part of the embedding model that hears, for as long as it is not here.
private struct AudioPartRow: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        if model.lacksAudioPart {
            OptionalModelRow(title: String(localized: "Audio and video part", comment: "Row label in Settings > Models: the part of the embedding model that hears, not downloaded yet"), name: "", installed: false, download: model.audioDownload, action: model.downloadAudioPart)
                .help("\(ByteSize.file(model.modelVariant.audioBytes)). Omni downloads it when a folder holds a recording or a video.")
        }
    }
}

/// The embedding model: the current generation's two sizes, and an older one while it is loaded, with
/// the upgrade to the current one beside it. Another is chosen after a confirmation that says what is
/// indexed again (AppModel.chooseModel); the picker shows the loaded one until then.
private struct EmbeddingModelRow: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        if model.embeddingDownload.running {
            ModelDownloadProgress(title: String(localized: "Embedding model", comment: "Row label in Settings > Models: the model that search and indexing run on"), download: model.embeddingDownload)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Text("Embedding model").fixedSize()
                    Spacer(minLength: 8)
                    if let to = model.modelUpgrade {
                        Button("Upgrade to \(to.generation.rawValue)\u{2026}") { model.chooseModel(to) }.controlSize(.small)
                    }
                    // At its own width: squeezed by the button, it broke the name in two.
                    Picker("Embedding model", selection: Binding(get: { model.loadedModel }, set: { model.chooseModel($0) })) {
                        ForEach(model.modelChoices, id: \.self) { Text($0.shortName).tag($0) }
                    }
                    .labelsHidden().fixedSize()
                }
                let failure = model.embeddingDownload.failure
                if !failure.isEmpty { Text(failure).font(.caption).foregroundStyle(.red).lineLimit(1).help(failure) }
            }
            // Not while the benchmark holds the engine it would replace. A pass is no reason: the
            // download runs beside it, and the switch stops it and starts the next (bootstrap).
            .disabled(model.isPaperRunning)
        }
    }
}

/// Which models Omni runs, where the embedding model runs, and what each is asked to do. One pane since 2026-12-30: the
/// Neural Engine switch was under Performance, the downloads under Storage, tagging under Content, and the OCR model's
/// two options in a tab of their own, where someone who opened it to turn transcription on found no model (review
/// 2026-11-01).
private struct ModelsTab: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var batch = OCRSession.Settings.batchWidth

    var body: some View {
        Form {
            Section {
                EmbeddingModelRow()
                AudioPartRow()
                // Where the model runs (Han, 2026-10-22; the comparison grid removed 2026-10-23).
                Toggle("Use the Neural Engine (ANE)", isOn: Binding(get: { model.computeUnit == .neuralEngine },
                                                                    set: { model.computeUnit = $0 ? .neuralEngine : .gpu }))
                    .toggleStyle(.switch)
                    // Not mid-benchmark: the run measures the unit it started on. Never on where there
                    // is no Neural Engine; always off, even after a build that failed.
                    .disabled(model.isPaperRunning || (model.computeUnit == .gpu && !model.neuralEngineAvailable))
                    .accessibilityIdentifier("ane.switch")
                switch model.neuralEngineStatus {
                case .preparing(let build):
                    // The one-time build: every program compiled for this Mac's Neural Engine.
                    HStack(spacing: 8) {
                        Text(ComputeUnitFacts.buildLine(build)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 8)
                        ProgressView(value: build.fraction).frame(width: 110)
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("ane.preparing")
                case .unavailable:
                    Text("Not available on this Mac").foregroundStyle(.secondary)
                case .off, .ready:
                    if model.phase == .ready && !model.neuralEngineAvailable { Text("Not available on this Mac").foregroundStyle(.secondary) }
                }
                if !model.modelPath.isEmpty {
                    PathRow(title: String(localized: "Location", comment: "Row label in Settings: the folder something is kept in (the index, the model, the transcripts)"), path: model.modelPath) {
                        Button("Change\u{2026}") { pickModel() }
                            // As the picker above: a new folder reloads the engine the run or
                            // the pass is holding.
                            .disabled(model.isIndexing || model.isPaperRunning)
                    }
                }
            } header: {
                Text("Embedding")
            }

            Section {
                Toggle("Generate tags", isOn: Binding(
                    get: { model.imageTagsEnabled },
                    set: { model.imageTagsEnabled = $0 }
                ))
                .toggleStyle(.switch)
            } header: {
                Text("Image & video tagging")
            }

            // One group for the model, what it is asked to do and the transcripts it has made: the folder and its
            // Change button are on the pane, since a cache whose place cannot be seen is a folder that only grows.
            Section {
                OCRModelRow()
                Picker("Pages at once", selection: $batch) {
                    Text("Automatic").tag(0)
                    Text("One").tag(1)
                    ForEach([8, 12, 16, 24, 32], id: \.self) { Text("\($0)").tag($0) }
                }
                .onChange(of: batch) { _, new in OCRSession.Settings.batchWidth = new }
                OCRCacheRows()
            } header: {
                Text("OCR")
            }

            Section {
                DecisionModelRow()
            } header: {
                Text("Decision")
            }
        }
        .formStyle(.grouped)
    }

    private func pickModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = String(localized: "Choose", comment: "Button of the file dialog that picks a folder (a verb)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Checked HERE, before the setting is written: an incomplete folder used to be saved, then
        // passed over at load for whichever model the locator found, so Change appeared to do
        // nothing at all.
        let missing = ["model.safetensors", "config.json", "tokenizer.json"]
            .filter { !FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
        guard missing.isEmpty else {
            let a = NSAlert()
            a.messageText = String(localized: "That folder doesn\u{2019}t contain a model", comment: "Alert title after choosing a folder for the embedding model")
            a.informativeText = String(localized: "Missing \(missing.joined(separator: ", "))", comment: "Alert text under \"That folder doesn't contain a model\". %@ is a list of file names (\"model.safetensors, config.json\")")
            a.runModal()
            return
        }
        model.setModelDir(url)
    }
}

/// Transcripts already produced, kept as Markdown so the same page is never decoded twice.
/// Rows of Models > OCR.
private struct OCRCacheRows: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var enabled = OCRCache.isEnabled
    @State private var folder = OCRCache.directory
    @State private var moving = false

    var body: some View {
        Group {
            Toggle("Reuse saved transcripts", isOn: $enabled)
                .onChange(of: enabled) { _, new in OCRCache.isEnabled = new }

            PathRow(title: String(localized: "Location", comment: "Row label in Settings: the folder something is kept in (the index, the model, the transcripts)"), path: folder.path, reveal: {
                try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                NSWorkspace.shared.activateFileViewerSelecting([folder])
            }) {
                // Not while a run is writing transcripts into the folder being moved.
                Button(moving ? "Moving\u{2026}" : "Change\u{2026}") { choose() }
                    .disabled(moving || model.ocrRunActive)
            }
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = String(localized: "Choose", comment: "Button of the file dialog that picks a folder (a verb)")
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // MOVE the transcripts, don't just repoint. Leaving them behind strands files nothing will
        // read or clear, and makes the next open re-transcribe pages that were already done.
        // Checked first, exactly like the index move: a folder that cannot be written, or has no
        // room, is refused before anything is touched.
        let payload = OCRCache.storedBytes()
        if let refusal = IndexRelocation.refusal(from: folder, to: url, payload: payload) {
            let a = NSAlert()
            a.messageText = String(localized: "Can\u{2019}t use that folder", comment: "Alert title: the folder chosen for the index or the transcripts cannot take them")
            a.informativeText = refusal
            a.runModal()
            return
        }
        // Off the main thread: a large cache is gigabytes of files.
        moving = true
        let old = folder
        Task {
            let result = await Task.detached(priority: .userInitiated) { () -> Error? in
                do { _ = try OCRCache.move(from: old, to: url); return nil }
                catch {
                    // All or none: what had moved was in a folder nothing reads.
                    _ = try? OCRCache.move(from: url, to: old)
                    return error
                }
            }.value
            moving = false
            if let error = result {
                let a = NSAlert()
                a.messageText = String(localized: "The transcripts were not moved", comment: "Alert title: moving the saved OCR transcripts to another folder failed; the reason follows")
                a.informativeText = error.localizedDescription
                a.runModal()
            } else {
                OCRCache.directory = url
                folder = url
                // A page a run finished during the walk went to the old folder: nothing would read it.
                await Task.detached(priority: .utility) { _ = try? OCRCache.move(from: old, to: url) }.value
            }
        }
    }
}


/// One folder that has its own `.omniignore`: the folder's name, where it is, and the way to it.
///
/// The name whole and its location after it, giving way from its start: one string holding the whole
/// path truncated in the middle, the part that says WHICH folder. The rest is in the context menu.
private struct FolderPolicyRow: View {
    let dir: String
    let rules: Int

    /// Lines that are rules: not blank, not a `#` comment.
    static func ruleCount(_ text: String) -> Int {
        text.split(separator: "\n").filter {
            let t = $0.trimmingCharacters(in: .whitespaces)
            return !t.isEmpty && !t.hasPrefix("#")
        }.count
    }

    private var file: URL { URL(fileURLWithPath: dir).appendingPathComponent(OmniIgnore.fileName) }
    private func reveal() { NSWorkspace.shared.activateFileViewerSelecting([file]) }

    var body: some View {
        HStack(spacing: 8) {
            Image(nsImage: NSWorkspace.shared.icon(forFile: dir))
                .resizable().frame(width: 20, height: 20)
            Text((dir as NSString).lastPathComponent).lineLimit(1).truncationMode(.middle).layoutPriority(1)
            Text(((dir as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.head)
            Spacer(minLength: 8)
            Text("\(rules) rules", comment: "Plural. One: \"1 rule\". How many ignore rules a folder's own .omniignore file holds, in Settings > Files").foregroundStyle(.secondary).fixedSize()
            RevealButton(action: reveal)
        }
        .help(dir)
        .contextMenu {
            Button(action: reveal) { Label("Show in Finder", systemImage: "folder") }
            Button { NSWorkspace.shared.open(file) } label: { Label("Open", systemImage: "arrow.up.forward.app") }
            Divider()
            Button { OmniPasteboard.copy(file.path) } label: { Label("Copy Path", systemImage: "doc.on.doc") }
        }
    }
}

/// Shows a file or folder in the Finder, at the end of its row.
struct RevealButton: View {
    let action: () -> Void
    var body: some View {
        Button(action: action) { Image(systemName: "arrow.forward.circle.fill").foregroundStyle(.secondary) }
            .buttonStyle(.borderless)
            .help("Show in Finder").accessibilityLabel("Show in Finder")
    }
}

/// WHERE SOMETHING IS KEPT, ON ONE LINE (Han, 2026-12-23): its name, the path, what can be done with it.
/// The path gives way in its middle and is whole in its tooltip. Its two buttons were a second line
/// under it, in four places.
struct PathRow<Actions: View>: View {
    let title: String
    let path: String
    var reveal: (() -> Void)?
    @ViewBuilder let actions: Actions

    var body: some View {
        HStack(spacing: 8) {
            Text(title).fixedSize()
            Spacer(minLength: 8)
            Text((path as NSString).abbreviatingWithTildeInPath)
                .foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle).help(path)
            actions.controlSize(.small).fixedSize()
            RevealButton { if let reveal { reveal() } else { NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)]) } }
                .disabled(path.isEmpty)
        }
    }
}
