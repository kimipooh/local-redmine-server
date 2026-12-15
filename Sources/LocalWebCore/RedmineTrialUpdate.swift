import Darwin
import Foundation

public enum RedmineTrialStage: String, CaseIterable, Codable, Sendable {
    case verifyBackup, createSite, restoreBackup, disableIntegrations, verifyDownload, checkRuby
    case installCandidate, migrateDatabase, start, smokeCheck

    public var label: String { coreText("redmine.trial.stage." + rawValue) }
}

public struct RedmineTrial: Codable, Equatable, Sendable {
    public enum Outcome: String, Codable, Sendable { case running, succeeded, failed }

    public let site: String
    public let sourceSite: String
    public let generation: UUID
    public let backupCreatedAt: Date
    public let candidateVersion: String
    let owner: FolderIdentity
    let workName: String
    let workIdentity: FolderIdentity
    public fileprivate(set) var stage: RedmineTrialStage = .verifyBackup
    public fileprivate(set) var outcome: Outcome = .running
    public fileprivate(set) var excludedThemes: [String] = []
    public fileprivate(set) var counts: [String: UInt64]?
    public fileprivate(set) var url: URL?
    fileprivate var failure: StoredMessage?
    public var reason: String? { failure?.display }
}

public struct RedmineTrialSelection: Codable, Sendable {
    public let site: String
    public let backups: [RedmineGeneration]
}

struct RedmineTrialFailure: MessageError {
    let stage: RedmineTrialStage
    let reason: StoredMessage

    var message: StoredMessage { .localized("redmine.trial.failed", [StoredMessage("redmine.trial.stage." + stage.rawValue), reason]) }
}

private extension StoredMessage {
    func forSharedTrial(log: URL) -> Self {
        switch self {
        case .text(let value):
            if value == log.path { return .text("logs/" + log.lastPathComponent) }
            return value.contains("/") ? StoredMessage("stack.redacted") : self
        case .localized(let key, let arguments):
            return .localized(key, arguments.map { $0.forSharedTrial(log: log) })
        case .joined(let parts, let separator):
            return .joined(parts.map { $0.forSharedTrial(log: log) }, separator: separator)
        }
    }
}

extension RedmineContext {
    func requireRegularRedmineSite() throws {
        guard site.redmineTrial == nil else { throw LocalWebError(StoredMessage("redmine.trial.unavailable")) }
    }

    func requireStartableRedmineTrial() throws {
        if let trial = site.redmineTrial {
            guard trial.outcome == .succeeded, trial.owner == (try FolderIdentity(home)) else {
                throw LocalWebError(StoredMessage("redmine.trial.start-unavailable"))
            }
        }
    }

    func checkTrialLAN(_ settings: RedmineLANSettings) throws {
        if site.redmineTrial != nil, settings.enabled { throw LocalWebError(StoredMessage("redmine.trial.lan")) }
    }
}

extension LocalStack {
    public func redmineTrialSelection(id: String, expectedCreationID: UUID? = nil) throws -> RedmineTrialSelection {
        try locked {
            let source = try redmineTrialSource(id: id, expectedCreationID: expectedCreationID)
            let store = RedmineGenerationStore(context: source)
            let shared = try? store.sharedHistory(verifyFormat: true)
            let pending = try store.localRecords(in: store.pending, pending: true, toleratingInvalid: true)
            let retained = try store.localRecords(in: store.retained, pending: true, toleratingInvalid: true)
            var backups = Dictionary(uniqueKeysWithValues: (shared?.generations ?? []).map { ($0.id, $0) })
            for record in pending + retained {
                let id = record.generation.id
                guard let local = try? store.localArchive(id), store.matchesCurrentPublication(local.record),
                      (try? RedmineBackupManifest.verifyForListing(local.record, archive: store.archive(local.folder, id))) != nil
                else { continue }
                backups[id] = local.record.generation
            }
            return RedmineTrialSelection(site: try unusedTrialID(source), backups: backups.values.sorted {
                $0.createdAt == $1.createdAt ? $0.id.uuidString < $1.id.uuidString : $0.createdAt > $1.createdAt
            })
        }
    }

    private func redmineTrialSource(id: String, expectedCreationID: UUID?) throws -> RedmineContext {
        let source = try redmineContext(id)
        if let expectedCreationID, expectedCreationID != source.creationId { throw CreationMismatch() }
        try source.requireRedmineRegistered()
        try source.requireRegularRedmineSite()
        try requireNoRedmineRestore(source)
        return source
    }

    private func unusedTrialID(_ source: RedmineContext) throws -> String {
        let sites = try SiteRegistry(source.settings).sites
        let taken = Set(sites.flatMap { [$0.id, $0.name, $0.database ?? ""] })
        for serial in 1...10_000 {
            let suffix = serial == 1 ? "-trial" : "-trial-\(serial)"
            let id = String(source.site.id.prefix(32 - suffix.count)) + suffix
            guard !taken.contains(id), !taken.contains("lw_" + id) else { continue }
            if [layout.root.appending(path: "redmine/\(id)"), layout.root.appending(path: "redmine-import/\(id)"),
                layout.root.appending(path: "redmine-unregistration/\(id).json"), source.settings.redmineBackups.appending(path: id),
                source.settings.legacyRedmineBackups.appending(path: id)].allSatisfy(entryIsMissing) { return id }
        }
        throw LocalWebError(StoredMessage("redmine.trial.id"))
    }

    private func trialBackup(_ generation: UUID, source: RedmineContext) throws -> (RedmineGenerationReceipt, URL, Bool) {
        let store = RedmineGenerationStore(context: source)
        if let local = try? store.localArchive(generation), store.matchesCurrentPublication(local.record),
           (try? local.record.archive.verify(store.archive(local.folder, generation))) != nil {
            return (local.record, store.archive(local.folder, generation), false)
        }
        let folder = try store.sharedArchiveFolder(generation)
        try store.requireUnprunedSharedArchive(generation, in: folder)
        return (try store.read(folder, generation), store.archive(folder, generation), true)
    }

    @discardableResult
    public func tryRedmineUpdate(id: String, generation: UUID, candidateVersion: String? = nil,
                                 expectedCandidate: RedmineDistribution? = nil, expectedCreationID: UUID? = nil,
                                 expectedTestID: String? = nil, executable: URL,
                                 archive: URL? = nil, gemCache: URL? = nil, cipherKey: URL? = nil,
                                 handleSignals: Bool = true, progress: (RedmineTrial) -> Void = { _ in }) throws -> RedmineTrial {
        let termination = RedmineTermination(handleSignals: handleSignals)
        return try locked {
            do {
                let source = try redmineTrialSource(id: id, expectedCreationID: expectedCreationID)
                let work = try backupWork()
                do {
                    return try runRedmineTrial(source: source, generation: generation, candidateVersion: candidateVersion,
                        expectedCandidate: expectedCandidate, expectedTestID: expectedTestID, executable: executable,
                        archive: archive, gemCache: gemCache, cipherKey: cipherKey, work: work, termination: termination,
                        progress: progress)
                } catch let failure as RedmineTrialFailure {
                    throw failure
                } catch {
                    try rethrowAfterCleanup(error) { try removeIfPresent(work) }
                }
            } catch let failure as RedmineTrialFailure {
                throw failure
            } catch {
                throw RedmineTrialFailure(stage: .verifyBackup, reason: StoredMessage(error))
            }
        }
    }

    private func runRedmineTrial(source: RedmineContext, generation: UUID, candidateVersion: String?,
                                  expectedCandidate: RedmineDistribution?, expectedTestID: String?, executable: URL,
                                  archive: URL?, gemCache: URL?, cipherKey: URL?, work: URL,
                                  termination: RedmineTermination, progress: (RedmineTrial) -> Void) throws -> RedmineTrial {
        let settings = source.settings
        let testID = try unusedTrialID(source)
        guard expectedTestID == nil || expectedTestID == testID else { throw LocalWebError(StoredMessage("redmine.trial.id-changed")) }
        let (receipt, backup, shared) = try trialBackup(generation, source: source)
        let commands = RedmineTrialCommands.current
        let releases = RedmineReleaseSource.current
        let installed = try requireInstalledRedmine(source)
        try recoverStoppedRedmineForMaintenance(source)
        guard let current = installed.distribution else { throw CreationMismatch() }
        let selected: RedmineDistribution
        do {
            if let version = expectedCandidate?.version ?? candidateVersion {
                selected = try releases.resolve(version: version, in: work, termination: termination)
            } else {
                guard let candidate = try releases.checkForUpdates(installedVersion: current.version, in: work,
                    termination: termination).candidate else { throw LocalWebError(StoredMessage("redmine.trial.no-candidate")) }
                selected = candidate
            }
            guard selected.isPatchUpdate(from: current), expectedCandidate == nil || expectedCandidate == selected else {
                throw LocalWebError(StoredMessage("redmine.trial.invalid-candidate", selected.version))
            }
        } catch {
            var reason = StoredMessage(error)
            do { try removeIfPresent(work) }
            catch { reason = .localized("operation.cleanup-also-failed", [reason, StoredMessage(error)]) }
            throw RedmineTrialFailure(stage: .verifyDownload, reason: reason)
        }
        var trial = RedmineTrial(site: testID, sourceSite: source.site.id, generation: generation,
                                 backupCreatedAt: receipt.generation.createdAt, candidateVersion: selected.version,
                                 owner: try FolderIdentity(layout.root), workName: work.lastPathComponent,
                                 workIdentity: try FolderIdentity(work))
        var site = Site(id: testID, name: testID, path: testID, kind: .redmine, database: "lw_" + testID,
                        creationId: UUID(), redmine: .init(selected), redmineTrial: trial)
        let active = try RedmineContext(settings: settings, site: site, home: layout.root)
        var registered = false
        var promoted = false
        func publish(_ stage: RedmineTrialStage) throws {
            trial.stage = stage
            if registered { try recordRedmineTrial(trial, context: active) }
            progress(trial)
            if termination.requested { throw LocalWebError(StoredMessage("redmine.import.cancelled")) }
        }

        do {
            try publish(.verifyBackup)
            let copy = work.appending(path: "generation.tar.gz")
            try RedmineArchive.copy(backup, to: copy, limit: receipt.archive.size) { termination.requested }
            if shared {
                try RedmineGenerationStore(context: source).requireUnprunedSharedArchive(generation, in: backup.deletingLastPathComponent())
            }
            let contents = try RedmineBackupManifest.decodeVerified(receipt, context: source, archive: copy, work: work) {
                termination.requested
            }
            let plugins = contents.manifest.plugins.keys.sorted()
            guard plugins.isEmpty else {
                throw LocalWebError(StoredMessage("redmine.trial.plugins", plugins.joined(separator: ", ")))
            }
            guard let recorded = contents.manifest.distribution, selected.isPatchUpdate(from: recorded) else {
                throw LocalWebError(StoredMessage("redmine.trial.backup-version", contents.manifest.versions.redmine, selected.version))
            }
            let base = try releases.resolve(recorded: recorded, in: work, termination: termination)
            let sql = try ValidatedRedmineGenerationSQL(contents: contents, work: work, termination: termination)
            let cipher = try RedmineGenerationCipher(required: contents.manifest.requiresDatabaseCipherKey,
                encrypted: sql.encryptedValues, file: cipherKey, withoutKey: false)

            try publish(.createSite)
            let ports = try commands.prepare(self, active)
            site.redmineTrial = trial
            try SiteRegistry.apply(.add(SiteRegistry.registration(for: site)), id: testID, in: settings)
            registered = true
            let workspace = work.appending(path: "candidate")
            var original = site
            original.redmine = .init(base)
            let restored = try RedmineContext(settings: settings, site: original, home: layout.root, workspace: workspace)

            try publish(.restoreBackup)
            let restoredJournal = try commands.restore(self, restored, contents, sql, cipher, ports, archive, gemCache, work, termination)

            try publish(.disableIntegrations)
            let originalConfig = RedmineConfiguration(context: restored, journal: restoredJournal)
            trial.excludedThemes = try commands.isolate(originalConfig, termination)
            try publish(.verifyDownload)
            let extracted = try releases.extract(selected, archive: nil, in: work, termination: termination, progress: { _ in })

            try publish(.checkRuby)
            try commands.checkRuby(.init(settings: settings), extracted)

            try publish(.installCandidate)
            let upgraded = try RedmineContext(settings: settings, site: site, home: layout.root, workspace: workspace)
            var journal = restoredJournal
            journal.useDistribution(selected)
            let config = RedmineConfiguration(context: upgraded, journal: journal)
            try commands.install(self, config, extracted, gemCache, termination)
            try writeRedmineJournal(journal, context: upgraded)

            try publish(.migrateDatabase)
            let themes = try commands.migrate(config, termination)
            trial.excludedThemes = Set(trial.excludedThemes + themes).sorted()

            try publish(.start)
            try upgraded.removeShortSocketDirectory()
            try commands.checkPorts(ports)
            let parent = active.files.root.deletingLastPathComponent()
            try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
            guard renamex_np(workspace.path, active.files.root.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
            promoted = true
            try commands.start(self, active, executable)

            try publish(.smokeCheck)
            trial.counts = try commands.smoke(.init(context: active, journal: journal), contents.manifest, work)
            try removeIfPresent(work)
            trial.url = URL(string: "http://127.0.0.1:\(ports.web)/")!
            trial.outcome = .succeeded
            try recordRedmineTrial(trial, context: active)
            progress(trial)
            return trial
        } catch {
            trial.outcome = .failed
            trial.url = nil
            trial.counts = nil
            var reason = StoredMessage(error)
            if promoted {
                do { try commands.stop(self, active) }
                catch { reason = .localized("operation.cleanup-also-failed", [reason, StoredMessage(error)]) }
            }
            do { try removeRedmineTrialWork(trial, context: active) }
            catch { reason = .localized("operation.cleanup-also-failed", [reason, StoredMessage(error)]) }
            if registered {
                trial.failure = reason.forSharedTrial(log: redmineBundlerLog(active))
                do { try recordRedmineTrial(trial, context: active) }
                catch { reason = .localized("operation.cleanup-also-failed", [reason, StoredMessage(error)]) }
            }
            trial.failure = reason
            progress(trial)
            throw RedmineTrialFailure(stage: trial.stage, reason: reason)
        }
    }

    private func recordRedmineTrial(_ trial: RedmineTrial, context: RedmineContext) throws {
        let registry = try SiteRegistry(context.settings)
        guard let index = registry.sites.firstIndex(where: {
            $0.id == context.site.id && $0.creationId == context.creationId && $0.redmineTrial?.owner == trial.owner
        }) else { throw CreationMismatch() }
        try SiteRegistry.apply(.setRedmineTrial(trial, matching: registry.registration(at: index)),
                               id: trial.site, in: context.settings)
    }

    private func removeRedmineTrialWork(_ trial: RedmineTrial, context: RedmineContext) throws {
        guard matches(trial.workName, #"^full(?:-redmine)?-[a-fA-F0-9-]{36}\z"#) else { throw CreationMismatch() }
        let work = layout.staging.appending(path: trial.workName)
        if entryIsMissing(work) { return }
        try requireRedminePrivate(work, mode: 0o700, type: S_IFDIR)
        guard try FolderIdentity(work) == trial.workIdentity else { throw CreationMismatch() }
        let candidate = Layout(root: work.appending(path: "candidate"))
        if !entryIsMissing(candidate.root) {
            try requireRedminePrivate(candidate.root, mode: 0o700, type: S_IFDIR)
            if !entryIsMissing(candidate.state.appending(path: "install.json")) {
                let journal = try RedmineContext.readLocalJournal(candidate)
                guard journal.site == trial.site, journal.creationId == context.creationId, journal.testSite == true else {
                    throw CreationMismatch()
                }
            } else if entryIsMissing(candidate.data), entryIsMissing(candidate.config.appending(path: "my.cnf")) {
                // Workspace creation failed before any service or data could be created.
                try fs.removeItem(at: candidate.root)
            } else {
                throw CreationMismatch()
            }
        }
        try removeFullBackupWork(work, settings: context.settings)
    }

    @discardableResult
    public func removeRedmineTrial(id: String, expectedCreationID: UUID? = nil) throws -> Bool {
        try removeRedmineTrial(id: id, expectedCreationID: expectedCreationID, launchd: .live)
    }

    func removeRedmineTrial(id: String, expectedCreationID: UUID? = nil, launchd: RedmineLaunchd) throws -> Bool {
        try locked {
            let context = try redmineContext(id)
            guard let trial = context.site.redmineTrial else { return false }
            guard trial.owner == (try FolderIdentity(layout.root)),
                  expectedCreationID == nil || context.creationId == expectedCreationID else { throw CreationMismatch() }
            guard entryIsMissing(launchd.agentFile(context)), try !agentLoaded(context, launchd: launchd),
                  try !launchd.daemonPresent(context) else {
                throw LocalWebError(StoredMessage("redmine.trial.unavailable"))
            }
            if !entryIsMissing(context.files.root) {
                let journal = try context.journal()
                guard journal.testSite == true else { throw CreationMismatch() }
                try recoverStoppedRedmineForMaintenance(context, launchd: launchd)
            }
            try requireDatabaseAdminReleased("redmine:" + id)
            if !entryIsMissing(context.files.root) {
                try stopRedmine(context, launchd: launchd)
                try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
                try context.removeShortSocketDirectory()
                try fs.removeItem(at: context.files.root)
            }
            try removeRedmineTrialWork(trial, context: context)
            let registry = try SiteRegistry(context.settings)
            guard let index = registry.sites.firstIndex(of: context.site) else { throw CreationMismatch() }
            try SiteRegistry.apply(.remove(registry.registration(at: index)), id: id, in: context.settings)
            return true
        }
    }
}

// Keep backup verification, registration, promotion, and stage recording in
// the operation above. Tests substitute the commands that need Ruby or sockets.
struct RedmineTrialCommands: Sendable {
    #if DEBUG
    @TaskLocal static var current = Self()
    #else
    static let current = Self()
    #endif

    var prepare: @Sendable (LocalStack, RedmineContext) throws -> RedminePorts = { stack, context in
        try stack.requireNewRedmineDestination(context)
        let reserved = try stack.reservedRedminePorts(except: context.site.id, settings: context.settings)
            .union(SiteRegistry(context.settings).sites.compactMap(\.multisitePort))
        return try stack.allocateRedminePorts(excluding: reserved)
    }

    var restore: @Sendable (LocalStack, RedmineContext, RedmineBackupContents, ValidatedRedmineGenerationSQL,
                            RedmineGenerationCipher, RedminePorts, URL?, URL?, URL, RedmineTermination) throws -> RedmineJournal = {
        stack, context, contents, sql, cipher, ports, archive, gemCache, work, termination in
        let sandbox = try redmineSQLSandboxArguments(context.settings, required: true)
        try stack.installRedmineLocked(context, locale: contents.manifest.locale, ports: ports, archive: archive,
            gemCache: gemCache, termination: termination, preparingImport: true, progress: { _ in })
        let (journal, _) = try stack.loadGeneration(contents, sql: sql, into: context, cipher: cipher, sandbox: sandbox,
            work: work, termination: termination, importing: false)
        return journal
    }

    var isolate: @Sendable (RedmineConfiguration, RedmineTermination) throws -> [String] = { config, termination in
        try withTrialDatabase(config, termination: termination) { db in
            try disableTrialIntegrations(db)
            return try configureTrialTheme(config, termination: termination)
        }
    }

    var checkRuby: @Sendable (RedmineSoftware, URL) throws -> Void = { try $0.checkRubyRequirement(in: $1) }

    var install: @Sendable (LocalStack, RedmineConfiguration, URL, URL?, RedmineTermination) throws -> Void = {
        stack, config, extracted, gemCache, termination in
        let context = config.context
        let locale = config.journal.locale
        try removeIfPresent(context.app)
        try stack.publishRedmineDistribution(extracted, config: config)
        guard fs.fileExists(atPath: context.app.appending(path: "config/locales/\(locale).yml").path) else {
            throw LocalWebError(StoredMessage("redmine.locale-not-provided", locale))
        }
        try config.configureApplication()
        let local = try stack.prepareGemCache(gemCache, context: context)
        let log = stack.redmineBundlerLog(context)
        let result = command(config.software.ruby, [config.software.bundle.path, "install"] + local,
            environment: config.bundleInstallEnvironment, timeout: 3600, workingDirectory: context.app,
            progressLog: log, cancelled: { termination.requested })
        guard result.ok else { throw LocalWebError(StoredMessage("redmine.bundler-failed", log.path)) }
    }

    var migrate: @Sendable (RedmineConfiguration, RedmineTermination) throws -> [String] = { config, termination in
        try withTrialDatabase(config, termination: termination) { db in
            let migration = redmineRailsCommand(["db:migrate"], config: config, termination: termination)
            guard migration.ok else { throw LocalWebError(StoredMessage("redmine.rake-failed", "db:migrate")) }
            try verifyStandardRedmineMigrations(db, ids: RedmineDistribution.migrationIDs(in: config.context.app))
            try disableTrialIntegrations(db)
            return try configureTrialTheme(config, termination: termination)
        }
    }

    var checkPorts: @Sendable (RedminePorts) throws -> Void = { ports in
        try ports.all.forEach { try Endpoint.tcp($0).checkUnused() }
    }

    var start: @Sendable (LocalStack, RedmineContext, URL) throws -> Void = {
        try $0.startRedmineLocked($1, executable: $2)
    }

    var smoke: @Sendable (RedmineConfiguration, RedmineBackupManifest, URL) throws -> [String: UInt64] = { config, manifest, work in
        guard httpStatus(config.journal.ports.web, path: "/login") == 200 else {
            throw LocalWebError(StoredMessage("redmine.trial.login"))
        }
        let db = RedmineDatabase(configuration: config)
        guard db.ownsSchema() else { throw CreationMismatch() }
        let counts = try redmineCounts(db)
        guard ["issues", "attachments"].allSatisfy({ counts[$0] == manifest.counts[$0] }) else {
            throw LocalWebError(StoredMessage("redmine.restored-counts-mismatch"))
        }
        try verifyRedmineAttachments(db, attachments: config.context.attachments, work: work, expected: counts["attachments"])
        return counts
    }

    var stop: @Sendable (LocalStack, RedmineContext) throws -> Void = { try $0.stopRedmine($1) }
}

private func withTrialDatabase<T>(_ config: RedmineConfiguration, termination: RedmineTermination,
                                  body: (RedmineDatabase) throws -> T) throws -> T {
    try Result {
        try startRedmineDB(config, termination: termination) {
            try writeRedminePrivate(Data(), to: config.context.temporaryBackupDB)
        }
        let db = RedmineDatabase(configuration: config)
        guard db.ownsSchema() else { throw CreationMismatch() }
        return try body(db)
    }.finishing { try cleanRedmineWorkspace(config.context) }
}

private func disableTrialIntegrations(_ db: RedmineDatabase) throws {
    try disableImportIntegrations(["webhooks_enabled": true, "autofetch_changesets": true], db: db)
}

private func configureTrialTheme(_ config: RedmineConfiguration, termination: RedmineTermination) throws -> [String] {
    let script = """
        require "json"
        theme = Setting.ui_theme.to_s
        excluded = []
        if !theme.empty? && !Redmine::Themes.theme(theme)
          excluded << theme
          Setting.ui_theme = ""
        end
        abort if ActionMailer::Base.perform_deliveries || Setting.webhooks_enabled? || Setting.autofetch_changesets?
        puts "LOCALREDMINE_TRIAL_THEMES=" + JSON.generate(excluded)
        """
    let result = redmineRailsCommand(["runner", script], config: config, termination: termination)
    let prefix = "LOCALREDMINE_TRIAL_THEMES="
    guard result.ok, let output = result.text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix) }),
          let themes = try? JSONDecoder().decode([String].self, from: Data(output.dropFirst(prefix.count).utf8)) else {
        throw LocalWebError(StoredMessage("redmine.trial.outbound"))
    }
    return themes
}
