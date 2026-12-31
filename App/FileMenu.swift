import SwiftUI
import AppKit
import OmniKit
import OmniLink

/// Finder's iCloud state for a file: whether it is on this Mac, and the two commands that change it.
///
/// LEXICAL FIRST. Rows are drawn without touching the file system (a stat on a network share is a
/// blocking round trip; see ResultRow.fileName), so only a path inside iCloud Drive or a cloud
/// storage folder is ever stat'ed, and then off the main thread. stat never downloads (TN3150).
@MainActor @Observable
final class CloudStatus {
    static let shared = CloudStatus()
    /// Bumped when Omni downloads a file or removes a download, so every badge looks again.
    private(set) var epoch = 0

    nonisolated static func isICloud(_ path: String) -> Bool { path.contains("/Library/Mobile Documents/") }
    nonisolated static func mayBeInCloud(_ path: String) -> Bool {
        guard !RemotePath.isRemote(path) else { return false }   // that Mac's iCloud, not this one's
        return isICloud(path) || path.contains("/Library/CloudStorage/")
    }

    /// Download Now: asks iCloud for the file and redraws the badges once it has landed.
    static func download(_ path: String) {
        let url = URL(fileURLWithPath: path)
        do { try FileManager.default.startDownloadingUbiquitousItem(at: url) } catch { NSSound.beep(); return }
        settle(path, until: false)
    }

    /// Remove Download: hands the file back to iCloud. iCloud refuses while the file has changes it
    /// has not uploaded, and Finder beeps the same way.
    static func removeDownload(_ path: String) {
        do { try FileManager.default.evictUbiquitousItem(at: URL(fileURLWithPath: path)) } catch { NSSound.beep(); return }
        settle(path, until: true)
    }

    /// Open and Quick Look download an iCloud-only file, as they do in Finder; the badge follows.
    static func watchDownload(_ path: String) {
        guard mayBeInCloud(path) else { return }
        Task.detached(priority: .utility) {
            guard FileExtractor.isDataless(path) else { return }
            await MainActor.run { settle(path, until: false) }
        }
    }

    /// Looks again at every badge: Finder, or the system under disk pressure, may have downloaded
    /// or evicted something while Omni was in the background.
    func refresh() { epoch += 1 }

    /// Waits off the main thread for the file to reach the state asked for (a download can take a
    /// while; an eviction ~0.6 s, measured), then redraws.
    private static func settle(_ path: String, until dataless: Bool) {
        Task.detached(priority: .utility) {
            for _ in 0 ..< 600 where FileExtractor.isDataless(path) != dataless {
                try? await Task.sleep(for: .milliseconds(250))
            }
            await MainActor.run { shared.epoch += 1 }
        }
    }
}

/// Finder's cloud mark on a file that is in iCloud only: opening it downloads it first.
struct CloudBadge: View {
    let path: String
    var tint: AnyShapeStyle = AnyShapeStyle(.secondary)
    @State private var cloudOnly = false

    var body: some View {
        HStack(spacing: 0) {
            if cloudOnly {
                Image(systemName: "icloud.and.arrow.down").font(.caption).foregroundStyle(tint)
                    .help("iCloud only")
            }
        }
        .task(id: "\(path)|\(CloudStatus.shared.epoch)") {
            guard CloudStatus.mayBeInCloud(path) else { return }
            let p = path
            let dataless = await Task.detached(priority: .utility) { FileExtractor.isDataless(p) }.value
            if dataless != cloudOnly { cloudOnly = dataless }
        }
    }
}

/// Kinds whose snippets are generated content tags (media). Generate Tags applies to these only -
/// a text file's snippet is a real excerpt, and tags would be a downgrade.
let taggableKinds: Set<String> = [
    FileKind.image.rawValue, FileKind.scan.rawValue, FileKind.video.rawValue
]

/// The per-file context menu, in one place. Search results, the folder browser and the Photos
/// browser all right-click into the SAME actions in the SAME order: the three lists show the same
/// files and there is no reason a file offers less because of which list it was reached from. The
/// browsers used to carry two items (Open, Reveal) against the results' twelve.
///
/// What is NOT here is what belongs to one list only: stacks and matching passages (search results
/// have ranked chunks, a directory listing does not), and multi-selection actions (the browsers
/// select one row). `passages` is the slot those go through, so the results menu keeps its exact
/// order; callers add their own items after.
///
/// NOTE: no side effects in a context-menu builder. macOS evaluates them eagerly during row
/// rendering, so a "select on menu open" hack here thrashed the selection on every render. Each
/// ACTION selects the row it acts on instead. Shortcut chords are display-only hints - a chord
/// declared inside a context menu never fires on macOS, so the real key handling is on the menu bar.
///
/// Tahoe context menus carry a leading SF Symbol per item, so EVERY item is iconed: a half-iconed
/// menu looks broken. macOS 14/15 render these Labels text-only, which degrades cleanly.
struct FileMenuItems<Passages: View>: View {
    @Environment(AppModel.self) private var model: AppModel
    @Environment(OCRSession.self) private var ocr: OCRSession
    let path: String
    /// Modality as the index filed it. Only used to decide whether Generate Tags applies.
    let kind: String
    /// Whether the list this menu came from can select more than one row.
    var showsSelectAll: Bool = false
    /// A stack row's "Move All N Copies to Trash", placed with the other destructive item so the
    /// menu never carries two trash groups.
    var trashAll: (title: String, action: () -> Void)? = nil
    /// A picture with no file in a folder: a shot on the timeline, or a part of one. The items act on the file it is
    /// written to, or on `path` when the index holds it; there is a Copy, and nothing that removes or excludes a file.
    var picture: Picture? = nil
    struct Picture {
        /// Asked for when an item needs it: a menu is built with each row and each frame, long before one opens.
        let file: @MainActor () -> ShotDragFile?
        let copy: @MainActor () -> Void
    }
    /// List-specific items that belong directly under Quick Look.
    @ViewBuilder var passages: () -> Passages

    // ORDER, as Finder groups a file's menu: open it; find related; hand it elsewhere; selection;
    // and what removes it, last, so the destructive items are never in the middle.
    var body: some View {
        Button {
            if picture != nil { onFile { NSWorkspace.shared.openAsync($0) } } else { model.selectSingle(path); model.openResult(path) }
        } label: {
            Label("Open", systemImage: "arrow.up.forward.app")
        }
        .keyboardShortcut("o", modifiers: .command)
        Button {
            if picture != nil { onFile { model.showPreview($0) } } else { model.selectSingle(path); model.showPreview(path: path) }
        } label: {
            Label("Quick Look", systemImage: "eye")
        }
        .keyboardShortcut("y", modifiers: .command)
        // Only for something transcription can take - a PDF or an image. On anything else the item
        // is absent rather than disabled: "Transcribe" on a .zip is not a thing the user can fix.
        if picture != nil || !Transcribe.candidates([path]).isEmpty {
            Button {
                if picture != nil { onFile { Transcribe.send([$0.path], model: model, ocr: ocr) } } else { Transcribe.send([path], model: model, ocr: ocr) }
            } label: {
                Label(Transcribe.title(1), systemImage: "text.viewfinder")
            }
        }
        // Finder's pair, in Finder's place under Open: an iCloud file offers whichever of the two
        // applies. Absent outside iCloud Drive - a third-party File Provider evicts by its own rules.
        if CloudStatus.isICloud(path), !remote {
            if FileExtractor.isDataless(path) {
                Button { CloudStatus.download(path) } label: {
                    Label("Download Now", systemImage: "icloud.and.arrow.down")
                }
            } else {
                Button { CloudStatus.removeDownload(path) } label: {
                    Label("Remove Download", systemImage: "xmark.icloud")
                }
            }
        }
        passages()
        Divider()
        // Use this file itself as the query - doc-vs-doc "more like this" across all modalities.
        Button {
            if let picture, path.isEmpty { if let file = picture.file() { model.searchByPicture(file) } } else { model.searchBySimilar(to: path) }
        } label: {
            Label("Find Similar", systemImage: "sparkle.magnifyingglass")
        }
        .keyboardShortcut("f", modifiers: [.command, .option])
        // (Re)generate this file's content tags - explicit request, HQ quality.
        if model.canGenerateTags, taggableKinds.contains(kind), !remote, !path.isEmpty {
            Button { model.selectSingle(path); model.requestTags([path]) } label: {
                Label("Generate Tags", systemImage: "tag")
            }
        }
        Divider()
        if let picture { Button { picture.copy() } label: { Label("Copy", systemImage: "doc.on.doc") }.keyboardShortcut("c", modifiers: .command) }
        if LinkedPlaces.of(path)?.kind == "clipboard" {
            Button { model.selectSingle(path); model.copyRemoteClip(path) } label: { Label("Copy", systemImage: "doc.on.doc") }
        }
        // A linked Mac's file has no folder on this Mac to show, and no path here to copy.
        if picture != nil {
            if !path.isEmpty {
                Button { OmniPasteboard.copy(ScreenShots.served(path)) } label: { Label("Copy Path", systemImage: "link") }
            }
        } else if !remote {
            Button { model.selectSingle(path); PhotoActions.reveal(path) } label: {
                Label(PhotoActions.revealTitle(path), systemImage: "folder")
            }
            .keyboardShortcut("r", modifiers: [.command, .shift])
            Button {
                OmniPasteboard.copy(ScreenShots.served(path))
            } label: { Label("Copy Path", systemImage: "doc.on.doc") }
            // Opt-Cmd-C, matching the File menu, because that is the chord that actually fires. A
            // chord declared inside a context menu never fires on macOS, so this label is decoration -
            // and it read "Cmd-C", which IS bound, to Edit > Copy, and does something else entirely.
            .keyboardShortcut("c", modifiers: [.command, .option])
        }
        // Native macOS share picker - the same system sheet Finder's Share opens. A Photos asset
        // has no file to share until it is exported, and a linked Mac's file until it is fetched.
        if picture != nil {
            Button { onFile { url in share(url) } } label: { Label("Share\u{2026}", systemImage: "square.and.arrow.up") }
        } else if ResultPath.isVirtual(path) {
            Button { sharePhoto(path) } label: { Label("Share\u{2026}", systemImage: "square.and.arrow.up") }
        } else {
            ShareLink(item: URL(fileURLWithPath: path, isDirectory: false)) {
                Label("Share\u{2026}", systemImage: "square.and.arrow.up")
            }
        }
        if showsSelectAll {
            Divider()
            Button { model.selectAllResults() } label: {
                Label("Select All", systemImage: "checkmark.circle")
            }
            .keyboardShortcut("a", modifiers: .command)
        }
        // Exclude this file's folder from indexing - the "stop showing me this build/cache noise"
        // action. Routes through the same apply path as the Settings ignore editor. Hidden when the
        // folder is an indexed root: removing a whole root belongs to the sidebar, with its
        // confirmation. Deleting a Photos asset means deleting it from the library and every
        // synced device - Photos.app's decision to offer, not Omni's.
        let ignorable = picture == nil && model.canIgnoreEnclosingFolder(ofPath: path)
        let trashable = picture == nil && !ResultPath.isVirtual(path)
        let shot = picture == nil && ResultPath.isShot(path)
        if ignorable || trashable || shot || trashAll != nil {
            Divider()
        }
        if ignorable {
            Button { model.ignoreEnclosingFolder(ofPath: path) } label: {
                Label("Ignore Folder \u{201C}\(enclosingName)\u{201D}", systemImage: "eye.slash")
            }
        }
        if trashable {
            Button(role: .destructive) { model.moveToTrash([path]) } label: {
                Label("Move to Trash", systemImage: "trash")
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }
        if shot {
            Button(role: .destructive) { model.deleteScreenshots(atPaths: [path]) } label: {
                Label("Delete\u{2026}", systemImage: "trash")
            }
            .keyboardShortcut(.delete, modifiers: .command)
        }
        if let trashAll {
            Button(role: .destructive, action: trashAll.action) {
                Label(trashAll.title, systemImage: "trash")
            }
        }
    }

    private var remote: Bool { RemotePath.isRemote(path) }

    private var enclosingName: String {
        (path as NSString).deletingLastPathComponent.components(separatedBy: "/").last ?? ""
    }

    /// Export the asset, then hand the file to the system share sheet - the same sheet ShareLink
    /// puts up for a file, minus the file that does not exist yet.
    private func sharePhoto(_ path: String) {
        Task { @MainActor in if let url = await PhotoActions.materialized(path) { share(url) } }
    }

    private func share(_ url: URL) {
        guard let view = NSApp.keyWindow?.contentView else { return }
        NSSharingServicePicker(items: [url]).show(relativeTo: .zero, of: view, preferredEdge: .minY)
    }

    /// Once the picture is written, which a menu's opening began.
    private func onFile(_ act: @escaping @MainActor (URL) -> Void) {
        guard let file = picture?.file() else { return }
        Task { @MainActor in if let url = await file.ready() { act(url) } else { NSSound.beep() } }
    }
}

extension FileMenuItems where Passages == EmptyView {
    init(path: String, kind: String, showsSelectAll: Bool = false,
         trashAll: (title: String, action: () -> Void)? = nil, picture: Picture? = nil) {
        self.init(path: path, kind: kind, showsSelectAll: showsSelectAll, trashAll: trashAll, picture: picture) { EmptyView() }
    }
}


/// Hand files to the transcription workspace.
///
/// UI FIRST, WORK AFTER. The mode switch is set synchronously so the workspace paints on the very
/// next frame, and the files are handed over on the following main-actor turn - `OCRSession.open`
/// opens each PDF to count its pages, which is cheap per file but not free across a multi-selection,
/// and doing it before the switch would hold an unchanged search view on screen while it ran.
///
/// PHOTOS ASSETS ARE EXPORTED FIRST. A `photos://` path is not a file, so it has to be materialised
/// before anything can rasterise it; that goes through the same `PhotoActions.materialized` the
/// share sheet already uses, off the main actor, and the workspace opens when it lands.
///
/// NO MODEL INSTALLED IS NOT AN ERROR HERE. `OCRSession.open` sets its own `.needsModel` phase and
/// keeps whatever is already open, so the user still lands in the workspace and sees the page that
/// offers the download - which is the honest place to be told, rather than a refusal in a menu.
@MainActor
enum Transcribe {
    /// The paths in a selection that transcription can actually take.
    static func candidates(_ paths: [String]) -> [String] {
        // `isDirectory: false`: the answer is the extension, and the plain initialiser stats every
        // path to learn what the menu bar - which asks on each selection change - does not need.
        paths.filter {
            PhotoLibrary.isPhotoPath($0)
                || (RemotePath.isRemote($0) ? OCRSession.isSupported(URL(fileURLWithPath: ($0 as NSString).lastPathComponent, isDirectory: false))
                                            : OCRSession.isSupported(URL(fileURLWithPath: $0, isDirectory: false)))
        }
    }

    static func send(_ paths: [String], model: AppModel, ocr: OCRSession) {
        let wanted = candidates(paths)
        guard !wanted.isEmpty else { return }
        let t0 = omniPerfEnabled ? Date() : nil
        model.ocrMode = true
        let onDisk = wanted.filter { !ResultPath.isVirtual($0) }.map { URL(fileURLWithPath: $0) }
        let assets = wanted.filter { ResultPath.isVirtual($0) }   // exported, or fetched from a linked Mac
        Task { @MainActor in
            var urls = onDisk
            for a in assets {
                if let u = await PhotoActions.materialized(a) { urls.append(u) }
            }
            guard !urls.isEmpty else {
                ocr.reject(wanted.count == 1
                    ? String(localized: "\((wanted[0] as NSString).lastPathComponent) couldn\u{2019}t be fetched.",
                             comment: "OCR pane, notice: the file sent to transcription (a photo in Photos, or a file on a linked Mac) could not be exported or fetched; the placeholder is its file name")
                    : String(localized: "Those files couldn\u{2019}t be fetched.",
                             comment: "OCR pane, notice: none of the several files sent to transcription could be exported or fetched"))
                return
            }
            ocr.open(urls: urls)
            if let t0 {
                omniPerfLog(String(format: "send-to-ocr %.1fms files=%d assets=%d",
                                   -t0.timeIntervalSinceNow * 1000, urls.count, assets.count))
            }
        }
    }

    /// Finder's wording for a command over a multi-selection ("Move 3 Items to Trash").
    static func title(_ count: Int) -> String {
        count > 1 ? String(localized: "Transcribe \(count) Items", comment: "Menu item, as Finder words a command over a selection: send the selected files to the OCR workspace; the number is 2 or more")
                  : String(localized: "Transcribe", comment: "Menu item (verb): send the selected PDF or image to the OCR workspace")
    }
}

/// Put the caret in the toolbar's search field.
///
/// The field is installed by AppKit as a side effect of `.searchable` being applied, on AppKit's
/// own schedule - a different publish from any model flag this could be keyed on. A single delayed
/// attempt was a guess at that latency, and when the guess lost (a cold launch, where model loading
/// and the first toolbar layout compete) it returned silently and the caret was simply never
/// placed. Retry on a short cadence until the item exists, then focus it once.
///
/// Shared: the window uses it when search appears, the Find command uses it, and "Search in this
/// folder" uses it - which is the whole difference between that item and plain "Open".
@MainActor
enum SearchFieldFocus {
    static func focus(attemptsLeft: Int = 12) {
        DispatchQueue.main.asyncAfter(deadline: .now() + (attemptsLeft == 12 ? 0.4 : 0.15)) {
            guard let window = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }),
                  let item = window.toolbar?.items.compactMap({ $0 as? NSSearchToolbarItem }).first
            else {
                if attemptsLeft > 1 { focus(attemptsLeft: attemptsLeft - 1) }
                return
            }
            window.makeFirstResponder(item.searchField)
        }
    }
}

/// The per-folder context menu, in one place - the sidebar's roots and the browser's subfolders
/// offer the same things in the same order. They had drifted badly: the browser's menu was iconed
/// and led with Open, the sidebar's was icon-less, led with Pause, and had no way to open, scope a
/// search to, or copy the path of the folder you had right-clicked.
///
/// Root-only actions (pause, remove) are NOT here. They belong to a folder the user added, not to
/// every folder in a listing, and the sidebar appends them after these.
struct FolderMenuItems: View {
    @Environment(AppModel.self) private var model: AppModel
    let url: URL
    /// Run just before the folder is removed, so a view holding a selection on it can let go. The
    /// sidebar's List would otherwise keep a selection pointing at a row that no longer exists.
    var willRemove: () -> Void = {}

    var body: some View {
        Button { model.enterFolder(url) } label: {
            Label("Open", systemImage: "arrow.up.forward.app")
        }
        // Same destination, different intent, and the focus is the difference: Open leaves you
        // looking at the listing, this one leaves you ready to type a query against it. Without
        // that the two items were literally the same call under two labels.
        Button { model.enterFolder(url); SearchFieldFocus.focus() } label: {
            Label("Search in This Folder", systemImage: "magnifyingglass")
        }
        // ADD, not replace - issue #18. With one indexed root you could scope a search to that
        // root or to a single folder under it, never to two siblings, because adding the children
        // as sources does not help: the parent already covers them. Hidden when the scope already
        // covers this folder, where it would do nothing.
        if model.canAddFolderToScope(url) {
            Button { model.addFolderToScope(url); SearchFieldFocus.focus() } label: {
                Label("Add to Search Scope", systemImage: "plus.magnifyingglass")
            }
        }
        Button { model.showMap(of: url) } label: { Label("Show Map", systemImage: "map") }
        Divider()
        Button { NSWorkspace.shared.revealAsync(url) } label: {
            Label("Show in Finder", systemImage: "folder")
        }
        Button {
            OmniPasteboard.copy(url.path)
        } label: { Label("Copy Path", systemImage: "doc.on.doc") }
        ShareLink(item: url) { Label("Share\u{2026}", systemImage: "square.and.arrow.up") }
        // PAUSE IS ROOT-SCOPED IN THE ENGINE. `pausedRoots` is consulted when roots are collected
        // into a pass; nothing tests a crawled path against it, so pausing a subfolder would set a
        // flag that changes nothing. Shown where it works, omitted where it would be a lie.
        if isRoot {
            Divider()
            if model.isFolderPaused(url) {
                Button { model.setFolderPaused(url, false) } label: {
                    Label("Resume Indexing", systemImage: "play.circle")
                }
            } else {
                Button { model.setFolderPaused(url, true) } label: {
                    Label("Pause Indexing", systemImage: "pause.circle")
                }
            }
        }
        // ONE LABEL, two mechanisms, because it means one thing to the reader: Omni stops covering
        // this folder. A ROOT is a folder the user added, so it is un-added. A SUBFOLDER has no
        // such record, so the equivalent is an ignore rule - which also prunes what is already
        // indexed under it, and is revertible in Settings > Content.
        if isRoot || model.canIgnoreFolder(url) {
            Divider()
            Button(role: .destructive) {
                willRemove()
                if isRoot { model.removeRoot(url) } else { model.ignoreFolder(url) }
            } label: { Label("Remove from Omni", systemImage: "trash") }
        }
    }

    private var isRoot: Bool { model.roots.contains(url) }
}

/// The system share picker over files chosen when it opens, for the menu bar and the toolbar,
/// which therefore never have to hold - and re-render for - the current selection.
@MainActor
enum SelectionShare {
    static func present(_ urls: [URL]) {
        guard !urls.isEmpty, let window = NSApp.keyWindow ?? NSApp.mainWindow,
              let frame = window.contentView?.superview else { return }
        // Anchored where the request came from: the click, for the toolbar button; the top of the
        // window under the toolbar, for the menu item or its keyboard path.
        let anchor: NSRect
        if let e = NSApp.currentEvent, e.window === window,
           [.leftMouseDown, .leftMouseUp].contains(e.type) {
            let p = frame.convert(e.locationInWindow, from: nil)
            anchor = NSRect(x: p.x - 1, y: p.y - 1, width: 2, height: 2)
        } else {
            let content = window.contentLayoutRect
            anchor = NSRect(x: content.maxX - 60, y: content.maxY - 2, width: 2, height: 2)
        }
        // A shot of the screen history is shared as the picture file it is written out to.
        guard urls.contains(where: { ResultPath.isShot($0.path) }) else {
            NSSharingServicePicker(items: urls).show(relativeTo: anchor, of: frame, preferredEdge: .minY)
            return
        }
        Task { @MainActor in
            let files = await Task.detached(priority: .userInitiated) {
                urls.compactMap { ResultPath.isShot($0.path) ? ShotActions.file($0.path) : $0 }
            }.value
            guard !files.isEmpty, frame.window != nil else { return }
            NSSharingServicePicker(items: files).show(relativeTo: anchor, of: frame, preferredEdge: .minY)
        }
    }
}
