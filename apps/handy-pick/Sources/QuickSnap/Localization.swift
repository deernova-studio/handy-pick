import Foundation

enum AppLanguage: String {
    case system
    case chinese = "zh-Hans"
    case english = "en"

    static var selected: Self {
        get { Self(rawValue: UserDefaults.standard.string(forKey: "interfaceLanguage") ?? "") ?? .system }
        set { UserDefaults.standard.set(newValue.rawValue, forKey: "interfaceLanguage") }
    }

    var resolved: Self {
        guard self == .system else { return self }
        return Bundle.main.preferredLocalizations.first?.hasPrefix("zh") == true ? .chinese : .english
    }

    var locale: Locale { Locale(identifier: resolved.rawValue) }
}

/// Use the chosen .lproj directly so AppKit and SwiftUI can switch together
/// without changing AppleLanguages or restarting the clipboard monitor.
enum L10n {
    private static let english = resourceBundle(.english)
    private static let chinese = resourceBundle(.chinese)

    private static func resourceBundle(_ language: AppLanguage) -> Bundle {
        guard let path = Bundle.main.path(forResource: language.rawValue, ofType: "lproj"),
              let bundle = Bundle(path: path) else { return .main }
        return bundle
    }

    static var bundle: Bundle {
        AppLanguage.selected.resolved == .chinese ? chinese : english
    }

    static func text(_ key: String) -> String {
        bundle.localizedString(forKey: key, value: nil, table: nil)
    }

    static func format(_ key: String, _ arguments: CVarArg...) -> String {
        String(format: text(key), locale: AppLanguage.selected.locale, arguments: arguments)
    }

    static func items(_ count: Int) -> String {
        format(count == 1 ? "items.one" : "items.many", count)
    }
}
