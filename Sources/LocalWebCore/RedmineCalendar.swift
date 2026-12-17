import Foundation

package struct RedmineCalendarRule: Equatable, Sendable {
    package static let days = ["mon", "tue", "wed", "thu", "fri", "sat", "sun"]
    package static let daily = Array(1...7)
    package let time: String
    package let weekdays: [Int]

    package init(time: String, weekdays: [Int]) throws {
        guard matches(time, #"^([01][0-9]|2[0-3]):[0-5][0-9]\z"#) else {
            throw LocalWebError(StoredMessage("redmine.invalid-calendar-time"))
        }
        guard !weekdays.isEmpty, weekdays.allSatisfy(Self.daily.contains),
              Set(weekdays).count == weekdays.count else {
            throw LocalWebError(StoredMessage("redmine.invalid-calendar-days"))
        }
        self.time = time
        self.weekdays = weekdays.sorted()
    }

    static func localCalendar(_ zone: TimeZone) -> Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = zone
        return calendar
    }

    static func day(_ date: Date, in calendar: Calendar) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }

    func occurrence(relativeTo now: Date, zone: TimeZone, future: Bool) -> RedmineOccurrence? {
        let calendar = Self.localCalendar(zone)
        let start = calendar.startOfDay(for: now)
        let hour = Int(time.prefix(2))!, minute = Int(time.suffix(2))!
        for offset in 0...14 {
            guard let day = calendar.date(byAdding: .day, value: future ? offset : -offset, to: start),
                  weekdays.contains((calendar.component(.weekday, from: day) + 5) % 7 + 1),
                  let date = calendar.date(bySettingHour: hour, minute: minute, second: 0, of: day,
                                           matchingPolicy: .nextTime, repeatedTimePolicy: .first),
                  calendar.isDate(date, inSameDayAs: day), (date > now) == future else { continue }
            return RedmineOccurrence(day: Self.day(date, in: calendar), date: date)
        }
        return nil
    }

    package func next(after now: Date, zone: TimeZone) -> Date? {
        occurrence(relativeTo: now, zone: zone, future: true)?.date
    }

    package func nextLabel(after now: Date, zone: TimeZone, language: String) -> String? {
        guard let date = next(after: now, zone: zone) else { return nil }
        return Self.label(for: date, zone: zone, language: language)
    }

    package static func label(for date: Date, zone: TimeZone, language: String) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: language)
        formatter.calendar = Self.localCalendar(zone)
        formatter.timeZone = zone
        formatter.dateFormat = "yyyy-MM-dd (EEE) HH:mm"
        return formatter.string(from: date)
    }
}

struct RedmineOccurrence: Equatable, Sendable {
    let day: String
    let date: Date
}

package struct RedmineScheduleClock: Sendable {
    package let now: @Sendable () -> Date
    package let zone: @Sendable () -> TimeZone
    package let elapsed: @Sendable () -> TimeInterval

    package init(now: @escaping @Sendable () -> Date = { Date() },
                 zone: @escaping @Sendable () -> TimeZone = { .current },
                 elapsed: @escaping @Sendable () -> TimeInterval = {
                     // Darwin's raw monotonic clock includes time spent asleep.
                     Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
                 }) {
        self.now = now
        self.zone = zone
        self.elapsed = elapsed
    }
}

package struct RedmineCalendarTicket: Equatable, Sendable {
    let revision: UUID
    let occurrence: RedmineOccurrence
    let lowerBound: Date
    let attempt: Int
}

struct RedmineCalendarState: Codable, Equatable, Sendable {
    let creationID: UUID
    var revision: UUID
    var lowerBound: Date
    var processedThrough = ""
    enum Phase: Codable, Equatable {
        case idle
        case attempt(day: String, count: Int, retryAt: Date, inProgress: Bool)
    }
    var phase = Phase.idle {
        didSet {
            switch phase {
            case .attempt(_, _, _, true): break
            default: runID = nil
            }
            if case .idle = phase {
                retryMark = nil
            }
        }
    }
    var runID: UUID?
    var retryMark: RedmineElapsedMark?
    var dataIdentity: FolderIdentity?

    mutating func begin(_ ticket: RedmineCalendarTicket, now: Date, runID: UUID? = nil) {
        self.runID = runID
        phase = .attempt(day: ticket.occurrence.day, count: ticket.attempt, retryAt: now + 300, inProgress: true)
    }

    mutating func finish(success: Bool, now: Date) {
        guard case let .attempt(day, count, _, _) = phase else { return }
        if success || count == 4 {
            processedThrough = day
            phase = .idle
        } else {
            phase = .attempt(day: day, count: count, retryAt: now + 300, inProgress: false)
        }
    }

    // The caller holds the root lock. A surviving in-progress marker is an interrupted attempt.
    mutating func evaluate(_ schedule: RedmineBackupSchedule, now: Date, zone: TimeZone,
                           elapsed: TimeInterval, full: Bool, successStarted: Date?,
                           successEnded: Date? = nil, uptime: TimeInterval? = nil) -> RedmineCalendarDecision {
        var decision = RedmineCalendarDecision()
        guard let rule = schedule.calendar, let current = schedule.revision,
              let effective = schedule.effectiveFrom else { return decision }
        if revision != current {
            revision = current
            processedThrough = ""
            phase = .idle
        }
        guard schedule.enabled else { return decision }
        let calendar = RedmineCalendarRule.localCalendar(zone)
        let lower = max(effective, lowerBound)
        let latest = rule.occurrence(relativeTo: now, zone: zone, future: false)
        let today = RedmineCalendarRule.day(now, in: calendar)
        let successTime = max(successStarted ?? .distantPast, successEnded ?? .distantPast)
        if successTime > now { decision.futureDay = RedmineCalendarRule.day(successTime, in: calendar) }
        if case let .attempt(day, _, _, _) = phase, day > today {
            // Do not promote a future interrupted fourth attempt to processedThrough.
            decision.futureDay = day
        } else if case let .attempt(day, count, retryAt, true) = phase {
            // A crash after writing save-status but before clearing the marker also counts as success.
            if count == 4 {
                processedThrough = day
                phase = .idle
            } else {
                phase = .attempt(day: day, count: count, retryAt: retryAt, inProgress: false)
            }
        }
        if let tomorrow = calendar.date(byAdding: .day, value: 1, to: now),
           processedThrough > RedmineCalendarRule.day(tomorrow, in: calendar) {
            decision.futureDay = processedThrough
        }
        if full {
            var start = max(now, lower - 1)
            // Jump over processed local days even after a large clock rollback.
            if processedThrough >= today,
               let date = try? Date(processedThrough + "T00:00:00Z", strategy: .iso8601) {
                let components = RedmineCalendarRule.localCalendar(.gmt).dateComponents([.year, .month, .day], from: date + 86400)
                if let following = calendar.date(from: components) { start = max(start, following - 1) }
            }
            decision.next = rule.next(after: start, zone: zone)
        }
        guard let latest, latest.date >= lower, latest.day > processedThrough else { return decision }
        var attempt = 1
        var earliest = latest.date
        if case let .attempt(day, count, retryAt, _) = phase, day <= today {
            guard latest.day >= day else { return decision }
            if latest.day == day {
                attempt = count + 1
                if let uptime, let retry = retryMark?.current {
                    earliest = max(earliest, now + (retry - uptime))
                } else {
                    earliest = max(earliest, retryAt)
                }
            } else {
                processedThrough = day
                phase = .idle
            }
        }
        if let successStarted, successStarted >= latest.date, successTime <= now {
            decision.equivalent = RedmineCalendarTicket(revision: current, occurrence: latest,
                                                         lowerBound: lowerBound, attempt: attempt)
            processedThrough = latest.day
            phase = .idle
            return decision
        }
        guard full else { return decision }
        decision.retrying = attempt > 1 && earliest > now
        decision.retryNumber = attempt - 1
        if elapsed < 60 { earliest = max(earliest, now + (60 - elapsed)) }
        decision.next = min(earliest, decision.next ?? .distantFuture)
        if earliest <= now {
            decision.ticket = RedmineCalendarTicket(revision: current, occurrence: latest,
                                                    lowerBound: lowerBound, attempt: attempt)
        }
        return decision
    }

    static func url(_ context: RedmineContext) -> URL {
        context.files.state.appending(path: "backup-calendar.json")
    }

    static func read(_ context: RedmineContext) throws -> Self? {
        let file = url(context)
        if entryIsMissing(file) { return nil }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let state = try redmineBackupJSON(Self.self, from: file)
        func valid(_ day: String) -> Bool {
            guard let date = try? Date(day + "T00:00:00Z", strategy: .iso8601) else { return false }
            return RedmineCalendarRule.day(date, in: RedmineCalendarRule.localCalendar(.gmt)) == day
        }
        guard state.creationID == context.creationId,
              state.processedThrough.isEmpty || valid(state.processedThrough) else { throw CreationMismatch() }
        if case let .attempt(day, count, _, inProgress) = state.phase {
            guard valid(day), day > state.processedThrough, (1...4).contains(count),
                  count < 4 || inProgress else { throw CreationMismatch() }
        }
        return state
    }

    func write(_ context: RedmineContext) throws {
        try writeRedminePrivate(JSONEncoder().encode(self), to: Self.url(context))
    }
}

package struct RedmineCalendarDecision: Sendable {
    var equivalent: RedmineCalendarTicket?
    package var retrying = false
    package var retryNumber = 0
    package var ticket: RedmineCalendarTicket?
    package var next: Date?
    var futureDay: String?
    package var futureWarning: Bool { futureDay != nil }
}

package struct RedminePeriodicSite: Sendable {
    package let status: RedmineSaveStatus
    package let fullGeneration: UUID
    package var timing: RedminePeriodicTiming?
}

package struct RedmineBackupStartupGrace {
    private var until: [UUID: TimeInterval] = [:]

    package init() {}

    // A new full acknowledgement also catches a restart between two monitor polls.
    // Keep the schedule and its pending occurrence intact while the site settles.
    package mutating func observe(_ sites: [String: RedminePeriodicSite], clock: RedmineScheduleClock) -> [String: Date] {
        let elapsed = clock.elapsed()
        let now = clock.now()
        var active: [UUID: TimeInterval] = [:]
        var waiting: [String: Date] = [:]
        for (site, runtime) in sites {
            let generation = runtime.fullGeneration
            let end = until[generation] ?? elapsed + 60
            active[generation] = end
            if end > elapsed { waiting[site] = now + (end - elapsed) }
        }
        until = active
        return waiting
    }
}

package struct RedminePeriodicSnapshot: Sendable {
    package let schedule: RedmineBackupSchedule
    package var sites: [String: RedminePeriodicSite] = [:]
    package var decisions: [String: RedmineCalendarDecision] = [:]
    package var warnings: [String: String] = [:]
    package var invalidStates: Set<UUID> = []
    package var futureStates: Set<UUID> = []
    package var lockBusy = false
    package var busySites: Set<UUID> = []

    package func waitingForLock(_ creationID: UUID) -> Bool {
        lockBusy || busySites.contains(creationID)
    }
}

extension LocalStack {
    package func redminePeriodicSnapshot(clock: RedmineScheduleClock, started: TimeInterval) throws -> RedminePeriodicSnapshot {
        let schedule = try redmineBackupSchedule()
        var snapshot = RedminePeriodicSnapshot(schedule: schedule)
        guard !entryIsMissing(layout.settings) else { return snapshot }
        do {
            try locked(deadline: .now) {
                guard try redmineBackupSchedule() == schedule else { return }
                let candidates = try redmineQuitCandidates { id, _, state in
                    if case .failed(let reason, _) = state { snapshot.warnings[id] = reason }
                }
                for site in candidates {
                    guard let context = try? redmineShutdownContext(site.id) else { continue }
                    do {
                        let busy = try databaseOperationIsActive(context.files.run.appending(path: ".save.lock"))
                        let now = clock.now()
                        let calendarState = Result { try RedmineCalendarState.read(context) }
                        let generation = redmineBackupFullGeneration(context)
                        if busy {
                            snapshot.busySites.insert(context.creationId)
                            // Preserve startup grace without changing the baseline under another lease.
                            if let generation {
                                let status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
                                snapshot.sites[site.id] = RedminePeriodicSite(status: status, fullGeneration: generation)
                            }
                            continue
                        }
                        try? RedmineRunHistory.reconcile(context, state: try? calendarState.get(), now: now)
                        let journal = try RedmineContext.readLocalJournal(context.files)
                        guard journal.stage == .complete, journal.testSite != true,
                              entryIsMissing(context.restoreJournal) else { continue }
                        let status = try RedmineSaveStatus.read(context)
                        let changed = journal.dataChangedAt
                        var success: Date?
                        var baseline: RedmineBackupBaseline?
                        if let generation {
                            let confirmed = try RedmineBackupBaseline.confirm(context, journal: journal, now: now,
                                elapsed: clock.elapsed(), success: status.lastSuccessAt, warning: &snapshot.warnings[site.id])
                            success = confirmed.successAt
                            if success == nil { baseline = confirmed }
                            if let future = status.lastSuccessAt, future > now {
                                snapshot.futureStates.insert(context.creationId)
                                snapshot.warnings[site.id] = coreText("redmine.calendar-future",
                                    RedmineCalendarRule.day(future, in: RedmineCalendarRule.localCalendar(clock.zone())))
                            }
                            let timing = RedminePeriodicTiming(intervalSeconds: schedule.intervalSeconds,
                                revision: schedule.revision, dataChangedAt: changed, baseline: confirmed)
                            snapshot.sites[site.id] = RedminePeriodicSite(status: status, fullGeneration: generation, timing: timing)
                        }
                        guard schedule.calendar != nil, let revision = schedule.revision else { continue }
                        let previous = try calendarState.get()
                        // Stopped installations can have pending slots, but cannot establish a first run.
                        var state = previous ?? RedmineCalendarState(creationID: context.creationId,
                            revision: revision, lowerBound: baseline?.firstConfirmedAt ?? now)
                        // A persisted attempt from before baselines were introduced is already
                        // in progress, not a missed slot. Keep its retry budget across upgrades.
                        if state.dataIdentity != nil && state.dataIdentity != journal.dataIdentity {
                            state.lowerBound = baseline?.firstConfirmedAt ?? min(changed, now)
                            state.processedThrough = ""
                            state.phase = .idle
                        } else if state.dataIdentity == nil && changed > state.lowerBound && changed <= now {
                            state.lowerBound = changed
                            state.phase = .idle
                        }
                        state.dataIdentity = journal.dataIdentity
                        if let baseline, state.phase == .idle || state.revision != revision {
                            state.lowerBound = baseline.firstConfirmedAt
                        }
                        let decision = state.evaluate(schedule, now: now, zone: clock.zone(),
                            elapsed: clock.elapsed() - started, full: generation != nil,
                            successStarted: success == nil ? nil : status.lastSuccessStartedAt, successEnded: success, uptime: clock.elapsed())
                        if previous != state { try state.write(context) }
                        if let ticket = decision.equivalent {
                            RedmineRunRecorder(context, trigger: .periodic, clock: clock, ticket: ticket)
                                .checkpoint(.skippedEquivalent)
                        }
                        if let day = decision.futureDay {
                            snapshot.futureStates.insert(context.creationId)
                            snapshot.warnings[site.id] = coreText("redmine.calendar-future", day)
                        }
                        if generation != nil { snapshot.decisions[site.id] = decision }
                    } catch {
                        snapshot.sites[site.id] = nil
                        snapshot.invalidStates.insert(context.creationId)
                        snapshot.warnings[site.id] = coreText("redmine.calendar-state-error", redacted(error.localizedDescription))
                    }
                }
            }
        } catch is LocalLockTimeout {
            snapshot.lockBusy = true
        }
        return snapshot
    }
}
