import Foundation

/// App display language. "system" follows the iPhone's language list (Simplified Chinese
/// phones get Simplified, Traditional get Traditional, others English). A fixed choice is
/// stored in AppleLanguages and takes effect the next time the app opens.
enum AppLanguage: String, CaseIterable, Identifiable {
    case system, zhHant = "zh-Hant", zhHans = "zh-Hans", en

    var id: String { rawValue }

    /// Shown in each language's own script so anyone can find theirs.
    var displayName: String {
        switch self {
        case .system: return String(localized: "跟隨系統")
        case .zhHant: return "繁體中文"
        case .zhHans: return "简体中文"
        case .en: return "English"
        }
    }

    private static let chosenKey = "appLanguageChoice"

    static var current: AppLanguage {
        AppLanguage(rawValue: UserDefaults.standard.string(forKey: chosenKey) ?? "") ?? .system
    }

    /// Language the app is showing right now (decided when it opened).
    static var active: String { Bundle.main.preferredLocalizations.first ?? "zh-Hant" }

    /// Imported Simplified text (aliases, quick prompts) is converted to Taiwan
    /// Traditional only while the app shows Traditional Chinese.
    static var convertsToTraditional: Bool { active.hasPrefix("zh-Hant") }

    /// Stores the choice; returns true when the app must reopen to show it.
    static func choose(_ lang: AppLanguage) -> Bool {
        let defaults = UserDefaults.standard
        defaults.set(lang.rawValue, forKey: chosenKey)
        if lang == .system {
            defaults.removeObject(forKey: "AppleLanguages")
        } else {
            defaults.set([lang.rawValue], forKey: "AppleLanguages")
        }
        let target: String
        if lang == .system {
            target = Bundle.preferredLocalizations(from: Bundle.main.localizations.filter { $0 != "Base" },
                                                   forPreferences: Locale.preferredLanguages).first ?? active
        } else {
            target = lang.rawValue
        }
        return target != active
    }
}
