import AppKit
import XCTest
@testable import LocalWebCore
@testable import LocalRedmineServer

final class DashboardModelTests: XCTestCase {
    func testOperationQuitResponse() {
        let event = NSAppleEventDescriptor(eventClass: AEEventClass(kCoreEventClass), eventID: AEEventID(kAEQuitApplication),
                                           targetDescriptor: nil, returnID: AEReturnID(kAutoGenerateReturnID),
                                           transactionID: AETransactionID(kAnyTransactionID))
        XCTAssertNil(QuitResponse.reason(in: event))
        event.setParam(NSAppleEventDescriptor(enumCode: OSType(kAERestart)), forKeyword: AEKeyword(kAEQuitReason))
        XCTAssertEqual(QuitResponse.reason(in: event), OSType(kAERestart))
        var response = QuitResponse()
        XCTAssertEqual(response.request(reason: nil), .terminateCancel)
        XCTAssertEqual(response.complete(true), .terminate)
        XCTAssertEqual(response.complete(true), .none)
        for reason in [kAELogOut, kAEReallyLogOut, kAERestart, kAEShutDown, kAEQuitAll] {
            XCTAssertEqual(response.request(reason: OSType(reason)), .terminateLater)
            XCTAssertEqual(response.complete(true), .reply(true))
            XCTAssertEqual(response.complete(true), .none)
        }
        XCTAssertEqual(response.request(reason: nil), .terminateCancel)
        XCTAssertEqual(response.request(reason: OSType(kAERestart)), .terminateLater)
        XCTAssertEqual(response.request(reason: nil), .terminateLater)
        XCTAssertEqual(response.complete(true), .reply(true))
        XCTAssertEqual(response.complete(false), .none)
        XCTAssertEqual(response.request(reason: OSType(kAEShutDown)), .terminateLater)
        XCTAssertEqual(response.complete(false), .reply(false))
        XCTAssertEqual(response.complete(true), .none)
        XCTAssertEqual(response.request(reason: nil), .terminateCancel)
        XCTAssertEqual(response.complete(false), .none)
    }

    @MainActor
    func testOperationPreflightReason() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true))
        try directory(model.stack.layout.run, privateAccess: true)
        try save("synthetic-nonce", to: model.stack.layout.nonce)
        _ = await model.runScheduledSave("tracker", creation: UUID()) { _, reporter in
            try RestoreTrace.saving(reporter) { _ in
                throw LocalWebError("Check " + NSHomeDirectory() + "/sample synthetic-nonce")
            }
        }
        let expected = "Check ~/sample " + coreText("stack.redacted")
        XCTAssertEqual(model.saves["tracker"]?.causeLabel, expected)
        XCTAssertEqual(model.saves["tracker"]?.failureDetail, expected)
        let report = try await model.importRedmine(nil, id: "tracker", name: nil, retry: false,
            cancellation: .init(), checkOnly: true, perform: { _, _ in
                var report = RedmineImportReport()
                _ = report.check("hashes") { throw LocalWebError(StoredMessage("redmine.import.hash", "synthetic-nonce")) }
                return report
            }, progress: { _ in })
        XCTAssertEqual(report.checks.first?.detail, coreText("redmine.import.hash", coreText("stack.redacted")))
    }

    @MainActor
    func testImportSuggestionReselectionDropsLateErrorOffMainThread() async {
        let file = URL(fileURLWithPath: "/synthetic/backup")
        let model = DashboardModel(stack: LocalStack(home: file))
        let suggestion = RedmineImportSuggestion()
        let entered = expectation(description: "reading receipt")
        let release = DispatchSemaphore(value: 0)
        let old = suggestion.start(selection: { (file, "") }) {
            try await model.suggestedRedmineImportID(from: file, generation: true) { _, url, generation in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertEqual(url, file)
                XCTAssertTrue(generation)
                entered.fulfill()
                XCTAssertEqual(release.wait(timeout: .now() + 5), .success)
                throw LocalWebError("obsolete")
            }
        } apply: { _ in XCTFail("stale error") }
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(suggestion.inspecting)
        var id = ""
        let next = suggestion.start(selection: { (file, id) }) {
            try await model.suggestedRedmineImportID(from: file, generation: false) { _, _, generation in
                XCTAssertFalse(Thread.isMainThread)
                XCTAssertFalse(generation)
                return "new"
            }
        } apply: { id = (try? $0.get()) ?? "" }
        await next.value
        XCTAssertEqual(id, "new")
        XCTAssertFalse(suggestion.inspecting)
        release.signal()
        await old.value
    }

    @MainActor
    func testImportSuggestionDiscardsChangesAndDismissal() async {
        let suggestion = RedmineImportSuggestion()
        var home = URL(fileURLWithPath: "/synthetic")
        var id = ""
        for change in 0...3 {
            let task = suggestion.start(selection: { (home, id) }, read: { "late" }) { _ in
                XCTFail("obsolete result")
            }
            switch change {
            case 0: id = "typed"
            case 1: home.append(path: "other")
            case 2: suggestion.idChanged(to: "edited"); suggestion.idChanged(to: id)
            default: suggestion.invalidate()
            }
            await task.value
            XCTAssertFalse(suggestion.inspecting)
            XCTAssertEqual(id, "typed")
        }
        var failure: String?
        await suggestion.start(selection: { (home, id) }, read: { throw LocalWebError("current") }) {
            if case .failure(let error) = $0 { failure = error.localizedDescription }
        }.value
        XCTAssertEqual(failure, "current")
        XCTAssertFalse(suggestion.inspecting)
    }

    func testCalendarMonitorPrioritizesNewSlotDuringPersistedRetry() throws {
        let due = try Date("2026-12-15T02:00:00Z", strategy: .iso8601)
        var schedule = RedmineBackupSchedule()
        schedule.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
        try schedule.prepare(previous: .init(), now: due - 90000)
        let id = UUID()
        var state = RedmineCalendarState(creationID: id, revision: try XCTUnwrap(schedule.revision), lowerBound: due - 90000)
        var snapshot = RedminePeriodicSnapshot(schedule: schedule)
        snapshot.sites["a"] = .init(status: .init(creationID: id), fullGeneration: UUID())
        var delay = DashboardModel.CalendarDelay()
        func poll(_ seconds: TimeInterval) -> Bool {
            let elapsed = 180 + seconds
            snapshot.decisions["a"] = state.evaluate(schedule, now: due + seconds, zone: .gmt,
                                                     elapsed: elapsed, full: true, successStarted: nil)
            delay.observe(snapshot, elapsed: elapsed)
            return delay.due(id, at: elapsed)
        }
        XCTAssertTrue(poll(-60))
        let late = try XCTUnwrap(snapshot.decisions["a"]?.ticket)
        state.begin(late, now: due - 60)
        state.finish(success: false, now: due - 60)
        state = try JSONDecoder().decode(RedmineCalendarState.self, from: JSONEncoder().encode(state))
        XCTAssertFalse(poll(-1))
        XCTAssertEqual(snapshot.decisions["a"]?.next, due)
        XCTAssertTrue(poll(0))
        XCTAssertEqual(snapshot.decisions["a"]?.ticket?.attempt, 1)
        XCTAssertEqual(snapshot.decisions["a"]?.ticket?.occurrence.day, "2026-12-15")
    }

    func testCalendarDelayUsesMonotonicTimeOnlyForContendedSlot() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        var schedule = RedmineBackupSchedule()
        schedule.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
        try schedule.prepare(previous: .init(), now: due - 1)
        let id = UUID(), other = UUID()
        var state = RedmineCalendarState(creationID: id, revision: try XCTUnwrap(schedule.revision), lowerBound: due - 1)
        var snapshot = RedminePeriodicSnapshot(schedule: schedule)
        snapshot.sites["a"] = .init(status: .init(creationID: id), fullGeneration: UUID())
        snapshot.sites["b"] = .init(status: .init(creationID: other), fullGeneration: UUID())
        snapshot.decisions["a"] = state.evaluate(schedule, now: due, zone: .gmt, elapsed: 80, full: true, successStarted: nil)
        snapshot.decisions["b"] = snapshot.decisions["a"]
        var delay = DashboardModel.CalendarDelay()
        delay.observe(snapshot, elapsed: 80)
        delay.deferSave(id, at: 80)
        XCTAssertFalse(delay.due(id, at: 89))
        XCTAssertTrue(delay.due(other, at: 89))
        XCTAssertTrue(delay.due(id, at: 90))
        delay.observe(.init(schedule: schedule, lockBusy: true), elapsed: 91)
        XCTAssertFalse(delay.due(id, at: 100))
        snapshot.decisions["a"] = state.evaluate(schedule, now: due + 86400, zone: .gmt, elapsed: 100, full: true, successStarted: nil)
        delay.observe(snapshot, elapsed: 100)
        XCTAssertTrue(delay.due(id, at: 100))
        XCTAssertFalse(delay.due(other, at: 100))
        XCTAssertTrue(delay.due(other, at: 101))
    }

    func testCalendarLockOpenFailureDefersOnlyTheFailedTicket() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root, redmineOnly: true)
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        let schedule = try stack.updateRedmineBackupSchedule(now: { due - 1 }) {
            $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
        }
        // A directory in place of the lock file makes open fail before begin on every save.
        let parent = root.appending(path: "redmine")
        let site = Layout(root: parent.appending(path: "a"))
        for folder in [parent, site.root, site.run, site.run.appending(path: ".save.lock")] {
            try directory(folder, privateAccess: true)
        }
        let a = UUID(), b = UUID(), generation = UUID()
        var state = RedmineCalendarState(creationID: a, revision: try XCTUnwrap(schedule.revision), lowerBound: due - 1)
        var snapshot = RedminePeriodicSnapshot(schedule: schedule)
        snapshot.sites["a"] = .init(status: .init(creationID: a), fullGeneration: generation)
        snapshot.sites["b"] = .init(status: .init(creationID: b), fullGeneration: UUID())
        snapshot.decisions["a"] = state.evaluate(schedule, now: due, zone: .gmt, elapsed: 80, full: true, successStarted: nil)
        snapshot.decisions["b"] = snapshot.decisions["a"]
        let ticket = try XCTUnwrap(snapshot.decisions["a"]?.ticket)
        var delay = DashboardModel.CalendarDelay()
        func poll(_ elapsed: TimeInterval) -> [UUID] {
            delay.observe(snapshot, elapsed: elapsed)
            return [a, b].filter { delay.due($0, at: elapsed) }
        }
        func failFirst(_ elapsed: TimeInterval) {
            let result = Result {
                try stack.saveRedminePeriodically(id: "a", creationID: a, lastSuccess: nil,
                                                   fullGeneration: generation, ticket: ticket)
            }
            XCTAssertThrowsError(try result.get()) {
                XCTAssertEqual($0.localizedDescription, coreText("stack.cannot-open-local-root-run-init-set"))
            }
            delay.record(result, for: a, at: elapsed)
        }
        XCTAssertEqual(poll(80), [a, b])
        failFirst(80)
        XCTAssertEqual(poll(83), [b])
        XCTAssertEqual(delay.retryDelay(a, at: 83), 297)
        delay.observe(.init(schedule: schedule, lockBusy: true), elapsed: 90)
        XCTAssertEqual(poll(379), [b])
        XCTAssertEqual(poll(380), [a, b])
        failFirst(380)
        XCTAssertEqual(poll(383), [b])
        snapshot.decisions["a"] = state.evaluate(schedule, now: due + 86400, zone: .gmt, elapsed: 386, full: true, successStarted: nil)
        XCTAssertEqual(poll(386), [a, b])
        XCTAssertNil(delay.retryDelay(a, at: 386))
    }

    func testSnapshotContentionKeepsTomorrowsNextRunVisible() throws {
        let now = try Date("2026-12-14T03:00:00Z", strategy: .iso8601)
        let tomorrow = now + 23 * 3600
        var schedule = RedmineBackupSchedule()
        schedule.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
        try schedule.prepare(previous: .init(), now: now)
        var state = RedmineCalendarState(creationID: UUID(), revision: try XCTUnwrap(schedule.revision), lowerBound: now)
        let decision = state.evaluate(schedule, now: now, zone: .gmt, elapsed: 60, full: true, successStarted: nil)
        let blocked = RedminePeriodicSnapshot(schedule: schedule, lockBusy: true)
        var delay = DashboardModel.CalendarDelay()
        delay.observe(blocked, elapsed: 61)
        XCTAssertFalse(delay.deferred(state.creationID, at: 62))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, busy: blocked.lockBusy,
                                                  next: decision.next, now: now), .scheduled(tomorrow))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, busy: blocked.lockBusy,
                                                  next: decision.next, now: tomorrow), .waiting(.busy))
    }

    @MainActor
    func testSavingLANFromPreviousCreationCannotDisableReplacementLAN() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let settings = try stack.settings()
        try stack.createSite(id: "tracker", kind: .redmine)
        let previous = try XCTUnwrap(stack.dashboard()?.sites.first { $0.id == "tracker" })
        let remaining = try SiteRegistry(settings).sites.filter { $0.id != "tracker" }
        try encode(remaining, to: settings.sites)
        try stack.createSite(id: "tracker", kind: .redmine)
        let replacement = try stack.redmineContext("tracker")
        XCTAssertNotEqual(previous.redmineCreationID, replacement.creationId)
        for folder in [replacement.files.state, replacement.files.data, replacement.app] {
            try directory(folder, privateAccess: true)
        }
        var journal = try RedmineJournal(replacement, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473), locale: "ja")
        journal.stage = .complete
        journal.dataIdentity = try FolderIdentity(replacement.files.data)
        journal.savedLAN.enabled = true
        journal.savedLAN.automaticPort = 58474
        try writeRedminePrivate(Data(journal.token.utf8), to: replacement.app.appending(path: ".localweb-install"))
        try writeRedmineJournal(journal, context: replacement)

        let model = DashboardModel(stack: stack)
        var disabled = journal.savedLAN
        disabled.enabled = false
        model.configureRedmineLAN(previous, settings: disabled, input: nil)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.alertText, CreationMismatch().localizedDescription)
        XCTAssertTrue(try replacement.journal().savedLAN.enabled)

        let current = try XCTUnwrap(model.configuration?.sites.first { $0.id == "tracker" })
        model.configureRedmineLAN(current, settings: disabled, input: nil)
        await waitUntil { !model.busy }
        XCTAssertFalse(try replacement.journal().savedLAN.enabled)
    }

    @MainActor
    func testDatabaseObservationFailureDoesNotRestoreAnOldSetupRecord() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let preferences = stack.layout.config.appending(path: "db-admin.json")
        let marker = ["username": LocalStack.databaseAdminUsername, "configuredAt": 0] as [String: Any]
        try writeRedminePrivate(JSONSerialization.data(withJSONObject: ["results": [], "accounts": ["stack": marker]]), to: preferences)
        let fixture = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in
            throw LocalWebError("Observation failed")
        }, readDatabaseAdminStatus: { _, _ in fixture.read() })
        XCTAssertEqual(model.databaseAdminAccountState, .recorded)
        try removeIfPresent(preferences)
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertEqual(model.databaseAdminAccountState, .unconfigured)
        model.dashboardBecameActive()
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertNil(model.databaseAdminConnection)
        XCTAssertEqual(model.databaseAdminAccountState, .unverified)
    }

    @MainActor
    func testRedmineStopWithDatabaseKeptUsesFooterAndUnregistrationUsesAlert() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        let reason = coreText("dbAdmin.kept", "phpMyAdmin")
        model.showRedmineStopResult(.database(reason))
        XCTAssertEqual(model.message, reason)
        XCTAssertNil(model.alertText)

        let blocked = coreText("redmine.unregister-in-progress")
        model.showRedmineStopResult(.unregistration(blocked))
        XCTAssertEqual(model.alertText, blocked)
    }

    @MainActor
    func testManualRefreshSupersedesAutomaticObservation() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let entered = expectation(description: "observer entered")
        let release = DispatchSemaphore(value: 0)
        let finished = expectation(description: "observer returned")
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
            defer { finished.fulfill() }
            throw LocalWebError("obsolete observation")
        }, readDatabaseAdminStatus: { _, _ in throw LocalWebError("manual result") })
        model.dashboardBecameActive()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databaseAdminChecking)
        XCTAssertTrue(model.databasePanelChecking)
        model.refreshDatabaseAdmin()
        XCTAssertTrue(model.databasePanelChecking)
        await waitUntil { !model.databaseAdminChecking }
        XCTAssertEqual(model.databaseAdminMessage, "manual result")
        release.signal()
        await fulfillment(of: [finished], timeout: 3)
        await Task.yield()
        XCTAssertEqual(model.databaseAdminMessage, "manual result")
    }

    @MainActor
    func testPeriodicDatabaseObservationRequiresChangedServiceState() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readStatus: { _ in observations.stackStatus() },
                                   readDatabaseObservation: { _, _ in observations.read() })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        for _ in 0..<5 {
            let previous = model.status?.services.first?.checkedAt
            model.checkStatus()
            await waitUntil { model.status?.services.first?.checkedAt != previous }
            XCTAssertEqual(observations.calls, 1)
        }

        let entered = expectation(description: "changed service state observed")
        let release = DispatchSemaphore(value: 0)
        observations.setRunning()
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.checkStatus()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databasePanelChecking)
        XCTAssertNil(model.databaseAdminStatus)
        release.signal()
        await waitUntil { model.databaseAdminStatus?.databaseRunning == true && !model.databaseAdminChecking }
        let previous = model.status?.services.first?.checkedAt
        model.checkStatus()
        await waitUntil { model.status?.services.first?.checkedAt != previous }
        XCTAssertEqual(observations.calls, 2)
    }

    @MainActor
    func testPeriodicDatabaseObservationDetectsRedmineScopeChangeWhileMariaDBStaysRunning() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        try stack.createSite(id: "issues", kind: .redmine)
        let context = try stack.redmineContext("issues")
        for folder in [context.files.root, context.files.state, context.files.data, context.app] {
            try directory(folder, privateAccess: true)
        }
        var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0), locale: "ja")
        journal.stage = .complete
        journal.dataIdentity = try FolderIdentity(context.files.data)
        try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"))
        try writeRedmineJournal(journal, context: context)

        let observations = DatabaseObservationFixture()
        observations.setRunning()
        observations.setScope(.db)
        let model = DashboardModel(stack: stack, readStatus: { _ in observations.stackStatus() },
                                   readRedmineRuntime: { _, _ in observations.redmineRuntime() },
                                   readDatabaseObservation: { _, target in observations.read(target: target) })
        model.reloadPHP()
        await waitUntil { model.databaseAdminSites.count == 1 && !model.busy }
        let site = try XCTUnwrap(model.configuration?.sites.first { $0.id == "issues" })
        await waitUntil { model.redmineServiceState(site) == .databaseOnly }
        model.selectDatabaseAdminTarget(try XCTUnwrap(model.databaseAdminSites.first?.identity))
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus?.permissions?.scope == .db && !model.databaseAdminChecking }
        XCTAssertEqual(observations.calls, 1)

        observations.setScope(.full)
        model.checkStatus()
        await waitUntil { model.databaseAdminStatus?.permissions?.scope == .full && !model.databaseAdminChecking }
        XCTAssertEqual(model.databaseAdminState, .running)
        XCTAssertEqual(observations.calls, 2)
    }

    @MainActor
    func testAutomaticDatabaseObservationPreservesDisplayAndActions() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let model = DashboardModel(stack: stack, readDatabaseObservation: { _, _ in observations.read() })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        let label = model.databaseVerificationLabel
        let reasons = model.databaseActionReasons
        let account = model.databaseAdminConfigured
        func blocks() -> [String?] {
            [model.databaseStartBlock, model.databaseStopBlock, model.databaseAdminOpenBlock, model.databaseCloseBlock]
        }
        let before = blocks()
        XCTAssertNil(before[0])
        let entered = expectation(description: "foreground observation entered")
        let release = DispatchSemaphore(value: 0)
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.dashboardBecameActive()
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databaseAdminChecking)
        XCTAssertFalse(model.databasePanelChecking)
        XCTAssertFalse(model.databaseAdminUnavailable)
        XCTAssertFalse(model.databaseAdminInteractionLocked)
        XCTAssertEqual(model.databaseVerificationLabel, label)
        XCTAssertEqual(model.databaseActionReasons, reasons)
        XCTAssertEqual(model.databaseAdminConfigured, account)
        XCTAssertEqual(blocks(), before)
        release.signal()
        await waitUntil { !model.databaseAdminChecking }
    }

    @MainActor
    func testDatabaseObservationChecksAfterActionAndRetriesBusyOnNextPoll() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let observations = DatabaseObservationFixture()
        let busyReturned = expectation(description: "busy observation entered")
        let model = DashboardModel(stack: stack, readStatus: { _ in observations.stackStatus() },
                                   readDatabaseObservation: { _, _ in
            let status = observations.read()
            if observations.calls == 3 {
                busyReturned.fulfill()
                throw DatabaseObservationBusy()
            }
            return status
        })
        model.dashboardBecameActive()
        await waitUntil { model.databaseAdminStatus != nil && !model.databaseAdminChecking }
        let entered = expectation(description: "post-action observation entered")
        let release = DispatchSemaphore(value: 0)
        observations.onNextRead {
            entered.fulfill()
            _ = release.wait(timeout: .now() + 5)
        }
        model.start("missing")
        await fulfillment(of: [entered], timeout: 3)
        XCTAssertTrue(model.databasePanelChecking)
        XCTAssertTrue(model.databaseAdminUnavailable)
        release.signal()
        await waitUntil { !model.databaseAdminChecking && model.databaseAdminStatus != nil }

        model.dashboardBecameActive()
        await fulfillment(of: [busyReturned], timeout: 3)
        await waitUntil { model.databasePanelChecking }
        XCTAssertEqual(observations.calls, 3)

        model.checkStatus()
        await waitUntil { !model.databaseAdminChecking && model.databaseAdminStatus != nil }
        XCTAssertFalse(model.databasePanelChecking)
        XCTAssertEqual(observations.calls, 4)
    }

    @MainActor
    func testDashboardAndSiteOperationsLeaveDatabaseAdminIdle() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        try stack.createSite(id: "issues", kind: .redmine)
        try stack.createSite(id: "uninstalled", kind: .redmine)
        let context = try stack.redmineContext("issues")
        for folder in [context.files.root, context.files.state, context.files.data, context.app] {
            try directory(folder, privateAccess: true)
        }
        var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473), locale: "ja")
        journal.dataIdentity = try FolderIdentity(context.files.data)
        journal.stage = .complete
        try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"))
        try writeRedmineJournal(journal, context: context)
        let model = DashboardModel(stack: stack)
        var checks = 0
        var actions = 0
        let checking = model.$databaseAdminChecking.sink { if $0 { checks += 1 } }
        let working = model.$databaseAdminWorking.sink { if $0 { actions += 1 } }
        defer { checking.cancel(); working.cancel() }
        model.reloadPHP()
        await waitUntil { model.status != nil && !model.busy }
        let target = try XCTUnwrap(model.databaseAdminSites.first?.identity)
        XCTAssertEqual(target.id, "redmine:issues")
        model.selected = nil
        model.selectDatabaseAdminTarget(target)
        model.selected = "demo"
        model.selectDatabaseAdminTarget(.stack)
        model.checkStatus()
        XCTAssertEqual(model.databaseAdminConfigured, false)
        for action in [{ model.start("missing") }, { model.save("demo") }, { model.stop() },
                       { model.restore("demo", generation: UUID().uuidString.lowercased()) }] {
            action()
            await waitUntil { !model.busy }
        }
        XCTAssertEqual(checks, 0)
        XCTAssertEqual(actions, 0)
        XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".db-admin.lock")))
    }

    @MainActor
    func testSelectedRedmineGetsItsTargetWhenInstallationAppears() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        for id in ["pending", "manual", "other", "regular-selection"] {
            try stack.createSite(id: id, kind: .redmine)
        }
        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { !model.busy }

        model.selectSite("pending")
        XCTAssertTrue(model.launchChoice.redmine)
        XCTAssertNil(model.launchChoice.target)
        XCTAssertFalse(model.redmineLaunchAction(.start).enabled)
        XCTAssertFalse(model.redmineLaunchAction(.stop).enabled)

        let unrelated = try Self.installRedmineLaunchFixture("manual", in: stack)
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertNil(model.launchChoice.target)

        let expected = try Self.installRedmineLaunchFixture("pending", in: stack)
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.launchChoice.target, expected)
        XCTAssertEqual(model.launchChoice.name, "pending")
        XCTAssertEqual(DashboardModel(stack: stack).launchChoice.target, expected)

        model.selectSite("other")
        model.selectLaunchTarget(unrelated)
        _ = try Self.installRedmineLaunchFixture("other", in: stack)
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.launchChoice.target, unrelated)

        model.selectSite("regular-selection")
        model.selectSite("demo")
        model.selectLaunchMethod(nil)
        XCTAssertNil(model.launchChoice.target)
        _ = try Self.installRedmineLaunchFixture("regular-selection", in: stack)
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertNil(model.launchChoice.target)
    }

    @MainActor
    func testSuccessfulRedmineCreationAndImportsFollowTheNewSelection() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        model.selectLaunchMethod(.apachePHP)
        var created: DatabaseAdminTargetIdentity?
        model.createRedmine(id: "created", name: nil, locale: "ja",
                            readDependencies: { _ in .init(missingFormulas: [], reasons: []) },
                            provision: { stack in
            XCTAssertEqual(model.selected, "created")
            XCTAssertTrue(model.launchChoice.redmine)
            XCTAssertNil(model.launchChoice.target)
            XCTAssertFalse(model.redmineLaunchAction(.start).enabled)
            XCTAssertFalse(model.redmineLaunchAction(.stop).enabled)
            do { created = try Self.installRedmineLaunchFixture("created", in: stack) }
            catch { XCTFail(error.localizedDescription) }
        })
        await waitUntil { !model.busy }
        XCTAssertEqual(model.launchChoice.target, try XCTUnwrap(created))

        let report = try await model.importRedmine(nil, id: "imported", name: nil, retry: false,
                                                  cancellation: RedmineImportCancellation(), perform: { stack, _ in
            try stack.createSite(id: "imported", kind: .redmine)
            _ = try Self.installRedmineLaunchFixture("imported", in: stack)
            return RedmineImportReport()
        }, progress: { _ in })
        XCTAssertTrue(report.passed)
        XCTAssertEqual(model.selected, "imported")
        XCTAssertTrue(model.launchChoice.redmine)
        let imported = try stack.redmineContext("imported")
        XCTAssertEqual(model.launchChoice.target, .init(id: "redmine:imported", creationID: imported.creationId))

        model.importMAMPSite(folder: root, id: "mamp-imported", name: nil, php: nil, perform: { stack, _ in
            try stack.createSite(id: "mamp-imported", kind: .staticSite)
            return .init(url: URL(string: "http://127.0.0.1/")!, job: root, warnings: [])
        })
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.mampImportResult)
        XCTAssertEqual(model.selected, "mamp-imported")
        XCTAssertEqual(model.launchChoice.mode, .site)
        XCTAssertFalse(model.launchChoice.redmine)
    }

    private static func installRedmineLaunchFixture(_ id: String, in stack: LocalStack) throws -> DatabaseAdminTargetIdentity {
        let context = try stack.redmineContext(id)
        for folder in [context.files.root, context.files.state, context.files.data, context.app] {
            try directory(folder, privateAccess: true)
        }
        var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0), locale: "ja")
        journal.stage = .complete
        journal.dataIdentity = try FolderIdentity(context.files.data)
        try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"))
        try writeRedmineJournal(journal, context: context)
        return .init(id: "redmine:" + id, creationID: context.creationId)
    }

    @MainActor
    func testLaunchMethodRemembersInstallationAndOnlyControlsChosenSite() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        func install(_ id: String) throws -> RedmineContext {
            try stack.createSite(id: id, kind: .redmine)
            let context = try stack.redmineContext(id)
            for folder in [context.files.root, context.files.state, context.files.data, context.app] {
                try directory(folder, privateAccess: true)
            }
            var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0), locale: "ja")
            journal.stage = .complete
            journal.dataIdentity = try FolderIdentity(context.files.data)
            try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"))
            try writeRedmineJournal(journal, context: context)
            return context
        }
        let calls = RedmineMariaDBObservations()
        let model = DashboardModel(stack: stack, runRedmineControl: { id, action, creation in
            _ = await calls.record(id + "/" + action.rawValue + "/" + (creation?.uuidString ?? "missing"))
        })
        model.selectLaunchMethod(nil)
        XCTAssertNil(model.launchChoice.target)
        let first = try install("first")
        try stack.createSite(id: "pending", kind: .redmine)
        model.reloadPHP()
        await waitUntil { model.databaseAdminSites.count == 1 && !model.busy }
        XCTAssertNil(model.launchChoice.target)
        model.selectLaunchMethod(nil)
        XCTAssertEqual(model.launchChoice.target?.creationID, first.creationId)
        model.selectSite("first")
        model.selectSite("pending")
        XCTAssertEqual(model.selectedSite?.id, "pending")
        XCTAssertTrue(model.launchChoice.redmine)
        XCTAssertNil(model.launchChoice.target)
        XCTAssertNil(model.launchChoice.name)
        for action in [RedmineControl.start, .stop] {
            XCTAssertFalse(model.redmineLaunchAction(action).enabled)
            model.controlLaunchSite(action)
        }
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertNil(model.launchChoice.target, "A refresh must not choose the only other installation")
        XCTAssertTrue(calls.ids.isEmpty)
        model.selectSite("first")
        let remembered = DashboardModel(stack: stack)
        XCTAssertTrue(remembered.launchChoice.redmine)
        XCTAssertEqual(remembered.launchChoice.target, model.launchChoice.target)
        let independent = DashboardModel(stack: LocalStack(home: root.appending(path: "another-local-root")))
        XCTAssertFalse(independent.launchChoice.redmine)
        XCTAssertNil(independent.launchChoice.target)
        let second = try install("second")
        model.reloadPHP()
        await waitUntil { model.databaseAdminSites.count == 2 && !model.busy }
        let firstIdentity = DatabaseAdminTargetIdentity(id: "redmine:first", creationID: first.creationId)
        let secondIdentity = DatabaseAdminTargetIdentity(id: "redmine:second", creationID: second.creationId)
        model.selectLaunchMethod(.apachePHP)
        XCTAssertEqual(model.regularStartLabel, appText("dashboardView.start-htdocs"))
        model.selectSite("demo")
        XCTAssertFalse(model.launchChoice.redmine)
        XCTAssertEqual(model.launchChoice.mode, .site)
        XCTAssertEqual(model.launchChoice.target, firstIdentity)
        XCTAssertEqual(model.regularLaunchSite?.id, "demo")
        XCTAssertEqual(model.regularStartLabel, appText("dashboardView.start-site", "Save Fixture"))
        for identity in [firstIdentity, secondIdentity] {
            let id = String(identity.id.dropFirst("redmine:".count))
            model.selectSite(id)
            XCTAssertTrue(model.launchChoice.redmine)
            XCTAssertEqual(model.launchChoice.mode, .site)
            XCTAssertEqual(model.launchSite?.id, id)
            XCTAssertEqual(model.launchChoice.target, identity)
            XCTAssertEqual(model.redmineLaunchAction(.start).target, identity)
            XCTAssertEqual(model.redmineLaunchAction(.start).label, appText("redmine.start-site", model.launchSite?.name ?? ""))
            XCTAssertEqual(model.redmineLaunchAction(.stop).label, RedmineServicePresentation.stopLabel(site: model.launchSite?.name ?? "", retrying: false))
        }
        model.selectSite("demo")
        XCTAssertFalse(model.launchChoice.redmine)
        XCTAssertEqual(model.launchChoice.mode, .site)
        XCTAssertEqual(model.launchChoice.target, secondIdentity)
        XCTAssertEqual(model.regularLaunchSite?.id, "demo")
        XCTAssertTrue(calls.ids.isEmpty)

        model.selectLaunchMethod(nil)
        model.selectLaunchTarget(firstIdentity)
        model.selected = "second"
        model.checkStatus()
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertTrue(model.launchChoice.redmine)
        XCTAssertEqual(model.launchChoice.target, firstIdentity)
        model.selectLaunchMethod(.apache)
        model.selected = "first"
        model.checkStatus()
        model.reloadPHP()
        await waitUntil { !model.busy }
        XCTAssertFalse(model.launchChoice.redmine)
        XCTAssertEqual(model.launchChoice.mode, .apache)
        XCTAssertEqual(model.requestedMode, .apache)
        model.selectSite("second")
        XCTAssertEqual(model.launchChoice.target, secondIdentity)
        let preference = stack.home.appending(path: "dashboard-launch.json")
        try removeIfPresent(preference)
        let fresh = DashboardModel(stack: stack)
        fresh.reloadPHP()
        await waitUntil { fresh.databaseAdminSites.count == 2 && !fresh.busy }
        fresh.selectLaunchMethod(nil)
        XCTAssertNil(fresh.launchChoice.target)
        model.selectLaunchTarget(secondIdentity)
        model.selected = "first"
        model.selectLaunchMethod(.site)
        let firstSite = try XCTUnwrap(model.selectedRedmineStopSite)
        XCTAssertNil(model.regularLaunchSite)
        XCTAssertFalse(model.canStart(firstSite))
        XCTAssertEqual(firstSite.id, first.site.id)
        XCTAssertTrue(RedmineServicePresentation.stopLabel(site: firstSite.name, retrying: false).contains(firstSite.name))
        try directory(first.files.run, privateAccess: true)
        try encode(ServiceRecord(process: identity(getpid()), transition: nil, error: nil), to: first.files.record("mariadb"))
        await waitUntil(polling: model) { model.canControlRedmine(firstSite, action: .stop) }
        model.stopSelectedRedmine(firstSite)
        await waitUntil { !model.busy }
        let firstStop = "first/stop/" + first.creationId.uuidString
        XCTAssertEqual(calls.ids, [firstStop])
        try removeIfPresent(first.files.record("mariadb"))
        model.stop()
        XCTAssertTrue(model.busy)
        await waitUntil { !model.busy }
        XCTAssertEqual(calls.ids, [firstStop])
        model.focusDatabaseAdmin(firstSite)
        XCTAssertEqual(model.databaseAdminSelection, .init(id: "redmine:first", creationID: first.creationId))
        XCTAssertNotNil(model.databaseAdminFocus)
        model.selectDatabaseAdminTarget(.stack)
        model.selectLaunchMethod(nil)
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        XCTAssertNil(model.selectedRedmineStopSite)
        let site = try XCTUnwrap(model.launchSite)
        XCTAssertEqual(site.id, second.site.id)
        XCTAssertTrue(RedmineServicePresentation.stopLabel(site: site.name, retrying: false).contains(site.name))
        await waitUntil { model.canControlRedmine(site, action: .start) }
        model.controlLaunchSite(.start, expectedTarget: model.redmineLaunchAction(.start).target)
        await waitUntil { !model.busy }
        // A live child makes Stop available without publishing a real test site.
        try directory(second.files.run, privateAccess: true)
        try encode(ServiceRecord(process: identity(getpid()), transition: nil, error: nil), to: second.files.record("mariadb"))
        await waitUntil(polling: model) { model.canControlRedmine(site, action: .stop) }
        model.controlLaunchSite(.stop, expectedTarget: .init(id: "redmine:first", creationID: first.creationId))
        XCTAssertFalse(model.busy)
        model.controlLaunchSite(.stop, expectedTarget: model.redmineLaunchAction(.stop).target)
        await waitUntil { !model.busy }
        XCTAssertEqual(calls.ids, [firstStop, "second/start/" + second.creationId.uuidString,
                                   "second/stop/" + second.creationId.uuidString])
        try removeIfPresent(second.files.record("mariadb"))
        let settings = try stack.settings()
        var sites = try SiteRegistry(settings).sites
        sites.removeAll { $0.id == "second" }
        try encode(sites, to: settings.sites)
        model.reloadPHP()
        await waitUntil { model.databaseAdminSites.count == 1 && !model.busy }
        XCTAssertNil(model.launchSite)
        XCTAssertEqual(model.launchChoice.target, secondIdentity)
        model.controlRedmineSite(site, action: .stop)
        try FileManager.default.moveItem(at: second.files.root, to: root.appending(path: "previous-installation"))
        let replacement = try install("second")
        XCTAssertNotEqual(second.creationId, replacement.creationId)
        XCTAssertThrowsError(try stack.startRedmine(id: "second", expectedCreationID: second.creationId,
                                                    executable: root.appending(path: "unused"))) { XCTAssertTrue($0 is CreationMismatch) }
        XCTAssertThrowsError(try stack.startDatabaseService(target: secondIdentity.id, expectedIdentity: secondIdentity))
        XCTAssertThrowsError(try stack.stopDatabaseService(target: secondIdentity.id, expectedIdentity: secondIdentity))
        model.reloadPHP()
        await waitUntil { model.configuration?.sites.contains { $0.id == "second" } == true && !model.busy }
        XCTAssertNil(model.launchSite)
        XCTAssertEqual(model.launchChoice.target, secondIdentity)
        model.controlRedmineSite(site, action: .stop)
        model.controlLaunchSite(.start)
        XCTAssertEqual(calls.ids.count, 3)
    }

    @MainActor
    func testDatabaseAdminPickerKeepsInstalledAndUnavailableSelectedTargets() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let settings = try stack.settings()
        for id in ["issues", "missing"] { try stack.createSite(id: id, kind: .redmine) }
        let context = try stack.redmineContext("issues")
        for folder in [context.files.root, context.files.state, context.files.data, context.files.run, context.app] {
            try directory(folder, privateAccess: true)
        }
        let ports = RedminePorts(puma: 58471, web: 58472, databaseAdmin: 0)
        var journal = try RedmineJournal(context, ports: ports, locale: "ja")
        journal.dataIdentity = try FolderIdentity(context.files.data)
        journal.stage = .complete
        let marker = context.app.appending(path: ".localweb-install")
        try writeRedminePrivate(Data(journal.token.utf8), to: marker)
        try writeRedmineJournal(journal, context: context)
        let supervisor = context.files.record("supervisor-direct")
        let process = try XCTUnwrap(identity(getpid()))
        let record = ServiceRecord(process: process, transition: nil, error: nil)
        try encode(record, to: supervisor)
        try encode(record, to: context.files.record("puma"))
        try save(String(process.pid), to: context.files.pid("puma"))
        try encode(record, to: context.files.record("apache"))
        try save("1", to: context.files.pid("apache"))
        try encode(ServiceRecord(process: process, transition: nil, error: nil, dataDirectory: journal.dataIdentity),
                   to: context.files.record("mariadb"))
        try save(String(process.pid), to: context.files.pid("mariadb"))

        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { model.configuration != nil && !model.busy }
        let site = try XCTUnwrap(model.configuration?.sites.first { $0.id == "issues" })
        let target = DatabaseAdminTargetIdentity(id: "redmine:issues", creationID: context.creationId)
        await waitUntil { model.redmineServiceState(site) == .unavailable }
        let components = try XCTUnwrap(model.redmineComponents(site))
        XCTAssertEqual(RedmineServicePresentation(component: components.puma, fallback: .unavailable), .running)
        XCTAssertEqual(RedmineServicePresentation(component: components.apache, fallback: .unavailable), .unavailable)
        XCTAssertEqual(RedmineServicePresentation(component: components.mariaDB, fallback: .unavailable), .running)
        XCTAssertTrue(model.redmineServiceError(site)?.contains(coreText("redmine.supervisor-recovery")) == true)
        for action in [RedmineControl.start, .stop, .restart] {
            XCTAssertFalse(model.canControlRedmine(site, action: action))
        }
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, target])
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        XCTAssertEqual(try stack.databaseAdminTargets().map(\.id), ["stack", target.id])
        model.selected = "issues"
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        XCTAssertFalse(model.databaseAdminUnavailable)
        model.selectDatabaseAdminTarget(target)
        XCTAssertEqual(model.databaseAdminSelection, target)
        XCTAssertNil(model.databaseAdminSelectionReason)
        XCTAssertEqual(model.databaseAdminState, .running)
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        let verified = try XCTUnwrap(model.databaseAdminStatus)
        let permits = try XCTUnwrap(verified.permissions)
        XCTAssertEqual(permits.state, .unverified)
        XCTAssertEqual(model.databaseStartBlock, permits.startBlock)
        XCTAssertEqual(model.databaseStopBlock, permits.stopBlock)
        XCTAssertEqual(model.databaseAdminOpenBlock, verified.phpMyAdminBlock)
        XCTAssertEqual(model.databaseCloseBlock, verified.closePHPMyAdminBlock)
        XCTAssertEqual(Set(model.databaseActionReasons).count, model.databaseActionReasons.count)
        XCTAssertNotNil(model.databaseAdminPasswordBlock)
        model.selectDatabaseAdminTarget(.stack)
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        model.refreshDatabaseAdmin()
        XCTAssertTrue(model.databaseAdminUnavailable)
        model.selectDatabaseAdminTarget(target)
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .unverified)
        XCTAssertEqual(model.databaseAdminAccountState, .unverified)
        XCTAssertNil(model.databaseAdminConfigured)
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, target])
        model.selectDatabaseAdminTarget(target)
        model.selected = "demo"
        XCTAssertEqual(model.databaseAdminSelection, target)

        try removeIfPresent(supervisor)
        for service in ["puma", "apache", "mariadb"] {
            try removeIfPresent(context.files.record(service))
            try removeIfPresent(context.files.pid(service))
        }
        await waitUntil(polling: model) { model.databaseAdminState == .stopped }
        XCTAssertEqual(model.databaseAdminPasswordBlock, appText("databaseAdmin.check-first"))
        try encode(record, to: context.files.record("mariadb"))
        await waitUntil(polling: model) { model.databaseAdminState == .running }
        XCTAssertEqual(model.databaseAdminPasswordBlock, appText("databaseAdmin.check-first"))
        XCTAssertEqual(model.databaseAdminOpenBlock, appText("databaseAdmin.check-first"))
        try save("synthetic recovery marker", to: context.restoreJournal)
        await waitUntil(polling: model) { model.redmineServiceState(site) == .recoveryRequired }
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, target])
        XCTAssertNil(model.databaseAdminSelectionReason)
        XCTAssertEqual(model.databaseAdminPasswordBlock, coreText("redmine.restore-needs-recovery"))
        try removeIfPresent(context.restoreJournal)
        try removeIfPresent(context.files.record("mariadb"))

        try removeIfPresent(marker)
        await waitUntil(polling: model) { model.databaseAdminSelectionReason != nil }
        XCTAssertTrue(model.databaseAdminSites.isEmpty)
        XCTAssertEqual(model.databaseAdminSelection, target)
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, target])
        let ownershipReason = CreationMismatch().localizedDescription
        XCTAssertEqual(model.databaseAdminSelectionReason, ownershipReason)
        XCTAssertEqual(model.databaseUnavailableReason(site), appText("redmine.unverified-reason", ownershipReason))
        try writeRedminePrivate(Data(journal.token.utf8), to: marker)
        let launchd = RedmineLaunchd(agentDirectory: root, daemonDirectory: root) { args, _ in
            let label = args.last?.split(separator: "/").last ?? ""
            return CommandResult(code: 1, text: "Could not find service \"\(label)\"")
        }
        XCTAssertEqual(try stack.unregisterRedmine(id: "issues", launchd: launchd).stage, .unregistered)
        await waitUntil(polling: model) { model.databaseAdminSelectionReason == coreText("redmine.unregister-complete") }
        XCTAssertEqual(model.databaseAdminSelectionReason, coreText("redmine.unregister-complete"))
        XCTAssertEqual(model.databaseAdminSelection, target)

        let registered = try SiteRegistry(settings).sites
        try encode(registered.filter { $0.id != "issues" }, to: settings.sites)
        let missingReason = appText("databaseAdmin.missing-target")
        await waitUntil(polling: model) { model.databaseAdminSelectionReason == missingReason }
        XCTAssertEqual(model.databaseAdminSelectionReason, missingReason)
        XCTAssertEqual(model.databaseAdminSelection, target)
        model.openDatabaseAdmin()
        XCTAssertFalse(model.databaseAdminWorking)

        let client = settings.client
        try directory(client.deletingLastPathComponent())
        try save("""
            #!/bin/sh
            touch "$HOME/db-admin-called"
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        try encode(ServiceRecord(process: process, transition: nil, error: nil,
                                 dataDirectory: FolderIdentity(stack.layout.data)), to: stack.layout.record("mariadb"))
        XCTAssertThrowsError(try stack.openDatabaseAdmin(target: target.id, expectedIdentity: target))
        XCTAssertTrue(entryIsMissing(stack.home.appending(path: "db-admin-called")))
        try removeIfPresent(stack.layout.record("mariadb"))

        try removeIfPresent(context.files.root)
        try removeIfPresent(stack.home.appending(path: "redmine-unregistration/issues.json"))
        try stack.createSite(id: "issues", kind: .redmine, name: "Replacement")
        let newContext = try stack.redmineContext("issues")
        for folder in [newContext.files.root, newContext.files.state, newContext.files.data, newContext.app] {
            try directory(folder, privateAccess: true)
        }
        var newJournal = try RedmineJournal(newContext, ports: ports, locale: "ja")
        newJournal.dataIdentity = try FolderIdentity(newContext.files.data)
        newJournal.stage = .complete
        try writeRedminePrivate(Data(newJournal.token.utf8), to: newContext.app.appending(path: ".localweb-install"))
        try writeRedmineJournal(newJournal, context: newContext)
        let newTarget = DatabaseAdminTargetIdentity(id: target.id, creationID: newContext.creationId)
        await waitUntil(polling: model) { model.databaseAdminPickerTargets.contains(newTarget) }
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, newTarget, target])
        XCTAssertEqual(model.databaseAdminSelection, target)
        XCTAssertEqual(model.databaseAdminSelectionReason, appText("databaseAdmin.recreated-target"))
        XCTAssertThrowsError(try stack.openDatabaseAdmin(target: target.id, expectedIdentity: target)) {
            XCTAssertEqual($0.localizedDescription, coreText("dbAdmin.invalid-target"))
        }
        XCTAssertTrue(entryIsMissing(stack.home.appending(path: "db-admin-called")))
        XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
        model.selectDatabaseAdminTarget(newTarget)
        XCTAssertEqual(model.databaseAdminSelection, newTarget)
        XCTAssertNil(model.databaseAdminSelectionReason)
        model.selectDatabaseAdminTarget(.stack)
        XCTAssertEqual(model.databaseAdminPickerTargets, [.stack, newTarget])
        XCTAssertEqual(DashboardModel(stack: stack).databaseAdminSelection, .stack)
    }

    // Use a private real listener and native PID record for ownership checks. The SQL
    // client remains a fixture so the tests can count queries and simulate grant errors.
    @MainActor
    func testDatabaseAdminMonitorInvalidatesCachedStackStatusWithoutAdminCommands() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let client = try stack.settings().client
        try directory(client.deletingLastPathComponent())
        try save("""
            #!/bin/sh
            case "$(cat)" in
                'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
                'SELECT JSON_VALUE('*) echo account-check >> "$HOME/admin-commands"; printf '*%040d\n' 0 ;;
                'SELECT 1;') echo 1 ;;
                *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let record = stack.layout.record("mariadb")
        let process = try startDashboardTestDatabase(stack)
        defer { _ = signalOwned(process, SIGTERM) }
        let service = ServiceRecord(process: process, transition: nil, error: nil,
                                    dataDirectory: try FolderIdentity(stack.layout.data))
        try encode(service, to: record)
        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { !model.busy && model.status != nil }
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.databaseRunning, true)
        XCTAssertEqual(model.databaseAdminState, .running)
        XCTAssertNotNil(model.databaseAdminLastChecked)
        let commands = stack.home.appending(path: "admin-commands")
        let checked = try Data(contentsOf: commands)
        try removeIfPresent(record)
        model.checkStatus()
        await waitUntil { model.status?.services.first(where: { $0.service == "mariadb" })?.state == .stopped }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertEqual(model.databaseAdminState, .stopped)
        XCTAssertNotNil(model.databaseAdminLastChecked)
        XCTAssertEqual(try Data(contentsOf: commands), checked)
        XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .unverified)
        try encode(service, to: record)
        model.checkStatus()
        await waitUntil { model.status?.services.first(where: { $0.service == "mariadb" })?.alive == true }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertNotEqual(model.databaseAdminState, .stopped)
        XCTAssertEqual(try Data(contentsOf: commands), checked)
        XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
    }

    @MainActor
    func testPasswordSubmissionClearsBothFieldsAndKeepsErrorsInline() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        var draft = DatabaseAdminPasswordDraft()
        let secret = randomSecret()
        draft.password = secret
        draft.confirmation = randomSecret()
        model.submitDatabaseAdminPassword(&draft)
        XCTAssertFalse(model.databaseAdminWorking)
        XCTAssertNotNil(draft.validationError)
        draft.confirmation = secret
        model.submitDatabaseAdminPassword(&draft)
        XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
        XCTAssertTrue(model.databaseAdminWorking)
        await waitUntil { !model.databaseAdminWorking && !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.reason, coreText("dbAdmin.start-site-first"))
        XCTAssertEqual(model.databaseAdminGuidance?.next, "")
        XCTAssertNil(model.alertText)
    }

    @MainActor
    func testFirstSetupChangeAndConnectionDetailsForRunningTarget() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        XCTAssertEqual(chmod(stack.layout.config.path, 0o700), 0)
        let client = try stack.settings().client
        try directory(client.deletingLastPathComponent())
        try save("""
            #!/bin/sh
            statement=$(cat)
            case "$statement" in
            'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
            'SELECT JSON_VALUE('*)
                if [ -f "$HOME/fail-account-query" ]; then exit 1; fi
                if [ -f "$HOME/account" ]; then cat "$HOME/account"; fi ;;
            'SHOW GRANTS FOR CURRENT_USER;') echo "GRANT ALL PRIVILEGES ON *.* TO bootstrap WITH GRANT OPTION" ;;
            'CREATE OR REPLACE USER '*) printf '%s' "$statement" | sed -n "s/.* USING '\\(\\*[A-F0-9]*\\)'.*/\\1/p" > "$HOME/account" ;;
            *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let process = try startDashboardTestDatabase(stack)
        defer { _ = signalOwned(process, SIGTERM) }
        let model = DashboardModel(stack: stack)
        XCTAssertEqual(model.databaseAdminConfigured, false)
        model.openDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminStatus?.blocked, .unset)
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.next, appText("databaseAdmin.setup-guidance"))
        model.openDatabaseAdminSettings()
        XCTAssertEqual(model.panel, .databaseAdminSettings)
        for _ in 0..<2 {
            let secret = randomSecret()
            var draft = DatabaseAdminPasswordDraft(password: secret, confirmation: secret)
            model.submitDatabaseAdminPassword(&draft)
            XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
            await waitUntil { !model.databaseAdminUnavailable }
            XCTAssertEqual(model.databaseAdminConfigured, true)
            XCTAssertEqual(model.databaseAdminMessage, appText("databaseAdmin.password-saved"))
            let recorded = try String(contentsOf: stack.home.appending(path: "account"), encoding: .utf8)
            XCTAssertTrue(try recorded.trimmingCharacters(in: .newlines) == DatabaseAdminAccount.hash(secret))
        }
        model.showDatabaseAdminConnection()
        await waitUntil { !model.databaseAdminUnavailable }
        let connection = try XCTUnwrap(model.databaseAdminConnection)
        XCTAssertEqual(connection.username, DatabaseAdminAccount.username)
        XCTAssertEqual(connection.target.id, "stack")
        XCTAssertEqual(connection.socket, stack.layout.socket("mariadb"))
        XCTAssertTrue(connection.configured)
        XCTAssertTrue(try stack.databaseAdminDisplayPreferences().configured.contains("stack"))
        let displayModel = DashboardModel(stack: stack)
        var adminChecks = 0
        let observation = displayModel.$databaseAdminChecking.sink { if $0 { adminChecks += 1 } }
        defer { observation.cancel() }
        XCTAssertEqual(LocalStack.databaseAdminUsername, connection.username)
        XCTAssertNil(displayModel.databaseAdminConfigured)
        XCTAssertEqual(displayModel.databaseAdminAccountState, .recorded)
        displayModel.selectDatabaseAdminTarget(.init(id: "redmine:fixture", creationID: nil))
        XCTAssertEqual(displayModel.databaseAdminSelection, .stack)
        displayModel.selectDatabaseAdminTarget(.stack)
        XCTAssertNil(displayModel.databaseAdminConfigured)
        XCTAssertNil(displayModel.databaseAdminStatus)
        XCTAssertNil(displayModel.databaseAdminConnection)
        XCTAssertFalse(displayModel.databaseAdminWorking)
        XCTAssertEqual(adminChecks, 0)

        model.selectDatabaseAdminTarget(.init(id: "redmine:fixture", creationID: nil))
        XCTAssertEqual(model.databaseAdminSelection, .stack)
        XCTAssertEqual(model.databaseAdminConnection?.username, connection.username)
        model.selectDatabaseAdminTarget(.stack)
        XCTAssertEqual(model.databaseAdminConnection?.username, connection.username)

        // An account query failure must remove a previously confirmed account and
        // its connection details while retaining the local setup record.
        try save("", to: stack.home.appending(path: "fail-account-query"))
        model.refreshDatabaseAdmin()
        await waitUntil { !model.databaseAdminUnavailable }
        XCTAssertEqual(model.databaseAdminAccountState, .recorded)
        XCTAssertNil(model.databaseAdminConfigured)
        XCTAssertNil(model.databaseAdminConnection)

        // Refuse the socket administrator before any account change.
        try save("""
            #!/bin/sh
            case "$(cat)" in
            'SELECT @@datadir;') echo "$HOME/mariadb" ;;
            'SELECT @@socket,'*) printf '%s\\t%s\\t1\\n' "$HOME/run/mariadb.sock" "$HOME/run/mariadb.pid" ;;
            'SELECT COUNT('*SCHEMATA*) echo 1 ;;
            'SELECT JSON_VALUE('*) cat "$HOME/account" ;;
            *) exit 1 ;;
            esac
            """, to: client)
        XCTAssertEqual(chmod(client.path, 0o700), 0)
        let rejected = randomSecret()
        var draft = DatabaseAdminPasswordDraft(password: rejected, confirmation: rejected)
        model.submitDatabaseAdminPassword(&draft)
        await waitUntil { !model.databaseAdminUnavailable }
        let reason = Localization.text("dbAdmin.socket-admin-required", arguments: [])
        XCTAssertTrue(model.databaseAdminMessage?.contains(reason) == true)
        XCTAssertTrue(draft.password.isEmpty && draft.confirmation.isEmpty)
        XCTAssertNil(model.alertText)
    }

    @MainActor
    func testDatabaseAdminGuidanceForBlockedStates() throws {
        func status(_ block: DatabaseAdminBlock?, kind: SiteKind = .wordpress,
                    compatibility: DatabaseAdminCompatibility = .untested) -> DatabaseAdminStatus {
            .init(connection: .init(target: .init(id: kind == .redmine ? "redmine:demo" : "stack", name: "Demo"),
                                    socket: URL(fileURLWithPath: "/synthetic"), username: DatabaseAdminAccount.username,
                                    configured: true, instructions: ""),
                  databaseRunning: block != .databaseStopped,
                  phpMyAdminVersion: "5.2.3", phpMyAdminInstalled: block != .distributionMissing,
                  phpOptions: [DatabaseAdminPHP(series: "8.3", version: "8.3.1", fpm: URL(fileURLWithPath: "/fake"),
                                                compatibility: compatibility, reasons: [], lastResult: nil, lastError: nil)],
                  selectedPHP: "8.3", instanceTarget: nil, instanceRunning: false, instanceURL: nil,
                  blocked: block)
        }
        XCTAssertNil(DatabaseAdminPresentation.guidance(status: nil))
        let cases: [(DatabaseAdminBlock, SiteKind, String)] = [
            (.unset, .staticSite, appText("databaseAdmin.setup-guidance")),
            (.databaseStopped, .wordpress, appText("databaseAdmin.start-db-guidance")),
            (.databaseStopped, .redmine, appText("databaseAdmin.start-db-guidance")),
            (.accountUnavailable, .redmine, DatabaseAdminBlock.accountUnavailable.nextAction),
            (.databaseUnresponsive, .wordpress, DatabaseAdminBlock.databaseUnresponsive.nextAction),
            (.distributionMissing, .wordpress, DatabaseAdminBlock.distributionMissing.nextAction),
            (.phpMissing, .wordpress, DatabaseAdminBlock.phpMissing.nextAction),
            (.incompatible, .wordpress, DatabaseAdminBlock.incompatible.nextAction),
            (.requirementsUnavailable, .wordpress, DatabaseAdminBlock.requirementsUnavailable.nextAction)
        ]
        for (block, kind, next) in cases {
            let guidance = try XCTUnwrap(DatabaseAdminPresentation.guidance(status: status(block, kind: kind)))
            XCTAssertEqual(guidance.reason, block.reason)
            XCTAssertEqual(guidance.next, next)
        }
        let failed = try XCTUnwrap(DatabaseAdminPresentation.guidance(status: status(nil, compatibility: .startupError)))
        XCTAssertEqual(failed.reason, DatabaseAdminCompatibility.startupError.label)
        XCTAssertEqual(failed.next, appText("databaseAdmin.retry"))
        XCTAssertNil(DatabaseAdminPresentation.guidance(status: status(nil)))
    }

    @MainActor
    func testDatabaseAdminFailureAndProgressStayWithinItsPanel() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let settings = try stack.settings()
        let siteID = "static"
        try directory(settings.htdocs.appending(path: siteID))
        try encode([Site(id: siteID, name: "Static fixture", path: siteID, kind: .staticSite, database: nil)],
                   to: settings.sites)
        let model = DashboardModel(stack: stack)
        model.reloadPHP()
        await waitUntil { model.status != nil }
        XCTAssertNil(model.databaseAdminStatus)
        XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".db-admin.lock")))
        let site = try XCTUnwrap(model.selectedSite)
        let siteError = model.siteError(site)
        let canStart = model.canStart(site)
        XCTAssertTrue(canStart)

        model.openDatabaseAdmin()
        XCTAssertTrue(model.databaseAdminWorking)
        XCTAssertFalse(model.busy)
        XCTAssertNil(model.operation)
        XCTAssertEqual(model.canStart(site), canStart)
        await waitUntil { !model.databaseAdminWorking && !model.databaseAdminChecking }
        XCTAssertNil(model.databaseAdminMessage)
        XCTAssertEqual(model.databaseAdminGuidance?.reason, coreText("dbAdmin.start-site-first"))
        XCTAssertEqual(model.siteError(site), siteError)
        XCTAssertEqual(model.canStart(site), canStart)
        XCTAssertNil(model.alertText)
        XCTAssertNil(model.message)
        XCTAssertNil(model.statusError)

        let previousCheck = model.apache?.checkedAt
        var adminChecks = 0
        let observation = model.$databaseAdminChecking.sink { if $0 { adminChecks += 1 } }
        defer { observation.cancel() }
        model.checkStatus()
        await waitUntil { model.apache?.checkedAt != previousCheck }
        XCTAssertEqual(adminChecks, 0)
    }

    @MainActor
    func testRedmineOperationsAreSerializedAndReportErrorsForTheTargetSite() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try stack.createSite(id: "tracker", kind: .redmine)
        try stack.createSite(id: "helpdesk", kind: .redmine)
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })
        model.reloadSites()
        await waitUntil { !model.busy }
        let sites = try XCTUnwrap(model.configuration?.sites)
        let tracker = try XCTUnwrap(sites.first { $0.id == "tracker" })
        let helpdesk = try XCTUnwrap(sites.first { $0.id == "helpdesk" })
        await waitUntil { model.redmineServiceState(tracker) == .installRequired }

        model.controlRedmine(tracker.id, action: .start)
        XCTAssertEqual(model.operation, appText("redmine.start"))
        model.controlRedmine(tracker.id, action: .restart)
        model.controlRedmine(helpdesk.id, action: .stop)
        XCTAssertEqual(model.operation, appText("redmine.start"))
        await waitUntil { !model.busy }
        let message = try XCTUnwrap(model.redmineServiceError(tracker))
        XCTAssertEqual(model.alertText, message)
        XCTAssertEqual(message.components(separatedBy: appText("redmine.logs")).count, 2)
        XCTAssertNil(model.redmineServiceError(helpdesk))
        XCTAssertFalse(model.canControlRedmine(helpdesk, action: .stop))
    }

    @MainActor
    func testRedmineControlObservesOnlyItsMariaDBAndDiscardsLateResults() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try stack.createSite(id: "tracker", kind: .redmine)
        try stack.createSite(id: "helpdesk", kind: .redmine)
        let start = AsyncStream<Void>.makeStream()
        let stop = AsyncStream<Void>.makeStream()
        let stopObservation = AsyncStream<Void>.makeStream()
        let lateObservation = AsyncStream<Void>.makeStream()
        defer {
            start.continuation.finish()
            stop.continuation.finish()
            stopObservation.continuation.finish()
            lateObservation.continuation.finish()
        }
        let observations = RedmineMariaDBObservations()
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        }, readRedmineMariaDB: { _, id in
            switch await observations.record(id) {
            case 1: return true
            case 2:
                // Keep this read in flight even after cancellation to exercise late delivery.
                await Task.detached {
                    for await _ in lateObservation.stream {}
                }.value
                return true
            case 3:
                for await _ in stopObservation.stream {}
                return true
            case 4: throw CocoaError(.fileReadUnknown)
            default: return false
            }
        }, runRedmineControl: { _, action, _ in
            for await _ in action == .start ? start.stream : stop.stream {}
        })
        model.reloadSites()
        await waitUntil { !model.busy }
        let sites = try XCTUnwrap(model.configuration?.sites)
        let tracker = try XCTUnwrap(sites.first { $0.id == "tracker" })
        let helpdesk = try XCTUnwrap(sites.first { $0.id == "helpdesk" })
        await waitUntil { model.redmineMariaDBState(tracker) == .stopped && model.redmineMariaDBState(helpdesk) == .stopped }

        model.controlRedmine(tracker.id, action: .start)
        XCTAssertEqual(model.redmineServiceState(tracker), .starting)
        XCTAssertEqual(model.redmineMariaDBState(tracker), .checking)
        await waitUntil { model.redmineMariaDBState(tracker) == .running }
        XCTAssertEqual(model.redmineServiceState(tracker), .starting)
        XCTAssertEqual(model.redmineMariaDBState(helpdesk), .stopped)
        await waitUntil { observations.ids.count >= 2 }
        start.continuation.finish()
        await waitUntil { !model.busy && model.redmineServiceState(tracker) == .installRequired }

        model.controlRedmine(tracker.id, action: .stop)
        XCTAssertEqual(model.redmineServiceState(tracker), .stopping)
        XCTAssertEqual(model.redmineMariaDBState(tracker), .checking)
        await waitUntil { observations.ids.count >= 3 }
        lateObservation.continuation.finish()
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(model.redmineMariaDBState(tracker), .checking)
        XCTAssertEqual(observations.ids.count, 3)

        stopObservation.continuation.finish()
        await waitUntil { model.redmineMariaDBState(tracker) == .running }
        await waitUntil { model.redmineMariaDBState(tracker) == .checking }
        await waitUntil { model.redmineMariaDBState(tracker) == .stopped }
        XCTAssertEqual(model.redmineServiceState(tracker), .stopping)

        stop.continuation.finish()
        await waitUntil { !model.busy && model.redmineServiceState(tracker) == .installRequired }
        try await Task.sleep(for: .milliseconds(1100))
        XCTAssertEqual(model.redmineMariaDBState(tracker), .stopped)
        XCTAssertEqual(observations.ids, Array(repeating: tracker.id, count: 5))
    }

    @MainActor
    private final class RedmineMariaDBObservations {
        private(set) var ids: [String] = []

        func record(_ id: String) -> Int {
            ids.append(id)
            return ids.count
        }
    }

    @MainActor
    func testMAMPImportWarnsOncePerFailedAttempt() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root.appending(path: "local")))
        var warnings = 0
        let observation = model.$showsMAMPImportWarning.sink { if $0 { warnings += 1 } }
        defer { observation.cancel() }

        for attempt in 1...2 {
            model.importMAMPSite(folder: root.appending(path: "missing"), id: "demo", name: nil, php: nil)
            await waitUntil { !model.busy }
            XCTAssertEqual(warnings, attempt)
            XCTAssertTrue(model.showsMAMPImportWarning)
            XCTAssertNil(model.alertText)
            XCTAssertNil(model.mampImportResult)
            XCTAssertFalse(model.mampImportError?.contains("MySQLのバージョンを検出できませんでした。") == true)
            XCTAssertFalse(model.mampImportError?.contains("The MySQL server version could not be detected.") == true)
            model.showsMAMPImportWarning = false
            XCTAssertNotNil(model.mampImportError)
            XCTAssertEqual(warnings, attempt)
        }
    }

    @MainActor
    func testRestoreButtonAllowsVerifiedGenerationDespiteOtherHistoryIssues() {
        let stack = LocalStack(home: FileManager.default.temporaryDirectory.appending(path: UUID().uuidString))
        let model = DashboardModel(stack: stack)
        var entry = GenerationSummary(id: "good", createdAt: Date(), host: "test", parent: nil)
        func info(pending: Bool) -> SiteGenerations {
            SiteGenerations(local: nil, unsaved: false, pending: pending, newer: false, branched: false,
                            issues: ["incomplete sibling"], blocked: nil, entries: [entry])
        }
        XCTAssertTrue(model.canRestore(entry, in: info(pending: false)))
        XCTAssertFalse(model.canRestore(entry, in: info(pending: true)))
        entry.pruned = true
        XCTAssertFalse(model.canRestore(entry, in: info(pending: false)))
    }

    @MainActor
    func testOpenSettingsLeavesExistingPresentationsIntact() {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        let model = DashboardModel(stack: LocalStack(home: root))
        var presentations: [DashboardModel.Panel?] = []
        let observation = model.$panel.sink { presentations.append($0) }
        defer { observation.cancel() }

        model.openSettings()
        model.openSettings()
        XCTAssertEqual(presentations, [nil, .settings])
        model.panel = nil

        for other in [DashboardModel.Panel.diagnostics, .createSite, .importMAMP] {
            model.panel = other
            model.openSettings()
            XCTAssertEqual(model.panel, other)
        }
        model.panel = nil
        // Help has its own window and no longer occupies a dashboard presentation.
        model.openSettings()
        XCTAssertEqual(model.panel, .settings)
        model.panel = nil
        model.alertText = "An existing alert"
        model.openSettings()
        XCTAssertNil(model.panel)
        XCTAssertEqual(model.alertText, "An existing alert")
    }

    @MainActor
    func testOpenSettingsWhileBusy() async {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root))
        model.showConnection("missing")
        XCTAssertTrue(model.busy)
        model.openSettings()
        XCTAssertNil(model.panel)
        await waitUntil { !model.busy }
        model.alertText = nil
        model.openSettings()
        XCTAssertEqual(model.panel, .settings)
    }

    @MainActor
    func testCreateReviewDeleteAndLoadConnection() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let shared = root.appending(path: "shared")
        let settings = Settings(sharedRoot: canonical(shared), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        let databaseSite = Site(id: "php", name: "PHP", path: "php", kind: .php, database: "lw_php", php: "8.3")
        try encode([databaseSite], to: settings.sites)
        let password = randomSecret()
        try encode(Accounts(admin: randomSecret(), monitor: randomSecret(), sites: ["php": password]), to: layout.account)
        try save("fixture", to: siteConfig("php", layout: layout))
        let model = DashboardModel(stack: stack)

        model.selectLaunchMethod(.apachePHP)
        model.createSite(id: "demo", name: "Demo", path: nil, kind: .staticSite, php: nil,
                         database: false, existingFolder: false, wordpress: nil)
        XCTAssertNotNil(model.operation)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.selected, "demo")
        XCTAssertEqual(model.launchChoice.mode, .site)
        XCTAssertFalse(model.launchChoice.redmine)
        XCTAssertEqual(model.message, "サイトを作成しました（demo）")

        model.reviewDeletion("demo")
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertNotNil(review.trashFolder)
        XCTAssertTrue(review.keepFolder.keeps.contains { $0.contains("demo") })
        model.deleteSite(review, trashFolder: false)
        await waitUntil { !model.busy }
        XCTAssertNil(model.deleteReview)
        XCTAssertEqual(model.configuration?.sites.map(\.id), ["php"])
        XCTAssertEqual(model.message, "サイトを削除しました（demo）")
        XCTAssertTrue(FileManager.default.fileExists(atPath: settings.htdocs.appending(path: "demo").path))

        model.showConnection("php")
        await waitUntil { !model.busy }
        let connection = try XCTUnwrap(model.connectionInfo?.connection)
        XCTAssertEqual(connection.user, "lw_php")
        XCTAssertTrue(connection.password == password)
        XCTAssertEqual(connection.host, "localhost:\(connection.socket)")
        model.showConnection("missing")
        await waitUntil { !model.busy }
        XCTAssertTrue(model.alertText?.contains("見つかりません") == true)
    }

    @MainActor
    func testWordPressDeletionReviewCanBeClosedAndExplainsUnavailableFolder() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data,
                       stack.layout.state, stack.layout.staging, stack.layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: stack.layout.settings)
        let site = Site(id: "demo", name: "Demo", path: "blog", kind: .wordpress, database: nil, php: "8.3")
        try encode([site], to: settings.sites)
        let folder = settings.htdocs.appending(path: site.path)
        let marker = folder.appending(path: "wp-config.php")
        try directory(folder)
        try save("fixture", to: marker)
        let model = DashboardModel(stack: stack)
        let registry = try Data(contentsOf: settings.sites)
        let identity = try FolderIdentity(folder)
        let stateBefore = try fs.contentsOfDirectory(atPath: stack.layout.state.path)

        model.reviewDeletion(site.id)
        await waitUntil { !model.busy }
        let review = try XCTUnwrap(model.deleteReview)
        XCTAssertTrue(review.keepFolder.isWordPress)
        XCTAssertTrue(review.trashFolder?.removes.contains { $0.contains(folder.path) } == true)
        XCTAssertFalse(review.keepFolder.removes.contains { $0.contains(folder.path) })
        XCTAssertTrue(review.trashFolder?.keeps.isEmpty == true)
        XCTAssertFalse(review.keepFolder.keeps.isEmpty)
        model.deleteReview = nil // The confirmation panel's Close action.
        XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: stack.layout.state.path), stateBefore)
        XCTAssertEqual(try FolderIdentity(folder), identity)

        let elsewhere = root.appending(path: "elsewhere")
        try fs.moveItem(at: marker, to: elsewhere)
        for reason in ["WordPress のフォルダと確認できません", "フォルダが存在しません"] {
            model.reviewDeletion(site.id)
            await waitUntil { !model.busy }
            let review = try XCTUnwrap(model.deleteReview)
            XCTAssertTrue(review.keepFolder.isWordPress)
            XCTAssertNil(review.trashFolder)
            XCTAssertTrue(review.keepFolder.keeps.contains { $0.contains(reason) })
            model.deleteReview = nil
            if !entryIsMissing(folder) { try fs.moveItem(at: folder, to: root.appending(path: "retained")) }
        }
    }

    @MainActor
    func testCancelEnvironmentSwitchClearsPendingWarning() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        try directory(root)
        let current = root.appending(path: "local")
        let target = root.appending(path: "missing")
        let file = root.appending(path: "preferences.json")
        try encode(["active": current, "pending": target], to: file)
        let preferences = LocalEnvironmentPreferences(file: file, defaultHome: current)
        let environment = preferences.prepareForLaunch()
        let model = DashboardModel(stack: LocalStack(home: environment.current),
                                   environmentPreferences: preferences, environment: environment)
        XCTAssertNotNil(model.environmentWarning)
        XCTAssertNotNil(model.pendingEnvironment)

        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }

        XCTAssertNil(model.environmentWarning)
        XCTAssertNil(model.pendingEnvironment)
        XCTAssertNil(preferences.resolve().pending)
    }

    @MainActor
    func testEnvironmentErrorsAreInlineAndStaleCancellationRefreshesChoice() async throws {
        let root = URL(fileURLWithPath: "/private/tmp", isDirectory: true).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let current = root.appending(path: "a")
        let first = root.appending(path: "b")
        let latest = root.appending(path: "c")
        for folder in [current, first, latest] { try directory(folder) }
        let preferences = LocalEnvironmentPreferences(file: root.appending(path: "prefs.json"), defaultHome: current)
        let model = DashboardModel(stack: LocalStack(home: current), environmentPreferences: preferences,
                                   environment: preferences.resolve())

        model.scheduleEnvironment(current)
        await waitUntil { !model.busy }
        XCTAssertNotNil(model.environmentError)
        XCTAssertNil(model.alertText)

        model.scheduleEnvironment(first)
        XCTAssertNil(model.environmentError)
        await waitUntil { !model.busy }
        XCTAssertEqual(model.pendingEnvironment?.path, canonical(first).path)

        try preferences.schedule(latest, from: current)
        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }
        XCTAssertEqual(model.pendingEnvironment?.path, canonical(latest).path)
        XCTAssertEqual(model.environmentError, appText("environment.pending-changed"))
        XCTAssertNil(model.alertText)

        model.cancelEnvironmentSwitch()
        await waitUntil { !model.busy }
        XCTAssertNil(model.environmentError)
        XCTAssertNil(model.pendingEnvironment)
    }

    @MainActor
    func testTopStopPublishesStoppedPendingDatabaseThenQuitDoesNotSaveAgain() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })

        model.stop()
        await waitUntil { !model.busy }
        XCTAssertNil(model.alertText)
        XCTAssertTrue(model.message?.contains(id) == true)
        XCTAssertTrue(model.message?.contains("同期の完了は未確認") == true)
        XCTAssertEqual(try store.state().generation, id)
        XCTAssertNil(try store.state().pending)
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              showSaveReport: { XCTFail("Unexpected second save: \($0)") },
                              choose: { XCTFail($0); return .cancel })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(try store.scan().heads, [id])
    }

    @MainActor
    func testRestoreRecoveryResultsAndDisplayPaths() async throws {
        let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: base).appending(path: "recovery-" + UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let path = URL(fileURLWithPath: "/Users").appending(path: "synthetic/Library/logs/bundler.log").path
        for fails in [true, false] {
            let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true), runRedmineControl: { _, action, _ in
                XCTAssertEqual(action, .recover)
                if fails { throw LocalWebError(StoredMessage("redmine.bundler-failed", path)) }
            })
            model.restoreRedmine("missing", generation: UUID(), key: nil)
            await waitUntil { !model.busy }
            let original = try XCTUnwrap(model.restoreProgress?.failure)
            model.alertText = nil
            model.controlRedmine("missing", action: .recover)
            await waitUntil { !model.busy }
            XCTAssertEqual(model.restoreProgress?.failure, original)
            let recovery = try XCTUnwrap(model.restoreProgress?.recovery)
            if fails {
                XCTAssertEqual(recovery, .failed(.dependencies))
                XCTAssertTrue(recovery.summary(required: false).contains(appText("restore.cause.dependencies")))
                XCTAssertFalse(recovery.summary(required: true).contains(path))
                let alert = try XCTUnwrap(model.alertText)
                XCTAssertTrue(alert.contains("~/Library/logs/bundler.log"))
                XCTAssertEqual(alert, model.message)
                XCTAssertFalse(alert.contains(path))
            } else {
                XCTAssertEqual(recovery, .returned)
                XCTAssertEqual(recovery.summary(required: false), appText("restore.recovered"))
                XCTAssertEqual(recovery.summary(required: true), appText("restore.outcome.recoveryNeeded"))
                XCTAssertEqual(recovery.summary(required: nil), appText("restore.recoveryUnverified"))
                XCTAssertNil(model.message)
            }
        }
    }

    @MainActor
    func testRestoreProgressGuardsAndQuitWaitForImport() async throws {
        let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: base).appending(path: "import-" + UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true))
        model.panel = .createSite
        model.migrateRedmine(root.appending(path: "missing.json"), id: "copy", name: nil, key: nil, withoutKey: false)
        let operation = try XCTUnwrap(model.restoreProgress?.id)
        XCTAssertTrue(model.busy)
        model.restoreRedmine("other", generation: UUID(), key: nil)
        model.closeRestore(operation)
        XCTAssertEqual(model.restoreProgress?.id, operation)
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                waitForPreparationFrame: {
                    XCTAssertNil(model.panel)
                    XCTAssertNotNil(model.quitProgressLabel)
                    model.recordQuitPreparationFrame()
                }, choose: { XCTFail($0); return .cancel })
        }
        XCTAssertTrue(allowed)
        XCTAssertNil(model.operation)
        XCTAssertEqual(model.restoreProgress?.failure, .unchangedBeforeSwitch)
        XCTAssertEqual(model.restoreProgress?.state(.prepare), .failed)
        model.closeRestore(operation)
        XCTAssertNil(model.restoreProgress)
    }

    @MainActor
    func testOperationQuitWaitsForPeriodicCleanupBeforeRetry() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true))
        let creation = UUID()
        let started = expectation(description: "periodic worker")
        let save = Task {
            await model.runScheduledSave("tracker", creation: creation) { token, reporter in
                XCTAssertFalse(Thread.isMainThread)
                let trace = RestoreTrace(reporter)
                trace.start(.saveCheck, plan: RestoreStep.save)
                trace.saving(.pauseRedmine)
                started.fulfill()
                guard eventually(seconds: 5, { token.requested }) else {
                    XCTFail("Did not forward cancellation")
                    return nil
                }
                trace.saving(.resumeRedmine)
                trace.saving(.cleanUp)
                throw RedmineBackupCause.cancelled.error
            }
        }
        await fulfillment(of: [started], timeout: 3)
        XCTAssertEqual(model.scheduledSaveSite, "tracker")
        model.selected = "other"
        XCTAssertEqual(model.saves["tracker"]?.creationID, creation)
        XCTAssertNil(model.saves["other"])
        XCTAssertNil(model.alertText)
        var offeredRetry = false
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, waitForPreparationFrame: {
                XCTAssertTrue(model.canCancelQuitSave)
                XCTAssertEqual(model.quitWaitingFor, "tracker")
                model.cancelQuitSave()
                XCTAssertTrue(model.cancellingSave)
            }, choose: { message in
                XCTAssertEqual(model.saves["tracker"]?.current, .cleanUp)
                XCTAssertEqual(message, coreText("redmine.backup-cancelled"))
                offeredRetry = true
                return .retry
            })
        }
        _ = await save.value
        XCTAssertTrue(offeredRetry)
        XCTAssertTrue(allowed)
        XCTAssertEqual(model.quitState, .finished)
    }

    @MainActor
    func testRedmineQuitDisplaysSavingBeforeIgnoringRepeatedRequests() async throws {
        let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/private/tmp"
        let root = URL(fileURLWithPath: base).appending(path: "quit-" + UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true))
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              waitForPreparationFrame: {
                XCTAssertEqual(model.quitProgressLabel, appText("redmine.quit-saving"))
                model.recordQuitPreparationFrame()
            }, choose: { XCTFail($0); return .cancel })
            XCTAssertEqual(model.quitProgressLabel, appText("redmine.quit-saving"))
            for _ in 0..<3 {
                model.requestQuit(completion: { _ in XCTFail("Duplicate termination reply") },
                                  choose: { _ in XCTFail("Duplicate quit alert"); return .cancel })
            }
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(model.quitState, .finished)
    }

    @MainActor
    func testQuitShowsPreparationBeforeWaitingForPendingOperation() async throws {
        let (root, stack, _, _) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let locked = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let gate = Task.detached {
            try stack.locked {
                locked.signal()
                release.wait()
            }
        }
        XCTAssertEqual(locked.wait(timeout: .now() + 2), .success)
        let model = DashboardModel(stack: stack)
        model.stop()
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              waitForPreparationFrame: {
                XCTAssertEqual(model.quitState, .preparing)
                XCTAssertNotNil(model.operation)
                model.recordQuitPreparationFrame()
                release.signal()
            }, choose: { XCTFail($0); return .cancel })
            XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.preparing-to-quit"))
            model.requestQuit(completion: { _ in XCTFail("Duplicate quit attempted a second shutdown") },
                              choose: { _ in XCTFail("Duplicate quit showed an alert"); return .cancel })
        }
        try await gate.value
        XCTAssertTrue(allowed)
    }

    private func pendingQuitFixture() throws -> (URL, LocalStack, GenerationStore, String) {
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/private/tmp")
            .appending(path: "dq-" + UUID().uuidString.prefix(8))
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        let site = Site(id: "demo", name: "Save Fixture", path: "demo", kind: .php, database: "lw_demo", php: "8.3",
                        creationId: UUID())
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs, store.folder] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        let id = UUID().uuidString.lowercased()
        try save("pending archive", to: store.staged(id))
        let digest = try fileDigest(store.staged(id))
        let pending = Generation(site: site.id, database: "lw_demo", id: id, parent: nil, sha256: digest.sha256,
                                 size: digest.size, createdAt: Date(), host: "Test", product: "MariaDB", version: "11.8",
                                 appVersion: LocalStack.version, complete: true, creationId: site.creationId)
        try store.write(GenerationState(pending: pending))
        return (root, stack, store, id)
    }

    @MainActor
    func testQuitDisplaysSavingBeforePublicationAndRetriesAfterFailure() async throws {
        let (root, stack, store, id) = try pendingQuitFixture()
        defer { try? removeIfPresent(root) }
        let model = DashboardModel(stack: stack)
        var displayed: [QuitState] = []
        var choices = 0
        let allowed = await withCheckedContinuation { continuation in
            XCTAssertEqual(chmod(store.folder.path, 0o500), 0)
            model.requestQuit(completion: { continuation.resume(returning: $0) }, displayProgress: {
                displayed.append(model.quitState)
                if model.quitState == .saving {
                    XCTAssertEqual(model.quitProgressLabel, appText("dashboardModel.saving-site-before-quit", "Save Fixture"))
                    XCTAssertFalse(FileManager.default.fileExists(atPath: store.archive(id).path))
                }
            }, choose: { _ in
                choices += 1
                XCTAssertEqual(model.quitState, .failed)
                XCTAssertNil(model.quitProgressLabel)
                XCTAssertEqual(chmod(store.folder.path, 0o700), 0)
                return choices == 1 ? .retry : .cancel
            })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(displayed, [.preparing, .saving, .preparing, .saving, .stopping])
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(try store.scan().heads, [id])
    }

    @MainActor
    func testRegularStartRechecksDisplayedHeadAndReportsProtectedRecovery() async throws {
        guard let brew = Discovery.brewPrefix(),
              let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series,
              fs.isExecutableFile(atPath: brew.appending(path: "opt/mariadb@11.8/bin/mariadbd").path)
        else { throw XCTSkip("Homebrew PHP and MariaDB are required") }
        // Short root keeps the MariaDB Unix socket path within the OS limit.
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/private/tmp")
            .appending(path: "lw-" + UUID().uuidString.prefix(8))
        let stack = LocalStack(home: root.appending(path: "local"))
        defer { try? stack.stop(); try? removeIfPresent(root) }
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try stack.setPorts(site: 38507, health: 38508)
        try stack.createSite(id: "demo", kind: .php, php: php, database: true)
        try stack.createSite(id: "other", kind: .staticSite, php: nil, database: false)
        let settings = try stack.settings()
        let site = try XCTUnwrap(stack.readSites(settings).first { $0.id == "demo" })
        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
        try stack.start(site: site.id)
        _ = try stack.save(site: site.id)
        let old = try XCTUnwrap(store.state().generation)
        try stack.start(site: site.id)
        let database = Database(settings: settings, layout: stack.layout)
        _ = try database.serverValue("CREATE TABLE lw_demo.marker (v int)")
        _ = try database.serverValue("INSERT INTO lw_demo.marker VALUES (2)")
        _ = try stack.save(site: site.id)
        let latest = try store.verified(XCTUnwrap(store.state().generation))
        try stack.start(site: site.id)
        _ = try database.serverValue("UPDATE lw_demo.marker SET v = 3")
        try stack.stop()
        try store.write(GenerationState(generation: old, unsaved: true))
        try stack.start(site: "other")
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })
        func waitForAction() async {
            let deadline = ContinuousClock.now + .seconds(90)
            while model.busy && ContinuousClock.now < deadline { try? await Task.sleep(for: .milliseconds(50)) }
            XCTAssertFalse(model.busy)
        }
        model.reloadPHP()
        await waitForAction()
        let displayed = try XCTUnwrap(model.configuration?.sites.first { $0.id == site.id })
        XCTAssertTrue(model.canStart(displayed))
        let original = try stack.inode(stack.layout.data)
        let originalState = try Data(contentsOf: store.stateFile)
        let incoming = store.archive("incoming")
        try save("still syncing", to: incoming)
        model.start(site.id)
        await waitForAction()
        XCTAssertNotNil(model.alertText)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(try stack.inode(stack.layout.data), original)
        XCTAssertTrue(model.canStart(try XCTUnwrap(model.configuration?.sites.first { $0.id == "other" })))
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        try removeIfPresent(incoming)
        let invalidID = UUID().uuidString.lowercased()
        let sql = stack.layout.staging.appending(path: "invalid.sql")
        try save("THIS IS INVALID SQL;\n-- Dump completed\n", to: sql)
        XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-c", sql.path], outputFile: store.archive(invalidID)).ok)
        let digest = try fileDigest(store.archive(invalidID))
        let invalid = Generation(site: site.id, database: latest.database, id: invalidID, parent: latest.id,
                                 sha256: digest.sha256, size: digest.size, createdAt: Date(), host: "Test",
                                 product: latest.product, version: latest.version, appVersion: latest.appVersion,
                                 complete: true, collation: latest.collation, creationId: site.creationId)
        let manifest = store.folder.appending(path: "\(invalidID).json")
        try encode(invalid, to: manifest)
        model.alertText = nil
        model.recheckGenerations()
        await waitForAction()
        model.start(site.id)
        await waitForAction()
        XCTAssertTrue(model.alertText?.contains("SQL") == true)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(try stack.inode(stack.layout.data), original)
        XCTAssertEqual(try database.serverValue("SELECT v FROM lw_demo.marker"), "3")
        XCTAssertEqual(try stack.publicationState().sites, ["other"])
        try removeIfPresent(manifest)
        try removeIfPresent(store.archive(invalidID))
        model.alertText = nil
        model.recheckGenerations()
        await waitForAction()
        model.start(site.id)
        await waitForAction()
        XCTAssertNil(model.alertText)
        XCTAssertEqual(try database.serverValue("SELECT v FROM lw_demo.marker"), "2")
        XCTAssertEqual(try store.state().generation, latest.id)
        XCTAssertEqual(try stack.publicationState().sites, [site.id, "other"])
        let backup = try XCTUnwrap(stack.retentionOverview().sites.first { $0.id == site.id }?.protectedBackups.first)
        XCTAssertEqual(try stack.inode(stack.layout.backups.appending(path: backup)), original)
        for detail in [latest.id, AppLocalization.date(latest.createdAt), latest.host, backup] {
            XCTAssertTrue(model.message?.contains(detail) == true)
        }
    }

    @MainActor
    func testQuitCancelsWhenSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.cancel, expectedState: .idle)
    }

    @MainActor
    func testQuitRetriesAfterSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.retry, expectedState: .finished)
    }

    @MainActor
    func testQuitCanDiscardAfterSavingFails() async throws {
        try await checkQuitAfterSaveFailure(.discard, expectedState: .finished)
    }

    @MainActor
    func testQuitWithoutSaveCandidatesDoesNotShowSaving() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: root.appending(path: "brew"), sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        try encode([Site](), to: settings.sites)
        let model = DashboardModel(stack: stack)
        var displayed: [QuitState] = []
        let allowed = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) },
                              displayProgress: { displayed.append(model.quitState) },
                              choose: { _ in XCTFail("Quit should succeed"); return .cancel })
        }
        XCTAssertTrue(allowed)
        XCTAssertEqual(displayed, [.preparing, .stopping])
        XCTAssertNil(model.quitProgressLabel)
    }

    @MainActor
    private func checkQuitAfterSaveFailure(_ choice: DashboardModel.QuitChoice,
                                           expectedState: QuitState) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: root.appending(path: "brew"), sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        let invalidRegistry = "invalid site registry"
        try save(invalidRegistry, to: settings.sites)
        let model = DashboardModel(stack: stack)
        var choices = 0

        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { _ in
                choices += 1
                XCTAssertEqual(model.quitState, .failed)
                guard choices == 1 else {
                    XCTFail("The shutdown attempt failed again")
                    return .cancel
                }
                if choice == .retry {
                    do {
                        try encode([Site](), to: settings.sites)
                    } catch {
                        XCTFail("Could not repair the test registry: \(error)")
                        return .cancel
                    }
                }
                return choice
            })
            XCTAssertEqual(model.quitState, .preparing)
            model.requestQuit(completion: { _ in XCTFail("A quit request is already pending") },
                              choose: { _ in XCTFail("Duplicate quit must not show an alert"); return .cancel })
        }
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(allowed, expectedState == .finished)
        XCTAssertEqual(model.quitState, expectedState)
        XCTAssertNil(model.operation)
        if choice != .retry {
            XCTAssertEqual(try String(contentsOf: settings.sites, encoding: .utf8), invalidRegistry)
        }
    }

    @MainActor
    func testStoppedServicesKeepStartAvailableWhileStatusCheckTimesOut() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let home = root.appending(path: "local")
        let shared = root.appending(path: "shared")
        for folder in ["config", "run", "logs", "mariadb", "state", "dumps-staging", "backups"] {
            try FileManager.default.createDirectory(at: home.appending(path: folder), withIntermediateDirectories: true)
        }
        try FileManager.default.createDirectory(at: shared.appending(path: "htdocs/demo"), withIntermediateDirectories: true)
        let sitePort: UInt16 = 48080
        let healthPort: UInt16 = 48079
        try encode(Settings(sharedRoot: shared, brewPrefix: root.appending(path: "brew"),
                            sitePort: sitePort, healthPort: healthPort), to: home.appending(path: "config/local.json"))
        try encode([Site(id: "demo", name: "Demo", path: "demo", kind: .staticSite, database: nil, php: nil)],
                   to: shared.appending(path: "sites.json"))
        let stack = LocalStack(home: home)
        let site = try XCTUnwrap(stack.dashboard()?.sites.first)
        let stopped = try await stack.status(checkPages: true)
        XCTAssertEqual(stopped.services.map(\.state), [.stopped, .stopped])

        let model = DashboardModel(stack: stack)
        model.checkStatus()
        await waitUntil { model.status != nil }
        XCTAssertTrue(model.canStart(site))

        let gate = StatusReadGate()
        let delayed = DashboardModel(stack: stack, statusTimeout: .milliseconds(150)) { _ in
            await gate.suspend()
            return stopped
        }
        delayed.checkStatus()
        XCTAssertNil(delayed.operation)
        XCTAssertTrue(delayed.canStart(site))
        await waitUntil { delayed.statusError != nil }
        XCTAssertEqual(delayed.statusError, "サービスの状態確認がタイムアウトしました")
        XCTAssertNil(delayed.status)
        XCTAssertTrue(delayed.canStart(site))
        await gate.release()
    }

    @MainActor
    func testHtdocsGuidesPublishedSiteToManualSaveAndAttemptsStartWhenStopped() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "missing-brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        let site = Site(id: "demo", name: "DB デモ", path: "demo", kind: .wordpress, database: "lw_demo", php: "8.3")
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        try store.write(GenerationState(unsaved: true))
        let originalState = try Data(contentsOf: store.stateFile)
        let model = DashboardModel(stack: stack)
        let apache = Process()
        apache.executableURL = URL(fileURLWithPath: "/bin/sleep")
        apache.arguments = ["30"]
        try apache.run()
        defer { if apache.isRunning { apache.terminate(); apache.waitUntilExit() } }
        let process = try XCTUnwrap(identity(apache.processIdentifier))
        try encode(ServiceRecord(process: process, transition: nil, error: nil), to: layout.record("apache"))
        try save(#"{"sites":["demo"],"errors":{}}"#, to: layout.run.appending(path: "publication.json"))

        model.startHtdocs(php: nil)
        await waitUntil { model.alertText != nil && !model.busy }
        let guide = try XCTUnwrap(model.alertText)
        XCTAssertTrue(guide.contains("公開中"))
        XCTAssertTrue(guide.contains(site.name))
        XCTAssertTrue(guide.contains("「停止して保存」"))
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
        XCTAssertEqual(owned(readRecord("apache", layout)), process)
        XCTAssertEqual(model.configuration?.sites.map(\.id), [site.id])

        XCTAssertThrowsError(try stack.stop())
        XCTAssertTrue(apache.isRunning)
        apache.terminate()
        apache.waitUntilExit()
        try stack.stop()
        model.alertText = nil
        model.startHtdocs(php: nil)
        await waitUntil { model.alertText != nil && !model.busy }
        // With no httpd binary, the startup attempt reaches validation and stops before publication.
        let validationError = try XCTUnwrap(model.alertText)
        XCTAssertTrue(validationError.contains("config/apache.conf"))
        XCTAssertTrue(validationError.contains("httpd -t"))
        XCTAssertNil(readRecord("apache", layout))
        XCTAssertEqual(model.configuration?.sites.map(\.id), [site.id])
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try Data(contentsOf: store.stateFile), originalState)
    }

    @MainActor
    private func waitUntil(polling model: DashboardModel? = nil, _ condition: () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async {
        let deadline = ContinuousClock.now + .seconds(3)
        while !condition(), ContinuousClock.now < deadline {
            // An in-flight poll can have read the old fixture and coalesce checkStatus().
            // Like the dashboard monitor, poll again until the change is visible.
            model?.checkStatus()
            try? await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(condition(), "状態の更新を待機中にタイムアウト", file: file, line: line)
    }
}

private final class DatabaseObservationFixture: @unchecked Sendable {
    private let lock = NSLock()
    private var readCount = 0
    private var running = false
    private var scope: RedmineScope?
    private var nextRead: (@Sendable () -> Void)?

    var calls: Int { lock.withLock { readCount } }

    func setRunning() { lock.withLock { running = true } }

    func setScope(_ value: RedmineScope) { lock.withLock { scope = value } }

    func onNextRead(_ action: @escaping @Sendable () -> Void) {
        lock.withLock { nextRead = action }
    }

    func stackStatus() -> StackStatus {
        let running = lock.withLock { running }
        let service = ServiceStatus(service: "mariadb", state: running ? .running : .stopped,
                                    alive: running, responding: running, pid: nil, checkedAt: Date(), error: nil)
        return StackStatus(services: [service], sites: [], mode: .site, php: nil)
    }

    func redmineRuntime() -> RedmineDashboardRuntime {
        lock.withLock {
            RedmineDashboardRuntime(installed: true, responding: scope == .full, startupFailure: nil,
                                   hasLiveProcesses: running, agentLoaded: false, recoveryRequired: false,
                                   mariaDBRunning: running, scope: scope)
        }
    }

    func read(target: DatabaseAdminTargetIdentity = .stack) -> DatabaseAdminStatus {
        let (running, scope, action) = lock.withLock {
            readCount += 1
            let action = nextRead
            nextRead = nil
            return (running, scope, action)
        }
        action?()
        let connection = DatabaseAdminConnection(target: .init(id: target.id, name: target.id),
                                                 socket: URL(fileURLWithPath: "/unused"), username: "fixture",
                                                 configured: running, instructions: "")
        var permissions = DatabaseServicePermissions(state: running ? .running : .stopped, reason: nil, users: [],
                                                      connectionBlock: nil, startBlock: running ? "Already running" : nil,
                                                      stopBlock: nil)
        if target != .stack { permissions.scope = scope }
        return DatabaseAdminStatus(connection: connection, databaseRunning: running, phpMyAdminVersion: nil,
                                   phpMyAdminInstalled: false, phpOptions: [], selectedPHP: nil, instanceTarget: nil,
                                   instanceRunning: false, instanceURL: nil, permissions: permissions,
                                   phpMyAdminBlock: "PHP unavailable", closePHPMyAdminBlock: "Web stopped",
                                   blocked: running ? nil : .databaseStopped)
    }
}

private actor StatusReadGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var released = false

    func suspend() async {
        guard !released else { return }
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        released = true
        continuation?.resume()
        continuation = nil
    }
}

extension DashboardModelTests {
    @MainActor
    func testSnapshotRetriesPendingWithoutChangingPublicationAndBlocksDoubleSave() async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let layout = stack.layout
        let site = Site(id: "demo", name: "DB デモ", path: "demo", kind: .wordpress, database: "lw_demo", php: "8.3")
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups, settings.htdocs, store.folder] {
            try directory(folder)
        }
        try encode(settings, to: layout.settings)
        try encode([site], to: settings.sites)
        let publication = layout.run.appending(path: "publication.json")
        try encode(PublishedSites(sites: [site.id]), to: publication)
        let originalPublication = try Data(contentsOf: publication)
        let apache = Process()
        apache.executableURL = URL(fileURLWithPath: "/bin/sleep")
        apache.arguments = ["30"]
        try apache.run()
        defer { if apache.isRunning { apache.terminate(); apache.waitUntilExit() } }
        let process = try XCTUnwrap(identity(apache.processIdentifier))
        try encode(ServiceRecord(process: process, transition: nil, error: nil), to: layout.record("apache"))

        let previous = UUID().uuidString.lowercased()
        let next = UUID().uuidString.lowercased()
        let previousArchive = store.archive(previous)
        try Data("previous".utf8).write(to: previousArchive)
        let original = try fileDigest(previousArchive)
        func generation(_ id: String, parent: String? = nil, archive: (size: UInt64, sha256: String)) -> Generation {
            Generation(site: site.id, database: "lw_demo", id: id, parent: parent, sha256: archive.sha256,
                       size: archive.size, createdAt: Date(), host: "Test", product: "MariaDB", version: "11.8",
                       appVersion: LocalStack.version, complete: true)
        }
        try encode(generation(previous, archive: original), to: store.folder.appending(path: "\(previous).json"))
        let staged = store.staged(next)
        let data = Data("next".utf8)
        try data.write(to: staged)
        let pending = generation(next, parent: previous, archive: try fileDigest(staged))
        try removeIfPresent(staged)
        let originalState = GenerationState(generation: previous, unsaved: true,
                                            pending: pending, pendingWhilePublished: true)
        try store.write(originalState)
        let model = DashboardModel(stack: stack, readStatus: { _ in
            StackStatus(services: [], sites: [], mode: .site, php: nil)
        })

        model.saveSnapshot(site.id)
        await waitUntil { !model.busy }
        XCTAssertTrue(model.failedSaves.contains(site.id))
        XCTAssertNotNil(model.alertText)
        XCTAssertEqual(try store.state().generation, previous)
        XCTAssertEqual(try fileDigest(previousArchive).sha256, original.sha256)

        model.alertText = nil
        // Resume an interrupted publish in which the archive arrived before its manifest.
        try data.write(to: store.archive(next))
        model.saveSnapshot(site.id)
        XCTAssertTrue(model.busy)
        model.saveSnapshot("invalid-second-save")
        await waitUntil { !model.busy }
        XCTAssertNil(model.alertText)
        XCTAssertTrue(model.failedSaves.isEmpty)
        XCTAssertEqual(try store.state().generation, next)
        XCTAssertTrue(try store.state().unsaved)
        XCTAssertNil(try store.state().pending)
        XCTAssertEqual(try Data(contentsOf: publication), originalPublication)
        XCTAssertEqual(owned(readRecord("apache", layout)), process)
        let refreshed = try XCTUnwrap(model.configuration?.sites.first)
        XCTAssertTrue(refreshed.published)
        XCTAssertEqual(refreshed.generations?.local, next)
        XCTAssertEqual(model.generationLabels(refreshed), ["未保存"])

        let other = UUID().uuidString.lowercased()
        try data.write(to: store.archive(other))
        try encode(generation(other, parent: next, archive: try fileDigest(store.archive(other))),
                   to: store.folder.appending(path: "\(other).json"))
        XCTAssertThrowsError(try stack.saveKeepingServices(site: site.id)) {
            XCTAssertTrue($0.localizedDescription.contains("新しい世代"))
        }
        XCTAssertEqual(try store.state().generation, next)
        XCTAssertEqual(try store.verified(other).id, other)

        let lock = try FileHandle(forUpdating: layout.root.appending(path: ".lock"))
        defer { try? lock.close() }
        XCTAssertEqual(flock(lock.fileDescriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertThrowsError(try stack.saveKeepingServices(site: site.id)) {
            XCTAssertTrue($0.localizedDescription.contains("別の操作"))
        }
    }
}

func startDashboardTestDatabase(_ stack: LocalStack) throws -> ProcessIdentity {
    guard let prefix = Discovery.brewPrefix() else { throw XCTSkip("MariaDB required") }
    let settings = try stack.settings()
    let real = Settings(sharedRoot: settings.sharedRoot, brewPrefix: prefix, sitePort: settings.sitePort,
                        healthPort: settings.healthPort)
    let executable = RedmineSoftware(settings: real).mariaDBServer
    guard fs.isExecutableFile(atPath: executable.path) else { throw XCTSkip("MariaDB required") }
    let fixture = RedmineSoftware(settings: settings).mariaDBServer
    try directory(fixture.deletingLastPathComponent())
    try fs.createSymbolicLink(at: fixture, withDestinationURL: executable)
    var started: [String] = []
    do {
        try stack.startDatabase(Database(settings: real, layout: stack.layout), started: &started)
        return try XCTUnwrap(owned(readRecord("mariadb", stack.layout)))
    } catch {
        if !started.isEmpty { try stack.stop("mariadb") }
        throw error
    }
}

extension DashboardModelTests {
    @MainActor
    func testReviewDiscardDoesNotMaskShutdownError() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try ProductRoot.initialize(root)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root, redmineOnly: true)
        let model = DashboardModel(stack: stack)
        var messages: [String] = []
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, waitForPreparationFrame: {
                model.cancelQuitSave()
            }, choose: { reason in
                messages.append(reason)
                if messages.count == 1 {
                    do {
                        try directory(stack.layout.settings.deletingLastPathComponent(), privateAccess: true)
                        try Data("broken".utf8).write(to: stack.layout.settings)
                    } catch { XCTFail(error.localizedDescription) }
                    return .discard
                }
                return .cancel
            })
        }
        XCTAssertFalse(allowed)
        XCTAssertEqual(messages.count, 2)
        XCTAssertEqual(messages.first, coreText("redmine.backup-cancelled"))
        XCTAssertNotEqual(messages.first, messages.last)
    }
}

extension DashboardModelTests {
    @MainActor
    func testReviewQuitCancellationDoesNotReacquireRootLock() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        let model = DashboardModel(stack: stack)
        let release = DispatchSemaphore(value: 0)
        let held = expectation(description: "Held root")
        let released = expectation(description: "Released root")
        DispatchQueue.global().async {
            defer { released.fulfill() }
            do {
                try stack.locked {
                    held.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 6), .success)
                }
            } catch { XCTFail(error.localizedDescription) }
        }
        await fulfillment(of: [held], timeout: 3)
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { reason in
                XCTAssertEqual(reason, coreText("redmine.backup-cancelled"))
                return .cancel
            })
            Task {
                await self.waitUntil { model.canCancelQuitSave }
                XCTAssertEqual(model.quitProgressLabel, appText("restore.detail.waitRoot"))
                model.cancelQuitSave()
            }
        }
        release.signal()
        await fulfillment(of: [released], timeout: 3)
        XCTAssertFalse(allowed)
    }

    @MainActor
    func testReviewHyperVQuitWaitsForCheckAndImport() async throws {
        for check in [true, false] {
            let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
            try ProductRoot.initialize(root)
            defer { try? removeIfPresent(root) }
            let model = DashboardModel(stack: LocalStack(home: root, redmineOnly: true))
            let token = RedmineImportCancellation()
            let started = expectation(description: "Import worker")
            let finished = DispatchSemaphore(value: 0)
            let job = Task {
                try await model.importRedmine(nil, id: "tracker", name: nil, retry: false, cancellation: token,
                    checkOnly: check, perform: { _, _ in
                        started.fulfill()
                        guard eventually(seconds: 3, { token.requested }) else { throw CreationMismatch() }
                        Thread.sleep(forTimeInterval: 0.1)
                        finished.signal()
                        throw CancellationError()
                    }, progress: { _ in })
            }
            await fulfillment(of: [started], timeout: 3)
            XCTAssertTrue(model.busy)
            let allowed: Bool = await withCheckedContinuation { continuation in
                model.requestQuit(completion: { continuation.resume(returning: $0) }, waitForPreparationFrame: {
                    XCTAssertTrue(model.canCancelQuitSave)
                    XCTAssertEqual(model.hyperVProgress?.operation, .hyperV(checkOnly: check))
                    model.cancelQuitSave()
                }, choose: { _ in XCTFail("Import cancellation must continue to quit backup"); return .cancel })
            }
            XCTAssertTrue(allowed)
            XCTAssertEqual(finished.wait(timeout: .now()), .success)
            token.cancel()
            _ = await job.result
        }
    }
}

extension DashboardModelTests {
    @MainActor
    func testRecoveryRuleCancelAfterDiscard() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        let model = DashboardModel(stack: stack)
        let release = DispatchSemaphore(value: 0)
        let held = expectation(description: "Held root")
        let released = expectation(description: "Released root")
        DispatchQueue.global().async {
            defer { released.fulfill() }
            do {
                try stack.locked {
                    held.fulfill()
                    XCTAssertEqual(release.wait(timeout: .now() + 8), .success)
                }
            } catch { XCTFail(error.localizedDescription) }
        }
        await fulfillment(of: [held], timeout: 3)
        var choices = 0
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { _ in
                choices += 1
                return choices == 1 ? .discard : .cancel
            })
            Task {
                await self.waitUntil { model.canCancelQuitSave }
                model.cancelQuitSave()
                await self.waitUntil { choices == 1 && model.quitProgressLabel == appText("restore.detail.waitRoot") }
                XCTAssertTrue(model.canCancelQuitSave)
                model.cancelQuitSave()
            }
        }
        release.signal()
        await fulfillment(of: [released], timeout: 3)
        XCTAssertFalse(allowed)
        XCTAssertEqual(choices, 1)
        XCTAssertEqual(model.quitState, .idle)
        XCTAssertFalse(model.busy)
    }
}
