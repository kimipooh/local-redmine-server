import XCTest
@testable import LocalWebCore
@testable import LocalRedmineServer

final class RedminePresentationTests: XCTestCase {
    func testOperationSpecificReasonsAndDetails() {
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                for trigger in [RedmineRun.Trigger.manual, .periodic, .publish, .quit] {
                    var progress = RestoreProgress(site: "tracker", importing: false, operation: .save(trigger))
                    let run = RedmineRun(id: UUID(), trigger: trigger, slot: nil, retry: 0, startedAt: Date(),
                                         endedAt: Date(), result: .failed, cause: .other, causeCode: .unknown)
                    progress.receive(.init(progress.id, .saveCheck, .failed(.unknown, .other), run: run))
                    XCTAssertEqual(progress.causeLabel, coreText("redmine.backup-cause-unknown"))
                    progress.recordFailure(redacted: coreText("redmine.trial.unavailable"))
                    XCTAssertEqual(progress.causeLabel, coreText("redmine.trial.unavailable"))
                }
                for checkOnly in [true, false] {
                    for message in [StoredMessage("redmine.import.hash", "files.tar.gz"),
                                    StoredMessage("redmine.import.changed", "sample"),
                                    StoredMessage("redmine.import.capacity"), StoredMessage("redmine.no-unused-ports")] {
                        var progress = RestoreProgress(site: "tracker", importing: true, operation: .hyperV(checkOnly: checkOnly))
                        if checkOnly { progress.failedCheck = "input" }
                        progress.receive(.init(progress.id, .inspectFolder, .failed(.unknown, checkOnly ? .verification : .other)))
                        progress.recordFailure(redacted: message.display)
                        XCTAssertEqual(progress.causeLabel, message.display)
                        XCTAssertEqual(progress.failureDetail, message.display)
                    }
                }
                var classified = RestoreProgress(site: "tracker", importing: true, operation: .hyperV(checkOnly: false))
                classified.recordFailure(LocalWebError(StoredMessage("redmine.sql-import-failed")), redacted: "SQL sample")
                XCTAssertEqual(classified.causeLabel, appText("restore.cause.database"))
                XCTAssertEqual(classified.failureDetail, "SQL sample")
            }
        }
    }

    func testBackupGuidanceInProgressHistoryAndPeriodicWarnings() throws {
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                var history = RedmineRunHistory(schema: 1, creationID: UUID())
                var run = RedmineRun(id: UUID(), trigger: .periodic, slot: nil, retry: 0, startedAt: Date(),
                                     endedAt: Date(), result: .failed, failureStage: .capture)
                var actions = Set<String>()
                for code in RedmineBackupCause.allCases where code != .unknown {
                    run.causeCode = code
                    run.recovery = .failed
                    let key = "progress.next." + code.rawValue
                    let action = appText(key)
                    XCTAssertNotEqual(action, key)
                    XCTAssertTrue(actions.insert(action).inserted)
                    let expected = appText("progress.restart") + "\n" + action
                    var progress = RestoreProgress(site: "tracker", importing: false, operation: .save(.periodic))
                    progress.receive(.init(progress.id, .saveDatabase, .failed(.unknown, .other), run: run))
                    XCTAssertEqual(progress.nextAction, expected)
                    XCTAssertEqual(RedmineRunPresentation.guidance(for: run), expected)
                    history.record(run)
                    history.record(RedmineRun(id: UUID(), trigger: .periodic, slot: nil, retry: 0,
                                              startedAt: Date(), endedAt: Date(), result: .skippedEquivalent))
                    XCTAssertEqual(RedmineRunPresentation.guidance(try XCTUnwrap(history.periodicFailureInfo)), expected)
                }
                run.recovery = .confirmed
                for code in [nil, RedmineBackupCause.unknown] {
                    run.causeCode = code
                    XCTAssertEqual(RedmineRunPresentation.guidance(for: run), appText("redmine.run.stage.capture"))
                }
                var progress = RestoreProgress(site: "tracker", importing: false, operation: .save(.manual))
                progress.recordFailure(RedmineBackupCause.dump.error, redacted: nil)
                XCTAssertEqual(progress.nextAction, appText("progress.next.redmine.database-dump-failed"))
                run.failureStage = nil
                run.causeCode = .size
                XCTAssertEqual(RedmineRunPresentation.guidance(for: run), appText("progress.next.redmine.archive-size-limit"))
                run.causeCode = nil
                XCTAssertEqual(RedmineRunPresentation.guidance(for: run), appText("progress.retrySave"))
                run.result = .success
                XCTAssertNil(RedmineRunPresentation.guidance(for: run))
                run.recovery = .failed
                XCTAssertEqual(RedmineRunPresentation.guidance(for: run), appText("progress.restart"))
                run.cleanupCause = .space
                XCTAssertEqual(RedmineRunPresentation.guidance(for: run),
                               appText("progress.restart") + "\n" + appText("progress.next.redmine.backup-no-space"))
            }
        }
    }

    func testOperationLimitLabels() {
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                var progress = RestoreProgress(site: "tracker", importing: false, operation: .save(.manual))
                let run = RedmineRun(id: UUID(), trigger: .manual, slot: nil, retry: 0, startedAt: Date(), endedAt: Date(),
                                     result: .failed, causeCode: .size, cleanupCause: .count,
                                     measurement: .init(actual: 17 << 30, limit: 16 << 30),
                                     cleanupMeasurement: .init(actual: 250_001, limit: 250_000))
                progress.receive(.init(progress.id, .createSave, .failed(.unknown, .archive), run: run))
                XCTAssertTrue(progress.causeLabel.contains("17"))
                XCTAssertTrue(progress.causeLabel.contains("16"))
                XCTAssertFalse(progress.causeLabel.contains("17179869184"))
                XCTAssertEqual(progress.cleanupLabel, coreText("redmine.archive-count-limit", "250,001", "250,000"))
                XCTAssertEqual(RedmineRunPresentation.cause(.size, measurement: nil), appText("progress.size"))
                let near = RedmineRunPresentation.cause(.size, measurement: .init(actual: (16 << 30) + 1, limit: 16 << 30))
                XCTAssertTrue(near.contains("17,179,869,185"))
                XCTAssertTrue(near.contains("17,179,869,184"))
            }
        }
    }

    func testOperationProgressPauseRecoveryAndRetry() throws {
        let start = Date()
        var value = RestoreProgress(site: "tracker", importing: false, start: start, operation: .save(.periodic))
        let id = value.id
        value.receive(.init(UUID(), .pauseRedmine, .started))
        XCTAssertNil(value.saveService)
        value.receive(.init(id, .pauseRedmine, .started, plan: RestoreStep.save))
        XCTAssertEqual(value.saveService, .checking)
        value.receive(.init(id, .saveDatabase, .started, detail: .paused))
        XCTAssertEqual(value.saveService, .pausedForSave)
        value.receive(.init(id, .collectFiles, .started))
        XCTAssertEqual(value.saveService, .pausedForSave)
        value.receive(.init(id, .resumeRedmine, .started))
        XCTAssertEqual(value.saveService, .resuming)
        let run = RedmineRun(id: UUID(), trigger: .periodic, slot: nil, retry: 1, startedAt: start, endedAt: start + 4,
                             result: .failed, failureStage: .capture, causeCode: .space,
                             recovery: .failed, recoveryCause: .supervisorGone)
        value.receive(.init(id, .saveDatabase, .failed(.unknown, .other), run: run))
        XCTAssertEqual(value.saveService, .resumeFailed)
        XCTAssertEqual(value.state(.resumeRedmine), .failed)
        XCTAssertEqual(value.causeLabel, Localization.text(RedmineBackupCause.space.rawValue, arguments: []))
        XCTAssertEqual(value.recoveryLabel, Localization.text(RedmineRecoveryCause.supervisorGone.rawValue, arguments: []))
        XCTAssertEqual(value.nextAction, appText("progress.restart") + "\n" + appText("progress.next.redmine.backup-no-space"))
        XCTAssertTrue(value.needsAttention)
        value.succeed()
        XCTAssertLessThan(value.fraction, 1)
        XCTAssertFalse(value.succeeded)
        let time = DashboardModel.RedmineBackupTimes(creationID: UUID(), retrying: true, deferred: false, success: nil,
                                                     next: start, failureDate: nil, failure: nil, retryNumber: 2)
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertTrue(time.retryLabel?.contains(language == "ja" ? "再試行 2 / 3" : "Retry 2 of 3") == true)
                XCTAssertFalse(value.causeLabel.contains("%"))
            }
        }
    }

    func testOperationUnconfirmedSuccessAndSkippedSteps() {
        var value = RestoreProgress(site: "tracker", importing: false, operation: .save(.manual))
        let plan: [RestoreStep] = [.saveCheck, .publishSave, .cleanUp]
        for step in plan {
            value.receive(.init(value.id, step, .started, plan: plan))
            value.receive(.init(value.id, step, .completed))
        }
        XCTAssertEqual(value.steps, plan)
        XCTAssertLessThan(value.fraction, 1)
        value.succeed()
        XCTAssertEqual(value.fraction, 1)
        XCTAssertFalse(value.needsAttention)
        XCTAssertNil(value.saveService)
        XCTAssertEqual(RedmineImportStage.allCases.map(\.step), RestoreStep.hyperV)
    }

    func testFirstBackupLabelExcludesLocalAndPendingBackups() {
        let date = Date(timeIntervalSince1970: 1000)
        let times = DashboardModel.RedmineBackupTimes(creationID: UUID(), retrying: false, deferred: false,
            success: nil, next: date, failureDate: nil, failure: nil, firstSince: date - 300)
        func activity(_ pending: Int) -> RedmineBackupActivity {
            .init(history: nil, pendingCount: pending, next: .scheduled(date), times: times)
        }
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                XCTAssertTrue(activity(0).firstLabel(local: nil)?.contains(language == "ja" ? "初回" : "first") == true)
                XCTAssertNil(activity(1).firstLabel(local: nil))
                XCTAssertNil(activity(0).firstLabel(local: date - 30))
            }
        }
    }

    func testNextBackupReasonsAndSchedule() {
        let date = Date()
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, next: date), .scheduled(date))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .stopped), .waiting(.stopped))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .databaseOnly), .waiting(.database))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, trial: true), .waiting(.trial))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, enabled: false), .waiting(.disabled))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, grace: true, next: date), .waiting(.grace, date))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, busy: true, next: date, now: date), .waiting(.busy))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, retry: true, next: date), .waiting(.retry, date))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, invalidSchedule: true), .waiting(.scheduleError))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, invalidState: true), .waiting(.stateError))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .running, future: true), .waiting(.future))
        XCTAssertEqual(RedmineNextBackup.resolve(service: .unavailable), .waiting(.unavailable))
    }

    func testAllDatedNextRunLabelsIncludeWeekdayAndTime() throws {
        let date = try XCTUnwrap(Calendar(identifier: .gregorian).date(from:
            DateComponents(year: 2026, month: 12, day: 15, hour: 2, minute: 0)))
        for language in ["en", "ja"] {
            Localization.$languageOverride.withValue(language) {
                let expected = language == "en" ? "2026-12-15 (Tue) 02:00" : "2026-12-15 (火) 02:00"
                XCTAssertEqual(RedmineNextBackup.scheduled(date).label, expected)
                for reason in [RedmineNextBackup.Reason.grace, .retry, .future] {
                    XCTAssertTrue(RedmineNextBackup.waiting(reason, date).label.hasSuffix(expected))
                }
            }
        }
    }

    func testBackupRunPresentationInBothLanguages() throws {
        let date = Date()
        let run = RedmineRun(id: UUID(), trigger: .periodic, slot: nil, retry: 1, startedAt: date,
                             endedAt: date + 2, duration: 2, result: .savedNotPublished,
                             failureStage: .publication, generationID: UUID(), reused: true, bytes: 2048)
        for language in ["en", "ja"] {
            try Localization.$languageOverride.withValue(language) {
                let ja = language == "ja"
                let bundle = try XCTUnwrap(Localization.resourceBundle(in: AppLocalization.bundle))
                let keys = RedmineRun.Trigger.allCases.map { "redmine.periodic-kind." + $0.rawValue }
                    + RedmineRun.Result.allCases.map { "redmine.run.result." + $0.rawValue }
                    + RedmineRun.Stage.allCases.map { "redmine.run.stage." + $0.rawValue }
                    + RedmineNextBackup.Reason.allCases.map { "redmine.run.next." + $0.rawValue }
                let causes = RedmineRun.Cause.allCases.filter { $0 != .other }.map { "redmine.run.cause." + $0.rawValue }
                for key in keys + causes { XCTAssertNotEqual(bundle.localizedString(forKey: key, value: nil, table: nil), key) }
                XCTAssertEqual(RedmineRunPresentation.date(nil), appText("redmine.none-yet"))
                XCTAssertTrue(appText("redmine.run.scope").contains(ja ? "クラウド" : "Cloud sync"))
                XCTAssertTrue(appText("redmine.run.pending", "tracker").contains("redmine publish --site tracker"))
                XCTAssertTrue(RedmineNextBackup.waiting(.retry).label.contains(ja ? "再試行" : "retry"))
                let heading = RedmineRunPresentation.heading(run)
                XCTAssertTrue(heading.contains(ja ? "定期" : "Periodic"))
                XCTAssertTrue(heading.contains(ja ? "発行未確認" : "unconfirmed"))
                let detail = RedmineRunPresentation.detail(run, mac: nil)
                XCTAssertTrue(detail.contains(ja ? "不明" : "Unknown"))
                XCTAssertTrue(detail.contains(ja ? "再利用" : "Reused"))
                XCTAssertTrue(detail.contains(String(try XCTUnwrap(run.generationID).uuidString.prefix(8))))
                XCTAssertTrue(RedmineRunPresentation.detail(run, mac: "Fixture").contains("Fixture"))
                XCTAssertTrue(RedmineRunPresentation.guidance(.publication).contains(ja ? "データ保存フォルダ" : "Data Folder"))
            }
        }
    }

    func testRestorePlanAndLifecycle() throws {
        var progress = RestoreProgress(site: "tracker", importing: false)
        let id = progress.id
        progress.receive(.init(id, .prepare, .started))
        XCTAssertNil(progress.plan)
        progress.receive(.init(id, .prepare, .updated, plan: [.prepare, .checkResponse, .cleanUp]))
        progress.receive(.init(id, .prepare, .completed))
        progress.receive(.init(id, .checkResponse, .skipped))
        XCTAssertEqual(progress.steps, [.prepare, .cleanUp])
        XCTAssertEqual(progress.state(.prepare), .done)
        XCTAssertEqual(progress.state(.cleanUp), .pending)
        XCTAssertEqual(progress.fraction, 0.5)
        progress.receive(.init(id, .cleanUp, .started))
        XCTAssertEqual(progress.number, 2)
        XCTAssertEqual(progress.state(.cleanUp), .running)
        progress.receive(.init(id, .cleanUp, .completed))
        XCTAssertLessThan(progress.fraction, 1)
        progress.succeed()
        XCTAssertEqual(progress.fraction, 1)

        progress = RestoreProgress(site: "second", importing: true)
        XCTAssertNil(progress.end)
        XCTAssertTrue(progress.timings.isEmpty)
        progress.receive(.init(id, .cleanUp, .failed(.unknown, .other)))
        XCTAssertNil(progress.failure)
        progress.receive(.init(progress.id, .prepare, .started, plan: RestoreStep.placement))
        progress.receive(.init(progress.id, .prepare, .failed(.unchangedBeforeSwitch, .archive)))
        XCTAssertEqual(progress.state(.prepare), .failed)
        XCTAssertNotNil(progress.timings[.prepare]?.finish)
        XCTAssertEqual(progress.failure, .unchangedBeforeSwitch)
        progress.succeed()
        XCTAssertFalse(progress.succeeded)
        XCTAssertLessThan(progress.fraction, 1)
        XCTAssertEqual(RestoreProgress.elapsed(-1), "00:00")
        XCTAssertEqual(RestoreProgress.elapsed(252.9), "04:12")
        XCTAssertEqual(RestoreProgress.elapsed(3661), "1:01:01")
    }

    func testImportRecordsRequireThisCreationEvenWithSameSiteID() {
        var existing = DashboardSite(id: "copy", name: "copy", php: nil, usesDatabase: true,
            url: URL(fileURLWithPath: "/"), published: false, generations: nil, lastError: nil, kind: .redmine)
        var progress = RestoreProgress(site: "copy", importing: true)
        XCTAssertFalse(progress.matches(existing))
        existing.redmineCreationID = UUID()
        XCTAssertFalse(progress.matches(existing))
        progress.importCreationID = UUID()
        XCTAssertFalse(progress.matches(existing))
        existing.redmineCreationID = progress.importCreationID
        XCTAssertTrue(progress.matches(existing))
        XCTAssertTrue(RestoreProgress(site: "copy", importing: false).matches(existing))
    }

    func testRestoreLocalizationAndSafeFailureDetails() throws {
        let keys = RestoreStep.allCases.map { "step." + $0.rawValue }
            + RestoreDetail.allCases.map { "detail." + $0.rawValue }
            + RestoreOutcome.allCases.map { "outcome." + $0.rawValue }
            + RestoreCause.allCases.map { "cause." + $0.rawValue }
        for language in ["en", "ja"] {
            try Localization.$languageOverride.withValue(language) {
                let bundle = try XCTUnwrap(Localization.resourceBundle(in: AppLocalization.bundle))
                for suffix in keys + ["running", "success", "failed", "backup", "destination", "number", "steps", "stepOnly", "placedStopped",
                    "recovered", "recoveryFailed", "recoveryUnverified", "showInFinder", "total",
                    "responding", "details", "wait", "elapsed", "stepElapsed", "bytes", "items", "started",
                    "reason", "records", "state.pending", "state.running", "state.done", "state.failed"] {
                    let key = "restore." + suffix
                    XCTAssertNotEqual(bundle.localizedString(forKey: key, value: nil, table: nil), key, language + key)
                }
                var progress = RestoreProgress(site: "tracker", importing: true)
                let unsafe = "password=SECRET token=SECRET SELECT * FROM users /private/example"
                let error = LocalWebError(StoredMessage("redmine.import.sql-line", "1", unsafe))
                progress.receive(.init(progress.id, .checkData, .failed(.unchangedBeforeSwitch, RestoreCause(error))))
                let summary = try XCTUnwrap(progress.errorSummary)
                XCTAssertEqual(progress.cause, .sql)
                for fragment in ["password", "token", "SECRET", "SELECT", "/private"] {
                    XCTAssertFalse(summary.contains(fragment))
                }
            }
        }
    }

    func testRemovingTrialClearsOnlyItsOwnResult() throws {
        let identity = #"{"device":1,"inode":2,"birthSeconds":3,"birthNanoseconds":4}"#
        let json = """
        {"site":"tracker-trial","sourceSite":"tracker","generation":"\(UUID())","backupCreatedAt":0,
         "candidateVersion":"7.0.10","owner":\(identity),"workName":"full-\(UUID())","workIdentity":\(identity),
         "stage":"smokeCheck","outcome":"succeeded","excludedThemes":[],"url":"http://127.0.0.1:39401/"}
        """
        let progress = try JSONDecoder().decode(RedmineTrial.self, from: Data(json.utf8))
        XCTAssertNil(RedmineTrialPresentation.progress(progress, afterRemoving: "tracker-trial"))
        XCTAssertEqual(RedmineTrialPresentation.progress(progress, afterRemoving: "tracker-trial-2"), progress)
    }

    func testTrialStageShowsProgressAndFailureInBothLanguages() {
        for language in ["en", "ja"] {
            Localization.$languageOverride.withValue(language) {
                let stage = RedmineTrialStage.migrateDatabase
                let running = RedmineTrialPresentation.stage(stage, outcome: .running, active: true)
                let interrupted = RedmineTrialPresentation.stage(stage, outcome: .running, active: false)
                let failed = RedmineTrialPresentation.stage(stage, outcome: .failed, active: false)
                XCTAssertTrue(running.contains(stage.label))
                XCTAssertTrue(interrupted.contains(stage.label))
                XCTAssertTrue(failed.contains(stage.label))
                XCTAssertNotEqual(running, interrupted)
                XCTAssertNotEqual(running, failed)
                XCTAssertNotEqual(stage.label, "redmine.trial.stage.migrateDatabase")
            }
        }
    }

    func testRedmineServiceIconsMatchRegularServiceStates() {
        XCTAssertEqual(RedmineServicePresentation.running.icon, ServicePresentation.icon(.running))
        XCTAssertEqual(RedmineServicePresentation.stopped.icon, ServicePresentation.icon(.stopped))
        XCTAssertEqual(RedmineServicePresentation.startupFailed.icon, ServicePresentation.icon(.failed))
        XCTAssertEqual(RedmineServicePresentation.installing.icon, ServicePresentation.icon(.starting))
    }

    func testDashboardRuntimeAndSummary() {
        func state(installed: Bool = true, responding: Bool = false, failed: Bool = false,
                   live: Bool = false, agentLoaded: Bool = false, recoveryRequired: Bool = false) -> RedmineServicePresentation {
            .init(runtime: RedmineDashboardRuntime(installed: installed, responding: responding,
                  startupFailure: failed ? "failure" : nil, hasLiveProcesses: live, agentLoaded: agentLoaded,
                  recoveryRequired: recoveryRequired, mariaDBRunning: false))
        }

        XCTAssertEqual(state(responding: true, live: true), .running)
        XCTAssertEqual(state(live: true), .unresponsive)
        XCTAssertEqual(state(agentLoaded: true), .unresponsive)
        XCTAssertEqual(state(installed: false), .installRequired)
        XCTAssertEqual(state(failed: true, live: true), .startupFailed)
        XCTAssertEqual(state(recoveryRequired: true), .recoveryRequired)
        XCTAssertEqual(state(), .stopped)

        let summary = RedmineServiceObservation.summary
        XCTAssertEqual(summary([.running, .stopped]), appText("redmine.services-running", "1", "2"))
        XCTAssertEqual(summary([.running, .startupFailed]),
                       appText("redmine.services-running", "1", "2") + " · " + appText("redmine.services-failed-one", "1"))
        XCTAssertEqual(summary([.unavailable]),
                       appText("redmine.services-running", "0", "1") + " · " + appText("redmine.services-unverified-one", "1"))
        XCTAssertEqual(ServicePresentation.runningSummary(["Apache"]), appText("dashboardView.running", "Apache"))
        XCTAssertEqual(ServicePresentation.runningSummary([]), appText("dashboardView.no-services-running"))
        XCTAssertEqual(ServicePresentation.runningSummary(nil), appText("dashboardView.checking-running-services"))
    }

    func testDatabaseOnlyAndUnfinishedScopeChangesAreNotRunningSites() {
        var runtime = RedmineDashboardRuntime(installed: true, responding: false, startupFailure: nil,
            hasLiveProcesses: true, agentLoaded: false, recoveryRequired: false, mariaDBRunning: true, scope: .db, supervisorRunning: true)
        let observed = RedmineServiceObservation(runtime: runtime)
        let details = RedmineAvailability(installed: true, running: true, responding: false, recovery: false,
                                          busy: false, passwordVerified: false, databaseOnly: true)
        XCTAssertTrue(details.canStart)
        XCTAssertFalse(details.canStop)
        XCTAssertFalse(details.canRegisterAgent)
        XCTAssertFalse(details.canVerifyLAN)
        XCTAssertTrue(observed.supervisorRunning)
        XCTAssertFalse(observed.sitePublished)
        XCTAssertEqual(observed.state, .databaseOnly)
        XCTAssertEqual(observed.mariaDBState, .running)
        XCTAssertTrue(observed.permits(.start, busy: false, unregistering: false))
        XCTAssertEqual(RedmineServiceObservation.summary([observed.state]), appText("redmine.services-running", "0", "1"))
        runtime.scopeOperationState = "applying"
        XCTAssertEqual(RedmineServiceObservation(runtime: runtime).state, .scopePending)
        runtime.scopeOperationState = "unconfirmed"
        XCTAssertEqual(RedmineServiceObservation(runtime: runtime).state, .unavailable)
        runtime.stopFailed = true
        let failed = RedmineServiceObservation(runtime: runtime)
        XCTAssertEqual(failed.state, .stopFailed)
        XCTAssertTrue(failed.permits(.stop, busy: false, unregistering: false))
        XCTAssertFalse(failed.permits(.restart, busy: false, unregistering: false))
    }

    func testDedicatedServicesShowIndependentStatesAndUnverifiedStatus() {
        func observed(responding: Bool, mariaDBRunning: Bool) -> RedmineServiceObservation {
            RedmineServiceObservation(runtime: .init(installed: true, responding: responding, startupFailure: nil,
                hasLiveProcesses: mariaDBRunning, agentLoaded: false, recoveryRequired: false,
                mariaDBRunning: mariaDBRunning))
        }
        let cases: [(RedmineServiceObservation, RedmineServicePresentation, RedmineServicePresentation)] = [
            (observed(responding: false, mariaDBRunning: true), .unresponsive, .running),
            (observed(responding: true, mariaDBRunning: true), .running, .running),
            (observed(responding: false, mariaDBRunning: false), .stopped, .stopped),
            (RedmineServiceObservation(error: "unavailable"), .unavailable, .unavailable),
        ]
        for (observation, redmine, mariaDB) in cases {
            XCTAssertEqual(observation.state, redmine)
            XCTAssertEqual(observation.mariaDBState, mariaDB)
        }
        Localization.$languageOverride.withValue("ja") {
            XCTAssertEqual(cases.map { $0.0.state.label },
                           ["起動中または応答なし", "稼働中", "停止中", "状態を確認できません"])
            XCTAssertEqual(cases.map { $0.0.mariaDBState.label },
                           ["稼働中", "稼働中", "停止中", "状態を確認できません"])
        }
        Localization.$languageOverride.withValue("en") {
            XCTAssertEqual(cases.map { $0.0.state.label },
                           ["Starting or unresponsive", "Running", "Stopped", "State unverified"])
            XCTAssertEqual(cases.map { $0.0.mariaDBState.label },
                           ["Running", "Running", "Stopped", "State unverified"])
        }
    }

    func testThreeTilesFollowChildObservationsAndRegistrationTakesPrecedence() {
        let version = RedmineComponentVersion("1.2", source: .inUse)
        let ruby = RedmineComponentVersion("4.0", source: .inUse)
        for (state, web, db) in [(RedmineServicePresentation.running, RedmineComponentState.running, RedmineComponentState.running),
                                 (.databaseOnly, .stopped, .running), (.stopped, .stopped, .stopped),
                                 (.startupFailed, .stopped, .running), (.unavailable, .unverified, .running)] {
            let components = RedmineComponents(redmine: version, puma: .init(state: web, version: version),
                                               ruby: ruby, apache: .init(state: web, version: version),
                                               mariaDB: .init(state: db, version: version))
            let services = RedmineServiceTiles(state: state, registration: nil, components: components)
            XCTAssertEqual(services.heading, state.label)
            XCTAssertEqual(services.tiles.map(\.name), ["Apache", "Puma", "MariaDB"])
            XCTAssertEqual(services.tiles.first { $0.service == .puma }?.ruby, ruby)
            XCTAssertEqual(services.tiles.map(\.version), [version, version, version])
            XCTAssertEqual(services.tiles.map(\.state), [components.apache, components.puma, components.mariaDB].map {
                RedmineServicePresentation(component: $0, fallback: .checking)
            })
            let removing = RedmineServiceTiles(state: state, registration: .removingAgent, components: components)
            XCTAssertEqual(removing.heading, appText("redmine.unregister-in-progress") + " · " + appText("redmine.unregister-stage.removingAgent"))
            XCTAssertEqual(removing.tiles.map(\.state), [.unavailable, .unavailable, .unavailable])
        }
    }

    func testDashboardServiceGroupsKeepOwnersAndProcessStatesSeparate() {
        func site(_ name: String, _ web: RedmineComponentState, _ database: RedmineComponentState,
                  state: RedmineServicePresentation) -> DashboardServiceGroups.RedmineSite {
            var site = DashboardSite(id: name.lowercased(), name: name, php: nil, usesDatabase: true,
                url: URL(fileURLWithPath: "/unused"), published: state == .running, generations: nil, lastError: nil)
            site.kind = .redmine
            site.redmineCreationID = UUID()
            let version = RedmineComponentVersion("1.2", source: .inUse)
            return .init(site: site, state: state,
                         components: .init(redmine: version, puma: .init(state: web, version: version),
                                           ruby: version, apache: .init(state: web, version: version),
                                           mariaDB: .init(state: database, version: version)), error: nil)
        }
        let statuses = ["apache", "mariadb", "php-fpm-8.3"].map {
            ServiceStatus(service: $0, state: .running, alive: true, responding: true, pid: nil, checkedAt: Date(), error: nil)
        }
        let a = site("Redmine A", .stopped, .running, state: .databaseOnly)
        let b = site("Redmine B", .running, .running, state: .running)
        let groups = DashboardServiceGroups(statuses: statuses, transitions: ["mariadb": .stopping], statusFailed: false,
            versions: ["apache": .installed("2.4")], phpVersions: ["8.3": "8.3.9"],
            expectedPHP: ["8.6", "8.3", "8.5", "8.4"], redmine: [a, b])
        let regular = appText("dashboardView.services-websites")
        let dedicated = appText("dashboardView.services-redmine")
        let partial = [appText("redmine.services-running", "1", "2"),
                       appText("redmine.services-stopped-count", "1")].joined(separator: " · ")
        XCTAssertEqual(groups.web.map(\.name), ["Apache", "Apache", "Puma"])
        XCTAssertEqual(groups.web.map(\.owner), [regular, dedicated, dedicated])
        XCTAssertEqual(groups.web.map(\.state), [ServiceState.running.label, partial, partial])
        XCTAssertEqual(groups.web.map(\.running), [true, false, false])
        for tile in groups.web.dropFirst() {
            XCTAssertEqual(tile.icon, "circle.lefthalf.filled")
            XCTAssertNotEqual(tile.icon, ServicePresentation.icon(nil))
            for (language, label) in [("ja", "部分稼働"), ("en", "Partially running")] {
                Localization.$languageOverride.withValue(language) {
                    XCTAssertTrue(tile.accessibilityLabel.contains(label))
                }
            }
            XCTAssertTrue(tile.accessibilityLabel.contains(partial))
        }
        XCTAssertEqual(groups.web.first?.version, "2.4")
        XCTAssertEqual(groups.web[2].sites.map { $0.site.name }, ["Redmine A", "Redmine B"])
        XCTAssertEqual(groups.web[2].sites.first?.runtime,
                       appText("redmine.ruby-runtime", appText("redmine.version-in-use", "1.2")))
        XCTAssertTrue(groups.web[2].sites.first?.summary?.contains(RedmineServicePresentation.databaseOnly.label) == true)
        XCTAssertEqual(groups.database.map(\.name), ["MariaDB", "MariaDB"])
        XCTAssertEqual(groups.database.map(\.owner), [regular, dedicated])
        XCTAssertEqual(groups.database.map(\.state), [ServiceState.stopping.label, appText("redmine.services-running", "2", "2")])
        XCTAssertTrue(groups.database[1].running)
        XCTAssertEqual(groups.database[1].icon, ServicePresentation.icon(.running))
        XCTAssertEqual(groups.php.map(\.name), ["PHP-FPM 8.3", "PHP-FPM 8.4", "PHP-FPM 8.5", "PHP-FPM 8.6"])
        XCTAssertEqual(groups.php.map(\.owner), [regular, regular, regular, regular])
        XCTAssertEqual(groups.php.map(\.running), [true, false, false, false])
        XCTAssertEqual(groups.php.map(\.version), ["8.3.9", nil, nil, nil])
        let ids = (groups.web + groups.database + groups.php).map(\.id)
        XCTAssertEqual(Set(ids).count, ids.count)
    }

    func testSharedRegistrationIsCountedWithoutBorrowingAnotherServicesState() {
        var site = DashboardSite(id: "shared", name: "Shared", php: nil, usesDatabase: true,
            url: URL(fileURLWithPath: "/unused"), published: false, generations: nil, lastError: nil)
        site.kind = .redmine
        let missing = DashboardServiceGroups.RedmineSite(site: site, state: .installRequired, components: nil,
                                                         error: nil, canRestore: true)
        let single = DashboardServiceGroups(statuses: [], transitions: [:], statusFailed: false,
            versions: [:], phpVersions: [:], expectedPHP: [], redmine: [missing])
        XCTAssertEqual(single.web[1].state, appText("redmine.not-installed-here"))
        XCTAssertEqual(single.web[1].sites[0].state,
                       RedmineServicePresentation.installRequired.label(canRestore: true))
        site = DashboardSite(id: "unverified", name: "Unverified", php: nil, usesDatabase: true,
            url: URL(fileURLWithPath: "/unused"), published: false, generations: nil, lastError: nil)
        site.kind = .redmine
        let unverified = DashboardServiceGroups.RedmineSite(site: site, state: .unavailable, components: nil, error: "fixture")
        let multiple = DashboardServiceGroups(statuses: [], transitions: [:], statusFailed: false,
            versions: [:], phpVersions: [:], expectedPHP: [], redmine: [missing, unverified])
        let expected = [appText("redmine.services-running", "0", "2"), appText("redmine.services-missing-count", "1"),
                        appText("redmine.services-unverified-count", "1")].joined(separator: " · ")
        XCTAssertEqual(multiple.database[1].state, expected)
        XCTAssertFalse(multiple.database[1].running)
        XCTAssertEqual(multiple.database[1].icon, ServicePresentation.icon(nil))
        let allMissing = DashboardServiceGroups(statuses: [], transitions: [:], statusFailed: false,
            versions: [:], phpVersions: [:], expectedPHP: [], redmine: [missing, missing])
        XCTAssertEqual(allMissing.database[1].icon, ServicePresentation.icon(.stopped))
    }

    func testRedmineLaunchIdentityRequiresCreationIDAndActiveRegistration() {
        var site = DashboardSite(id: "issues", name: "Issues", php: nil, usesDatabase: true,
            url: URL(fileURLWithPath: "/unused"), published: false, generations: nil, lastError: nil)
        site.kind = .redmine
        XCTAssertNil(LaunchPresentation.redmineIdentity(site))
        let creation = UUID()
        site.redmineCreationID = creation
        XCTAssertEqual(LaunchPresentation.redmineIdentity(site), .init(id: "redmine:issues", creationID: creation))
        site.redmineUnregistrationStage = .removingAgent
        XCTAssertNil(LaunchPresentation.redmineIdentity(site))
    }

    func testEnglishServiceSummaryUsesSingularAndPluralCounts() {
        Localization.$languageOverride.withValue("en") {
            let summary = RedmineServiceObservation.summary
            XCTAssertEqual(summary([.running, .startupFailed, .unavailable]),
                           "1/3 running · 1 startup failure · 1 unverified site")
            XCTAssertEqual(summary([.startupFailed, .startupFailed, .unavailable, .unavailable]),
                           "0/4 running · 2 startup failures · 2 unverified sites")
        }
    }

    func testServiceGuidancePreservesExistingInstructionsAndCompletesOtherReasons() {
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                let withGuidance = RedmineServiceObservation.withServiceGuidance
                for (key, argument) in [
                    ("redmine.supervisor-ownership-unverified", "supervisor-direct"),
                    ("redmine.supervisor-record-unverified", "supervisor-direct"),
                    ("redmine.supervisor-exit-code", "126"),
                    ("redmine.supervisor-exit-signal", "9"),
                ] {
                    let reason = Localization.text(key, arguments: [argument])
                    XCTAssertTrue(reason.localizedCaseInsensitiveContains(appText("redmine.logs")))
                    XCTAssertEqual(withGuidance(reason), reason)
                }
                let reason = Localization.text("redmine.child-exited", arguments: [])
                let guided = appText("redmine.state-check-guidance", reason)
                XCTAssertEqual(withGuidance(reason), guided)
                XCTAssertEqual(withGuidance(guided), guided)
                let failed = RedmineServiceObservation(runtime: .init(installed: true, responding: false,
                    startupFailure: reason, hasLiveProcesses: false, agentLoaded: false, recoveryRequired: false,
                    mariaDBRunning: false))
                XCTAssertEqual(failed.state, .startupFailed)
                XCTAssertEqual(failed.error, guided)
            }
        }
    }

    func testJapaneseServiceActionNamesIncludeSpacingBeforeParticle() {
        Localization.$languageOverride.withValue("ja") {
            for (key, expected) in [
                (RedmineControl.start.key, "Demo Tracker の起動"),
                ("dashboardView.stop", "Demo Tracker の停止"),
                (RedmineControl.restart.key, "Demo Tracker の再起動"),
            ] {
                XCTAssertEqual(appText("redmine.service-action-site", appText(key), "Demo Tracker"), expected)
            }
        }
    }

    func testPerSiteControlsRespectLiveProcessesErrorsAndOtherOperations() {
        func observation(live: Bool, failure: String? = nil) -> RedmineServiceObservation {
            RedmineServiceObservation(runtime: RedmineDashboardRuntime(installed: true, responding: live,
                                      startupFailure: failure, hasLiveProcesses: live, agentLoaded: false,
                                      recoveryRequired: false, mariaDBRunning: live))
        }
        let failure = Localization.text("redmine.supervisor-exit-code", arguments: ["126"])
        let first = observation(live: false, failure: failure)
        let second = observation(live: true)
        XCTAssertEqual(first.error, failure)
        XCTAssertTrue(first.permits(.start, busy: false, unregistering: false))
        XCTAssertFalse(first.permits(.stop, busy: false, unregistering: false))
        XCTAssertFalse(second.permits(.start, busy: false, unregistering: false))
        XCTAssertTrue(second.permits(.stop, busy: false, unregistering: false))
        XCTAssertTrue(second.permits(.restart, busy: false, unregistering: false))
        let unknown = RedmineServiceObservation(error: "Unknown owner. Open Service logs.")
        XCTAssertEqual(unknown.state, .unavailable)
        XCTAssertEqual(unknown.error, "Unknown owner. Open Service logs.")
        for action in [RedmineControl.start, .stop, .restart] {
            XCTAssertFalse(unknown.permits(action, busy: false, unregistering: false))
            XCTAssertFalse(first.permits(action, busy: true, unregistering: false))
            XCTAssertFalse(second.permits(action, busy: true, unregistering: false))
            XCTAssertFalse(second.permits(action, busy: false, unregistering: true))
        }
    }

    func testAutomaticLANPreviewUsesUnsavedSelectionRegardlessOfEnablement() throws {
        let flags = UInt32(IFF_UP | IFF_RUNNING)
        let network = RedmineLANNetwork(interfaces: [
            .init(name: "en0", kind: "IEEE80211", flags: flags, address: 0xc0000201, mask: 0xffffff00),
            .init(name: "en1", kind: "Ethernet", flags: flags, address: 0xc6336411, mask: 0xfffffff0),
        ], primaryInterface: "en0")
        var settings = RedmineLANSettings()
        let automatic = try RedmineAutomaticLANPresentation(network: network, settings: settings)
        XCTAssertTrue(automatic.interfaceLabel.contains("en0"))
        XCTAssertEqual(automatic.address, "192.0.2.1")
        XCTAssertEqual(automatic.cidr, "192.0.2.0/24")
        XCTAssertEqual(automatic.portText, appText("redmine.lan-port-assigned-on-save"))
        XCTAssertNil(automatic.url)

        settings.interface = "en1"
        settings.automaticPort = 49152
        for enabled in [false, true] {
            settings.enabled = enabled
            let selected = try RedmineAutomaticLANPresentation(network: network, settings: settings)
            XCTAssertTrue(selected.interfaceLabel.contains("en1"))
            XCTAssertEqual(selected.address, "198.51.100.17")
            XCTAssertEqual(selected.cidr, "198.51.100.16/28")
            XCTAssertEqual(selected.portText, "49152")
            XCTAssertEqual(selected.url?.absoluteString, "http://198.51.100.17:49152/")
        }
    }

    func testAutomaticLANPreviewReportsNoCandidate() {
        let network = RedmineLANNetwork(interfaces: [], primaryInterface: nil)
        var settings = RedmineLANSettings()
        for selection in [nil, "en99"] as [String?] {
            settings.interface = selection
            XCTAssertThrowsError(try RedmineAutomaticLANPresentation(network: network, settings: settings)) {
                XCTAssertEqual($0.localizedDescription, network.selectionIssue(for: selection))
            }
        }
    }

    func testLANPreviewShowsEditsAndHidesAnUnchangedRunningConfiguration() throws {
        let running = RedmineAvailability(installed: true, running: true, responding: true,
                                          recovery: false, busy: false, passwordVerified: true)
        let stopped = RedmineAvailability(installed: true, running: false, responding: false,
                                          recovery: false, busy: false, passwordVerified: true)
        var saved = RedmineLANSettings()
        XCTAssertTrue(running.showsLANPreview(settings: saved, input: .init(), saved: saved))
        saved.enabled = true
        XCTAssertFalse(running.showsLANPreview(settings: saved, input: .init(), saved: saved))
        XCTAssertFalse(stopped.showsLANPreview(settings: saved, input: .init(), saved: saved))

        var edited = saved
        edited.interface = "en1"
        XCTAssertTrue(running.showsLANPreview(settings: edited, input: .init(), saved: saved))

        saved.mode = .manual
        saved.manual = try RedmineLAN(address: "192.0.2.10", port: 8081, allowed: ["192.0.2.0/24"])
        var input = RedmineLANInput(lan: saved.manual)
        XCTAssertFalse(running.showsLANPreview(settings: saved, input: input, saved: saved))
        input.port = "8082"
        XCTAssertTrue(running.showsLANPreview(settings: saved, input: input, saved: saved))
    }

    func testUnregistrationDisablesSiteActionsAndLabelsTheState() {
        XCTAssertEqual(RedmineRegistrationPresentation.key(nil), "redmine.name")
        XCTAssertEqual(RedmineRegistrationPresentation.key(.removingAgent), "redmine.unregister-in-progress")
        XCTAssertEqual(RedmineRegistrationPresentation.key(.unregistered), "redmine.unregister-complete")
        for stage in [RedmineUnregistrationStage.verifying, .unregistered] {
            let stopped = RedmineAvailability(installed: true, running: false, responding: false,
                                              recovery: false, busy: false, passwordVerified: true, unregistration: stage)
            let running = RedmineAvailability(installed: true, running: true, responding: true,
                                              recovery: false, busy: false, passwordVerified: true, unregistration: stage)
            XCTAssertFalse(stopped.canStart)
            XCTAssertFalse(stopped.canManage)
            XCTAssertFalse(stopped.canVerifyLAN)
            XCTAssertFalse(running.canOpen)
            XCTAssertFalse(running.canStop)
        }
    }

    func testLANIsEditableWhileRunningAndChecksThePasswordForNewSites() {
        func state(installed: Bool = true, running: Bool = false, recovery: Bool = false,
                   busy: Bool = false, verified: Bool = true, imported: Bool = false) -> RedmineAvailability {
            RedmineAvailability(installed: installed, running: running, responding: running,
                                recovery: recovery, busy: busy, passwordVerified: verified, importedFromBackup: imported)
        }
        XCTAssertTrue(state().canVerifyLAN)
        XCTAssertTrue(state(verified: false).canEditLAN)
        XCTAssertTrue(state(verified: false).canVerifyLAN)
        XCTAssertTrue(state().showsPasswordVerified)
        XCTAssertFalse(state(verified: false).showsPasswordVerified)
        for verified in [false, true] {
            let imported = state(verified: verified, imported: true)
            XCTAssertTrue(imported.canEditLAN)
            XCTAssertFalse(imported.canVerifyLAN)
            XCTAssertFalse(imported.showsPasswordVerified)
        }
        XCTAssertTrue(state(running: true, verified: false).canEditLAN)
        XCTAssertTrue(state(running: true, verified: false).canVerifyLAN)
        for unavailable in [state(installed: false), state(recovery: true), state(busy: true)] {
            XCTAssertFalse(unavailable.canEditLAN)
            XCTAssertFalse(unavailable.canVerifyLAN)
        }
        XCTAssertTrue(state(running: true).canOpen)
        XCTAssertFalse(state(running: true, recovery: true).canOpen)
        XCTAssertTrue(state().canStart)
        XCTAssertFalse(state(running: true).canStart)
    }

    func testLANRecoveryShowsDisableEvenWhenWebIsUnavailable() throws {
        let url = try XCTUnwrap(URL(string: "http://127.0.0.1:58472/"))
        var saved = RedmineLANSettings()
        saved.enabled = true
        let failed = RedmineAvailability(installed: true, running: true, responding: false,
                                         recovery: false, busy: false, passwordVerified: false)
        XCTAssertTrue(failed.canDisableLAN(saved))
        XCTAssertNil(failed.passwordURL(url))
        XCTAssertFalse(failed.canVerifyLAN)
        let local = RedmineAvailability(installed: true, running: true, responding: true,
                                        recovery: false, busy: false, passwordVerified: false)
        XCTAssertEqual(local.passwordURL(url)?.absoluteString, url.absoluteString + "my/password")
        XCTAssertTrue(local.canVerifyLAN)
        saved.enabled = false
        XCTAssertFalse(local.canDisableLAN(saved))
        XCTAssertEqual(RedmineServicePresentation.stopLabel(site: "Helpdesk", retrying: false),
                       appText("redmine.stop-site", "Helpdesk"))
    }

    func testLANInputUsesCoreValidation() throws {
        var input = RedmineLANInput()
        input.address = " 192.0.2.1 "
        input.port = "49152"
        input.allowlist = "192.0.2.0/24, 198.51.100.10\n203.0.113.0/24"
        let config = try input.configuration()
        XCTAssertEqual(config.address, "192.0.2.1")
        XCTAssertEqual(config.port, 49152)
        XCTAssertEqual(config.allowed, ["192.0.2.0/24", "198.51.100.10", "203.0.113.0/24"])
        input.allowlist = "192.0.2.0/99"
        XCTAssertThrowsError(try input.configuration())
        input.port = "70000"
        XCTAssertThrowsError(try input.configuration())
    }
}

extension RedminePresentationTests {
    func testReviewRecoveryWarningWaitsForSuccess() {
        for language in ["ja", "en"] {
            Localization.$languageOverride.withValue(language) {
                var value = RestoreProgress(site: "tracker", importing: false, operation: .save(.manual))
                var run = RedmineRun(id: UUID(), trigger: .manual, slot: nil, retry: 0, startedAt: Date(), endedAt: Date(),
                                     recovery: .failed, inProgress: true)
                value.receive(.init(value.id, .resumeRedmine, .started, run: run))
                XCTAssertEqual(value.causeLabel, appText("progress.savingRecoveryFailed"))
                run.result = .success
                run.inProgress = false
                value.receive(.init(value.id, .cleanUp, .started, run: run))
                XCTAssertEqual(value.causeLabel, appText("progress.savingRecoveryFailed"))
                value.succeed()
                XCTAssertEqual(value.causeLabel, appText("progress.savedRecoveryFailed"))
            }
        }
    }
}
