import Foundation

/// Numbers and times in text for an agent, the command line or another program: always as an English Mac writes
/// them, whatever language Omni runs in and whatever the Mac's region is.
///
/// `.formatted()` takes the Mac's own format, and a tool's answer said "66.158 indexed" of 66,158 files on a Mac set
/// to German: a number a model reads as sixty-six. A served line is read by a model and compared by the evals, so it
/// has one format (the words are English already: L10n.swift).
enum Served {
    static let locale = Locale(identifier: "en_US")

    /// "5:53 PM": a time of day.
    static func time(_ d: Date) -> String {
        d.formatted(Date.FormatStyle(date: .omitted, time: .shortened, locale: locale))
    }
}

extension BinaryInteger {
    /// "66,158".
    var served: String { formatted(IntegerFormatStyle<Self>(locale: Served.locale)) }
}
