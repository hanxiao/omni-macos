import AppKit
import OmniKit

/// Watches the general pasteboard and hands each accepted change to the clipboard history.
///
/// macOS posts no notification when the pasteboard changes, so this polls `changeCount`, which is
/// how every clipboard manager does it. Twice a second is below what a person can copy and paste
/// between, and one integer read costs nothing measurable.
///
/// What is read, in order: text (plain, or rich text as plain), then an image. Text wins when both
/// are present, because spreadsheets and word processors put an image preview beside the text a
/// person meant to copy; a bare URL beside an image loses to the image, which is what copying a
/// picture in a browser produces.
///
/// THE MAIN THREAD READS BYTES AND ENCODES NOTHING (`Reading`). A picture that text wins over is
/// not read at all, and a TIFF is made a PNG on the monitor's queue: on the main thread that
/// encode held it for every picture any app copied, and for every spreadsheet cell copied with
/// its preview, whose PNG was then thrown away.
///
/// Never recorded: items marked concealed or transient (see `ClipboardHistory.skippedTypes`),
/// copied Finder files, which are already files, and the copies Omni makes itself (Copy Path, a
/// transcript, a serving token), which carry `OmniPasteboard.ownType`. What the user copies is
/// recorded whichever app is in front, Omni included.
@MainActor
final class ClipboardMonitor {
    private let history: ClipboardHistory
    private var timer: Timer?
    private var lastChange: Int
    private let queue = DispatchQueue(label: "omni.clipboard", qos: .utility)
    /// Called on the main actor after a clip is stored.
    var onStored: ((URL) -> Void)?
    /// The clip holding what is on the clipboard NOW, with its text when it is text. Nil when the
    /// current content was not recorded (concealed, a file, empty) or has not been stored yet.
    private(set) var current: (url: URL, text: String?)?

    init(history: ClipboardHistory) {
        self.history = history
        self.lastChange = Self.pasteboard.changeCount
    }

    /// The pasteboard read: the system's, or for an isolated run a named one a harness writes
    /// (`-omni.clipboard.pasteboard <name>`, launch argument only), so a measured instance never
    /// reads what the user copies.
    static var pasteboard: NSPasteboard { OmniPasteboard.pasteboard }

    func start() {
        guard timer == nil else { return }
        // Whatever was on the pasteboard before capture started is not recorded, but if an earlier
        // session recorded it, that clip is the current one: pasting it must not find itself.
        lastChange = Self.pasteboard.changeCount
        if let reading = Self.read(Self.pasteboard) {
            let change = lastChange, history = history
            queue.async {
                guard let clip = reading.resolved(), let url = history.existingFile(for: clip) else { return }
                let text = clip.text
                Task { @MainActor [weak self] in
                    guard let self, self.timer != nil, self.lastChange == change else { return }   // stopped, or copied over meanwhile
                    self.current = (url, text)
                }
            }
        }
        let t = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.poll() }
        }
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func stop() {
        timer?.invalidate()
        timer = nil
    }

    private func poll() {
        let pb = Self.pasteboard
        let change = pb.changeCount
        guard change != lastChange else { return }
        lastChange = change
        // Whatever it was, the clip just stored is no longer what the pasteboard holds: left set, it
        // hid that clip from an exact search for as long as reading stayed denied.
        current = nil
        // Denied in System Settings > Privacy > Paste from Other Apps: reading would get nothing.
        if Self.accessDenied { return }
        guard let reading = Self.read(pb) else { return }
        let history = history
        queue.async {
            guard let clip = reading.resolved(), let url = try? history.save(clip) else { return }
            let text = clip.text
            Task { @MainActor [weak self] in
                guard let self, self.lastChange == change else { return }   // superseded meanwhile
                self.current = (url, text)
                self.onStored?(url)
            }
        }
    }

    /// The user set Omni to "Deny" for pasting from other apps (macOS 15.4 and later).
    static var accessDenied: Bool {
        if #available(macOS 15.4, *) { return NSPasteboard.general.accessBehavior == .alwaysDeny }
        return false
    }

    /// What a pasteboard holds, as the main thread reads it: bytes, nothing decoded. `resolved()`
    /// makes the clip, and is where a TIFF is encoded, so it runs on the monitor's queue.
    enum Reading: Sendable {
        case text(String)
        case png(Data)
        /// A TIFF still to be made a PNG. `text` is the bare URL copied beside it, which is the
        /// clip when the TIFF does not decode.
        case tiff(Data, text: String?)

        func resolved() -> ClipboardClip? {
            switch self {
            case .text(let s): return .text(s)
            case .png(let png): return .image(png)
            case .tiff(let tiff, let text):
                if let png = NSBitmapImageRep(data: tiff)?.representation(using: .png, properties: [:]) { return .image(png) }
                return text.map { .text($0) }
            }
        }
    }

    static func read(_ pb: NSPasteboard) -> Reading? {
        let types = (pb.types ?? []).map(\.rawValue)
        guard !types.isEmpty, !ClipboardHistory.shouldSkip(types: types) else { return nil }
        if types.contains(NSPasteboard.PasteboardType.fileURL.rawValue) { return nil }

        let text = (pb.string(forType: .string) ?? richText(pb))
            .flatMap { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : $0 }
        // Text wins over a picture unless it is a bare URL, so only then is the picture read.
        if let text, !isBareURL(text) { return .text(text) }
        if let png = pb.data(forType: .png) { return .png(png) }
        if let tiff = pb.data(forType: .tiff) { return .tiff(tiff, text: text) }
        return text.map { .text($0) }
    }

    /// The clip a pasteboard holds, decided and encoded here: for a caller already off the main
    /// thread, or one that only asks whether there is a clip.
    static func clip(from pb: NSPasteboard) -> ClipboardClip? { read(pb)?.resolved() }

    private static func richText(_ pb: NSPasteboard) -> String? {
        if let rtf = pb.data(forType: .rtf),
           let s = NSAttributedString(rtf: rtf, documentAttributes: nil)?.string { return s }
        if let html = pb.data(forType: .html),
           let s = NSAttributedString(html: html, documentAttributes: nil)?.string { return s }
        return nil
    }

    private static func isBareURL(_ s: String) -> Bool {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !t.contains(where: \.isWhitespace), let u = URL(string: t) else { return false }
        return u.scheme != nil && u.host != nil
    }
}

private extension ClipboardClip {
    /// The words of a text clip.
    var text: String? { if case .text(let s) = self { return s }; return nil }
}

/// Every copy Omni makes on the user's behalf goes through here, marked so the clipboard history
/// does not record Omni's own output. `concealed` also sets the nspasteboard.org concealed type,
/// which other clipboard managers honour too: the serving token is a credential.
enum OmniPasteboard {
    /// The system's pasteboard, or for an isolated run the named one it was given
    /// (`-omni.clipboard.pasteboard <name>`, launch argument only): what the clipboard history
    /// reads and what Omni's own copies go to, so a measured instance neither reads nor replaces
    /// what the user copied.
    nonisolated(unsafe) static let pasteboard: NSPasteboard = {
        let args = UserDefaults.standard.volatileDomain(forName: UserDefaults.argumentDomain)
        if let name = args["omni.clipboard.pasteboard"] as? String, !name.isEmpty {
            return NSPasteboard(name: .init(name))
        }
        return .general
    }()
    static let ownType = NSPasteboard.PasteboardType(ClipboardHistory.ownType)
    static let concealedType = NSPasteboard.PasteboardType("org.nspasteboard.ConcealedType")

    static func copy(_ string: String, concealed: Bool = false) {
        let pb = pasteboard
        pb.clearContents()
        pb.declareTypes([.string, ownType] + (concealed ? [concealedType] : []), owner: nil)
        pb.setString(string, forType: .string)
        pb.setString("", forType: ownType)
        if concealed { pb.setString("", forType: concealedType) }
    }

    /// A picture Omni made (a shot from the screen history), as PNG.
    static func copyImage(png: Data) {
        let pb = pasteboard
        pb.clearContents()
        pb.declareTypes([.png, ownType], owner: nil)
        pb.setData(png, forType: .png)
        pb.setString("", forType: ownType)
    }

    /// Files, as Finder copies them - one pasteboard item per file - with `text` on the first item
    /// for a paste into a text field. The clipboard history records NONE of this, twice over: it
    /// skips anything carrying a file URL, and the first item carries `ownType` as well. Without
    /// that, Omni copying a result would land the copy in the Clipboard folder, where it is indexed,
    /// found, and copied again. `pb` is a parameter so that guard can be checked on a private
    /// pasteboard instead of the user's clipboard.
    static func copyFiles(_ files: [URL], text: String, to pb: NSPasteboard = pasteboard) {
        guard !files.isEmpty else { copy(text); return }
        pb.clearContents()
        let items = files.enumerated().map { i, url -> NSPasteboardItem in
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if i == 0 {
                item.setString(text, forType: .string)
                item.setString("", forType: ownType)
            }
            return item
        }
        pb.writeObjects(items)
    }
}

/// Confirmation for deleting the whole clipboard history, shared by the sidebar and Settings.
@MainActor
enum ClipboardClear {
    static func confirm(_ model: AppModel) {
        let n = model.clipboardClipCount
        let alert = NSAlert()
        alert.messageText = String(localized: "Clear clipboard history?", comment: "Alert title before every clip of the clipboard history is deleted")
        alert.informativeText = String(localized: "\(n) clips will be deleted.", comment: "Plural. One: \"1 clip will be deleted.\". Alert text before the clipboard history is cleared; the number of clips kept")
        alert.addButton(withTitle: String(localized: "Clear Clipboard History", comment: "Alert button: deletes every clip of the clipboard history"))
        alert.addButton(withTitle: String(localized: "Cancel", comment: "Alert button"))
        alert.buttons.first?.hasDestructiveAction = true
        ModalPrompt.sheet(alert) { if $0 == .alertFirstButtonReturn { model.clearClipboardHistory() } }
    }
}
