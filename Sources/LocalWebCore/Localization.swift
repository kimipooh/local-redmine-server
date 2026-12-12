import Foundation

public enum Localization {
    @TaskLocal public static var languageOverride: String?

    // Both executables use the same language, including in detached tasks.
    private static let defaultLanguage: String = {
        guard ["LocalRedmineServer", "localredmine"].contains(Bundle.main.executableURL?.lastPathComponent ?? "") else { return "ja" }
        let preferred = UserDefaults.standard.stringArray(forKey: "AppleLanguages") ?? Locale.preferredLanguages
        return selectLanguage(preferred)
    }()

    public static var language: String { languageOverride.map { selectLanguage([$0]) } ?? defaultLanguage }
    public static var listSeparator: String { coreText("format.listSeparator") }
    public static var syncReminder: String { coreText("shared.sync-reminder") }
    public static var selectSite: String { coreText("shared.select-site") }

    public static func text(_ key: String, arguments: [String]) -> String {
        text(key, in: bundle, arguments: arguments)
    }

    static func selectLanguage(_ preferred: [String]) -> String {
        preferred.lazy.compactMap { Locale.Components(identifier: $0).languageComponents.languageCode?.identifier }
            .first { $0 == "ja" || $0 == "en" } ?? "en"
    }

    static let bundle: Bundle = {
        if let url = Bundle.main.resourceURL?.appending(path: "LocalRedmineServer_LocalWebCore.bundle"),
           let packaged = Bundle(url: url) {
            return packaged
        }
        return .module
    }()

    public static func resourceBundle(in bundle: Bundle, language: String = language) -> Bundle? {
        bundle.url(forResource: language, withExtension: "lproj").flatMap(Bundle.init(url:))
    }

    public static func text(_ key: String, in bundle: Bundle, arguments: [String]) -> String {
        let fallback = resourceBundle(in: bundle, language: "en")?.localizedString(forKey: key, value: key, table: nil) ?? key
        let format = resourceBundle(in: bundle)?.localizedString(forKey: key, value: fallback, table: nil) ?? fallback
        guard !arguments.isEmpty else { return format }
        return String(format: format, arguments: arguments)
    }
}

func coreText(_ key: String, _ arguments: String...) -> String {
    Localization.text(key, in: Localization.bundle, arguments: arguments)
}

// Store message keys and arguments so persisted errors can be rendered in the current language.
indirect enum StoredMessage: Codable, Equatable, Sendable {
    case text(String)
    case localized(String, [StoredMessage])
    case joined([StoredMessage], separator: String)

    init(_ key: String, _ arguments: String...) {
        self = .localized(key, arguments.map(Self.text))
    }

    init(_ error: any Error) {
        self = (error as? any MessageError)?.message ?? .text(error.localizedDescription)
    }

    var display: String {
        switch self {
        case .text(let text): text
        case .localized(let key, let arguments):
            Localization.text(key, in: Localization.bundle, arguments: arguments.map(\.display))
        case .joined(let parts, let separator): parts.map(\.display).joined(separator: separator)
        }
    }
}

func rethrowAfterCleanup(_ primary: Error, cleanup: () throws -> Void) throws -> Never {
    do { try cleanup() }
    catch { throw LocalWebError(.localized("operation.cleanup-also-failed", [StoredMessage(primary), StoredMessage(error)])) }
    throw primary
}

extension Result where Failure == Error {
    func finishing(with cleanup: () throws -> Void) throws -> Success {
        switch self {
        case .failure(let primary): try rethrowAfterCleanup(primary, cleanup: cleanup)
        case .success(let value):
            try cleanup()
            return value
        }
    }
}

protocol MessageError: LocalizedError {
    var message: StoredMessage { get }
}

extension MessageError {
    var errorDescription: String? { message.display }
}

extension Array where Element == StoredMessage {
    // Keep the existing separator in generation-history diagnostics.
    var joinedForDisplay: StoredMessage { .joined(self, separator: "／") }
}

extension StoredMessage {
    var saveFailure: String? {
        guard case .localized(SaveFailure.key, _) = self else { return nil }
        return display
    }

    var localizedRecord: Self? {
        if case .text = self { return nil }
        return self
    }

    var legacyText: String {
        Localization.$languageOverride.withValue("ja") {
            if case .localized(SaveFailure.key, let arguments) = self, let reason = arguments.first {
                return SaveFailure.prefix + reason.display + SaveFailure.suffix
            }
            return display
        }
    }
}
