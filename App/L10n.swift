import Foundation
import OmniKit

// THE APP'S WORDS, IN EIGHT LANGUAGES (docs/notes/ui.md, "Eight languages"). The rules, for whoever adds a string:
//
// - A literal handed straight to a SwiftUI text initializer (Text, Button, Label, Toggle, .help ...) is a key of
//   App/Localizable.xcstrings by itself. Anything else someone reads is `String(localized: "...", comment: "...")`,
//   one whole sentence a key, with its numbers and names interpolated: never fragments joined with `+`, never
//   `.lowercased()` to fit a word into a sentence, never `n == 1 ? "" : "s"` (a plural is the catalog's variation:
//   write the plural with the Int interpolated and begin the comment `Plural. One: "1 file".`).
// - What an agent, the command line or a log gets stays English and in a fixed format: a tool's answer is read by
//   a model, and compared by the evals. The same goes for the search qualifiers (`kind:`, `in:`, `after:`), a grammar.
// - What the index stores stays as it is stored. A locator is drawn through `Locator.display`.
// - `Tools/i18n/catalog.py sync` after a build brings the catalog up to the code; `catalog.py check` and
//   LocalizationCatalogTests refuse a key that lacks a language or whose placeholders differ.

/// A passage's place, drawn. The index keeps it in the engine's own words ("Page 3", "Line 12", "Slide 3", and "Text"
/// for the words read off a picture), which `read_file` and every agent take as they are: a stored locator is never
/// translated, only what is drawn of it. A sheet's range ("Guests A12:E21"), a time ("1:20:00") and anything else come
/// back as stored. The engine wrote these three patterns itself, so reading them back is not a guess at a language.
enum Locator {
    static func display(_ stored: String) -> String {
        if stored == "Text" { return String(localized: "Text", comment: "A passage's place: the words read off a picture or a screenshot") }
        guard let space = stored.firstIndex(of: " "), stored[stored.index(after: space)...].allSatisfy(\.isASCIIDigit),
              let n = Int(stored[stored.index(after: space)...]), n >= 1 else { return stored }
        switch stored[..<space] {
        case "Page": return String(localized: "Page \(n)", comment: "A passage's place in a document: its page. %lld is the page number")
        case "Line": return String(localized: "Line \(n)", comment: "A passage's place in a text file: its first line. %lld is the line number")
        case "Slide": return String(localized: "Slide \(n)", comment: "A passage's place in a presentation: its slide. %lld is the slide number")
        default: return stored
        }
    }
}

private extension Character {
    var isASCIIDigit: Bool { isASCII && isNumber }
}

/// English spells some verbs as it spells a noun, and a catalog key has one translation: "Index" over the sidebar's
/// folders is a noun and on a button a verb ("Indexieren", "建立索引"). The verb gets a key of its own.
enum Verb {
    static var index: String { String(localized: "Index (verb)", defaultValue: "Index", comment: "Button and menu item: start reading the folders into the index (a verb; the noun is the key \"Index\")") }
    static var search: String { String(localized: "Search (verb)", defaultValue: "Search", comment: "Default button of the file dialog that picks a file to search by (a verb; the noun is the key \"Search\")") }
    static var go: String { String(localized: "Go (button)", defaultValue: "Go", comment: "Default button of the Go to Folder sheet: opens the folder that was typed (the menu's title is the key \"Go\")") }
}

extension PhotoLibrary.Source {
    /// The source's name as it is drawn: the whole library in the app's language, an album by its own name. `title`
    /// is what the index and an agent get, and stays as stored.
    var shownTitle: String {
        isAll ? String(localized: "Photos Library", comment: "The whole Photos library as a source Omni indexes, named as macOS names the library itself") : title
    }
}

/// A sentence the engine wrote, as a window shows it. OmniKit and OmniLink write their failures in English, because a
/// log, a served answer and a test read the same text; a window looks the sentence up by its English, and shows the
/// English when the catalog has no such key (one with a system error inside it, for one).
enum EngineText {
    static func shown(_ english: String) -> String {
        Bundle.main.localizedString(forKey: english, value: english, table: nil)
    }

    /// The sentences `shown` is asked for, so that the catalog has them: change one in the engine and change it here.
    /// Never called.
    private static var known: [String] {
        [String(localized: "The index is busy finishing some maintenance.", comment: "Waiting screen at launch (Sources/OmniKit/VectorStore.swift): the index cannot be opened yet"),
         String(localized: "Another copy of Omni has the index open.", comment: "Waiting screen at launch (VectorStore.swift): a second Omni is using the same index"),
         String(localized: "The index's vector file cannot be read right now.", comment: "Waiting screen at launch (VectorStore.swift): a file of the index did not answer, for example on a drive that is asleep"),
         String(localized: "The index could not be upgraded to the new format.", comment: "Waiting screen at launch (VectorStore.swift): a one-time upgrade of the index did not finish"),
         String(localized: "The frame could not be read.", comment: "Settings > Capture, beside \"Not recording\" (ScreenHistory.swift): a screenshot's pixels could not be read"),
         String(localized: "The video could not be started.", comment: "Settings > Capture, beside \"Not recording\" (ScreenHistory.swift): the file screenshots are stored in could not be begun"),
         String(localized: "The frame could not be encoded.", comment: "Settings > Capture, beside \"Not recording\" (ScreenHistory.swift): a screenshot could not be written into the video"),
         String(localized: "Local Network access is off for Omni. Turn it on in System Settings > Privacy & Security > Local Network.", comment: "Link a Mac sheet, in place of the list of Macs (OmniLink/LinkNode.swift). Name the System Settings panes as macOS names them in this language")]
    }
}

/// A number a person reads, as their region writes it ("1,5", "42 %"), with a unit a translation can change (French
/// writes Go and Mo). `String(format:)` writes a point everywhere.
enum Amount {
    static func number(_ v: Double, digits: Int) -> String { v.formatted(.number.precision(.fractionLength(digits))) }
    static func gb(_ v: Double, digits: Int = 1) -> String {
        String(localized: "\(number(v, digits: digits)) GB", comment: "A size in gigabytes. %@ is the number, already written for the region. French writes Go")
    }
    static func mbPerSecond(_ v: Double) -> String {
        String(localized: "\(number(v, digits: 1)) MB/s", comment: "A download's speed, megabytes a second. %@ is the number. French writes Mo/s")
    }
    /// "42%", "42 %": whole percents, made once (a results list asks for one per row).
    static func percent(_ fraction: Double) -> String { percents[Int(saturating: (max(0, min(1, fraction)) * 100).rounded())] }
    private static let percents: [String] = (0 ... 100).map { (Double($0) / 100).formatted(.percent.precision(.fractionLength(0))) }
}

