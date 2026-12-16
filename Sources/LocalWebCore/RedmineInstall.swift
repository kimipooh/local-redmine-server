import Darwin
import Dispatch
import Foundation

let redmineAutomaticPorts: ClosedRange<UInt16> = 39200...39999

public enum RedmineDatabaseAccount: String, CaseIterable, Sendable {
    case read, maintenance

    public var username: String { self == .read ? "lw_redmine_read" : "lw_redmine_maint" }
    var fileName: String { rawValue }
}

struct RedmineDatabase {
    let configuration: RedmineConfiguration
    var termination: RedmineTermination? = nil
    var context: RedmineContext { configuration.context }
    var files: Layout { context.files }

    func query(_ sql: String, timeout: Double = 3, outputFile: URL? = nil, socket: URL? = nil) -> CommandResult {
        let (client, arguments) = query(socket: socket)
        return command(client, arguments, input: sql, environment: configuration.environment,
                       timeout: timeout, outputFile: outputFile, captureErrors: false, cancelled: { termination?.requested == true })
    }

    func query(socket: URL?) -> (URL, [String]) {
        (context.settings.client, ["--no-defaults"] +
            (socket.map { ["--protocol=socket", "--socket=\($0.path)"] } ??
            ["--protocol=socket", "--socket=\(context.databaseSocket.path)"]) +
            ["--user=\(NSUserName())", "--connect-timeout=1", "--batch", "--raw", "--skip-column-names",
             "--skip-reconnect", "--unbuffered"])
    }

    func ownershipCheck() -> RedmineOwnershipCheck {
        RedmineOwnershipCheck(database: self)
    }

    func connected(socket: URL? = nil) -> Bool { ownershipCheck().connected(socket: socket) }

    func ownsSchema(socket: URL? = nil) -> Bool { ownershipCheck().ownsSchema(socket: socket) }

    func provision(charset: String = "utf8mb4", collation: String = "utf8mb4_unicode_ci", recordCreation: () throws -> Void) throws {
        guard connected() else { throw CreationMismatch() }
        let schema = context.database
        try provisionRedmineSchema(configuration.journal, charset: charset, collation: collation, query: { query($0, timeout: 12) },
                                   recordCreation: recordCreation)
        let grantSchema = schema.replacingOccurrences(of: "_", with: "\\_")
        for (user, file, privileges) in [
            (context.appDatabaseUser, "app", "ALL PRIVILEGES"),
            (RedmineDatabaseAccount.read.username, "read", "SELECT, SHOW VIEW"),
            (RedmineDatabaseAccount.maintenance.username, "maintenance", "SELECT, SHOW VIEW, INSERT, UPDATE, DELETE"),
        ] {
            let password = try readRedmineSecret(file, context: context)
            try execute("""
            CREATE USER IF NOT EXISTS '\(user)'@'localhost' IDENTIFIED BY '\(password)';
            GRANT \(privileges) ON `\(grantSchema)`.* TO '\(user)'@'localhost';
            """)
        }
    }

    private func execute(_ sql: String) throws {
        guard query(sql, timeout: 12).ok else {
            throw LocalWebError(StoredMessage("redmine.provisioning-failed"))
        }
    }
}

struct RedmineOwnershipFailure: Encodable, MessageError {
    @TaskLocal static var report: (@Sendable (RedmineOwnershipFailure) -> Void)?

    enum Stage: String, Encodable { case process, dataDirectory, endpoint, marker }

    let caller: String
    let stage: Stage
    let elapsedMilliseconds: UInt64
    // nil for filesystem and process checks, which do not run a client.
    let exitCode: Int32?
    let timedOut: Bool

    private enum CodingKeys: String, CodingKey { case caller, stage, elapsedMilliseconds, exitCode, timedOut }

    func encode(to encoder: Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(caller, forKey: .caller)
        try fields.encode(stage, forKey: .stage)
        try fields.encode(elapsedMilliseconds, forKey: .elapsedMilliseconds)
        try fields.encode(exitCode, forKey: .exitCode)
        try fields.encode(timedOut, forKey: .timedOut)
    }

    var message: StoredMessage {
        let block = DatabaseAdminBlock.databaseUnresponsive
        return .joined([StoredMessage(block.reasonKey), StoredMessage(block.nextActionKey)], separator: " ")
    }
}

// A fresh check keeps the observation with its caller, including when cleanup runs afterwards.
final class RedmineOwnershipCheck {
    let database: RedmineDatabase
    private var started: UInt64 = 0
    private var interrupted = false
    private var unavailable: (RedmineOwnershipFailure.Stage, Int32?, Bool, UInt64)?

    init(database: RedmineDatabase) { self.database = database }

    private func couldNotCheck(_ stage: RedmineOwnershipFailure.Stage, _ result: CommandResult? = nil) -> Bool {
        let elapsed = (DispatchTime.now().uptimeNanoseconds - started) / 1_000_000
        interrupted = result?.signal != nil
        unavailable = (stage, result?.code, result?.timedOut ?? false, elapsed)
        return false
    }

    func failure(at caller: String) -> any Error {
        guard let (stage, code, timedOut, elapsed) = unavailable else { return CreationMismatch() }
        if database.termination != nil, interrupted { return RedmineBackupCause.interrupted.error }
        let error = RedmineOwnershipFailure(caller: caller, stage: stage, elapsedMilliseconds: elapsed, exitCode: code, timedOut: timedOut)
        RedmineOwnershipFailure.report?(error)
        return error
    }

    func requireMatch(at caller: String) throws {
        guard ownsSchema() else { throw failure(at: caller) }
    }

    func connected(socket: URL? = nil) -> Bool {
        unavailable = nil
        started = DispatchTime.now().uptimeNanoseconds
        let files = database.files, context = database.context
        guard let record = readRecord("mariadb", files), let expected = record.process,
              let process = identity(expected.pid) else { return couldNotCheck(.process) }
        guard process == expected else { return false }
        guard let directory = database.configuration.journal.dataIdentity, record.dataDirectory != nil else { return couldNotCheck(.dataDirectory) }
        guard record.dataDirectory == directory else { return false }
        guard let current = try? FolderIdentity(files.data) else { return couldNotCheck(.dataDirectory) }
        guard current == directory else { return false }
        let result = database.query("SELECT @@datadir, @@socket, @@pid_file, @@skip_networking, @@transaction_isolation;", socket: socket)
        let fields = result.text.trimmingCharacters(in: .newlines).split(separator: "\t").map(String.init)
        guard result.ok, fields.count == 5, fields[0].hasPrefix("/") else { return couldNotCheck(.endpoint, result) }
        guard canonical(URL(fileURLWithPath: fields[0])).path == files.data.path,
              fields[1] == context.databaseSocket.path, fields[2] == files.pid("mariadb").path,
              fields[3] == "1", fields[4] == "READ-COMMITTED" else { return false }
        guard let currentProcess = identity(process.pid) else { return couldNotCheck(.process) }
        return currentProcess == process
    }

    func ownsSchema(socket: URL? = nil) -> Bool {
        guard connected(socket: socket) else { return false }
        let result = database.query("SELECT token FROM `\(database.context.database)`._localweb_install;", socket: socket)
        guard result.ok else { return couldNotCheck(.marker, result) }
        let token = result.text.trimmingCharacters(in: .newlines)
        if token == database.configuration.journal.token { return true }
        guard !token.isEmpty, !token.contains(where: { $0.isNewline }) else { return couldNotCheck(.marker, result) }
        return false
    }
}

func provisionRedmineSchema(_ journal: RedmineJournal, charset: String = "utf8mb4",
                            collation: String = "utf8mb4_unicode_ci", query: (String) -> CommandResult,
                            recordCreation: () throws -> Void) throws {
    guard journal.stage == .dataDirectory, journal.dataIdentity != nil,
          [charset, collation].allSatisfy({ matches($0, #"^[a-zA-Z0-9_]{1,64}\z"#) }) else { throw CreationMismatch() }
    let schema = journal.database
    func scalar(_ sql: String) -> String? {
        let result = query(sql)
        return result.ok ? result.text.trimmingCharacters(in: .newlines) : nil
    }
    let marker = "SELECT token FROM `\(schema)`._localweb_install;"
    switch scalar("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)';") {
    case "0":
        try recordCreation()
        guard query("CREATE DATABASE `\(schema)` CHARACTER SET \(charset) COLLATE \(collation);").ok else {
            throw LocalWebError(StoredMessage("redmine.database-creation-failed"))
        }
    case "1":
        if scalar(marker) == journal.token { return }
        // The intent was recorded after verifying that the dedicated datadir had no such schema.
        guard journal.databaseCreationPending == true, scalar("""
            SELECT (SELECT COUNT(*) FROM information_schema.TABLES WHERE TABLE_SCHEMA = '\(schema)')
                 + (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(schema)')
                 + (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = '\(schema)');
            """) == "0" else { throw CreationMismatch() }
    default:
        throw CreationMismatch()
    }
    // Publish the ownership table and its token together with MariaDB's atomic DDL.
    guard query("""
        CREATE TABLE `\(schema)`._localweb_install ENGINE=InnoDB AS SELECT CAST('\(journal.token)' AS CHAR(64)) AS token;
        """).ok, scalar(marker) == journal.token else { throw CreationMismatch() }
}

func redmineAdminPasswordIssue(schema: String, query: (String) -> CommandResult) -> RedmineLANPasswordIssue? {
    // Redmine 7.0.4 creates its administrator as the first user and uses SHA1(salt + SHA1(password)).
    let result = query("""
        SELECT COUNT(*) FROM `\(schema)`.users
        WHERE id = 1 AND auth_source_id IS NULL AND must_change_passwd = 0
          AND passwd_changed_on IS NOT NULL AND hashed_password REGEXP '^[0-9a-f]{40}$'
          AND hashed_password <> SHA1(CONCAT(COALESCE(salt, ''), SHA1('admin')));
        """)
    guard result.ok else { return .queryFailed }
    switch result.text.trimmingCharacters(in: .whitespacesAndNewlines) {
    case "1": return nil
    case "0": return .initialPassword
    default: return .queryFailed
    }
}

func readRedmineSecret(_ name: String, context: RedmineContext) throws -> String {
    try requireRedminePrivate(context.secrets, mode: 0o700, type: S_IFDIR)
    let file = context.secrets.appending(path: name)
    try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
    let value = try String(contentsOf: file, encoding: .utf8).trimmingCharacters(in: .newlines)
    guard matches(value, #"^[0-9a-f]{64}\z"#) else { throw CreationMismatch() }
    return value
}

// One token per GUI operation. Share it with the periodic worker if quit
// is waiting for that worker. Cleanup and supervisor recovery never use it.
public final class RedmineSaveCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false
    public init() {}
    private var stoppingServices = false
    public func cancel() { lock.withLock { if !stoppingServices { stopped = true } } }

    // The UI receives progress asynchronously. Serialize the last cancellation
    // with the worker's decision to start irreversible service shutdown.
    func beginStoppingServices() throws {
        try lock.withLock {
            if stopped { throw RedmineBackupCause.cancelled.error }
            stoppingServices = true
        }
    }
    package var requested: Bool { lock.withLock { stopped } }
}

final class RedmineTermination: @unchecked Sendable {
    private let cancellation: RedmineSaveCancellation?

    private let pending = NSLock()
    private let stopped = DispatchGroup()
    private var stopping = false
    private let sources: [any DispatchSourceSignal]

    init(handleSignals: Bool = true, cancellation: RedmineSaveCancellation? = nil) {
        self.cancellation = cancellation
        stopped.enter()
        sources = (handleSignals ? [SIGTERM, SIGINT] : []).map { number in
            signal(number) { _ in }
            return DispatchSource.makeSignalSource(signal: number, queue: .global())
        }
        for source in sources {
            source.setEventHandler { [weak self] in self?.request() }
            source.resume()
        }
    }

    var requested: Bool {
        pending.lock()
        defer { pending.unlock() }
        return stopping || cancellation?.requested == true
    }

    func checkSave() throws {
        if requested { throw cancellation?.requested == true ? RedmineBackupCause.cancelled.error : RedmineBackupCause.interrupted.error }
    }

    func saveError(_ error: Error) -> Error {
        do { try checkSave() } catch { return error }
        if let posix = error as? POSIXError, [.EACCES, .EPERM, .EROFS].contains(posix.code) { return error }
        if error is POSIXError || error is CocoaError {
            let cause = RedmineBackupCause.classify(error)
            if cause != .unknown { return cause.error }
        }
        return error
    }

    func request() {
        pending.lock()
        defer { pending.unlock() }
        guard !stopping else { return }
        stopping = true
        stopped.leave()
    }

    func wait(upTo seconds: TimeInterval) {
        _ = stopped.wait(timeout: .now() + seconds)
    }

    func waitUntilRequested() {
        stopped.wait()
    }

    deinit {
        sources.forEach { $0.cancel() }
        if !sources.isEmpty {
            signal(SIGTERM, SIG_DFL)
            signal(SIGINT, SIG_DFL)
        }
    }

}

extension LocalStack {
    public func installRedmine(id: String, locale: String? = nil, ports: RedminePorts? = nil,
                               archive: URL? = nil, gemCache: URL? = nil,
                               progress: (String) -> Void = { _ in }) throws {
        try installRedmine(id: id, locale: locale, ports: ports, archive: archive, gemCache: gemCache,
                           termination: RedmineTermination(), progress: progress)
    }

    func installRedmine(id: String, locale: String? = nil, ports: RedminePorts? = nil, archive: URL? = nil, gemCache: URL? = nil,
                        termination: RedmineTermination, progress: (String) -> Void = { _ in }) throws {
        try locked {
            var context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            if entryIsMissing(context.files.root) { try requireNoSharedRedmineGenerations(context) }
            let pending = !entryIsMissing(context.pendingCreation)
            if pending { try requireRedminePrivate(context.pendingCreation, mode: 0o600, type: S_IFREG) }
            var workspace: FolderIdentity?
            if pending, !entryIsMissing(context.files.root) {
                let journal = try context.journal()
                if journal.stage == .complete {
                    if let archive { try verifyLocalRedmineArchive(archive, for: journal) }
                    try removeRedmineRecord(context.pendingCreation)
                    progress(coreText("redmine.install-complete", journal.version))
                    return
                }
                workspace = journal.workspace
            }
            do {
                if pending, context.site.redmine?.distributionSHA256 == nil, entryIsMissing(context.files.root) {
                    let work = try backupWork()
                    defer { try? removeIfPresent(work) }
                    let (release, newerSeries) = try RedmineReleaseSource.current.resolveNewSite(in: work, termination: termination)
                    context = try setRedmineRegistration(.init(release), for: context)
                    if !newerSeries.isEmpty { progress(RedmineUpdateCheck.newerSeriesNotice(newerSeries)) }
                } else if !pending, entryIsMissing(context.files.root),
                          let release = context.site.redmine?.distribution, release != .legacy {
                    let work = try backupWork()
                    defer { try? removeIfPresent(work) }
                    _ = try RedmineReleaseSource.current.resolve(recorded: release, in: work, termination: termination)
                }
                if pending, let version = context.site.redmine?.version {
                    progress(coreText("redmine.install-selected-release", version))
                }
                if let archive, !entryIsMissing(context.files.root) {
                    let journal = try context.journal()
                    if try journal.stage != .started || hasRedmineMarker(context.app, journal: journal) {
                        try verifyLocalRedmineArchive(archive, for: journal)
                    }
                }
                try installRedmineLocked(context, locale: locale, ports: ports, archive: archive, gemCache: gemCache,
                                         termination: termination, workspaceCreated: { workspace = $0 }, progress: progress)
            } catch {
                guard pending, !termination.requested else { throw error }
                try rethrowAfterCleanup(error) { try discardPendingRedmineCreation(context, workspace: workspace) }
            }
            if pending { try removeRedmineRecord(context.pendingCreation) }
        }
    }

    private func verifyLocalRedmineArchive(_ archive: URL, for journal: RedmineJournal) throws {
        guard let distribution = journal.distribution, try fileDigest(archive).sha256 == distribution.sha256 else {
            throw LocalWebError(StoredMessage("redmine.download-checksum-mismatch"))
        }
    }

    private func discardPendingRedmineCreation(_ context: RedmineContext, workspace: FolderIdentity?) throws {
        let registry = try SiteRegistry(context.settings)
        guard let index = registry.sites.firstIndex(of: context.site) else { throw CreationMismatch() }
        if let workspace {
            guard try FolderIdentity(context.files.root) == workspace else { throw CreationMismatch() }
            if !entryIsMissing(context.files.run) {
                try withLocalLock(at: context.supervisorLock, wait: false) {
                    try cleanRedmineChildren(context, workspace: entryIsMissing(context.journalFile) ? nil : context.journal())
                    if !entryIsMissing(context.files.data) {
                        try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
                    }
                    try context.removeShortSocketDirectory()
                    try removeIfPresent(context.files.root)
                }
            } else {
                guard entryIsMissing(context.journalFile), entryIsMissing(context.files.data) else { throw CreationMismatch() }
                try removeIfPresent(context.files.root)
            }
        }
        try SiteRegistry.apply(.remove(registry.registration(at: index)), id: context.site.id, in: context.settings)
        try removeRedmineRecord(context.pendingCreation)
    }

    func redmineBundlerLog(_ context: RedmineContext) -> URL {
        if context.site.redmineTrial != nil || !entryIsMissing(context.pendingCreation) {
            return layout.log("redmine-\(context.site.id)-\(context.creationId)-bundler")
        }
        return context.files.log("bundler")
    }

    func installRedmineLocked(_ context: RedmineContext, locale: String?, ports: RedminePorts?,
                              archive: URL?, gemCache: URL?, termination: RedmineTermination,
                              verifiedApp: URL? = nil,
                              preparingImport: Bool = false, workspaceCreated: (FolderIdentity) throws -> Void = { _ in },
                              trace: RestoreTrace? = nil, progress: (String) -> Void) throws {
        trace?.update(.environment)
        try RedmineSoftware(settings: context.settings).check()
        let reserved = try reservedRedminePorts(except: context.site.id, settings: context.settings)
        var journal: RedmineJournal
        if entryIsMissing(context.files.root) {
            let language = locale ?? "ja"
            try validateRedmineLocale(language)
            let chosen = try ports ?? allocateRedminePorts(excluding: reserved)
            try validateRedminePorts(chosen.all, excluding: reserved)
            try chosen.all.forEach { try Endpoint.tcp($0).checkUnused() }
            try createRedmineWorkspace(context, ports: chosen, locale: language, workspaceCreated: workspaceCreated)
        }
        journal = try context.journal()
        let previousLocale = journal.locale
        try journal.selectLocale(locale, beforeDatabaseAt: context.files.data)
        if let ports, ports.all != journal.ports.all { throw CreationMismatch() }
        try validateRedminePorts(journal.ports.all, excluding: reserved)
        if journal.stage == .complete {
            progress(coreText("redmine.install-complete", journal.version))
            return
        }
        try withLocalLock(at: context.supervisorLock, wait: false) {
            #if DEBUG
            if preparingImport, trace != nil, let fixture = RestoreTrace.installFixture {
                return try fixture(context)
            }
            #endif
            try installRedmine(context, journal: &journal, localeChanged: journal.locale != previousLocale,
                               archive: archive, gemCache: gemCache, verifiedApp: verifiedApp,
                               termination: termination, preparingImport: preparingImport, trace: trace, progress: progress)
        }
    }

    func createRedmineWorkspace(_ context: RedmineContext, ports: RedminePorts, locale: String,
                                        workspaceCreated: (FolderIdentity) throws -> Void) throws {
        let parent = context.files.root.deletingLastPathComponent()
        try directory(parent, privateAccess: true)
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        if context.files.root == context.home.appending(path: "redmine/\(context.site.id)"),
           !entryIsMissing(context.pendingCreation) {
            let staged = parent.appending(path: ".creating-\(context.creationId)")
            if !entryIsMissing(staged) {
                try requireRedminePrivate(staged, mode: 0o700, type: S_IFDIR)
                try fs.removeItem(at: staged)
            }
            let preparation = try RedmineContext(settings: context.settings, site: context.site,
                                                 home: context.home, workspace: staged)
            defer { try? removeIfPresent(staged) }
            try prepare(preparation) { _ in }
            let identity = try FolderIdentity(staged)
            guard renamex_np(staged.path, context.files.root.path, UInt32(RENAME_EXCL)) == 0 else {
                throw CreationMismatch()
            }
            try workspaceCreated(identity)
        } else {
            try prepare(context, workspaceCreated: workspaceCreated)
        }

        func prepare(_ target: RedmineContext, workspaceCreated: (FolderIdentity) throws -> Void) throws {
            try fs.createDirectory(at: target.files.root, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
            try workspaceCreated(FolderIdentity(target.files.root))
            for folder in [target.files.run, target.files.logs, target.files.state, target.files.config,
                           target.secrets, target.attachments, target.files.root.appending(path: "tmp")] {
                try directory(folder, privateAccess: true)
            }
            let journal = try RedmineJournal(target, ports: ports, locale: locale)
            try writeRedmineJournal(journal, context: target)
        }
    }

    func allocateRedminePorts(excluding reserved: Set<UInt16>) throws -> RedminePorts {
        let ports = try allocateUnusedRedminePorts(count: 2, excluding: reserved)
        return RedminePorts(puma: ports[0], web: ports[1], databaseAdmin: 0)
    }

    func allocateUnusedRedminePorts(count: Int, excluding reserved: Set<UInt16>, address: String = "127.0.0.1") throws -> [UInt16] {
        var ports: [UInt16] = []
        for port in redmineAutomaticPorts.shuffled() where !reserved.contains(port) {
            do { try Endpoint.tcp(port, address: address).checkUnused() }
            catch {
                // Do not scan through a denied socket operation.
                if !redminePortInUse(port) { throw error }
                continue
            }
            ports.append(port)
            if ports.count == count { return ports }
        }
        throw LocalWebError(StoredMessage("redmine.no-unused-ports"))
    }

    private func installRedmine(_ context: RedmineContext, journal: inout RedmineJournal, localeChanged: Bool,
                                archive: URL?, gemCache: URL?, verifiedApp: URL?, termination: RedmineTermination,
                                preparingImport: Bool, trace: RestoreTrace?, progress: (String) -> Void) throws {
        var config = RedmineConfiguration(context: context, journal: journal)
        try context.prepareRuntime()
        try cleanRedmineChildren(context, workspace: journal)
        for name in ["app", "read", "maintenance", "rails"] {
            if entryIsMissing(context.secrets.appending(path: name)) {
                guard journal.stage == .started, entryIsMissing(context.files.data) else { throw CreationMismatch() }
                try writeRedminePrivate(Data(randomSecret().utf8), to: context.secrets.appending(path: name))
            }
            _ = try readRedmineSecret(name, context: context)
        }
        if journal.stage == .started {
            if let verifiedApp {
                trace?.update(.copyApp)
                try publishRedmineDistribution(verifiedApp, config: config)
            } else {
                try extractRedmine(config, archive: archive, termination: termination,
                                   checkRuby: !preparingImport || journal.distribution != .legacy, trace: trace, progress: progress)
            }
        }
        trace?.update(.settings)
        if journal.stage == .started || localeChanged {
            guard fs.fileExists(atPath: context.app.appending(path: "config/locales/\(journal.locale).yml").path) else {
                throw LocalWebError(StoredMessage("redmine.locale-not-provided", journal.locale))
            }
            try advance(&journal, to: journal.stage == .started ? .extracted : journal.stage, context: context,
                        preparingImport: preparingImport)
        }
        if journal.stage == .extracted {
            let log = redmineBundlerLog(context)
            progress(coreText("redmine.install-bundler", log.path))
            try config.configureApplication()
            let local = try prepareGemCache(gemCache, context: context)
            trace?.update(.bundle)
            let result = command(config.software.ruby, [config.software.bundle.path, "install"] + local,
                                 environment: config.bundleInstallEnvironment, timeout: 3600, workingDirectory: context.app,
                                 progressLog: log, cancelled: { termination.requested })
            guard result.ok else { throw LocalWebError(StoredMessage("redmine.bundler-failed", log.path)) }
            if let distribution = journal.distribution, distribution != .legacy {
                let shipped = context.files.state.appending(path: "distribution-files.json")
                try requireRedminePrivate(shipped, mode: 0o600, type: S_IFREG)
                let hashes = try redmineBackupJSON([String: String].self, from: shipped)
                let reference = try RedmineBackupCode.Reference(distribution: distribution, hashes: hashes, standardApp: context.app)
                try writeRedminePrivate(backupJSON(reference), to: RedmineBackupCode.Reference.file(in: context.gems), privateParent: false)
            }
            try advance(&journal, to: .gems, context: context, preparingImport: preparingImport)
        } else {
            try config.configureRailsSettings()
        }
        if journal.stage == .gems {
            progress(coreText("redmine.install-db"))
            trace?.update(.initialize)
            try initializeRedmineDatabase(config, termination: termination)
            journal.dataIdentity = try FolderIdentity(context.files.data)
            try advance(&journal, to: .dataDirectory, context: context, preparingImport: preparingImport)
        }
        if preparingImport && journal.stage == .database { return }
        config = RedmineConfiguration(context: context, journal: journal)
        progress(coreText("redmine.install-db-schema"))
        do {
            trace?.update(.startDB)
            try startRedmineDB(config, termination: termination) {
                try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            }
            let database = RedmineDatabase(configuration: config)
            if journal.stage == .dataDirectory {
                trace?.update(.createDB)
                try database.provision(collation: preparingImport ? "utf8mb4_general_ci" : "utf8mb4_unicode_ci") {
                    journal.databaseCreationPending = true
                    try writeRedmineJournal(journal, context: context)
                }
                journal.databaseCreationPending = nil
                try advance(&journal, to: .database, context: context, preparingImport: preparingImport)
            }
            guard database.ownsSchema() else { throw CreationMismatch() }
            if !preparingImport && journal.stage == .database {
                progress(coreText("redmine.install-migrate"))
                trace?.update(.migrate)
                try runRedmineRake("db:migrate", config: config, termination: termination)
                try advance(&journal, to: .migrated, context: context, preparingImport: preparingImport)
            }
            if journal.stage == .migrated {
                progress(coreText("redmine.install-seed", journal.locale))
                trace?.update(.seed)
                try runRedmineRake("redmine:load_default_data", config: config, termination: termination)
                let result = database.query("SELECT COUNT(*) FROM `\(context.database)`.trackers;")
                guard result.ok, Int(result.text.trimmingCharacters(in: .newlines)) == 3 else {
                    throw LocalWebError(StoredMessage("redmine.initial-data-unverified"))
                }
                try advance(&journal, to: .complete, context: context, preparingImport: preparingImport)
            }
        } catch {
            try cleanRedmineChildren(context, workspace: journal)
            throw error
        }
        try cleanRedmineChildren(context, workspace: journal)
        if !preparingImport { progress(coreText("redmine.install-complete", journal.version)) }
    }

    private func advance(_ journal: inout RedmineJournal, to stage: RedmineJournal.Stage, context: RedmineContext,
                         preparingImport: Bool) throws {
        let current = preparingImport ? context : try redmineContext(context.site.id)
        try journal.verify(current)
        journal.stage = stage
        if stage == .complete { journal.installedAt = Date() }
        try writeRedmineJournal(journal, context: context)
    }

    private func extractRedmine(_ config: RedmineConfiguration, archive: URL?, termination: RedmineTermination,
                                checkRuby: Bool, trace: RestoreTrace?, progress: (String) -> Void) throws {
        let context = config.context
        if try hasRedmineMarker(context.app, journal: config.journal) {
            trace?.update(.copyApp)
            progress(coreText("redmine.install-extract"))
            return
        }
        guard let distribution = config.journal.distribution else { throw CreationMismatch() }
        let work = try redmineWorkDirectory(context)
        defer { try? removeIfPresent(work) }
        let extracted = try RedmineReleaseSource.current.extract(distribution, archive: archive, in: work,
                                                                termination: termination, trace: trace, progress: progress)
        if checkRuby { try config.software.checkRubyRequirement(in: extracted) }
        try publishRedmineDistribution(extracted, config: config)
    }

    func publishRedmineDistribution(_ extracted: URL, config: RedmineConfiguration) throws {
        let context = config.context
        if try hasRedmineMarker(context.app, journal: config.journal) { return }
        guard let distribution = config.journal.distribution else { throw CreationMismatch() }
        if distribution != .legacy {
            let hashes = try RedmineBackupCode.Reference.shippedFiles(extracted)
            try writeRedminePrivate(backupJSON(hashes), to: context.files.state.appending(path: "distribution-files.json"))
        }
        try publishRedmineDirectory(extracted, to: context.app, journal: config.journal)
    }

    func prepareGemCache(_ cache: URL?, context: RedmineContext) throws -> [String] {
        try prepareGemCache(cache, app: context.app)
    }

    func prepareGemCache(_ cache: URL?, app: URL) throws -> [String] {
        guard let cache else { return [] }
        let destination = app.appending(path: "vendor/cache")
        try directory(destination, privateAccess: true)
        try requireRealDirectory(destination)
        for entry in try fs.contentsOfDirectory(at: cache, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            where entry.pathExtension == "gem" {
            let values = try entry.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
            guard values.isRegularFile == true, values.isSymbolicLink != true else { throw CreationMismatch() }
            let file = destination.appending(path: entry.lastPathComponent)
            if entryIsMissing(file) { try fs.copyItem(at: entry, to: file) }
        }
        return ["--local"]
    }

    func initializeRedmineDatabase(_ config: RedmineConfiguration, termination: RedmineTermination) throws {
        let context = config.context
        if try hasRedmineMarker(context.files.data, journal: config.journal) { return }
        let work = try redmineWorkDirectory(context)
        defer { try? removeIfPresent(work) }
        let staged = work.appending(path: "data")
        try directory(staged, privateAccess: true)
        try writeRedminePrivate(Data(config.maria().utf8), to: context.files.maria)
        let result = command(context.settings.maria.appending(path: "bin/mariadb-install-db"),
                             ["--defaults-file=\(context.files.maria.path)", "--datadir=\(staged.path)",
                              "--auth-root-authentication-method=socket", "--auth-root-socket-user=\(NSUserName())",
                              "--skip-test-db"],
                             environment: config.environment, timeout: 180, progressLog: context.files.log("mariadb-install"),
                             cancelled: { termination.requested })
        guard result.ok else { throw LocalWebError(StoredMessage("redmine.database-initialization-failed")) }
        try publishRedmineDirectory(staged, to: context.files.data, journal: config.journal)
    }

    private func runRedmineRake(_ task: String, config: RedmineConfiguration, termination: RedmineTermination) throws {
        var environment = config.environment
        environment["BUNDLE_FROZEN"] = "true"
        environment["REDMINE_LANG"] = config.journal.locale
        let result = command(config.software.ruby, [config.software.bundle.path, "exec", "rake", task],
                             environment: environment, timeout: 180, workingDirectory: config.context.app,
                             cancelled: { termination.requested })
        guard result.ok else { throw LocalWebError(StoredMessage("redmine.rake-failed", task)) }
        if task == "redmine:load_default_data",
           !result.text.contains("Default configuration data loaded."),
           !result.text.contains("Some configuration data is already loaded.") {
            throw LocalWebError(StoredMessage("redmine.initial-data-not-loaded"))
        }
    }
}

func writeRedmineJournal(_ journal: RedmineJournal, context: RedmineContext) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try writeRedminePrivate(encoder.encode(journal), to: context.journalFile)
}

func redmineWorkDirectory(_ context: RedmineContext) throws -> URL {
    let work = context.files.root.appending(path: ".work-\(UUID())")
    try fs.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
    return work
}

func hasRedmineMarker(_ folder: URL, journal: RedmineJournal) throws -> Bool {
    if entryIsMissing(folder) { return false }
    try requireRealDirectory(folder)
    let marker = folder.appending(path: ".localweb-install")
    if entryIsMissing(marker) { throw CreationMismatch() }
    try requireRedminePrivate(marker, mode: 0o600, type: S_IFREG)
    guard try String(contentsOf: marker, encoding: .utf8) == journal.token else { throw CreationMismatch() }
    return true
}

private func publishRedmineDirectory(_ folder: URL, to destination: URL, journal: RedmineJournal) throws {
    try requireRealDirectory(folder)
    try writeRedminePrivate(Data(journal.token.utf8), to: folder.appending(path: ".localweb-install"), privateParent: false)
    guard renamex_np(folder.path, destination.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
}

private func redminePortInUse(_ port: UInt16) -> Bool {
    // Probe errors such as sandbox denial are reported by Endpoint instead of retried.
    !systemCommand("/usr/sbin/lsof", ["-nP", "-t", "-iTCP:\(port)", "-sTCP:LISTEN"], timeout: 0.8).isEmpty
}
