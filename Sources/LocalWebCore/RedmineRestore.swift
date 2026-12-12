import Darwin
import Foundation

struct RedmineRestoreSwap: Codable {
    enum Part: String, CaseIterable, Codable {
        case data, attachments, secrets, app, gems

        static let generationParts: [Self] = [.data, .attachments, .secrets, .app]

        func folder(_ context: RedmineContext) -> URL {
            switch self {
            case .data: context.files.data
            case .attachments: context.attachments
            case .secrets: context.secrets
            case .gems: context.gems
            case .app: context.app
            }
        }
    }

    let part: Part
    let original: FolderIdentity
    let candidate: FolderIdentity

    init(_ part: Part, active: RedmineContext, staged: RedmineContext) throws {
        self.part = part
        original = try FolderIdentity(part.folder(active))
        candidate = try FolderIdentity(part.folder(staged))
        guard original != candidate, original.device == candidate.device else { throw CreationMismatch() }
    }

    func apply(active: RedmineContext, staged: RedmineContext, forward: Bool) throws {
        let target = part.folder(active)
        let source = part.folder(staged)
        let existing = try FolderIdentity(target)
        let incoming = try FolderIdentity(source)
        let desired = forward ? candidate : original
        let other = forward ? original : candidate
        if existing == desired && incoming == other { return }
        guard existing == other, incoming == desired,
              renamex_np(target.path, source.path, UInt32(RENAME_SWAP)) == 0 else { throw CreationMismatch() }
    }
}

struct RedmineRestoreRecord: Codable {
    enum Phase: String, Codable { case preparing, switching, testing, committed, rolledBack, publishing }

    let format: Int
    let id: UUID
    let folder: FolderIdentity
    let original: RedmineJournal
    let running: Bool
    var previousScope: RedmineScope?
    var phase: Phase
    var swaps: [RedmineRestoreSwap]
    var incoming: RedmineRegistration?
    var registered: Bool?
    var previousRegistration: RedmineRegistration?

    init(id: UUID, folder: FolderIdentity, original: RedmineJournal, running: Bool) {
        format = 1
        self.id = id
        self.folder = folder
        self.original = original
        self.running = running
        phase = .preparing
        swaps = []
    }

    func verify(_ context: RedmineContext) throws {
        guard format == 1, original.stage == .complete else { throw CreationMismatch() }
        if phase == .publishing {
            guard let previousRegistration, incoming == nil, swaps.isEmpty, folder == original.workspace else {
                throw CreationMismatch()
            }
            try verifyRedmineRestoreRegistration(context, original: original, incoming: previousRegistration)
            return
        }
        try verifyRedmineRestoreRegistration(context, original: original, incoming: incoming)
        guard phase == .preparing || phase == .rolledBack ||
                swaps.map(\.part) == (incoming == nil ? RedmineRestoreSwap.Part.generationParts : RedmineRestoreSwap.Part.allCases) else {
            throw CreationMismatch()
        }
    }
}

func verifyRedmineRestoreRegistration(_ context: RedmineContext, original: RedmineJournal, incoming: RedmineRegistration?) throws {
    guard let installed = context.site.redmine?.distribution, let previous = original.distribution,
          incoming == nil || incoming?.distribution != nil,
          installed == previous || installed == incoming?.distribution else { throw CreationMismatch() }
    try original.verifyLocalWorkspace(context, alternate: previous)
}

// A switch can be interrupted between either of the two metadata writes.
// Use the on-disk journal's release for shutdown only after tying it to the
// transaction. Normal service entry points still require matching metadata.
func redmineRestoreShutdownContext(_ context: RedmineContext, original: RedmineJournal,
                                   incoming: RedmineRegistration?) throws -> RedmineContext {
    try verifyRedmineRestoreRegistration(context, original: original, incoming: incoming)
    let journal = try RedmineContext.readLocalJournal(context.files)
    guard let registration = journal.registration, let release = registration.distribution,
          release == original.distribution || release == incoming?.distribution,
          journal.token == original.token, journal.ports == original.ports,
          journal.sharedRoot == original.sharedRoot, journal.sharedIdentity == original.sharedIdentity,
          journal.stage == .complete else { throw CreationMismatch() }
    var site = context.site
    site.redmine = registration
    let shutdown = try RedmineContext(settings: context.settings, site: site, home: context.home, workspace: context.files.root)
    try journal.verifyLocalWorkspace(shutdown)
    return shutdown
}

public struct RedmineRestoreResult: Codable, Sendable {
    public let generation: RedmineGeneration
    public let backup: URL
    public let counts: [String: UInt64]
    public let warnings: [String]
    public var previousDataAvailable: Bool? = nil
}

extension LocalStack {
    public func restoreRedmine(id: String, generation: UUID, executable: URL,
                               archive: URL? = nil, gemCache: URL? = nil, cipherKey: URL? = nil,
                               withoutCipherKey: Bool = false,
                               progress: (String) -> Void = { _ in }) throws -> RedmineRestoreResult {
        let termination = RedmineTermination()
        return try locked {
            try requireRedmineMaintenanceAccess(id)
            let (initial, registered) = try redmineLocalOrRegisteredContext(id)
            var context = initial
            try context.requireRegularRedmineSite()
            if !registered, (try? RedmineContext.readLocalJournal(context.files).testSite) == true {
                throw LocalWebError(StoredMessage("redmine.trial.unavailable"))
            }
            let unregistration = try context.unregistrationStatus()
            if !registered {
                // Offline restoration only replaces data in an already installed,
                // stopped workspace. It cannot register or start a site.
                guard unregistration == nil, entryIsMissing(context.settings.sites),
                      try confirmedRedmineMaintenanceScope(context) == nil else { throw CreationMismatch() }
            }
            if let unregistration, unregistration.stage != .unregistered { try context.requireRedmineRegistered() }
            context = try recoverRedmineRestoreLocked(context, executable: executable)
            if try context.unregistrationStatus()?.stage == .unregistered {
                try context.requireRedmineRestoreWorkspace()
                guard try !RedmineLaunchd.live.daemonPresent(context), entryIsMissing(context.agentFile),
                      try !agentLoaded(context), try supervisorProcesses(context).isEmpty else {
                    throw LocalWebError(StoredMessage("redmine.unregister-verification"))
                }
            }
            let store = RedmineGenerationStore(context: context)
            let source: (record: RedmineGenerationReceipt, folder: URL)
            if let local = try? store.localArchive(generation),
               store.matchesCurrentPublication(local.record),
               (try? local.record.archive.verify(store.archive(local.folder, generation))) != nil {
                source = local
            } else {
                guard registered else { throw LocalWebError(StoredMessage("redmine.backup-storage-unavailable")) }
                let folder = try store.sharedArchiveFolder(generation)
                try store.requireUnprunedSharedArchive(generation, in: folder)
                source = (try store.read(folder, generation), folder)
            }
            let record = source.record
            let work = layout.staging.appending(path: ".redmine-restore-\(UUID())")
            try fs.createDirectory(at: work, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? removeIfPresent(work) }
            let copy = store.archive(work, generation)
            try RedmineArchive.copy(store.archive(source.folder, generation), to: copy) { termination.requested }
            if source.folder == store.shared || source.folder == store.legacy {
                try store.requireUnprunedSharedArchive(generation, in: source.folder)
            }
            let contents = try RedmineBackupManifest.decodeVerified(record, context: context, archive: copy, work: work) {
                termination.requested
            }
            guard let recorded = contents.manifest.distribution else { throw CreationMismatch() }
            let release = try RedmineReleaseSource.current.resolve(recorded: recorded, in: work, termination: termination)
            let sql = try ValidatedRedmineGenerationSQL(contents: contents, work: work, termination: termination)
            let cipher = try RedmineGenerationCipher(required: contents.manifest.requiresDatabaseCipherKey,
                encrypted: sql.encryptedValues, file: cipherKey, withoutKey: withoutCipherKey)
            let sandbox = try redmineSQLSandboxArguments(context.settings, required: true)

            if registered, entryIsMissing(context.files.root),
               release != .legacy || context.site.redmine?.distribution != release {
                let warnings = try restoreGenerationOnNewMac(contents, into: context, release: release, sql: sql,
                    cipher: cipher, sandbox: sandbox, work: work, archive: archive, gemCache: gemCache,
                    termination: termination, progress: progress)
                return RedmineRestoreResult(generation: record.generation, backup: source.folder,
                    counts: contents.manifest.counts, warnings: warnings, previousDataAvailable: false)
            }
            let needsInstallation = try registered && (entryIsMissing(context.files.root) || context.journal().stage != .complete)
            if needsInstallation {
                guard context.site.redmine?.distribution == release else {
                    throw LocalWebError(StoredMessage("redmine.restore-partial-installation"))
                }
            }
            let independentCandidate = context.site.redmine?.distribution != release
            var migrationIDs: Set<UInt64>?
            var verifiedApp: URL?
            if needsInstallation || (!independentCandidate && release != .legacy) {
                let reference = work.appending(path: "reference")
                try directory(reference, privateAccess: true)
                let app = try RedmineReleaseSource.current.extract(release, archive: archive, in: reference,
                    termination: termination, progress: progress)
                let software = RedmineSoftware(settings: context.settings)
                try software.check()
                try software.checkRubyRequirement(in: app)
                if release != .legacy { migrationIDs = try RedmineDistribution.migrationIDs(in: app) }
                verifiedApp = app
            }
            if let verifiedApp, needsInstallation {
                let locale = contents.manifest.locale
                try validateRedmineLocale(locale)
                if try entryIsMissing(context.files.root) || context.journal().stage == .started {
                    guard fs.fileExists(atPath: verifiedApp.appending(path: "config/locales/\(locale).yml").path) else {
                        throw LocalWebError(StoredMessage("redmine.locale-not-provided", locale))
                    }
                }
                try installRedmineLocked(context, locale: locale, ports: nil, archive: archive,
                                         gemCache: gemCache, termination: termination, verifiedApp: verifiedApp, progress: progress)
            }
            let original = try registered ? requireInstalledRedmine(context) : offlineRedmineRestoreJournal(context)
            if try redmineSupervisor(.daemon, context: context) != nil {
                throw LocalWebError(StoredMessage("redmine.stop-daemon-to-restore"))
            }
            let previousScope = try confirmedRedmineMaintenanceScope(context)
            let running = previousScope == .full
            if !running, try agentLoaded(context) { throw LocalWebError(StoredMessage("redmine.scope-unsupported")) }
            let transactionId = UUID()
            let folder = try redmineRestoreFolder(transactionId, createParent: true)
            try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            var tx = try RedmineRestoreRecord(id: transactionId, folder: FolderIdentity(folder), original: original, running: running)
            if independentCandidate {
                tx.incoming = .init(release)
                tx.registered = registered
            }
            tx.previousScope = previousScope
            do { try writeRedmineRestore(tx, context: context) }
            catch {
                try? removeIfPresent(folder)
                throw error
            }
            let candidate = try redmineRestoreCandidate(context, folder: folder, incoming: tx.incoming)
            let warnings: [String]
            do {
                try writeRedminePrivate(JSONEncoder().encode(original), to: folder.appending(path: "original-install.json"))
                if independentCandidate {
                    let reserved = try reservedRedminePorts(except: "", settings: context.settings)
                    let ports = try allocateRedminePorts(excluding: reserved)
                    try createRedmineWorkspace(candidate, ports: ports, locale: contents.manifest.locale) { _ in }
                    var journal = try candidate.journal()
                    journal.token = original.token
                    try writeRedmineJournal(journal, context: candidate)
                    try installRedmineLocked(candidate, locale: nil, ports: nil, archive: archive, gemCache: gemCache,
                                             termination: termination, preparingImport: true, progress: progress)
                    warnings = try loadGeneration(contents, sql: sql, into: candidate, cipher: cipher,
                        sandbox: sandbox, work: work, termination: termination, importing: false).1
                } else {
                    warnings = try populateRedmineCandidate(candidate, from: context, journal: original, contents: contents,
                        sql: sql, cipher: cipher, sandbox: sandbox, work: work, termination: termination,
                        migrationIDs: migrationIDs)
                }
                try candidate.removeShortSocketDirectory()
                warnings.forEach(progress)
                guard !termination.requested else { throw LocalWebError(StoredMessage("redmine.restore-interrupted")) }
                if registered || !entryIsMissing(context.settings.sites) {
                    guard try context.journal() == original else { throw CreationMismatch() }
                    try store.requireRegistration(sharedIdentity: original.sharedIdentity)
                } else {
                    guard try offlineRedmineRestoreJournal(context) == original else { throw CreationMismatch() }
                }
            } catch {
                try failRedmineGenerationRestore(error, context: context, executable: executable)
            }
            var restored = original
            if independentCandidate { restored.useDistribution(release) }
            restored.savedLAN = .init()
            restored.restoredGeneration = generation
            restored.restoredAt = Date()
            restored.requiresDatabaseCipherKey = contents.manifest.requiresDatabaseCipherKey || cipher.key != nil || sql.encryptedValues > 0
            try switchRedmineGeneration(tx, context: context, candidate: candidate, restored: restored,
                                        executable: executable, termination: termination)
            return RedmineRestoreResult(generation: record.generation, backup: folder,
                                        counts: contents.manifest.counts, warnings: warnings)
        }
    }

    func switchRedmineGeneration(_ prepared: RedmineRestoreRecord, context initial: RedmineContext,
                                 candidate: RedmineContext, restored: RedmineJournal, executable: URL,
                                 termination: RedmineTermination) throws {
        var tx = prepared
        var context = initial
        do {
            // Record intent before stopping the original so a later recovery
            // also handles interruptions during shutdown.
            let parts = tx.incoming == nil ? RedmineRestoreSwap.Part.generationParts : RedmineRestoreSwap.Part.allCases
            tx.swaps = try parts.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
            tx.phase = .switching
            try writeRedmineRestore(tx, context: context)
            try stopRedmine(context)
            try withLocalLock(at: context.supervisorLock, wait: false) {
                for swap in tx.swaps { try swap.apply(active: context, staged: candidate, forward: true) }
                var journal = restored
                journal.dataIdentity = try FolderIdentity(context.files.data)
                try writeRedmineJournal(journal, context: context)
                if let incoming = tx.incoming {
                    context = try updateRedmineRestoreRegistration(incoming, for: context,
                        registered: tx.registered ?? !entryIsMissing(context.settings.sites))
                }
                tx.phase = .testing
                try writeRedmineRestore(tx, context: context)
            }
            if tx.running { try probeRestoredRedmine(context, termination: termination) }
            guard !termination.requested else { throw LocalWebError(StoredMessage("redmine.restore-interrupted")) }
            tx.phase = .committed
            try writeRedmineRestore(tx, context: context)
        } catch {
            try failRedmineGenerationRestore(error, context: context, executable: executable)
        }
        try recoverRedmineRestoreLocked(context, executable: executable)
    }

    private func failRedmineGenerationRestore(_ error: Error, context: RedmineContext, executable: URL) throws -> Never {
        do { try recoverRedmineRestoreLocked(context, executable: executable) }
        catch let recovery {
            throw LocalWebError(StoredMessage("redmine.restore-recovery-pending", error.localizedDescription, recovery.localizedDescription))
        }
        throw error
    }

    private func restoreGenerationOnNewMac(_ contents: RedmineBackupContents, into context: RedmineContext,
                                           release: RedmineDistribution, sql: ValidatedRedmineGenerationSQL,
                                           cipher: RedmineGenerationCipher, sandbox: [String], work: URL, archive: URL?,
                                           gemCache: URL?, termination: RedmineTermination, progress: (String) -> Void) throws -> [String] {
        guard let previous = context.site.redmine, entryIsMissing(context.agentFile), try !agentLoaded(context),
              try !RedmineLaunchd.live.daemonPresent(context) else { throw CreationMismatch() }
        let registration = RedmineRegistration(release)
        var site = context.site
        site.redmine = registration
        let candidate = try RedmineContext(settings: context.settings, site: site, home: context.home,
                                           workspace: work.appending(path: "candidate"))
        return try Result {
            try installRedmineLocked(candidate, locale: contents.manifest.locale, ports: nil, archive: archive, gemCache: gemCache,
                                     termination: termination, preparingImport: true, progress: progress)
            let (loaded, warnings) = try loadGeneration(contents, sql: sql, into: candidate, cipher: cipher, sandbox: sandbox,
                                                       work: work, termination: termination, importing: false)
            var ready = loaded
            ready.restoredAt = Date()
            ready.restoredGeneration = contents.manifest.generation.id
            try writeRedmineJournal(ready, context: candidate)
            try candidate.removeShortSocketDirectory()
            guard !termination.requested, entryIsMissing(context.files.root) else { throw CreationMismatch() }
            try publishFirstRedmineRestore(candidate, into: context, journal: ready, previous: previous)
            return warnings
        }.finishing {
            if !entryIsMissing(candidate.files.root) {
                try discardFullRedmineCandidate(candidate.files.root, settings: candidate.settings)
            }
        }
    }

    func publishFirstRedmineRestore(_ candidate: RedmineContext, into context: RedmineContext,
                                    journal: RedmineJournal, previous: RedmineRegistration) throws {
        let parent = context.files.root.deletingLastPathComponent()
        try directory(parent, privateAccess: true)
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        var tx = RedmineRestoreRecord(id: UUID(), folder: journal.workspace, original: journal, running: false)
        tx.phase = .publishing
        tx.previousRegistration = previous
        try writeRedmineRestore(tx, context: candidate)
        guard renamex_np(candidate.files.root.path, context.files.root.path, UInt32(RENAME_EXCL)) == 0 else {
            throw backupError("volume", context.site.id)
        }
        _ = try finishFirstRedmineRestore(tx, context: context)
    }

    private func finishFirstRedmineRestore(_ tx: RedmineRestoreRecord, context: RedmineContext) throws -> RedmineContext {
        try tx.verify(context)
        guard let registration = tx.original.registration else { throw CreationMismatch() }
        let placed = try redmineRestoreShutdownContext(context, original: tx.original, incoming: tx.previousRegistration)
        guard try requireInstalledRedmine(placed) == tx.original else { throw CreationMismatch() }
        let active = try setRedmineRegistration(registration, for: context)
        try removeIfPresent(active.restoreJournal)
        return active
    }

    private func offlineRedmineRestoreJournal(_ context: RedmineContext) throws -> RedmineJournal {
        try context.requireRedmineRegistered()
        let journal = try RedmineContext.readLocalJournal(context.files)
        try journal.verifyLocalWorkspace(context)
        guard journal.stage == .complete, journal.sharedRoot == context.settings.sharedRoot,
              journal.dataIdentity == (try FolderIdentity(context.files.data)),
              try hasRedmineMarker(context.app, journal: journal),
              try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
        if !entryIsMissing(journal.sharedRoot) {
            guard try FolderIdentity(journal.sharedRoot) == journal.sharedIdentity else { throw CreationMismatch() }
        }
        return journal
    }

    public func recoverRedmineRestore(id: String, executable: URL) throws {
        try locked {
            try requireRedmineMaintenanceAccess(id)
            let (context, _) = try redmineLocalOrRegisteredContext(id)
            try recoverRedmineRestoreLocked(context, executable: executable)
        }
    }

    @discardableResult
    func recoverRedmineRestoreLocked(_ initial: RedmineContext, executable: URL?) throws -> RedmineContext {
        var context = initial
        try LocalStack(home: context.home).requireNoBackupRestore(context.site.id)
        guard !entryIsMissing(context.restoreJournal) else { return context }
        try requireRedmineMaintenanceAccess(context.site.id)
        var tx = try readRedmineRestore(context)
        let registered = tx.registered ?? !entryIsMissing(context.settings.sites)
        if tx.phase == .publishing || (tx.incoming != nil && registered) {
            let refreshed = try redmineContext(context.site.id, settings: context.settings)
            try tx.verify(refreshed)
            context = refreshed
        }
        if tx.phase == .publishing { return try finishFirstRedmineRestore(tx, context: context) }
        let folder = try redmineRestoreFolder(tx.id, createParent: false)
        if tx.phase == .committed {
            guard try FolderIdentity(folder) == tx.folder else { throw CreationMismatch() }
            if try context.unregistrationStatus()?.stage == .unregistered { try context.finishRedmineRegistration() }
            if tx.running, tx.previousScope == .full, let executable { try startRedmineLocked(context, executable: executable) }
            try removeIfPresent(context.restoreJournal)
            return context
        }
        let candidate = try redmineRestoreCandidate(context, folder: folder, incoming: tx.incoming)
        var active = context
        if tx.phase != .rolledBack {
            guard try FolderIdentity(folder) == tx.folder else { throw CreationMismatch() }
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
            if !entryIsMissing(candidate.files.run) {
                try requireRedminePrivate(candidate.files.root, mode: 0o700, type: S_IFDIR)
                try candidate.prepareRuntime()
                try cleanRedmineChildren(candidate)
                try candidate.removeShortSocketDirectory()
            }
            if tx.phase == .switching || tx.phase == .testing {
                try stopRedmine(redmineRestoreShutdownContext(context, original: tx.original, incoming: tx.incoming))
                try withLocalLock(at: context.supervisorLock, wait: false) {
                    for swap in tx.swaps.reversed() { try swap.apply(active: context, staged: candidate, forward: false) }
                    try writeRedmineJournal(tx.original, context: context)
                    if tx.incoming != nil, let registration = tx.original.registration {
                        active = try updateRedmineRestoreRegistration(registration, for: context,
                                                                     registered: registered)
                    }
                    tx.phase = .rolledBack
                    try writeRedmineRestore(tx, context: context)
                }
            } else {
                tx.phase = .rolledBack
                try writeRedmineRestore(tx, context: context)
            }
        }
        if !entryIsMissing(folder) {
            guard try FolderIdentity(folder) == tx.folder else { throw CreationMismatch() }
            try removeIfPresent(folder)
        }
        if tx.running, tx.previousScope == .full, let executable { try startRedmineLocked(active, executable: executable) }
        try removeIfPresent(context.restoreJournal)
        return active
    }

    func redmineRestoreFolder(_ id: UUID, createParent: Bool) throws -> URL {
        try requireRedminePrivate(layout.backups, mode: 0o700, type: S_IFDIR)
        let parent = layout.backups.appending(path: "redmine")
        if entryIsMissing(parent) && createParent {
            try fs.createDirectory(at: parent, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        return parent.appending(path: "restore-\(id)")
    }

    func redmineRestoreCandidate(_ context: RedmineContext, folder: URL,
                                 incoming: RedmineRegistration? = nil) throws -> RedmineContext {
        var site = context.site
        if let incoming { site.redmine = incoming }
        return try RedmineContext(settings: context.settings, site: site, home: layout.root,
                                  workspace: folder.appending(path: "workspace"), gemRoot: incoming == nil ? context.gems : nil)
    }

    func updateRedmineRestoreRegistration(_ registration: RedmineRegistration, for context: RedmineContext,
                                          registered: Bool) throws -> RedmineContext {
        if registered { return try setRedmineRegistration(registration, for: context) }
        var site = context.site
        site.redmine = registration
        return try RedmineContext(settings: context.settings, site: site, home: layout.root)
    }

    private func populateRedmineCandidate(_ candidate: RedmineContext, from context: RedmineContext,
                                           journal: RedmineJournal, contents: RedmineBackupContents,
                                           sql: ValidatedRedmineGenerationSQL, cipher: RedmineGenerationCipher,
                                           sandbox: [String], work: URL, termination: RedmineTermination,
                                           migrationIDs: Set<UInt64>?) throws -> [String] {
        for folder in [candidate.files.root, candidate.files.run, candidate.files.logs, candidate.files.config,
                       candidate.secrets, candidate.files.root.appending(path: "tmp")] {
            try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try fs.copyItem(at: context.app, to: candidate.app)
        try fs.moveItem(at: contents.attachments, to: candidate.attachments)
        for name in ["app", "read", "maintenance", "rails"] {
            try writeRedminePrivate(Data(randomSecret().utf8), to: candidate.secrets.appending(path: name))
        }
        try writeRedminePrivate(JSONEncoder().encode(contents.options), to: candidate.restoredOptions)
        if let key = cipher.key { try writeRedminePrivate(Data(key.utf8), to: candidate.cipherKey) }
        try candidate.prepareRuntime()
        var config = RedmineConfiguration(context: candidate, journal: journal)
        try config.configureRailsSettings()
        try initializeRedmineDatabase(config, termination: termination)
        var staging = journal
        staging.stage = .dataDirectory
        staging.dataIdentity = try FolderIdentity(candidate.files.data)
        config = RedmineConfiguration(context: candidate, journal: staging)
        let result = Result {
            try startRedmineDB(config, termination: termination)
            let db = RedmineDatabase(configuration: config)
            try db.provision(charset: contents.manifest.charset, collation: contents.manifest.collation) {}
            try importRedmineSQL(sql.file, config: config, termination: termination, sandbox: sandbox)
            try verifyRestoredRedmine(contents, config: config, work: work, termination: termination, migrationIDs: migrationIDs)
            return try cipher.verify(in: config, termination: termination)
        }
        try cleanRedmineChildren(candidate)
        return try result.get()
    }
}

func verifyRestoredRedmine(_ contents: RedmineBackupContents, config: RedmineConfiguration,
                           work: URL, termination: RedmineTermination, migrationIDs: Set<UInt64>? = nil) throws {
    let db = RedmineDatabase(configuration: config)
    guard db.ownsSchema() else { throw CreationMismatch() }
    if config.journal.distribution != .legacy {
        try verifyStandardRedmineMigrations(db, ids: migrationIDs ?? RedmineDistribution.migrationIDs(in: config.context.app))
    }
    let runtime = try redmineRuntimeConfiguration(config, termination: termination)
    guard runtime.plugins == contents.manifest.plugins else {
        throw LocalWebError(StoredMessage("redmine.plugin-mismatch"))
    }
    let migrations = redmineRailsCommand(["db:abort_if_pending_migrations"], config: config, termination: termination)
    guard migrations.ok else { throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid")) }
    guard try redmineCounts(db) == contents.manifest.counts else {
        throw LocalWebError(StoredMessage("redmine.restored-counts-mismatch"))
    }
    try verifyRedmineAttachments(db, attachments: config.context.attachments, work: work,
                                 expected: contents.manifest.counts["attachments"])
}

func verifyStandardRedmineMigrations(_ db: RedmineDatabase, ids: Set<UInt64>) throws {
    let result = db.query("SELECT version FROM `\(db.context.database)`.schema_migrations", timeout: 30)
    let applied = result.text.split(whereSeparator: \.isNewline).filter { !$0.contains("-") }
    guard result.ok, applied.count == ids.count, Set(applied.compactMap { UInt64($0) }) == ids else {
        throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid"))
    }
}

func redmineSQLSandboxArguments(_ settings: Settings, required: Bool) throws -> [String] {
    let help = command(settings.client, ["--no-defaults", "--help"], timeout: 5, captureErrors: false)
    if help.ok, matches(help.text, #"(?m)^[ \t]+--sandbox(?:[ \t\r]|$)"#) { return ["--sandbox"] }
    guard !required else { throw LocalWebError(StoredMessage("redmine.sql-sandbox-required")) }
    return []
}

func importRedmineSQL(_ sql: URL, config: RedmineConfiguration, termination: RedmineTermination,
                      sandbox: [String]) throws {
    let context = config.context
    let password = try readRedmineSecret("app", context: context)
    let defaults = context.files.config.appending(path: "restore-client.cnf")
    try writeRedminePrivate(Data("[client]\nuser=\(context.appDatabaseUser)\npassword=\(password)\n".utf8), to: defaults)
    defer { try? removeIfPresent(defaults) }
    let client = context.settings.client
    let arguments = ["--defaults-file=\(defaults.path)", "--protocol=socket", "--socket=\(context.databaseSocket.path)",
                     "--binary-mode", "--local-infile=0", "--database=\(context.database)"] + sandbox
    let result = command(client, arguments,
                         environment: config.environment, timeout: 3600, inputFile: sql, captureErrors: false,
                         discardOutput: true, cancelled: { termination.requested })
    guard result.ok else { throw LocalWebError(StoredMessage("redmine.sql-import-failed")) }
}

func readRedmineCipherKey(_ file: URL) throws -> String {
    let invalid = LocalWebError(StoredMessage("redmine.invalid-cipher-key"))
    let limit = 4096
    let fd = open(file.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
    guard fd >= 0 else { throw invalid }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? handle.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
          info.st_mode & 0o7777 == 0o600, info.st_size <= limit else { throw invalid }
    guard let data = try handle.read(upToCount: limit),
          try handle.read(upToCount: 1)?.isEmpty != false,
          let value = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .newlines),
          !value.isEmpty, !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    else { throw invalid }
    return value
}

func requireNoRedmineRestore(_ context: RedmineContext, forSupervisor: Bool = false, backupGeneration: UUID? = nil) throws {
    try requireFullRedmineAdmission(context, forSupervisor: forSupervisor, backupGeneration: backupGeneration)
    guard !entryIsMissing(context.restoreJournal) else { return }
    if forSupervisor {
        switch try readRedmineRestore(context).phase {
        case .preparing, .committed, .rolledBack: return
        case .switching, .testing, .publishing: break
        }
    }
    throw LocalWebError(StoredMessage("redmine.restore-needs-recovery"))
}

func readRedmineRestore(_ context: RedmineContext) throws -> RedmineRestoreRecord {
    try requireRedminePrivate(context.files.state, mode: 0o700, type: S_IFDIR)
    try requireRedminePrivate(context.restoreJournal, mode: 0o600, type: S_IFREG)
    let tx = try redmineBackupJSON(RedmineRestoreRecord.self, from: context.restoreJournal)
    try tx.verify(context)
    return tx
}

func writeRedmineRestore(_ tx: RedmineRestoreRecord, context: RedmineContext) throws {
    try writeRedminePrivate(JSONEncoder().encode(tx), to: context.restoreJournal)
}
