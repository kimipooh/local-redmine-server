import Darwin
import Foundation
import OSLog

struct RedmineAutomaticSaveSkipped: Error {}

// Only saves use this namespace. The site lease and root lock cover the
// sweep, creation and normal cleanup, including stops during verification.
private struct RedmineSaveWork: Codable {
    static let prefix = ".work-save-"
    static let marker = ".save.json"
    let id: UUID
    let creationID: UUID
    let folder: FolderIdentity

    static func create(_ context: RedmineContext, id: UUID) throws -> (URL, FolderIdentity) {
        let work = context.files.root.appending(path: prefix + id.uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        let record = Self(id: id, creationID: context.creationId, folder: try FolderIdentity(work))
        try writeRedminePrivate(JSONEncoder().encode(record), to: work.appending(path: marker))
        return (work, record.folder)
    }

    static func remove(_ work: URL, context: RedmineContext, id: UUID, expected: FolderIdentity? = nil) throws {
        var info = stat()
        guard lstat(work.path, &info) == 0, info.st_uid == geteuid(),
              info.st_mode == (S_IFDIR | 0o700) else { throw CreationMismatch() }
        let folder = try FolderIdentity(work)
        if let expected, folder != expected { throw CreationMismatch() }
        let fd = open(work.appending(path: marker).path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { throw CreationMismatch() }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode == (S_IFREG | 0o600),
              info.st_nlink == 1, (1...4096).contains(info.st_size),
              let data = try file.read(upToCount: 4096), data.count == info.st_size else { throw CreationMismatch() }
        let record = try JSONDecoder().decode(Self.self, from: data)
        guard record.id == id, record.creationID == context.creationId, record.folder.volumeUUID != nil,
              record.folder == folder, try FolderIdentity(work) == folder else { throw CreationMismatch() }
        try fs.removeItem(at: work)
    }

    static func sweep(_ context: RedmineContext, run: RedmineRunRecorder) {
        do {
            let root = context.files.root
            for name in try fs.contentsOfDirectory(atPath: root.path) where name.hasPrefix(prefix) {
                guard let id = UUID(uuidString: String(name.dropFirst(prefix.count))),
                      name == prefix + id.uuidString, id != run.id else { continue }
                do {
                    try remove(root.appending(path: name), context: context, id: id)
                    run.event(.staleCleanup)
                } catch { run.event(.staleCleanupFailed) }
            }
        } catch { run.event(.staleCleanupFailed) }
    }
}

#if DEBUG
enum RedmineBackupProbe {
    @TaskLocal static var capture: (@Sendable (RedmineConfiguration, URL, URL, RedmineTermination) throws -> RedmineCapture)?
    @TaskLocal static var response: (@Sendable () -> Bool)?
}
#endif

// Constructed only inside withRedmineSaveLock, after the run directory
// has been revalidated under the root lock.
struct RedmineSaveLease {
    let run: FolderIdentity
    fileprivate init(_ run: FolderIdentity) { self.run = run }
}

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

    public func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil,
                            cancellation: RedmineSaveCancellation? = nil,
                            reporter: RedmineRestoreReporter? = nil) throws -> RedmineSaveResult {
        try saveRedmine(id: id, handoffFrom: expectedCreationID, quitting: false, cancellation: cancellation, reporter: reporter)
    }

    // Lock-free observation for the dashboard. A stale marker alone is
    // insufficient: the live lease and both UUIDs must agree.
    package func redmineBackupPaused(id: String, creationID: UUID) -> Bool {
        guard let context = try? redmineShutdownContext(id), context.creationId == creationID,
              let request = try? redmineBackupRequest(context) else { return false }
        return (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request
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
    private func withRedmineSaveLock<T>(_ id: String, deadline: ContinuousClock.Instant? = nil,
                                        cancellation: RedmineSaveCancellation?, trace: RestoreTrace?,
                                        body: (RedmineSaveLease) throws -> T) throws -> T {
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
        var waited = false
        func waiting(_ detail: RestoreDetail) {
            waited = true
            trace?.update(detail)
        }
        return try withLocalLock(at: run.appending(path: ".save.lock"), deadline: deadline,
                                 cancellation: cancellation, waiting: { waiting(.waitSave) }) {
            try locked(deadline: deadline, cancellation: cancellation, waiting: { waiting(.waitRoot) }) {
                if waited { trace?.update(nil) }
                guard try FolderIdentity(run) == identity else { throw CreationMismatch() }
                return try body(RedmineSaveLease(identity))
            }
        }
    }

    package func saveRedminePeriodically(id: String, creationID: UUID, lastSuccess: Date?, fullGeneration: UUID,
                                          ticket: RedmineCalendarTicket? = nil, retry: Int = 0,
                                          clock: RedmineScheduleClock = .init(), started: TimeInterval = 0,
                                          cancellation: RedmineSaveCancellation? = nil,
                                          reporter: RedmineRestoreReporter? = nil) throws -> RedmineSaveResult? {
        do {
            return try saveRedmine(id: id, quitting: false, scheduled: (creationID, lastSuccess, fullGeneration, ticket),
                                   clock: clock, started: started, retry: retry, cancellation: cancellation, reporter: reporter)
        } catch is LocalLockTimeout {
            redmineScheduleLog.notice("Deferred periodic save for \(id, privacy: .public): save or root lock busy")
            return nil
        } catch is RedmineAutomaticSaveSkipped {
            return nil
        }
    }

    func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil, quitting: Bool,
                     quitRequestedAt: Date? = nil,
                     scheduled: (creationID: UUID, lastSuccess: Date?, fullGeneration: UUID, ticket: RedmineCalendarTicket?)? = nil,
                     clock: RedmineScheduleClock = .init(), started: TimeInterval = 0, retry: Int = 0,
                     cancellation: RedmineSaveCancellation? = nil, reporter: RedmineRestoreReporter? = nil,
                     progress: (RedmineSaveProgress) -> Void = { _ in }) throws -> RedmineSaveResult {
        if scheduled?.ticket == nil { progress(.checking) }
        let automatic = quitting || scheduled != nil
        let deadline: ContinuousClock.Instant? = scheduled == nil ? nil : .now
        let waiting = clock.elapsed()
        return try RestoreTrace.saving(reporter) { trace in
            try withRedmineSaveLock(id, deadline: deadline, cancellation: cancellation, trace: trace) { lease in
                try saveLocked(trace, lease: lease)
            }
        }

        func saveLocked(_ trace: RestoreTrace?, lease: RedmineSaveLease) throws -> RedmineSaveResult {
            let termination = RedmineTermination(cancellation: cancellation)
            let waited = max(0, clock.elapsed() - waiting)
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
            let kind: RedmineBackupKind = scheduled != nil ? .periodic : quitting ? .quit : expectedCreationID != nil ? .handoff : .manual
            let run = RedmineRunRecorder(context, trigger: .init(kind), clock: clock,
                                         ticket: scheduled?.ticket, retry: retry)
            if let expectedCreationID, expectedCreationID != context.creationId { throw CreationMismatch() }
            if scheduled == nil || scheduled?.creationID == context.creationId {
                try termination.checkSave()
                try context.requireRedmineRegistered()
                try requireNoRedmineRestore(context)
                if quitting {
                    // Quit handles stale records in the release pass, after saving
                    // all running sites. A waiting agent has not started children.
                    let parents = try supervisorProcesses(context)
                    if parents.allSatisfy({ $0 == context.waitingAgent }),
                       RedmineService.allCases.allSatisfy({ redmineChildIsStopped($0, context: context) }) {
                        throw RedmineAutomaticSaveSkipped()
                    }
                } else {
                    try recoverStoppedRedmineForMaintenance(context, lease: lease)
                }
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
                    state.begin(ticket, now: now, runID: run.id)
                    try state.write(context)
                    attempt = state
                }
            }
            if quitting, try confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: true) != .full {
                throw RedmineAutomaticSaveSkipped()
            }
            run.trace = trace
            run.event(.lockWait, elapsed: waited)
            if quitting { run.event(.quitRequested, quitRequestedAt: quitRequestedAt) }
            run.event(.begin)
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
                try termination.checkSave()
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
                RedmineSaveWork.sweep(context, run: run)
                let scope = try requireRedmineMaintenanceAccess(id, forQuitSave: quitting)
                run.event(scope == .full ? .full : scope == .db ? .db : .stopped)
                if automatic, scope != .full {
                    if attempt != nil { throw LocalWebError(StoredMessage("redmine.scope-unsupported")) }
                    throw RedmineAutomaticSaveSkipped()
                }
                if scheduled != nil { redmineScheduleLog.notice("Starting periodic save for \(id, privacy: .public)") }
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
                trace?.saving(.saveCheck, running: scope == .full)
                let history = try store.saveHistory(journal)
                let (work, workIdentity) = try RedmineSaveWork.create(context, id: run.id)
                var published = false
                defer {
                    if !published { trace?.preserveFailureLocation() }
                    trace?.saving(.cleanUp)
                    do {
                        try RedmineSaveWork.remove(work, context: context, id: run.id, expected: workIdentity)
                        run.event(.cleanup)
                    } catch {
                        run.cleanupFailed(error)
                        status.cleanupCause = run.cleanupCause
                        try? status.write(context)
                    }
                }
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
                    if scope != .full { trace?.saving(.saveDatabase) }
                    let contents = work.appending(path: "contents")
                    let staged = work.appending(path: "staged")
                    for folder in [contents, staged] { try directory(folder, privateAccess: true) }
                    let config = RedmineConfiguration(context: context, journal: journal)
                    let generation = RedmineGeneration(context, parent: history.parent, backupKind: kind)
                    let stoppedInputs = scope == nil ? try? stoppedRedmineInputs(context) : nil
                    captureStarted = clock.now()
                    let (manifest, attachmentFiles) = try captureRedmineSave(config, generation: generation, contents: contents,
                                                                           work: work, scope: scope, requireRunning: automatic,
                                                                           periodic: periodic, run: run, termination: termination, lease: lease)
                    try termination.checkSave()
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
                        record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive, cancelled: { termination.requested }),
                                                              sourceMac: manifest.sourceMac)
                        try directory(verification, privateAccess: true)
                        trace?.saving(.verifySave)
                        run.event(.verification)
                        let verified = try RedmineBackupManifest.decodeVerified(record, context: context, archive: archive, work: verification, trace: trace) {
                            termination.requested
                        }
                        try termination.checkSave()
                        guard verified.attachmentFiles == attachmentFiles else {
                            throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
                        }
                        try writeRedminePrivate(JSONEncoder().encode(record), to: store.metadata(staged, generation.id))
                        let pending = store.pending.appending(path: generation.id.uuidString)
                        guard renamex_np(staged.path, pending.path, UInt32(RENAME_EXCL)) == 0 else { throw RedmineBackupCause.io(errno) }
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
                trace?.saving(.publishSave)
                progress(.publishing)
                let publicationError: String?
                do {
                    try termination.checkSave()
                    try publishRedmineSave(record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    publicationError = nil
                    published = true
                } catch {
                    let error = termination.saveError(error)
                    run.failed(error)
                    publicationError = redacted(error.localizedDescription)
                }
                result = RedmineSaveResult(generation: record.generation, published: publicationError == nil,
                                               publicationError: publicationError, reused: reused,
                                               databaseRunning: scope != nil, recovery: run.recovery,
                                               recoveryCause: run.recoveryCause, causeCode: run.causeCode,
                                               cleanupCause: run.cleanupCause)
                status.recordDiagnostics(run)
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
                                          termination: termination, trace: trace)
                }
            } catch let skipped as RedmineAutomaticSaveSkipped where attempt == nil {
                outcome = nil
                throw skipped
            } catch {
                let error = error is RedmineAutomaticSaveSkipped ? LocalWebError(StoredMessage("redmine.scope-unsupported")) : termination.saveError(error)
                run.failed(error)
                status.recordDiagnostics(run)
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
                                      termination: RedmineTermination, trace: RestoreTrace?) {
        var status = saved
        var keep = RedmineBackupSchedule().keep
        do {
            keep = try redmineBackupKeep(creationID: store.context.creationId)
            status.pruning = try store.pruneShared(keeping: keep, confirmed: confirmed, restored: journal.restoredGeneration,
                                                   sharedIdentity: journal.sharedIdentity, trace: trace,
                                                   cancelled: { termination.requested })
        } catch {
            status.pruning = RedminePruningReport(date: Date(), limit: keep, issues: [redacted(error.localizedDescription)])
        }
        do { try status.write(store.context) }
        catch {
            Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                .error("Could not write Redmine pruning results")
        }
    }

    private func captureRedmineSave(_ config: RedmineConfiguration, generation: RedmineGeneration, contents: URL,
                                    work: URL, scope: RedmineScope?, requireRunning: Bool,
                                    periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)?,
                                    run: RedmineRunRecorder, termination: RedmineTermination, lease: RedmineSaveLease) throws
        -> (RedmineBackupManifest, Set<String>) {
        #if DEBUG
        if let redmineSaveCapture {
            periodic?.intervalRun?.checkpoint()
            return try redmineSaveCapture(config, generation, contents, work, scope)
        }
        #endif
        let snapshot: RedmineCapture = try withRedmineBackupWindow(config, termination: termination, requireRunning: requireRunning,
                                                    scope: scope, periodic: periodic, run: run, lease: lease) {
            #if DEBUG
            if let capture = RedmineBackupProbe.capture { return try capture(config, contents, work, termination) }
            #endif
            return try withRedmineReadLock(config, termination: termination) {
                try captureRedmineBackup(config, into: contents, work: work, termination: termination, run: run)
            }
        }
        try termination.checkSave()
        run.trace?.saving(.createSave)
        run.event(.archive)
        return try snapshot.finish(config, generation: generation, contents: contents, termination: termination, trace: run.trace)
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
            if termination.requested || RedmineBackupCause.classify(error).interruptedSave { throw error }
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
            try store.publish(item, sharedIdentity: sharedIdentity, run: run) { termination.requested }
        }
    }

    public func publishRedmine(id: String, generation: UUID? = nil,
                               cancellation: RedmineSaveCancellation? = nil, reporter: RedmineRestoreReporter? = nil) throws -> [RedmineSaveResult] {
        return try RestoreTrace.saving(reporter, publishing: true) { trace in
            try withRedmineSaveLock(id, cancellation: cancellation, trace: trace) { _ in try publishLocked(trace) }
        }

        func publishLocked(_ trace: RestoreTrace?) throws -> [RedmineSaveResult] {
            let termination = RedmineTermination(cancellation: cancellation)
            try termination.checkSave()
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            let journal = try requireInstalledRedmine(context)
            let run = RedmineRunRecorder(context, trigger: .publish, generation: generation)
            run.trace = trace
            run.event(.begin)
            run.checkpoint()
            do {
                let results = try publishPending(context, journal: journal, termination: termination, run: run, trace: trace)
                run.checkpoint(.success)
                return results
            } catch {
                run.failed(error)
                run.checkpoint(termination.requested ? .interrupted : .failed)
                throw error
            }
        }

        func publishPending(_ context: RedmineContext, journal: RedmineJournal, termination: RedmineTermination,
                            run: RedmineRunRecorder, trace: RestoreTrace?) throws -> [RedmineSaveResult] {
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let pending = try store.localRecords(in: store.pending, pending: true)
            trace?.saving(.publishSave)
            let selected = pending.filter { generation == nil || $0.generation.id == generation }
            if let generation, selected.isEmpty {
                if let local = try store.localArchive(generation) {
                    run.select(local.record, reused: true)
                    try publishRedmineSave(local.record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    return [RedmineSaveResult(generation: local.record.generation, published: true, publicationError: nil)]
                }
                if let record = try store.localRecords(in: store.receipts, pending: false).first(where: { $0.generation.id == generation }) {
                    run.select(record, reused: true)
                    try store.recheckPublication(record, sharedIdentity: journal.sharedIdentity, trace: trace) { termination.requested }
                    try termination.checkSave()
                    run.confirmed(generation, rechecked: true)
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
                recordRedminePruning(status, store: store, journal: journal, confirmed: confirmed, termination: termination, trace: trace)
            }
            return results
        }
    }

    func withRedmineBackupWindow<T>(_ config: RedmineConfiguration, termination: RedmineTermination, requireRunning: Bool = false,
                                    scope: RedmineScope? = nil, periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)? = nil,
                                    run: RedmineRunRecorder? = nil, lease: RedmineSaveLease? = nil, body: () throws -> T) throws -> T {
        let context = config.context
        // DB-only supervisors have no Puma to pause. Their verified MariaDB
        // instance is locked and dumped in place, then released by quit.
        if scope == .db { return try body() }
        let supervisors = try supervisorProcesses(context)
        if try !supervisors.isEmpty || agentLoaded(context) {
            let started = ContinuousClock.now
            defer {
                let elapsed = started.duration(to: .now)
                Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                    .notice("Redmine Web backup window: \(elapsed.description, privacy: .public)")
            }
            let request = UUID().uuidString
            var confirmResume = false
            let result = Result {
                try withLocalLock(at: context.backupLock, wait: false) {
                    for marker in [context.backupReady, context.backupResumeFailure] where !entryIsMissing(marker) {
                        try requireRedminePrivate(marker, mode: 0o600, type: S_IFREG)
                        try removeIfPresent(marker)
                    }
                    func scopeGeneration() -> UUID? {
                        guard let ack = try? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck),
                              ack.site == context.site.id, ack.creationId == context.creationId else { return nil }
                        return ack.generation
                    }
                    let generation = try withLocalLock(at: context.scopeLock, deadline: .now + .seconds(2)) {
                        if let periodic, redmineBackupFullGeneration(context) != periodic.fullGeneration {
                            throw RedmineAutomaticSaveSkipped()
                        }
                        let generation = periodic?.fullGeneration ?? scopeGeneration()
                        try termination.checkSave()
                        run?.trace?.saving(.pauseRedmine)
                        run?.event(.pauseRequested)
                        try writeRedminePrivate(Data(request.utf8), to: context.backupRequest)
                        return generation
                    }
                    defer {
                        if (try? String(contentsOf: context.backupRequest, encoding: .utf8)) == request {
                            do { try removeIfPresent(context.backupRequest) }
                            catch { run?.cleanupFailed(error) }
                        }
                    }
                    // A stop may already be in flight. Keep the lease through
                    // the acknowledgement so an early HTTP 200 from the old
                    // Puma cannot be mistaken for recovery on cancellation.
                    var pauseFailure: RedmineBackupCause?
                    let ready = eventually(seconds: 32) {
                        let acknowledged = (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request
                        if let generation, let current = scopeGeneration(), current != generation {
                            pauseFailure = .stateChanged
                        } else if !supervisors.isEmpty, supervisors.allSatisfy({ serviceProcessState($0) == .stopped }) {
                            pauseFailure = (try? supervisorProcesses(context).isEmpty) == false ? .stateChanged : .supervisorGone
                        }
                        return pauseFailure != nil || acknowledged
                    }
                    if let pauseFailure {
                        // The lease belongs to the old generation. Never wait
                        // for a replacement to resume a pause it did not accept.
                        run?.event(.pauseFailed)
                        throw pauseFailure.error
                    }
                    periodic?.intervalRun?.checkpoint()
                    guard ready else {
                        // A late supervisor may still be stopping the old Puma.
                        // Its HTTP response cannot prove that this request resumed.
                        run?.event(.pauseFailed)
                        run?.recovered(RedmineBackupCause.timeout.error)
                        try termination.checkSave()
                        throw RedmineBackupCause.timeout.error
                    }
                    confirmResume = true
                    try termination.checkSave()
                    run?.event(.paused)
                    run?.trace?.saving(.saveDatabase)
                    run?.trace?.update(.paused)
                    return try body()
                }
            }
            if case .failure(let skipped as RedmineAutomaticSaveSkipped) = result { throw skipped }
            guard confirmResume else { return try result.get() }
            // Releasing the lease is the resume request. Never start a service
            // here, even if cancellation or an external stop races with capture.
            if case .failure = result { run?.trace?.preserveFailureLocation() }
            run?.trace?.saving(.resumeRedmine)
            run?.event(.resumeRequested)
            do {
                try waitForRedmine(context, journal: config.journal, backupRequest: request)
                run?.recovered()
            } catch {
                if let run { run.recovered(error) }
                else { return try result.finishing { throw error } }
            }
            return try result.get()
        }
        guard !requireRunning else { throw LocalWebError(StoredMessage("redmine.backup-maintenance-unavailable")) }
        return try withLocalLock(at: context.supervisorLock, wait: false) {
            try context.prepareRuntime()
            try cleanRedmineChildren(context, lease: lease)
            // The service record is written before MariaDB is released by the spawn
            // gate. Leave an intent that status or the next service operation can recover.
            try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            let result = Result {
                try startRedmineDB(config, termination: termination)
                return try body()
            }
            do { try cleanRedmineChildren(context, lease: lease) }
            catch {
                run?.cleanupFailed(error)
                if case .failure(let primary) = result, run != nil { throw primary }
                return try result.finishing { throw error }
            }
            return try result.get()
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
    let ownership = RedmineDatabase(configuration: config, termination: termination).ownershipCheck()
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
            .notice("Redmine database read lock: \(elapsed.description, privacy: .public)")
    }
    let value = try body()
    try lock.verify()
    return value
}

// A failed clone must never turn into a full copy under the read lock. On
// non-cloning volumes the tar itself is the immutable snapshot.
struct RedmineAttachmentSnapshot {
    let root: URL
    let paths: Set<String>
    let packed: Bool

    static func capture(_ source: URL, work: URL, archive: URL, termination: RedmineTermination,
                        clone: (URL, URL) -> Bool = {
                            clonefile($0.path, $1.path, UInt32(CLONE_NOFOLLOW)) == 0
                        }) throws -> Self {
        try requireRedminePrivate(source, mode: 0o700, type: S_IFDIR)
        let paths = try RedmineArchive.attachmentFiles(in: source) { termination.requested }
        try termination.checkSave()
        let copy = work.appending(path: "attachment-snapshot")
        if clone(source, copy) { return Self(root: copy, paths: paths, packed: false) }
        try RedmineArchive.pack(["."], in: source, to: archive) { termination.requested }
        return Self(root: work.appending(path: "attachment-replay"), paths: paths, packed: true)
    }

    func prepare(archive: URL, termination: RedmineTermination) throws {
        if packed {
            // Never re-read the live attachments after Puma has resumed. Release
            // the replay tree before the normal full archive verification.
            try directory(root, privateAccess: true)
            guard try RedmineArchive.unpack(archive, into: root, cancelled: { termination.requested }) == paths else {
                throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
            }
        }
        try requireRedminePrivate(root, mode: 0o700, type: S_IFDIR)
        guard try RedmineArchive.attachmentFiles(in: root, cancelled: { termination.requested }) == paths else {
            throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
        }
        if !packed { try RedmineArchive.pack(["."], in: root, to: archive) { termination.requested } }
    }
}

private func captureRedmineBackup(_ config: RedmineConfiguration, into contents: URL, work: URL,
                                  termination: RedmineTermination, run: RedmineRunRecorder) throws -> RedmineCapture {
    run.event(.database)
    let context = config.context
    let db = RedmineDatabase(configuration: config, termination: termination)
    try db.ownershipCheck().requireMatch(at: "captureRedmineBackup")
    let database = context.database
    let objects = db.query("""
        SELECT
          (SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = '\(database)');
        """)
    try objects.checkBackupInterruption()
    try requireSupportedRedmineBackupObjects(objects)
    let schema = db.query("""
        SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME, VERSION()
        FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(context.database)';
        """)
    try schema.checkBackupInterruption()
    let attributes = schema.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    var versionFailure: CommandResult?
    let readVersion: (URL, [String]) -> CommandResult = { executable, arguments in
        let result = command(executable, arguments, cancelled: { termination.requested })
        if !result.ok { versionFailure = result }
        return result
    }
    let bundler = BinaryVersion.read(config.software.ruby, arguments: [config.software.bundle.path, "--version"],
                                     pattern: #"^(?:Bundler version )?([0-9]+(?:\.[0-9]+){2}(?:[-+][a-zA-Z0-9.-]+)?)\s*\z"#, run: readVersion)
    try versionFailure?.checkBackupInterruption()
    let ruby = config.software.version("ruby", run: readVersion)
    try versionFailure?.checkBackupInterruption()
    guard schema.ok, attributes.count == 3, case let .installed(bundleVersion) = bundler,
          case let .installed(rubyVersion) = ruby,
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
                       environment: config.environment, timeout: 3600, outputFile: sql,
                       cancelled: { termination.requested })
    try dump.checkBackupCommand(.dump)
    do {
        _ = try RedmineArchive.regularSize(sql)
        try checkDumpTrailer(sql)
    } catch where RedmineBackupCause.classify(error) == .unknown {
        throw LocalWebError(.localized("redmine.database-dump-detail", [StoredMessage(error)]))
    }
    let counts = try redmineCounts(db)
    run.trace?.saving(.collectFiles)
    run.event(.attachments)
    let rows = work.appending(path: "attachment-index")
    try captureRedmineAttachmentIndex(db, rows: rows)
    let attachments = try RedmineAttachmentSnapshot.capture(context.attachments, work: work,
        archive: contents.appending(path: "files.tar.gz"), termination: termination)
    guard let distribution = config.journal.distribution else { throw CreationMismatch() }
    let versions = RedmineBackupManifest.Versions(redmine: distribution.version, ruby: rubyVersion, mariaDB: mariaVersion,
                                                  bundler: bundleVersion, application: LocalStack.version)
    return RedmineCapture(sql: sql, rows: rows, counts: counts, runtime: runtime, attachments: attachments,
                          versions: versions, charset: attributes[0], collation: attributes[1], distributionSHA256: distribution.sha256)
}

struct RedmineCapture {
    let sql: URL
    let rows: URL
    let counts: [String: UInt64]
    let runtime: RedmineRuntimeConfiguration
    let attachments: RedmineAttachmentSnapshot
    let versions: RedmineBackupManifest.Versions
    let charset: String
    let collation: String
    let distributionSHA256: String

    func finish(_ config: RedmineConfiguration, generation: RedmineGeneration, contents: URL,
                termination: RedmineTermination, trace: RestoreTrace? = nil) throws -> (RedmineBackupManifest, Set<String>) {
        let context = config.context
        let gzip = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path], timeout: 3600,
                           outputFile: contents.appending(path: "db.sql.gz"), cancelled: { termination.requested })
        try gzip.checkBackupCommand(.compression)
        try attachments.prepare(archive: contents.appending(path: "files.tar.gz"), termination: termination)
        defer { try? removeIfPresent(attachments.root) }
        trace?.update(.verifyFiles)
        try verifyRedmineAttachmentIndex(rows, attachments: attachments.root, expected: counts["attachments"], trace: trace,
                                         cancelled: { termination.requested })
        trace?.update(nil)
        try directory(contents.appending(path: "config"), privateAccess: true)
        try encode(runtime.options, to: contents.appending(path: RedmineBackupManifest.configuration))
        var files: [String: RedminePayload] = [:]
        for member in RedmineBackupManifest.members {
            files[member] = try RedminePayload(contents.appending(path: member), cancelled: { termination.requested })
        }
        let sourceRoot = context.label.components(separatedBy: ".").dropLast().last ?? ""
        var manifest = RedmineBackupManifest(generation: generation, versions: versions, charset: charset, collation: collation,
                                     plugins: runtime.plugins, locale: config.journal.locale, sourceRoot: sourceRoot,
                                     sourceMac: Host.current().localizedName ?? "Mac",
                                     requiresDatabaseCipherKey: runtime.requiresKey || config.journal.requiresDatabaseCipherKey == true,
                                     files: files, counts: counts, distributionSHA256: distributionSHA256)
        manifest.contentDigest = try manifest.digest(sql: sql, attachments: attachments.root, paths: attachments.paths,
                                                     options: runtime.options, cancelled: { termination.requested })
        return (manifest, attachments.paths)
    }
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
    try result.checkBackupInterruption()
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
    try results.checkBackupInterruption()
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
    try captureRedmineAttachmentIndex(db, rows: rows)
    try verifyRedmineAttachmentIndex(rows, attachments: attachments, expected: expected, trace: trace)
}

private func captureRedmineAttachmentIndex(_ db: RedmineDatabase, rows: URL) throws {
    let result = db.query("""
        SELECT HEX(CONCAT_WS('/', NULLIF(disk_directory,''),disk_filename)), filesize, digest
        FROM `\(db.context.database)`.attachments;
        """, timeout: 60, outputFile: rows)
    try result.checkBackupInterruption()
    guard result.ok else { throw LocalWebError(StoredMessage("redmine.attachment-references-unavailable")) }
}

private func verifyRedmineAttachmentIndex(_ rows: URL, attachments: URL, expected: UInt64?,
                                          trace: RestoreTrace? = nil, cancelled: () -> Bool = { false }) throws {
    _ = try RedmineArchive.regularSize(rows, limit: 64 * 1024 * 1024)
    let data = try String(contentsOf: rows, encoding: .utf8)
    let lines = data.split(whereSeparator: \.isNewline)
    guard UInt64(lines.count) == expected else { throw LocalWebError(StoredMessage("redmine.attachment-count-changed")) }
    var checked: [String: RedminePayload] = [:]
    trace?.amount(0, of: UInt64(lines.count), unit: .items)
    for (index, line) in lines.enumerated() {
        if cancelled() { throw RedmineBackupCause.cancelled.error }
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
        let digest = try checked[name] ?? RedminePayload(target, cancelled: cancelled)
        checked[name] = digest
        var matchesDigest = digest.sha256 == fields[2].lowercased()
        if digest.size == size, !matchesDigest, matches(fields[2], #"^[a-fA-F0-9]{32}\z"#) {
            let md5 = command(URL(fileURLWithPath: "/sbin/md5"), ["-q", target.path], timeout: 60, cancelled: cancelled)
            try md5.checkBackupInterruption()
            matchesDigest = md5.ok && md5.text.trimmingCharacters(in: .whitespacesAndNewlines) == fields[2].lowercased()
        }
        guard digest.size == size, matchesDigest else {
            throw LocalWebError(StoredMessage("redmine.attachment-content-mismatch"))
        }
        trace?.amount(UInt64(index + 1), of: UInt64(lines.count), unit: .items)
    }
}
