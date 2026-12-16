import Darwin
import Foundation
import OSLog

package enum RedmineRecovery: String, Codable, Sendable {
    case notNeeded, confirmed, failed
}

package enum RedmineRecoveryCause: String, Codable, Sendable {
    case supervisorGone = "redmine.backup-supervisor-gone"
    case restartFailed = "redmine.backup-resume-failed"
    case responseTimeout = "redmine.backup-response-timeout"
    case unknown = "redmine.backup-cause-unknown"

    init(_ error: Error) {
        if let failure = error as? LocalWebError, case .localized(let key, _) = failure.message {
            self = Self(rawValue: key) ?? .unknown
        } else { self = .unknown }
    }
}

// Only typed identifiers, measurements and allow-listed codes cross the disk boundary.
package struct RedmineRun: Codable, Identifiable, Sendable {
    package enum Trigger: String, Codable, CaseIterable, Sendable {
        case manual, periodic, quit, handoff, publish

        init(_ kind: RedmineBackupKind) {
            switch kind {
            case .manual: self = .manual
            case .periodic: self = .periodic
            case .quit: self = .quit
            case .handoff: self = .handoff
            }
        }
    }
    package enum Result: String, Codable, CaseIterable, Sendable {
        case success, failed, interrupted
        case savedNotPublished = "saved-not-published"
        case skippedEquivalent = "skipped-equivalent"
    }
    package enum Stage: String, Codable, CaseIterable, Sendable {
        case checking, capture, local, publication, finalization
    }
    package enum Cause: String, Codable, CaseIterable, Sendable {
        case permission, space, archive, attachments, database, unsupported, other

        init(_ error: Error) {
            if let posix = error as? POSIXError {
                switch posix.code {
                case .EACCES, .EPERM, .EROFS: self = .permission
                case .ENOSPC, .EDQUOT: self = .space
                default: self = .other
                }
            } else if let error = error as? LocalWebError, case .localized(let key, _) = error.message {
                switch key {
                case "redmine.archive-unreadable": self = .permission
                case "redmine.backup-no-space": self = .space
                case "redmine.archive-missing", "redmine.archive-size-limit", "redmine.archive-count-limit",
                     "redmine.archive-creation-failed", "redmine.invalid-archive", "redmine.backup-integrity-mismatch",
                     "redmine.receipt-size-mismatch", "redmine.receipt-hash-mismatch", "redmine.invalid-backup-receipt", "redmine.invalid-backup-manifest": self = .archive
                case "redmine.attachment-content-mismatch", "redmine.attachment-count-changed",
                     "redmine.attachment-list-mismatch", "redmine.invalid-attachment-reference": self = .attachments
                case "redmine.database-dump-failed", "redmine.database-dump-detail", "redmine.database-compression-failed": self = .database
                case "redmine.backup-unsupported-objects": self = .unsupported
                default: self = .other
                }
            } else { self = .other }
        }
    }

    struct Slot: Codable {
        let revision: UUID
        let day: String
    }
    struct Confirmation: Codable {
        let generationID: UUID
        let at: Date
        let rechecked: Bool
    }

    package let id: UUID
    package let trigger: Trigger
    let slot: Slot?
    package let retry: Int
    package let startedAt: Date
    package var localAt: Date?
    package var publishedAt: Date?
    package var endedAt: Date
    package var duration: TimeInterval = 0
    package var result: Result = .interrupted
    package var failureStage: Stage? = .checking
    package var cause: Cause?
    package var causeCode: RedmineBackupCause?
    package var cleanupCause: RedmineBackupCause?
    package var measurement: RedmineArchiveMeasurement?
    package var cleanupMeasurement: RedmineArchiveMeasurement?
    package var recovery: RedmineRecovery?
    package var recoveryCause: RedmineRecoveryCause?
    package var inProgress: Bool?
    package var generationID: UUID?
    package var reused: Bool?
    package var bytes: UInt64?
    package var rechecked: Bool?
    // Earlier confirmations in a chain or batch, including partial success.
    var confirmations: [Confirmation] = []

    var valid: Bool {
        guard (0...3).contains(retry), duration >= 0, duration.isFinite,
              trigger == .periodic || (slot == nil && retry == 0) else { return false }
        guard let day = slot?.day else { return true }
        guard let date = try? Date(day + "T00:00:00Z", strategy: .iso8601) else { return false }
        return RedmineCalendarRule.day(date, in: RedmineCalendarRule.localCalendar(.gmt)) == day
    }
}

package struct RedmineRunHistory: Codable, Sendable {
    static let limit = 128 * 1024
    let schema: Int
    package let creationID: UUID
    package var lastAttemptAt: Date?
    package var lastLocalAt: Date?
    package var lastPublishedAt: Date?
    package var periodicFailure: RedmineRun.Stage?
    package var periodicExhausted = false
    package var runs: [RedmineRun] = []

    package struct PeriodicFailure: Equatable, Sendable {
        package let stage: RedmineRun.Stage
        package let cause: RedmineBackupCause?
        package let recoveryFailed: Bool
    }

    package var periodicFailureInfo: PeriodicFailure? {
        guard let stage = periodicFailure else { return nil }
        // Skipped runs do not replace the warning. Its original run may have aged out.
        let run = runs.first { $0.trigger == .periodic && $0.result != .skippedEquivalent }
        return PeriodicFailure(stage: stage, cause: run?.causeCode, recoveryFailed: run?.recovery == .failed)
    }

    package var previousSaveInterrupted: Bool {
        guard let latest = runs.first(where: { $0.result != .skippedEquivalent && $0.trigger != .publish }) else { return false }
        return latest.inProgress != true && latest.result == .interrupted
    }

    static func url(_ context: RedmineContext) -> URL {
        context.files.state.appending(path: "backup-runs.json")
    }

    static func read(_ context: RedmineContext) throws -> Self {
        let file = url(context)
        if entryIsMissing(file) { return Self(schema: 1, creationID: context.creationId) }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        _ = try RedmineArchive.regularSize(file, limit: UInt64(limit))
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let value = try decoder.singleValueContainer().decode(String.self)
            return try Date(value, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: true))
        }
        let history = try decoder.decode(Self.self, from: Data(contentsOf: file))
        guard history.schema == 1, history.creationID == context.creationId,
              history.runs.count <= 50, Set(history.runs.map(\.id)).count == history.runs.count,
              history.runs.allSatisfy(\.valid) else { throw CreationMismatch() }
        return history
    }

    // Called under the root lock. The saver takes the site lease first, so
    // a busy or uninspectable lease must never be interpreted as a crash.
    static func reconcile(_ context: RedmineContext, state: RedmineCalendarState?, now: Date) throws {
        let lease = context.files.run.appending(path: ".save.lock")
        guard try !databaseOperationIsActive(lease) else { return }
        var history = try read(context)
        if let state, let id = state.runID,
           case let .attempt(day, count, retryAt, true) = state.phase,
           !history.runs.contains(where: { $0.id == id }) {
            // begin() writes retryAt = startedAt + 300 before the first checkpoint.
            let started = retryAt - 300
            var run = RedmineRun(id: id, trigger: .periodic, slot: .init(revision: state.revision, day: day),
                                 retry: count - 1, startedAt: started, endedAt: started)
            run.inProgress = true
            history.record(run, backfill: true)
        }
        var changed = false
        for index in history.runs.indices where history.runs[index].inProgress == true {
            history.runs[index].inProgress = false
            history.runs[index].result = .interrupted
            // A released lease cannot tell us why the saver stopped. Keep
            // only a cause that the saver itself recorded before it exited.
            let run = history.runs[index]
            RedmineOperationLog.write(context, run: run, stage: run.failureStage ?? .checking,
                                      event: .interruption, at: now, elapsed: run.duration)
            changed = true
        }
        if changed { try writeRedminePrivate(history.encoded(), to: url(context)) }
    }

    mutating func record(_ run: RedmineRun, backfill: Bool = false) {
        runs.removeAll { $0.id == run.id }
        if run.result != .skippedEquivalent {
            lastAttemptAt = backfill ? max(lastAttemptAt ?? run.startedAt, run.startedAt) : run.startedAt
            if run.trigger == .periodic, !backfill || !runs.contains(where: {
                $0.trigger == .periodic && $0.result != .skippedEquivalent && $0.startedAt > run.startedAt
            }) {
                periodicFailure = run.result == .success ? nil : run.failureStage
                periodicExhausted = periodicFailure != nil && run.retry == 3
            }
        }
        if let local = run.localAt { lastLocalAt = local }
        if let confirmed = run.publishedAt ?? run.confirmations.last?.at { lastPublishedAt = confirmed }
        let index = backfill ? (runs.firstIndex { $0.startedAt <= run.startedAt } ?? runs.endIndex) : 0
        runs.insert(run, at: index)
        runs = Array(runs.prefix(50))
    }

    mutating func encoded() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .custom { date, encoder in
            var value = encoder.singleValueContainer()
            // Round once to milliseconds. Repeated truncation of decoded fractional
            // seconds can otherwise move a prior success back by 1 ms on each write.
            let millis = (date.timeIntervalSince1970 * 1000).rounded()
            let seconds = floor(millis / 1000)
            let utc = Date(timeIntervalSince1970: seconds).ISO8601Format().dropLast()
            try value.encode(utc + String(format: ".%03dZ", Int(millis - seconds * 1000)))
        }
        while true {
            let data = try encoder.encode(self)
            if data.count <= Self.limit { return data }
            if runs.count > 1 { runs.removeLast() }
            else if let count = runs.first?.confirmations.count, count > 0 {
                runs[0].confirmations.removeFirst(max(1, count / 4))
            } else { throw CreationMismatch() }
        }
    }

    // All writers hold the root lock. Never replace an unreadable file without preserving it.
    static func persist(_ run: RedmineRun, in context: RedmineContext) {
        do {
            guard run.valid else { throw CreationMismatch() }
            let file = url(context)
            var history: Self
            do { history = try read(context) }
            catch {
                try requireRedminePrivate(context.files.state, mode: 0o700, type: S_IFDIR)
                var info = stat()
                let backup = file.appendingPathExtension("corrupt-\(UUID())")
                guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                      renamex_np(file.path, backup.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
                history = Self(schema: 1, creationID: context.creationId)
            }
            history.record(run)
            try writeRedminePrivate(history.encoded(), to: file)
        } catch {
            Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                .error("Could not write local backup run history")
        }
    }
}

// A checkpoint left behind after the operation lock is released represents an interruption.
// Upsert by run ID so all checkpoints and the final outcome occupy one row.
final class RedmineRunRecorder {
    private let context: RedmineContext
    private let clock: RedmineScheduleClock
    private let start: TimeInterval
    private var run: RedmineRun
    var stage: RedmineRun.Stage = .checking {
        didSet {
            if oldValue != stage {
                event(.end, stage: oldValue)
                event(.begin)
            }
        }
    }
    var trace: RestoreTrace? { didSet { trace?.record(run) } }
    var id: UUID { run.id }
    var recovery: RedmineRecovery { run.recovery ?? .notNeeded }
    var recoveryCause: RedmineRecoveryCause? { run.recoveryCause }
    var causeCode: RedmineBackupCause? { run.causeCode }
    var cleanupCause: RedmineBackupCause? { run.cleanupCause }

    func recovered(_ error: Error? = nil) {
        run.recovery = error == nil ? .confirmed : .failed
        run.recoveryCause = error.map(RedmineRecoveryCause.init)
        checkpoint()
        if run.recoveryCause == .responseTimeout { event(.timeout) }
        event(error == nil ? .responding : .recoveryFailed)
    }

    func cleanupFailed(_ error: Error) {
        run.cleanupCause = .classify(error)
        run.cleanupMeasurement = .from(error)
        event(.cleanupFailed)
    }

    func event(_ event: RedmineOperationLog.Event, stage: RedmineRun.Stage? = nil, elapsed: TimeInterval? = nil,
               quitRequestedAt: Date? = nil) {
        RedmineOperationLog.write(context, run: run, stage: stage ?? self.stage, event: event, at: clock.now(),
                                  elapsed: elapsed ?? max(0, clock.elapsed() - start), quitRequestedAt: quitRequestedAt)
    }

    init(_ context: RedmineContext, trigger: RedmineRun.Trigger, clock: RedmineScheduleClock = .init(),
         ticket: RedmineCalendarTicket? = nil, retry: Int = 0, generation: UUID? = nil) {
        self.context = context
        self.clock = clock
        start = clock.elapsed()
        let now = clock.now()
        run = RedmineRun(id: UUID(), trigger: trigger,
                         slot: ticket.map { .init(revision: $0.revision, day: $0.occurrence.day) },
                         retry: ticket.map { $0.attempt - 1 } ?? retry, startedAt: now, endedAt: now,
                         generationID: generation)
        run.recovery = .notNeeded
    }

    func failed(_ error: Error) {
        run.cause = RedmineRun.Cause(error)
        run.causeCode = .classify(error)
        run.measurement = .from(error)
        if run.causeCode == .timeout { event(.timeout) }
    }

    func checkpoint(_ outcome: RedmineRun.Result? = nil) {
        let result: RedmineRun.Result = run.causeCode?.interruptedSave == true ? .interrupted : (outcome ?? .interrupted)
        run.inProgress = outcome == nil
        run.endedAt = clock.now()
        run.duration = max(0, clock.elapsed() - start)
        run.result = result
        run.failureStage = result == .success || result == .skippedEquivalent ? nil : stage
        if result == .failed || result == .savedNotPublished { run.cause = run.cause ?? .other }
        if outcome != nil {
            if result == .interrupted { event(.interruption) }
            event(.end)
        }
        RedmineRunHistory.persist(run, in: context)
        trace?.record(run)
    }

    func select(_ receipt: RedmineGenerationReceipt, reused: Bool) {
        if let id = run.generationID, let at = run.publishedAt {
            run.confirmations.append(.init(generationID: id, at: at, rechecked: run.rechecked == true))
        }
        run.generationID = receipt.generation.id
        event(.selected)
        run.bytes = receipt.archive.size
        run.reused = reused
        run.publishedAt = nil
        run.rechecked = nil
        stage = .publication
        if run.trigger != .publish { run.localAt = clock.now() }
        checkpoint()
    }

    func confirmed(_ id: UUID, rechecked: Bool) {
        let now = clock.now()
        if run.generationID == id {
            run.publishedAt = now
            run.rechecked = rechecked
            stage = .finalization
        } else {
            run.confirmations.append(.init(generationID: id, at: now, rechecked: rechecked))
        }
        checkpoint()
    }
}

extension LocalStack {
    // Include stopped sites and keep this independent of the schedule's readability.
    package func redminePeriodicFailures(_ sites: [String]) -> [UUID: RedmineRunHistory.PeriodicFailure]? {
        guard !sites.isEmpty, !entryIsMissing(layout.settings) else { return [:] }
        return try? locked(deadline: .now) {
            var failures: [UUID: RedmineRunHistory.PeriodicFailure] = [:]
            for id in sites {
                guard let context = try? redmineShutdownContext(id),
                      let history = try? RedmineRunHistory.read(context) else { continue }
                failures[context.creationId] = history.periodicFailureInfo
            }
            return failures
        }
    }
}

// The site and root leases serialize writers. Never log a path or an Error's
// description, including when opening the diagnostic file itself fails.
enum RedmineOperationLog {
    enum Event: String, Codable {
        case begin, end, selected, lockWait, timeout, quitRequested, interruption
        case full, db, stopped, pauseRequested, paused, pauseFailed, resumeRequested, responding, recoveryFailed
        case prepareConfiguration, configurationPrepared, checkConfiguration, dump, counts, copyAttachments, attachmentsCopied
        case database, attachments, archive, verification, cleanup, cleanupFailed
        case staleCleanup, staleCleanupFailed
    }

    struct Entry: Codable {
        let at: Date
        let quitRequestedAt: Date?
        let id: UUID
        let site: String
        let creationID: UUID
        let generationID: UUID?
        let trigger: RedmineRun.Trigger?
        var workKind: RedmineWork.Kind?
        var workIssue: RedmineWork.Issue?
        let stage: RedmineRun.Stage
        let event: Event
        let elapsed: TimeInterval
        let result: RedmineRun.Result?
        let cause: RedmineRun.Cause?
        let causeCode: RedmineBackupCause?
        let cleanupCause: RedmineBackupCause?
        let measurement: RedmineArchiveMeasurement?
        let cleanupMeasurement: RedmineArchiveMeasurement?
        let recovery: RedmineRecovery?
        let recoveryCause: RedmineRecoveryCause?
    }

    static let limit = 512 * 1024

    static func write(_ context: RedmineContext, run: RedmineRun, stage: RedmineRun.Stage,
                      event: Event, at: Date, elapsed: TimeInterval, quitRequestedAt: Date? = nil) {
        guard matches(context.site.id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { return }
        let entry = Entry(at: at, quitRequestedAt: quitRequestedAt, id: run.id, site: context.site.id, creationID: context.creationId,
                          generationID: run.generationID, trigger: run.trigger, stage: stage, event: event,
                          elapsed: elapsed, result: run.inProgress == false ? run.result : nil,
                          cause: run.cause, causeCode: run.causeCode, cleanupCause: run.cleanupCause,
                          measurement: run.measurement, cleanupMeasurement: run.cleanupMeasurement,
                          recovery: run.recovery, recoveryCause: run.recoveryCause)
        write(entry, in: context)
    }

    // Recovery can run without a save. Keep the original operation ID and
    // allow-listed reason instead of logging a path or inventing a trigger.
    static func cleanup(_ context: RedmineContext, id: UUID, kind: RedmineWork.Kind, issue: RedmineWork.Issue?) {
        guard !entryIsMissing(context.files.logs) else { return }
        let entry = Entry(at: Date(), quitRequestedAt: nil, id: id, site: context.site.id, creationID: context.creationId,
                          generationID: nil, trigger: nil, workKind: kind, workIssue: issue, stage: .finalization,
                          event: issue == nil ? .staleCleanup : .staleCleanupFailed, elapsed: 0, result: nil, cause: nil,
                          causeCode: nil, cleanupCause: nil, measurement: nil, cleanupMeasurement: nil,
                          recovery: nil, recoveryCause: nil)
        write(entry, in: context)
    }

    private static func write(_ entry: Entry, in context: RedmineContext) {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .millisecondsSince1970
        guard var data = try? encoder.encode(entry) else { return }
        let logger = entry.trigger == .quit ? Logger(subsystem: "org.localredmineserver.app", category: "quit")
            : Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
        logger.notice("\(String(decoding: data, as: UTF8.self), privacy: .public)")
        data.append(10)
        try? append(data, in: context.files.logs)
    }

    private static func append(_ data: Data, in folder: URL) throws {
        if entryIsMissing(folder) && mkdir(folder.path, 0o700) != 0 { return }
        try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
        let dir = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        guard dir >= 0 else { return }
        defer { close(dir) }
        let name = "operations.log", previous = name + ".1"
        func size(_ name: String) throws -> Int64 {
            var info = stat()
            if fstatat(dir, name, &info, AT_SYMLINK_NOFOLLOW) != 0 {
                if errno == ENOENT { return 0 }
                throw CreationMismatch()
            }
            guard info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
                  info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else { throw CreationMismatch() }
            return info.st_size
        }
        if try size(name) + Int64(data.count) > Int64(limit) {
            _ = try size(previous)
            guard renameat(dir, name, dir, previous) == 0 else { return }
        }
        let fd = openat(dir, name, O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { return }
        let output = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? output.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFREG,
              info.st_nlink == 1, info.st_mode & 0o777 == 0o600 else { return }
        try output.write(contentsOf: data)
    }
}
