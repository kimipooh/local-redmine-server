import Foundation

// Accept the mysqldump/mariadb-dump grammar produced by the supported profile.
// The client receives only validated statements. Comments and source schema
// directives are discarded. Diagnostics never include a SQL line or a value.
struct RedmineImportSQL {
    private enum Profile { case hyperV, generation }

    static let tables = [
        "projects", "issues", "journals", "wiki_pages", "wiki_contents", "attachments",
        "users", "members", "enabled_modules", "custom_fields", "schema_migrations",
        "repositories", "auth_sources", "webhooks",
    ]

    private static let createDB = #"^CREATE DATABASE /\*!32312 IF NOT EXISTS\*/ `([A-Za-z0-9_-]{1,64})` /\*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci \*/;\z"#
    private static let useDB = #"^USE `([A-Za-z0-9_-]{1,64})`;\z"#
    private static let createTable = #"^CREATE TABLE `([a-z][a-z0-9_]{0,63})` \(\z"#
    private static let insert = #"^INSERT INTO `([a-z][a-z0-9_]{0,63})` VALUES(?:[ \t]+|\z)"#
    private static let lockTable = #"^LOCK TABLES `([a-z][a-z0-9_]{0,63})` WRITE;\z"#
    private static let saveAutocommit = "SET @OLD_AUTOCOMMIT=@@AUTOCOMMIT, @@AUTOCOMMIT=0;"
    private static let restoreAutocommit = "SET AUTOCOMMIT=@OLD_AUTOCOMMIT;"
    private static let cipherPrefix = "aes-256-cbc:"
    private static let hexCipherPrefix = "0x" + cipherPrefix.utf8.map { String(format: "%02x", $0) }.joined()
    private static let value = try! NSRegularExpression(
        pattern: #"'(?:[^'\\]++|\\.)*+'|NULL|0x[0-9A-Fa-f]+|-?[0-9]+(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?"#)
    private static let quoted = try! NSRegularExpression(pattern: #"'(?:[^'\\]++|\\.)*+'|`[a-zA-Z0-9_]+`"#)
    private static let schemaLine = #"^(?:`[a-zA-Z0-9_]+` [a-zA-Z].*|(?:PRIMARY KEY|UNIQUE KEY|KEY|FULLTEXT KEY|SPATIAL KEY|CONSTRAINT) .+),?\z"#
    private static let session = [
        #"SET @OLD_([A-Z_]+)=@@\1(?:, \1=(?:0|NO_AUTO_VALUE_ON_ZERO|'NO_AUTO_VALUE_ON_ZERO'|'\+00:00'))?"#,
        #"SET (TIME_ZONE|SQL_MODE|FOREIGN_KEY_CHECKS|UNIQUE_CHECKS|CHARACTER_SET_CLIENT|CHARACTER_SET_RESULTS|COLLATION_CONNECTION|NOTE_VERBOSITY)=@OLD_\2"#,
        #"SET TIME_ZONE='\+00:00'"#,
        #"SET NAMES utf8mb4"#,
        #"SET @saved_cs_client\s*=\s*@@character_set_client"#,
        #"SET character_set_client\s*=\s*(?:utf8mb4|@saved_cs_client)"#,
    ].joined(separator: "|")

    var counts = Dictionary(uniqueKeysWithValues: tables.map { ($0, UInt64(0)) })
    var references: [String: Int] = [:]
    var migrations = Set<UInt64>()
    var plugins = Set<String>()
    var encrypted = 0
    var integration: [String: Bool] = [:]
    var server = ""
    var bytes: UInt64 = 0

    private let profile: Profile
    private var dumpHeader = false
    private var completed = false
    private var charset = false
    private var sourceSchema: String?
    private var usedSchema: String?
    private var columns: [String: [String]] = [:]
    private var ddl: String?
    private var rows: String?
    private var locked: String?
    private var tableReadyForData: String?
    private var dataTransaction: DataTransaction?

    private enum DataTransaction {
        case disableKeys(String, hasLock: Bool), writeRows(String, hasLock: Bool), unlock, commit, restore
    }

    static func scan(_ file: URL, output: FileHandle? = nil, trace: RestoreTrace? = nil,
                     cancelled: @escaping () -> Bool = { false }) throws -> Self {
        try scan(profile: .hyperV, output: output) { line in
            try RedmineArchive.readSQL(file, trace: trace, cancelled: cancelled, line: line)
        }
    }

    static func scanGeneration(_ file: URL, output: FileHandle? = nil, trace: RestoreTrace? = nil,
                               cancelled: () -> Bool) throws -> Self {
        try scan(profile: .generation, output: output) { line in
            try RedmineArchive.readExpandedSQL(file, trace: trace, cancelled: cancelled, line: line)
        }
    }

    private static func scan(profile: Profile, output: FileHandle?,
                             read: ((Data) throws -> Void) throws -> UInt64) throws -> Self {
        var result = Self(profile: profile)
        var lineNumber = 0
        let size = try read { data in
            lineNumber += 1
            guard let raw = String(data: data, encoding: .utf8), !raw.utf8.contains(0) else {
                throw LocalWebError(StoredMessage("redmine.import.sql-line", String(lineNumber),
                                                coreText("redmine.import.encoding")))
            }
            let line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            do {
                if try result.consume(line) {
                    try output?.write(contentsOf: Data((line + "\n").utf8))
                }
            } catch let error as LocalWebError where error.message == invalid.message {
                throw LocalWebError(StoredMessage("redmine.import.sql-line", String(lineNumber),
                                                coreText("redmine.import.sql-kind", rejectedKind(line))))
            } catch {
                throw LocalWebError(StoredMessage("redmine.import.sql-line", String(lineNumber), error.localizedDescription))
            }
        }
        result.bytes = size
        guard result.dumpHeader, !result.server.isEmpty else {
            throw LocalWebError(StoredMessage("redmine.import.server"))
        }
        guard result.charset else { throw LocalWebError(StoredMessage("redmine.import.encoding")) }
        guard result.completed, result.ddl == nil, result.rows == nil, result.locked == nil,
              result.dataTransaction == nil else {
            throw LocalWebError(StoredMessage("redmine.import.incomplete"))
        }
        guard result.sourceSchema == result.usedSchema else { throw schemaError }
        if profile == .hyperV {
            guard ["settings", "attachments", "schema_migrations", "repositories", "auth_sources"]
                .allSatisfy({ result.columns[$0] != nil }) else { throw invalid }
        }
        return result
    }

    private static let invalid = LocalWebError(StoredMessage("redmine.import.sql"))
    private static let schemaError = LocalWebError(StoredMessage("redmine.import.schema"))

    private static func rejectedKind(_ line: String) -> String {
        if matches(line, #"(?i)\bDEFINER\s*="#) { return "DEFINER" }
        if matches(line, #"(?i)\bINTO\s+(OUTFILE|DUMPFILE)\b"#) { return "SELECT INTO OUTFILE/DUMPFILE" }
        if matches(line, #"(?i)^SET\s+(GLOBAL\b|@@global\.)"#) { return "SET GLOBAL" }
        if line.hasPrefix("/*!") || line.hasPrefix("/*M!") { return coreText("redmine.import.sql-comment") }
        if line.hasPrefix("\\") || matches(line, #"(?i)^(SOURCE|SYSTEM|DELIMITER)\b"#) {
            return coreText("redmine.import.sql-client-command")
        }
        for kind in ["CREATE TRIGGER", "CREATE PROCEDURE", "CREATE FUNCTION", "CREATE EVENT", "CREATE VIEW",
                     "CREATE DATABASE", "DROP DATABASE", "CREATE USER", "ALTER USER", "SET PASSWORD", "GRANT", "REVOKE",
                     "LOAD DATA", "USE", "DROP TABLE", "CREATE TABLE", "ALTER TABLE", "INSERT", "LOCK TABLES", "SET", "SELECT"] {
            if matches(line, "(?i)^" + kind.replacingOccurrences(of: " ", with: #"\s+"#) + #"\b"#) { return kind }
        }
        return coreText("redmine.import.sql-structure")
    }

    private mutating func consume(_ line: String) throws -> Bool {
        if let table = rows {
            try consumeRows(line, table: table)
            return true
        }
        if let table = ddl {
            if matches(line, #"^\) ENGINE=InnoDB (?:AUTO_INCREMENT=[0-9]+ )?DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_(?:general|unicode)_ci;\z"#) {
                ddl = nil
                tableReadyForData = table
            } else {
                let range = NSRange(line.startIndex..., in: line)
                let structure = Self.quoted.stringByReplacingMatches(in: line, range: range, withTemplate: "VALUE")
                guard matches(line, Self.schemaLine),
                      matches(structure, #"^[A-Za-z0-9_(), +\t-]+\z"#),
                      !matches(structure, #"(?i)\b(?:SELECT|DEFINER|OUTFILE|DUMPFILE|DIRECTORY|CONNECTION|TABLESPACE|ENGINE|SYSTEM)\b"#)
                else { throw Self.invalid }
                if let name = Self.capture(line, #"^`([a-zA-Z0-9_]+)` "#) {
                    guard columns[table]?.contains(name) == false else { throw Self.invalid }
                    columns[table]?.append(name)
                }
            }
            return true
        }
        if line.isEmpty { return false }
        guard !completed else { throw Self.invalid }
        if line == #"/*M!999999\- enable the sandbox mode */"# {
            guard !dumpHeader else { throw Self.invalid }
            return false
        }
        if line.hasPrefix("--") {
            if line.hasPrefix("-- MariaDB dump ") {
                guard !dumpHeader, matches(line, #"^-- MariaDB dump [0-9.]+-11\.[0-9.]+-MariaDB\b"#) else {
                    throw LocalWebError(StoredMessage("redmine.import.server"))
                }
                dumpHeader = true
            } else if let version = Self.capture(line, #"^-- Server version\s+(11\.[0-9]+\.[0-9]+)-MariaDB\b"#) {
                guard server.isEmpty else { throw Self.invalid }
                server = version
            } else if matches(line, #"^-- Dump completed on [0-9-]+[ \t]+[0-9:]+\z"#) {
                guard dataTransaction == nil else { throw Self.invalid }
                completed = true
            }
            return false
        }
        guard dumpHeader, !server.isEmpty else { throw LocalWebError(StoredMessage("redmine.import.server")) }
        if let transaction = dataTransaction {
            try consumeTransaction(line, stage: transaction)
            return true
        }
        let readyTable = tableReadyForData
        if line != "/*!40101 SET character_set_client = @saved_cs_client */;" {
            tableReadyForData = nil
        }
        if line == Self.saveAutocommit {
            guard let readyTable, locked == nil else { throw Self.invalid }
            dataTransaction = .disableKeys(readyTable, hasLock: false)
            return true
        }
        if matches(line, #"(?i)^(?:CREATE\s+DATABASE|USE)\b"#) {
            guard profile == .hyperV else { throw Self.invalid }
            guard columns.isEmpty else { throw Self.schemaError }
            if let schema = Self.capture(line, Self.createDB), sourceSchema == nil { sourceSchema = schema }
            else if let schema = Self.capture(line, Self.useDB), usedSchema == nil, sourceSchema == schema { usedSchema = schema }
            else { throw Self.schemaError }
            return false
        }
        if let table = Self.capture(line, Self.createTable) {
            guard locked == nil, columns[table] == nil else { throw Self.invalid }
            columns[table] = []
            ddl = table
            return true
        }
        if try beginRows(line, for: locked) { return true }
        if let table = Self.capture(line, Self.lockTable) {
            guard locked == nil, columns[table] != nil else { throw Self.invalid }
            locked = table
            return true
        }
        if line == "UNLOCK TABLES;" {
            guard locked != nil else { throw Self.invalid }
            locked = nil
            return true
        }
        if let table = Self.capture(line, #"^/\*!40000 ALTER TABLE `([a-z][a-z0-9_]{0,63})` (?:DISABLE|ENABLE) KEYS \*/;\z"#) {
            guard columns[table] != nil, locked == table || locked == nil else { throw Self.invalid }
            return true
        }
        if matches(line, #"^DROP TABLE IF EXISTS `[a-z][a-z0-9_]{0,63}`;\z"#) {
            guard locked == nil else { throw Self.invalid }
            return true
        }
        if matches(line, #"^/\*(?:M)?![0-9]{5,6} (?:"# + Self.session + #") \*/;\z"#) {
            if line == "/*!40101 SET NAMES utf8mb4 */;" { charset = true }
            // Only dump-owned variables and their corresponding session settings may be set.
            if let variable = Self.capture(line, #"SET @OLD_([A-Z_]+)="#),
               !["TIME_ZONE", "SQL_MODE", "FOREIGN_KEY_CHECKS", "UNIQUE_CHECKS", "CHARACTER_SET_CLIENT",
                 "CHARACTER_SET_RESULTS", "COLLATION_CONNECTION", "NOTE_VERBOSITY"].contains(variable) {
                throw Self.invalid
            }
            return true
        }
        throw Self.invalid
    }

    private mutating func consumeTransaction(_ line: String, stage: DataTransaction) throws {
        // These exact SET and COMMIT statements affect only the dedicated
        // import connection and its transaction in the destination database.
        switch stage {
        case .disableKeys(let table, let hasLock):
            if !hasLock, Self.capture(line, Self.lockTable) == table {
                dataTransaction = .disableKeys(table, hasLock: true)
                return
            }
            guard line == "/*!40000 ALTER TABLE `\(table)` DISABLE KEYS */;" else { throw Self.invalid }
            dataTransaction = .writeRows(table, hasLock: hasLock)
        case .writeRows(let table, let hasLock):
            if line == "/*!40000 ALTER TABLE `\(table)` ENABLE KEYS */;" {
                dataTransaction = hasLock ? .unlock : .commit
            } else if try !beginRows(line, for: table) {
                throw Self.invalid
            }
        case .unlock:
            guard line == "UNLOCK TABLES;" else { throw Self.invalid }
            dataTransaction = .commit
        case .commit:
            guard line == "COMMIT;" else { throw Self.invalid }
            dataTransaction = .restore
        case .restore:
            guard line == Self.restoreAutocommit else { throw Self.invalid }
            dataTransaction = nil
        }
    }

    private mutating func beginRows(_ line: String, for expectedTable: String?) throws -> Bool {
        guard let match = Self.match(line, Self.insert), let tableRange = Range(match.range(at: 1), in: line),
              let whole = Range(match.range, in: line) else { return false }
        let table = String(line[tableRange])
        guard columns[table] != nil, expectedTable == nil || expectedTable == table else { throw Self.invalid }
        rows = table
        let rest = String(line[whole.upperBound...])
        if !rest.isEmpty { try consumeRows(rest, table: table) }
        return true
    }

    private mutating func consumeRows(_ line: String, table: String) throws {
        guard let names = columns[table], !names.isEmpty else { throw Self.invalid }
        let text = line as NSString
        var offset = 0
        func take(_ unit: UInt16) -> Bool {
            guard offset < text.length, text.character(at: offset) == unit else { return false }
            offset += 1
            return true
        }
        repeat {
            guard take(40) else { throw Self.invalid }
            var fields: [NSRange] = []
            for index in names.indices {
                guard let match = Self.value.firstMatch(in: line, options: [.anchored],
                    range: NSRange(location: offset, length: text.length - offset)) else { throw Self.invalid }
                offset = NSMaxRange(match.range)
                fields.append(match.range)
                guard take(index == names.count - 1 ? 41 : 44) else { throw Self.invalid }
            }
            if profile == .generation {
                if let field = RedmineGenerationCipher.columns[table], let index = names.firstIndex(of: field),
                   Self.hasCipherPrefix(text, range: fields[index]) { encrypted += 1 }
            }
            if profile == .hyperV {
                if table == "repositories" || table == "auth_sources" {
                    for field in ["password", "account_password"] {
                        if let index = names.firstIndex(of: field), Self.hasCipherPrefix(text, range: fields[index]) {
                            encrypted += 1
                        }
                    }
                }
                try count(table: table, value: { name in
                    guard let index = names.firstIndex(of: name) else { throw Self.invalid }
                    return Self.decode(text.substring(with: fields[index]))
                })
            }
            if take(59) {
                guard offset == text.length else { throw Self.invalid }
                rows = nil
                return
            }
            guard take(44) else { throw Self.invalid }
            while take(32) || take(9) {}
        } while offset < text.length
    }

    private mutating func count(table: String, value: (String) throws -> String?) throws {
        if counts[table] != nil { counts[table, default: 0] += 1 }
        switch table {
        case "schema_migrations":
            guard let version = try value("version") else { throw Self.invalid }
            if let name = Self.capture(version, #"^[0-9]{1,14}-([a-zA-Z0-9_-]{1,80})\z"#) { plugins.insert(name) }
            else if matches(version, #"^[0-9]{1,14}\z"#), let id = UInt64(version) { migrations.insert(id) }
            else { throw Self.invalid }
        case "attachments":
            guard let filename = try value("disk_filename"), !filename.isEmpty, !filename.contains("/") else { throw Self.invalid }
            let folder = try value("disk_directory") ?? ""
            let path = folder.isEmpty ? filename : folder + "/" + filename
            guard try RedmineArchive.memberPath(path, directory: false) == path else { throw Self.invalid }
            references[path, default: 0] += 1
        case "settings":
            if let name = try value("name"), ["webhooks_enabled", "autofetch_changesets"].contains(name) {
                integration[name] = try value("value").map { matches($0, #"^\s*\+?0*[1-9]"#) } ?? false
            }
        default: break
        }
    }

    // Inspect only the serialized prefix. Never decode the field's contents.
    private static func hasCipherPrefix(_ text: NSString, range: NSRange) -> Bool {
        var offset = range.location
        let end = NSMaxRange(range)
        if text.character(at: offset) == 39 {
            offset += 1
            for expected in cipherPrefix.utf16 {
                guard offset < end - 1 else { return false }
                var unit = text.character(at: offset)
                offset += 1
                if unit == 92 {
                    guard offset < end - 1 else { return false }
                    unit = text.character(at: offset)
                    offset += 1
                    if [48, 98, 110, 114, 116, 90].contains(unit) { return false }
                }
                guard unit == expected else { return false }
            }
            return true
        }
        guard range.length >= hexCipherPrefix.utf16.count else { return false }
        return text.substring(with: NSRange(location: range.location, length: hexCipherPrefix.utf16.count))
            .lowercased() == hexCipherPrefix
    }

    private static func decode(_ raw: String) -> String? {
        if raw == "NULL" { return nil }
        guard raw.hasPrefix("'") else { return raw }
        var decoded = [UInt8]()
        var bytes = raw.utf8.dropFirst().dropLast().makeIterator()
        while let byte = bytes.next() {
            if byte == 92, let escaped = bytes.next() {
                decoded.append([48: 0, 110: 10, 114: 13, 116: 9, 90: 26, 98: 8][escaped] ?? escaped)
            } else { decoded.append(byte) }
        }
        return String(bytes: decoded, encoding: .utf8)
    }

    private static func match(_ value: String, _ pattern: String) -> NSTextCheckingResult? {
        (try? NSRegularExpression(pattern: pattern))?.firstMatch(in: value, range: NSRange(value.startIndex..., in: value))
    }

    private static func capture(_ value: String, _ pattern: String) -> String? {
        guard let match = match(value, pattern), let range = Range(match.range(at: 1), in: value) else { return nil }
        return String(value[range])
    }
}
