import Foundation
import AppKit
import CryptoKit
import OmniKit

/// In-app updater. Reads a small JSON manifest published next to the DMG on hanxiao.io/omni,
/// compares versions, and - if a newer build exists - downloads the versioned DMG (with progress),
/// verifies its MD5, then installs it: it mounts the image, stages the notarized Omni.app, replaces
/// the running app bundle in place, and relaunches. No Sparkle / no third-party dependency.
@MainActor
enum Updater {
    /// Manifest the release CI writes alongside Omni-<version>.dmg.
    private static let publishedFeed = "https://hanxiao.io/omni/latest.json"
    /// An isolated test instance reads the feed its own launch argument names (`-omni.update.feedURL`).
    private static var feedURL: String {
        guard AppModel.isolatedByLaunchArgument else { return publishedFeed }
        return UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)["omni.update.feedURL"] as? String ?? publishedFeed
    }
    private static let lastCheckKey = "omni.update.lastCheckEpoch"
    private static var inProgress = false
    private static var offerOnScreen = false
    private static let progressUI = UpdateProgress()

    struct Manifest: Decodable { let version: String; let url: String; let md5: String? }
    /// What went wrong, twice from one literal: `shown` in the app's language, for an alert, and `message` in English,
    /// which `stage` and `latest()` hand to `omni upgrade` (what a command prints is not translated). The English is
    /// the literal itself: what a lookup answers from a table that does not exist.
    struct UpdateError: LocalizedError {
        let message: String, shown: String
        init(_ text: LocalizedStringResource) {
            shown = String(localized: text)
            message = String(localized: text.defaultValue, table: "English", bundle: .main, locale: Locale(identifier: "en_US"))
        }
        var errorDescription: String? { message }
    }
    /// An error as an alert says it.
    private static func shown(_ error: Error) -> String { (error as? UpdateError)?.shown ?? error.localizedDescription }

    static var currentVersion: String {
        Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
    }

    /// Semantic-ish compare of dotted versions ("0.1.16"). True iff `a` is strictly newer than `b`.
    static func isNewer(_ a: String, than b: String) -> Bool {
        let pa = a.split(separator: ".").map { Int($0) ?? 0 }
        let pb = b.split(separator: ".").map { Int($0) ?? 0 }
        for i in 0 ..< max(pa.count, pb.count) {
            let x = i < pa.count ? pa[i] : 0
            let y = i < pb.count ? pb[i] : 0
            if x != y { return x > y }
        }
        return false
    }

    /// Background check at most once per 24h; silent unless an update is found.
    static func checkOnLaunchIfDue() {
        let now = Date().timeIntervalSince1970
        let last = UserDefaults.standard.double(forKey: lastCheckKey)
        guard now - last > 86_400 else { return }
        check(userInitiated: false)
    }

    /// What is published now.
    static func latest() async throws -> Manifest {
        // Cache-bust the manifest so a check sees new releases promptly even behind a CDN.
        guard let url = URL(string: "\(feedURL)?t=\(Int(Date().timeIntervalSince1970))") else { throw UpdateError(.init("The feed has no address.", comment: "Why Omni could not check for updates, under \"Couldn\u{2019}t check for updates\"")) }
        var req = URLRequest(url: url)
        req.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        req.timeoutInterval = 15
        let (data, _) = try await URLSession.shared.data(for: req)
        return try JSONDecoder().decode(Manifest.self, from: data)
    }

    /// How far an update is, for `omni upgrade`.
    enum Stage { case idle, downloading(Double), installing, relaunching, failed(String) }
    private(set) static var stage = Stage.idle

    /// Why an update nobody is watching does not begin just now. The menu's asks a person, who sees all of this.
    static var reasonNotNow: String? {
        if inProgress { return nil }   // under way: the command follows it
        if OCRSession.current?.hasUnsavedEdits == true { return "a transcript has unsaved edits; save it in Omni first" }
        if AppModel.shared?.isPaperRunning == true { return "a benchmark is running; let it finish, or omni benchmark --cancel" }
        return nil
    }

    /// `omni upgrade`: the menu's update without its window, question or alert. It says how it goes in `stage`.
    static func upgradeUnattended(to m: Manifest) {
        guard !inProgress else { return }
        stage = .downloading(0)
        startUpdate(m, attended: false)
    }

    /// Check now. `userInitiated` (the menu command) also reports "up to date" / errors; the launch
    /// check stays silent unless there's an update.
    static func check(userInitiated: Bool) {
        Task {
            do {
                let m = try await latest()
                // Stamped on an answer, not on asking: a launch with no network cost the next 24 h.
                if !userInitiated { OmniPrefs.set(Date().timeIntervalSince1970, forKey: lastCheckKey) }
                if isNewer(m.version, than: currentVersion) {
                    // A version the user explicitly skipped stays quiet on launch checks; the
                    // menu command always shows it again (the user asked).
                    if !userInitiated, UserDefaults.standard.string(forKey: "omni.skipVersion") == m.version { return }
                    await promptAndInstall(m)
                } else if userInitiated {
                    info(String(localized: "You\u{2019}re up to date", comment: "Alert title after Check for Updates: no newer version"),
                         String(localized: "Omni \(currentVersion) is the latest version.", comment: "Alert text under \"You\u{2019}re up to date\". %@ is the version (\"0.25.4\")"))
                }
            } catch {
                if userInitiated {
                    info(String(localized: "Couldn\u{2019}t check for updates", comment: "Alert title after Check for Updates: the check failed; the reason follows"), shown(error))
                }
            }
        }
    }

    /// PerfScript's `updateprompt:`: the offer of a release that is not real, downloading from `url`.
    static func promptForPerfScript(url: String) {
        Task { await promptAndInstall(Manifest(version: "99.0.0", url: url, md5: nil)) }
    }

    private static func promptAndInstall(_ m: Manifest) async {
        // One offer at a time. The launch check and the menu check could both get here: their sheets
        // queued on the window, Install on both started two downloads, and Cancel stopped only one,
        // so the app later quit to install the other.
        guard !inProgress, !offerOnScreen else { return }
        offerOnScreen = true
        // Pull the changelog for every release between what the user has and what's offered, so the
        // prompt shows what they actually gain (they may be several versions behind). Best-effort:
        // an empty string just falls back to the plain prompt.
        let notes = await fetchReleaseNotes(from: currentVersion, to: m.version)
        let a = NSAlert()
        a.messageText = String(localized: "Omni \(m.version) is available", comment: "Alert title: a newer version can be installed. %@ is its version (\"0.25.4\")")
        a.informativeText = String(localized: "You have \(currentVersion).", comment: "Alert text under \"Omni ... is available\". %@ is the installed version (\"0.25.3\")")
        if !notes.isEmpty { a.accessoryView = notesView(notes) }
        a.addButton(withTitle: String(localized: "Install and Relaunch", comment: "Button of the update alert: install the new version and start Omni again"))   // default (rightmost, Return)
        a.addButton(withTitle: String(localized: "Later", comment: "Button of the update alert: not now, ask again another day")).keyEquivalent = "\u{1b}"  // Esc dismisses (HIG: cancel-equivalent)
        a.addButton(withTitle: String(localized: "Skip This Version", comment: "Button of the update alert: do not offer this version again"))
        present(a) { response in
            offerOnScreen = false
            switch response {
            case .alertFirstButtonReturn:
                startUpdate(m)
            case .alertThirdButtonReturn:
                // Stop the daily launch check from re-prompting for this version.
                OmniPrefs.set(m.version, forKey: "omni.skipVersion")
            default:
                break
            }
        }
    }

    /// THE PROMPT NEVER HOLDS THE APP. It was `runModal()`: the launch check found a release and
    /// the main thread sat in a modal loop until somebody answered - the launch pass never started,
    /// so a Mac left alone after an update was released indexed nothing (measured: an instance with
    /// 0.19.0 published logged no crawl in 3 minutes). A sheet on the main window instead, or the
    /// alert's own window, non-modal, when there is no window to hang it on.
    private static func present(_ a: NSAlert, _ done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
        if let w = NSApp.mainWindow ?? NSApp.windows.first(where: { $0.isVisible && $0.canBecomeMain }) {
            a.beginSheetModal(for: w) { response in MainActor.assumeIsolated { done(response) } }
            return
        }
        let buttons = AlertButtons(a, done)
        a.layout()
        for b in a.buttons { b.target = buttons; b.action = #selector(AlertButtons.pressed(_:)) }
        a.window.center()
        a.window.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    /// The buttons of an alert shown in its own window: each closes it and answers as runModal would.
    @MainActor private final class AlertButtons: NSObject {
        private static var live: [AlertButtons] = []
        let alert: NSAlert
        let done: @MainActor (NSApplication.ModalResponse) -> Void
        init(_ alert: NSAlert, _ done: @escaping @MainActor (NSApplication.ModalResponse) -> Void) {
            self.alert = alert; self.done = done
            super.init()
            Self.live.append(self)
        }
        @objc func pressed(_ sender: NSButton) {
            let i = alert.buttons.firstIndex(of: sender) ?? 1
            alert.window.orderOut(nil)
            Self.live.removeAll { $0 === self }
            done(NSApplication.ModalResponse(rawValue: NSApplication.ModalResponse.alertFirstButtonReturn.rawValue + i))
        }
    }

    // MARK: - Release notes (GitHub)

    /// The repo is public, so its releases API needs no auth. Each release body carries a
    /// "What's changed since vX" bullet list (see .github/workflows/release.yml).
    private static let releasesURL = "https://api.github.com/repos/hanxiao/omni-macos/releases?per_page=100"
    private struct GHRelease: Decodable { let tag_name: String; let name: String?; let body: String? }

    /// Release tags are "v0.3.9"; the manifest/About version is "0.3.9".
    private static func releaseVersion(_ tag: String) -> String {
        tag.hasPrefix("v") ? String(tag.dropFirst()) : tag
    }

    /// Concatenated changelogs for every release in (current, target], newest first. "" on any failure.
    private static func fetchReleaseNotes(from current: String, to target: String) async -> String {
        guard let url = URL(string: releasesURL) else { return "" }
        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        do {
            let (data, _) = try await URLSession.shared.data(for: req)
            // The API returns releases newest-first, which is the order we want to display.
            let releases = try JSONDecoder().decode([GHRelease].self, from: data)
            let sections = releases.compactMap { r -> String? in
                let v = releaseVersion(r.tag_name)
                guard isNewer(v, than: current), !isNewer(v, than: target) else { return nil }   // current < v <= target
                let header = (r.name?.isEmpty == false ? r.name! : "Omni \(v)")
                let changes = changesSection(r.body ?? "")
                return changes.isEmpty ? header : "\(header)\n\(changes)"
            }
            return sections.joined(separator: "\n\n")
        } catch { return "" }
    }

    /// The "What's changed" bullets from a release body, dropping the repeated "## Install" footer and
    /// the "## What's changed..." heading (the per-version header above it already says the version).
    private static func changesSection(_ body: String) -> String {
        var s = body
        if let r = s.range(of: "\n## Install") { s = String(s[..<r.lowerBound]) }
        let kept = s.split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.hasPrefix("#") }
            .joined(separator: "\n")
        return kept.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// A read-only, selectable, vertically scrolling changelog for the NSAlert accessory. Version
    /// headers are bold so the multi-version list scans at a glance; colors are semantic so it adapts
    /// to light/dark mode.
    ///
    /// TEXTKIT 1, LAID OUT BEFORE IT IS SHOWN (#28). `NSTextView(frame:)` is TextKit 2, which lays
    /// out only what is on screen and estimates the rest: scrolling corrected the estimate and the
    /// document grew under the scroll position (432 -> 447 -> 462 pt over one scroll of three
    /// releases' notes), so the text jumped between positions. Laid out in full up front, the
    /// height is final before the first scroll; a changelog is a few kilobytes.
    private static func notesView(_ text: String) -> NSView {
        let w: CGFloat = 420, h: CGFloat = 240
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: w, height: h))
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        scroll.drawsBackground = true
        let tv = NSTextView(usingTextLayoutManager: false)
        tv.frame = NSRect(x: 0, y: 0, width: w, height: h)
        tv.isEditable = false
        tv.isSelectable = true
        tv.drawsBackground = true
        tv.backgroundColor = .textBackgroundColor
        tv.textContainerInset = NSSize(width: 6, height: 6)
        tv.textStorage?.setAttributedString(notesAttributed(text))
        tv.isVerticallyResizable = true
        tv.isHorizontallyResizable = false
        tv.minSize = NSSize(width: 0, height: h)
        tv.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        tv.textContainer?.widthTracksTextView = true
        tv.textContainer?.containerSize = NSSize(width: w - 12, height: CGFloat.greatestFiniteMagnitude)
        scroll.documentView = tv
        if let lm = tv.layoutManager, let tc = tv.textContainer { lm.ensureLayout(for: tc) }
        tv.sizeToFit()
        return scroll
    }

    /// Render the changelog: bold for version-header lines (anything that isn't a "- " bullet or blank),
    /// regular for bullets. Semantic colors keep it correct in both appearances.
    private static func notesAttributed(_ text: String) -> NSAttributedString {
        let body = NSFont.systemFont(ofSize: 12)
        let header = NSFont.boldSystemFont(ofSize: 12)
        let out = NSMutableAttributedString()
        let lines = text.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() {
            let isHeader = !line.isEmpty && !line.hasPrefix("-")
            out.append(NSAttributedString(string: line, attributes: [
                .font: isHeader ? header : body,
                .foregroundColor: NSColor.labelColor,
            ]))
            if i < lines.count - 1 { out.append(NSAttributedString(string: "\n", attributes: [.font: body])) }
        }
        return out
    }

    // MARK: - Update flow

    private static func startUpdate(_ m: Manifest, attended: Bool = true) {
        inProgress = true
        progressUI.silent = !attended
        Task { @MainActor in
            defer { inProgress = false }
            var dmg: URL?, stagedApp: URL?
            do {
                guard let url = URL(string: m.url) else { throw UpdateError(.init("The update has an invalid download URL.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\"")) }
                progressUI.show(String(localized: "Updating Omni", comment: "Title of the small progress window while an update downloads and installs"))
                progressUI.onCancel = { downloadTask?.cancel() }
                progressUI.status(String(localized: "Downloading Omni \(m.version)\u{2026}", comment: "Status in the update's progress window. %@ is the version (\"0.25.4\")"))
                progressUI.fraction(0)
                let file = try await download(url)
                dmg = file

                stage = .installing
                progressUI.cancellable(false)   // past this point the steps are not interruptible
                progressUI.status(String(localized: "Verifying\u{2026}", comment: "Status in the update's progress window: the download is being checked"))
                progressUI.indeterminate()
                if let want = m.md5?.lowercased() {
                    let actual = await Task.detached(priority: .userInitiated) { md5Hex(file) }.value
                    if actual != want { throw UpdateError(.init("The download\u{2019}s checksum did not match the published MD5.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\"")) }
                }

                progressUI.status(String(localized: "Installing\u{2026}", comment: "Status in the update's progress window"))
                // mountAndStage also re-verifies the staged app's signature before returning, so a
                // corrupt download is rejected before we ever touch the installed copy. Off-main so
                // the long ditto/codesign do not stall the UI.
                let staged = try await Task.detached(priority: .userInitiated) { try mountAndStage(dmg: file) }.value
                stagedApp = staged

                let dest = Bundle.main.bundleURL
                let parent = dest.deletingLastPathComponent()
                guard FileManager.default.isWritableFile(atPath: parent.path) else {
                    throw UpdateError(.init("Omni can\u{2019}t write to \(parent.path). Move Omni to your Applications folder, or install the update manually.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\". %@ is the path of the folder Omni is in"))
                }
                progressUI.status(String(localized: "Omni will relaunch to finish updating\u{2026}", comment: "Status in the update's progress window, just before Omni quits and starts again"))
                stage = .relaunching
                // The command that asked reads the stage every half second; the app is gone after this.
                if !attended { try? await Task.sleep(for: .seconds(1.5)) }
                try launchReplaceAndQuit(staged: staged, dest: dest, dmg: file, attended: attended)   // quits the app
            } catch {
                progressUI.close()
                stage = .failed(error.localizedDescription)
                if let stagedApp { try? FileManager.default.removeItem(at: stagedApp.deletingLastPathComponent()) }
                if !attended { if let dmg { try? FileManager.default.removeItem(at: dmg) }; return }
                // User-cancelled: just close - the fallback alert is for real failures.
                if (error as? URLError)?.code == .cancelled { return }
                fallback(m, dmg: dmg, reason: shown(error))
            }
        }
    }

    /// In-flight update download, so the progress panel's Cancel button can stop it. Cleared
    /// when the download completes; cancel is a no-op past that point (install is atomic).
    private static var downloadTask: URLSessionDownloadTask?

    /// Download `url` to a temp .dmg, reporting progress to the panel. Returns the local file URL.
    private static func download(_ url: URL) async throws -> URL {
        var req = URLRequest(url: url)
        req.timeoutInterval = 60
        let delegate = DownloadDelegate { f in
            Task { @MainActor in
                progressUI.fraction(f)
                if case .downloading = stage { stage = .downloading(f) }
            }
        }
        let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate(); downloadTask = nil }
        return try await withCheckedThrowingContinuation { cont in
            delegate.continuation = cont
            let task = session.downloadTask(with: req)
            downloadTask = task
            task.resume()
        }
    }

    /// Mount the DMG, copy the contained Omni.app to a private staging dir, detach. Runs off the main
    /// actor (Process I/O). Returns the staged app URL.
    nonisolated private static func mountAndStage(dmg: URL) throws -> URL {
        let mount = try attach(dmg)
        defer { try? detach(mount) }
        let appInDmg = mount.appendingPathComponent("Omni.app")
        guard FileManager.default.fileExists(atPath: appInDmg.path) else {
            throw UpdateError(.init("Omni.app was not found inside the disk image.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\""))
        }
        let staging = FileManager.default.temporaryDirectory.appendingPathComponent("omni-update-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true)
        let stagedApp = staging.appendingPathComponent("Omni.app")
        do {
            try runProcess("/usr/bin/ditto", [appInDmg.path, stagedApp.path])   // preserves signature
            // Reject anything that is not a valid signed bundle before it can replace the install.
            try runProcess("/usr/bin/codesign", ["--verify", "--deep", "--strict", stagedApp.path])
            try checkSigner(of: stagedApp)
        } catch {
            try? FileManager.default.removeItem(at: staging)
            throw error
        }
        return stagedApp
    }

    /// Signed by whoever signed this copy, not only signed: a valid signature is anybody's. A copy with no team of its
    /// own (ad hoc, a test build) has nothing to compare with.
    nonisolated static func checkSigner(of app: URL) throws {
        var me: SecCode?, mine: SecStaticCode?, info: CFDictionary?
        guard SecCodeCopySelf([], &me) == errSecSuccess, let me, SecCodeCopyStaticCode(me, [], &mine) == errSecSuccess, let mine,
              SecCodeCopySigningInformation(mine, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let signing = info as? [String: Any], let team = signing[kSecCodeInfoTeamIdentifier as String] as? String,
              let id = signing[kSecCodeInfoIdentifier as String] as? String else { return }
        var theirs: SecStaticCode?, requirement: SecRequirement?
        let rule = "identifier \"\(id)\" and anchor apple generic and certificate leaf[subject.OU] = \"\(team)\""
        guard SecRequirementCreateWithString(rule as CFString, [], &requirement) == errSecSuccess,
              SecStaticCodeCreateWithPath(app as CFURL, [], &theirs) == errSecSuccess, let theirs,
              SecStaticCodeCheckValidity(theirs, SecCSFlags(rawValue: kSecCSStrictValidate), requirement) == errSecSuccess else {
            throw UpdateError(.init("The update is not signed by Omni\u{2019}s developer.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\""))
        }
    }

    nonisolated private static func attach(_ dmg: URL) throws -> URL {
        let out = try runProcessData("/usr/bin/hdiutil", ["attach", "-nobrowse", "-noverify", "-noautoopen", "-plist", dmg.path])
        guard let plist = try PropertyListSerialization.propertyList(from: out, options: [], format: nil) as? [String: Any],
              let entities = plist["system-entities"] as? [[String: Any]] else {
            throw UpdateError(.init("Couldn\u{2019}t mount the disk image.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\""))
        }
        for e in entities { if let mp = e["mount-point"] as? String, !mp.isEmpty { return URL(fileURLWithPath: mp) } }
        throw UpdateError(.init("The disk image mounted with no mount point.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\""))
    }

    nonisolated private static func detach(_ mount: URL) throws {
        try runProcess("/usr/bin/hdiutil", ["detach", mount.path, "-quiet"])
    }

    /// Replace `dest` with `staged` after this process exits, then relaunch - via a detached shell
    /// helper that reparents to launchd when we quit, so it survives our termination. Quits the app; does not return.
    ///
    /// THE OLD COPY GOES LAST. The new one is copied whole beside it first and the two change names, so a copy that
    /// fails (a full disk) leaves the app that was there, and it is opened again. The old bundle was
    /// removed before the copy began, and then a copy that failed left the Mac with no Omni.
    private static func launchReplaceAndQuit(staged: URL, dest: URL, dmg: URL, attended: Bool) throws {
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        pid="$1"; src="$2"; dst="$3"; front="$4"; shift 4
        new="$dst.new"; old="$dst.old"
        start() { if [ $# -gt 0 ]; then /usr/bin/open $front "$dst" --args "$@"; else /usr/bin/open $front "$dst"; fi; }
        i=0; while kill -0 "$pid" 2>/dev/null; do sleep 0.2; i=$((i+1)); [ "$i" -gt 600 ] && break; done
        /bin/rm -rf "$new" "$old"
        if /usr/bin/codesign --verify --deep --strict "$src" && /usr/bin/ditto "$src" "$new" && /bin/mv "$dst" "$old"; then
          /bin/mv "$new" "$dst" || /bin/mv "$old" "$dst"
          /usr/bin/xattr -dr com.apple.quarantine "$dst" 2>/dev/null || true
        fi
        /bin/rm -rf "$new" "$old" "$(/usr/bin/dirname "$src")"
        start "$@"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        // In the background when nobody asked at this Mac. An isolated test instance comes back isolated: without
        // its arguments it would open on the user's own index.
        p.arguments = ["-c", script, "omni-update", String(pid), staged.path, dest.path, attended ? "" : "-g"]
            + (AppModel.isolatedByLaunchArgument ? Array(CommandLine.arguments.dropFirst()) : [])
        do { try p.run() } catch { throw UpdateError(.init("Couldn\u{2019}t start the installer: \(error.localizedDescription)", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\". %@ is the system's own reason")) }
        // The installer has its copy: every update through 0.25.1 left its image in the temporary folder.
        try? FileManager.default.removeItem(at: dmg)
        NSApp.terminate(nil)   // may come back first: an open sheet is closed before the app goes
    }

    /// Omni again once this process has ended, with nothing replaced: what is read only at launch (the language chosen
    /// in Settings) is read again. The same rule as the installer's: an isolated test instance comes back isolated,
    /// here with the `OMNI_` variables it was started under as well, so that the script driving it goes on being read
    /// (Tools/i18n/switch.sh). Quits the app; a quit that is refused (a transcript with unsaved edits) leaves this one
    /// running, and the helper then opens what is already open.
    static func relaunch() {
        var open: [String] = []
        if AppModel.isolatedByLaunchArgument {
            for (key, value) in ProcessInfo.processInfo.environment.sorted(by: { $0.key < $1.key }) where key.hasPrefix("OMNI_") {
                open += ["--env", "\(key)=\(value)"]
            }
        }
        open.append(Bundle.main.bundlePath)
        let arguments = AppModel.isolatedByLaunchArgument ? Array(CommandLine.arguments.dropFirst()) : []
        if !arguments.isEmpty { open += ["--args"] + arguments }
        let script = """
        pid="$1"; shift
        i=0; while kill -0 "$pid" 2>/dev/null; do sleep 0.1; i=$((i+1)); [ "$i" -gt 600 ] && break; done
        /usr/bin/open "$@"
        """
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = ["-c", script, "omni-relaunch", String(ProcessInfo.processInfo.processIdentifier)] + open
        guard (try? p.run()) != nil else { return }
        NSApp.terminate(nil)
    }

    /// Automatic install failed: fall back to the manual path - save the DMG to Downloads and open
    /// it so the user can drag the new Omni onto Applications themselves.
    private static func fallback(_ m: Manifest, dmg: URL?, reason: String) {
        let a = NSAlert()
        a.messageText = String(localized: "Couldn\u{2019}t install the update automatically", comment: "Alert title: the update failed to install by itself; the reason follows, and the disk image can be opened by hand")
        a.informativeText = reason
        a.addButton(withTitle: String(localized: "Open Disk Image", comment: "Button under \"Couldn\u{2019}t install the update automatically\": open the downloaded .dmg in the Finder"))
        a.addButton(withTitle: String(localized: "Cancel", comment: "Alert button"))
        guard a.runModal() == .alertFirstButtonReturn else { if let dmg { try? FileManager.default.removeItem(at: dmg) }; return }
        if let dmg {
            let downloads = FileManager.default.urls(for: .downloadsDirectory, in: .userDomainMask).first ?? FileManager.default.temporaryDirectory
            let dst = downloads.appendingPathComponent("Omni-\(m.version).dmg")
            try? FileManager.default.removeItem(at: dst)
            if (try? FileManager.default.moveItem(at: dmg, to: dst)) != nil {
                NSWorkspace.shared.open(dst)
            } else {
                NSWorkspace.shared.open(dmg)
            }
        } else if let url = URL(string: "https://hanxiao.io/omni/") {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Helpers

    @discardableResult
    nonisolated private static func runProcessData(_ launchPath: String, _ args: [String]) throws -> Data {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: launchPath)
        p.arguments = args
        let out = Pipe(); p.standardOutput = out; p.standardError = Pipe()
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard p.terminationStatus == 0 else {
            throw UpdateError(.init("\((launchPath as NSString).lastPathComponent) failed (exit \(p.terminationStatus)).", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\". %@ is the name of a system tool (\"hdiutil\", \"ditto\", \"codesign\"), the number its exit status"))
        }
        return data
    }

    @discardableResult
    nonisolated private static func runProcess(_ launchPath: String, _ args: [String]) throws -> Data {
        try runProcessData(launchPath, args)
    }

    nonisolated private static func md5Hex(_ fileURL: URL) -> String {
        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return "" }
        return Insecure.MD5.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    private static func info(_ title: String, _ body: String) {
        let a = NSAlert()
        a.messageText = title
        a.informativeText = body
        a.addButton(withTitle: String(localized: "OK", comment: "Alert button"))
        a.runModal()
    }
}

/// URLSession download delegate that reports byte progress and bridges completion to async/await.
private final class DownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let onProgress: @Sendable (Double) -> Void
    var continuation: CheckedContinuation<URL, Error>?
    private var savedURL: URL?

    init(onProgress: @escaping @Sendable (Double) -> Void) { self.onProgress = onProgress }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask,
                    didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 { onProgress(Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)) }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        // The temp file is deleted as soon as this returns, so move it now (synchronously).
        if let http = downloadTask.response as? HTTPURLResponse, http.statusCode != 200 { return }
        let dst = FileManager.default.temporaryDirectory.appendingPathComponent("omni-update-\(UUID().uuidString).dmg")
        if (try? FileManager.default.moveItem(at: location, to: dst)) != nil { savedURL = dst }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error {
            continuation?.resume(throwing: error)
        } else if let savedURL {
            continuation?.resume(returning: savedURL)
        } else {
            let code = (task.response as? HTTPURLResponse)?.statusCode
            continuation?.resume(throwing: Updater.UpdateError(
                code.map { LocalizedStringResource("Download failed (HTTP \($0)).", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\". The number is the server's status (404)") }
                    ?? LocalizedStringResource("The download couldn\u{2019}t be saved.", comment: "Why an update could not be installed, under \"Couldn\u{2019}t install the update automatically\"")))
        }
        continuation = nil
    }
}

/// A small, native progress panel for the download/install. Determinate during download, switches to
/// an indeterminate barber-pole for the verify/install steps.
@MainActor
private final class UpdateProgress {
    private var window: NSWindow?
    private let label = NSTextField(labelWithString: "")
    private let bar = NSProgressIndicator()
    private var cancelButton: NSButton?
    /// Invoked by the Cancel button (set per update run; cleared by cancellable(false)).
    var onCancel: (() -> Void)?
    /// An update from the command line: the command says how it goes, and no window comes up on a Mac somebody is using.
    var silent = false

    func show(_ title: String) {
        guard !silent else { return }
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 132),
                             styleMask: [.titled], backing: .buffered, defer: false)
            w.isReleasedWhenClosed = false
            w.title = title
            let content = NSView(frame: w.contentRect(forFrameRect: w.frame))
            label.frame = NSRect(x: 24, y: 78, width: 352, height: 36)
            label.lineBreakMode = .byTruncatingTail
            label.maximumNumberOfLines = 2
            bar.frame = NSRect(x: 24, y: 50, width: 352, height: 18)
            bar.style = .bar
            bar.minValue = 0; bar.maxValue = 1
            bar.isIndeterminate = false
            // A multi-hundred-MB download must be escapable (HIG: cancel for lengthy operations);
            // the titled-only window deliberately has no close button, so this is the way out.
            let cancel = NSButton(title: String(localized: "Cancel", comment: "Button of the update's progress window: stop the download"), target: self, action: #selector(cancelPressed))
            cancel.bezelStyle = .rounded
            cancel.frame = NSRect(x: 300, y: 10, width: 76, height: 30)
            cancelButton = cancel
            content.addSubview(label); content.addSubview(bar); content.addSubview(cancel)
            w.contentView = content
            w.center()
            window = w
        }
        window?.title = title
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func status(_ s: String) { label.stringValue = s }

    func fraction(_ f: Double) {
        bar.isIndeterminate = false
        bar.doubleValue = max(0, min(1, f))
    }

    func indeterminate() {
        bar.isIndeterminate = true
        bar.startAnimation(nil)
    }

    func close() {
        bar.stopAnimation(nil)
        window?.orderOut(nil)
        cancellable(true)   // reset for the next run
    }

    func cancellable(_ on: Bool) {
        cancelButton?.isEnabled = on
        if !on { onCancel = nil }
    }

    @objc private func cancelPressed() { onCancel?() }
}
