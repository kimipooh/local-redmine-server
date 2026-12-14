import Darwin
import Foundation
import OSLog

struct RedmineAutomaticSaveSkipped: Error {}

extension LocalStack {
    func redmineLocalOrRegisteredContext(_ id: String) throws -> (context: RedmineContext, registered: Bool) {
        let settings = try readLocalSettings()
        let sharedIdentity = try? FolderIdentity(settings.sharedRoot)
        func verifySharedOwnership(_ journal: RedmineJournal) throws {
            guard journal.sharedRoot == settings.sharedRoot,
                  sharedIdentity == nil || journal.sharedIdentity == sharedIdentity else { throw CreationMismatch() }
        }
        if sharedIdentity != nil, let snapshot = try? Data(contentsOf: settings.sites),
           (try? JSONSerialization.jsonObject(with: snapshot, options: .fragmentsAllowed)) != nil {
            // A readable snapshot with invalid registrations is an error, even
            // when a previously verified local installation is available.
            let validated = try checkedSites(JSONDecoder().decode([Site].self, from: snapshot), in: settings)
            guard let site = validated.first(where: { $0.id == id && $0.kind == .redmine }) else {
                throw LocalWebError(StoredMessage("redmine.site-not-found", id))
            }
            let context = try RedmineContext(settings: settings, site: site, home: layout.root)
            if !entryIsMissing(context.files.root) {
                let journal = try RedmineContext.readLocalJournal(context.files)
                if journal.distribution != site.redmine?.distribution, !entryIsMissing(context.restoreJournal) {
                    let transaction = try readRedmineRestore(context)
                    _ = try redmineRestoreShutdownContext(context, original: transaction.original,
                                                         incoming: transaction.incoming ?? transaction.previousRegistration)
                } else {
                    try journal.verifyLocalWorkspace(context)
                }
                try verifySharedOwnership(journal)
            }
            return (context, true)
        }
        guard let local = try redmineShutdownContext(id) else {
            throw LocalWebError(StoredMessage("redmine.no-backup-storage-or-installation"))
        }
        try verifySharedOwnership(RedmineContext.readLocalJournal(local.files))
        return (local, false)
    }

    public func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil) throws -> RedmineSaveResult {
        try saveRedmine(id: id, handoffFrom: expectedCreationID, quitting: false)
    }

    package func redmineBackupFolder(id: String, creationID: UUID) throws -> URL {
        try locked {
            let context = try redmineContext(id)
            guard context.creationId == creationID else { throw CreationMismatch() }
            let journal = try requireInstalledRedmine(context)
            let store = RedmineGenerationStore(context: context)
            try store.requireRegistration(sharedIdentity: journal.sharedIdentity)
            try store.checkSharedDirectories(create: true)
            return store.shared
        }
    }

    // Acquire the site lease before the stack or supervisor locks. No caller holding
    // the stack lock waits for this lease, including quit and explicit publication.
    private func withRedmineSaveLock<T>(_ id: String, deadline: ContinuousClock.Instant? = nil, body: () throws -> T) throws -> T {
        try validateProductHome()
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else {
            throw LocalWebError(StoredMessage("redmine.invalid-site-id"))
        }
        let parent = layout.root.appending(path: "redmine")
        let root = parent.appending(path: id)
        let run = Layout(root: root).run
        if entryIsMissing(root) { throw LocalWebError(StoredMessage("redmine.installation-required")) }
        for folder in [parent, root, run] { try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR) }
        let identity = try FolderIdentity(run)
        return try withLocalLock(at: run.appending(path: ".save.lock"), deadline: deadline) {
            try locked(deadline: deadline) {
                guard try FolderIdentity(run) == identity else { throw CreationMismatch() }
                return try body()
            }
        }
    }

    package func saveRedminePeriodically(id: String, creationID: UUID, lastSuccess: Date?, fullGeneration: UUID,
                                          ticket: RedmineCalendarTicket? = nil, retry: Int = 0,
                                          clock: RedmineScheduleClock = .init(), started: TimeInterval = 0) throws -> RedmineSaveResult? {
        do {
            return try saveRedmine(id: id, quitting: false, scheduled: (creationID, lastSuccess, fullGeneration, ticket),
                                   clock: clock, started: started, retry: retry)
        } catch is LocalLockTimeout {
            redmineScheduleLog.info("Deferred periodic save for \(id, privacy: .public): save or root lock busy")
            return nil
        } catch is RedmineAutomaticSaveSkipped {
            return nil
        }
    }

    func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil, quitting: Bool,
                     scheduled: (creationID: UUID, lastSuccess: Date?, fullGeneration: UUID, ticket: RedmineCalendarTicket?)? = nil,
                     clock: RedmineScheduleClock = .init(), started: TimeInterval = 0, retry: Int = 0,
                     progress: (RedmineSaveProgress) -> Void = { _ in }) throws -> RedmineSaveResult {
        if scheduled?.ticket == nil { progress(.checking) }
        let automatic = quitting || scheduled != nil
        let deadline: ContinuousClock.Instant? = scheduled == nil ? nil : .now
        return try withRedmineSaveLock(id, deadline: deadline) {
            let termination = RedmineTermination()
            // Validate calendar tickets against the same local identity as the monitor.
            // Reading the shared registration is part of the counted preflight.
            let initial = try scheduled?.ticket == nil ? redmineLocalOrRegisteredContext(id) : nil
            guard let context = try initial?.context ?? redmineShutdownContext(id) else { throw RedmineAutomaticSaveSkipped() }
            if context.site.redmineTrial != nil || (try? RedmineContext.readLocalJournal(context.files).testSite) == true {
                if automatic { throw RedmineAutomaticSaveSkipped() }
                throw LocalWebError(StoredMessage("redmine.trial.unavailable"))
            }
            var status: RedmineSaveStatus
            if scheduled?.ticket != nil {
                status = try RedmineSaveStatus.read(context)
            } else {
                status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
            }
            var attempt: RedmineCalendarState?
            if let scheduled {
                let schedule = try redmineBackupSchedule()
                guard !Task.isCancelled, context.creationId == scheduled.creationID,
                      status.lastSuccessAt == scheduled.lastSuccess, schedule.enabled,
                      redmineBackupFullGeneration(context) == scheduled.fullGeneration,
                      (schedule.calendar != nil) == (scheduled.ticket != nil) else {
                    throw RedmineAutomaticSaveSkipped()
                }
                if let ticket = scheduled.ticket {
                    guard schedule.revision == ticket.revision,
                          var state = try RedmineCalendarState.read(context),
                          state.revision == ticket.revision,
                          try RedmineContext.readLocalJournal(context.files).dataChangedAt <= state.lowerBound
                    else { throw RedmineAutomaticSaveSkipped() }
                    let now = clock.now()
                    let decision = state.evaluate(schedule, now: now, zone: clock.zone(), elapsed: clock.elapsed() - started,
                                                  full: true, successStarted: status.lastSuccessStartedAt,
                                                  successEnded: status.lastSuccessAt)
                    guard decision.ticket == ticket, !Task.isCancelled else { throw RedmineAutomaticSaveSkipped() }
                    state.begin(ticket, now: now)
                    try state.write(context)
                    attempt = state
                }
            }
            if quitting, try confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: true) != .full {
                throw RedmineAutomaticSaveSkipped()
            }
            let kind: RedmineBackupKind = scheduled != nil ? .periodic : quitting ? .quit : expectedCreationID != nil ? .handoff : .manual
            let run = RedmineRunRecorder(context, trigger: .init(kind), clock: clock,
                                         ticket: scheduled?.ticket, retry: retry)
            if attempt != nil {
                run.checkpoint()
                progress(.checking)
            }
            var outcome: RedmineRun.Result? = .failed
            defer {
                if let outcome, expectedCreationID == nil || expectedCreationID == context.creationId {
                    run.checkpoint(termination.requested && outcome != .success ? .interrupted : outcome)
                }
            }
            let result: RedmineSaveResult
            do {
                let (context, registered) = try initial ?? redmineLocalOrRegisteredContext(id)
                guard context.creationId == status.creationID, context.site.redmineTrial == nil else { throw CreationMismatch() }
                try context.requireRedmineRegistered()
                try requireNoRedmineRestore(context)
                let journal = try RedmineContext.readLocalJournal(context.files)
                try journal.verifyLocalWorkspace(context)
                guard journal.sharedRoot == context.settings.sharedRoot,
                      journal.stage == .complete, journal.dataIdentity == (try FolderIdentity(context.files.data)),
                      try hasRedmineMarker(context.app, journal: journal),
                      try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
                if registered { try journal.verify(context) }
                let scope = try requireRedmineMaintenanceAccess(id, forQuitSave: quitting)
                if automatic, scope != .full {
                    if attempt != nil { throw LocalWebError(StoredMessage("redmine.scope-unsupported")) }
                    throw RedmineAutomaticSaveSkipped()
                }
                if scheduled != nil { redmineScheduleLog.info("Starting periodic save for \(id, privacy: .public)") }
                if let expectedCreationID {
                    guard registered, context.creationId == expectedCreationID else { throw CreationMismatch() }
                    let runtime = try redmineRuntimeForDashboard(id: id)
                    guard runtime.components?.apache.state == .stopped, runtime.components?.puma.state == .stopped,
                          !runtime.closureUnverified, runtime.scopeOperationState == nil else {
                        throw LocalWebError(StoredMessage("redmine.handoff-web-not-stopped"))
                    }
                }
                let store = RedmineGenerationStore(context: context)
                try store.prepareLocal()
                run.stage = .capture
                // An interval save can still be skipped without consuming an attempt.
                let periodic = scheduled.map { (fullGeneration: $0.fullGeneration, intervalRun: $0.ticket == nil ? run : nil) }
                if periodic?.intervalRun == nil { run.checkpoint() }
                let history = try store.saveHistory(journal)
                let work = try redmineWorkDirectory(context)
                defer { try? removeIfPresent(work) }
                let verification = work.appending(path: "verification")
                let previous: (record: RedmineGenerationReceipt, digest: String?)? = try history.latest.flatMap { generation in
                    guard entryIsMissing(store.pruneMarker(generation.id)) else { return nil }
                    return try verifiedRedmineSaveCandidate(generation, distribution: journal.distribution,
                        store: store, work: verification, termination: termination)
                }
                let record: RedmineGenerationReceipt
                let reused: Bool
                var captureStarted = clock.now()
                if scope == nil, let previous, status.stoppedGeneration == previous.record.generation.id,
                   !termination.requested, let fingerprint = status.stoppedFingerprint,
                   (try? stoppedRedmineFingerprint(context)) == fingerprint {
                    record = previous.record
                    reused = true
                    run.select(record, reused: reused)
                } else {
                    progress(.saving)
                    let contents = work.appending(path: "contents")
                    let staged = work.appending(path: "staged")
                    for folder in [contents, staged] { try directory(folder, privateAccess: true) }
                    let config = RedmineConfiguration(context: context, journal: journal)
                    let generation = RedmineGeneration(context, parent: history.parent, backupKind: kind)
                    let stoppedInputs = scope == nil ? try? stoppedRedmineInputs(context) : nil
                    captureStarted = clock.now()
                    let (manifest, attachmentFiles) = try captureRedmineSave(config, generation: generation, contents: contents,
                                                                           work: work, scope: scope, requireRunning: automatic,
                                                                           periodic: periodic, termination: termination)
                    if let previous, previous.digest == manifest.contentDigest {
                        record = previous.record
                        reused = true
                    } else {
                        run.stage = .local
                        run.checkpoint()
                        try encode(manifest, to: contents.appending(path: "manifest.json"))
                        let archive = store.archive(staged, generation.id)
                        try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: contents, to: archive) {
                            termination.requested
                        }
                        record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive),
                                                              sourceMac: manifest.sourceMac)
                        try directory(verification, privateAccess: true)
                        let verified = try RedmineBackupManifest.decodeVerified(record, context: context, archive: archive, work: verification) {
                            termination.requested
                        }
                        guard verified.attachmentFiles == attachmentFiles, !termination.requested else {
                            throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
                        }
                        try writeRedminePrivate(JSONEncoder().encode(record), to: store.metadata(staged, generation.id))
                        let pending = store.pending.appending(path: generation.id.uuidString)
                        guard renamex_np(staged.path, pending.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
                        reused = false
                    }
                    run.select(record, reused: reused)
                    // A stopped stamp represents what was captured, after the temporary DB
                    // has shut down. External attachment/config edits disable the shortcut.
                    status.stoppedGeneration = nil
                    status.stoppedFingerprint = nil
                    if scope == nil, let stoppedInputs, (try? stoppedRedmineInputs(context)) == stoppedInputs,
                       let fingerprint = try? stoppedRedmineFingerprint(context) {
                        status.stoppedGeneration = record.generation.id
                        status.stoppedFingerprint = fingerprint
                    }
                }
                progress(.publishing)
                let publicationError: String?
                do {
                    try publishRedmineSave(record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    publicationError = nil
                } catch {
                    run.failed(error)
                    publicationError = redacted(error.localizedDescription)
                }
                result = RedmineSaveResult(generation: record.generation, published: publicationError == nil,
                                               publicationError: publicationError, reused: reused,
                                               databaseRunning: scope != nil)
                status.lastResult = result
                if let publicationError {
                    status.lastFailureAt = clock.now()
                    status.lastFailureReason = coreText("redmine.save-publication-failed", publicationError)
                } else {
                    status.lastSuccessAt = clock.now()
                    status.lastSuccessStartedAt = captureStarted
                }
                try status.write(context)
                if publicationError == nil {
                    recordRedminePruning(status, store: store, journal: journal, confirmed: record.generation.id,
                                          termination: termination)
                }
            } catch let skipped as RedmineAutomaticSaveSkipped where attempt == nil {
                outcome = nil
                throw skipped
            } catch {
                let error = error is RedmineAutomaticSaveSkipped ? LocalWebError(StoredMessage("redmine.scope-unsupported")) : error
                run.failed(error)
                status.lastResult = nil
                status.lastFailureAt = clock.now()
                status.lastFailureReason = redacted(error.localizedDescription)
                try? status.write(context)
                attempt?.finish(success: false, now: clock.now())
                try attempt?.write(context)
                throw error
            }
            attempt?.finish(success: result.publicationError == nil, now: clock.now())
            try attempt?.write(context)
            outcome = result.published ? .success : run.stage == .publication ? .savedNotPublished : .failed
            return result
        }
    }

    private func recordRedminePruning(_ saved: RedmineSaveStatus, store: RedmineGenerationStore,
                                      journal: RedmineJournal, confirmed: UUID,
                                      termination: RedmineTermination) {
        var status = saved
        var keep = RedmineBackupSchedule().keep
        do {
            keep = try redmineBackupKeep(creationID: store.context.creationId)
            status.pruning = try store.pruneShared(keeping: keep, confirmed: confirmed, restored: journal.restoredGeneration,
                                                   sharedIdentity: journal.sharedIdentity,
                                                   cancelled: { termination.requested })
        } catch {
            status.pruning = RedminePruningReport(date: Date(), limit: keep, issues: [redacted(error.localizedDescription)])
        }
        do { try status.write(store.context) }
        catch {
            Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                .error("Could not write Redmine pruning results: \(error.localizedDescription, privacy: .private)")
        }
    }

    private func captureRedmineSave(_ config: RedmineConfiguration, generation: RedmineGeneration, contents: URL,
                                    work: URL, scope: RedmineScope?, requireRunning: Bool,
                                    periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)?,
                                    termination: RedmineTermination) throws
        -> (RedmineBackupManifest, Set<String>) {
        #if DEBUG
        if let redmineSaveCapture {
            periodic?.intervalRun?.checkpoint()
            return try redmineSaveCapture(config, generation, contents, work, scope)
        }
        #endif
        return try withRedmineBackupWindow(config, termination: termination, requireRunning: requireRunning, scope: scope,
                                           periodic: periodic) {
            try withRedmineReadLock(config, termination: termination) {
                try captureRedmineBackup(config, generation: generation, into: contents, work: work, termination: termination)
            }
        }
    }

    private func stoppedRedmineInputs(_ context: RedmineContext) throws -> String {
        try RedmineStoppedFingerprint.attachments(context) + ":" + RedmineStoppedFingerprint.settings(context)
    }

    private func stoppedRedmineFingerprint(_ context: RedmineContext) throws -> String {
        guard entryIsMissing(context.temporaryBackupDB), try redmineOwnedProcess("mariadb", files: context.files) == nil,
              entryIsMissing(context.files.pid("mariadb")) else { throw CreationMismatch() }
        try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
        // A fingerprint saved by an older build did not attest to the object check.
        return try "objects-checked:" + RedmineStoppedFingerprint.collect(context)
    }

    private func verifiedRedmineSaveCandidate(_ generation: RedmineGeneration, distribution: RedmineDistribution?,
                                              store: RedmineGenerationStore,
                                              work: URL, termination: RedmineTermination) throws
        -> (record: RedmineGenerationReceipt, digest: String?)? {
        defer { try? removeIfPresent(work) }
        do {
            guard let source = try store.reusableLocalArchive(generation.id) else { return nil }
            try directory(work, privateAccess: true)
            let archive = store.archive(source.folder, generation.id)
            let verified = try RedmineBackupManifest.decodeVerified(source.record, context: store.context, archive: archive, work: work) {
                termination.requested
            }
            guard verified.manifest.distribution == distribution else { return nil }
            return (source.record, verified.manifest.contentDigest)
        } catch {
            if termination.requested { throw error }
            return nil
        }
    }

    private func publishRedmineSave(_ record: RedmineGenerationReceipt, store: RedmineGenerationStore,
                                    sharedIdentity: FolderIdentity, termination: RedmineTermination, run: RedmineRunRecorder) throws {
        // A later save can follow an unpublished parent from an outage. Publish that
        // local chain in order so a second Mac sees the same ancestry.
        var chain = [record]
        var seen: Set<UUID> = [record.generation.id]
        while let parent = chain.last?.generation.parent,
              let local = try store.reusableLocalArchive(parent), local.folder.deletingLastPathComponent().path == store.pending.path {
            guard seen.insert(parent).inserted else { throw CreationMismatch() }
            chain.append(local.record)
        }
        for item in chain.reversed() {
            do { try store.publish(item, sharedIdentity: sharedIdentity, run: run) { termination.requested } }
            catch {
                run.failed(error)
                throw error
            }
        }
    }

    public func publishRedmine(id: String, generation: UUID? = nil) throws -> [RedmineSaveResult] {
        return try withRedmineSaveLock(id) {
            let termination = RedmineTermination()
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            let journal = try requireInstalledRedmine(context)
            let run = RedmineRunRecorder(context, trigger: .publish, generation: generation)
            run.checkpoint()
            var succeeded = false
            defer { run.checkpoint(succeeded ? .success : termination.requested ? .interrupted : .failed) }
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let pending = try store.localRecords(in: store.pending, pending: true)
            let selected = pending.filter { generation == nil || $0.generation.id == generation }
            if let generation, selected.isEmpty {
                if let local = try store.localArchive(generation) {
                    run.select(local.record, reused: true)
                    try publishRedmineSave(local.record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    succeeded = true
                    return [RedmineSaveResult(generation: local.record.generation, published: true, publicationError: nil)]
                }
                if try store.localRecords(in: store.receipts, pending: false).contains(where: { $0.generation.id == generation }) {
                    try store.requireUnprunedSharedArchive(generation)
                    let record = try store.read(store.shared, generation)
                    run.select(record, reused: true)
                    try record.archive.verify(store.archive(store.shared, generation))
                    run.confirmed(generation, rechecked: true)
                    succeeded = true
                    return [RedmineSaveResult(generation: record.generation, published: true, publicationError: nil)]
                }
                throw LocalWebError(StoredMessage("redmine.pending-generation-not-found"))
            }
            let results = try selected.map { record in
                run.select(record, reused: true)
                try publishRedmineSave(record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                return RedmineSaveResult(generation: record.generation, published: true, publicationError: nil)
            }
            if let confirmed = results.last?.generation.id {
                let status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
                recordRedminePruning(status, store: store, journal: journal, confirmed: confirmed, termination: termination)
            }
            succeeded = true
            return results
        }
    }

    func withRedmineBackupWindow<T>(_ config: RedmineConfiguration, termination: RedmineTermination, requireRunning: Bool = false,
                                    scope: RedmineScope? = nil, periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)? = nil,
                                    body: () throws -> T) throws -> T {
        let context = config.context
        // DB-only supervisors have no Puma to pause. Their verified MariaDB
        // instance is locked and dumped in place, then released by quit.
        if scope == .db { return try body() }
        if try agentLoaded(context) || !supervisorProcesses(context).isEmpty {
            let started = ContinuousClock.now
            defer {
                let elapsed = started.duration(to: .now)
                Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                    .info("Redmine Web backup window: \(elapsed.description, privacy: .public)")
            }
            let request = UUID().uuidString
            let result = Result {
                try withLocalLock(at: context.backupLock, wait: false) {
                    try removeIfPresent(context.backupReady)
                    try removeIfPresent(context.backupResumeFailure)
                    if let periodic, redmineBackupFullGeneration(context) != periodic.fullGeneration {
                        throw RedmineAutomaticSaveSkipped()
                    }
                    try writeRedminePrivate(Data(request.utf8), to: context.backupRequest)
                    defer { try? removeIfPresent(context.backupRequest) }
                    periodic?.intervalRun?.checkpoint()
                    let ready = eventually(seconds: 32) {
                        termination.requested || (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request
                    }
                    guard ready, !termination.requested else {
                        throw LocalWebError(StoredMessage("redmine.backup-maintenance-unavailable"))
                    }
                    return try body()
                }
            }
            if case .failure(let skipped as RedmineAutomaticSaveSkipped) = result { throw skipped }
            return try result.finishing { try waitForRedmine(context, journal: config.journal, backupRequest: request) }
        }
        guard !requireRunning else { throw LocalWebError(StoredMessage("redmine.backup-maintenance-unavailable")) }
        return try withLocalLock(at: context.supervisorLock, wait: false) {
            try context.prepareRuntime()
            try cleanRedmineChildren(context)
            // The service record is written before MariaDB is released by the spawn
            // gate. Leave an intent that status or the next service operation can recover.
            try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            let result = Result {
                try startRedmineDB(config, termination: termination)
                return try body()
            }
            return try result.finishing { try cleanRedmineChildren(context) }
        }
    }
}

// The supervisor ignores stale requests as soon as the saving process releases
// its lease. This also resumes Puma after an abrupt exit of the saving process.
func redmineBackupRequest(_ context: RedmineContext,
                          read: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }) throws -> String? {
    guard try databaseOperationIsActive(context.backupLock) else { return nil }
    guard !entryIsMissing(context.backupRequest) else { return nil }
    let request: String
    do {
        request = try read(context.backupRequest)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile && entryIsMissing(context.backupRequest) {
        // The saver can remove the request after the existence check.
        return nil
    }
    guard UUID(uuidString: request) != nil else { throw CreationMismatch() }
    return request
}

// Keep a separate socket session open while taking the dump and attachment
// snapshot. EOF releases the dedicated server's read lock even if save is killed.
func withRedmineReadLock<T>(_ config: RedmineConfiguration, termination: RedmineTermination,
                                    body: () throws -> T) throws -> T {
    let context = config.context
    let ownership = RedmineDatabase(configuration: config).ownershipCheck()
    guard ownership.ownsSchema() else { throw ownership.failure(at: "withRedmineReadLock") }
    let client = Process()
    client.executableURL = context.settings.client
    client.arguments = ["--no-defaults", "--protocol=socket", "--socket=\(context.databaseSocket.path)",
                        "--user=\(NSUserName())", "--connect-timeout=1", "--batch", "--skip-column-names",
                        "--unbuffered", "--skip-reconnect"]
    client.environment = config.environment
    let lock = try MariaDBReadLock(client: client, cancelled: { termination.requested })
    let started = ContinuousClock.now
    defer {
        lock.release()
        let elapsed = started.duration(to: .now)
        Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
            .info("Redmine database read lock: \(elapsed.description, privacy: .public)")
    }
    let value = try body()
    try lock.verify()
    return value
}

private func captureRedmineBackup(_ config: RedmineConfiguration, generation: RedmineGeneration,
                                   into contents: URL, work: URL, termination: RedmineTermination) throws -> (RedmineBackupManifest, Set<String>) {
    let context = config.context
    let db = RedmineDatabase(configuration: config)
    guard db.ownsSchema() else { throw CreationMismatch() }
    let database = context.database
    let objects = db.query("""
        SELECT
          (SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = '\(database)');
        """)
    try requireSupportedRedmineBackupObjects(objects)
    let schema = db.query("""
        SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME, VERSION()
        FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(context.database)';
        """)
    let attributes = schema.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let bundler = BinaryVersion.read(config.software.ruby, arguments: [config.software.bundle.path, "--version"],
                                     pattern: #"^(?:Bundler version )?([0-9]+(?:\.[0-9]+){2}(?:[-+][a-zA-Z0-9.-]+)?)\s*\z"#)
    guard schema.ok, attributes.count == 3, case let .installed(bundleVersion) = bundler,
          case let .installed(rubyVersion) = config.software.version("ruby"),
          let mariaVersion = attributes[2].components(separatedBy: "-").first else {
        throw LocalWebError(StoredMessage("redmine.backup-versions-unavailable"))
    }
    let runtime = try redmineRuntimeConfiguration(config, termination: termination)
    let sql = work.appending(path: "dump.sql")
    let dump = command(context.settings.maria.appending(path: "bin/mariadb-dump"),
                       ["--no-defaults", "--protocol=socket", "--socket=\(context.databaseSocket.path)", "--user=\(NSUserName())",
                        "--single-transaction", "--quick", "--skip-triggers", "--hex-blob",
                        "--skip-add-locks", "--skip-lock-tables", "--no-tablespaces",
                        "--ignore-table=\(context.database)._localweb_install", context.database],
                       environment: config.environment, timeout: 3600, outputFile: sql, captureErrors: false,
                       cancelled: { termination.requested })
    guard dump.ok else { throw LocalWebError(StoredMessage("redmine.database-dump-failed")) }
    _ = try RedmineArchive.regularSize(sql)
    try checkDumpTrailer(sql)
    let gzip = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path], timeout: 3600,
                       outputFile: contents.appending(path: "db.sql.gz"), captureErrors: false, cancelled: { termination.requested })
    guard gzip.ok else { throw LocalWebError(StoredMessage("redmine.database-compression-failed")) }
    try requireRedminePrivate(context.attachments, mode: 0o700, type: S_IFDIR)
    let attachmentFiles = try RedmineArchive.attachmentFiles(in: context.attachments)
    try RedmineArchive.pack(["."], in: context.attachments, to: contents.appending(path: "files.tar.gz")) {
        termination.requested
    }
    let counts = try redmineCounts(db)
    try verifyRedmineAttachments(db, attachments: context.attachments, work: work, expected: counts["attachments"])
    try directory(contents.appending(path: "config"), privateAccess: true)
    try encode(runtime.options, to: contents.appending(path: RedmineBackupManifest.configuration))
    var files: [String: RedminePayload] = [:]
    for member in RedmineBackupManifest.members { files[member] = try RedminePayload(contents.appending(path: member)) }
    guard let distribution = config.journal.distribution else { throw CreationMismatch() }
    let versions = RedmineBackupManifest.Versions(redmine: distribution.version, ruby: rubyVersion, mariaDB: mariaVersion,
                                                  bundler: bundleVersion, application: LocalStack.version)
    let sourceRoot = context.label.components(separatedBy: ".").dropLast().last ?? ""
    var manifest = RedmineBackupManifest(generation: generation, versions: versions, charset: attributes[0], collation: attributes[1],
                                 plugins: runtime.plugins, locale: config.journal.locale, sourceRoot: sourceRoot,
                                 sourceMac: Host.current().localizedName ?? "Mac",
                                 requiresDatabaseCipherKey: runtime.requiresKey || config.journal.requiresDatabaseCipherKey == true,
                                 files: files, counts: counts, distributionSHA256: distribution.sha256)
    manifest.contentDigest = try manifest.digest(sql: sql, attachments: context.attachments, paths: attachmentFiles,
                                                 options: runtime.options, cancelled: { termination.requested })
    return (manifest, attachmentFiles)
}

func requireSupportedRedmineBackupObjects(_ result: CommandResult) throws {
    let fields = result.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let counts = fields.compactMap(UInt64.init)
    guard result.ok, fields.count == 4, counts.count == 4 else {
        throw LocalWebError(StoredMessage("redmine.backup-object-counts-unavailable"))
    }
    guard counts.allSatisfy({ $0 == 0 }) else {
        throw LocalWebError(.localized("redmine.backup-unsupported-objects", counts.map { .text(String($0)) }))
    }
}

struct RedmineRuntimeConfiguration: Decodable {
    let options: RedmineBackupOptions
    let plugins: [String: String]
    let requiresKey: Bool
}

func redmineRuntimeConfiguration(_ config: RedmineConfiguration, termination: RedmineTermination) throws -> RedmineRuntimeConfiguration {
    let result = redmineRailsCommand(["runner", """
        options = %w(sudo_mode common_mark_enable_hardbreaks).to_h { |key| [key, Redmine::Configuration[key]] }
        abort if File.realpath(Attachment.storage_path) != File.realpath(ENV.fetch('LOCALREDMINE_REDMINE_ATTACHMENTS'))
        puts 'LOCALREDMINE_BACKUP=' + JSON.generate({
          options: {production: options}, plugins: Redmine::Plugin.all.to_h { |plugin| [plugin.id.to_s, plugin.version.to_s] },
          requiresKey: !Redmine::Configuration['database_cipher_key'].to_s.empty?
        })
        """], config: config, termination: termination)
    let prefix = "LOCALREDMINE_BACKUP="
    guard result.ok, let line = result.text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix) }) else {
        throw LocalWebError(StoredMessage("redmine.backup-configuration-unavailable"))
    }
    let runtime = try JSONDecoder().decode(RedmineRuntimeConfiguration.self, from: Data(line.dropFirst(prefix.count).utf8))
    try runtime.options.verify()
    return runtime
}

func redmineRailsCommand(_ arguments: [String], config: RedmineConfiguration, termination: RedmineTermination) -> CommandResult {
    var environment = config.environment
    environment["BUNDLE_FROZEN"] = "true"
    let tool = arguments.first == "runner" ? "rails" : "rake"
    return command(config.software.ruby, [config.software.bundle.path, "exec", tool] + arguments,
                   environment: environment, timeout: 180, captureErrors: false, workingDirectory: config.context.app,
                   cancelled: { termination.requested })
}

func redmineCounts(_ db: RedmineDatabase) throws -> [String: UInt64] {
    let tables = RedmineBackupManifest.tables
    let columns = tables.map { "(SELECT COUNT(*) FROM `\(db.context.database)`.`\($0)`)" }.joined(separator: ", ")
    let results = db.query("SELECT \(columns);", timeout: 45)
    let columnsRead = results.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let counts = columnsRead.compactMap(UInt64.init)
    guard results.ok, counts.count == tables.count else { throw LocalWebError(StoredMessage("redmine.record-counts-unavailable")) }
    return Dictionary(uniqueKeysWithValues: zip(tables, counts))
}

func verifyRedmineAttachments(_ db: RedmineDatabase, attachments: URL, work: URL, expected: UInt64?,
                               trace: RestoreTrace? = nil) throws {
    trace?.update(.verifyFiles)
    let rows = work.appending(path: "attachment-index")
    defer { try? removeIfPresent(rows) }
    let result = db.query("""
        SELECT HEX(CONCAT_WS('/', NULLIF(disk_directory,''),disk_filename)), filesize, digest
        FROM `\(db.context.database)`.attachments;
        """, timeout: 60, outputFile: rows)
    guard result.ok else { throw LocalWebError(StoredMessage("redmine.attachment-references-unavailable")) }
    _ = try RedmineArchive.regularSize(rows, limit: 64 * 1024 * 1024)
    let data = try String(contentsOf: rows, encoding: .utf8)
    let lines = data.split(whereSeparator: \.isNewline)
    guard UInt64(lines.count) == expected else { throw LocalWebError(StoredMessage("redmine.attachment-count-changed")) }
    var checked: [String: RedminePayload] = [:]
    trace?.amount(0, of: UInt64(lines.count), unit: .items)
    for (index, line) in lines.enumerated() {
        let fields = line.components(separatedBy: "\t")
        guard fields.count == 3, let size = UInt64(fields[1]), fields[0].utf8.count.isMultiple(of: 2) else {
            throw LocalWebError(StoredMessage("redmine.invalid-attachment-reference"))
        }
        var bytes = [UInt8]()
        var cursor = fields[0].startIndex
        while cursor < fields[0].endIndex {
            let end = fields[0].index(cursor, offsetBy: 2)
            guard let byte = UInt8(fields[0][cursor..<end], radix: 16) else { throw CreationMismatch() }
            bytes.append(byte)
            cursor = end
        }
        guard let name = String(bytes: bytes, encoding: .utf8), try RedmineArchive.memberPath(name, directory: false) == name else {
            throw CreationMismatch()
        }
        let target = attachments.appending(path: name)
        var parent = target.deletingLastPathComponent()
        while parent.path != attachments.path {
            try requireRealDirectory(parent)
            parent.deleteLastPathComponent()
        }
        let digest = try checked[name] ?? RedminePayload(target)
        checked[name] = digest
        guard digest.size == size, digest.sha256 == fields[2].lowercased()
            || (matches(fields[2], #"^[a-fA-F0-9]{32}\z"#)
                && systemCommand("/sbin/md5", ["-q", target.path], timeout: 60) == fields[2].lowercased()) else {
            throw LocalWebError(StoredMessage("redmine.attachment-content-mismatch"))
        }
        trace?.amount(UInt64(index + 1), of: UInt64(lines.count), unit: .items)
    }
}
