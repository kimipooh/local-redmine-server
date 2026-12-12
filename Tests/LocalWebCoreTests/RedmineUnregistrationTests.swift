import Darwin
import Foundation
@testable import LocalWebCore

#if !REDMINE_HARNESS
import XCTest

final class RedmineUnregistrationTests: XCTestCase {
    func testReadOnlyPlanAndAgentRemovalRetry() throws {
        try RedmineUnregistrationChecks.agentRemovalRetry(parent: fs.temporaryDirectory)
    }

    func testDaemonWaitCancelAndVerificationRetry() throws {
        try RedmineUnregistrationChecks.daemonWaitAndCancellation(parent: fs.temporaryDirectory)
    }

    func testOperationGuardsStatusAndReattach() throws {
        try RedmineUnregistrationChecks.reattach(parent: fs.temporaryDirectory)
    }

    func testOrphanedDataAndSharedGenerationsBlockCreation() throws {
        try RedmineUnregistrationChecks.creationGuards(parent: fs.temporaryDirectory)
    }

    func testStackStatusSurvivesInvalidRedmineRecord() async throws {
        try await RedmineUnregistrationChecks.stackStatusSurvivesInvalidRecord(parent: fs.temporaryDirectory)
    }
}
#endif

enum RedmineUnregistrationChecks {
    static func agentRemovalRetry(parent: URL) throws {
        try withFixture(parent) { fixture in
            let stack = fixture.stack
            let plan = try stack.redmineUnregistrationPlan(id: fixture.context.site.id)
            try expect(plan.name == "Test Redmine" && plan.label == fixture.context.label, "plan identifies the site")
            try expect(entryIsMissing(fixture.record), "planning writes no record")
            try expect(try fixture.listEntries() == fixture.initialEntries, "planning leaves local and shared entries intact")

            try fixture.makeAgent()
            let otherPlist = fixture.launchd.agentFile(fixture.otherContext)
            try Data("other-agent".utf8).write(to: otherPlist)
            fixture.loaded.formUnion([fixture.context.label, fixture.otherContext.label])
            fixture.rejectBootout = true
            try reject { try stack.unregisterRedmine(id: plan.site, confirming: plan, launchd: fixture.launchd) }
            try expect(try fixture.context.unregistrationStatus()?.stage == .stopping, "bootout failure preserves stopping step")
            fixture.rejectBootout = false
            let plist = fixture.launchd.agentFile(fixture.context)
            try expect(chflags(plist.path, UInt32(UF_IMMUTABLE)) == 0, "mark only the fixture plist immutable")
            defer { _ = chflags(plist.path, 0) }
            try reject { try stack.unregisterRedmine(id: plan.site, launchd: fixture.launchd) }
            let interrupted = try fixture.context.unregistrationStatus()
            try expect(interrupted?.completed == [.stopping] && interrupted?.remaining == [.removingAgent, .verifying],
                       "plist deletion failure identifies completed and remaining work")
            try expect(!fixture.loaded.contains(plan.label), "target agent was stopped")
            try expect(chflags(plist.path, 0) == 0, "unprotect fixture plist")
            let result = try stack.unregisterRedmine(id: plan.site, launchd: fixture.launchd)
            try expect(result.stage == .unregistered && result.remaining.isEmpty, "retry finishes unregistering")
            try expect(entryIsMissing(plist) && fixture.loaded == [fixture.otherContext.label], "only target agent changed")
            try expect(try Data(contentsOf: otherPlist) == Data("other-agent".utf8), "other agent plist preserved")
            try fixture.checkPreserved()
        }
    }

    static func daemonWaitAndCancellation(parent: URL) throws {
        try withFixture(parent) { fixture in
            let id = fixture.context.site.id
            let daemon = fixture.launchd.daemonDirectory.appending(path: fixture.context.label + ".plist")
            try Data().write(to: daemon)
            var status = try fixture.stack.unregisterRedmine(id: id, launchd: fixture.launchd)
            try expect(status.waitingForDaemon && status.daemonRemovalCommands.count == 2 &&
                       status.completed == [.stopping, .removingAgent], "daemon plist blocks final verification")
            let stop = try fixture.stack.stopRedmine(id: id)
            try expect(stop.scope == "unverified" && stop.reason == coreText("redmine.unregister-in-progress"),
                       "stop reports the pending unregistration")
            try fs.removeItem(at: daemon)
            fixture.systemLoaded = true
            status = try fixture.stack.unregisterRedmine(id: id, launchd: fixture.launchd)
            try expect(status.waitingForDaemon, "system launchd job also blocks unregister")
            try reject { try fixture.stack.cancelRedmineUnregistration(id: id, launchd: fixture.launchd) }
            fixture.systemLoaded = false

            fixture.failVerification = true
            try reject { try fixture.stack.unregisterRedmine(id: id, launchd: fixture.launchd) }
            try expect(try fixture.context.unregistrationStatus()?.stage == .verifying, "inspection failure preserves verification step")
            fixture.failVerification = false
            try fixture.stack.cancelRedmineUnregistration(id: id, launchd: fixture.launchd)
            try expect(entryIsMissing(fixture.record), "cancel returns to registered and stopped")
            try fixture.checkPreserved()
        }
    }

    static func reattach(parent: URL) throws {
        try withFixture(parent) { fixture in
            let stack = fixture.stack
            let id = fixture.context.site.id
            let executable = fixture.root.appending(path: "unused")
            try stack.unregisterRedmine(id: id, launchd: fixture.launchd)
            let status = try stack.redmineStatusForDashboard(id: id)
            try expect(status.unregistration?.stage == .unregistered && status.webURL == nil, "status distinguishes unregistered site")
            let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(status)) as? [String: Any]
            let unregistration = json?["unregistration"] as? [String: Any]
            try expect(unregistration?["stage"] as? String == "unregistered" &&
                       unregistration?["remaining"] as? [String] == [], "status JSON reports phase and remaining work")
            try reject { try stack.startRedmine(id: id, executable: executable) }
            try reject { try stack.restartRedmine(id: id, executable: executable) }
            try reject { try stack.installRedmine(id: id) }
            try reject { try stack.createSite(id: id, kind: .redmine) }
            try reject { try stack.registerRedmineAgent(id: id, executable: executable) }
            try reject { try stack.redmineDaemonPlan(id: id, executable: executable, plistSource: executable) }
            try reject { try stack.configureRedmineLAN(id: id, lan: nil) }
            try reject { try stack.saveRedmine(id: id) }
            try reject { try stack.publishRedmine(id: id) }

            let marker = fixture.context.files.data.appending(path: ".localweb-install")
            let originalMarker = try Data(contentsOf: marker)
            try writeRedminePrivate(Data("mismatch".utf8), to: marker)
            try reject { try stack.reattachRedmine(id: id, launchd: fixture.launchd) }
            try writeRedminePrivate(originalMarker, to: marker)
            var changed = try decode([Site].self, from: fixture.settings.sites)
            let index = try changed.firstIndex(where: { $0.id == id }).unwrap()
            changed[index].creationId = UUID()
            try encode(changed, to: fixture.settings.sites)
            try reject { try stack.reattachRedmine(id: id, launchd: fixture.launchd) }
            try fixture.registry.write(to: fixture.settings.sites)
            try stack.reattachRedmine(id: id, launchd: fixture.launchd)
            try expect(entryIsMissing(fixture.record), "matching retained installation reattaches")
            try fixture.checkPreserved()
        }
    }

    static func creationGuards(parent: URL) throws {
        try withFixture(parent) { fixture in
            let site = fixture.context.site.id
            try save("[]", to: fixture.settings.sites)
            try reject { try fixture.stack.createSite(id: site, kind: .redmine) }
            let generation = fixture.settings.dumps.appending(path: ".redmine/orphan")
            try directory(generation, privateAccess: true)
            let payload = generation.appending(path: "payload")
            try Data("saved generation".utf8).write(to: payload)
            try reject { try fixture.stack.createSite(id: "orphan", kind: .redmine) }
            try expect(try Data(contentsOf: payload) == Data("saved generation".utf8), "shared payload preserved")
            try expect(try Data(contentsOf: fixture.settings.sites) == Data("[]".utf8), "blocked creation does not add a site")
        }
    }

    static func stackStatusSurvivesInvalidRecord(parent: URL) async throws {
        let root = canonical(parent).appending(path: "lwu-" + UUID().uuidString.prefix(10))
        defer { try? removeIfPresent(root) }
        let fixture = try Fixture(root: root)
        let stack = fixture.stack
        let invalidID = fixture.context.site.id
        let healthyID = "healthy-redmine"
        try stack.createSite(id: healthyID, kind: .redmine)
        var sites = try decode([Site].self, from: fixture.settings.sites)
        sites.append(Site(id: "php", name: "PHP", path: "php", kind: .php, database: nil, php: "8.5"))
        sites.append(Site(id: "wp", name: "WordPress", path: "wp", kind: .wordpress, database: "lw_wp", php: "8.5"))
        try encode(sites, to: fixture.settings.sites)

        try stack.unregisterRedmine(id: invalidID, launchd: fixture.launchd)
        try stack.unregisterRedmine(id: healthyID, launchd: fixture.launchd)
        try fs.setAttributes([.posixPermissions: 0o644], ofItemAtPath: fixture.record.path)
        try reject { try fixture.context.unregistrationStatus() }

        let status = try await stack.status(detectedPHP: [])
        try expect(Set(status.sites.map(\.id)) == ["php", "wp"], "PHP and WordPress status remain available")
        try expect(status.redmineUnregistrations?[healthyID]?.stage == .unregistered,
                   "valid Redmine unregistration remains visible")
        try expect(status.redmineUnregistrations?[invalidID] == nil, "invalid Redmine record is omitted")
    }

    private static func withFixture(_ parent: URL, body: (Fixture) throws -> Void) throws {
        let root = canonical(parent).appending(path: "lwu-" + UUID().uuidString.prefix(10))
        defer { try? removeIfPresent(root) }
        let fixture = try Fixture(root: root)
        let temporarySockets = [fixture.context, fixture.otherContext].compactMap { context in
            context.socketDirectory != context.files.run && entryIsMissing(context.socketDirectory) ? context.socketDirectory : nil
        }
        let result = Result { try body(fixture) }
        for folder in temporarySockets where !entryIsMissing(folder) {
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
            try expect(rmdir(folder.path) == 0, "remove empty fixture socket directory")
        }
        try result.get()
    }

    private static func expect(_ result: Bool, _ description: String) throws {
        if !result { throw CheckFailure(description: description) }
    }

    private static func reject<T>(_ body: () throws -> T) throws {
        do { _ = try body() } catch { return }
        throw CheckFailure(description: "an operation unexpectedly succeeded")
    }

    fileprivate struct CheckFailure: LocalizedError {
        let description: String
        var errorDescription: String? { description }
    }

    private final class Fixture {
        let root: URL
        let stack: LocalStack
        let settings: Settings
        let context: RedmineContext
        let otherContext: RedmineContext
        let registry: Data
        let initialEntries: [String]
        let retained: [URL: Data]
        var loaded: Set<String> = []
        var systemLoaded = false
        var rejectBootout = false
        var failVerification = false

        var record: URL { stack.home.appending(path: "redmine-unregistration/tracker.json") }
        var launchd: RedmineLaunchd {
            RedmineLaunchd(agentDirectory: root.appending(path: "agents"), daemonDirectory: root.appending(path: "daemons")) {
                [unowned self] arguments, _ in
                let target = arguments[1]
                let label = String(target.split(separator: "/").last ?? "")
                if arguments[0] == "bootout" {
                    guard !rejectBootout, label == context.label else { return .init(code: 1, text: "fixture bootout failure") }
                    loaded.remove(label)
                    return .init(code: 0, text: "")
                }
                if target.hasPrefix("system/") {
                    return systemLoaded ? .init(code: 0, text: "") : .init(code: 1, text: "Could not find service \"\(label)\"")
                }
                if failVerification,
                   (try? context.unregistrationStatus()?.stage) == .verifying {
                    return .init(code: 1, text: "fixture inspection failure")
                }
                guard loaded.contains(label) else { return .init(code: 1, text: "Could not find service \"\(label)\"") }
                let file = root.appending(path: "agents/" + label + ".plist")
                let args = [canonical(URL(fileURLWithPath: "/usr/bin/true")).path, "--home", context.home.path,
                            "redmine", "supervise", "--site", context.site.id, "--mode", "agent"]
                let lines = [target + " = {", "\tpath = " + file.path, "\tstate = not running", "\targuments = {"]
                    + args.map { "\t\t" + $0 } + ["\t}", "}"]
                return .init(code: 0, text: lines.joined(separator: "\n"))
            }
        }

        init(root: URL) throws {
            self.root = root
            stack = LocalStack(home: root.appending(path: "local"))
            settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 58460, healthPort: 58461)
            for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data, stack.layout.state,
                           stack.layout.staging, stack.layout.backups, settings.htdocs,
                           root.appending(path: "agents"), root.appending(path: "daemons")] {
                try directory(folder, privateAccess: true)
            }
            try encode(settings, to: stack.layout.settings)
            try save("[]", to: settings.sites)
            try stack.createSite(id: "tracker", kind: .redmine, name: "Test Redmine")
            try stack.createSite(id: "other", kind: .redmine)
            context = try stack.redmineContext("tracker")
            otherContext = try stack.redmineContext("other")
            for folder in [context.files.root.deletingLastPathComponent(), context.files.root, context.files.state,
                           context.files.run, context.files.logs, context.files.data, context.app, context.phpMyAdmin,
                           context.attachments, context.secrets, context.files.data.appending(path: context.database),
                           RedmineGenerationStore(context: context).pending, RedmineGenerationStore(context: context).shared,
                           otherContext.files.root] {
                try directory(folder, privateAccess: true)
            }
            var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473), locale: "ja")
            journal.dataIdentity = try FolderIdentity(context.files.data)
            journal.stage = .complete
            try writeRedmineJournal(journal, context: context)
            for folder in [context.files.data, context.app, context.phpMyAdmin] {
                try writeRedminePrivate(Data(journal.token.utf8), to: folder.appending(path: ".localweb-install"))
            }
            let samples = [
                context.files.data.appending(path: "fixture-db"),
                context.attachments.appending(path: "fixture-attachment"),
                context.secrets.appending(path: "fixture-setting"),
                context.files.logs.appending(path: "fixture-log"),
                RedmineGenerationStore(context: context).pending.appending(path: "fixture-pending"),
                RedmineGenerationStore(context: context).shared.appending(path: "fixture-generation"),
                otherContext.files.root.appending(path: "untouched"),
                stack.layout.run.appending(path: "php-fpm-fixture"),
            ]
            let sample = Data([0, 1, 42, 255])
            for sampleFile in samples { try sample.write(to: sampleFile) }
            retained = Dictionary(uniqueKeysWithValues: samples.map { ($0, sample) })
            registry = try Data(contentsOf: settings.sites)
            initialEntries = try fs.subpathsOfDirectory(atPath: root.path).sorted()
        }

        func listEntries() throws -> [String] {
            try fs.subpathsOfDirectory(atPath: root.path).sorted()
        }

        func makeAgent() throws {
            let plist = try stack.redminePlist(context, executable: URL(fileURLWithPath: "/usr/bin/true"), mode: .agent)
            try writeRedminePrivate(plist, to: launchd.agentFile(context))
        }

        func checkPreserved() throws {
            try expect(try Data(contentsOf: settings.sites) == registry, "shared registrations unchanged")
            for (path, contents) in retained {
                try expect(try Data(contentsOf: path) == contents, "retained fixture unchanged")
            }
        }
    }
}

private extension Optional {
    func unwrap() throws -> Wrapped {
        guard let self else { throw RedmineUnregistrationChecks.CheckFailure(description: "fixture site missing") }
        return self
    }
}
