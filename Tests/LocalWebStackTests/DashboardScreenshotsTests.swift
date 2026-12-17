import AppKit
import LocalWebCore
import SwiftUI
import WebKit
import XCTest
@testable import LocalWebCore
@testable import LocalRedmineServer

final class DashboardScreenshotsTests: XCTestCase {
    private let helpDiagrams = [
        ("architecture", "architecture"), ("backup", "data-and-backup"),
        ("restore", "backup-restore"), ("another-mac", "another-mac"), ("lan", "lan-access")
    ]

    @MainActor
    func testHelpDocumentIsBundled() throws {
        var referenceIDs: Set<String>?
        for (language, title) in [("ja", "Local Redmine Server のヘルプ"), ("en", "Local Redmine Server Help")] {
            try Localization.$languageOverride.withValue(language) {
                let document = try XCTUnwrap(DashboardHelp.documentURL)
                let html = try String(contentsOf: document, encoding: .utf8)
                XCTAssertTrue(html.contains("<title>\(title)</title>"))
                XCTAssertTrue(html.contains("href=\"#architecture\""))
                XCTAssertTrue(html.contains("id=\"architecture\""))
                XCTAssertTrue(html.contains(#"id="quit-behavior""#))
                let ids = html.matches(of: /\bid="([^"]+)"/).map { String($0.1) }
                let links = html.matches(of: /\bhref="#([^"]+)"/).map { String($0.1) }
                let anchors = Set(ids)
                let images = html.matches(of: /<img src="([^"]+)"/).map { String($0.1) }
                XCTAssertEqual(images, helpDiagrams.map { "diagram-\($0.1).svg" })
                for image in images {
                    let url = document.deletingLastPathComponent().appending(path: image)
                    XCTAssertTrue(FileManager.default.isReadableFile(atPath: url.path), image)
                }
                XCTAssertEqual(anchors.count, ids.count)
                XCTAssertTrue(Set(links).isSubset(of: anchors))
                if let referenceIDs { XCTAssertEqual(anchors, referenceIDs) }
                referenceIDs = anchors
            }
        }
    }

    @MainActor
    func testHelpExplainsTheSavedLANAndStartupPasswordConditionsTogether() throws {
        for (language, savedLAN, passwordCheck) in [
            ("ja", "保存済みの設定で LAN 公開が有効", "起動時に初期管理者パスワードが未変更、または変更を確認できない"),
            ("en", "the saved settings enable LAN publishing", "the startup check cannot confirm that the initial administrator password has changed"),
        ] {
            try Localization.$languageOverride.withValue(language) {
                let document = try XCTUnwrap(DashboardHelp.documentURL)
                let html = try String(contentsOf: document, encoding: .utf8)
                XCTAssertTrue(html.components(separatedBy: "</p>").contains { paragraph in
                    paragraph.contains(savedLAN) && paragraph.contains(passwordCheck)
                }, language)
            }
        }
    }

    @MainActor
    func testDatabaseAdminTextWrapsAtBothPanelWidths() throws {
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                let socket = "/synthetic/" + String(repeating: "long-directory/", count: 8) + "mariadb.sock"
                let cases: [DatabaseAdminBlock] = [.unset, .databaseStopped, .accountUnavailable]
                let samples = cases.map { block in
                    let guidance = DatabaseAdminPresentation.guidance(block: block, hasPHP: true)
                    return guidance.reason + " " + guidance.next
                } + [socket, Localization.text("dbAdmin.login-steps", arguments: [])]
                for windowWidth in [800, 1040] {
                    let width = CGFloat(windowWidth - 1) / 2 - 24
                    for sample in samples {
                        let text = DatabaseAdminText(sample).font(.callout).lineLimit(1)
                        let natural = try XCTUnwrap(ImageRenderer(content: text).cgImage)
                        let wrapped = try XCTUnwrap(ImageRenderer(content: text.frame(width: width)).cgImage)
                        if CGFloat(natural.width) > width {
                            XCTAssertGreaterThan(wrapped.height, natural.height, "\(language) / \(windowWidth): \(sample)")
                        }
                    }
                }
            }
        }
    }

    @MainActor
    func testDashboardOfflineRefreshAndReconnect() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        try stack.initializeForThisMac()
        try installRedmineFixture(in: stack, id: "tracker", name: "Sample Tracker")
        let settings = try stack.settings()
        let model = DashboardModel(stack: stack)
        func waitFor(_ access: DashboardDataFolder) async throws -> DashboardSite {
            let deadline = ContinuousClock.now + .seconds(8)
            while ContinuousClock.now < deadline {
                if !model.busy, model.configuration?.dataFolder == access, let site = model.selectedSite,
                   model.redmineServiceState(site) == .stopped { return site }
                model.checkStatus()
                try await Task.sleep(for: .milliseconds(40))
            }
            XCTFail("Dashboard did not reach \(access)")
            return try XCTUnwrap(model.selectedSite)
        }
        model.reloadSites()
        let initial = try await waitFor(.ready)
        let away = settings.sharedRoot.appendingPathExtension("away")
        try fs.moveItem(at: settings.sharedRoot, to: away)
        let local = try await waitFor(.missing)
        XCTAssertEqual(local.redmineCreationID, initial.redmineCreationID)
        XCTAssertFalse(model.canControlRedmine(local, action: .start))
        let status = try await model.readRedmineStatus(local, previous: nil).0
        XCTAssertTrue(status.localVerifiedGenerations?.isEmpty == true)
        XCTAssertFalse(model.canRestoreLocal(local, status: status))
        var available = status
        let context = try XCTUnwrap(stack.redmineShutdownContext(local.id))
        available.localVerifiedGenerations = [RedmineGeneration(context, parent: nil)]
        XCTAssertTrue(model.canRestoreLocal(local, status: available))
        if let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] {
            let output = URL(fileURLWithPath: path, isDirectory: true)
            try directory(output)
            available.temporaryData = [.init(path: "/private/tmp/lrs-verify-example", logicalBytes: 1024,
                reason: "unmarked", message: coreText("temporary.unmarked"), nextAction: coreText("temporary.review"))]
            model.setBackupScreenshotState(available, times: .init(creationID: context.creationId, retrying: false,
                deferred: false, success: nil, next: nil, failureDate: nil, failure: nil))
            try await captureFolder(model, name: "offline", output: output)
        }
        available.scope = .db
        XCTAssertFalse(model.canRestoreLocal(local, status: available))
        XCTAssertTrue(entryIsMissing(settings.sharedRoot))
        try fs.moveItem(at: away, to: settings.sharedRoot)
        let restored = try await waitFor(.ready)
        XCTAssertEqual(restored.name, "Sample Tracker")
        XCTAssertTrue(model.canControlRedmine(restored, action: .start))
    }

    @MainActor
    private func renderSiteDashboard(_ model: DashboardModel, to output: URL, width: Int = 1040, height: Int = 740) async throws {
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: .aqua)
        defer { window.close() }
        let hosting = NSHostingView(rootView: DashboardView(model: model)
            .background(Color(nsColor: .windowBackgroundColor)).environment(\.locale, AppLocalization.locale))
        window.contentView = hosting
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        // Yield the main actor for the selected site's asynchronous status refresh.
        try await Task.sleep(for: .seconds(1))
        // Redraw in the test's task-local language after SwiftUI's own refresh.
        model.objectWillChange.send()
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        try saveBitmap(hosting, to: output)
    }

    @MainActor
    private func captureFolder(_ model: DashboardModel, name: String, output: URL) async throws {
        for language in ["ja", "en"] {
            try await Localization.$languageOverride.withValue(language) {
                try await renderSiteDashboard(model, to: output.appending(path: "\(name)-\(language)-min.png"),
                                              width: 800, height: 520)
            }
        }
    }

    @MainActor
    func testDashboardFolderActions() async throws {
        let cases: [(DashboardDataFolder, changedDB: Bool, start: Bool, stop: Bool, restore: Bool, verify: Bool)] = [
            (.ready, false, true, true, true, true), (.missing, false, false, true, true, true),
            (.noRegistry, false, false, true, true, true), (.denied, false, false, true, false, true),
            (.readOnly, false, true, true, true, true), (.mismatch, false, false, true, false, false),
            (.ready, true, false, true, false, false)
        ]
        for (folder, changedDB, start, stop, restore, verify) in cases {
            let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"].map { URL(fileURLWithPath: $0) }
            let root = (base ?? fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
            try stack.initializeForThisMac()
            try installRedmineFixture(in: stack, id: "tracker", name: "Sample Tracker")
            let context = try stack.redmineContext("tracker")
            let settings = context.settings
            let id = context.site.id
            switch folder {
            case .ready:
                if changedDB {
                    let bytes = try Data(contentsOf: settings.sites)
                    var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]])
                    rows[0]["database"] = "lw_changed"
                    try JSONSerialization.data(withJSONObject: rows).write(to: settings.sites)
                }
            case .missing: try fs.moveItem(at: settings.sharedRoot, to: root.appending(path: "away"))
            case .noRegistry: try fs.moveItem(at: settings.sites, to: root.appending(path: "away"))
            case .denied: XCTAssertEqual(chmod(settings.sites.path, 0), 0)
            case .readOnly:
                try directory(settings.redmineBackups)
                XCTAssertEqual(chmod(settings.redmineBackups.path, 0o500), 0)
            case .mismatch: try save("[", to: settings.sites)
            }
            XCTAssertEqual((try? stack.redmineGenerationCopies(id: id, creationID: context.creationId)) != nil,
                           verify, folder.rawValue)
            for running in [false, true] {
                let model = DashboardModel(stack: stack, readRedmineRuntime: { _, _ in
                    .init(installed: true, responding: running, startupFailure: nil, hasLiveProcesses: running,
                          agentLoaded: false, recoveryRequired: false, mariaDBRunning: running,
                          scope: running ? .full : nil, supervisorRunning: running)
                })
                model.reloadSites()
                let deadline = ContinuousClock.now + .seconds(8)
                while ContinuousClock.now < deadline {
                    if !model.busy, let site = model.selectedSite,
                       model.redmineServiceState(site) == (running ? .running : .stopped) { break }
                    try await Task.sleep(for: .milliseconds(30))
                }
                let site = try XCTUnwrap(model.selectedSite)
                XCTAssertEqual(model.configuration?.dataFolder, folder)
                XCTAssertEqual(model.redmineServiceState(site), running ? .running : .stopped, folder.rawValue)
                XCTAssertEqual(model.canControlRedmine(site, action: .start), start && !running, folder.rawValue)
                XCTAssertEqual(model.canControlRedmine(site, action: .stop), stop && running, folder.rawValue)
                XCTAssertEqual(model.canControlRedmine(site, action: .restart), start && running, folder.rawValue)
                if !running {
                    var status = try? stack.redmineStatusForDashboard(id: id, expectedCreationID: context.creationId)
                    status?.localVerifiedGenerations = [RedmineGeneration(context, parent: nil)]
                    let available = status.map { model.canRestoreGeneration(site, status: $0) } ?? false
                    XCTAssertEqual(available, restore, folder.rawValue)
                }
                if running, changedDB || [.missing, .readOnly, .mismatch].contains(folder),
                   let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] {
                    try await captureFolder(model, name: changedDB ? "fix1-database" : "fix1-\(folder.rawValue)", output: URL(fileURLWithPath: path))
                }
            }
        }
    }

    @MainActor
    func testRenderOperationScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] else {
            throw XCTSkip("Set LOCALREDMINE_SCREENSHOTS_DIR to render operation screens")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try directory(output)
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        try installRedmineFixture(in: stack, id: "tracker", name: "Sample Tracker")
        let model = DashboardModel(stack: stack, readRedmineRuntime: { _, _ in
            .init(installed: true, responding: true, startupFailure: nil, hasLiveProcesses: true, agentLoaded: false,
                  recoveryRequired: false, mariaDBRunning: true, scope: .full, supervisorRunning: true)
        })
        model.reloadSites()
        let deadline = ContinuousClock.now + .seconds(10)
        while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        let site = try XCTUnwrap(model.configuration?.sites.first { $0.id == "tracker" })
        let creation = try XCTUnwrap(site.redmineCreationID)
        let status = try stack.redmineStatusForDashboard(id: site.id)
        model.selectSite(site.id)
        try verifyPeriodicScroll(model: model, site: site, status: status)
        let scenarios: [(String, RestoreStep)] = [
            ("saving", .verifySave), ("paused", .saveDatabase), ("failed", .saveDatabase), ("retry", .publishSave),
            ("size-limit", .createSave), ("unclassified", .saveCheck),
            ("quit", .createSave), ("hyperv-running", .expandSQL), ("hyperv-complete", .registerImport),
            ("hyperv-failed", .loadSQL), ("restoring", .restoreDatabase), ("recovering", .prepare),
            ("restore-error", .switchData), ("generation-import", .placeSite)
        ]
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                for dark in [false, true] {
                    for (name, current) in scenarios {
                        let start = Date() - 125
                        let importing = name.hasPrefix("hyperv")
                        let trigger: RedmineRun.Trigger = name == "quit" ? .quit : name == "saving" ? .manual : .periodic
                        let restoring = ["restoring", "recovering", "restore-error", "generation-import"].contains(name)
                        let plan = importing ? RestoreStep.hyperV : restoring ?
                            (name == "generation-import" ? RestoreStep.placement : RestoreStep.replacement(running: true)) : RestoreStep.save
                        let failed = ["failed", "retry", "hyperv-failed", "size-limit", "unclassified", "restore-error"].contains(name)
                        var progress = RestoreProgress(site: site.id, importing: importing || name == "generation-import", start: start,
                            operation: importing ? .hyperV(checkOnly: false) : restoring ? .restore : .save(trigger), creationID: creation)
                        var run = RedmineRun(id: UUID(), trigger: trigger, slot: nil, retry: 0, startedAt: start,
                            endedAt: start + 125, result: .failed, failureStage: name == "retry" ? .publication : .capture,
                            causeCode: failed ? .space : nil, recovery: name == "failed" ? .failed : .confirmed,
                            recoveryCause: name == "failed" ? .restartFailed : nil)
                        if name == "size-limit" {
                            run.causeCode = .size
                            run.measurement = .init(actual: 17 << 30, limit: 16 << 30)
                            run.failureStage = .local
                        } else if name == "unclassified" {
                            run.causeCode = .unknown
                            run.failureStage = .checking
                            run.recovery = .notNeeded
                        }
                        for (index, step) in plan.enumerated() {
                            let date = start + Double(index * 10)
                            progress.receive(.init(progress.id, step, .started, time: date, plan: plan,
                                detail: name == "paused" ? .paused : name == "recovering" ? .recover : nil,
                                run: importing || restoring ? nil : run,
                                sourceFolder: importing ? "2026-12-14_0200" : nil))
                            if step == current {
                                if failed {
                                    progress.receive(.init(progress.id, step, .failed(.unknown, importing ? .database : .other)))
                                    if name == "unclassified" {
                                        let error = LocalWebError(StoredMessage("redmine.trial.unavailable"))
                                        progress.recordFailure(error, redacted: stack.redacted(error.localizedDescription))
                                    }
                                    if importing { progress.importState = .retry }
                                    if restoring || importing {
                                        progress.recordFailure(redacted: String(repeating: appText("redmine.recovery-required") + " /synthetic/long/path/\n", count: 32))
                                    }
                                } else if name == "hyperv-complete" {
                                    progress.receive(.init(progress.id, step, .completed))
                                    progress.succeed()
                                } else if name != "paused" && name != "quit" && name != "recovering" {
                                    progress.receive(.init(progress.id, step, .updated, amount: .init(28_000_000, of: 90_000_000, unit: .bytes)))
                                }
                                break
                            }
                            progress.receive(.init(progress.id, step, .completed, time: date + 10))
                        }
                        let file = output.appending(path: "\(name)-\(language)-\(dark ? "dark" : "light")-min.png")
                        let sizes = [(800, 520), (1040, 640), (1440, 900)]
                        let base = file.deletingPathExtension().lastPathComponent.dropLast(3)
                        if importing || name == "generation-import" {
                            let view = DashboardPanel(title: appText("redmine.add-site"), close: {}, closeDisabled: progress.end == nil, scrollContent: false) {
                                HyperVProgressPanel(progress: progress, home: URL(fileURLWithPath: "/synthetic/Local"),
                                    cancel: {}, retry: {}, discard: {})
                                if failed { Button(appText("progress.back")) {} }
                            }
                            let panel = importing ? AnyView(view) : AnyView(RestoreProgressPanel(model: model, progress: progress, inSheet: true))
                            try render(panel, width: 660, height: 435, to: file, dark: dark)
                            for (w, h) in sizes {
                                try render(panel.frame(width: 660, height: 435).background(.regularMaterial).shadow(radius: 6)
                                    .frame(maxWidth: .infinity, maxHeight: .infinity), width: w, height: h,
                                    to: output.appending(path: "\(base)\(w)x\(h).png"), dark: dark)
                            }
                            if !dark && name == "hyperv-running" {
                                try Data(contentsOf: file).write(to: output.appending(path: "hyperv-progress-\(language).png"))
                            }
                        } else {
                            model.setBackupScreenshotState(status, times: .init(creationID: creation, retrying: name == "retry",
                                deferred: false, success: nil, next: Date() + 300, failureDate: nil, failure: nil,
                                retryNumber: name == "retry" ? 2 : 0))
                            model.setOperationScreenshotState(progress, quit: name == "quit")
                            for (w, h) in sizes {
                                let destination = w == 800 ? file : output.appending(path: "\(base)\(w)x\(h).png")
                                try render(DashboardView(model: model), width: w, height: h, to: destination, dark: dark)
                            }
                            if !dark, let topic = ["saving": "progress", "failed": "failure", "quit": "quit"][name] {
                                let guide = output.appending(path: "backup-\(topic)-\(language).png")
                                let height = name == "failed" ? 780 : 706
                                try render(DashboardView(model: model), width: 960, height: height, to: guide)
                            }
                        }
                    }
                }
            }
        }
    }

    @MainActor
    private func verifyPeriodicScroll(model: DashboardModel, site: DashboardSite, status: RedmineStatus) throws {
        _ = NSApplication.shared
        model.setBackupScreenshotState(status, times: .init(creationID: try XCTUnwrap(site.redmineCreationID),
            retrying: false, deferred: false, success: nil, next: nil, failureDate: nil, failure: nil))
        let rect = NSRect(x: 0, y: 0, width: 420, height: 360)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let hosting = NSHostingView(rootView: RedminePanel(site: site, model: model, status: status))
        window.contentView = hosting
        hosting.frame = rect
        func scrollView(_ view: NSView) -> NSScrollView? {
            if let scroll = view as? NSScrollView { return scroll }
            for child in view.subviews {
                if let found = scrollView(child) { return found }
            }
            return nil
        }
        func layout() {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.05))
            hosting.layoutSubtreeIfNeeded()
        }
        layout()
        let scroll = try XCTUnwrap(scrollView(hosting))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: 120))
        scroll.reflectScrolledClipView(scroll.contentView)
        layout()
        let offset = scroll.contentView.bounds.minY
        XCTAssertGreaterThan(offset, 0)
        var save = RestoreProgress(site: site.id, importing: false, operation: .save(.periodic),
                                   creationID: site.redmineCreationID)
        for phase in 0...2 {
            if phase == 1 { save.succeed() }
            if phase == 2 { model.dismissSave(save) }
            else { model.setOperationScreenshotState(save) }
            layout()
            XCTAssertTrue(scrollView(hosting) === scroll)
            XCTAssertEqual(scroll.contentView.bounds.minY, offset, accuracy: 1)
        }
    }

    @MainActor
    func testRenderRestoreProgressScreenshots() throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALREDMINE_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try directory(output)
        for language in ["ja", "en"] {
            try Localization.$languageOverride.withValue(language) {
                for dark in [false, true] {
                    for scenario in ["checking-backup", "importing-database", "placed-stopped", "failure-details", "recovered", "recovery-failed", "recovery-unverified"] {
                        let start = Date().addingTimeInterval(-252)
                        var value = RestoreProgress(site: "tracker", importing: false, start: start)
                        let id = value.id
                        let recovering = scenario.hasPrefix("recover")
                        let plan = recovering ? RestoreStep.replacement(running: true) : RestoreStep.placement
                        let duration = 252.0 / Double(plan.count)
                        for (index, step) in plan.enumerated() {
                            let date = start.addingTimeInterval(Double(index) * duration)
                            value.receive(.init(id, step, .started, time: date, plan: plan))
                            if scenario == "checking-backup", step == .verifyBackup {
                                value.receive(.init(id, step, .updated, detail: .hash,
                                                    amount: .init(120_000_000, of: 480_000_000, unit: .bytes)))
                                break
                            }
                            if scenario == "importing-database", step == .restoreDatabase {
                                value.receive(.init(id, step, .updated, detail: .importSQL))
                                break
                            }
                            if recovering, step == .startRedmine {
                                value.receive(.init(id, step, .failed(.placedButStartFailed, .other)))
                                value.recovery = scenario == "recovery-failed" ? .failed(.dependencies) : .returned
                                break
                            }
                            if scenario == "failure-details", step == .checkData {
                                value.receive(.init(id, step, .failed(.unchangedBeforeSwitch, .sql)))
                                break
                            }
                            value.receive(.init(id, step, .completed, time: date.addingTimeInterval(duration)))
                        }
                        if scenario == "placed-stopped" {
                            let json = """
                                {"id":"A15F2E3D-1234-4456-8765-0123456789AB","createdAt":805000000,
                                "site":"tracker","creationId":"\(UUID())","database":"lw_tracker","format":"localweb.redmine","version":1}
                                """
                            value.backup = try JSONDecoder().decode(RedmineGeneration.self, from: Data(json.utf8))
                            value.backup?.sourceMac = "Studio Mac"
                            value.succeed()
                        }
                        let appearance = dark ? "dark" : "light"
                        let name = "restore-\(language)-\(appearance)-\(scenario).png"
                        let details = scenario == "failure-details"
                        let height: CGFloat = details || recovering ? 800 : 590
                        let service = recovering ? (scenario == "recovered" ? "restore.responding" : "redmine.state-unverified") : "redmine.stopped"
                        let view = RestoreProgressView(progress: value, service: appText(service),
                            locations: details ? [FileManager.default.homeDirectoryForCurrentUser.appending(path: "redmine/tracker/state/install.json")] : [],
                            recoveryRequired: scenario == "recovery-unverified" ? nil : scenario == "recovery-failed",
                            start: {}, recover: scenario == "recovery-failed" ? {} : nil, close: {}, expanded: details)
                            .padding(22).frame(width: 590, height: height, alignment: .topLeading)
                        try render(view, width: 590, height: Int(height),
                                   to: output.appending(path: name), dark: dark)
                    }
                }
            }
        }
    }

    @MainActor
    func testRenderDashboardScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALREDMINE_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        for (language, start) in [("ja", "起動"), ("en", "Start")] {
            try await Localization.$languageOverride.withValue(language) {
                XCTAssertEqual(appText("dashboardView.start"), start)
                let output = URL(fileURLWithPath: path, isDirectory: true).appending(path: language)
                try await renderDashboardScreenshots(to: output)
            }
        }
    }

    @MainActor
    private func renderDashboardScreenshots(to output: URL) async throws {
        try directory(output)
        let unconfigured = LocalStack(home: FileManager.default.temporaryDirectory
            .appending(path: "screen-" + UUID().uuidString.prefix(8)))
        try render(DashboardView(model: DashboardModel(stack: unconfigured)), width: 1040, height: 668,
                   to: output.appending(path: "first-launch.png"))
        let date = Date(timeIntervalSince1970: 1_795_320_240)
        for count in [3, 10] {
            let root = FileManager.default.temporaryDirectory.appending(path: "screen-" + UUID().uuidString.prefix(8))
            defer { try? removeIfPresent(root) }
            let model = try await makeModel(phpCount: count, date: date, root: root)
            if count == 3 {
                model.selected = nil
                try render(DashboardView(model: model), width: 800, height: 520,
                           to: output.appending(path: "dashboard-db-admin-no-site-min.png"))
                model.selected = model.configuration?.sites.first?.id
            }
            for (size, width, height) in [("default", 1040, 800), ("min", 800, 520)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "dashboard-php\(count)-\(size).png"))
                if count == 10 {
                    try render(DashboardView(model: model, showsAllPHP: true), width: width, height: height,
                               to: output.appending(path: "dashboard-php\(count)-expanded-\(size).png"))
                }
            }
            if count == 3 {
                try render(DashboardView(model: model), width: 1040, height: 1000,
                           to: output.appending(path: "dashboard.png"))
                try await renderDatabaseAdminStates(model, to: output)
            }
        }
        for published in [true, false] {
            let root = FileManager.default.temporaryDirectory.appending(path: "screen-" + UUID().uuidString.prefix(8))
            defer { try? removeIfPresent(root) }
            let site = Site(id: "shop-demo", name: "Shop Demo", path: "shop-demo", kind: .php, database: "lw_shop_demo", php: "8.3")
            let model = try await makeModel(phpCount: 3, date: date, root: root, site: site, published: published)
            if published {
                try render(DashboardView(model: model), width: 1040, height: 740, to: output.appending(path: "php-site-running.png"))
                if let generation = model.configuration?.sites.first?.generations?.local {
                    model.message = coreText("stack.dashboard-saved", site.name, site.id, generation)
                }
            } else {
                model.message = coreText("stack.saved-unchanged", site.name, site.id)
            }
            let filename = published ? "save-database.png" : "stop-save-result.png"
            try render(DashboardView(model: model), width: 1040, height: 960, to: output.appending(path: filename))
        }
        try await renderRedmineServicesScreenshot(date: date, to: output)
        let report = SoftwareCheck(items: [
            .assess(name: "Homebrew", formula: nil, reasons: [coreText("softwareCheck.used-install-manage-apache-mariadb-php")],
                    installed: .installed("5.0.1"), packageVersion: nil, candidate: nil),
            .assess(name: "Apache", formula: "httpd", reasons: [coreText("softwareCheck.used-serve-sites")],
                    installed: .installed("2.4.71"), packageVersion: "2.4.71", candidate: "2.4.72"),
            .assess(name: "MariaDB", formula: "mariadb@11.8", reasons: [coreText("softwareCheck.uses-database", "WordPress")],
                    installed: .installed("11.8.10"), packageVersion: "11.8.10", candidate: "11.8.10"),
            .assess(name: "PHP 8.3", formula: "php@8.3", reasons: [coreText("softwareCheck.used-by", "WordPress")],
                    installed: .missing, packageVersion: nil, candidate: "8.3.37"),
        ], freshness: .stale(date - 8 * 24 * 60 * 60))
        try render(SoftwareCheckPanel(report: report, databaseAdminPHP: nil, checking: false, close: {}), width: 660, height: 435,
                   to: output.appending(path: "software-check.png"))
    }

    @MainActor
    private func renderRedmineServicesScreenshot(date: Date, to output: URL) async throws {
        let root = FileManager.default.temporaryDirectory.appending(path: "screen-" + UUID().uuidString.prefix(8))
        defer { try? removeIfPresent(root) }
        let runningID = "demo-tracker"
        let stoppedID = "sample-helpdesk"
        let site = Site(id: "demo-php", name: "Demo PHP", path: "demo-php", kind: .php,
                        database: "lw_demo_php", php: "8.3")
        let model = try await makeModel(phpCount: 3, date: date, root: root, site: site, runningRedmine: runningID)
        try installRedmineFixture(in: model.stack, id: runningID, name: "Demo Tracker")
        try installRedmineFixture(in: model.stack, id: stoppedID, name: "Sample Helpdesk", firstPort: 58474)
        model.reloadPHP()
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            let sites = model.configuration?.sites ?? []
            if !model.busy, model.databaseAdminSites.count == 2,
               let running = sites.first(where: { $0.id == runningID }), model.redmineServiceState(running) == .running,
               let stopped = sites.first(where: { $0.id == stoppedID }), model.redmineServiceState(stopped) == .stopped {
                break
            }
            try await Task.sleep(for: .milliseconds(10))
        }
        let running = try XCTUnwrap(model.configuration?.sites.first { $0.id == runningID })
        let stopped = try XCTUnwrap(model.configuration?.sites.first { $0.id == stoppedID })
        XCTAssertEqual(model.redmineServiceState(running), .running)
        XCTAssertEqual(model.redmineMariaDBState(running), .running)
        XCTAssertEqual(model.redmineServiceState(stopped), .stopped)
        XCTAssertEqual(model.redmineMariaDBState(stopped), .stopped)
        model.selectSite(runningID)
        XCTAssertEqual(model.launchSite?.id, runningID)
        XCTAssertTrue(model.redmineLaunchAction(.stop).enabled)
        // Leave room for all five Web tiles to show their owner and state above the controls.
        try render(DashboardView(model: model), width: 1420, height: 900,
                   to: output.appending(path: "redmine-services.png"))
    }

    #if DEBUG
    // Show the contents of both the history and restore pickers in the guide.
    private struct ExpandedGroups: DisclosureGroupStyle {
        func makeBody(configuration: Configuration) -> some View {
            DisclosureGroup(isExpanded: .constant(true)) {
                configuration.content
            } label: {
                configuration.label
            }
            .disclosureGroupStyle(.automatic)
        }
    }

    @MainActor
    func testRenderBackupScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALREDMINE_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        let output = URL(fileURLWithPath: path, isDirectory: true)
        try directory(output)
        let root = fs.temporaryDirectory.appending(path: "bk-" + UUID().uuidString.prefix(8))
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        let model = DashboardModel(stack: stack, readRedmineRuntime: { _, id in
            func component(_ version: String) -> RedmineComponent {
                .init(state: .running, version: .init(version, source: .inUse))
            }
            let components = RedmineComponents(redmine: .init(id == "tracker-trial" ? "7.0.999" : "7.0.4", source: .inUse),
                puma: component("7.2.0"), ruby: .init("4.0.4", source: .inUse),
                apache: component("2.4.71"), mariaDB: component("11.8.10"))
            return .init(installed: true, responding: true, startupFailure: nil, hasLiveProcesses: true,
                         agentLoaded: false, recoveryRequired: false, mariaDBRunning: true,
                         scope: .full, supervisorRunning: true, components: components)
        })
        func waitForModel() async throws {
            let deadline = ContinuousClock.now + .seconds(10)
            while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
            XCTAssertFalse(model.busy)
            XCTAssertNil(model.alertText)
        }
        var schedule = RedmineBackupSchedule()
        schedule.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [1, 2, 3, 4, 5])
        model.configureRedmineSchedule(schedule)
        try await waitForModel()
        XCTAssertEqual(model.redmineSchedule.calendar, schedule.calendar)
        // Render before attaching a Data Folder so the test path never appears.
        for language in ["en", "ja"] {
            try Localization.$languageOverride.withValue(language) {
                let settings = SettingsView(model: model, chooseSharedRoot: {}, focusDatabaseAdmin: false)
                let view = VStack(alignment: .leading, spacing: 14) {
                    Text(appText("dashboardView.settings")).font(.headline)
                    settings.periodicBackupSettings
                }.padding(20).frame(width: 560, height: 395, alignment: .topLeading)
                try render(view, width: 560, height: 395, to: output.appending(path: "schedule-\(language).png"))
            }
        }

        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 58460, healthPort: 58461)
        try ProductRoot.initialize(settings.sharedRoot)
        let layout = stack.layout
        for folder in [layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups, settings.htdocs] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        try SiteRegistry.initialize(in: settings, redmineOnly: true)
        let id = "tracker"
        try installRedmineFixture(in: stack, id: id, name: "Sample Tracker")
        let context = try stack.redmineContext(id)
        let store = RedmineGenerationStore(context: context)
        try store.checkSharedDirectories(create: true)
        try store.prepareLocal()
        let date = try XCTUnwrap(Calendar.current.date(from: DateComponents(year: 2026, month: 12, day: 14, hour: 2)))
        func generation(_ kind: RedmineBackupKind, at start: Date, parent: UUID? = nil) throws -> RedmineGeneration {
            let data = try JSONEncoder().encode(RedmineGeneration(context, parent: parent, backupKind: kind))
            var values = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            values["createdAt"] = start.timeIntervalSinceReferenceDate
            return try JSONDecoder().decode(RedmineGeneration.self, from: JSONSerialization.data(withJSONObject: values))
        }
        let saved = try generation(.periodic, at: date)
        let archive = store.archive(store.shared, saved.id)
        try makeHandoffArchive(saved, in: root.appending(path: "fixture"), to: archive)
        let receipt = try RedmineGenerationReceipt(generation: saved, archive: RedminePayload(archive), sourceMac: "Demo Mac")
        try encode(receipt, to: store.metadata(store.shared, saved.id))

        let pending = try generation(.manual, at: date + 3600, parent: saved.id)
        let folder = store.pending.appending(path: pending.id.uuidString)
        try directory(folder, privateAccess: true)
        let local = store.archive(folder, pending.id)
        try makeHandoffArchive(pending, in: root.appending(path: "pending"), to: local)
        let record = try RedmineGenerationReceipt(generation: pending, archive: RedminePayload(local), sourceMac: "Demo Mac")
        try writeRedminePrivate(JSONEncoder().encode(record), to: store.metadata(folder, pending.id))
        var history = RedmineRunHistory(schema: 1, creationID: context.creationId)
        history.record(RedmineRun(id: UUID(), trigger: .periodic, slot: nil, retry: 0, startedAt: date,
            localAt: date + 10, publishedAt: date + 12, endedAt: date + 12, duration: 12, result: .success,
            failureStage: nil, generationID: saved.id, reused: false, bytes: 12_400_000))
        history.record(RedmineRun(id: UUID(), trigger: .manual, slot: nil, retry: 0, startedAt: date + 3600,
            localAt: date + 3610, endedAt: date + 3611, duration: 11, result: .savedNotPublished,
            failureStage: .publication, causeCode: .space, generationID: pending.id, reused: false, bytes: 12_600_000))
        try writeRedminePrivate(history.encoded(), to: RedmineRunHistory.url(context))
        try RedmineSaveStatus(lastSuccessAt: history.lastPublishedAt, creationID: context.creationId).write(context)
        try writeRedminePrivate(JSONEncoder().encode(receipt), to: store.metadata(store.receipts, saved.id))
        func loadSite(_ id: String, state: RedmineServicePresentation) async throws -> DashboardSite {
            model.reloadSites()
            try await waitForModel()
            let site = try XCTUnwrap(model.configuration?.sites.first { $0.id == id })
            let deadline = ContinuousClock.now + .seconds(10)
            while model.redmineServiceState(site) != state && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            XCTAssertEqual(model.redmineServiceState(site), state)
            return site
        }
        func runningStatus(_ site: DashboardSite) throws -> RedmineStatus {
            // Keep receipt-only source Mac labels, which aren't encoded in the generation.
            var status = try stack.redmineStatusForDashboard(id: site.id)
            status.responding = true
            status.supervisorPID = 12345
            status.components = try XCTUnwrap(model.redmineComponents(site))
            status.scope = .full
            return status
        }
        let site = try await loadSite(id, state: .running)
        let status = try runningStatus(site)
        let next = try XCTUnwrap(model.redmineSchedule.calendar?.next(after: date + 3611, zone: .current))
        model.setBackupScreenshotState(status, times: .init(creationID: context.creationId, retrying: false,
            deferred: false, success: history.lastPublishedAt, next: next, failureDate: nil, failure: nil))
        XCTAssertEqual(status.pendingGenerations.map(\.id), [pending.id])
        XCTAssertEqual(status.availableGenerations.map(\.id), [saved.id])
        XCTAssertEqual(status.availableGenerations.first?.sourceMac, "Demo Mac")
        model.selectSite(id)
        for language in ["en", "ja"] {
            try await Localization.$languageOverride.withValue(language) {
                let activity = model.backupActivity(site, status: status)
                XCTAssertEqual(activity.next, .scheduled(next))
                XCTAssertEqual(activity.next.label, language == "en" ? "2026-12-15 (Tue) 02:00" : "2026-12-15 (火) 02:00")
                try await renderSiteDashboard(model, to: output.appending(path: "dashboard-\(language).png"))
                let panel = RedminePanel(site: site, model: model, status: status)
                let view = VStack(alignment: .leading, spacing: 12) {
                    panel.generations(status)
                }.disclosureGroupStyle(ExpandedGroups()).padding(18).frame(width: 640, height: 960, alignment: .topLeading)
                try render(view, width: 640, height: 960, to: output.appending(path: "backup-\(language).png"))
                model.verifyGeneration(.init(generation: saved.id, source: .shared), site: id, creationID: context.creationId)
                try await waitForModel()
                XCTAssertEqual(model.verificationResult?.code, .passed)
                let result = GenerationVerificationSheet(model: model, site: id, creationID: context.creationId,
                                                         known: [:], cleanup: [:], close: {})
                try render(result, width: 660, height: 435, to: output.appending(path: "integrity-\(language).png"))
                model.clearVerification()
            }
        }
        // A mock completed trial, including the exclusion from scheduled backups.
        let trialID = "tracker-trial"
        try installRedmineFixture(in: stack, id: trialID, firstPort: 58474)
        var trialSite = try await loadSite(trialID, state: .running)
        let identity = #"{"device":1,"inode":2,"birthSeconds":3,"birthNanoseconds":4}"#
        let json = """
        {"site":"\(trialID)","sourceSite":"\(id)","generation":"\(saved.id)","backupCreatedAt":\(date.timeIntervalSinceReferenceDate),
         "candidateVersion":"7.0.999","owner":\(identity),"workName":"full-\(UUID())","workIdentity":\(identity),
         "stage":"smokeCheck","outcome":"succeeded","excludedThemes":[],"counts":{"issues":3,"attachments":2},
         "url":"http://127.0.0.1:58475/"}
        """
        trialSite.redmineTrial = try JSONDecoder().decode(RedmineTrial.self, from: Data(json.utf8))
        let running = try runningStatus(trialSite)
        for language in ["en", "ja"] {
            try Localization.$languageOverride.withValue(language) {
                let panel = RedminePanel(site: trialSite, model: model, status: running)
                // Capture the supplied state before the panel polls the stopped fixture.
                try render(panel, width: 520, height: 424, to: output.appending(path: "trial-result-\(language).png"), settle: 0)
            }
        }
    }

    #endif

    @MainActor
    func testRenderHandoffScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_HANDOFF_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALREDMINE_HANDOFF_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        for language in ["ja", "en"] {
            try await Localization.$languageOverride.withValue(language) {
                let output = URL(fileURLWithPath: path).appending(path: language)
                try directory(output)
                let root = FileManager.default.temporaryDirectory.appending(path: "handoff-" + UUID().uuidString.prefix(8))
                defer { try? removeIfPresent(root) }
                let date = Date(timeIntervalSince1970: 1_795_320_240)
                let model = try await makeModel(phpCount: 2, date: date, root: root, runningRedmine: "demo-tracker")
                try model.stack.createSite(id: "studio", kind: .staticSite, name: "Studio")
                try installRedmineFixture(in: model.stack, id: "demo-tracker", name: "Demo Tracker")
                try installRedmineFixture(in: model.stack, id: "sample-helpdesk", name: "Sample Helpdesk", firstPort: 58474)
                @MainActor func reload(uninstalled: Bool) async throws -> DashboardSite {
                    model.reloadSites()
                    let deadline = ContinuousClock.now + .seconds(15)
                    while ContinuousClock.now < deadline {
                        if !model.busy, let sites = model.configuration?.sites,
                           let running = sites.first(where: { $0.id == "demo-tracker" }),
                           let other = sites.first(where: { $0.id == "sample-helpdesk" }),
                           model.redmineServiceState(running) == .running,
                           model.redmineServiceState(other) == (uninstalled ? .installRequired : .stopped) {
                            XCTAssertEqual(sites.count, 4)
                            return other
                        }
                        try await Task.sleep(for: .milliseconds(25))
                    }
                    throw XCTUnwrapFailure.reload
                }
                @MainActor func capture(_ state: String, expandsDB: Bool = false) throws {
                    for (width, height) in [(1040, 800), (800, 520)] {
                        let filename = "\(state)-\(width)x\(height).png"
                        try render(DashboardView(model: model, expandsUnavailableDatabaseSites: expandsDB),
                                   width: width, height: height, to: output.appending(path: filename),
                                   measureSiteArea: true)
                    }
                }
                _ = try await reload(uninstalled: false)
                model.selectSite("demo-tracker")
                try capture("redmine-services")
                model.message = ([appText("redmine.saved-and-published")] + (1...32).map { "Fixture save log \($0)" }).joined(separator: "\n")
                try capture("long-save")
                model.message = nil
                let context = try model.stack.redmineContext("sample-helpdesk")
                try removeIfPresent(context.files.root)
                let uninstalled = try await reload(uninstalled: true)
                model.selectSite(uninstalled.id)
                XCTAssertFalse(model.hasRedmineBackup(uninstalled))
                try capture("without-backup")
                let store = RedmineGenerationStore(context: context)
                try store.checkSharedDirectories(create: true)
                let generation = RedmineGeneration(context, parent: nil)
                let archive = store.archive(store.shared, generation.id)
                try makeHandoffArchive(generation, in: root.appending(path: "fixture"), to: archive)
                let receipt = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive),
                                                           sourceMac: "Demo Mac")
                try encode(receipt, to: store.metadata(store.shared, generation.id))
                let withBackup = try await reload(uninstalled: true)
                XCTAssertTrue(model.hasRedmineBackup(withBackup))
                XCTAssertEqual(model.unavailableDatabaseSites.map(\.id), [uninstalled.id])
                XCTAssertEqual(model.databaseUnavailableReason(withBackup), appText("databaseAdmin.redmine-not-installed"))
                try capture("with-backup")
                try capture("unavailable-db", expandsDB: true)
            }
        }
    }

    private enum XCTUnwrapFailure: Error {
        case reload
    }

    // The dashboard validates the archive inventory and manifest before listing a backup.
    private func makeHandoffArchive(_ generation: RedmineGeneration, in folder: URL, to archive: URL) throws {
        let attachments = folder.appending(path: "attachments")
        try directory(attachments, privateAccess: true)
        try directory(folder.appending(path: "config"), privateAccess: true)
        let sql = folder.appending(path: "db.sql")
        try save("""
            -- MariaDB dump 10.20-11.8.10-MariaDB
            -- Server version 11.8.10-MariaDB
            /*!40101 SET NAMES utf8mb4 */;
            -- Empty screenshot fixture
            -- Dump completed on 2026-12-14 02:00:00

            """, to: sql)
        XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path],
                              outputFile: folder.appending(path: "db.sql.gz")).ok)
        try RedmineArchive.pack(["."], in: attachments, to: folder.appending(path: "files.tar.gz"))
        try encode(RedmineBackupOptions(production: [:]), to: folder.appending(path: RedmineBackupManifest.configuration))
        let files = try Dictionary(uniqueKeysWithValues: RedmineBackupManifest.members.map {
            ($0, try RedminePayload(folder.appending(path: $0)))
        })
        var manifest = RedmineBackupManifest(generation: generation,
            versions: .init(redmine: RedmineRelease.version, ruby: "4.0.4", mariaDB: "11.8.10", bundler: "4.0.0",
                            application: LocalStack.version),
            charset: "utf8mb4", collation: "utf8mb4_unicode_ci", plugins: [:], locale: "ja",
            sourceRoot: String(repeating: "a", count: 24), sourceMac: "Demo Mac", requiresDatabaseCipherKey: false,
            files: files, counts: Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, 0) }))
        manifest.contentDigest = try manifest.digest(sql: sql, attachments: attachments, paths: [],
                                                     options: .init(production: [:]), cancelled: { false })
        try encode(manifest, to: folder.appending(path: "manifest.json"))
        try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: folder, to: archive)
    }

    private func installRedmineFixture(in stack: LocalStack, id: String, name: String? = nil, firstPort: UInt16 = 58471) throws {
        try stack.createSite(id: id, kind: .redmine, name: name)
        let context = try stack.redmineContext(id)
        for folder in [context.files.root, context.files.state, context.files.data] {
            try directory(folder, privateAccess: true)
        }
        let ports = RedminePorts(puma: firstPort, web: firstPort + 1, databaseAdmin: firstPort + 2)
        var journal = try RedmineJournal(context, ports: ports, locale: "ja")
        journal.dataIdentity = try FolderIdentity(context.files.data)
        journal.stage = .complete
        try directory(context.files.run, privateAccess: true)
        try directory(context.files.data.appending(path: "mysql"), privateAccess: true)
        try writeRedminePrivate(Data(journal.token.utf8), to: context.files.data.appending(path: ".localweb-install"))
        for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
            try save("fixture", to: context.files.data.appending(path: name))
        }
        try directory(context.app)
        try save("    puma (7.2.0)\n", to: context.app.appending(path: "Gemfile.lock"))
        try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"), privateParent: false)
        try writeRedmineJournal(journal, context: context)
    }

    @MainActor
    private func renderDatabaseAdminStates(_ model: DashboardModel, to output: URL) async throws {
        func capture(_ state: String) throws {
            for (width, height) in [(800, 520), (1040, 640), (1040, 1000)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "db-admin-\(state)-\(width)x\(height).png"))
            }
        }
        func captureRedmineServices(_ state: String) throws {
            for (width, height) in [(800, 520), (1040, 640), (1040, 1000)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "redmine-\(state)-\(width)x\(height).png"))
            }
        }

        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .stopped)
        try capture("stopped")

        let stack = model.stack
        try installRedmineFixture(in: stack, id: "issues")
        let settings = try stack.settings()
        for (opt, formula, number) in [(settings.httpd, "httpd", "2.4.71"), (RedmineSoftware(settings: settings).ruby, "ruby", "4.0.4")] {
            let binary = settings.brewPrefix.appending(path: "Cellar/\(formula)/\(number)/bin/\(opt.lastPathComponent)")
            try executable(binary, output: formula == "httpd" ? "Server version: Apache/\(number) (Unix)" : number)
            try directory(opt.deletingLastPathComponent())
            try removeIfPresent(opt)
            try fs.createSymbolicLink(at: opt, withDestinationURL: binary)
        }
        model.reloadPHP()
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.busy || model.databaseAdminSites.isEmpty), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        let target = try XCTUnwrap(model.databaseAdminSites.first?.identity)
        let site = try XCTUnwrap(model.configuration?.sites.first { $0.id == "issues" })
        while model.redmineServiceState(site) == .checking, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.redmineServiceState(site), .stopped)
        XCTAssertEqual(model.redmineMariaDBState(site), .stopped)
        for (selection, showsRedmineTarget) in [(DatabaseAdminTargetIdentity.stack, false), (target, true)] {
            model.selectDatabaseAdminTarget(selection)
            model.dashboardBecameActive()
            try await settleDatabaseAdmin(model)
            XCTAssertEqual(model.databaseAdminConfigured, false)
            try render(DashboardView(model: model), width: 800, height: 640,
                       to: output.appending(path: showsRedmineTarget ? "db-admin-unset-redmine.png" : "db-admin-stack.png"))
        }
        model.selectLaunchMethod(nil)
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.databaseAdminStatus?.permissions?.state, .stopped)
        XCTAssertEqual(model.databaseAdminOpenBlock, DatabaseAdminBlock.unset.reason)
        XCTAssertEqual(model.databaseCloseBlock, coreText("dbAdmin.no-web-for-target"))
        try captureRedmineServices("both-stopped")
        try capture("both-stopped")

        let dbOnly = stack.home.appending(path: "fixture-db-only")
        try Data().write(to: dbOnly)
        model.checkStatus()
        let refreshDeadline = ContinuousClock.now + .seconds(10)
        while model.redmineMariaDBState(site) != .running, ContinuousClock.now < refreshDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(model.redmineServiceState(site), .databaseOnly)
        XCTAssertEqual(model.redmineMariaDBState(site), .running)
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        try captureRedmineServices("mariadb-only")
        try render(DatabaseAdminPanel(model: model).padding().frame(width: 620, height: 390),
                   width: 620, height: 390, to: output.appending(path: "database-actions.png"))
        try render(DatabaseAdminSettings(model: model).padding(20).frame(maxHeight: .infinity, alignment: .top),
                   width: 560, height: 510, to: output.appending(path: "db-admin-settings.png"))
        try removeIfPresent(dbOnly)
        model.checkStatus()
        while model.redmineMariaDBState(site) != .stopped, ContinuousClock.now < refreshDeadline {
            try await Task.sleep(for: .milliseconds(10))
        }

        model.selectDatabaseAdminTarget(target)
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertNotEqual(model.databaseAdminStatus?.permissions?.state, .running)
        try capture("redmine-stopped")

        for (id, count) in [("planning", 2), ("support", 3)] {
            try stack.createSite(id: id, kind: .redmine)
            model.reloadPHP()
            let deadline = ContinuousClock.now + .seconds(10)
            while model.busy, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(model.configuration?.sites.filter { $0.kind == .redmine }.count, count)
            for (width, height) in [(800, 520), (1040, 800)] {
                try render(DashboardView(model: model), width: width, height: height,
                           to: output.appending(path: "services-\(count)-redmine-\(width)x\(height).png"))
            }
        }
    }

    @MainActor
    func testRenderHelpScreenshots() async throws {
        guard let path = ProcessInfo.processInfo.environment["LOCALREDMINE_SCREENSHOTS_DIR"] else {
            throw XCTSkip("LOCALREDMINE_SCREENSHOTS_DIR を指定した場合にレンダリングします")
        }
        for (language, title) in [("ja", "Local Redmine Server のヘルプ"), ("en", "Local Redmine Server Help")] {
            try await Localization.$languageOverride.withValue(language) {
                let output = URL(fileURLWithPath: path, isDirectory: true).appending(path: language)
                try directory(output)
                _ = NSApplication.shared
                try await renderHelp(appearance: .aqua, title: title, to: output.appending(path: "help.png"))
                try await renderHelp(appearance: .darkAqua, title: title, to: output.appending(path: "help-dark.png"))
            }
        }
    }

    @MainActor
    private func renderHelp(appearance: NSAppearance.Name, title: String, to output: URL) async throws {
        let rect = NSRect(x: 0, y: 0, width: 760, height: 530)
        let window = DashboardHelp.makeWindow()
        XCTAssertTrue(window.styleMask.contains(.resizable))
        XCTAssertFalse(window.isSheet)
        window.appearance = NSAppearance(named: appearance)
        defer { window.close() }
        let hosting = try XCTUnwrap(window.contentView)
        window.setContentSize(NSSize(width: 900, height: 610))
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(hosting.frame.size.width, 900, accuracy: 1)
        window.setContentSize(rect.size)
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        let webView = try XCTUnwrap(findWebView(in: hosting))
        XCTAssertFalse(webView.configuration.defaultWebpagePreferences.allowsContentJavaScript)

        let deadline = ContinuousClock.now + .seconds(10)
        while (webView.isLoading || webView.title != title), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(webView.title, title)
        let links = try await webView.evaluateJavaScript("Array.from(document.querySelectorAll('nav a'), a => a.hash.slice(1))")
        let anchors = try XCTUnwrap(links as? [String])
        XCTAssertEqual(anchors, ["about", "start", "sites", "architecture", "backup", "restore", "another-mac",
                                 "lan", "troubleshooting", "updates", "migration", "cli"])
        let dark = try await webView.evaluateJavaScript("matchMedia('(prefers-color-scheme: dark)').matches")
        XCTAssertEqual(dark as? Bool, appearance == .darkAqua)
        let loaded = try await webView.evaluateJavaScript("""
            document.images.length === \(helpDiagrams.count) &&
            Array.from(document.images).every(img => img.complete && img.naturalWidth > 0)
            """)
        XCTAssertEqual(loaded as? Bool, true)
        try await saveHelpSnapshot(webView, to: output)
        let mode = appearance == .darkAqua ? "dark" : "light"
        for (index, anchor) in anchors.enumerated() {
            for click in 1...2 {
                // Move back to the contents without changing the fragment before the second click.
                let top = try await webView.evaluateJavaScript("scrollTo(0, 0); scrollY")
                XCTAssertEqual(top as? Double, 0)
                try await webView.evaluateJavaScript("document.querySelectorAll('nav a')[\(index)].click(); undefined")
                let until = ContinuousClock.now + .seconds(5)
                var stable = 0
                var previous: [Double] = []
                repeat {
                    try await Task.sleep(for: .milliseconds(30))
                    let position = try await webView.evaluateJavaScript("""
                        (() => {
                            const link = document.querySelectorAll('nav a')[\(index)];
                            const heading = document.querySelector(link.hash + ' > h2');
                            if (!heading || location.hash !== link.hash ||
                                !Array.from(document.images).every(img => img.complete && img.naturalWidth > 0)) return [];
                            const r = heading.getBoundingClientRect();
                            const height = document.scrollingElement.scrollHeight;
                            const remaining = height - innerHeight - scrollY;
                            return [r.top, r.bottom, innerHeight, remaining, height];
                        })()
                        """)
                    let bounds = try XCTUnwrap(position as? [Double])
                    // Sections have an 8px scroll margin. The last sections may hit the bottom first.
                    if bounds.count == 5, bounds == previous, bounds[0] >= -1, bounds[1] <= bounds[2] + 1,
                       bounds[0] <= 12 || abs(bounds[3]) <= 1 {
                        stable += 1
                    } else { stable = 0 }
                    previous = bounds
                } while stable < 2 && ContinuousClock.now < until
                let context = "\(title) \(mode) #\(anchor) click \(click) \(previous)"
                XCTAssertEqual(webView.url?.fragment, anchor, context)
                XCTAssertEqual(stable, 2, context)
            }
            guard let name = helpDiagrams.first(where: { $0.0 == anchor })?.1 else { continue }
            let bounds = try await webView.evaluateJavaScript("""
                (() => {
                    const r = document.querySelector('#\(anchor) img[src="diagram-\(name).svg"]').getBoundingClientRect();
                    return [r.left, r.top, r.width, r.height];
                })()
                """)
            let rect = try XCTUnwrap(bounds as? [Double])
            let config = WKSnapshotConfiguration()
            config.rect = CGRect(x: rect[0], y: rect[1], width: rect[2], height: rect[3]).integral
            XCTAssertTrue(webView.bounds.contains(config.rect), name)
            let url = output.deletingLastPathComponent().appending(path: "help-\(name)-\(mode).png")
            try await saveHelpSnapshot(webView, to: url)
            try await saveHelpSnapshot(webView, to: url.deletingLastPathComponent().appending(path: "diagram-\(name)-\(mode).png"),
                                       configuration: config)
        }
    }

    @MainActor
    private func saveHelpSnapshot(_ webView: WKWebView, to output: URL, configuration: WKSnapshotConfiguration? = nil) async throws {
        let snapshot = try await webView.takeSnapshot(configuration: configuration)
        let tiff = try XCTUnwrap(snapshot.tiffRepresentation)
        let bitmap = try XCTUnwrap(NSBitmapImageRep(data: tiff))
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output)
    }

    @MainActor
    private func findWebView(in view: NSView) -> WKWebView? {
        if let webView = view as? WKWebView { return webView }
        for subview in view.subviews {
            if let webView = findWebView(in: subview) { return webView }
        }
        return nil
    }

    @MainActor
    private func makeModel(phpCount: Int, date: Date, root: URL,
                           site: Site = Site(id: "wordpress", name: "WordPress Demo", path: "wordpress", kind: .wordpress,
                                             database: "lw_wordpress", php: "8.3"), published: Bool = true,
                           runningRedmine: String? = nil) async throws -> DashboardModel {
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48080, healthPort: 48079)
        let store = GenerationStore(site: site, settings: settings, layout: stack.layout)
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging, layout.backups,
                       store.folder, settings.htdocs.appending(path: site.path)] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        try encode([site], to: settings.sites)
        try JSONSerialization.data(withJSONObject: ["sites": published ? [site.id] : [], "errors": [:]])
            .write(to: stack.publicationFile)
        let id = "ec160804-9bb7-49d6-9378-30f70446a001"
        try Data("fixture".utf8).write(to: store.archive(id))
        let digest = try fileDigest(store.archive(id))
        try encode(Generation(site: site.id, database: try XCTUnwrap(site.database), id: id, parent: nil, sha256: digest.sha256,
                              size: digest.size, createdAt: date, host: "Fixture", product: "MariaDB", version: "11.8.10",
                              appVersion: LocalStack.version, complete: true), to: store.folder.appending(path: "\(id).json"))
        try store.write(GenerationState(generation: id, unsaved: published))

        let series = (1...phpCount).map { "8.\($0)" }
        for version in series {
            let opt = settings.formula("php@\(version)")
            try executable(opt.appending(path: "bin/php"), output: "\(version).12")
            try executable(opt.appending(path: "sbin/php-fpm"), output: "PHP \(version).12 (fpm-fcgi)")
        }
        try executable(settings.httpd, output: "Server version: Apache/2.4.71 (Unix)")
        try executable(settings.maria.appending(path: "bin/mariadbd"), output: "mariadbd Ver 11.8.10-MariaDB for arm64")
        let model = DashboardModel(stack: stack, readStatus: { _ in
            let services = (["apache", "mariadb"] + series.map { "php-fpm-\($0)" }).map { service in
                let running = published && (["apache", "php-fpm-8.2", "php-fpm-8.3"].contains(service) || (site.kind == .php && service == "mariadb"))
                return ServiceStatus(service: service, state: running ? .running : .stopped,
                                     alive: running, responding: running, pid: nil, checkedAt: date, error: nil)
            }
            return StackStatus(services: services, sites: [SiteStatus(id: site.id, php: "8.3", version: "8.3.12", error: nil)],
                               mode: .site, php: nil)
        }, readRedmineRuntime: { stack, id in
            if id == runningRedmine {
                func running(_ version: String) -> RedmineComponent {
                    .init(state: .running, version: .init(version, source: .inUse))
                }
                let components = RedmineComponents(
                    redmine: .init("7.0.4", source: .inUse), puma: running("7.2.0"),
                    ruby: .init("4.0.4", source: .inUse), apache: running("2.4.71"), mariaDB: running("11.8.10")
                )
                return .init(installed: true, responding: true, startupFailure: nil, hasLiveProcesses: true,
                             agentLoaded: false, recoveryRequired: false, mariaDBRunning: true, scope: .full,
                             supervisorRunning: true, components: components)
            }
            let status = try stack.redmineRuntimeForDashboard(id: id)
            guard !entryIsMissing(stack.home.appending(path: "fixture-db-only")), let parts = status.components else { return status }
            let db = RedmineComponent(state: .running, version: .init("11.8.10", source: .inUse))
            let components = RedmineComponents(redmine: parts.redmine, puma: parts.puma, ruby: parts.ruby,
                                              apache: parts.apache, mariaDB: db)
            return .init(installed: true, responding: false, startupFailure: nil, hasLiveProcesses: true,
                         agentLoaded: false, recoveryRequired: false, mariaDBRunning: true, scope: .db,
                         supervisorRunning: true, components: components)
        }, readDatabaseObservation: { stack, target in
            // Keep the fixture in step with the service tiles. Runtime ownership is tested separately.
            let dedicated = target.id.hasPrefix("redmine:") && !entryIsMissing(stack.home.appending(path: "fixture-db-only"))
            let running = dedicated || target.id == runningRedmine.map { "redmine:" + $0 } ||
                (target == .stack && published && site.kind == .php)
            let connection = DatabaseAdminConnection(
                target: .init(id: target.id, name: target.id),
                socket: stack.layout.socket("mariadb"),
                username: LocalStack.databaseAdminUsername,
                configured: false,
                instructions: DatabaseAdminBlock.unset.nextAction
            )
            let permissions = DatabaseServicePermissions(
                state: running ? .running : .stopped, reason: nil, users: dedicated ? [coreText("dbAdmin.hold")] : (running ? [site.id] : []),
                connectionBlock: running ? nil : DatabaseAdminBlock.databaseStopped.reason,
                startBlock: nil, stopBlock: running && !dedicated ? coreText("dbAdmin.in-use", site.id) : nil
            )
            return DatabaseAdminStatus(
                connection: connection, databaseRunning: running,
                phpMyAdminVersion: "5.2.3", phpMyAdminInstalled: true, phpOptions: [], selectedPHP: nil,
                instanceTarget: nil, instanceRunning: false, instanceURL: nil, permissions: permissions,
                phpMyAdminBlock: DatabaseAdminBlock.unset.reason,
                closePHPMyAdminBlock: coreText("dbAdmin.no-web-for-target"), blocked: running ? .unset : .databaseStopped
            )
        })
        model.reloadPHP()
        let deadline = ContinuousClock.now + .seconds(10)
        while (model.busy || model.status == nil), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        model.dashboardBecameActive()
        try await settleDatabaseAdmin(model)
        XCTAssertEqual(model.availablePHP.count, phpCount)
        XCTAssertEqual(model.selected, site.id)
        XCTAssertEqual(model.configuration?.sites.first?.generations?.local, id)
        XCTAssertEqual(model.serviceVersions["mariadb"], .installed("11.8.10"))
        return model
    }

    private func executable(_ url: URL, output: String) throws {
        try directory(url.deletingLastPathComponent())
        try save("#!/bin/sh\nprintf '%s' '\(output)'\n", to: url)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: url.path)
    }

    @MainActor
    private func settleDatabaseAdmin(_ model: DashboardModel) async throws {
        let deadline = ContinuousClock.now + .seconds(10)
        while model.databaseAdminUnavailable, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.databaseAdminUnavailable)
        XCTAssertNotNil(model.databaseAdminStatus)
    }

    @MainActor
    private func render<V: View>(_ content: V, width: Int, height: Int, to output: URL,
                                 measureSiteArea: Bool = false, dark: Bool = false, settle: TimeInterval = 0.02) throws {
        _ = NSApplication.shared
        let rect = NSRect(x: 0, y: 0, width: width, height: height)
        let window = NSWindow(contentRect: rect, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        let hosting = NSHostingView(rootView: content
            .background(Color(nsColor: .windowBackgroundColor))
            .environment(\.locale, AppLocalization.locale)
            .environment(\.colorScheme, dark ? .dark : .light))
        window.contentView = hosting
        defer { window.close() }
        window.setContentSize(rect.size)
        hosting.frame = rect
        hosting.layoutSubtreeIfNeeded()
        // Let the geometry change update the scroll viewport before measuring or drawing.
        if settle > 0 { RunLoop.main.run(until: Date(timeIntervalSinceNow: settle)) }
        hosting.layoutSubtreeIfNeeded()
        window.displayIfNeeded()
        if measureSiteArea {
            func firstView<T: NSView>(_ type: T.Type, in view: NSView, where matches: (T) -> Bool) -> T? {
                if let view = view as? T, matches(view) { return view }
                for child in view.subviews {
                    if let match = firstView(type, in: child, where: matches) { return match }
                }
                return nil
            }
            let siteArea = try XCTUnwrap(firstView(NSSplitView.self, in: hosting, where: \.isVertical))
            let siteFrame = siteArea.convert(siteArea.bounds, to: hosting)
            let upperScroll = try XCTUnwrap(firstView(NSScrollView.self, in: hosting) { scroll in
                let frame = scroll.convert(scroll.bounds, to: hosting)
                return abs(frame.width - hosting.bounds.width) <= 1
                    && (hosting.isFlipped ? frame.maxY <= siteFrame.minY : frame.minY >= siteFrame.maxY)
            })
            let upperFrame = upperScroll.convert(upperScroll.bounds, to: hosting)
            let upperContent = try XCTUnwrap(upperScroll.documentView).bounds.height
            let gap = hosting.isFlipped ? siteFrame.minY - upperFrame.maxY : upperFrame.minY - siteFrame.maxY
            let spare = max(0, upperFrame.height - upperContent)
            XCTAssertGreaterThanOrEqual(siteFrame.height, hosting.bounds.height / 2)
            XCTAssertEqual(gap, 1, accuracy: 0.5)
            XCTAssertLessThanOrEqual(spare, 0.5)
            if height == 800 {
                XCTAssertGreaterThan(siteFrame.height, hosting.bounds.height / 2)
            }
            print("Dashboard layout \(output.deletingLastPathComponent().lastPathComponent)/\(output.lastPathComponent) "
                  + "site=\(siteFrame.height)/\(hosting.bounds.height) upper=\(upperFrame.height) "
                  + "upperContent=\(upperContent) divider=\(gap) spare=\(spare)")
        }
        try saveBitmap(hosting, to: output)
    }

    @MainActor
    private func saveBitmap(_ hosting: NSView, to output: URL) throws {
        let bitmap = try XCTUnwrap(hosting.bitmapImageRepForCachingDisplay(in: hosting.bounds))
        hosting.cacheDisplay(in: hosting.bounds, to: bitmap)
        let data = try XCTUnwrap(bitmap.representation(using: .png, properties: [:]))
        try data.write(to: output)
    }
}
