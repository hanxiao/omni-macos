import XCTest

/// The app's words exist in every language it offers (docs/notes/ui.md, "Eight languages").
///
/// The catalogs are JSON, read here as `Tools/i18n/catalog.py check` reads them: a key added to the code and synced
/// without its translations fails the suite, and not a user who meets one English sentence in a German window. A
/// translation whose placeholders are not the English ones is worse than a missing one: `%@` where the code passes
/// an Int is a crash in that language only.
final class LocalizationCatalogTests: XCTestCase {
    private static let languages = ["zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"]
    /// The plural forms a language must give (CLDR); the others fall back to "other".
    private static let forms: [String: [String]] = ["zh-Hans": ["other"], "zh-Hant": ["other"], "ja": ["other"], "ko": ["other"],
                                                    "de": ["one", "other"], "fr": ["one", "other"], "es": ["one", "other"]]
    private static let app = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().appendingPathComponent("App")
    private static let tables = ["Localizable", "InfoPlist", "ServicesMenu", "AppShortcuts"]

    private func strings(_ table: String) throws -> [String: [String: Any]] {
        let data = try Data(contentsOf: Self.app.appendingPathComponent(table + ".xcstrings"))
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["sourceLanguage"] as? String, "en")
        return try XCTUnwrap(root["strings"] as? [String: [String: Any]])
    }

    /// What a localization says: one text, or its plural forms, or a shortcut's phrases.
    private func texts(_ localization: Any?) -> [String: String]? {
        guard let l = localization as? [String: Any] else { return nil }
        if let set = l["stringSet"] as? [String: Any], let values = set["values"] as? [String] {
            guard set["state"] as? String != "new" || !values.isEmpty else { return nil }
            return Dictionary(uniqueKeysWithValues: values.enumerated().map { ("phrase \($0.offset)", $0.element) })
        }
        if let plural = (l["variations"] as? [String: Any])?["plural"] as? [String: [String: Any]] {
            return plural.compactMapValues { ($0["stringUnit"] as? [String: Any])?["value"] as? String }
        }
        guard let unit = l["stringUnit"] as? [String: Any], let value = unit["value"] as? String else { return nil }
        return ["": value]
    }

    /// A format string's placeholders by argument position: "%2$@ of %1$lld" is ["lld", "@"].
    private func placeholders(_ text: String) -> [String] {
        let spec = try! NSRegularExpression(pattern: #"%(?:(\d+)\$)?[-+ 0#]*\d*(?:\.\d+)?(lld|llu|ld|lu|lf|d|u|f|@|s|x|X|c|e|g|a)"#)
        let plain = text.replacingOccurrences(of: "%%", with: "")
        var found: [Int: String] = [:], next = 0
        for m in spec.matches(in: plain, range: NSRange(plain.startIndex..., in: plain)) {
            let kind = String(plain[Range(m.range(at: 2), in: plain)!])
            let position: Int
            if let r = Range(m.range(at: 1), in: plain) { position = Int(plain[r]) ?? 0 } else { next += 1; position = next }
            found[position] = ["ld": "lld", "d": "lld", "lu": "llu", "u": "llu", "lf": "f"][kind] ?? kind
        }
        return found.keys.sorted().map { found[$0]! }
    }

    private func names(_ text: String) -> [String] {
        let name = try! NSRegularExpression(pattern: #"\$\{\w+\}"#)
        return name.matches(in: text, range: NSRange(text.startIndex..., in: text)).map { String(text[Range($0.range, in: text)!]) }.sorted()
    }

    func testEveryKeyIsInEveryLanguageWithTheEnglishPlaceholders() throws {
        var problems: [String] = [], keys = 0
        for table in Self.tables {
            for (key, entry) in try strings(table) {
                guard entry["shouldTranslate"] as? Bool != false, entry["extractionState"] as? String != "stale" else { continue }
                keys += 1
                let localizations = entry["localizations"] as? [String: Any] ?? [:]
                let english = texts(localizations["en"]) ?? ["": key]
                let phrases = english.keys.contains { $0.hasPrefix("phrase") }
                let source = english["other"] ?? english[""] ?? english.values.first ?? key
                for language in Self.languages {
                    guard let translated = texts(localizations[language]), !translated.isEmpty else {
                        problems.append("\(table) \(language): missing: \(key)"); continue
                    }
                    if english.count > 1, !phrases {
                        for form in Self.forms[language]! where translated[form] == nil { problems.append("\(table) \(language): no '\(form)' form: \(key)") }
                    }
                    for (form, text) in translated {
                        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { problems.append("\(table) \(language): empty: \(key)") }
                        if phrases {
                            if !text.contains("${applicationName}") { problems.append("\(table) \(language): a phrase without the app's name: \(text)") }
                            continue
                        }
                        let want = placeholders(source), got = placeholders(text)
                        // A plural's form may leave the number out; nothing may add a placeholder or change its type.
                        let fewer = english.count > 1 && got.count < want.count && got.allSatisfy(want.contains)
                        if got != want, !fewer { problems.append("\(table) \(language): placeholders \(got) for \(want) (\(form)): \(key)") }
                        if names(text) != names(source) { problems.append("\(table) \(language): ${names} differ: \(key)") }
                    }
                }
            }
        }
        XCTAssertGreaterThan(keys, 800, "the catalogs were not read")
        XCTAssertTrue(problems.isEmpty, "\(problems.count) problems, the first: \(problems.sorted().prefix(12).joined(separator: " | "))")
    }

    /// The placeholder reader itself: it is what stands between a translation and a crash.
    func testPlaceholdersAreReadByPosition() {
        XCTAssertEqual(placeholders("%lld of %@"), ["lld", "@"])
        XCTAssertEqual(placeholders("%2$@ 中的 %1$lld"), ["lld", "@"])
        XCTAssertEqual(placeholders("100%% of %d"), ["lld"])
        XCTAssertEqual(placeholders("%@ %"), ["@"])
        XCTAssertNotEqual(placeholders("%@ of %@"), placeholders("%lld of %@"))
    }
}
