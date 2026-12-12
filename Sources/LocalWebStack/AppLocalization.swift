import Foundation
import LocalWebCore

enum AppLocalization {
    static let bundle = resourceBundle(in: .main)

    static func resourceBundle(in main: Bundle) -> Bundle {
        // The packaging script sets this tag even if a localized resource is missing.
        if main.object(forInfoDictionaryKey: "LRSReleaseTag") != nil { return main }
        return .module
    }

    static var locale: Locale { Locale(identifier: Localization.language) }

    static func date(_ date: Date) -> String {
        date.formatted(.dateTime.year().month().day().hour().minute().locale(locale))
    }
}

func appText(_ key: String, _ arguments: String...) -> String {
    Localization.text(key, in: AppLocalization.bundle, arguments: arguments)
}
