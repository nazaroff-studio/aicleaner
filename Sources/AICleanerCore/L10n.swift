import Foundation

/// The app speaks Russian or English, following the language chosen for macOS (or for AICleaner
/// alone in System Settings → General → Language & Region → Applications). Both texts sit side by
/// side in the code, so they cannot drift apart and interpolated values stay in place:
///
///     tr("В архиве: \(n)", "In the archive: \(n)")
///
/// `AICLEANER_LANG=ru|en` overrides it (CLI, screenshots). Tests run in Russian.
public enum L10n {
    public enum Language: String, Sendable { case ru, en }

    nonisolated(unsafe) public static var language: Language = detect()

    public static var isRussian: Bool { language == .ru }

    static func detect() -> Language {
        if let forced = ProcessInfo.processInfo.environment["AICLEANER_LANG"].flatMap(Language.init(rawValue:)) {
            return forced
        }
        if NSClassFromString("XCTestCase") != nil { return .ru }  // test expectations are written in Russian
        // In the app bundle (it has en.lproj and ru.lproj) this also respects a language set for AICleaner
        // alone; the CLI has no bundle localizations and follows the system order.
        let bundled = Set(Bundle.main.localizations).isSuperset(of: ["ru", "en"])
        let first = (bundled ? Bundle.main.preferredLocalizations.first : nil)
            ?? Locale.preferredLanguages.first
            ?? "en"
        return first.hasPrefix("ru") ? .ru : .en
    }
}

/// Russian or English text, by the current language (see `L10n`).
@inline(__always)
public func tr(_ ru: @autoclosure () -> String, _ en: @autoclosure () -> String) -> String {
    L10n.isRussian ? ru() : en()
}

public extension BinaryInteger {
    /// "1 173" in Russian, "1,173" in English, whatever the system's region.
    var grouped: String {
        let f = NumberFormatter()
        f.numberStyle = .decimal
        f.locale = Locale(identifier: tr("ru_RU", "en_US"))
        return f.string(from: NSNumber(value: Int64(self))) ?? "\(self)"
    }
}
