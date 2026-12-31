import AppKit
import OmniKit
import OmniLink
import os

/// A measured script of UI steps, run inside the app: `OMNI_PERF_SCRIPT="browse:/a/b;view:list;sidebar;sidebar"`.
///
/// WHY IN-PROCESS. Every figure taken through XCUITest carries the harness: it answers the test's
/// accessibility queries on the main thread, which on a 1,156-row folder listing was 58-68% of the
/// main thread's busy time, and it moved enough between runs to swamp the effect being measured.
/// This drives the same model calls the UI does, with no accessibility and no synthetic events, and
/// logs the main thread's own CPU time for each step (`OMNI_PERF_LOG=1` to see it).
///
/// Steps: `browse:<folder>`, `view:list|grid`, `sidebar` (toggle), `search:<text>`, `clear`,
/// `keys:<text>[|<ms between keys>]` (the box's own path, key by key: logs `typed-to-drawn`), `wait:<seconds>`, `intent:<text>` (the Shortcuts search action's own search, logged). For recording the intro video: `type:<text>` (a key at a time, searching at
/// each word), `similar:<path>`, `select:<result index>`, `map:<folder>`, `frame:<w>x<h>[@clear]`
/// (window size, centered), `front`, `appearance:light|dark`, `ocrview:raw|rendered|split|triple`, `ocrpage:<n>`, `history:<n>`, `sort:<order>`,
/// `bsort:<name|column rawValue>`, `settings:<tab>`, `kind:<kind>:<on|off>[:keep|purge]`, `set:<name>=<value>`, `sidebarselect:<n>`, `sidebarhistory:<n>`, `dumpui:<path>`, `menu:<title>`, `historybench:<n>`, `seedhistory:<n>[:<m>]`, `note:<text>`, `menustate:<menu>`, `copypath`, `pasteboard`, `historyfold:<n>`, `sidebarscroll:<top|bottom|f>`, `recents`, `clipboard:on|off`, `screenshots:on|off|clear`, `shotfeed:<dir>[|hoursAgo[|seconds apart]]`, `shotselect:<n>`, `shotscrub:<n>`, `shotday:<-1|1>`, `shotdisplay:<n>`, `shotzoom:<factor|reset>`, `shotpan:<fraction>`, `shotdragfile`, `shotdelete:<shot|session|day>`, `shotdeleteask:<shot|session|day>`, `shotdeleteresult[:ask]`, `promptanswer:<button>[|<seconds>]`, `shotexclude:<bundle ids>`, `powerhold:hot|lowpower|battery|none`, `about`, `logoclick:<n>[:<ms apart>]`, `shotwin:<main|settings|about>|<path>[|noshadow]`, `ocrrun:on|off`, `decisiondownload:on|off`, `stall:queue:<path>|flag`. Each step is followed by `OMNI_PERF_SCRIPT_SETTLE` seconds (default 2) before its
/// CPU is read, so what it set in motion is counted too. `repeat:<n>` before a step repeats it.
@MainActor
enum PerfScript {
    static func runIfRequested(_ model: AppModel) {
        guard let script = ProcessInfo.processInfo.environment["OMNI_PERF_SCRIPT"], !script.isEmpty else { return }
        let settle = Double(ProcessInfo.processInfo.environment["OMNI_PERF_SCRIPT_SETTLE"] ?? "") ?? 2
        Task { @MainActor in
            // Let the launch finish and the warm-up land. OMNI_PERF_SCRIPT_PHASE=any: whatever the
            // phase, for the screens that come before a model (the welcome screen is never ready).
            let anyPhase = ProcessInfo.processInfo.environment["OMNI_PERF_SCRIPT_PHASE"] == "any"
            while model.phase != .ready, !anyPhase { try? await Task.sleep(for: .milliseconds(200)) }
            try? await Task.sleep(for: .seconds(4))
            _ = UIProbe.takeTotals()   // launch's renders are not the first step's
            var times = 1
            for raw in script.split(separator: ";").map({ String($0).trimmingCharacters(in: .whitespaces) }) {
                if raw.hasPrefix("repeat:") { times = Int(raw.dropFirst(7)) ?? 1; continue }
                for i in 0 ..< times {
                    let cpu0 = HangWatch.threadCPU()
                    let t0 = Date()
                    HangWatch.step = raw
                    if raw.hasPrefix("type:") { await type(String(raw.dropFirst(5)), model) }
                    else if raw.hasPrefix("keys:") { await keys(String(raw.dropFirst(5)), model) }
                    else if raw.hasPrefix("listen:") { await listen(String(raw.dropFirst(7)), model) }
                    else if raw.hasPrefix("intent:") {   // the App Intents search, as Shortcuts runs it
                        let files = (try? await OmniIntentSearch.run(String(raw.dropFirst(7)), limit: 5)) ?? []
                        omniPerfLog("script intent n=\(files.count) " + files.map { "\($0.name) [\($0.location)] \($0.passage.prefix(60))" }.joined(separator: " | "))
                    }
                    else if raw.hasPrefix("waitfile:") {   // hold here until <path> exists (another process's cue), an hour at most
                        let path = String(raw.dropFirst(9))
                        for _ in 0 ..< 18_000 where !FileManager.default.fileExists(atPath: path) {
                            try? await Task.sleep(for: .milliseconds(200))
                        }
                    }
                    else if raw.hasPrefix("ocrwait:") { await ocrWait(String(raw.dropFirst(8))) }
                    else if !ocrStep(raw, model) { perform(raw, model) }
                    let pause = raw.hasPrefix("wait:") ? Double(raw.dropFirst(5)) ?? 0 : settle
                    try? await Task.sleep(for: .seconds(pause))
                    let cpu = (HangWatch.threadCPU() - cpu0) * 1000
                    omniPerfLog(String(format: "script %@%@ main-cpu=%.0fms wall=%.1fs%@",
                                       raw, times > 1 ? " #\(i + 1)" : "", cpu, -t0.timeIntervalSinceNow,
                                       UIProbe.takeTotals()))
                }
                times = 1
            }
            omniPerfLog("script done")
        }
    }

    /// Steps as a harness decides them, in a run it cannot script ahead: `<dir>/<n>` holds step lines,
    /// run in order, then `<dir>/<n>.done` appears. Never returns.
    private static func listen(_ dir: String, _ model: AppModel) async {
        var n = 0
        while true {
            let path = "\(dir)/\(n)"
            guard let text = try? String(contentsOfFile: path, encoding: .utf8) else {
                try? await Task.sleep(for: .milliseconds(50))
                continue
            }
            for step in text.split(separator: "\n").map(String.init) {
                omniPerfLog("listen \(n) \(step)")
                // The OCR workspace's steps too (`ocropen`, `ocrleave`, `ocrwait`): they were the
                // scripted run's alone, and a harness that sent one read "unknown step".
                if step.hasPrefix("wait:") { try? await Task.sleep(for: .seconds(Double(step.dropFirst(5)) ?? 0)) }
                else if step.hasPrefix("ocrwait:") { await ocrWait(String(step.dropFirst(8))) }
                else if !ocrStep(step, model) { perform(step, model) }
            }
            // What the window drew for this file's steps (end it with a wait for the draws to land).
            omniPerfLog("listen \(n) done" + UIProbe.takeTotals())
            try? "".write(toFile: path + ".done", atomically: true, encoding: .utf8)
            n += 1
        }
    }

    private static func perform(_ step: String, _ model: AppModel) {
        let arg = step.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        switch step.split(separator: ":").first.map(String.init) ?? "" {
        case "browse": model.enterFolder(URL(fileURLWithPath: arg, isDirectory: true))
        case "recents": model.enterRecents()
        case "key":   // a key into the content pane's handler: down, up, left, right, return, space,
                      // home, end, cmd-down, opt-up, shift-down, or text to type-select
            let named: [String: (UInt16, NSEvent.ModifierFlags)] = [
                "down": (125, []), "up": (126, []), "left": (123, []), "right": (124, []),
                "return": (36, []), "space": (49, []), "home": (115, []), "end": (119, []),
                "cmd-down": (125, .command), "opt-up": (126, .option), "opt-down": (125, .option),
                "shift-down": (125, .shift), "shift-right": (124, .shift)]
            let (code, flags) = named[arg] ?? (0, [])
            let handled = ContentKeyMonitor.Coordinator.current?
                .dispatchForScript(code: code, flags: flags, chars: named[arg] == nil ? arg : nil) ?? false
            omniPerfLog("key \(arg) handled=\(handled) selection=\((model.selection as NSString?)?.lastPathComponent ?? "nil")")
        case "view": model.viewMode = arg == "list" ? .list : .grid
        case "sidebar":
            // Through the split view's controller: a launch from the shell has no key window, so
            // the responder-chain action the menu sends would reach nothing.
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }),
               let split = splitView(in: w.contentView) {
                (split.delegate as? NSSplitViewController)?.toggleSidebar(nil)
            }
        case "search": model.applyParsedQuery(arg); model.search()
        case "edit":   // what the search field does with typed text: chips (scopes) stay as they are
            model.setSemanticText(arg); model.search()
        case "clear": model.clearSearch()
        case "wait": break   // the wait is the sleep after the step
        case "block":   // hangwatch's positive control: block:cpu:<ms> spins, block:wait:<ms> waits on a semaphore
            let parts = arg.split(separator: ":")
            let ms = parts.count > 1 ? Int(parts[1]) ?? 400 : 400
            if parts.first == "wait" { blockWaiting(ms) } else { blockSpinning(ms) }
        case "menu":   // a menu bar item by its title, as a click would: menu:Omni Keyboard Shortcuts
            func find(_ menu: NSMenu) -> NSMenuItem? {
                for item in menu.items {
                    if item.title == arg { return item }
                    if let sub = item.submenu, let hit = find(sub) { return hit }
                }
                return nil
            }
            if let menu = NSApp.mainMenu, let item = find(menu), let owner = item.menu {
                owner.performActionForItem(at: owner.index(of: item))
            }
        case "menustate":   // the items of a menu bar menu as AppKit holds them, enabled or not: menustate:File
            if let top = NSApp.mainMenu?.items.first(where: { $0.title == arg })?.submenu {
                // As AppKit does when the menu opens: SwiftUI fills its items in menuNeedsUpdate.
                top.delegate?.menuNeedsUpdate?(top)
                top.update()
                let items = top.items.filter { !$0.isSeparatorItem }.map { "\($0.title)=\($0.isEnabled ? "on" : "off")" }
                omniPerfLog("menustate \(arg): " + items.joined(separator: ", "))
            }
        case "menushow":   // a menu bar menu opened over the window for a picture, closed after 4 s: menushow:File
            if let top = NSApp.mainMenu?.items.first(where: { $0.title == arg })?.submenu,
               let view = NSApp.windows.first(where: { $0.isVisible && $0.contentView != nil && $0.canBecomeMain })?.contentView {
                let close = Timer(timeInterval: 4, repeats: false) { _ in
                    MainActor.assumeIsolated { NSApp.mainMenu?.items.first(where: { $0.title == arg })?.submenu?.cancelTracking() }
                }
                RunLoop.main.add(close, forMode: .eventTracking)
                omniPerfLog("menushow \(arg)")
                top.popUp(positioning: nil, at: NSPoint(x: 240, y: view.isFlipped ? 60 : view.bounds.maxY - 60), in: view)
            }
        case "sidebarmenu": // the right-click menu of the first sidebar row that has an item so titled, open over the
                            // window, to a PNG, then closed: sidebarmenu:<item title>|<path>
            let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
            guard parts.count == 2, let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }),
                  let outline = firstView(of: NSOutlineView.self, in: w.contentView) else { omniPerfLog("sidebarmenu: no sidebar"); break }
            for row in 0 ..< outline.numberOfRows {
                let r = outline.rect(ofRow: row), at = outline.convert(NSPoint(x: r.minX + 60, y: r.midY), to: nil)
                guard let e = NSEvent.mouseEvent(with: .rightMouseDown, location: at, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                                 windowNumber: w.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1),
                      let menu = outline.menu(for: e) else { continue }
                menu.update()
                guard menu.items.contains(where: { $0.title == parts[0] }) else { continue }
                omniPerfLog("sidebarmenu row=\(row) " + menu.items.map { $0.isSeparatorItem ? "-" : "\($0.state == .on ? "[x] " : "")\($0.title)\($0.isEnabled ? "" : " (off)")" }.joined(separator: " | "))
                let picture = Timer(timeInterval: 1, repeats: false) { _ in
                    MainActor.assumeIsolated {
                        if let m = NSApp.windows.first(where: { $0.isVisible && $0.level == .popUpMenu }), let image = windowServerPicture(w, under: m) {
                            try? NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[1]))
                            omniPerfLog("sidebarmenu picture \(image.width)x\(image.height)")
                        } else { omniPerfLog("sidebarmenu: no picture, windows \(NSApp.windows.filter(\.isVisible).map { "\($0.className):\($0.level.rawValue)" })") }
                    }
                }
                RunLoop.main.add(picture, forMode: .common)
                menu.perform(#selector(NSMenu.cancelTracking), with: nil, afterDelay: 2, inModes: [.eventTracking, .common])
                NSMenu.popUpContextMenu(menu, with: e, for: outline)
                break
            }
        case "share": SelectionShare.present(model.selectedURLsOrdered)   // what File > Share does
        case "cliptest":   // the clipboard history must never record Omni's own file copies
            let pb = NSPasteboard(name: .init("io.hanxiao.omni.cliptest"))
            let files = (model.selectionOrdered.isEmpty ? [arg] : model.selectionOrdered).map { URL(fileURLWithPath: $0) }
            OmniPasteboard.copyFiles(files, text: files.map(\.path).joined(separator: "\n"), to: pb)
            let own = ClipboardMonitor.clip(from: pb) == nil
            pb.clearContents()   // a Finder-style copy: file URLs, no marker
            pb.writeObjects(files.map { $0 as NSURL })
            let finder = ClipboardMonitor.clip(from: pb) == nil
            pb.clearContents()   // positive control: plain text the user copied is recorded
            pb.setString("hello from a person", forType: .string)
            let text = ClipboardMonitor.clip(from: pb) != nil
            pb.releaseGlobally()
            omniPerfLog("cliptest files=\(files.count) ownCopySkipped=\(own) finderCopySkipped=\(finder) textRecorded=\(text)")
        case "similar": model.searchBySimilar(to: arg)
        case "select":
            if let i = Int(arg), model.results.indices.contains(i) { model.selectSingle(model.results[i].path) }
        case "map": model.showMap(of: URL(fileURLWithPath: arg, isDirectory: true))
        case "mapview": NotificationCenter.default.post(name: .omniPerfMap, object: arg)   // FolderMapView.perf
        case "frame":   // frame:WxH[@clear]: the window's content size, centered. @clear: moved from under the
                        // pointer when it is over it, so a picture (`shotwin`) has no hover in it.
            let parts = arg.split(separator: "@")
            let wh = (parts.first ?? "").split(separator: "x").compactMap { Double($0) }
            if wh.count == 2, let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }) {
                w.setContentSize(NSSize(width: wh[0], height: wh[1])); w.center()
                let p = NSEvent.mouseLocation, f = w.frame
                if parts.dropFirst().first == "clear", f.insetBy(dx: -24, dy: -24).contains(p) {
                    // To the side that keeps more of it on its screen; the rest is off the screen's
                    // edge, which the window server draws all the same.
                    let screen = w.screen?.frame ?? f
                    let right = p.x + 24, left = p.x - 24 - f.width
                    w.setFrameOrigin(NSPoint(x: screen.maxX - right >= left + f.width - screen.minX ? right : left, y: f.minY))
                }
            }
        case "front":
            // A covered window is not redrawn (occlusion), so a recording of it freezes. Key as
            // well, so a picture of it shows the window as its user has it (`shotwin`).
            NSApp.activate(ignoringOtherApps: true)
            let w = NSApp.windows.first { $0.isVisible && ($0.identifier?.rawValue.hasPrefix("main") ?? false) }
                ?? NSApp.windows.first { $0.isVisible && $0.toolbar != nil }
            w?.orderFrontRegardless()
            w?.makeKey()
        case "history":   // the sidebar row click: same call the selection handler makes
            if let i = Int(arg), model.searchHistory.indices.contains(i) { _ = model.runHistoryQuery(model.searchHistory[i]) }
        case "ocr": model.ocrMode = true
        case "ocrview": NotificationCenter.default.post(name: .omniPerfOCRView, object: arg)   // raw | rendered | split | triple
        case "ocrpage": NotificationCenter.default.post(name: .omniPerfOCRPage, object: Int(arg) ?? 1)   // a thumbnail click
        case "remember": model.recordCurrentSearchToHistory(viaSubmit: true)   // what Return does
        case "historybench": model.runHistoryBench(Int(arg) ?? 10_000)   // the history's paths at N searches
        case "seedhistory":   // seedhistory:N[:M], left in place
            let nm = arg.split(separator: ":").compactMap { Int($0) }
            model.seedHistory(nm.first ?? 10_000, bookmarkEvery: nm.count > 1 ? nm[1] : 50)
        case "note": break   // a marker in the log for a harness to wait on
        case "resign": NSApp.windows.first { $0.isVisible && $0.toolbar != nil }?.makeFirstResponder(nil)   // no text focused, as a click on a thumbnail leaves it
        case "sheetroute":   // the single sheet route: progress | none
            model.activeSheet = arg == "progress" ? .progress : nil
        case "ocrdownloading": model.ocrDownload.pose(running: arg == "on")
        case "bcolumn": if let c = BrowserColumn(rawValue: arg) { BrowserColumnSettings.shared.toggle(c) }   // a browser column's header menu item
        case "browserreload": model.requestBrowserReload()
        case "linkscope": model.linkedScope = AppModel.LinkedScope(peer: arg, folder: nil)   // a linked Mac's row, with no peer needed
        case "decisiondownload":   // the decision model's Download button, and Cancel: on | off
            if arg == "off" { model.decisionDownload.cancel() } else { model.downloadDecisionModel() }
        case "ocrdownloadfail": model.ocrDownload.pose(failure: arg)
        case "ignorefolder": model.ignoreFolder(URL(fileURLWithPath: arg, isDirectory: true))   // Remove from Omni on a subfolder
        case "sidebardump": NotificationCenter.default.post(name: .omniPerfSidebarSelect, object: "dump")   // log the sidebar's selection
        case "sidebarphotos": NotificationCenter.default.post(name: .omniPerfSidebarSelect, object: "photos:" + arg)   // a click on a Photos row with this key
        case "photodenied": model.showPhotoDenied = arg != "off"   // what a denied Photos request raises; off: dismissed
        case "updateprompt": Updater.promptForPerfScript(url: arg)   // the update offer, as a check that found one makes it
        case "sidebarscroll":   // scroll the main window's sidebar: top, bottom, or a fraction 0...1
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil && $0.title == "Omni" }),
               let outline = firstView(of: NSOutlineView.self, in: w.contentView), let sv = outline.enclosingScrollView {
                let doc = sv.documentView?.bounds.height ?? 0, view = sv.contentView.bounds.height
                let f = arg == "top" ? 0 : (arg == "bottom" ? 1 : (Double(arg) ?? 1))
                sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, (doc - view) * f)))
                sv.reflectScrolledClipView(sv.contentView)
            }
        case "dayturn": model.turnDayForScript(Int(arg) ?? 1)   // the calendar day turns n times, told as the system tells it
        case "pump": MainPoolDrain.post()   // an empty event: the app handles it and drains the main thread's autorelease pool
        case "historyfold":   // open or close the n-th History folder (a day or a month), newest first; -k: the k-th month
            NotificationCenter.default.post(name: .omniPerfHistoryFold, object: Int(arg) ?? 0)
        case "sort": model.sortOrder = SortOrder(rawValue: arg) ?? .relevance
        case "set":       // a Settings value through the setter its control uses: set:<name>=<value>
            let kv = arg.split(separator: "=", maxSplits: 1).map(String.init)
            if kv.count == 2 { applySetting(kv[0], kv[1], model) }
        case "kind":      // the Settings switch for a file kind: kind:audio:on, kind:image:off
            let parts = arg.split(separator: ":").map(String.init)
            if parts.count == 2, let k = FileKind(rawValue: parts[0]) { Task { await model.toggleKind(k, on: parts[1] == "on") } }
            // kind:<kind>:off:keep|purge answers the "stop indexing these?" dialog the way a click would
            if parts.count == 3, parts[1] == "off", let k = FileKind(rawValue: parts[0]) { model.applyKind(k, on: false, purge: parts[2] == "purge") }
        case "bsort":     // a column-header click in the folder browser
            NotificationCenter.default.post(name: .omniPerfBrowseSort, object: arg)
        case "shortcuts": ShortcutsWindow.show()   // Help > Omni Keyboard Shortcuts, in whatever language its title is
        case "language":  // language:<code>: what the welcome screen's pop-up does (keeps it, and Omni starts again)
            AppLanguage.switchTo(arg)
        case "settings":  // open Settings on a tab: general, files, capture, models, performance, storage, macs, serving
            NSApp.activate(ignoringOtherApps: true)
            // The app menu's own item: a launch from the shell has no key window for the
            // responder-chain action to reach.
            if let menu = NSApp.mainMenu?.items.first?.submenu,
               let i = menu.items.firstIndex(where: { $0.keyEquivalent == "," }) {
                menu.performActionForItem(at: i)
            }
            NotificationCenter.default.post(name: .omniPerfSettingsTab, object: arg)
        case "settingsscroll":  // scroll the Settings pane: top, bottom, or a fraction 0...1 (screenshots)
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil && $0 !== NSApp.mainWindow && $0.title != "Omni" }),
               let sv = Self.firstScrollView(in: w.contentView) {
                let doc = sv.documentView?.bounds.height ?? 0, view = sv.contentView.bounds.height
                let f = arg == "top" ? 0 : (arg == "bottom" ? 1 : (Double(arg) ?? 1))
                sv.contentView.scroll(to: NSPoint(x: 0, y: max(0, (doc - view) * f)))
                sv.reflectScrolledClipView(sv.contentView)
            }
        case "sidebarselect":   // select the n-th indexed folder in the sidebar (-1: Recents, -2: Clipboard, -3: Screenshots), as a click would
            NotificationCenter.default.post(name: .omniPerfSidebarSelect, object: Int(arg) ?? 0)
        case "sidebarhistory":  // select the n-th history row in the sidebar, as a click would
            NotificationCenter.default.post(name: .omniPerfSidebarSelect, object: -100 - (Int(arg) ?? 0))
        case "sidebarfocus":    // give the sidebar keyboard focus, which a click on a row does
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }),
               let outline = firstView(of: NSOutlineView.self, in: w.contentView) {
                w.makeFirstResponder(outline)
            }
        case "linkwindow":  // Link a Mac: open | close
            if arg == "open" { model.link.openWindow() } else if model.activeSheet == .link { model.activeSheet = nil }
        case "linkpair":    // start linking with the Mac at this address, as the window's Link button does
            model.link.link(address: arg)
        case "linkcode":    // write the code this Mac shows, once it shows one, to <path>; of several, each to <path>-<that Mac's name>
            Task { @MainActor in
                for _ in 0 ..< 300 {
                    let codes = model.link.pairings.compactMap { p in if case .code(let c) = p.state { (p.name, c) } else { nil } }
                    if !codes.isEmpty, codes.count == model.link.pairings.count {
                        for (name, c) in codes { try? c.write(toFile: codes.count == 1 ? arg : "\(arg)-\(name)", atomically: true, encoding: .utf8) }
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
            }
        case "linkaccept":  // type the code found in <path> into this Mac's request, as its user would: <path>[|<the asking Mac's name>]
            let where_ = arg.split(separator: "|").map(String.init)
            Task { @MainActor in
                for _ in 0 ..< 300 {
                    if let p = model.link.pairings.first(where: { $0.state == .typing && (where_.count < 2 || $0.name == where_[1]) }),
                       let c = try? String(contentsOfFile: where_[0], encoding: .utf8), c.count == 6 {
                        let err = model.link.submit(c, for: p.id)
                        omniPerfLog("linkaccept submitted result=\(err ?? "linked")")
                        return
                    }
                    try? await Task.sleep(for: .milliseconds(100))
                }
                omniPerfLog("linkaccept: no request or no code")
            }
        case "linkmac":     // the sidebar row of linked Mac n (by name order), or n:<folder on it>
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i) {
                model.enterLinkedMac(model.link.peers[i].id, folder: parts.count > 1 ? parts[1] : nil)
            }
        case "linkfetch":   // fetch result n from its linked Mac and write what arrived to <path>: n:<path>
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            let index = parts[0] == "first" ? model.results.firstIndex { RemotePath.isRemote($0.path) } : Int(parts[0])
            if parts.count == 2, let i = index, model.results.indices.contains(i) {
                let remote = model.results[i].path
                Task {
                    let t0 = Date()
                    var out: [String: Any] = ["remote": remote]
                    do {
                        let url = try await RemoteFiles.shared.fetch(remote)
                        out["local"] = url.path
                        out["ms"] = -t0.timeIntervalSinceNow * 1000
                        out["size"] = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? -1
                    } catch {
                        out["error"] = "\(error)"
                    }
                    if let d = try? JSONSerialization.data(withJSONObject: out) { try? d.write(to: URL(fileURLWithPath: parts[1])) }
                }
            }
        case "linkthumb":   // the thumbnail a linked Mac renders for result n, written to <path>: n:<path>
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            let index = parts[0] == "first" ? model.results.firstIndex { RemotePath.isRemote($0.path) && $0.kind == "image" } : Int(parts[0])
            if parts.count == 2, let i = index, model.results.indices.contains(i) {
                let remote = model.results[i].path
                Task {
                    let cg = await RemoteFiles.shared.thumbnail(remote, maxPixel: 256)
                    let out: [String: Any] = ["remote": remote, "w": cg?.width ?? 0, "h": cg?.height ?? 0]
                    if let d = try? JSONSerialization.data(withJSONObject: out) { try? d.write(to: URL(fileURLWithPath: parts[1])) }
                }
            }
        case "linkfold":    // fold or unfold linked Mac n's folders in the sidebar, as its chevron does
            if let i = Int(arg), model.link.peers.indices.contains(i) {
                NotificationCenter.default.post(name: .omniPerfLinkFold, object: model.link.peers[i].id)
            }
        case "linkgrant":   // linked Mac n's "Allow Searching This Mac": n:on | n:off
            let parts = arg.split(separator: ":").map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i) {
                model.link.setAllowSearch(model.link.peers[i].id, parts.count > 1 && parts[1] == "on")
                model.link.setAllowFetch(model.link.peers[i].id, parts.count > 1 && parts[1] == "on")
            }
        case "linkelsewhere":   // linked Mac n's "Allow from Other Networks": n:on | n:off
            let parts = arg.split(separator: ":").map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i) {
                model.link.setAllowElsewhere(model.link.peers[i].id, parts.count > 1 && parts[1] == "on")
            }
        case "linkclipboard":   // linked Mac n's "Allow Clipboard History": n:on | n:off
            let parts = arg.split(separator: ":").map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i) {
                model.link.setAllowClipboard(model.link.peers[i].id, parts.count > 1 && parts[1] == "on")
            }
        case "linkplace":   // Omni's own place on linked Mac n, as its row opens it: n:clipboard | n:screenshots
            let parts = arg.split(separator: ":").map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i), parts.count > 1 {
                let p = model.link.peers[i].id, key = model.link.sources[p]?.first { $0.kind == parts[1] }?.key
                omniPerfLog("linkplace \(parts[1]) \(key == nil ? "not there" : "opened")")
                if let key { model.enterLinkedMac(p, folder: key) }
            }
        case "linkcopyclip":   // that menu's Copy, on result n that is a linked Mac's clip: first | n
            let clips = model.results.filter { LinkedPlaces.of($0.path)?.kind == "clipboard" }
            if let hit = arg == "first" ? clips.first : Int(arg).flatMap({ clips.indices.contains($0) ? clips[$0] : nil }) { model.copyRemoteClip(hit.path) }
        case "linkrelay":   // Settings > Linked Macs, "Relay for linked Macs": on | off
            model.link.relaysForOthers = arg == "on"
        case "linkauto":    // the same pane's "Link relayed Macs without a code": on | off
            model.link.linksOffered = arg == "on"
        case "linkoffer":   // the sheet about the Macs that linked Macs offer: link | notnow, all of them; or the map's Link for the n-th
            if arg == "notnow" { model.link.decline(model.link.asking); if model.activeSheet == .link { model.activeSheet = nil } }
            else if arg == "link" { model.link.link(model.link.listed.map(\.id)) }
            else if let o = Int(arg).flatMap({ model.link.offers.indices.contains($0) ? model.link.offers[$0] : nil }) { model.link.link(o) }
            else { omniPerfLog("linkoffer: none") }
        case "linkdecline": // the code sheet's Decline
            for p in model.link.pairings where p.state == .typing { model.link.declineRequest(p.id) }
        case "linkroute":   // linked Mac n's Connection: n:auto | n:direct | n:<m, the linked Mac to go through>
            let parts = arg.split(separator: ":").map(String.init)
            if let i = Int(parts[0]), model.link.peers.indices.contains(i), parts.count > 1 {
                let m = Int(parts[1]).flatMap { model.link.peers.indices.contains($0) ? model.link.peers[$0].id : nil }
                model.link.setRoute(model.link.peers[i].id, parts[1] == "auto" ? nil : parts[1] == "direct" ? LinkPeer.directly : m)
            }
        case "linkselect":  // the Mac selected on the map, by its name
            NotificationCenter.default.post(name: .omniPerfLinkSelect, object: arg)
        case "linkreopen":  // what the end of an index move does to the link
            model.link.reopenAfterIndexMove()
        case "linkopen":    // what a click on a linked Mac's result does, with the open reported: first | n
            let index = arg == "first" ? model.results.firstIndex { RemotePath.isRemote($0.path) } : Int(arg)
            if let i = index, model.results.indices.contains(i) {
                model.withRemoteCopy(model.results[i].path) { url in omniPerfLog("linkopen delivered \(url.lastPathComponent)") }
            }
        case "linkcancel":  // the status line's Cancel
            model.cancelRemoteOpen()
        case "linkstate":   // what the Link window and the status line are working from
            var parts = ["window=\(model.link.windowOpen)", "pairings=\(model.link.pairings.map { "\($0.name):\($0.state)" }.joined(separator: ","))",
                         "listed=\(model.link.listed.map { "\($0.name) \(LinkedMacIcon.way(model.link, $0.way))" }.joined(separator: ","))",
                         "startFailure=\(model.link.startFailure ?? "-")", "port=\(model.link.port.map(String.init) ?? "-")",
                         "remoteError=\(model.remoteError ?? "-")", "remoteOpening=\(model.remoteOpening ?? "-")",
                         "scope=\(model.linkedScope?.peer ?? "-")", "scopeFailure=\(model.link.scopeFailure ?? "-")"]
            parts.append("offers=" + model.link.offers.map { "\($0.name) via \(model.link.name(of: $0.via))\($0.refused ? " (refused)" : "")" }.joined(separator: ","))
            parts.append("asking=" + model.link.asking.map { id in model.link.offers.first { $0.id == id }?.name ?? "?" }.joined(separator: ","))
            for p in model.link.peers {
                parts.append("\(p.name):\(model.link.state(p.id)) way=\(LinkedMacIcon.status(model.link, p)) theyAllow=\(p.theyAllowSearch)\(p.theyAllowHereOnly == true ? "(same network only)" : "") allow=\(p.allowSearch) elsewhere=\(p.allowElsewhere == true) at=\(p.host ?? "-") mixable=\(model.link.mixable[p.id].map(String.init) ?? "nil") media=\(model.link.sharesMedia[p.id].map(String.init) ?? "nil") fuses=\(model.link.fusesText[p.id].map(String.init) ?? "nil") sources=\(model.link.sources[p.id]?.count ?? -1)")
            }
            omniPerfLog("linkstate " + parts.joined(separator: " | "))
        case "modelswitch":  // <small|nano>:<dir>: a model switch, the isolated run's model argument moved with it (process-local)
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2, let v = ModelVariant(rawValue: parts[0]) {
                model.modelVariant = v
                model.setModelDir(URL(fileURLWithPath: parts[1]))
            }
        case "modelreload":  // the engine and store attached again, as a switch to the same model does
            model.retryBootstrap()
        case "quit":
            NSApp.terminate(nil)
        case "closemain":   // the red button on the main window
            NSApp.windows.first { $0.title == "Omni" }?.performClose(nil)
        case "linkpaircancel":  // the sheet's Cancel while connecting or showing a code
            model.link.clearPairings()
        case "linkunlink":  // unlink linked Mac n, without the confirmation
            if let i = Int(arg), model.link.peers.indices.contains(i) { model.link.unlink(model.link.peers[i].id) }
        case "dumpui":   // what the window shows, as JSON at <path>: results with their copies, browser rows
            let groups = model.groups.map { g in g.members.map(\.path) }
            let link = model.link
            let peers: [[String: Any]] = link.peers.map { p in
                ["id": p.id, "name": p.name, "state": "\(link.state(p.id))", "mixable": link.mixable[p.id].map { $0 ? "yes" : "no" } ?? "unknown",
                 "theyAllowSearch": p.theyAllowSearch, "allowSearch": p.allowSearch, "allowFetch": p.allowFetch,
                 "sources": (link.sources[p.id] ?? []).map(\.key), "host": p.host ?? "", "port": Int(p.port ?? 0)]
            }
            let payload: [String: Any] = [
                "linkPeers": peers,
                "linkPort": Int(link.port ?? 0),
                "linkPairings": link.pairings.map { ["name": $0.name, "state": "\($0.state)"] },
                "linkedScope": model.linkedScope.map { ["peer": $0.peer, "folder": $0.folder ?? ""] } ?? [:],
                "sections": Dictionary(uniqueKeysWithValues: model.resultSections.map { ("\($0.key)", $0.value) }),
                "scores": model.groups.map { Double($0.representative.score) },
                "remoteError": model.remoteError ?? "",
                "time": Date().timeIntervalSince1970, "query": model.query, "box": model.rawQuery,
                "results": groups,
                "selection": model.selection ?? "",
                "locators": model.rawResults.prefix(10).map { "\(($0.path as NSString).lastPathComponent)|\($0.locator)" },
                "snippets": model.rawResults.prefix(10).map { "\(($0.path as NSString).lastPathComponent)|\($0.snippet)" },
                "browseFolder": model.browserListingForPerf.folder,
                "browse": model.browserListingForPerf.paths,
                "clipboardOff": model.showsClipboardOff,
                "clipboardEnabled": model.clipboardEnabled,
                "clipboardCurrent": model.clipboardCurrentPath ?? "",
                "clipboardClips": model.clipboardClipCount,
                "clipboardHasClips": model.clipboardHasClips,
                "screenshotsOff": model.showsScreenshotsOff,
                "screenshotsEnabled": model.screenshotsEnabled,
                "screenshotsAccess": model.screenshotsAccess.map { $0 ? "allowed" : "denied" } ?? "unknown",
                "screenshotsFailure": model.screenshotsFailure ?? "",
                "screenshotsHasShots": model.screenshotsHasShots,
                "screenshotsRevision": model.screenshotsRevision,
                "screenshotsExcluded": model.screenshotsExcludedApps,
                "screenshotsDiskBytes": model.screenshotsDiskBytes ?? -1,
                "timeline": ScreenTimelineState.current?.perfSummary ?? [:],
                "folderCounts": model.folderFileCounts,   // the sidebar's per-folder numbers
                "history": model.searchHistory.prefix(20).map { ["text": $0.displayText, "source": $0.source] },
                // The History folders as the sidebar words them on the model's day.
                "historyFolders": model.historyDays.map { d in
                    ["title": DayRow.title(d.day, month: d.month, today: model.calendarDay),
                     "searches": model.historyItems(in: d.range).count,
                     "open": SidebarFolds.load().isOpen(d.day, month: d.month, today: model.calendarDay)] as [String: Any]
                },
                "calendarDay": SidebarFolds.dayKey(model.calendarDay),
                "mainPoolPosts": MainPoolDrain.posted,
                "indexing": model.indexState == .indexing,
                "indexedFiles": model.indexedFiles,
                "paused": model.isPaused,
                "reconcileShown": model.reconcileShowsProgress,
                "mapFolder": model.selectedFolderForViz?.path ?? "",
                "filterFolders": model.filterFolders.map(\.path),
                "servingState": "\(model.serving.state)",
                "ignoreText": model.ignoreText,
                "previewURL": model.previewURL?.path ?? "",
                "filterRecents": model.filterRecents,
                "photoDenied": model.showPhotoDenied,
                "sidebarShown": model.sidebarShown,
                "activeSheet": model.activeSheet.map { "\($0)" } ?? "",
            ]
            var all = payload
            for (k, v) in model.perfDump() { all[k] = v }
            if let data = try? JSONSerialization.data(withJSONObject: all) {
                try? data.write(to: URL(fileURLWithPath: arg), options: .atomic)
            }
        case "about":       // Omni > About Omni; the log says whether it took the main window's place
            AboutWindow.show(model)
            omniPerfLog("about key=\(AboutWindow.window?.isKeyWindow ?? false) main=\(AboutWindow.window?.isMainWindow ?? false) canBecomeMain=\(AboutWindow.window?.canBecomeMain ?? false)")
        case "logoclick":   // n clicks on the About window's logo, <ms> apart (default 150): logoclick:5[:ms]. Real
                            // mouse events in the app's own queue, so the button's hit-testing is what answers.
            let parts = arg.split(separator: ":").map(String.init)
            let n = Int(parts.first ?? "") ?? 1, gap = Double(parts.count > 1 ? parts[1] : "") ?? 150
            guard let w = AboutWindow.window, let host = w.contentView else { omniPerfLog("logoclick: no About window"); break }
            let inHost = NSPoint(x: host.bounds.midX,
                                 y: host.safeAreaInsets.top + AboutView.topPadding + AboutView.logoSide / 2)
            let at = host.convert(host.isFlipped ? inHost : NSPoint(x: inHost.x, y: host.bounds.height - inHost.y), to: nil)
            Task { @MainActor in
                for i in 0 ..< n {
                    for (type, clicks) in [(NSEvent.EventType.leftMouseDown, 1), (.leftMouseUp, 1)] {
                        if let e = NSEvent.mouseEvent(with: type, location: at, modifierFlags: [],
                                                      timestamp: ProcessInfo.processInfo.systemUptime,
                                                      windowNumber: w.windowNumber, context: nil,
                                                      eventNumber: i, clickCount: clicks, pressure: 1) {
                            NSApp.postEvent(e, atStart: false)
                        }
                    }
                    try? await Task.sleep(for: .milliseconds(Int(gap)))
                }
                omniPerfLog("logoclick n=\(n) gap=\(Int(gap))ms developerMode=\(model.developerMode)")
            }
        case "shotwin":     // a window as the window server draws it (glass, its corners, its shadow), to a PNG:
                            // shotwin:<main|settings|about|shortcuts|sheet>|<path>[|noshadow]. sheet: the window
                            // that has a sheet with that sheet over it (a sheet's glass is drawn over its window)
            let parts = arg.split(separator: "|").map(String.init)
            guard parts.count >= 2 else { omniPerfLog("shotwin: <window>|<path>"); break }
            if parts[0] == "sheet" {
                guard let parent = NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet != nil }), let sheet = parent.attachedSheet,
                      let image = windowServerPicture(parent, under: sheet) else { omniPerfLog("shotwin: no sheet to picture"); break }
                let rep = NSBitmapImageRep(cgImage: image)
                rep.size = NSSize(width: CGFloat(image.width) / parent.backingScaleFactor, height: CGFloat(image.height) / parent.backingScaleFactor)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[1]))
                omniPerfLog("shotwin sheet \(Int(sheet.frame.width))x\(Int(sheet.frame.height)) on \(image.width)x\(image.height) -> \(parts[1])")
                break
            }
            let w: NSWindow? = switch parts[0] {
            case "about": AboutWindow.window
            case "shortcuts": ShortcutsWindow.window.flatMap { $0.isVisible ? $0 : nil }   // not by its title: that is translated
            case "settings": settingsWindow
            default: NSApp.windows.first { $0.isVisible && ($0.identifier?.rawValue.hasPrefix("main") ?? false) }
            }
            guard let w, let image = windowServerPicture(w, shadow: !parts.dropFirst(2).contains("noshadow")) else {
                omniPerfLog("shotwin: no picture of \(parts[0])"); break
            }
            let rep = NSBitmapImageRep(cgImage: image)
            rep.size = NSSize(width: CGFloat(image.width) / w.backingScaleFactor, height: CGFloat(image.height) / w.backingScaleFactor)
            try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: parts[1]))
            omniPerfLog("shotwin \(parts[0]) \(image.width)x\(image.height) -> \(parts[1])")
            // The Settings tabs that are drawn, of those there are: a strip too narrow for a language's names folds the
            // last ones into a menu, and a picture of one pane does not say which language did (Tools/i18n/shots.sh).
            if parts[0] == "settings", let bar = w.toolbar {
                omniPerfLog("settings-tabs \(bar.visibleItems?.count ?? -1)/\(bar.items.count) width=\(Int(w.frame.width))")
            }
        case "bench":       // Settings > Performance > Benchmark > Run Benchmark (returns at once; the run goes on)
            Task { await model.runPaperBenchmark(fresh: arg == "fresh") }
        case "benchresult": // Settings > Performance > Benchmark > Show Results
            Task {
                await model.refreshBenchmarkState()
                if let r = model.lastPaperReport { model.activeSheet = .paperResult(r.result.runId) }
            }
        case "benchcancel": // the progress sheet's Cancel
            model.cancelPaperRun()
        case "pressure":    // what macOS's memory-pressure source reports: warning | critical | normal
            model.memoryPressureChanged(arg == "critical" ? .critical : arg == "warning" ? .warning : .normal)
        case "powerhold":   // what PowerPolicy reports: hot | lowpower | battery | none
            model.power.onChange?(arg == "hot" ? .hot : arg == "lowpower" ? .lowPower : arg == "battery" ? .battery : nil)
        case "ocrrun":      // what an OCR run reports at its start (on) and end (off)
            if arg == "on" { model.beginOCRRun() } else { model.endOCRRun() }
        case "stall":       // the index watchdog's positive control: queue:<path> | flag
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            model.makeStallForWatchdog(parts.first ?? "", path: parts.count > 1 ? parts[1] : "")
        case "photosource": // photosource:<id>:<title>, the sidebar's click on a Photos source (no library access needed)
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            model.enterPhotoSource(PhotoLibrary.Source(id: parts.first ?? "", title: parts.count > 1 ? parts[1] : "Source"))
        case "back": model.goBack()
        case "forward": model.goForward()
        case "removefolder": model.removeRoot(URL(fileURLWithPath: arg, isDirectory: true))   // the sidebar's Remove
        case "similarat":   // similarat:<file>:<source path>, a Find Similar whose file stands in for an indexed one
            let parts = arg.split(separator: ":", maxSplits: 1).map(String.init)
            if parts.count == 2 { model.setFileQuery(URL(fileURLWithPath: parts[0]), similar: false, sourcePath: parts[1]) }
        case "filequery": model.setFileQuery(URL(fileURLWithPath: arg))   // Search by File
        case "sheettest":   // an AppKit sheet on the main window, as the update prompt (alert) or the OCR save panel (save) puts up
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil }) {
                if arg == "save" {
                    NSSavePanel().beginSheetModal(for: w) { _ in omniPerfLog("sheettest save ended") }
                } else {
                    let a = NSAlert(); a.messageText = "Test prompt"; a.addButton(withTitle: "OK"); a.addButton(withTitle: "Later")
                    a.beginSheetModal(for: w) { r in omniPerfLog("sheettest alert ended \(r.rawValue)") }
                }
                omniPerfLog("sheettest \(arg) attached=\(w.attachedSheet != nil)")
            }
        case "modelupgrade": if let to = model.modelUpgrade { model.chooseModel(to, on: settingsWindow) }   // Settings > Models' "Upgrade to ..." button (a background instance has no key window)
        case "choosemodel": if let v = ModelVariant(rawValue: arg) { model.chooseModel(EmbeddingModel(v, .current), on: settingsWindow) }   // its picker: choosemodel:nano | small
        case "embeddownload": if arg == "off" { model.embeddingDownload.cancel() } else if let v = ModelVariant(rawValue: arg) { model.downloadModel(v) }   // the download itself: nano | small | off
        case "return":      // Return in the main window: its default button (the first run's download)
            if let w = NSApp.windows.first(where: { $0.isVisible && ($0.identifier?.rawValue.hasPrefix("main") ?? false) }),
               let e = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                        windowNumber: w.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r",
                                        isARepeat: false, keyCode: 36) {
                omniPerfLog("return taken=\(w.performKeyEquivalent(with: e))")
            }
        case "sheetend":    // the attached sheet answered by its first or second button: sheetend:first | sheetend:second
            if let parent = NSApp.windows.first(where: { $0.isVisible && $0.attachedSheet != nil }), let sheet = parent.attachedSheet {
                parent.endSheet(sheet, returnCode: arg == "first" ? .alertFirstButtonReturn : .alertSecondButtonReturn)
            } else { omniPerfLog("sheetend: no sheet") }
        case "swiftsheet":  // the SwiftUI link sheet, then an AppKit one over nothing: the two routes together
            model.activeSheet = .link
        case "terminate": omniPerfLog("terminate asked"); NSApp.terminate(nil)   // what Cmd-Q and the Dock's Quit call
        case "rebootstrap": model.retryBootstrap()   // a model switch or a reopen, on the model already in hand
        case "movedb": Task { let r = await model.moveDatabaseDir(to: URL(fileURLWithPath: arg, isDirectory: true)); omniPerfLog("movedb result=\(r ?? "ok")") }
        case "testseam": model.perfSeam(arg)   // see AppModel.perfSeam
        case "shot", "shotsettings":   // the main window (or Settings), as cacheDisplay draws it (no Screen Recording needed), to <path>
            let settings = step.hasPrefix("shotsettings")
            if let w = NSApp.windows.first(where: { $0.isVisible && $0.toolbar != nil && ($0.identifier?.rawValue.hasPrefix("main") ?? false) != settings }),
               let frame = w.contentView?.superview,
               let rep = frame.bitmapImageRepForCachingDisplay(in: frame.bounds) {
                frame.cacheDisplay(in: frame.bounds, to: rep)
                try? rep.representation(using: .png, properties: [:])?.write(to: URL(fileURLWithPath: arg))
            }
        case "cliinstall":  // Settings > Serving > Install... (point -omni.cliLinkDir at a scratch folder)
            let err = CommandLineTool.install()
            omniPerfLog("cli install \(err.map { $0.isEmpty ? "cancelled" : "failed: \($0)" } ?? "ok") state=\(CommandLineTool.state)")
        case "skill":       // the Settings SKILL.md sheet's text, written to a file
            try? CommandLineTool.skillMarkdown.write(toFile: arg, atomically: true, encoding: .utf8)
        case "gentags":     // File > Generate Tags on one file
            model.requestTags([arg])
        case "addfolder":   // what Add... in the sidebar does with the chosen folder
            model.addRoots([URL(fileURLWithPath: arg, isDirectory: true)])
        case "pause":       // on: the user's Pause Indexing; off: Resume
            if arg == "on" { model.userPauseIndexing() } else { model.resumeIndexing() }
        case "pausefolder": // <path>:on|off, the sidebar's Pause/Resume on a folder
            let parts = arg.split(separator: ":").map(String.init)
            if parts.count == 2 { model.setFolderPaused(path: parts[0], parts[1] == "on") }
        case "clipboard":   // on | off | clear (Clear without its confirmation)
            if arg == "clear" { model.clearClipboardHistory() } else { model.setClipboardEnabled(arg == "on") }
        case "screenshots": // on | off | clear (Clear without its confirmation)
            if arg == "clear" { model.clearScreenshots() } else { model.setScreenshotsEnabled(arg == "on") }
        case "shotfeed":    // <dir>[|hoursAgo[|seconds apart]]: record a prepared session of PNG frames instead of the screen
            let parts = arg.split(separator: "|").map(String.init)
            if let dir = parts.first {
                model.feedScreenshots(from: URL(fileURLWithPath: dir), hoursAgo: parts.count > 1 ? Double(parts[1]) ?? 1 : 1,
                                      apart: parts.count > 2 ? Double(parts[2]) ?? 0 : 0)
            }
        case "shotselect":  // the n-th shot of the day on the timeline (negative: from the newest)
            NotificationCenter.default.post(name: .omniPerfShot, object: "select:" + arg)
        case "shotscrub":   // walk n shots back and forward on the timeline and log the decode times
            NotificationCenter.default.post(name: .omniPerfShot, object: "scrub:" + arg)
        case "shotday":     // the timeline a day back (-1) or forward (1)
            NotificationCenter.default.post(name: .omniPerfShot, object: "day:" + arg)
        case "shotdisplay": // the n-th display that has shots in the day
            NotificationCenter.default.post(name: .omniPerfShot, object: "display:" + arg)
        case "shotzoom":    // the track zoomed by a factor about the playhead, or reset
            NotificationCenter.default.post(name: .omniPerfShot, object: "zoom:" + arg)
        case "shotpan":     // a zoomed track moved by a fraction of its width
            NotificationCenter.default.post(name: .omniPerfShot, object: "pan:" + arg)
        case "shotregion":   // shotregion:<x,y,w,h in shares>|none: select a part of the shown shot
            NotificationCenter.default.post(name: .omniPerfShot, object: "region:" + arg)
        case "shotmenu":   // the menu over what is selected of it, or over all of it
            NotificationCenter.default.post(name: .omniPerfShot, object: "menu")
        case "shotsimilar":   // that menu's Find Similar
            NotificationCenter.default.post(name: .omniPerfShot, object: "similar")
        case "shotpress":   // the pointer pressed on the shot (ScreenTimelineState.perfPress)
            NotificationCenter.default.post(name: .omniPerfShot, object: "press:" + arg)
        case "shotdragfile": // the file a drag of the shown shot carries, written and timed
            NotificationCenter.default.post(name: .omniPerfShot, object: "dragfile")
        case "shotdelete":  // shot | session | day around the shown shot, without its confirmation
            NotificationCenter.default.post(name: .omniPerfShot, object: "delete:" + arg)
        case "shotdeleteask": // shot | session | day, with its confirmation
            NotificationCenter.default.post(name: .omniPerfShot, object: "deleteask:" + arg)
        case "shotdeleteresult": // the selected results that are shots, deleted without the confirmation (`ask`: with it)
            model.deleteScreenshots(atPaths: model.selectionOrdered.filter(ResultPath.isShot), confirmed: arg != "ask")
        case "promptanswer": // <button>[|seconds]: press it on the next modal prompt once that has been up so long
            let parts = arg.split(separator: "|").map(String.init)
            answerPrompt(parts.first ?? "Cancel", after: parts.count > 1 ? Double(parts[1]) ?? 1 : 1)
        case "shotopen":    // Open on the selected result (a shot: the timeline at it)
            if let path = model.selection { PhotoActions.open(path) }
        case "copypath":    // Copy Path on the selection
            model.copySelectedPaths()
        case "pasteboard":  // what Omni's copies left on the run's named pasteboard; never the user's
            let pb = OmniPasteboard.pasteboard
            guard pb != NSPasteboard.general else { omniPerfLog("pasteboard refused: no -omni.clipboard.pasteboard"); break }
            let text = (pb.string(forType: .string) ?? "").replacingOccurrences(of: "\n", with: " | ")
            omniPerfLog("pasteboard files=\(pb.pasteboardItems?.filter { $0.string(forType: .fileURL) != nil }.count ?? 0) text=\(text)")
        case "shotcopy":    // Copy on the selection, shots written out as files
            let t0 = Date()
            model.copySelectedFiles()
            omniPerfLog(String(format: "shot-copy main_ms=%.1f", Date().timeIntervalSince(t0) * 1000))
        case "shotfiles":   // what a drag of the selection writes out as it starts, timed (FileDrag.shotFiles)
            let paths = model.selectionOrdered
            let t0 = Date()
            let files = FileDrag.shotFiles(paths)
            let first = Date().timeIntervalSince(t0) * 1000
            let t1 = Date()
            _ = FileDrag.shotFiles(paths)
            let bytes = files.values.reduce(0) { $0 + (((try? FileManager.default.attributesOfItem(atPath: $1.path))?[.size] as? Int) ?? 0) }
            omniPerfLog(String(format: "shot-files shots=%d files=%d bytes=%d first_ms=%.1f again_ms=%.1f", paths.filter(ResultPath.isShot).count,
                               files.count, bytes, first, Date().timeIntervalSince(t1) * 1000))
        case "shotpromise": // the selection's promised files written into a folder, as a drop does: shotpromise:<dir>
            let dir = URL(fileURLWithPath: arg, isDirectory: true)
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let promised = model.selectionOrdered.compactMap { FileDrag.writer(for: $0, shots: [:]) as? NSFilePromiseProvider }
            let names = promised.map { PhotoPromise.shared.filePromiseProvider($0, fileNameForType: $0.fileType) }
            let t0 = Date()
            let left = OSAllocatedUnfairLock(initialState: (count: promised.count, failed: 0))
            for (provider, name) in zip(promised, names) {
                nonisolated(unsafe) let provider = provider
                PhotoPromise.shared.operationQueue(for: provider).addOperation {
                    PhotoPromise.shared.filePromiseProvider(provider, writePromiseTo: dir.appendingPathComponent(name)) { error in
                        let done = left.withLock { state in
                            state.count -= 1; if error != nil { state.failed += 1 }
                            return state
                        }
                        if done.count == 0 {
                            omniPerfLog(String(format: "shot-promise promised=%d failed=%d ms=%.0f", promised.count, done.failed,
                                               Date().timeIntervalSince(t0) * 1000))
                        }
                    }
                }
            }
            if promised.isEmpty { omniPerfLog("shot-promise promised=0") }
        case "copies":      // the other running copies, and those a launch would stand down for (the single-instance guard)
            let copies = AppDelegate.otherCopies()
            omniPerfLog("copies running=\(copies.running.map(\.processIdentifier)) sharing=\(copies.sharing.map(\.processIdentifier))")
        case "shotdecline": // macOS declining a capture, asked again after <seconds> (ScreenRecorder.declineForScript)
            model.perfDeclineScreenshots(retryAfter: Double(arg) ?? 300)
        case "shotfail":    // looks failing with <text>, until one works (ScreenRecorder.failForScript)
            model.perfFailScreenshots(arg)
        case "shotexclude": // the apps never recorded: bundle ids, comma separated (empty: none)
            model.screenshotsExcludedApps = arg.split(separator: ",").map(String.init)
        case "appearance": NSApp.appearance = NSAppearance(named: arg == "dark" ? .darkAqua : .aqua)
        default: omniPerfLog("script: unknown step \(step)")
        }
    }

    /// Named so the stall report can be checked against them: a block that is work, and one that is a wait.
    @inline(never) private static func blockSpinning(_ ms: Int) {
        let end = CFAbsoluteTimeGetCurrent() + Double(ms) / 1000
        var x = 0.0
        while CFAbsoluteTimeGetCurrent() < end { x += sin(x) }
        if x.isNaN { print(x) }
    }

    @inline(never) private static func blockWaiting(_ ms: Int) {
        let done = DispatchSemaphore(value: 0)
        DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(ms)) { done.signal() }
        done.wait()
    }

    /// Presses `title` on the next modal prompt once it has been up `seconds`, and logs how many of
    /// the jobs given to the main queue while it was up ran: none do behind a prompt that was run
    /// inside one (ModalPrompt).
    private static func answerPrompt(_ title: String, after seconds: Double) {
        prompt = (ticks: 0, up: 0, ran: 0)
        promptTimer?.invalidate()
        let t = Timer(timeInterval: 0.1, repeats: true) { _ in
            MainActor.assumeIsolated {
                prompt.ticks += 1
                guard let window = NSApp.modalWindow ?? NSApp.windows.lazy.compactMap(\.attachedSheet).first else {
                    if prompt.ticks > 300 { promptTimer?.invalidate(); omniPerfLog("promptanswer: no prompt") }
                    return
                }
                guard Double(prompt.up) * 0.1 >= seconds else {
                    prompt.up += 1
                    DispatchQueue.main.async { prompt.ran += 1 }
                    return
                }
                promptTimer?.invalidate()
                let button = buttons(in: window.contentView).first { $0.title == title }
                omniPerfLog("promptanswer: \(button == nil ? "no button" : "pressed") \(title), main queue ran \(prompt.ran) of \(prompt.up)")
                button?.performClick(nil)
            }
        }
        RunLoop.main.add(t, forMode: .common)
        promptTimer = t
    }
    private static var promptTimer: Timer?
    private static var prompt = (ticks: 0, up: 0, ran: 0)

    private static func buttons(in root: NSView?) -> [NSButton] {
        guard let root else { return [] }
        return (root as? NSButton).map { [$0] } ?? root.subviews.flatMap(buttons)
    }

    private static func firstView<T: NSView>(of type: T.Type, in root: NSView?) -> T? {
        guard let root else { return nil }
        if let hit = root as? T { return hit }
        for sub in root.subviews { if let hit = firstView(of: type, in: sub) { return hit } }
        return nil
    }

    /// A key at a time, as a person types: the box shows each character and a search runs at each
    /// word boundary, so results change the way they do under real typing.
    /// The box typed into as a hand does it: every key through `AppModel.typed`, at `ms` apart (120).
    private static func keys(_ arg: String, _ model: AppModel) async {
        let parts = arg.split(separator: "|", maxSplits: 1).map(String.init)
        let ms = parts.count > 1 ? Int(parts[1]) ?? 120 : 120
        for n in 1 ... max(1, parts[0].count) {
            model.typed(String(parts[0].prefix(n)))
            try? await Task.sleep(for: .milliseconds(ms))
        }
    }

    private static func type(_ text: String, _ model: AppModel) async {
        // The box shows what is left after parsing: a finished qualifier becomes a chip and leaves the
        // text, so each key is appended to the box and the whole typed string is parsed at each space.
        var typed = ""
        for ch in text {
            typed.append(ch)
            if ch == " " { model.applyParsedQuery(typed); model.search() }
            else { model.query += String(ch) }
            try? await Task.sleep(for: .milliseconds(ch == " " ? 140 : 75))
        }
        model.applyParsedQuery(typed); model.search()
    }

    /// The `set:` step. Each name is one Settings control, assigned exactly as the control assigns
    /// it, so its didSet (persist, apply, restart) runs as it would from the UI.
    private static func applySetting(_ name: String, _ v: String, _ model: AppModel) {
        let on = v == "on"
        switch name {
        case "memory": model.memoryHeadroomGB = Double(v) ?? model.memoryHeadroomGB   // headroom, GB
        case "group": model.groupNearDuplicates = on
        case "instant": model.instantSearchEnabled = on
        case "ane": model.computeUnit = on ? .neuralEngine : .gpu   // the "Use the Neural Engine (ANE)" switch
        case "maxImage": model.maxImageDimension = Int(v) ?? model.maxImageDimension
        case "maxFrames": model.maxVideoFrames = Int(v) ?? model.maxVideoFrames
        case "chunk": model.maxTextChunkChars = Int(v) ?? model.maxTextChunkChars
        case "minImage": model.minImageDimension = Int(v) ?? 0
        case "minAudio": model.minAudioSeconds = Double(v) ?? 0
        case "minVideo": model.minVideoSeconds = Double(v) ?? 0
        case "minText": model.minTextChars = Int(v) ?? 0
        case "dataless":   // skip | download | evict
            model.evictDownloadedFiles = v == "evict"
            model.skipDatalessFiles = v == "skip"
        case "tags": model.imageTagsEnabled = on
        case "recents": model.recentsLimit = Int(v) ?? model.recentsLimit
        case "historyMode": if let m = HistoryMode(rawValue: v) { model.historyMode = m }
        case "historyDays": model.historyRetentionDays = Int(v) ?? model.historyRetentionDays
        case "servingHistory": model.saveServingHistory = on
        case "developerMode": model.developerMode = on   // what five clicks on the About logo set
        case "shareResults": model.shareProfilingResults = on   // Settings > Performance > Benchmark > Share results
        case "serve": model.serving.enabled = on
        case "servePort": model.serving.port = Int(v) ?? model.serving.port
        case "serveScope": if let sc = ServingScope(rawValue: v) { model.serving.scope = sc }
        case "serveToken": model.serving.bearerToken = v
        case "ocrWidth": OCRSession.Settings.batchWidth = Int(v) ?? 0
        case "ignoreAdd": model.applyIgnoreText(model.ignoreText + "\n" + v)
        case "ignoreRevert": model.revertIgnore()
        default: omniPerfLog("set: unknown setting \(name)")
        }
    }

    /// The Settings window, open: the one with a toolbar that is not a main window.
    @MainActor private static var settingsWindow: NSWindow? {
        NSApp.windows.first { $0.isVisible && $0.toolbar != nil && !($0.identifier?.rawValue.hasPrefix("main") ?? false) }
    }

    /// A window of Omni's own as the window server composites it: Liquid Glass, the window's own
    /// corners and its shadow, none of which `cacheDisplay` (the `shot` step) can draw. A process
    /// may always read its own windows, so this needs no Screen Recording grant, where
    /// `screencapture -l` from a terminal that has none returns nothing. `CGWindowListCreateImage`
    /// left the SDK in macOS 15 and is still in CoreGraphics, so it is found by name; ScreenCaptureKit,
    /// its replacement, asks for the grant even for one's own window.
    private static func windowServerPicture(_ w: NSWindow, shadow: Bool) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, UInt32, UInt32, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImage") else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        let includingWindow: UInt32 = 1 << 3                    // kCGWindowListOptionIncludingWindow
        let ignoreFraming: UInt32 = 1 << 0, bestResolution: UInt32 = 1 << 3
        return create(.null, includingWindow, UInt32(w.windowNumber),
                      shadow ? bestResolution : bestResolution | ignoreFraming)?.takeRetainedValue()
    }

    /// A window and its sheet, over the two frames' union, by number: "everything above this window" put another
    /// app's window in the picture when this one was behind it.
    private static func windowServerPicture(_ w: NSWindow, under sheet: NSWindow) -> CGImage? {
        typealias CreateImage = @convention(c) (CGRect, CFArray, UInt32) -> Unmanaged<CGImage>?
        guard let symbol = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "CGWindowListCreateImageFromArray"),
              let top = NSScreen.screens.first?.frame.maxY else { return nil }
        let create = unsafeBitCast(symbol, to: CreateImage.self)
        let both = w.frame.union(sheet.frame)
        let rect = CGRect(x: both.minX, y: top - both.maxY, width: both.width, height: both.height)   // the window server counts from the top
        // The numbers themselves are the array's values, as that call wants them; front to back.
        var numbers = [sheet, w].map { UnsafeRawPointer(bitPattern: UInt($0.windowNumber)) }
        guard let windows = CFArrayCreate(nil, &numbers, numbers.count, nil) else { return nil }
        return create(rect, windows, 1 << 3)?.takeRetainedValue()
    }

    private static func splitView(in view: NSView?) -> NSSplitView? {
        guard let view else { return nil }
        if let s = view as? NSSplitView { return s }
        for sub in view.subviews { if let s = splitView(in: sub) { return s } }
        return nil
    }
}

extension Notification.Name {
    /// PerfScript's `bsort:` step: the folder browser treats it as a click on that column header.
    static let omniPerfBrowseSort = Notification.Name("omni.perf.browseSort")
    static let omniPerfSettingsTab = Notification.Name("omni.perf.settingsTab")
    static let omniPerfSidebarSelect = Notification.Name("omni.perf.sidebarSelect")
    static let omniPerfLinkFold = Notification.Name("omni.perf.linkFold")
    static let omniPerfLinkSelect = Notification.Name("omni.perf.linkSelect")
    static let omniPerfHistoryFold = Notification.Name("omni.perf.historyFold")
    static let omniPerfOCRView = Notification.Name("omni.perf.ocrView")
    static let omniPerfOCRPage = Notification.Name("omni.perf.ocrPage")
}


/// The OCR workspace, driven and read from a script: the session's own calls, as its buttons make
/// them, so a run in the app can reproduce a state machine's hole (review 2026-11-06). Steps:
/// `ocropen:<path>[:<path>]`, `ocrleave`, `ocrstop`, `ocrpause`, `ocrresume`, `ocrselect:<page id>`,
/// `ocrstep:<delta>`, `ocrtab:<index>`, `ocrtype:<text>` (a keystroke into the editor), `ocrfind:<text>`,
/// `ocrdump:<path>`, `ocrwait:done>=N|running>=N|phase=<name>|settled|thumbs>=N`.
extension PerfScript {
    private static func ocrStep(_ step: String, _ model: AppModel) -> Bool {
        guard step.hasPrefix("ocr"), let session = OCRSession.current else { return false }
        let name = step.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
        let arg = step.split(separator: ":", maxSplits: 1).dropFirst().first.map(String.init) ?? ""
        switch name {
        case "ocropen": session.open(urls: arg.split(separator: ":").map { URL(fileURLWithPath: String($0)) })
        case "ocrleave": model.ocrMode = false
        case "ocrstop": session.cancel()
        case "ocrpause": session.pause()
        case "ocrresume": session.resume()
        case "ocrselect": session.select(Int(arg) ?? 0)
        case "ocrstep": session.step(by: Int(arg) ?? 1)
        case "ocrtab":
            if let i = Int(arg), session.documents.indices.contains(i) { session.selectDocument(id: session.documents[i].id) }
        case "ocrfind": session.find = arg
        case "ocrclosetab":   // a tab's close box
            if let i = Int(arg), session.documents.indices.contains(i) { session.closeDocument(id: session.documents[i].id) }
        case "ocrclear": session.clear()   // File > Close Document
        case "ocrsave": session.exportMarkdown()   // File > Save Markdown
        case "ocrroute":   // a drop of a web address onto the pane: DropRouter, on a private pasteboard
            let pb = NSPasteboard(name: NSPasteboard.Name("omni.perf.route"))
            pb.clearContents()
            if let url = URL(string: arg) { pb.writeObjects([url as NSURL]) }
            DropRouter.handle(pb, model: model, ocr: session)
        case "ocrsend": Transcribe.send([arg], model: model, ocr: session)   // Transcribe on a result
        case "ocrtype":
            guard let editor = ocrEditor() else { omniPerfLog("ocrtype: no editor on screen"); return true }
            editor.window?.makeFirstResponder(editor)
            if arg == "<backspace>" { editor.deleteBackward(nil) }
            else { editor.insertText(arg, replacementRange: editor.selectedRange()) }
        case "ocrdump":
            let payload = ocrSnapshot(session)
            if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys]) {
                try? data.write(to: URL(fileURLWithPath: arg), options: .atomic)
            }
        default: return false
        }
        return true
    }

    private static func ocrSnapshot(_ session: OCRSession) -> [String: Any] {
        let done = session.pages.filter { $0.state == .done }.map(\.id)
        return [
            "phase": "\(session.phase)", "busy": session.isBusy,
            "tabs": session.documents.map { ["id": $0.id, "name": $0.name, "pages": $0.pageIDs.count] as [String: Any] },
            "visibleDocument": session.visibleDocument?.name ?? "",
            "documentName": session.documentName, "runningDocumentName": session.runningDocumentName,
            "states": session.pages.map { "\($0.id):\($0.state)\($0.truncatedByStop ? "/cut" : "")\($0.restored ? "/restored" : "")" },
            "textCounts": session.pages.indices.map { session.texts.indices.contains($0) ? session.texts[$0].count : -1 },
            "donePages": done,
            "sections": session.sectionIDs,
            "markdownChars": session.documentMarkdown.count,
            "editorChars": ocrEditor()?.string.count ?? -1,
            "editorTop": ocrEditor()?.enclosingScrollView?.contentView.bounds.origin.y ?? -1,
            "edit": session.documentEdit?.count ?? -1,
            "unsavedEdits": session.hasUnsavedEdits,
            "readout": session.readoutVisible, "elapsed": session.elapsed,
            "paused": session.isPaused, "holding": session.isHolding,
            "groupRunning": session.isGroupRunning, "prefilled": session.prefilled, "prefillTarget": session.prefillTarget,
            "queue": "\(session.queueCompleted) of \(session.queueTotal)",
            "hasCompleted": session.hasCompletedPages, "completedPages": session.completedPages,
            "notice": session.notice ?? "",
            "selection": session.selection ?? -1, "visibleIndex": session.visibleIndex ?? -1, "railSelection": session.railSelection ?? -1,
            "matches": session.matchCount,
            "previewing": session.previewing?.path ?? "",
            "thumbs": session.pages.filter { $0.thumbnail != nil }.count,
            "time": Date().timeIntervalSince1970,
        ]
    }

    /// Holds the script until the workspace is in the named state, five minutes at most.
    private static func ocrWait(_ condition: String) async {
        let t0 = Date()
        func met(_ s: OCRSession) -> Bool {
            func count(_ prefix: String) -> Int? { condition.hasPrefix(prefix) ? Int(condition.dropFirst(prefix.count)) : nil }
            if let n = count("done>=") { return s.pages.filter { $0.state == .done }.count >= n }
            if let n = count("running>=") { return s.pages.filter { $0.state == .running }.count >= n }
            if let n = count("thumbs>=") { return s.pages.filter { $0.thumbnail != nil }.count >= n }
            if condition.hasPrefix("phase=") { return "\(s.phase)".hasPrefix(condition.dropFirst(6)) }
            if condition == "settled" { return !s.isBusy && !s.pages.contains { $0.state == .running } }
            return true
        }
        while Date().timeIntervalSince(t0) < 300 {
            if let s = OCRSession.current, met(s) { break }
            try? await Task.sleep(for: .milliseconds(25))
        }
        omniPerfLog(String(format: "ocrwait %@ %.1fs", condition, -t0.timeIntervalSinceNow))
    }

    /// The transcript's editor, if the workspace is showing it.
    private static func ocrEditor() -> NSTextView? {
        func find(_ view: NSView?) -> NSTextView? {
            guard let view else { return nil }
            if let text = view as? OCRSourceTextView, text.isEditable { return text }
            for sub in view.subviews { if let hit = find(sub) { return hit } }
            return nil
        }
        return find(NSApp.windows.first { $0.isVisible && $0.toolbar != nil }?.contentView)
    }

    /// The first scroll view under `view`, depth first (settingsscroll).
    static func firstScrollView(in view: NSView?) -> NSScrollView? {
        guard let view else { return nil }
        if let sv = view as? NSScrollView, sv.documentView != nil { return sv }
        for v in view.subviews { if let sv = firstScrollView(in: v) { return sv } }
        return nil
    }
}
