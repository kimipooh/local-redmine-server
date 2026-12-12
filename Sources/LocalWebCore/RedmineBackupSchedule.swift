import Foundation
import OSLog

public struct RedmineBackupSchedule: Codable, Equatable, Sendable {
    public static let intervals = [1800, 3600, 10800, 21600, 43200, 86400]
    public static let keepRange = 1...30
    public var enabled = true
    public var intervalSeconds = 86400
    public var keep = 7

    public init() {}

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

package struct RedmineBackupDeadline: Sendable {
    private var attemptAt: Date?
    private var successAt: Date?
    private var failures = 0
    private var deferredUntil: Date?

    package init() {}

    package mutating func observe(success: Date?) {
        if successAt != success {
            self = Self()
            successAt = success
        }
    }

    package func next(_ schedule: RedmineBackupSchedule, launchedAt: Date) -> Date? {
        guard schedule.enabled else { return nil }
        let earliest = launchedAt.addingTimeInterval(60)
        let interval = TimeInterval(schedule.intervalSeconds)
        if let attemptAt {
            let delay: TimeInterval = (1...3).contains(failures) ? 300 : interval
            return max(earliest, attemptAt.addingTimeInterval(delay), deferredUntil ?? .distantPast)
        }
        return max(earliest, successAt?.addingTimeInterval(interval) ?? earliest, deferredUntil ?? .distantPast)
    }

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
        let schedule = try redmineBackupJSON(RedmineBackupSchedule.self, from: redmineScheduleFile)
        try schedule.validate()
        return schedule
    }

    @discardableResult
    public func updateRedmineBackupSchedule(_ update: (inout RedmineBackupSchedule) throws -> Void) throws -> RedmineBackupSchedule {
        try validateProductHome(allowingEmpty: true)
        try directory(layout.root, privateAccess: true)
        return try locked {
            var schedule = try redmineBackupSchedule()
            try update(&schedule)
            try schedule.validate()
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

    package func redmineBackupScheduleSites() throws -> [String: RedmineSaveStatus] {
        guard !entryIsMissing(layout.settings) else { return [:] }
        let sites = try redmineQuitCandidates()
        return Dictionary(uniqueKeysWithValues: sites.compactMap { site in
            guard let context = try? redmineShutdownContext(site.id),
                  (try? confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: true)) == .full else { return nil }
            let status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
            return (site.id, status)
        })
    }
}
