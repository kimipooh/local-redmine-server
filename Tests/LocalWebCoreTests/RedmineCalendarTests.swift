import XCTest
@testable import LocalWebCore
@testable import localredmine

final class RedmineCalendarTests: XCTestCase {
    private func date(_ string: String) -> Date { try! Date(string + "Z", strategy: .iso8601) }
    private var due: Date { date("2026-12-14T02:00:00") }

    private func schedule(_ time: String = "02:00", _ weekdays: [Int] = RedmineCalendarRule.daily,
                          since: Date = .distantPast) throws -> RedmineBackupSchedule {
        var result = RedmineBackupSchedule()
        result.calendar = try RedmineCalendarRule(time: time, weekdays: weekdays)
        try result.prepare(previous: .init(), now: since)
        return result
    }

    private func state(_ schedule: RedmineBackupSchedule, since: Date = .distantPast) -> RedmineCalendarState {
        RedmineCalendarState(creationID: UUID(), revision: schedule.revision!, lowerBound: since)
    }

    private func restarted(_ state: RedmineCalendarState) throws -> RedmineCalendarState {
        try JSONDecoder().decode(RedmineCalendarState.self, from: JSONEncoder().encode(state))
    }

    func testCalendarScheduleFileAndCorruption() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root, redmineOnly: true)
        let file = stack.layout.config.appending(path: "redmine-backup-schedule.json")
        XCTAssertEqual(try stack.redmineBackupSchedule(), .init())
        XCTAssertTrue(entryIsMissing(file))
        let initial = try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 73 }
        let legacy = try Data(contentsOf: file)
        XCTAssertEqual(try stack.redmineBackupSchedule(), initial)
        XCTAssertEqual(try Data(contentsOf: file), legacy)
        let start = due
        let calendar = try stack.updateRedmineBackupSchedule(now: { start }) {
            $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [5, 1, 3])
        }
        XCTAssertEqual(calendar.intervalSeconds, 86400)
        XCTAssertEqual(calendar.calendar?.weekdays, [1, 3, 5])
        XCTAssertEqual(calendar.effectiveFrom, start)
        XCTAssertEqual(try stack.redmineBackupSchedule(), calendar)
        let keep = try stack.updateRedmineBackupSchedule(now: { start + 30 }) { $0.keep = 4 }
        XCTAssertEqual(keep.revision, calendar.revision)
        XCTAssertEqual(keep.effectiveFrom, calendar.effectiveFrom)
        let saved = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        let interval = try stack.updateRedmineBackupSchedule { $0.calendar = nil; $0.intervalSeconds = 73 }
        XCTAssertNotEqual(interval.revision, calendar.revision)
        XCTAssertEqual(try stack.redmineBackupSchedule(), interval)
        XCTAssertEqual(interval.intervalSeconds, 73)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
        XCTAssertNil(object["time"])
        XCTAssertNil(object["weekdays"])

        func reject(_ invalid: Data) throws {
            try writeRedminePrivate(invalid, to: file, privateParent: false)
            XCTAssertThrowsError(try stack.redmineBackupSchedule())
            XCTAssertThrowsError(try stack.updateRedmineBackupSchedule { $0.keep = 5 })
            XCTAssertEqual(try Data(contentsOf: file), invalid)
        }
        try reject(Data("{".utf8))
        for key in saved.keys {
            var changed = saved
            changed[key] = nil
            try reject(JSONSerialization.data(withJSONObject: changed))
            changed[key] = NSNull()
            try reject(JSONSerialization.data(withJSONObject: changed))
        }
        let invalid: [(String, Any)] = [("schema", 3), ("mode", "other"), ("revision", "invalid"),
            ("effectiveFrom", "yesterday"), ("weekdays", []), ("weekdays", [0]), ("weekdays", [8]),
            ("weekdays", [1, 1]), ("weekdays", [4, 1]), ("time", "09:60"), ("intervalSeconds", 59),
            ("keep", 31), ("enabled", "true")]
        for (key, value) in invalid {
            var changed = saved
            changed[key] = value
            try reject(JSONSerialization.data(withJSONObject: changed))
        }
    }

    func testCalendarCLIOptionsAndCompatibleOutput() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root, redmineOnly: true)
        func cli(_ words: String...) throws -> Data {
            try CLI.backupSchedule(ArraySlice(["schedule"] + words), stack: stack)
        }
        let expected = Data("""
        {
          "enabled" : true,
          "intervalSeconds" : 73,
          "keep" : 7
        }
        """.utf8)
        XCTAssertEqual(try cli("set", "--interval-seconds", "73"), expected)
        XCTAssertEqual(try cli("show"), expected)
        for time in ["25:00", "24:00", "9:3", "09:3", "０２:００", "02：00", "02:00\n"] {
            XCTAssertThrowsError(try cli("set", "--at", time))
        }
        for days in ["", ",", "mon,", "mon,mon", "mon,foo", "daily,mon"] {
            XCTAssertThrowsError(try cli("set", "--at", "02:00", "--days", days))
        }
        XCTAssertThrowsError(try cli("set", "--days", "mon"))
        XCTAssertThrowsError(try cli("set", "--at", "02:00", "--interval-seconds", "73"))
        XCTAssertThrowsError(try cli("set", "--at", "02:00", "--at", "03:00"))
        XCTAssertThrowsError(try cli("set", "--site", "test", "--at", "02:00"))
        XCTAssertThrowsError(try cli("set", "--days", "daily", "--interval-seconds", "73"))
        XCTAssertEqual(try cli("show"), expected)
        _ = try cli("set", "--at", "02:00")
        let daily = try stack.redmineBackupSchedule()
        XCTAssertEqual(daily.calendar?.weekdays, RedmineCalendarRule.daily)
        _ = try cli("set", "--at", "02:00", "--days", "daily", "--keep", "3")
        XCTAssertEqual(try stack.redmineBackupSchedule().revision, daily.revision)
        _ = try cli("set", "--at", "02:00", "--days", "wed,mon")
        let result = try XCTUnwrap(JSONSerialization.jsonObject(with: cli("show")) as? [String: Any])
        XCTAssertEqual(result["weekdays"] as? [String], ["mon", "wed"])
        XCTAssertEqual(result["mode"] as? String, "calendar")
        XCTAssertEqual(result["time"] as? String, "02:00")
        XCTAssertNotNil(result["next"])
        XCTAssertNil(result["revision"])
        XCTAssertNil(result["effectiveFrom"])
        _ = try cli("set", "--enabled", "false")
        XCTAssertEqual(try stack.redmineBackupSchedule().calendar?.weekdays, [1, 3])
        XCTAssertEqual(try cli("set", "--interval-seconds", "73", "--keep", "7", "--enabled", "true"), expected)
    }

    func testCalendarBoundariesAndSingleCatchUp() throws {
        let s = try schedule("02:00", [1, 3, 5])
        var site = state(s, since: due - 60)
        XCTAssertNil(site.check(s, due - 1).ticket)
        XCTAssertNil(site.check(s, due, elapsed: 59).ticket)
        XCTAssertNil(site.check(s, due, full: false).ticket)
        XCTAssertEqual(site.check(s, due, elapsed: 60).ticket?.occurrence.date, due)
        XCTAssertEqual(site.check(s, due + 1).ticket?.occurrence.day, "2026-12-14")
        XCTAssertEqual(s.calendar?.next(after: due - 1, zone: .gmt), due)
        XCTAssertEqual(s.calendar?.next(after: due, zone: .gmt), date("2026-12-16T02:00:00"))
        XCTAssertEqual(s.calendar?.next(after: date("2026-12-31T23:00:00"), zone: .gmt), date("2027-01-01T02:00:00"))
        let wake = date("2027-01-03T12:00:00")
        site = try restarted(site)
        let recent = try XCTUnwrap(site.check(s, wake).ticket)
        XCTAssertEqual(recent.occurrence.day, "2027-01-01")
        site.begin(recent, now: wake)
        site.finish(success: true, now: wake)
        site = try restarted(site)
        XCTAssertNil(site.check(s, wake).ticket)
        XCTAssertNil(site.check(s, wake + 1).ticket)
        XCTAssertEqual(site.check(s, wake).next, date("2027-01-04T02:00:00"))
    }

    func testCalendarSuccessAndActivationBounds() throws {
        let s = try schedule(since: due)
        var site = state(s, since: due + 1)
        XCTAssertNil(site.check(s, due + 10).ticket)
        site = state(s)
        XCTAssertNotNil(site.check(s, due + 10, success: due - 1).ticket)
        XCTAssertNil(site.check(s, due + 10, success: due).ticket)
        XCTAssertEqual(site.processedThrough, "2026-12-14")
        var disabled = s
        disabled.enabled = false
        try disabled.prepare(previous: s, now: due + 10)
        XCTAssertNotEqual(disabled.revision, s.revision)
        XCTAssertNil(site.check(disabled, due + 86400).ticket)
        var enabled = disabled
        enabled.enabled = true
        try enabled.prepare(previous: disabled, now: due + 86401)
        XCTAssertNotEqual(enabled.revision, s.revision)
        XCTAssertNil(site.check(enabled, due + 86410).ticket)
        XCTAssertNotNil(site.check(enabled, due + 172800).ticket)
        let changed = try schedule("01:30", since: due + 172800)
        XCTAssertNil(site.check(changed, due + 172801).ticket)
    }

    func testCalendarRetryBudgetAcrossRestartsAndCrash() throws {
        let s = try schedule(since: due)
        var site = state(s)
        for attempt in 1...4 {
            let now = due + Double(attempt - 1) * 300
            let ticket = try XCTUnwrap(site.check(s, now).ticket)
            XCTAssertEqual(ticket.attempt, attempt)
            site.begin(ticket, now: now)
            if attempt != 2 { site.finish(success: false, now: now) }
            site = try restarted(site)
            XCTAssertNil(site.check(s, now + 299).ticket)
        }
        XCTAssertEqual(site.processedThrough, "2026-12-14")
        XCTAssertNil(site.check(s, due + 1200).ticket)
        XCTAssertEqual(site.check(s, due + 86400).ticket?.attempt, 1)
        site = state(s)
        let late = try XCTUnwrap(site.check(s, due + 86399).ticket)
        site.begin(late, now: due + 86399)
        site.finish(success: false, now: due + 86399)
        let next = site.check(s, due + 86400)
        XCTAssertEqual(next.ticket?.attempt, 1)
        XCTAssertEqual(next.ticket?.occurrence.day, "2026-12-15")
    }

    func testFutureSuccessAndFutureAttemptCannotSkipDueSlot() throws {
        let s = try schedule(since: due - 1)
        var site = state(s)
        let future = due + 6 * 86400
        for now in [due, due + 86400] {
            let decision = site.check(s, now, success: future)
            XCTAssertEqual(decision.futureDay, "2026-12-20")
            XCTAssertNil(decision.equivalent)
            XCTAssertEqual(decision.ticket?.occurrence.date, now)
            XCTAssertEqual(site.processedThrough, "")
        }
        let result = site.evaluate(s, now: due, zone: .gmt, elapsed: 60, full: true,
                                   successStarted: due, successEnded: due + 1)
        XCTAssertTrue(result.futureWarning)
        XCTAssertEqual(result.ticket?.attempt, 1)
        for count in [1, 4] {
            site.phase = .attempt(day: "2026-12-20", count: count, retryAt: future + 300, inProgress: count == 4)
            site = try restarted(site)
            let decision = site.check(s, due)
            XCTAssertTrue(decision.futureWarning)
            XCTAssertEqual(decision.ticket?.attempt, 1)
            XCTAssertEqual(site.processedThrough, "")
        }
    }

    func testStartingCurrentSlotDiscardsFutureAttemptsAfterClockCorrection() throws {
        let s = try schedule(since: due - 1)
        var site = state(s)
        let future = due + 6 * 86400
        for count in 1...3 {
            let now = future + Double(count - 1) * 300
            let ticket = try XCTUnwrap(site.check(s, now).ticket)
            XCTAssertEqual(ticket.attempt, count)
            site.begin(ticket, now: now)
            site.finish(success: false, now: now)
        }
        site = try restarted(site)
        let corrected = site.check(s, due)
        XCTAssertTrue(corrected.futureWarning)
        XCTAssertEqual(corrected.futureDay, "2026-12-20")
        let current = try XCTUnwrap(corrected.ticket)
        XCTAssertEqual(current.occurrence.date, due)
        XCTAssertEqual(current.attempt, 1)
        site.begin(current, now: due)
        XCTAssertEqual(site.phase, .attempt(day: "2026-12-14", count: 1, retryAt: due + 300, inProgress: true))
        site.finish(success: true, now: due)
        site = try restarted(site)
        XCTAssertEqual(site.processedThrough, "2026-12-14")
        XCTAssertFalse(site.check(s, due).futureWarning)
        let fresh = try XCTUnwrap(site.check(s, future).ticket)
        XCTAssertEqual(fresh.occurrence.date, future)
        XCTAssertEqual(fresh.attempt, 1)
    }

    func testCalendarTimezoneChangesAndRollback() throws {
        let s = try schedule()
        var site = state(s)
        let ticket = try XCTUnwrap(site.check(s, due).ticket)
        site.begin(ticket, now: due)
        site.finish(success: true, now: due)
        for hours in [-8, 0, 9] {
            let zone = try XCTUnwrap(TimeZone(secondsFromGMT: hours * 3600))
            let decision = site.check(s, due + 36000, zone: zone)
            XCTAssertNil(decision.ticket)
            XCTAssertEqual(decision.next, due + 86400 - Double(hours * 3600))
            XCTAssertEqual(site.check(s, due - 1, zone: zone).next, due + 86400 - Double(hours * 3600))
        }
        XCTAssertTrue(site.check(s, due - 172800).futureWarning)
        XCTAssertFalse(site.check(s, due - 86400).futureWarning)
        XCTAssertNil(site.check(s, due - 1).ticket)
        XCTAssertEqual(site.check(s, due - 1).next, due + 86400)
        XCTAssertEqual(site.check(s, due - 30 * 86400).next, due + 86400)
        XCTAssertNil(site.check(s, due).ticket)
        XCTAssertNotNil(site.check(s, due + 86400).ticket)
    }

    func testIncidentDSTCatchUpAfterRestartClockRollbackAndZoneChange() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        let west = try XCTUnwrap(TimeZone(identifier: "America/Los_Angeles"))
        for (time, expected) in [("02:30", "2026-03-08T07:00:00"), ("01:30", "2026-11-01T05:30:00")] {
            let instant = date(expected)
            let schedule = try schedule(time, since: instant - 600)
            var site = state(schedule, since: instant - 100)
            XCTAssertNil(site.check(schedule, instant - 1, zone: zone).ticket)
            site = try restarted(site)
            XCTAssertNil(site.check(schedule, instant + 3600, zone: zone, elapsed: 59).ticket)
            let ticket = try XCTUnwrap(site.check(schedule, instant + 3601, zone: zone).ticket)
            XCTAssertEqual(ticket.occurrence.date, instant)
            site.begin(ticket, now: instant + 3601)
            site.finish(success: true, now: instant + 3602)
            site = try restarted(site)
            for (now, tz) in [(instant - 60, zone), (instant, zone), (instant + 3600, zone),
                              (instant + 14400, west), (instant + 18000, TimeZone.gmt)] {
                XCTAssertNil(site.check(schedule, now, zone: tz).ticket)
            }
            let next = try XCTUnwrap(site.check(schedule, instant + 26 * 3600, zone: zone).ticket)
            XCTAssertGreaterThan(next.occurrence.day, ticket.occurrence.day)
        }
    }

    func testCalendarDSTGapAndFold() throws {
        let zone = try XCTUnwrap(TimeZone(identifier: "America/New_York"))
        for (time, expected) in [("02:30", "2026-03-08T07:00:00"), ("01:30", "2026-11-01T05:30:00")] {
            let instant = date(expected)
            let s = try schedule(time, since: instant - 3600)
            var site = state(s)
            XCTAssertEqual(s.calendar?.next(after: instant - 1, zone: zone), instant)
            XCTAssertNil(site.check(s, instant - 1, zone: zone).ticket)
            let ticket = try XCTUnwrap(site.check(s, instant, zone: zone).ticket)
            XCTAssertEqual(ticket.occurrence.date, instant)
            site.begin(ticket, now: instant)
            site.finish(success: true, now: instant)
            XCTAssertNil(site.check(s, instant + 3600, zone: zone).ticket)
            XCTAssertGreaterThan(try XCTUnwrap(s.calendar?.next(after: instant, zone: zone)), instant + 3600)
        }
    }
}

private extension RedmineCalendarState {
    mutating func check(_ schedule: RedmineBackupSchedule, _ now: Date, zone: TimeZone = .gmt,
                        elapsed: TimeInterval = 60, full: Bool = true, success: Date? = nil) -> RedmineCalendarDecision {
        evaluate(schedule, now: now, zone: zone, elapsed: elapsed, full: full, successStarted: success)
    }
}
