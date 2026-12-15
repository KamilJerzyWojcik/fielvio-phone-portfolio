import Foundation

/// The one lookup/formatting boundary for app copy. Foundation's
/// String(localized:locale:) does not select the lookup language; choose its
/// localization bundle explicitly so UIKit, measurements and SwiftUI agree.
public enum MobileLocalization {
    public static func languageCode(locale: Locale) -> String {
        let requested = locale.language.languageCode?.identifier ?? "en"
        return MobileStringKey.supportedLanguageCodes.contains(requested) ? requested : "en"
    }

    public static func text(_ key: MobileStringKey, locale: Locale, bundle: Bundle = .main) -> String {
        let language = languageCode(locale: locale)
        guard let path = bundle.path(forResource: language, ofType: "lproj"),
              let localized = Bundle(path: path) else { return key.rawValue }
        return localized.localizedString(forKey: key.rawValue, value: key.rawValue, table: "Localizable")
    }

    public static func number(_ value: Int, locale: Locale) -> String {
        value.formatted(.number.grouping(.never).locale(locale))
    }

    public static func percent(_ value: Double, locale: Locale) -> String {
        value.formatted(.percent.precision(.fractionLength(0)).locale(locale))
    }

    /// A fixed mm:ss duration, not a wall-clock time or localized prose.
    public static func clock(_ seconds: Int) -> String {
        let value = max(0, seconds)
        return String(format: "%02d:%02d", locale: Locale(identifier: "en_US_POSIX"), value / 60, value % 60)
    }

}
