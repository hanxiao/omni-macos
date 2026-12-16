import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OmniKit

private enum SettingsTab: String, Hashable { case files, content, performance, storage, ocr, history, serving }

struct SettingsView: View {
    // Selection is BOUND, not left to the TabView, purely so the live memory sampler can be gated
    // on "Performance is the visible tab". A SwiftUI TabView keeps a pane alive once it has been
    // visited, so .onAppear/.task alone would keep sampling forever after one visit.
    // `-omni.openSettings <tab>`: a test seam in the launch arguments' domain (ContentView opens
    // the window), so a screenshot of a pane needs no keystrokes sent to the app.
    @State private var tab: SettingsTab = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.openSettings"]
        .flatMap { ($0 as? String).flatMap(SettingsTab.init(rawValue:)) } ?? .files

    var body: some View {
        TabView(selection: $tab) {
            ActivityTab().tabItem { Label("Files", systemImage: "folder") }
                .tag(SettingsTab.files)
            ContentTypesTab().tabItem { Label("Content", systemImage: "square.grid.2x2") }
                .tag(SettingsTab.content)
            PerformanceTab(isVisible: tab == .performance).tabItem { Label("Performance", systemImage: "speedometer") }
                .tag(SettingsTab.performance)
            IndexTab().tabItem { Label("Storage", systemImage: "externaldrive") }
                .tag(SettingsTab.storage)
            OCRTab().tabItem { Label("OCR", systemImage: "text.viewfinder") }
                .tag(SettingsTab.ocr)
            HistoryTab().tabItem { Label("History", systemImage: "clock.arrow.circlepath") }
                .tag(SettingsTab.history)
            ServingTab().tabItem { Label("Serving", systemImage: "network") }
                .tag(SettingsTab.serving)
        }
        // Size to the selected tab rather than forcing one height across five differently sized
        // panes (the Storage tab can show an out-of-date banner plus a Model section). Keeps the
        // first section header clear of the tab strip and removes dead space on short tabs.
        // NEVER TALLER THAN THE SCREEN (#30): Performance is ~1,150 pt and a 13-inch MacBook shows
        // ~900; past the screen's usable height a pane scrolls inside the window, as in System
        // Settings.
        .frame(width: 480)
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
    static func text(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0 else { return "" }
        if seconds < 60 { return "less than a minute" }
        let m = seconds / 60
        let step = m < 10 ? 1.0 : m < 60 ? 5.0 : 10.0
        let rounded = Int((m / step).rounded() * step)
        let d = Duration.seconds(rounded * 60)
        return "about " + d.formatted(.units(allowed: [.hours, .minutes], width: .abbreviated))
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
        v >= 10 ? String(format: "%.0f", v) : String(format: "%.1f", v)
    }
    private var rateParts: [String] {
        guard model.tokensPerSec > 0 else { return [] }
        let tok = model.tokensPerSec >= 1000
            ? "\(Self.rate(model.tokensPerSec / 1000))k"
            : String(format: "%.0f", model.tokensPerSec)
        var out: [String] = []
        if model.filesPerSec > 0 { out.append("\(Self.rate(model.filesPerSec)) file/s") }
        out.append("\(tok) tok/s")
        return out
    }

    /// "922 added \u{00B7} 2,453,451 synced \u{00B7} 3,538 skipped \u{00B7} 70 file/s \u{00B7} 24k tok/s".
    ///
    /// `.formatted()` on every count is load-bearing: SwiftUI's `Text("\(anInt)")` groups digits
    /// for the locale on its own, and a plain String does not - so joining without it would have
    /// silently turned 2,453,451 into 2453451.
    private var progressCounts: String {
        var parts = ["\(model.progress.embedded.formatted()) added"]
        if model.progress.unchanged > 0 { parts.append("\(model.progress.unchanged.formatted()) synced") }
        if model.progress.skipped > 0 { parts.append("\(model.progress.skipped.formatted()) skipped") }
        if model.progress.failed > 0 { parts.append("\(model.progress.failed.formatted()) failed") }
        parts.append(contentsOf: rateParts)
        return parts.joined(separator: " \u{00B7} ")
    }

    var body: some View {
        switch model.indexState {
        case .indexing:
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    ProgressView().controlSize(.small)
                    Text(model.isPreparing ? "Preparing\u{2026}" : "Indexing\u{2026}")
                    if !model.isPreparing, let s = model.indexTimeLeft {
                        Text(TimeLeft.text(s) + " left").foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("Pause") { model.userPauseIndexing() }.controlSize(.small)
                }
                if model.isPreparing {
                    // No file processed yet. An indeterminate bar, not a 0% one that looks frozen.
                    ProgressView().progressViewStyle(.linear)
                } else {
                    ProgressView(value: overall)
                    // ONE Text, not a stack of them. Each piece used to carry its own leading
                    // "\u{00B7} ", which put the HStack's spacing on the left of every separator
                    // and a single space character on its right - visibly lopsided at caption size.
                    // Joining one string puts the same space on both sides by construction.
                    Text(progressCounts)
                        .font(.caption).foregroundStyle(.secondary)
                    Text((model.progress.currentPath as NSString).lastPathComponent)
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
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
                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        ProgressView().controlSize(.small)
                        Text("Updating\u{2026}")
                        Spacer()
                        if !rateParts.isEmpty {
                            Text(rateParts.joined(separator: " \u{00B7} "))
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if activeCounts.total > 0 {
                        ProgressView(value: overall)
                        Text("\(activeCounts.done.formatted()) of \(activeCounts.total.formatted()) files"
                             + (model.indexTimeLeft.map { " \u{00B7} " + TimeLeft.text($0) + " left" } ?? ""))
                            .font(.caption).foregroundStyle(.secondary)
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
                    Button(model.indexedFiles == 0 ? "Index" : "Update") { model.resumeIndexing() }
                        .controlSize(.small).disabled(!model.canIndex)
                }
            }
        }
    }
}

/// What Omni watches: which file types are indexed, tagging, and the folder list.
private struct ActivityTab: View {
    @Environment(AppModel.self) private var model: AppModel

    var body: some View {
        Form {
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

            // WITH THE OTHER SOURCES, ahead of the folders. The clipboard is indexed like a folder -
            // it has a row under Index in the sidebar - so whether it is captured belongs with what is
            // indexed, not with search history. No clip count or Clear here: Clear is on the sidebar
            // row's context menu, next to the clips it deletes.
            Section("Clipboard") {
                Toggle("Index clipboard content", isOn: Binding(get: { model.clipboardEnabled },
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

            // Clear is on the sidebar row's menu, as the clipboard's is.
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
                        Text(failure).lineLimit(2).multilineTextAlignment(.trailing).help(failure)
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

            Section("Folders") {
                ForEach(model.roots, id: \.self) { url in
                    HStack {
                        Image(systemName: "folder").foregroundStyle(.secondary)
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
                            Text(source.title).lineLimit(1).truncationMode(.middle)
                            Spacer()
                            PhotoSourceStatus(source: source)
                        }
                    }
                }
            }

        }
        .formStyle(.grouped)
        // The kind on/off toggles live in THIS tab (orderRow). A confirmationDialog only presents
        // while its host view is on screen, so the disable-confirmation must be attached HERE, next
        // to the toggles - when it lived on the Content tab, disabling a kind-with-files from the
        // Files tab set pendingDisable but the dialog never showed, so applyKind was never called
        // and the toggle silently did nothing.
        .confirmationDialog(
            model.pendingDisable.map { "Stop indexing \($0.kind.title.lowercased())?" } ?? "",
            isPresented: Binding(get: { model.pendingDisable != nil }, set: { if !$0 { model.pendingDisable = nil } }),
            presenting: model.pendingDisable
        ) { pd in
            Button("Remove \(pd.count) from Index", role: .destructive) { model.applyKind(pd.kind, on: false, purge: true) }
            Button("Keep in Index") { model.applyKind(pd.kind, on: false, purge: false) }
            Button("Cancel", role: .cancel) { model.pendingDisable = nil }
        } message: { pd in
            Text("\(pd.count) \(pd.kind.rawValue) \(pd.count == 1 ? "file is" : "files are") already indexed.")
        }
    }

    private func addExcludedApps() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true; panel.canChooseDirectories = false; panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = "Add"
        if panel.runModal() == .OK { panel.urls.forEach(model.excludeFromScreenshots) }
    }

    @ViewBuilder private func orderRow(_ k: FileKind) -> some View {
        // While a disable is awaiting the purge/keep dialog the kind is still in enabledKinds, so reflect
        // the pending-off state so the switch doesn't snap back to ON under the dialog.
        let on = model.kindEnabled(k) && model.pendingDisable?.kind != k
        HStack(spacing: 8) {
            // No drag grip. The whole row is the drag source (`.draggable` below), and a standing
            // `line.3.horizontal` handle is an iOS edit-mode idiom - macOS reorders rows by
            // dragging them, with nothing drawn. The footer says so.
            Label(k.title, systemImage: k.symbol)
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
            Text("\(rp.done.formatted()) of \(rp.total.formatted())"
                 + (rp.secondsLeft.map { " \u{00B7} " + TimeLeft.text($0) } ?? ""))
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
            Text("\(c.formatted()) file\(c == 1 ? "" : "s")").foregroundStyle(.secondary)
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
            Text("\(rp.done.formatted()) of \(rp.total.formatted())")
                .foregroundStyle(.secondary)
        } else if model.isPaused, model.activeRoots.contains(source.key) || model.isPhotoSourceQueued(source) {
            Text("Paused").foregroundStyle(.secondary)
        } else if (model.activeRoots.contains(source.key) || model.isPhotoSourceQueued(source))
                    && !((rp?.total ?? 0) > 0 && (rp?.done ?? 0) >= (rp?.total ?? 0)) {
            // Not a source that has finished while the rest of its batch goes on.
            ProgressView().controlSize(.small)
                .help(model.isPhotoSourceQueued(source) ? "Waiting to be indexed" : "Counting items\u{2026}")
        } else if let c = model.folderFileCounts[source.key] {
            Text("\(c.formatted()) item\(c == 1 ? "" : "s")").foregroundStyle(.secondary)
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

private struct ContentTypesTab: View {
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
        Form {
            Section {
                Toggle("Generate tags", isOn: Binding(
                    get: { model.imageTagsEnabled },
                    set: { model.imageTagsEnabled = $0 }
                ))
                .toggleStyle(.switch)
            } header: {
                Text("Image & video tagging")
            }

            // "Skip small files" left the direction to the reader: is 300 the floor or the ceiling?
            // The header states it, so each row is just a modality and a number and no footer is
            // needed to explain which way it cuts.
            Section("Skip files smaller than") {
                MinimumField(kind: .image, label: "Images", unit: "px",
                             value: Binding(get: { Double(model.minImageDimension) },
                                            set: { model.minImageDimension = Int($0.rounded()) }))
                MinimumField(kind: .audio, label: "Audio", unit: "sec", decimals: 1,
                             value: Binding(get: { model.minAudioSeconds }, set: { model.minAudioSeconds = $0 }))
                MinimumField(kind: .video, label: "Video", unit: "sec", decimals: 1,
                             value: Binding(get: { model.minVideoSeconds }, set: { model.minVideoSeconds = $0 }))
                MinimumField(kind: .text, label: "Text", unit: "chars",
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
        .formStyle(.grouped)
        .onAppear {
            if !loaded { draft = model.ignoreText; basedOn = draft; loaded = true } else { followAppliedRules() }
        }
        .onChange(of: draft) { _, newValue in schedulePreview(newValue) }
        .onChange(of: model.ignoreText) { _, _ in followAppliedRules() }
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
        panel.prompt = "Import"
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
        v == v.rounded() ? "\(Int(v)) GB" : String(format: "%.1f GB", v)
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
            // FIRST: where the model runs (Han, 2026-10-22; the comparison grid removed 2026-10-23).
            Section {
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
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: build.fraction)
                        Text(ComputeUnitFacts.buildLine(build))
                            .font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    }
                    .accessibilityElement(children: .combine)
                    .accessibilityIdentifier("ane.preparing")
                case .unavailable:
                    Text("Not available on this Mac").foregroundStyle(.secondary)
                case .off, .ready:
                    if model.phase == .ready && !model.neuralEngineAvailable { Text("Not available on this Mac").foregroundStyle(.secondary) }
                }
            } header: {
                Text("Model")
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

            Section {
                Picker("Max image size", selection: Binding(get: { model.maxImageDimension }, set: { model.maxImageDimension = $0 })) {
                    Text("1024 px").tag(1024)
                    Text("1280 px").tag(1280)
                    Text("1568 px").tag(1568)
                    Text("2048 px").tag(2048)
                }
                Picker("Max frames per video", selection: Binding(get: { model.maxVideoFrames }, set: { model.maxVideoFrames = $0 })) {
                    Text("6").tag(6)
                    Text("16").tag(16)
                    Text("32").tag(32)
                }
                // "Max" stopped being true when the cutter became content-defined: the setting is
                // the TARGET a chunk lands near, and the hard ceiling is a little over twice it.
                // Under the old grid it was a literal maximum, which is why it was named that.
                Picker("Characters per chunk", selection: Binding(get: { model.maxTextChunkChars }, set: { model.maxTextChunkChars = $0 })) {
                    Text("1200").tag(1200)
                    Text("1800").tag(1800)
                    Text("2400").tag(2400)
                    Text("3600").tag(3600)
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
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Text("Indexing headroom")
                        Spacer()
                        let shown = min(memoryDraft ?? model.memoryHeadroomGB, model.maxHeadroomGB)
                        let isDefault = memoryDraft == nil && model.memoryHeadroomChoiceGB == nil
                        Text((shown == 0 ? "None" : Self.gb(shown)) + (isDefault ? " \u{00B7} default" : ""))
                            .foregroundStyle(.secondary)
                    }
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
                    }, minimumValueLabel: {
                        Text("None").font(.caption).foregroundStyle(.secondary)
                    }, maximumValueLabel: {
                        Text(Self.gb(headroomCeiling)).font(.caption).foregroundStyle(.secondary)
                    }, onEditingChanged: { editing in
                        memoryDragging = editing
                        if !editing, let v = memoryDraft {
                            memoryDraft = nil
                            if v != model.memoryHeadroomGB { model.memoryHeadroomGB = v }
                        }
                    })
                    .labelsHidden()
                    // Locked while the paper run holds the cap. Settings is its own window, so this
                    // pane stays live behind the run's sheet: moving the slider would persist the
                    // new value and apply it, and the run's restore would then put the OLD cap back
                    // on MLX - leaving the effective cap and the one shown here disagreeing until
                    // relaunch. It also silently corrupts the run, which pins the cap as a class.
                    .disabled(model.isPaperRunning)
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
                            Text(BenchmarkDuration.minutesLabel).foregroundStyle(.secondary)
                            if let r = model.lastPaperReport {
                                Button("Show Results") { model.activeSheet = .paperResult(r.result.runId) }
                                    .controlSize(.small)
                                    .disabled(model.isPaperRunning)
                            }
                            // Opens the main window FIRST: the progress sheet - and the only Cancel button
                            // the run has - is presented by ContentView, and the main window is closable
                            // while Settings stays open.
                            Button("Run Benchmark") {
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
                        Text("Chip, memory, macOS version and timings, to hanxiao.io/omni")
                    }
                    .toggleStyle(.switch)
                    .accessibilityIdentifier("benchmark.share")
                } header: {
                    Text("Benchmark")
                }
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
        [("Model", .blue, sample.model),
         ("Cache", .teal, sample.cache),
         ("Index", .purple, sample.index),
         ("Other", Color(nsColor: .systemGray), sample.other)]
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

    @ViewBuilder private var legend: some View {
        LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                            GridItem(.flexible(), alignment: .leading)], spacing: 4) {
            ForEach(Array(slices.enumerated()), id: \.offset) { _, s in
                HStack(spacing: 5) {
                    Circle().fill(s.color).frame(width: 7, height: 7)
                    Text(s.name)
                    Spacer(minLength: 4)
                    Text(fmt(s.bytes)).foregroundStyle(.secondary)
                }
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

            LazyVGrid(columns: [GridItem(.flexible(), alignment: .leading),
                                GridItem(.flexible(), alignment: .leading)], spacing: 4) {
                ForEach(Array(entries.enumerated()), id: \.offset) { _, e in
                    HStack(spacing: 5) {
                        Circle().fill(color(e)).frame(width: 7, height: 7)
                        Text(e.name)
                        Spacer(minLength: 4)
                        Text(fmt(e.bytes)).foregroundStyle(.secondary)
                    }
                }
            }
            .font(.caption)
        }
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
private struct MinimumField: View {
    let kind: FileKind
    let label: String
    let unit: String
    var decimals: Int = 0
    @Binding var value: Double

    private var clamped: Binding<Double> {
        Binding(get: { Swift.max(0, value) }, set: { value = Swift.max(0, $0) })
    }

    var body: some View {
        // Explicit HStack rather than LabeledContent: the label and the field are centred on each
        // other here, which a label column does not promise once the row holds a bordered control.
        HStack(alignment: .center, spacing: 6) {
            // Same symbols as the File types list, so a modality looks the same wherever it appears.
            Label(label, systemImage: kind.symbol)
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
            // Fixed width so the fields line up in a column ("px", "sec" and "chars" are different
            // lengths), and CENTRED in it - a leading-aligned unit sat hard against the box on one
            // row and adrift on the next. Vertical centring comes from the HStack, so the unit, the
            // number and the label all sit on one line.
            Text(unit).foregroundStyle(.secondary)
                .frame(width: 40, alignment: .center)
        }
    }
}

/// Search History preferences - what gets remembered, for how long, and a way to clear it.
/// Mirrors how macOS surfaces recents/Smart Folders: an explicit recording mode, a time window,
/// and a destructive clear that spares the user's explicit bookmarks.
private struct HistoryTab: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var confirmClear = false
    var body: some View {
        // TWO GROUPS: what the sidebar shows of the index (Recents), and what Omni remembers of
        // searches. No paragraphs between them and no tooltip saying what a row is.
        Form {
            Section("Index") {
                Picker("Show recent items", selection: Binding(get: { model.recentsLimit },
                                                               set: { model.recentsLimit = $0 })) {
                    ForEach(AppModel.recentsLimits, id: \.self) { Text("\($0)").tag($0) }
                }
            }
            Section("Search") {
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

private struct IndexTab: View {
    @Environment(AppModel.self) private var model: AppModel
    var body: some View {
        Form {
            if model.indexObsolete {
                Section {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("Index doesn't match the loaded model")
                            if let v = model.indexBuiltVariant {
                                // The FACT. The clause that followed it named the two buttons in
                                // the row below, which already say what they do.
                                Text("Built with \(v.title). \(model.modelVariant.title) is loaded.")
                                    .font(.caption).foregroundStyle(.secondary)
                            } else {
                                Text("Built with an older embedding version.")
                                    .font(.caption).foregroundStyle(.secondary)
                            }
                            HStack {
                                if let v = model.indexBuiltVariant {
                                    // isPaperRunning: a variant switch tears the engine down and
                                    // rebuilds it, and the paper run is holding that exact engine
                                    // on a detached thread for up to 25 minutes.
                                    Button("Switch to \(v.title)") { model.selectVariant(v) }
                                        .disabled(model.isDownloading || model.isPaperRunning)
                                }
                                Button("Reindex") { model.resumeIndexing() }
                                    .disabled(model.isIndexing || !model.canIndex)
                            }
                            .controlSize(.small)
                        }
                    }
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
                    VStack(alignment: .leading, spacing: 6) {
                        HStack {
                            Text("Optimizing storage")
                            Spacer()
                            // The backfill phase cannot know what the fold will free, and reports
                            // 0 rather than a number it would have to take back: no size then.
                            Text("\(Int(Double(m.done) / Double(m.total) * 100))%"
                                 + (m.bytesToReclaim > 0 ? " \u{00B7} frees \(ByteSize.file(m.bytesToReclaim))" : ""))
                                .foregroundStyle(.secondary)
                        }
                        ProgressView(value: Double(m.done), total: Double(m.total))
                            .progressViewStyle(.linear)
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
                    LabeledContent("Format", value: model.indexSchemaVersion >= VectorStore.currentSchemaVersion
                                   ? "v\(model.indexSchemaVersion)"
                                   : "v\(model.indexSchemaVersion) \u{2192} v\(VectorStore.currentSchemaVersion)")
                }
                // Manual row instead of LabeledContent: a long path makes LabeledContent
                // wrap the value side under the label. The path gets the whole value side
                // of the label line; the buttons drop to a second line so they never
                // squeeze it into heavy truncation.
                VStack(spacing: 6) {
                    HStack(spacing: 8) {
                        Text("Location")
                        Spacer()
                        if !model.dbPath.isEmpty {
                            Text((model.dbPath as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .help(model.dbPath)
                        }
                    }
                    HStack(spacing: 8) {
                        Spacer()
                        Button("Change\u{2026}") { pickDatabase() }
                            // isPaperRunning: the run captured the CURRENT index paths as the ones
                            // its filesystem must refuse to open, and a swap mid-run would move the
                            // index out from under that list.
                            .disabled(model.isPaperRunning)
                        Button("Show in Finder") {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.dbPath)])
                        }
                        .disabled(model.dbPath.isEmpty)
                    }
                    .controlSize(.small)
                }
            }
            Section {
                // Selecting a variant switches to it if installed, or downloads it if not - no
                // separate download button.
                Picker("Embedding model", selection: Binding(
                    get: { model.modelVariant },
                    set: { model.selectVariant($0) }
                )) {
                    ForEach(ModelVariant.allCases, id: \.self) { v in
                        Text(model.installedVariants[v] != nil ? v.title : "Download \(v.title)\u{2026}")
                            .tag(v)
                    }
                }
                // isPaperRunning for the same reason as the banner's switch button: the run holds
                // the loaded engine, and selectVariant replaces it.
                .disabled(model.isDownloading || model.isIndexing || model.isPaperRunning)

                OCRModelRow()
                DecisionModelRow()

                if model.isDownloading {
                    VStack(alignment: .leading, spacing: 4) {
                        ProgressView(value: model.downloadFraction)
                        HStack {
                            Text(model.downloadLabel).font(.caption).foregroundStyle(.secondary)
                            Spacer()
                            Button("Cancel") { model.cancelDownload() }.controlSize(.small)
                        }
                    }
                } else if !model.modelPath.isEmpty {
                    // Same layout as the Index section's Location row: the path gets the whole
                    // value side of the label line, the buttons drop to a second line.
                    VStack(spacing: 6) {
                        HStack(spacing: 8) {
                            Text("Location")
                            Spacer()
                            Text((model.modelPath as NSString).abbreviatingWithTildeInPath)
                                .foregroundStyle(.secondary)
                                .lineLimit(1).truncationMode(.middle)
                                .help(model.modelPath)
                        }
                        HStack(spacing: 8) {
                            Spacer()
                            Button("Change\u{2026}") { pickModel() }
                                // As the picker above: a new folder reloads the engine the run or
                                // the pass is holding.
                                .disabled(model.isIndexing || model.isPaperRunning)
                            Button("Show in Finder") {
                                NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: model.modelPath)])
                            }
                        }
                        .controlSize(.small)
                    }
                }
            } header: {
                Text("Model")
            }

        }
        .formStyle(.grouped)
    }
    private func pickModel() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // Checked HERE, before the setting is written: an incomplete folder used to be saved, then
        // passed over at load for whichever model the locator found, so Change appeared to do
        // nothing at all.
        let missing = ["model.safetensors", "config.json", "tokenizer.json"]
            .filter { !FileManager.default.fileExists(atPath: url.appendingPathComponent($0).path) }
        guard missing.isEmpty else {
            let a = NSAlert()
            a.messageText = "That folder doesn't contain a model"
            a.informativeText = "Missing \(missing.joined(separator: ", "))"
            a.runModal()
            return
        }
        model.setModelDir(url)
    }
    /// Choosing a folder MOVES the index into it. It used to only repoint the setting, which
    /// silently abandoned the existing index and started reindexing from scratch - on a large
    /// library that is hours of work and tens of gigabytes left behind with nothing pointing at it.
    private func pickDatabase() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }

        let src = URL(fileURLWithPath: model.dbPath).deletingLastPathComponent()
        let payload = IndexRelocation.byteSize(of: IndexRelocation.files(in: src))
        // Refuse BEFORE anything is copied and before the setting is touched.
        if let refusal = IndexRelocation.refusal(from: src, to: url, payload: payload) {
            let a = NSAlert()
            a.messageText = "Can't use that folder"
            a.informativeText = refusal
            a.runModal()
            return
        }
        let confirm = NSAlert()
        confirm.messageText = "Move the index to \(url.lastPathComponent)?"
        confirm.informativeText = "\(ByteSize.file(payload)) will be copied. The original is kept."
        confirm.addButton(withTitle: "Move Index"); confirm.addButton(withTitle: "Cancel")
        guard confirm.runModal() == .alertFirstButtonReturn else { return }

        Task { @MainActor in
            if let failure = await model.moveDatabaseDir(to: url) {
                let a = NSAlert()
                a.messageText = "The index was not moved"
                a.informativeText = failure
                a.runModal()
            } else {
                let a = NSAlert()
                a.messageText = "Index moved"
                a.informativeText = "Original: \(src.path)"
                a.addButton(withTitle: "OK"); a.addButton(withTitle: "Show Original")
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
    private let variant = OCRModelCatalog.Variant.balanced

    var body: some View {
        Group {
            if model.isOCRDownloading {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: model.ocrDownloadFraction)
                    HStack(spacing: 8) {
                        Text(model.ocrDownloadLabel)
                            .font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(model.ocrDownloadSpeed)
                            .font(.caption).foregroundStyle(.secondary)
                        Button("Cancel") { model.cancelOCRDownload() }.controlSize(.small)
                    }
                }
            } else if model.ocrInstalled.contains(variant) {
                // No Remove button. Deleting four gigabytes is something a person does where they
                // can see what they are deleting; the folder is watched, so this row is right
                // whether it goes from here or from the Finder.
                LabeledContent("OCR model", value: "jina-ocr-v1")
            } else {
                HStack(spacing: 8) {
                    Text("OCR model")
                    if model.ocrDownloadFailed {
                        Text(model.ocrDownloadLabel).font(.caption).foregroundStyle(.red).lineLimit(2)
                    }
                    Spacer()
                    Button("Download\u{2026}") { model.downloadOCRModel(variant) }.controlSize(.small)
                }
            }
        }
        .task { model.refreshOCRInstalled() }
    }
}

/// The optional decision model, below the OCR model. Off until it is downloaded, and then used only
/// by what asks for it: the `decide` tool and /v1/decisions.
private struct DecisionModelRow: View {
    private let install = DecisionInstall.shared

    var body: some View {
        Group {
            if install.downloading {
                VStack(alignment: .leading, spacing: 4) {
                    ProgressView(value: install.fraction)
                    HStack(spacing: 8) {
                        Text(install.label).font(.caption).foregroundStyle(.secondary)
                        Spacer()
                        Text(install.speed).font(.caption).foregroundStyle(.secondary)
                        Button("Cancel") { install.cancel() }.controlSize(.small)
                    }
                }
            } else if install.installed {
                LabeledContent("Decision model", value: DecisionModelCatalog.modelID)
            } else if !DecisionModelCatalog.runsHere {
                LabeledContent("Decision model", value: "Needs \(DecisionModelCatalog.minimumMemoryGB) GB of memory")
            } else {
                HStack(spacing: 8) {
                    Text("Decision model")
                    if !install.failure.isEmpty {
                        Text(install.failure).font(.caption).foregroundStyle(.red).lineLimit(2)
                    }
                    Spacer()
                    Button("Download\u{2026}") { install.download() }.controlSize(.small)
                }
            }
        }
        .task { install.refresh() }
    }
}

/// What the OCR model is asked to do. The model itself lives in Storage, beside the embedding
/// model, because that is where its four and a half gigabytes are - and its row is here too, the
/// same view: someone who opens the OCR tab to turn transcription on found no model and no way to
/// get one (review 2026-11-01).
private struct OCRTab: View {
    @State private var batch = OCRSession.Settings.batchWidth

    var body: some View {
        Form {
            Section {
                OCRModelRow()
                Picker("Pages at once", selection: $batch) {
                    Text("Automatic").tag(0)
                    Text("One").tag(1)
                    ForEach([8, 12, 16, 24, 32], id: \.self) { Text("\($0)").tag($0) }
                }
                .onChange(of: batch) { _, new in OCRSession.Settings.batchWidth = new }
            } header: {
                Text("Transcription")
            }

            OCRCacheSection()

        }
        .formStyle(.grouped)
    }
}

/// Transcripts already produced, kept as Markdown so the same page is never decoded twice.
///
/// The folder and the Clear button are on the pane, not behind a disclosure: a cache whose
/// location cannot be seen and whose contents cannot be removed is a folder that only grows.
private struct OCRCacheSection: View {
    @Environment(AppModel.self) private var model: AppModel
    @State private var enabled = OCRCache.isEnabled
    @State private var folder = OCRCache.directory
    @State private var moving = false

    var body: some View {
        Section {
            Toggle("Reuse saved transcripts", isOn: $enabled)
                .onChange(of: enabled) { _, new in OCRCache.isEnabled = new }

            // The Storage tab's Location rows, exactly: the path takes the whole value side of the
            // label line and the buttons drop to a second line, so a long path never squeezes them
            // into heavy truncation. Same shape here means one layout to learn, not two.
            VStack(spacing: 6) {
                HStack(spacing: 8) {
                    Text("Location")
                    Spacer()
                    Text((folder.path as NSString).abbreviatingWithTildeInPath)
                        .foregroundStyle(.secondary)
                        .lineLimit(1).truncationMode(.middle)
                        .help(folder.path)
                }
                HStack(spacing: 8) {
                    Spacer()
                    // Not while a run is writing transcripts into the folder being moved.
                    Button(moving ? "Moving\u{2026}" : "Change\u{2026}") { choose() }
                        .disabled(moving || model.ocrRunActive)
                    Button("Show in Finder") {
                        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                        NSWorkspace.shared.activateFileViewerSelecting([folder])
                    }
                }
                .controlSize(.small)
            }
        } header: {
            Text("Cache")
        }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.directoryURL = folder
        panel.prompt = "Choose"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        // MOVE the transcripts, don't just repoint. Leaving them behind strands files nothing will
        // read or clear, and makes the next open re-transcribe pages that were already done.
        // Checked first, exactly like the index move: a folder that cannot be written, or has no
        // room, is refused before anything is touched.
        let payload = OCRCache.storedBytes()
        if let refusal = IndexRelocation.refusal(from: folder, to: url, payload: payload) {
            let a = NSAlert()
            a.messageText = "Can't use that folder"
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
                a.messageText = "The transcripts were not moved"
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
/// The name and its location on two lines, the way Finder's search results and Xcode's navigators
/// list files. As one line holding the whole path, every row truncated in the middle - the part
/// that says WHICH folder - and a full-size button on each row made the list a column of buttons.
/// The reveal arrow is the one action people want; the rest is in the context menu.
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
            VStack(alignment: .leading, spacing: 1) {
                Text((dir as NSString).lastPathComponent)
                    .lineLimit(1).truncationMode(.middle)
                Text(((dir as NSString).deletingLastPathComponent as NSString).abbreviatingWithTildeInPath)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.head)
            }
            Spacer(minLength: 8)
            Text("\(rules) rule\(rules == 1 ? "" : "s")").foregroundStyle(.secondary)
            Button(action: reveal) {
                Image(systemName: "arrow.forward.circle.fill").foregroundStyle(.secondary)
            }
            .buttonStyle(.borderless)
            .help("Show in Finder")
            .accessibilityLabel("Show in Finder")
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
