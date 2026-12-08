import Foundation

/// Clés @AppStorage / UserDefaults partagées.
enum Prefs {
    static let adblockEnabled = "adblockEnabled"
    static let adblockAllowlist = "adblockAllowlist"      // hôtes séparés par des retours à la ligne
    static let popupBlocker = "popupBlocker"
    static let wifiOnly = "wifiOnly"
    static let preferredMaxHeight = "preferredMaxHeight"  // 0 = meilleure qualité
    static let preferredAudioLanguage = "preferredAudioLanguage"
    static let dashParallelSegments = "dashParallelSegments"
    static let searchEngine = "searchEngine"
    static let homePage = "homePage"

    static func registerDefaults() {
        UserDefaults.standard.register(defaults: [
            adblockEnabled: true,
            popupBlocker: true,
            wifiOnly: false,
            preferredMaxHeight: 0,
            preferredAudioLanguage: Locale.current.language.languageCode?.identifier ?? "fr",
            dashParallelSegments: 6,
            searchEngine: "https://duckduckgo.com/?q=%s",
            homePage: ""
        ])
    }

    static var defaults: UserDefaults {
        registerDefaults()
        return .standard
    }

    static var allowsCellular: Bool { !defaults.bool(forKey: wifiOnly) }
}
