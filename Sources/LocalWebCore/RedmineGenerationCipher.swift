import Foundation
import OSLog

struct RedmineGenerationCipher {
    // The fields passed to Redmine::Ciphering by the standard Redmine 7.0.4 models.
    private static let fields = [
        (model: "AuthSource", table: "auth_sources", column: "account_password"),
        (model: "Repository", table: "repositories", column: "password"),
        (model: "User", table: "users", column: "twofa_totp_key"),
    ]
    static let columns = Dictionary(uniqueKeysWithValues: fields.map { ($0.table, $0.column) })

    let key: String?
    private let encrypted: Int
    private let withoutKey: Bool

    init(required: Bool, encrypted: Int, file: URL?, withoutKey: Bool) throws {
        guard file == nil || !withoutKey else {
            throw LocalWebError(StoredMessage("redmine.cipher-choice-conflict"))
        }
        guard !(required || encrypted > 0) || file != nil || withoutKey else {
            throw LocalWebError(StoredMessage("redmine.migration.key-required"))
        }
        self.key = try file.map(readRedmineCipherKey)
        self.encrypted = encrypted
        self.withoutKey = withoutKey
    }

    var needsDecryption: Bool { key != nil && encrypted > 0 }

    func verify(decrypt: () -> Bool) throws -> [String] {
        if needsDecryption {
            guard decrypt() else { throw LocalWebError(StoredMessage("redmine.cipher-key-unverified")) }
        } else if key != nil {
            return [coreText("redmine.cipher-no-values-to-verify")]
        } else if withoutKey {
            return [encrypted == 0 ? coreText("redmine.cipher-no-values-lost") :
                        coreText("redmine.cipher-values-lost", String(encrypted))]
        }
        return []
    }

    func verify(in config: RedmineConfiguration, termination: RedmineTermination) throws -> [String] {
        let warnings = try verify {
            let fields = Self.fields.map { "[\($0.model), :\($0.column)]" }.joined(separator: ", ")
            let probe = redmineRailsCommand(["runner", """
                verified = [\(fields)].any? do |model, field|
                  column = model.connection.quote_column_name(field)
                  scope = model.unscoped.where("#{column} LIKE BINARY ?", "aes-256-cbc:%")
                  scope.in_batches(of: 256).any? do |batch|
                    batch.pluck(field).any? do |value|
                      begin
                        clear = Redmine::Ciphering.decrypt_text(value)
                        clear != value && clear.force_encoding(Encoding::UTF_8).valid_encoding? && clear.present?
                      rescue OpenSSL::Cipher::CipherError, ArgumentError, TypeError
                        false
                      end
                    end
                  end
                end
                abort unless verified
                puts 'LOCALREDMINE_CIPHER_VERIFIED'
                """], config: config, termination: termination)
            return probe.ok && probe.text.split(whereSeparator: \.isNewline).contains("LOCALREDMINE_CIPHER_VERIFIED")
        }
        let logger = Logger(subsystem: "org.localredmineserver.core", category: "redmine-restore")
        for warning in warnings { logger.notice("\(warning, privacy: .public)") }
        return warnings
    }
}
