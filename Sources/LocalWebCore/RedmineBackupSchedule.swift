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

// CLOCK_MONOTONIC_RAW is shared until reboot. Keep the old "process" key:
// older random process IDs simply fall back to the saved wall time.
struct RedmineElapsedMark: Codable, Equatable, Sendable {
    private static let session = redmineBootSession() ?? UUID()
    private var process = session
    let elapsed: TimeInterval

    init(_ elapsed: TimeInterval) { self.elapsed = elapsed }
    var current: TimeInterval? { process == Self.session ? elapsed : nil }
}

// Kept separate from save-status: even older supervisors update that file on stop.
struct RedmineBackupBaseline: Codable, Equatable, Sendable {
    let schema: Int
    let creationID: UUID
    let dataChangedAt: Date
    let firstConfirmedAt: Date
    // A clock rollback must reset an older baseline once, not on every poll.
    var ignoredFutureSuccess: Date?
    var dataIdentity: FolderIdentity?
    var restoredAt: Date?
    var successAt: Date?
    var successID: UUID?
    var anchor: RedmineElapsedMark?

    func matches(_ journal: RedmineJournal) -> Bool {
        creationID == journal.creationId && dataChangedAt == journal.dataChangedAt &&
            (dataIdentity == nil || (dataIdentity == journal.dataIdentity && restoredAt == journal.restoredAt))
    }

    static func saved(_ context: RedmineContext, journal: RedmineJournal, at date: Date,
                      id: UUID, elapsed: TimeInterval) -> Self {
        Self(schema: 1, creationID: context.creationId, dataChangedAt: journal.dataChangedAt,
             firstConfirmedAt: date, dataIdentity: journal.dataIdentity, restoredAt: journal.restoredAt,
             successAt: date, successID: id, anchor: RedmineElapsedMark(elapsed))
    }

    func write(_ context: RedmineContext) throws {
        try writeRedminePrivate(JSONEncoder().encode(self), to: Self.url(context))
    }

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

    static func confirm(_ context: RedmineContext, journal: RedmineJournal, now: Date,
                        elapsed: TimeInterval, status: RedmineSaveStatus, warning: inout String?) throws -> Self {
        let success = status.lastSuccessAt
        let stored: Self?
        do { stored = try read(context) }
        catch {
            redmineScheduleLog.warning("Invalid periodic backup baseline. Resetting after confirmed normal operation.")
            warning = coreText("redmine.baseline-reset")
            stored = nil
        }
        // Preserve the original elapsed time even if the clock changed before this poll.
        var previous = stored
        if let pending = status.pendingBaseline, pending.schema == 1, pending.matches(journal),
           pending.successAt == success, pending.successID != stored?.successID {
            previous = pending
        }
        let current = previous.flatMap { $0.matches(journal) ? $0 : nil }
        // Legacy status has no association. Once excluded, never reclassify that
        // timestamp just because the wall clock has caught up.
        let accepted = success.flatMap { date -> Date? in
            guard date <= now, previous?.ignoredFutureSuccess != date else { return nil }
            if previous?.successAt == date { return current?.successAt }
            guard previous == nil || current != nil else { return nil }
            return date > journal.dataChangedAt ? date : nil
        }
        let ignored = accepted == nil ? success : nil
        let same = current != nil && current?.successAt == accepted && current?.ignoredFutureSuccess == ignored
        let first = same ? (current?.firstConfirmedAt ?? now) : now
        if first > now { warning = coreText("redmine.baseline-reset") }
        let origin = accepted ?? min(first, now)
        let rollback = current?.successAt != nil && current?.successAt == ignored
        let retained = same || rollback ? current : nil
        let anchor = retained?.anchor?.current ?? (elapsed - now.timeIntervalSince(origin))
        let value = Self(schema: 1, creationID: context.creationId, dataChangedAt: journal.dataChangedAt,
                         firstConfirmedAt: origin, ignoredFutureSuccess: ignored,
                         dataIdentity: journal.dataIdentity, restoredAt: journal.restoredAt,
                         successAt: accepted, successID: retained?.successID, anchor: RedmineElapsedMark(anchor))
        if value != stored { try value.write(context) }
        return value
    }
}

package struct RedminePeriodicTiming: Equatable, Sendable {
    let intervalSeconds: Int
    let revision: UUID?
    let dataChangedAt: Date
    let baseline: RedmineBackupBaseline
    package var origin: Date { baseline.firstConfirmedAt }
    package var firstSince: Date? {
        guard baseline.successAt == nil, baseline.successID == nil,
              (baseline.ignoredFutureSuccess ?? .distantPast) <= dataChangedAt else { return nil }
        return dataChangedAt
    }

    func matches(_ context: RedmineContext, schedule: RedmineBackupSchedule) throws -> Bool {
        guard intervalSeconds == schedule.intervalSeconds, revision == schedule.revision,
              try baseline.matches(RedmineContext.readLocalJournal(context.files)) else { return false }
        return try RedmineBackupBaseline.read(context) == baseline
    }
}

package struct RedmineBackupDeadline: Sendable {
    private var attemptAt: TimeInterval?
    private var origin: TimeInterval?
    private var successID: UUID?
    private var failures = 0
    private var deferredUntil: TimeInterval?

    package init() {}

    package mutating func observe(_ timing: RedminePeriodicTiming) {
        observe(origin: timing.baseline.anchor?.current, successID: timing.baseline.successID)
    }

    mutating func observe(origin: TimeInterval?, successID: UUID? = nil) {
        if self.origin != origin || self.successID != successID {
            self = Self()
            self.origin = origin
            self.successID = successID
        }
    }

    package func next(_ schedule: RedmineBackupSchedule, started: TimeInterval) -> TimeInterval? {
        guard schedule.enabled, let origin else { return nil }
        let delay: TimeInterval = (1...3).contains(failures) ? 300 : TimeInterval(schedule.intervalSeconds)
        return max(started + 60, (attemptAt ?? origin) + delay, deferredUntil ?? -.infinity)
    }

    package var retry: Int { failures % 4 }

    package mutating func recordFailure(at elapsed: TimeInterval) {
        if failures == 4 { failures = 0 }
        failures += 1
        attemptAt = elapsed
        deferredUntil = nil
    }

    package mutating func deferUntil(_ elapsed: TimeInterval) {
        deferredUntil = elapsed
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
