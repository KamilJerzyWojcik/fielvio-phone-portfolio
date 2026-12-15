import Foundation

/// Resolves the independent UI preference against the app's loaded language projection.
public enum MobileLanguagePreference {
    public static let storageKey = "CaptionVoxMobile.language"

    /// Nil means the registry is unavailable, so the stored preference must be preserved.
    public static func normalizedChoice(_ choice: String, supportedCodes: Set<String>) -> String? {
        guard !supportedCodes.isEmpty else { return nil }
        return supportedCode(choice, in: supportedCodes) ?? ""
    }

    public static func localeIdentifier(choice: String, preferredLanguages: [String], supportedCodes: Set<String>) -> String {
        if let manual = supportedCode(choice, in: supportedCodes) { return manual }
        return preferredLanguages.lazy.compactMap { supportedCode($0, in: supportedCodes) }.first ?? "en"
    }

    @discardableResult
    public static func migrate(in defaults: UserDefaults, supportedCodes: Set<String>) -> String? {
        let stored = defaults.string(forKey: storageKey) ?? ""
        guard let normalized = normalizedChoice(stored, supportedCodes: supportedCodes) else { return nil }
        if normalized != stored { defaults.set(normalized, forKey: storageKey) }
        return normalized
    }

    private static func supportedCode(_ identifier: String, in codes: Set<String>) -> String? {
        let tag = identifier.replacingOccurrences(of: "_", with: "-").lowercased()
        guard tag.utf8.count <= 35,
              tag.range(of: "^[a-z]{2,3}(?:-[a-z0-9]{2,8})*$", options: .regularExpression) == tag.startIndex..<tag.endIndex,
              let base = tag.split(separator: "-").first, codes.contains(String(base)) else { return nil }
        return String(base)
    }
}
