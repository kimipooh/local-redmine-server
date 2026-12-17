import CryptoKit
import Darwin
import Foundation
import OSLog

public enum DatabaseAdminCompatibility: String, Codable, Sendable {
    case requirementsUnavailable, incompatible, untested, verified, startupError

    public var label: String { coreText("dbAdmin.compatibility.\(rawValue)") }
}

public struct DatabaseAdminPHP: Codable, Sendable {
    public let series: String
    public let version: String
    public let fpm: URL
    public let compatibility: DatabaseAdminCompatibility
    public let reasons: [String]
    public let lastResult: DatabaseAdminCompatibility?
    public let lastError: String?
}

public enum DatabaseAdminServer: String, Codable, Sendable {
    case shared, redmine

    public var label: String { coreText("dbAdmin.server.\(rawValue)") }
}

public enum DatabaseAdminBlock: String, CaseIterable, Codable, Sendable {
    case unset, accountUnavailable, databaseUnresponsive, databaseStopped, distributionMissing, requirementsUnavailable, phpMissing, incompatible

    public var reasonKey: String { "dbAdmin.block.\(rawValue)" }
    public var nextActionKey: String { "dbAdmin.next.\(rawValue)" }
    public var reason: String { coreText(reasonKey) }
    public var nextAction: String { coreText(nextActionKey) }
}

public struct DatabaseAdminStatus: Codable, Sendable {
    public let connection: DatabaseAdminConnection
    public let databaseRunning: Bool
    public let phpMyAdminVersion: String?
    public let phpMyAdminInstalled: Bool
    public let phpOptions: [DatabaseAdminPHP]
    public let selectedPHP: String?
    public let instanceTarget: String?
    public let instanceRunning: Bool
    public var instanceUnverifiedReason: String? = nil
    public let instanceURL: URL?
    public var permissions: DatabaseServicePermissions? = nil
    public var phpMyAdminBlock: String? = nil
    public var closePHPMyAdminBlock: String? = nil
    public let blocked: DatabaseAdminBlock?
}

public struct DatabaseAdminDestination: Codable, Equatable, Sendable {
    public let id: String
    public let name: String
}

public struct DatabaseAdminTargetIdentity: Hashable, Codable, Sendable {
    public let id: String
    public let creationID: UUID?

    public init(id: String, creationID: UUID?) {
        self.id = id
        self.creationID = creationID
    }

    public static let stack = Self(id: "stack", creationID: nil)
}

public struct DatabaseAdminRedmineTarget: Sendable {
    public let identity: DatabaseAdminTargetIdentity
    public let name: String
    public let unavailableReason: String?
    public var notInstalled = false
    public let restorePending: Bool
}

public struct DatabaseAdminConnection: Codable, Sendable {
    public let target: DatabaseAdminDestination
    public let socket: URL
    public let username: String
    public let configured: Bool
    public let instructions: String
    public internal(set) var accountState: DatabaseAdminAccountState? = nil
}

public enum DatabaseAdminAccountState: String, Codable, Sendable {
    case unconfigured, recorded, verified, unavailable, unverified

    public var label: String { coreText("dbAdmin.account.\(rawValue)") }
}

enum DatabaseAdminAccount {
    // Site IDs and schema names must start with a lowercase ASCII letter.
    static let username = "_lws_db_admin"
    static let principal = "'\(username)'@'localhost'"

    static func hash(_ password: String) throws -> String {
        guard (8...128).contains(password.count),
              password.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil else {
            throw LocalWebError(StoredMessage("dbAdmin.password-format"))
        }
        let first = Insecure.SHA1.hash(data: Data(password.precomposedStringWithCanonicalMapping.utf8))
        return "*" + Insecure.SHA1.hash(data: Data(first)).map { String(format: "%02X", $0) }.joined()
    }

    static func grants(_ target: DatabaseAdminTarget) throws -> [String] {
        guard target.schemas.allSatisfy(validDatabase) else { throw CreationMismatch() }
        let privileges = target.id == "stack" ? "ALL PRIVILEGES" : "SELECT, SHOW VIEW, INSERT, UPDATE, DELETE"
        return target.schemas.map {
            let pattern = $0.replacingOccurrences(of: "_", with: "\\_")
            return "GRANT \(privileges) ON `\(pattern)`.* TO \(principal);"
        }
    }

    static var accessError: LocalWebError { LocalWebError(StoredMessage("dbAdmin.socket-admin-required")) }

    static func synchronize(target: DatabaseAdminTarget, hash: String, settingPassword: Bool = true,
                            beforeChange: () throws -> Void = {}, query: (String) throws -> String) throws {
        guard username != NSUserName(), matches(hash, #"^\*[A-F0-9]{40}\z"#) else { throw accessError }
        let grants = try self.grants(target)
        let authority = try query("SHOW GRANTS FOR CURRENT_USER;")
        guard authority.components(separatedBy: "\n").contains(where: {
            $0.hasPrefix("GRANT ALL PRIVILEGES ON *.* TO ") && $0.hasSuffix(" WITH GRANT OPTION")
        }) else { throw accessError }
        if !settingPassword {
            // Compare scopes separately from the server's account quoting and
            // canonical privilege order. Extra role, table or proxy grants force replacement.
            func scope(_ line: String) -> String? {
                guard line.hasPrefix("GRANT "), !line.contains(" WITH GRANT OPTION"),
                      let to = line.range(of: " TO "), let on = line[..<to.lowerBound].range(of: " ON ") else { return nil }
                let permissions = line[line.index(line.startIndex, offsetBy: 6)..<on.lowerBound]
                let sorted = permissions.components(separatedBy: ", ").sorted().joined(separator: ",")
                return sorted + " ON " + line[on.upperBound..<to.lowerBound]
            }
            let existing = try query("SHOW GRANTS FOR \(principal);").components(separatedBy: "\n")
            let expected = Set(grants.compactMap(scope) + ["USAGE ON *.*"])
            let scopes = existing.compactMap(scope)
            if scopes.count == existing.count, Set(scopes) == expected { return }
        }
        try beforeChange()
        // Account DDL implicitly commits. A failed batch leaves the account locked.
        let create = "CREATE OR REPLACE USER \(principal) IDENTIFIED VIA mysql_native_password USING '\(hash)' ACCOUNT LOCK;"
        _ = try query(([create] + grants + ["ALTER USER \(principal) ACCOUNT UNLOCK;"]).joined(separator: "\n"))
    }
}

private struct DatabaseAdminPreferences: Codable {
    var phpSeries: String?
    var port: UInt16?
    var results: [Result] = []
    var accounts: [String: Marker]?

    struct Marker: Codable {
        let username: String
        let creationID: UUID?
        let configuredAt: Date
    }

    struct Result: Codable {
        let distribution: String
        let phpVersion: String
        let state: DatabaseAdminCompatibility
        let detail: StoredMessage?
    }

    func result(distribution: String?, phpVersion: String) -> Result? {
        results.first { $0.distribution == distribution && $0.phpVersion == phpVersion }
    }

    mutating func record(_ result: Result) {
        results.removeAll { $0.distribution == result.distribution && $0.phpVersion == result.phpVersion }
        results.append(result)
    }
}

private struct DatabaseAdminInstance: Codable, Equatable {
    let settings: Settings
    let target: DatabaseAdminTarget
    let series: String
    let phpVersion: String
    let executable: URL
    let distribution: URL
    let version: String
    let port: UInt16
    var socketPin: String?
    var socketIdentity: DatabaseSocketIdentity?
    var pinDirectory: FolderIdentity?
    var webRoot: FolderIdentity?
    var webProcesses: [String: ProcessIdentity]?

    var url: URL { URL(string: "http://127.0.0.1:\(port)/")! }
}

final class DatabaseAdminRuntime: @unchecked Sendable {
    private struct Key: Hashable {
        let path: String
        let device: Int32
        let inode: UInt64
        let size: Int64
        let seconds: Int
        let nanoseconds: Int
        let changeSeconds: Int
        let changeNanoseconds: Int
        let arguments: [String]

        init?(_ url: URL, _ arguments: [String]) {
            let path = canonical(url).path
            var info = stat()
            guard stat(path, &info) == 0 else { return nil }
            self.path = path
            device = info.st_dev
            inode = info.st_ino
            size = info.st_size
            seconds = info.st_mtimespec.tv_sec
            nanoseconds = info.st_mtimespec.tv_nsec
            changeSeconds = info.st_ctimespec.tv_sec
            changeNanoseconds = info.st_ctimespec.tv_nsec
            self.arguments = arguments
        }
    }

    private let lock = NSLock()
    private var results: [Key: CommandResult] = [:]
    private var terminating = false

    func beginTermination() {
        lock.withLock { terminating = true }
    }

    func cancelTermination() { lock.withLock { terminating = false } }

    var isTerminating: Bool { lock.withLock { terminating } }

    func launch(_ body: () throws -> Void) throws {
        try lock.withLock {
            guard !terminating else { throw CancellationError() }
            try body()
        }
    }

    func run(_ executable: URL, _ arguments: [String]) -> CommandResult {
        guard let key = Key(executable, arguments) else { return command(executable, arguments) }
        if let cached = lock.withLock({ results[key] }) { return cached }
        let result = command(URL(fileURLWithPath: key.path), arguments)
        if result.ok, Key(executable, arguments) == key {
            lock.withLock {
                if results.count >= 64 { results.removeAll() }
                results[key] = result
            }
        }
        return result
    }
}

extension LocalStack {
    private var adminConfiguration: DatabaseAdminConfiguration {
        DatabaseAdminConfiguration(files: Layout(root: layout.run.appending(path: "db-admin")))
    }

    private var adminPreferencesFile: URL { layout.config.appending(path: "db-admin.json") }
    private var adminInstanceFile: URL { adminConfiguration.files.run.appending(path: "instance.json") }

    func withDatabaseAdminLock<T>(cancellation: RedmineSaveCancellation? = nil, waiting: () -> Void = {},
                                  _ body: () throws -> T) throws -> T {
        try validateProductHome(allowingEmpty: true)
        return try withLocalLock(at: layout.root.appending(path: ".db-admin.lock"),
                                 cancellation: cancellation, waiting: waiting, body)
    }

    var hasAdminWebRecords: Bool {
        let files = adminConfiguration.files
        return [adminInstanceFile, files.record("apache"), files.pid("apache"), files.record("php-fpm"), files.pid("php-fpm")].contains { file in
            var info = stat()
            return lstat(file.path, &info) == 0 || (errno != ENOENT && errno != ENOTDIR)
        }
    }

    func databaseServicePermissionsLocked() throws -> DatabaseServicePermissions {
        try databaseAdminContext("stack", expectedIdentity: .stack).permissions
    }

    func trackBeforeDatabaseStart(_ settings: Settings) throws {
        // A stopped server cannot answer a schema query. Persist only registrations with
        // matching local state, then reconcile against the actual schemas once it is ready.
        let scope: [String: String]?
        if !entryIsMissing(databaseGrantScopeFile) {
            try requireRedminePrivate(databaseGrantScopeFile, mode: 0o600, type: S_IFREG)
            scope = try decode([String: String].self, from: databaseGrantScopeFile)
        } else {
            guard try databaseAdminPreferences().accounts?["stack"] != nil || !entryIsMissing(databaseSaveFile) else { return }
            scope = nil // Account configured before the per-schema grant record existed.
        }
        var registrations: [String: String] = [:]
        for site in try readSites(settings) where site.kind != .redmine {
            let store = GenerationStore(site: site, settings: settings, layout: layout)
            guard let schema = site.database, !entryIsMissing(store.stateFile),
                  let state = try? store.state(), state.creationId == site.creationId, state.database == schema else { continue }
            let owner = site.id + ":" + (site.creationId?.uuidString ?? "")
            if scope == nil || scope?[schema] == owner { registrations[schema] = owner }
        }
        if !registrations.isEmpty { try requireRegisteredDatabase(settings) }
        try trackWritableDatabases(registrations)
    }

    func verifiedHeldDatabaseForQuit() throws -> ProcessIdentity? {
        guard let hold = try databaseHold() else { return nil }
        let context = try databaseAdminContext("stack", expectedIdentity: .stack)
        if context.permissions.state == .stopped { return nil }
        try context.requireRunning()
        let pendingMatches = hold.process == nil && readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent
        guard hold.process == context.target.process || pendingMatches, hold.directory.data == context.target.dataIdentity else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        return context.target.process
    }

    func freezeManagedWritesForShutdown() throws -> (lock: MariaDBReadLock, process: ProcessIdentity)? {
        let marked = try !databaseSaveRegistrations().isEmpty
        let legacyAccount = entryIsMissing(databaseGrantScopeFile) && (try? databaseAdminPreferences().accounts?["stack"]) != nil
        guard marked || legacyAccount else { return nil }
        var context = try databaseAdminContext("stack", expectedIdentity: .stack)
        if !marked {
            if context.permissions.state == .stopped { return nil }
            try context.requireRunning()
            guard try context.accountHash() != nil, !context.target.registrations.isEmpty else { return nil }
            try confirmAdminDatabaseRegistration(context)
            try trackWritableDatabases(context.target.registrations)
        }
        if context.permissions.state == .stopped {
            try acquireDatabaseHold(context)
            context = try databaseAdminContext("stack", expectedIdentity: .stack)
        }
        try context.requireRunning()
        guard let generation = context.target.process else { throw CreationMismatch() }
        return try withDatabaseSocketPin(context.target.socket, process: generation) { pin in
            let client = Process()
            client.executableURL = context.settings.client
            client.arguments = ["--no-defaults", "--protocol=socket", "--socket=\(pin.path)", "--user=\(NSUserName())",
                                "--connect-timeout=1", "--batch", "--skip-column-names", "--unbuffered", "--skip-reconnect"]
            client.environment = Database(settings: context.settings, layout: layout).environment
            return (try MariaDBReadLock(client: client, unavailableReason: StoredMessage("dbAdmin.freeze-failed"),
                                        lostReason: StoredMessage("dbAdmin.freeze-lost")), generation)
        }
    }

    func databaseAdminWebUses(_ target: String) throws -> Bool {
        let files = adminConfiguration.files
        guard hasAdminWebRecords else { return false }
        guard let instance = try databaseAdminInstance() else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        for service in ["apache", "php-fpm"] {
            guard let process = owned(readRecord(service, files)),
                  instance.webProcesses?[service] == process else {
                throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", service))
            }
            try requireServiceOrigin(service, files: files, process: process, adminWeb: true)
        }
        return instance.target.id == target
    }

    func closeAdminWebBeforeDatabaseReplacement(_ context: RedmineContext) throws {
        guard hasAdminWebRecords else {
            let config = adminConfiguration
            if !entryIsMissing(config.phpSocket) { try Endpoint.unix(config.phpSocket.path).checkUnused(removeStaleSocket: false) }
            if !entryIsMissing(config.files.apache) {
                try requireRedminePrivate(config.files.apache, mode: 0o600, type: S_IFREG)
                let lines = try String(contentsOf: config.files.apache, encoding: .utf8).components(separatedBy: .newlines)
                let listeners = lines.filter { $0.hasPrefix("Listen ") }
                let prefix = "Listen 127.0.0.1:"
                guard listeners.count == 1, let line = listeners.first, line.hasPrefix(prefix),
                      let port = UInt16(line.dropFirst(prefix.count)), port > 0 else { throw CreationMismatch() }
                try Endpoint.tcp(port).checkUnused()
            }
            return
        }
        guard let instance = try databaseAdminInstance() else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        if instance.target.id != "redmine:" + context.site.id {
            // Prove that both children really belong to the unrelated instance.
            _ = try databaseAdminWebUses(instance.target.id)
            return
        }
        guard instance.target.creationID == context.creationId, try localSocket(for: instance.target) == context.databaseSocket
        else { throw CreationMismatch() }
        try withLocalLock(at: layout.root.appending(path: ".db-admin.lock"), wait: false) {
            guard try databaseAdminInstance() == instance else { throw CreationMismatch() }
            try stopDatabaseAdminLocked(recoverIncomplete: true)
            try Endpoint.tcp(instance.port).checkUnused()
        }
    }

    func closeAdminWebForSupervisor(_ context: RedmineContext, database: ProcessIdentity) throws {
        guard try databaseAdminWebUses("redmine:" + context.site.id) else { return }
        try withLocalLock(at: layout.root.appending(path: ".db-admin.lock"), wait: false) {
            guard try databaseAdminWebUses("redmine:" + context.site.id) else { return }
            guard let target = try databaseAdminInstance()?.target, target.creationID == context.creationId,
                  target.process == database else { throw CreationMismatch() }
            try stopDatabaseAdminLocked()
        }
    }

    public static var databaseAdminUsername: String { DatabaseAdminAccount.username }

    /// Display hints only. Never acquires the administration lock or checks an account.
    public func databaseAdminDisplayPreferences() throws -> (php: String?, configured: Set<String>, identities: Set<DatabaseAdminTargetIdentity>) {
        let preferences = try databaseAdminPreferences()
        let markers = preferences.accounts ?? [:]
        let identities = Set(markers.compactMap { id, marker -> DatabaseAdminTargetIdentity? in
            guard marker.username == DatabaseAdminAccount.username else { return nil }
            return .init(id: id, creationID: marker.creationID)
        })
        return (preferences.phpSeries, Set(identities.map(\.id)), identities)
    }

    /// Reads shared registration, the local installation record and its marker.
    public func databaseAdminRedmineTargets() throws -> [DatabaseAdminRedmineTarget] {
        let settings = try redmineSettings()
        return try SiteRegistry(settings).sites.filter { $0.kind == .redmine }.map { site in
            let identity = DatabaseAdminTargetIdentity(id: "redmine:" + site.id, creationID: site.creationId)
            var context: RedmineContext?
            var notInstalled = false
            let reason: String?
            do {
                let candidate = try RedmineContext(settings: settings, site: site, home: layout.root)
                context = candidate
                try candidate.requireRedmineRegistered()
                if entryIsMissing(candidate.files.root) {
                    notInstalled = true
                    reason = coreText("redmine.installation-required")
                } else {
                    _ = try requireInstalledRedmine(candidate)
                    reason = nil
                }
            } catch {
                reason = redacted(error.localizedDescription)
            }
            return .init(identity: identity, name: site.name, unavailableReason: reason, notInstalled: notInstalled,
                         restorePending: context.map { !entryIsMissing($0.restoreJournal) } ?? false)
        }
    }

    public func databaseAdminTargets() throws -> [DatabaseAdminDestination] {
        (redmineOnly ? [] : [.init(id: "stack", name: DatabaseAdminServer.shared.label)]) + (try databaseAdminRedmineTargets()).compactMap { site in
            guard site.unavailableReason == nil else { return nil }
            return .init(id: site.identity.id, name: site.name)
        }
    }

    /// A display hint based on local instance and process records.
    public func databaseAdminRunningTarget() -> DatabaseAdminTargetIdentity? {
        let files = adminConfiguration.files
        guard let instance = try? databaseAdminInstance(),
              owned(readRecord("apache", files)) != nil,
              owned(readRecord("php-fpm", files))?.executable == instance.executable.path else { return nil }
        return .init(id: instance.target.id, creationID: instance.target.creationID)
    }

    public func databaseAdminInfo(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminConnection {
        try withDatabaseAdminLock {
            try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                let preferences = try databaseAdminPreferences()
                return try connection(context, preferences: preferences)
            }
        }
    }

    public func databaseAdminStatus(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminStatus {
        try withDatabaseAdminLock {
            let preferences = try databaseAdminPreferences()
            let (context, info) = try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                return (context, try connection(context, preferences: preferences))
            }
            return makeDatabaseAdminStatus(context, info: info, preferences: preferences, observing: false, checkForWriter: {})
        }
    }

    public func observeDatabaseAdmin(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws -> DatabaseAdminStatus {
        var locks = [layout.root.appending(path: ".db-admin.lock"), layout.root.appending(path: ".lock")]
        if id.hasPrefix("redmine:") {
            let site = String(id.dropFirst(8))
            guard matches(site, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw LocalWebError(StoredMessage("dbAdmin.invalid-target")) }
            let run = layout.root.appending(path: "redmine/" + site + "/run")
            locks += [run.appending(path: ".scope.lock"), run.appending(path: ".backup.lock")]
        }
        return try observingDatabaseLocks(locks) { checkForWriter in
            let preferences = try databaseAdminPreferences()
            let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, observing: true)
            try checkForWriter()
            let info = try connection(context, preferences: preferences)
            return try makeDatabaseAdminStatus(context, info: info, preferences: preferences, observing: true,
                                               checkForWriter: checkForWriter)
        }
    }

    private func makeDatabaseAdminStatus(_ context: AdminContext, info: DatabaseAdminConnection,
                                         preferences: DatabaseAdminPreferences, observing: Bool,
                                         checkForWriter: () throws -> Void) rethrows -> DatabaseAdminStatus {
        let distribution = DatabaseAdminDistribution(prefix: context.settings.brewPrefix)
        let options = try databaseAdminPHP(distribution, preferences: preferences, checkForWriter: checkForWriter)
        try checkForWriter()
        let selection = defaultDatabaseAdminPHP(saved: preferences.phpSeries, options: options)
        let instance = try? databaseAdminInstance()
        var webReason: String?
        let healthy: Bool
        if observing && (instance != nil || hasAdminWebRecords) {
            healthy = (try? instance.map { instance in
                guard instance.target.id == context.target.id,
                      instance.target.creationID == context.target.creationID,
                      instance.settings == context.settings, try databaseAdminWebUses(context.target.id)
                else { return false }
                try verifyWebPin(instance)
                return databaseAdminResponding(instance, observing: true)
            }) == true
            if !healthy { webReason = coreText("dbAdmin.observe-web") }
        } else {
            healthy = instance.map { databaseAdminResponding($0) } ?? false
        }
        let block = databaseAdminBlock(distribution: distribution, series: selection, options: options)
        let allowAutomaticStart = context.permissions.state == .stopped && context.permissions.canStart
        let accountBlock: DatabaseAdminBlock? = switch info.accountState {
        case .unavailable: .accountUnavailable
        case .unconfigured: .unset
        default: nil
        }
        let openBlock = (allowAutomaticStart ? nil : context.permissions.connectionBlock)
            ?? accountBlock?.reason ?? block?.reason
        return DatabaseAdminStatus(
            connection: info, databaseRunning: context.block == nil,
            phpMyAdminVersion: distribution.version.brewReleaseVersion, phpMyAdminInstalled: distribution.version != .missing,
            phpOptions: options, selectedPHP: selection, instanceTarget: instance?.target.id, instanceRunning: healthy,
            instanceUnverifiedReason: webReason, instanceURL: healthy && instance?.target == context.target && instance?.settings == context.settings && info.configured ? instance?.url : nil,
            permissions: context.permissions, phpMyAdminBlock: openBlock,
            closePHPMyAdminBlock: webReason ?? (instance?.target.id == context.target.id && instance?.target.creationID == context.target.creationID
                ? nil : coreText("dbAdmin.no-web-for-target")), blocked: context.block ?? accountBlock ?? block)
    }

    public func setDatabaseAdminPHP(series: String) throws {
        try withDatabaseAdminLock {
            guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
            let settings = try locked { try readLocalSettings() }
            guard Discovery.php(in: settings.brewPrefix, fpmCommand: databaseAdminRuntime.run)
                .contains(where: { $0.series == series && $0.fpm != nil }) else {
                throw LocalWebError(StoredMessage(DatabaseAdminBlock.phpMissing.reasonKey))
            }
            var preferences = try databaseAdminPreferences()
            guard preferences.phpSeries != series else { return }
            try stopDatabaseAdminLocked()
            preferences.phpSeries = series
            try writeDatabaseAdminPreferences(preferences)
        }
    }

    private func confirmAdminDatabaseRegistration(_ context: AdminContext) throws {
        if entryIsMissing(databaseRegistrationFile) {
            guard let process = context.target.process, let data = context.target.dataIdentity,
                  readRecord("mariadb", layout)?.dataDirectory == data,
                  try FolderIdentity(layout.data) == data else { throw CreationMismatch() }
            try requireServiceOrigin("mariadb", files: layout, process: process)
            try withDatabaseSocketPin(context.target.socket, process: process) { pin in
                var database = Database(settings: context.settings, layout: layout)
                database.pinnedSocket = pin
                try database.verifiedDatadir(starting: process)
                guard try FolderIdentity(layout.data) == data else { throw CreationMismatch() }
                try rememberNormalDatabase(database)
            }
        }
        try requireRegisteredDatabase(context.settings)
    }

    private func synchronizeDatabaseAdminAccount(_ context: AdminContext, hash: String, settingPassword: Bool) throws {
        let target = context.target
        if target.id == "stack" {
            try confirmAdminDatabaseRegistration(context)
            try trackWritableDatabases(target.registrations)
            var previous: [String: String] = [:]
            if !entryIsMissing(databaseGrantScopeFile) {
                try requireRedminePrivate(databaseGrantScopeFile, mode: 0o600, type: S_IFREG)
                previous = try decode([String: String].self, from: databaseGrantScopeFile)
            }
            let possible = previous.merging(target.registrations) { _, new in new }
            try writeRedminePrivate(JSONEncoder().encode(possible), to: databaseGrantScopeFile)
        }
        try DatabaseAdminAccount.synchronize(target: target, hash: hash, settingPassword: settingPassword,
                                             beforeChange: { try stopDatabaseAdminLocked() }, query: context.query)
        if target.id == "stack" {
            try writeRedminePrivate(JSONEncoder().encode(target.registrations), to: databaseGrantScopeFile)
        }
    }

    public func setDatabaseAdminPassword(target id: String = "stack", password: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        let hash = try DatabaseAdminAccount.hash(password)
        try withDatabaseAdminLock {
            guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
            var preferences = try databaseAdminPreferences()
            try locked {
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                try context.requireRunning()
                try synchronizeDatabaseAdminAccount(context, hash: hash, settingPassword: true)
                var markers = preferences.accounts ?? [:]
                markers[id] = .init(username: DatabaseAdminAccount.username,
                                    creationID: context.target.creationID, configuredAt: Date())
                preferences.accounts = markers
                try writeDatabaseAdminPreferences(preferences)
            }
        }
    }

    public func openDatabaseAdmin(target id: String = "stack", expectedIdentity: DatabaseAdminTargetIdentity? = nil, executable: URL? = nil) throws -> URL {
        try openDatabaseAdminResult(target: id, expectedIdentity: expectedIdentity, executable: executable).url
    }

    public func openDatabaseAdminResult(target id: String, expectedIdentity: DatabaseAdminTargetIdentity?, executable: URL?) throws -> (url: URL, startedDatabase: Bool) {
        try withDatabaseAdminLock {
            try locked {
                let previous = databaseAdminRunningTarget()
                let oldProcess = readRecord("mariadb", layout)?.process
                var startedRedmine: UUID?
                var startedDatabase = false
                do {
                    let url = try openDatabaseAdminLocked(id, expectedIdentity: expectedIdentity, executable: executable,
                                                          startedRedmine: &startedRedmine, startedDatabase: &startedDatabase)
                    return (url, startedDatabase)
                }
                catch {
                    var failure = StoredMessage(error)
                    if let previous, databaseAdminRunningTarget() != previous {
                        failure = .joined([failure, StoredMessage("dbAdmin.previous-closed", previous.id)], separator: " ")
                    }
                    try rethrowAfterCleanup(LocalWebError(failure)) {
                        if id == "stack", oldProcess == nil, let hold = try databaseHold(),
                           let process = hold.process, readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent {
                            let current = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                            if current.target.process == process, current.permissions.stopBlock == nil {
                                try stop("mariadb", expecting: process)
                                try removeIfPresent(databaseHoldFile)
                            }
                        }
                        if let startedRedmine {
                            let current = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
                            let site = try redmineContext(String(id.dropFirst(8)))
                            if try site.scopeRecord(RedmineDatabaseHold.self, at: site.holdFile)?.intent == startedRedmine,
                               current.permissions.canStop { try stopManagedRedmine(site, current: current) }
                        }
                    }
                }
            }
        }
    }

    private func openDatabaseAdminLocked(_ id: String, expectedIdentity: DatabaseAdminTargetIdentity?, executable: URL?, startedRedmine: inout UUID?, startedDatabase: inout Bool) throws -> URL {
        guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
        if id == "stack" { try recoverStoppedAdminStart() }
        var preferences = try databaseAdminPreferences()
        var context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, preparingStart: true)
        if context.permissions.state != .stopped { try context.requireRunning() }
        func requiredHash(_ context: AdminContext) throws -> String {
            let account = try context.account()
            if let hash = account.hash { return hash }
            let marked = preferences.accounts?[id]?.creationID == context.target.creationID && preferences.accounts?[id] != nil
            throw blockError(account.exists || marked ? .accountUnavailable : .unset)
        }
        if context.permissions.state == .running { _ = try requiredHash(context) }
        let settings = context.settings
        let distribution = DatabaseAdminDistribution(prefix: settings.brewPrefix)
        let options = databaseAdminPHP(distribution, preferences: preferences, checkForWriter: {})
        let series = defaultDatabaseAdminPHP(saved: preferences.phpSeries, options: options)
        let selected = options.first { $0.series == series }
        if let block = databaseAdminBlock(distribution: distribution, series: series, options: options) {
            throw blockError(block)
        }
        guard let selected, case .installed(let version) = distribution.version else {
            throw blockError(.requirementsUnavailable)
        }
        if context.permissions.state == .stopped {
            guard preferences.accounts?[id]?.username == DatabaseAdminAccount.username else { throw blockError(.unset) }
            guard preferences.accounts?[id]?.creationID == context.target.creationID else { throw blockError(.unset) }
            if id == "stack" { try acquireDatabaseHold(context) }
            else { startedRedmine = try acquireRedmineHold(context, executable: executable) }
            startedDatabase = true
            context = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
        }
        try context.requireRunning()
        let target = context.target
        if let marker = preferences.accounts?[id], marker.creationID != target.creationID { throw blockError(.unset) }
        let hash = try requiredHash(context)
        try synchronizeDatabaseAdminAccount(context, hash: hash, settingPassword: false)
        func requireCurrentTarget() throws {
            let current = try databaseAdminContext(id, expectedIdentity: expectedIdentity)
            try current.requireRunning()
            guard current.settings == settings, current.target == target,
                  try current.accountHash() != nil else { throw CreationMismatch() }
        }
        let executable = canonical(selected.fpm)
        let source = distribution.source
        if let current = try databaseAdminInstance(), current.target == target, current.series == selected.series,
           current.phpVersion == selected.version, current.executable == executable,
           current.distribution == source, current.version == version, databaseAdminResponding(current) {
            try verifyWebPin(current)
            try requireCurrentTarget()
            return current.url
        }

        try requireCurrentTarget()
        try stopDatabaseAdminLocked()
        preferences.phpSeries = selected.series
        let instance: DatabaseAdminInstance
        do {
            let port = try databaseAdminPort(saved: preferences.port, settings: settings)
            preferences.port = port
            instance = DatabaseAdminInstance(settings: settings, target: target, series: selected.series, phpVersion: selected.version,
                                             executable: executable, distribution: source, version: version, port: port)
            try startDatabaseAdmin(instance, settings: settings)
        } catch {
            try reportAdminWebStartFailure(error, stop: { try stopDatabaseAdminLocked() }) { failure in
                preferences.record(.init(distribution: version, phpVersion: selected.version, state: .startupError, detail: failure))
                try writeDatabaseAdminPreferences(preferences)
            }
        }
        do {
            try requireCurrentTarget()
            preferences.record(.init(distribution: version, phpVersion: selected.version, state: .verified, detail: nil))
            try writeDatabaseAdminPreferences(preferences)
        } catch {
            let failure = StoredMessage(error)
            do { try stopDatabaseAdminLocked() }
            catch { throw LocalWebError(.joined([failure, StoredMessage(error)], separator: "\n")) }
            throw error
        }
        return instance.url
    }

    public func databaseServiceStatus(target id: String) throws -> DatabaseServicePermissions {
        try withDatabaseAdminLock { try locked { try databaseAdminContext(id, expectedIdentity: nil).permissions } }
    }

    public func startDatabaseService(target id: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil, executable: URL? = nil) throws {
        try withDatabaseAdminLock {
            try locked {
                guard !databaseAdminRuntime.isTerminating else { throw CancellationError() }
                if id == "stack" { try recoverStoppedAdminStart() }
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, preparingStart: true)
                if let reason = context.permissions.startBlock { throw LocalWebError(reason) }
                if id == "stack" { try acquireDatabaseHold(context) }
                else { _ = try acquireRedmineHold(context, executable: executable) }
            }
        }
    }

    func redmineDatabasePermissions(_ id: String, retryingClosure ack: RedmineScopeAcknowledgement? = nil,
                                    stopping: RedmineContext? = nil) throws -> DatabaseServicePermissions {
        try databaseAdminContext(id, expectedIdentity: nil, retryingClosure: ack, stopping: stopping).permissions
    }

    private func acquireRedmineHold(_ current: AdminContext, executable: URL?) throws -> UUID {
        if let block = current.permissions.startBlock { throw LocalWebError(block) }
        let target = current.target
        let context = try redmineContext(String(target.id.dropFirst(8)))
        guard let data = target.dataIdentity, context.creationId == target.creationID else { throw CreationMismatch() }
        if let process = target.process,
           var held = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile) {
            guard held.matches(context, database: process) else { throw CreationMismatch() }
            if held.database != process {
                held.database = process
                try context.writeScope(held, to: context.holdFile)
            }
            return held.intent
        }
        if current.permissions.state == .stopped {
            try retireStoppedRedmineChildren(context)
        }
        var hold = RedmineDatabaseHold(creationId: context.creationId, data: data, intent: UUID(), database: target.process)
        try context.writeScope(hold, to: context.holdFile)
        do {
            if current.permissions.state == .stopped {
                guard let binary = executable ?? Bundle.main.executableURL else {
                    throw LocalWebError(StoredMessage("redmine.cli-executable-missing"))
                }
                #if DEBUG
                if let launch = Self.startHeldDatabase {
                    try launch(context, hold.intent)
                    return hold.intent
                }
                #endif
                try launchRedmineDatabase(context, executable: binary, generation: hold.intent)
            }
            let verified = try databaseAdminContext(target.id, expectedIdentity: .init(id: target.id, creationID: target.creationID))
            try verified.requireRunning()
            guard let process = verified.target.process, verified.permissions.canStart,
                  hold.matches(context, database: process) else { throw CreationMismatch() }
            hold.database = process
            try context.writeScope(hold, to: context.holdFile)
            return hold.intent
        } catch let error as RedmineScopeUncertain { throw error } catch {
            try rethrowAfterCleanup(error) {
                if let process = owned(readRecord("mariadb", context.files)),
                   readRecord("mariadb", context.files)?.databaseAdminIntent == hold.intent,
                   let supervisor = try redmineSupervisor(.direct, context: context),
                   try context.acknowledgement(for: supervisor)?.database == process {
                    try stopRedmine(context, releasingHold: true, expecting: managedStopExpectation(context, database: process))
                }
                try removeRedmineRecord(context.holdFile)
            }
        }
    }

    private func stopManagedRedmine(_ context: RedmineContext, current: AdminContext) throws {
        if let block = current.permissions.stopBlock { throw LocalWebError(block) }
        if let process = current.target.process {
            let expected = try managedStopExpectation(context, database: process)
            try stopRedmine(context, releasingHold: true, expecting: expected)
            try removeRedmineRecord(context.holdFile)
        } else if !entryIsMissing(context.holdFile) {
            try retireStoppedRedmineChildren(context)
        }
    }

    #if DEBUG
    @TaskLocal static var quitLaunchd: (@Sendable (RedmineContext) -> RedmineLaunchd)?
    @TaskLocal static var quitDatabaseRelease: (@Sendable (RedmineContext) throws -> Void)?
    #endif

    func releaseRedmineDatabasesForQuit(release: ((RedmineContext) throws -> Void)? = nil) throws {
        let parent = layout.root.appending(path: "redmine")
        guard !entryIsMissing(parent) else { return }
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        let log = Logger(subsystem: "org.localredmineserver.app", category: "quit")
        var failures: [String] = []
        let folders = try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
        for folder in folders.sorted(by: { $0.path < $1.path }) where !folder.lastPathComponent.hasPrefix(".") {
            // Probing for records under a plain file returns ENOTDIR, not ENOENT.
            // Leave unverified entries and directories to the existing checks.
            var info = stat()
            if lstat(folder.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG { continue }
            let files = Layout(root: folder)
            let managed = !entryIsMissing(files.run.appending(path: "db-admin-hold.json")) ||
                !entryIsMissing(files.run.appending(path: "scope-ack.json"))
            do {
                guard managed || (!entryIsMissing(files.run) && !entryIsMissing(files.state.appending(path: "install.json"))
                    && (try? RedmineContext.readLocalJournal(files).stage) == .complete) else { continue }
                guard let context = try redmineShutdownContext(folder.lastPathComponent) else { throw CreationMismatch() }
                if release == nil, try redmineSupervisor(.daemon, context: context) != nil {
                    do {
                        if try independentDatabaseDaemonForQuit(context) { continue }
                    } catch {
                        // DB-only evidence can survive a missing runtime ACK.
                        failures.append(folder.lastPathComponent + " — " + error.localizedDescription)
                        continue
                    }
                }
                do {
                    if release == nil, entryIsMissing(context.restoreJournal), try context.unregistrationStatus() == nil {
                        var launchd = RedmineLaunchd.live
                        #if DEBUG
                        if let fixture = Self.quitLaunchd { launchd = fixture(context) }
                        #endif
                        try recoverStoppedRedmineForMaintenance(context, launchd: launchd)
                    }
                    guard managed else { continue }
                    if entryIsMissing(context.holdFile) {
                        if entryIsMissing(context.scopeAck) { continue }
                        guard let process = try supervisorProcesses(context).first,
                              let ack = try context.acknowledgement(for: process) else {
                            throw LocalWebError(StoredMessage("dbAdmin.identity"))
                        }
                        if ack.scope == .full { continue }
                    } else if release == nil, (try? managedRedmineDatabaseStopped(context)) == true {
                        // Recovery may have deferred to an active supervisor or transaction.
                        continue
                    }
                } catch {
                    guard !managed || (try? managedRedmineDatabaseStopped(context)) == true else { throw error }
                    log.notice("Skipped stale Redmine records on quit after cleanup verification failed")
                    continue
                }
                try (release ?? releaseRedmineDatabaseForQuit)(context)
            } catch {
                if managed { failures.append(folder.lastPathComponent + " — " + error.localizedDescription) }
                else { log.notice("Skipped an unverified unmanaged Redmine workspace on quit") }
            }
        }
        if !failures.isEmpty { throw LocalWebError(failures.joined(separator: "\n")) }
    }

    // This narrower check can excuse a refused cleanup only. It never grants
    // permission to remove a record, unlink a socket or signal a process.
    private func managedRedmineDatabaseStopped(_ context: RedmineContext) throws -> Bool {
        let files = context.files
        return try withDatabaseStartReservation(files.data) {
            let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile)
            let ack = try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck)
            guard hold != nil || ack != nil, redmineChildIsStopped(.mariadb, context: context) else { return false }
            if !entryIsMissing(files.record("mariadb")) {
                guard let child = readRecord("mariadb", files)?.process,
                      serviceProcessState(child) == .stopped else { return false }
            }
            if let hold {
                guard hold.creationId == context.creationId, hold.data == (try FolderIdentity(files.data)) else { return false }
                if let db = hold.database, serviceProcessState(db) != .stopped { return false }
            }
            if let ack {
                guard ack.version == 1, ack.site == context.site.id, ack.creationId == context.creationId,
                      serviceProcessState(ack.database) == .stopped else { return false }
            }
            if let hold, hold.database == nil {
                // A start may have been interrupted before recording the PID.
                try requireUnusedDatabaseFiles(files, socket: context.databaseSocket)
            } else {
                try Endpoint.unix(context.databaseSocket.path).checkUnused(removeStaleSocket: false)
                try requireNoDatabaseLauncher(files, data: files.data, socket: context.databaseSocket)
            }
            return true
        }
    }

    private func releaseRedmineDatabaseForQuit(_ context: RedmineContext) throws {
        #if DEBUG
        if let fixture = Self.quitDatabaseRelease { return try fixture(context) }
        #endif
        let current = try databaseAdminContext("redmine:" + context.site.id, expectedIdentity: nil, stopping: context)
        if current.permissions.scope == .full {
            guard current.permissions.canStart else { throw LocalWebError(current.permissions.startBlock ?? coreText("dbAdmin.identity")) }
            try removeRedmineRecord(context.holdFile)
        } else {
            try stopManagedRedmine(context, current: current)
        }
    }

    private func acquireDatabaseHold(_ context: AdminContext) throws {
        guard context.target.id == "stack", context.permissions.startBlock == nil else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        let db = Database(settings: context.settings, layout: layout)
        let directory = try DatabaseDirectoryRegistration(layout: layout, settings: context.settings)
        if context.permissions.state == .running { try confirmAdminDatabaseRegistration(context) }
        let existing = try databaseHold()
        if let existing, let process = context.target.process,
           existing.directory == directory, existing.process == process { return }
        if var existing, existing.process == nil, existing.directory == directory,
           let process = context.target.process, readRecord("mariadb", layout)?.databaseAdminIntent == existing.intent {
            if try context.accountHash() != nil { try trackWritableDatabases(context.target.registrations) }
            existing.process = process
            try writeRedminePrivate(JSONEncoder().encode(existing), to: databaseHoldFile)
            return
        }
        if context.permissions.state == .running, let existing,
           existing.directory != directory || existing.process != context.target.process {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        var hold = DatabaseAdminHold(directory: directory, process: context.target.process)
        try writeRedminePrivate(JSONEncoder().encode(hold), to: databaseHoldFile)
        var started: [String] = []
        do {
            if context.permissions.state == .stopped {
                try startDatabase(db, started: &started, adminIntent: hold.intent)
            }
            let current = try databaseAdminContext("stack", expectedIdentity: .stack)
            try current.requireRunning()
            guard current.target.dataIdentity == directory.data, let process = current.target.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            if try current.accountHash() != nil { try trackWritableDatabases(current.target.registrations) }
            hold.process = process
            try writeRedminePrivate(JSONEncoder().encode(hold), to: databaseHoldFile)
        } catch {
            try rethrowAfterCleanup(error) {
                if !started.isEmpty, let record = readRecord("mariadb", layout), record.databaseAdminIntent == hold.intent,
                   let process = owned(record) { try stop("mariadb", expecting: process) }
                else if !started.isEmpty && !entryIsMissing(layout.record("mariadb")) {
                    try recoverStoppedAdminStart()
                    if !entryIsMissing(layout.record("mariadb")) { return }
                }
                if existing == nil || context.permissions.state == .stopped { try removeIfPresent(databaseHoldFile) }
            }
        }
    }

    public func stopDatabaseService(target id: String, expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        try withDatabaseAdminLock {
            try locked {
                if id.hasPrefix("redmine:") {
                    let site = String(id.dropFirst(8))
                    let (local, registered) = try redmineLocalOrRegisteredContext(site)
                    if let expectedIdentity {
                        guard registered, expectedIdentity == DatabaseAdminTargetIdentity(id: id, creationID: local.creationId) else {
                            throw CreationMismatch()
                        }
                    }
                    if try releaseFailedRedmineAgent(local) { return }
                    if registered {
                        try local.requireRedmineRegistered()
                        try requireNoRedmineRestore(local)
                        _ = try requireInstalledRedmine(local)
                        // Successfully retiring this stopped generation completes
                        // the requested stop. A plain idle DB still has no stop action.
                        if try recoverStoppedRedmineForMaintenance(local) { return }
                    } else {
                        let journal = try RedmineContext.readLocalJournal(local.files)
                        let db = RedmineDatabase(configuration: .init(context: local, journal: journal))
                        let observed = observeDatabase(files: local.files, settings: local.settings, socket: local.databaseSocket,
                            verifyStopped: { throw CreationMismatch() }, verifySQL: { pin in
                                guard journal.dataIdentity == (try FolderIdentity(local.files.data)),
                                      try hasRedmineMarker(local.files.data, journal: journal), db.ownsSchema(socket: pin) else { throw CreationMismatch() }
                            })
                        guard let database = observed.process, observed.state == .running else {
                            throw LocalWebError(observed.reason ?? coreText("dbAdmin.identity"))
                        }
                        try stopRedmine(local, releasingHold: true, expecting: managedStopExpectation(local, database: database))
                        return
                    }
                }
                let retryDeadline = id == "stack" ? ProcessInfo.processInfo.systemUptime + Self.serviceStopTimeout : nil
                let context = try databaseAdminContext(id, expectedIdentity: expectedIdentity, responseRetryDeadline: retryDeadline)
                if let reason = context.permissions.stopBlock { throw LocalWebError(reason) }
                if id != "stack" {
                    try stopManagedRedmine(redmineContext(String(id.dropFirst(8))), current: context)
                    return
                }
                if let process = context.target.process {
                    try requireDatabasePeer(context.target.socket, process: process)
                    guard owned(readRecord("mariadb", layout)) == process else { throw CreationMismatch() }
                    try stop("mariadb", expecting: process)
                }
                try removeIfPresent(databaseHoldFile)
            }
        }
    }

    public func stopDatabaseAdmin(expectedIdentity: DatabaseAdminTargetIdentity? = nil) throws {
        guard !entryIsMissing(layout.root) else { return }
        try withDatabaseAdminLock {
            if redmineOnly && !entryIsMissing(layout.settings) { _ = try readLocalSettings() }
            if let expectedIdentity, let instance = try databaseAdminInstance() {
                guard instance.target.id == expectedIdentity.id, instance.target.creationID == expectedIdentity.creationID else {
                    throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
                }
            }
            try stopDatabaseAdminLocked(recoverIncomplete: true)
        }
    }

    package func beginDatabaseAdminTermination() { databaseAdminRuntime.beginTermination() }
    package func cancelDatabaseAdminTermination() { databaseAdminRuntime.cancelTermination() }

    package func stopDatabaseAdminBestEffort() {
        let stopped = DispatchGroup()
        DispatchQueue.global().async(group: stopped) {
            databaseAdminRuntime.beginTermination()
            guard !entryIsMissing(adminConfiguration.files.root) else { return }
            do { try stopDatabaseAdmin() }
            catch {
                Logger(subsystem: "org.localredmineserver.app", category: "database-admin")
                    .error("DB administration cleanup failed: \(error.localizedDescription, privacy: .private)")
            }
        }
        _ = stopped.wait(timeout: .now() + 3)
    }

    private struct AdminContext {
        let settings: Settings
        let name: String
        let target: DatabaseAdminTarget
        let permissions: DatabaseServicePermissions
        var block: DatabaseAdminBlock? {
            switch permissions.state {
            case .running: nil
            case .stopped: .databaseStopped
            case .unverified: .databaseUnresponsive
            }
        }
        var observing = false
        let runQuery: (String, URL) throws -> String

        func query(_ sql: String) throws -> String {
            guard let process = target.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            return try withDatabaseSocketPin(target.socket, process: process, observing: observing) { try runQuery(sql, $0) }
        }

        func requireRunning() throws {
            if let reason = permissions.connectionBlock { throw LocalWebError(reason) }
        }

        func account() throws -> (hash: String?, exists: Bool) {
            try requireRunning()
            // Locked accounts include incomplete provisioning after an interrupted batch.
            let hash = try query("""
                SELECT JSON_VALUE(CASE WHEN JSON_VALUE(Priv, '$.plugin') = 'mysql_native_password'
                  AND (COALESCE(JSON_LENGTH(Priv, '$.auth_or'), 0) = 0 OR JSON_COMPACT(JSON_QUERY(Priv, '$.auth_or')) = '[{}]')
                  AND COALESCE(JSON_VALUE(Priv, '$.account_locked'), 'false') NOT IN ('true','1')
                  AND JSON_VALUE(Priv, '$.authentication_string') REGEXP '^[*][A-F0-9]{40}$'
                  THEN Priv ELSE '{"authentication_string":"unavailable"}' END, '$.authentication_string')
                FROM mysql.global_priv WHERE User = '\(DatabaseAdminAccount.username)' AND Host = 'localhost';
                """)
            return (matches(hash, #"^\*[A-F0-9]{40}\z"#) ? hash : nil, !hash.isEmpty)
        }

        func accountHash() throws -> String? { try account().hash }
    }

    private func databaseAdminContext(_ id: String, expectedIdentity: DatabaseAdminTargetIdentity?, observing: Bool = false,
                                      preparingStart: Bool = false,
                                      responseRetryDeadline: TimeInterval? = nil,
                                      retryingClosure: RedmineScopeAcknowledgement? = nil,
                                      stopping: RedmineContext? = nil) throws -> AdminContext {
        let settings = try stopping?.settings ?? redmineSettings()
        let sites = try stopping.map { [$0.site] } ?? SiteRegistry(settings).sites
        if redmineOnly && !id.hasPrefix("redmine:") { throw LocalWebError(StoredMessage("product.redmine-only")) }
        if stopping == nil && !redmineOnly && !observing { try reconcileRemovedDatabaseGrants(sites, settings: settings, responseRetryDeadline: responseRetryDeadline) }
        func output(_ result: CommandResult) throws -> String {
            guard result.ok else { throw DatabaseAdminAccount.accessError }
            return result.text.trimmingCharacters(in: .newlines)
        }
        func permissions(_ observation: DatabaseServiceObservation, users: [String], controlBlock: String? = nil) -> DatabaseServicePermissions {
            let connect = observation.reason ?? (observation.state == .stopped ? DatabaseAdminBlock.databaseStopped.reason : nil)
            let otherUsers = users.filter { $0 != coreText("dbAdmin.hold") }
            return .init(state: observation.state, reason: observation.reason, users: users, connectionBlock: connect,
                         startBlock: controlBlock ?? observation.reason,
                         stopBlock: controlBlock ?? observation.reason ?? (otherUsers.isEmpty ? nil : coreText("dbAdmin.in-use", otherUsers.joined(separator: ", "))))
        }
        if id == "stack" {
            guard expectedIdentity == nil || expectedIdentity == .stack else {
                throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
            }
            let db = Database(settings: settings, layout: layout, responseRetryDeadline: responseRetryDeadline)
            var users: [String] = []
            var uncertain = false
            var pools: [String] = []
            do {
                if try databaseAdminWebUses(id) { users.append("phpMyAdmin") }
                pools = try deliveryPools()
            } catch {
                uncertain = true
            }
            let active = try publicationState()
            users += active.sites.sorted()
            let unexpectedDelivery: Bool
            if active.currentMode == .site {
                unexpectedDelivery = active.sites.isEmpty && (["apache"] + pools).contains { service in
                    guard !entryIsMissing(layout.record(service)) else { return !entryIsMissing(layout.pid(service)) }
                    let record = readRecord(service, layout)
                    return record?.transition != .failed || record?.process != nil
                }
            } else {
                let expectedPool = active.php.map { "php-fpm-" + $0 }
                unexpectedDelivery = pools.contains { $0 != expectedPool }
            }
            if unexpectedDelivery { users.append(coreText("dbAdmin.site")) }
            let restores = try restoreFiles()
            let deletions = try deletionFiles()
            let fullRestore = try fs.contentsOfDirectory(atPath: layout.state.path).contains { $0.hasPrefix(".full-restore-") }
            let maintenance = fullRestore || !restores.entries.isEmpty || !restores.problems.isEmpty ||
                !deletions.entries.isEmpty || !deletions.problems.isEmpty ||
                !entryIsMissing(layout.record(snapshotDatabaseService)) || !entryIsMissing(layout.pid(snapshotDatabaseService))
            var observation: DatabaseServiceObservation
            if uncertain {
                observation = .unknown("dbAdmin.usage-unverified")
            } else if maintenance {
                users.append(coreText("dbAdmin.maintenance"))
                observation = .unknown("dbAdmin.maintenance")
            } else {
                observation = observeDatabase(files: layout, settings: settings, socket: layout.socket("mariadb"), observing: observing) {
                    try requireRegisteredDatabase(settings)
                    try Endpoint.unix(layout.socket(snapshotDatabaseService).path).checkUnused(removeStaleSocket: false)
                } verifySQL: { pin in
                    var pinned = db
                    pinned.pinnedSocket = pin
                    try pinned.verifiedDatadir()
                    let fields = try output(pinned.databaseAdminQuery("SELECT @@socket, @@pid_file, @@skip_networking;"))
                    guard fields == [layout.socket("mariadb").path, layout.pid("mariadb").path, "1"].joined(separator: "\t") else {
                        throw LocalWebError(StoredMessage("dbAdmin.identity"))
                    }
                    if !entryIsMissing(databaseRegistrationFile) { try requireRegisteredDatabase(settings) }
                }
            }
            if let hold = try databaseHold() {
                let directory = try DatabaseDirectoryRegistration(layout: layout, settings: settings)
                if observation.state != .stopped { users.append(coreText("dbAdmin.hold")) }
                if hold.directory != directory {
                    observation = .unknown("dbAdmin.identity")
                } else if observation.state == .running {
                    let pending = hold.process == nil && readRecord("mariadb", layout)?.databaseAdminIntent == hold.intent
                    if !pending && hold.process != observation.process { observation = .unknown("dbAdmin.identity") }
                } else if observation.state == .stopped, let recorded = hold.process,
                          serviceProcessState(recorded) != .stopped {
                    observation = .unknown("dbAdmin.identity")
                }
            }
            var target = DatabaseAdminTarget(id: id, creationID: nil, sharedRoot: settings.sharedRoot,
                                             socket: layout.socket("mariadb"), schemas: [], dataIdentity: try? FolderIdentity(layout.data),
                                             process: observation.process)
            if observation.state == .running, let process = observation.process {
                try withDatabaseSocketPin(target.socket, process: process, observing: observing) { pin in
                    var pinned = db
                    pinned.pinnedSocket = pin
                    var schemas: [String] = []
                    for site in sites where site.kind != .redmine {
                        guard let schema = site.database, try pinned.contains(site) else { continue }
                        let store = GenerationStore(site: site, settings: settings, layout: layout)
                        try store.requireCurrentRegistration()
                        do { try store.checkOwnership { true } }
                        catch is CreationMismatch { continue }
                        schemas.append(schema)
                        target.registrations[schema] = site.id + ":" + (site.creationId?.uuidString ?? "")
                    }
                    target = DatabaseAdminTarget(id: id, creationID: nil, sharedRoot: settings.sharedRoot, socket: target.socket,
                                                 schemas: schemas.sorted(), dataIdentity: target.dataIdentity,
                                                 process: observation.process, registrations: target.registrations)
                }
            }
            return .init(settings: settings, name: DatabaseAdminServer.shared.label, target: target,
                         permissions: permissions(observation, users: users), observing: observing) { sql, pin in
                guard let process = observation.process else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
                try requireDatabasePeer(target.socket, process: process)
                var pinned = db
                pinned.pinnedSocket = pin
                return try output(pinned.databaseAdminQuery(sql, socket: pin))
            }
        }
        guard let site = sites.first(where: { $0.kind == .redmine && "redmine:" + $0.id == id }) else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
        }
        guard expectedIdentity == nil || expectedIdentity == .init(id: id, creationID: site.creationId) else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-target"))
        }
        let context = try RedmineContext(settings: settings, site: site, home: layout.root)
        if preparingStart {
            try context.requireRedmineRegistered()
            try requireNoRedmineRestore(context)
            _ = try requireInstalledRedmine(context)
            try recoverStoppedRedmineForMaintenance(context)
        }
        var users: [String] = []
        var scope: RedmineScope?
        var controlBlock: String?
        do { users = try adminUsers(id) }
        catch {
            users.append(coreText("dbAdmin.usage-unverified"))
            controlBlock = error.localizedDescription
        }
        do {
            let supervisors = try supervisorProcesses(context)
            if let process = supervisors.first {
                let ack = try context.acknowledgement(for: process)
                scope = ack?.webClosureUnverified == true ? nil : ack?.scope
                if ack?.webClosureUnverified == true && ack != retryingClosure { controlBlock = ack?.failure?.display ?? coreText("redmine.partial-web-unknown") }
                if ack == nil { users.append(coreText("dbAdmin.redmine-unknown")) }
                if let accepted = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted),
                   accepted.supervisor == process { controlBlock = coreText("redmine.scope-busy") }
                if supervisors.count != 1 || ack == nil { controlBlock = coreText("redmine.scope-unsupported") }
            }
            if scope == .full || ["apache", "puma"].contains(where: { owned(readRecord($0, context.files)) != nil }) {
                users.append("Redmine")
            }
            if try RedmineLaunchd.live.daemonPresent(context) { controlBlock = coreText("redmine.scope-daemon") }
        } catch {
            controlBlock = error.localizedDescription
            users.append(coreText("dbAdmin.redmine-unknown"))
        }
        var observation: DatabaseServiceObservation
        var database: RedmineDatabase?
        do {
            try context.requireRedmineRegistered()
            try requireNoRedmineRestore(context)
            try requireNoRedmineImport(site.id)
            guard entryIsMissing(context.temporaryBackupDB),
                  try !databaseOperationIsActive(context.backupLock) else {
                users.append(coreText("dbAdmin.maintenance"))
                throw LocalWebError(StoredMessage("dbAdmin.maintenance"))
            }
            let journal = try stopping == nil ? requireInstalledRedmine(context) : verifiedLocalInstallation(context)
            guard try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
            if preparingStart { try context.prepareMissingDatabaseSocketDirectory(journal) }
            let db = RedmineDatabase(configuration: .init(context: context, journal: journal))
            database = db
            observation = observeDatabase(files: context.files, settings: settings, socket: context.databaseSocket, observing: observing,
                                          allowMissingShortDirectory: context.socketDirectory != context.files.run) {
                guard users.allSatisfy({ $0 == coreText("dbAdmin.hold") }), controlBlock == nil,
                      ["apache", "puma"].allSatisfy({ entryIsMissing(context.files.record($0)) && entryIsMissing(context.files.pid($0)) }),
                      try !databaseOperationIsActive(context.supervisorLock),
                      try !agentLoaded(context), try !RedmineLaunchd.live.daemonPresent(context) else {
                    throw LocalWebError(StoredMessage("dbAdmin.identity"))
                }
            } verifySQL: { pin in
                guard db.connected(socket: pin) else { throw blockError(.databaseUnresponsive) }
                guard db.ownsSchema(socket: pin) else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
            }
        } catch { observation = .init(state: .unverified, reason: error.localizedDescription) }
        if observation.state == .running {
            if scope == nil && controlBlock == nil && (retryingClosure == nil || retryingClosure?.database != observation.process) { controlBlock = coreText("redmine.scope-unsupported") }
            do {
                if let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile),
                   let process = observation.process, !hold.matches(context, database: process) { throw CreationMismatch() }
            } catch { controlBlock = error.localizedDescription }
        } else if observation.state == .stopped {
            users.removeAll { $0 == coreText("dbAdmin.hold") }
        }
        var allowed = permissions(observation, users: users, controlBlock: controlBlock)
        allowed.scope = scope
        let target = DatabaseAdminTarget(id: id, creationID: site.creationId, sharedRoot: settings.sharedRoot,
                                         socket: context.databaseSocket, schemas: [context.database],
                                         dataIdentity: database?.configuration.journal.dataIdentity, process: observation.process)
        return .init(settings: settings, name: site.name, target: target,
                     permissions: allowed, observing: observing) { sql, pin in
            guard let process = target.process, let database, entryIsMissing(context.temporaryBackupDB),
                  database.ownsSchema(socket: pin) else { throw blockError(.databaseUnresponsive) }
            try requireDatabasePeer(target.socket, process: process)
            return try output(database.query(sql, timeout: 10, socket: pin))
        }
    }

    private func connection(_ context: AdminContext, preferences: DatabaseAdminPreferences) throws -> DatabaseAdminConnection {
        let marker = preferences.accounts?[context.target.id]
        let recorded = marker?.username == DatabaseAdminAccount.username && marker?.creationID == context.target.creationID
        let state: DatabaseAdminAccountState
        if context.block == nil {
            let account = try context.account()
            if let marker, marker.creationID != context.target.creationID { state = .unconfigured }
            else if account.hash != nil { state = .verified }
            else { state = recorded || account.exists ? .unavailable : .unconfigured }
        } else {
            state = recorded ? .recorded : context.permissions.state == .stopped ? .unconfigured : .unverified
        }
        let instructions: String = switch state {
        case .verified: coreText("dbAdmin.login-steps")
        case .unavailable: DatabaseAdminBlock.accountUnavailable.nextAction
        case .unconfigured: DatabaseAdminBlock.unset.nextAction
        default: context.permissions.connectionBlock ?? coreText("dbAdmin.account.unverified")
        }
        return .init(target: .init(id: context.target.id, name: context.name), socket: context.target.socket,
                     username: DatabaseAdminAccount.username, configured: state == .verified,
                     instructions: instructions, accountState: state)
    }

    private func databaseAdminPreferences() throws -> DatabaseAdminPreferences {
        try validateProductHome(allowingEmpty: true)
        guard !entryIsMissing(adminPreferencesFile) else { return DatabaseAdminPreferences() }
        try requireRedminePrivate(adminPreferencesFile, mode: 0o600, type: S_IFREG)
        return try decode(DatabaseAdminPreferences.self, from: adminPreferencesFile)
    }

    private func writeDatabaseAdminPreferences(_ preferences: DatabaseAdminPreferences) throws {
        try writeRedminePrivate(JSONEncoder().encode(preferences), to: adminPreferencesFile)
    }

    private func databaseAdminPHP(_ distribution: DatabaseAdminDistribution,
                                  preferences: DatabaseAdminPreferences, checkForWriter: () throws -> Void) rethrows -> [DatabaseAdminPHP] {
        let version = distribution.version.brewReleaseVersion
        let requirements = distribution.requirements
        return try Discovery.php(in: distribution.prefix, fpmCommand: databaseAdminRuntime.run, checkForWriter: checkForWriter).compactMap { installation in
            try checkForWriter()
            guard let fpm = installation.fpm else { return nil }
            let probe = inspectDatabaseAdminPHP(installation, fpm: fpm, arguments: adminConfiguration.phpArguments,
                                                requirements: requirements, run: databaseAdminRuntime.run)
            let previous = preferences.result(distribution: version, phpVersion: probe.version)
            return DatabaseAdminPHP(series: installation.series, version: probe.version, fpm: fpm,
                                    compatibility: probe.block ?? previous?.state ?? .untested,
                                    reasons: probe.reasons, lastResult: previous?.state, lastError: previous?.detail?.display)
        }
    }

    private func databaseAdminBlock(distribution: DatabaseAdminDistribution,
                                    series: String?, options: [DatabaseAdminPHP]) -> DatabaseAdminBlock? {
        if distribution.version == .missing { return .distributionMissing }
        if distribution.requirements == nil || distribution.version == .installedUnknownVersion { return .requirementsUnavailable }
        if series == nil, !options.isEmpty { return .incompatible }
        guard let selected = options.first(where: { $0.series == series }) else { return .phpMissing }
        if selected.compatibility == .incompatible { return .incompatible }
        return nil
    }

    private func databaseAdminInstance() throws -> DatabaseAdminInstance? {
        guard !entryIsMissing(adminInstanceFile) else { return nil }
        try requireRedminePrivate(adminInstanceFile, mode: 0o600, type: S_IFREG)
        try validateProductHome()
        let instance = try decode(DatabaseAdminInstance.self, from: adminInstanceFile)
        guard !redmineOnly || instance.target.id.hasPrefix("redmine:") else {
            throw LocalWebError(StoredMessage("product.redmine-only"))
        }
        return instance
    }

    private func databaseAdminPort(saved: UInt16?, settings: Settings) throws -> UInt16 {
        let excluded = try reservedRedminePorts(except: "", settings: settings)
        if let saved, redmineAutomaticPorts.contains(saved), (try? validateRedminePorts([saved], excluding: excluded)) != nil,
           (try? Endpoint.tcp(saved).checkUnused()) != nil { return saved }
        return try allocateUnusedRedminePorts(count: 1, excluding: excluded)[0]
    }

    private func databaseAdminResponding(_ instance: DatabaseAdminInstance, observing: Bool = false) -> Bool {
        let config = adminConfiguration
        guard let apache = owned(readRecord("apache", config.files)),
              let php = owned(readRecord("php-fpm", config.files)), php.executable == instance.executable.path,
              FastCGI.ping(config.phpSocket),
              systemCommand("/usr/sbin/lsof", ["-nP", "-a", "-p", "\(apache.pid)", "-t",
                                              "-iTCP@127.0.0.1:\(instance.port)", "-sTCP:LISTEN"], timeout: 1) == "\(apache.pid)" else { return false }
        if observing {
            // A GET of the login form creates a PHP session. Check the running
            // FPM pool and the distribution served by this Apache separately.
            let file = config.documentRoot.appending(path: "robots.txt")
            guard canonical(file).path == file.path, let expected = try? String(contentsOf: file, encoding: .utf8),
                  !expected.isEmpty else { return false }
            return httpBody(instance.port, path: "/robots.txt") == expected
        }
        guard let page = httpBody(instance.port, path: "/") else { return false }
        return page.contains("name=\"pma_username\"") && page.contains("name=\"token\"")
    }

    private func startDatabaseAdmin(_ instance: DatabaseAdminInstance, settings: Settings) throws {
        let config = adminConfiguration
        let files = config.files
        for folder in [files.root, files.config, files.run, files.logs, config.sessions, config.temporary] {
            try directory(folder, privateAccess: true)
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
        }
        let originFile = files.config.appending(path: "distribution.json")
        let origin = [instance.version, instance.distribution.path]
        let documentRoot = config.documentRoot
        if (try? decode([String].self, from: originFile)) != origin || entryIsMissing(documentRoot) {
            let staging = files.root.appending(path: ".www-\(UUID())")
            defer { try? removeIfPresent(staging) }
            try fs.copyItem(at: instance.distribution, to: staging)
            try removeIfPresent(staging.appending(path: "config.inc.php"))
            try removeIfPresent(documentRoot)
            try fs.moveItem(at: staging, to: documentRoot)
            try encode(origin, to: originFile)
        }
        try requireRealDirectory(documentRoot)
        guard let process = instance.target.process else { throw CreationMismatch() }
        let socket = try localSocket(for: instance.target)
        var recorded = instance
        let parent = try reserveWebPinDirectory(beside: socket)
        let pin = parent.appending(path: "s")
        do {
            recorded.webRoot = try FolderIdentity(files.root)
            recorded.pinDirectory = try FolderIdentity(parent)
            recorded.socketIdentity = try DatabaseSocketIdentity(socket)
            recorded.socketPin = parent.lastPathComponent + "/s"
            // Persist the exclusive directory identity before the socket link can exist.
            try writeRedminePrivate(JSONEncoder().encode(recorded), to: adminInstanceFile)
            guard try pinDatabaseSocket(socket, at: pin, process: process) == recorded.socketIdentity else { throw CreationMismatch() }
        } catch {
            if entryIsMissing(adminInstanceFile), let expected = recorded.pinDirectory, (try? FolderIdentity(parent)) == expected { _ = rmdir(parent.path) }
            throw error
        }
        let phpContent = config.phpMyAdmin(target: instance.target, secret: randomSecret(), pinnedSocket: pin)
        try writeRedminePrivate(Data(phpContent.utf8), to: documentRoot.appending(path: "config.inc.php"), privateParent: false)
        try writeRedminePrivate(Data(try config.pool().utf8), to: config.phpConfig)
        try writeRedminePrivate(Data(try config.apache(settings: settings, port: instance.port).utf8), to: files.apache)
        try Endpoint.unix(config.phpSocket.path).checkUnused()

        let fpm = config.phpArguments + ["-y", config.phpConfig.path]
        let apache = ["-f", files.apache.path]
        guard command(instance.executable, fpm + ["-t"]).ok else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-configuration", "PHP-FPM"))
        }
        guard command(settings.httpd, apache + ["-t"]).ok else {
            throw LocalWebError(StoredMessage("dbAdmin.invalid-configuration", "Apache"))
        }
        try databaseAdminRuntime.launch {
            try spawn("php-fpm", executable: instance.executable, arguments: fpm + ["-F"], layout: files, environment: commandEnvironment, reapOnExit: true)
            try spawn("apache", executable: settings.httpd, arguments: apache + ["-DFOREGROUND"], layout: files, environment: commandEnvironment, reapOnExit: true)
        }
        guard eventually(seconds: 12, { databaseAdminRuntime.isTerminating || databaseAdminResponding(instance) }),
              !databaseAdminRuntime.isTerminating else {
            throw LocalWebError(StoredMessage("dbAdmin.login-not-ready", files.logs.path))
        }
        guard let apache = owned(readRecord("apache", files)), let php = owned(readRecord("php-fpm", files)) else { throw CreationMismatch() }
        recorded.webProcesses = ["apache": apache, "php-fpm": php]
        try writeRedminePrivate(JSONEncoder().encode(recorded), to: adminInstanceFile)
    }

    private func verifyWebPin(_ instance: DatabaseAdminInstance) throws {
        let socket = try localSocket(for: instance.target)
        guard let expected = instance.socketIdentity, let process = instance.target.process,
              try DatabaseSocketIdentity(socket).matchesLiveSocket(expected) else { throw CreationMismatch() }
        let pin = try webPin(instance, beside: socket)
        guard try DatabaseSocketIdentity(pin).matchesLiveSocket(expected) else { throw CreationMismatch() }
        try requireDatabasePeer(pin, process: process)
    }

    private func webPin(_ instance: DatabaseAdminInstance, beside socket: URL, allowMissingDirectory: Bool = false) throws -> URL {
        guard let name = instance.socketPin else { throw CreationMismatch() }
        let parent = socket.deletingLastPathComponent()
        if let expected = instance.pinDirectory {
            guard matches(name, #"^p[0-9a-f]{4}/s\z"#) else { throw CreationMismatch() }
            let directory = parent.appending(path: String(name.dropLast(2)))
            if allowMissingDirectory, entryIsMissing(directory) { return directory.appending(path: "s") }
            try requireRedminePrivate(directory, mode: 0o700, type: S_IFDIR)
            guard try FolderIdentity(directory) == expected else { throw CreationMismatch() }
            return directory.appending(path: "s")
        }
        guard matches(name, #"^p[0-9a-f]{6}\z"#) else { throw CreationMismatch() }
        return parent.appending(path: name)
    }

    private func localSocket(for target: DatabaseAdminTarget) throws -> URL {
        let socket: URL
        if target.id == "stack" { socket = layout.socket("mariadb") }
        else if target.id.hasPrefix("redmine:"),
                let context = try redmineShutdownContext(String(target.id.dropFirst(8))),
                context.creationId == target.creationID { socket = context.databaseSocket }
        else { throw LocalWebError(StoredMessage("stack.foreign-service-record", target.id)) }
        guard socket.path == target.socket.path else { throw LocalWebError(StoredMessage("stack.foreign-service-record", target.id)) }
        try requireRedminePrivate(socket.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
        return socket
    }

    func stopDatabaseAdminLocked(recoverIncomplete: Bool = false) throws {
        let config = adminConfiguration
        let files = config.files
        guard !entryIsMissing(files.root) else { return }
        try requireRedminePrivate(files.root, mode: 0o700, type: S_IFDIR)
        let instance = try databaseAdminInstance()
        let original = try instance.map { try localSocket(for: $0.target) }
        var failures: [StoredMessage] = []
        for name in ["apache", "php-fpm"] {
            do {
                let file = files.record(name)
                var record = entryIsMissing(file) ? nil : try decode(ServiceRecord.self, from: file)
                if recoverIncomplete, record == nil, let root = instance?.webRoot,
                   root == (try FolderIdentity(files.root)), let child = instance?.webProcesses?[name],
                   serviceProcessState(child) == .running {
                    let receipt = ServiceRecord(process: child, launchRoot: root)
                    try requireServiceOrigin(name, files: files, process: child, adminWeb: true, receipt: receipt)
                    if !entryIsMissing(files.pid(name)) {
                        guard try String(contentsOf: files.pid(name), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == String(child.pid)
                        else { throw CreationMismatch() }
                    }
                    try encode(receipt, to: file)
                    record = receipt
                }
                if let receipt = instance?.webProcesses?[name], receipt != record?.process,
                   serviceProcessState(receipt) != .stopped {
                    throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                }
                if let root = record?.launchRoot, root != (try FolderIdentity(files.root)) { throw CreationMismatch() }
                if record?.process == nil, !entryIsMissing(files.pid(name)) {
                    throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                }
                if let child = record?.process {
                    // A failed start can still be in the exec gate, or waiting to be reaped here.
                    let ready = eventually(seconds: 2) {
                        if let current = identity(child.pid), current.start == child.start, current != child {
                            return false
                        }
                        return serviceProcessState(child) != .unknown
                    }
                    if ready, serviceProcessState(child) == .running {
                        try requireServiceOrigin(name, files: files, process: child, adminWeb: true)
                        _ = signalOwned(child, SIGTERM)
                        _ = signalOwned(child, SIGCONT)
                    }
                    func stopped() -> Bool {
                        return serviceProcessState(child) == .stopped
                    }
                    if !ready || !eventually(seconds: 8, stopped) {
                        // Recheck the recorded identity before escalating, including after a delayed exec.
                        if serviceProcessState(child) == .running {
                            try requireServiceOrigin(name, files: files, process: child, adminWeb: true)
                            _ = signalOwned(child, SIGKILL)
                        }
                        guard eventually(seconds: 2, stopped) else {
                            throw LocalWebError(StoredMessage("dbAdmin.shutdown-unverified", name))
                        }
                    }
                    try removeIfPresent(file)
                }
                try removeIfPresent(files.pid(name))
            } catch { failures.append(StoredMessage(error)) }
        }
        guard failures.isEmpty else { throw LocalWebError(.joined(failures, separator: "\n")) }
        if !entryIsMissing(config.phpSocket) { try Endpoint.unix(config.phpSocket.path).checkUnused() }
        if let instance, let original, instance.socketPin != nil {
            let pin = try webPin(instance, beside: original, allowMissingDirectory: true)
            if !entryIsMissing(pin) {
                guard let expected = instance.socketIdentity else {
                    throw LocalWebError(StoredMessage("dbAdmin.identity"))
                }
                let current = try DatabaseSocketIdentity(pin)
                if !current.matchesRecordedSocket(expected) {
                    guard current.matchesLiveSocket(expected), let process = instance.target.process else {
                        throw LocalWebError(StoredMessage("dbAdmin.identity"))
                    }
                    try requireDatabasePeer(pin, process: process)
                }
                try removeIfPresent(pin)
            }
            if instance.pinDirectory != nil, !entryIsMissing(pin.deletingLastPathComponent()), rmdir(pin.deletingLastPathComponent().path) != 0 { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        }
        try removeIfPresent(adminInstanceFile)
        try removeIfPresent(config.sessions)
        try removeIfPresent(config.temporary)
        if !entryIsMissing(config.documentRoot) {
            try requireRealDirectory(config.documentRoot)
            try removeIfPresent(config.documentRoot.appending(path: "config.inc.php"))
        }
    }
}

func reportAdminWebStartFailure(_ error: Error, stop: () throws -> Void,
                               record: (StoredMessage) throws -> Void) throws -> Never {
    var failure = StoredMessage(error)
    do { try stop() }
    catch { failure = .joined([failure, StoredMessage(error)], separator: "\n") }
    do { try record(failure) }
    catch { failure = .joined([failure, StoredMessage(error)], separator: "\n") }
    throw LocalWebError(failure)
}

func defaultDatabaseAdminPHP(saved: String?, options: [DatabaseAdminPHP]) -> String? {
    if let saved { return saved }
    let usable = options.filter { $0.compatibility != .incompatible && $0.compatibility != .requirementsUnavailable }
    return usable.first { $0.series == "8.5" }?.series ?? usable.last?.series
}

func inspectDatabaseAdminPHP(_ installation: PHPInstallation, fpm: URL, arguments: [String],
                             requirements: DatabaseAdminRequirements?, run: (URL, [String]) -> CommandResult)
    -> (version: String, block: DatabaseAdminCompatibility?, reasons: [String]) {
    let reported = BinaryVersion.read(fpm, arguments: arguments + ["-v"],
                                      pattern: #"^PHP ([0-9]+\.[0-9]+\.[0-9]+[A-Za-z0-9.+_-]*) "#, run: run)
    guard case .installed(let version) = reported, version.hasPrefix(installation.series + ".") else {
        return (installation.version, .incompatible, [coreText("dbAdmin.php-inspection-failed")])
    }
    guard let requirements else {
        return (version, .requirementsUnavailable, [DatabaseAdminBlock.requirementsUnavailable.reason])
    }

    let output = run(fpm, arguments + ["-m"])
    guard output.ok, let modules = output.text.range(of: "[PHP Modules]"),
          let end = output.text[modules.upperBound...].range(of: "[Zend Modules]") else {
        return (version, .incompatible, [coreText("dbAdmin.php-inspection-failed")])
    }
    let loaded = Set(output.text[modules.upperBound..<end.lowerBound].split(whereSeparator: \.isNewline).map {
        $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    })
    var reasons = requirements.extensions.filter { !loaded.contains($0) }.map { coreText("dbAdmin.extension-missing", $0) }
    if !requirements.versionMatches(version) { reasons.insert(coreText("dbAdmin.php-required", requirements.php), at: 0) }
    return (version, reasons.isEmpty ? nil : .incompatible, reasons)
}

private func blockError(_ block: DatabaseAdminBlock) -> LocalWebError {
    LocalWebError(.joined([StoredMessage(block.reasonKey), StoredMessage(block.nextActionKey)], separator: " "))
}
