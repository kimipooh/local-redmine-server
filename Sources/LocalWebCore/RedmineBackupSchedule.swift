import Foundation
import OSLog

public struct RedmineBackupSchedule: Codable, Equatable, Sendable {
    public static let intervals = [1800, 3600, 10800, 21600, 43200, 86400]
    public static let keepRange = 1...30
    public var enabled = true
    public var intervalSeconds = 86400
    public var keep = 7

    package var calendar: RedmineCalendarRule?
    package private(set) var revision: UUID?
    package private(set) var effectiveFrom: Date?

    public init() {}

    private enum CodingKeys: CodingKey {
        case enabled, intervalSeconds, keep, schema, mode, time, weekdays, revision, effectiveFrom
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        enabled = try values.decode(Bool.self, forKey: .enabled)
        intervalSeconds = try values.decode(Int.self, forKey: .intervalSeconds)
        keep = try values.decode(Int.self, forKey: .keep)
        try validate()
        let extended: [CodingKeys] = [.schema, .mode, .time, .weekdays, .revision, .effectiveFrom]
        guard extended.contains(where: values.contains) else { return }
        guard try values.decode(Int.self, forKey: .schema) == 2 else { throw Self.invalid }
        revision = try values.decode(UUID.self, forKey: .revision)
        let timestamp = try values.decode(String.self, forKey: .effectiveFrom)
        guard matches(timestamp, #"^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}(\.[0-9]+)?Z\z"#),
              let date = try? Date(timestamp, strategy: Date.ISO8601FormatStyle(includingFractionalSeconds: timestamp.contains(".")))
        else { throw Self.invalid }
        effectiveFrom = date
        switch try values.decode(String.self, forKey: .mode) {
        case "calendar":
            let days = try values.decode([Int].self, forKey: .weekdays)
            guard days == days.sorted(), intervalSeconds == 86400 else { throw Self.invalid }
            calendar = try RedmineCalendarRule(time: values.decode(String.self, forKey: .time), weekdays: days)
        case "interval":
            guard !values.contains(.time), !values.contains(.weekdays) else { throw Self.invalid }
        default: throw Self.invalid
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(enabled, forKey: .enabled)
        try values.encode(intervalSeconds, forKey: .intervalSeconds)
        try values.encode(keep, forKey: .keep)
        if let revision, let effectiveFrom {
            try values.encode(2, forKey: .schema)
            try values.encode(revision, forKey: .revision)
            try values.encode(effectiveFrom.ISO8601Format(Date.ISO8601FormatStyle(includingFractionalSeconds: true)), forKey: .effectiveFrom)
            try values.encode(calendar == nil ? "interval" : "calendar", forKey: .mode)
            try values.encodeIfPresent(calendar?.time, forKey: .time)
            try values.encodeIfPresent(calendar?.weekdays, forKey: .weekdays)
        }
    }

    static var invalid: LocalWebError { LocalWebError(StoredMessage("redmine.invalid-schedule-file")) }

    mutating func prepare(previous: Self, now: Date) throws {
        if calendar != nil { intervalSeconds = 86400 }
        try validate()
        if calendar != previous.calendar || enabled != previous.enabled {
            revision = UUID()
            // Occurrences have whole-second precision. Never round the lower bound down.
            effectiveFrom = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.up))
        } else {
            revision = previous.revision
            effectiveFrom = previous.effectiveFrom
        }
    }

    func validate() throws {
        guard intervalSeconds >= 60 else {
            throw LocalWebError(StoredMessage("redmine.invalid-backup-schedule"))
        }
        try Self.validateKeep(keep)
    }

    static func validateKeep(_ keep: Int) throws {
        guard keepRange.contains(keep) else {
            throw LocalWebError(StoredMessage("redmine.invalid-backup-schedule"))
        }
    }
}

// Kept separate from save-status: even older supervisors update that file on stop.
struct RedmineBackupBaseline: Codable, Equatable, Sendable {
    let schema: Int
    let creationID: UUID
    let dataChangedAt: Date
    let firstConfirmedAt: Date
    // A clock rollback must reset an older baseline once, not on every poll.
    var ignoredFutureSuccess: Date?

    static func url(_ context: RedmineContext) -> URL {
        context.files.state.appending(path: "backup-baseline.json")
    }

    static func read(_ context: RedmineContext) throws -> Self? {
        let file = url(context)
        if entryIsMissing(file) { return nil }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let value = try redmineBackupJSON(Self.self, from: file)
        guard value.schema == 1 else { throw CreationMismatch() }
        return value
    }

    static func confirm(_ context: RedmineContext, changed: Date, now: Date, futureSuccess: Date?,
                        warning: inout String?) throws -> Self {
        let previous: Self?
        do { previous = try read(context) }
        catch {
            redmineScheduleLog.warning("Invalid periodic backup baseline. Resetting after confirmed normal operation.")
            warning = coreText("redmine.baseline-reset")
            previous = nil
        }
        if let previous, previous.creationID == context.creationId, previous.dataChangedAt == changed {
            if previous.firstConfirmedAt > now {
                warning = coreText("redmine.baseline-reset")
            } else if previous.ignoredFutureSuccess == futureSuccess {
                return previous
            }
        }
        let value = Self(schema: 1, creationID: context.creationId, dataChangedAt: changed,
                         firstConfirmedAt: now, ignoredFutureSuccess: futureSuccess)
        try writeRedminePrivate(JSONEncoder().encode(value), to: url(context))
        return value
    }
}

package struct RedminePeriodicTiming: Equatable, Sendable {
    let intervalSeconds: Int
    let revision: UUID?
    let dataChangedAt: Date
    let baseline: RedmineBackupBaseline?
    package let origin: Date
    package var firstSince: Date? {
        guard let baseline, baseline.ignoredFutureSuccess == nil else { return nil }
        return baseline.dataChangedAt
    }

    func matches(_ context: RedmineContext, schedule: RedmineBackupSchedule, now: Date) throws -> Bool {
        guard intervalSeconds == schedule.intervalSeconds, revision == schedule.revision, origin <= now,
              try RedmineContext.readLocalJournal(context.files).dataChangedAt == dataChangedAt else { return false }
        if let baseline {
            return try RedmineBackupBaseline.read(context) == baseline &&
                (baseline.ignoredFutureSuccess ?? .distantFuture) > now
        }
        return true
    }
}

package struct RedmineBackupDeadline: Sendable {
    private var attemptAt: Date?
    private var origin: Date?
    private var failures = 0
    private var deferredUntil: Date?

    package init() {}

    package mutating func observe(origin: Date?) {
        if self.origin != origin {
            self = Self()
            self.origin = origin
        }
    }

    package func next(_ schedule: RedmineBackupSchedule, launchedAt: Date) -> Date? {
        guard schedule.enabled, let origin else { return nil }
        let earliest = launchedAt.addingTimeInterval(60)
        let interval = TimeInterval(schedule.intervalSeconds)
        if let attemptAt {
            let delay: TimeInterval = (1...3).contains(failures) ? 300 : interval
            return max(earliest, attemptAt.addingTimeInterval(delay), deferredUntil ?? .distantPast)
        }
        return max(earliest, origin.addingTimeInterval(interval), deferredUntil ?? .distantPast)
    }

    package var retry: Int { failures % 4 }
    package func deferred(at now: Date) -> Bool { (deferredUntil ?? .distantPast) > now }

    package mutating func recordFailure(at date: Date) {
        if failures == 4 { failures = 0 }
        failures += 1
        attemptAt = date
        deferredUntil = nil
    }

    package mutating func deferUntil(_ date: Date) {
        deferredUntil = date
    }
}

let redmineScheduleLog = Logger(subsystem: "org.localredmineserver.app", category: "periodic-backup")

extension LocalStack {
    private var redmineScheduleFile: URL { layout.config.appending(path: "redmine-backup-schedule.json") }
    private var redmineSiteKeepFile: URL { layout.config.appending(path: "redmine-backup-retention.json") }

    public func redmineBackupSchedule() throws -> RedmineBackupSchedule {
        try validateProductHome(allowingEmpty: true)
        if entryIsMissing(redmineScheduleFile) { return RedmineBackupSchedule() }
        try requireRedminePrivate(redmineScheduleFile, mode: 0o600, type: S_IFREG)
        do { return try redmineBackupJSON(RedmineBackupSchedule.self, from: redmineScheduleFile) }
        catch is DecodingError { throw RedmineBackupSchedule.invalid }
    }

    @discardableResult
    public func updateRedmineBackupSchedule(now: () -> Date = Date.init, _ update: (inout RedmineBackupSchedule) throws -> Void) throws -> RedmineBackupSchedule {
        try validateProductHome(allowingEmpty: true)
        try directory(layout.root, privateAccess: true)
        return try locked {
            let previous = try redmineBackupSchedule()
            var schedule = previous
            try update(&schedule)
            try schedule.prepare(previous: previous, now: now())
            if redmineOnly { try ProductRoot.initialize(layout.root) }
            try directory(layout.config, privateAccess: true)
            try writeRedminePrivate(JSONEncoder().encode(schedule), to: redmineScheduleFile, privateParent: false)
            return schedule
        }
    }

    private func redmineSiteKeepSettings() throws -> [String: Int] {
        if entryIsMissing(redmineSiteKeepFile) { return [:] }
        try requireRedminePrivate(redmineSiteKeepFile, mode: 0o600, type: S_IFREG)
        let settings = try redmineBackupJSON([String: Int].self, from: redmineSiteKeepFile)
        for keep in settings.values { try RedmineBackupSchedule.validateKeep(keep) }
        return settings
    }

    func redmineBackupKeepOverride(creationID: UUID) throws -> Int? {
        try redmineSiteKeepSettings()[creationID.uuidString]
    }

    func redmineBackupKeep(creationID: UUID) throws -> Int {
        try redmineBackupKeepOverride(creationID: creationID) ?? redmineBackupSchedule().keep
    }

    public func redmineBackupKeep(id: String) throws -> Int {
        try redmineBackupKeep(creationID: redmineContext(id).creationId)
    }

    public func setRedmineBackupKeep(_ keep: Int, id: String, expectedCreationID: UUID? = nil) throws {
        try RedmineBackupSchedule.validateKeep(keep)
        try locked {
            let context = try redmineContext(id)
            if let expectedCreationID, context.creationId != expectedCreationID { throw CreationMismatch() }
            var settings = try redmineSiteKeepSettings()
            let key = context.creationId.uuidString
            guard keep != (try settings[key] ?? redmineBackupSchedule().keep) else { return }
            settings[key] = keep
            try writeRedminePrivate(JSONEncoder().encode(settings), to: redmineSiteKeepFile, privateParent: false)
        }
    }

    func redmineBackupFullGeneration(_ context: RedmineContext) -> UUID? {
        guard (try? confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: true)) == .full,
              let ack = try? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck),
              ack.scope == .full, ack.failure == nil, ack.creationId == context.creationId else { return nil }
        return ack.generation
    }

    package func redmineBackupScheduleSites() throws -> [String: RedminePeriodicSite] {
        guard !entryIsMissing(layout.settings) else { return [:] }
        let sites = try redmineQuitCandidates()
        return Dictionary(uniqueKeysWithValues: sites.compactMap { site in
            guard let context = try? redmineShutdownContext(site.id),
                  let generation = redmineBackupFullGeneration(context) else { return nil }
            let status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
            return (site.id, RedminePeriodicSite(status: status, fullGeneration: generation))
        })
    }
}
