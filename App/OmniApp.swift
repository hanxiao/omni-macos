import SwiftUI
import AppKit
import os
import OmniKit

/// Exits the process immediately on quit, bypassing AppKit's normal exit(). The reason: letting the C
/// runtime run atexit/static destructors tears down MLX's C++ globals (Scheduler, CompilerCache), which
/// synchronize the GPU - and if a background worker is still inside MLX that races the half-torn-down
/// compiler cache and faults (the EXC_BAD_ACCESS from v0.3.7), while on the updater's relaunch path it
/// could hang there, leaving the app stuck at "Omni will relaunch..." and never quitting. _exit
/// terminates at the kernel level WITHOUT running any of those destructors - no GPU sync, no race, no
/// hang - which is safe here: we cancel indexing first, SQLite is WAL-crash-safe, and defaults are
/// flushed. Covers every quit path (Cmd-Q, AppleEvent, and the updater's NSApp.terminate) uniformly.
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        // A transcript edited and not saved, the one thing here a quit would lose: every other way of
        // closing a document asks (OCRSession.reviewUnsavedEdits), and the hard exit below would not.
        if let ocr = OCRSession.current, ocr.hasUnsavedEdits {
            ocr.reviewUnsavedEdits { proceed in
                if proceed { Self.finishQuit() } else { sender.reply(toApplicationShouldTerminate: false) }
            }
            return .terminateLater
        }
        Self.finishQuit()
    }

    @MainActor private static func finishQuit() -> Never {
        AppModel.shared?.quiesceForQuit()       // stop indexing so no new MLX work starts mid-exit
        AppModel.shared?.flushHistoryForQuit()  // the search history's file, written before the exit
        UserDefaults.standard.synchronize()     // persist settings/roots before the hard exit
        _exit(0)                                 // immediate; skips the MLX C++ destructors (no GPU-sync hang/crash)
    }

    /// The red button HIDES the window; it does not quit. Omni keeps serving over HTTP, keeps its
    /// MCP endpoint up and keeps answering skills while no window is open, so closing the window is
    /// a "put it away", the way it is in Chrome and Mail - not a request to stop the service. Quit
    /// is still Cmd-Q, which is the one gesture that means it.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// QUIT QUITS, SHEET OR NOT. AppKit's `terminate:` does nothing while a window has a sheet
    /// attached - no delegate call, no beep, the Quit item still enabled (probed with a bare
    /// NSApplication: it returned with the sheet up, and ran once the sheet was ended) - so Cmd-Q,
    /// the menu, the Dock's Quit and a logout were all ignored while the Go to Folder or "Linked
    /// with" sheet was open (full test 2026-11-03). The obvious ways round it do not work here:
    /// SwiftUI runs its own NSApplication subclass (`AppKitApplication`, read back from the running
    /// app) and ignores Info.plist's NSPrincipalClass; it does not run a menu command's action while
    /// that command's window shows a sheet; and a sheet ended from AppKit is presented again, since
    /// SwiftUI's state still says it is shown (logged: ended, then attached again). So `terminate:`
    /// on the app's own class - the one call every quit makes - asks each sheet's owner to close it
    /// (`dismissSheetsForQuit`), and runs once none is attached: at most a second and a half later.
    /// Nothing a sheet holds outlives a quit anyway.
    static let dismissSheetsForQuit = Notification.Name("io.hanxiao.omni.dismissSheetsForQuit")

    private static func letQuitEndSheets() {
        guard let app = NSApp, let cls = object_getClass(app) else { return }
        let sel = #selector(NSApplication.terminate(_:))
        guard let method = class_getInstanceMethod(cls, sel) else { return }
        typealias Terminate = @convention(c) (AnyObject, Selector, AnyObject?) -> Void
        nonisolated(unsafe) let original = unsafeBitCast(class_getMethodImplementation(cls, sel), to: Terminate.self)
        let closingSheets: @convention(block) (AnyObject, AnyObject?) -> Void = { app, sender in
            nonisolated(unsafe) let app = app, sender = sender
            MainActor.assumeIsolated {
                // The save prompt of a quit or a close is up, or its save panel: that answer decides. A
                // second quit ending them as Cancel and running on took the app out with the edit unsaved.
                if OCRSession.current?.reviewingEdits == true { return }
                func sheetsOpen() -> Bool { NSApp.windows.contains { $0.attachedSheet != nil } }
                guard sheetsOpen() else { return original(app, sel, sender) }
                NotificationCenter.default.post(name: dismissSheetsForQuit, object: nil)
                let deadline = Date().addingTimeInterval(1.5)
                func attempt() {
                    if sheetsOpen(), Date() < deadline {
                        DispatchQueue.main.asyncAfter(deadline: .now() + 0.05) { MainActor.assumeIsolated { attempt() } }
                    } else {
                        // What is still up has no SwiftUI owner to ask: the update prompt, the OCR
                        // save panel. Ended as Cancel, and terminate: follows in this same turn, so
                        // nothing can present it again. Left attached, terminate: did nothing at
                        // all: run with an NSAlert sheet and with an NSSavePanel, the app was
                        // still there 12 s after the quit.
                        for w in NSApp.windows { if let s = w.attachedSheet { w.endSheet(s, returnCode: .cancel) } }
                        original(app, sel, sender)
                    }
                }
                attempt()
            }
        }
        class_replaceMethod(cls, sel, imp_implementationWithBlock(closingSheets), method_getTypeEncoding(method))
    }

    /// The quit Apple event - the Dock's Quit, a logout or restart, `quit app "Omni"` - goes
    /// through `terminate:` too. AppKit's own handler checked for the sheet itself and answered
    /// "User canceled" (-128) without calling it.
    @objc func handleQuitEvent(_ event: NSAppleEventDescriptor, withReplyEvent reply: NSAppleEventDescriptor) {
        MainActor.assumeIsolated { NSApp.terminate(nil) }
    }


    /// ...and clicking the Dock icon (or picking the app in the Window menu, or opening it again
    /// from Spotlight) brings it back. `hasVisibleWindows` is false exactly in the case this
    /// exists for: the window was closed but the process is still running.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag { Self.showMainWindow() }
        return true
    }

    /// Services > Search in Omni: the selected text becomes the search, as if typed into the box.
    @objc func searchOmni(_ pboard: NSPasteboard, userData: String?, error: AutoreleasingUnsafeMutablePointer<NSString?>) {
        guard let text = pboard.string(forType: .string)?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
        MainActor.assumeIsolated {
            Self.showMainWindow()
            guard let model = AppModel.shared else { return }
            model.applyParsedQuery(String(text.prefix(1000)))
            model.search()
        }
    }

    /// Order the main window back to the front. The window is kept alive rather than recreated -
    /// `isReleasedWhenClosed = false` is set on it when it is first tuned - so its state, its
    /// sidebar width and its current search all survive a close.
    @MainActor static func showMainWindow() {
        NSApp.setActivationPolicy(.regular)
        let window = NSApp.windows.first { $0.toolbar != nil }
            ?? NSApp.windows.first { $0.canBecomeMain }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    // UI debug tap (OMNI_UI_DEBUG=1 only): on SIGUSR2, dump a window self-render and the toolbar
    // item frames to /tmp. Exists because ATTACHING lldb to evaluate the same questions crashes
    // the live app (expression evaluation re-enters SwiftUI mid-commit); an in-process dump on the
    // app's own main queue is safe. Inert in normal runs - the source is never installed.
    private var uiDebugSource: DispatchSourceSignal?
    /// Name of the cross-process nudge a redundant launch sends before it exits, so the surviving
    /// instance comes forward even if its window is hidden. `NSRunningApplication.activate()` is
    /// NOT a reopen (the same fact the chaos suite records), so activation alone leaves a
    /// close-to-hide window hidden and the double-click appears to do nothing.
    static let reopenNotification = Notification.Name("io.hanxiao.omni.reopen")

    /// ONE INSTANCE PER INDEX, enforced here as well as in Info.plist.
    ///
    /// This is the ONLY enforcement: `INFOPLIST_KEY_LSMultipleInstancesProhibited` does not work,
    /// because Xcode's INFOPLIST_KEY_ mechanism honours only Apple's whitelisted keys and silently
    /// drops the rest (verified by reading it back out of the built Info.plist - absent). It would
    /// not have been sufficient regardless: running the executable directly bypasses LaunchServices
    /// entirely, and that is how a second copy gets started in practice - a terminal launch for a
    /// debug dump, then a normal double-click.
    ///
    /// Two copies share one index directory and the second loses: the vector sidecar is flock'd
    /// exclusively, so it silently falls back to a private scratch mapping and its window is a
    /// degraded twin of the first.
    ///
    /// EXEMPT WHEN `-omni.dbDir` IS SET. That argument means the caller brought its own index -
    /// every UI-test suite passes it - and two instances on two indexes contend over nothing. The
    /// guard exists to stop two copies fighting over ONE index, not to stop two copies existing.
    /// BOTH WAYS: a running copy that was started with it is no survivor either
    /// (`AppModel.isIsolatedRun(pid:)`), or a normal launch stands down for a test instance.
    ///
    /// Runs in `applicationWillFinishLaunching`, before the store is opened, so the redundant
    /// process exits without ever touching the index.
    /// The other running copies of this app, and those of them on this copy's index: the ones a
    /// launch stands down for. Also what the perf-script step `copies` logs.
    static func otherCopies() -> (running: [NSRunningApplication], sharing: [NSRunningApplication]) {
        guard let id = Bundle.main.bundleIdentifier else { return ([], []) }
        let mine = ProcessInfo.processInfo.processIdentifier
        let running = NSRunningApplication.runningApplications(withBundleIdentifier: id)
            .filter { $0.processIdentifier != mine && !$0.isTerminated }
        return (running, running.filter { !AppModel.isIsolatedRun(pid: $0.processIdentifier) })
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        omniPerfLog("launch will-finish-launching model-built=\(AppModel.shared != nil)")
        Self.letQuitEndSheets()
        // The ARGUMENT domain, for the same reason as AppModel.isolatedByLaunchArgument: reading
        // the key itself meant a user who moved their index in Settings lost the single-instance
        // guard too, so two copies could fight over the one index it is here to protect.
        guard !AppModel.isolatedByLaunchArgument, let survivor = Self.otherCopies().sharing.first else { return }
        DistributedNotificationCenter.default().postNotificationName(
            Self.reopenNotification, object: nil, deliverImmediately: true)
        survivor.activate()
        NSApp.terminate(nil)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        MainActor.assumeIsolated {
            AppModel.shared?.sweepTemporaryFilesOnce()
            ProfilingService.retireOldConsent()
            ProfilingService.shared.flush()   // a benchmark's report that has not arrived yet
        }
        // Services > Search in Omni, for text selected in any app (Info.plist NSServices).
        NSApp.servicesProvider = self
        NSAppleEventManager.shared().setEventHandler(self, andSelector: #selector(handleQuitEvent(_:withReplyEvent:)),
                                                     forEventClass: AEEventClass(kCoreEventClass),
                                                     andEventID: AEEventID(kAEQuitApplication))
        // The other half of the single-instance guard: a redundant launch nudges us before it
        // exits, and this is what turns that into a visible window.
        DistributedNotificationCenter.default().addObserver(
            forName: Self.reopenNotification, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { Self.showMainWindow() }
            }
        // THE STALL DETECTOR STARTS HERE, NOT FROM A `.task` ON THE WINDOW'S CONTENT. It lived
        // there and never ran: a probe placed as the first statement of that task - writing
        // unconditionally to stderr, then to a file - produced nothing across repeated launches,
        // while sibling `.task` modifiers in the same chain (`-omni.ocrOpen`, `-omni.query`) run
        // every time. So `-omni.hangwatch YES` silently did nothing, which matters because the
        // stall figures quoted in CLAUDE.md came from this instrument.
        // `-omni.stderrFile <path>` sends the app's OWN diagnostics somewhere a shell can read
        // them. Under XCUITest stderr goes into the test bundle's log and is not recoverable, so a
        // chaos run could be asked "did it survive" but never "did it complain" - the whole of the
        // store's `[omni] ...` reporting, every coverage refusal and every abandoned reclaim, was
        // invisible to exactly the runs most likely to provoke them.
        if let logPath = UserDefaults.standard.string(forKey: "omni.stderrFile"), !logPath.isEmpty {
            FileManager.default.createFile(atPath: logPath, contents: nil)
            freopen(logPath, "a", stderr)
            setvbuf(stderr, nil, _IOLBF, 0)   // line-buffered: a crash must not eat the last lines
        }
        if UserDefaults.standard.bool(forKey: "omni.hangwatch") {
            let ms = UserDefaults.standard.integer(forKey: "omni.hangwatchMs")
            // `-omni.hangwatchFile <path>` because under XCUITest the app's stderr goes into the
            // test bundle's log and is not readable from a shell - so the one question worth asking
            // during a chaos run ("was the main thread blocked when the driver timed out?") could
            // not be asked at all.
            HangWatch.start(reportAbove: ms > 0 ? Double(ms) / 1000 : 0.25,
                            file: UserDefaults.standard.string(forKey: "omni.hangwatchFile"))
        }
        guard ProcessInfo.processInfo.environment["OMNI_UI_DEBUG"] == "1" else { return }
        signal(SIGUSR2, SIG_IGN)
        let src = DispatchSource.makeSignalSource(signal: SIGUSR2, queue: .main)
        src.setEventHandler { MainActor.assumeIsolated { Self.dumpUIDebug() } }   // queue is .main
        src.resume()
        uiDebugSource = src
    }
    @MainActor private static func dumpUIDebug() {
        guard let w = NSApp.windows.first(where: { $0.toolbar != nil }),
              let frame = w.contentView?.superview else { return }
        var lines = ["window \(NSStringFromRect(w.frame))"]
        for it in w.toolbar?.items ?? [] {
            let r = it.view.map { $0.convert($0.bounds, to: nil) } ?? .zero
            lines.append("\(it.itemIdentifier.rawValue) frame=\(NSStringFromRect(r))")
            // The search item has no `view`: its field is where its width is.
            if let s = it as? NSSearchToolbarItem {
                let f = s.searchField
                lines.append("   field=\(NSStringFromRect(f.convert(f.bounds, to: nil))) preferred=\(s.preferredWidthForSearchField) first=\(w.firstResponder === f.currentEditor() || w.firstResponder === f)")
            }
            for c in it.view?.constraints ?? [] {
                lines.append("   constraint: \(c)")
            }
        }
        // View-controller tree, with each split item's separator style. The titlebar hairline is
        // owned by NSSplitViewItem, not by the window, so this is the only way to see who is
        // still drawing one.
        func walk(_ vc: NSViewController?, _ depth: Int) {
            guard let vc else { return }
            var note = ""
            if let svc = vc as? NSSplitViewController {
                note = " items=" + svc.splitViewItems.map { "\($0.titlebarSeparatorStyle.rawValue)" }.joined(separator: ",")
            }
            lines.append(String(repeating: "  ", count: depth) + "\(type(of: vc))\(note)")
            for c in vc.children { walk(c, depth + 1) }
        }
        lines.append("-- vc tree, window sep=\(w.titlebarSeparatorStyle.rawValue)")
        walk(w.contentViewController, 0)
        // Every view thinner than 3pt, in window coordinates. The toolbar/header hairline is drawn
        // by SOMETHING; this is how to find out by what instead of guessing.
        lines.append("-- thin views (h<3), window coords")
        func thin(_ v: NSView) {
            let r = v.convert(v.bounds, to: nil)
            if r.height < 3 && r.width > 100 {
                var chain: [String] = []
                var a: NSView? = v.superview
                while let x = a { chain.append("\(type(of: x))"); a = x.superview }
                lines.append("  \(type(of: v)) \(NSStringFromRect(r)) hidden=\(v.isHidden) alpha=\(v.alphaValue)")
                lines.append("    up: " + chain.joined(separator: " < "))
            }
            for c in v.subviews { thin(c) }
        }
        if let root = w.contentView?.superview { thin(root) }
        try? lines.joined(separator: "\n").write(toFile: "/tmp/omni-debug-toolbar.txt", atomically: true, encoding: .utf8)
        if let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
            frame.cacheDisplay(in: frame.bounds, to: rep)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: "/tmp/omni-debug-shot.png"))
        }
    }
}

@main
struct OmniApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @State private var model = AppModel()
    /// Owned by the App rather than by ContentView so the File menu can act on it. Menu commands
    /// are the only place a keyboard shortcut actually fires on macOS.
    @State private var ocr = OCRSession()
    /// Go to Folder's sheet. Held by the App because the MENU opens it, and a command lives in the
    /// scene rather than in any view.
    @State private var showGoToFolder = false

    var body: some Scene {
        Window(Text(verbatim: "Omni"), id: "main") {
            ContentView()
                .environment(model)
                .environment(ocr)
                .sheet(isPresented: $showGoToFolder) {
                    GoToFolderSheet().environment(model)
                }
                .onReceive(NotificationCenter.default.publisher(for: AppDelegate.dismissSheetsForQuit)) { _ in
                    showGoToFolder = false
                    model.activeSheet = nil; model.showPhotoPicker = false; model.showPhotoDenied = false
                    model.remoteError = nil; model.pendingDisable = nil   // alerts are sheets too
                }
                .onAppear {
                    ocr.willRun = { [weak model] in model?.beginOCRRun() }
                    ocr.didFinishRun = { [weak model] in model?.endOCRRun() }
                    ocr.onModelResident = { [weak model] on in model?.setOCRResident(on) }
                }
                // The toggle is what loads and offloads the model: it is a 4.53 GB add-on that
                // should not be resident while the user is searching.
                .onChange(of: model.ocrMode) { _, on in on ? ocr.activate() : ocr.deactivate() }
                // A test seam, the same shape: `-omni.openSettings <tab>` opens Settings at that pane
                // (SettingsView reads the tab), so its screenshot needs no keystrokes sent across.
                .modifier(OpenSettingsSeam())
                // A test seam, not a feature. XCUITest passes `-omni.ocrOpen <path>[:<path>…]` so a
                // UI test can put a document in front of the workspace without driving an open
                // panel across a process boundary. Launch arguments land in NSUserDefaults'
                // ARGUMENT domain, which is process-local and never written back, so a normal
                // launch never sees this.
                .task {
                    let key = UserDefaults.standard.string(forKey: "omni.ocrOpen") ?? ""
                    guard !key.isEmpty else { return }
                    model.ocrMode = true
                    if let mode = UserDefaults.standard.string(forKey: "omni.ocrMode").flatMap(OCRSession.ViewMode.init(rawValue:)) {
                        ocr.mode = mode
                    }
                    // `::` separates DROPS, so a test can open a file that is already open.
                    for drop in key.components(separatedBy: "::") {
                        ocr.open(urls: drop.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
                    }
                }
                // The same seam for CLICKING THE PAGE RAIL. `-omni.ocrClickPages 3,17,5` walks
                // those pages once enough of them are transcribed to be selectable, through
                // `select` - the exact call a click on a thumbnail makes, so what it costs is what
                // a click costs. It exists because the stall being chased here only appears under
                // a real click and the investigation had no way to produce one: reading a log the
                // user generated is a slow loop, and a screenshot-and-cliclick loop drives the
                // pointer across whatever else is on their screen.
                .task {
                    let spec = UserDefaults.standard.string(forKey: "omni.ocrClickPages") ?? ""
                    let pages = spec.split(separator: ",").compactMap { Int($0) }
                    guard !pages.isEmpty else { return }
                    while ocr.completedPages <= pages.max()! {
                        try? await Task.sleep(for: .milliseconds(500))
                        if Task.isCancelled { return }
                    }
                    for page in pages {
                        try? await Task.sleep(for: .milliseconds(900))
                        UIProbe.count("SEAM.click(\(page))")
                        ocr.select(page)
                    }
                }
                // The same seam for a QUERY, and it exists because XCUITest cannot get text into
                // the toolbar's search field: the field reports exists / enabled / hittable true
                // and `typeText` lands nowhere, so a test that needs RESULTS on screen could only
                // skip. Worth knowing that `ChaosUITests` types into that same field and asserts
                // only that the app is still alive, so it very likely never typed either.
                //
                // This goes through `applyParsedQuery`, the same door a typed query uses, so the
                // chips, the qualifier bar and the store filter are all built exactly as they
                // would be - a seam that bypassed the parser would prove nothing about search.
                .task {
                    let query = UserDefaults.standard.string(forKey: "omni.query") ?? ""
                    guard !query.isEmpty else { return }
                    // Wait for the engine: a query fired at launch, before the model is resident,
                    // returns nothing and the test reads as a product failure.
                    for _ in 0 ..< 600 {
                        if model.phase == .ready { break }
                        try? await Task.sleep(for: .milliseconds(100))
                    }
                    model.applyParsedQuery(query)
                    model.search()
                }
                .frame(minWidth: 820, minHeight: 520)
                .task { Updater.checkOnLaunchIfDue() }   // silent once-a-day check; prompts only if newer
        }
        // The size the results were laid out for: the default columns fit 1,280 pt (ui.md, "Search
        // rows against the sidebar"), and at 1,000 the first search pushed Search by File and Share
        // into the toolbar's overflow and cut off the Folder column (review 2026-11-01). A smaller
        // screen gets the window clamped to it, as any window is.
        .defaultSize(width: 1280, height: 800)
        .windowResizability(.contentMinSize)
        .commands { OmniCommands(model: model, ocr: ocr, showGoToFolder: $showGoToFolder) }

        Settings {
            SettingsView().environment(model)
        }
    }
}

/// The menu bar, in its own body. Declared inline in the App's body, every value a menu item reads
/// (the selection's `menuSelection` on each arrow press, the bookmark state, Back and Forward) re-ran
/// the App's body, and with it the window's root view and the toolbar: one whole-window render per
/// selection change (counted per perf-script step, 2026-10-26). Here they re-run the menus alone.
/// Discoverability surface for the keyboard interactions (Help > Cmd-/). A small native SwiftUI
/// window with an aligned action/keycap grid - reused (not re-created) on repeat invocations.
/// Its own type, so that the perf script reaches the window too: it cannot know it by a title that is translated.
@MainActor enum ShortcutsWindow {
    private(set) static var window: NSWindow?

    static func show() {
        if let w = window {
            w.makeKeyAndOrderFront(nil); NSApp.activate(ignoringOtherApps: true); return
        }
        let win = NSWindow(contentViewController: NSHostingController(rootView: ShortcutsView()))
        win.title = String(localized: "Keyboard Shortcuts", comment: "Title of the window that lists Omni's keyboard shortcuts (Help > Omni Keyboard Shortcuts)")
        win.styleMask = [.titled, .closable]
        win.isReleasedWhenClosed = false      // keep the retained instance so reopening is instant
        win.center()
        window = win
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }
}

private struct OmniCommands: Commands {
    let model: AppModel
    let ocr: OCRSession
    @Binding var showGoToFolder: Bool

    var body: some Commands {
        // About, then the update check, in Apple's order and with its separator. NO
        // BENCHMARK HERE. The app menu holds what the APP is - identity, updates, settings,
        // quitting - not a job that pins this Mac for minutes; it sat one slip below About,
        // and its real home is Settings > Performance, where it still is (in developer mode).
        CommandGroup(replacing: .appInfo) {
            Button("About Omni") { showAbout() }
            Link("Sponsor Omni", destination: AboutView.sponsor)
            Divider()
            Button("Check for Updates\u{2026}") { Updater.check(userInitiated: true) }
        }
        // Cmd-V/C/A are routed: when a text field is being edited they do the standard text
        // paste/copy/select-all; otherwise they act on the search results - Cmd-V searches by a
        // FILE or IMAGE on the clipboard, Cmd-C copies the selected files (Finder-style, with
        // their paths as text for a text field; see AppModel.copySelectedFiles), Cmd-A selects
        // every result. Replacing .pasteboard means re-declaring Cut too (plain responder forward).
        CommandGroup(replacing: .pasteboard) {
            Button("Cut") { NSApp.sendAction(#selector(NSText.cut(_:)), to: nil, from: nil) }
                .keyboardShortcut("x", modifiers: .command)
            Button("Copy") { copyCommand() }
                .keyboardShortcut("c", modifiers: .command)
            Button("Paste") { pasteCommand() }
                .keyboardShortcut("v", modifiers: .command)
            Button("Select All") { selectAllCommand() }
                .keyboardShortcut("a", modifiers: .command)
            // COPYING IS AN EDIT COMMAND. This sat in File, under the transcription items,
            // because that is where the rest of the OCR block grew - but a menu is read by
            // what a command IS, not by which feature added it, and every Mac app puts a copy
            // beside the other copies. Same chord, same condition.
            if model.ocrMode {
                Divider()
                Button("Copy Markdown") { ocr.copyMarkdownToPasteboard() }
                    .keyboardShortcut("c", modifiers: [.command, .shift])
                    .disabled(!ocr.hasCompletedPages)
            }
        }
        // The primary actions on the selected result, reachable from the menu bar and keyboard
        // with visible shortcut hints (previously double-click / context-menu only).
        CommandGroup(after: .newItem) {
            // The OCR toggle's tooltip names this chord, so the menu bar has to own it:
            // a key equivalent declared only on a toolbar button never fires on macOS, and
            // an advertised-but-dead shortcut is worse than none.
            Button(model.ocrMode ? "Back to Search" : "Transcribe a Document") {
                model.ocrMode.toggle()
            }
            .keyboardShortcut("o", modifiers: [.command, .option])
            // APPLE'S FILE ORDER: open, close, save, share - then the commands that run the
            // document. It used to read open, save, copy, share, find next, find previous,
            // pause, stop, close: Close at the far end from Open, a copy among the saves, and
            // the two Find items in the wrong menu entirely. Every chord is unchanged.
            if model.ocrMode {
                Button("Open Document\u{2026}") { ocr.chooseAndOpen() }
                    .keyboardShortcut("o", modifiers: .command)
                Button("Close Document") { ocr.clear() }
                    .keyboardShortcut("w", modifiers: [.command, .shift])
                    .disabled(!ocr.hasPages)
                Divider()
                Button("Save Markdown\u{2026}") { ocr.exportMarkdown() }
                    .keyboardShortcut("s", modifiers: .command)
                    .disabled(!ocr.hasCompletedPages)
                // Same system share sheet the results carry, and like Finder's Share it takes
                // no key equivalent.
                ShareLink(item: TranscriptFile(name: ocr.suggestedFileName,
                                               markdown: { ocr.documentMarkdown }),
                          preview: SharePreview(ocr.documentName,
                                                image: Image(systemName: "doc.plaintext"))) {
                    Text("Share\u{2026}")
                }
                .disabled(!ocr.hasCompletedPages)
                Divider()
                // Pause had no menu item and no key equivalent - it existed only as a button
                // on the floating readout, which is the chrome that withdraws a few seconds
                // after a run. So the one gesture that hands the GPU back POLITELY, keeping the
                // queue, was the hard one to reach, while Stop - which discards the queue - had
                // Cmd-. Same argument as the context-menu items promoted in the menu-bar audit.
                Button(ocr.isPaused ? "Resume Transcribing" : "Pause Transcribing") {
                    ocr.isPaused ? ocr.resume() : ocr.pause()
                }
                .keyboardShortcut(".", modifiers: [.command, .option])
                .disabled(!ocr.isBusy)
                Button("Stop Transcribing") { ocr.cancel() }
                    .keyboardShortcut(".", modifiers: .command)
                    .disabled(!ocr.isBusy)
            }
            Divider()
            // Open / Reveal / Copy / Move to Trash act on the WHOLE selection. Quick Look and
            // Find similar are single-item, so they are disabled when several results are selected
            // (the context menu hides them outright there).
            // `menuSelection`, not the selection: see AppModel.MenuSelection.
            let sel = model.menuSelection
            let multi = sel.pathsCount > 1
            // Cmd-O has one owner at a time: in OCR mode it opens a document to transcribe
            // (above), so the results version gives the chord up - it does not merely disable
            // itself. A DISABLED item still owns its key equivalent, and AppKit resolves the
            // duplicate by stripping the equivalent from the other one, which showed up as
            // "Open Document..." rendering with no shortcut at all and Cmd-O doing nothing.
            Button("Open") { model.openSelected() }
                .keyboardShortcut(model.ocrMode ? nil : KeyboardShortcut("o", modifiers: .command))
                .disabled(!sel.hasSelection || model.ocrMode)
            // Not in OCR mode: the selection is a search result that is not on screen. Quick Look had
            // no presenter there and opened by itself on the way back; Trash binned the unseen file.
            Button("Quick Look") { model.toggleQuickLook() }
                .keyboardShortcut("y", modifiers: .command)
                .disabled(!sel.hasSelection || multi || model.ocrMode)
            Button(sel.reveal) { model.revealSelected() }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!sel.hasSelection)
            // The menu bar owns these shortcuts too: keyboard equivalents declared only
            // inside a closed context menu never fire on macOS, so the app's own Shortcuts
            // window was advertising a dead Option-Cmd-F. The context-menu items remain as
            // click targets naming the same chords.
            Button("Find Similar") { model.findSimilarSelected() }
                .keyboardShortcut("f", modifiers: [.command, .option])
                .disabled(!sel.hasSelection || multi)
            Button(multi ? "Copy \(sel.pathsCount) Paths" : "Copy Path") { model.copySelectedPaths() }
                .keyboardShortcut("c", modifiers: [.command, .option])
                .disabled(!sel.hasSelection)
            // Native share picker over the whole selection, mirroring the context menu. Like
            // Finder's Share it carries no key equivalent; disabled with nothing selected. A
            // button, not a ShareLink: a ShareLink holds the selected URLs, so every arrow press
            // rebuilt the menu bar to carry the new ones. The picker builds them when it opens.
            Button("Share\u{2026}") { SelectionShare.present(model.selectedURLsOrdered) }
                .disabled(!sel.hasSelection)
            // Move to Trash (reversible). Cmd-Delete is routed: in a text field it stays the
            // editor's delete-to-line-start, so typing in the search box can never trash files.
            Button(sel.removalTitle) { moveToTrashCommand() }
                .keyboardShortcut(.delete, modifiers: .command)
                .disabled(!sel.hasSelection || model.ocrMode)
            Divider()
            // Search-level actions in one group: start a search from a file, save the
            // current one. (A lone item between two separators reads as over-separation.)
            Button("Search by File\u{2026}") { model.searchByFilePanel() }
                .keyboardShortcut("o", modifiers: [.command, .shift])
                .disabled(model.phase != .ready)
            // Bookmark the current search. The menu bar owns the Cmd-D shortcut (always present,
            // just disabled when there's nothing to save) so it works even when the toolbar star
            // is hidden; the toolbar button is a click target that names the same shortcut.
            Button(model.currentSearchIsBookmarked ? "Remove Bookmark" : "Bookmark Search") {
                model.toggleBookmarkCurrentSearch()
            }
            .keyboardShortcut("d", modifiers: .command)
            .disabled(!model.hasActiveSearch)
            // Linked Macs (docs/notes/link.md): the first link starts here, before the sidebar
            // has a Linked Macs section to offer it.
            Button("Link a Mac\u{2026}") { model.link.openWindow() }
                .disabled(model.phase != .ready)
            Divider()
            // EVERYTHING BELOW WAS CONTEXT-MENU OR TOOLBAR ONLY. A feature reachable by
            // right-click alone is a feature most people never find, and it cannot be given a
            // working key equivalent either - a chord declared inside a closed context menu
            // never fires on macOS.
            // Both directions between the two modes, in the menu bar as well as in the
            // context menus - a feature reachable only by right-click is one most people never
            // find, and only the menu bar can carry a working key equivalent.
            Button(Transcribe.title(sel.transcribable)) {
                Transcribe.send(model.selectedPathsForMenu, model: model, ocr: ocr)
            }
            .keyboardShortcut("t", modifiers: [.command, .option])
            .disabled(sel.transcribable == 0)
            Divider()
            Button("Generate Tags") { model.requestTags(Array(model.selectedPaths)) }
                .disabled(!sel.hasSelection || !model.canGenerateTags || !sel.taggable)
            Button("Search in This Folder") { model.enterFolder(model.filterFolder) }
                .disabled(model.filterFolder == nil)
            Button("Show Map") { if let f = model.filterFolder { model.showMap(of: f) } }
                .disabled(model.filterFolder == nil)
            Button(ignoreFolderTitle) {
                if let p = model.selection { model.ignoreEnclosingFolder(ofPath: p) }
            }
            .disabled(model.menuSelection.enclosingFolder.map { !model.canIgnoreFolder($0) } ?? true)
            Divider()
            // THE LIBRARY'S OWN COMMANDS, LAST. These two were attached after the View menu's
            // toolbar group, which put "Index" and "Pause indexing" under Show Toolbar and
            // Customize Toolbar - View is where a window's appearance is changed, and building
            // the index is not an appearance. They sit with the serving switch instead: the
            // two things Omni does in the background, in the menu that owns the library.
            //
            // Cmd-Shift-I, not Cmd-R: in a file browser Cmd-R reads as Finder's Show Original /
            // Reload, so it is reserved (Reveal uses Cmd-Shift-R above).
            Button(model.isPaused ? String(localized: "Resume Indexing", comment: "File menu: indexing was paused; carry on")
                   : (!model.hasIndexedFiles ? Verb.index : String(localized: "Update Index", comment: "File menu: bring the index up to date with the files now"))) { model.resumeIndexing() }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                .disabled(model.isIndexing || !model.canIndex)
            Button("Pause Indexing") { model.userPauseIndexing() }
                .disabled(!model.canPauseIndexing || model.isPaused)
            // The serving switch, same one as Settings and the toolbar toggle.
            Toggle("Serve over HTTP", isOn: Binding(get: { model.serving.isOn },
                                                    set: { model.serving.enabled = $0 }))
                .disabled(model.serving.pausedForBenchmark)
        }
        // Add to the SYSTEM View menu (which NavigationSplitView already provides with Show
        // Sidebar / Full Screen) instead of declaring a second "View" CommandMenu - otherwise
        // the menu bar shows two "View" menus. Cmd-1 gallery, Cmd-2 list, plus Sort by.
        CommandGroup(after: .sidebar) {
            // Sequoia's View menu lacks the automatic Show/Hide Sidebar item here (Tahoe
            // provides its own - gated so the menu never shows two). Same responder-chain
            // action and Ctrl-Cmd-S chord as the system item.
            // UNCONDITIONAL. This was gated to pre-Tahoe on the belief that macOS 26 supplies
            // its own Show/Hide Sidebar item here; dumping the live menu bar showed the View
            // menu with no sidebar item at all, so on Tahoe the only way to unhide the sidebar
            // was the toolbar button. Same responder-chain action and chord as the system item,
            // so if AppKit ever does add one back this is the same command twice, not a clash.
            Button(model.sidebarShown ? "Hide Sidebar" : "Show Sidebar") { NSApp.sendAction(Selector(("toggleSidebar:")), to: nil, from: nil) }
                .keyboardShortcut("s", modifiers: [.command, .control])
            // Back / Forward used to live here. They are in GO now, where Finder keeps them,
            // and they cannot be in both: two menu items with one key equivalent make AppKit
            // strip the chord from one of them, which shows up as Cmd-[ silently doing nothing.
            // The toolbar chevrons still name the same chords; the Go menu owns them.
            // Inline Picker so the active mode gets a checkmark (Finder-style); the Cmd-1/Cmd-2
            // shortcuts ride on the items.
            Picker("View", selection: Binding(get: { model.viewMode }, set: { model.viewMode = $0 })) {
                Text("as Gallery").keyboardShortcut("1", modifiers: .command).tag(ResultViewMode.grid)
                Text("as List").keyboardShortcut("2", modifiers: .command).tag(ResultViewMode.list)
            }
            .pickerStyle(.inline)
            .labelsHidden()
            Picker("Sort By", selection: Binding(get: { model.sortOrder }, set: { model.sortOrder = $0 })) {
                ForEach(SortOrder.allCases) { Text($0.title).tag($0) }
            }
        }
        // FINDER HAS A GO MENU AND WE DID NOT. Dumped both menu bars through the accessibility
        // API and compared them item by item rather than from memory: Back and Forward were
        // buried in View, there was no way up a level, no way to jump to an indexed root, and
        // no Go to Folder at all. Finder's order is kept - navigation, then places, then the
        // typed path - so the muscle memory transfers.
        CommandMenu("Go") {
            Button("Back") { model.goBack() }
                .keyboardShortcut("[", modifiers: .command)
                .disabled(!model.canGoBack)
            Button("Forward") { model.goForward() }
                .keyboardShortcut("]", modifiers: .command)
                .disabled(!model.canGoForward)
            // Finder's chord for this exact action, on the exact same meaning.
            Button("Enclosing Folder") { model.enterFolder(model.enclosingFolder) }
                .keyboardShortcut(.upArrow, modifiers: .command)
                .disabled(model.enclosingFolder == nil)
            Divider()
            // Finder lists Documents / Desktop / Downloads here; ours are whatever the user
            // added, which is the same idea with the right contents for this app.
            ForEach(Array(model.roots.enumerated()), id: \.element) { i, url in
                Button(SpecialFolder.name(for: url)) { model.enterFolder(url) }
                    // Cmd-1..9 belong to the view modes, so the roots take Ctrl-Cmd-1..9.
                    .keyboardShortcut(i < 9 ? KeyboardShortcut(KeyEquivalent(Character("\(i + 1)")),
                                                               modifiers: [.command, .control]) : nil)
            }
            if !model.photoSources.isEmpty {
                Divider()
                ForEach(model.photoSources) { source in
                    Button(source.shownTitle) { model.enterPhotoSource(source) }
                }
            }
            Divider()
            // Off in OCR mode: there ⇧⌘G is Find Previous (Edit menu), the same pair every find
            // bar uses, and two enabled items on one shortcut left AppKit to pick by menu order.
            Button("Go to Folder\u{2026}") { showGoToFolder = true }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(model.phase != .ready || model.ocrMode)
        }
        // Focus the toolbar search field (.searchable doesn't bind ⌘F on its own).
        // THE WHOLE FIND GROUP, in the menu Mac users look in for it. Find focuses the
        // toolbar search field (`.searchable` does not bind Cmd-F on its own); Find Next and
        // Find Previous step the transcript's matches and used to sit in File, four items
        // below Save, where nobody looks for Cmd-G. "Search for Selected Text" is this app's
        // Use Selection for Find, so it joins them.
        CommandGroup(after: .textEditing) {
            Button("Find") {
                guard let w = NSApp.keyWindow ?? NSApp.mainWindow,
                      let item = w.toolbar?.items.compactMap({ $0 as? NSSearchToolbarItem }).first else { return }
                w.makeFirstResponder(item.searchField)
            }
            .keyboardShortcut("f", modifiers: .command)
            Button("Find Next") { ocr.stepMatch(by: 1) }
                .keyboardShortcut("g", modifiers: .command)
                .disabled(!model.ocrMode || ocr.matchCount == 0)
            Button("Find Previous") { ocr.stepMatch(by: -1) }
                .keyboardShortcut("g", modifiers: [.command, .shift])
                .disabled(!model.ocrMode || ocr.matchCount == 0)
            Button("Search for Selected Text") { searchForTranscriptSelection() }
                .keyboardShortcut("e", modifiers: [.command, .option])
                .disabled(!model.ocrMode)
        }
        CommandGroup(replacing: .help) {
            Button("Omni Website") { NSWorkspace.shared.open(URL(string: "https://hanxiao.io/omni")!) }
            Button("Omni Keyboard Shortcuts") { ShortcutsWindow.show() }
                .keyboardShortcut("/", modifiers: .command)
        }
    }

    /// Names the folder it would exclude, the way the context menu does, so the menu bar item is
    /// not a vague "Ignore folder" with no indication of which.
    private var ignoreFolderTitle: String {
        guard let folder = model.menuSelection.enclosingFolder, model.canIgnoreFolder(folder) else {
            return String(localized: "Ignore Enclosing Folder", comment: "File menu item, shown disabled when the selected file's folder cannot be excluded: stop indexing the folder that holds the selected file")
        }
        let name = folder.components(separatedBy: "/").last ?? ""
        return String(localized: "Ignore Folder \u{201C}\(name)\u{201D}", comment: "Menu item: stop indexing the folder that holds the selected file; the placeholder is that folder's name, in quotation marks")
    }

    /// The transcript pane's selection, searched. Reads the FIRST RESPONDER rather than any state
    /// of ours: the text is an `NSTextView`, its selection lives there, and asking AppKit for it is
    /// both simpler and always current. Does nothing when the responder is not that view - which is
    /// also why the item is only enabled in OCR mode.
    private func searchForTranscriptSelection() {
        guard let text = NSApp.keyWindow?.firstResponder as? NSTextView else { NSSound.beep(); return }
        let selected = (text.string as NSString).substring(with: text.selectedRange())
        guard !selected.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            NSSound.beep(); return
        }
        model.searchForText(selected)
    }

    /// Name, version, a link: what the system's About panel showed, in Omni's own window, whose
    /// logo is the developer-mode switch (App/AboutWindow.swift).
    private func showAbout() { AboutWindow.show(model) }

    /// Cmd-V routing. Two guards keep this from hijacking ordinary text editing:
    /// 1. A focused editable text field with text on the clipboard always gets a normal paste - so an
    ///    incidental image flavor (Numbers/Excel cells carry a TIFF rendering alongside their text)
    ///    can't turn a paste into the search box, the Settings ignore editor, or the serving fields
    ///    into an image search.
    /// 2. Search-by-clipboard is a main-window affordance: only the window that owns the search field
    ///    turns a FILE/IMAGE (or, with nothing focused, text) into a search. Other windows (Settings,
    ///    Shortcuts) get the standard paste so their text fields keep working.
    private func pasteCommand() {
        let pb = NSPasteboard.general
        let hasText = pb.string(forType: .string) != nil
        if isTextResponderFocused() && hasText {
            NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
            return
        }
        // OCR mode has to be asked BEFORE the search test: its toolbar carries a search item too
        // (Find in document), so that test is true there as well and a pasted image used to leave
        // the document being read for an image search.
        //
        // Both panes then go through the SAME router as a drop does - paste and drop are one
        // gesture with two names, and the pane only decides what happens at the end.
        let ownsSearch = (NSApp.keyWindow?.toolbar?.items.contains { $0 is NSSearchToolbarItem }) ?? false
        if model.ocrMode || ownsSearch {
            model.pastingFromClipboard = true
            defer { model.pastingFromClipboard = false }
            if DropRouter.handle(pb, model: model, ocr: ocr) { return }
        }
        NSApp.sendAction(#selector(NSText.paste(_:)), to: nil, from: nil)
    }

    /// Cmd-C: copy the selected result paths when the results have focus; otherwise the standard text
    /// copy (so copying inside the search field, Settings, etc. is unchanged).
    private func copyCommand() {
        if !isTextResponderFocused(), model.hasSelection { model.copySelectedFiles() }
        else { NSApp.sendAction(#selector(NSText.copy(_:)), to: nil, from: nil) }
    }

    /// Cmd-A: select every result when not editing text; otherwise the standard select-all.
    private func selectAllCommand() {
        if !isTextResponderFocused(), !model.results.isEmpty { model.selectAllResults() }
        else { NSApp.sendAction(#selector(NSText.selectAll(_:)), to: nil, from: nil) }
    }

    /// Cmd-Delete: move the selected results to the Trash - but ONLY when the results have focus.
    /// In a text field it stays the editor's delete-to-beginning-of-line, so Cmd-Delete while typing
    /// in the search box can never trash files.
    private func moveToTrashCommand() {
        if !isTextResponderFocused(), model.hasSelection { model.moveSelectedToTrash() }
        else { NSApp.sendAction(Selector("deleteToBeginningOfLine:"), to: nil, from: nil) }
    }

    /// True when a text field/editor is first responder (the search box's field editor is an editable
    /// NSTextView), so a plain-text paste goes into it rather than starting a search.
    private func isTextResponderFocused() -> Bool {
        guard let fr = NSApp.keyWindow?.firstResponder else { return false }
        if let tv = fr as? NSTextView { return tv.isEditable }
        return fr is NSTextField
    }
}

/// The keyboard-shortcuts reference (Help > Omni Keyboard Shortcuts, Cmd-/): the action, and its
/// keys as key-caps, the native macOS reference style.
///
/// READ OFF THE HANDLERS, NOT REMEMBERED. The first version listed fifteen menu chords and none of
/// the keys the results and the search field handle themselves (ContentKeys, the Escape handler,
/// OCRView's exit command), so Esc, Home/End, type-select and every Go and transcript chord were
/// working and undocumented. Grouped the way the menus are, in columns so the window stays
/// shorter than a laptop screen (three since the screenshot timeline's keys joined: a third group
/// under either of two made it 830 points tall).
private struct ShortcutsView: View {
    private typealias Row = (action: String, keys: [String])
    private typealias Group = (title: String, rows: [Row])

    private let columns: [[Group]] = [
        [
            (String(localized: "Search", comment: "Keyboard Shortcuts window, heading (noun) of the group of search commands"), [
                (String(localized: "Find", comment: "Keyboard Shortcuts window: puts the caret in the search field (the Edit menu's Find, a verb)"), ["\u{2318}F"]),
                (String(localized: "Clear Search", comment: "Keyboard Shortcuts window: empties the search field and its filters"), ["esc"]),
                (String(localized: "Search by File", comment: "Keyboard Shortcuts window: picks a file to use as the query"), ["\u{21E7}\u{2318}O"]),
                (String(localized: "Search by Clipboard", comment: "Keyboard Shortcuts window: searches by the file, image or text on the clipboard"), ["\u{2318}V"]),
                (String(localized: "Find Similar", comment: "Keyboard Shortcuts window: searches for files like the selected one"), ["\u{2325}\u{2318}F"]),
                (String(localized: "Bookmark Search", comment: "Keyboard Shortcuts window: saves the current search to the sidebar"), ["\u{2318}D"]),
            ]),
            (String(localized: "Results", comment: "Keyboard Shortcuts window, heading of the group of commands on the results list"), [
                (String(localized: "Open", comment: "Keyboard Shortcuts window: opens the selected result (verb)"), ["\u{21A9}", "\u{2318}O"]),
                (String(localized: "Quick Look", comment: "Keyboard Shortcuts window: previews the selected result, as the Finder names it"), [String(localized: "Space", comment: "Key cap in the Keyboard Shortcuts window: the Space bar"), "\u{2318}Y"]),
                (String(localized: "Show in Finder", comment: "Keyboard Shortcuts window: reveals the selected file in the Finder"), ["\u{21E7}\u{2318}R"]),
                (String(localized: "Copy", comment: "Keyboard Shortcuts window: copies the selected files (verb)"), ["\u{2318}C"]),
                (String(localized: "Copy Path", comment: "Keyboard Shortcuts window: copies the selected file's path"), ["\u{2325}\u{2318}C"]),
                (String(localized: "Select All", comment: "Keyboard Shortcuts window: selects every result"), ["\u{2318}A"]),
                (String(localized: "Move to Trash", comment: "Keyboard Shortcuts window: moves the selected files to the Trash"), ["\u{2318}\u{232B}"]),
                (String(localized: "Move Selection", comment: "Keyboard Shortcuts window: the arrow keys move the selection in the results"), ["\u{2191}\u{2193}\u{2190}\u{2192}"]),
                (String(localized: "Extend Selection", comment: "Keyboard Shortcuts window: Shift with an arrow key selects more results"), ["\u{21E7}\u{2191}", "\u{21E7}\u{2193}"]),
                (String(localized: "First / Last", comment: "Keyboard Shortcuts window: jumps to the first or the last result"), ["\u{2325}\u{2191}", "\u{2325}\u{2193}"]),
                (String(localized: "Select by Name", comment: "Keyboard Shortcuts window: typing letters selects the result whose name starts with them"), [String(localized: "Type", comment: "Shown as a key cap in the Keyboard Shortcuts window, beside Select by Name: start typing letters (verb)")]),
            ]),
        ],
        [
            (String(localized: "Go and View", comment: "Keyboard Shortcuts window, heading of the group of commands from the Go and View menus"), [
                (String(localized: "Back / Forward", comment: "Keyboard Shortcuts window: goes back or forward in the trail of searches and folders"), ["\u{2318}[", "\u{2318}]"]),
                (String(localized: "Enclosing Folder", comment: "Keyboard Shortcuts window: goes up to the folder that holds the one shown, as the Finder's Go menu names it"), ["\u{2318}\u{2191}"]),
                (String(localized: "Go to Folder", comment: "Keyboard Shortcuts window: opens the sheet that takes a typed path"), ["\u{21E7}\u{2318}G"]),
                (String(localized: "Indexed Folders", comment: "Keyboard Shortcuts window: Control-Command-1 to 9 open the folders Omni indexes"), ["\u{2303}\u{2318}1\u{2013}9"]),
                (String(localized: "Gallery / List", comment: "Keyboard Shortcuts window: switches the results between gallery view and list view"), ["\u{2318}1", "\u{2318}2"]),
                (String(localized: "Show Sidebar", comment: "Keyboard Shortcuts window: shows or hides the sidebar"), ["\u{2303}\u{2318}S"]),
                (String(localized: "Update Index", comment: "Keyboard Shortcuts window: starts an indexing pass over the folders"), ["\u{21E7}\u{2318}I"]),
            ]),
            // The screenshot timeline's keys (TimelineKeys), which the window left out.
            (String(localized: "Screenshots", comment: "Keyboard Shortcuts window, heading of the group of keys in the Screenshots timeline"), [
                (String(localized: "Previous / Next Shot", comment: "Keyboard Shortcuts window: steps one screenshot back or forward on the timeline"), ["\u{2190}", "\u{2192}"]),
                (String(localized: "Previous / Next Indexed Shot", comment: "Keyboard Shortcuts window: steps to the nearest screenshot that is in the index"), ["\u{2325}\u{2190}", "\u{2325}\u{2192}"]),
                (String(localized: "Start / End of Day", comment: "Keyboard Shortcuts window: jumps to the day's first or last screenshot"), ["\u{2318}\u{2190}", "\u{2318}\u{2192}"]),
                (String(localized: "Zoom In / Out", comment: "Keyboard Shortcuts window: zooms the screenshot timeline"), ["\u{2318}+", "\u{2318}-"]),
                (String(localized: "Show Whole Day", comment: "Keyboard Shortcuts window: fits the whole day into the screenshot timeline"), ["\u{2318}0"]),
                (String(localized: "Delete Shot", comment: "Keyboard Shortcuts window: deletes the screenshot shown"), ["\u{2318}\u{232B}"]),
            ]),
        ],
        [
            (String(localized: "Transcribe", comment: "Keyboard Shortcuts window, heading of the group of commands of the OCR workspace"), [
                (String(localized: "Transcribe Selection", comment: "Keyboard Shortcuts window: sends the selected files to the OCR workspace"), ["\u{2325}\u{2318}T"]),
                (String(localized: "Transcribe a Document", comment: "Keyboard Shortcuts window: opens the OCR workspace"), ["\u{2325}\u{2318}O"]),
                (String(localized: "Open Document", comment: "Keyboard Shortcuts window: opens a PDF or image in the OCR workspace"), ["\u{2318}O"]),
                (String(localized: "Find Next / Previous", comment: "Keyboard Shortcuts window: steps through the matches in the transcript"), ["\u{2318}G", "\u{21E7}\u{2318}G"]),
                (String(localized: "Search for Selection", comment: "Keyboard Shortcuts window: searches Omni for the text selected in the transcript"), ["\u{2325}\u{2318}E"]),
                (String(localized: "Copy Markdown", comment: "Keyboard Shortcuts window: copies the transcript as Markdown"), ["\u{21E7}\u{2318}C"]),
                (String(localized: "Save Markdown", comment: "Keyboard Shortcuts window: saves the transcript as a Markdown file"), ["\u{2318}S"]),
                (String(localized: "Pause", comment: "Keyboard Shortcuts window: pauses the transcription that is running (verb)"), ["\u{2325}\u{2318}."]),
                (String(localized: "Stop", comment: "Keyboard Shortcuts window: stops the transcription that is running (verb)"), ["esc", "\u{2318}."]),
                (String(localized: "Close Document", comment: "Keyboard Shortcuts window: closes the document open in the OCR workspace"), ["\u{21E7}\u{2318}W"]),
            ]),
        ],
    ]

    var body: some View {
        HStack(alignment: .top, spacing: 36) {
            ForEach(columns.indices, id: \.self) { c in
                Grid(alignment: .leading, horizontalSpacing: 24, verticalSpacing: 8) {
                    ForEach(columns[c], id: \.title) { group in
                        GridRow {
                            Text(group.title).font(.headline).foregroundStyle(.secondary)
                                .gridCellColumns(2)
                                .padding(.top, group.title == columns[c].first?.title ? 0 : 12)
                        }
                        ForEach(group.rows, id: \.action) { row in
                            GridRow {
                                Text(row.action).foregroundStyle(.primary).lineLimit(1).fixedSize()
                                HStack(spacing: 6) {
                                    ForEach(Array(row.keys.enumerated()), id: \.offset) { _, key in
                                        Text(key)
                                            .font(.system(.callout, design: .rounded).weight(.medium))
                                            .monospacedDigit()
                                            .foregroundStyle(.secondary)
                                            .padding(.horizontal, 7).padding(.vertical, 3)
                                            .background(.quaternary, in: RoundedRectangle(cornerRadius: 6, style: .continuous))
                                    }
                                }
                                .gridColumnAlignment(.trailing)
                            }
                        }
                    }
                }
                // 320 where a column's longest row fits it (English), and as wide as that row where it does not: the
                // French for "Find Similar" and for the indexed shot took two lines at 320.
                .frame(minWidth: 320)
            }
        }
        .padding(24)
        .fixedSize()
    }
}

/// Reports how long the main thread was unresponsive, in milliseconds.
///
/// Scheduled at 50 ms on the main run loop: anything longer than that between firings is time
/// the main thread spent not servicing the run loop, which is exactly what a dropped frame or a
/// stuck click is. Enabled with `-omni.hangwatch YES`, so it costs a shipping build nothing.
@MainActor
enum HangWatch {
    private static var last = Date()
    private static var began = Date()
    private static var worst: Double = 0

    private static var sink: FileHandle?
    private static var cpuAtLast: Double = 0
    private static var sampler: MainStackSampler?
    /// The perf-script step running, so a stall in a stress run names what the app was asked to do.
    static var step = ""

    /// Seconds of CPU this thread has actually consumed, user plus system.
    static func threadCPU() -> Double {
        var info = thread_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<thread_basic_info>.size / MemoryLayout<integer_t>.size)
        let result = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                thread_info(mach_thread_self(), thread_flavor_t(THREAD_BASIC_INFO), $0, &count)
            }
        }
        guard result == KERN_SUCCESS else { return 0 }
        return Double(info.user_time.seconds) + Double(info.user_time.microseconds) / 1e6
            + Double(info.system_time.seconds) + Double(info.system_time.microseconds) / 1e6
    }

    static func start(reportAbove seconds: Double = 0.25, file: String? = nil) {
        last = Date()
        began = last
        cpuAtLast = threadCPU()
        if let file {
            FileManager.default.createFile(atPath: file, contents: nil)
            sink = FileHandle(forWritingAtPath: file)
        }
        emit(String(format: "[hang] watching, reporting blocks over %.0f ms\n", seconds * 1000))
        sampler = MainStackSampler(after: seconds / 2)
        UIProbe.enabled = true
        UIProbe.emit = { emit($0) }
        // THE TICK MUST BE WELL UNDER THE THRESHOLD. It was a flat 0.05 s, so `-omni.hangwatchMs 30`
        // asked for blocks over 30 ms from an instrument whose own firing interval was 50 ms: every
        // single tick cleared the bar and the log filled with 130,000 lines of "blocked 50 ms",
        // burying the handful of real stalls in it. The tick now follows the threshold, so the
        // floor is always below what is being asked about.
        let tick = min(0.05, max(0.005, seconds / 3))
        // COMMON MODES: a timer in the default mode does not fire while a menu is open (menu tracking
        // runs its own mode), so every open menu read as a main-thread block as long as it stayed open
        // - 112 s once, with the main thread idle. In the common modes it measures real blocks only.
        let timer = Timer(timeInterval: tick, repeats: true) { _ in
            MainActor.assumeIsolated {
                let now = Date()
                let gap = now.timeIntervalSince(last)
                last = now
                guard gap > seconds else {
                    cpuAtLast = Self.threadCPU()
                    UIProbe.reset()
                    sampler?.alive()
                    return
                }
                worst = max(worst, gap)
                // HOW MUCH OF THE GAP WAS THIS THREAD RUNNING CODE. A block with cpu ~= wall is
                // work: something on the main thread is executing and can be found and moved off
                // it. A block with cpu << wall is a WAIT - a lock, the render server, the GPU -
                // and no amount of optimising main-thread code will touch it. The first round of
                // this investigation had three candidate causes and no way to separate them;
                // this single ratio rules out half of them per sample.
                let cpu = Self.threadCPU()
                let used = cpu - cpuAtLast
                cpuAtLast = cpu
                // What ran DURING the gap, not since launch: the counters are cleared on every
                // quiet tick above, so a report only ever describes the block it is attached to.
                emit(String(format: "[hang] t+%.1fs blocked %.0f ms (cpu %.0f ms, %.0f%%) (worst %.0f)%@%@\n",
                            now.timeIntervalSince(began), gap * 1000, used * 1000,
                            gap > 0 ? used / gap * 100 : 0, worst * 1000,
                            step.isEmpty ? "" : " in " + step,
                            UIProbe.drain() + (sampler?.report() ?? "")))
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private static func emit(_ line: String) {
        omniLogWrite(sink ?? FileHandle.standardError, line)
    }
}

/// WHERE the main thread was during a block, not just how long. HangWatch's CPU ratio says work or
/// wait, but a wait (cpu << wall) never shows in a CPU profile, `sample` wedges on this binary, and a
/// one-off stall in a ten-minute stress run cannot be caught by attaching anything afterwards. So
/// while hangwatch runs, a watcher thread reads the main thread's stack every 10 ms once it has
/// missed half a threshold of beats, and the stall report carries the heaviest path through them.
/// On only with hangwatch; nothing runs in a shipping configuration.
final class MainStackSampler: @unchecked Sendable {
    private let thread: thread_act_t
    private let stackLo: UInt
    private let stackHi: UInt
    private let after: Double
    private let beat = OSAllocatedUnfairLock(initialState: CFAbsoluteTimeGetCurrent())
    private let taken = OSAllocatedUnfairLock(initialState: [[UInt]]())
    private var names: [UInt: String] = [:]   // read and written by `report`, on the main thread only
    private static let maxFrames = 96

    /// On the main thread: it is the thread sampled.
    init(after seconds: Double) {
        thread = mach_thread_self()
        stackHi = UInt(bitPattern: pthread_get_stackaddr_np(pthread_self()))
        stackLo = stackHi - UInt(pthread_get_stacksize_np(pthread_self()))
        after = seconds
        let t = Thread { [self] in watch() }
        t.name = "omni.hangwatch.sampler"
        t.qualityOfService = .userInteractive
        t.start()
    }

    /// The main thread answered in time: whatever was taken belongs to no block worth reporting.
    func alive() {
        beat.withLock { $0 = CFAbsoluteTimeGetCurrent() }
        taken.withLock { if !$0.isEmpty { $0.removeAll(keepingCapacity: true) } }
    }

    private func watch() {
        let buf = UnsafeMutablePointer<UInt>.allocate(capacity: Self.maxFrames)
        while true {
            usleep(10_000)
            guard CFAbsoluteTimeGetCurrent() - beat.withLock({ $0 }) > after else { continue }
            let n = capture(into: buf)
            guard n > 0 else { continue }
            let frames = Array(UnsafeBufferPointer(start: buf, count: n))
            taken.withLock { if $0.count < 2000 { $0.append(frames) } }
        }
    }

    /// The suspended thread may hold the malloc lock or any other, so between suspend and resume
    /// this allocates nothing and locks nothing: registers, then the frame-pointer chain (always
    /// kept on arm64 Apple platforms), checked against the main stack's bounds, into `buf`.
    private func capture(into buf: UnsafeMutablePointer<UInt>) -> Int {
        #if arch(arm64)
        guard thread_suspend(thread) == KERN_SUCCESS else { return 0 }
        defer { thread_resume(thread) }
        var state = arm_thread_state64_t()
        var count = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
        let kr = withUnsafeMutablePointer(to: &state) {
            $0.withMemoryRebound(to: natural_t.self, capacity: Int(count)) {
                thread_get_state(thread, thread_state_flavor_t(ARM_THREAD_STATE64), $0, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return 0 }
        // The link register too: a leaf (a syscall stub, where every wait ends) pushes no frame.
        buf[0] = Self.strip(state.__pc)
        buf[1] = Self.strip(state.__lr)
        var n = 2, fp = UInt(state.__fp)
        while n < Self.maxFrames, fp >= stackLo, fp + 16 <= stackHi, fp & 0xF == 0 {
            let frame = UnsafePointer<UInt>(bitPattern: fp)!
            let ret = Self.strip(UInt64(frame[1]))
            guard ret != 0 else { break }
            buf[n] = ret; n += 1
            guard frame[0] > fp else { break }
            fp = frame[0]
        }
        return n
        #else
        return 0
        #endif
    }

    /// A return address without its pointer-authentication bits (system libraries are arm64e).
    private static func strip(_ a: UInt64) -> UInt { UInt(a & 0x0000_7FFF_FFFF_FFFF) }

    /// The block just ended, as the path most samples share from the run loop down, then the
    /// functions the samples ended in. "" when nothing was taken.
    func report() -> String {
        let samples = taken.withLock { s -> [[UInt]] in defer { s.removeAll(keepingCapacity: true) }; return s }
        beat.withLock { $0 = CFAbsoluteTimeGetCurrent() }
        guard !samples.isEmpty else { return "" }
        // Root first, by function: two addresses in one function are one frame, and the link
        // register repeats the caller's frame whenever the sampled function had pushed its own.
        let stacks: [[String]] = samples.map { frames in
            var out: [String] = []
            for pc in frames.reversed() { let s = name(pc); if out.last != s { out.append(s) } }
            return out
        }
        var path: [(String, Int)] = []
        var live = stacks.indices.map { $0 }
        var depth = 0
        while true {
            var tally: [String: Int] = [:]
            for i in live where stacks[i].count > depth { tally[stacks[i][depth], default: 0] += 1 }
            guard let (top, n) = tally.max(by: { $0.value < $1.value }), n * 5 >= samples.count else { break }
            path.append((top, n))
            live = live.filter { stacks[$0].count > depth && stacks[$0][depth] == top }
            depth += 1
        }
        // The frames every sample shares down from the run loop; the last eight are the context.
        let shared = path.prefix { $0.1 == samples.count }.count
        let shown = path.dropFirst(max(0, shared - 8))
        var leaves: [String: Int] = [:]
        for s in stacks { if let l = s.last { leaves[l, default: 0] += 1 } }
        var lines = ["\n  main thread, \(samples.count) samples at 10 ms:"]
        lines += shown.map { "\n    \(String(format: "%4d", $0.1))  \($0.0)" }
        lines.append("\n  ended in:")
        lines += leaves.sorted { $0.value > $1.value }.prefix(6).map { "\n    \(String(format: "%4d", $0.value))  \($0.key)" }
        return lines.joined()
    }

    private func name(_ pc: UInt) -> String {
        if let s = names[pc] { return s }
        var info = Dl_info()
        var s = String(format: "0x%lx", pc)
        // pc - 1: a return address points past its call, which may already be the next function.
        if dladdr(UnsafeRawPointer(bitPattern: pc &- 1), &info) != 0 {
            let image = info.dli_fname.map { (String(cString: $0) as NSString).lastPathComponent } ?? "?"
            let symbol = info.dli_sname.map { Self.demangle(String(cString: $0)) } ?? "?"
            s = "\(image)  \(symbol.count > 170 ? String(symbol.prefix(170)) + "..." : symbol)"
        }
        names[pc] = s
        return s
    }

    private typealias Demangler = @convention(c) (UnsafePointer<CChar>, Int, UnsafeMutablePointer<CChar>?,
                                                  UnsafeMutablePointer<Int>?, UInt32) -> UnsafeMutablePointer<CChar>?
    private static let demangler: Demangler? = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "swift_demangle")
        .map { unsafeBitCast($0, to: Demangler.self) }

    private static func demangle(_ s: String) -> String {
        guard let demangler, s.hasPrefix("$s") || s.hasPrefix("_$s") else { return s }
        guard let out = s.withCString({ demangler($0, strlen($0), nil, nil, 0) }) else { return s }
        defer { free(out) }
        return String(cString: out)
    }
}

/// Where a main-thread block was spent, by name.
///
/// The stall detector says how long the main thread was gone; this says what it was doing. The
/// counters are drained by the detector on every tick, so each report covers exactly one block.
/// Off unless the detector is running, and `measure` compiles down to a direct call when it is.
@MainActor
enum UIProbe {
    static var enabled = false
    /// Where `mark` writes. The tallies are drained by the stall detector, so anything that does
    /// NOT stall leaves no trace at all - which is how a run of clicks that were merely slow to
    /// arrive produced an empty log and read as "no clicks landed".
    static var emit: ((String) -> Void)?

    private struct Tally { var n = 0; var seconds: Double = 0 }
    private static var tallies: [String: Tally] = [:]
    private static var order: [String] = []

    @inline(__always)
    static func measure<T>(_ label: String, _ body: () -> T) -> T {
        guard enabled else { return body() }
        let t0 = CFAbsoluteTimeGetCurrent()
        let value = body()
        add(label, CFAbsoluteTimeGetCurrent() - t0)
        return value
    }

    static func count(_ label: String) {
        guard enabled else { return }
        add(label, 0)
    }

    /// Reports one event immediately, stall or no stall.
    static func mark(_ label: String, seconds: Double? = nil) {
        guard enabled, let emit else { return }
        if let seconds {
            emit(String(format: "[probe] %@ %.0f ms\n", label, seconds * 1000))
        } else {
            emit("[probe] \(label)\n")
        }
    }

    /// The age of the event behind an action, reported on the spot.
    static func markEventAge(_ label: String) {
        guard enabled, let event = NSApp.currentEvent else { mark("\(label) (no event)"); return }
        mark(label, seconds: max(0, ProcessInfo.processInfo.systemUptime - event.timestamp))
    }



    /// Every count since the last `takeTotals`, stall or no stall: what a perf-script step rendered.
    private static var totals: [String: Int] = [:]

    /// The counts since the last call, most first, then cleared ("" when nothing counted).
    static func takeTotals() -> String {
        guard enabled, !totals.isEmpty else { return "" }
        let parts = totals.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }
            .map { "\($0.key)=\($0.value)" }
        totals.removeAll(keepingCapacity: true)
        return " counts[" + parts.joined(separator: " ") + "]"
    }

    private static func add(_ label: String, _ seconds: Double) {
        totals[label, default: 0] += 1
        if tallies[label] == nil { order.append(label) }
        tallies[label, default: Tally()].n += 1
        tallies[label, default: Tally()].seconds += seconds
    }

    static func reset() {
        guard enabled, !order.isEmpty else { return }
        tallies.removeAll(keepingCapacity: true)
        order.removeAll(keepingCapacity: true)
    }

    /// The counters as one line, then cleared.
    static func drain() -> String {
        guard enabled, !order.isEmpty else { return "" }
        let parts = order.compactMap { label -> String? in
            guard let t = tallies[label] else { return nil }
            return t.seconds > 0.0005
                ? String(format: "%@ x%d %.0fms", label, t.n, t.seconds * 1000)
                : "\(label) x\(t.n)"
        }
        reset()
        return "  [" + parts.joined(separator: ", ") + "]"
    }
}

/// `-omni.openSettings <tab>` (argument domain only, process-local): open the Settings window.
private struct OpenSettingsSeam: ViewModifier {
    @Environment(\.openSettings) private var openSettings
    func body(content: Content) -> some View {
        content.task {
            let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
            guard (args["omni.openSettings"] as? String)?.isEmpty == false else { return }
            try? await Task.sleep(for: .seconds(1))
            openSettings()
        }
    }
}
