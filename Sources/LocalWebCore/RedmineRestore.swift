import Darwin
import Foundation

package enum RestoreStep: String, CaseIterable, Sendable {
    case prepare, verifyBackup, unpackBackup, checkData, prepareRedmine, restoreDatabase, verifyRestore
    case placeSite, stopServices, switchData, checkResponse, startRedmine, cleanUp

    case saveCheck, pauseRedmine, saveDatabase, collectFiles, resumeRedmine, createSave, verifySave, publishSave
    case inspectFolder, copyImport, expandSQL, expandFiles, loadSQL, verifyImport, disableIntegrations, probeImport, registerImport
    case checkGeneration

    static let save: [Self] = [.saveCheck, .pauseRedmine, .saveDatabase, .collectFiles, .resumeRedmine,
                               .createSave, .verifySave, .publishSave, .cleanUp]
    package static let verification: [Self] = [.checkGeneration, .verifyBackup, .unpackBackup, .checkData, .cleanUp]
    package static let hyperV: [Self] = [.inspectFolder, .copyImport, .expandSQL, .expandFiles, .prepareRedmine,
                                         .loadSQL, .verifyImport, .disableIntegrations, .probeImport, .registerImport]
    static let inspection: [Self] = [.prepare, .verifyBackup, .unpackBackup, .checkData]
    package static let candidate = inspection + [.prepareRedmine, .restoreDatabase, .verifyRestore]
    package static let placement = candidate + [.placeSite, .cleanUp]
    package static func replacement(running: Bool) -> [Self] {
        candidate + [.stopServices, .switchData] + (running ? [.checkResponse, .startRedmine] : []) + [.cleanUp]
    }
}

package enum RestoreDetail: String, CaseIterable, Sendable {
    case waitSave, waitRoot, waitAdmin, waitShared
    case paused, readSource, copyDump, copyFiles, inspectFiles, inspectConfig, unpackSave, checkReferences
    case recover, finishPlacement, undoSwitch, restartOriginal, copy, hash, contents, distribution, scan, cipher
    case environment, download, checksum, extract, copyApp, settings, bundle, initialize, startDB, createDB
    case migrate, seed, attachments, restartDB, importSQL, migrations, verifyFiles, integrations, commit
}

package enum RestoreOutcome: String, CaseIterable, Sendable {
    case unchangedBeforeSwitch, rolledBack, recoveryNeeded, placedButStartFailed, unknown
}

// Never forward command output or the arguments of a stored error to the progress view.
package enum RestoreCause: String, CaseIterable, Sendable {
    case archive, sql, database, dependencies, verification, key, interrupted, other

    package init(_ error: Error) {
        guard let error = error as? LocalWebError, case .localized(let key, _) = error.message else {
            self = .other
            return
        }
        switch key {
        case "redmine.archive-missing", "redmine.archive-unreadable", "redmine.archive-size-limit",
             "redmine.archive-count-limit", "redmine.archive-creation-failed", "redmine.invalid-archive", "redmine.backup-integrity-mismatch", "redmine.unexpected-backup-members",
             "redmine.receipt-size-mismatch", "redmine.receipt-hash-mismatch", "redmine.invalid-backup-receipt", "redmine.invalid-backup-manifest": self = .archive
        case "redmine.import.sql-line", "redmine.import.encoding", "redmine.import.server": self = .sql
        case "redmine.sql-import-failed": self = .database
        case "redmine.bundler-failed", "redmine.download-failed", "redmine.download-checksum-mismatch",
             "redmine.extraction-failed": self = .dependencies
        case "redmine.restored-counts-mismatch", "redmine.restored-migrations-invalid",
             "redmine.attachment-content-mismatch", "redmine.plugin-mismatch": self = .verification
        case "redmine.invalid-cipher-key", "redmine.migration.key-required", "redmine.cipher-key-unverified": self = .key
        case "redmine.backup-interrupted", "redmine.backup-cancelled", "redmine.restore-interrupted", "redmine.import.cancelled": self = .interrupted
        default: self = .other
        }
    }
}

package struct RestoreEvent: Sendable {
    package enum Phase: Equatable, Sendable {
        case started, updated, completed, skipped, failed(RestoreOutcome, RestoreCause)
    }
    package struct Amount: Sendable {
        package enum Unit: Sendable { case bytes, items }
        package let completed, total: UInt64
        package let unit: Unit

        package init(_ completed: UInt64, of total: UInt64, unit: Unit) {
            self.completed = completed
            self.total = total
            self.unit = unit
        }
    }

    package let operationID: UUID
    package let step: RestoreStep
    package let phase: Phase
    package let time: Date
    package let plan: [RestoreStep]?
    package let detail: RestoreDetail?
    package let amount: Amount?
    package let run: RedmineRun?
    package let sourceFolder: String?

    package init(_ operationID: UUID, _ step: RestoreStep, _ phase: Phase, time: Date = Date(),
                 plan: [RestoreStep]? = nil, detail: RestoreDetail? = nil, amount: Amount? = nil,
                 run: RedmineRun? = nil, sourceFolder: String? = nil) {
        self.operationID = operationID
        self.step = step
        self.phase = phase
        self.time = time
        self.plan = plan
        self.detail = detail
        self.amount = amount
        self.run = run
        self.sourceFolder = sourceFolder
    }
}

// The dashboard supplies non-blocking AsyncStream yields only. Backup metadata travels
// separately from step telemetry and never becomes part of the CLI result or journal.
public struct RedmineShutdownReporter: Sendable {
    let quitRequestedAt: Date?
    let site: @Sendable (String) -> RedmineRestoreReporter
    let waiting: @Sendable (RestoreDetail) -> Void
    package init(quitRequestedAt: Date? = nil, waiting: @escaping @Sendable (RestoreDetail) -> Void = { _ in },
                 _ site: @escaping @Sendable (String) -> RedmineRestoreReporter) {
        self.waiting = waiting
        self.quitRequestedAt = quitRequestedAt
        self.site = site
    }
}

public struct RedmineRestoreReporter: Sendable {
    package let id: UUID
    let destination: @Sendable (UUID) -> Void
    let backup: @Sendable (RedmineGeneration) -> Void
    let report: @Sendable (RestoreEvent) -> Void

    package init(id: UUID, destination: @escaping @Sendable (UUID) -> Void = { _ in },
                 backup: @escaping @Sendable (RedmineGeneration) -> Void = { _ in },
                 report: @escaping @Sendable (RestoreEvent) -> Void) {
        self.id = id
        self.destination = destination
        self.backup = backup
        self.report = report
    }
}

// Confined to the synchronous restore worker. Only immutable values cross to the UI.
final class RestoreTrace {
    #if DEBUG
    // Tests provide an installed candidate and a file-backed client instead of
    // starting MariaDB and Rails. Publication, switching and recovery stay live.
    @TaskLocal static var beforeJournalWrite: (@Sendable (RedmineRestoreRecord.Phase) throws -> Void)?
    @TaskLocal static var probeFixture: (@Sendable () throws -> Void)?
    @TaskLocal static var installFixture: (@Sendable (RedmineContext) throws -> Void)?
    #endif

    private let reporter: RedmineRestoreReporter?
    private(set) var step = RestoreStep.prepare
    private var detail: RestoreDetail?
    private var failureLocation: (step: RestoreStep, detail: RestoreDetail?)?
    private var previous: UInt64?
    private var lastUpdate = ContinuousClock.now
    var outcome = RestoreOutcome.unchangedBeforeSwitch

    init(_ reporter: RedmineRestoreReporter?) { self.reporter = reporter }

    private var visited: [RestoreStep] = []
    private var saveRun: RedmineRun?
    private var savePlan = RestoreStep.save

    func start(_ first: RestoreStep, plan: [RestoreStep], source: URL? = nil) {
        step = first
        visited = [first]
        emit(.started, plan: plan, sourceFolder: source?.lastPathComponent)
    }

    // The save plan narrows when the supervisor, stopped fingerprint and content digest are known.
    func saving(_ next: RestoreStep, running: Bool? = nil) {
        if running == false { savePlan.removeAll { $0 == .pauseRedmine || $0 == .resumeRedmine } }
        if step != next { visited.append(next) }
        guard let index = savePlan.firstIndex(of: next) else { return }
        let plan = visited + savePlan.suffix(from: index + 1)
        if step == next { update(detail, plan: plan) }
        else { begin(next, plan: plan) }
    }

    static func saving<T>(_ reporter: RedmineRestoreReporter?, publishing: Bool = false,
                          _ body: (RestoreTrace?) throws -> T) throws -> T {
        guard let reporter else { return try body(nil) }
        let trace = RestoreTrace(reporter)
        if publishing { trace.savePlan = [.saveCheck, .publishSave] }
        trace.start(.saveCheck, plan: trace.savePlan)
        do {
            let result = try body(trace)
            trace.finish(trace.saveRun.map { $0.result != .success } == true ? .other : nil)
            return result
        } catch {
            trace.finish(RestoreCause(error))
            throw error
        }
    }

    func record(_ run: RedmineRun) {
        saveRun = run
        emit(.updated)
    }

    func finish(_ failure: RestoreCause? = nil) {
        if let failure {
            if let failureLocation, step != failureLocation.step {
                emit(.completed)
                step = failureLocation.step
                detail = failureLocation.detail
            }
            emit(.failed(.unknown, failure))
        } else {
            emit(.completed)
        }
    }

    func run<T>(_ stack: LocalStack, wait: Bool = true, plan: [RestoreStep]? = nil,
                _ body: () throws -> T) throws -> T {
        emit(.started, plan: plan)
        do {
            let result = try stack.locked(wait: wait, body)
            emit(.completed)
            return result
        } catch {
            if let failureLocation {
                step = failureLocation.step
                detail = failureLocation.detail
            }
            emit(.failed(outcome, RestoreCause(error)))
            throw error
        }
    }

    func backup(_ receipt: RedmineGenerationReceipt, manifest: RedmineBackupManifest) {
        guard let reporter else { return }
        var generation = receipt.generation
        generation.sourceMac = receipt.sourceMac ?? manifest.sourceMac
        reporter.backup(generation)
    }

    func preserveFailureLocation() {
        if failureLocation == nil { failureLocation = (step, detail) }
    }

    func begin(_ next: RestoreStep, plan: [RestoreStep]? = nil) {
        guard step != next else { return }
        emit(.completed)
        step = next
        detail = nil
        previous = nil
        emit(.started, plan: plan)
    }

    func update(_ value: RestoreDetail?, plan: [RestoreStep]? = nil, source: URL? = nil) {
        detail = value
        previous = nil
        emit(.updated, plan: plan, sourceFolder: source?.lastPathComponent)
    }

    func amount(_ done: UInt64, of total: UInt64, unit: RestoreEvent.Amount.Unit = .bytes) {
        guard reporter != nil, total > 0, done <= total else { return }
        let now = ContinuousClock.now
        if let previous {
            guard done > previous, done == total || done - previous >= (total - 1) / 100 + 1
                    || now - lastUpdate >= .milliseconds(200) else { return }
        }
        previous = done
        lastUpdate = now
        emit(.updated, amount: .init(done, of: total, unit: unit))
    }

    private func emit(_ phase: RestoreEvent.Phase, plan: [RestoreStep]? = nil, amount: RestoreEvent.Amount? = nil,
                      sourceFolder: String? = nil) {
        guard let reporter else { return }
        reporter.report(.init(reporter.id, step, phase, plan: plan, detail: detail, amount: amount,
                              run: saveRun, sourceFolder: sourceFolder))
    }
}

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
                               expectedCreationID: UUID? = nil, localOnly: Bool = false,
                               archive: URL? = nil, gemCache: URL? = nil, cipherKey: URL? = nil,
                               withoutCipherKey: Bool = false,
                               reporter: RedmineRestoreReporter? = nil,
                               progress: (String) -> Void = { _ in }) throws -> RedmineRestoreResult {
        let termination = RedmineTermination()
        let trace = RestoreTrace(reporter)
        return try trace.run(self) {
            let (initial, registered) = try redmineLocalOrRegisteredContext(id)
            if let expectedCreationID, initial.creationId != expectedCreationID { throw CreationMismatch() }
            if localOnly {
                guard !registered, dashboardRegistration(initial.settings).0.allowsLocalRestore,
                      entryIsMissing(initial.restoreJournal) else { throw CreationMismatch() }
                _ = try offlineRedmineRestoreJournal(initial)
            }
            var context = initial
            try context.requireRegularRedmineSite()
            if !registered, (try? RedmineContext.readLocalJournal(context.files).testSite) == true {
                throw LocalWebError(StoredMessage("redmine.trial.unavailable"))
            }
            try requireNoBackupRestore(id)
            let unregistration = try context.unregistrationStatus()
            if !entryIsMissing(context.restoreJournal) {
                context = try recoverRedmineRestoreLocked(context, executable: executable, trace: trace)
            }
            RedmineWork.scan(context, cleanup: true)
            if !entryIsMissing(context.journalFile), try RedmineContext.readLocalJournal(context.files).stage == .complete {
                try recoverStoppedRedmineForMaintenance(context)
            }
            try requireRedmineMaintenanceAccess(id)
            if !registered {
                // Offline restoration only replaces data in an already installed,
                // stopped workspace. It cannot register or start a site.
                guard unregistration == nil, entryIsMissing(context.settings.sites),
                      try confirmedRedmineMaintenanceScope(context) == nil else { throw CreationMismatch() }
            }
            if let unregistration, unregistration.stage != .unregistered { try context.requireRedmineRegistered() }
            if try context.unregistrationStatus()?.stage == .unregistered {
                try context.requireRedmineRestoreWorkspace()
                guard try !RedmineLaunchd.live.daemonPresent(context), entryIsMissing(context.agentFile),
                      try !agentLoaded(context), try supervisorProcesses(context).isEmpty else {
                    throw LocalWebError(StoredMessage("redmine.unregister-verification"))
                }
            }
            let store = RedmineGenerationStore(context: context)
            let source: (record: RedmineGenerationReceipt, folder: URL)
            let local = try? store.localArchive(generation)
            trace.begin(.verifyBackup)
            if let local,
               store.matchesCurrentPublication(local.record),
               (try? local.record.archive.verify(store.archive(local.folder, generation), trace: trace)) != nil {
                source = local
            } else {
                guard registered else { throw LocalWebError(StoredMessage("redmine.backup-storage-unavailable")) }
                let folder = try store.sharedArchiveFolder(generation)
                try store.requireUnprunedSharedArchive(generation, in: folder)
                source = (try store.read(folder, generation), folder)
            }
            let record = source.record
            let scratch = try RedmineWork.create(context, kind: .restore, generation: generation)
            let work = scratch.url
            var attemptedCleanup = false
            func cleanup() -> [String] {
                attemptedCleanup = true
                do { try scratch.remove(); return [] }
                catch { return [scratch.warning(error)] }
            }
            defer { if !attemptedCleanup { cleanup().forEach(progress) } }
            let copy = store.archive(work, generation)
            try RedmineArchive.copy(store.archive(source.folder, generation), to: copy, trace: trace) { termination.requested }
            if source.folder == store.shared || source.folder == store.legacy {
                try store.requireUnprunedSharedArchive(generation, in: source.folder)
            }
            let contents = try RedmineBackupManifest.decodeVerified(record, context: context, archive: copy, work: work, trace: trace) {
                termination.requested
            }
            trace.begin(.checkData)
            trace.update(.distribution)
            guard let recorded = contents.manifest.distribution else { throw CreationMismatch() }
            let release = try RedmineReleaseSource.current.resolve(recorded: recorded, in: work, termination: termination)
            let sql = try ValidatedRedmineGenerationSQL(contents: contents, work: work, termination: termination, trace: trace)
            trace.update(.cipher)
            let cipher = try RedmineGenerationCipher(required: contents.manifest.requiresDatabaseCipherKey,
                encrypted: sql.encryptedValues, file: cipherKey, withoutKey: withoutCipherKey)
            let sandbox = try redmineSQLSandboxArguments(context.settings, required: true)

            if registered, entryIsMissing(context.files.root),
               release != .legacy || context.site.redmine?.distribution != release {
                trace.begin(.prepareRedmine, plan: RestoreStep.placement)
                let warnings = try restoreGenerationOnNewMac(contents, into: context, release: release, sql: sql,
                    cipher: cipher, sandbox: sandbox, scratch: scratch, archive: archive, gemCache: gemCache,
                    termination: termination, trace: trace, progress: progress)
                trace.begin(.cleanUp)
                return RedmineRestoreResult(generation: record.generation, backup: source.folder,
                    counts: contents.manifest.counts, warnings: warnings + cleanup(), previousDataAvailable: false)
            }
            let needsInstallation = try registered && (entryIsMissing(context.files.root) || context.journal().stage != .complete)
            if needsInstallation {
                guard context.site.redmine?.distribution == release else {
                    throw LocalWebError(StoredMessage("redmine.restore-partial-installation"))
                }
            }
            trace.begin(.prepareRedmine)
            trace.update(.environment)
            let independentCandidate = context.site.redmine?.distribution != release
            var migrationIDs: Set<UInt64>?
            var verifiedApp: URL?
            var prepareReference = needsInstallation || (!independentCandidate && release != .legacy)
            #if DEBUG
            if needsInstallation, release == .legacy, let fixture = RestoreTrace.installFixture {
                trace.outcome = .unknown
                try fixture(context)
                prepareReference = false
            }
            #endif
            if prepareReference {
                let reference = work.appending(path: "reference")
                try directory(reference, privateAccess: true)
                let app = try RedmineReleaseSource.current.extract(release, archive: archive, in: reference,
                    termination: termination, trace: trace, progress: progress)
                trace.update(.environment)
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
                // This installation can modify the destination before any swaps.
                trace.outcome = .unknown
                try installRedmineLocked(context, locale: locale, ports: nil, archive: archive,
                                         gemCache: gemCache, termination: termination, verifiedApp: verifiedApp, trace: trace, progress: progress)
            }
            let original = try registered ? requireInstalledRedmine(context) : offlineRedmineRestoreJournal(context)
            if try redmineSupervisor(.daemon, context: context) != nil {
                throw LocalWebError(StoredMessage("redmine.stop-daemon-to-restore"))
            }
            let previousScope = try confirmedRedmineMaintenanceScope(context)
            let running = previousScope == .full
            trace.update(.environment, plan: RestoreStep.replacement(running: running))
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
            let candidate: RedmineContext
            do { candidate = try redmineRestoreCandidate(context, folder: folder, incoming: tx.incoming) }
            catch {
                // The preparing journal is already durable and this failure precedes automatic recovery.
                trace.outcome = .recoveryNeeded
                throw error
            }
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
                                             termination: termination, preparingImport: true, trace: trace, progress: progress)
                    warnings = try loadGeneration(contents, sql: sql, into: candidate, cipher: cipher,
                        sandbox: sandbox, work: work, termination: termination, importing: false, afterVerification: .stopServices, trace: trace).1
                } else {
                    warnings = try populateRedmineCandidate(candidate, from: context, journal: original, contents: contents,
                        sql: sql, cipher: cipher, sandbox: sandbox, work: work, termination: termination,
                        migrationIDs: migrationIDs, trace: trace)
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
                try failRedmineGenerationRestore(error, context: context, executable: executable, trace: trace)
            }
            var restored = original
            if independentCandidate { restored.useDistribution(release) }
            restored.savedLAN = .init()
            restored.restoredGeneration = generation
            restored.restoredAt = Date()
            restored.requiresDatabaseCipherKey = contents.manifest.requiresDatabaseCipherKey || cipher.key != nil || sql.encryptedValues > 0
            try switchRedmineGeneration(tx, context: context, candidate: candidate, restored: restored,
                                        executable: executable, termination: termination, trace: trace)
            return RedmineRestoreResult(generation: record.generation, backup: folder,
                                        counts: contents.manifest.counts, warnings: warnings + cleanup())
        }
    }

    func switchRedmineGeneration(_ prepared: RedmineRestoreRecord, context initial: RedmineContext,
                                 candidate: RedmineContext, restored: RedmineJournal, executable: URL,
                                 termination: RedmineTermination, trace: RestoreTrace? = nil) throws {
        var tx = prepared
        var context = initial
        do {
            trace?.begin(.stopServices)
            trace?.update(.commit)
            // Record intent before stopping the original so a later recovery
            // also handles interruptions during shutdown.
            let parts = tx.incoming == nil ? RedmineRestoreSwap.Part.generationParts : RedmineRestoreSwap.Part.allCases
            tx.swaps = try parts.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
            // Bind a legacy success to the outgoing database before the swap, even
            // when its date is later than the restored clock.
            if entryIsMissing(RedmineBackupBaseline.url(context)),
               let success = try? RedmineSaveStatus.read(context).lastSuccessAt {
                let previous = try RedmineContext.readLocalJournal(context.files)
                let value = RedmineBackupBaseline(schema: 1, creationID: context.creationId,
                    dataChangedAt: previous.dataChangedAt, firstConfirmedAt: success,
                    dataIdentity: previous.dataIdentity, restoredAt: previous.restoredAt, successAt: success)
                try writeRedminePrivate(JSONEncoder().encode(value), to: RedmineBackupBaseline.url(context))
            }
            tx.phase = .switching
            try writeRedmineRestore(tx, context: context)
            trace?.update(nil)
            try stopRedmine(context)
            trace?.begin(.switchData)
            try withLocalLock(at: context.supervisorLock, wait: false) {
                let count = UInt64(tx.swaps.count)
                trace?.amount(0, of: count, unit: .items)
                for (index, swap) in tx.swaps.enumerated() {
                    try swap.apply(active: context, staged: candidate, forward: true)
                    trace?.amount(UInt64(index + 1), of: count, unit: .items)
                }
                trace?.update(.commit)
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
            if tx.running {
                trace?.begin(.checkResponse)
                #if DEBUG
                if let probe = RestoreTrace.probeFixture { try probe() }
                else { try probeRestoredRedmine(context, termination: termination) }
                #else
                try probeRestoredRedmine(context, termination: termination)
                #endif
            }
            // Commit is the prerequisite for restarting or finishing a stopped site.
            trace?.begin(tx.running ? .startRedmine : .cleanUp)
            trace?.update(.commit)
            guard !termination.requested else { throw LocalWebError(StoredMessage("redmine.restore-interrupted")) }
            tx.phase = .committed
            try writeRedmineRestore(tx, context: context)
        } catch {
            try failRedmineGenerationRestore(error, context: context, executable: executable, trace: trace)
        }
        trace?.outcome = .recoveryNeeded
        try recoverRedmineRestoreLocked(context, executable: executable, trace: trace, committed: true)
    }

    private func failRedmineGenerationRestore(_ error: Error, context: RedmineContext, executable: URL,
                                              trace: RestoreTrace?) throws -> Never {
        trace?.preserveFailureLocation()
        do { try recoverRedmineRestoreLocked(context, executable: executable, trace: trace) }
        catch let recovery {
            trace?.outcome = .recoveryNeeded
            throw LocalWebError(StoredMessage("redmine.restore-recovery-pending", error.localizedDescription, recovery.localizedDescription))
        }
        throw error
    }

    private func restoreGenerationOnNewMac(_ contents: RedmineBackupContents, into context: RedmineContext,
                                           release: RedmineDistribution, sql: ValidatedRedmineGenerationSQL,
                                           cipher: RedmineGenerationCipher, sandbox: [String], scratch: RedmineWork, archive: URL?,
                                           gemCache: URL?, termination: RedmineTermination, trace: RestoreTrace, progress: (String) -> Void) throws -> [String] {
        guard let previous = context.site.redmine, entryIsMissing(context.agentFile), try !agentLoaded(context),
              try !RedmineLaunchd.live.daemonPresent(context) else { throw CreationMismatch() }
        let work = scratch.url
        let registration = RedmineRegistration(release)
        var site = context.site
        site.redmine = registration
        let candidate = try RedmineContext(settings: context.settings, site: site, home: context.home,
                                           workspace: work.appending(path: "candidate"))
        try installRedmineLocked(candidate, locale: contents.manifest.locale, ports: nil, archive: archive, gemCache: gemCache,
                                 termination: termination, preparingImport: true, workspaceCreated: scratch.recordCandidate,
                                 trace: trace, progress: progress)
        let (loaded, warnings) = try loadGeneration(contents, sql: sql, into: candidate, cipher: cipher, sandbox: sandbox,
                                                   work: work, termination: termination, importing: false, trace: trace)
        var ready = loaded
        ready.restoredAt = Date()
        ready.restoredGeneration = contents.manifest.generation.id
        try writeRedmineJournal(ready, context: candidate)
        try candidate.removeShortSocketDirectory()
        guard !termination.requested, entryIsMissing(context.files.root) else { throw CreationMismatch() }
        try publishFirstRedmineRestore(candidate, into: context, journal: ready, previous: previous, trace: trace)
        trace.outcome = .unknown
        return warnings
    }

    func publishFirstRedmineRestore(_ candidate: RedmineContext, into context: RedmineContext,
                                    journal: RedmineJournal, previous: RedmineRegistration, trace: RestoreTrace? = nil) throws {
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
        trace?.outcome = .recoveryNeeded
        _ = try finishFirstRedmineRestore(tx, context: context)
    }

    private func finishFirstRedmineRestore(_ tx: RedmineRestoreRecord, context: RedmineContext) throws -> RedmineContext {
        try tx.verify(context)
        guard let registration = tx.original.registration else { throw CreationMismatch() }
        let placed = try redmineRestoreShutdownContext(context, original: tx.original, incoming: tx.previousRegistration)
        guard try requireInstalledRedmine(placed) == tx.original else { throw CreationMismatch() }
        let active = try setRedmineRegistration(registration, for: context)
        try removeRedmineRecord(active.restoreJournal)
        return active
    }

    func verifiedLocalInstallation(_ context: RedmineContext) throws -> RedmineJournal {
        try context.requireRedmineRegistered()
        let journal = try RedmineContext.readLocalJournal(context.files)
        try journal.verifyLocalWorkspace(context)
        guard journal.stage == .complete, journal.sharedRoot == context.settings.sharedRoot,
              journal.dataIdentity == (try FolderIdentity(context.files.data)),
              try hasRedmineMarker(context.app, journal: journal),
              try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
        return journal
    }

    private func offlineRedmineRestoreJournal(_ context: RedmineContext) throws -> RedmineJournal {
        let journal = try verifiedLocalInstallation(context)
        if !entryIsMissing(journal.sharedRoot) {
            guard try FolderIdentity(journal.sharedRoot) == journal.sharedIdentity else { throw CreationMismatch() }
        }
        return journal
    }

    public func recoverRedmineRestore(id: String, executable: URL, warning: (String) -> Void = { _ in }) throws {
        try locked {
            let (context, _) = try redmineLocalOrRegisteredContext(id)
            let active = try recoverRedmineRestoreLocked(context, executable: executable)
            for item in RedmineWork.scan(active, cleanup: true) {
                warning(coreText("temporary.warning", item.path, item.message) + " " + item.nextAction)
            }
        }
    }

    // Background cleanup and integrity checks never switch a site or restart services.
    package func cleanupRedmineWork(id: String, creationID: UUID) -> Bool {
        (try? locked(wait: false) {
            let (context, _) = try redmineLocalOrRegisteredContext(id)
            guard context.creationId == creationID, context.site.redmineTrial == nil else { return true }
            try requireNoRedmineRestore(context)
            return !RedmineWork.scan(context, cleanup: true).contains { $0.reason == "busy" }
        }) ?? false
    }

    @discardableResult
    func recoverRedmineRestoreLocked(_ initial: RedmineContext, executable: URL?,
                                     trace: RestoreTrace? = nil, committed: Bool = false) throws -> RedmineContext {
        var context = initial
        try LocalStack(home: context.home).requireNoBackupRestore(context.site.id)
        guard !entryIsMissing(context.restoreJournal) else { return context }
        let previous = trace?.outcome
        let resuming = trace?.step == .prepare
        trace?.outcome = .recoveryNeeded
        if !committed { trace?.update(.recover) }
        var tx = try readRedmineRestore(context)
        let registered = tx.registered ?? !entryIsMissing(context.settings.sites)
        if tx.phase == .publishing || (tx.incoming != nil && registered) {
            let refreshed = try redmineContext(context.site.id, settings: context.settings)
            try tx.verify(refreshed)
            context = refreshed
        }
        try verifyRedmineRestoreWork(tx)
        let local = try redmineRestoreShutdownContext(context, original: tx.original, incoming: tx.incoming ?? tx.previousRegistration)
        if local.waitingAgent != nil { try releaseFailedRedmineAgent(local) }
        try recoverStoppedRedmineForMaintenance(local)
        try requireRedmineMaintenanceAccess(context.site.id)
        if tx.phase == .publishing {
            trace?.update(.finishPlacement)
            let placed = try finishFirstRedmineRestore(tx, context: context)
            trace?.outcome = .unknown
            return placed
        }
        let folder = try redmineRestoreFolder(tx.id, createParent: false)
        if tx.phase == .committed {
            guard try FolderIdentity(folder) == tx.folder else { throw CreationMismatch() }
            if try context.unregistrationStatus()?.stage == .unregistered { try context.finishRedmineRegistration() }
            if tx.running, tx.previousScope == .full, let executable {
                if committed {
                    trace?.begin(.startRedmine)
                    trace?.update(nil)
                } else { trace?.update(.restartOriginal) }
                if committed { trace?.outcome = .placedButStartFailed }
                try startRedmineLocked(context, executable: executable)
                trace?.outcome = .recoveryNeeded
            }
            if committed {
                trace?.begin(.cleanUp)
                trace?.update(nil)
            }
            try removeRedmineRecord(context.restoreJournal)
            trace?.outcome = .unknown
            return context
        }
        let candidate = try redmineRestoreCandidate(context, folder: folder, incoming: tx.incoming)
        var active = context
        let reversing = tx.phase == .switching || tx.phase == .testing
        if tx.phase != .rolledBack {
            guard try FolderIdentity(folder) == tx.folder else { throw CreationMismatch() }
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
            if !entryIsMissing(candidate.files.run) {
                try requireRedminePrivate(candidate.files.root, mode: 0o700, type: S_IFDIR)
                try candidate.prepareRuntime()
                try cleanRedmineWorkspace(candidate, restoring: tx.incoming == nil ? tx.original : nil)
                try candidate.removeShortSocketDirectory()
            }
            if reversing {
                trace?.update(.undoSwitch)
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
        if tx.running, tx.previousScope == .full, let executable {
            trace?.update(.restartOriginal)
            try startRedmineLocked(active, executable: executable)
        }
        try removeRedmineRecord(context.restoreJournal)
        trace?.outcome = resuming ? .unknown : (reversing ? .rolledBack : (previous ?? .unknown))
        return active
    }

    func verifyRedmineRestoreWork(_ tx: RedmineRestoreRecord) throws {
        // Publishing uses the already placed, verified original workspace.
        if tx.phase != .publishing {
            let work = try redmineRestoreFolder(tx.id, createParent: false)
            if tx.phase != .rolledBack || !entryIsMissing(work) {
                try requireRedminePrivate(work, mode: 0o700, type: S_IFDIR)
                guard try FolderIdentity(work) == tx.folder else { throw CreationMismatch() }
            }
        }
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
                                           migrationIDs: Set<UInt64>?, trace: RestoreTrace) throws -> [String] {
        for folder in [candidate.files.root, candidate.files.state, candidate.files.run, candidate.files.logs, candidate.files.config,
                       candidate.secrets, candidate.files.root.appending(path: "tmp")] {
            try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        trace.update(.copyApp)
        try fs.copyItem(at: context.app, to: candidate.app)
        trace.update(.settings)
        try fs.moveItem(at: contents.attachments, to: candidate.attachments)
        for name in ["app", "read", "maintenance", "rails"] {
            try writeRedminePrivate(Data(randomSecret().utf8), to: candidate.secrets.appending(path: name))
        }
        try writeRedminePrivate(JSONEncoder().encode(contents.options), to: candidate.restoredOptions)
        if let key = cipher.key { try writeRedminePrivate(Data(key.utf8), to: candidate.cipherKey) }
        try candidate.prepareRuntime()
        var config = RedmineConfiguration(context: candidate, journal: journal)
        try config.configureRailsSettings()
        trace.update(.initialize)
        try initializeRedmineDatabase(config, termination: termination)
        // The original may still be serving requests. Give the temporary DB
        // its own verifiable workspace and ports before releasing the spawn gate.
        let reserved = try reservedRedminePorts(except: "", settings: candidate.settings)
        var staging = try RedmineJournal(candidate, ports: allocateRedminePorts(excluding: reserved), locale: journal.locale, restoring: journal)
        staging.token = journal.token
        staging.stage = .dataDirectory
        staging.dataIdentity = try FolderIdentity(candidate.files.data)
        try writeRedmineJournal(staging, context: candidate)
        config = RedmineConfiguration(context: candidate, journal: staging)
        let result = Result {
            trace.update(.startDB)
            #if DEBUG
            if let fixture = RestoreTrace.installFixture {
                try fixture(candidate)
                return [String]()
            }
            #endif
            try startRedmineDB(config, termination: termination) {
                try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
            }
            let db = RedmineDatabase(configuration: config)
            trace.update(.createDB)
            try db.provision(charset: contents.manifest.charset, collation: contents.manifest.collation) {}
            trace.begin(.restoreDatabase)
            try replayGeneration(sql, config: config, termination: termination, sandbox: sandbox, trace: trace)
            try verifyRestoredRedmine(contents, config: config, work: work, termination: termination, migrationIDs: migrationIDs, trace: trace)
            trace.update(.cipher)
            let warnings = try cipher.verify(in: config, termination: termination)
            trace.begin(.stopServices)
            return warnings
        }
        try cleanRedmineWorkspace(candidate, restoring: journal)
        return try result.get()
    }
}

func replayGeneration(_ sql: ValidatedRedmineGenerationSQL, config: RedmineConfiguration,
                      termination: RedmineTermination, sandbox: [String], trace: RestoreTrace?) throws {
    trace?.update(.importSQL)
    try importRedmineSQL(sql.file, config: config, termination: termination, sandbox: sandbox)
    trace?.begin(.verifyRestore)
}

func verifyRestoredRedmine(_ contents: RedmineBackupContents, config: RedmineConfiguration,
                           work: URL, termination: RedmineTermination, migrationIDs: Set<UInt64>? = nil,
                           trace: RestoreTrace? = nil) throws {
    trace?.update(.migrations)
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
                                 expected: contents.manifest.counts["attachments"], trace: trace)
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
    #if DEBUG
    try RestoreTrace.beforeJournalWrite?(tx.phase)
    #endif
    try writeRedminePrivate(JSONEncoder().encode(tx), to: context.restoreJournal)
    #if DEBUG
    RedmineWork.checkpoint?(tx.phase.rawValue, context.restoreJournal)
    #endif
}
