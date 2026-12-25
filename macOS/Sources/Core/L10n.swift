import Foundation

package enum AppLanguage: String, CaseIterable {
    case system, simplifiedChinese = "zh-Hans", english = "en"
    package var title: String { self == .system ? L("跟随系统") : (self == .simplifiedChinese ? "简体中文" : "English") }
}

package enum L10n {
    private static let lock = NSLock()
    private static var bundle: Bundle?, currentLocale = Locale(identifier: "zh-Hans"), english = false
    package static var locale: Locale { lock.withLock { currentLocale } }
    static var isEnglish: Bool { lock.withLock { english } }

    package static func select(_ language: AppLanguage, resources: URL? = Bundle.main.resourceURL) {
        let id: String
        if language == .system {
            let pref = UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]
            id = Bundle.preferredLocalizations(from: ["zh-Hans", "en"], forPreferences: pref ?? Locale.preferredLanguages).first ?? "zh-Hans"
        } else { id = language.rawValue }
        let selected = resources.flatMap { Bundle(url: $0.appendingPathComponent(id + ".lproj", isDirectory: true)) }
        let loc = Locale(identifier: selected == nil ? "zh-Hans" : id), isEn = loc.language.languageCode?.identifier == "en"
        lock.withLock { (bundle, currentLocale, english) = (selected, loc, isEn) }
    }

    static func string(_ key: String, arguments: [CVarArg]) -> String {
        let (selected, locale) = lock.withLock { (bundle, currentLocale) }
        let fmt = selected?.localizedString(forKey: key, value: key, table: nil) ?? key
        return arguments.isEmpty ? fmt : String(format: fmt, locale: locale, arguments: arguments)
    }
}

package func L(_ key: String, _ arguments: CVarArg...) -> String { L10n.string(key, arguments: arguments) }
