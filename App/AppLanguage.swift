import Foundation

/// The language Omni draws in: the system's, or one chosen in Settings > General or on the welcome screen.
///
/// THE CHOICE IS `AppleLanguages` IN OMNI'S OWN DEFAULTS, the key System Settings > Language & Region > Applications
/// writes for an app: one place, so the two never disagree, and AppKit's menus, every formatter and the string
/// lookups all follow it without being told. It is read once, when the process starts, so a change waits for a restart
/// (`Updater.relaunch`). A second mechanism that swaps the strings in a running app leaves the parts it cannot reach
/// (the system's own menus and panels, a formatter made earlier) in the language before.
///
/// The region's formats (dates, numbers, units) stay the Mac's: the language is chosen here, the region in System
/// Settings.
enum AppLanguage {
    /// What Omni is translated into, in the order the picker lists them. `en` first: the development language.
    static let codes = ["en", "zh-Hans", "zh-Hant", "ja", "ko", "de", "fr", "es"]

    /// Each language by its own name, never translated: someone looking for theirs reads it in theirs.
    static func name(_ code: String) -> String {
        switch code {
        case "zh-Hans": return "简体中文"
        case "zh-Hant": return "繁體中文"
        case "ja": return "日本語"
        case "ko": return "한국어"
        case "de": return "Deutsch"
        case "fr": return "Français"
        case "es": return "Español"
        default: return "English"
        }
    }

    /// The language this process was started in.
    static let running: String = match(Bundle.main.preferredLocalizations) ?? "en"

    /// The choice kept for Omni, nil when it follows the system. A launch argument (`-AppleLanguages "(de)"`, how a
    /// test draws a language) counts as one: that process runs in it.
    static var chosen: String? {
        let defaults = UserDefaults.standard
        if let argued = defaults.volatileDomain(forName: UserDefaults.argumentDomain)["AppleLanguages"] { return match(argued) }
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return match(defaults.persistentDomain(forName: id)?["AppleLanguages"])
    }

    /// Keep `code`, or follow the system again.
    static func choose(_ code: String?) {
        if let code, codes.contains(code) {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
    }

    /// Run in `code` from now on: keep it and start Omni again. The Mac's own language is kept as "follow the system",
    /// so a later change in System Settings is still followed.
    @MainActor static func switchTo(_ code: String) {
        guard codes.contains(code), code != running else { return }
        choose(code == wouldRun(nil) ? nil : code)
        Updater.relaunch()
    }

    /// The language a start would run in with `choice` kept: the choice, else the first of the Mac's languages Omni has.
    static func wouldRun(_ choice: String?) -> String {
        if let choice, codes.contains(choice) { return choice }
        return match(UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"]) ?? "en"
    }

    /// The first of `preferences` Omni is translated into, as the system matches them ("zh-TW" is zh-Hant, "de-AT" de).
    private static func match(_ preferences: Any?) -> String? {
        guard let list = preferences as? [String], !list.isEmpty else { return nil }
        // `preferredLocalizations` falls back to the first of `from` when nothing matches: that is not a match.
        for wanted in list {
            let got = Bundle.preferredLocalizations(from: codes, forPreferences: [wanted]).first
            if let got, got != "en" || wanted.hasPrefix("en") { return got }
        }
        return nil
    }
}
