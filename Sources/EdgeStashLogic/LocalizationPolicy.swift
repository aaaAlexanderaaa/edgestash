import Foundation

/// User-selected interface language preference stored in schema v4.
public enum AppLanguage: String, CaseIterable, Codable, Equatable {
    case system
    case en
    case zhHans = "zh-Hans"
}

/// Pure localization-tag resolution for EdgeStash's shipped `.lproj` catalogs.
public enum LocalizationPolicy {
    public static let supportedCodes: [String] = ["en", "zh-Hans"]

    /// Resolves the explicit preference plus macOS preferred language tags to a
    /// shipped `.lproj` directory name (`"en"` or `"zh-Hans"`).
    public static func resolvedCode(
        preference: AppLanguage,
        preferredLanguages: [String]
    ) -> String {
        switch preference {
        case .en:
            return "en"
        case .zhHans:
            return "zh-Hans"
        case .system:
            for tag in preferredLanguages {
                if let matched = match(tag) {
                    return matched
                }
            }
            return "en"
        }
    }

    /// Maps one BCP-47 language tag to a shipped localization code, or `nil`
    /// when the tag belongs to an unshipped language or script.
    public static func match(_ tag: String) -> String? {
        let parts = tag
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
            .split(separator: "-")
            .map(String.init)
        guard let language = parts.first else { return nil }
        if language == "en" {
            return "en"
        }
        if language == "zh" {
            if parts.contains("hant") || parts.contains("tw") || parts.contains("hk") || parts.contains("mo") {
                return nil
            }
            if parts.contains("hans") || parts.contains("cn") || parts.contains("sg") || parts.count == 1 {
                return "zh-Hans"
            }
        }
        return nil
    }
}
