import Darwin
import Foundation
import OSLog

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
                case "redmine.invalid-archive", "redmine.backup-integrity-mismatch",
                     "redmine.invalid-backup-receipt", "redmine.invalid-backup-manifest": self = .archive
                case "redmine.attachment-content-mismatch", "redmine.attachment-count-changed",
                     "redmine.attachment-list-mismatch", "redmine.invalid-attachment-reference": self = .attachments
                case "redmine.database-dump-failed", "redmine.database-compression-failed": self = .database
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

    mutating func record(_ run: RedmineRun) {
        if run.result != .skippedEquivalent {
            lastAttemptAt = run.startedAt
            if run.trigger == .periodic {
                periodicFailure = run.result == .success ? nil : run.failureStage
                periodicExhausted = periodicFailure != nil && run.retry == 3
            }
        }
        if let local = run.localAt { lastLocalAt = local }
        if let confirmed = run.publishedAt ?? run.confirmations.last?.at { lastPublishedAt = confirmed }
        runs.removeAll { $0.id == run.id }
        runs.insert(run, at: 0)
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
    var stage: RedmineRun.Stage = .checking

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
    }

    func failed(_ error: Error) {
        run.cause = RedmineRun.Cause(error)
    }

    func checkpoint(_ result: RedmineRun.Result = .interrupted) {
        run.endedAt = clock.now()
        run.duration = max(0, clock.elapsed() - start)
        run.result = result
        run.failureStage = result == .success || result == .skippedEquivalent ? nil : stage
        if result == .failed || result == .savedNotPublished { run.cause = run.cause ?? .other }
        RedmineRunHistory.persist(run, in: context)
    }

    func select(_ receipt: RedmineGenerationReceipt, reused: Bool) {
        if let id = run.generationID, let at = run.publishedAt {
            run.confirmations.append(.init(generationID: id, at: at, rechecked: run.rechecked == true))
        }
        run.generationID = receipt.generation.id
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
    package func redminePeriodicFailures(_ sites: [String]) -> [UUID: RedmineRun.Stage]? {
        guard !sites.isEmpty, !entryIsMissing(layout.settings) else { return [:] }
        return try? locked(deadline: .now) {
            var failures: [UUID: RedmineRun.Stage] = [:]
            for id in sites {
                guard let context = try? redmineShutdownContext(id),
                      let history = try? RedmineRunHistory.read(context) else { continue }
                failures[context.creationId] = history.periodicFailure
            }
            return failures
        }
    }
}
