import Darwin
import Foundation
import XCTest
import SystemConfiguration
@testable import LocalWebCore
@testable import LocalRedmineServer
@testable import localredmine

final class RedmineTests: XCTestCase {
    func testLegacyFolderDevicesDoNotHideInstalledRedmineFromDatabaseAdmin() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            let registry = try Data(contentsOf: settings.sites)
            let data = try Data(contentsOf: context.journalFile)
            var journal = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            for key in ["workspace", "dataIdentity", "sharedIdentity"] {
                var folder = try XCTUnwrap(journal[key] as? [String: Any])
                folder.removeValue(forKey: "volumeUUID")
                folder["device"] = try XCTUnwrap(folder["device"] as? Int32) ^ 1
                journal[key] = folder
            }
            let legacy = try JSONSerialization.data(withJSONObject: journal, options: [.sortedKeys])
            try writeRedminePrivate(legacy, to: context.journalFile)

            _ = try requireInstalledRedmine(context)
            let id = "redmine:" + context.site.id
            let target = try XCTUnwrap(stack.databaseAdminRedmineTargets().first { $0.identity.id == id })
            XCTAssertNil(target.unavailableReason)
            XCTAssertTrue(try stack.databaseAdminTargets().contains { $0.id == id })
            XCTAssertEqual(try Data(contentsOf: context.journalFile), legacy)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
        }
    }

    func testLoopbackRuntimeOverridesLegacyLANThroughoutWebClosure() throws {
        try withFixture { stack, _ in
            let (context, installed) = try workspace(stack, installed: true)
            try directory(context.files.config, privateAccess: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            guard fd >= 0 else { return XCTFail("Cannot open a loopback socket") }
            defer { close(fd) }
            XCTAssertEqual(try Endpoint.tcp(0).address { Darwin.bind(fd, $0, $1) }, 0)
            XCTAssertEqual(listen(fd, 1), 0)
            var local = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            XCTAssertEqual(withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }, 0)
            let port = UInt16(bigEndian: local.sin_port)
            let binding = try RedmineLAN(address: "127.0.0.1", port: port, allowed: ["127.0.0.1/32"])
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(installed)) as? [String: Any])
            fields.removeValue(forKey: "lanSettings")
            fields["lan"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(binding))
            let legacy = try JSONDecoder().decode(RedmineJournal.self, from: JSONSerialization.data(withJSONObject: fields))
            try writeRedmineJournal(legacy, context: context)
            try prepareQuitSaveFixture(context, journal: legacy)
            XCTAssertThrowsError(try verifyClosedRedmineWeb(context))

            let candidate = try resolveRedmineLAN(legacy.savedLAN)
            let effective = try candidate.validatedForWebStart(ownsSchema: { true }, imported: { false }, passwordIssue: { .initialPassword })
            let runtime = RedmineRuntimeLAN(supervisor: try XCTUnwrap(identity(getpid())), configuration: effective)
            try context.writeScope(runtime, to: context.activeLANFile)
            try stack.stopScopedWeb(context, stop: { _, _ in })
            XCTAssertNoThrow(try verifyClosedRedmineWeb(context))

            try writeRedminePrivate(Data("Listen 127.0.0.1:\(port)\n".utf8), to: context.files.apache)
            XCTAssertThrowsError(try verifyClosedRedmineWeb(context))
            try removeIfPresent(context.files.apache)
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context)))
            XCTAssertFalse(entryIsMissing(context.activeLANFile))
            let stopped = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
            try context.writeScope(RedmineRuntimeLAN(supervisor: stopped, configuration: effective), to: context.activeLANFile)
            try stack.stopRedmine(context, launchd: fixtureLaunchd(context))
            XCTAssertTrue(entryIsMissing(context.activeLANFile))
        }
    }

    func testVanishedLANRequiresClosedChildrenAndNoListener() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try directory(context.files.config, privateAccess: true)
            try context.prepareRuntime()
            let fd = socket(AF_INET, SOCK_STREAM, 0)
            XCTAssertGreaterThanOrEqual(fd, 0)
            var openListener = true
            defer { if openListener { close(fd) } }
            let wildcard = Endpoint.tcp(0, address: "0.0.0.0")
            XCTAssertEqual(try wildcard.address { Darwin.bind(fd, $0, $1) }, 0)
            XCTAssertEqual(listen(fd, 1), 0)
            var local = sockaddr_in()
            var size = socklen_t(MemoryLayout<sockaddr_in>.size)
            XCTAssertEqual(withUnsafeMutablePointer(to: &local) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &size) }
            }, 0)
            let port = UInt16(bigEndian: local.sin_port)
            try writeRedminePrivate(Data("Listen 192.0.2.199:\(port)\n".utf8), to: context.files.apache)
            XCTAssertThrowsError(try verifyClosedRedmineWeb(context))
            close(fd)
            openListener = false
            XCTAssertNoThrow(try verifyClosedRedmineWeb(context))
            try save("123", to: context.files.pid("apache"))
            XCTAssertThrowsError(try verifyClosedRedmineWeb(context))
        }
    }

    func testStopRetriesOnlyTimedOutLaunchdInspection() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let missing = CommandResult(code: 1, text: "Could not find domain")
            let partial = CommandResult(code: 1, text: "Could not find domain", timedOut: true)
            var replies = [partial, missing]
            var commands: [[String]] = []
            let launchd = RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, timeout in
                commands.append(args)
                XCTAssertLessThanOrEqual(timeout, 4)
                return replies.isEmpty ? missing : replies.removeFirst()
            }
            try stack.stopRedmine(context, launchd: launchd)
            let inspect = ["print", launchd.agentDomain + "/" + context.label]
            XCTAssertEqual(commands, [inspect, inspect])

            commands.removeAll()
            replies = [CommandResult(code: 1, text: "permission denied")]
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: launchd)) {
                XCTAssertTrue($0.localizedDescription.contains("permission denied"))
            }
            XCTAssertEqual(commands, [inspect])

            commands.removeAll()
            replies = Array(repeating: partial, count: 10)
            XCTAssertThrowsError(try launchd.loaded(domain: launchd.agentDomain, label: context.label,
                                                     deadline: .now + .milliseconds(110)))
            XCTAssertGreaterThanOrEqual(commands.count, 1)
            XCTAssertTrue(commands.allSatisfy { $0 == inspect })
        }
    }

    func testStopWaitsForExitingSupervisorsLock() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let fd = open(context.supervisorLock.path, O_CREAT | O_RDWR, 0o600)
            XCTAssertGreaterThanOrEqual(fd, 0)
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX), 0)
            let released = DispatchGroup()
            released.enter()
            DispatchQueue.global().asyncAfter(deadline: .now() + 0.25) {
                _ = flock(fd, LOCK_UN)
                released.leave()
            }
            defer { released.wait() }
            try stack.stopRedmine(context, launchd: fixtureLaunchd(context))
        }
    }

    func testChildStopRechecksOnlyUnsettledObservations() throws {
        let reason = LocalWebError(StoredMessage("redmine.process-ownership-unverified", "puma"))
        let child = try XCTUnwrap(identity(getpid()))
        var probes = 0
        let verified = try verifiedRedmineChildForStop(until: .now + .seconds(2), reason: reason) {
            probes += 1
            return probes == 3 ? .owned(child) : .settling
        }
        XCTAssertEqual(verified, child)
        XCTAssertEqual(probes, 3)
        probes = 0
        XCTAssertThrowsError(try verifiedRedmineChildForStop(until: .now + .seconds(2), reason: reason) {
            probes += 1
            throw reason
        })
        XCTAssertEqual(probes, 1)
        XCTAssertThrowsError(try verifiedRedmineChildForStop(until: .now + .milliseconds(25), reason: reason) {
            .settling
        }) { XCTAssertEqual($0.localizedDescription, reason.localizedDescription) }
        probes = 0
        XCTAssertNil(try verifiedRedmineChildForStop(until: .now + .seconds(2), reason: reason) {
            probes += 1
            return probes == 1 ? .settling : .exited
        })
    }

    func testStopWaitsForConfigurationArgvAndRefusesForeignConfig() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let files = context.files
            try directory(files.run, privateAccess: true)
            let executable = try fixtureExecutable(context, source: """
                #include <fcntl.h>
                #include <string.h>
                #include <unistd.h>
                int main(int argc, char **argv) {
                    if (argc == 4 && !strcmp(argv[1], "settling")) {
                        usleep(400000);
                        int fd = open(argv[3], O_CREAT | O_EXCL | O_WRONLY, 0600);
                        if (fd < 0) return 1;
                        close(fd);
                        execl(argv[0], argv[0], "-f", argv[2], NULL);
                        return 2;
                    }
                    for (;;) pause();
                }
                """)
            let ready = files.root.appending(path: "exec-ready")
            for foreign in [true, false] {
                let job = Process()
                job.executableURL = executable
                job.arguments = foreign ? ["-f", files.root.appending(path: "other.conf").path]
                    : ["settling", files.apache.path, ready.path]
                try job.run()
                let child = try XCTUnwrap(identity(job.processIdentifier))
                defer { if identity(child.pid) == child { _ = signalOwned(child, SIGKILL) } }
                try encode(ServiceRecord(process: child, launchRoot: try FolderIdentity(files.root)), to: files.record("apache"))
                try save(String(child.pid), to: files.pid("apache"))
                if foreign {
                    let start = ContinuousClock.now
                    XCTAssertThrowsError(try stopRedmineChild(.apache, context: context))
                    XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                    XCTAssertEqual(identity(child.pid), child)
                } else {
                    try stopRedmineChild(.apache, context: context)
                    XCTAssertTrue(fs.fileExists(atPath: ready.path))
                    XCTAssertNil(identity(child.pid))
                    XCTAssertTrue(entryIsMissing(files.record("apache")))
                }
            }
        }
    }

    func testNativeWebPIDWithoutReceiptPreventsCleanup() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let native = context.files.pid("apache")
            try save(String(getpid()), to: native)
            XCTAssertThrowsError(try cleanRedmineChildren(context)) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("redmine.process-ownership-unverified", "apache")), $0.localizedDescription)
            }
            XCTAssertTrue(fs.fileExists(atPath: native.path))
        }
    }

    func testForeignWebReceiptNeverReachesChildStop() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let (other, _) = try workspace(stack, id: "other", installed: true)
            try directory(context.files.run, privateAccess: true)
            let job = try runFixtureSupervisor(other)
            defer { stopFixtureSupervisor(job) }
            let foreign = try XCTUnwrap(identity(job.processIdentifier))
            let receipt = ServiceRecord(process: foreign, launchRoot: try FolderIdentity(other.files.root))
            try encode(receipt, to: context.files.record("apache"))
            XCTAssertThrowsError(try stopRedmineChild(.apache, context: context)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.process-ownership-unverified", "apache"))
            }
            let children = RedmineWebChildren()
            children.generations[.apache] = try XCTUnwrap(identity(getpid()))
            var attempted: [RedmineService] = []
            XCTAssertThrowsError(try stack.stopScopedWeb(context, children: children) { service, _ in
                attempted.append(service)
            }) { XCTAssertTrue($0.localizedDescription.contains(coreText("redmine.process-ownership-unverified", "apache")), $0.localizedDescription) }
            XCTAssertEqual(attempted, [.puma])
            XCTAssertEqual(try decode(ServiceRecord.self, from: context.files.record("apache")).process, foreign)
            XCTAssertTrue(job.isRunning)
        }
    }

    func testTemporaryShutdownUsesVerifiedSessionOnceDespiteLostReply() throws {
        try withFixture { stack, _ in
            let file = stack.layout.run.appending(path: "shutdown-commands")
            for owns in [false, true] {
                let client = Process()
                client.executableURL = URL(fileURLWithPath: "/bin/sh")
                client.arguments = ["-c", """
                    read -r check || exit 1
                    echo "$1"
                    while read -r sql; do echo "$sql" >> "$2"; done
                    exit 1
                    """, "fixture", owns ? "verified" : "foreign", file.path]
                let send = { try requestVerifiedShutdown(client, ownershipQuery: "SELECT fixture;", stillOwned: { true }) }
                if owns {
                    try send()
                    XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "SHUTDOWN;\n")
                } else {
                    XCTAssertThrowsError(try send())
                    XCTAssertTrue(entryIsMissing(file))
                }
            }
        }
    }

    func testSiteStopRechecksSuccessorAfterOriginalExit() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            try Self.makeStoppedDatabaseEvidence(context, journal: journal)
            let first = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(first) }
            let next = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(next) }
            let receipt = context.files.record("supervisor-direct")
            try encode(ServiceRecord(process: try XCTUnwrap(identity(first.processIdentifier))), to: receipt)
            let nextRecord = ServiceRecord(process: try XCTUnwrap(identity(next.processIdentifier)))
            var swapped = false
            let launchd = RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { _, _ in
                if !swapped {
                    swapped = true
                    self.stopFixtureSupervisor(first)
                    do { try encode(nextRecord, to: receipt) } catch { XCTFail(error.localizedDescription) }
                }
                return .init(code: 1, text: "Could not find service \"\(context.label)\"")
            }
            try stack.stopRedmine(context, launchd: launchd)
            XCTAssertFalse(next.isRunning)
            XCTAssertTrue(entryIsMissing(receipt))
        }
    }

    func testMissingRootCannotConfirmRejectedPromotionShutdown() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try fs.moveItem(at: context.files.root, to: context.files.root.appendingPathExtension("moved"))
            let retired = ProcessIdentity(pid: Int32.max, start: 1, executable: "/fixture")
            XCTAssertThrowsError(try stack.finishRejectedPromotion(context, supervisor: retired))
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context)))
        }
    }

    func testReplacedDirectSupervisorDoesNotReceiveStop() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let job = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(job) }
            let replacement = try XCTUnwrap(identity(job.processIdentifier))
            try encode(ServiceRecord(process: replacement), to: context.files.record("supervisor-direct"))
            let prior = ProcessIdentity(pid: replacement.pid, start: replacement.start - 1, executable: replacement.executable)
            let ack = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId,
                generation: UUID(), scope: .db, supervisor: prior, database: prior)
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context),
                expecting: RedmineStopExpectation(mode: .direct, ack: ack))) {
                XCTAssertEqual($0.localizedDescription, CreationMismatch().localizedDescription)
            }
            XCTAssertTrue(job.isRunning)
        }
    }

    func testTerminalPromotionFailureSurvivesRetiredReceiptsAndReportsCleanup() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let parent = ProcessIdentity(pid: Int32.max, start: 123, executable: "/fixture/localredmine")
            let database = ProcessIdentity(pid: Int32.max - 1, start: 456, executable: "/fixture/mariadbd")
            let reason = StoredMessage("redmine.child-not-ready", "puma", context.files.logs.path)
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                previous: UUID(), scope: .full, supervisor: parent, database: database)
            let ack = RedmineScopeAcknowledgement(site: request.site, creationId: request.creationId,
                generation: request.generation, scope: .db, supervisor: parent, database: database,
                failure: reason, stopping: true)
            try context.publishScope(ack)
            try removeIfPresent(context.scopeAck)
            func wait() throws {
                try stack.waitForScopeRequest(context, request: request, process: parent, timeout: 0)
            }
            XCTAssertThrowsError(try wait()) { XCTAssertEqual(($0 as? LocalWebError)?.message, reason) }
            // A native receipt without the service record prevents verified cleanup.
            try save("123", to: context.files.pid("puma"))
            XCTAssertThrowsError(try wait()) {
                guard case .localized("redmine.startup-and-cleanup-failed", let parts) = ($0 as? LocalWebError)?.message
                else { return XCTFail($0.localizedDescription) }
                XCTAssertEqual(parts.first, reason)
                XCTAssertTrue(parts.last?.display.lowercased().contains("puma") == true)
            }
            XCTAssertFalse(entryIsMissing(context.files.pid("puma")))

            let unrelated = RedmineScopeAcknowledgement(site: request.site, creationId: request.creationId,
                generation: UUID(), scope: .db, supervisor: parent, database: database, failure: reason, stopping: true)
            try context.writeScope(unrelated, to: context.scopeCheckpoint)
            XCTAssertThrowsError(try wait()) { XCTAssertTrue($0 is RedmineScopeUncertain) }
            XCTAssertFalse(entryIsMissing(context.files.pid("puma")))
        }
    }

    func testForeignCreationAndMissingDatabaseMarkerStillRefuseStartup() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(journal)) as? [String: Any])
            fields["creationId"] = UUID().uuidString
            let foreign = try JSONDecoder().decode(RedmineJournal.self, from: JSONSerialization.data(withJSONObject: fields))
            XCTAssertThrowsError(try foreign.verifyLocalWorkspace(context)) { XCTAssertTrue($0 is CreationMismatch) }
            XCTAssertTrue(entryIsMissing(context.files.data.appending(path: ".localweb-install")))
            XCTAssertThrowsError(try startRedmineDB(.init(context: context, journal: journal), termination: .init()) {
                XCTFail("reached spawn")
            }) { XCTAssertTrue($0 is CreationMismatch) }
        }
    }

    func testAcceptedScopeTimeoutKeepsGeneration() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let process = ProcessIdentity(pid: Int32.max, start: 1, executable: "/fixture")
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                previous: UUID(), scope: .db, supervisor: process, database: process)
            try context.writeScope(request, to: context.scopeRequest)
            try context.consumeScopeRequest(request)
            XCTAssertThrowsError(try stack.waitForScopeRequest(context, request: request, process: process, timeout: 0)) {
                XCTAssertTrue($0.localizedDescription.contains(request.generation.uuidString))
            }
            XCTAssertEqual(try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeAccepted), request)
        }
    }

    func testRetryRequiresLastConfirmedGenerationAndAgentPolicy() throws {
        let p = try XCTUnwrap(identity(getpid()))
        let ack = RedmineScopeAcknowledgement(site: "tracker", creationId: UUID(), generation: UUID(),
            scope: .full, supervisor: p, database: p)
        let stale = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
            scope: .full, supervisor: p, database: p)
        XCTAssertEqual(redmineRetryScope(ack, disk: nil, agentPolicy: .full), .db)
        XCTAssertEqual(redmineRetryScope(ack, disk: stale, agentPolicy: .full), .db)
        XCTAssertEqual(redmineRetryScope(ack, disk: ack, agentPolicy: .db), .db)
        XCTAssertEqual(redmineRetryScope(ack, disk: ack, agentPolicy: .full), .full)
    }

    func testMaintenanceRejectsUncertainDemotionWithOldFullACK() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let job = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(job) }
            let parent = try XCTUnwrap(identity(job.processIdentifier))
            let db = try XCTUnwrap(identity(getpid()))
            try encode(ServiceRecord(process: parent, scopeProtocol: 2), to: context.files.record("supervisor-direct"))
            try encode(ServiceRecord(process: db), to: context.files.record("mariadb"))
            let ack = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId,
                generation: UUID(), scope: .full, supervisor: parent, database: db)
            let request = RedmineScopeRequest(site: ack.site, creationId: ack.creationId, generation: UUID(),
                previous: ack.generation, scope: .db, supervisor: parent, database: db)
            try context.publishScope(ack)
            XCTAssertEqual(try stack.confirmedRedmineMaintenanceScope(context), .full)
            try context.writeScope(request, to: context.uncertainScopeFile)
            XCTAssertThrowsError(try stack.confirmedRedmineMaintenanceScope(context))
            let vault = try BackupVault(stack: stack, settings: context.settings, location: nil, allowShared: false)
            XCTAssertThrowsError(try stack.captureFullRedmine(context, vault: vault, executable: URL(fileURLWithPath: "/unused"), purpose: "manual"))
            XCTAssertTrue(try vault.list().isEmpty)
            XCTAssertEqual(try stack.redmineStatus(id: context.site.id).scopeOperation, request.generation)
        }
    }

    func testMaintenanceRejectsSupervisorWithoutScopeReceipt() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let child = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(child) }
            let process = try XCTUnwrap(identity(child.processIdentifier))
            try encode(ServiceRecord(process: process), to: context.files.record("supervisor-direct"))
            XCTAssertThrowsError(try stack.requireRedmineMaintenanceAccess(context.site.id)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.scope-unsupported"))
            }
        }
    }

    func testPartialWebStopChecksBothChildrenAndKeepsDB() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            var called: [RedmineService] = []
            XCTAssertThrowsError(try stack.stopScopedWeb(context) { service, _ in
                called.append(service)
                if service == .apache { throw LocalWebError("fixture Apache stop failed") }
            }) { XCTAssertTrue($0.localizedDescription.contains("fixture Apache stop failed")) }
            XCTAssertEqual(called, [.apache, .puma])
        }
    }

    func testUnknownAdminWebBlocksDBRecreation() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
            try directory(files.run, privateAccess: true)
            try save("unknown", to: files.pid("php-fpm"))
            XCTAssertThrowsError(try stack.closeDatabaseAdminBeforeRedmineStart(context)) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("dbAdmin.identity")))
            }
        }
    }

    func testLoadedLabelAloneDoesNotAuthorizeBootout() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            var removed = false
            let launchd = RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, _ in
                if args.first == "bootout" { removed = true }
                return .init(code: 0, text: "foreign job")
            }
            XCTAssertThrowsError(try stack.unregisterRedmineAgent(context, launchd: launchd)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.agent-job-unverified"))
            }
            XCTAssertFalse(removed)
        }
    }

    func testDirectSupervisorFromTemporaryBuildMatchesScopeReceipt() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try directory(context.files.logs, privateAccess: true)
            let program = try fixtureExecutable(context, source: "#include <unistd.h>\nint main(void) { sleep(5); }")
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId,
                generation: UUID(), previous: nil, scope: .full, supervisor: nil, database: nil)
            try context.writeScope(request, to: context.scopeRequest)
            let child = try spawn(RedmineSupervisorMode.direct.record, executable: program,
                arguments: ["--home", context.home.path, "redmine", "supervise", "--site", context.site.id, "--mode", "direct"],
                layout: context.files, environment: commandEnvironment, databaseAdminIntent: request.generation)
            defer { _ = waitpid(child.pid, nil, 0) }
            XCTAssertTrue(eventually(seconds: 3) {
                guard let current = identity(child.pid) else { return false }
                return checkRecordedSupervisor(current, home: context.home, site: context.site.id, mode: "direct") == .running
            })
            let live = try XCTUnwrap(identity(child.pid))
            defer { _ = signalOwned(live, SIGTERM) }
            XCTAssertEqual(child, live)
            let initial = try stack.initialRedmineScope(context, mode: .direct, process: live)
            XCTAssertEqual(initial.scope, .full)
            XCTAssertEqual(initial.generation, request.generation)
        }
    }

    func testMissingDirectReceiptCannotSelectFull() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let process = try XCTUnwrap(identity(getpid()))
            XCTAssertThrowsError(try stack.initialRedmineScope(context, mode: .direct, process: process)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.scope-unsupported"))
            }
        }
    }

    func testDatabaseReservationRejectsNativeEvidenceBeforeSpawn() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try writeRedminePrivate(Data(journal.token.utf8), to: context.files.data.appending(path: ".localweb-install"))
            try save(String(getpid()), to: context.files.pid("mariadb"))
            var reached = false
            XCTAssertThrowsError(try startRedmineDB(.init(context: context, journal: journal), termination: .init()) {
                reached = true
                throw LocalWebError("unexpected spawn")
            }) { XCTAssertEqual($0.localizedDescription, coreText("dbAdmin.identity")) }
            XCTAssertFalse(reached)
            XCTAssertTrue(fs.fileExists(atPath: context.files.pid("mariadb").path))
        }
    }

    func testAgentPolicyWithOnlyOneReceiptStaysPrivate() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.persistAgentScope(.full)
            XCTAssertEqual(try context.registeredAgentScope(), .full)
            try removeIfPresent(context.agentIntent)
            XCTAssertEqual(try context.registeredAgentScope(), .db)
            try context.persistAgentScope(.db)
            try removeIfPresent(context.agentPolicy)
            XCTAssertEqual(try context.registeredAgentScope(), .db)
        }
    }

    func testBackupRequestRemovedBeforeReadIsNoRequest() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try stack.withLocalLock(at: context.backupLock) {
                try writeRedminePrivate(Data(UUID().uuidString.utf8), to: context.backupRequest)
                XCTAssertNil(try redmineBackupRequest(context, read: { url in
                    XCTAssertEqual(url, context.backupRequest)
                    try FileManager.default.removeItem(at: url)
                    return try String(contentsOf: url, encoding: .utf8)
                }))
                XCTAssertTrue(entryIsMissing(context.backupRequest))
            }
        }
    }

    func testBackupRequestStillRejectsReadErrorsAndInvalidContents() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try stack.withLocalLock(at: context.backupLock) {
                try writeRedminePrivate(Data(), to: context.backupRequest)
                XCTAssertThrowsError(try redmineBackupRequest(context)) {
                    XCTAssertTrue($0 is CreationMismatch)
                }
                try writeRedminePrivate(Data([0xFF]), to: context.backupRequest)
                XCTAssertThrowsError(try redmineBackupRequest(context))

                try FileManager.default.removeItem(at: context.backupRequest)
                let missingTarget = context.files.run.appending(path: "missing-target")
                try FileManager.default.createSymbolicLink(at: context.backupRequest, withDestinationURL: missingTarget)
                XCTAssertThrowsError(try redmineBackupRequest(context))
            }
        }
    }

    func testUnmarkedLegacyAgentAndStaleBackupRequest() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let token = UUID().uuidString
            try writeRedminePrivate(Data(token.utf8), to: context.backupRequest)
            XCTAssertNil(try redmineBackupRequest(context))
            try stack.withLocalLock(at: context.backupLock) {
                XCTAssertEqual(try redmineBackupRequest(context), token)
            }
            XCTAssertNil(try redmineBackupRequest(context))

            let registration = context.files.run.appending(path: "fixture.plist")
            let bytes = try stack.redminePlist(context, executable: URL(fileURLWithPath: "/usr/bin/true"), mode: .agent)
            try writeRedminePrivate(bytes, to: registration)
            XCTAssertEqual(try context.registeredAgentScope(registrationFile: registration), .db)
            var fields = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
            fields.removeValue(forKey: "LocalWebScopeFormat")
            let legacy = try PropertyListSerialization.data(fromPropertyList: fields, format: .xml, options: 0)
            try writeRedminePrivate(legacy, to: registration)
            XCTAssertEqual(try context.registeredAgentScope(registrationFile: registration), .full)
            let old = try XCTUnwrap(identity(getpid()))
            let ack = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId,
                generation: UUID(), scope: .db, supervisor: old, database: old)
            try context.writeScope(ack, to: context.scopeCheckpoint)
            XCTAssertEqual(try context.registeredAgentScope(registrationFile: registration), .db)
            try removeIfPresent(context.scopeCheckpoint)
            try context.persistAgentScope(.db)
            try removeIfPresent(context.agentIntent)
            XCTAssertEqual(try context.registeredAgentScope(registrationFile: registration), .db)
        }
    }

    func testControlLockDeadlinePreservesPendingRequest() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let process = try XCTUnwrap(identity(getpid()))
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                previous: UUID(), scope: .db, supervisor: process, database: process)
            try context.writeScope(request, to: context.scopeRequest)
            try stack.withLocalLock(at: context.scopeLock) {
                let start = ContinuousClock.now
                XCTAssertThrowsError(try stack.waitForScopeRequest(context, request: request, process: process, timeout: 0.05)) {
                    XCTAssertTrue($0.localizedDescription.contains(request.generation.uuidString))
                }
                XCTAssertLessThan(start.duration(to: .now), .seconds(2))
                XCTAssertTrue(fs.fileExists(atPath: context.scopeRequest.path))
            }
        }
    }

    func testChildHandleKeepsWaitingBeforeExec() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let me = try XCTUnwrap(identity(getpid()))
            let process = ProcessIdentity(pid: me.pid, start: me.start, executable: "/fixture/bundled-cli")
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                previous: nil, scope: .db, supervisor: nil, database: nil)
            try context.writeScope(request, to: context.scopeRequest)
            var polls = 0
            XCTAssertThrowsError(try stack.waitForScopeRequest(context, request: request, process: process, timeout: 0.18,
                childExited: { polls += 1; return false })) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.scope-timeout"))
            }
            XCTAssertGreaterThan(polls, 1)
        }
    }

    func testStatusRetainsFieldsWhenUsageRecordIsInvalid() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try writeRedminePrivate(Data("{".utf8), to: context.holdFile)
            let status = try stack.redmineStatusForDashboard(id: context.site.id)
            XCTAssertEqual(status.site, context.site.id)
            XCTAssertTrue(status.users?.contains(coreText("dbAdmin.usage-unverified")) == true)
        }
    }

    private static func makeStoppedDatabaseEvidence(_ context: RedmineContext, journal: RedmineJournal) throws {
        try directory(context.files.run, privateAccess: true)
        try directory(context.files.data.appending(path: "mysql"), privateAccess: true)
        try writeRedminePrivate(Data(journal.token.utf8), to: context.files.data.appending(path: ".localweb-install"))
        for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
            try save("fixture", to: context.files.data.appending(path: name))
        }
    }

    private static func waitingLaunchd(_ context: RedmineContext, file: URL, job: Process, parent: ProcessIdentity,
                                       onBootout: @escaping () -> Void = {}) -> RedmineLaunchd {
        RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, _ in
            if args.first == "bootout" {
                onBootout()
                job.terminate()
                job.waitUntilExit()
                return .init(code: 0, text: "")
            }
            if !job.isRunning || args.last?.hasPrefix("system/") == true { return .init(code: 1, text: "Could not find service \"\(context.label)\"") }
            // launchctl prints the spelling from ProgramArguments, including macOS /var aliases.
            let argv = [canonical(URL(fileURLWithPath: parent.executable)).path] + (job.arguments ?? [])
            let lines = [args[1] + " = {", "\tpath = " + file.path, "\tpid = " + String(parent.pid), "\targuments = {"]
                + argv.map { "\t\t" + $0 } + ["\t}", "}"]
            return .init(code: 0, text: lines.joined(separator: "\n"))
        }
    }

    func testFailedAgentReleaseRequiresSameParentAndStoppedDatabase() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            try Self.makeStoppedDatabaseEvidence(context, journal: journal)
            let job = try runFixtureSupervisor(context, mode: .agent)
            defer { stopFixtureSupervisor(job) }
            let parent = try XCTUnwrap(identity(job.processIdentifier))
            try encode(ServiceRecord(process: parent), to: context.files.record("supervisor-agent"))
            let file = context.files.root.appending(path: context.agentFile.lastPathComponent)
            let plist = try stack.redminePlist(context, executable: URL(fileURLWithPath: parent.executable), mode: .agent)
            try writeRedminePrivate(plist, to: file)
            var removed = 0
            let launchd = Self.waitingLaunchd(context, file: file, job: job, parent: parent) { removed += 1 }
            let old = ProcessIdentity(pid: parent.pid, start: parent.start - 1, executable: parent.executable)
            try context.writeScope(old, to: context.failedSupervisorFile)
            XCTAssertThrowsError(try stack.releaseFailedRedmineAgent(context, launchd: launchd)) {
                XCTAssertEqual($0.localizedDescription, CreationMismatch().localizedDescription)
            }
            try context.writeScope(parent, to: context.failedSupervisorFile)
            try save(String(getpid()), to: context.files.pid("mariadb"))
            XCTAssertThrowsError(try stack.releaseFailedRedmineAgent(context, launchd: launchd)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.process-ownership-unverified", "mariadb"))
            }
            XCTAssertEqual(removed, 0)
            try removeIfPresent(context.files.pid("mariadb"))
            try context.prepareRuntime()
            defer { if context.socketDirectory != context.files.run { _ = rmdir(context.socketDirectory.path) } }
            let retired = ProcessIdentity(pid: parent.pid, start: parent.start - 1,
                executable: physicalExecutablePath(RedmineSoftware(settings: context.settings).mariaDBServer))
            let data = try FolderIdentity(context.files.data)
            let hold = RedmineDatabaseHold(creationId: context.creationId, data: data, intent: UUID(), database: retired)
            try context.writeScope(hold, to: context.holdFile)
            let receipt = ServiceRecord(process: retired, dataDirectory: data, launchRoot: try FolderIdentity(context.files.root))
            try encode(receipt, to: context.files.record("mariadb"))
            try save(String(retired.pid), to: context.files.pid("mariadb"))
            try stoppedWeb(context)
            let busy = try FileHandle(forReadingFrom: context.files.data.appending(path: "ibdata1"))
            XCTAssertThrowsError(try stack.releaseFailedRedmineAgent(context, launchd: launchd))
            XCTAssertEqual(removed, 0)
            XCTAssertTrue(job.isRunning)
            try busy.close()
            try context.writeScope(parent, to: context.waitingAgentFile)
            let corrupt = Data("unreadable".utf8)
            try writeRedminePrivate(corrupt, to: context.failedSupervisorFile)
            XCTAssertThrowsError(try stack.releaseFailedRedmineAgent(context, launchd: launchd))
            XCTAssertEqual(try Data(contentsOf: context.failedSupervisorFile), corrupt)
            XCTAssertEqual(removed, 0)
            XCTAssertTrue(job.isRunning)
            try context.writeScope(old, to: context.failedSupervisorFile)
            XCTAssertTrue(try stack.releaseFailedRedmineAgent(context, launchd: launchd))
            XCTAssertTrue(entryIsMissing(context.waitingAgentFile))
            try stack.withLocalLock(at: context.supervisorLock, wait: false) {
                try stack.prepareStoppedRedmineStart(context, launchd: launchd)
            }
            XCTAssertTrue(entryIsMissing(context.files.record("apache")))
            XCTAssertEqual(removed, 1)
            XCTAssertTrue(entryIsMissing(context.holdFile))
            XCTAssertTrue(entryIsMissing(context.files.record("mariadb")))
        }
    }

    func testQuitIgnoresMetadataAndPlainFilesWhenReleasingRedmineDatabases() throws {
        try withFixture { stack, _ in
            let (site, _) = try workspace(stack, installed: true)
            let parent = site.files.root.deletingLastPathComponent()
            for name in [".DS_Store", "._tracker", ".localized", "notes"] {
                try save("fixture", to: parent.appending(path: name))
            }
            let hiddenRun = parent.appending(path: ".hidden/run")
            try directory(hiddenRun, privateAccess: true)
            try save("fixture", to: hiddenRun.appending(path: "db-admin-hold.json"))
            try directory(site.files.run, privateAccess: true)
            try writeRedminePrivate(Data("fixture".utf8), to: site.holdFile)

            var released: [String] = []
            try stack.releaseRedmineDatabasesForQuit { context in
                released.append(context.site.id)
                try removeIfPresent(context.holdFile)
            }
            XCTAssertEqual(released, [site.site.id])
            XCTAssertTrue(entryIsMissing(site.holdFile))
        }
    }

    func testQuitRejectsInvalidRegisteredRedmineID() throws {
        try withFixture { stack, settings in
            let (site, _) = try workspace(stack, installed: true)
            let registration = Site(id: ".DS_Store", name: site.site.name, path: ".DS_Store",
                                    kind: .redmine, database: site.site.database,
                                    creationId: site.site.creationId, redmine: RedmineRegistration())
            try encode([registration], to: settings.sites)

            XCTAssertThrowsError(try stack.shutDown(saveChanges: true)) { error in
                XCTAssertEqual(error.localizedDescription, coreText("redmine.invalid-registration", ".DS_Store"))
            }
        }
    }

    func testQuitContinuesAfterInvalidRedmineSites() throws {
        try withFixture { stack, _ in
            let (bad, _) = try workspace(stack, id: "aaa", installed: true)
            let (good, _) = try workspace(stack, id: "zzz", installed: true)
            for site in [bad, good] {
                try directory(site.files.run, privateAccess: true)
                try writeRedminePrivate(Data("fixture".utf8), to: site.holdFile)
            }
            try writeRedminePrivate(Data("{".utf8), to: bad.journalFile)
            let invalidRun = bad.files.root.deletingLastPathComponent().appending(path: "Invalid/run")
            try directory(invalidRun, privateAccess: true)
            try save("fixture", to: invalidRun.appending(path: "scope-ack.json"))
            var released: [String] = []
            XCTAssertThrowsError(try stack.releaseRedmineDatabasesForQuit { context in
                released.append(context.site.id)
                try removeIfPresent(context.holdFile)
            }) {
                XCTAssertTrue($0.localizedDescription.contains("aaa"))
                XCTAssertTrue($0.localizedDescription.contains("Invalid — " + coreText("redmine.invalid-site-id")))
            }
            XCTAssertEqual(released, ["zzz"])
            XCTAssertTrue(entryIsMissing(good.holdFile))
            XCTAssertFalse(entryIsMissing(bad.holdFile))
        }
    }

    func testShortSocketParentIsPreparedOnlyForVerifiedStart() throws {
        // Exercise the short socket path regardless of the caller's temporary directory.
        try withFixture(localName: String(repeating: "long-local-root-", count: 7)) { stack, _ in
            let (site, journal) = try workspace(stack, installed: true)
            try Self.makeStoppedDatabaseEvidence(site, journal: journal)
            XCTAssertNotEqual(site.socketDirectory, site.files.run)
            XCTAssertTrue(entryIsMissing(site.socketDirectory))
            let marker = site.files.data.appending(path: ".localweb-install")
            try removeIfPresent(marker)
            XCTAssertThrowsError(try site.prepareMissingDatabaseSocketDirectory(journal))
            XCTAssertTrue(entryIsMissing(site.socketDirectory))
            try writeRedminePrivate(Data(journal.token.utf8), to: marker)
            let before = try fs.contentsOfDirectory(atPath: site.files.data.path).sorted()
            XCTAssertEqual(try stack.databaseServiceStatus(target: "redmine:" + site.site.id).state, .stopped)
            XCTAssertTrue(entryIsMissing(site.socketDirectory))
            defer { _ = rmdir(site.socketDirectory.path) }
            try site.prepareMissingDatabaseSocketDirectory(journal)
            XCTAssertNoThrow(try requireRedminePrivate(site.socketDirectory, mode: 0o700, type: S_IFDIR))
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: site.files.data.path).sorted(), before)
        }
    }

    func testScopeRequestRejectsStaleVersionGenerationAndTarget() throws {
        try withFixture { stack, _ in
            let (site, _) = try workspace(stack, installed: true)
            let other = try workspace(stack, id: "other", installed: true).0
            let process = try XCTUnwrap(identity(getpid()))
            let previous = UUID()
            var ack = RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                generation: previous, scope: .full, supervisor: process, database: process)
            func request(_ id: UUID? = nil, prior: UUID? = nil) -> RedmineScopeRequest {
                RedmineScopeRequest(site: site.site.id, creationId: id ?? site.creationId, generation: UUID(),
                    previous: prior ?? previous, scope: .db, supervisor: process, database: process)
            }
            try directory(site.files.run, privateAccess: true)
            try encode(ServiceRecord(process: process, transition: nil, error: nil), to: site.files.record("mariadb"))
            XCTAssertTrue(ack.matches(site, supervisor: process))
            XCTAssertFalse(ack.matches(other, supervisor: process))
            let different = ProcessIdentity(pid: process.pid, start: process.start - 1, executable: process.executable)
            XCTAssertFalse(ack.matches(site, supervisor: different))
            var valid = request()
            XCTAssertTrue(valid.isLive)
            valid.expires = .distantPast
            XCTAssertTrue(valid.isLive)
            valid.uptimeDeadline = 0
            XCTAssertFalse(valid.isLive)
            XCTAssertTrue(valid.matches(site))
            XCTAssertTrue(valid.follows(ack))
            XCTAssertFalse(valid.matches(other))
            XCTAssertFalse(request(UUID()).follows(ack))
            XCTAssertFalse(request(prior: UUID()).follows(ack))
            ack.version = 2
            XCTAssertFalse(valid.follows(ack))
            valid.version = 2
            XCTAssertFalse(valid.matches(site))
            XCTAssertFalse(valid.follows(ack))
        }
    }

    func testUnacknowledgedScopeRequestIsCancelled() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let child = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(child) }
            let process = try XCTUnwrap(identity(child.processIdentifier))
            let request = RedmineScopeRequest(site: context.site.id, creationId: context.creationId, generation: UUID(),
                previous: UUID(), scope: .db, supervisor: process, database: process)
            try context.writeScope(request, to: context.scopeRequest)
            XCTAssertThrowsError(try stack.waitForScopeRequest(context, request: request, process: process, timeout: 0.05))
            XCTAssertTrue(entryIsMissing(context.scopeRequest))
            XCTAssertThrowsError(try stack.withLocalLock(at: context.scopeLock) { try context.consumeScopeRequest(request) }) {
                XCTAssertEqual($0.localizedDescription, CreationMismatch().localizedDescription)
            }
            XCTAssertTrue(entryIsMissing(context.scopeAccepted))
            XCTAssertNil(try context.acknowledgement(for: process))
            XCTAssertTrue(child.isRunning)
        }
    }

    func testAgentScopePersistsUntilNewVerifiedLoginOrExplicitRelease() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let intent = RedmineAgentStopIntent(site: context.site.id, creationId: context.creationId, session: "first")
            try context.writeScope(intent, to: context.agentIntent)
            let loaded = try XCTUnwrap(context.scopeRecord(RedmineAgentStopIntent.self, at: context.agentIntent))
            XCTAssertEqual(try loaded.scope(in: context, session: "first"), .db)
            XCTAssertEqual(try loaded.scope(in: context, session: nil), .db)
            XCTAssertEqual(try loaded.scope(in: context, session: "next"), .full)
            try removeIfPresent(context.agentIntent)
            XCTAssertNil(try context.scopeRecord(RedmineAgentStopIntent.self, at: context.agentIntent))
        }
    }

    func testScopeRefusesDaemonAndLegacySupervisorBeforePublishingRequest() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let daemon = RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, _ in
                XCTAssertEqual(args, ["print", "system/" + context.label])
                return CommandResult(code: 0, text: "")
            }
            XCTAssertThrowsError(try stack.changeRedmineScope(context, to: .db, launchd: daemon)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.scope-daemon"))
            }
            let child = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(child) }
            let process = try XCTUnwrap(identity(child.processIdentifier))
            try encode(ServiceRecord(process: process, transition: nil, error: nil), to: context.files.record("supervisor-direct"))
            let absent = RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { _, _ in
                CommandResult(code: 1, text: "Could not find service \"\(context.label)\"")
            }
            XCTAssertThrowsError(try stack.changeRedmineScope(context, to: .db, launchd: absent)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.scope-unsupported"))
            }
            XCTAssertTrue(entryIsMissing(context.scopeRequest))
            XCTAssertTrue(child.isRunning)
        }
    }

    func testScopeStartReservationRejectsSecondLauncherForSameData() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try stack.withDatabaseStartReservation(context.files.data) {
                XCTAssertThrowsError(try stack.withDatabaseStartReservation(context.files.data) { XCTFail("double reservation") })
            }
            XCTAssertNoThrow(try stack.withDatabaseStartReservation(context.files.data) {})
        }
    }

    func testUnreadableRedmineRegistryUsesVerifiedLocalOwnership() throws {
        try withFixture { stack, settings in
            let (context, journal) = try workspace(stack)
            try directory(context.files.run, privateAccess: true)
            try writeRedmineJournal(journal, context: context)
            let registered = try Data(contentsOf: settings.sites)
            try fs.removeItem(at: settings.sites)
            XCTAssertFalse(try stack.redmineLocalOrRegisteredContext(context.site.id).registered)
            XCTAssertThrowsError(try RedmineGenerationStore(context: context).requireRegistration())
            try save("[", to: settings.sites)
            XCTAssertFalse(try stack.redmineLocalOrRegisteredContext(context.site.id).registered)
            try save("[]", to: settings.sites)
            XCTAssertThrowsError(try stack.redmineLocalOrRegisteredContext(context.site.id))
            var replacement = try XCTUnwrap(JSONSerialization.jsonObject(with: registered) as? [[String: Any]])
            replacement[0]["creationId"] = UUID().uuidString
            try JSONSerialization.data(withJSONObject: replacement).write(to: settings.sites)
            XCTAssertThrowsError(try stack.redmineLocalOrRegisteredContext(context.site.id))
            replacement[0]["creationId"] = "invalid"
            try JSONSerialization.data(withJSONObject: replacement).write(to: settings.sites)
            XCTAssertThrowsError(try stack.redmineLocalOrRegisteredContext(context.site.id))
            try registered.write(to: settings.sites)
            XCTAssertTrue(try stack.redmineLocalOrRegisteredContext(context.site.id).registered)
        }
    }

    func testRedmineCipherKeyReadsOnlyPrivateBoundedRegularFile() throws {
        try withFixture { stack, _ in
            let file = stack.layout.state.appending(path: "cipher-key")
            try writeRedminePrivate(Data("fixture-key\n".utf8), to: file)
            XCTAssertEqual(try readRedmineCipherKey(file), "fixture-key")
            let link = file.appendingPathExtension("link")
            try fs.createSymbolicLink(at: link, withDestinationURL: file)
            XCTAssertThrowsError(try readRedmineCipherKey(link))
            XCTAssertEqual(chmod(file.path, 0o640), 0)
            XCTAssertThrowsError(try readRedmineCipherKey(file))
            let fifo = file.appendingPathExtension("fifo")
            XCTAssertEqual(mkfifo(fifo.path, 0o600), 0)
            XCTAssertThrowsError(try readRedmineCipherKey(fifo))
            try writeRedminePrivate(Data(repeating: 97, count: 4096), to: file)
            XCTAssertEqual(try readRedmineCipherKey(file).utf8.count, 4096)
            try writeRedminePrivate(Data(repeating: 97, count: 4097), to: file)
            XCTAssertThrowsError(try readRedmineCipherKey(file))
        }
    }

    func testGenerationSQLRejectedBeforeImportOrRestoreCanStartCandidate() throws {
        try withFixture { stack, settings in
            let (context, journal) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let registration = try Data(contentsOf: settings.sites)
            let statements: [(sql: String, kind: String)] = [
                ("CREATE TRIGGER fixture BEFORE INSERT ON sample FOR EACH ROW SET @fixture=1;", "CREATE TRIGGER"),
                ("CREATE PROCEDURE fixture() SELECT 1;", "CREATE PROCEDURE"),
                ("CREATE FUNCTION fixture() RETURNS INT RETURN 1;", "CREATE FUNCTION"),
                ("CREATE EVENT fixture ON SCHEDULE EVERY 1 DAY DO SELECT 1;", "CREATE EVENT"),
                ("CREATE VIEW fixture AS SELECT 1;", "CREATE VIEW"),
                ("CREATE DEFINER=CURRENT_USER VIEW fixture AS SELECT 1;", "DEFINER"),
                ("GRANT;", "GRANT"),
                ("REVOKE;", "REVOKE"),
                ("CREATE USER;", "CREATE USER"),
                ("ALTER USER;", "ALTER USER"),
                ("SET PASSWORD;", "SET PASSWORD"),
                ("SET GLOBAL sql_mode=DEFAULT;", "SET GLOBAL"),
                ("SET @@global.sql_mode=DEFAULT;", "SET GLOBAL"),
                ("USE `other`;", "USE"),
                ("INSERT INTO `other`.`sample` VALUES (1);", "INSERT"),
                ("CREATE DATABASE fixture;", "CREATE DATABASE"),
                ("DROP DATABASE fixture;", "DROP DATABASE"),
                ("LOAD DATA;", "LOAD DATA"),
                ("SELECT 1 INTO OUTFILE;", "SELECT INTO OUTFILE/DUMPFILE"),
                ("SELECT 1 INTO DUMPFILE;", "SELECT INTO OUTFILE/DUMPFILE"),
                ("DELIMITER //", coreText("redmine.import.sql-client-command")),
                (#"\!"#, coreText("redmine.import.sql-client-command")),
                (#"\C"#, coreText("redmine.import.sql-client-command")),
                ("source", coreText("redmine.import.sql-client-command")),
                ("system", coreText("redmine.import.sql-client-command")),
                ("/*!40101 SELECT 1 */;", coreText("redmine.import.sql-comment")),
                ("/*M!100616 SELECT 1 */;", coreText("redmine.import.sql-comment")),
            ]
            for (sql, kind) in statements {
                let (generation, archive) = try generationSQLFixture(store, application: "0.2.0", body: sql)
                let expected = coreText("redmine.import.sql-line", "4", coreText("redmine.import.sql-kind", kind))
                XCTAssertThrowsError(try stack.importRedmineGeneration(from: archive, id: "new_site")) {
                    XCTAssertEqual($0.localizedDescription, expected)
                }
                XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                                                               executable: archive)) {
                    XCTAssertEqual($0.localizedDescription, expected)
                }
                XCTAssertTrue(entryIsMissing(stack.home.appending(path: "redmine/new_site")))
                XCTAssertTrue(entryIsMissing(context.restoreJournal))
                XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty)
            }
            XCTAssertEqual(try context.journal(), journal)
            XCTAssertEqual(try FolderIdentity(context.files.data), journal.dataIdentity)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registration)
        }
    }

    func testGenerationSQLAcceptsSavedDumpProfilesAndRequiresSandboxForReplay() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            try directory(settings.client.deletingLastPathComponent())
            try save("#!/bin/sh\nprintf '  --sandbox-other\\n'\n", to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            let body = """
                DROP TABLE IF EXISTS `sample`;
                CREATE TABLE `sample` (
                  `value` varchar(255) DEFAULT NULL
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
                /*!40000 ALTER TABLE `sample` DISABLE KEYS */;
                INSERT INTO `sample` VALUES ('fixture; SELECT 1'),(NULL),(0xFF);
                /*!40000 ALTER TABLE `sample` ENABLE KEYS */;
                """
            for version in ["0.1.0", "0.2.0", "1.1.0"] {
                let (generation, archive) = try generationSQLFixture(store, application: version, body: body)
                XCTAssertEqual(try stack.importRedmineGeneration(from: archive, id: "new_site", checkOnly: true), "new_site")
                XCTAssertThrowsError(try stack.importRedmineGeneration(from: archive, id: "new_site")) {
                    XCTAssertEqual($0.localizedDescription, coreText("redmine.sql-sandbox-required"))
                }
                XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                                                               executable: archive)) {
                    XCTAssertEqual($0.localizedDescription, coreText("redmine.sql-sandbox-required"))
                }
            }
        }
    }

    func testDumpTableTransactionsWithAndWithoutLocks() throws {
        try withFixture { stack, _ in
            let file = stack.layout.state.appending(path: "transaction.sql")
            let compressed = file.appendingPathExtension("gz")
            let replay = file.appendingPathExtension("replay")
            try save("", to: replay)
            let output = try FileHandle(forWritingTo: replay)
            defer { try? output.close() }
            let tables = ["settings", "attachments", "schema_migrations", "repositories", "auth_sources", "issues"]
            let definitions = tables.map { table in
                """
                CREATE TABLE `\(table)` (
                  `id` int NOT NULL
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
                """
            }.joined(separator: "\n")
            let begin = "SET @OLD_AUTOCOMMIT=@@AUTOCOMMIT, @@AUTOCOMMIT=0;"
            let lock = "LOCK TABLES `issues` WRITE;"
            let disable = "/*!40000 ALTER TABLE `issues` DISABLE KEYS */;"
            let row = "INSERT INTO `issues` VALUES (1);"
            let enable = "/*!40000 ALTER TABLE `issues` ENABLE KEYS */;"
            let unlock = "UNLOCK TABLES;"
            let commit = "COMMIT;"
            let restore = "SET AUTOCOMMIT=@OLD_AUTOCOMMIT;"

            func writeDump(_ statements: [String]) throws {
                try save("""
                    -- MariaDB dump 10.20-11.8.10-MariaDB
                    -- Server version 11.8.10-MariaDB
                    /*!40101 SET NAMES utf8mb4 */;
                    \(definitions)
                    \(statements.joined(separator: "\n"))
                    -- Dump completed on 2026-12-11 22:00:00

                    """, to: file)
                try removeIfPresent(compressed)
                XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", file.path], outputFile: compressed).ok)
            }

            let accepted: [([String], UInt64)] = [
                ([begin, disable, enable, commit, restore], 0),
                ([begin, disable, row, "INSERT INTO `issues` VALUES (2);", enable, commit, restore], 2),
                ([begin, lock, disable, row, enable, unlock, commit, restore], 1),
            ]
            for (statements, count) in accepted {
                try writeDump(statements)
                try output.truncate(atOffset: 0)
                try output.seek(toOffset: 0)
                _ = try RedmineImportSQL.scanGeneration(file, output: output, cancelled: { false })
                let replayed = try String(contentsOf: replay, encoding: .utf8).split(separator: "\n")
                XCTAssertEqual(replayed.suffix(statements.count).map(String.init), statements)
                XCTAssertEqual(try RedmineImportSQL.scan(compressed).counts["issues"], count)
            }

            for (reason, statements) in [
                ("wrong table in lock", [begin, "LOCK TABLES `settings` WRITE;", disable, enable, unlock, commit, restore]),
                ("wrong table in disable", [begin, "/*!40000 ALTER TABLE `settings` DISABLE KEYS */;", row, enable, commit, restore]),
                ("wrong table in insert", [begin, disable, "INSERT INTO `settings` VALUES (1);", enable, commit, restore]),
                ("wrong table in enable", [begin, disable, row, "/*!40000 ALTER TABLE `settings` ENABLE KEYS */;", commit, restore]),
                ("insert before disable", [begin, row, disable, enable, commit, restore]),
                ("commit before enable", [begin, disable, row, commit, enable, restore]),
                ("missing commit", [begin, disable, row, enable, restore]),
                ("missing commit and restore at end of dump", [begin, disable, row, enable]),
                ("unlock without lock", [begin, disable, row, enable, unlock, commit, restore]),
                ("missing unlock after lock", [begin, lock, disable, row, enable, commit, restore]),
                ("session setting during transaction", [begin, disable, "/*!40101 SET NAMES utf8mb4 */;", enable, commit, restore]),
            ] {
                try writeDump(statements)
                XCTAssertThrowsError(try RedmineImportSQL.scanGeneration(file, output: .nullDevice, cancelled: { false }), reason)
                XCTAssertThrowsError(try RedmineImportSQL.scan(compressed), reason)
            }
        }
    }

    func testGenerationCipherPolicyForImportAndRestore() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let key = stack.layout.state.appending(path: "private-fixture")
            try writeRedminePrivate(Data(UUID().uuidString.utf8), to: key)
            let body = """
                CREATE TABLE `users` (
                  `twofa_totp_key` varchar(255)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
                CREATE TABLE `auth_sources` (
                  `account_password` varchar(255)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
                CREATE TABLE `repositories` (
                  `password` varchar(255)
                ) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_unicode_ci;
                """
            let rows = """
                INSERT INTO `users` VALUES (0x6165732D3235362D6362633A41);
                INSERT INTO `auth_sources` VALUES ('aes-256-cbc:placeholder');
                INSERT INTO `repositories` VALUES ('aes-256-cbc:placeholder'),(NULL),('clear');
                """
            let (generation, archive) = try generationSQLFixture(store, application: "0.2.0", body: body + "\n" + rows,
                                                                 needsKey: true)
            XCTAssertThrowsError(try stack.importRedmineGeneration(from: archive, id: "new_site")) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.migration.key-required"))
            }
            XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id, executable: archive)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.migration.key-required"))
            }
            var notices: [String] = []
            XCTAssertEqual(try stack.importRedmineGeneration(from: archive, id: "new_site", withoutCipherKey: true,
                checkOnly: true, warning: { notices.append($0) }), "new_site")
            XCTAssertEqual(notices, [coreText("redmine.cipher-values-lost", "3")])

            let policy = try RedmineGenerationCipher(required: true, encrypted: 3, file: key, withoutKey: false)
            XCTAssertThrowsError(try policy.verify { false }) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.cipher-key-unverified"))
            }
            XCTAssertEqual(try policy.verify { true }, [])
            let without = try RedmineGenerationCipher(required: true, encrypted: 3, file: nil, withoutKey: true)
            XCTAssertEqual(try without.verify { XCTFail("Attempted decryption without a key"); return false },
                           [coreText("redmine.cipher-values-lost", "3")])
            let empty = try RedmineGenerationCipher(required: true, encrypted: 0, file: key, withoutKey: false)
            XCTAssertEqual(try empty.verify { XCTFail("Attempted decryption without ciphertext"); return false },
                           [coreText("redmine.cipher-no-values-to-verify")])
            let emptyWithout = try RedmineGenerationCipher(required: true, encrypted: 0, file: nil, withoutKey: true)
            XCTAssertEqual(try emptyWithout.verify { false }, [coreText("redmine.cipher-no-values-lost")])
            XCTAssertTrue(entryIsMissing(settings.sharedRoot.appending(path: "htdocs/new_site")))
        }
    }

    private func generationSQLFixture(_ store: RedmineGenerationStore, application: String, body: String,
                                      needsKey: Bool = false, release: RedmineDistribution? = nil,
                                      plugins: [String: String] = [:], withDigest: Bool = false) throws -> (RedmineGeneration, URL) {
        let context = store.context
        let generation = RedmineGeneration(context, parent: nil)
        let staging = context.files.root.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(staging) }
        try directory(staging.appending(path: "config"), privateAccess: true)
        let attachments = staging.appending(path: "attachments")
        try directory(attachments, privateAccess: true)
        let sql = staging.appending(path: "source.sql")
        try save("""
            -- MariaDB dump 10.20-11.8.10-MariaDB
            -- Server version 11.8.10-MariaDB
            /*!40101 SET NAMES utf8mb4 */;
            \(body)
            -- Dump completed on 2026-12-11 22:00:00

            """, to: sql)
        XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path],
                              outputFile: staging.appending(path: "db.sql.gz")).ok)
        try RedmineArchive.pack(["."], in: attachments, to: staging.appending(path: "files.tar.gz"))
        try encode(RedmineBackupOptions(production: [:]), to: staging.appending(path: RedmineBackupManifest.configuration))
        let files = try Dictionary(uniqueKeysWithValues: RedmineBackupManifest.members.map { ($0, try RedminePayload(staging.appending(path: $0))) })
        var manifest = RedmineBackupManifest(generation: generation,
            versions: .init(redmine: release?.version ?? RedmineRelease.version, ruby: "4.0.10", mariaDB: "11.8.10", bundler: "4.0.0",
                            application: application),
            charset: "utf8mb4", collation: "utf8mb4_unicode_ci", plugins: plugins, locale: "ja",
            sourceRoot: String(repeating: "a", count: 24), sourceMac: "Fixture", requiresDatabaseCipherKey: needsKey,
            files: files, counts: Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, 0) }),
            distributionSHA256: release?.sha256)
        if withDigest {
            manifest.contentDigest = try manifest.digest(sql: sql, attachments: attachments, paths: [],
                                                        options: .init(production: [:]), cancelled: { false })
        }
        try encode(manifest, to: staging.appending(path: "manifest.json"))
        let folder = store.pending.appending(path: generation.id.uuidString)
        try directory(folder, privateAccess: true)
        let archive = store.archive(folder, generation.id)
        try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: staging, to: archive)
        let receipt = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
        try writeRedminePrivate(JSONEncoder().encode(receipt), to: store.metadata(folder, generation.id))
        return (generation, archive)
    }

    func testBackupArchiveRoundTripAndRejectsCorruption() throws {
        try withFixture { stack, _ in
            let source = stack.layout.root.appending(path: "source")
            let target = stack.layout.root.appending(path: "target")
            try directory(source)
            try directory(target)
            let sample = Data([0, 1, 255, 42])
            try sample.write(to: source.appending(path: "blob"))
            let archive = stack.layout.root.appending(path: "sample.tar.gz")
            try RedmineArchive.pack(["blob"], in: source, to: archive)
            XCTAssertEqual(try RedmineArchive.unpack(archive, into: target, limit: 4096), ["blob"])
            XCTAssertEqual(try Data(contentsOf: target.appending(path: "blob")), sample)
            let bytes = try Data(contentsOf: archive)
            try bytes.prefix(bytes.count - 6).write(to: archive)
            try fs.removeItem(at: target.appending(path: "blob"))
            XCTAssertThrowsError(try RedmineArchive.unpack(archive, into: target, limit: 4096))
            try removeIfPresent(target.appending(path: "blob"))
            try (bytes + Data([0, 1, 2])).write(to: archive)
            XCTAssertThrowsError(try RedmineArchive.unpack(archive, into: target, limit: 4096))
        }
    }

    func testBackupArchiveRejectsUnsafeMembers() throws {
        for name in ["/absolute", "../file", "a/../file", "a//file", "a/./file", "a\\file", "a/b/"] {
            XCTAssertThrowsError(try RedmineArchive.memberPath(name, directory: false), name)
        }
        XCTAssertEqual(try RedmineArchive.memberPath("./2026/添付.bin", directory: false), "2026/添付.bin")
        XCTAssertEqual(try RedmineArchive.memberPath("./2026/", directory: true), "2026")
    }

    func testBackupArchiveRejectsLinksDuplicatesAndExpansionLimit() throws {
        try withFixture { stack, _ in
            let source = stack.layout.root.appending(path: "source")
            try directory(source)
            let file = source.appending(path: "blob")
            try Data(repeating: 37, count: 2048).write(to: file)
            XCTAssertEqual(symlink("blob", source.appending(path: "link").path), 0)
            try fs.linkItem(at: file, to: source.appending(path: "hardlink"))
            for (index, names) in [["link"], ["blob", "hardlink"], ["blob", "blob"], ["blob"]].enumerated() {
                let archive = stack.layout.root.appending(path: "sample-\(index).tar.gz")
                let target = stack.layout.root.appending(path: "target-\(index)")
                try directory(target)
                try RedmineArchive.pack(names, in: source, to: archive)
                XCTAssertThrowsError(try RedmineArchive.unpack(archive, into: target, limit: index == 3 ? 1536 : 8192), "archive case \(index)")
            }
        }
    }

    func testRedmineManifestVerifiesVersionsMembersAndDigests() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack)
            let work = context.files.root.appending(path: "work")
            try directory(work.appending(path: "config"))
            try directory(work.appending(path: "attachments"))
            let sql = work.appending(path: "source.sql")
            try save("SELECT 1;\n-- Dump completed\n", to: sql)
            XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path],
                                  outputFile: work.appending(path: "db.sql.gz")).ok)
            try RedmineArchive.pack(["."], in: work.appending(path: "attachments"), to: work.appending(path: "files.tar.gz"))
            let options = RedmineBackupOptions(production: ["sudo_mode": true])
            try encode(options, to: work.appending(path: RedmineBackupManifest.configuration))
            let files = try Dictionary(uniqueKeysWithValues: RedmineBackupManifest.members.map { name in
                (name, try RedminePayload(work.appending(path: name)))
            })
            let generation = RedmineGeneration(context, parent: nil)
            let counts = Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, UInt64(0)) })
            for (version, shouldPass) in [("7.0.4", true), ("7.1.0", false), ("7.0.4", false)] {
                let manifest = RedmineBackupManifest(generation: generation,
                    versions: .init(redmine: version, ruby: "4.0.10", mariaDB: "11.8.8", bundler: "4.0.2", application: "1.0.0"),
                    charset: "utf8mb4", collation: "utf8mb4_unicode_ci", plugins: [:],
                    locale: "ja", sourceRoot: String(repeating: "a", count: 24), sourceMac: "fixture",
                    requiresDatabaseCipherKey: true, files: files, counts: counts)
                if !shouldPass && version == "7.0.4" {
                    try encode(RedmineBackupOptions(production: [:]), to: work.appending(path: RedmineBackupManifest.configuration))
                }
                try encode(manifest, to: work.appending(path: "manifest.json"))
                let archive = work.appending(path: "\(UUID()).redmine.tar.gz")
                try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: work, to: archive)
                let record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
                let verify = work.appending(path: UUID().uuidString)
                try directory(verify)
                if shouldPass {
                    let result = try RedmineBackupManifest.decodeVerified(record, context: context, archive: archive, work: verify) { false }
                    XCTAssertTrue(result.manifest.requiresDatabaseCipherKey)
                    XCTAssertEqual(result.options.production, options.production)
                    XCTAssertEqual(try Data(contentsOf: result.sql), try Data(contentsOf: sql))
                } else {
                    XCTAssertThrowsError(try RedmineBackupManifest.decodeVerified(record, context: context, archive: archive, work: verify) { false })
                }
            }
        }
    }

    func testExternalGenerationRequiresMatchingNamedReceiptAndProposesUnusedID() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack)
            let generation = RedmineGeneration(context, parent: nil)
            let folder = stack.layout.root.appending(path: "external")
            try directory(folder)
            let archive = folder.appending(path: "\(generation.id).redmine.tar.gz")
            let metadata = folder.appending(path: "\(generation.id).json")
            try Data("fixture".utf8).write(to: archive)
            XCTAssertThrowsError(try ExternalRedmineGeneration(archive))
            let receipt = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
            try encode(receipt, to: metadata)
            for selected in [archive, metadata] {
                let external = try ExternalRedmineGeneration(selected)
                XCTAssertEqual(external.receipt, receipt)
                XCTAssertEqual(external.archive.path, archive.path)
                XCTAssertEqual(try stack.suggestedRedmineImportID(from: selected, generation: true), "tracker_2")
            }
            let other = folder.appending(path: "\(UUID()).json")
            try fs.copyItem(at: metadata, to: other)
            XCTAssertThrowsError(try ExternalRedmineGeneration(other))
            XCTAssertThrowsError(try ExternalRedmineGeneration(folder.appending(path: "complete.lws"))) {
                XCTAssertTrue($0.localizedDescription.contains("1.1.0"))
            }
        }
    }

    func testRedminePendingAndPartialPublicationLeaveLegacyHistoryUntouched() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let first = RedmineGeneration(context, parent: nil)
            let next = RedmineGeneration(context, parent: first.id)
            let branch = RedmineGeneration(context, parent: nil)
            func stage(_ generation: RedmineGeneration) throws -> RedmineGenerationReceipt {
                let staged = store.pending.appending(path: generation.id.uuidString)
                try directory(staged, privateAccess: true)
                let archive = store.archive(staged, generation.id)
                try Data("fixture \(generation.id)".utf8).write(to: archive)
                let receipt = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
                try encode(receipt, to: store.metadata(staged, generation.id))
                return receipt
            }
            let record = try stage(first)
            let offline = settings.sharedRoot.appendingPathExtension("offline")
            try fs.moveItem(at: settings.sharedRoot, to: offline)
            XCTAssertThrowsError(try store.publish(record))
            XCTAssertEqual(try store.localRecords(in: store.pending, pending: true).map(\.generation), [first])
            try fs.moveItem(at: offline, to: settings.sharedRoot)
            let legacySite = Site(id: "legacy", name: "Legacy", path: "legacy", kind: .php, database: "lw_legacy")
            let legacy = GenerationStore(site: legacySite, settings: settings, layout: stack.layout)
            let original = try legacy.scan()
            try store.checkSharedDirectories(create: true)
            let partial = store.archive(store.shared, first.id)
            try save("bad copy", to: partial)
            XCTAssertThrowsError(try store.publish(record))
            XCTAssertTrue(try store.sharedHistory().generations.isEmpty)
            XCTAssertEqual(try store.sharedHistory().issues.count, 1)
            try fs.removeItem(at: partial)
            try fs.copyItem(at: store.archive(store.pending.appending(path: first.id.uuidString), first.id), to: partial)
            func uploads(_ generation: UUID) -> [URL] {
                let upload = store.shared.appending(path: ".\(generation)-\(UUID()).upload")
                return [upload, upload.appendingPathExtension("manifest")]
            }
            let stale = uploads(first.id)
            let fresh = uploads(first.id)
            let unrelated = uploads(next.id)
            for file in stale + fresh + unrelated { try save("fixture", to: file) }
            for file in stale + fresh.prefix(1) + unrelated {
                try fs.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: file.path)
            }
            let confirmed = store.metadata(store.shared, first.id)
            let oldNames = Set((stale + fresh + unrelated).map(\.lastPathComponent))
            for corruptFinal in [false, true] {
                var corrupted = false
                XCTAssertThrowsError(try store.publish(record) {
                    guard !corrupted else { return false }
                    let target = corruptFinal ? confirmed : try? fs.contentsOfDirectory(at: store.shared, includingPropertiesForKeys: nil)
                        .first { $0.lastPathComponent.hasSuffix(".upload.manifest") && !oldNames.contains($0.lastPathComponent) }
                    if let target, !entryIsMissing(target) {
                        corrupted = (try? save("{}", to: target)) != nil
                    }
                    return false
                })
                XCTAssertTrue(corrupted)
                XCTAssertEqual(entryIsMissing(confirmed), !corruptFinal)
                XCTAssertEqual(try store.localRecords(in: store.pending, pending: true).map(\.generation), [first])
                XCTAssertTrue(entryIsMissing(store.metadata(store.receipts, first.id)))
                try removeIfPresent(confirmed)
            }
            try store.publish(record)
            XCTAssertTrue(stale.allSatisfy(entryIsMissing))
            XCTAssertFalse((fresh + unrelated).contains(where: entryIsMissing))
            try store.publish(stage(next))
            try store.publish(stage(branch))
            XCTAssertTrue(try store.localRecords(in: store.pending, pending: true).isEmpty)
            XCTAssertEqual(Set(try store.sharedHistory().heads), [next.id, branch.id])
            XCTAssertEqual(try store.localRecords(in: store.receipts, pending: false).compactMap(\.publishedAt).count, 3)
            XCTAssertTrue(try legacy.scan().records.keys.elementsEqual(original.records.keys))
            XCTAssertEqual(try legacy.scan().unexpectedFiles, original.unexpectedFiles)
        }
    }

    func testSharedHistoryShowsSourceAndDistinguishesPartialCopies() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            let store = RedmineGenerationStore(context: context)
            try store.checkSharedDirectories(create: true)
            let generation = RedmineGeneration(context, parent: nil)
            let archive = store.archive(store.shared, generation.id)
            let metadata = store.metadata(store.shared, generation.id)
            try directory(context.files.data, privateAccess: true)
            try directory(context.attachments, privateAccess: true)
            try save("fixture", to: context.files.data.appending(path: "ibdata1"))
            try save("fixture attachment", to: context.attachments.appending(path: "example.bin"))
            let work = context.files.root.appending(path: "history-test")
            let contents = work.appending(path: "contents")
            try directory(contents, privateAccess: true)
            let configuration = RedmineConfiguration(context: context, journal: journal)
            let (manifest, _) = try RedmineQuitCaptureProbe().capture(config: configuration, generation: generation,
                                                                     contents: contents, work: work, scope: nil)
            try encode(manifest, to: contents.appending(path: "manifest.json"))
            try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: contents, to: archive)
            let bytes = try Data(contentsOf: archive)
            let record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive), sourceMac: "Fixture Mac")
            let identity = generation.id.uuidString

            func history() -> RedmineSharedHistory {
                stack.redmineSharedHistory(id: context.site.id, creationID: context.creationId)
            }
            XCTAssertTrue(history().headGenerations.isEmpty)
            XCTAssertEqual(history().issues, [coreText("redmine.missing-receipt", identity)])
            try encode(record, to: metadata)
            XCTAssertEqual(history().headGenerations.first?.sourceMac, "Fixture Mac")
            XCTAssertEqual(try store.read(store.shared, generation.id).generation, generation)
            try removeIfPresent(archive)
            XCTAssertTrue(history().headGenerations.isEmpty)
            XCTAssertEqual(history().issues, [coreText("redmine.missing-archive", identity)])
            try save("incomplete fixture", to: archive)
            XCTAssertTrue(history().headGenerations.isEmpty)
            XCTAssertEqual(history().issues, [coreText("redmine.archive-size-mismatch", identity)])
            try bytes.write(to: archive)
            try encode(RedmineGenerationReceipt(generation: generation, archive: record.archive), to: metadata)
            XCTAssertEqual(history().headGenerations, [generation])
        }
    }

    func testRedmineRestoreRecoversEveryPhaseAndPartialSwitch() throws {
        let scenarios: [(RedmineRestoreRecord.Phase, Int)] =
            [(.preparing, 0), (.switching, 0), (.switching, 1), (.switching, 2), (.switching, 3),
             (.switching, 4), (.testing, 4), (.committed, 4), (.rolledBack, 0)]
        for (phase, switched) in scenarios {
            try withFixture { stack, _ in
                let (context, initial) = try workspace(stack)
                var journal = initial
                try directory(context.files.run, privateAccess: true)
                for part in RedmineRestoreSwap.Part.generationParts {
                    try directory(part.folder(context), privateAccess: true)
                    try save("original", to: part.folder(context).appending(path: "payload"))
                }
                journal.stage = .complete
                journal.dataIdentity = try FolderIdentity(context.files.data)
                try writeRedmineJournal(journal, context: context)
                let id = UUID()
                let folder = try stack.redmineRestoreFolder(id, createParent: true)
                let staged = try stack.redmineRestoreCandidate(context, folder: folder)
                for part in RedmineRestoreSwap.Part.generationParts {
                    try directory(part.folder(staged), privateAccess: true)
                    try save("candidate", to: part.folder(staged).appending(path: "payload"))
                }
                var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(folder), original: journal, running: false)
                tx.phase = phase
                if phase != .preparing {
                    tx.swaps = try RedmineRestoreSwap.Part.generationParts.map { try RedmineRestoreSwap($0, active: context, staged: staged) }
                }
                try writeRedmineRestore(tx, context: context)
                if phase == .switching || phase == .testing {
                    XCTAssertThrowsError(try requireNoRedmineRestore(context, forSupervisor: true))
                } else {
                    XCTAssertNoThrow(try requireNoRedmineRestore(context, forSupervisor: true))
                }
                for swap in tx.swaps.prefix(switched) { try swap.apply(active: context, staged: staged, forward: true) }
                if phase == .testing || phase == .committed {
                    var updated = journal
                    updated.dataIdentity = try FolderIdentity(context.files.data)
                    try writeRedmineJournal(updated, context: context)
                }
                if phase == .rolledBack { try fs.removeItem(at: folder) }
                try stack.recoverRedmineRestoreLocked(context, executable: nil)
                try stack.recoverRedmineRestoreLocked(context, executable: nil)
                XCTAssertTrue(entryIsMissing(context.restoreJournal))
                for part in RedmineRestoreSwap.Part.generationParts {
                    let payload = part.folder(context).appending(path: "payload")
                    XCTAssertEqual(try String(contentsOf: payload, encoding: .utf8), phase == .committed ? "candidate" : "original")
                    if phase == .committed {
                        XCTAssertEqual(try String(contentsOf: part.folder(staged).appending(path: "payload"), encoding: .utf8), "original")
                    }
                }
                XCTAssertEqual(try context.journal().dataIdentity, try FolderIdentity(context.files.data))
            }
        }
    }

    func testRailsTemplatesKeepERBDelimitersInEnvironmentValues() throws {
        try withFixture { stack, settings in
            let (original, journal) = try workspace(stack)
            let root = URL(fileURLWithPath: "/private/tmp").appending(path: "lws-\(UUID())")
            try fs.createDirectory(at: root, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            defer { try? removeIfPresent(root) }
            let home = root.appending(path: "a<%= 1 %>")
            let context = try RedmineContext(settings: settings, site: original.site, home: home)
            let config = RedmineConfiguration(context: context, journal: journal)
            XCTAssertTrue(context.databaseSocket.path.contains("<%= 1 %>"))
            try directory(context.app.appending(path: "config/initializers"), privateAccess: true)
            try directory(context.secrets, privateAccess: true)
            try writeRedminePrivate(Data("fixture-password".utf8), to: context.secrets.appending(path: "app"))
            try config.configureApplication()
            for name in ["database.yml", "configuration.yml", "initializers/secret_token.rb"] {
                let file = context.app.appending(path: "config/\(name)")
                XCTAssertFalse(try String(contentsOf: file, encoding: .utf8).contains(home.path))
            }
            XCTAssertEqual(config.environment["LOCALREDMINE_REDMINE_ATTACHMENTS"], context.attachments.path)
            XCTAssertEqual(config.environment["LOCALREDMINE_REDMINE_DB_SECRET"], context.secrets.appending(path: "app").path)
            let result = command(URL(fileURLWithPath: "/usr/bin/ruby"), ["-rerb", "-ryaml", "-rjson", "-e", """
                values = ARGV.map { |file| YAML.safe_load(ERB.new(File.read(file)).result).fetch('production') }
                puts JSON.generate([values[0]['socket'], values[0]['password'], values[1]['attachments_storage_path']])
                """, "config/database.yml", "config/configuration.yml"], environment: config.environment,
                workingDirectory: context.app)
            XCTAssertTrue(result.ok, result.text)
            let restored = try JSONDecoder().decode([String].self, from: Data(result.text.utf8))
            XCTAssertEqual(restored, [context.databaseSocket.path, "fixture-password", context.attachments.path])
        }
    }

    func testPrivateWriteRejectsSymlinkedOrWritableParents() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack)
            let target = context.files.root.appending(path: "other")
            try directory(target, privateAccess: true)
            for link in [context.secrets, context.files.config] {
                try fs.createSymbolicLink(at: link, withDestinationURL: target)
                XCTAssertThrowsError(try writeRedminePrivate(Data("fixture".utf8), to: link.appending(path: "example")))
                XCTAssertTrue(try fs.contentsOfDirectory(atPath: target.path).isEmpty)
            }
            let unsafe = target.appending(path: "writable")
            try directory(unsafe)
            XCTAssertEqual(chmod(unsafe.path, 0o770), 0)
            XCTAssertThrowsError(try writeRedminePrivate(Data("fixture".utf8), to: unsafe.appending(path: "example")))
            let nested = target.appending(path: "nested")
            try directory(nested, privateAccess: true)
            let throughLink = context.files.config.appending(path: "nested/example")
            XCTAssertThrowsError(try writeRedminePrivate(Data("fixture".utf8), to: throughLink))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: nested.path).isEmpty)
        }
    }

    func testStopAndAgentUnregisterWithoutSharedRoot() throws {
        try withFixture { stack, settings in
            let (context, journal) = try workspace(stack, installed: true)
            try writeRedmineJournal(journal, context: context)
            try Self.makeStoppedDatabaseEvidence(context, journal: journal)
            try save("stale", to: context.files.pid("apache"))
            let agents = context.files.root.appending(path: "agents")
            try directory(agents, privateAccess: true)
            let plist = try stack.redminePlist(context, executable: URL(fileURLWithPath: "/usr/bin/true"), mode: .agent)
            let agent = agents.appending(path: context.agentFile.lastPathComponent)
            try writeRedminePrivate(plist, to: agent)
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            let process = try XCTUnwrap(identity(supervisor.processIdentifier))
            try encode(ServiceRecord(process: process, transition: nil, error: nil),
                       to: context.files.record(RedmineSupervisorMode.direct.record))
            try fs.moveItem(at: settings.sharedRoot, to: settings.sharedRoot.appendingPathExtension("offline"))
            XCTAssertThrowsError(try stack.redmineContext("tracker"))
            XCTAssertThrowsError(try stack.stopRedmine(id: "tracker")) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("redmine.process-ownership-unverified", "apache")), $0.localizedDescription)
            }
            XCTAssertTrue(fs.fileExists(atPath: context.files.pid("apache").path))
            try removeIfPresent(context.files.pid("apache"))
            XCTAssertEqual(try stack.stopRedmine(id: "tracker").scope, "stopped")
            XCTAssertEqual(checkRecordedProcess(process), .stopped)
            try stack.unregisterRedmineAgent(id: "tracker", agentDirectory: agents)
            XCTAssertTrue(entryIsMissing(agent))
            XCTAssertThrowsError(try stack.stopRedmine(id: "../tracker"))
        }
    }

    func testDirectSupervisorReportsExecFailureExitAndSignalAndAllowsAnotherAttempt() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            try Self.makeStoppedDatabaseEvidence(context, journal: journal)
            try directory(context.files.logs, privateAccess: true)
            try writeRedmineJournal(journal, context: context)
            let launchd = fixtureLaunchd(context)
            let killed = try fixtureExecutable(context, source: "#include <signal.h>\nint main(void) { raise(SIGKILL); }")
            let attempts = [
                (context.files.root.appending(path: "missing"), "redmine.supervisor-exit-code", "127"),
                (URL(fileURLWithPath: "/usr/bin/true"), "redmine.supervisor-exit-code", "0"),
                (killed, "redmine.supervisor-exit-signal", String(SIGKILL)),
            ]
            for (executable, key, value) in attempts {
                try removeIfPresent(context.startupFailureFile)
                XCTAssertThrowsError(try stack.launchRedmineAndWait(context, journal: journal, executable: executable,
                                                                   launchd: launchd)) {
                    XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage(key, value))
                }
                XCTAssertTrue(try stack.supervisorProcesses(context).isEmpty)
                XCTAssertTrue(entryIsMissing(context.files.record(RedmineSupervisorMode.direct.record)))
                let runtime = try stack.redmineRuntimeForDashboard(id: context.site.id)
                XCTAssertFalse(runtime.hasLiveProcesses)
                XCTAssertFalse(runtime.responding)
                XCTAssertEqual(runtime.startupFailure, coreText(key, value))
            }
        }
    }

    func testDirectSupervisorKeepsFirstFailureWhenCleanupFails() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            try directory(context.files.run, privateAccess: true)
            try directory(context.files.logs, privateAccess: true)
            try writeRedmineJournal(journal, context: context)
            let launchd = fixtureLaunchd(context, inspectionFailure: "synthetic launchd inspection failure")
            let start = coreText("redmine.supervisor-exit-code", "127")
            XCTAssertThrowsError(try stack.launchRedmineAndWait(context, journal: journal,
                                                               executable: context.files.root.appending(path: "missing"),
                                                               launchd: launchd)) {
                XCTAssertTrue($0.localizedDescription.hasPrefix(start))
                XCTAssertTrue($0.localizedDescription.contains("synthetic launchd inspection failure"))
            }
            // The failed cleanup leaves the record. The child is already reaped.
            let path = context.files.record(RedmineSupervisorMode.direct.record)
            let record = try decode(ServiceRecord.self, from: path)
            let process = try XCTUnwrap(record.process)
            XCTAssertEqual(kill(process.pid, 0), -1)
            XCTAssertEqual(errno, ESRCH)
            XCTAssertFalse(try stack.redmineRuntimeForDashboard(id: context.site.id).hasLiveProcesses)
            XCTAssertEqual(try decode(ServiceRecord.self, from: path).process, process)
        }
    }

    func testSupervisorChecksOldExecutableSiteAndUnreadableIdentity() throws {
        try withFixture(markProduct: true) { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let second = try workspace(stack, id: "helpdesk", installed: true).0
            try directory(second.files.run, privateAccess: true)
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            let process = try XCTUnwrap(identity(supervisor.processIdentifier))
            let direct = RedmineSupervisorMode.direct
            let record = context.files.record(direct.record)
            let secondRecord = second.files.record(direct.record)
            try encode(ServiceRecord(process: process, transition: .starting, error: nil), to: record)
            try encode(ServiceRecord(process: process, transition: .starting, error: nil), to: secondRecord)
            XCTAssertEqual(try stack.supervisorProcesses(context), [process])
            XCTAssertTrue(try stack.redmineRuntimeForDashboard(id: context.site.id).hasLiveProcesses)
            let alreadyRunning = StoredMessage.text("failure from the existing supervisor")
            try writeRedminePrivate(JSONEncoder().encode(alreadyRunning), to: context.startupFailureFile)
            let newExecutable = context.files.root.appending(path: "new-build/localredmine")
            XCTAssertThrowsError(try stack.startRedmineLocked(context, executable: newExecutable)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, alreadyRunning)
            }
            XCTAssertEqual(try stack.supervisorProcesses(context), [process])
            XCTAssertEqual(try context.journal().ports, journal.ports)

            let unverified = coreText("redmine.supervisor-ownership-unverified", direct.record)
            let generic = unverified + " " + coreText("redmine.supervisor-recovery")
            XCTAssertThrowsError(try stack.startRedmineLocked(second, executable: newExecutable)) {
                XCTAssertEqual($0.localizedDescription, generic)
            }
            XCTAssertThrowsError(try stack.stopRedmine(second, launchd: fixtureLaunchd(second))) {
                XCTAssertEqual($0.localizedDescription, generic)
            }
            XCTAssertThrowsError(try stack.redmineRuntimeForDashboard(id: second.site.id)) {
                XCTAssertEqual($0.localizedDescription, generic)
            }
            XCTAssertTrue(supervisor.isRunning)
            XCTAssertFalse(entryIsMissing(secondRecord))

            let original = URL(fileURLWithPath: process.executable).deletingLastPathComponent()
            let moved = original.deletingLastPathComponent().appending(path: "moved-build")
            try fs.moveItem(at: original, to: moved)
            let currentPath = moved.appending(path: "localredmine").path
            try directory(original, privateAccess: true)
            try fs.copyItem(at: URL(fileURLWithPath: currentPath), to: URL(fileURLWithPath: process.executable))
            let movedMessage = unverified + " " + coreText("redmine.supervisor-moved", currentPath)
            XCTAssertEqual(changedSupervisorPath(process, home: context.home, site: context.site.id, mode: direct.rawValue),
                           currentPath)
            XCTAssertNil(changedSupervisorPath(process, home: second.files.root, site: context.site.id, mode: direct.rawValue))
            XCTAssertNil(changedSupervisorPath(process, home: context.home, site: second.site.id, mode: direct.rawValue))
            XCTAssertNil(changedSupervisorPath(process, home: context.home, site: context.site.id, mode: "daemon"))
            let reused = ProcessIdentity(pid: process.pid, start: process.start - 1, executable: process.executable)
            XCTAssertNil(changedSupervisorPath(reused, home: context.home, site: context.site.id, mode: direct.rawValue))
            XCTAssertEqual(checkRecordedSupervisor(reused, home: context.home, site: context.site.id, mode: direct.rawValue),
                           .stopped)
            let child = try XCTUnwrap(identity(getpid()))
            let lockfile = context.app.appending(path: "Gemfile.lock")
            try save("GEM\n  specs:\n    puma (8.1.4)\n", to: lockfile)
            try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: lockfile.path)
            for service in RedmineService.allCases {
                let childRecord = ServiceRecord(process: child, transition: nil, error: nil,
                    dataDirectory: service == .mariadb ? journal.dataIdentity : nil)
                try encode(childRecord, to: context.files.record(service.rawValue))
                try save(String(child.pid), to: context.files.pid(service.rawValue))
            }
            let dashboardError: any Error
            do {
                _ = try stack.redmineRuntimeForDashboard(id: context.site.id)
                return XCTFail("Expected the moved supervisor to remain unverified")
            } catch {
                dashboardError = error
            }
            XCTAssertEqual(dashboardError.localizedDescription, movedMessage)
            let components = try XCTUnwrap(stack.redmineComponentsForDashboard(id: context.site.id, after: dashboardError))
            XCTAssertEqual(components.puma.state, .running)
            XCTAssertEqual(components.puma.version, .init("8.1.4", source: .inUse))
            XCTAssertEqual(components.apache.state, .running)
            XCTAssertEqual(components.mariaDB.state, .running)
            XCTAssertTrue(entryIsMissing(context.supervisorLock))

            try save("1", to: context.files.pid("apache"))
            let mixed = try XCTUnwrap(stack.redmineComponentsForDashboard(id: context.site.id, after: dashboardError))
            XCTAssertEqual(mixed.apache.state, .unverified)
            XCTAssertEqual(mixed.puma.state, .running)
            XCTAssertEqual(mixed.mariaDB.state, .running)
            try save("synthetic recovery marker", to: context.restoreJournal)
            let recovering = try XCTUnwrap(stack.redmineComponentsForDashboard(id: context.site.id, after: dashboardError))
            XCTAssertEqual(recovering.puma.state, .unverified)
            XCTAssertEqual(recovering.mariaDB.state, .unverified)
            try removeIfPresent(context.restoreJournal)
            XCTAssertNil(try stack.redmineComponentsForDashboard(id: context.site.id, after: CreationMismatch()))

            XCTAssertThrowsError(try stack.startRedmineLocked(context, executable: newExecutable)) {
                XCTAssertEqual($0.localizedDescription, movedMessage)
            }
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context))) {
                XCTAssertEqual($0.localizedDescription, movedMessage)
            }
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
            for action in ["status", "stop"] {
                let result = command(cli, ["--home", stack.home.path, "redmine", action, "--site", context.site.id])
                XCTAssertFalse(result.ok, "redmine \(action) exited with \(result.code)")
                XCTAssertTrue(result.text.contains(currentPath), "redmine \(action): \(result.text)")
            }
            XCTAssertTrue(supervisor.isRunning)
            XCTAssertFalse(entryIsMissing(record))
            for service in RedmineService.allCases {
                try removeIfPresent(context.files.record(service.rawValue))
                try removeIfPresent(context.files.pid(service.rawValue))
            }
            try removeIfPresent(original)
            try fs.moveItem(at: moved, to: original)
            XCTAssertEqual(try stack.supervisorProcesses(context), [process])

            stopFixtureSupervisor(supervisor)
            try encode(ServiceRecord(process: process, transition: .starting, error: nil), to: record)
            XCTAssertFalse(try stack.redmineRuntimeForDashboard(id: context.site.id).hasLiveProcesses)
            XCTAssertEqual(try decode(ServiceRecord.self, from: record).process, process)
        }
    }

    func testSupervisorAcceptsMatchingZombieBeforeItCanBeReaped() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack)
            try directory(context.files.run, privateAccess: true)
            try directory(context.files.logs, privateAccess: true)
            let mode = RedmineSupervisorMode.direct
            let process = try spawn(mode.record, executable: URL(fileURLWithPath: "/usr/bin/true"), arguments: [],
                                    layout: context.files, environment: commandEnvironment)
            defer { _ = waitpid(process.pid, nil, 0) }
            var info = siginfo_t()
            XCTAssertEqual(waitid(P_PID, id_t(process.pid), &info, WEXITED | WNOWAIT), 0)
            XCTAssertEqual(serviceProcessState(process), .stopped)
            let live = try XCTUnwrap(identity(getpid()))
            let unreadable = ProcessIdentity(pid: live.pid, start: live.start, executable: "/fixture/different")
            XCTAssertEqual(serviceProcessState(unreadable), .unknown)
            XCTAssertEqual(checkRecordedSupervisor(process, home: context.home, site: context.site.id,
                                                   mode: mode.rawValue), .stopped)
            XCTAssertTrue(try stack.supervisorProcesses(context).isEmpty)
            let unverified = ProcessIdentity(pid: process.pid, start: process.start + 1, executable: process.executable)
            XCTAssertEqual(checkRecordedSupervisor(unverified, home: context.home, site: context.site.id,
                                                   mode: mode.rawValue), .unknown)
            XCTAssertEqual(waitpid(process.pid, nil, WNOHANG), process.pid)
            XCTAssertEqual(checkRecordedProcess(process), .stopped)
            XCTAssertNil(try redmineOwnedProcess(mode.record, files: context.files))
            XCTAssertTrue(try stack.supervisorProcesses(context).isEmpty)
        }
    }

    func testLegacyCreateAndAddRejectRedmineIDBeforeSiteWork() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "tracker", kind: .redmine)
            let before = try Data(contentsOf: settings.sites)
            let issue = LocalWebError(StoredMessage("siteRegistry.duplicate-site-id", "tracker")).localizedDescription
            for kind in [SiteKind.staticSite, .php, .wordpress] {
                XCTAssertThrowsError(try stack.createSite(id: "tracker", kind: kind, database: kind != .staticSite)) {
                    XCTAssertEqual($0.localizedDescription, issue)
                }
                XCTAssertThrowsError(try stack.addSite(id: "tracker", path: "different", kind: kind, php: nil, database: false)) {
                    XCTAssertEqual($0.localizedDescription, issue)
                }
            }
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: settings.htdocs.path).isEmpty)
            XCTAssertEqual(try Data(contentsOf: settings.sites), before)
            try stack.createSite(id: "legacy", path: "tracker", kind: .staticSite)
        }
    }

    func testLocaleCanBeCorrectedBeforeDatabaseInitialization() throws {
        try withFixture { stack, _ in
            let (context, original) = try workspace(stack)
            var journal = original
            try journal.selectLocale("zz", beforeDatabaseAt: context.files.data)
            try writeRedmineJournal(journal, context: context)
            journal = try context.journal()
            XCTAssertThrowsError(try journal.selectLocale("../en", beforeDatabaseAt: context.files.data))
            try journal.selectLocale("en", beforeDatabaseAt: context.files.data)
            XCTAssertEqual(journal.locale, "en")
            journal.stage = .gems
            try directory(context.files.data, privateAccess: true)
            XCTAssertThrowsError(try journal.selectLocale("ja", beforeDatabaseAt: context.files.data))
            journal.stage = .dataDirectory
            try fs.removeItem(at: context.files.data)
            XCTAssertThrowsError(try journal.selectLocale("ja", beforeDatabaseAt: context.files.data))
        }
    }

    func testDatabaseProvisioningResumesBetweenSchemaAndOwnershipRecord() throws {
        try withFixture { stack, _ in
            let (context, original) = try workspace(stack)
            var journal = original
            journal.stage = .dataDirectory
            try directory(context.files.data, privateAccess: true)
            journal.dataIdentity = try FolderIdentity(context.files.data)
            var schemaExists = false
            var empty = true
            var markerWritten = false
            var interrupted = true
            func query(_ sql: String) -> CommandResult {
                if sql.contains("information_schema.SCHEMATA") {
                    return CommandResult(code: 0, text: schemaExists ? "1" : "0")
                }
                if sql.hasPrefix("CREATE DATABASE") {
                    XCTAssertTrue((try? context.journal().databaseCreationPending) == true)
                    schemaExists = true
                } else if sql.hasPrefix("CREATE TABLE") {
                    if interrupted { return CommandResult(code: 1, text: "") }
                    markerWritten = true
                } else if sql.contains("information_schema.TABLES") {
                    return CommandResult(code: 0, text: empty ? "0" : "1")
                } else if sql.hasPrefix("SELECT token") {
                    return CommandResult(code: markerWritten ? 0 : 1, text: markerWritten ? journal.token : "")
                } else {
                    XCTFail("Unexpected SQL operation")
                }
                return CommandResult(code: 0, text: "")
            }
            func provision(_ candidate: RedmineJournal) throws {
                try provisionRedmineSchema(candidate, query: query) {
                    var pending = candidate
                    pending.databaseCreationPending = true
                    try writeRedmineJournal(pending, context: context)
                }
            }
            XCTAssertThrowsError(try provision(journal))
            XCTAssertTrue(schemaExists)
            XCTAssertFalse(markerWritten)
            XCTAssertThrowsError(try provision(journal))
            let pending = try context.journal()
            empty = false
            interrupted = false
            XCTAssertThrowsError(try provision(pending))
            XCTAssertFalse(markerWritten)
            empty = true
            try provision(pending)
            XCTAssertTrue(markerWritten)
        }
    }

    func testLANRequiresConfirmedInitialAdminPasswordChange() {
        for result in [CommandResult(code: 1, text: "1"), CommandResult(code: 0, text: ""),
                       CommandResult(code: 0, text: "1\n1\n")] {
            XCTAssertEqual(redmineAdminPasswordIssue(schema: "lw_tracker") { _ in result }, .queryFailed)
        }
        XCTAssertEqual(redmineAdminPasswordIssue(schema: "lw_tracker") { _ in .init(code: 0, text: "0") }, .initialPassword)
        XCTAssertNil(redmineAdminPasswordIssue(schema: "lw_tracker") { sql in
            XCTAssertTrue(sql.contains("must_change_passwd = 0"))
            XCTAssertTrue(sql.contains("SHA1(CONCAT(COALESCE(salt, ''), SHA1('admin')))"))
            return CommandResult(code: 0, text: "1\n")
        })
    }

    func testPasswordIssuesKeepOnlyLoopbackInRuntimeAndApacheConfiguration() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            var saved = RedmineLANSettings()
            saved.enabled = true
            saved.mode = .manual
            saved.manual = try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: ["127.0.0.1/32"])
            let requested = try resolveRedmineLAN(saved)
            for issue in [RedmineLANPasswordIssue.initialPassword, .queryFailed] {
                let effective = try requested.validatedForWebStart(ownsSchema: { true }, imported: { false }, passwordIssue: { issue })
                XCTAssertEqual(effective.settings, saved)
                XCTAssertNil(effective.binding)
                XCTAssertNil(effective.url)
                XCTAssertFalse(issue.reason.isEmpty)
                let config = RedmineConfiguration(context: context, journal: journal, lanBinding: effective.binding)
                let apache = try config.apache()
                XCTAssertTrue(apache.contains("Listen 127.0.0.1:\(journal.ports.web)"))
                XCTAssertFalse(apache.contains("Listen 127.0.0.1:58474"))
                XCTAssertFalse(apache.contains("Require ip 127.0.0.1/32"))
                let data = try JSONEncoder().encode(effective)
                XCTAssertEqual(try JSONDecoder().decode(RedmineLANConfiguration.self, from: data).passwordIssue, issue)
            }
            let permitted = try requested.validatedForWebStart(ownsSchema: { true }, imported: { false }, passwordIssue: { nil })
            XCTAssertEqual(permitted.url, requested.url)
            XCTAssertTrue(try RedmineConfiguration(context: context, journal: journal, lanBinding: permitted.binding)
                .apache().contains("Listen 127.0.0.1:58474"))
        }
    }

    func testWebRestartCandidateCanRestoreLANAfterPasswordCheckRecovers() throws {
        var settings = RedmineLANSettings()
        settings.enabled = true
        settings.mode = .manual
        let binding = try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: ["127.0.0.1/32"])
        settings.manual = binding
        let candidate = try resolveRedmineLAN(settings)
        let first = try candidate.validatedForWebStart(ownsSchema: { true }, imported: { false }, passwordIssue: { .queryFailed })
        XCTAssertNil(first.binding)
        XCTAssertEqual(first.passwordIssue, .queryFailed)
        let restarted = try candidate.validatedForWebStart(ownsSchema: { true }, imported: { false }, passwordIssue: { nil })
        XCTAssertEqual(restarted.binding, binding)
        XCTAssertNil(restarted.passwordIssue)
    }

    func testImportedLANStillRequiresSchemaOwnershipBeforeSkippingPasswordCheck() throws {
        var settings = RedmineLANSettings()
        settings.enabled = true
        settings.mode = .manual
        let binding = try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: ["127.0.0.1/32"])
        settings.manual = binding
        let candidate = try resolveRedmineLAN(settings)
        var ownsSchema = true
        func validate() throws -> RedmineLANConfiguration {
            try candidate.validatedForWebStart(ownsSchema: { ownsSchema }, imported: {
                XCTAssertTrue(ownsSchema, "Import can only bypass the password check after schema verification")
                return true
            }, passwordIssue: {
                XCTFail("Imported sites use their existing administrator password")
                return .queryFailed
            })
        }
        XCTAssertEqual(try validate().binding, binding)
        ownsSchema = false
        XCTAssertThrowsError(try validate()) { XCTAssertTrue($0 is CreationMismatch) }
    }
    func testLegacyRowsAndRedmineRegistrationShareARegistry() throws {
        try withFixture { stack, settings in
            let legacy = Data(#"[{"id":"old","name":"PHP","kind":"php","path":"tracker","php":"8.5","future":[1]},{"id":"wp","name":"WP","kind":"wordpress","path":"wp","php":"8.5","database":"lw_wp"}]"#.utf8)
            try legacy.write(to: settings.sites)
            let previous = try SiteRegistry(settings)
            try stack.createSite(id: "tracker", kind: .redmine, name: "Redmine")
            let result = try SiteRegistry(settings)
            XCTAssertEqual(result.sites.map(\.kind), [.php, .wordpress, .redmine])
            for index in [0, 1] {
                XCTAssertEqual(try result.registration(at: index), try previous.registration(at: index))
            }
            XCTAssertEqual(result.sites[2].database, "lw_tracker")
            XCTAssertNotNil(result.sites[2].creationId)
            XCTAssertEqual(result.sites[2].redmine, RedmineRegistration())
            XCTAssertEqual(try stack.readSites(settings).map(\.id), ["old", "wp"])
            XCTAssertThrowsError(try stack.createSite(id: "tracker", kind: .redmine))
        }
    }

    func testRedmineDoesNotResolveCreateOrDeleteHtdocs() throws {
        try withFixture { stack, settings in
            let target = settings.sharedRoot.appending(path: "unpublished")
            try directory(target)
            let file = target.appending(path: "tracker")
            try save("existing", to: file)
            try fs.removeItem(at: settings.htdocs)
            try fs.createSymbolicLink(at: settings.htdocs, withDestinationURL: target)
            try stack.createSite(id: "tracker", kind: .redmine)
            let context = try stack.redmineContext("tracker")
            XCTAssertEqual(context.database, "lw_tracker")
            XCTAssertTrue(entryIsMissing(context.files.root))
            XCTAssertThrowsError(try stack.deleteSite(id: "tracker", deleteFolder: true))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "existing")
            XCTAssertTrue(Publication([context.site], settings: settings, available: []).sites.isEmpty)
        }
    }

    func testInputValidationAndSocketLength() throws {
        XCTAssertNoThrow(try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: ["127.0.0.1/32", "192.168.0.0/16"]))
        let ipv6 = try RedmineLAN(address: "::1", port: 58474, allowed: ["::1/128", "fd00::/8"])
        XCTAssertTrue(matches("[::1]", "^\(ipv6.hostPattern)$"))
        XCTAssertFalse(matches("::1", "^\(ipv6.hostPattern)$"))
        for address in ["0.0.0.0", "::", "0:0:0:0:0:0:0:0", "localhost", "127.001.0.1", "127.0.0.1\nListen 80", "fe80::1%en0"] {
            XCTAssertThrowsError(try RedmineLAN(address: address, port: 58474, allowed: ["127.0.0.1"]))
        }
        for network in ["", "127.0.0.1/", "127.0.0.1/33", "127.0.0.1/+8", "127.0.0.1/08", "::1/129",
                        "192.168.0.1 10.0.0.0/8", "127.0.0.1\nRequire all granted", "127.0.0.1/8/8"] {
            XCTAssertThrowsError(try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: [network]))
        }
        for port: UInt16 in [0, 1023, 8080, 18080] {
            XCTAssertThrowsError(try RedmineLAN(address: "127.0.0.1", port: port, allowed: ["127.0.0.1"]))
        }
        XCTAssertThrowsError(try validateRedminePorts([50001, 50001]))
        XCTAssertThrowsError(try validateRedminePorts([50001], excluding: [50001]))
        XCTAssertTrue(RedmineContext.fitsSocketPath(URL(fileURLWithPath: "/" + String(repeating: "あ", count: 34))))
        XCTAssertFalse(RedmineContext.fitsSocketPath(URL(fileURLWithPath: "/" + String(repeating: "あ", count: 35))))
        try withFixture { stack, settings in
            try stack.createSite(id: "tracker", kind: .redmine)
            let site = try stack.redmineContext("tracker").site
            let home = URL(fileURLWithPath: "/" + String(repeating: "あ", count: 80))
            let context = try RedmineContext(settings: settings, site: site, home: home)
            XCTAssertTrue(context.socketDirectory.path.hasPrefix("/private/tmp/lrs-r-\(geteuid())-"))
            XCTAssertTrue(RedmineContext.fitsSocketPath(context.databaseSocket))
        }
    }

    func testLockfileChecksumsAreDisabledOnlyForBundleInstall() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            let config = RedmineConfiguration(context: context, journal: journal)
            let key = "BUNDLE_LOCKFILE_CHECKSUMS"
            XCTAssertNil(config.environment[key])
            var installEnvironment = config.bundleInstallEnvironment
            XCTAssertEqual(installEnvironment.removeValue(forKey: key), "false")
            XCTAssertEqual(installEnvironment, config.environment)
        }
    }

    func testLaunchdPreflightRetriesWithFreshSettingsAndNetwork() throws {
        for mode in [RedmineSupervisorMode.agent, .daemon] {
            let termination = RedmineTermination(handleSignals: false)
            var settings = RedmineLANSettings()
            settings.enabled = true
            settings.interface = "en99"
            settings.automaticPort = 39200
            var network = RedmineLANNetwork(interfaces: [], primaryInterface: nil)
            var loads = 0
            var failures = 0
            var waits: [TimeInterval] = []

            let prepared = try retryRedminePreflight(mode: mode, termination: termination, wait: { delay in
                XCTAssertEqual(failures, 1)
                waits.append(delay)
                settings.interface = "en0"
                network = RedmineLANNetwork(interfaces: [lanInterface(mask: 0xffffff00)], primaryInterface: nil)
            }, load: {
                loads += 1
                return settings
            }, preflight: { saved in
                try resolveRedmineLAN(saved, network: { network })
            }, recordFailure: { error in
                XCTAssertTrue(error.localizedDescription.contains("en99"))
                failures += 1
            })
            XCTAssertEqual(prepared?.0.interface, "en0")
            XCTAssertEqual(prepared?.1.binding?.port, 39200)
            XCTAssertEqual(loads, 2)
            XCTAssertEqual(failures, 1)
            XCTAssertEqual(waits, [30])
        }
    }

    func testPreflightRetryExcludesDirectAndFailuresOutsidePreflight() throws {
        struct ExpectedFailure: Error {}
        let termination = RedmineTermination(handleSignals: false)
        let noWait: (TimeInterval) -> Void = { _ in XCTFail("Unexpected retry") }
        let noRecord: (Error) throws -> Void = { _ in XCTFail("Unexpected preflight failure record") }
        let fail: (Int) throws -> Int = { _ in throw ExpectedFailure() }

        XCTAssertThrowsError(try retryRedminePreflight(
            mode: .direct, termination: termination, wait: noWait,
            load: { 1 }, preflight: fail, recordFailure: noRecord
        )) { XCTAssertTrue($0 is ExpectedFailure) }
        XCTAssertThrowsError(try retryRedminePreflight(
            mode: .agent, termination: termination, wait: noWait,
            load: { throw ExpectedFailure() }, preflight: fail, recordFailure: noRecord
        )) { XCTAssertTrue($0 is ExpectedFailure) }

        // Child startup runs only after this helper has returned successfully.
        let prepared = try retryRedminePreflight(
            mode: .daemon, termination: termination, wait: noWait,
            load: { 1 }, preflight: { $0 }, recordFailure: noRecord
        )
        XCTAssertEqual(prepared?.1, 1)
    }

    func testTerminationInterruptsThePreflightRetryWait() {
        struct ExpectedFailure: Error {}
        let termination = RedmineTermination(handleSignals: false)
        let waiting = expectation(description: "Entered the retry wait")
        let finished = expectation(description: "Exited after termination")
        DispatchQueue.global().async {
            defer { finished.fulfill() }
            var attempts = 0
            let fail: (Int) throws -> Int = { _ in
                attempts += 1
                throw ExpectedFailure()
            }
            do {
                let prepared = try retryRedminePreflight(mode: .agent, termination: termination, wait: { delay in
                    waiting.fulfill()
                    termination.wait(upTo: delay)
                }, load: { 1 }, preflight: fail, recordFailure: { _ in })
                XCTAssertNil(prepared)
                XCTAssertEqual(attempts, 1)
            } catch {
                XCTFail("Unexpected failure: \(error)")
            }
        }
        wait(for: [waiting], timeout: 2)
        termination.request()
        termination.request()
        wait(for: [finished], timeout: 2)
    }

    func testLANIPv4CIDRsAndMaskRejections() throws {
        for (prefix, cidr) in [(16, "192.168.0.0/16"), (20, "192.168.16.0/20"), (22, "192.168.20.0/22"),
                               (24, "192.168.23.0/24"), (25, "192.168.23.128/25"), (30, "192.168.23.128/30")] {
            let network = RedmineLANNetwork(interfaces: [lanInterface(mask: UInt32.max << (32 - prefix))], primaryInterface: nil)
            XCTAssertEqual(try network.select(nil).cidr, cidr)
        }
        for mask: UInt32? in [0xff000000, 0xfffffffe, 0xffffffff, 0xff00ff00, nil] {
            let network = RedmineLANNetwork(interfaces: [lanInterface(mask: mask)], primaryInterface: nil)
            XCTAssertNotNil(network.candidates.first?.reason)
            XCTAssertThrowsError(try network.select(nil))
        }
    }

    func testLANSelectionRequiresAnEligibleInterfaceAndHonorsPinning() throws {
        let ethernet = kSCNetworkInterfaceTypeEthernet as String
        let excluded = ["utun2", "ipsec0", "ppp0", "bridge0", "awdl0", "llw0", "anpi0", "ap1", "vmnet1"].map {
            lanInterface(name: $0, kind: ethernet)
        } + [
            lanInterface(address: 0xa9fe0101),
            lanInterface(kind: "VLAN"),
            lanInterface(kind: ethernet, physical: false),
            lanInterface(flags: UInt32(IFF_UP)),
            lanInterface(flags: UInt32(IFF_UP | IFF_RUNNING | IFF_POINTOPOINT)),
            lanInterface(flags: UInt32(IFF_UP | IFF_RUNNING | IFF_LOOPBACK)),
        ]
        let empty = RedmineLANNetwork(interfaces: excluded, primaryInterface: "en0")
        XCTAssertTrue(empty.candidates.isEmpty)
        XCTAssertThrowsError(try empty.select(nil))

        let links = [lanInterface(), lanInterface(name: "en1", kind: ethernet, address: 0x0a000001)]
        let primary = RedmineLANNetwork(interfaces: links, primaryInterface: "en1")
        XCTAssertEqual(try primary.select(nil).interface, "en1")
        XCTAssertEqual(try primary.select("en0").interface, "en0")
        XCTAssertThrowsError(try primary.select("en9"))
        let ambiguous = RedmineLANNetwork(interfaces: links, primaryInterface: "utun2")
        XCTAssertThrowsError(try ambiguous.select(nil))
        XCTAssertEqual(try ambiguous.select("en1").address, "10.0.0.1")
        let only = RedmineLANNetwork(interfaces: [links[0]], primaryInterface: "en1")
        XCTAssertEqual(try only.select(nil).interface, "en0")
        XCTAssertThrowsError(try only.select("en1"))
    }

    func testLegacyLANMigrationAndModeSwitchPreserveValues() throws {
        try withFixture { stack, settings in
            let (context, original) = try workspace(stack)
            let manual = try RedmineLAN(address: "192.168.23.130", port: 58474, allowed: ["192.168.23.128/25"])
            var legacy = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(original)) as? [String: Any])
            let withoutLAN = try JSONDecoder().decode(RedmineJournal.self, from: JSONSerialization.data(withJSONObject: legacy))
            XCTAssertEqual(withoutLAN.savedLAN, RedmineLANSettings())
            legacy["lan"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(manual))
            var migrated = try JSONDecoder().decode(RedmineJournal.self, from: JSONSerialization.data(withJSONObject: legacy))
            XCTAssertEqual(migrated.savedLAN.savedManual, manual)
            migrated.savedLAN.mode = .automatic
            migrated.savedLAN.interface = "en0"
            migrated.savedLAN.automaticPort = 58475
            try writeRedmineJournal(migrated, context: context)
            var reread = try context.journal()
            XCTAssertEqual(reread.savedLAN.manual, manual)
            XCTAssertEqual(reread.savedLAN.mode, .automatic)
            let reserved = try stack.reservedRedminePorts(except: "other", settings: settings)
            XCTAssertTrue(reserved.isSuperset(of: [58471, 58472, 58474, 58475]))
            XCTAssertFalse(reserved.contains(58473))
            XCTAssertEqual(reread.ports.databaseAdmin, 58473)
            XCTAssertTrue(try stack.reservedRedminePorts(except: context.site.id, settings: settings).isDisjoint(with: reserved.subtracting([settings.sitePort, settings.healthPort])))
            reread.savedLAN.mode = .manual
            reread.savedLAN.enabled = false
            try writeRedmineJournal(reread, context: context)
            let disabled = try context.journal().savedLAN
            XCTAssertFalse(disabled.enabled)
            XCTAssertEqual(disabled.manual, manual)
            XCTAssertEqual(disabled.interface, "en0")
            XCTAssertEqual(disabled.automaticPort, 58475)
            let data = try Data(contentsOf: context.journalFile)
            let current = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            XCTAssertNil(current["lan"])
            XCTAssertNotNil(current["lanSettings"])
            legacy["lanSettings"] = current["lanSettings"]
            let both = try JSONDecoder().decode(RedmineJournal.self, from: JSONSerialization.data(withJSONObject: legacy))
            XCTAssertEqual(both.savedLAN, disabled)
        }
    }

    func testLANSaveKeepsTheRunningSnapshotAndApacheConfiguration() throws {
        try withFixture { stack, settings in
            let (context, original) = try workspace(stack)
            var journal = original
            try directory(context.files.data, privateAccess: true)
            try directory(context.files.config, privateAccess: true)
            try directory(context.files.run, privateAccess: true)
            for folder in [context.app, context.phpMyAdmin] {
                try directory(folder, privateAccess: true)
                try writeRedminePrivate(Data(journal.token.utf8), to: folder.appending(path: ".localweb-install"))
            }
            journal.dataIdentity = try FolderIdentity(context.files.data)
            journal.stage = .complete
            journal.savedLAN.enabled = true
            journal.savedLAN.automaticPort = 58475
            try writeRedmineJournal(journal, context: context)
            let network = RedmineLANNetwork(interfaces: [lanInterface()], primaryInterface: "en0")
            let initial = try resolveRedmineLAN(journal.savedLAN) { network }
            let child = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(child) }
            let supervisor = try XCTUnwrap(identity(child.processIdentifier))
            let runtime = RedmineRuntimeLAN(supervisor: supervisor, configuration: initial)
            try writeRedminePrivate(JSONEncoder().encode(runtime), to: context.activeLANFile)
            try encode(ServiceRecord(process: supervisor, transition: .starting, error: nil),
                       to: context.files.record(RedmineSupervisorMode.direct.record))
            let config = RedmineConfiguration(context: context, journal: journal, lanBinding: initial.binding)
            let apache = try config.apache()
            try writeRedminePrivate(Data(apache.utf8), to: context.files.apache)
            XCTAssertTrue(apache.contains("Listen 192.168.23.130:58475"))
            XCTAssertTrue(apache.contains("Require ip 192.168.23.0/24"))

            let manual = try RedmineLAN(address: "192.168.23.130", port: 58476, allowed: ["192.168.23.128/25"])
            XCTAssertTrue(try stack.configureRedmineLAN(id: context.site.id, lan: manual))
            XCTAssertEqual(try context.journal().savedLAN.savedManual, manual)
            XCTAssertEqual(try readRedmineRuntimeLAN(at: context.activeLANFile)?.configuration, initial)
            XCTAssertEqual(try String(contentsOf: context.files.apache, encoding: .utf8), apache)
            XCTAssertEqual(try config.apache(), apache)
            var saved = try context.journal()
            saved.savedLAN.automaticPort = 58477
            try writeRedmineJournal(saved, context: context)
            XCTAssertTrue(try stack.reservedRedminePorts(except: "other", settings: settings).isSuperset(of: [58475, 58476, 58477]))
            XCTAssertThrowsError(try stack.configureRedmineLAN(id: context.site.id, expectedCreationID: UUID()) { $0.enabled = false })
            XCTAssertTrue(try context.journal().savedLAN.enabled)
            XCTAssertTrue(try stack.configureRedmineLAN(id: context.site.id, expectedCreationID: context.creationId) { $0.enabled = false })
            XCTAssertFalse(try context.journal().savedLAN.enabled)
            XCTAssertEqual(try readRedmineRuntimeLAN(at: context.activeLANFile)?.configuration, initial)
        }
    }

    private func lanInterface(name: String = "en0", kind: String = kSCNetworkInterfaceTypeIEEE80211 as String,
                              address: UInt32 = 0xc0a81782, mask: UInt32? = 0xffffff00,
                              flags: UInt32 = UInt32(IFF_UP | IFF_RUNNING), physical: Bool = true) -> RedmineLANNetwork.Interface {
        .init(name: name, kind: kind, flags: flags, address: address, mask: mask, isPhysical: physical)
    }

    func testDedicatedConfigurationAndLaunchdPlists() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            let binding = try RedmineLAN(address: "127.0.0.1", port: 58474, allowed: ["127.0.0.1/32"])
            let config = RedmineConfiguration(context: context, journal: journal, lanBinding: binding)
            XCTAssertTrue(try config.maria().contains("skip-networking"))
            XCTAssertTrue(try config.maria().contains("transaction-isolation=READ-COMMITTED"))
            XCTAssertTrue(try config.maria().contains(context.databaseSocket.path))
            let apache = try config.apache()
            XCTAssertTrue(apache.contains("LoadModule proxy_http_module"))
            XCTAssertTrue(apache.contains("RequestHeader unset Forwarded early"))
            XCTAssertTrue(config.rackupContents.contains("HTTP_X_FORWARDED_"))
            XCTAssertTrue(apache.contains("ProxyPass / http://127.0.0.1:58471/"))
            XCTAssertTrue(apache.contains("Require ip 127.0.0.1/32"))
            XCTAssertTrue(apache.contains("!^(127[.]0[.]0[.]1)(:58474)?$"))
            let vhosts = apache.components(separatedBy: "<VirtualHost ").dropFirst()
            XCTAssertEqual(vhosts.count, 2)
            for web in vhosts {
                XCTAssertFalse(web.contains("fcgi://"))
                XCTAssertFalse(web.contains(context.phpMyAdmin.path))
            }
            XCTAssertFalse(apache.contains(":58473"))
            for mode in [RedmineSupervisorMode.agent, .daemon] {
                let bytes = try stack.redminePlist(context, executable: URL(fileURLWithPath: "/usr/bin/true"), mode: mode)
                let plist = try XCTUnwrap(PropertyListSerialization.propertyList(from: bytes, format: nil) as? [String: Any])
                XCTAssertEqual(plist["Label"] as? String, context.label)
                XCTAssertEqual(plist["KeepAlive"] as? Bool, true)
                XCTAssertEqual(plist["ThrottleInterval"] as? Int, 10)
                XCTAssertEqual(plist["UserName"] as? String, mode == .daemon ? NSUserName() : nil)
                XCTAssertEqual((plist["ProgramArguments"] as? [String])?.dropFirst(2).first, stack.home.path)
                XCTAssertFalse(String(decoding: bytes, as: UTF8.self).contains(journal.token))
            }
        }
    }

    func testInstallJournalRefusesDifferentRegistrationDatabaseOrDataDirectory() throws {
        try withFixture { stack, settings in
            let (context, original) = try workspace(stack)
            var journal = original
            journal.stage = .extracted
            try writeRedmineJournal(journal, context: context)
            XCTAssertEqual(try context.journal().stage, .extracted)
            XCTAssertThrowsError(try journal.verify(context, locale: "en"))
            for (id, db, creation) in [("other", context.database, context.creationId),
                                       (context.site.id, "other_db", context.creationId),
                                       (context.site.id, context.database, UUID())] {
                let replacement = Site(id: id, name: id, path: id, kind: .redmine, database: db,
                                       creationId: creation, redmine: RedmineRegistration())
                let other = try RedmineContext(settings: settings, site: replacement, home: stack.home)
                XCTAssertThrowsError(try journal.verify(other))
            }
            try directory(context.files.data, privateAccess: true)
            journal.dataIdentity = try FolderIdentity(context.files.data)
            journal.stage = .dataDirectory
            try writeRedmineJournal(journal, context: context)
            XCTAssertEqual(try context.journal().stage, .dataDirectory)
            try fs.moveItem(at: context.files.data, to: context.files.root.appending(path: "moved"))
            try directory(context.files.data, privateAccess: true)
            XCTAssertThrowsError(try context.journal())
        }
    }

    func testDashboardRuntimeReportsOnlyOwnedDedicatedMariaDB() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let process = try XCTUnwrap(identity(getpid()))
            let record = ServiceRecord(process: process, transition: nil, error: nil)
            try encode(record, to: context.files.record(RedmineService.puma.rawValue))
            let pumaOnly = try stack.redmineRuntimeForDashboard(id: context.site.id)
            XCTAssertTrue(pumaOnly.hasLiveProcesses)
            XCTAssertFalse(pumaOnly.mariaDBRunning)

            let databaseRecord = context.files.record(RedmineService.mariadb.rawValue)
            try encode(record, to: databaseRecord)
            let withMariaDB = try stack.redmineRuntimeForDashboard(id: context.site.id)
            XCTAssertTrue(withMariaDB.mariaDBRunning)
            XCTAssertFalse(withMariaDB.responding)

            let stale = ProcessIdentity(pid: process.pid, start: process.start, executable: "/synthetic/other")
            try encode(ServiceRecord(process: stale, transition: nil, error: nil), to: databaseRecord)
            XCTAssertFalse(try stack.redmineRuntimeForDashboard(id: context.site.id).mariaDBRunning)
        }
    }

    func testDatabaseServiceRefusesInterruptedInstallOrMaintenanceWithoutCleaningEvidence() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            let id = "redmine:" + context.site.id
            try directory(context.files.run, privateAccess: true)
            let marker = context.files.data.appending(path: ".localweb-install")
            try writeRedminePrivate(Data("wrong-token".utf8), to: marker)
            XCTAssertEqual(try stack.databaseServiceStatus(target: id).state, .unverified)
            XCTAssertThrowsError(try stack.setDatabaseAdminPassword(target: id, password: randomSecret()))
            XCTAssertThrowsError(try stack.startDatabaseService(target: id))
            XCTAssertThrowsError(try stack.stopDatabaseService(target: id))
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "wrong-token")
            try writeRedminePrivate(Data(journal.token.utf8), to: marker)
            try save("incomplete", to: context.temporaryBackupDB)
            XCTAssertEqual(try stack.databaseServiceStatus(target: id).reason, coreText("dbAdmin.maintenance"))
            XCTAssertThrowsError(try stack.openDatabaseAdmin(target: id))
            XCTAssertFalse(entryIsMissing(context.temporaryBackupDB))
            XCTAssertTrue(entryIsMissing(context.files.record("mariadb")))
        }
    }

    func testRedmineComponentsReportIndependentStatesAndUnverifiedOwnership() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack, installed: true)
            let files = context.files
            try directory(files.run, privateAccess: true)
            let process = try XCTUnwrap(identity(getpid()))
            let pid = String(process.pid)
            let record = ServiceRecord(process: process, transition: .starting, error: nil)
            try encode(record, to: files.record("puma"))
            try encode(ServiceRecord(process: process, transition: .starting, error: nil, dataDirectory: journal.dataIdentity),
                       to: files.record("mariadb"))
            try save(pid, to: files.pid("mariadb"))

            let snapshot = try XCTUnwrap(stack.redmineRuntimeForDashboard(id: context.site.id).components)
            XCTAssertEqual(snapshot.puma.state, .starting)
            XCTAssertEqual(snapshot.apache.state, .stopped)
            XCTAssertEqual(snapshot.mariaDB.state, .running)
            XCTAssertEqual(snapshot.puma.version.source, .unknown)
            XCTAssertEqual(snapshot.ruby.source, .unknown)
            XCTAssertEqual(snapshot.redmine.source, .unknown)
            XCTAssertFalse(fs.fileExists(atPath: context.supervisorLock.path))

            try save("1", to: files.pid("puma"))
            try encode(record, to: files.record("mariadb")) // No matching data-directory identity.
            try save("{", to: files.record("apache"))
            let unverified = try stack.redmineComponentsDuringOperation(id: context.site.id)
            XCTAssertEqual(unverified.puma.state, .unverified)
            XCTAssertEqual(unverified.apache.state, .unverified)
            XCTAssertEqual(unverified.mariaDB.state, .unverified)
            XCTAssertEqual(unverified.ruby.source, .unknown)

            try save(pid, to: files.pid("puma"))
            let changed = ProcessIdentity(pid: process.pid, start: process.start, executable: "/other/ruby")
            try encode(ServiceRecord(process: changed, transition: .starting, error: nil), to: files.record("puma"))
            XCTAssertEqual(try stack.redmineComponentsDuringOperation(id: context.site.id).puma.state, .unverified)
            try removeIfPresent(files.record("puma"))
            XCTAssertEqual(try stack.redmineComponentsDuringOperation(id: context.site.id).puma.state, .unverified)
        }
    }

    func testRedmineComponentVersionsUseSiteLockfileAndDoNotSubstituteConfiguredBinary() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            let files = context.files
            try directory(files.run, privateAccess: true)
            let lock = context.app.appending(path: "Gemfile.lock")
            try save("GEM\n  specs:\n    puma (8.1.4)\n      puma (>= 1)\n", to: lock)
            try fs.setAttributes([.modificationDate: Date(timeIntervalSince1970: 1)], ofItemAtPath: lock.path)
            let brewedApache = settings.brewPrefix.appending(path: "Cellar/httpd/2.4.66_1/bin/httpd")
            try directory(brewedApache.deletingLastPathComponent())
            try save("#!/bin/false\n", to: brewedApache)
            try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: brewedApache.path)
            let opt = settings.brewPrefix.appending(path: "opt")
            try directory(opt)
            try fs.createSymbolicLink(at: settings.formula("httpd"),
                withDestinationURL: brewedApache.deletingLastPathComponent().deletingLastPathComponent())

            let stopped = try XCTUnwrap(stack.redmineRuntimeForDashboard(id: context.site.id).components)
            XCTAssertEqual(stopped.redmine, .init(RedmineRelease.version, source: .planned))
            XCTAssertEqual(stopped.puma.version, .init("8.1.4", source: .planned))
            XCTAssertEqual(stopped.apache.version, .init("2.4.66", source: .planned))
            XCTAssertEqual(stopped.mariaDB.version.source, .unknown)

            let process = try XCTUnwrap(identity(getpid()))
            for service in ["puma", "apache"] {
                try encode(ServiceRecord(process: process, transition: .starting, error: nil), to: files.record(service))
                try save(String(process.pid), to: files.pid(service))
            }
            let running = try XCTUnwrap(stack.redmineRuntimeForDashboard(id: context.site.id).components)
            XCTAssertEqual(running.redmine, .init(RedmineRelease.version, source: .inUse))
            XCTAssertEqual(running.puma.version, .init("8.1.4", source: .inUse))
            XCTAssertEqual(running.apache.state, .running)
            XCTAssertEqual(running.apache.version.source, .unknown)
            XCTAssertEqual(running.ruby.source, .unknown)

            try save("GEM\n  specs:\n    puma (8.2.0)\n", to: lock)
            let updated = try stack.redmineComponentsDuringOperation(id: context.site.id)
            XCTAssertEqual(updated.puma.state, .running)
            XCTAssertEqual(updated.puma.version.source, .unknown)
        }
        XCTAssertEqual(redmineCellarVersion("/opt/homebrew/Cellar/ruby/4.0.10/bin/ruby", formula: "ruby"), "4.0.10")
        XCTAssertEqual(redmineCellarVersion("/opt/homebrew/Cellar/mariadb@11.8/11.8.6_1/bin/mariadbd",
                                            formula: "mariadb@11.8"), "11.8.6")
        XCTAssertNil(redmineCellarVersion("/usr/bin/ruby", formula: "ruby"))
        XCTAssertNil(redmineCellarVersion("/opt/homebrew/Cellar/other/4.0.10/bin/ruby", formula: "ruby"))
    }

    func testDedicatedMariaDBObservationReportsOnlyOwnedProcess() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            let id = context.site.id
            let process = try XCTUnwrap(identity(getpid()))
            let record = ServiceRecord(process: process, transition: nil, error: nil)
            try encode(record, to: context.files.record(RedmineService.puma.rawValue))
            XCTAssertFalse(try stack.redmineDedicatedMariaDBRunning(id: id))

            let databaseRecord = context.files.record(RedmineService.mariadb.rawValue)
            try encode(record, to: databaseRecord)
            XCTAssertTrue(try stack.redmineDedicatedMariaDBRunning(id: id))

            let stale = ProcessIdentity(pid: process.pid, start: process.start, executable: "/synthetic/other")
            try encode(ServiceRecord(process: stale, transition: nil, error: nil), to: databaseRecord)
            let recordedBytes = try Data(contentsOf: databaseRecord)
            XCTAssertFalse(try stack.redmineDedicatedMariaDBRunning(id: id))
            XCTAssertEqual(try Data(contentsOf: databaseRecord), recordedBytes)
            XCTAssertTrue(entryIsMissing(context.supervisorLock))
        }
    }

    func testDashboardListsRedmineWithoutLegacyPublicationOrGenerations() throws {
        try withFixture { stack, settings in
            try stack.createSite(id: "tracker", kind: .redmine, name: "Tracker")
            let site = try XCTUnwrap(stack.dashboard()?.sites.first)
            XCTAssertEqual(site.kind, .redmine)
            XCTAssertEqual(site.name, "Tracker")
            XCTAssertTrue(site.usesDatabase)
            XCTAssertFalse(site.published)
            XCTAssertNil(site.generations)
            XCTAssertTrue(try stack.readSites(settings).isEmpty)
        }
    }

    func testReadLockOwnershipFailurePreservesSiteAndAllowsRetry() throws {
        try withFixture { stack, settings in
            let (context, journal) = try workspace(stack, installed: true)
            let data = context.files.data.appending(path: "fixture-row")
            let configFile = context.app.appending(path: "database.yml")
            try save("original row", to: data)
            try save("original configuration", to: configFile)
            try directory(context.files.run, privateAccess: true)
            let config = RedmineConfiguration(context: context, journal: journal)
            let db = RedmineDatabase(configuration: config)
            XCTAssertFalse(db.connected())
            XCTAssertThrowsError(try db.ownershipCheck().requireMatch(at: "unit")) { error in
                XCTAssertEqual((error as? RedmineOwnershipFailure)?.stage, .process)
                XCTAssertNil((error as? RedmineOwnershipFailure)?.exitCode)
            }
            let process = try XCTUnwrap(identity(getpid()))
            try encode(ServiceRecord(process: process), to: context.files.record("mariadb"))
            XCTAssertThrowsError(try db.ownershipCheck().requireMatch(at: "unit")) { error in
                XCTAssertEqual((error as? RedmineOwnershipFailure)?.stage, .dataDirectory)
            }
            try encode(ServiceRecord(process: process, dataDirectory: journal.dataIdentity), to: context.files.record("mariadb"))
            try directory(settings.client.deletingLastPathComponent(), privateAccess: true)
            let mode = context.files.state.appending(path: "fixture-response")
            let client = """
            #!/bin/sh
            IFS= read -r line
            case "$line" in
                *@@datadir*) printf '%s\\t%s\\t%s\\t1\\tREAD-COMMITTED\\n' '\(context.files.data.path)' '\(context.databaseSocket.path)' '\(context.files.pid("mariadb").path)' ;;
                *'_localweb_install'*) case "$(cat '\(mode.path)')" in
                    timeout) exec /bin/sleep 10 ;;
                    mismatch) echo different ;;
                    *) echo '\(journal.token)' ;;
                esac ;;
                *) while IFS= read -r line; do
                    case "$line" in
                        "SELECT 'locked';") echo locked ;;
                        "SELECT IF("*) echo "$line" | cut -d "'" -f 4 ;;
                    esac
                done ;;
            esac
            """
            try save(client, to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            let restoreJournal = try stack.backupJournal(context.site.id)
            let original = try [data, configFile, context.journalFile].map { try Data(contentsOf: $0) }
            var admitted = 0
            func capture() throws {
                try withRedmineReadLock(config, termination: RedmineTermination()) { admitted += 1 }
            }
            for response in ["mismatch", "timeout"] {
                try save(response, to: mode)
                XCTAssertThrowsError(try capture()) { error in
                    if response == "timeout" {
                        guard let observed = error as? RedmineOwnershipFailure else { return XCTFail(error.localizedDescription) }
                        XCTAssertEqual(observed.caller, "withRedmineReadLock")
                        XCTAssertEqual(observed.stage, .marker)
                        XCTAssertEqual(observed.exitCode, -1)
                        XCTAssertTrue(observed.timedOut)
                        XCTAssertGreaterThanOrEqual(observed.elapsedMilliseconds, 3000)
                        XCTAssertTrue(observed.localizedDescription.contains(DatabaseAdminBlock.databaseUnresponsive.nextAction))
                    } else {
                        XCTAssertTrue(error is CreationMismatch)
                    }
                }
                XCTAssertEqual(admitted, 0)
                XCTAssertTrue(entryIsMissing(restoreJournal))
                XCTAssertEqual(try [data, configFile, context.journalFile].map { try Data(contentsOf: $0) }, original)
            }
            try save("match", to: mode)
            try capture()
            XCTAssertEqual(admitted, 1)
        }
    }

    func testRedmineLogTailRedactsPasswordsAndRejectsSymlinks() throws {
        try withFixture { stack, _ in
            let (context, journal) = try workspace(stack)
            try writeRedmineJournal(journal, context: context)
            try directory(context.files.logs, privateAccess: true)
            try directory(context.secrets, privateAccess: true)
            let secret = String(repeating: "a", count: 64)
            try writeRedminePrivate(Data(secret.utf8), to: context.secrets.appending(path: "read"))
            let log = String(repeating: "x", count: 66_000) + "\npassword=\(secret)\nready\n"
            try writeRedminePrivate(Data(log.utf8), to: context.files.log("apache"))
            let text = try stack.redmineLogs(id: "tracker", service: .httpd)
            XCTAssertEqual(text, "password=\(coreText("stack.redacted"))\nready\n")
            try FileManager.default.createSymbolicLink(at: context.files.log("puma"),
                                                       withDestinationURL: context.files.log("apache"))
            XCTAssertThrowsError(try stack.redmineLogs(id: "tracker", service: .puma))
        }
    }

    func testExistingStopAndShutdownDoNotUseRedmineRecords() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack)
            let redminePID = context.files.pid("apache")
            let redmineRecord = context.files.record("apache")
            try directory(context.files.run, privateAccess: true)
            try save("1234", to: redminePID)
            try save("separate redmine record", to: redmineRecord)
            try stack.stop()
            _ = try stack.shutDown(saveChanges: true)
            XCTAssertEqual(try String(contentsOf: redminePID, encoding: .utf8), "1234")
            XCTAssertEqual(try String(contentsOf: redmineRecord, encoding: .utf8), "separate redmine record")
        }
    }

    private func withFixture(localName: String = "local", markProduct: Bool = false, _ body: (LocalStack, Settings) throws -> Void) throws {
        let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"].map { URL(fileURLWithPath: $0) } ?? fs.temporaryDirectory
        let root = canonical(base).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let (stack, settings) = try makeFixture(root: root, localName: localName, markProduct: markProduct)
        try body(stack, settings)
    }

    private func makeFixture(root: URL, localName: String, markProduct: Bool) throws -> (LocalStack, Settings) {
        let stack = LocalStack(home: root.appending(path: localName))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 58460, healthPort: 58461)
        if markProduct {
            try ProductRoot.initialize(stack.home)
            try ProductRoot.initialize(settings.sharedRoot)
        }
        for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data, stack.layout.state,
                       stack.layout.staging, stack.layout.backups, settings.htdocs] {
            try directory(folder, privateAccess: true)
        }
        try encode(settings, to: stack.layout.settings)
        try save("[]", to: settings.sites)
        return (stack, settings)
    }

    private func workspace(_ stack: LocalStack, id: String = "tracker",
                           installed: Bool = false) throws -> (RedmineContext, RedmineJournal) {
        try stack.createSite(id: id, kind: .redmine)
        let context = try stack.redmineContext(id)
        let socketDirectory = context.socketDirectory
        if socketDirectory != context.files.run, entryIsMissing(socketDirectory) {
            addTeardownBlock {
                if !entryIsMissing(socketDirectory) {
                    try requireRedminePrivate(socketDirectory, mode: 0o700, type: S_IFDIR)
                    XCTAssertEqual(rmdir(socketDirectory.path), 0)
                }
            }
        }
        for folder in [context.files.root.deletingLastPathComponent(), context.files.root, context.files.state] {
            try directory(folder, privateAccess: true)
        }
        var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473), locale: "ja")
        if installed {
            try directory(context.files.data, privateAccess: true)
            for folder in [context.app, context.phpMyAdmin] {
                try directory(folder, privateAccess: true)
                try writeRedminePrivate(Data(journal.token.utf8), to: folder.appending(path: ".localweb-install"))
            }
            journal.dataIdentity = try FolderIdentity(context.files.data)
            journal.stage = .complete
            try writeRedmineJournal(journal, context: context)
        }
        return (context, journal)
    }

    private func fixtureLaunchd(_ context: RedmineContext, inspectionFailure: String? = nil) -> RedmineLaunchd {
        RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { _, _ in
            CommandResult(code: 1, text: inspectionFailure ?? "Could not find service \"\(context.label)\"")
        }
    }

    private func fixtureExecutable(_ context: RedmineContext, source: String) throws -> URL {
        let oldBuild = context.files.root.appending(path: "previous-build")
        try directory(oldBuild, privateAccess: true)
        let program = oldBuild.appending(path: "localredmine")
        let input = oldBuild.appending(path: "fixture.c")
        try save(source, to: input)
        var environment = commandEnvironment
        environment["TMPDIR"] = oldBuild.path
        let compiled = command(URL(fileURLWithPath: "/usr/bin/clang"), [input.path, "-o", program.path],
                               environment: environment, timeout: 15)
        return try XCTUnwrap(compiled.ok ? program : nil, compiled.text)
    }

    private func runFixtureSupervisor(_ context: RedmineContext, mode: RedmineSupervisorMode = .direct) throws -> Process {
        let supervisor = Process()
        supervisor.executableURL = try fixtureExecutable(context, source: "#include <unistd.h>\nint main(void) { for (;;) pause(); }")
        supervisor.arguments = ["--home", context.home.path, "redmine", "supervise", "--site", context.site.id,
                                "--mode", mode.rawValue]
        try supervisor.run()
        guard eventually(seconds: 3, {
            guard let current = identity(supervisor.processIdentifier) else { return false }
            return checkRecordedSupervisor(current, home: context.home, site: context.site.id, mode: mode.rawValue) == .running
        }) else {
            stopFixtureSupervisor(supervisor)
            throw LocalWebError(StoredMessage("redmine.supervisor-identity-unverified"))
        }
        return supervisor
    }

    private func stopFixtureSupervisor(_ supervisor: Process) {
        if supervisor.isRunning { supervisor.terminate() }
        supervisor.waitUntilExit()
    }
}

extension RedmineTests {
    func testOfficialReleaseSelectionUsesNumericStableVersionsAndMatchingTarballRows() throws {
        let sha = String(repeating: "a", count: 64)
        let rows = ["7.0.5", "7.0.9", "7.0.10", "7.1.0", "7.9.9", "7.10.0", "8.0.0.beta", "9.0.0-rc1", "trunk", "devel"]
            .map { redmineReleaseRow($0, sha) }
        let wrongArchive = redmineReleaseRow("99.0.0", sha).replacingOccurrences(of: ".tar.gz", with: ".zip")
        let wrongPath = redmineReleaseRow("99.0.0", sha).replacingOccurrences(of: "/releases/", with: "/other/")
        let wrongHash = redmineReleaseRow("99.0.0", "abc")
        let releases = try RedmineDistribution.candidates((rows + [wrongArchive, wrongPath, wrongHash]).joined(separator: "\n"))
        XCTAssertEqual(releases.map(\.version), ["7.10.0", "7.9.9", "7.1.0", "7.0.10", "7.0.9", "7.0.5"])
    }

    func testUpdateCheckUsesInstalledVersionAndVerifiesOnlySameSeriesCandidate() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            let journal = try Data(contentsOf: context.journalFile)
            let registry = try Data(contentsOf: settings.sites)
            let requests = RedmineTestReleaseRequests()
            let sha = String(repeating: "a", count: 64)
            let versions = ["6.1.7", "7.0.4", "7.0.5", "7.0.9", "7.0.10", "7.0.11-rc1",
                            "7.0.11.1", "7.1.0", "8.0.0.beta", "8.0.0", "8.0.1"]
            let index = versions.map { redmineReleaseRow($0, sha) }.joined(separator: "\n")
            let archive = "redmine-7.0.10.tar.gz"
            let source = RedmineReleaseSource { url, destination, _, _, _ in
                requests.append(url.lastPathComponent)
                switch url.lastPathComponent {
                case "released.txt": try Data(index.utf8).write(to: destination)
                case archive + ".sha256": try Data("\(sha)  \(archive)\n".utf8).write(to: destination)
                default: throw URLError(.resourceUnavailable)
                }
            }
            try RedmineReleaseSource.$current.withValue(source) {
                let result = try stack.checkRedmineUpdates(id: "tracker", expectedCreationID: context.creationId)
                XCTAssertEqual(result.installedVersion, RedmineRelease.version)
                XCTAssertEqual(result.candidate?.version, "7.0.10")
                XCTAssertEqual(result.candidate?.sha256, sha)
                XCTAssertEqual(result.newerSeries, ["8.0", "7.1"])
                XCTAssertEqual(result.messages, [
                    coreText("redmine.update-current", result.installedVersion),
                    coreText("redmine.update-candidate", "7.0.10"),
                    coreText("redmine.release-newer-series", "8.0, 7.1"),
                ])
            }
            let termination = RedmineTermination(handleSignals: false)
            let same = try source.checkForUpdates(installedVersion: "7.0.10", in: stack.home, termination: termination)
            XCTAssertNil(same.candidate)
            XCTAssertEqual(same.newerSeries, ["8.0", "7.1"])
            XCTAssertTrue(same.messages.contains(coreText("redmine.update-none", "7.0")))
            let numeric = try source.checkForUpdates(installedVersion: "7.0.9", in: stack.home, termination: termination)
            XCTAssertEqual(numeric.candidate?.version, "7.0.10")
            XCTAssertEqual(requests.values, ["released.txt", archive + ".sha256", "released.txt",
                                             "released.txt", archive + ".sha256"])
            XCTAssertEqual(try Data(contentsOf: context.journalFile), journal)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registry)

            var record = try XCTUnwrap(JSONSerialization.jsonObject(with: journal) as? [String: Any])
            record["version"] = "unknown"
            try writeRedminePrivate(JSONSerialization.data(withJSONObject: record), to: context.journalFile)
            try RedmineReleaseSource.$current.withValue(source) {
                XCTAssertThrowsError(try stack.checkRedmineUpdates(id: "tracker")) {
                    XCTAssertEqual($0.localizedDescription, coreText("redmine.update-version-unknown"))
                }
            }
            XCTAssertEqual(requests.values.count, 5)
        }
    }

    func testUpdateCheckAndExactResolutionRejectSidecarMismatch() throws {
        try withFixture { stack, _ in
            let sha = String(repeating: "a", count: 64)
            let wrongSHA = String(repeating: "b", count: 64)
            let archive = "redmine-7.0.5.tar.gz"
            let index = redmineReleaseRow("7.0.5", sha) + "\n" + redmineReleaseRow(RedmineRelease.version, RedmineRelease.sha256)
            let legacyArchive = RedmineDistribution.legacy.archive
            let requests = RedmineTestReleaseRequests()
            let source = RedmineReleaseSource { url, destination, _, _, _ in
                requests.append(url.lastPathComponent)
                switch url.lastPathComponent {
                case "released.txt": try Data(index.utf8).write(to: destination)
                case archive + ".sha256": try Data("\(wrongSHA)  \(archive)".utf8).write(to: destination)
                case legacyArchive + ".sha256":
                    try Data("\(RedmineRelease.sha256)  \(legacyArchive)".utf8).write(to: destination)
                default: throw URLError(.resourceUnavailable)
                }
            }
            let termination = RedmineTermination(handleSignals: false)
            let mismatch = coreText("redmine.release-checksum-mismatch", "7.0.5")
            XCTAssertThrowsError(try source.checkForUpdates(installedVersion: RedmineRelease.version,
                                                             in: stack.home, termination: termination)) {
                XCTAssertEqual($0.localizedDescription, mismatch)
            }
            XCTAssertThrowsError(try source.resolve(version: "7.0.5", in: stack.home, termination: termination)) {
                XCTAssertEqual($0.localizedDescription, mismatch)
            }
            XCTAssertEqual(try source.resolve(version: RedmineRelease.version, in: stack.home, termination: termination), .legacy)
            XCTAssertEqual(requests.values, ["released.txt", archive + ".sha256",
                                             "released.txt", archive + ".sha256",
                                             "released.txt", legacyArchive + ".sha256"])
        }
    }

    func testOfficialReleaseFailuresAbortCreationWithoutLeavingRegistrationOrWorkspace() throws {
        try withFixture { stack, settings in
            try releaseTestSoftware(settings)
            let name = "redmine-7.0.5.tar.gz"
            let sha = String(repeating: "a", count: 64)
            let wrongSHA = String(repeating: "b", count: 64)
            let index = redmineReleaseRow("7.0.5", sha)
            let checksum = "\(sha)  \(name)\n"
            let cases: [([String: String], String, [String], Bool)] = [
                ([:], coreText("redmine.release-fetch-failed", "released.txt"), ["released.txt"], false),
                (["released.txt": index], coreText("redmine.release-fetch-failed", name + ".sha256"),
                 ["released.txt", name + ".sha256"], false),
                (["released.txt": index, name + ".sha256": checksum], coreText("redmine.download-failed"),
                 ["released.txt", name + ".sha256", name], false),
                (["released.txt": "not a release"], coreText("redmine.release-invalid", "released.txt"), ["released.txt"], false),
                (["released.txt": redmineReleaseRow("7.1.0", sha)],
                 coreText("redmine.release-no-supported-series", "7.0"), ["released.txt"], false),
                (["released.txt": redmineReleaseRow("7.0.5-rc1", sha)],
                 coreText("redmine.release-no-supported-series", "7.0"), ["released.txt"], false),
                (["released.txt": index, name + ".sha256": "\(sha)  wrong.tar.gz"], coreText("redmine.release-invalid", name + ".sha256"),
                 ["released.txt", name + ".sha256"], false),
                (["released.txt": index, name + ".sha256": String(repeating: "\n", count: 1025)],
                 coreText("redmine.release-invalid", name + ".sha256"), ["released.txt", name + ".sha256"], false),
                (["released.txt": index, name + ".sha256": "\(wrongSHA)  \(name)"], coreText("redmine.release-checksum-mismatch", "7.0.5"),
                 ["released.txt", name + ".sha256"], false),
                (["released.txt": index, name + ".sha256": checksum, name: "wrong distribution"],
                 coreText("redmine.download-checksum-mismatch"), ["released.txt", name + ".sha256", name], false),
                (["released.txt": index, name + ".sha256": checksum],
                 coreText("redmine.download-checksum-mismatch"), ["released.txt", name + ".sha256"], true),
            ]
            let localArchive = stack.home.appending(path: "wrong.tar.gz")
            try save("wrong local distribution", to: localArchive)
            for (responses, expected, requested, local) in cases {
                let requests = RedmineTestReleaseRequests()
                try stack.createRedmine(id: "tracker", name: nil)
                let context = try stack.redmineContext("tracker")
                let source = RedmineReleaseSource { url, destination, limit, timeout, _ in
                    XCTAssertEqual(url.host, "www.redmine.org")
                    XCTAssertEqual(url.scheme, "https")
                    XCTAssertTrue(limit > 0 && timeout > 0)
                    requests.append(url.lastPathComponent)
                    guard let body = responses[url.lastPathComponent] else { throw URLError(.notConnectedToInternet) }
                    try Data(body.utf8).write(to: destination)
                }
                try RedmineReleaseSource.$current.withValue(source) {
                    XCTAssertThrowsError(try stack.installRedmine(id: "tracker", archive: local ? localArchive : nil,
                                                                   termination: .init(handleSignals: false))) {
                        XCTAssertEqual($0.localizedDescription, expected)
                    }
                }
                XCTAssertEqual(requests.values, requested)
                XCTAssertTrue(entryIsMissing(context.pendingCreation))
                XCTAssertTrue(entryIsMissing(context.files.root))
                XCTAssertTrue(entryIsMissing(context.socketDirectory))
                XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
            }
        }
    }

    func testInterruptedCreationResumesJournaledVersionAndStatusWithoutResolvingLatestAgain() throws {
        try withFixture { stack, settings in
            try releaseTestSoftware(settings)
            try stack.createRedmine(id: "tracker", name: nil)
            let termination = RedmineTermination(handleSignals: false)
            let requests = RedmineTestReleaseRequests()
            let selected = "7.0.10"
            let name = "redmine-\(selected).tar.gz"
            let sha = String(repeating: "a", count: 64)
            let index = ["7.1.0", "7.0.9", selected, "8.0.0"].map { redmineReleaseRow($0, sha) }.joined(separator: "\n")
            let initial = RedmineReleaseSource { url, destination, _, _, _ in
                requests.append(url.lastPathComponent)
                switch url.lastPathComponent {
                case "released.txt": try Data(index.utf8).write(to: destination)
                case name + ".sha256": try Data("\(sha)  \(name)\n".utf8).write(to: destination)
                default:
                    termination.request()
                    throw URLError(.cancelled)
                }
            }
            var progress: [String] = []
            try RedmineReleaseSource.$current.withValue(initial) {
                XCTAssertThrowsError(try stack.installRedmine(id: "tracker", termination: termination) { progress.append($0) })
            }
            let context = try stack.redmineContext("tracker")
            XCTAssertEqual(context.site.redmine?.distributionSHA256, sha)
            XCTAssertEqual(try context.journal().version, selected)
            XCTAssertEqual(try context.journal().distributionSHA256, sha)
            XCTAssertEqual(Array(progress.prefix(2)), [coreText("redmine.release-newer-series", "8.0, 7.1"),
                                                       coreText("redmine.install-selected-release", selected)])
            XCTAssertEqual(requests.values, ["released.txt", name + ".sha256", name])

            let resumed = RedmineTestReleaseRequests()
            let source = RedmineReleaseSource { url, _, _, _, _ in
                resumed.append(url.lastPathComponent)
                throw URLError(.notConnectedToInternet)
            }
            try RedmineReleaseSource.$current.withValue(source) {
                XCTAssertEqual(try stack.redmineStatus(id: "tracker").version, selected)
                XCTAssertThrowsError(try stack.startRedmine(id: "tracker", executable: settings.httpd))
                _ = try stack.stopRedmine(id: "tracker")
                XCTAssertTrue(resumed.values.isEmpty)
                XCTAssertThrowsError(try stack.installRedmine(id: "tracker", termination: .init(handleSignals: false)))
            }
            XCTAssertEqual(resumed.values, [name])
            XCTAssertTrue(entryIsMissing(context.files.root))
        }
    }

    func testVerifiedGemfileRubyRequirementStopsCreationBeforeBundler() throws {
        guard let brew = Discovery.brewPrefix(), fs.isExecutableFile(atPath: brew.appending(path: "opt/ruby/bin/ruby").path) else {
            throw XCTSkip("Homebrew Ruby is required for the Bundler DSL check")
        }
        try withFixture { stack, settings in
            try releaseTestSoftware(settings, ruby: brew.appending(path: "opt/ruby/bin"))
            let version = "7.0.10"
            let app = stack.home.appending(path: "redmine-\(version)")
            try directory(app)
            try save("source 'https://rubygems.org'\nruby '>= 99.0.0', '< 100.0.0'\n", to: app.appending(path: "Gemfile"))
            let name = "redmine-\(version).tar.gz"
            let archive = stack.home.appending(path: name)
            try RedmineArchive.pack([app.lastPathComponent], in: stack.home, to: archive)
            let sha = try fileDigest(archive).sha256
            let index = redmineReleaseRow(version, sha)
            let source = RedmineReleaseSource { url, destination, _, _, _ in
                switch url.lastPathComponent {
                case "released.txt": try Data(index.utf8).write(to: destination)
                case name + ".sha256": try Data("\(sha)  \(name)".utf8).write(to: destination)
                default: XCTFail("The local fixture should be used"); throw URLError(.resourceUnavailable)
                }
            }
            try stack.createRedmine(id: "ruby", name: nil)
            let context = try stack.redmineContext("ruby")
            try RedmineReleaseSource.$current.withValue(source) {
                XCTAssertThrowsError(try stack.installRedmine(id: "ruby", archive: archive, termination: .init(handleSignals: false))) {
                    guard case .localized("redmine.ruby-version-mismatch", let arguments) = ($0 as? LocalWebError)?.message else {
                        return XCTFail($0.localizedDescription)
                    }
                    XCTAssertTrue(arguments[0].display.contains("99.0.0"))
                    XCTAssertTrue(arguments[1].display.contains("4."))
                }
            }
            XCTAssertTrue(entryIsMissing(context.files.root))
            XCTAssertTrue(try SiteRegistry(settings).sites.isEmpty)
        }
    }

    func testNewerGenerationRejectsRecordedSHAAndLegacyBackupsNeedNoReleaseLookup() throws {
        try withFixture { stack, settings in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let listing = RedmineTestReleaseRequests()
            let official = String(repeating: "a", count: 64)
            let other = redmineReleaseRow("7.10.0", official)
            let row = redmineReleaseRow("7.0.5", official)
            let name = "redmine-7.0.5.tar.gz.sha256"
            let source = RedmineReleaseSource { url, destination, _, _, _ in
                let selected = url.lastPathComponent
                listing.append(selected)
                switch selected {
                case "released.txt": try Data((row + "\n" + other).utf8).write(to: destination)
                case name: try Data("\(official)  redmine-7.0.5.tar.gz\n".utf8).write(to: destination)
                default: XCTFail("Unexpected release request: \(selected)"); throw URLError(.resourceUnavailable)
                }
            }
            let original = try Data(contentsOf: context.journalFile)
            let registry = try Data(contentsOf: settings.sites)
            try RedmineReleaseSource.$current.withValue(source) {
                XCTAssertEqual(context.site.redmine?.distribution, .legacy)
                XCTAssertEqual(try context.journal().distribution, .legacy)
                let full = try JSONDecoder().decode(FullRedmineMetadata.self, from: Data(#"""
                    {"version":"7.0.4","ruby":"4.0.10","bundler":"4.0.0","platform":"arm64-darwin","locale":"ja","lanEnabled":false,"counts":{}}
                    """#.utf8))
                XCTAssertEqual(full.distribution, .legacy)
                let (_, oldArchive) = try generationSQLFixture(store, application: "1.0.0", body: "")
                XCTAssertEqual(try stack.importRedmineGeneration(from: oldArchive, id: "old", checkOnly: true), "old")
                XCTAssertTrue(listing.values.isEmpty)
                let wrong = try XCTUnwrap(RedmineDistribution(recordedVersion: "7.0.5", sha256: String(repeating: "b", count: 64)))
                let (generation, archive) = try generationSQLFixture(store, application: "1.0.0", body: "", release: wrong)
                let mismatch = coreText("redmine.release-checksum-mismatch", "7.0.5")
                XCTAssertThrowsError(try stack.restoreRedmine(id: "tracker", generation: generation.id, executable: archive)) {
                    XCTAssertEqual($0.localizedDescription, mismatch)
                }
                XCTAssertThrowsError(try stack.importRedmineGeneration(from: archive, id: "new", checkOnly: true)) {
                    XCTAssertEqual($0.localizedDescription, mismatch)
                }
            }
            XCTAssertEqual(listing.values, ["released.txt", name, "released.txt", name])
            XCTAssertEqual(try Data(contentsOf: context.journalFile), original)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
            XCTAssertTrue(entryIsMissing(context.restoreJournal))
        }
    }

    func testOfficialDownloaderRequiresHTTP200AndDoesNotFollowRedirects() throws {
        let url = RedmineDistribution.base.appending(path: "released.txt")
        let destination = URL(fileURLWithPath: "/unused-test-download")
        for (code, status) in [(0, "200"), (0, "201"), (0, "204"), (0, "301"), (0, "302"), (0, "307"), (0, "308"), (22, "404")] {
            let download = {
                try RedmineReleaseSource.download(url, to: destination, limit: 1024, timeout: 25) {
                    executable, arguments, timeout in
                    XCTAssertEqual(executable.path, "/bin/sh")
                    XCTAssertTrue(arguments[1].contains(#"exec /usr/bin/curl "$@""#))
                    XCTAssertEqual(Array(arguments.dropFirst(4)), [
                        "-q", "--proto", "=https", "--fail", "--silent", "--show-error",
                        "--max-time", "25.0", "--max-filesize", "1024",
                        "--output", destination.path, "--write-out", "%{http_code}", url.absoluteString
                    ])
                    XCTAssertEqual(timeout, 26)
                    return CommandResult(code: Int32(code), text: status)
                }
            }
            if status == "200" {
                XCTAssertNoThrow(try download())
            } else {
                XCTAssertThrowsError(try download(), status) { XCTAssertEqual($0 as? URLError, URLError(.badServerResponse)) }
            }
        }
    }

    func testPartialSameVersionRestoreChecksArchiveBeforeChangingWorkspaceOrDB() throws {
        try withFixture { stack, settings in
            let (legacy, _) = try workspace(stack)
            let release = try newerRestoreRelease()
            let context = try stack.setRedmineRegistration(.init(release), for: legacy)
            try releaseTestSoftware(settings)
            try save("#!/bin/sh\nprintf '  --sandbox\\n'\n", to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            try directory(context.files.run, privateAccess: true)
            try directory(context.files.data, privateAccess: true)
            try save("unfinished database", to: context.files.data.appending(path: "fixture"))
            var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473), locale: "ja")
            journal.stage = .dataDirectory
            journal.dataIdentity = try FolderIdentity(context.files.data)
            try writeRedmineJournal(journal, context: context)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, archive) = try generationSQLFixture(store, application: LocalStack.version, body: "", release: release)
            let before = try SiteBackupArchive.inventory(context.files.root)
            let registry = try Data(contentsOf: settings.sites)
            let requests = RedmineTestReleaseRequests()
            try RedmineReleaseSource.$current.withValue(restoreReleaseSource(release, requests: requests)) {
                XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id, executable: archive)) {
                    XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.download-failed"))
                }
            }
            XCTAssertEqual(requests.values, ["released.txt", release.archive + ".sha256", release.archive])
            XCTAssertEqual(try SiteBackupArchive.inventory(context.files.root), before)
            XCTAssertEqual(try context.journal(), journal)
            XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
        }
    }

    func testGenerationRestoreRegistryWriteFailureRollsBackVersionAndDirectories() throws {
        try withFixture { stack, settings in
            let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
            let release = try newerRestoreRelease()
            let id = UUID()
            let work = try stack.redmineRestoreFolder(id, createParent: true)
            let candidate = try stack.redmineRestoreCandidate(context, folder: work, incoming: .init(release))
            try restoreSwapFolders(candidate, payload: "candidate")
            var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(work), original: original, running: false)
            tx.incoming = .init(release)
            tx.registered = true
            try writeRedmineRestore(tx, context: context)
            var restored = original
            restored.useDistribution(release)
            try LocalStack.$beforeRedmineRegistrationWrite.withValue({
                XCTAssertEqual(try RedmineContext.readLocalJournal(context.files).distribution, release)
                XCTAssertEqual(try SiteRegistry(settings).sites.first?.redmine?.distribution, .legacy)
                throw POSIXError(.ENOSPC)
            }) {
                XCTAssertThrowsError(try stack.switchRedmineGeneration(tx, context: context, candidate: candidate, restored: restored,
                    executable: URL(fileURLWithPath: "/usr/bin/true"), termination: .init(handleSignals: false))) {
                    XCTAssertEqual($0 as? POSIXError, POSIXError(.ENOSPC))
                }
            }
            try assertRestoreRolledBack(stack, context: context, original: original, work: work)
        }
    }

    func testGenerationRecoveryReconcilesBothOrdersOfTheVersionWrites() throws {
        for registryChanged in [false, true] {
            try withFixture { stack, settings in
                let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
                let release = try newerRestoreRelease()
                let id = UUID()
                let work = try stack.redmineRestoreFolder(id, createParent: true)
                let candidate = try stack.redmineRestoreCandidate(context, folder: work, incoming: .init(release))
                try restoreSwapFolders(candidate, payload: "candidate")
                var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(work), original: original, running: false)
                tx.incoming = .init(release)
                tx.swaps = try RedmineRestoreSwap.Part.allCases.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
                tx.phase = .switching
                for swap in tx.swaps { try swap.apply(active: context, staged: candidate, forward: true) }
                if registryChanged {
                    _ = try stack.setRedmineRegistration(.init(release), for: context)
                } else {
                    var journal = original
                    journal.useDistribution(release)
                    journal.dataIdentity = try FolderIdentity(context.files.data)
                    try writeRedmineJournal(journal, context: context)
                }
                XCTAssertThrowsError(try stack.redmineLocalOrRegisteredContext(context.site.id))
                try writeRedmineRestore(tx, context: context)
                try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
                try assertRestoreRolledBack(stack, context: context, original: original, work: work)
            }
        }
    }

    func testFirstRestorePublishesWorkspaceBeforeRegistryAndRecovers() throws {
        for registryChanged in [false, true] {
            try withFixture { stack, settings in
                try stack.createSite(id: "tracker", kind: .redmine)
                let context = try stack.redmineContext("tracker")
                let previous = try XCTUnwrap(context.site.redmine)
                let release = try newerRestoreRelease()
                let candidate = try stack.redmineRestoreCandidate(context, folder: stack.layout.staging, incoming: .init(release))
                try stack.createRedmineWorkspace(candidate, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0), locale: "ja") { _ in }
                try directory(candidate.app, privateAccess: true)
                try directory(candidate.files.data, privateAccess: true)
                var journal = try candidate.journal()
                try writeRedminePrivate(Data(journal.token.utf8), to: candidate.app.appending(path: ".localweb-install"))
                journal.stage = .complete
                journal.dataIdentity = try FolderIdentity(candidate.files.data)
                try writeRedmineJournal(journal, context: candidate)
                try LocalStack.$beforeRedmineRegistrationWrite.withValue({
                    XCTAssertFalse(entryIsMissing(context.files.root))
                    XCTAssertEqual(try RedmineContext.readLocalJournal(context.files).distribution, release)
                    XCTAssertEqual(try SiteRegistry(settings).sites.first?.redmine?.distribution, .legacy)
                    throw POSIXError(.ENOSPC)
                }) {
                    XCTAssertThrowsError(try stack.publishFirstRedmineRestore(candidate, into: context, journal: journal, previous: previous)) {
                        XCTAssertEqual($0 as? POSIXError, POSIXError(.ENOSPC))
                    }
                }
                if registryChanged { _ = try stack.setRedmineRegistration(.init(release), for: context) }
                let executable = URL(fileURLWithPath: "/usr/bin/true")
                try stack.recoverRedmineRestore(id: context.site.id, executable: executable)
                try stack.recoverRedmineRestore(id: context.site.id, executable: executable)
                let active = try stack.redmineContext(context.site.id)
                XCTAssertEqual(active.site.redmine?.distribution, release)
                XCTAssertEqual(try requireInstalledRedmine(active), journal)
                XCTAssertTrue(entryIsMissing(active.restoreJournal))
                XCTAssertTrue(entryIsMissing(candidate.files.root))
            }
        }
    }

    func testFullRestoreRegistryWriteFailureAndInterruptedSwitchBothRollBack() throws {
        for interrupted in [false, true] {
            try withFixture { stack, settings in
                let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
                let release = try newerRestoreRelease()
                let (vault, record) = try fullRestoreFixture(stack, context: context, release: release)
                let workID = UUID()
                let work = try stack.redmineRestoreFolder(workID, createParent: true)
                var site = context.site
                site.redmine = .init(release)
                let candidate = try RedmineContext(settings: settings, site: site, home: stack.home, workspace: work.appending(path: "candidate"))
                try restoreSwapFolders(candidate, payload: "candidate")
                try directory(candidate.files.state, privateAccess: true)
                try directory(candidate.files.run, privateAccess: true)
                let candidateJournal = try RedmineJournal(candidate, ports: original.ports, locale: original.locale)
                try writeRedmineJournal(candidateJournal, context: candidate)
                let swaps = try RedmineRestoreSwap.Part.allCases.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
                let tx = try FullRedmineRestore(original: original, vault: vault.marker, candidate: record.generation,
                    before: UUID(), workID: workID, directory: FolderIdentity(work), scopeGeneration: UUID(),
                    running: false, phase: .switching, swaps: swaps, incoming: .init(release), preflightComplete: true)
                let file = try stack.backupJournal(context.site.id)
                try writeRedminePrivate(backupJSON(tx), to: file)
                let executable = URL(fileURLWithPath: "/usr/bin/true")
                if interrupted {
                    for swap in swaps { try swap.apply(active: context, staged: candidate, forward: true) }
                    var restored = original
                    restored.useDistribution(release)
                    restored.dataIdentity = try FolderIdentity(context.files.data)
                    try writeRedmineJournal(restored, context: context)
                    _ = try stack.restoreFullRedmine(context, generation: nil, vault: vault, executable: executable,
                        cache: nil, allowGemDownload: false, recovery: "rollback") { _ in }
                } else {
                    try LocalStack.$beforeRedmineRegistrationWrite.withValue({
                        XCTAssertEqual(try RedmineContext.readLocalJournal(context.files).distribution, release)
                        XCTAssertEqual(try SiteRegistry(settings).sites.first?.redmine?.distribution, .legacy)
                        throw POSIXError(.ENOSPC)
                    }) {
                        XCTAssertThrowsError(try stack.restoreFullRedmine(context, generation: nil, vault: vault,
                            executable: executable, cache: nil, allowGemDownload: false, recovery: "resume") { _ in }) {
                            XCTAssertEqual($0 as? POSIXError, POSIXError(.ENOSPC), $0.localizedDescription)
                        }
                    }
                }
                XCTAssertTrue(entryIsMissing(file))
                try assertRestoreRolledBack(stack, context: context, original: original, work: work)
            }
        }
    }

    func testFullSameSiteRestoreAcceptsCustomizedFilesAndChecksRubyOnlyInVerifiedDistribution() throws {
        for legacy in [true, false] {
            try withFixture { stack, settings in
                let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
                let official = stack.home.appending(path: "redmine-7.0.5")
                for name in ["config", "db/migrate"] { try directory(official.appending(path: name), privateAccess: true) }
                try save("source 'https://rubygems.org'\nruby '>= 4.0.4'\n", to: official.appending(path: "Gemfile"))
                try save("standard: true", to: official.appending(path: "config/settings.yml"))
                try save("# fixture", to: official.appending(path: "db/migrate/001_create_test.rb"))
                let archive = stack.home.appending(path: "redmine-7.0.5.tar.gz")
                try RedmineArchive.pack([official.lastPathComponent], in: stack.home, to: archive)
                let release = try XCTUnwrap(RedmineDistribution(recordedVersion: "7.0.5", sha256: fileDigest(archive).sha256))
                let reference = try RedmineBackupCode.Reference(distribution: release,
                    hashes: RedmineBackupCode.Reference.shippedFiles(official), gemNames: ["puma"])
                try writeRedminePrivate(backupJSON(reference), to: RedmineBackupCode.Reference.file(in: context.gems))
                let (vault, record) = try fullRestoreFixture(stack, context: context, release: legacy ? .legacy : release)
                let calls = stack.home.appending(path: "ruby-calls")
                let software = RedmineSoftware(settings: settings)
                let ruby = software.ruby
                try save("#!/bin/sh\nexit 99\n", to: software.bundle)
                XCTAssertEqual(chmod(software.bundle.path, 0o700), 0)
                try save("""
                    #!/bin/sh
                    case "$1" in
                      -v) echo 'ruby 4.0.10' ;;
                      -e)
                        test "$3" -ef Gemfile &&
                          /usr/bin/grep -q '^ruby ' Gemfile &&
                          test ! -e Gemfile.local && test ! -e plugins/fixture/init.rb &&
                          printf 'official Ruby requirement\n' >> \(shellQuote(calls.path))
                        ;;
                      *)
                        if [ "$2" = --version ]; then echo 'Bundler version 4.0.0'; exit; fi
                        test "$2" = install &&
                          /usr/bin/grep -q '^custom: true$' config/settings.yml &&
                          test -f Gemfile.local && test -f plugins/fixture/init.rb &&
                          printf 'custom backup reached Bundler\n' >> \(shellQuote(calls.path))
                        exit 55
                        ;;
                    esac
                    """, to: ruby)
                XCTAssertEqual(chmod(ruby.path, 0o700), 0)
                let requests = RedmineTestReleaseRequests()
                let cache = stack.home.appending(path: "gem-cache")
                try directory(cache, privateAccess: true)
                try save("offline fixture", to: cache.appending(path: "puma.gem"))
                try RedmineReleaseSource.$current.withValue(restoreReleaseSource(release, requests: requests, archive: archive)) {
                    XCTAssertThrowsError(try stack.restoreFullRedmine(context, generation: record.generation,
                        vault: vault, executable: ruby, cache: cache, allowGemDownload: false, recovery: nil) { _ in }) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("redmine-gems").message)
                    }
                }
                let expected = legacy ? "custom backup reached Bundler\n" : "official Ruby requirement\ncustom backup reached Bundler\n"
                XCTAssertEqual(try String(contentsOf: calls, encoding: .utf8), expected)
                XCTAssertEqual(requests.values, legacy ? [] : ["released.txt", release.archive + ".sha256", release.archive])
                XCTAssertEqual(try context.journal(), original)
                XCTAssertTrue(entryIsMissing(try stack.backupJournal(context.site.id)))
            }
        }
    }

    func testFullBackupProductImport() throws {
        for version in ["1.1.0", "1.0.0", nil] {
            try withFixture(markProduct: true) { fixture, _ in
                let stack = LocalStack(home: fixture.home, redmineOnly: true)
                let (context, _) = try workspace(stack, installed: true)
                let (_, record) = try fullRestoreFixture(stack, context: context, release: .legacy, oldVersion: version)
                let file = stack.home.deletingLastPathComponent().appending(path: "export.lwsb")
                _ = try stack.siteBackup(action: "export", generation: record.generation, file: file)
                let (manifest, hash) = try SiteBackupArchive.read(file)
                XCTAssertEqual(hash, record.manifestSHA256)
                XCTAssertEqual(manifest.appVersion, version ?? LocalStack.version)
                XCTAssertEqual(manifest.product, version == nil ? ProductRoot.identifier : nil)
                if version == "1.1.0" {
                    XCTAssertThrowsError(try stack.siteBackup(action: "import", site: "copy", file: file)) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.migration.legacy-full"))
                    }
                } else {
                    let result = try stack.siteBackup(action: "import", site: "copy", file: file)
                    XCTAssertEqual(result.dryRun, true)
                    XCTAssertEqual(result.schema, "lw_copy")
                    XCTAssertNotNil(result.redmineImport)
                    XCTAssertNil(result.conflicts)
                }
            }
        }
    }

    private func fullRestoreFixture(_ stack: LocalStack, context: RedmineContext, release: RedmineDistribution,
                                    oldVersion: String? = nil) throws -> (BackupVault, SiteBackupRecord) {
        let vault = try BackupVault(stack: stack, settings: context.settings, location: nil, allowShared: false)
        let source = stack.layout.staging.appending(path: "capture")
        for name in ["app/config/initializers", "app/plugins/fixture", "files", "secrets"] {
            try directory(source.appending(path: name), privateAccess: true)
        }
        for name in ["app", "maintenance", "rails", "read"] {
            try writeRedminePrivate(Data(String(repeating: "a", count: 64).utf8), to: source.appending(path: "secrets/" + name))
        }
        try save("custom: true\n", to: source.appending(path: "app/config/settings.yml"))
        try save("source 'https://rubygems.org'\n", to: source.appending(path: "app/Gemfile"))
        try save("raise 'backup Gemfile.local reached Ruby requirement check'\n", to: source.appending(path: "app/Gemfile.local"))
        try save("raise 'backup plugin reached Ruby requirement check'\n", to: source.appending(path: "app/plugins/fixture/init.rb"))
        try save("""
            GEM
              remote: https://rubygems.org/
              specs:
                puma (7.0.0)

            BUNDLED WITH
               4.0.0
            """, to: source.appending(path: "app/Gemfile.lock"))
        let sql = stack.layout.staging.appending(path: "database.sql")
        try save("-- Dump completed on 2026-12-12\n", to: sql)
        let database = BackupDatabase(schema: context.database, charset: "utf8mb4", collation: "utf8mb4_unicode_ci",
            version: "11.8.10", inventory: "")
        let counts = Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, UInt64(0)) })
        let info = FullRedmineMetadata(version: release.version, ruby: "4.0.10", bundler: "4.0.0", platform: "arm64-darwin",
            distributionSHA256: release == .legacy ? nil : release.sha256, locale: "ja", lanEnabled: false, counts: counts)
        var manifest = try SiteBackupManifest(formatVersion: 1, generation: UUID(), createdAt: "2026-12-12T00:00:00Z",
            appVersion: oldVersion ?? LocalStack.version, siteID: context.site.id, creationId: context.creationId, name: context.site.name,
            kind: .redmine, originalURL: "http://127.0.0.1:58472/", path: context.site.path, php: nil, hasDatabase: true, database: database,
            members: SiteBackupArchive.inventory(source) + SiteBackupArchive.inventory(sql, named: "database.sql"),
            exclusions: FullRedmineMetadata.exclusions, acquisition: "site-quiesced", checks: ["sha256"],
            secretTypes: FullRedmineMetadata.secretTypes(cipherKey: false), purpose: "manual", redmine: info)
        if oldVersion != nil { manifest.product = nil }
        return (vault, try vault.publish(manifest, source: source, sql: sql))
    }

    private func newerRestoreRelease() throws -> RedmineDistribution {
        try XCTUnwrap(.init(recordedVersion: "7.0.5", sha256: String(repeating: "a", count: 64)))
    }

    private func restoreReleaseSource(_ release: RedmineDistribution, requests: RedmineTestReleaseRequests, archive: URL? = nil) -> RedmineReleaseSource {
        let row = redmineReleaseRow(release.version, release.sha256)
        return RedmineReleaseSource { url, destination, _, _, _ in
            let name = url.lastPathComponent
            requests.append(name)
            switch name {
            case "released.txt": try Data(row.utf8).write(to: destination)
            case release.archive + ".sha256": try Data("\(release.sha256)  \(release.archive)\n".utf8).write(to: destination)
            case release.archive:
                guard let archive else { throw URLError(.resourceUnavailable) }
                try fs.copyItem(at: archive, to: destination)
            default: XCTFail("Unexpected release request: \(name)"); throw URLError(.resourceUnavailable)
            }
        }
    }

    private func restoreSwitchWorkspace(_ stack: LocalStack, settings: Settings) throws -> (RedmineContext, RedmineJournal) {
        let (context, _) = try workspace(stack, installed: true)
        try releaseTestSoftware(settings)
        try directory(context.files.run, privateAccess: true)
        try directory(context.files.logs, privateAccess: true)
        try restoreSwapFolders(context, payload: "original")
        let original = try context.journal()
        try writeRedminePrivate(Data(original.token.utf8), to: context.files.data.appending(path: ".localweb-install"))
        return (context, original)
    }

    private func restoreSwapFolders(_ context: RedmineContext, payload: String) throws {
        for part in RedmineRestoreSwap.Part.allCases {
            let folder = part.folder(context)
            try directory(folder, privateAccess: true)
            try save(payload, to: folder.appending(path: "payload"))
        }
        try directory(context.files.data.appending(path: "mysql"), privateAccess: true)
        for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
            try save(payload, to: context.files.data.appending(path: name))
        }
    }

    private func assertRestoreRolledBack(_ stack: LocalStack, context: RedmineContext, original: RedmineJournal, work: URL) throws {
        let active = try stack.redmineContext(context.site.id)
        XCTAssertEqual(active.site.redmine, context.site.redmine)
        XCTAssertEqual(try requireInstalledRedmine(active), original)
        XCTAssertTrue(entryIsMissing(active.restoreJournal))
        XCTAssertTrue(entryIsMissing(work))
        for part in RedmineRestoreSwap.Part.allCases {
            XCTAssertEqual(try String(contentsOf: part.folder(active).appending(path: "payload"), encoding: .utf8), "original")
        }
        _ = try stack.stopRedmine(id: context.site.id)
        // The fixture process exits immediately. Reaching it proves that the
        // ordinary start path admitted the restored journal and workspace.
        XCTAssertThrowsError(try stack.startRedmine(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))) {
            XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.supervisor-exit-code", "0"))
        }
        _ = try stack.stopRedmine(id: context.site.id)
    }

    private func redmineReleaseRow(_ version: String, _ sha: String) -> String {
        let name = "redmine-\(version).tar.gz"
        return #"|/2. redmine-\#(version) |/2. 2026-12-02 | "\#(name)":/releases/\#(name) | @\#(sha)@ |"#
    }

    private func releaseTestSoftware(_ settings: Settings, ruby: URL? = nil) throws {
        func executable(_ file: URL, _ script: String) throws {
            try directory(file.deletingLastPathComponent())
            try save("#!/bin/sh\n" + script + "\n", to: file)
            guard chmod(file.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        }
        let rubyBin = settings.formula("ruby").appending(path: "bin")
        if let ruby {
            try directory(rubyBin)
            for name in ["ruby", "bundle"] {
                try fs.createSymbolicLink(at: rubyBin.appending(path: name), withDestinationURL: ruby.appending(path: name))
            }
        } else {
            try executable(rubyBin.appending(path: "ruby"), #"if [ "$1" = "-v" ]; then echo 'ruby 4.0.10'; else echo 'Bundler version 4.0.0'; fi"#)
        }
        try executable(settings.maria.appending(path: "bin/mariadbd"), "echo 'mariadbd 11.8.10-MariaDB'")
        try executable(settings.httpd, "exit 0")
        let module = RedmineSoftware(settings: settings).apacheModules.appending(path: "mod_proxy_http.so")
        try directory(module.deletingLastPathComponent())
        try save("", to: module)
    }
}

private final class RedmineTestReleaseRequests: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var values: [String] { lock.withLock { paths } }
    func append(_ path: String) { lock.withLock { paths.append(path) } }
}

extension RedmineTests {
    func testLegacyGenerationsAreReadOnlyParentsAndCurrentCopiesTakePrecedence() throws {
        try withQuitSaveFixture { stack, context, _ in
            let store = RedmineGenerationStore(context: context)
            XCTAssertEqual(store.shared.path, context.settings.sharedRoot.appending(path: "redmine-backups/\(context.site.id)").path)
            XCTAssertEqual(try stack.redmineBackupFolder(id: context.site.id, creationID: context.creationId).path, store.shared.path)
            XCTAssertTrue(entryIsMissing(store.legacy))
            let oldIDs = try (1...3).map { revision in
                try Data("legacy revision \(revision)".utf8).write(to: context.files.data.appending(path: "ibdata1"))
                return try stack.saveRedmine(id: context.site.id).generation.id
            }
            try directory(store.legacy.deletingLastPathComponent())
            try fs.moveItem(at: store.shared, to: store.legacy)
            let lastLegacy = try XCTUnwrap(oldIDs.last)
            XCTAssertEqual(try store.sharedArchiveFolder(lastLegacy).path, store.legacy.path)
            let legacyHistory = stack.redmineSharedHistory(id: context.site.id, creationID: context.creationId)
            XCTAssertEqual(legacyHistory.generations.map(\.id), oldIDs)
            XCTAssertEqual(legacyHistory.legacyGenerationIDs, Set(oldIDs))
            XCTAssertThrowsError(try stack.publishRedmine(id: context.site.id, generation: lastLegacy))
            let legacyFiles = try fs.contentsOfDirectory(at: store.legacy, includingPropertiesForKeys: nil)
            let snapshot = try legacyFiles.map { file in
                (try fileDigest(file).sha256, try fs.attributesOfItem(atPath: file.path)[.modificationDate] as? Date)
            }

            var journal = try context.journal()
            journal.restoredGeneration = lastLegacy
            journal.restoredAt = Date()
            try writeRedmineJournal(journal, context: context)
            try stack.updateRedmineBackupSchedule { $0.keep = 1 }
            let first = try stack.saveRedmine(id: context.site.id)
            XCTAssertTrue(first.published)
            XCTAssertFalse(first.reused)
            XCTAssertEqual(first.generation.parent, lastLegacy)
            XCTAssertEqual(try store.sharedHistory().heads, [first.generation.id])

            try Data("current revision".utf8).write(to: context.files.data.appending(path: "ibdata1"))
            let second = try stack.saveRedmine(id: context.site.id)
            XCTAssertTrue(second.published)
            let pruned = try XCTUnwrap(RedmineSaveStatus.read(context).pruning)
            XCTAssertEqual(pruned.remaining, 1)
            XCTAssertEqual(pruned.removed, [first.generation.id])
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: store.legacy.path).sorted(),
                           legacyFiles.map(\.lastPathComponent).sorted())
            for (file, expected) in zip(legacyFiles, snapshot) {
                XCTAssertEqual(try fileDigest(file).sha256, expected.0)
                XCTAssertEqual(try fs.attributesOfItem(atPath: file.path)[.modificationDate] as? Date, expected.1)
            }

            for file in [store.metadata(store.legacy, lastLegacy), store.archive(store.legacy, lastLegacy)] {
                try fs.copyItem(at: file, to: store.shared.appending(path: file.lastPathComponent))
            }
            XCTAssertEqual(try store.sharedArchiveFolder(lastLegacy).path, store.shared.path)
            let mixed = stack.redmineSharedHistory(id: context.site.id, creationID: context.creationId)
            XCTAssertEqual(mixed.generations.map(\.id), oldIDs + [second.generation.id])
            XCTAssertEqual(mixed.legacyGenerationIDs, Set(oldIDs.dropLast()))
            XCTAssertEqual(mixed.heads, [second.generation.id])
        }
    }

    func testRunHistoryBoundsPermissionsCorruptionAndInterruption() throws {
        try withQuitSaveFixture { stack, context, _ in
            let file = RedmineRunHistory.url(context)
            let recorder = RedmineRunRecorder(context, trigger: .periodic, retry: 3)
            recorder.checkpoint()
            let first = try RedmineRunHistory.read(context)
            XCTAssertEqual(first.runs.first?.result, .interrupted)
            XCTAssertTrue(first.periodicExhausted)
            XCTAssertEqual(stack.redminePeriodicFailures([context.site.id])?[context.creationId]?.stage, .checking)
            recorder.checkpoint(.success)
            var history = try RedmineRunHistory.read(context)
            XCTAssertEqual(history.runs.count, 1)
            XCTAssertEqual(history.runs.first?.id, first.runs.first?.id)
            XCTAssertNil(history.periodicFailure)
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)

            let now = Date()
            history.lastLocalAt = now
            history.lastPublishedAt = now
            for index in 0..<55 {
                let date = now + Double(index)
                history.record(.init(id: UUID(), trigger: .manual, slot: nil, retry: 0,
                                     startedAt: date, endedAt: date, result: .failed))
            }
            XCTAssertEqual(history.runs.count, 50)
            XCTAssertEqual(history.runs.last?.startedAt, now + 5)
            let newest = history.runs[0].id
            let confirmation = RedmineRun.Confirmation(generationID: UUID(), at: now, rechecked: true)
            for index in history.runs.indices {
                history.runs[index].confirmations = Array(repeating: confirmation, count: 32)
            }
            let bytes = try history.encoded()
            XCTAssertLessThanOrEqual(bytes.count, 128 * 1024)
            XCTAssertLessThan(history.runs.count, 50)
            XCTAssertEqual(history.runs.first?.id, newest)
            XCTAssertEqual(history.lastPublishedAt, now)
            XCTAssertEqual(history.lastLocalAt, now)
            history.runs[0].confirmations = Array(repeating: confirmation, count: 1600)
            XCTAssertLessThanOrEqual(try history.encoded().count, 128 * 1024)
            XCTAssertEqual(history.runs.map(\.id), [newest])

            let damaged = Data("broken".utf8)
            try writeRedminePrivate(damaged, to: file)
            XCTAssertThrowsError(try RedmineRunHistory.read(context))
            XCTAssertNil(try stack.redmineStatusForDashboard(id: context.site.id).backupRuns)
            XCTAssertEqual(try Data(contentsOf: file), damaged)
            XCTAssertTrue(try stack.saveRedmine(id: context.site.id).published)
            let archived = try XCTUnwrap(fs.contentsOfDirectory(at: context.files.state, includingPropertiesForKeys: nil)
                .first { $0.lastPathComponent.hasPrefix("backup-runs.json.corrupt-") })
            XCTAssertEqual(try Data(contentsOf: archived), damaged)
            XCTAssertEqual(try RedmineRunHistory.read(context).runs.count, 1)
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        }
    }

    func testRunHistoryWriteFailureDoesNotBlockSave() throws {
        try withQuitSaveFixture { stack, context, _ in
            let file = RedmineRunHistory.url(context)
            try directory(file, privateAccess: true)
            let result = try stack.saveRedmine(id: context.site.id)
            XCTAssertTrue(result.published)
            XCTAssertNotNil(try RedmineSaveStatus.read(context).lastSuccessAt)
            try requireRedminePrivate(file, mode: 0o700, type: S_IFDIR)
        }
    }

    func testRunHistoryManualHandoffFailureAndPrivateFields() throws {
        try withQuitSaveFixture { stack, context, _ in
            let id = context.site.id
            var legacy = RedmineSaveStatus(creationID: context.creationId)
            legacy.lastSuccessAt = Date()
            try legacy.write(context)
            let initial = try stack.redmineStatusForDashboard(id: id)
            XCTAssertNil(initial.backupRuns?.lastAttemptAt)
            let saved = try stack.saveRedmine(id: id)
            let handoff = try stack.saveRedmine(id: id, handoffFrom: context.creationId)
            XCTAssertEqual(saved.generation.id, handoff.generation.id)
            let history = try RedmineRunHistory.read(context)
            XCTAssertEqual(history.runs.map(\.trigger), [.handoff, .manual])
            XCTAssertEqual(history.runs.map(\.reused), [true, false])
            XCTAssertEqual(history.runs.map(\.rechecked), [true, false])
            let latest = try XCTUnwrap(history.runs.first)
            XCTAssertEqual(latest.generationID, saved.generation.id)
            XCTAssertGreaterThan(try XCTUnwrap(latest.bytes), 0)
            XCTAssertLessThanOrEqual(try XCTUnwrap(latest.localAt), try XCTUnwrap(latest.publishedAt))
            XCTAssertEqual(latest.localAt, history.lastLocalAt)
            XCTAssertEqual(latest.publishedAt, history.lastPublishedAt)
            XCTAssertGreaterThan(latest.duration, 0)
            XCTAssertEqual(try stack.redmineStatusForDashboard(id: id, previousStatus: initial)
                .backupSourceMacs?[saved.generation.id], "Synthetic")

            var broken = stack
            try Data("changed".utf8).write(to: context.files.data.appending(path: "ibdata1"))
            broken.redmineSaveCapture = { _, _, _, _, _ in
                throw LocalWebError("/Users" + "/fixture-user/private.sql fixture-host password=SENSITIVE SELECT * FROM issues")
            }
            XCTAssertThrowsError(try broken.saveRedmine(id: id))
            let failed = try RedmineRunHistory.read(context)
            XCTAssertEqual(failed.runs.count, 3)
            XCTAssertEqual(failed.runs.first?.failureStage, .capture)
            XCTAssertEqual(failed.runs.first?.cause, .other)
            XCTAssertEqual(failed.runs.first?.result, .failed)
            XCTAssertEqual(failed.lastLocalAt, history.lastLocalAt)
            XCTAssertEqual(failed.lastPublishedAt, history.lastPublishedAt)
            let json = try String(contentsOf: RedmineRunHistory.url(context), encoding: .utf8)
            for fragment in ["Users", "fixture-user", "private.sql", "fixture-host", "password", "SENSITIVE", "SELECT", "Synthetic"] {
                XCTAssertFalse(json.contains(fragment))
            }
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            let row = try XCTUnwrap((object["runs"] as? [[String: Any]])?.first)
            let sample = try JSONSerialization.data(withJSONObject: row, options: .sortedKeys)
            print("Synthetic backup run:", String(decoding: sample, as: UTF8.self))
        }
    }

    func testPeriodicPublicationFailureSurvivesRestartAndExplicitPublish() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let id = context.site.id
            let store = RedmineGenerationStore(context: context)
            let saved = try stack.saveRedmine(id: id, quitting: true)
            let success = try RedmineSaveStatus.read(context).lastSuccessAt
            let before = try RedmineRunHistory.read(context)
            XCTAssertEqual(before.runs.first?.trigger, .quit)
            XCTAssertEqual(chmod(store.shared.path, 0o500), 0)
            defer { _ = chmod(store.shared.path, 0o700) }
            let failed = try periodicFixtureSave(stack, context, revision: 2)
            XCTAssertFalse(failed.published)
            XCTAssertNotEqual(failed.generation.id, saved.generation.id)
            let reopened = LocalStack(home: stack.home, redmineOnly: true)
            let status = try reopened.redmineStatusForDashboard(id: id)
            let history = try XCTUnwrap(status.backupRuns)
            XCTAssertEqual(history.runs.map(\.trigger), [.periodic, .quit])
            XCTAssertEqual(history.runs.first?.result, .savedNotPublished)
            XCTAssertEqual(history.runs.first?.cause, .permission)
            XCTAssertNotNil(history.runs.first?.localAt)
            XCTAssertNil(history.runs.first?.publishedAt)
            XCTAssertEqual(history.lastPublishedAt, before.lastPublishedAt)
            XCTAssertEqual(status.pendingGenerations.map(\.id), [failed.generation.id])
            XCTAssertEqual(reopened.redminePeriodicFailures([id])?[context.creationId]?.stage, .publication)
            XCTAssertEqual(chmod(store.shared.path, 0o700), 0)
            _ = try reopened.publishRedmine(id: id)
            let refreshed = try reopened.redmineStatusForDashboard(id: id, previousStatus: status)
            XCTAssertTrue(refreshed.pendingGenerations.isEmpty)
            XCTAssertEqual(refreshed.saveStatus?.lastSuccessAt, success)
            let published = try XCTUnwrap(refreshed.backupRuns)
            XCTAssertEqual(published.runs.map(\.trigger), [.publish, .periodic, .quit])
            XCTAssertEqual(published.runs.first?.result, .success)
            XCTAssertEqual(published.runs.first?.generationID, failed.generation.id)
            XCTAssertEqual(published.lastLocalAt, history.lastLocalAt)
            XCTAssertGreaterThan(try XCTUnwrap(published.lastPublishedAt), try XCTUnwrap(before.lastPublishedAt))
            XCTAssertEqual(published.periodicFailure, .publication)
            _ = try reopened.publishRedmine(id: id, generation: saved.generation.id)
            XCTAssertEqual(try RedmineRunHistory.read(context).runs.first?.rechecked, true)
        }
    }

    func testStoppedSiteSkipsAutomaticSavesAndManualSaveCanReuse() throws {
        try withQuitSaveFixture { stack, context, probe in
            let parent = context.files.root.deletingLastPathComponent()
            try Data().write(to: parent.appending(path: ".DS_Store"))
            try Data().write(to: parent.appending(path: "regular-file"))
            XCTAssertEqual(try stack.redmineQuitCandidates().map(\.id), [context.site.id])

            XCTAssertTrue(try stack.redmineBackupScheduleSites().isEmpty)
            XCTAssertNil(try stack.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
                                                           lastSuccess: nil, fullGeneration: UUID()))
            var skipped: [String] = []
            XCTAssertTrue(try stack.saveRedmineForQuit { event in
                if case .redmine(let id, _, .skippedStopped) = event { skipped.append(id) }
            }.isEmpty)
            XCTAssertEqual(skipped, [context.site.id])
            XCTAssertTrue(probe.captures.isEmpty)
            XCTAssertTrue(entryIsMissing(context.temporaryBackupDB))
            XCTAssertNil(try RedmineSaveStatus.read(context).lastSuccessAt)
            XCTAssertTrue(try RedmineRunHistory.read(context).runs.isEmpty)

            let first = try stack.saveRedmine(id: context.site.id)
            XCTAssertFalse(first.reused)
            XCTAssertTrue(first.published)
            XCTAssertEqual(first.databaseRunning, false)
            XCTAssertEqual(probe.captures, [nil])
            let unchanged = try stack.saveRedmine(id: context.site.id)
            XCTAssertEqual(unchanged.generation, first.generation)
            XCTAssertTrue(unchanged.reused)
            XCTAssertEqual(probe.captures, [nil], "The stopped fingerprint must avoid opening MariaDB")

            let data = context.files.data.appending(path: "ibdata1")
            try Data("changed data".utf8).write(to: data)
            let modified = try stack.saveRedmine(id: context.site.id)
            XCTAssertFalse(modified.reused)
            XCTAssertNotEqual(modified.generation.id, first.generation.id)
            XCTAssertEqual(probe.captures, [nil, nil])

            let store = RedmineGenerationStore(context: context)
            let local = try XCTUnwrap(store.localArchive(modified.generation.id))
            try Data("broken archive".utf8).write(to: store.archive(local.folder, modified.generation.id))
            let repaired = try stack.saveRedmine(id: context.site.id)
            XCTAssertFalse(repaired.reused)
            XCTAssertNotEqual(repaired.generation.id, modified.generation.id)
            XCTAssertEqual(probe.captures, [nil, nil, nil])
            XCTAssertNotNil(try store.localArchive(repaired.generation.id))
            XCTAssertEqual(try store.localRecords(in: store.retained, pending: true).map(\.generation.id), [repaired.generation.id])
            XCTAssertEqual(try store.sharedHistory().heads, [repaired.generation.id])
        }
    }

    func testQuitSaveCapturesRunningSiteAndReusesMatchingContent() throws {
        try withQuitSaveFixture { stack, context, probe in
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: context)
            let first = try stack.saveRedmine(id: context.site.id, quitting: true)
            let second = try stack.saveRedmine(id: context.site.id, quitting: true)
            XCTAssertTrue(first.published)
            XCTAssertEqual(second.generation, first.generation)
            XCTAssertTrue(second.reused)
            XCTAssertEqual(second.databaseRunning, true)
            XCTAssertEqual(probe.captures, [.full, .full])
            var journal = try context.journal()
            journal.restoredGeneration = first.generation.id
            journal.restoredAt = Date()
            try writeRedmineJournal(journal, context: context)
            let afterRestore = try stack.saveRedmine(id: context.site.id, quitting: true)
            XCTAssertTrue(afterRestore.reused)
            XCTAssertEqual(afterRestore.generation, first.generation)
            XCTAssertEqual(probe.captures, [.full, .full, .full])
            XCTAssertTrue(supervisor.isRunning)
        }
    }

    func testQuitSaveReportsLocalAndPublicationFailuresSeparately() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let first = try stack.saveRedmine(id: context.site.id, quitting: true)
            let store = RedmineGenerationStore(context: context)
            let shared = store.shared
            XCTAssertEqual(chmod(shared.path, 0o500), 0)
            defer { _ = chmod(shared.path, 0o700) }
            let data = context.files.data.appending(path: "ibdata1")
            try Data("new rows".utf8).write(to: data)
            var failed: RedmineSaveResult?
            XCTAssertThrowsError(try stack.saveRedmineForQuit { event in
                if case .redmine(_, _, .failed(_, let result)) = event { failed = result }
            })
            let pending = try XCTUnwrap(failed)
            XCTAssertFalse(pending.published)
            XCTAssertEqual(pending.publicationError, POSIXError(.EACCES).localizedDescription)
            XCTAssertNotNil(try store.localArchive(first.generation.id))
            XCTAssertNotNil(try store.localArchive(pending.generation.id))
            let status = try RedmineSaveStatus.read(context)
            XCTAssertNotNil(status.lastFailureReason)
            XCTAssertNotNil(status.lastSuccessAt)

            XCTAssertEqual(chmod(shared.path, 0o700), 0)
            let recovered = try stack.saveRedmine(id: context.site.id, quitting: true)
            XCTAssertTrue(recovered.published)
            XCTAssertTrue(recovered.reused)
            XCTAssertEqual(recovered.generation, pending.generation)

            try Data("newer rows".utf8).write(to: data)
            var broken = stack
            broken.redmineSaveCapture = { _, _, _, _, _ in throw CreationMismatch() }
            var hadLocalFailure = false
            XCTAssertThrowsError(try broken.saveRedmineForQuit { event in
                if case .redmine(_, _, .failed(_, nil)) = event { hadLocalFailure = true }
            })
            XCTAssertTrue(hadLocalFailure)
            XCTAssertNotNil(try store.localArchive(recovered.generation.id))
            XCTAssertTrue(try store.localRecords(in: store.pending, pending: true).isEmpty)
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: context.files.root.path).allSatisfy { !$0.hasPrefix(".work-") })
            XCTAssertEqual(try Data(contentsOf: data), Data("newer rows".utf8))
            XCTAssertNil(try RedmineSaveStatus.read(context).lastResult)
        }
    }

    func testUnsupportedObjectsFailManualQuitAndPeriodicSavesAndPreserveGeneration() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let saved = try stack.saveRedmine(id: context.site.id, quitting: true)
            let store = RedmineGenerationStore(context: context)
            let record = try store.read(store.shared, saved.generation.id)
            var blocked = stack
            blocked.redmineSaveCapture = { _, _, _, _, _ in
                try requireSupportedRedmineBackupObjects(CommandResult(code: 0, text: "1\t2\t3\t4\n"))
                throw CreationMismatch()
            }
            let reason = coreText("redmine.backup-unsupported-objects", "1", "2", "3", "4")
            let success = try RedmineSaveStatus.read(context).lastSuccessAt
            for save in [
                { _ = try blocked.saveRedmine(id: context.site.id) },
                { _ = try blocked.saveRedmine(id: context.site.id, quitting: true) },
                { _ = try blocked.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
                    lastSuccess: success, fullGeneration: XCTUnwrap(stack.redmineBackupFullGeneration(context))) },
            ] {
                XCTAssertThrowsError(try save()) { XCTAssertEqual($0.localizedDescription, reason) }
                let status = try RedmineSaveStatus.read(context)
                XCTAssertEqual(status.lastFailureReason, reason)
                XCTAssertEqual(status.lastSuccessAt, success)
                XCTAssertEqual(try store.sharedHistory().generations.map(\.id), [saved.generation.id])
                try record.archive.verify(store.archive(store.shared, saved.generation.id))
                XCTAssertTrue(try store.localRecords(in: store.pending, pending: true).isEmpty)
            }
            XCTAssertNoThrow(try requireSupportedRedmineBackupObjects(CommandResult(code: 0, text: "0\t0\t0\t0\n")))
            XCTAssertThrowsError(try requireSupportedRedmineBackupObjects(CommandResult(code: 0, text: "0\t0\tbad\t0\t0\n")))
        }
    }

    func testQuitSaveWaitsForManualCaptureAndCapturesAgain() throws {
        let entered = DispatchSemaphore(value: 0)
        let release = DispatchSemaphore(value: 0)
        let probe = RedmineQuitCaptureProbe(entered: entered, release: release)
        try withQuitSaveFixture(probe: probe) { stack, context, _ in
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: context)
            let manualDone = DispatchSemaphore(value: 0)
            let quitDone = DispatchSemaphore(value: 0)
            let results = RedmineQuitTestResults()
            DispatchQueue.global().async {
                results.setManual(Result { try stack.saveRedmine(id: context.site.id) })
                manualDone.signal()
            }
            defer {
                release.signal()
                _ = manualDone.wait(timeout: .now() + 15)
                _ = quitDone.wait(timeout: .now() + 15)
            }
            XCTAssertEqual(entered.wait(timeout: .now() + 10), .success)
            XCTAssertNil(try stack.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
                                                           lastSuccess: nil, fullGeneration: UUID()))
            DispatchQueue.global().async {
                results.setQuit(Result { try stack.saveRedmineForQuit { _ in } })
                quitDone.signal()
            }
            XCTAssertEqual(quitDone.wait(timeout: .now() + .milliseconds(150)), .timedOut)
            try Data("written before quit".utf8).write(to: context.files.data.appending(path: "ibdata1"))
            release.signal()
            guard manualDone.wait(timeout: .now() + 15) == .success,
                  quitDone.wait(timeout: .now() + 15) == .success else { return XCTFail("Save did not finish") }
            // Replenish the completion signals for the error-path cleanup.
            manualDone.signal()
            quitDone.signal()
            let earlier = try XCTUnwrap(results.manual).get()
            try XCTUnwrap(results.quit).get()
            let latest = try XCTUnwrap(RedmineSaveStatus.read(context).lastResult)
            XCTAssertNotEqual(earlier.generation.id, latest.generation.id)
            XCTAssertEqual(latest.generation.parent, earlier.generation.id)
            XCTAssertEqual(probe.captures, [.full, .full])
        }
    }

    func testFirstBackupAcrossCreationImportsAndRestores() throws {
        enum Source: CaseIterable { case newSite, hyperV, localWebStack, sameMac, anotherMac, noHistory }
        let start = try Date("2026-12-14T01:00:00Z", strategy: .iso8601)
        for source in Source.allCases {
            try withQuitSaveFixture(running: true) { stack, context, _ in
                let id = context.site.id
                var journal = try context.journal()
                if source != .noHistory { journal.installedAt = start - 7200 }
                if source == .sameMac || source == .anotherMac {
                    journal.restoredGeneration = UUID()
                    journal.restoredAt = start - 60
                }
                try writeRedmineJournal(journal, context: context)
                if source == .sameMac {
                    try RedmineSaveStatus(lastSuccessAt: start - 120, creationID: context.creationId).write(context)
                }
                if source == .sameMac || source == .localWebStack {
                    // Same UUID after restore, new UUID after importing an older installation.
                    let stale = RedmineBackupBaseline(schema: 1, creationID: source == .sameMac ? context.creationId : UUID(),
                        dataChangedAt: start - 7200, firstConfirmedAt: start - 7000)
                    try writeRedminePrivate(JSONEncoder().encode(stale), to: RedmineBackupBaseline.url(context))
                }
                func poll(_ seconds: TimeInterval) throws -> RedminePeriodicSnapshot {
                    let clock = RedmineScheduleClock(now: { start + seconds }, zone: { .gmt }, elapsed: { 300 + seconds })
                    return try LocalStack(home: stack.home, redmineOnly: true).redminePeriodicSnapshot(clock: clock, started: 0)
                }
                let first = try poll(0)
                let timing = try XCTUnwrap(first.sites[id]?.timing)
                XCTAssertEqual(timing.origin, start, "\(source)")
                XCTAssertEqual(timing.firstSince, journal.dataChangedAt)
                var deadline = RedmineBackupDeadline()
                deadline.observe(timing)
                XCTAssertEqual(deadline.next(first.schedule, started: 300), 300 + 86400)
                try RedmineSaveStatus.read(context).write(context) // Older supervisor rewrites status.
                XCTAssertEqual(try poll(60).sites[id]?.timing, timing)
                try stack.updateRedmineBackupSchedule(now: { start + 120 }) {
                    $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
                }
                XCTAssertEqual(try poll(3599).decisions[id]?.next, start + 3600)
                XCTAssertNil(try poll(3599).decisions[id]?.ticket)
                XCTAssertEqual(try poll(3600).decisions[id]?.ticket?.occurrence.date, start + 3600)
                XCTAssertTrue(try RedmineRunHistory.read(context).runs.isEmpty)
                XCTAssertEqual(try RedmineSaveStatus.read(context).lastSuccessAt, source == .sameMac ? start - 120 : nil)
            }
        }
    }

    func testFirstBackupSettingChangesAndLockedRecheck() throws {
        let start = try Date("2026-12-14T01:00:00Z", strategy: .iso8601)
        try withQuitSaveFixture(running: true) { stack, context, probe in
            let id = context.site.id
            func clock(_ seconds: TimeInterval) -> RedmineScheduleClock {
                .init(now: { start + seconds }, zone: { .gmt }, elapsed: { 300 + seconds })
            }
            func poll(_ seconds: TimeInterval) throws -> RedminePeriodicSnapshot {
                try stack.redminePeriodicSnapshot(clock: clock(seconds), started: 0)
            }
            var deadline = RedmineBackupDeadline()
            func next(_ seconds: TimeInterval) throws -> Date? {
                let snapshot = try poll(seconds)
                let timing = try XCTUnwrap(snapshot.sites[id]?.timing)
                deadline.observe(timing)
                return deadline.next(snapshot.schedule, started: 300).map { start + ($0 - 300) }
            }
            try stack.updateRedmineBackupSchedule(now: { start }) { $0.enabled = false }
            XCTAssertNil(try next(0))
            try stack.updateRedmineBackupSchedule(now: { start + 60 }) { $0.enabled = true }
            XCTAssertEqual(try next(60), start + 86400)
            try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            XCTAssertEqual(try next(1799), start + 1800)
            let due = try XCTUnwrap(poll(1800).sites[id])
            func staleSave() throws -> RedmineSaveResult? {
                try stack.saveRedminePeriodically(id: id, creationID: context.creationId, lastSuccess: nil,
                    fullGeneration: due.fullGeneration, timing: XCTUnwrap(due.timing), clock: clock(1801))
            }
            try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 7200 }
            XCTAssertNil(try staleSave())
            XCTAssertEqual(try next(1801), start + 7200)
            try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            let file = RedmineBackupBaseline.url(context)
            let original = try Data(contentsOf: file)
            try removeRedmineRecord(file)
            XCTAssertNil(try staleSave())
            XCTAssertTrue(probe.captures.isEmpty)
            try writeRedminePrivate(original, to: file)
            try stack.updateRedmineBackupSchedule(now: { start + 1802 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            XCTAssertEqual(try poll(1802).decisions[id]?.next, start + 3600)
            try stack.updateRedmineBackupSchedule(now: { start + 1803 }) { $0.enabled = false }
            XCTAssertNil(try poll(3600).decisions[id]?.next)
            try stack.updateRedmineBackupSchedule(now: { start + 3601 }) { $0.enabled = true }
            XCTAssertEqual(try poll(3601).decisions[id]?.next, start + 90000)
            try stack.updateRedmineBackupSchedule(now: { start + 3602 }) {
                $0.calendar = nil
                $0.intervalSeconds = 7200
            }
            XCTAssertEqual(try next(3602), start + 7200)
        }
    }

    func testFirstBackupRestartRecoveryAndExistingSuccess() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        for calendar in [false, true] {
            try withQuitSaveFixture(running: true) { stack, context, _ in
                let id = context.site.id
                let schedule = try stack.updateRedmineBackupSchedule(now: { due - 7200 }) {
                    if calendar { $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily) }
                    else { $0.intervalSeconds = 3600 }
                }
                var grace = RedmineBackupStartupGrace()
                func check(_ offset: TimeInterval, launch: TimeInterval, expected: TimeInterval) throws {
                    let clock = RedmineScheduleClock(now: { due + offset }, zone: { .gmt }, elapsed: { 7200 + offset })
                    let snapshot = try LocalStack(home: stack.home, redmineOnly: true)
                        .redminePeriodicSnapshot(clock: clock, started: 7200 + launch)
                    let site = try XCTUnwrap(snapshot.sites[id])
                    let waiting = grace.observe(snapshot.sites, clock: clock)[id]
                    var deadline = RedmineBackupDeadline()
                    deadline.observe(try XCTUnwrap(site.timing))
                    let next = calendar ? snapshot.decisions[id]?.next : deadline.next(schedule, started: 7200 + launch).map { due + ($0 - 7200) }
                    XCTAssertEqual(max(try XCTUnwrap(next), waiting ?? .distantPast, clock.now()), due + expected)
                    if offset == expected, calendar {
                        XCTAssertEqual(snapshot.decisions[id]?.ticket?.occurrence.date, due)
                    }
                }
                try check(-3600, launch: -3600, expected: 0)
                grace = RedmineBackupStartupGrace() // GUI restart, same service generation
                try check(-120, launch: -120, expected: 0)
                let ack = try XCTUnwrap(context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck))
                for offset in [-30.0, 10] { // Service restart, then automatic recovery between polls.
                    try context.publishScope(.init(site: id, creationId: context.creationId, generation: UUID(),
                        scope: .full, supervisor: ack.supervisor, database: ack.database))
                    try check(offset, launch: -120, expected: offset + 60)
                }
                try check(70, launch: -120, expected: 70)
                try RedmineSaveStatus(lastSuccessAt: due - 86400, creationID: context.creationId).write(context)
                grace = RedmineBackupStartupGrace()
                try check(100, launch: 100, expected: 160)
                try check(160, launch: 100, expected: 160)
                if !calendar {
                    try RedmineSaveStatus(lastSuccessAt: due - 10, creationID: context.creationId).write(context)
                    try check(170, launch: 100, expected: 3590)
                }
            }
        }
    }

    func testFirstBackupRejectsFutureAndDamagedState() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let now = Date(timeIntervalSince1970: 1700000000)
            let id = context.site.id
            func poll(_ offset: TimeInterval) throws -> RedminePeriodicSnapshot {
                try stack.redminePeriodicSnapshot(clock: .init(now: { now + offset }), started: 0)
            }
            let file = RedmineBackupBaseline.url(context)
            XCTAssertTrue(try poll(300).warnings.isEmpty)
            XCTAssertNotNil(try poll(0).warnings[id])
            XCTAssertEqual(try poll(1).sites[id]?.timing?.origin, now)
            try writeRedminePrivate(Data("broken".utf8), to: file)
            XCTAssertNotNil(try poll(2).warnings[id])
            XCTAssertEqual(try poll(3).sites[id]?.timing?.origin, now + 2)
            try RedmineSaveStatus(lastSuccessAt: now + 500, creationID: context.creationId).write(context)
            XCTAssertNotNil(try poll(4).warnings[id])
            XCTAssertEqual(try poll(5).sites[id]?.timing?.origin, now + 4)
            XCTAssertEqual(try RedmineSaveStatus.read(context).lastSuccessAt, now + 500)
            try removeRedmineRecord(file)
            try directory(file, privateAccess: true)
            for offset in [6.0, 7] {
                let blocked = try poll(offset)
                XCTAssertNil(blocked.sites[id])
                XCTAssertNotNil(blocked.warnings[id])
            }
        }
    }

    func testFirstBackupAfterStoppedImportSkipsPastCalendarSlot() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        try withQuitSaveFixture { stack, context, _ in
            try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            let file = context.files.state.appending(path: "backup-baseline.json")
            func poll(_ time: Date) throws -> RedminePeriodicSnapshot {
                try stack.redminePeriodicSnapshot(clock: .init(now: { time }, zone: { .gmt }, elapsed: { 300 }), started: 0)
            }
            XCTAssertTrue(try poll(due - 90).sites.isEmpty)
            XCTAssertTrue(entryIsMissing(file))
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: context)
            for time in [due + 1, due + 61] {
                let decision = try XCTUnwrap(poll(time).decisions[context.site.id])
                XCTAssertNil(decision.ticket)
                XCTAssertEqual(decision.next, due + 86400)
            }
            XCTAssertNoThrow(try requireRedminePrivate(file, mode: 0o600, type: S_IFREG))
            XCTAssertNil(try RedmineSaveStatus.read(context).lastSuccessAt)
            XCTAssertTrue(try RedmineRunHistory.read(context).runs.isEmpty)
        }
    }

    private func prepareBackupTools(_ context: RedmineContext) throws {
        let ruby = RedmineSoftware(settings: context.settings).ruby
        let dump = context.settings.maria.appending(path: "bin/mariadb-dump")
        for tool in [ruby, dump] { try directory(tool.deletingLastPathComponent(), privateAccess: true) }
        try save("""
            #!/bin/sh
            if [ "$1" = "-v" ]; then echo 'ruby 4.0.10'; exit; fi
            if [ "$2" = "--version" ]; then echo 'Bundler version 4.0.0'; exit; fi
            echo 'LOCALREDMINE_BACKUP={"options":{"production":{"sudo_mode":false}},"plugins":{},"requiresKey":false}'
            """, to: ruby)
        try save("#!/bin/sh\n[ \"$1\" = --no-defaults ] && [ \"$2\" = --version ]\n", to: dump)
        for tool in [ruby, dump] { XCTAssertEqual(chmod(tool.path, 0o700), 0) }
    }

    func testBackupPreparationRechecksEveryRuntimeInput() throws {
        try withQuitSaveFixture { _, context, _ in
            try prepareBackupTools(context)
            let config = try RedmineConfiguration(context: context, journal: context.journal())
            let termination = RedmineTermination(handleSignals: false)
            let inputs = [context.app.appending(path: "config/initializers/example.rb"),
                          context.app.appending(path: "plugins/example/init.rb"),
                          context.app.appending(path: "Gemfile"), context.app.appending(path: "Gemfile.lock"),
                          context.cipherKey, context.restoredOptions, context.secrets.appending(path: "rails"),
                          context.secrets.appending(path: "app"), config.bundleConfig.appending(path: "config")]
            for input in inputs {
                try directory(input.deletingLastPathComponent(), privateAccess: true)
                try writeRedminePrivate(Data("one".utf8), to: input)
            }
            func prepare() throws -> RedmineBackupPreparation {
                try RedmineBackupPreparation(config, termination: termination)
            }
            let prepared = try prepare()
            XCTAssertEqual(prepared.versions.ruby, "4.0.10")
            XCTAssertEqual(prepared.versions.bundler, "4.0.0")
            var loads = 0
            func resolve(_ value: RedmineBackupPreparation) throws -> RedmineRuntimeConfiguration {
                try value.resolve(config, termination: termination) {
                    loads += 1
                    return .init(options: .init(production: ["sudo_mode": true]), plugins: ["new": "1"], requiresKey: true)
                }
            }
            XCTAssertFalse(try resolve(prepared).requiresKey)
            XCTAssertEqual(loads, 0)
            for input in inputs {
                let before = try prepare()
                try writeRedminePrivate(Data("two".utf8), to: input)
                XCTAssertTrue(try resolve(before).requiresKey, input.lastPathComponent)
            }
            XCTAssertEqual(loads, inputs.count)
            let beforeLink = try prepare()
            try fs.createSymbolicLink(at: context.app.appending(path: "Gemfile.local"), withDestinationURL: inputs[2])
            XCTAssertTrue(try resolve(beforeLink).requiresKey)
            XCTAssertTrue(try resolve(prepare()).requiresKey)
            XCTAssertEqual(loads, inputs.count + 2)
        }
    }

    func testBackupPreparationPreservesContentDigestAndManifest() throws {
        try withQuitSaveFixture { _, context, _ in
            try prepareBackupTools(context)
            let config = try RedmineConfiguration(context: context, journal: context.journal())
            let termination = RedmineTermination(handleSignals: false)
            let prepared = try RedmineBackupPreparation(config, termination: termination)
            let generation = RedmineGeneration(context, parent: nil)
            let work = context.files.root
            let sql = work.appending(path: "dump.sql"), rows = work.appending(path: "rows")
            try save("SELECT 1;\n-- Dump completed on 2026-12-14 02:00:00\n", to: sql)
            let hash = try RedminePayload(context.attachments.appending(path: "example.bin")).sha256
            try save("6578616D706C652E62696E\t3\t\(hash)\n", to: rows)
            let archive = work.appending(path: "fixed.tar.gz")
            try RedmineArchive.pack(["."], in: context.attachments, to: archive)
            func finish(_ preparation: RedmineBackupPreparation?) throws -> RedmineBackupManifest {
                let contents = work.appending(path: UUID().uuidString)
                try directory(contents, privateAccess: true)
                try fs.copyItem(at: archive, to: contents.appending(path: "files.tar.gz"))
                let snapshot = RedmineAttachmentSnapshot(root: contents.appending(path: "replay"),
                                                          paths: ["example.bin"], packed: true)
                let runtime = try preparation?.resolve(config, termination: termination) {
                    XCTFail("Unchanged inputs should reuse the prepared settings")
                    throw CreationMismatch()
                } ?? redmineRuntimeConfiguration(config, termination: termination)
                let capture = RedmineCapture(sql: sql, rows: rows, counts: ["attachments": 1], runtime: runtime,
                    attachments: snapshot, versions: .init(redmine: config.journal.version,
                        ruby: preparation?.versions.ruby ?? "4.0.10", mariaDB: "11.8.10",
                        bundler: preparation?.versions.bundler ?? "4.0.0", application: LocalStack.version),
                    charset: "utf8mb4", collation: "utf8mb4_unicode_ci", distributionSHA256: try XCTUnwrap(config.journal.distribution).sha256)
                return try capture.finish(config, generation: generation, contents: contents, termination: termination).0
            }
            let original = try finish(nil), optimized = try finish(prepared)
            XCTAssertNotNil(original.contentDigest)
            XCTAssertEqual(original.contentDigest, optimized.contentDigest)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            XCTAssertEqual(try encoder.encode(original), try encoder.encode(optimized))
        }
    }

    func testBackupPreparationFailureNeverEntersPauseWindow() throws {
        try withQuitSaveFixture(running: true) { fixture, context, _ in
            var stack = fixture
            stack.redmineSaveCapture = nil
            // A sentinel and an unusable request path catch entry into the pause window without a timeout.
            try writeRedminePrivate(Data("old".utf8), to: context.backupReady)
            try directory(context.backupRequest, privateAccess: true)
            func check(_ reason: String) {
                XCTAssertThrowsError(try stack.saveRedmine(id: context.site.id)) {
                    XCTAssertEqual($0.localizedDescription, coreText(reason))
                }
                XCTAssertEqual(try Data(contentsOf: context.backupReady), Data("old".utf8))
                XCTAssertNotNil(stack.redmineBackupFullGeneration(context))
            }
            check("redmine.backup-versions-unavailable")
            try prepareBackupTools(context)
            let dump = context.settings.maria.appending(path: "bin/mariadb-dump")
            try save("#!/bin/sh\nexit 1\n", to: dump)
            XCTAssertEqual(chmod(dump.path, 0o700), 0)
            check("redmine.database-dump-failed")
            try prepareBackupTools(context)
            let ruby = RedmineSoftware(settings: context.settings).ruby
            let script = try String(contentsOf: ruby, encoding: .utf8)
            try save(script.replacingOccurrences(of: "LOCALREDMINE_BACKUP=", with: "INVALID="), to: ruby)
            XCTAssertEqual(chmod(ruby.path, 0o700), 0)
            check("redmine.backup-configuration-unavailable")
        }
    }

    func testPeriodicStartupGracePreservesOverdueIntervalAndCalendar() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        for calendar in [false, true] {
            try withQuitSaveFixture(running: true) { stack, context, probe in
                let id = context.site.id
                let schedule = try stack.updateRedmineBackupSchedule(now: { due - 300 }) {
                    if calendar {
                        $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
                    } else { $0.intervalSeconds = 60 }
                }
                func clock(_ offset: TimeInterval) -> RedmineScheduleClock {
                    .init(now: { due + offset }, zone: { .gmt }, elapsed: { 300 + offset })
                }
                // Observe the calendar before the occurrence, with the app grace already over.
                _ = try stack.redminePeriodicSnapshot(clock: clock(-1), started: 0)
                var grace = RedmineBackupStartupGrace()
                var deadline = RedmineBackupDeadline()
                var original: RedmineCalendarTicket?
                for offset: TimeInterval in [0, 3, 59.9, 60] {
                    let time = clock(offset)
                    let snapshot = try stack.redminePeriodicSnapshot(clock: time, started: 0)
                    let site = try XCTUnwrap(snapshot.sites[id])
                    let ticket = snapshot.decisions[id]?.ticket
                    if calendar {
                        if offset == 0 { original = try XCTUnwrap(ticket) }
                        XCTAssertEqual(ticket, original)
                        XCTAssertEqual(ticket?.occurrence.date, due)
                    } else {
                        deadline.observe(try XCTUnwrap(site.timing))
                        XCTAssertEqual(deadline.next(schedule, started: 0), 359)
                    }
                    let waiting = grace.observe(snapshot.sites, clock: time)
                    if offset < 60 {
                        XCTAssertEqual(waiting[id], due + 60)
                        XCTAssertTrue(probe.captures.isEmpty)
                    } else {
                        XCTAssertNil(waiting[id])
                        let saved = try stack.saveRedminePeriodically(id: id, creationID: site.status.siteCreationID,
                            lastSuccess: site.status.lastSuccessAt, fullGeneration: site.fullGeneration, ticket: ticket, clock: time, started: 0)
                        XCTAssertTrue(try XCTUnwrap(saved).published)
                    }
                }
                XCTAssertEqual(probe.captures, [.full])
                if calendar { XCTAssertEqual(try RedmineCalendarState.read(context)?.processedThrough, "2026-12-14") }
            }
        }
    }

    func testStartupGraceIsIndependentAndRestartsWithFullScope() {
        let status = RedmineSaveStatus(creationID: UUID())
        let first = RedminePeriodicSite(status: status, fullGeneration: UUID())
        let other = RedminePeriodicSite(status: .init(creationID: UUID()), fullGeneration: UUID())
        let restarted = RedminePeriodicSite(status: status, fullGeneration: UUID())
        var grace = RedmineBackupStartupGrace()
        func waiting(_ sites: [String: RedminePeriodicSite], _ elapsed: TimeInterval) -> Set<String> {
            // Wall time is fixed. Only monotonic elapsed time releases the grace period.
            Set(grace.observe(sites, clock: .init(now: { .distantPast }, elapsed: { elapsed })).keys)
        }
        XCTAssertEqual(waiting(["a": first], 100), ["a"])
        XCTAssertEqual(waiting(["a": first, "b": other], 160), ["b"])
        XCTAssertEqual(waiting(["a": restarted, "b": other], 220), ["a"])
        XCTAssertEqual(waiting(["b": other], 221), [])
        XCTAssertEqual(waiting(["a": restarted], 350), ["a"])
    }

    func testPeriodicSaveDefersWhenFullGenerationChangesUnderLock() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        for calendar in [false, true] {
            try withQuitSaveFixture(running: true) { stack, context, probe in
                let id = context.site.id
                try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                    if calendar { $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [1]) }
                    else { $0.intervalSeconds = 60 }
                }
                func clock(_ offset: TimeInterval) -> RedmineScheduleClock {
                    .init(now: { due + offset }, zone: { .gmt }, elapsed: { 120 + offset })
                }
                var grace = RedmineBackupStartupGrace()
                let initial = try stack.redminePeriodicSnapshot(clock: clock(-60), started: 0)
                XCTAssertEqual(grace.observe(initial.sites, clock: clock(-60))[id], due)
                let ready = try stack.redminePeriodicSnapshot(clock: clock(0), started: 0)
                XCTAssertNil(grace.observe(ready.sites, clock: clock(0))[id])
                let old = try XCTUnwrap(ready.sites[id])
                let ack = try XCTUnwrap(context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck))
                try context.publishScope(.init(site: id, creationId: context.creationId, generation: UUID(),
                                               scope: .full, supervisor: ack.supervisor, database: ack.database))
                XCTAssertNil(try stack.saveRedminePeriodically(id: id, creationID: context.creationId, lastSuccess: nil,
                    fullGeneration: old.fullGeneration, ticket: ready.decisions[id]?.ticket, clock: clock(0)))
                XCTAssertTrue(probe.captures.isEmpty)
                XCTAssertTrue(try RedmineRunHistory.read(context).runs.isEmpty)
                let fresh = try stack.redminePeriodicSnapshot(clock: clock(1), started: 0)
                XCTAssertEqual(grace.observe(fresh.sites, clock: clock(1))[id], due + 61)
                XCTAssertEqual(fresh.decisions[id]?.ticket, ready.decisions[id]?.ticket)
                if calendar { XCTAssertEqual(fresh.decisions[id]?.ticket?.attempt, 1) }
            }
        }
    }

    func testPeriodicSaveRechecksFullGenerationImmediatelyBeforeBackupRequest() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        for calendar in [false, true] {
            try withQuitSaveFixture(running: true) { fixture, context, _ in
                var stack = fixture
                try prepareBackupTools(context)
                stack.redmineSaveCapture = nil // Exercise the actual request path with a synthetic supervisor.
                let id = context.site.id
                try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                    if calendar { $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [1]) }
                    else { $0.intervalSeconds = 60 }
                }
                let clock = RedmineScheduleClock(now: { due }, zone: { .gmt }, elapsed: { 120 })
                let ready = try stack.redminePeriodicSnapshot(clock: clock, started: 0)
                let generation = try XCTUnwrap(ready.sites[id]?.fullGeneration)
                let ticket = ready.decisions[id]?.ticket
                XCTAssertEqual(ticket != nil, calendar)
                let ack = try XCTUnwrap(context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck))
                let replacement = UUID()
                // The request lock protects removal of the old ready file and the final check.
                try writeRedminePrivate(Data("stale".utf8), to: context.backupReady)
                XCTAssertThrowsError(try stack.saveRedmine(id: id, quitting: false,
                    scheduled: (context.creationId, nil, generation, ticket), clock: clock) { stage in
                    guard case .saving = stage else { return }
                    XCTAssertTrue(entryIsMissing(context.backupRequest))
                    do {
                        try context.publishScope(.init(site: id, creationId: context.creationId,
                            generation: replacement, scope: .full, supervisor: ack.supervisor, database: ack.database))
                    } catch { XCTFail("Could not simulate a restart: \(error)") }
                }) { error in
                    if calendar { XCTAssertEqual(error.localizedDescription, coreText("redmine.scope-unsupported")) }
                    else { XCTAssertTrue(error is RedmineAutomaticSaveSkipped) }
                }
                XCTAssertEqual(stack.redmineBackupFullGeneration(context), replacement)
                XCTAssertTrue(entryIsMissing(context.backupReady))
                XCTAssertTrue(entryIsMissing(context.backupRequest))
                let history = try RedmineRunHistory.read(context)
                if calendar {
                    XCTAssertEqual(history.runs.count, 1)
                    XCTAssertEqual(history.runs.first?.result, .failed)
                    XCTAssertEqual(history.periodicFailure, .capture)
                    XCTAssertEqual(try RedmineCalendarState.read(context)?.phase,
                                   .attempt(day: "2026-12-14", count: 1, retryAt: due + 300, inProgress: false))
                } else {
                    XCTAssertTrue(history.runs.isEmpty)
                    XCTAssertNil(try RedmineSaveStatus.read(context).lastFailureAt)
                }
            }
        }
    }

    func testCalendarPreflightPersistsAttemptsAndCheckingCheckpoint() throws {
        try withQuitSaveFixture(running: true) { stack, context, probe in
            let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
            let id = context.site.id
            try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            func clock(_ date: Date) -> RedmineScheduleClock {
                .init(now: { date }, zone: { .gmt }, elapsed: { 90 + date.timeIntervalSince(due) })
            }
            func snapshot(_ date: Date) throws -> RedminePeriodicSnapshot {
                try LocalStack(home: stack.home, redmineOnly: true).redminePeriodicSnapshot(clock: clock(date), started: 0)
            }
            _ = try snapshot(due - 1)
            let registrations = try Data(contentsOf: context.settings.sites)
            for attempt in 1...4 {
                let now = due + Double(attempt - 1) * 300
                let current = try snapshot(now)
                let ticket = try XCTUnwrap(current.decisions[id]?.ticket)
                let generation = try XCTUnwrap(current.sites[id]?.fullGeneration)
                XCTAssertEqual(ticket.attempt, attempt)
                // Lose the shared registration between the poll and the locked preflight.
                try encode([Site](), to: context.settings.sites)
                var checked = false
                XCTAssertThrowsError(try stack.saveRedmine(id: id, quitting: false,
                    scheduled: (context.creationId, nil, generation, ticket), clock: clock(now)) { stage in
                    guard case .checking = stage else { return XCTFail("unexpected capture") }
                    checked = true
                    let checkpoint = try? RedmineRunHistory.read(context).runs.first
                    XCTAssertEqual(checkpoint?.result, .interrupted)
                    XCTAssertEqual(checkpoint?.failureStage, .checking)
                    XCTAssertEqual(checkpoint?.retry, attempt - 1)
                    XCTAssertEqual(try? RedmineCalendarState.read(context)?.phase,
                                   .attempt(day: "2026-12-14", count: attempt, retryAt: now + 300, inProgress: true))
                })
                try registrations.write(to: context.settings.sites)
                XCTAssertTrue(checked)
                let history = try RedmineRunHistory.read(context)
                XCTAssertEqual(history.runs.count, attempt)
                XCTAssertEqual(history.runs.first?.result, .failed)
                XCTAssertEqual(history.periodicFailure, .checking)
                XCTAssertEqual(history.periodicExhausted, attempt == 4)
                XCTAssertNil(try snapshot(now + 299).decisions[id]?.ticket)
            }
            XCTAssertNil(try snapshot(due + 1200).decisions[id]?.ticket)
            XCTAssertEqual(try snapshot(due + 86400).decisions[id]?.ticket?.attempt, 1)
            XCTAssertTrue(probe.captures.isEmpty)
        }
    }

    func testCalendarLockedRecheckAndPersistence() throws {
        try withQuitSaveFixture(running: true) { stack, context, probe in
            let id = context.site.id
            let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
            let initial = try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [1])
            }
            func clock(_ date: Date) -> RedmineScheduleClock {
                .init(now: { date }, zone: { .gmt }, elapsed: { 160 })
            }
            func snapshot(_ date: Date) throws -> RedminePeriodicSnapshot {
                try stack.redminePeriodicSnapshot(clock: clock(date), started: 100)
            }
            XCTAssertNil(try snapshot(due - 1).decisions[id]?.ticket)
            let monitored = try snapshot(due)
            let generation = try XCTUnwrap(monitored.sites[id]?.fullGeneration)
            let ticket = try XCTUnwrap(monitored.decisions[id]?.ticket)
            XCTAssertEqual(ticket.lowerBound, due - 1)
            XCTAssertEqual(ticket.revision, initial.revision)
            func save(_ ticket: RedmineCalendarTicket, _ date: Date, creation: UUID? = nil) throws -> RedmineSaveResult? {
                try stack.saveRedminePeriodically(id: id, creationID: creation ?? context.creationId,
                    lastSuccess: nil, fullGeneration: generation, ticket: ticket, clock: clock(date), started: 100)
            }
            XCTAssertNil(try save(ticket, due, creation: UUID()))
            XCTAssertNil(try save(ticket, due - 1))
            try stack.locked {
                XCTAssertTrue(try snapshot(due).lockBusy)
                XCTAssertNil(try save(ticket, due))
            }
            XCTAssertEqual(try snapshot(due + 10).decisions[id]?.ticket, ticket)
            try stack.updateRedmineBackupSchedule(now: { due }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: [1, 3])
            }
            XCTAssertNil(try save(ticket, due))
            XCTAssertTrue(probe.captures.isEmpty)
            let changed = try XCTUnwrap(snapshot(due).decisions[id]?.ticket)
            XCTAssertTrue(try XCTUnwrap(save(changed, due)).published)
            XCTAssertNil(try save(changed, due))
            XCTAssertNil(try snapshot(due).decisions[id]?.ticket)
            XCTAssertEqual(try RedmineCalendarState.read(context)?.processedThrough, "2026-12-14")
            XCTAssertEqual(try RedmineSaveStatus.read(context).lastSuccessStartedAt, due)
            XCTAssertEqual(probe.captures, [.full])
            let file = RedmineCalendarState.url(context)
            let corrupt = Data("{}".utf8)
            try writeRedminePrivate(corrupt, to: file)
            let blocked = try snapshot(due + 172800)
            XCTAssertNotNil(blocked.warnings[id])
            XCTAssertTrue(blocked.invalidStates.contains(context.creationId))
            XCTAssertNil(blocked.sites[id])
            XCTAssertEqual(try Data(contentsOf: file), corrupt)
        }
    }

    func testCalendarPublicationRetryAndDataSwitch() throws {
        try withQuitSaveFixture(running: true) { stack, context, probe in
            let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
            let id = context.site.id
            try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            func clock(_ date: Date) -> RedmineScheduleClock {
                .init(now: { date }, zone: { .gmt }, elapsed: { 60 + max(0, date.timeIntervalSince(due)) })
            }
            func ticket(_ date: Date) throws -> RedmineCalendarTicket? {
                try stack.redminePeriodicSnapshot(clock: clock(date), started: 0).decisions[id]?.ticket
            }
            _ = try ticket(due - 10)
            let first = try XCTUnwrap(ticket(due))
            let generation = try XCTUnwrap(stack.redmineBackupFullGeneration(context))
            let store = RedmineGenerationStore(context: context)
            try store.checkSharedDirectories(create: true)
            XCTAssertEqual(chmod(store.shared.path, 0o500), 0)
            defer { _ = chmod(store.shared.path, 0o700) }
            let failed = try XCTUnwrap(stack.saveRedminePeriodically(id: id, creationID: context.creationId,
                lastSuccess: nil, fullGeneration: generation, ticket: first, clock: clock(due)))
            XCTAssertNotNil(failed.publicationError)
            XCTAssertNil(try RedmineSaveStatus.read(context).lastSuccessStartedAt)
            XCTAssertNil(try ticket(due + 299))
            XCTAssertEqual(chmod(store.shared.path, 0o700), 0)
            let retry = try XCTUnwrap(ticket(due + 300))
            XCTAssertEqual(retry.attempt, 2)
            XCTAssertNil(try stack.saveRedminePeriodically(id: id, creationID: context.creationId,
                lastSuccess: nil, fullGeneration: generation, ticket: first, clock: clock(due + 300)))
            let saved = try XCTUnwrap(stack.saveRedminePeriodically(id: id, creationID: context.creationId,
                lastSuccess: nil, fullGeneration: generation, ticket: retry, clock: clock(due + 300)))
            XCTAssertTrue(saved.published && saved.reused)
            XCTAssertEqual(saved.generation.id, failed.generation.id)
            let history = try RedmineRunHistory.read(context)
            XCTAssertEqual(history.runs.map(\.retry), [1, 0])
            XCTAssertEqual(history.runs.map(\.result), [.success, .savedNotPublished])
            XCTAssertEqual(history.runs.first?.slot?.day, "2026-12-14")
            XCTAssertEqual(history.runs.first?.slot?.revision, first.revision)
            XCTAssertNil(history.periodicFailure)
            let stale = try XCTUnwrap(ticket(due + 86400))
            var journal = try context.journal()
            journal.restoredAt = due + 86401
            try writeRedmineJournal(journal, context: context)
            XCTAssertNil(try stack.saveRedminePeriodically(id: id, creationID: context.creationId,
                lastSuccess: due + 300, fullGeneration: generation, ticket: stale, clock: clock(due + 86402)))
            XCTAssertNil(try ticket(due + 86402))
            XCTAssertEqual(try RedmineCalendarState.read(context)?.lowerBound, due + 86402)
            journal.installedAt = due + 172801
            try writeRedmineJournal(journal, context: context)
            XCTAssertNil(try ticket(due + 172802))
            XCTAssertEqual(try RedmineCalendarState.read(context)?.lowerBound, due + 172802)
            XCTAssertEqual(probe.captures, [.full, .full])
        }
    }

    func testCalendarManualAndQuitSuccessSatisfyOnlyAfterCaptureStarts() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
            try stack.updateRedmineBackupSchedule(now: { due - 120 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            func clock(_ date: Date) -> RedmineScheduleClock {
                .init(now: { date }, zone: { .gmt }, elapsed: { 60 })
            }
            func decision(_ date: Date) throws -> RedmineCalendarDecision {
                try XCTUnwrap(stack.redminePeriodicSnapshot(clock: clock(date), started: 0).decisions[context.site.id])
            }
            XCTAssertNil(try decision(due - 60).ticket)
            _ = try stack.saveRedmine(id: context.site.id, quitting: false, clock: clock(due - 1))
            var status = try RedmineSaveStatus.read(context)
            status.lastSuccessAt = due + 1
            try status.write(context)
            XCTAssertNotNil(try decision(due + 2).ticket)
            for (index, quitting) in [false, true].enumerated() {
                let date = due + Double(index) * 86400 + 3
                _ = try stack.saveRedmine(id: context.site.id, quitting: quitting, clock: clock(date))
                XCTAssertNil(try decision(date + 1).ticket)
                XCTAssertEqual(try RedmineSaveStatus.read(context).lastSuccessStartedAt, date)
                let history = try RedmineRunHistory.read(context)
                XCTAssertEqual(history.runs.first?.result, .skippedEquivalent)
                XCTAssertEqual(history.lastAttemptAt, date)
            }
        }
    }

    func testPeriodicSettingsAndDeadline() throws {
        try withFixture(markProduct: true) { fixture, _ in
            let stack = LocalStack(home: fixture.home, redmineOnly: true)
            let initial = try stack.redmineBackupSchedule()
            XCTAssertEqual(initial.intervalSeconds, 86_400)
            XCTAssertEqual(initial.keep, 7)
            let file = stack.layout.config.appending(path: "redmine-backup-schedule.json")
            XCTAssertTrue(entryIsMissing(file))
            let existing = Data(#"{"enabled":true,"intervalSeconds":3600,"keep":10}"#.utf8)
            try writeRedminePrivate(existing, to: file)
            let loaded = try stack.redmineBackupSchedule()
            XCTAssertEqual(loaded.intervalSeconds, 3600)
            XCTAssertEqual(loaded.keep, 10)
            XCTAssertEqual(try Data(contentsOf: file), existing)
            let custom = try stack.updateRedmineBackupSchedule {
                $0.intervalSeconds = 73
                $0.keep = 3
                $0.enabled = false
            }
            XCTAssertEqual(try LocalStack(home: stack.home, redmineOnly: true).redmineBackupSchedule(), custom)
            for interval in [-1, 0, 59] {
                XCTAssertThrowsError(try stack.updateRedmineBackupSchedule { $0.intervalSeconds = interval })
            }
            for keep in [0, 31] {
                XCTAssertThrowsError(try stack.updateRedmineBackupSchedule { $0.keep = keep })
            }
            XCTAssertEqual(try stack.redmineBackupSchedule(), custom)
        }

        let start = TimeInterval(1000)
        var schedule = RedmineBackupSchedule()
        var clock = RedmineBackupDeadline()
        XCTAssertNil(clock.next(schedule, started: start))
        clock.observe(origin: start - 30)
        XCTAssertEqual(clock.next(schedule, started: start), start + 86_370)
        schedule.intervalSeconds = 3600
        clock.observe(origin: start - 3600)
        XCTAssertEqual(clock.next(schedule, started: start), start + 60)
        clock.deferUntil(start + 70)
        XCTAssertEqual(clock.next(schedule, started: start), start + 70)
        for seconds in [70.0, 370, 670, 970] {
            clock.recordFailure(at: start + seconds)
            XCTAssertEqual(clock.next(schedule, started: start), start + seconds + (seconds == 970 ? 3600 : 300))
        }
        clock.observe(origin: start + 980)
        XCTAssertEqual(clock.next(schedule, started: start), start + 4580)
        var disabled = schedule
        disabled.enabled = false
        XCTAssertNil(clock.next(disabled, started: start))
    }

    func testSiteBackupKeepPersistsOnlyAnOverrideAndFollowsCreationIdentity() throws {
        try withFixture(markProduct: true) { fixture, settings in
            let stack = LocalStack(home: fixture.home, redmineOnly: true)
            try stack.createSite(id: "tracker", kind: .redmine)
            try stack.createSite(id: "other", kind: .redmine)
            let context = try stack.redmineContext("tracker")
            let file = stack.layout.config.appending(path: "redmine-backup-retention.json")
            XCTAssertEqual(try stack.redmineBackupKeep(id: "tracker"), 7)
            try stack.updateRedmineBackupSchedule { $0.keep = 10 }
            XCTAssertEqual(try stack.redmineBackupKeep(id: "tracker"), 10)
            try stack.setRedmineBackupKeep(10, id: "tracker")
            XCTAssertTrue(entryIsMissing(file))
            for invalid in [0, 31] {
                XCTAssertThrowsError(try stack.setRedmineBackupKeep(invalid, id: "tracker"))
            }
            XCTAssertThrowsError(try stack.setRedmineBackupKeep(1, id: "tracker", expectedCreationID: UUID()))
            XCTAssertTrue(entryIsMissing(file))

            try stack.setRedmineBackupKeep(2, id: "tracker", expectedCreationID: context.creationId)
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            XCTAssertTrue(entryIsMissing(settings.sharedRoot.appending(path: file.lastPathComponent)))
            let reopened = LocalStack(home: stack.home, redmineOnly: true)
            XCTAssertEqual(try reopened.redmineBackupKeep(id: "tracker"), 2)
            XCTAssertEqual(try reopened.redmineBackupKeep(id: "other"), 10)
            try stack.updateRedmineBackupSchedule { $0.keep = 8 }
            XCTAssertEqual(try reopened.redmineBackupKeep(id: "tracker"), 2)
            XCTAssertEqual(try reopened.redmineBackupKeep(id: "other"), 8)
            XCTAssertEqual(try reopened.redmineBackupKeep(creationID: UUID()), 8)
        }
    }

    func testSiteBackupKeepPrunesOnlyAfterSuccessfulReuseAndOnlyForThatSite() throws {
        try withQuitSaveFixture { stack, context, _ in
            let (other, otherJournal) = try workspace(stack, id: "other", installed: true)
            try prepareQuitSaveFixture(other, journal: otherJournal)
            let tracker = RedmineGenerationStore(context: context)
            let otherStore = RedmineGenerationStore(context: other)
            for revision in 1...3 {
                for site in [context, other] {
                    try Data("revision \(revision)".utf8).write(to: site.files.data.appending(path: "ibdata1"))
                    XCTAssertTrue(try stack.saveRedmine(id: site.site.id).published)
                }
            }
            let trackerIDs = try tracker.sharedHistory().generations.map(\.id)
            let otherIDs = try otherStore.sharedHistory().generations.map(\.id)
            XCTAssertEqual(trackerIDs.count, 3)
            XCTAssertEqual(otherIDs.count, 3)
            try stack.setRedmineBackupKeep(1, id: context.site.id)
            XCTAssertEqual(try tracker.sharedHistory().generations.map(\.id), trackerIDs)

            let attachment = context.attachments.appending(path: "example.bin")
            try fs.removeItem(at: attachment)
            XCTAssertThrowsError(try stack.saveRedmine(id: context.site.id))
            XCTAssertEqual(try tracker.sharedHistory().generations.map(\.id), trackerIDs)
            XCTAssertTrue(try tracker.sharedHistory().prunedGenerations.isEmpty)
            XCTAssertEqual(try otherStore.sharedHistory().generations.map(\.id), otherIDs)

            try Data([1, 2, 3]).write(to: attachment)
            let saved = try stack.saveRedmine(id: context.site.id)
            XCTAssertTrue(saved.reused)
            XCTAssertTrue(saved.published)
            XCTAssertEqual(try tracker.sharedHistory().generations.map(\.id), Array(trackerIDs.suffix(1)))
            XCTAssertEqual(try tracker.sharedHistory().prunedGenerations.map(\.id), Array(trackerIDs.prefix(2)))
            XCTAssertEqual(try otherStore.sharedHistory().generations.map(\.id), otherIDs)
            XCTAssertTrue(try otherStore.sharedHistory().prunedGenerations.isEmpty)
        }
    }

    func testPeriodicSaveKeepsLineageAndDoesNotPruneAfterPublicationFailure() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            try stack.updateRedmineBackupSchedule { $0.keep = 3 }
            let store = RedmineGenerationStore(context: context)
            let ids = try (1...4).map { try periodicFixtureSave(stack, context, revision: $0).generation.id }
            let history = try store.sharedHistory()
            XCTAssertEqual(history.generations.map(\.id), Array(ids.suffix(3)))
            XCTAssertEqual(history.prunedGenerations.map(\.id), Array(ids.prefix(1)))
            XCTAssertEqual(history.headGenerations.map(\.id), Array(ids.suffix(1)))
            XCTAssertFalse(history.hasBranches)
            XCTAssertTrue(history.issues.isEmpty)
            XCTAssertEqual(history.generations.map(\.backupKind), [.periodic, .periodic, .periodic])
            let report = try XCTUnwrap(RedmineSaveStatus.read(context).pruning)
            XCTAssertEqual(report.removed, Array(ids.prefix(1)))
            XCTAssertEqual(report.remaining, 3)
            XCTAssertEqual(try store.localRecords(in: store.retained, pending: true).map(\.generation.id), Array(ids.suffix(1)))

            let names = try fs.contentsOfDirectory(atPath: store.shared.path).sorted()
            try stack.setRedmineBackupKeep(2, id: context.site.id)
            XCTAssertEqual(chmod(store.shared.path, 0o500), 0)
            defer { _ = chmod(store.shared.path, 0o700) }
            let failed = try periodicFixtureSave(stack, context, revision: 5)
            XCTAssertNotNil(failed.publicationError)
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: store.shared.path).sorted(), names)
            XCTAssertEqual(try RedmineSaveStatus.read(context).pruning?.date, report.date)
            XCTAssertNotNil(try store.localArchive(failed.generation.id))
            XCTAssertEqual(chmod(store.shared.path, 0o700), 0)
            let retry = try XCTUnwrap(stack.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
                lastSuccess: RedmineSaveStatus.read(context).lastSuccessAt,
                fullGeneration: XCTUnwrap(stack.redmineBackupFullGeneration(context))))
            XCTAssertTrue(retry.reused)
            XCTAssertTrue(retry.published)
            XCTAssertEqual(retry.generation.id, failed.generation.id)
            XCTAssertEqual(try store.sharedHistory().generations.count, 2)

            let receipt = try store.read(store.shared, ids[0])
            XCTAssertEqual(receipt.generation.id, ids[0])
            XCTAssertNotNil(try store.readPruneMarker(receipt))
            try fs.removeItem(at: store.pruneMarker(ids[0]))
            XCTAssertTrue(try store.sharedHistory().issues.contains(coreText("redmine.missing-archive", ids[0].uuidString)))
        }
    }

    func testPeriodicPruningProtectsTwoMacTipsAndTheCurrentRestoreSource() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let store = RedmineGenerationStore(context: context)
            let first = try periodicFixtureSave(stack, context, revision: 1).generation.id
            let tipA = try periodicFixtureSave(stack, context, revision: 2).generation.id
            var receipt = try store.read(store.shared, tipA)
            receipt.sourceMac = "Mac A"
            try encode(receipt, to: store.metadata(store.shared, tipA))
            var journal = try context.journal()
            journal.restoredGeneration = first
            journal.restoredAt = Date()
            try writeRedmineJournal(journal, context: context)
            try stack.updateRedmineBackupSchedule { $0.keep = 1 }
            try save("unknown", to: store.shared.appending(path: "unrecognized.backup"))
            let tipB = try periodicFixtureSave(stack, context, revision: 3).generation.id
            receipt = try store.read(store.shared, tipB)
            receipt.sourceMac = "Mac B"
            try encode(receipt, to: store.metadata(store.shared, tipB))

            let history = try store.sharedHistory()
            XCTAssertEqual(Set(history.heads), [tipA, tipB])
            XCTAssertEqual(Set(history.headGenerations.compactMap(\.sourceMac)), ["Mac A", "Mac B"])
            XCTAssertTrue(history.hasBranches)
            XCTAssertTrue(history.issues.isEmpty)
            XCTAssertTrue(history.prunedGenerations.isEmpty)
            let report = try XCTUnwrap(RedmineSaveStatus.read(context).pruning)
            XCTAssertEqual(report.remaining, 3)
            XCTAssertTrue(report.overLimit)
            XCTAssertEqual(report.kept[first], [coreText("redmine.retention-restored")])
            XCTAssertTrue(report.kept[tipA]?.contains(coreText("redmine.retention-head")) == true)
            XCTAssertTrue(report.kept[tipB]?.contains(coreText("redmine.retention-head")) == true)
            XCTAssertTrue(report.issues.contains(coreText("redmine.retention-unclassified", "unrecognized.backup")))
            XCTAssertFalse(entryIsMissing(store.shared.appending(path: "unrecognized.backup")))
        }
    }

    func testPruningResumesAfterEachStepWithoutLosingLineageOrChangingReceipts() throws {
        struct Interrupted: Error {}
        for stage in [RedmineGenerationStore.PruningStep.marked, .renamed, .removed] {
            try withQuitSaveFixture(running: true) { stack, context, _ in
                let store = RedmineGenerationStore(context: context)
                let ids = try (1...4).map { try periodicFixtureSave(stack, context, revision: $0).generation.id }
                let journal = try context.journal()
                let receipt = try Data(contentsOf: store.metadata(store.shared, ids[0]))
                let report = try store.pruneShared(keeping: 3, confirmed: ids[3], restored: nil, sharedIdentity: journal.sharedIdentity,
                                                  checkpoint: { step, _ in
                    if step == stage { throw Interrupted() }
                })
                XCTAssertNotNil(report.interrupted[ids[0]])
                XCTAssertEqual(entryIsMissing(store.archive(store.shared, ids[0])), stage != .marked)
                XCTAssertEqual(entryIsMissing(store.pruningArchive(ids[0])), stage != .renamed)
                XCTAssertThrowsError(try store.requireUnprunedSharedArchive(ids[0]))
                for attempt in 0...1 {
                    let history = try store.sharedHistory()
                    XCTAssertTrue(history.issues.isEmpty)
                    XCTAssertFalse(history.hasBranches)
                    XCTAssertEqual(history.headGenerations.map(\.id), [ids[3]])
                    XCTAssertEqual(history.generations.map(\.id), Array(ids.suffix(3)))
                    let inProgress = attempt == 0 && stage != .removed
                    XCTAssertEqual(history.pruningGenerations.map(\.id), inProgress ? [ids[0]] : [])
                    XCTAssertEqual(history.prunedGenerations.map(\.id), inProgress ? [] : [ids[0]])
                    XCTAssertEqual(try Data(contentsOf: store.metadata(store.shared, ids[0])), receipt)
                    let resumed = try store.pruneShared(keeping: 3, confirmed: ids[3], restored: nil,
                                                       sharedIdentity: journal.sharedIdentity)
                    XCTAssertTrue(resumed.interrupted.isEmpty)
                    XCTAssertEqual(resumed.remaining, 3)
                    XCTAssertTrue(entryIsMissing(store.archive(store.shared, ids[0])))
                    XCTAssertTrue(entryIsMissing(store.pruningArchive(ids[0])))
                }
            }
        }
    }

    func testPruningPreservesPendingAndUnverifiableArchives() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let store = RedmineGenerationStore(context: context)
            let ids = try (1...4).map { try periodicFixtureSave(stack, context, revision: $0).generation.id }
            let pending = store.pending.appending(path: ids[0].uuidString)
            try directory(pending, privateAccess: true)
            for file in [store.archive(store.shared, ids[0]), store.metadata(store.shared, ids[0])] {
                try fs.copyItem(at: file, to: pending.appending(path: file.lastPathComponent))
            }
            let identity = try context.journal().sharedIdentity
            let report = try store.pruneShared(keeping: 2, confirmed: ids[3], restored: nil, sharedIdentity: identity)
            XCTAssertEqual(report.kept[ids[0]], [coreText("redmine.retention-pending")])
            XCTAssertEqual(report.removed, Array(ids[1...2]))
            XCTAssertNotNil(try store.localArchive(ids[0]))
            XCTAssertEqual(try store.sharedHistory().generations.map(\.id), [ids[0], ids[3]])

            let invalid = RedmineGeneration(context, parent: ids[3])
            let archive = store.archive(store.shared, invalid.id)
            let bytes = Data("Invalid Redmine archive with a matching receipt".utf8)
            try bytes.write(to: archive)
            try encode(RedmineGenerationReceipt(generation: invalid, archive: RedminePayload(archive)),
                       to: store.metadata(store.shared, invalid.id))
            let listing = stack.redmineSharedHistory(id: context.site.id, creationID: context.creationId)
            XCTAssertEqual(listing.heads, [ids[3]])
            XCTAssertTrue(listing.issues.contains(coreText("redmine.invalid-generation", invalid.id.uuidString)))
            // The outer digest suffices during retention, even for these non-tar bytes.
            let opaque = try store.pruneShared(keeping: 3, confirmed: ids[3], restored: nil, sharedIdentity: identity)
            XCTAssertEqual(opaque.remaining, 3)
            XCTAssertTrue(opaque.issues.isEmpty)
            let damaged = Data(repeating: 120, count: bytes.count)
            try damaged.write(to: archive)
            let unavailable = try store.pruneShared(keeping: 1, confirmed: ids[3], restored: nil,
                                                     sharedIdentity: identity)
            XCTAssertEqual(try Data(contentsOf: archive), damaged)
            XCTAssertTrue(unavailable.issues.contains(coreText("redmine.invalid-generation", invalid.id.uuidString)))
            XCTAssertTrue(unavailable.overLimit)
            XCTAssertTrue(unavailable.removed.isEmpty)
        }
    }

    private func periodicFixtureSave(_ stack: LocalStack, _ context: RedmineContext, revision: Int) throws -> RedmineSaveResult {
        try Data("synthetic revision \(revision)".utf8).write(to: context.files.data.appending(path: "ibdata1"))
        let status = try RedmineSaveStatus.read(context)
        return try XCTUnwrap(stack.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
            lastSuccess: status.lastSuccessAt, fullGeneration: XCTUnwrap(stack.redmineBackupFullGeneration(context))))
    }

    private func withQuitSaveFixture(probe: RedmineQuitCaptureProbe = .init(), running: Bool = false,
                                     _ test: (LocalStack, RedmineContext, RedmineQuitCaptureProbe) throws -> Void) throws {
        try withFixture(markProduct: true) { fixture, _ in
            var stack = LocalStack(home: fixture.home, redmineOnly: true)
            let (context, journal) = try workspace(stack, installed: true)
            try prepareQuitSaveFixture(context, journal: journal)
            stack.redmineSaveCapture = probe.capture
            let supervisor = try running ? runFixtureSupervisor(context) : nil
            defer { if let supervisor { stopFixtureSupervisor(supervisor) } }
            if let supervisor { try recordRunningQuitSaveFixture(supervisor, context: context) }
            try test(stack, context, probe)
        }
    }

    private func prepareQuitSaveFixture(_ context: RedmineContext, journal: RedmineJournal) throws {
        for folder in [context.files.run, context.attachments, context.files.data.appending(path: "mysql")] {
            try directory(folder, privateAccess: true)
        }
        try context.prepareRuntime()
        try writeRedminePrivate(Data(journal.token.utf8), to: context.files.data.appending(path: ".localweb-install"))
        for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
            try Data("fixture".utf8).write(to: context.files.data.appending(path: name))
        }
        try Data([1, 2, 3]).write(to: context.attachments.appending(path: "example.bin"))
    }

    private func recordRunningQuitSaveFixture(_ process: Process, context: RedmineContext) throws {
        let supervisor = try XCTUnwrap(identity(process.processIdentifier))
        let database = try XCTUnwrap(identity(getpid()))
        try encode(ServiceRecord(process: supervisor, scopeProtocol: 2),
                   to: context.files.record(RedmineSupervisorMode.direct.record))
        try encode(ServiceRecord(process: database), to: context.files.record("mariadb"))
        try context.publishScope(.init(site: context.site.id, creationId: context.creationId, generation: UUID(),
                                       scope: .full, supervisor: supervisor, database: database))
    }
}

private final class RedmineQuitCaptureProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var scopes: [RedmineScope?] = []
    private let entered: DispatchSemaphore?
    private let release: DispatchSemaphore?
    private let application: String

    init(entered: DispatchSemaphore? = nil, release: DispatchSemaphore? = nil, application: String = LocalStack.version) {
        self.application = application
        self.entered = entered
        self.release = release
    }

    var captures: [RedmineScope?] { lock.withLock { scopes } }

    func capture(config: RedmineConfiguration, generation: RedmineGeneration, contents: URL, work: URL,
                 scope: RedmineScope?) throws -> (RedmineBackupManifest, Set<String>) {
        let context = config.context
        let row = try String(contentsOf: context.files.data.appending(path: "ibdata1"), encoding: .utf8)
        let count = lock.withLock {
            scopes.append(scope)
            return scopes.count
        }
        if count == 1, let entered, let release {
            entered.signal()
            guard release.wait(timeout: .now() + 10) == .success else { throw CreationMismatch() }
        }
        let sql = work.appending(path: "dump.sql")
        let stamp = String(format: "%02d", count)
        try Data("INSERT INTO issues VALUES (1, '\(row)');\n-- Dump completed on 2026-12-11 10:00:\(stamp)\n".utf8).write(to: sql)
        let zip = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path],
                          outputFile: contents.appending(path: "db.sql.gz"))
        guard zip.ok else { throw CreationMismatch() }
        try RedmineArchive.pack(["."], in: context.attachments, to: contents.appending(path: "files.tar.gz"))
        try directory(contents.appending(path: "config"), privateAccess: true)
        let options = RedmineBackupOptions(production: ["sudo_mode": false])
        try encode(options, to: contents.appending(path: RedmineBackupManifest.configuration))
        let files = try Dictionary(uniqueKeysWithValues: RedmineBackupManifest.members.map {
            ($0, try RedminePayload(contents.appending(path: $0)))
        })
        let versions = RedmineBackupManifest.Versions(redmine: RedmineRelease.version, ruby: "4.0.0", mariaDB: "11.8.0",
                                                      bundler: "4.0.0", application: application)
        let counts = Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, UInt64(1)) })
        var manifest = RedmineBackupManifest(generation: generation, versions: versions, charset: "utf8mb4",
                                             collation: "utf8mb4_unicode_ci", plugins: [:], locale: "ja",
                                             sourceRoot: String(repeating: "a", count: 24), sourceMac: "Synthetic",
                                             requiresDatabaseCipherKey: false, files: files, counts: counts)
        let paths: Set<String> = ["example.bin"]
        manifest.contentDigest = try manifest.digest(sql: sql, attachments: context.attachments, paths: paths,
                                                     options: options, cancelled: { false })
        return (manifest, paths)
    }
}

private final class RedmineQuitTestResults: @unchecked Sendable {
    private let lock = NSLock()
    private var manualResult: Result<RedmineSaveResult, Error>?
    private var quitResult: Result<Void, Error>?

    var manual: Result<RedmineSaveResult, Error>? { lock.withLock { manualResult } }
    var quit: Result<Void, Error>? { lock.withLock { quitResult } }
    func setManual(_ result: Result<RedmineSaveResult, Error>) { lock.withLock { manualResult = result } }
    func setQuit(_ result: Result<Void, Error>) { lock.withLock { quitResult = result } }
}

extension RedmineTests {
    func testTrialUpdateSuccessUsesIndependentRegistrationAndSkipsBackups() throws {
        try trialUpdateFixture()
    }

    func testTrialUpdateArchiveChecksumFailurePreservesSourceAndBackup() throws {
        try trialUpdateFixture(failing: .verifyDownload)
    }

    func testTrialUpdateRubyRequirementFailurePreservesSourceAndBackup() throws {
        try trialUpdateFixture(failing: .checkRuby)
    }

    func testTrialUpdateBundlerFailureKeepsLocalLogOnly() throws {
        try trialUpdateFixture(failing: .installCandidate)
    }

    func testTrialUpdateRestoreFailureDoesNotShareLocalPaths() throws {
        try trialUpdateFixture(failing: .restoreBackup)
    }

    func testTrialUpdateMigrationFailurePreservesSourceAndBackup() throws {
        try trialUpdateFixture(failing: .migrateDatabase)
    }

    func testTrialUpdateStartFailureStopsOnlyTrial() throws {
        try trialUpdateFixture(failing: .start)
    }

    func testTrialUpdateSmokeFailureStopsOnlyTrial() throws {
        try trialUpdateFixture(failing: .smokeCheck)
    }

    func testTrialUpdateWithPluginsNamesThemBeforeRegistration() throws {
        try trialUpdateFixture(plugins: ["test_plugin": "1.2.3"])
    }

    private func trialUpdateFixture(failing failedStage: RedmineTrialStage? = nil, plugins: [String: String] = [:],
                                    remnant: Remnant? = nil) throws {
        try withFixture(localName: "l", markProduct: true) { stack, settings in
            let (source, initialJournal) = try workspace(stack, installed: true)
            var sourceJournal = initialJournal
            sourceJournal.savedLAN.enabled = true
            sourceJournal.savedLAN.automaticPort = 39700
            try writeRedmineJournal(sourceJournal, context: source)
            let files = [source.files.data.appending(path: "live.db"), source.app.appending(path: "settings.yml"),
                         source.attachments.appending(path: "live-attachment.bin")]
            for file in files {
                try directory(file.deletingLastPathComponent(), privateAccess: true)
                try Data([0, 42, 128, 255]).write(to: file)
            }
            let sourceDigests = try files.map(RedminePayload.init)
            let sourceStore = RedmineGenerationStore(context: source)
            try sourceStore.prepareLocal()
            let (generation, backup) = try generationSQLFixture(sourceStore, application: "1.1.0",
                body: "", plugins: plugins)
            let receipt = sourceStore.metadata(backup.deletingLastPathComponent(), generation.id)
            let journalBytes = try Data(contentsOf: source.journalFile)
            let backupDigest = try RedminePayload(backup)
            let receiptDigest = try RedminePayload(receipt)
            let registration = try SiteRegistry(settings).registration(at: 0)

            let version = "7.0.55"
            let root = settings.sharedRoot.appending(path: "redmine-" + version)
            try directory(root)
            if failedStage == .installCandidate {
                try directory(root.appending(path: "config/initializers"))
                try directory(root.appending(path: "config/locales"))
                try save("ja: {}", to: root.appending(path: "config/locales/ja.yml"))
                try releaseTestSoftware(settings)
                let ruby = RedmineSoftware(settings: settings).ruby
                try save("#!/bin/sh\necho 'fixture bundler failure'\nexit 1\n", to: ruby)
                XCTAssertEqual(chmod(ruby.path, 0o700), 0)
            }
            try save("source fixture", to: root.appending(path: "Gemfile"))
            let candidate = stack.home.appending(path: "redmine-" + version + ".tar.gz")
            try RedmineArchive.pack([root.lastPathComponent], in: settings.sharedRoot, to: candidate)
            let digest = try RedminePayload(candidate)
            let hash = failedStage == .verifyDownload ? String(repeating: "f", count: 64) : digest.sha256
            let index = redmineReleaseRow(version, hash)
            let releaseSource = RedmineReleaseSource { url, target, _, _, _ in
                switch url.lastPathComponent {
                case "released.txt": try save(index + "\n", to: target)
                case candidate.lastPathComponent + ".sha256": try save("\(hash)  \(candidate.lastPathComponent)\n", to: target)
                case candidate.lastPathComponent: try fs.copyItem(at: candidate, to: target)
                default: throw URLError(.resourceUnavailable)
                }
            }
            let ports = RedminePorts(puma: 39400, web: 39401, databaseAdmin: 0)
            let calls = RedmineTestReleaseRequests()
            var commands = RedmineTrialCommands()
            commands.prepare = { _, context in
                XCTAssertEqual(context.site.id, "tracker-trial")
                XCTAssertNotEqual(context.database, source.database)
                return ports
            }
            commands.restore = { stack, context, contents, _, _, ports, _, _, _, _ in
                XCTAssertEqual(context.site.redmine?.version, contents.manifest.versions.redmine)
                try stack.createRedmineWorkspace(context, ports: ports, locale: "ja", workspaceCreated: { _ in })
                if failedStage == .restoreBackup {
                    throw LocalWebError(StoredMessage("redmine.file-ownership", context.app.path))
                }
                var journal = try context.journal()
                try directory(context.app, privateAccess: true)
                try writeRedminePrivate(Data(journal.token.utf8), to: context.app.appending(path: ".localweb-install"))
                if failedStage == nil || failedStage == .start || failedStage == .smokeCheck {
                    try directory(context.files.data, privateAccess: true)
                    journal.dataIdentity = try FolderIdentity(context.files.data)
                    journal.stage = .complete
                }
                try writeRedmineJournal(journal, context: context)
                return journal
            }
            commands.isolate = { config, _ in
                XCTAssertNotEqual(config.context.appDatabaseUser, source.appDatabaseUser)
                XCTAssertNotEqual(config.context.attachments, source.attachments)
                return ["fixture-theme"]
            }
            commands.checkRuby = { _, app in
                XCTAssertEqual(try String(contentsOf: app.appending(path: "Gemfile"), encoding: .utf8), "source fixture")
                if failedStage == .checkRuby { throw LocalWebError(StoredMessage("redmine.ruby-version-mismatch", "5.0", "4.0")) }
            }
            if failedStage != .installCandidate {
                commands.install = { _, config, _, _, _ in
                    XCTAssertEqual(config.journal.version, version)
                    XCTAssertTrue(entryIsMissing(stack.home.appending(path: "redmine/tracker-trial")))
                }
            }
            commands.migrate = { config, _ in
                XCTAssertEqual(config.journal.version, version)
                if failedStage == .migrateDatabase { throw LocalWebError(StoredMessage("redmine.rake-failed", "db:migrate")) }
                return []
            }
            commands.checkPorts = { XCTAssertEqual($0, ports) }
            commands.start = { _, context, _ in
                calls.append("start:" + context.site.id)
                XCTAssertEqual(try context.journal().version, version)
                if failedStage == .start { throw LocalWebError(StoredMessage("redmine.trial.login")) }
            }
            commands.smoke = { _, _, _ in
                if failedStage == .smokeCheck { throw LocalWebError(StoredMessage("redmine.trial.login")) }
                return ["issues": 3, "attachments": 1]
            }
            commands.stop = { _, context in calls.append("stop:" + context.site.id) }

            let launchd = RedmineLaunchd(agentDirectory: stack.home, daemonDirectory: stack.home) { arguments, _ in
                let job = arguments.last?.split(separator: "/").last ?? ""
                return .init(code: 1, text: "Could not find service \"\(job)\"")
            }
            let selection = try stack.redmineTrialSelection(id: source.site.id)
            XCTAssertEqual(selection.backups.map(\.id), [generation.id])
            XCTAssertEqual(selection.site, "tracker-trial")
            var progress: [RedmineTrial] = []
            let run = {
                try RedmineReleaseSource.$current.withValue(releaseSource) {
                    try RedmineTrialCommands.$current.withValue(commands) {
                        try stack.tryRedmineUpdate(id: source.site.id, generation: generation.id,
                            expectedTestID: selection.site, executable: candidate, handleSignals: false) { progress.append($0) }
                    }
                }
            }
            if !plugins.isEmpty {
                XCTAssertThrowsError(try run()) { error in
                    XCTAssertTrue(error.localizedDescription.contains("test_plugin"))
                    XCTAssertEqual((error as? RedmineTrialFailure)?.stage, .verifyBackup)
                }
                XCTAssertEqual(try SiteRegistry(settings).sites, [source.site])
                XCTAssertEqual(progress.last?.outcome, .failed)
            } else if let failedStage {
                XCTAssertThrowsError(try run()) { error in
                    XCTAssertEqual((error as? RedmineTrialFailure)?.stage, failedStage, error.localizedDescription)
                }
                XCTAssertEqual(progress.last?.stage, failedStage)
                XCTAssertEqual(progress.last?.outcome, .failed)
                let test = try stack.redmineContext(selection.site)
                XCTAssertEqual(test.site.redmineTrial?.outcome, .failed)
                XCTAssertNotNil(test.site.redmineTrial?.reason)
                XCTAssertFalse(try XCTUnwrap(test.site.redmineTrial?.reason).contains(stack.home.path))
                if failedStage == .installCandidate {
                    let log = stack.layout.log("redmine-\(test.site.id)-\(test.creationId)-bundler")
                    XCTAssertTrue(progress.last?.reason?.contains(log.path) == true)
                    XCTAssertTrue(test.site.redmineTrial?.reason?.contains("logs/" + log.lastPathComponent) == true)
                    XCTAssertEqual(try String(contentsOf: log, encoding: .utf8), "fixture bundler failure\n")
                }
                XCTAssertThrowsError(try test.requireStartableRedmineTrial())
                if failedStage == .start || failedStage == .smokeCheck {
                    XCTAssertEqual(calls.values, ["start:tracker-trial", "stop:tracker-trial"])
                } else {
                    XCTAssertEqual(calls.values, [])
                    XCTAssertFalse(try stack.removeRedmineTrial(id: source.site.id, expectedCreationID: source.creationId,
                        launchd: launchd))
                    XCTAssertTrue(try stack.removeRedmineTrial(id: test.site.id, expectedCreationID: test.creationId,
                        launchd: launchd))
                    XCTAssertEqual(try SiteRegistry(settings).sites, [source.site])
                }
            } else {
                let trial: RedmineTrial
                if let remnant {
                    try Self.makeStoppedDatabaseEvidence(source, journal: sourceJournal)
                    let paths = try leave(remnant, at: source)
                    var completed: RedmineTrial?
                    try checkEntry("trial/\(remnant)", site: source, paths: paths) {
                        completed = try run()
                    }
                    trial = try XCTUnwrap(completed)
                } else { trial = try run() }
                XCTAssertEqual(Array(progress.dropLast().map(\.stage)), RedmineTrialStage.allCases)
                XCTAssertEqual(trial.outcome, .succeeded)
                XCTAssertEqual(trial.excludedThemes, ["fixture-theme"])
                XCTAssertEqual(trial.counts, ["issues": 3, "attachments": 1])
                XCTAssertEqual(trial.url?.port, Int(ports.web))
                XCTAssertEqual(trial.backupCreatedAt, generation.createdAt)
                let test = try stack.redmineContext(trial.site)
                XCTAssertEqual(test.site.redmineTrial, trial)
                XCTAssertEqual(try test.journal().testSite, true)
                XCTAssertNotEqual(test.databaseSocket, source.databaseSocket)
                XCTAssertNotEqual(test.files.data, source.files.data)
                XCTAssertEqual(try stack.redmineQuitCandidates().map(\.id), [source.site.id])
                XCTAssertNil(try stack.redmineBackupScheduleSites()[test.site.id])
                XCTAssertNil(try stack.saveRedminePeriodically(id: trial.site, creationID: test.creationId, lastSuccess: nil, fullGeneration: UUID()))
                XCTAssertThrowsError(try stack.saveRedmine(id: trial.site))
                XCTAssertThrowsError(try stack.publishRedmine(id: trial.site))
                XCTAssertTrue(stack.redmineSharedHistory(id: trial.site, creationID: test.creationId).generations.isEmpty)
                XCTAssertThrowsError(try stack.configureRedmineLAN(id: trial.site) { $0.enabled = true }) { error in
                    XCTAssertEqual(error.localizedDescription, coreText("redmine.trial.lan"))
                }
                XCTAssertEqual(try test.journal().savedLAN.enabled, false)
                XCTAssertEqual(calls.values, ["start:tracker-trial"])
                if let remnant {
                    try Self.makeStoppedDatabaseEvidence(test, journal: test.journal())
                    let paths = try leave(remnant, at: test)
                    try checkEntry("remove/\(remnant)", site: test, paths: paths) {
                        let removed = try stack.removeRedmineTrial(id: test.site.id, expectedCreationID: test.creationId, launchd: launchd)
                        XCTAssertTrue(removed)
                        XCTAssertTrue(entryIsMissing(test.files.root))
                    }
                }
            }

            XCTAssertEqual(try SiteRegistry(settings).registration(at: 0), registration)
            XCTAssertEqual(try Data(contentsOf: source.journalFile), journalBytes)
            XCTAssertEqual(try files.map(RedminePayload.init), sourceDigests)
            XCTAssertEqual(try RedminePayload(backup), backupDigest)
            XCTAssertEqual(try RedminePayload(receipt), receiptDigest)
            XCTAssertTrue(entryIsMissing(sourceStore.shared))
            XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty, progress.last?.reason ?? "")
        }
    }
}

final class RestoreEventLog: @unchecked Sendable {
    let id = UUID()
    private let lock = NSLock()
    private var storage = [RestoreEvent]()
    private var destination: UUID?
    var events: [RestoreEvent] { lock.withLock { storage } }
    var creationID: UUID? { lock.withLock { destination } }
    var reporter: RedmineRestoreReporter {
        .init(id: id, destination: { id in self.lock.withLock { self.destination = id } }) { event in
            self.lock.withLock { self.storage.append(event) }
        }
    }

    func assertOrder(_ steps: [RestoreStep]) {
        XCTAssertTrue(events.allSatisfy { $0.operationID == id })
        XCTAssertEqual(events.compactMap(\.plan).last, steps)
        XCTAssertEqual(events.filter { $0.phase == .started }.map(\.step), steps)
        XCTAssertEqual(events.filter { $0.phase == .completed }.map(\.step), steps)
        XCTAssertEqual(events.last?.phase, .completed)
        for step in [RestoreStep.verifyBackup, .unpackBackup, .checkData] {
            let amounts = events.filter { $0.step == step }.compactMap(\.amount)
            XCTAssertFalse(amounts.isEmpty)
            XCTAssertTrue(amounts.allSatisfy { $0.completed <= $0.total && $0.unit == .bytes })
            XCTAssertEqual(amounts.last?.completed, amounts.last?.total)
        }
    }
}

#if DEBUG
extension RedmineTests {
    func testOperationSaveReusePublicationAndVerificationEvents() throws {
        try withQuitSaveFixture { stack, context, _ in
            let id = context.site.id
            let initial = RestoreEventLog()
            let first = try stack.saveRedmine(id: id, reporter: initial.reporter)
            XCTAssertTrue(first.published)
            XCTAssertFalse(initial.events.contains { $0.step == .pauseRedmine || $0.step == .resumeRedmine })
            XCTAssertTrue(initial.events.contains { $0.step == .verifySave && $0.amount?.unit == .bytes })
            XCTAssertEqual(initial.events.last?.run?.id, try RedmineRunHistory.read(context).runs.first?.id)
            let reuse = RestoreEventLog()
            XCTAssertTrue(try stack.saveRedmine(id: id, reporter: reuse.reporter).reused)
            XCTAssertEqual(reuse.events.filter { $0.phase == .started }.map(\.step), [.saveCheck, .publishSave, .cleanUp])
            XCTAssertEqual(reuse.events.compactMap(\.plan).last, [.saveCheck, .publishSave, .cleanUp])
            let publish = RestoreEventLog()
            _ = try stack.publishRedmine(id: id, generation: first.generation.id, reporter: publish.reporter)
            XCTAssertEqual(publish.events.filter { $0.phase == .started }.map(\.step), [.saveCheck, .publishSave])
            XCTAssertEqual(publish.events.last?.run?.trigger, .publish)
            let verification = RestoreEventLog()
            _ = stack.verifyRedmineGeneration(id: id, generation: first.generation.id, source: .shared,
                                               reporter: verification.reporter)
            XCTAssertEqual(verification.events.first?.step, .checkGeneration)
            XCTAssertEqual(verification.events.first?.plan, RestoreStep.verification)
            XCTAssertTrue(verification.events.contains { $0.step == .cleanUp })
        }
    }

    private static func installTransientFixture(_ candidate: RedmineContext) throws {
        try candidate.prepareRuntime()
        var journal = try candidate.journal()
        try Self.makeStoppedDatabaseEvidence(candidate, journal: journal)
        for folder in [candidate.app, candidate.gems] {
            try directory(folder, privateAccess: true)
            try writeRedminePrivate(Data(journal.token.utf8), to: folder.appending(path: ".localweb-install"))
        }
        try writeRedminePrivate(Data(randomSecret().utf8), to: candidate.secrets.appending(path: "app"))
        journal.stage = .database
        journal.dataIdentity = try FolderIdentity(candidate.files.data)
        try writeRedmineJournal(journal, context: candidate)
    }

    func testRestoreProgressFirstPlacementReplacementAndImport() throws {
        for route in ["first", "replace", "import", "databaseFailure", "rollback"] {
            try withFixture(localName: "l") { stack, settings in
                let (context, _) = try restoreSwitchWorkspace(stack, settings: settings)
                let store = RedmineGenerationStore(context: context)
                try store.prepareLocal()
                let release = try newerRestoreRelease()
                let (generation, file) = try generationSQLFixture(store, application: "1.1.0", body: "", release: release)
                if route == "first" {
                    try store.checkSharedDirectories(create: true)
                    let metadata = store.metadata(file.deletingLastPathComponent(), generation.id)
                    try fs.copyItem(at: metadata, to: store.metadata(store.shared, generation.id))
                    try fs.copyItem(at: file, to: store.archive(store.shared, generation.id))
                    try fs.removeItem(at: context.files.root)
                }
                try save("""
                    #!/bin/sh
                    if [ "$2" = --help ]; then echo '  --sandbox'; exit 0; fi
                    exit \(route == "databaseFailure" ? 1 : 0)
                    """, to: settings.client)
                XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
                let log = RestoreEventLog()
                let source = restoreReleaseSource(release, requests: .init())
                let executable = URL(fileURLWithPath: "/usr/bin/true")
                try RedmineReleaseSource.$current.withValue(source) {
                    try RestoreTrace.$installFixture.withValue({ candidate in
                        try Self.installTransientFixture(candidate)
                    }) {
                        if route == "import" || route == "databaseFailure" {
                            if route == "databaseFailure" {
                                XCTAssertThrowsError(try stack.importRedmineGeneration(from: file, id: "copy", reporter: log.reporter))
                                XCTAssertEqual(log.events.last?.step, .restoreDatabase)
                                XCTAssertEqual(log.events.last?.phase, .failed(.unchangedBeforeSwitch, .database))
                                XCTAssertTrue(entryIsMissing(stack.home.appending(path: "redmine/copy")))
                            } else {
                                XCTAssertEqual(try stack.importRedmineGeneration(from: file, id: "copy", reporter: log.reporter), "copy")
                                log.assertOrder(RestoreStep.placement)
                                XCTAssertEqual(log.creationID, try stack.redmineContext("copy").creationId)
                                let conflict = RestoreEventLog()
                                XCTAssertThrowsError(try stack.importRedmineGeneration(from: file, id: "copy", reporter: conflict.reporter))
                                XCTAssertEqual(conflict.events.last?.step, .prepare)
                                XCTAssertNil(conflict.creationID)
                            }
                        } else if route == "rollback" {
                            try LocalStack.$beforeRedmineRegistrationWrite.withValue({ throw POSIXError(.ENOSPC) }) {
                                XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                                    executable: executable, reporter: log.reporter))
                            }
                            XCTAssertEqual(log.events.last?.step, .switchData)
                            XCTAssertEqual(log.events.last?.phase, .failed(.rolledBack, .other))
                            XCTAssertTrue(log.events.contains { $0.detail == .undoSwitch })
                        } else {
                            let result = try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                                executable: executable, reporter: log.reporter)
                            XCTAssertEqual(result.previousDataAvailable == false, route == "first")
                            log.assertOrder(route == "first" ? RestoreStep.placement : RestoreStep.replacement(running: false))
                            if route == "replace" {
                                let items = log.events.compactMap(\.amount).filter { $0.unit == .items }
                                XCTAssertEqual(items.map(\.completed), [0, 1, 2, 3, 4, 5])
                            }
                        }
                    }
                }
            }
        }
    }

    func testLegacyFirstRestorePlansStoppedReplacement() throws {
        try withFixture(localName: "l") { stack, settings in
            let (context, _) = try restoreSwitchWorkspace(stack, settings: settings)
            XCTAssertEqual(context.site.redmine?.distribution, .legacy)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, file) = try generationSQLFixture(store, application: "1.1.0", body: "")
            try store.checkSharedDirectories(create: true)
            try fs.copyItem(at: store.metadata(file.deletingLastPathComponent(), generation.id),
                            to: store.metadata(store.shared, generation.id))
            try fs.copyItem(at: file, to: store.archive(store.shared, generation.id))
            let installed = stack.layout.staging.appending(path: "fresh")
            try fs.moveItem(at: context.files.root, to: installed)
            try save("#!/bin/sh\necho '  --sandbox'\n", to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            let log = RestoreEventLog()
            try RestoreTrace.$installFixture.withValue({ destination in
                try fs.moveItem(at: installed, to: destination.files.root)
            }) {
                // Stop once the plan is published, before initializing a real candidate DB.
                try RestoreTrace.$beforeJournalWrite.withValue({ _ in throw POSIXError(.ENOSPC) }) {
                    XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                        executable: URL(fileURLWithPath: "/usr/bin/true"), reporter: log.reporter))
                }
            }
            XCTAssertEqual(log.events.last?.step, .prepareRedmine)
            XCTAssertEqual(log.events.compactMap(\.plan).last,
                           RestoreStep.candidate + [.stopServices, .switchData, .cleanUp])
        }
    }

    func testRestoreJournalFailuresKeepOriginalStepAndDetail() throws {
        for phase in [RedmineRestoreRecord.Phase.switching, .committed] {
            try withFixture { stack, settings in
                let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
                let id = UUID()
                let folder = try stack.redmineRestoreFolder(id, createParent: true)
                let candidate = try stack.redmineRestoreCandidate(context, folder: folder)
                try restoreSwapFolders(candidate, payload: "candidate")
                var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(folder), original: original, running: true)
                tx.previousScope = .full
                try writeRedmineRestore(tx, context: context)
                let log = RestoreEventLog()
                let trace = RestoreTrace(log.reporter)
                try RestoreTrace.$beforeJournalWrite.withValue({ writing in
                    if writing == phase { throw POSIXError(.ENOSPC) }
                }) {
                    try RestoreTrace.$probeFixture.withValue({}) {
                        XCTAssertThrowsError(try trace.run(stack, plan: RestoreStep.replacement(running: true)) {
                            trace.begin(.verifyRestore)
                            try stack.switchRedmineGeneration(tx, context: context, candidate: candidate, restored: original,
                                executable: URL(fileURLWithPath: "/usr/bin/true"), termination: .init(handleSignals: false), trace: trace)
                        })
                    }
                }
                let verified: RestoreStep = phase == .switching ? .verifyRestore : .checkResponse
                XCTAssertTrue(log.events.contains { $0.step == verified && $0.phase == .completed })
                XCTAssertTrue(log.events.contains { $0.detail == .recover })
                XCTAssertEqual(log.events.last?.step, phase == .switching ? .stopServices : .startRedmine)
                XCTAssertEqual(log.events.last?.detail, .commit)
                guard case .failed = log.events.last?.phase else { return XCTFail("Missing failure") }
                XCTAssertEqual(try requireInstalledRedmine(context), original)
            }
        }
    }

    func testRestoreProgressVerifiesAttachmentRowsAndThrottlesBytes() throws {
        try withFixture { stack, settings in
            let (context, journal) = try workspace(stack, installed: true)
            let log = RestoreEventLog()
            let trace = RestoreTrace(log.reporter)
            trace.begin(.verifyBackup)
            for done in 0...1000 { trace.amount(UInt64(done), of: 1000) }
            let counts = log.events.compactMap(\.amount)
            XCTAssertLessThan(counts.count, 150)
            XCTAssertEqual(counts.last?.completed, 1000)
            trace.begin(.verifyRestore)
            try directory(context.attachments, privateAccess: true)
            let file = context.attachments.appending(path: "a")
            try save("test", to: file)
            let digest = try RedminePayload(file)
            try directory(settings.client.deletingLastPathComponent())
            try save("#!/bin/sh\nprintf '61\\t4\\t\(digest.sha256)\\n61\\t4\\t\(digest.sha256)\\n'\n", to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            let db = RedmineDatabase(configuration: RedmineConfiguration(context: context, journal: journal))
            try verifyRedmineAttachments(db, attachments: context.attachments, work: stack.layout.staging, expected: 2, trace: trace)
            let amounts = log.events.filter { $0.step == .verifyRestore }.compactMap(\.amount)
            XCTAssertEqual(amounts.map(\.completed), [0, 1, 2])
            XCTAssertTrue(amounts.allSatisfy { $0.unit == .items && $0.total == 2 })
        }
    }

    func testRestoreProgressRejectsInvalidInput() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, archive) = try generationSQLFixture(store, application: "1.1.0", body: "GRANT;")
            let log = RestoreEventLog()
            XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: generation.id,
                executable: archive, reporter: log.reporter))
            XCTAssertEqual(log.events.last?.step, .checkData)
            XCTAssertEqual(log.events.last?.phase, .failed(.unchangedBeforeSwitch, .sql))
            var data = try Data(contentsOf: archive)
            data[0] ^= 1
            try data.write(to: archive)
            for missing in [false, true] {
                if missing { try fs.removeItem(at: archive) }
                let failure = RestoreEventLog()
                XCTAssertThrowsError(try stack.importRedmineGeneration(from: archive, id: "copy", reporter: failure.reporter))
                XCTAssertEqual(failure.events.last?.step, .verifyBackup)
                XCTAssertEqual(failure.events.last?.phase, .failed(.unchangedBeforeSwitch, .archive))
            }
        }
    }

    func testRestoreProgressFullSwitchReachesResponseCheckBeforeRollback() throws {
        try withFixture { stack, settings in
            let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
            let id = UUID()
            let folder = try stack.redmineRestoreFolder(id, createParent: true)
            let candidate = try stack.redmineRestoreCandidate(context, folder: folder)
            // This candidate has no installed app marker. The in-process check must reject it.
            try restoreSwapFolders(candidate, payload: "candidate")
            var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(folder), original: original, running: true)
            tx.previousScope = .full
            try writeRedmineRestore(tx, context: context)
            let log = RestoreEventLog()
            let trace = RestoreTrace(log.reporter)
            XCTAssertThrowsError(try trace.run(stack, plan: RestoreStep.replacement(running: true)) {
                try stack.switchRedmineGeneration(tx, context: context, candidate: candidate, restored: original,
                    executable: URL(fileURLWithPath: "/usr/bin/true"), termination: .init(handleSignals: false), trace: trace)
            })
            let steps = log.events.filter { $0.phase == .started }.map(\.step)
            XCTAssertEqual(steps, [.prepare, .stopServices, .switchData, .checkResponse])
            XCTAssertEqual(log.events.last?.step, .checkResponse)
            XCTAssertEqual(log.events.last?.phase, .failed(.recoveryNeeded, .other))
            XCTAssertEqual(try readRedmineRestore(context).phase, .rolledBack)
            XCTAssertEqual(try requireInstalledRedmine(context), original)
        }
    }

    func testRestoreProgressCommittedStartFailureAndInterruptedRecovery() throws {
        try withFixture { stack, settings in
            let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
            let id = UUID()
            let folder = try stack.redmineRestoreFolder(id, createParent: true)
            let candidate = try stack.redmineRestoreCandidate(context, folder: folder)
            try restoreSwapFolders(candidate, payload: "candidate")
            var tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(folder), original: original, running: true)
            tx.swaps = try RedmineRestoreSwap.Part.generationParts.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
            tx.phase = .committed
            tx.previousScope = .full
            try writeRedmineRestore(tx, context: context)
            let executable = URL(fileURLWithPath: "/usr/bin/true")
            let log = RestoreEventLog()
            let trace = RestoreTrace(log.reporter)
            XCTAssertThrowsError(try trace.run(stack) {
                try stack.recoverRedmineRestoreLocked(context, executable: executable, trace: trace, committed: true)
            })
            XCTAssertEqual(log.events.last?.step, .startRedmine)
            XCTAssertEqual(log.events.last?.phase, .failed(.placedButStartFailed, .other))
            XCTAssertEqual(try readRedmineRestore(context).phase, .committed)
            let retry = RestoreEventLog()
            XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: UUID(),
                executable: executable, reporter: retry.reporter))
            XCTAssertEqual(retry.events.last?.step, .prepare)
            XCTAssertEqual(retry.events.last?.phase, .failed(.recoveryNeeded, .other))
            XCTAssertTrue(retry.events.contains { $0.detail == .restartOriginal })
        }
    }
}
#endif

#if DEBUG
extension RedmineTests {
    private struct VerificationStamp: Equatable {
        let sha: String?
        let mode: mode_t
        let seconds, nanoseconds: Int
    }

    private func verificationSnapshot(_ root: URL) throws -> [String: VerificationStamp] {
        var result: [String: VerificationStamp] = [:]
        for name in try fs.subpathsOfDirectory(atPath: root.path) {
            let file = root.appending(path: name)
            var info = stat()
            XCTAssertEqual(lstat(file.path, &info), 0)
            let readable = info.st_mode & S_IFMT == S_IFREG && info.st_mode & 0o400 != 0
            // Creating and removing the private check folder changes its parent's mtime.
            let staging = name.hasSuffix("/dumps-staging")
            result[name] = .init(sha: readable ? try fileDigest(file).sha256 : nil, mode: info.st_mode,
                                 seconds: staging ? 0 : info.st_mtimespec.tv_sec,
                                 nanoseconds: staging ? 0 : info.st_mtimespec.tv_nsec)
        }
        return result
    }

    @discardableResult
    private func checkCopy(_ expected: RedmineGenerationVerification.Code, _ stack: LocalStack, _ context: RedmineContext,
                           _ id: UUID, _ source: RedmineGenerationSource, changing: Bool = false,
                           cancelDuringCopy: Bool = false, file: StaticString = #filePath, line: UInt = #line) throws
        -> RedmineGenerationVerification {
        let root = stack.home.deletingLastPathComponent()
        let copy = RedmineGenerationCopy(generation: id, source: source)
        let args = ["--site", context.site.id, "--generation", id.uuidString, "--source", source.rawValue, "--json"]
        func temporary() throws -> Set<String> {
            Set(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).filter { $0.hasPrefix(".redmine-verify-") })
        }
        let before = try verificationSnapshot(root)
        let folders = try temporary()
        return try ExecutionProbe.$reject.withValue({ XCTFail("Unexpected command or service: \($0)") }) {
            let listing = try stack.redmineGenerationCopies(id: context.site.id, creationID: context.creationId)
            XCTAssertTrue(listing.copies.contains(copy), file: file, line: line)
            var reports: [RedmineGenerationVerification] = []
            for cli in [false, true] {
                let cancellation = RedmineImportCancellation()
                let run = {
                    if cli {
                        let (result, json) = try CLI.verifyGeneration(args[...], stack: stack, cancellation: cancellation)
                        XCTAssertTrue(json)
                        return result
                    }
                    return DashboardModel.inspectCopy(copy, site: context.site.id, creationID: context.creationId,
                                                      stack: stack, cancellation: cancellation)
                }
                let report = try cancelDuringCopy
                    ? GenerationInspection.$copying.withValue({ cancellation.cancel() }, operation: run) : run()
                XCTAssertEqual(report.code, expected, file: file, line: line)
                XCTAssertEqual(report.source, source)
                XCTAssertEqual(report.generation, id)
                XCTAssertTrue(report.unchecked.contains(.attachmentReferences) && report.unchecked.contains(.rowCounts))
                XCTAssertTrue(Set(report.checked).isDisjoint(with: report.unchecked))
                XCTAssertEqual(try temporary(), folders, file: file, line: line)
                if !changing { XCTAssertEqual(try verificationSnapshot(root), before, file: file, line: line) }
                reports.append(report)
            }
            XCTAssertEqual(reports[0], reports[1], file: file, line: line)
            return reports[0]
        }
    }

    func testTransientVerificationUsesPrivateStaging() throws {
        try withQuitSaveFixture { stack, context, _ in
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, _) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true)
            let report = GenerationInspection.$beforeRemoval.withValue({ work in
                XCTAssertEqual(work.deletingLastPathComponent().path, stack.layout.staging.path)
                XCTAssertTrue(work.lastPathComponent.hasPrefix(".redmine-verify-"))
                XCTAssertFalse(entryIsMissing(work.appending(path: ".owner.json")))
            }) {
                stack.verifyRedmineGeneration(id: context.site.id, generation: generation.id, source: .pending)
            }
            XCTAssertEqual(report.code, .passed)
        }
    }

    func testTransientLegacyDiagnosticsAreReadOnly() throws {
        try withQuitSaveFixture { stack, context, _ in
            let legacy = stack.layout.staging.appending(path: ".redmine-restore-\(UUID())")
            try directory(legacy, privateAccess: true)
            try save("synthetic", to: legacy.appending(path: "db.sql"))
            let before = try verificationSnapshot(legacy)
            for _ in 0..<2 {
                let data = try JSONEncoder().encode(stack.redmineStatus(id: context.site.id))
                let status = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let items = try XCTUnwrap(status["temporaryData"] as? [[String: Any]])
                let item = try XCTUnwrap(items.first { $0["path"] as? String == legacy.path })
                XCTAssertEqual(item["logicalBytes"] as? Int, 9)
                XCTAssertEqual(item["reason"] as? String, "unmarked")
                try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
                XCTAssertEqual(try verificationSnapshot(legacy), before)
            }
        }
    }

    func testTransientStateRecordRefusesDirectory() throws {
        try withQuitSaveFixture { _, context, _ in
            try directory(context.recoveredDBIntent, privateAccess: true)
            let file = context.recoveredDBIntent.appending(path: "keep")
            try save("keep", to: file)
            XCTAssertThrowsError(try context.persistAgentScope(.full))
            XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "keep")
        }
    }

    private func killTransientWorker(_ home: URL, stage: String) throws {
        let job = Process()
        let executable = URL(fileURLWithPath: CommandLine.arguments[0])
        job.executableURL = executable
        let name = stage.hasPrefix("save:") ? "testTransientKilledSave" : "testTransientKilledRestore"
        if executable.lastPathComponent == "LRSRunner" {
            job.arguments = [name + "$"]
        } else {
            job.arguments = ["-XCTest", "LocalWebCoreTests.RedmineTests/" + name, Bundle(for: Self.self).bundlePath]
        }
        var env = ProcessInfo.processInfo.environment
        env["LRS_TRANSIENT_FIXTURE"] = home.path
        env["LRS_TRANSIENT_STAGE"] = stage
        job.environment = env
        try job.run()
        job.waitUntilExit()
        XCTAssertEqual(job.terminationReason, .uncaughtSignal, stage)
        XCTAssertEqual(job.terminationStatus, SIGKILL, stage)
    }

    func testTransientKilledSave() throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LRS_TRANSIENT_FIXTURE"], let stage = env["LRS_TRANSIENT_STAGE"] {
            var stack = LocalStack(home: URL(fileURLWithPath: path), redmineOnly: true)
            let probe = RedmineQuitCaptureProbe()
            stack.redmineSaveCapture = { config, generation, contents, work, scope in
                let result = try probe.capture(config: config, generation: generation, contents: contents, work: work, scope: scope)
                if stage == "save:dump" { raise(SIGKILL) }
                return result
            }
            try RedmineWork.$checkpoint.withValue({ point, _ in
                if stage == "save:" + point { raise(SIGKILL) }
            }) {
                _ = try stack.saveRedmine(id: "tracker")
            }
            return XCTFail("Did not reach \(stage)")
        }
        for point in ["beforeOwner", "owned", "dump", "sql", "copy", "beforeRename", "quarantined", "removing"] {
            try withQuitSaveFixture { stack, context, _ in
                try killTransientWorker(stack.home, stage: "save:" + point)
                let root = context.files.root
                let name = try XCTUnwrap(fs.contentsOfDirectory(atPath: root.path).first { $0.hasPrefix(".work-save-") }, point)
                let work = root.appending(path: name)
                if point == "dump" { XCTAssertFalse(entryIsMissing(work.appending(path: "dump.sql"))) }
                for _ in 0..<2 {
                    try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
                    if point == "beforeOwner" {
                        XCTAssertTrue(try fs.contentsOfDirectory(atPath: work.path).isEmpty)
                    } else {
                        XCTAssertTrue(entryIsMissing(work), point)
                    }
                }
            }
        }
    }

    func testTransientKilledRestore() throws {
        let env = ProcessInfo.processInfo.environment
        if let path = env["LRS_TRANSIENT_FIXTURE"], let stage = env["LRS_TRANSIENT_STAGE"] {
            let stack = LocalStack(home: URL(fileURLWithPath: path))
            let id = try XCTUnwrap(stack.redmineGenerationCopies(id: "tracker").copies.first?.generation)
            let source = try restoreReleaseSource(newerRestoreRelease(), requests: .init())
            try RedmineWork.$checkpoint.withValue({ point, _ in
                if point == stage || "verify:" + point == stage { raise(SIGKILL) }
            }) {
                if stage.hasPrefix("verify:") {
                    GenerationInspection.$beforeRemoval.withValue({ _ in
                        if stage == "verify:beforeRemoval" { raise(SIGKILL) }
                    }) {
                        _ = stack.verifyRedmineGeneration(id: "tracker", generation: id, source: .pending)
                    }
                    return
                }
                try RedmineReleaseSource.$current.withValue(source) {
                    try RestoreTrace.$installFixture.withValue({ candidate in
                        try Self.installTransientFixture(candidate)
                        if ["checkedData", "retiring", "scannedData"].contains(stage) { throw CreationMismatch() }
                        if stage == "candidate" {
                            let process = try XCTUnwrap(identity(getpid()))
                            try encode(ServiceRecord(process: process), to: candidate.files.record("mariadb"))
                            raise(SIGKILL)
                        }
                    }) {
                        try LocalStack.$beforeRedmineRegistrationWrite.withValue({
                            if stage == "rolledBack" { throw POSIXError(.ENOSPC) }
                            if stage == "placed" { raise(SIGKILL) }
                        }) {
                            _ = try stack.restoreRedmine(id: "tracker", generation: id, executable: URL(fileURLWithPath: "/usr/bin/true"))
                        }
                    }
                }
            }
            return XCTFail("Did not reach \(stage)")
        }
        for stage in ["beforeOwner", "owned", "copy", "sql", "checked", "candidate", "preparing", "switching",
                      "testing", "rolledBack", "committed", "publishing", "placed", "beforeRename", "quarantined",
                      "checkedData", "retiring", "scannedData", "removing", "verify:beforeOwner", "verify:owned", "verify:copy",
                      "verify:sql", "verify:beforeRemoval", "verify:beforeRename", "verify:quarantined", "verify:removing"] {
            try withFixture(localName: "l") { stack, settings in
                let (context, original) = try restoreSwitchWorkspace(stack, settings: settings)
                let store = RedmineGenerationStore(context: context)
                try store.prepareLocal()
                let (generation, file) = try generationSQLFixture(store, application: "1.1.0", body: "", release: newerRestoreRelease())
                let first = ["candidate", "publishing", "placed", "checkedData", "retiring", "scannedData"].contains(stage)
                if first {
                    try store.checkSharedDirectories(create: true)
                    try fs.copyItem(at: store.metadata(file.deletingLastPathComponent(), generation.id),
                                    to: store.metadata(store.shared, generation.id))
                    try fs.copyItem(at: file, to: store.archive(store.shared, generation.id))
                    try fs.removeItem(at: context.files.root)
                }
                try save("#!/bin/sh\nif [ \"$2\" = --help ]; then echo '  --sandbox'; fi\nexit 0\n", to: settings.client)
                XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
                let archive = first ? store.archive(store.shared, generation.id) : file
                let bytes = try Data(contentsOf: archive)
                try killTransientWorker(stack.home, stage: stage)
                let name = try XCTUnwrap(fs.contentsOfDirectory(atPath: stack.layout.staging.path).first { $0.hasPrefix(".redmine-") }, stage)
                let work = stack.layout.staging.appending(path: name)
                let committed = ["committed", "beforeRename", "quarantined", "removing"].contains(stage)
                let tx = committed ? try? readRedmineRestore(context) : nil
                for _ in 0..<2 {
                    try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
                    if stage == "beforeOwner" || stage == "verify:beforeOwner" {
                        XCTAssertTrue(try fs.contentsOfDirectory(atPath: work.path).isEmpty)
                    } else {
                        XCTAssertTrue(entryIsMissing(work), stage)
                        XCTAssertTrue(try fs.contentsOfDirectory(atPath: stack.layout.staging.path).isEmpty, stage)
                    }
                    XCTAssertEqual(try Data(contentsOf: archive), bytes)
                    XCTAssertTrue(entryIsMissing(context.restoreJournal))
                    if first && stage != "placed" {
                        XCTAssertTrue(entryIsMissing(context.files.root))
                    } else if committed || stage == "placed" {
                        XCTAssertEqual(try stack.redmineContext(context.site.id).journal().restoredGeneration, generation.id)
                        if let tx {
                            let folder = try stack.redmineRestoreFolder(tx.id, createParent: false)
                            let old = try stack.redmineRestoreCandidate(context, folder: folder)
                            XCTAssertEqual(try String(contentsOf: old.files.data.appending(path: "payload"), encoding: .utf8), "original")
                        }
                    } else {
                        XCTAssertEqual(try context.journal(), original)
                        XCTAssertEqual(try String(contentsOf: context.files.data.appending(path: "payload"), encoding: .utf8), "original")
                    }
                }
            }
        }
    }

    func testTransientInternalLinksAndSocketLeaveTargetsAlone() throws {
        try withQuitSaveFixture { stack, context, _ in
            let folder = try RedmineWork.create(context, kind: .restore, generation: UUID()).url
            let gems = folder.appending(path: "gems")
            try directory(gems, privateAccess: true)
            let file = context.attachments.appending(path: "example.bin")
            let before = try Data(contentsOf: file)
            try fs.createSymbolicLink(at: gems.appending(path: "file"), withDestinationURL: file)
            try fs.createSymbolicLink(at: gems.appending(path: "dir"), withDestinationURL: context.attachments)
            try fs.createSymbolicLink(at: gems.appending(path: "loop"), withDestinationURL: folder)
            let socket = stack.home.appending(path: "s")
            let endpoint = Endpoint.unix(socket.path)
            let fd = try endpoint.openSocket()
            let result = try endpoint.address { Darwin.bind(fd, $0, $1) }
            close(fd)
            XCTAssertEqual(result, 0)
            try fs.moveItem(at: socket, to: gems.appending(path: "stale.sock"))
            let bytes = try Data(contentsOf: folder.appending(path: ".owner.json")).count
            let item = try XCTUnwrap(stack.redmineStatus(id: context.site.id).temporaryData?.first { $0.path == folder.path })
            XCTAssertEqual(item.reason, "ready")
            XCTAssertEqual(item.logicalBytes, UInt64(bytes))
            try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
            XCTAssertTrue(entryIsMissing(folder))
            XCTAssertEqual(try Data(contentsOf: file), before)
        }
    }

    func testTransientDashboardSizeIsBoundToFolderAndNeverUsedForCleanup() throws {
        try withQuitSaveFixture { stack, context, _ in
            let id = context.site.id
            let workID = UUID()
            let folder = try RedmineWork.create(context, kind: .verify, generation: UUID(), id: workID).url
            let initial = try stack.redmineStatusForDashboard(id: id)
            let pipe = folder.appending(path: "unsupported")
            XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
            try stack.recoverRedmineRestore(id: id, executable: URL(fileURLWithPath: "/usr/bin/true"))
            XCTAssertFalse(entryIsMissing(pipe))
            XCTAssertEqual(unlink(pipe.path), 0)
            try fs.moveItem(at: folder, to: stack.home.appending(path: "old"))
            let replacement = try RedmineWork.create(context, kind: .verify, generation: UUID(), id: workID).url
            try save("replacement", to: replacement.appending(path: "extra"))
            let bytes = try Data(contentsOf: replacement.appending(path: ".owner.json")).count + 11
            let updated = try stack.redmineStatusForDashboard(id: id, previousStatus: initial)
            let item = try XCTUnwrap(updated.temporaryData?.first { $0.path == folder.path })
            XCTAssertEqual(item.logicalBytes, UInt64(bytes))
            let json = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(item)) as? [String: Any])
            XCTAssertEqual(Set(json.keys), ["path", "logicalBytes", "reason", "message", "nextAction"])
        }
    }

    func testTransientOtherSiteDiagnostics() throws {
        try withQuitSaveFixture { stack, context, _ in
            let other = try workspace(stack, id: "another", installed: true).0
            let id = context.site.id
            let program = URL(fileURLWithPath: "/usr/bin/true")
            let foreign = try RedmineWork.create(other, kind: .restore, generation: UUID()).url
            let active = try RedmineWork.create(other, kind: .verify, generation: UUID())
            var warnings = [String]()
            try stack.recoverRedmineRestore(id: id, executable: program) { warnings.append($0) }
            XCTAssertTrue(warnings.isEmpty)
            for status in [try stack.redmineStatus(id: id), try stack.redmineStatusForDashboard(id: id)] {
                XCTAssertFalse(status.temporaryData?.contains { $0.path == foreign.path || $0.path == active.url.path } == true)
            }
            XCTAssertFalse(entryIsMissing(foreign))
            XCTAssertTrue(try stack.redmineStatus(id: other.site.id).temporaryData?.contains { $0.path == foreign.path } == true)
            try active.remove()
            let registry = try Data(contentsOf: context.settings.sites)
            try encode([context.site], to: context.settings.sites)
            let item = try XCTUnwrap(stack.redmineStatusForDashboard(id: id).temporaryData?.first { $0.path == foreign.path })
            XCTAssertEqual(item.reason, "otherSite")
            XCTAssertTrue(item.message.contains(other.site.id))
            warnings.removeAll()
            try stack.recoverRedmineRestore(id: id, executable: program) { warnings.append($0) }
            XCTAssertTrue(warnings.contains { $0.contains(other.site.id) && $0.contains(foreign.path) })
            XCTAssertFalse(entryIsMissing(foreign))
            try registry.write(to: context.settings.sites)
            try stack.recoverRedmineRestore(id: other.site.id, executable: program)
            XCTAssertTrue(entryIsMissing(foreign))
        }
    }

    func testTransientOwnershipAndBusyRecovery() throws {
        try withQuitSaveFixture { stack, context, _ in
            let id = context.site.id
            let program = URL(fileURLWithPath: "/usr/bin/true")
            let other = try workspace(stack, id: "another", installed: true).0
            let work = try RedmineWork.create(context, kind: .restore, generation: UUID())
            let folder = work.url
            try save("fixture", to: folder.appending(path: "checked.sql"))
            try stack.recoverRedmineRestore(id: id, executable: program)
            XCTAssertTrue(try stack.redmineStatus(id: id).temporaryData?.contains { $0.path == folder.path && $0.reason == "busy" } == true)
            XCTAssertFalse(try stack.redmineStatusForDashboard(id: id).temporaryData?.contains { $0.path == folder.path } == true)
            try work.remove()
            XCTAssertTrue(entryIsMissing(folder))

            try fs.createSymbolicLink(at: folder, withDestinationURL: context.files.data)
            for field in ["siteID", "creationID", "home", "parent", "folder", "kind", "format", "broken", "permission", "markerLink", "candidate"] {
                let url = try RedmineWork.create(context, kind: .restore, generation: UUID()).url
                let marker = url.appending(path: ".owner.json")
                let data = try Data(contentsOf: marker)
                var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                switch field {
                case "permission": XCTAssertEqual(chmod(marker.path, 0o644), 0)
                case "markerLink":
                    let target = url.appending(path: "original")
                    try fs.moveItem(at: marker, to: target)
                    try fs.createSymbolicLink(at: marker, withDestinationURL: target)
                case "candidate": try fs.createSymbolicLink(at: url.appending(path: "candidate"), withDestinationURL: context.files.data)
                case "broken": try writeRedminePrivate(Data([0]), to: marker)
                default:
                    switch field {
                    case "siteID": fields[field] = other.site.id
                    case "kind": fields[field] = "verify"
                    case "creationID": fields[field] = UUID().uuidString
                    case "format": fields[field] = 999
                    default: fields[field] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(FolderIdentity(other.files.root)))
                    }
                    try writeRedminePrivate(JSONSerialization.data(withJSONObject: fields), to: marker)
                }
                try stack.recoverRedmineRestore(id: id, executable: program)
                XCTAssertFalse(entryIsMissing(url), field)
                let item = try XCTUnwrap(stack.redmineStatus(id: id).temporaryData?.first { $0.path == url.path })
                if field == "siteID" || field == "creationID" {
                    XCTAssertEqual(item.reason, "otherSite")
                    XCTAssertTrue(item.message.contains(field == "siteID" ? other.site.id : id))
                } else {
                    XCTAssertNotEqual(item.reason, "otherSite")
                }
            }
            XCTAssertEqual(try fs.destinationOfSymbolicLink(atPath: folder.path), context.files.data.path)
        }
    }

    func testTransientStartupRetryAndSweepEntrances() throws {
        try withQuitSaveFixture { stack, context, _ in
            let id = context.site.id
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, archive) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture")
            let before = try Data(contentsOf: archive)
            let legacy = stack.home.appending(path: "lrs-verify-\(UUID())")
            let full = stack.layout.staging.appending(path: "full-redmine-\(UUID())")
            for path in [legacy, full] {
                try directory(path, privateAccess: true)
                try save("fixture", to: path.appending(path: "db.sql"))
            }
            let snapshots = try [legacy, full].map(verificationSnapshot)
            let folders = try [RedmineWork.Kind.save, .verify, .restore].map {
                try RedmineWork.create(context, kind: $0, generation: generation.id).url
            }
            try RedmineWork.$legacyRoot.withValue(stack.home) {
                let diagnostics = try XCTUnwrap(stack.redmineStatusForDashboard(id: id).temporaryData)
                for path in [legacy, full] {
                    let item = try XCTUnwrap(diagnostics.first { $0.path == path.path })
                    XCTAssertEqual(item.logicalBytes, 7)
                    XCTAssertFalse(item.message.isEmpty || item.nextAction.isEmpty)
                }
                XCTAssertTrue(diagnostics.first { $0.path == legacy.path }?.nextAction.contains("Finder") == true)
            }
            try stack.locked {
                XCTAssertFalse(stack.cleanupRedmineWork(id: id, creationID: context.creationId))
            }
            XCTAssertTrue(folders.allSatisfy { !entryIsMissing($0) })
            XCTAssertTrue(stack.cleanupRedmineWork(id: id, creationID: context.creationId))
            XCTAssertTrue(folders.allSatisfy(entryIsMissing))
            let scratch = try RedmineWork.create(context, kind: .restore, generation: generation.id).url
            XCTAssertEqual(stack.verifyRedmineGeneration(id: id, generation: generation.id, source: .pending).code, .passed)
            XCTAssertTrue(entryIsMissing(scratch))
            XCTAssertEqual(try Data(contentsOf: archive), before)
            let other = try RedmineWork.create(context, kind: .verify, generation: generation.id).url
            _ = try stack.saveRedmine(id: id)
            XCTAssertTrue(entryIsMissing(other))
            let stale = try RedmineWork.create(context, kind: .save, generation: generation.id).url
            XCTAssertThrowsError(try stack.restoreRedmine(id: id, generation: UUID(), executable: archive))
            XCTAssertTrue(entryIsMissing(stale))
            XCTAssertEqual(try [legacy, full].map(verificationSnapshot), snapshots)
        }
    }

    func testTransientCandidateRequiresStoppedUnusedDatabase() throws {
        try withQuitSaveFixture { stack, context, _ in
            let candidate: RedmineContext
            let folder: URL
            do {
                let work = try RedmineWork.create(context, kind: .restore, generation: UUID())
                folder = work.url
                candidate = try RedmineContext(settings: context.settings, site: context.site, home: context.home,
                                                workspace: folder.appending(path: "candidate"))
                try stack.createRedmineWorkspace(candidate, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0),
                                                 locale: "ja", workspaceCreated: work.recordCandidate)
                try Self.makeStoppedDatabaseEvidence(candidate, journal: candidate.journal())
            }
            func recover() throws {
                try stack.recoverRedmineRestore(id: context.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
            }
            let file = candidate.files.record("mariadb")
            try encode(ServiceRecord(process: XCTUnwrap(identity(getpid()))), to: file)
            try recover()
            XCTAssertFalse(entryIsMissing(folder))
            XCTAssertTrue(try stack.redmineStatus(id: context.site.id).temporaryData?.contains {
                $0.path == folder.path && $0.reason == "candidate"
            } == true)
            try removeRedmineRecord(file)
            try LocalStack.$databaseFileUnused.withValue({ _ in false }) {
                try recover()
                XCTAssertFalse(entryIsMissing(folder))
            }
            try stack.withLocalLock(at: candidate.supervisorLock) {
                XCTAssertFalse(stack.cleanupRedmineWork(id: context.site.id, creationID: context.creationId))
                XCTAssertFalse(entryIsMissing(folder))
            }
            try recover()
            XCTAssertTrue(entryIsMissing(folder))
        }
    }

    func testTransientQuarantineChecksPinnedIdentityAndRestoreReportsFailure() throws {
        try withFixture(localName: "l") { stack, settings in
            let (context, _) = try restoreSwitchWorkspace(stack, settings: settings)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let release = try newerRestoreRelease()
            let (generation, file) = try generationSQLFixture(store, application: "1.1.0", body: "", release: release)
            try save("#!/bin/sh\nif [ \"$2\" = --help ]; then echo '  --sandbox'; fi\nexit 0\n", to: settings.client)
            XCTAssertEqual(chmod(settings.client.path, 0o700), 0)
            let moved = stack.home.appending(path: "moved")
            let result = try RedmineWork.$checkpoint.withValue({ point, url in
                guard point == "quarantined" else { return }
                do {
                    try fs.moveItem(at: url, to: moved)
                    try directory(url, privateAccess: true)
                    try save("foreign", to: url.appending(path: "keep"))
                } catch { XCTFail("Could not substitute fixture") }
            }) {
                try RedmineReleaseSource.$current.withValue(restoreReleaseSource(release, requests: .init())) {
                    try RestoreTrace.$installFixture.withValue({ try Self.installTransientFixture($0) }) {
                        try stack.restoreRedmine(id: context.site.id, generation: generation.id, executable: file)
                    }
                }
            }
            XCTAssertEqual(result.generation.id, generation.id)
            let name = try XCTUnwrap(fs.contentsOfDirectory(atPath: stack.layout.staging.path).first { $0.hasSuffix(".removing") })
            let substituted = stack.layout.staging.appending(path: name)
            XCTAssertTrue(result.warnings.contains { $0.contains(substituted.path) })
            try stack.recoverRedmineRestore(id: context.site.id, executable: file)
            XCTAssertEqual(try String(contentsOf: substituted.appending(path: "keep"), encoding: .utf8), "foreign")
            XCTAssertFalse(entryIsMissing(moved.appending(path: "checked.sql")))
        }
    }

    func testVerifyGenerationCleanupFailureIsNotPassed() throws {
        try withFixture(markProduct: true) { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, _) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true)
            let args = ["--site", context.site.id, "--generation", generation.id.uuidString, "--source", "pending", "--json"]
            let (report, _) = try GenerationInspection.$beforeRemoval.withValue({ work in
                // Remove the synthetic contents before simulating a failed removal.
                try fs.removeItem(at: work)
                throw POSIXError(.EACCES)
            }) {
                try CLI.verifyGeneration(args[...], stack: stack, cancellation: .init())
            }
            XCTAssertTrue(report.checked.contains(.sql))
            XCTAssertEqual(report.code, .internalError)
            XCTAssertTrue(report.warnings.contains { $0.contains(".redmine-verify-") })
        }
    }

    func testVerifyGenerationCancellationDuringRemovalRespectsCleanupFailure() throws {
        try withFixture(markProduct: true) { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, _) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true)
            let args = ["--site", context.site.id, "--generation", generation.id.uuidString, "--source", "pending", "--json"]
            for failRemoval in [false, true] {
                let cancellation = RedmineImportCancellation()
                let (report, _) = try GenerationInspection.$beforeRemoval.withValue({ work in
                    cancellation.cancel()
                    if failRemoval {
                        try fs.removeItem(at: work)
                        throw POSIXError(.EACCES)
                    }
                }) {
                    try CLI.verifyGeneration(args[...], stack: stack, cancellation: cancellation)
                }
                XCTAssertTrue(cancellation.requested)
                XCTAssertTrue(report.checked.contains(.sql))
                XCTAssertEqual(report.code, failRemoval ? .internalError : .cancelled)
                XCTAssertEqual(report.warnings.contains { $0.contains(".redmine-verify-") }, failRemoval)
            }
        }
    }

    func testVerifyGenerationLocationsAndReadOnlyFailures() throws {
        try withFixture(markProduct: true) { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, pending) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true)
            let id = generation.id
            let receipt = store.metadata(pending.deletingLastPathComponent(), id)
            let bytes = try Data(contentsOf: pending)
            let metadata = try Data(contentsOf: receipt)
            let folders = [store.retained.appending(path: id.uuidString), store.shared, store.legacy]
            for folder in folders {
                try directory(folder, privateAccess: true)
                try writeRedminePrivate(bytes, to: store.archive(folder, id))
                try writeRedminePrivate(metadata, to: store.metadata(folder, id))
            }
            try directory(context.attachments, privateAccess: true)
            try directory(context.files.run, privateAccess: true)
            for file in [context.attachments.appending(path: "example"), context.files.data.appending(path: "fixture"),
                         context.files.record("mariadb"), context.restoreJournal, store.pruneMarker(UUID()),
                         store.metadata(store.receipts, id)] {
                try writeRedminePrivate(Data("fixture".utf8), to: file)
            }
            try RedmineSaveStatus(lastSuccessAt: Date(), creationID: context.creationId).write(context)
            var history = try RedmineRunHistory.read(context)
            history.lastLocalAt = Date()
            history.lastPublishedAt = Date()
            try writeRedminePrivate(history.encoded(), to: RedmineRunHistory.url(context))
            try removeIfPresent(stack.home.appending(path: ".lock"))
            for location in RedmineGenerationSource.allCases {
                let result = try checkCopy(.passed, stack, context, id, location)
                XCTAssertEqual(result.unchecked, [.attachmentReferences, .rowCounts, .cipherKey, .restore])
                XCTAssertTrue(result.warnings.isEmpty)
                for language in ["ja", "en"] {
                    let text = Localization.$languageOverride.withValue(language) { result.summary }
                    XCTAssertFalse(text.contains("verify."))
                }
            }
            let archive = store.archive(store.shared, id)
            let record = store.metadata(store.shared, id)
            try fs.removeItem(at: record)
            try checkCopy(.missingReceipt, stack, context, id, .shared)
            try writeRedminePrivate(metadata, to: record)
            try fs.removeItem(at: archive)
            try checkCopy(.missingArchive, stack, context, id, .shared)
            try checkCopy(.passed, stack, context, id, .legacy)
            try writeRedminePrivate(bytes, to: archive)
            XCTAssertEqual(chmod(archive.path, 0), 0)
            try checkCopy(.unreadable, stack, context, id, .shared)
            XCTAssertEqual(chmod(archive.path, 0o600), 0)
            var altered = bytes
            altered[0] ^= 1
            try writeRedminePrivate(altered, to: archive)
            try checkCopy(.sha256Mismatch, stack, context, id, .shared)
            try writeRedminePrivate(bytes + Data([0]), to: archive)
            try checkCopy(.sizeMismatch, stack, context, id, .shared)
            try writeRedminePrivate(bytes, to: archive)
            for (field, value, expected) in [
                ("id", UUID().uuidString as Any, RedmineGenerationVerification.Code.identityMismatch),
                ("creationId", UUID().uuidString, .identityMismatch), ("site", "other", .identityMismatch),
                ("database", "other", .identityMismatch), ("version", 99, .unsupportedFormat),
                ("format", "other", .unsupportedFormat)
            ] {
                var json = try XCTUnwrap(JSONSerialization.jsonObject(with: metadata) as? [String: Any])
                var info = try XCTUnwrap(json["generation"] as? [String: Any])
                info[field] = value
                json["generation"] = info
                try writeRedminePrivate(JSONSerialization.data(withJSONObject: json), to: record)
                try checkCopy(expected, stack, context, id, .shared)
            }
            try writeRedminePrivate(Data("{".utf8), to: record)
            try checkCopy(.invalidStructure, stack, context, id, .shared)
            try writeRedminePrivate(metadata, to: record)
            let marker = RedminePruneMarker(generation: id, prunedAt: Date(), mac: "fixture",
                                            reason: "retention", archive: try RedminePayload(archive))
            try encode(marker, to: store.pruneMarker(id))
            try checkCopy(.pruning, stack, context, id, .shared)
            try fs.moveItem(at: archive, to: store.pruningArchive(id))
            try checkCopy(.pruning, stack, context, id, .shared)
            try fs.removeItem(at: store.pruningArchive(id))
            try checkCopy(.pruned, stack, context, id, .shared)
            try checkCopy(.passed, stack, context, id, .retained)
            try fs.removeItem(at: store.archive(store.legacy, id))
            try fs.createSymbolicLink(at: store.archive(store.legacy, id), withDestinationURL: pending)
            try checkCopy(.unreadable, stack, context, id, .legacy)
        }
    }

    func testVerifyGenerationChangesSpaceAndCancellation() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, archive) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture")
            let id = generation.id
            let record = store.metadata(archive.deletingLastPathComponent(), id)
            try checkCopy(.cancelled, stack, context, id, .pending, cancelDuringCopy: true)
            for target in [archive, record] {
                let data = try Data(contentsOf: target)
                try GenerationInspection.$copying.withValue({
                    do { try writeRedminePrivate(data, to: target) } catch { XCTFail("replacement failed") }
                }) {
                    try checkCopy(.changed, stack, context, id, .pending, changing: true)
                }
            }
            for stage in ["", "generation.tar.gz", "archive/db.sql.gz", "db.sql"] {
                let report = try GenerationInspection.$availableBytes.withValue({ work in
                    XCTAssertTrue((try? requireRedminePrivate(work, mode: 0o700, type: S_IFDIR)) != nil)
                    return stage.isEmpty || !entryIsMissing(work.appending(path: stage)) ? 0 : UInt64.max
                }) {
                    try checkCopy(.insufficientSpace, stack, context, id, .pending)
                }
                if stage == "db.sql" { XCTAssertEqual(report.stage, .expansion) }
            }
        }
    }

    func testVerifyGenerationArchiveSQLAndRestoreRecheck() throws {
        try withFixture(markProduct: true) { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            try directory(context.files.run, privateAccess: true)
            try context.prepareRuntime()
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (invalid, _) = try generationSQLFixture(store, application: "1.2.0", body: "GRANT;")
            try checkCopy(.invalidSQL, stack, context, invalid.id, .pending)
            let (generation, archive) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture")
            let id = generation.id
            let receipt = store.metadata(archive.deletingLastPathComponent(), id)
            let good = try checkCopy(.passed, stack, context, id, .pending)
            XCTAssertTrue(good.unchecked.contains(.contentDigest))
            let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
            func invoke(_ source: String) -> CommandResult {
                command(cli, ["--home", stack.home.path, "redmine", "verify-generation", "--site", context.site.id,
                              "--generation", id.uuidString, "--source", source, "--json"])
            }
            let success = invoke("pending")
            XCTAssertEqual(success.code, 0)
            XCTAssertEqual(try JSONDecoder().decode(RedmineGenerationVerification.self, from: Data(success.text.utf8)).code, .passed)
            XCTAssertEqual(invoke("published").code, 2)
            func refreshReceipt() throws {
                let record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
                try writeRedminePrivate(JSONEncoder().encode(record), to: receipt)
            }
            try writeRedminePrivate(Data("broken".utf8), to: archive)
            try refreshReceipt()
            try checkCopy(.invalidStructure, stack, context, id, .pending)
            let failure = invoke("pending")
            XCTAssertEqual(failure.code, 1)
            XCTAssertEqual(try JSONDecoder().decode(RedmineGenerationVerification.self, from: Data(failure.text.utf8)).code, .invalidStructure)
            XCTAssertThrowsError(try stack.restoreRedmine(id: context.site.id, generation: id, executable: cli)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.invalid-archive"))
            }
            try fs.removeItem(at: archive)
            XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", receipt.path], outputFile: archive).ok)
            try refreshReceipt()
            try checkCopy(.invalidStructure, stack, context, id, .pending)
            try fs.removeItem(at: archive)
            try directory(context.attachments, privateAccess: true)
            try RedmineArchive.pack(["."], in: context.attachments, to: archive)
            try refreshReceipt()
            try checkCopy(.missingContent, stack, context, id, .pending)
            try fs.removeItem(at: archive)
            try fs.removeItem(at: receipt)
            let folder = archive.deletingLastPathComponent()
            for member in RedmineImportInput.archives + ["SHA256SUMS"] {
                try save("fixture", to: folder.appending(path: member))
            }
            let unsupported = try checkCopy(.unsupportedFormat, stack, context, id, .pending)
            XCTAssertTrue(unsupported.summary.contains("redmine import --check-only"))
            try directory(store.shared)
            try save("fixture", to: store.shared.appending(path: "\(id).lws"))
            let full = try checkCopy(.unsupportedFormat, stack, context, id, .shared)
            XCTAssertTrue(full.summary.contains("site-backup verify"))
        }
    }

    func testVerifyGenerationRehashesMembersAndContent() throws {
        try withFixture { stack, _ in
            let (context, _) = try workspace(stack, installed: true)
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let (generation, archive) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true)
            let id = generation.id
            let contents = context.files.root.appending(path: "fixture")
            try directory(contents, privateAccess: true)
            _ = try RedmineArchive.unpack(archive, into: contents)
            let manifestURL = contents.appending(path: "manifest.json")
            var manifest = try decode(RedmineBackupManifest.self, from: manifestURL)
            manifest.contentDigest = String(repeating: "0", count: 64)
            try encode(manifest, to: manifestURL)
            func repackage() throws {
                try fs.removeItem(at: archive)
                try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: contents, to: archive)
                let record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive))
                try writeRedminePrivate(JSONEncoder().encode(record), to: store.metadata(archive.deletingLastPathComponent(), id))
                try RedmineBackupManifest.verifyForListing(record, archive: archive)
            }
            try repackage()
            XCTAssertEqual(try checkCopy(.sha256Mismatch, stack, context, id, .pending).stage, .contentDigest)
            let payload = contents.appending(path: "files.tar.gz")
            var data = try Data(contentsOf: payload)
            data[0] ^= 1
            try writeRedminePrivate(data, to: payload)
            try repackage()
            XCTAssertEqual(try checkCopy(.sha256Mismatch, stack, context, id, .pending).stage, .payloads)
        }
    }

    @MainActor
    func testVerifyGenerationDashboardWorkerAndCancellation() async throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "runtime"), redmineOnly: true)
        try stack.initialize(sharedRoot: root.appending(path: "shared"))
        let (context, _) = try workspace(stack, installed: true)
        let store = RedmineGenerationStore(context: context)
        try store.prepareLocal()
        let (generation, _) = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture")
        let model = DashboardModel(stack: stack, readStatus: { _ in
            XCTFail("Verification must not refresh status")
            throw CreationMismatch()
        })
        let before = try verificationSnapshot(root)
        let listing = try await model.generationCopies(context.site.id, creationID: context.creationId)
        let copy = try XCTUnwrap(listing.copies.first)
        XCTAssertEqual(copy.generation, generation.id)
        for cancel in [false, true] {
            model.verifyGeneration(copy, site: context.site.id, creationID: context.creationId)
            XCTAssertNotNil(model.verificationProgress)
            if cancel { model.cancelVerification() }
            let deadline = ContinuousClock.now + .seconds(10)
            while model.busy && ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(model.verificationProgress)
            XCTAssertEqual(model.verificationResult?.code, cancel ? .cancelled : .passed)
            XCTAssertNil(model.configuration)
            XCTAssertEqual(try verificationSnapshot(root), before)
        }
    }
}
#endif

extension RedmineTests {
    func testIncidentTarSignalIsInterruption() throws {
        try withQuitSaveFixture { stack, context, _ in
            let signal = command(URL(fileURLWithPath: "/bin/sh"), ["-c", "trap - TERM; kill -TERM $$"])
            XCTAssertEqual(signal.code, SIGTERM)
            XCTAssertEqual(signal.signal, SIGTERM)
            try ExecutionProbe.$tar.withValue({ signal }) {
                XCTAssertThrowsError(try stack.saveRedmine(id: context.site.id)) { error in
                    XCTAssertEqual((error as? LocalWebError)?.message, StoredMessage("redmine.backup-interrupted"))
                }
            }
            XCTAssertEqual(try RedmineRunHistory.read(context).runs.first?.result, .interrupted)
        }
    }

    func testIncidentSupervisorGoneBeforePauseAcknowledgement() throws {
        try withFixture(markProduct: true) { fixture, _ in
            let stack = LocalStack(home: fixture.home, redmineOnly: true)
            let (context, journal) = try workspace(stack, installed: true)
            try prepareQuitSaveFixture(context, journal: journal)
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: context)
            let request = context.backupRequest
            let stopped = expectation(description: "Supervisor stopped after the request")
            DispatchQueue.global().async {
                defer { stopped.fulfill() }
                guard eventually(seconds: 5, { !entryIsMissing(request) }) else { return XCTFail("No pause request") }
                supervisor.terminate()
            }
            let start = ContinuousClock.now
            let run = RedmineRunRecorder(context, trigger: .quit)
            XCTAssertThrowsError(try stack.withRedmineBackupWindow(.init(context: context, journal: journal),
                termination: .init(handleSignals: false), scope: .full, run: run) {
                XCTFail("Cannot capture after supervisor exit")
            }) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.backup-supervisor-gone"))
                XCTAssertEqual(RedmineBackupCause.classify($0).rawValue, "redmine.backup-supervisor-gone")
            }
            wait(for: [stopped], timeout: 6)
            XCTAssertLessThan(start.duration(to: .now), .seconds(10))
            XCTAssertTrue(entryIsMissing(request))
            XCTAssertFalse(try databaseOperationIsActive(context.backupLock))
        }
    }

    func testIncidentGenerationChangesBeforePauseAcknowledgement() throws {
        for trigger in [RedmineRun.Trigger.manual, .periodic, .handoff] {
            try withQuitSaveFixture(running: true) { stack, context, _ in
                let ack = try XCTUnwrap(context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck))
                let next = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                                                        scope: .full, supervisor: ack.supervisor, database: ack.database)
                let changed = expectation(description: "Replaced generation while waiting")
                DispatchQueue.global().async {
                    defer { changed.fulfill() }
                    guard eventually(seconds: 5, { !entryIsMissing(context.backupRequest) }) else { return XCTFail("No request") }
                    do { try context.publishScope(next) }
                    catch { XCTFail("Could not publish the next generation: \(error)") }
                }
                let start = ContinuousClock.now
                let config = RedmineConfiguration(context: context, journal: try context.journal())
                let run = trigger == .handoff ? nil : RedmineRunRecorder(context, trigger: trigger)
                try RedmineBackupProbe.$response.withValue({ XCTFail("Must not wait for a different generation"); return true }) {
                    XCTAssertThrowsError(try stack.withRedmineBackupWindow(config, termination: .init(handleSignals: false),
                        requireRunning: trigger != .manual, scope: trigger == .handoff ? nil : .full,
                        periodic: trigger == .periodic ? (ack.generation, run) : nil, run: run) {
                        XCTFail("Cannot capture a replacement generation")
                    }) {
                        XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.backup-maintenance-unavailable"))
                        XCTAssertEqual(RedmineBackupCause.classify($0).rawValue, "redmine.backup-maintenance-unavailable")
                    }
                }
                wait(for: [changed], timeout: 6)
                XCTAssertLessThan(start.duration(to: .now), .seconds(10))
                XCTAssertTrue(entryIsMissing(context.backupRequest))
                XCTAssertFalse(try databaseOperationIsActive(context.backupLock))
            }
        }
    }

    func testIncidentCancellationKeepsLeaseUntilPauseAcknowledgement() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let token = RedmineSaveCancellation()
            let config = RedmineConfiguration(context: context, journal: try context.journal())
            let acknowledged = expectation(description: "Live supervisor acknowledged the cancelled request")
            DispatchQueue.global().async {
                defer { acknowledged.fulfill() }
                guard eventually(seconds: 5, { !entryIsMissing(context.backupRequest) }) else { return XCTFail("No request") }
                token.cancel()
                Thread.sleep(forTimeInterval: 0.3)
                do {
                    let active = try databaseOperationIsActive(context.backupLock)
                    XCTAssertTrue(active)
                    try writeRedminePrivate(Data(contentsOf: context.backupRequest), to: context.backupReady)
                } catch { XCTFail("Could not acknowledge the request: \(error)") }
            }
            try RedmineBackupProbe.$response.withValue({ true }) {
                XCTAssertThrowsError(try stack.withRedmineBackupWindow(config,
                    termination: .init(handleSignals: false, cancellation: token), scope: .full) {
                    XCTFail("Must not capture after cancellation")
                }) { XCTAssertEqual(RedmineBackupCause.classify($0), .cancelled) }
            }
            wait(for: [acknowledged], timeout: 6)
            XCTAssertTrue(entryIsMissing(context.backupRequest))
        }
    }

    func testIncidentSupervisorGoneAfterCapture() throws {
        try withFixture(markProduct: true) { fixture, _ in
            let stack = LocalStack(home: fixture.home, redmineOnly: true)
            let (context, journal) = try workspace(stack, installed: true)
            try prepareQuitSaveFixture(context, journal: journal)
            let supervisor = try runFixtureSupervisor(context)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: context)
            let request = context.backupRequest, ready = context.backupReady
            DispatchQueue.global().async {
                _ = eventually(seconds: 5) {
                    guard let data = try? Data(contentsOf: request) else { return false }
                    return (try? writeRedminePrivate(data, to: ready)) != nil
                }
            }
            let config = RedmineConfiguration(context: context, journal: journal)
            let run = RedmineRunRecorder(context, trigger: .quit)
            let value = try stack.withRedmineBackupWindow(config, termination: .init(handleSignals: false), scope: .full, run: run) {
                self.stopFixtureSupervisor(supervisor)
                return 42
            }
            XCTAssertEqual(value, 42)
            XCTAssertEqual(run.recoveryCause, .supervisorGone)
        }
    }
}

extension RedmineTests {
    func testIncidentArchiveLimitsAndCommandCauses() throws {
        try withQuitSaveFixture { _, context, _ in
            let input = context.attachments.appending(path: "example.bin")
            let file = context.files.root.appending(path: "files.tar.gz")
            XCTAssertEqual(try RedmineArchive.regularSize(input, limit: 3), 3)
            XCTAssertThrowsError(try RedmineArchive.regularSize(input, limit: 2)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.archive-size-limit", "3 B", "2 B"))
                XCTAssertEqual(RestoreCause($0), .archive)
            }
            XCTAssertThrowsError(try RedmineArchive.regularSize(file)) {
                XCTAssertEqual(RedmineBackupCause.classify($0), .missing)
            }
            try Data([4]).write(to: context.attachments.appending(path: "other"))
            try RedmineArchive.pack(["example.bin", "other"], in: context.attachments, to: file)
            XCTAssertEqual(try RedmineArchive.scan(file, entryLimit: 2).entries, 2)
            XCTAssertThrowsError(try RedmineArchive.scan(file, entryLimit: 1)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.archive-count-limit", "2", "1"))
                XCTAssertEqual(RedmineRun.Cause($0), .archive)
            }
            let bytes = try RedmineArchive.expandedSize(file, cancelled: { false })
            XCTAssertEqual(try RedmineArchive.scan(file, limit: bytes).entries, 2)
            XCTAssertThrowsError(try RedmineArchive.scan(file, limit: bytes - 1)) {
                XCTAssertEqual(RedmineBackupCause.classify($0), .size)
            }
            XCTAssertEqual(try RedmineArchive.attachmentFiles(in: context.attachments, entryLimit: 3).count, 2)
            XCTAssertThrowsError(try RedmineArchive.attachmentFiles(in: context.attachments, entryLimit: 2))
            let cases: [(CommandResult, RedmineBackupCause)] = [
                (.init(code: 15, text: ""), .creation), (.init(code: -1, text: "", timedOut: true), .timeout),
                (.init(code: 15, text: "", signal: SIGTERM), .interrupted), (.init(code: -1, text: "", cancelled: true), .cancelled),
                (.init(code: -1, text: "", ioError: ENOSPC), .space), (.init(code: 1, text: "No space left on device"), .space),
                (.init(code: -1, text: "", ioError: EACCES), .unreadable)]
            for (result, cause) in cases {
                XCTAssertThrowsError(try result.checkBackupCommand(.creation)) {
                    XCTAssertEqual(RedmineBackupCause.classify($0), cause)
                    if cause.interruptedSave { XCTAssertEqual(RestoreCause($0), .interrupted) }
                }
            }
            for language in ["en", "ja"] {
                let bundle = try XCTUnwrap(Localization.resourceBundle(in: Localization.bundle, language: language))
                for cause in RedmineBackupCause.allCases {
                    XCTAssertNotEqual(bundle.localizedString(forKey: cause.rawValue, value: nil, table: nil), cause.rawValue)
                }
            }
        }
    }

    func testIncidentEntryLimitsWithArchiveRoot() throws {
        try withQuitSaveFixture { _, context, _ in
            let root = context.attachments
            let limit = 3
            // The writer enumerates descendants only. One file and one empty
            // directory fill its strict < 3 limit. Packing "." adds a root header.
            try directory(root.appending(path: "empty"))
            XCTAssertEqual(try RedmineArchive.attachmentFiles(in: root, entryLimit: limit), ["example.bin"])
            let archive = context.files.root.appending(path: "root.tar.gz")
            try RedmineArchive.pack(["."], in: root, to: archive)
            XCTAssertEqual(try RedmineArchive.scan(archive, entryLimit: limit).entries, 2)
            // The leading "./" is checked but never inserted into entries.
            // The reader accepts up to 3 descendants, even with that header.
            try Data([4]).write(to: root.appending(path: "third"))
            XCTAssertThrowsError(try RedmineArchive.attachmentFiles(in: root, entryLimit: limit)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.archive-count-limit", "3", "2"))
            }
            let atLimit = context.files.root.appending(path: "reader-limit.tar.gz")
            try RedmineArchive.pack(["."], in: root, to: atLimit)
            XCTAssertEqual(try RedmineArchive.scan(atLimit, entryLimit: limit).entries, 3)
            try Data([5]).write(to: root.appending(path: "fourth"))
            let overLimit = context.files.root.appending(path: "over-limit.tar.gz")
            try RedmineArchive.pack(["."], in: root, to: overLimit)
            XCTAssertThrowsError(try RedmineArchive.scan(overLimit, entryLimit: limit)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("redmine.archive-count-limit", "4", "3"))
            }
        }
    }

    func testIncidentUnsafeAttachmentSourceAndCloneAreRejected() throws {
        try withQuitSaveFixture { _, context, _ in
            let work = try redmineWorkDirectory(context)
            let archive = work.appending(path: "files.tar.gz")
            let termination = RedmineTermination(handleSignals: false)
            let copy = try RedmineAttachmentSnapshot.capture(context.attachments, work: work,
                                                             archive: archive, termination: termination)
            guard !copy.packed else { throw XCTSkip("Clone validation needs a cloning volume") }
            try fs.linkItem(at: copy.root.appending(path: "example.bin"), to: work.appending(path: "other"))
            XCTAssertThrowsError(try copy.prepare(archive: archive, termination: termination))
            try fs.createSymbolicLink(at: context.attachments.appending(path: "link"), withDestinationURL: work)
            XCTAssertThrowsError(try RedmineAttachmentSnapshot.capture(context.attachments, work: work,
                archive: archive, termination: termination, clone: { _, _ in XCTFail("unsafe source"); return false }))
            XCTAssertTrue(entryIsMissing(archive))
        }
    }

    func testOperationArchiveMeasurements() throws {
        try withQuitSaveFixture { _, context, _ in
            let recorder = RedmineRunRecorder(context, trigger: .manual)
            XCTAssertThrowsError(try RedmineArchive.checkSize(17 << 30, limit: 16 << 30)) { recorder.failed($0) }
            XCTAssertThrowsError(try RedmineArchive.checkCount(250_001, limit: 250_000)) { recorder.cleanupFailed($0) }
            recorder.checkpoint(.failed)
            let history = try RedmineRunHistory.read(context)
            let run = try XCTUnwrap(history.runs.first)
            let log = try Data(contentsOf: context.files.logs.appending(path: "operations.log"))
            for data in [try JSONEncoder().encode(run), Data(try XCTUnwrap(log.split(separator: 10).last))] {
                let row = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
                let primary = row["measurement"] as? [String: NSNumber]
                let cleanup = row["cleanupMeasurement"] as? [String: NSNumber]
                XCTAssertEqual(primary?["actual"]?.uint64Value, 17 << 30)
                XCTAssertEqual(primary?["limit"]?.uint64Value, 16 << 30)
                XCTAssertEqual(cleanup?["actual"]?.uint64Value, 250_001)
                XCTAssertEqual(cleanup?["limit"]?.uint64Value, 250_000)
            }
        }
    }

    func testIncidentHistoryAndStatusWithoutOptionalFields() throws {
        try withQuitSaveFixture { _, context, _ in
            let now = Date()
            var history = RedmineRunHistory(schema: 1, creationID: context.creationId)
            history.record(.init(id: UUID(), trigger: .manual, slot: nil, retry: 0, startedAt: now, endedAt: now, result: .success))
            try writeRedminePrivate(history.encoded(), to: RedmineRunHistory.url(context))
            try writeRedminePrivate(JSONSerialization.data(withJSONObject: ["creationID": context.creationId.uuidString]),
                                    to: context.files.state.appending(path: "save-status.json"))
            let row = try XCTUnwrap(RedmineRunHistory.read(context).runs.first)
            XCTAssertNil(row.causeCode)
            XCTAssertNil(row.recovery)
            XCTAssertNil(try RedmineSaveStatus.read(context).recovery)
        }
    }

    func testIncidentOperationLogIsPrivateBoundedAndTyped() throws {
        try withQuitSaveFixture { stack, context, _ in
            let log = context.files.logs.appending(path: "operations.log")
            let old = log.appendingPathExtension("1")
            let run = RedmineRunRecorder(context, trigger: .quit)
            run.failed(LocalWebError("SELECT private_cookie FROM /Users" + "/example/secret"))
            run.event(.begin)
            try requireRedminePrivate(log, mode: 0o600, type: S_IFREG)
            let entry = try Data(contentsOf: log)
            let object = try XCTUnwrap(JSONSerialization.jsonObject(with: entry) as? [String: Any])
            XCTAssertEqual(object["id"] as? String, run.id.uuidString)
            XCTAssertEqual(object["causeCode"] as? String, RedmineBackupCause.unknown.rawValue)
            XCTAssertFalse(String(decoding: entry, as: UTF8.self).contains("private_cookie"))
            XCTAssertFalse(String(decoding: entry, as: UTF8.self).contains("/Users"))
            for _ in 0..<2 {
                let data = Data(repeating: 32, count: RedmineOperationLog.limit)
                try writeRedminePrivate(data, to: log)
                run.event(.end)
                XCTAssertEqual(try Data(contentsOf: old), data)
                try requireRedminePrivate(old, mode: 0o600, type: S_IFREG)
                XCTAssertLessThan(try Data(contentsOf: log).count, RedmineOperationLog.limit)
                XCTAssertTrue(entryIsMissing(log.appendingPathExtension("2")))
            }
            try fs.removeItem(at: log)
            try fs.createSymbolicLink(at: log, withDestinationURL: old)
            let before = try Data(contentsOf: old)
            XCTAssertTrue(try stack.saveRedmine(id: context.site.id).published)
            XCTAssertEqual(try Data(contentsOf: old), before)
        }
    }

    func testIncidentReconciliationPreservesRecordedCause() throws {
        try withQuitSaveFixture { _, context, _ in
            let run = RedmineRunRecorder(context, trigger: .manual)
            run.failed(RedmineBackupCause.dump.error)
            run.checkpoint()
            try RedmineRunHistory.reconcile(context, state: nil, now: Date())
            let row = try XCTUnwrap(RedmineRunHistory.read(context).runs.first)
            XCTAssertEqual(row.result, .interrupted)
            XCTAssertEqual(row.causeCode, .dump)
            XCTAssertEqual(row.inProgress, false)
        }
    }

    func testIncidentCrashBetweenCalendarWriteAndHistory() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
            let schedule = try stack.updateRedmineBackupSchedule(now: { due - 60 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            var state = RedmineCalendarState(creationID: context.creationId, revision: try XCTUnwrap(schedule.revision), lowerBound: due - 1)
            let decision = state.evaluate(schedule, now: due, zone: .gmt, elapsed: 60, full: true, successStarted: nil)
            let id = UUID()
            state.begin(try XCTUnwrap(decision.ticket), now: due, runID: id)
            try state.write(context)
            func poll(_ date: Date) throws -> RedminePeriodicSnapshot {
                let clock = RedmineScheduleClock(now: { date }, zone: { .gmt }, elapsed: { 90 })
                return try LocalStack(home: stack.home, redmineOnly: true).redminePeriodicSnapshot(clock: clock, started: 0)
            }
            try stack.withLocalLock(at: context.files.run.appending(path: ".save.lock")) {
                XCTAssertTrue(try poll(due).waitingForLock(context.creationId))
                XCTAssertTrue(try RedmineRunHistory.read(context).runs.isEmpty)
                XCTAssertEqual(try RedmineCalendarState.read(context), state)
            }
            XCTAssertFalse(try poll(due + 3).waitingForLock(context.creationId))
            XCTAssertNil(try poll(due + 299).decisions[context.site.id]?.ticket)
            XCTAssertEqual(try poll(due + 300).decisions[context.site.id]?.ticket?.attempt, 2)
            let history = try RedmineRunHistory.read(context)
            XCTAssertEqual(history.runs.map(\.id), [id])
            XCTAssertTrue(history.previousSaveInterrupted)
            XCTAssertEqual(history.runs.first?.result, .interrupted)
            XCTAssertNil(history.runs.first?.causeCode)
            XCTAssertEqual(history.runs.first?.retry, 0)
            XCTAssertEqual(try RedmineCalendarState.read(context)?.phase,
                           .attempt(day: "2026-12-14", count: 1, retryAt: due + 300, inProgress: false))
        }
    }

    func testIncidentDaemonGenerationRejectsPreviousPause() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let ack = try XCTUnwrap(context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck))
            let next = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                                                    scope: .full, supervisor: ack.supervisor, database: ack.database)
            try stack.withLocalLock(at: context.backupLock) {
                let request = UUID().uuidString
                try writeRedminePrivate(Data(request.utf8), to: context.backupRequest)
                XCTAssertEqual(try stack.publishRedmineServiceGeneration(context, mode: .daemon, ack: next), request)
                XCTAssertEqual(stack.redmineBackupFullGeneration(context), next.generation)
                XCTAssertFalse(stack.redmineBackupPaused(id: ack.site, creationID: ack.creationId))
                try writeRedminePrivate(Data(request.utf8), to: context.backupReady)
                XCTAssertTrue(stack.redmineBackupPaused(id: ack.site, creationID: ack.creationId))
            }
            XCTAssertFalse(stack.redmineBackupPaused(id: ack.site, creationID: ack.creationId))
        }
    }
}

extension RedmineTests {
    private enum IncidentScenario: CaseIterable {
        case clone, fallback, captureCancel, archiveCancel, publishCancel, dump, space, restart, timeout, shared, dumpAndRestart
    }

    func testIncidentSaveWindowRecoveryAndGenerationPreservation() throws {
        for scenario in IncidentScenario.allCases {
            let previousVersion = scenario == .fallback ? "1.1.0" : LocalStack.version
            try withQuitSaveFixture(probe: .init(application: previousVersion), running: true) { fixture, context, _ in
                let previous = try fixture.saveRedmine(id: context.site.id)
                let store = RedmineGenerationStore(context: context)
                let old = store.archive(store.shared, previous.generation.id)
                let original = try RedminePayload(old)
                let lastSuccess = try RedmineSaveStatus.read(context).lastSuccessAt
                let generation = try XCTUnwrap(fixture.redmineBackupFullGeneration(context))
                let token = RedmineSaveCancellation()
                var stack = fixture
                try prepareBackupTools(context)
                stack.redmineSaveCapture = nil
                let request = context.backupRequest, ready = context.backupReady
                DispatchQueue.global().async {
                    _ = eventually(seconds: 5) {
                        guard let data = try? Data(contentsOf: request) else { return false }
                        return (try? writeRedminePrivate(data, to: ready)) != nil
                    }
                }
                let shared = store.shared
                if scenario == .shared { XCTAssertEqual(chmod(shared.path, 0o500), 0) }
                defer { if scenario == .shared { _ = chmod(shared.path, 0o700) } }
                let failure = context.backupResumeFailure
                let live = context.attachments.appending(path: "example.bin")
                let response: @Sendable () -> Bool = {
                    XCTAssertTrue(entryIsMissing(request))
                    XCTAssertFalse((try? databaseOperationIsActive(context.backupLock)) ?? true)
                    // A new Web write must not change the captured bytes.
                    do { try Data([9]).write(to: live) } catch { XCTFail("fixture write") }
                    return scenario != .timeout
                }
                let capture: @Sendable (RedmineConfiguration, URL, URL, RedmineTermination) throws -> RedmineCapture = {
                    config, contents, work, termination in
                    let pending = try Data(contentsOf: request)
                    XCTAssertEqual(try Data(contentsOf: ready), pending)
                    if scenario == .restart || scenario == .dumpAndRestart {
                        try writeRedminePrivate(pending, to: failure)
                    }
                    if scenario == .dump || scenario == .dumpAndRestart {
                        try CommandResult(code: 2, text: "").checkBackupCommand(.dump)
                    }
                    if scenario == .space { throw POSIXError(.ENOSPC) }
                    if scenario == .captureCancel {
                        // Another periodic trigger cannot acquire either lease.
                        XCTAssertNil(try fixture.saveRedminePeriodically(id: context.site.id, creationID: context.creationId,
                            lastSuccess: lastSuccess, fullGeneration: generation))
                        DispatchQueue.global().asyncAfter(deadline: .now() + 0.1) { token.cancel() }
                        let result = command(URL(fileURLWithPath: "/bin/sleep"), ["10"], timeout: 4,
                                             cancelled: { termination.requested })
                        XCTAssertTrue(result.cancelled)
                        try result.checkBackupCommand(.dump)
                    }
                    let sql = work.appending(path: "dump.sql"), rows = work.appending(path: "attachment-index")
                    let row = scenario == .clone || scenario == .fallback ? "fixture" : "changed"
                    try Data("INSERT INTO issues VALUES (1, '\(row)');\n-- Dump completed on 2026-12-15 10:00:00\n".utf8).write(to: sql)
                    let hash = try RedminePayload(live).sha256
                    try Data("6578616D706C652E62696E\t3\t\(hash)\n".utf8).write(to: rows)
                    let archive = contents.appending(path: "files.tar.gz")
                    let snapshot: RedmineAttachmentSnapshot
                    if scenario == .fallback {
                        snapshot = try .capture(context.attachments, work: work, archive: archive,
                                                termination: termination, clone: { _, _ in false })
                    } else {
                        snapshot = try .capture(context.attachments, work: work, archive: archive, termination: termination)
                    }
                    if scenario == .clone { XCTAssertFalse(snapshot.packed) }
                    if scenario == .fallback { XCTAssertTrue(snapshot.packed) }
                    XCTAssertEqual(entryIsMissing(archive), !snapshot.packed)
                    XCTAssertTrue(entryIsMissing(contents.appending(path: "db.sql.gz")))
                    let release = try XCTUnwrap(config.journal.distribution)
                    return RedmineCapture(sql: sql, rows: rows,
                        counts: Dictionary(uniqueKeysWithValues: RedmineBackupManifest.tables.map { ($0, UInt64(1)) }),
                        runtime: .init(options: .init(production: ["sudo_mode": false]), plugins: [:], requiresKey: false),
                        attachments: snapshot,
                        versions: .init(redmine: release.version, ruby: "4.0.0", mariaDB: "11.8.0", bundler: "4.0.0", application: LocalStack.version),
                        charset: "utf8mb4", collation: "utf8mb4_unicode_ci", distributionSHA256: release.sha256)
                }
                let tar: (@Sendable () -> CommandResult)?
                if scenario == .archiveCancel {
                    tar = {
                        XCTAssertTrue(entryIsMissing(request))
                        token.cancel()
                        return .init(code: -1, text: "", cancelled: true)
                    }
                } else { tar = nil }
                let telemetry = RestoreEventLog()
                let result = Result {
                    try RedmineBackupProbe.$response.withValue(response) {
                        try RedmineBackupProbe.$capture.withValue(capture) {
                            try ExecutionProbe.$tar.withValue(tar) {
                                if scenario == .captureCancel {
                                    guard let saved = try stack.saveRedminePeriodically(id: context.site.id,
                                        creationID: context.creationId, lastSuccess: lastSuccess,
                                        fullGeneration: generation, cancellation: token, reporter: telemetry.reporter) else { throw CreationMismatch() }
                                    return saved
                                }
                                return try stack.saveRedmine(id: context.site.id, quitting: true, cancellation: token, reporter: telemetry.reporter) { phase in
                                    if case .publishing = phase, scenario == .publishCancel { token.cancel() }
                                }
                            }
                        }
                    }
                }
                let run = try XCTUnwrap(RedmineRunHistory.read(context).runs.first)
                let status = try RedmineSaveStatus.read(context)
                let expected: RedmineRecoveryCause? = scenario == .restart || scenario == .dumpAndRestart ? .restartFailed
                    : scenario == .timeout ? .responseTimeout : nil
                XCTAssertEqual(status.recovery, expected == nil ? .confirmed : .failed, "\(scenario)")
                XCTAssertEqual(run.trigger, scenario == .captureCancel ? .periodic : .quit)
                let started = telemetry.events.filter { $0.phase == .started }.map(\.step)
                XCTAssertEqual(Array(started.prefix(4)), [.saveCheck, .pauseRedmine, .saveDatabase, .resumeRedmine])
                XCTAssertEqual(started.last, .cleanUp)
                XCTAssertEqual(telemetry.events.last?.run?.id, run.id)
                XCTAssertEqual(telemetry.events.last?.run?.recovery, run.recovery)
                if scenario == .dumpAndRestart { XCTAssertEqual(telemetry.events.last?.step, .saveDatabase) }
                if scenario == .clone || scenario == .fallback { XCTAssertFalse(started.contains(.verifySave)) }
                XCTAssertEqual(run.recovery, status.recovery)
                XCTAssertEqual(run.recoveryCause, expected)
                XCTAssertEqual(status.recoveryCause, expected)
                XCTAssertEqual(run.causeCode, status.causeCode)
                XCTAssertEqual(try RedminePayload(old), original)
                XCTAssertTrue(entryIsMissing(request))
                XCTAssertFalse(try fs.contentsOfDirectory(atPath: context.files.root.path).contains { $0.hasPrefix(".work-") })
                switch scenario {
                case .captureCancel, .archiveCancel, .publishCancel:
                    XCTAssertEqual(run.result, .interrupted)
                    XCTAssertEqual(run.causeCode, .cancelled)
                    if scenario == .publishCancel { XCTAssertFalse(try result.get().published) }
                    else { XCTAssertThrowsError(try result.get()) }
                case .dump, .dumpAndRestart, .space:
                    XCTAssertThrowsError(try result.get())
                    XCTAssertEqual(run.result, .failed)
                    XCTAssertEqual(run.causeCode, scenario == .space ? .space : .dump)
                case .shared:
                    XCTAssertEqual(run.result, .savedNotPublished)
                    XCTAssertFalse(try result.get().published)
                case .clone, .fallback, .restart, .timeout:
                    let saved = try result.get()
                    XCTAssertTrue(saved.published)
                    XCTAssertEqual(run.result, .success)
                    XCTAssertEqual(saved.recoveryCause, expected)
                    if scenario == .clone || scenario == .fallback {
                        XCTAssertTrue(saved.reused)
                        XCTAssertEqual(saved.generation.id, previous.generation.id)
                        let work = try redmineWorkDirectory(context)
                        let receipt = try store.read(store.shared, saved.generation.id)
                        let verified = try RedmineBackupManifest.decodeVerified(receipt, context: context, archive: old, work: work) { false }
                        // Recorded with the original 5181105 implementation and the same synthetic input.
                        XCTAssertEqual(verified.manifest.contentDigest, "f13ffe9f061fed5839193ffdf18decd1df12b2279bbe5bd8bb4bff045f794ea0")
                    }
                }
            }
        }
    }
}

extension RedmineTests {
    func testAfterKillSaveRemovesOnlyVerifiedScratch() throws {
        try withQuitSaveFixture { stack, context, _ in
            struct Marker: Encodable {
                let id, creationID: UUID
                let folder: FolderIdentity
            }
            let root = context.files.root
            func candidate(_ kind: String) throws -> URL {
                let id = UUID()
                let work = root.appending(path: ".work-save-\(id)")
                try directory(work, privateAccess: true)
                if kind == "unmarked" { return work }
                let marker = Marker(id: kind == "operation" ? UUID() : id,
                                    creationID: kind == "site" ? UUID() : context.creationId,
                                    folder: try FolderIdentity(kind == "replaced" ? root : work))
                let file = work.appending(path: ".save.json")
                try writeRedminePrivate(JSONEncoder().encode(marker), to: file)
                if kind == "permission" { XCTAssertEqual(chmod(file.path, 0o644), 0) }
                if kind == "directory" { XCTAssertEqual(chmod(work.path, 0o755), 0) }
                if kind == "link" {
                    let target = root.appending(path: "outside-marker")
                    try fs.moveItem(at: file, to: target)
                    try fs.createSymbolicLink(at: file, withDestinationURL: target)
                }
                return work
            }
            let old = try candidate("valid")
            let other = try redmineWorkDirectory(context)
            let link = root.appending(path: ".work-save-\(UUID())")
            try fs.createSymbolicLink(at: link, withDestinationURL: other)
            let keep = try ["unmarked", "site", "operation", "replaced", "permission", "directory", "link"].map(candidate)
            _ = try stack.saveRedmine(id: context.site.id)
            XCTAssertTrue(entryIsMissing(old))
            for folder in keep + [other, link] { XCTAssertFalse(entryIsMissing(folder)) }
            let log = try String(contentsOf: context.files.logs.appending(path: "operations.log"), encoding: .utf8)
            XCTAssertTrue(log.contains("staleCleanup"))
            XCTAssertTrue(log.contains("staleCleanupFailed"))
            XCTAssertTrue(log.contains("workKind"))
            XCTAssertTrue(log.contains("workIssue"))
            XCTAssertFalse(log.contains(".work-"))
        }
    }

    func testAfterKillStartRequiresDeadGenerationAndFreeEndpoints() throws {
        try withQuitSaveFixture { stack, context, _ in
            let files = context.files
            let live = try XCTUnwrap(identity(getpid()))
            let reused = ProcessIdentity(pid: live.pid, start: live.start - 1, executable: physicalExecutablePath(context.settings.httpd))
            func record(_ process: ProcessIdentity) throws {
                try encode(ServiceRecord(process: process, launchRoot: try FolderIdentity(files.root)), to: files.record("apache"))
                try save(String(process.pid), to: files.pid("apache"))
            }
            try record(live)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            try record(reused)
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context), explicitStop: true))
            XCTAssertEqual(identity(live.pid), live)
            let socket = Endpoint.unix(context.databaseSocket.path)
            let fd = try socket.openSocket()
            defer { try? Endpoint.unix(context.databaseSocket.path).checkUnused() }
            XCTAssertEqual(try socket.address { Darwin.bind(fd, $0, $1) }, 0)
            XCTAssertEqual(listen(fd, 1), 0)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            XCTAssertFalse(entryIsMissing(files.record("apache")))
            close(fd)
            let port = Endpoint.tcp(try context.journal().ports.web)
            let listener = try port.openSocket()
            XCTAssertEqual(try port.address { Darwin.bind(listener, $0, $1) }, 0)
            XCTAssertEqual(listen(listener, 1), 0)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            XCTAssertFalse(entryIsMissing(files.pid("apache")))
            close(listener)
            try retireStoppedRedmineChildren(context)
            XCTAssertTrue(entryIsMissing(files.record("apache")))
            XCTAssertTrue(entryIsMissing(files.pid("apache")))
            XCTAssertEqual(identity(live.pid), live)
        }
    }

    func testAfterKillMissingShortSocketDirectoryWithStaleDatabase() throws {
        try withFixture(localName: String(repeating: "long-local-root-", count: 7)) { stack, _ in
            let (site, journal) = try workspace(stack, installed: true)
            try Self.makeStoppedDatabaseEvidence(site, journal: journal)
            let files = site.files
            XCTAssertTrue(entryIsMissing(site.socketDirectory))
            let database = ProcessIdentity(pid: Int32.max, start: 1,
                executable: physicalExecutablePath(RedmineSoftware(settings: site.settings).mariaDBServer))
            try encode(ServiceRecord(process: database, dataDirectory: journal.dataIdentity,
                                     launchRoot: journal.workspace), to: files.record("mariadb"))
            try save("2", to: files.pid("mariadb"))
            XCTAssertThrowsError(try retireStoppedRedmineChildren(site))
            XCTAssertFalse(entryIsMissing(files.record("mariadb")))
            try save(String(database.pid), to: files.pid("mariadb"))
            try retireStoppedRedmineChildren(site)
            try site.prepareMissingDatabaseSocketDirectory(journal)
            XCTAssertTrue(entryIsMissing(files.record("mariadb")))
            XCTAssertTrue(entryIsMissing(files.pid("mariadb")))
            try requireRedminePrivate(site.socketDirectory, mode: 0o700, type: S_IFDIR)
        }
    }

    func testQuitRequestTimePrecedesSaveAfterWaiting() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let requestedAt = Date(timeIntervalSince1970: 1_700_000_000)
            let reporter = RedmineShutdownReporter(quitRequestedAt: requestedAt) { _ in
                RedmineRestoreReporter(id: UUID()) { _ in }
            }
            _ = try stack.saveRedmineForQuit(reporter: reporter) { _ in }
            let log = try Data(contentsOf: context.files.logs.appending(path: "operations.log"))
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = .millisecondsSince1970
            let entries = try log.split(separator: 10).map { try decoder.decode(RedmineOperationLog.Entry.self, from: Data($0)) }
            let event = try XCTUnwrap(entries.first { $0.event == .quitRequested })
            XCTAssertEqual(event.quitRequestedAt, requestedAt)
            XCTAssertGreaterThan(event.at, requestedAt)
            XCTAssertTrue(entries.filter { $0.event != .quitRequested }.allSatisfy { $0.quitRequestedAt == nil })
        }
    }

    func testAfterKillRecoveryCheckpointAndDumpConflict() throws {
        try withQuitSaveFixture { _, context, _ in
            let run = RedmineRunRecorder(context, trigger: .manual)
            run.stage = .capture
            run.checkpoint()
            run.recovered()
            try RedmineRunHistory.reconcile(context, state: nil, now: Date())
            let prior = try XCTUnwrap(RedmineRunHistory.read(context).runs.first)
            XCTAssertEqual(prior.recovery, .confirmed)
            XCTAssertEqual(prior.result, .interrupted)
            XCTAssertNil(prior.causeCode)
            let dump = command(URL(fileURLWithPath: "/usr/bin/true"), [], outputFile: context.files.state)
            XCTAssertEqual(dump.ioError, EEXIST)
            XCTAssertThrowsError(try dump.checkBackupCommand(.dump)) {
                XCTAssertEqual(RedmineBackupCause.classify($0), .dump)
                XCTAssertEqual(RedmineRun.Cause($0), .database)
                XCTAssertTrue($0.localizedDescription.contains(String(cString: strerror(EEXIST))))
            }
        }
    }
}

extension RedmineTests {
    func testReviewReceiptOnlyPublicationChecksLocalEvidenceAndFormat() throws {
        try withQuitSaveFixture { stack, context, _ in
            let store = RedmineGenerationStore(context: context)
            let id = try stack.saveRedmine(id: context.site.id).generation.id
            try removeIfPresent(store.retained.appending(path: id.uuidString))
            let archive = store.archive(store.shared, id)
            let file = store.metadata(store.shared, id)
            let receipt = try store.read(store.shared, id)
            var legacy = receipt
            legacy.sourceMac = nil
            try encode(legacy, to: file)
            XCTAssertEqual(try stack.publishRedmine(id: context.site.id, generation: id).first?.published, true)
            func rejected(_ key: String?) throws {
                let before = try Data(contentsOf: file)
                let payload = try RedminePayload(archive)
                XCTAssertThrowsError(try stack.publishRedmine(id: context.site.id, generation: id)) { error in
                    if let key { XCTAssertEqual((error as? LocalWebError)?.message, StoredMessage(key)) }
                }
                XCTAssertEqual(try Data(contentsOf: file), before)
                XCTAssertEqual(try RedminePayload(archive), payload)
                XCTAssertEqual(try RedmineRunHistory.read(context).runs.first?.result, .failed)
            }
            var metadata = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
            var generation = try XCTUnwrap(metadata["generation"] as? [String: Any])
            generation["parent"] = UUID().uuidString
            metadata["generation"] = generation
            try JSONSerialization.data(withJSONObject: metadata).write(to: file)
            try rejected("redmine.backup-identity-mismatch")
            try Data(repeating: 1, count: Int(receipt.archive.size)).write(to: archive)
            var forged = RedmineGenerationReceipt(generation: receipt.generation, archive: try RedminePayload(archive))
            try encode(forged, to: file)
            try rejected("redmine.receipt-hash-mismatch")
            try Data("invalid".utf8).write(to: archive)
            forged = RedmineGenerationReceipt(generation: receipt.generation, archive: try RedminePayload(archive))
            try encode(forged, to: file)
            try rejected("redmine.receipt-size-mismatch")
            try writeRedminePrivate(JSONEncoder().encode(forged), to: store.metadata(store.receipts, id))
            try rejected(nil)
        }
    }

    func testReviewExpiredDirectAcceptanceRequiresMatchingSiteAndStoppedProcesses() throws {
        try withQuitSaveFixture { _, context, _ in
            let dead = ProcessIdentity(pid: Int32.max, start: 1, executable: "/fixture")
            let generation = UUID()
            let record = ServiceRecord(process: dead, databaseAdminIntent: generation,
                                       launchRoot: try FolderIdentity(context.files.root))
            try encode(record, to: context.files.record(RedmineSupervisorMode.direct.record))
            func request(_ id: UUID, creation: UUID, expired: Bool = true) throws {
                var request = RedmineScopeRequest(site: context.site.id, creationId: creation, generation: id,
                                                  previous: nil, scope: .full, supervisor: nil, database: nil)
                if expired { request.uptimeDeadline = 0 }
                try context.writeScope(request, to: context.scopeAccepted)
            }
            try request(UUID(), creation: context.creationId)
            try retireStoppedRedmineChildren(context)
            XCTAssertTrue(entryIsMissing(context.scopeAccepted))
            try encode(record, to: context.files.record(RedmineSupervisorMode.direct.record))
            try request(generation, creation: UUID())
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            try request(generation, creation: context.creationId, expired: false)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            try request(generation, creation: context.creationId)
            try retireStoppedRedmineChildren(context)
            XCTAssertTrue(entryIsMissing(context.scopeAccepted))
            try encode(ServiceRecord(process: dead, scopeProtocol: 2, acceptedGeneration: generation,
                                     launchRoot: try FolderIdentity(context.files.root)),
                       to: context.files.record(RedmineSupervisorMode.direct.record))
            try request(generation, creation: context.creationId)
            try retireStoppedRedmineChildren(context)
            XCTAssertTrue(entryIsMissing(context.scopeAccepted))
        }
    }

    func testReviewStopRetiresOnlyStoppedAckAndKeepsCheckpoint() throws {
        try withQuitSaveFixture { stack, context, _ in
            let parent = ProcessIdentity(pid: Int32.max, start: 1, executable: "/fixture")
            let database = ProcessIdentity(pid: Int32.max - 1, start: 2,
                executable: physicalExecutablePath(RedmineSoftware(settings: context.settings).mariaDBServer))
            let ack = RedmineScopeAcknowledgement(site: context.site.id, creationId: context.creationId, generation: UUID(),
                                                  scope: .full, supervisor: parent, database: database)
            try encode(ServiceRecord(process: parent, scopeProtocol: 2), to: context.files.record(RedmineSupervisorMode.direct.record))
            try context.publishScope(ack)
            var mismatch = ack
            mismatch.stopping = true
            let live = RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                scope: .full, supervisor: parent, database: try XCTUnwrap(identity(getpid())))
            try context.writeScope(live, to: context.scopeAck)
            XCTAssertThrowsError(try stack.stopRedmine(context, launchd: fixtureLaunchd(context), explicitStop: true))
            XCTAssertFalse(entryIsMissing(context.scopeAck))
            try context.writeScope(mismatch, to: context.scopeAck)
            try stack.stopRedmine(context, launchd: fixtureLaunchd(context), explicitStop: true)
            XCTAssertTrue(entryIsMissing(context.scopeAck))
            XCTAssertEqual(try context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint), ack)
            for quit in [false, true] {
                XCTAssertNil(try stack.requireRedmineMaintenanceAccess(context.site.id, forQuitSave: quit))
            }
            XCTAssertTrue(try stack.saveRedmine(id: context.site.id).published)
        }
    }

    func testReviewStoppedDatabaseMarkers() throws {
        for record in [false, true] {
            for flags in 1...3 {
                try withQuitSaveFixture { _, context, _ in
                    let files = context.files
                    let dead = ProcessIdentity(pid: Int32.max, start: 1,
                        executable: physicalExecutablePath(RedmineSoftware(settings: context.settings).mariaDBServer))
                    let data = try FolderIdentity(files.data)
                    if record {
                        try encode(ServiceRecord(process: dead, dataDirectory: data, launchRoot: try FolderIdentity(files.root)),
                                   to: files.record("mariadb"))
                    }
                    if flags & 1 != 0 {
                        let hold = RedmineDatabaseHold(creationId: context.creationId, data: data, intent: UUID(), database: dead)
                        try context.writeScope(hold, to: context.holdFile)
                    }
                    if flags & 2 != 0 { try writeRedminePrivate(Data(), to: context.temporaryBackupDB) }
                    try retireStoppedRedmineChildren(context)
                    for file in [context.holdFile, context.temporaryBackupDB, files.record("mariadb")] {
                        XCTAssertTrue(entryIsMissing(file))
                    }
                }
            }
        }
    }

    func testReviewRefuseUnverifiedMarkers() throws {
        try withQuitSaveFixture { _, context, _ in
            let data = try FolderIdentity(context.files.data)
            let live = try XCTUnwrap(identity(getpid()))
            for hold in [RedmineDatabaseHold(creationId: context.creationId, data: data, intent: UUID(), database: live),
                         RedmineDatabaseHold(creationId: context.creationId, data: try FolderIdentity(context.files.root), intent: UUID())] {
                try context.writeScope(hold, to: context.holdFile)
                XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
                XCTAssertFalse(entryIsMissing(context.holdFile))
            }
            try removeIfPresent(context.holdFile)
            try writeRedminePrivate(Data([1]), to: context.temporaryBackupDB)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context))
            XCTAssertFalse(entryIsMissing(context.temporaryBackupDB))
            try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            let port = Endpoint.tcp(try context.journal().ports.puma)
            let listener = try port.openSocket()
            defer { close(listener) }
            XCTAssertEqual(try port.address { Darwin.bind(listener, $0, $1) }, 0)
            XCTAssertEqual(listen(listener, 1), 0)
            XCTAssertThrowsError(try retireStoppedRedmineChildren(context)) {
                XCTAssertTrue($0.localizedDescription.contains(coreText("redmine.stale-db-recovery")))
            }
            XCTAssertFalse(entryIsMissing(context.temporaryBackupDB))
        }
    }

    func testReviewCancelSaveBeforeLockRelease() throws {
        try withQuitSaveFixture { stack, context, _ in
            for file in [context.files.run.appending(path: ".save.lock"), stack.home.appending(path: ".lock")] {
                let token = RedmineSaveCancellation()
                let done = DispatchSemaphore(value: 0)
                try stack.withLocalLock(at: file) {
                    DispatchQueue.global().async {
                        defer { done.signal() }
                        do {
                            _ = try stack.saveRedmineForQuit(cancellation: token) { _ in }
                            XCTFail("Save was not cancelled")
                        } catch { XCTAssertTrue(token.requested) }
                    }
                    XCTAssertEqual(done.wait(timeout: .now() + .milliseconds(150)), .timedOut)
                    token.cancel()
                    if done.wait(timeout: .now() + 1) == .success { done.signal() }
                    else { XCTFail("Blocked until lock release") }
                }
                XCTAssertEqual(done.wait(timeout: .now() + 5), .success)
            }
        }
    }

    func testReviewManualAndPublicationReportLockWait() throws {
        try withQuitSaveFixture { stack, context, _ in
            for publishing in [false, true] {
                let token = RedmineSaveCancellation()
                let waiting = DispatchSemaphore(value: 0)
                let done = DispatchSemaphore(value: 0)
                let reporter = RedmineRestoreReporter(id: UUID()) { event in
                    if event.detail == (publishing ? .waitRoot : .waitSave) { waiting.signal() }
                }
                let file = publishing ? stack.home.appending(path: ".lock") : context.files.run.appending(path: ".save.lock")
                try stack.withLocalLock(at: file) {
                    DispatchQueue.global().async {
                        defer { done.signal() }
                        do {
                            if publishing {
                                _ = try stack.publishRedmine(id: context.site.id, cancellation: token, reporter: reporter)
                            } else {
                                _ = try stack.saveRedmine(id: context.site.id, cancellation: token, reporter: reporter)
                            }
                            XCTFail("Operation unexpectedly completed")
                        } catch { XCTAssertEqual(RedmineBackupCause.classify(error), .cancelled) }
                    }
                    XCTAssertEqual(waiting.wait(timeout: .now() + 3), .success)
                    token.cancel()
                    XCTAssertEqual(done.wait(timeout: .now() + 1), .success)
                }
            }
        }
    }

    func testReviewBackfillKeepsNewerResults() throws {
        try withQuitSaveFixture { _, context, _ in
            let due = Date(timeIntervalSince1970: 1_700_000_000)
            let state = RedmineCalendarState(creationID: context.creationId, revision: UUID(), lowerBound: due - 1,
                phase: .attempt(day: "2023-11-14", count: 4, retryAt: due + 300, inProgress: true), runID: UUID())
            var history = try RedmineRunHistory.read(context)
            for trigger in [RedmineRun.Trigger.periodic, .manual] {
                let date = due + (trigger == .manual ? 60 : 30)
                history.record(.init(id: UUID(), trigger: trigger, slot: nil, retry: 0, startedAt: date, endedAt: date,
                                     result: .success, failureStage: nil))
            }
            try writeRedminePrivate(history.encoded(), to: RedmineRunHistory.url(context))
            try RedmineRunHistory.reconcile(context, state: state, now: due + 90)
            let result = try RedmineRunHistory.read(context)
            XCTAssertEqual(result.runs.map(\.startedAt), [due + 60, due + 30, due])
            XCTAssertEqual(result.lastAttemptAt, due + 60)
            XCTAssertFalse(result.previousSaveInterrupted)
            XCTAssertNil(result.periodicFailure)
            XCTAssertFalse(result.periodicExhausted)
        }
    }

    func testReviewUnacknowledgedPauseNeverUsesOldResponse() throws {
        try withQuitSaveFixture(running: true) { stack, context, _ in
            let config = RedmineConfiguration(context: context, journal: try context.journal())
            let run = RedmineRunRecorder(context, trigger: .manual)
            try RedmineBackupProbe.$response.withValue({ XCTFail("Old Puma is still responding"); return true }) {
                XCTAssertThrowsError(try stack.withRedmineBackupWindow(config, termination: .init(handleSignals: false),
                    scope: .full, run: run) { XCTFail("No acknowledgement") })
            }
            XCTAssertEqual(run.recovery, .failed)
            XCTAssertTrue(entryIsMissing(context.backupRequest))
        }
    }
}

extension RedmineTests {
    func testRecoveryRuleObservationAndLegacyStart() throws {
        try withQuitSaveFixture { stack, site, _ in
            let parent = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
            let receipt = site.files.record("supervisor-direct")
            try encode(ServiceRecord(process: parent, scopeProtocol: 2), to: receipt)
            var request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: UUID(),
                previous: nil, scope: .full, supervisor: nil, database: nil)
            try site.writeScope(request, to: site.scopeAccepted)
            func observation() throws -> RedmineServiceObservation {
                try RedmineServiceObservation(runtime: stack.redmineRuntimeForDashboard(id: site.site.id))
            }
            XCTAssertEqual(try observation().state, .scopePending)
            XCTAssertFalse(try observation().permits(.start, busy: false, unregistering: false))
            XCTAssertThrowsError(try retireStoppedRedmineChildren(site))
            request.uptimeDeadline = 0
            try site.writeScope(request, to: site.scopeAccepted)
            try writeRedminePrivate(Data(), to: site.temporaryBackupDB)
            XCTAssertTrue(try observation().permits(.start, busy: false, unregistering: false))
            _ = try stack.redmineStatus(id: site.site.id)
            for path in [receipt, site.scopeAccepted, site.temporaryBackupDB] { XCTAssertFalse(entryIsMissing(path)) }
            try retireStoppedRedmineChildren(site)
            for path in [receipt, site.scopeAccepted, site.temporaryBackupDB] { XCTAssertTrue(entryIsMissing(path)) }
        }
    }

    func testRecoveryRuleStopBetweenCheckpointAndReply() throws {
        try withQuitSaveFixture { stack, site, _ in
            let old = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
            func reply() -> RedmineScopeAcknowledgement {
                .init(site: site.site.id, creationId: site.creationId, generation: UUID(), scope: .full, supervisor: old, database: old)
            }
            try site.publishScope(reply())
            let newer = reply()
            try site.writeScope(newer, to: site.scopeCheckpoint)
            var request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: UUID(),
                previous: UUID(), scope: .db, supervisor: old, database: old)
            request.uptimeDeadline = 0
            try site.writeScope(request, to: site.scopeRequest)
            try stack.stopRedmine(site, launchd: fixtureLaunchd(site), explicitStop: true)
            XCTAssertEqual(try site.scopeRecord(RedmineScopeAcknowledgement.self, at: site.scopeCheckpoint), newer)
            XCTAssertTrue(entryIsMissing(site.scopeRequest))
            XCTAssertTrue(entryIsMissing(site.scopeAck))
            XCTAssertEqual(try site.registeredAgentScope(), .db)
            XCTAssertNil(try stack.requireRedmineMaintenanceAccess(site.site.id))
        }
    }

    func testRecoveryRuleClockRollback() throws {
        var history = RedmineRunHistory(schema: 1, creationID: UUID())
        let now = Date()
        for i in 1...50 {
            let date = now + Double(i)
            history.record(.init(id: UUID(), trigger: .periodic, slot: nil, retry: 0, startedAt: date, endedAt: date,
                                 result: .success, failureStage: nil))
        }
        let latest = UUID()
        history.record(.init(id: latest, trigger: .periodic, slot: nil, retry: 3, startedAt: now, endedAt: now,
                             result: .failed, failureStage: .publication, causeCode: .timeout))
        XCTAssertEqual(history.runs.count, 50)
        XCTAssertEqual(history.runs.first?.id, latest)
        XCTAssertEqual(history.lastAttemptAt, now)
        XCTAssertEqual(history.periodicFailureInfo?.cause, .timeout)
        XCTAssertTrue(history.periodicExhausted)
        history.record(.init(id: UUID(), trigger: .periodic, slot: nil, retry: 0, startedAt: now - 1, endedAt: now - 1,
                             result: .success, failureStage: nil))
        XCTAssertNil(history.periodicFailureInfo)
        XCTAssertFalse(history.periodicExhausted)
        XCTAssertEqual(history.lastAttemptAt, now - 1)
    }

    func testRecoveryRuleSharedWait() throws {
        try withQuitSaveFixture { stack, site, _ in
            let result = try stack.saveRedmine(id: site.site.id)
            let store = RedmineGenerationStore(context: site)
            let fd = open(store.shared.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { return XCTFail("Missing shared folder") }
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            let token = RedmineSaveCancellation()
            let waiting = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            let reporter = RedmineRestoreReporter(id: UUID()) { event in
                if event.detail?.rawValue == "waitShared" { waiting.signal() }
            }
            DispatchQueue.global().async {
                defer { done.signal() }
                do {
                    _ = try stack.publishRedmine(id: site.site.id, generation: result.generation.id,
                                                 cancellation: token, reporter: reporter)
                    XCTFail("Publication completed under a competing lock")
                } catch { XCTAssertEqual(RedmineBackupCause.classify(error), .cancelled) }
            }
            XCTAssertEqual(waiting.wait(timeout: .now() + 5), .success)
            token.cancel()
            XCTAssertEqual(done.wait(timeout: .now() + 1), .success)
            _ = flock(fd, LOCK_UN)
        }
    }
}

extension RedmineTests {
    private func recoveryRecords(_ site: RedmineContext, mask: Int, mode: RedmineSupervisorMode,
                                 legacy: Bool, split: Bool, children: Bool) throws -> [URL] {
        let files = site.files
        let journal = try site.journal()
        let parent = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
        let database = ProcessIdentity(pid: Int32.max - 1, start: 2,
            executable: physicalExecutablePath(RedmineSoftware(settings: site.settings).mariaDBServer))
        let id = UUID()
        func generation() -> UUID { split ? UUID() : id }
        let supervisor = files.record(mode.record)
        try encode(ServiceRecord(process: parent, scopeProtocol: 2, acceptedGeneration: legacy ? nil : id,
                                 launchRoot: legacy ? nil : journal.workspace), to: supervisor)
        var paths = [supervisor]
        if children {
            try encode(ServiceRecord(process: database, dataDirectory: journal.dataIdentity,
                                     launchRoot: legacy ? nil : journal.workspace), to: files.record("mariadb"))
            try save(String(database.pid), to: files.pid("mariadb"))
            paths += [files.record("mariadb"), files.pid("mariadb")]
        }
        for (bit, file) in [site.scopeRequest, site.scopeAccepted, site.scopeAck, site.scopeCheckpoint,
                            site.uncertainScopeFile, site.holdFile, site.temporaryBackupDB].enumerated() {
            if mask & (1 << bit) == 0 { continue }
            switch bit {
            case 2, 3:
                try site.writeScope(RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                    generation: generation(), scope: .full, supervisor: parent, database: database), to: file)
            case 5:
                try site.writeScope(RedmineDatabaseHold(creationId: site.creationId, data: try FolderIdentity(files.data),
                    intent: generation(), database: database), to: file)
            case 6: try writeRedminePrivate(Data(), to: file)
            default:
                var request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: generation(),
                    previous: bit == 1 ? nil : id, scope: .db, supervisor: bit == 1 ? nil : parent, database: bit == 1 ? nil : database)
                request.uptimeDeadline = 0
                if legacy { request.uptimeDeadline = nil; request.expires = .distantPast }
                try site.writeScope(request, to: file)
            }
            paths.append(file)
        }
        return paths
    }

    private func withRecoveryMatrix(_ body: (LocalStack, RedmineContext) throws -> Void) throws {
        try withQuitSaveFixture { stack, site, _ in
            // The six fixture files never change during the matrix. Probe them
            // once for real, then model that invariant only for those exact paths.
            let files = site.files
            try stack.requireUnusedDatabaseFiles(files, socket: site.databaseSocket)
            let unused = Set(["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI",
                              "mysql/global_priv.MAD"].map { files.data.appending(path: $0) })
            try LocalStack.$databaseFileUnused.withValue({ unused.contains($0) }) {
                try body(stack, site)
            }
        }
    }

    func testRecoveryRuleCombinations() throws {
        try withRecoveryMatrix { stack, site in
            try site.persistAgentScope(.full)
            let policy = try Data(contentsOf: site.agentPolicy)
            let intent = try Data(contentsOf: site.agentIntent)
            var count = 0
            for mode in [RedmineSupervisorMode.direct, .agent, .daemon] {
                for flags in 0..<8 {
                    for mask in 0..<128 {
                        let paths = try recoveryRecords(site, mask: mask, mode: mode, legacy: flags & 1 != 0,
                            split: flags & 2 != 0, children: flags & 4 != 0)
                        let checkpoint = try? Data(contentsOf: site.scopeCheckpoint)
                        let observation = try RedmineServiceObservation(runtime: stack.redmineRuntimeForDashboard(id: site.site.id))
                        XCTAssertTrue(observation.permits(.start, busy: false, unregistering: false))
                        XCTAssertTrue(paths.allSatisfy { !entryIsMissing($0) })
                        try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                            if mode == .direct {
                                try stack.prepareStoppedRedmineStart(site, launchd: fixtureLaunchd(site))
                            } else {
                                try stack.recoverAutomaticRedmineStart(site, mode: mode)
                            }
                        }
                        XCTAssertTrue(paths.filter { $0 != site.scopeCheckpoint }.allSatisfy(entryIsMissing))
                        XCTAssertEqual(try? Data(contentsOf: site.scopeCheckpoint), checkpoint)
                        XCTAssertEqual(try Data(contentsOf: site.agentPolicy), policy)
                        XCTAssertEqual(try Data(contentsOf: site.agentIntent), intent)
                        if mask & 19 != 0 { XCTAssertEqual(try site.registeredAgentScope(), .db) }
                        _ = try requireInstalledRedmine(site)
                        try verifyClosedRedmineWeb(site)
                        XCTAssertNil(try stack.requireRedmineMaintenanceAccess(site.site.id, launchd: fixtureLaunchd(site)))
                        try removeIfPresent(site.scopeCheckpoint)
                        try removeIfPresent(site.recoveredDBIntent)
                        count += 1
                    }
                }
            }
            XCTAssertEqual(count, 3072)
        }
    }

    func testRecoveryRuleWorkspaceStages() throws {
        try withRecoveryMatrix { stack, site in
            var journal = try site.journal()
            for stage in [RedmineJournal.Stage.dataDirectory, .database, .migrated] {
                journal.stage = stage
                try writeRedmineJournal(journal, context: site)
                for mask in 0..<128 {
                    let paths = try recoveryRecords(site, mask: mask, mode: .direct, legacy: true, split: true, children: true)
                    XCTAssertThrowsError(try retireStoppedRedmineChildren(site, launchd: fixtureLaunchd(site)))
                    XCTAssertTrue(paths.allSatisfy { !entryIsMissing($0) })
                    try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                        if mask & 64 != 0 {
                            try cleanRedmineChildren(site, workspace: journal)
                            XCTAssertTrue(paths.filter { $0 != site.scopeCheckpoint }.allSatisfy(entryIsMissing))
                        } else {
                            XCTAssertThrowsError(try retireStoppedRedmineChildrenLocked(site, owner: .workspace(journal),
                                                                                        launchd: fixtureLaunchd(site)))
                            XCTAssertTrue(paths.allSatisfy { !entryIsMissing($0) })
                        }
                    }
                    for path in paths + [site.recoveredDBIntent] { try removeIfPresent(path) }
                }
            }
        }
    }

    func testRecoveryRuleRefusalsAndInterruptedRemoval() throws {
        try withQuitSaveFixture { stack, site, _ in
            func populate() throws -> [URL] {
                try recoveryRecords(site, mask: 127, mode: .agent, legacy: true, split: true, children: true)
            }
            let paths = try populate()
            func snapshot() throws -> [Data] { try paths.map { try Data(contentsOf: $0) } }
            func refuse(_ job: RedmineLaunchd? = nil) throws {
                let prior = try snapshot()
                XCTAssertThrowsError(try retireStoppedRedmineChildren(site, launchd: job ?? fixtureLaunchd(site)))
                XCTAssertEqual(try snapshot(), prior)
                XCTAssertTrue(entryIsMissing(site.recoveredDBIntent))
            }
            let live = try XCTUnwrap(identity(getpid()))
            let request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: UUID(),
                previous: nil, scope: .db, supervisor: nil, database: nil)
            for file in [site.scopeRequest, site.scopeAccepted, site.uncertainScopeFile] {
                try site.writeScope(request, to: file)
                try refuse()
                _ = try populate()
            }
            for file in [site.scopeAck, site.scopeCheckpoint] {
                let other = RedmineScopeAcknowledgement(site: "other", creationId: site.creationId, generation: UUID(),
                    scope: .full, supervisor: ProcessIdentity(pid: Int32.max, start: 1, executable: "/old"),
                    database: ProcessIdentity(pid: Int32.max - 1, start: 2, executable: "/old"))
                try site.writeScope(other, to: file)
                try refuse()
                _ = try populate()
            }
            let ack = try XCTUnwrap(site.scopeRecord(RedmineScopeAcknowledgement.self, at: site.scopeAck))
            try site.writeScope(RedmineScopeAcknowledgement(site: ack.site, creationId: ack.creationId, generation: UUID(),
                scope: .full, supervisor: ack.supervisor, database: live), to: site.scopeAck)
            try refuse()
            _ = try populate()
            try writeRedminePrivate(Data("{".utf8), to: site.uncertainScopeFile)
            try refuse()
            _ = try populate()
            XCTAssertEqual(chmod(site.holdFile.path, 0o644), 0)
            try refuse()
            XCTAssertEqual(chmod(site.holdFile.path, 0o600), 0)
            let journal = try site.journal()
            var wrong = journal
            wrong.dataIdentity = journal.workspace
            try writeRedmineJournal(wrong, context: site)
            try refuse()
            try writeRedmineJournal(journal, context: site)
            let handle = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
            try refuse()
            try handle.close()
            for lock in [site.supervisorLock, site.backupLock, site.files.run.appending(path: ".save.lock")] {
                try stack.withLocalLock(at: lock) { try refuse() }
            }
            for domain in ["system", "gui"] {
                try refuse(RedmineLaunchd(agentDirectory: site.files.root, daemonDirectory: site.files.root) { args, _ in
                    .init(code: args[1].hasPrefix(domain) ? 0 : 1, text: "Could not find service \"\(site.label)\"")
                })
            }
            for port in journal.ports.all {
                let endpoint = Endpoint.tcp(port)
                let fd = try endpoint.openSocket()
                defer { close(fd) }
                XCTAssertEqual(try endpoint.address { Darwin.bind(fd, $0, $1) }, 0)
                XCTAssertEqual(listen(fd, 1), 0)
                try refuse()
            }
            for index in 1..<paths.count {
                _ = try populate()
                var removed = 0
                XCTAssertThrowsError(try retireStoppedRedmineChildren(site, launchd: fixtureLaunchd(site)) { _ in
                    removed += 1
                    if removed == index { throw CreationMismatch() }
                })
                XCTAssertEqual(removed, index)
                try retireStoppedRedmineChildren(site, launchd: fixtureLaunchd(site))
                XCTAssertTrue(paths.filter { $0 != site.scopeCheckpoint }.allSatisfy(entryIsMissing))
                XCTAssertEqual(try site.registeredAgentScope(), .db)
                try removeIfPresent(site.recoveredDBIntent)
            }
        }
    }

    func testRecoveryRuleAutomaticFailureVisible() throws {
        try withQuitSaveFixture { stack, site, _ in
            try writeRedminePrivate(Data([1]), to: site.temporaryBackupDB)
            for mode in [RedmineSupervisorMode.agent, .daemon] {
                try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                    XCTAssertThrowsError(try stack.recoverAutomaticRedmineStart(site, mode: mode))
                }
                let state = try RedmineServiceObservation(runtime: stack.redmineRuntimeForDashboard(id: site.site.id))
                XCTAssertEqual(state.state, .startupFailed)
                XCTAssertTrue(state.error?.contains(coreText("redmine.stale-db-recovery")) == true)
                XCTAssertTrue(state.permits(.start, busy: false, unregistering: false))
                XCTAssertEqual(try Data(contentsOf: site.temporaryBackupDB), Data([1]))
                try removeIfPresent(site.startupFailureFile)
            }
        }
    }

    func testRecoveryRulePruneWaitAndShutdownBoundary() throws {
        try withQuitSaveFixture { stack, site, _ in
            let result = try stack.saveRedmine(id: site.site.id)
            let shared = RedmineGenerationStore(context: site).shared
            let fd = open(shared.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
            guard fd >= 0 else { return XCTFail("Missing shared folder") }
            defer { close(fd) }
            XCTAssertEqual(flock(fd, LOCK_EX | LOCK_NB), 0)
            let token = RedmineSaveCancellation()
            let waiting = DispatchSemaphore(value: 0)
            let done = DispatchSemaphore(value: 0)
            DispatchQueue.global().async {
                defer { done.signal() }
                let trace = RestoreTrace(.init(id: UUID()) { if $0.detail == .waitShared { waiting.signal() } })
                do {
                    _ = try RedmineGenerationStore(context: site).pruneShared(keeping: 2, confirmed: result.generation.id,
                        restored: nil, sharedIdentity: site.journal().sharedIdentity, trace: trace, cancelled: { token.requested })
                    XCTFail("Pruned under a competing lock")
                } catch { XCTAssertEqual(RedmineBackupCause.classify(error), .cancelled) }
            }
            XCTAssertEqual(waiting.wait(timeout: .now() + 3), .success)
            token.cancel()
            XCTAssertEqual(done.wait(timeout: .now() + 1), .success)
            XCTAssertThrowsError(try token.beginStoppingServices())
            let stopping = RedmineSaveCancellation()
            try stopping.beginStoppingServices()
            stopping.cancel()
            XCTAssertFalse(stopping.requested)
        }
    }
}

extension RedmineTests {
    private func stoppedWeb(_ site: RedmineContext) throws {
        let web = ProcessIdentity(pid: Int32.max - 2, start: 1, executable: physicalExecutablePath(site.settings.httpd))
        try encode(ServiceRecord(process: web, launchRoot: try FolderIdentity(site.files.root)), to: site.files.record("apache"))
        try save(String(web.pid), to: site.files.pid("apache"))
    }

    func testEntryAgentWaitsWithPreviousFailure() throws {
        for damaged in [false, true] {
            try withQuitSaveFixture { stack, site, _ in
                let old = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
                let data = try damaged ? Data("broken".utf8) : JSONEncoder().encode(old)
                try writeRedminePrivate(data, to: site.failedSupervisorFile)
                let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
                defer { try? busy.close() }
                let job = try runFixtureSupervisor(site, mode: .agent)
                defer { stopFixtureSupervisor(job) }
                let current = try XCTUnwrap(identity(job.processIdentifier))
                let termination = RedmineTermination(handleSignals: false)
                var elapsed = 0.0
                try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                    XCTAssertFalse(stack.prepareAutomaticRedmineStart(site, mode: .agent, current: current, termination: termination,
                        now: { elapsed }, wait: { elapsed += $0 }, waitUntilRequested: { termination.request() }))
                }
                XCTAssertTrue(termination.requested)
                XCTAssertFalse(entryIsMissing(site.startupFailureFile))
                XCTAssertEqual(try redmineSupervisor(.agent, context: site)?.pid, job.processIdentifier)
                XCTAssertTrue(job.isRunning)
                XCTAssertEqual(try Data(contentsOf: site.failedSupervisorFile), data)
                let state = try RedmineServiceObservation(runtime: stack.redmineRuntimeForDashboard(id: site.site.id))
                XCTAssertFalse(state.permits(.start, busy: false, unregistering: false))
                XCTAssertTrue(state.permits(.stop, busy: false, unregistering: false))
                XCTAssertEqual(try stack.redmineStatus(id: site.site.id).supervisorPID, job.processIdentifier)
            }
        }
    }

    func testEntryAgentTerminatesDuringRecoveryDelay() throws {
        try withQuitSaveFixture { stack, site, _ in
            let bytes = Data("broken".utf8)
            try writeRedminePrivate(bytes, to: site.failedSupervisorFile)
            let job = Process()
            job.executableURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
            job.arguments = ["--home", stack.home.path, "redmine", "supervise", "--site", site.site.id, "--mode", "agent"]
            try job.run()
            defer { stopFixtureSupervisor(job) }
            XCTAssertTrue(eventually(seconds: 3) {
                (try? databaseOperationIsActive(site.supervisorLock)) == true &&
                !entryIsMissing(site.scopeLock) && (try? databaseOperationIsActive(site.scopeLock)) == false
            })
            job.terminate()
            XCTAssertTrue(eventually(seconds: 2) { !job.isRunning })
            XCTAssertTrue(entryIsMissing(site.startupFailureFile))
            XCTAssertTrue(entryIsMissing(site.waitingAgentFile))
            XCTAssertEqual(try Data(contentsOf: site.failedSupervisorFile), bytes)
        }
    }

    func testEntryStoppedSaveReachesDatabaseUnderOwnLock() throws {
        try withQuitSaveFixture { fixture, site, _ in
            var stack = fixture
            stack.redmineSaveCapture = nil
            try writeRedminePrivate(Data(), to: site.temporaryBackupDB)
            // No server executable. The failure must come after the old
            // marker was retired, and cleanup must retire the new one too.
            XCTAssertThrowsError(try stack.saveRedmine(id: site.site.id)) { error in
                XCTAssertFalse(error.localizedDescription.contains(coreText("redmine.stale-db-recovery")))
            }
            XCTAssertTrue(entryIsMissing(site.temporaryBackupDB))
        }
    }

    func testEntryManualSaveAfterTemporaryDB() throws {
        try withQuitSaveFixture { stack, site, _ in
            try writeRedminePrivate(Data(), to: site.temporaryBackupDB)
            XCTAssertTrue(try stack.saveRedmine(id: site.site.id).published)
            XCTAssertTrue(entryIsMissing(site.temporaryBackupDB))
        }
    }

    private func interruptedRestore(_ stack: LocalStack, _ site: RedmineContext) throws -> URL {
        let id = UUID()
        let folder = try stack.redmineRestoreFolder(id, createParent: true)
        try directory(folder, privateAccess: true)
        let tx = try RedmineRestoreRecord(id: id, folder: FolderIdentity(folder), original: RedmineContext.readLocalJournal(site.files), running: false)
        try writeRedmineRestore(tx, context: site)
        return folder
    }

    func testEntryRestoreRecoveryBeforeMaintenance() throws {
        try withQuitSaveFixture { stack, site, _ in
            let folder = try interruptedRestore(stack, site)
            let paths = try recoveryRecords(site, mask: 4, mode: .direct, legacy: false, split: false, children: true)
            try stack.recoverRedmineRestore(id: site.site.id, executable: URL(fileURLWithPath: "/usr/bin/true"))
            XCTAssertTrue((paths + [folder, site.restoreJournal]).allSatisfy(entryIsMissing))
        }
    }

    private func localRestoreInputs(_ stack: LocalStack, settings: Settings) throws -> (RedmineContext, UUID) {
        let (site, _) = try restoreSwitchWorkspace(stack, settings: settings)
        try directory(site.app.appending(path: "config/initializers"), privateAccess: true)
        let store = RedmineGenerationStore(context: site)
        try store.prepareLocal()
        let (generation, _) = try generationSQLFixture(store, application: "1.1.0", body: "")
        let install = settings.maria.appending(path: "bin/mariadb-install-db")
        try save("#!/bin/sh\necho '  --sandbox'\n", to: settings.client)
        try save("#!/bin/sh\nexit 0\n", to: install)
        for tool in [settings.client, install] { XCTAssertEqual(chmod(tool.path, 0o700), 0) }
        return (site, generation.id)
    }

    func testEntryOfflineRestoreReachesCandidateDatabase() throws {
        try withFixture(localName: "l") { stack, settings in
            let (site, generation) = try localRestoreInputs(stack, settings: settings)
            try fs.moveItem(at: settings.sharedRoot, to: settings.sharedRoot.appendingPathExtension("away"))
            let log = RestoreEventLog()
            // The fixture initializer succeeds but there is no MariaDB server.
            XCTAssertThrowsError(try stack.restoreRedmine(id: site.site.id, generation: generation,
                executable: URL(fileURLWithPath: "/usr/bin/true"), reporter: log.reporter)) { error in
                XCTAssertTrue(log.events.contains { $0.detail == .startDB }, "\(error), \(String(describing: log.events.last))")
            }
        }
    }

    func testEntryRestoreRejectsReplacementAndNewWorkspaceNeedsShare() throws {
        try withFixture(localName: "l") { stack, settings in
            let (site, generation) = try localRestoreInputs(stack, settings: settings)
            let original = try site.journal()
            try fs.moveItem(at: settings.sharedRoot, to: settings.sharedRoot.appendingPathExtension("away"))
            XCTAssertThrowsError(try RedmineJournal(site, ports: original.ports, locale: original.locale))
            XCTAssertThrowsError(try original.verify(site))
            try directory(settings.sharedRoot, privateAccess: true)
            XCTAssertThrowsError(try RedmineJournal(site, ports: original.ports, locale: original.locale, restoring: original))
            XCTAssertThrowsError(try stack.restoreRedmine(id: site.site.id, generation: generation,
                                                         executable: URL(fileURLWithPath: "/usr/bin/true")))
            XCTAssertEqual(try RedmineContext.readLocalJournal(site.files), original)
            XCTAssertTrue(entryIsMissing(site.restoreJournal))
        }
    }

    func testEntryPublicationStillVerifiesCommittedArchive() throws {
        try withQuitSaveFixture { stack, site, _ in
            let store = RedmineGenerationStore(context: site)
            try store.prepareLocal()
            let (generation, _) = try generationSQLFixture(store, application: "1.1.0", body: "")
            let record = try XCTUnwrap(store.localArchive(generation.id)).record
            // Simulate a corrupt upload after its first verification, just
            // before the two renames. The final verification must still fail.
            XCTAssertThrowsError(try store.publish(record, cancelled: {
                if let entries = try? fs.contentsOfDirectory(at: store.shared, includingPropertiesForKeys: nil),
                   let upload = entries.first(where: { $0.pathExtension == "upload" }),
                   !entryIsMissing(upload.appendingPathExtension("manifest")) {
                    try? Data("damaged".utf8).write(to: upload)
                }
                return false
            }))
            XCTAssertFalse(entryIsMissing(store.metadata(store.shared, generation.id)))
            XCTAssertTrue(entryIsMissing(store.metadata(store.receipts, generation.id)))
        }
    }

    func testEntryPublicationCancellationAfterReceipt() throws {
        try withQuitSaveFixture { stack, site, _ in
            let store = RedmineGenerationStore(context: site)
            try store.prepareLocal()
            let (generation, _) = try generationSQLFixture(store, application: "1.1.0", body: "")
            let id = generation.id
            let record = try XCTUnwrap(store.localArchive(id)).record
            try store.publish(record, cancelled: { !entryIsMissing(store.metadata(store.shared, id)) })
            XCTAssertEqual(try store.read(store.shared, id), record)
            XCTAssertFalse(entryIsMissing(store.metadata(store.receipts, id)))
        }
    }
}

extension RedmineTests {
    private enum Remnant: CaseIterable {
        case services, temporary, hold, scope, failed, legacy, partialRemoval
    }

    private func leave(_ kind: Remnant, at site: RedmineContext) throws -> [URL] {
        let mask: Int
        switch kind {
        case .services: mask = 12
        case .temporary: mask = 64
        case .hold: mask = 36
        case .scope: mask = 23
        case .failed: mask = 0
        case .legacy: mask = 2
        case .partialRemoval: mask = 127
        }
        var paths = try recoveryRecords(site, mask: mask, mode: kind == .failed ? .agent : .direct,
                                        legacy: kind == .legacy, split: true, children: true)
        if kind == .services {
            try stoppedWeb(site)
            paths += [site.files.record("apache"), site.files.pid("apache")]
        }
        if kind == .failed {
            try site.writeScope(ProcessIdentity(pid: Int32.max, start: 1, executable: "/old"), to: site.failedSupervisorFile)
            paths.append(site.failedSupervisorFile)
        }
        if kind == .partialRemoval {
            // A crash immediately after unlinking the native PID leaves its receipt.
            try removeIfPresent(site.files.pid("mariadb"))
            paths.removeAll { $0 == site.files.pid("mariadb") }
        }
        return paths
    }

    // Exercise exactly the same operation three times. Compare bytes, including
    // the checkpoint and transaction, before allowing the operation to succeed.
    private func checkEntry(_ label: String, site: RedmineContext, paths: [URL], retained: [URL] = [],
                            skipOnConflict: Bool = false, preserveOnSkip: Bool = false,
                            operation: () throws -> Void) throws {
        func snapshot() throws -> [URL: Data] {
            var bytes: [URL: Data] = [:]
            for url in paths + retained + [site.scopeRequest, site.recoveredDBIntent, site.agentIntent,
                                            site.agentPolicy, site.journalFile] where !entryIsMissing(url) {
                bytes[url] = try Data(contentsOf: url)
            }
            return bytes
        }
        let original = try snapshot()
        try LocalStack.$databaseFileUnused.withValue({ $0.lastPathComponent != "ibdata1" }) {
            if skipOnConflict { XCTAssertNoThrow(try operation(), label + " busy DB") }
            else { XCTAssertThrowsError(try operation(), label + " busy DB") }
        }
        XCTAssertEqual(try snapshot(), original, label + " changed busy DB evidence")
        let active = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: UUID(),
            previous: nil, scope: .full, supervisor: nil, database: nil)
        try site.writeScope(active, to: site.scopeRequest)
        let pending = try snapshot()
        if skipOnConflict { XCTAssertNoThrow(try operation(), label + " live request") }
        else { XCTAssertThrowsError(try operation(), label + " live request") }
        XCTAssertEqual(try snapshot(), pending, label + " changed request evidence")
        if let prior = original[site.scopeRequest] { try writeRedminePrivate(prior, to: site.scopeRequest) }
        else { try removeIfPresent(site.scopeRequest) }
        do { try operation() }
        catch { return XCTFail("\(label) failed after release: \(error)") }
        if preserveOnSkip {
            XCTAssertEqual(try snapshot(), original, label + " changed skipped records")
            return
        }
        for path in paths where path != site.scopeCheckpoint {
            XCTAssertTrue(entryIsMissing(path), "\(label) left \(path.lastPathComponent)")
        }
        if let checkpoint = original[site.scopeCheckpoint], !entryIsMissing(site.files.root) {
            XCTAssertEqual(try Data(contentsOf: site.scopeCheckpoint), checkpoint, label)
        }
    }

    func testQuitLeavesRefusedRecordsAndReleasesOtherDatabase() throws {
        enum Blocker: CaseIterable { case corrupt, busy, loaded }
        for blocker in Blocker.allCases {
            try withQuitSaveFixture { stack, site, probe in
                let paths = try leave(.failed, at: site)
                if blocker == .corrupt { try writeRedminePrivate(Data("{".utf8), to: site.failedSupervisorFile) }
                let busy = try blocker == .busy ? FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1")) : nil
                defer { try? busy?.close() }
                let original = try paths.map { try Data(contentsOf: $0) }
                let (other, journal) = try workspace(stack, id: "zzz", installed: true)
                try prepareQuitSaveFixture(other, journal: journal)
                let database = try runFixtureSupervisor(other)
                defer { stopFixtureSupervisor(database) }
                let db = try XCTUnwrap(identity(database.processIdentifier))
                try encode(ServiceRecord(process: db), to: other.files.record("mariadb"))
                try other.writeScope(RedmineDatabaseHold(creationId: other.creationId, data: try FolderIdentity(other.files.data),
                                                         intent: UUID(), database: db), to: other.holdFile)
                try LocalStack.$quitLaunchd.withValue({ context in
                    RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, _ in
                        XCTAssertEqual(args.first, "print")
                        if blocker == .loaded, args.last == "gui/\(geteuid())/\(context.label)" {
                            return .init(code: 0, text: "state = waiting")
                        }
                        return .init(code: 1, text: "Could not find service \"\(context.label)\"")
                    }
                }) {
                    try LocalStack.$quitDatabaseRelease.withValue({ context in
                        XCTAssertEqual(context.site.id, other.site.id)
                        throw LocalWebError("fixture stop failed")
                    }) {
                        XCTAssertThrowsError(try stack.shutDown(saveChanges: false)) {
                            XCTAssertTrue($0.localizedDescription.contains("zzz — fixture stop failed"))
                        }
                    }
                    XCTAssertTrue(database.isRunning)
                    try LocalStack.$quitDatabaseRelease.withValue({ context in
                        XCTAssertEqual(context.site.id, other.site.id)
                        XCTAssertEqual(try redmineOwnedProcess("mariadb", files: context.files), db)
                        database.terminate()
                        database.waitUntilExit()
                        try removeIfPresent(context.holdFile)
                        try removeIfPresent(context.files.record("mariadb"))
                    }) {
                        try stack.shutDown(saveChanges: false)
                    }
                    XCTAssertFalse(database.isRunning)
                    XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, original)
                    var skipped = false
                    try stack.shutDown(saveChanges: true) { event in
                        if case .redmine(site.site.id, _, .skippedStopped) = event { skipped = true }
                    }
                    XCTAssertTrue(skipped)
                    XCTAssertTrue(probe.captures.isEmpty)
                    XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, original)
                }
            }
        }
    }

    func testQuitRequiresStoppedManagedDatabaseWhenCleanupRefused() throws {
        try withQuitSaveFixture { stack, site, _ in
            let dead = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
            let live = try XCTUnwrap(identity(getpid()))
            let unknown = ProcessIdentity(pid: live.pid, start: live.start, executable: "/other")
            try writeRedminePrivate(Data("{".utf8), to: site.failedSupervisorFile)
            for file in [site.holdFile, site.scopeAck] {
                for db in [dead, live, unknown] {
                    if file == site.holdFile {
                        try site.writeScope(RedmineDatabaseHold(creationId: site.creationId, data: try FolderIdentity(site.files.data),
                                                                intent: UUID(), database: db), to: file)
                    } else {
                        try site.writeScope(RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                            generation: UUID(), scope: .db, supervisor: dead, database: db), to: file)
                    }
                    let bytes = try Data(contentsOf: file)
                    if db == dead { XCTAssertNoThrow(try stack.shutDown(saveChanges: false)) }
                    else { XCTAssertThrowsError(try stack.shutDown(saveChanges: false)) }
                    XCTAssertEqual(try Data(contentsOf: file), bytes)
                    XCTAssertEqual(try Data(contentsOf: site.failedSupervisorFile), Data("{".utf8))
                }
                try removeIfPresent(file)
            }
            try site.writeScope(RedmineDatabaseHold(creationId: site.creationId, data: try FolderIdentity(site.files.data),
                                                    intent: UUID()), to: site.holdFile)
            let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
            XCTAssertThrowsError(try stack.shutDown(saveChanges: false))
            try busy.close()
            XCTAssertNoThrow(try stack.shutDown(saveChanges: false))
            try encode(ServiceRecord(process: live), to: site.files.record("mariadb"))
            XCTAssertThrowsError(try stack.shutDown(saveChanges: false))
            XCTAssertFalse(entryIsMissing(site.holdFile))
        }
    }

    func testAutomaticRecoveryRetriesUntilReleaseDeadlineOrTermination() throws {
        enum Outcome: CaseIterable { case released, busy, cancelled }
        for mode in [RedmineSupervisorMode.agent, .daemon] {
            for outcome in Outcome.allCases {
                try withQuitSaveFixture { stack, site, _ in
                    let paths = try leave(.failed, at: site)
                    let bytes = try paths.map { try Data(contentsOf: $0) }
                    let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
                    defer { try? busy.close() }
                    if outcome == .released {
                        try site.writeScope(StoredMessage("redmine.stale-db-recovery"), to: site.startupFailureFile)
                    }
                    let termination = RedmineTermination(handleSignals: false)
                    let current = try XCTUnwrap(identity(getpid()))
                    var elapsed = 0.0, waited = false
                    try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                        let ready = stack.prepareAutomaticRedmineStart(site, mode: mode, current: current, termination: termination,
                            now: { elapsed }, wait: { delay in
                                XCTAssertEqual(delay, 5)
                                elapsed += delay
                                XCTAssertEqual(try? paths.map { try Data(contentsOf: $0) }, bytes)
                                XCTAssertEqual(entryIsMissing(site.startupFailureFile), outcome != .released)
                                XCTAssertTrue(entryIsMissing(site.waitingAgentFile))
                                if elapsed == 10 {
                                    if outcome == .released {
                                        do { try busy.close() } catch { XCTFail("Cannot release fixture database: \(error)") }
                                    }
                                    if outcome == .cancelled { termination.request() }
                                }
                            }, waitUntilRequested: {
                                waited = true
                                XCTAssertFalse(entryIsMissing(site.startupFailureFile))
                                termination.request()
                            })
                        XCTAssertEqual(ready, outcome == .released)
                    }
                    XCTAssertEqual(elapsed, outcome == .busy ? 60 : 10)
                    XCTAssertEqual(waited, outcome == .busy)
                    XCTAssertEqual(entryIsMissing(site.startupFailureFile), outcome != .busy)
                    if outcome == .released {
                        XCTAssertTrue(paths.allSatisfy(entryIsMissing))
                    } else {
                        XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes)
                    }
                    XCTAssertEqual(try site.scopeRecord(ProcessIdentity.self, at: site.waitingAgentFile),
                                   mode == .agent && waited ? current : nil)
                }
            }
        }
    }

    private func withWaitingAgent(_ stack: LocalStack, _ site: RedmineContext,
                                  _ body: (ProcessIdentity, Process) throws -> Void) throws {
        let job = try runFixtureSupervisor(site, mode: .agent)
        defer { stopFixtureSupervisor(job) }
        let agent = try XCTUnwrap(identity(job.processIdentifier))
        try site.writeScope(agent, to: site.failedSupervisorFile)
        let file = site.files.root.appending(path: site.agentFile.lastPathComponent)
        try writeRedminePrivate(stack.redminePlist(site, executable: URL(fileURLWithPath: agent.executable), mode: .agent), to: file)
        try LocalStack.$quitLaunchd.withValue({ context in
            Self.waitingLaunchd(context, file: file, job: job, parent: agent)
        }) {
            try body(agent, job)
            XCTAssertFalse(job.isRunning, "Expected bootout")
        }
    }

    func testEntryWaitingAgentReferences() throws {
        enum Reference: CaseIterable { case lan, ack, checkpoint, supervisor, launchParent, request, waiting }
        let other = Process()
        other.executableURL = URL(fileURLWithPath: "/bin/sleep")
        other.arguments = ["120"]
        try other.run()
        defer { stopFixtureSupervisor(other) }
        let foreign = try XCTUnwrap(identity(other.processIdentifier))
        for references in Reference.allCases.map({ [$0] }) + [Reference.allCases] {
            try withQuitSaveFixture { stack, site, _ in
                try withWaitingAgent(stack, site) { agent, job in
                    let db = ProcessIdentity(pid: Int32.max, start: 1, executable: "/old")
                    let web = ProcessIdentity(pid: Int32.max - 1, start: 1, executable: physicalExecutablePath(site.settings.httpd))
                    func write(_ parent: ProcessIdentity) throws -> [URL] {
                        var paths = [site.failedSupervisorFile]
                        for reference in references {
                            let file: URL
                            switch reference {
                            case .lan:
                                file = site.activeLANFile
                                let configuration = try resolveRedmineLAN(site.journal().savedLAN)
                                try site.writeScope(RedmineRuntimeLAN(supervisor: parent, configuration: configuration), to: file)
                            case .ack, .checkpoint:
                                file = reference == .ack ? site.scopeAck : site.scopeCheckpoint
                                try site.writeScope(RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                                    generation: UUID(), scope: .full, supervisor: parent, database: db), to: file)
                            case .supervisor:
                                file = site.files.record(RedmineSupervisorMode.agent.record)
                                try encode(ServiceRecord(process: parent), to: file)
                            case .launchParent:
                                file = site.files.record("apache")
                                try encode(ServiceRecord(process: web, launchParent: parent), to: file)
                            case .request:
                                file = site.scopeRequest
                                var request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId,
                                    generation: UUID(), previous: UUID(), scope: .full, supervisor: parent, database: db)
                                request.uptimeDeadline = 0
                                try site.writeScope(request, to: file)
                            case .waiting:
                                file = site.waitingAgentFile
                                try site.writeScope(parent, to: file)
                            }
                            paths.append(file)
                        }
                        return paths
                    }
                    let label = "stop/\(references.map { String(describing: $0) }.joined(separator: ","))"
                    let paths = try write(foreign)
                    let bytes = try paths.map { try Data(contentsOf: $0) }
                    XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id), label)
                    XCTAssertTrue(job.isRunning, label)
                    XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes, label)
                    _ = try write(agent)
                    if references.contains(.ack) {
                        let ack = try Data(contentsOf: site.scopeAck)
                        try site.writeScope(RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                            generation: UUID(), scope: .full, supervisor: agent, database: agent), to: site.scopeAck)
                        XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id))
                        XCTAssertTrue(job.isRunning)
                        try writeRedminePrivate(ack, to: site.scopeAck)
                    }
                    try checkEntry(label, site: site, paths: paths) {
                        _ = try stack.stopRedmine(id: site.site.id)
                    }
                }
            }
        }
    }

    // A failed manual backup leaves a stopped child whose parent is this app.
    func testEntryWaitingAgentWithChildOfCaller() throws {
        let caller = try XCTUnwrap(identity(getpid()))
        try withQuitSaveFixture { stack, site, _ in
            try withWaitingAgent(stack, site) { agent, job in
                let apache = ProcessIdentity(pid: Int32.max - 1, start: 1, executable: physicalExecutablePath(site.settings.httpd))
                let child = site.files.record("apache")
                try encode(ServiceRecord(process: apache, launchParent: caller), to: child)

                // The exception covers launch parents, not supervisor receipts.
                let supervisor = site.files.record(RedmineSupervisorMode.direct.record)
                try encode(ServiceRecord(process: caller), to: supervisor)
                let paths = [site.failedSupervisorFile, child, supervisor]
                let bytes = try paths.map { try Data(contentsOf: $0) }
                XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id))
                XCTAssertTrue(job.isRunning)
                XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes)
                try removeIfPresent(supervisor)

                try checkEntry("stop/child of caller", site: site, paths: [site.failedSupervisorFile, child]) {
                    _ = try stack.stopRedmine(id: site.site.id)
                }
                XCTAssertEqual(serviceProcessState(agent), .stopped)
            }
        }
    }

    func testEntryWaitingAgentDuringRestore() throws {
        for phase in [RedmineRestoreRecord.Phase.preparing, .rolledBack, .committed] {
            for stop in [false, true] {
                try withQuitSaveFixture { stack, site, _ in
                    let folder = try interruptedRestore(stack, site)
                    var tx = try readRedmineRestore(site)
                    tx.phase = phase
                    if phase == .committed {
                        let staged = try stack.redmineRestoreCandidate(site, folder: folder)
                        tx.swaps = try RedmineRestoreSwap.Part.generationParts.map { part in
                            try directory(part.folder(site), privateAccess: true)
                            try directory(part.folder(staged), privateAccess: true)
                            return try RedmineRestoreSwap(part, active: site, staged: staged)
                        }
                    }
                    try writeRedmineRestore(tx, context: site)
                    try stoppedWeb(site)
                    try withWaitingAgent(stack, site) { _, job in
                        let id = site.site.id
                        let state = try RedmineServiceObservation(runtime: stack.redmineRuntimeForDashboard(id: id))
                        XCTAssertEqual(state.state, .recoveryRequired)
                        XCTAssertFalse(state.permits(.stop, busy: false, unregistering: false))
                        XCTAssertTrue(try stack.redmineStatusForDashboard(id: id).restoreRecoveryRequired)
                        let paths = [site.restoreJournal, site.failedSupervisorFile, site.files.record("apache"), site.files.pid("apache")]
                        try checkEntry("restore/\(phase)/stop=\(stop)", site: site, paths: paths) {
                            XCTAssertTrue(job.isRunning)
                            if stop { _ = try stack.stopRedmine(id: id) }
                            else { try stack.recoverRedmineRestore(id: id, executable: URL(fileURLWithPath: "/usr/bin/true")) }
                        }
                        XCTAssertFalse(try stack.redmineStatusForDashboard(id: id).restoreRecoveryRequired)
                        XCTAssertEqual(entryIsMissing(folder), phase != .committed)
                    }
                }
            }
        }
    }

    func testEntryQuitWithStoppedRestoreAndRunningSite() throws {
        for saveChanges in [false, true] {
            try withQuitSaveFixture { stack, site, probe in
                let folder = try interruptedRestore(stack, site)
                let bytes = try Data(contentsOf: site.restoreJournal)
                let (other, journal) = try workspace(stack, id: "zzz", installed: true)
                try prepareQuitSaveFixture(other, journal: journal)
                let supervisor = try runFixtureSupervisor(other)
                defer { stopFixtureSupervisor(supervisor) }
                try recordRunningQuitSaveFixture(supervisor, context: other)
                var skipped = false, completed = false
                try stack.shutDown(saveChanges: saveChanges) { event in
                    if case .redmine(site.site.id, _, .skippedStopped) = event { skipped = true }
                    if case .redmine(other.site.id, _, .completed) = event { completed = true }
                }
                XCTAssertEqual(skipped, saveChanges)
                XCTAssertEqual(completed, saveChanges)
                XCTAssertEqual(probe.captures, saveChanges ? [.full] : [])
                XCTAssertEqual(try Data(contentsOf: site.restoreJournal), bytes)
                XCTAssertFalse(entryIsMissing(folder))
            }
        }
    }

    func testEntryQuitDoesNotSkipUnverifiedOrRunningRestore() throws {
        for running in [false, true] {
            try withQuitSaveFixture(running: running) { stack, site, probe in
                _ = try interruptedRestore(stack, site)
                if !running { try save("123", to: site.files.pid("apache")) }
                let bytes = try Data(contentsOf: site.restoreJournal)
                XCTAssertThrowsError(try stack.saveRedmine(id: site.site.id, quitting: true)) {
                    XCTAssertEqual($0.localizedDescription, coreText("redmine.restore-needs-recovery"))
                }
                XCTAssertEqual(try Data(contentsOf: site.restoreJournal), bytes)
                XCTAssertTrue(probe.captures.isEmpty)
            }
        }
    }

    func testDashboardSingleMacSetup() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"), redmineOnly: true)
        XCTAssertNil(try stack.dashboard())
        let other = root.appending(path: "other")
        try directory(other)
        try fs.createSymbolicLink(at: stack.singleMacFolder, withDestinationURL: other)
        XCTAssertThrowsError(try stack.initializeForThisMac())
        XCTAssertTrue(try fs.contentsOfDirectory(atPath: other.path).isEmpty)
        try fs.removeItem(at: stack.singleMacFolder)
        try directory(stack.singleMacFolder)
        let hidden = stack.singleMacFolder.appending(path: ".occupied")
        try save("existing", to: hidden)
        XCTAssertThrowsError(try stack.initializeForThisMac())
        XCTAssertEqual(try fs.contentsOfDirectory(atPath: stack.singleMacFolder.path), [".occupied"])
        try fs.removeItem(at: hidden)
        try stack.initializeForThisMac()
        let settings = try stack.settings()
        XCTAssertEqual(settings.sharedRoot.path, stack.singleMacFolder.path)
        XCTAssertThrowsError(try stack.initializeForThisMac())
        try stack.createRedmine(id: "tracker", name: "Tracker")
        XCTAssertEqual(try stack.dashboard()?.sites.map(\.id), ["tracker"])
    }

    func testDashboardSingleMacBackupAndRestore() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        var stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
        try stack.initializeForThisMac()
        let settings = Settings(sharedRoot: try stack.settings().sharedRoot, brewPrefix: root.appending(path: "brew"),
                                sitePort: 58460, healthPort: 58461)
        try encode(settings, to: stack.layout.settings)
        let (site, generation) = try localRestoreInputs(stack, settings: settings)
        let id = site.site.id
        XCTAssertTrue(try stack.publishRedmine(id: id, generation: generation).first?.published == true)
        XCTAssertEqual(try stack.redmineStatusForDashboard(id: id).availableGenerations.map(\.id), [generation])
        let registry = try Data(contentsOf: settings.sites)
        XCTAssertEqual(chmod(settings.sites.path, 0o400), 0)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .ready)
        try RestoreTrace.$installFixture.withValue({ candidate in
            try Self.makeStoppedDatabaseEvidence(candidate, journal: RedmineContext.readLocalJournal(candidate.files))
            try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
        }) {
            _ = try stack.restoreRedmine(id: id, generation: generation, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                         expectedCreationID: site.creationId)
        }
        XCTAssertEqual(try Data(contentsOf: settings.sites), registry)
        XCTAssertEqual(chmod(settings.sites.path, 0o600), 0)
        let restored = try RedmineContext.readLocalJournal(site.files)
        XCTAssertEqual(restored.restoredGeneration, generation)
        try prepareQuitSaveFixture(site, journal: restored)
        stack.redmineSaveCapture = RedmineQuitCaptureProbe().capture
        XCTAssertTrue(try stack.saveRedmine(id: id).published)
    }

    func testDashboardStopChecksLocalAndReadableRegistration() throws {
        for access in [DashboardDataFolder.ready, .missing, .noRegistry, .denied, .readOnly, .mismatch] {
            let base = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"].map { URL(fileURLWithPath: $0) }
            let root = canonical(base ?? fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let (fixture, settings) = try makeFixture(root: root, localName: "l", markProduct: true)
            let (site, journal) = try workspace(fixture, installed: true)
            try Self.makeStoppedDatabaseEvidence(site, journal: journal)
            let stack = LocalStack(home: fixture.home, redmineOnly: true)
            let id = site.site.id
            let supervisor = try runFixtureSupervisor(site)
            defer { stopFixtureSupervisor(supervisor) }
            let process = try XCTUnwrap(identity(supervisor.processIdentifier))
            try encode(ServiceRecord(process: process, transition: nil, error: nil),
                       to: site.files.record(RedmineSupervisorMode.direct.record))
            let data = try Data(contentsOf: settings.sites)
            switch access {
            case .ready:
                var rows = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [[String: Any]])
                let other = UUID()
                rows[0]["creationId"] = other.uuidString
                try JSONSerialization.data(withJSONObject: rows).write(to: settings.sites)
                XCTAssertThrowsError(try stack.stopRedmine(id: id, expectedCreationID: other))
                XCTAssertEqual(try stack.dashboard()?.sites.first?.redmineCreationID, site.creationId)
                rows[0]["creationId"] = site.creationId.uuidString
                rows[0]["database"] = "lw_changed"
                try JSONSerialization.data(withJSONObject: rows).write(to: settings.sites)
                XCTAssertEqual(try stack.dashboard()?.sites.first?.registrationMismatch, true)
                XCTAssertTrue(try stack.redmineRuntimeForDashboard(id: id).supervisorRunning)
                XCTAssertThrowsError(try stack.redmineStatusForDashboard(id: id))
                XCTAssertThrowsError(try stack.redmineGenerationCopies(id: id, creationID: site.creationId))
                try data.write(to: settings.sites)
            case .missing: try fs.moveItem(at: settings.sharedRoot, to: root.appending(path: "away"))
            case .noRegistry: try fs.moveItem(at: settings.sites, to: root.appending(path: "away"))
            case .denied: XCTAssertEqual(chmod(settings.sharedRoot.path, 0), 0)
            case .readOnly:
                try directory(settings.redmineBackups)
                XCTAssertEqual(chmod(settings.redmineBackups.path, 0o500), 0)
            case .mismatch: try save("[", to: settings.sites)
            }
            defer { if access == .denied { _ = chmod(settings.sharedRoot.path, 0o700) } }
            XCTAssertEqual(try stack.dashboard()?.dataFolder, access)
            XCTAssertThrowsError(try stack.stopRedmine(id: id, expectedCreationID: UUID()))
            XCTAssertEqual(checkRecordedProcess(process), .running)
            XCTAssertTrue(try stack.redmineRuntimeForDashboard(id: id).supervisorRunning, access.rawValue)
            XCTAssertEqual(try stack.stopRedmine(id: id, expectedCreationID: site.creationId).scope, "stopped", access.rawValue)
            XCTAssertEqual(checkRecordedProcess(process), .stopped, access.rawValue)
            if access == .denied { XCTAssertEqual(chmod(settings.sharedRoot.path, 0o700), 0) }
            if access == .missing { XCTAssertTrue(entryIsMissing(settings.sharedRoot)) }
            else if access == .noRegistry { XCTAssertTrue(entryIsMissing(settings.sites)) }
            else { XCTAssertEqual(try Data(contentsOf: settings.sites), access == .mismatch ? Data("[".utf8) : data) }
        }
    }

    func testDashboardLocalGenerationsWithoutDataFolder() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let (fixture, settings) = try makeFixture(root: root, localName: "l", markProduct: true)
        let (site, generation) = try localRestoreInputs(fixture, settings: settings)
        let stack = LocalStack(home: fixture.home, redmineOnly: true)
        let id = site.site.id
        let away = settings.sharedRoot.appendingPathExtension("away")
        try fs.moveItem(at: settings.sharedRoot, to: away)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .missing)
        XCTAssertEqual(try stack.dashboard()?.sites.map(\.id), [id])
        let status = try stack.redmineStatusForDashboard(id: id, expectedCreationID: site.creationId)
        XCTAssertEqual(status.localVerifiedGenerations?.map(\.id), [generation])
        XCTAssertThrowsError(try stack.redmineStatusForDashboard(id: id, expectedCreationID: UUID()))
        XCTAssertTrue(entryIsMissing(settings.sharedRoot))
        try RestoreTrace.$installFixture.withValue({ candidate in
            try Self.makeStoppedDatabaseEvidence(candidate, journal: RedmineContext.readLocalJournal(candidate.files))
            try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
        }) {
            _ = try stack.restoreRedmine(id: id, generation: generation, executable: URL(fileURLWithPath: "/usr/bin/true"),
                                         expectedCreationID: site.creationId, localOnly: true)
        }
        XCTAssertEqual(try RedmineContext.readLocalJournal(site.files).restoredGeneration, generation)
        XCTAssertTrue(entryIsMissing(settings.sharedRoot))
        try fs.moveItem(at: away, to: settings.sharedRoot)
        let registry = settings.sites.appendingPathExtension("away")
        try fs.moveItem(at: settings.sites, to: registry)
        XCTAssertEqual(try stack.redmineGenerationCopies(id: id, creationID: site.creationId).copies.map(\.generation), [generation])
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .noRegistry)
        XCTAssertEqual(stack.verifyRedmineGeneration(id: id, generation: generation, source: .pending,
                                                    creationID: site.creationId).code, .passed)
        XCTAssertTrue(entryIsMissing(settings.sites))
        try fs.moveItem(at: registry, to: settings.sites)
        let bytes = try Data(contentsOf: settings.sites)
        XCTAssertEqual(chmod(settings.sites.path, 0), 0)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .denied)
        XCTAssertEqual(try stack.redmineGenerationCopies(id: id, creationID: site.creationId).copies.map(\.generation), [generation])
        XCTAssertThrowsError(try stack.restoreRedmine(id: id, generation: generation,
            executable: URL(fileURLWithPath: "/usr/bin/true"), expectedCreationID: site.creationId, localOnly: true))
        XCTAssertEqual(chmod(settings.sites.path, 0o400), 0)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .ready)
        XCTAssertEqual(chmod(settings.sites.path, 0o600), 0)
        XCTAssertEqual(try Data(contentsOf: settings.sites), bytes)
        try save("[", to: settings.sites)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .mismatch)
        XCTAssertThrowsError(try stack.redmineStatusForDashboard(id: id))
        try save("[]", to: settings.sites)
        XCTAssertEqual(try stack.dashboard()?.sites.first?.registrationMismatch, true)
        var changed = try XCTUnwrap(JSONSerialization.jsonObject(with: bytes) as? [[String: Any]])
        changed[0]["creationId"] = UUID().uuidString
        try JSONSerialization.data(withJSONObject: changed).write(to: settings.sites)
        XCTAssertEqual(try stack.dashboard()?.sites.first?.registrationMismatch, true)
        XCTAssertThrowsError(try stack.redmineGenerationCopies(id: id, creationID: site.creationId))
        try bytes.write(to: settings.sites)
        try fs.moveItem(at: settings.sharedRoot, to: away)
        try fs.copyItem(at: away, to: settings.sharedRoot)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .mismatch)
        XCTAssertThrowsError(try stack.redmineStatusForDashboard(id: id))
        try fs.moveItem(at: settings.sharedRoot, to: root.appending(path: "replacement"))
        try fs.moveItem(at: away, to: settings.sharedRoot)
        XCTAssertEqual(try stack.dashboard()?.dataFolder, .ready)
        XCTAssertEqual(try stack.dashboard()?.sites.map(\.id), [id])
        XCTAssertThrowsError(try stack.restoreRedmine(id: id, generation: generation,
            executable: URL(fileURLWithPath: "/usr/bin/true"), expectedCreationID: site.creationId, localOnly: true))
    }

    func testEntryOfflineRestoreCLI() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let (stack, settings) = try makeFixture(root: root, localName: "l", markProduct: true)
        let (site, generation) = try localRestoreInputs(stack, settings: settings)
        let prefix = ["--home", stack.home.path, "redmine"]
        let target = ["--site", site.site.id]
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
        try fs.moveItem(at: settings.sharedRoot, to: settings.sharedRoot.appendingPathExtension("away"))
        let result = command(cli, prefix + ["status"] + target)
        XCTAssertTrue(result.ok, result.text)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let status = try decoder.decode(RedmineStatus.self, from: Data(result.text.utf8))
        XCTAssertEqual(status.localVerifiedGenerations?.map(\.id), [generation])
        XCTAssertNil(status.supervisorPID)
        XCTAssertFalse(status.agentLoaded)
        XCTAssertTrue(status.services.isEmpty)
        let components = try XCTUnwrap(status.components)
        XCTAssertEqual([components.mariaDB.state, components.apache.state, components.puma.state], [.stopped, .stopped, .stopped])
        _ = try interruptedRestore(stack, site)
        try await CLI.run(prefix + ["recover"] + target)
        XCTAssertTrue(entryIsMissing(site.restoreJournal))
        try await RestoreTrace.$installFixture.withValue({ candidate in
            try Self.makeStoppedDatabaseEvidence(candidate, journal: RedmineContext.readLocalJournal(candidate.files))
            try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
        }) {
            try await CLI.run(prefix + ["restore"] + target + ["--generation", generation.uuidString])
        }
        XCTAssertEqual(try RedmineContext.readLocalJournal(site.files).restoredGeneration, generation)
        XCTAssertTrue(entryIsMissing(site.restoreJournal))
        XCTAssertTrue(entryIsMissing(settings.sharedRoot))
    }

    func testEntryServiceAndMaintenanceMatrix() throws {
        enum Entry: CaseIterable {
            case direct, agent, autoAgent, autoDaemon, stop, manual, quitSave, quitSkip, periodic
            case dbStart, dbStop, password, unregister, recovery, stopDuringRestore, startDuringRestore
            case agentDuringRestore, autoAgentDuringRestore, autoDaemonDuringRestore
        }
        for entry in Entry.allCases {
            for kind in Remnant.allCases {
                try withQuitSaveFixture { stack, site, probe in
                    let launchd = fixtureLaunchd(site)
                    let id = site.site.id
                    let target = "redmine:" + id
                    let program = URL(fileURLWithPath: "/usr/bin/true")
                    let agent = entry == .agent || entry == .agentDuringRestore
                    if entry == .direct || agent || entry == .startDuringRestore {
                        try releaseTestSoftware(site.settings)
                        if agent {
                            try writeRedminePrivate(stack.redminePlist(site, executable: program, mode: .agent),
                                                    to: launchd.agentFile(site))
                        }
                    }
                    var paths = try leave(kind, at: site)
                    let automatic = entry == .autoAgentDuringRestore || entry == .autoDaemonDuringRestore
                    if automatic || [.recovery, .stopDuringRestore, .startDuringRestore, .agentDuringRestore].contains(entry) {
                        _ = try interruptedRestore(stack, site)
                        if !automatic { paths.append(site.restoreJournal) }
                    }
                    let pending = automatic ? try Data(contentsOf: site.restoreJournal) : nil
                    try checkEntry("\(entry)/\(kind)", site: site, paths: paths, retained: automatic ? [site.restoreJournal] : [],
                                   skipOnConflict: [.quitSave, .quitSkip, .periodic].contains(entry),
                                   preserveOnSkip: entry == .periodic) {
                        switch entry {
                        case .direct, .agent, .startDuringRestore, .agentDuringRestore:
                            try LocalStack.$startSupervisorFixture.withValue({ context, mode in
                                XCTAssertEqual(mode, agent ? .agent : .direct)
                                if agent {
                                    XCTAssertEqual(try context.registeredAgentScope(), .full)
                                } else {
                                    let request = try context.scopeRecord(RedmineScopeRequest.self, at: context.scopeRequest)
                                    XCTAssertEqual(request?.scope, .full)
                                }
                            }) {
                                if entry == .startDuringRestore {
                                    try stack.startRedmine(id: id, executable: program)
                                } else {
                                    try stack.locked {
                                        let active = try stack.recoverRedmineRestoreLocked(site, executable: nil)
                                        try stack.startRedmineLocked(active, executable: program, launchd: launchd)
                                    }
                                }
                            }
                        case .autoAgent, .autoDaemon, .autoAgentDuringRestore, .autoDaemonDuringRestore:
                            let mode: RedmineSupervisorMode = entry == .autoAgent || entry == .autoAgentDuringRestore ? .agent : .daemon
                            try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                                try stack.recoverAutomaticRedmineStart(site, mode: mode)
                            }
                            if let pending { XCTAssertEqual(try Data(contentsOf: site.restoreJournal), pending) }
                        case .stop, .stopDuringRestore:
                            _ = try stack.stopRedmine(id: id)
                        case .manual:
                            let result = try stack.saveRedmine(id: id)
                            XCTAssertTrue(result.published)
                            XCTAssertEqual(probe.captures, [nil])
                        case .quitSave, .quitSkip:
                            _ = try stack.shutDown(saveChanges: entry == .quitSave)
                            XCTAssertTrue(probe.captures.isEmpty)
                        case .periodic:
                            let result = try stack.saveRedminePeriodically(id: id, creationID: site.creationId,
                                                                         lastSuccess: nil, fullGeneration: UUID())
                            XCTAssertNil(result)
                            XCTAssertTrue(probe.captures.isEmpty)
                        case .dbStart:
                            try LocalStack.$startHeldDatabase.withValue({ context, intent in
                                let hold = try XCTUnwrap(context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile))
                                XCTAssertEqual(hold.intent, intent)
                                XCTAssertNil(hold.database)
                            }) {
                                try stack.startDatabaseService(target: target, executable: program)
                            }
                            try stack.stopDatabaseService(target: target)
                        case .dbStop:
                            try stack.stopDatabaseService(target: target)
                        case .password:
                            try LocalStack.$stoppedPasswordProbe.withValue({ context in
                                XCTAssertTrue(entryIsMissing(context.files.record("mariadb")))
                            }) { try stack.verifyRedmineLANPassword(id: id) }
                        case .unregister:
                            let result = try stack.unregisterRedmine(id: id, launchd: launchd)
                            XCTAssertEqual(result.stage, .unregistered)
                        case .recovery:
                            try stack.recoverRedmineRestore(id: id, executable: program)
                        }
                    }
                }
            }
        }
    }

    func testEntryLocalRestoreMatrix() throws {
        try localRestoreMatrix(interrupted: false)
    }

    func testEntryResumingLocalRestoreMatrix() throws {
        try localRestoreMatrix(interrupted: true)
    }

    private func localRestoreMatrix(interrupted: Bool) throws {
        for offline in [false, true] {
            for kind in Remnant.allCases {
                try withFixture(localName: "l") { stack, settings in
                    let (site, generation) = try localRestoreInputs(stack, settings: settings)
                    let original = try site.journal()
                    var paths = try leave(kind, at: site)
                    if interrupted {
                        _ = try interruptedRestore(stack, site)
                        paths.append(site.restoreJournal)
                    }
                    if offline { try fs.moveItem(at: settings.sharedRoot, to: settings.sharedRoot.appendingPathExtension("away")) }
                    try checkEntry("restore offline=\(offline)/\(kind)", site: site, paths: paths) {
                        try RestoreTrace.$installFixture.withValue({ candidate in
                            let staged = try RedmineContext.readLocalJournal(candidate.files)
                            XCTAssertEqual(staged.sharedIdentity, original.sharedIdentity)
                            XCTAssertNotEqual(staged.workspace, original.workspace)
                            XCTAssertNotEqual(staged.ports.web, original.ports.web)
                            try Self.makeStoppedDatabaseEvidence(candidate, journal: staged)
                            try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
                        }) {
                            let result = try stack.restoreRedmine(id: site.site.id, generation: generation,
                                executable: URL(fileURLWithPath: "/usr/bin/true"))
                            XCTAssertEqual(result.generation.id, generation)
                            XCTAssertEqual(try RedmineContext.readLocalJournal(site.files).restoredGeneration, generation)
                            XCTAssertTrue(entryIsMissing(site.restoreJournal))
                        }
                    }
                }
            }
        }
    }

    func testEntryRecoveryRejectsForeignWorkAndLocks() throws {
        try withQuitSaveFixture { stack, site, _ in
            let paths = try leave(.hold, at: site)
            let folder = try interruptedRestore(stack, site)
            let bytes = try paths.map { try Data(contentsOf: $0) }
            try fs.moveItem(at: folder, to: folder.appendingPathExtension("saved"))
            try directory(folder, privateAccess: true)
            XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id))
            try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                XCTAssertThrowsError(try stack.recoverAutomaticRedmineStart(site, mode: .agent))
            }
            XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes)
            try removeIfPresent(folder)
            try fs.moveItem(at: folder.appendingPathExtension("saved"), to: folder)
            for lock in [site.backupLock, site.files.run.appending(path: ".save.lock"), site.supervisorLock] {
                try stack.withLocalLock(at: lock, wait: false) {
                    XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id))
                    XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes)
                }
            }
            try stack.withDatabaseStartReservation(site.files.data) {
                XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id))
                XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, bytes)
            }
        }
    }
}

extension RedmineTests {
    func testEntryTrialAndRemovalMatrix() throws {
        for kind in Remnant.allCases { try trialUpdateFixture(remnant: kind) }
    }

    func testEntryImportRetryAndDiscardMatrix() throws {
        for retry in [false, true] {
            for partial in [false, true] {
                try withQuitSaveFixture { stack, site, _ in
                    let id = site.site.id
                    try save("[]", to: site.settings.sites)
                    var journal = try site.journal()
                    journal.stage = .database
                    try writeRedmineJournal(journal, context: site)
                    let folder = stack.home.appending(path: "redmine-import/" + id)
                    let input = stack.home.appending(path: "input")
                    for path in [folder.deletingLastPathComponent(), folder, input] { try directory(path, privateAccess: true) }
                    var hashes = [String: String]()
                    for name in RedmineImportInput.archives {
                        let file = input.appending(path: name)
                        try save("synthetic", to: file)
                        hashes[name] = try fileDigest(file).sha256
                    }
                    try save(hashes.map { "\($0.value)  \($0.key)\n" }.joined(), to: input.appending(path: "SHA256SUMS"))
                    func json<T: Encodable>(_ value: T) throws -> Any {
                        try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
                    }
                    let progress: [String: Any] = ["site": id, "name": id, "attempt": UUID().uuidString,
                                                   "started": 0, "completed": "prepared"]
                    let record: [String: Any] = [
                        "site": try json(site.site), "folder": try json(input), "identity": try json(FolderIdentity(folder)),
                        "shared": try json(journal.sharedIdentity), "hashes": hashes, "report": try json(RedmineImportReport()),
                        "progress": progress, "workspace": try json(journal.workspace)
                    ]
                    let file = folder.appending(path: "import.json")
                    try writeRedminePrivate(JSONSerialization.data(withJSONObject: record), to: file)
                    let paths = try leave(partial ? .partialRemoval : .temporary, at: site)
                    try checkEntry("import retry=\(retry) partial=\(partial)", site: site, paths: paths, retained: [file]) {
                        if retry {
                            let report = try RestoreTrace.$probeFixture.withValue({}) {
                                try stack.importRedmine(id: id, retry: true)
                            }
                            XCTAssertTrue(report.passed)
                            XCTAssertEqual(try stack.redmineContext(id).creationId, site.creationId)
                            XCTAssertEqual(try stack.redmineImports().first?.completed, .complete)
                        } else {
                            try stack.discardRedmineImport(id: id)
                            XCTAssertTrue(entryIsMissing(folder))
                            XCTAssertTrue(entryIsMissing(site.files.root))
                        }
                    }
                }
            }
        }
    }

    func testEntryDaemonDatabaseOnlyUntilExplicitFullStart() throws {
        try withQuitSaveFixture { stack, site, _ in
            _ = try leave(.scope, at: site)
            let process = try XCTUnwrap(identity(getpid()))
            try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                try stack.recoverAutomaticRedmineStart(site, mode: .daemon)
                XCTAssertEqual(try stack.initialRedmineScope(site, mode: .daemon, process: process).scope, .db)
            }
            try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                try stack.prepareStoppedRedmineStart(site, launchd: fixtureLaunchd(site))
            }
            let request = RedmineScopeRequest(site: site.site.id, creationId: site.creationId, generation: UUID(),
                previous: nil, scope: .full, supervisor: nil, database: nil)
            try site.writeScope(request, to: site.scopeRequest)
            let receipt = ServiceRecord(process: process, databaseAdminIntent: request.generation,
                                        launchRoot: try FolderIdentity(site.files.root))
            try encode(receipt, to: site.files.record("supervisor-direct"))
            XCTAssertEqual(try stack.initialRedmineScope(site, mode: .direct, process: process).scope, .full)
            XCTAssertTrue(entryIsMissing(site.recoveredDBIntent))
            XCTAssertEqual(try stack.initialRedmineScope(site, mode: .daemon, process: process).scope, .full)
        }
    }
}

extension RedmineTests {
    func testQuitUnknownChildWithoutSupervisorOrRestoreIsNotStopped() throws {
        try withQuitSaveFixture { stack, site, probe in
            try save("123", to: site.files.pid("apache"))
            var failed = false
            XCTAssertThrowsError(try stack.saveRedmineForQuit { phase in
                if case .redmine(_, _, .failed) = phase { failed = true }
                if case .redmine(_, _, .skippedStopped) = phase { XCTFail("Unverified Apache") }
            })
            XCTAssertTrue(failed)
            XCTAssertTrue(probe.captures.isEmpty)
            try stack.shutDown(saveChanges: false)
            XCTAssertEqual(try String(contentsOf: site.files.pid("apache"), encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines), "123")
            try writeRedminePrivate(Data("{".utf8), to: site.holdFile)
            XCTAssertThrowsError(try stack.shutDown(saveChanges: false))
            XCTAssertFalse(entryIsMissing(site.files.pid("apache")))
            XCTAssertFalse(entryIsMissing(site.holdFile))
        }
    }

    func testQuitReportsDeferredCleanupFailureWithPublishedGeneration() throws {
        try withQuitSaveFixture(running: true) { stack, site, _ in
            var failure: RedmineSaveResult?
            try RedmineWork.$checkpoint.withValue({ point, url in
                if point == "beforeRename" { try? fs.moveItem(at: url, to: site.home.appending(path: "moved")) }
            }) {
                XCTAssertThrowsError(try stack.saveRedmineForQuit { phase in
                    if case .redmine(_, _, .failed(_, let result)) = phase { failure = result }
                })
            }
            let saved = try XCTUnwrap(failure)
            XCTAssertTrue(saved.published)
            XCTAssertNotNil(saved.cleanupCause)
            XCTAssertTrue(saved.workspaceCleanupOnly)
            XCTAssertEqual(try RedmineSaveStatus.read(site).lastResult?.cleanupCause, saved.cleanupCause)
            XCTAssertEqual(try RedmineSaveStatus.read(site).lastResult?.generation.id, saved.generation.id)
        }
    }

    func testStartupRetryPublishesPrivateAgentIdentityBeforeWaiting() throws {
        try withQuitSaveFixture { stack, site, _ in
            _ = try leave(.failed, at: site)
            let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
            defer { try? busy.close() }
            let termination = RedmineTermination(handleSignals: false)
            let current = try XCTUnwrap(identity(getpid()))
            let file = site.files.run.appending(path: "startup-retry.json")
            try stack.withLocalLock(at: site.supervisorLock, wait: false) {
                XCTAssertFalse(stack.prepareAutomaticRedmineStart(site, mode: .agent, current: current,
                    termination: termination, wait: { _ in
                        do { try requireRedminePrivate(file, mode: 0o600, type: S_IFREG) }
                        catch { XCTFail("Missing retry record") }
                        termination.request()
                    }, waitUntilRequested: { XCTFail("Termination must cancel retry") }))
            }
            XCTAssertTrue(entryIsMissing(file))
        }
    }
}

extension RedmineTests {
    func testQuitDaemonWithoutAckAndNormalFullScope() throws {
        try withQuitSaveFixture { stack, site, probe in
            let job = try runFixtureSupervisor(site, mode: .daemon)
            defer { stopFixtureSupervisor(job) }
            let parent = try XCTUnwrap(identity(job.processIdentifier))
            let receipt = site.files.record(RedmineSupervisorMode.daemon.record)
            for version: Int? in [nil, 2] {
                try encode(ServiceRecord(process: parent, scopeProtocol: version), to: receipt)
                let before = try Data(contentsOf: receipt)
                XCTAssertThrowsError(try stack.shutDown(saveChanges: true)) {
                    XCTAssertTrue($0.localizedDescription.contains(coreText("redmine.scope-unsupported")))
                }
                XCTAssertNoThrow(try stack.shutDown(saveChanges: false))
                XCTAssertEqual(try Data(contentsOf: receipt), before)
                XCTAssertTrue(job.isRunning)
            }
            XCTAssertTrue(probe.captures.isEmpty)
            let database = try XCTUnwrap(identity(getpid()))
            try encode(ServiceRecord(process: database), to: site.files.record("mariadb"))
            let full = RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId,
                generation: UUID(), scope: .full, supervisor: parent, database: database)
            try site.publishScope(full)
            try stack.shutDown(saveChanges: true)
            try stack.shutDown(saveChanges: false)
            XCTAssertEqual(probe.captures, [.full])
            XCTAssertEqual(try site.acknowledgement(for: parent), full)
            XCTAssertTrue(job.isRunning)
        }
    }

    func testQuitDatabaseDaemonRequiresRegistrationScopeAndDatabaseEvidence() throws {
        try withQuitSaveFixture { stack, site, probe in
            // A disposable UNIX listener with the real defaults-file argv. No launchd job or DB is installed.
            let program = try fixtureExecutable(site, source: """
                #include <sys/socket.h>
                #include <sys/un.h>
                #include <stdlib.h>
                #include <string.h>
                #include <unistd.h>
                int main(void) {
                    struct sockaddr_un a = { .sun_family = AF_UNIX };
                    strlcpy(a.sun_path, getenv("SOCKET"), sizeof a.sun_path);
                    int s = socket(AF_UNIX, SOCK_STREAM, 0);
                    if (bind(s, (void *)&a, sizeof a) || listen(s, 16)) return 1;
                    for (;;) close(accept(s, 0, 0));
                }
                """)
            let executable = RedmineSoftware(settings: site.settings).mariaDBServer
            try directory(executable.deletingLastPathComponent(), privateAccess: true)
            try fs.moveItem(at: program, to: executable)
            let job = try runFixtureSupervisor(site, mode: .daemon)
            defer { stopFixtureSupervisor(job) }
            let parent = try XCTUnwrap(identity(job.processIdentifier))
            let server = Process()
            server.executableURL = executable
            server.arguments = ["--defaults-file=\(site.files.maria.path)"]
            server.environment = ["SOCKET": site.databaseSocket.path]
            try directory(site.files.config, privateAccess: true)
            try writeRedminePrivate(Data(RedmineConfiguration(context: site, journal: try site.journal()).maria().utf8),
                                    to: site.files.maria)
            try server.run()
            defer { stopFixtureSupervisor(server); try? removeRedmineRecord(site.databaseSocket) }
            let db = try XCTUnwrap(identity(server.processIdentifier))
            XCTAssertEqual(canonical(URL(fileURLWithPath: db.executable)), canonical(executable))
            XCTAssertTrue(eventually(seconds: 3) { (try? requireDatabasePeer(site.databaseSocket, process: db)) != nil })
            let root = try FolderIdentity(site.files.root)
            let data = try FolderIdentity(site.files.data)
            let receipt = site.files.record(RedmineSupervisorMode.daemon.record)
            try encode(ServiceRecord(process: parent, scopeProtocol: 2), to: receipt)
            try encode(ServiceRecord(process: db, dataDirectory: data, launchRoot: root, launchParent: parent),
                       to: site.files.record("mariadb"))
            try save(String(db.pid), to: site.files.pid("mariadb"))
            let ack = RedmineScopeAcknowledgement(site: site.site.id, creationId: site.creationId, generation: UUID(),
                                                   scope: .db, supervisor: parent, database: db)
            try site.publishScope(ack)
            let file = site.files.root.appending(path: site.label + ".plist")
            try writeRedminePrivate(stack.redminePlist(site, executable: URL(fileURLWithPath: parent.executable), mode: .daemon), to: file)
            let argv = [canonical(URL(fileURLWithPath: parent.executable)).path] + (job.arguments ?? [])
            let paths = [file, receipt, site.scopeAck, site.scopeCheckpoint, site.files.record("mariadb"),
                         site.files.pid("mariadb"), site.files.data.appending(path: "ibdata1")]
            let before = try paths.map { try Data(contentsOf: $0) }
            try LocalStack.$quitLaunchd.withValue({ context in
                RedmineLaunchd(agentDirectory: context.files.root, daemonDirectory: context.files.root) { args, _ in
                    XCTAssertEqual(args, ["print", "system/" + context.label])
                    let lines = [args[1] + " = {", "\tpath = " + file.path, "\tpid = " + String(parent.pid), "\targuments = {"]
                        + argv.map { "\t\t" + $0 } + ["\t}", "}"]
                    return .init(code: 0, text: lines.joined(separator: "\n"))
                }
            }) {
                XCTAssertThrowsError(try stack.managedStopExpectation(site, database: db))
                var skipped = false
                try stack.shutDown(saveChanges: true) {
                    if case .redmine(_, _, .skippedDatabaseOnly) = $0 { skipped = true }
                }
                XCTAssertTrue(skipped)
                try stack.shutDown(saveChanges: false)
                XCTAssertEqual(try paths.map { try Data(contentsOf: $0) }, before)
                func refused() {
                    for save in [true, false] {
                        XCTAssertThrowsError(try stack.shutDown(saveChanges: save)) {
                            XCTAssertTrue($0.localizedDescription.contains("LaunchDaemon"), $0.localizedDescription)
                        }
                    }
                    XCTAssertTrue(server.isRunning && job.isRunning)
                }
                try removeRedmineRecord(site.scopeAck)
                refused()
                try removeRedmineRecord(site.scopeCheckpoint)
                try site.writeScope(RedmineDatabaseHold(creationId: site.creationId, data: data, intent: UUID(), database: db), to: site.holdFile)
                refused()
                try removeRedmineRecord(site.holdFile)
                try writeRedminePrivate(Data("{".utf8), to: site.scopeAck)
                refused()
                try site.publishScope(ack)
                try site.writeScope(RedmineDatabaseHold(creationId: site.creationId, data: data, intent: UUID(), database: db), to: site.holdFile)
                refused()
                try removeRedmineRecord(site.holdFile)
                try save("123", to: site.files.pid("apache"))
                refused()
                try removeRedmineRecord(site.files.pid("apache"))
                var stopping = ack
                stopping.stopping = true
                try site.writeScope(stopping, to: site.scopeCheckpoint)
                refused()
                try site.publishScope(stopping)
                refused()
                try site.publishScope(ack)
                try encode(ServiceRecord(process: db, dataDirectory: root, launchRoot: root, launchParent: parent),
                           to: site.files.record("mariadb"))
                refused()
                XCTAssertTrue(probe.captures.isEmpty)
            }
        }
    }

    func testStartupRetryBootoutInterruptsRealSupervisorWait() throws {
        try withQuitSaveFixture { stack, site, _ in
            _ = try leave(.failed, at: site)
            let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
            defer { try? busy.close() }
            let job = Process()
            let binary = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
            let file = site.files.root.appending(path: site.agentFile.lastPathComponent)
            try writeRedminePrivate(stack.redminePlist(site, executable: binary, mode: .agent), to: file)
            job.executableURL = binary
            job.arguments = ["--home", stack.home.path, "redmine", "supervise", "--site", site.site.id, "--mode", "agent"]
            try job.run()
            defer { stopFixtureSupervisor(job) }
            XCTAssertTrue(eventually(seconds: 3) { site.startupRetry?.process.pid == job.processIdentifier })
            let parent = try XCTUnwrap(identity(job.processIdentifier))
            try LocalStack.$quitLaunchd.withValue({ context in
                Self.waitingLaunchd(context, file: file, job: job, parent: parent) { try? busy.close() }
            }) {
                let result = try stack.stopRedmine(id: site.site.id, expectedCreationID: site.creationId)
                XCTAssertEqual(result.scope, "stopped")
            }
            XCTAssertFalse(job.isRunning)
            XCTAssertEqual(job.terminationStatus, 0)
            XCTAssertTrue(entryIsMissing(site.startupRetryFile))
            XCTAssertTrue(entryIsMissing(site.startupFailureFile))
            XCTAssertTrue(try stack.supervisorProcesses(site).isEmpty)
        }
    }

    func testStartupRetryStopBoundariesAndStaleReceipts() throws {
        enum Moment: CaseIterable { case start, waiting, lastWait, recovered, beforeSpawn }
        for moment in Moment.allCases {
            try withQuitSaveFixture { stack, site, _ in
                let job = try runFixtureSupervisor(site, mode: .agent)
                defer { stopFixtureSupervisor(job) }
                let agent = try XCTUnwrap(identity(job.processIdentifier))
                let root = try FolderIdentity(site.files.root)
                let file = site.files.root.appending(path: site.agentFile.lastPathComponent)
                try writeRedminePrivate(stack.redminePlist(site, executable: URL(fileURLWithPath: agent.executable), mode: .agent), to: file)
                let termination = RedmineTermination(handleSignals: false)
                var bootouts = 0
                let launchd = Self.waitingLaunchd(site, file: file, job: job, parent: agent) {
                    bootouts += 1
                    termination.request()
                }
                let now = ProcessInfo.processInfo.systemUptime
                func record(_ process: ProcessIdentity, id: String = site.site.id, creation: UUID = site.creationId,
                            deadline: Double = now + 60) throws {
                    try site.writeScope(RedmineStartupRetry(site: id, creationId: creation, root: root,
                                                           process: process, deadline: deadline), to: site.startupRetryFile)
                }
                if moment == .start {
                    func rejected() {
                        XCTAssertThrowsError(try stack.stopRedmine(site, launchd: launchd, explicitStop: true))
                        XCTAssertEqual(bootouts, 0)
                        XCTAssertTrue(job.isRunning)
                    }
                    rejected() // Older agent, no receipt.
                    try record(agent, deadline: now - 1)
                    rejected()
                    try record(agent, id: "other")
                    rejected()
                    try record(agent, creation: UUID())
                    rejected()
                    try record(try XCTUnwrap(identity(getpid())))
                    rejected()
                    try record(.init(pid: agent.pid, start: agent.start - 1, executable: agent.executable))
                    rejected()
                    try record(.init(pid: agent.pid, start: agent.start, executable: "/bin/false"))
                    rejected()
                    try record(agent)
                    try LocalStack.$quitLaunchd.withValue({ context in
                        Self.waitingLaunchd(context, file: file, job: job, parent: agent)
                    }) {
                        try stack.waitForRedmine(site, journal: site.journal(), registering: true)
                        let runtime = try stack.redmineRuntimeForDashboard(id: site.site.id)
                        let observation = RedmineServiceObservation(runtime: runtime)
                        XCTAssertEqual(observation.state, .retryingStartup)
                        XCTAssertTrue(observation.permits(.stop, busy: false, unregistering: false))
                        XCTAssertFalse(observation.permits(.restart, busy: false, unregistering: false))
                    }
                } else if moment == .waiting || moment == .lastWait {
                    let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
                    defer { try? busy.close() }
                    _ = try leave(.failed, at: site)
                    var elapsed = 0.0
                    let ready = stack.prepareAutomaticRedmineStart(site, mode: .agent, current: agent, termination: termination,
                        now: { now + elapsed }, wait: { delay in
                            elapsed += delay
                            if elapsed < (moment == .waiting ? 5 : 60) { return }
                            do {
                                try busy.close()
                                if moment == .lastWait { try record(agent, deadline: ProcessInfo.processInfo.systemUptime + 1) }
                                try stack.stopRedmine(site, launchd: launchd, explicitStop: true)
                            } catch { XCTFail("Retry stop: \(error)"); termination.request() }
                        }, waitUntilRequested: { XCTFail("Unexpected wait") })
                    XCTAssertFalse(ready)
                } else {
                    _ = try leave(.failed, at: site)
                    let busy = try FileHandle(forReadingFrom: site.files.data.appending(path: "ibdata1"))
                    var elapsed = 0.0
                    XCTAssertTrue(stack.prepareAutomaticRedmineStart(site, mode: .agent, current: agent, termination: termination,
                        now: { now + elapsed }, wait: { delay in elapsed += delay; try? busy.close() },
                        waitUntilRequested: { XCTFail("Unexpected refusal") }))
                    XCTAssertEqual(elapsed, 5)
                    XCTAssertEqual(site.startupRetry?.process, agent)
                    if moment == .beforeSpawn {
                        try encode(ServiceRecord(process: agent, scopeProtocol: 2), to: site.files.record("supervisor-agent"))
                        site.clearStartupRetry(agent)
                    }
                }
                if moment != .waiting && moment != .lastWait {
                    try stack.stopRedmine(site, launchd: launchd, explicitStop: true)
                }
                XCTAssertEqual(bootouts, 1, "\(moment)")
                XCTAssertFalse(job.isRunning)
                XCTAssertFalse(try stack.agentLoaded(site, launchd: launchd))
                XCTAssertTrue(entryIsMissing(site.startupRetryFile))
                XCTAssertTrue(termination.requested)
                if moment == .beforeSpawn {
                    let config = try RedmineConfiguration(context: site, journal: site.journal())
                    XCTAssertThrowsError(try startRedmineDB(config, termination: termination, beforeSpawn: {
                        XCTFail("Stop should prevent a new child")
                    }))
                }
                XCTAssertTrue(RedmineService.allCases.allSatisfy { redmineChildIsStopped($0, context: site) })
            }
        }
    }
}

extension RedmineTests {
    @MainActor
    func testQuitStopRetrySavesChangesUnlessDiscardWasConfirmed() async throws {
        for discard in [false, true] {
            let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let (fixture, _) = try makeFixture(root: root, localName: "l", markProduct: true)
            var stack = LocalStack(home: fixture.home, redmineOnly: true)
            let probe = RedmineQuitCaptureProbe()
            stack.redmineSaveCapture = probe.capture
            let (site, journal) = try workspace(stack, installed: true)
            try prepareQuitSaveFixture(site, journal: journal)
            let job = try runFixtureSupervisor(site)
            defer { stopFixtureSupervisor(job) }
            try recordRunningQuitSaveFixture(job, context: site)
            let (other, otherJournal) = try workspace(stack, id: "another", installed: true)
            try prepareQuitSaveFixture(other, journal: otherJournal)
            try writeRedminePrivate(Data("{".utf8), to: other.holdFile)
            if discard { try save("123", to: other.files.pid("apache")) }
            let model = DashboardModel(stack: stack)
            var prompts = 0
            var firstGeneration: UUID?
            let allowed: Bool = await withCheckedContinuation { continuation in
                model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { _ in
                    prompts += 1
                    if discard && prompts == 1 {
                        XCTAssertEqual(model.quitAlternative, .discard)
                        return .discard
                    }
                    XCTAssertNil(model.quitAlternative)
                    guard prompts == (discard ? 2 : 1) else { return .cancel }
                    do {
                        firstGeneration = try RedmineSaveStatus.read(site).lastResult?.generation.id
                        XCTAssertNotNil(firstGeneration)
                        try save("changed", to: site.files.data.appending(path: "ibdata1"))
                        try removeRedmineRecord(other.holdFile)
                    } catch { XCTFail(error.localizedDescription); return .cancel }
                    return .retry
                })
            }
            XCTAssertTrue(allowed)
            XCTAssertEqual(prompts, discard ? 2 : 1)
            XCTAssertEqual(probe.captures.count, discard ? 1 : 2)
            let last = try XCTUnwrap(RedmineSaveStatus.read(site).lastResult)
            XCTAssertEqual(last.generation.id == firstGeneration, discard)
            if !discard {
                XCTAssertEqual(model.redmineQuitSites.first { $0.id == other.site.id }?.summary, appText("redmine.quit-skipped-stopped"))
            }
        }
    }

    @MainActor
    func testQuitDialogChoicesAndFinalStates() async throws {
        enum Scenario: CaseIterable {
            case empty, stopped, trial, unmanaged, saved, reused, partial, publication, recovery, cleanup, stopping
            case damagedJournal, damagedRegistry, recoveryAndPublication, recoveryAndCleanup
            case missingRunning, replacedFolder
        }
        for scenario in Scenario.allCases {
            let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let (fixture, settings) = try makeFixture(root: root, localName: "l", markProduct: true)
            var stack = LocalStack(home: fixture.home, redmineOnly: true)
            let probe = RedmineQuitCaptureProbe()
            stack.redmineSaveCapture = { config, generation, contents, work, scope in
                let saved = try probe.capture(config: config, generation: generation, contents: contents, work: work, scope: scope)
                if scenario == .cleanup || scenario == .recoveryAndCleanup {
                    XCTAssertEqual(mkfifo(work.appending(path: "unexpected").path, 0o600), 0)
                }
                return saved
            }
            var job: Process?
            var share: URL?
            defer {
                if let job { stopFixtureSupervisor(job) }
                if let share { _ = chmod(share.path, 0o700) }
            }
            if scenario != .empty {
                let (site, journal) = try workspace(stack, installed: true)
                try prepareQuitSaveFixture(site, journal: journal)
                switch scenario {
                case .trial:
                    var trial = journal
                    trial.testSite = true
                    try writeRedmineJournal(trial, context: site)
                case .unmanaged: try save("[]", to: settings.sites)
                case .damagedJournal: try writeRedminePrivate(Data("{".utf8), to: site.files.state.appending(path: "install.json"))
                case .damagedRegistry: try save("{", to: settings.sites)
                case .stopping: try writeRedminePrivate(Data("{".utf8), to: site.holdFile)
                case .stopped: break
                default:
                    job = try runFixtureSupervisor(site)
                    try recordRunningQuitSaveFixture(XCTUnwrap(job), context: site)
                    if scenario == .missingRunning { try save("[]", to: settings.sites) }
                    if scenario == .replacedFolder {
                        try fs.moveItem(at: settings.sharedRoot, to: root.appending(path: "original"))
                        try directory(settings.sharedRoot)
                    }
                    if scenario == .reused { _ = try stack.saveRedmine(id: site.site.id) }
                    if [.recovery, .recoveryAndPublication, .recoveryAndCleanup].contains(scenario) {
                        stack.redmineSaveRecoveryFailure = .restartFailed
                    }
                    if scenario == .partial {
                        let (other, journal) = try workspace(stack, id: "another", installed: true)
                        try prepareQuitSaveFixture(other, journal: journal)
                        try save("123", to: other.files.pid("apache"))
                    }
                    if scenario == .publication || scenario == .recoveryAndPublication {
                        let shared = RedmineGenerationStore(context: site).shared
                        try directory(shared, privateAccess: true)
                        share = shared
                        XCTAssertEqual(chmod(shared.path, 0o500), 0)
                    }
                }
            }
            let model = DashboardModel(stack: stack)
            var prompts = 0
            let automatic = [.empty, .stopped, .trial, .unmanaged, .saved, .reused].contains(scenario)
            let allowed: Bool = await withCheckedContinuation { continuation in
                model.requestQuit(completion: { continuation.resume(returning: $0) },
                    showSaveReport: { _ in XCTFail("Unexpected success alert: \(scenario)") }, choose: { detail in
                        prompts += 1
                        XCTAssertEqual(model.quitState, .failed)
                        XCTAssertFalse(detail.isEmpty)
                        switch scenario {
                        case .publication: XCTAssertEqual(model.quitAlternative, .discard)
                        case .recovery:
                            XCTAssertEqual(model.quitAlternative, .quitAnyway)
                            XCTAssertTrue(detail.contains(appText("progress.restart")))
                            XCTAssertTrue(detail.contains(appText("redmine.quit-published")))
                            return .discard
                        case .missingRunning, .replacedFolder:
                            XCTAssertEqual(model.quitAlternative, .discard)
                            if scenario == .missingRunning { XCTAssertTrue(detail.contains(coreText("redmine.backup-registration-missing"))) }
                            return .discard
                        case .partial, .damagedJournal, .damagedRegistry:
                            XCTAssertEqual(model.quitAlternative, .discard, "\(scenario)")
                        case .cleanup: XCTAssertEqual(model.quitAlternative, .quitAnyway)
                        case .stopping, .recoveryAndPublication, .recoveryAndCleanup: XCTAssertNil(model.quitAlternative)
                        default: XCTFail("Unexpected choice: \(scenario), \(detail)")
                        }
                        if scenario == .cleanup || scenario == .partial {
                            XCTAssertTrue(detail.contains(appText("redmine.quit-published")))
                            return .discard
                        }
                        return .cancel
                    })
                for _ in 0..<3 {
                    XCTAssertEqual(model.quitState.terminationRequest, .waitForReply)
                    model.requestQuit(completion: { _ in XCTFail("Second reply") }, choose: { _ in XCTFail("Second alert"); return .cancel })
                }
            }
            XCTAssertEqual(prompts, automatic ? 0 : 1, "\(scenario)")
            XCTAssertEqual(allowed, automatic || [.recovery, .partial, .cleanup, .missingRunning, .replacedFolder].contains(scenario), "\(scenario)")
            XCTAssertEqual(model.quitState, allowed ? .finished : .idle)
            if !allowed { XCTAssertFalse(model.busy) }
            XCTAssertEqual(probe.captures.count, job == nil || [.missingRunning, .replacedFolder].contains(scenario) ? 0 : scenario == .reused ? 2 : 1)
            switch scenario {
            case .empty: XCTAssertTrue(model.redmineQuitSites.isEmpty)
            case .trial: XCTAssertEqual(model.redmineQuitSites.first?.summary, appText("redmine.quit-skipped-trial"))
            case .unmanaged: XCTAssertEqual(model.redmineQuitSites.first?.summary, appText("redmine.quit-skipped-unmanaged"))
            case .stopped: XCTAssertEqual(model.redmineQuitSites.first?.summary, appText("redmine.quit-skipped-stopped"))
            case .reused, .saved:
                guard case .completed(let result) = model.redmineQuitSites.first?.state else { return XCTFail("No result") }
                XCTAssertEqual(result.reused, scenario == .reused)
            default: break
            }
        }
    }
}

extension RedmineTests {
    @MainActor
    func testQuitDuringManualSaveRestoreOrVerificationWaitsForWorker() async throws {
        enum Operation: CaseIterable { case manual, restore, verification }
        for operation in Operation.allCases {
            let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let (fixture, _) = try makeFixture(root: root, localName: "l", markProduct: true)
            var stack = LocalStack(home: fixture.home, redmineOnly: true)
            let (site, journal) = try workspace(stack, installed: true)
            try prepareQuitSaveFixture(site, journal: journal)
            let probe = RedmineQuitCaptureProbe()
            stack.redmineSaveCapture = probe.capture
            let job = try operation == .manual ? runFixtureSupervisor(site) : nil
            defer { if let job { stopFixtureSupervisor(job) } }
            let model = DashboardModel(stack: stack)
            switch operation {
            case .manual:
                try recordRunningQuitSaveFixture(XCTUnwrap(job), context: site)
                model.saveRedmine(site.site.id)
            case .restore:
                model.restoreRedmine(site.site.id, generation: UUID(), key: nil)
            case .verification:
                _ = try stack.saveRedmine(id: site.site.id)
                let listing = try await model.generationCopies(site.site.id, creationID: site.creationId)
                model.verifyGeneration(try XCTUnwrap(listing.copies.first), site: site.site.id, creationID: site.creationId)
            }
            XCTAssertTrue(model.busy)
            let allowed: Bool = await withCheckedContinuation { continuation in
                model.requestQuit(completion: { continuation.resume(returning: $0) },
                                  showSaveReport: { _ in XCTFail("Unexpected report") },
                                  choose: { XCTFail($0); return .cancel })
                model.requestQuit(completion: { _ in XCTFail("Duplicate quit") }, choose: { _ in XCTFail(); return .cancel })
            }
            XCTAssertTrue(allowed)
            XCTAssertNil(model.operation)
            XCTAssertNil(model.verificationProgress)
            XCTAssertEqual(model.quitState, .finished)
            switch operation {
            case .manual:
                XCTAssertEqual(probe.captures, [.full, .full])
                XCTAssertEqual(try RedmineRunHistory.read(site).runs.map(\.trigger), [.quit, .manual])
            case .verification: XCTAssertEqual(model.verificationResult?.code, .cancelled)
            case .restore: XCTAssertNotNil(model.restoreProgress?.failure)
            }
        }
    }

    @MainActor
    func testQuitAbortCancelThenQuitAgainRestoresControls() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let (fixture, _) = try makeFixture(root: root, localName: "l", markProduct: true)
        var stack = LocalStack(home: fixture.home, redmineOnly: true)
        let (site, journal) = try workspace(stack, installed: true)
        try prepareQuitSaveFixture(site, journal: journal)
        let job = try runFixtureSupervisor(site)
        defer { stopFixtureSupervisor(job) }
        try recordRunningQuitSaveFixture(job, context: site)
        let entered = DispatchSemaphore(value: 0), release = DispatchSemaphore(value: 0)
        let probe = RedmineQuitCaptureProbe(entered: entered, release: release)
        stack.redmineSaveCapture = probe.capture
        let model = DashboardModel(stack: stack)
        let allowed: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { _ in .cancel })
            Task {
                let deadline = ContinuousClock.now + .seconds(5)
                while probe.captures.isEmpty && ContinuousClock.now < deadline {
                    try? await Task.sleep(for: .milliseconds(10))
                }
                model.cancelQuitSave()
                release.signal()
            }
        }
        XCTAssertFalse(allowed)
        XCTAssertFalse(model.busy || model.canCancelQuitSave || model.cancellingSave || stack.databaseAdminRuntime.isTerminating)
        XCTAssertEqual(model.quitState, .idle)
        XCTAssertTrue(job.isRunning)
        XCTAssertTrue(entryIsMissing(site.backupRequest))
        XCTAssertFalse(try databaseOperationIsActive(site.files.run.appending(path: ".save.lock")))
        let again: Bool = await withCheckedContinuation { continuation in
            model.requestQuit(completion: { continuation.resume(returning: $0) }, choose: { XCTFail($0); return .cancel })
        }
        XCTAssertTrue(again)
        XCTAssertEqual(probe.captures, [.full, .full])
        XCTAssertEqual(model.quitState, .finished)
    }
}

extension RedmineTests {
    func testJ8CandidateSwap() throws {
        for point in ["checkedData", "retiring"] {
            for whole in [false, true] {
                try withQuitSaveFixture { stack, site, _ in
                    let work = try restoreWork(stack, site)
                    let replacement = stack.home.appending(path: "replacement")
                    let old = stack.home.appending(path: "old")
                    let path = whole ? "candidate" : "candidate/mariadb"
                    try fs.copyItem(at: work.url.appending(path: path), to: replacement)
                    let busy = try FileHandle(forReadingFrom: replacement.appending(path: whole ? "mariadb/ibdata1" : "ibdata1"))
                    defer { try? busy.close() }
                    try RedmineWork.$checkpoint.withValue({ stage, url in
                        guard stage == point else { return }
                        do {
                            let target = url.appending(path: path)
                            try fs.moveItem(at: target, to: old)
                            try fs.moveItem(at: replacement, to: target)
                        } catch { XCTFail(error.localizedDescription) }
                    }) {
                        XCTAssertThrowsError(try work.remove(), "\(point) whole=\(whole)")
                    }
                    XCTAssertFalse(entryIsMissing(old))
                    var info = stat()
                    XCTAssertEqual(fstat(busy.fileDescriptor, &info), 0)
                    XCTAssertEqual(info.st_nlink, 1)
                    XCTAssertTrue(fs.contentsEqual(atPath: old.path, andPath: work.url.appending(path: path).path))
                    if point == "retiring" {
                        let target = work.url.appending(path: path)
                        try fs.moveItem(at: target, to: replacement)
                        try fs.moveItem(at: old, to: target)
                        let partial = Layout(root: work.url.appending(path: "candidate"))
                        try removeRedmineRecord(partial.state.appending(path: "install.json"))
                        try removeIfPresent(partial.data.appending(path: "ibdata1"))
                        try work.remove()
                        XCTAssertTrue(entryIsMissing(work.url))
                    }
                }
            }
        }
    }

    func testJ8MissingRegistration() throws {
        try withQuitSaveFixture(running: true) { stack, site, probe in
            let (other, journal) = try workspace(stack, id: "zzz", installed: true)
            try prepareQuitSaveFixture(other, journal: journal)
            let supervisor = try runFixtureSupervisor(other)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: other)
            let file = site.settings.sites
            let original = try Data(contentsOf: file)
            try encode([other.site], to: file)
            for calendar in [false, true] {
                if calendar {
                    try stack.updateRedmineBackupSchedule {
                        $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
                    }
                }
                let snapshot = try stack.redminePeriodicSnapshot(clock: .init(), started: 0)
                XCTAssertNotNil(snapshot.warnings[site.site.id])
                XCTAssertEqual(Set(snapshot.sites.keys), [other.site.id])
            }
            var failed = false
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true) { event in
                if case .redmine(site.site.id, _, .failed(_, nil)) = event { failed = true }
            })
            XCTAssertTrue(failed)
            XCTAssertEqual(probe.captures.count, 1)
            XCTAssertNoThrow(try stack.shutDown(saveChanges: false))
            try original.write(to: file)
            XCTAssertEqual(try stack.saveRedmineForQuit { _ in }.count, 2)
            try encode([other.site], to: file)
            var trial = try RedmineContext.readLocalJournal(site.files)
            trial.testSite = true
            try writeRedmineJournal(trial, context: site)
            XCTAssertEqual(try stack.redmineQuitCandidates().map(\.id), [other.site.id])
            try writeRedminePrivate(Data("{".utf8), to: site.journalFile)
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true))
        }
        try withQuitSaveFixture { stack, site, _ in
            try save("[]", to: site.settings.sites)
            XCTAssertTrue(try stack.redmineQuitCandidates().isEmpty)
            XCTAssertNoThrow(try stack.shutDown(saveChanges: true))
        }
    }

    func testJ8RollbackAfterRestore() throws {
        try withQuitSaveFixture(running: true) { stack, site, probe in
            let start = Date(timeIntervalSince1970: 1700000000)
            var journal = try site.journal()
            journal.restoredGeneration = UUID()
            journal.restoredAt = start + 86400
            try writeRedmineJournal(journal, context: site)
            try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            var deadline = RedmineBackupDeadline()
            for offset in [0.0, 1800, 1802, 1804] {
                let clock = RedmineScheduleClock(now: { start + offset }, elapsed: { offset })
                let snapshot = try stack.redminePeriodicSnapshot(clock: clock, started: 0)
                let runtime = try XCTUnwrap(snapshot.sites[site.site.id])
                let timing = try XCTUnwrap(runtime.timing)
                deadline.observe(timing)
                let next = try XCTUnwrap(deadline.next(snapshot.schedule, started: 0).map { start + $0 })
                XCTAssertEqual(next, start + (offset <= 1800 ? 1800 : 3600))
                if next <= clock.now() {
                    XCTAssertNotNil(try stack.saveRedminePeriodically(id: site.site.id, creationID: site.creationId,
                        lastSuccess: runtime.status.lastSuccessAt, fullGeneration: runtime.fullGeneration, timing: timing, clock: clock))
                }
            }
            XCTAssertEqual(probe.captures.count, 1)
        }
    }

    func testJ8IgnoredSuccessDoesNotReturn() throws {
        try withQuitSaveFixture(running: true) { stack, site, _ in
            let start = try Date("2026-12-14T01:00:00Z", strategy: .iso8601)
            var journal = try site.journal()
            journal.installedAt = start - 3600
            try writeRedmineJournal(journal, context: site)
            try stack.updateRedmineBackupSchedule(now: { start - 1 }) {
                $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
            }
            try RedmineSaveStatus(lastSuccessAt: start + 4000, lastSuccessStartedAt: start + 3900,
                                  creationID: site.creationId).write(site)
            func poll(_ offset: TimeInterval) throws -> RedminePeriodicSnapshot {
                try stack.redminePeriodicSnapshot(clock: .init(now: { start + offset }, zone: { .gmt }, elapsed: { 100 + offset }), started: 0)
            }
            XCTAssertNotNil(try poll(0).warnings[site.site.id])
            let caughtUp = try poll(4100)
            XCTAssertEqual(caughtUp.sites[site.site.id]?.timing?.origin, start)
            XCTAssertNotNil(caughtUp.decisions[site.site.id]?.ticket)
        }
    }

    func testJ8ReplacedFolder() throws {
        for kind in ["empty", "copy", "link", "denied", "creation", "absent"] {
            for gui in [true, false] {
                try withQuitSaveFixture(running: true) { stack, site, probe in
                    let folder = site.settings.sharedRoot
                    let away = folder.deletingLastPathComponent().appending(path: "away")
                    switch kind {
                    case "creation":
                        var changed = site.site
                        changed.creationId = UUID()
                        try encode([changed], to: site.settings.sites)
                    case "absent": try save("[]", to: site.settings.sites)
                    case "denied": XCTAssertEqual(chmod(folder.path, 0), 0)
                    default:
                        try fs.moveItem(at: folder, to: away)
                        if kind == "copy" { try fs.copyItem(at: away, to: folder) }
                        if kind == "link" { try fs.createSymbolicLink(at: folder, withDestinationURL: away) }
                        if kind == "empty" { try directory(folder) }
                    }
                    defer { if kind == "denied" { _ = chmod(folder.path, 0o700) } }
                    let before = try? Data(contentsOf: site.settings.sites)
                    let id = site.site.id
                    XCTAssertEqual(try stack.dashboard()?.sites.first?.redmineCreationID, site.creationId, kind)
                    XCTAssertTrue(try stack.redmineRuntimeForDashboard(id: id).supervisorRunning, kind)
                    XCTAssertThrowsError(try stack.shutDown(saveChanges: true), kind)
                    XCTAssertNoThrow(try stack.shutDown(saveChanges: false), kind)
                    XCTAssertTrue(probe.captures.isEmpty)
                    // The ACK fixture uses the test process as a synthetic DB. Remove it before a real stop.
                    try removeRedmineRecord(site.scopeAck)
                    try removeIfPresent(site.scopeCheckpoint)
                    try removeRedmineRecord(site.files.record("mariadb"))
                    XCTAssertEqual(try stack.stopRedmine(id: id, expectedCreationID: gui ? site.creationId : nil).scope, "stopped", kind)
                    XCTAssertEqual(try? Data(contentsOf: site.settings.sites), before)
                    XCTAssertTrue(entryIsMissing(site.settings.redmineBackups) || kind == "denied")
                }
            }
        }
    }

    func testJ8SingleMacRace() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
        let other = LocalStack(home: root.appending(path: "other"), redmineOnly: true)
        try LocalStack.$setupCheckpoint.withValue({ point in
            guard point == "beforeRename" else { return }
            try other.initialize(sharedRoot: stack.singleMacFolder)
            try other.createRedmine(id: "foreign", name: nil)
        }) {
            XCTAssertThrowsError(try stack.initializeForThisMac())
        }
        XCTAssertTrue(entryIsMissing(stack.layout.settings))
        XCTAssertEqual(try other.dashboard()?.sites.map(\.id), ["foreign"])
    }

    func testJ8SingleMacRetry() throws {
        for point in ["beforeRename", "afterRename", "settings"] {
            let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
            try LocalStack.$setupCheckpoint.withValue({ step in
                guard step == point else { return }
                if step == "settings" {
                    XCTAssertEqual(chmod(stack.layout.config.path, 0o500), 0)
                } else { throw CreationMismatch() }
            }) {
                XCTAssertThrowsError(try stack.initializeForThisMac())
            }
            if point == "settings" { XCTAssertEqual(chmod(stack.layout.config.path, 0o700), 0) }
            XCTAssertTrue(entryIsMissing(stack.layout.settings))
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: root.path).count, point == "beforeRename" ? 1 : 2)
            try stack.initializeForThisMac()
            XCTAssertEqual(try stack.dashboard()?.sites.count, 0)
            XCTAssertTrue(entryIsMissing(stack.layout.state.appending(path: "single-mac-setup.json")))
        }
    }

    func testJ8PhysicalExecutable() throws {
        try withQuitSaveFixture { stack, site, _ in
            let server = RedmineSoftware(settings: site.settings).mariaDBServer
            try directory(site.files.logs, privateAccess: true)
            try directory(server.deletingLastPathComponent())
            try fs.copyItem(at: URL(fileURLWithPath: "/usr/bin/false"), to: server)
            let process = try spawn("mariadb", executable: server, arguments: [], layout: site.files,
                                    environment: commandEnvironment, dataDirectory: FolderIdentity(site.files.data))
            var status: Int32 = 0
            XCTAssertEqual(waitpid(process.pid, &status, 0), process.pid)
            try writeRedminePrivate(Data(), to: site.temporaryBackupDB)
            XCTAssertNoThrow(try stack.stopRedmine(id: site.site.id))
            XCTAssertTrue(entryIsMissing(site.files.record("mariadb")))
        }
    }

    func testJ8ReadOnlyDestination() throws {
        try withQuitSaveFixture { stack, site, _ in
            let root = site.settings.redmineBackups
            XCTAssertEqual(chmod(site.settings.sites.path, 0o400), 0)
            XCTAssertEqual(try stack.dashboard()?.dataFolder, .ready)
            XCTAssertTrue(try stack.saveRedmine(id: site.site.id).published)
            XCTAssertEqual(chmod(site.settings.sites.path, 0o600), 0)
            for folder in [root, root.appending(path: site.site.id)] {
                XCTAssertEqual(chmod(folder.path, 0o500), 0)
                XCTAssertEqual(try stack.dashboard()?.dataFolder, .readOnly)
                XCTAssertEqual(chmod(folder.path, 0o700), 0)
            }
        }
    }

    func testJ8DashboardConfirmsMismatch() throws {
        try withQuitSaveFixture { stack, site, _ in
            let original = try Data(contentsOf: site.settings.sites)
            try save("[]", to: site.settings.sites)
            let snapshot = try LocalStack.$dashboardCheckpoint.withValue({
                try original.write(to: site.settings.sites)
            }) { try stack.redmineDashboard() }
            XCTAssertEqual(snapshot.sites.first?.registrationMismatch, false)
            try save("[]", to: site.settings.sites)
            try stack.locked { XCTAssertThrowsError(try stack.redmineDashboard()) }
            XCTAssertEqual(try stack.redmineDashboard().sites.first?.registrationMismatch, true)
        }
    }
}

extension RedmineTests {
    func testJ8MonotonicIntervalAndLegacyStatus() throws {
        try withQuitSaveFixture(running: true) { stack, site, _ in
            let start = Date(timeIntervalSince1970: 1700000000)
            let id = site.site.id
            let schedule = try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            // Status as written before the separate baseline file.
            try RedmineSaveStatus(lastSuccessAt: start - 60, creationID: site.creationId).write(site)
            var deadline = RedmineBackupDeadline()
            func next(_ wall: TimeInterval, _ elapsed: TimeInterval) throws -> TimeInterval? {
                let clock = RedmineScheduleClock(now: { start + wall }, elapsed: { elapsed })
                let snapshot = try stack.redminePeriodicSnapshot(clock: clock, started: 0)
                deadline.observe(try XCTUnwrap(snapshot.sites[id]?.timing))
                return deadline.next(schedule, started: 0)
            }
            XCTAssertEqual(try next(0, 0), 1740)
            XCTAssertEqual(try next(-86400, 10), 1740)
            XCTAssertEqual(try next(86400, 20), 1740)
            XCTAssertEqual(try next(-90000, 30), 1740)
            deadline.recordFailure(at: 1740)
            XCTAssertEqual(try next(100000, 1741), 2040)
            deadline.deferUntil(2050)
            XCTAssertEqual(try next(-100000, 2040), 2050)
            _ = try stack.saveRedmine(id: id, quitting: false, clock: .init(now: { start - 300 }, elapsed: { 2051 }))
            XCTAssertEqual(try next(100000, 2052), 3851)
            XCTAssertEqual(try next(-90000, 2054), 3851)
            try RedmineSaveStatus.read(site).write(site)
            XCTAssertEqual(try next(0, 3850), 3851)
        }
    }

    func testJ10ScheduleClockIncludesSleep() {
        let clock = RedmineScheduleClock()
        let before = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        let elapsed = clock.elapsed()
        let after = Double(clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)) / 1e9
        XCTAssertGreaterThanOrEqual(elapsed, before)
        XCTAssertLessThanOrEqual(elapsed, after)
    }

    func testJ10IntervalAfterSixteenHoursAsleep() throws {
        try withQuitSaveFixture(running: true) { stack, site, probe in
            let start = Date(timeIntervalSince1970: 1700000000)
            let started = 900.0
            let schedule = try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            var grace = RedmineBackupStartupGrace()
            var deadline = RedmineBackupDeadline()
            for offset in [0.0, 57600, 57602, 57604] {
                let clock = RedmineScheduleClock(now: { start + offset }, elapsed: { started + offset })
                let snapshot = try stack.redminePeriodicSnapshot(clock: clock, started: started)
                let id = site.site.id
                let runtime = try XCTUnwrap(snapshot.sites[id])
                let timing = try XCTUnwrap(runtime.timing)
                let waiting = grace.observe(snapshot.sites, clock: clock)
                XCTAssertEqual(waiting[id] != nil, offset == 0)
                deadline.observe(timing)
                let due = try XCTUnwrap(deadline.next(schedule, started: started))
                XCTAssertEqual(due, started + (offset <= 57600 ? 1800 : 59400))
                if waiting[id] == nil && due <= clock.elapsed() {
                    XCTAssertNotNil(try stack.saveRedminePeriodically(id: id, creationID: site.creationId,
                        lastSuccess: runtime.status.lastSuccessAt, fullGeneration: runtime.fullGeneration,
                        timing: timing, clock: clock, started: started))
                }
                XCTAssertEqual(probe.captures.count, offset == 0 ? 0 : 1)
            }
        }
    }

    func testJ10CopiedFolderInspectionAndEnvironmentSelection() throws {
        try withQuitSaveFixture { stack, site, _ in
            let id = site.site.id
            let folder = site.settings.sharedRoot
            let away = folder.appendingPathExtension("original")
            let store = RedmineGenerationStore(context: site)
            try store.prepareLocal()
            let generation = try generationSQLFixture(store, application: "1.2.0", body: "-- fixture", withDigest: true).0.id
            _ = try stack.publishRedmine(id: id, generation: generation)
            let journal = try Data(contentsOf: site.journalFile)
            try fs.moveItem(at: folder, to: away)
            try fs.copyItem(at: away, to: folder)
            let registry = try Data(contentsOf: site.settings.sites)
            XCTAssertEqual(try stack.redmineSiteNames().map(\.id), [id])
            XCTAssertEqual(try stack.dashboard()?.dataFolder, .mismatch)
            XCTAssertEqual(try stack.databaseAdminRedmineTargets().count, 1)
            XCTAssertTrue(try stack.databaseAdminTargets().isEmpty)
            XCTAssertEqual(try stack.databaseAdminStatus(target: "redmine:" + id).permissions?.state, .unverified)
            XCTAssertNoThrow(try stack.initialize(sharedRoot: folder))
            XCTAssertThrowsError(try stack.redmineStatus(id: id))
            XCTAssertThrowsError(try stack.startRedmine(id: id, executable: URL(fileURLWithPath: "/usr/bin/true")))
            XCTAssertThrowsError(try stack.saveRedmine(id: id))
            XCTAssertThrowsError(try stack.publishRedmine(id: id))
            XCTAssertThrowsError(try stack.redmineUnregistrationPlan(id: id))
            XCTAssertThrowsError(try stack.createSite(id: "another", kind: .redmine))
            XCTAssertThrowsError(try stack.siteBackup(action: "restore", site: id, recovery: "resume")) {
                XCTAssertTrue($0 is CreationMismatch)
            }
            XCTAssertThrowsError(try stack.restoreRedmine(id: id, generation: generation, executable: URL(fileURLWithPath: "/usr/bin/true")))
            for source in [RedmineGenerationSource.retained, .shared] {
                XCTAssertEqual(stack.verifyRedmineGeneration(id: id, generation: generation, source: source).code, .passed)
                XCTAssertEqual(stack.verifyRedmineGeneration(id: id, generation: generation, source: source,
                    creationID: site.creationId).code, .passed)
            }
            XCTAssertEqual(try stack.redmineGenerationCopies(id: id, creationID: site.creationId).copies.count, 2)
            XCTAssertEqual(try Data(contentsOf: site.journalFile), journal)
            XCTAssertEqual(try Data(contentsOf: site.settings.sites), registry)
            let base = stack.home.deletingLastPathComponent()
            let prefs = LocalEnvironmentPreferences(file: base.appending(path: "prefs.json"), defaultHome: stack.home, redmineOnly: true)
            let fresh = base.appending(path: "new")
            try directory(fresh, privateAccess: true)
            _ = try prefs.schedule(fresh, from: stack.home)
            XCTAssertEqual(prefs.prepareForLaunch().current.path, fresh.path)
            let newStack = LocalStack(home: fresh, redmineOnly: true)
            try newStack.initialize(sharedRoot: folder)
            XCTAssertEqual(try newStack.redmineSiteNames().map(\.id), [id])
            _ = try prefs.schedule(stack.home, from: fresh)
            XCTAssertEqual(prefs.prepareForLaunch().current.path, stack.home.path)
            XCTAssertThrowsError(try stack.redmineStatus(id: id))
        }
    }

    func testJ10CopiedFolderOnlyOneStaleJournal() throws {
        try withQuitSaveFixture(running: true) { stack, stale, probe in
            let folder = stale.settings.sharedRoot
            let away = folder.appendingPathExtension("original")
            try fs.moveItem(at: folder, to: away)
            try fs.copyItem(at: away, to: folder)
            // Model a second installation already bound to the current directory.
            let (site, journal) = try workspace(LocalStack(home: stack.home), id: "second", installed: true)
            try prepareQuitSaveFixture(site, journal: journal)
            let supervisor = try runFixtureSupervisor(site)
            defer { stopFixtureSupervisor(supervisor) }
            try recordRunningQuitSaveFixture(supervisor, context: site)
            let id = site.site.id
            let dashboard = try XCTUnwrap(stack.dashboard())
            XCTAssertEqual(dashboard.dataFolder, .ready)
            XCTAssertEqual(dashboard.sites.filter(\.registrationMismatch).map(\.id), [stale.site.id])
            XCTAssertNoThrow(try stack.redmineStatusForDashboard(id: id, expectedCreationID: site.creationId))
            XCTAssertNoThrow(try stack.redmineStatus(id: id))
            XCTAssertThrowsError(try stack.redmineStatus(id: stale.site.id))
            XCTAssertThrowsError(try stack.saveRedmine(id: stale.site.id))
            XCTAssertThrowsError(try stack.publishRedmine(id: stale.site.id))
            XCTAssertThrowsError(try stack.recoverRedmineRestore(id: stale.site.id, executable: URL(fileURLWithPath: "/usr/bin/true")))
            XCTAssertEqual(try stack.databaseAdminTargets().map(\.id), ["redmine:" + id])
            let snapshot = try stack.redminePeriodicSnapshot(clock: .init(), started: 0)
            XCTAssertEqual(Set(snapshot.sites.keys), [id])
            XCTAssertNotNil(snapshot.warnings[stale.site.id])
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true))
            XCTAssertEqual(probe.captures.count, 1)
            let saved = try XCTUnwrap(RedmineSaveStatus.read(site).lastResult)
            XCTAssertTrue(saved.published)
            XCTAssertEqual(try RedmineGenerationStore(context: site).sharedHistory().heads, [saved.generation.id])
            XCTAssertTrue(entryIsMissing(RedmineGenerationStore(context: stale).shared))
            XCTAssertNoThrow(try stack.createSite(id: "another", kind: .redmine))
            XCTAssertNoThrow(try stack.shutDown(saveChanges: false))
        }
    }

    func testJ8CalendarRetryUsesElapsedTime() throws {
        let due = try Date("2026-12-14T02:00:00Z", strategy: .iso8601)
        var schedule = RedmineBackupSchedule()
        schedule.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
        try schedule.prepare(previous: .init(), now: due - 60)
        var state = RedmineCalendarState(creationID: UUID(), revision: try XCTUnwrap(schedule.revision), lowerBound: due - 1)
        func check(_ wall: TimeInterval, _ uptime: TimeInterval) -> RedmineCalendarDecision {
            state.evaluate(schedule, now: due + wall, zone: .gmt, elapsed: uptime, full: true,
                           successStarted: nil, uptime: uptime)
        }
        let ticket = try XCTUnwrap(check(0, 100).ticket)
        state.begin(ticket, now: due)
        state.finish(success: false, now: due)
        state.retryMark = RedmineElapsedMark(400)
        XCTAssertNil(check(5000, 101).ticket)
        XCTAssertNil(check(60, 399).ticket)
        XCTAssertEqual(check(61, 400).ticket?.attempt, 2)
    }

    func testJ8StopDoesNotRecoverThroughReplacement() throws {
        try withQuitSaveFixture { stack, site, _ in
            let work = try interruptedRestore(stack, site)
            let original = try Data(contentsOf: site.restoreJournal)
            let folder = site.settings.sharedRoot
            let away = folder.deletingLastPathComponent().appending(path: "away")
            try fs.moveItem(at: folder, to: away)
            try fs.copyItem(at: away, to: folder)
            XCTAssertThrowsError(try stack.stopRedmine(id: site.site.id)) {
                XCTAssertEqual($0.localizedDescription, coreText("redmine.restore-needs-recovery"))
            }
            XCTAssertEqual(try Data(contentsOf: site.restoreJournal), original)
            XCTAssertFalse(entryIsMissing(work))
            XCTAssertThrowsError(try stack.saveRedmine(id: site.site.id))
            XCTAssertThrowsError(try stack.recoverRedmineRestore(id: site.site.id, executable: URL(fileURLWithPath: "/usr/bin/true")))
        }
    }

    func testJ8UnregisteredSiteStaysExcluded() throws {
        try withQuitSaveFixture { stack, site, _ in
            _ = try stack.unregisterRedmine(id: site.site.id, launchd: fixtureLaunchd(site))
            try save("[]", to: site.settings.sites)
            try save("123", to: site.files.pid("apache"))
            XCTAssertTrue(try stack.redminePeriodicSnapshot(clock: .init(), started: 0).warnings.isEmpty)
            XCTAssertTrue(try stack.saveRedmineForQuit { _ in }.isEmpty)
        }
    }

    func testJ8ChangedSetupIsNotResumed() throws {
        for replace in [false, true] {
            let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
            defer { try? removeIfPresent(root) }
            let stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
            try LocalStack.$setupCheckpoint.withValue({ point in
                if point == "afterRename" { throw CreationMismatch() }
            }) { XCTAssertThrowsError(try stack.initializeForThisMac()) }
            let folder = stack.singleMacFolder
            if replace {
                let original = root.appending(path: "original")
                try fs.moveItem(at: folder, to: original)
                try fs.copyItem(at: original, to: folder)
            } else {
                try save("external", to: folder.appending(path: "htdocs/other"))
            }
            XCTAssertThrowsError(try stack.initializeForThisMac())
            XCTAssertTrue(entryIsMissing(stack.layout.settings))
        }
    }
}

extension RedmineTests {
    private func restoreWork(_ stack: LocalStack, _ site: RedmineContext) throws -> RedmineWork {
        let work = try RedmineWork.create(site, kind: .restore, generation: UUID())
        let candidate = try RedmineContext(settings: site.settings, site: site.site, home: site.home,
                                           workspace: work.url.appending(path: "candidate"))
        try stack.createRedmineWorkspace(candidate, ports: .init(puma: 58471, web: 58472, databaseAdmin: 0),
                                         locale: "ja", workspaceCreated: work.recordCandidate)
        try Self.makeStoppedDatabaseEvidence(candidate, journal: candidate.journal())
        return work
    }

    func testJ11OpenReplacementInsideDatabase() throws {
        for name in ["ibdata1", "mysql"] {
            try withQuitSaveFixture { stack, site, _ in
                let work = try restoreWork(stack, site)
                let path = "candidate/mariadb/" + name
                let replacement = stack.home.appending(path: "replacement")
                let old = stack.home.appending(path: "old")
                try fs.copyItem(at: work.url.appending(path: path), to: replacement)
                let busy = try FileHandle(forReadingFrom: name == "mysql" ? replacement.appending(path: "global_priv.MAD") : replacement)
                defer { try? busy.close() }
                try RedmineWork.$checkpoint.withValue({ stage, url in
                    guard stage == "checkedData" else { return }
                    let target = url.appending(path: path)
                    do {
                        try fs.moveItem(at: target, to: old)
                        try fs.moveItem(at: replacement, to: target)
                    } catch { XCTFail(error.localizedDescription) }
                }) {
                    XCTAssertThrowsError(try work.remove(), name)
                }
                var info = stat()
                XCTAssertEqual(fstat(busy.fileDescriptor, &info), 0)
                XCTAssertEqual(info.st_nlink, 1, name)
                XCTAssertTrue(fs.contentsEqual(atPath: old.path, andPath: work.url.appending(path: path).path), name)
            }
        }
    }

    func testTransientDatabaseOpenedAfterScan() throws {
        try withQuitSaveFixture { stack, site, _ in
            let work = try restoreWork(stack, site)
            let path = "candidate/mariadb/late.ibd"
            try save("fixture", to: work.url.appending(path: path))
            let held = open("/dev/null", O_RDONLY)
            guard held >= 0 else { return XCTFail("open") }
            defer { close(held) }
            try RedmineWork.$checkpoint.withValue({ stage, url in
                guard stage == "scannedData" else { return }
                let file = open(url.appending(path: path).path, O_RDONLY)
                defer { close(file) }
                XCTAssertEqual(dup2(file, held), held)
            }) {
                XCTAssertThrowsError(try work.remove())
            }
            XCTAssertFalse(entryIsMissing(work.url.appending(path: path)))
        }
    }

    func testTransientDatabaseMappedWithoutDescriptor() throws {
        try withQuitSaveFixture { stack, site, _ in
            let work = try restoreWork(stack, site)
            let file = work.url.appending(path: "candidate/mariadb/mapped.ibd")
            try save("fixture", to: file)
            let fd = open(file.path, O_RDONLY)
            let mapping = mmap(nil, 7, PROT_READ, MAP_PRIVATE, fd, 0)
            close(fd)
            guard mapping != MAP_FAILED else { return XCTFail("mmap") }
            defer { munmap(mapping, 7) }
            XCTAssertThrowsError(try work.remove())
            XCTAssertFalse(entryIsMissing(work.url.appending(path: "candidate/mariadb/ibdata1")))
        }
    }

    func testTransientFinderFilesDoNotBlockCleanup() throws {
        try withQuitSaveFixture { stack, site, _ in
            let work = try restoreWork(stack, site)
            for name in [".DS_Store", "candidate/.DS_Store", "candidate/.work-\(UUID())/data/file"] {
                let file = work.url.appending(path: name)
                try directory(file.deletingLastPathComponent(), privateAccess: true)
                try save("fixture", to: file)
            }
            try work.remove()
            XCTAssertTrue(entryIsMissing(work.url))
        }
    }

    func testJ11RenamedCandidateOnRetry() throws {
        for (path, destination) in [("candidate", "candidate.moved"), ("candidate/mariadb", "candidate/mariadb.moved"),
                                    ("candidate", "archive/candidate"), ("candidate/mariadb", "candidate/tmp/mariadb"),
                                    ("candidate/mariadb", "files/mariadb")] {
            try withQuitSaveFixture { stack, site, _ in
                let folder: URL
                do {
                    let work = try restoreWork(stack, site)
                    try RedmineWork.$checkpoint.withValue({ stage, url in
                        guard stage == "retiring" else { return }
                        let target = url.appending(path: path)
                        do {
                            let moved = url.appending(path: destination)
                            try directory(moved.deletingLastPathComponent(), privateAccess: true)
                            try fs.moveItem(at: target, to: moved)
                        } catch { XCTFail(error.localizedDescription) }
                    }) {
                        XCTAssertThrowsError(try work.remove())
                    }
                    folder = work.url
                }
                let moved = folder.appending(path: destination)
                let file = moved.appending(path: path == "candidate" ? "mariadb/ibdata1" : "ibdata1")
                let openFile = try FileHandle(forReadingFrom: file)
                defer { try? openFile.close() }
                for cleanup in [false, true] {
                    let items = RedmineWork.scan(site, cleanup: cleanup)
                    XCTAssertTrue(items.contains { $0.path == folder.path && $0.reason == "mismatch" }, path)
                    XCTAssertFalse(entryIsMissing(file), path)
                }
            }
        }
    }

    func testJ11ForeignTrialRegistration() throws {
        try withQuitSaveFixture(running: true) { stack, site, probe in
            var row = site.site
            let owner = try FolderIdentity(stack.home)
            row.redmineTrial = RedmineTrial(site: row.id, sourceSite: "main", generation: UUID(),
                backupCreatedAt: Date(), candidateVersion: "7.0.5", owner: owner, workName: "trial", workIdentity: owner)
            try encode([row], to: site.settings.sites)
            XCTAssertTrue(try stack.redmineQuitCandidates().isEmpty)
            row.creationId = UUID()
            try encode([row], to: site.settings.sites)
            for calendar in [false, true] {
                if calendar {
                    try stack.updateRedmineBackupSchedule {
                        $0.calendar = try RedmineCalendarRule(time: "02:00", weekdays: RedmineCalendarRule.daily)
                    }
                }
                XCTAssertTrue(try stack.redmineBackupScheduleSites().isEmpty)
                let snapshot = try stack.redminePeriodicSnapshot(clock: .init(), started: 0)
                XCTAssertNotNil(snapshot.warnings[row.id])
                XCTAssertNil(snapshot.sites[row.id])
            }
            XCTAssertThrowsError(try stack.shutDown(saveChanges: true))
            XCTAssertTrue(probe.captures.isEmpty)
            try encode([site.site], to: site.settings.sites)
            XCTAssertEqual(try stack.saveRedmineForQuit { _ in }.count, 1)
        }
    }

    func testJ11StoppedMismatch() throws {
        for copy in [false, true] {
            try withQuitSaveFixture { stack, site, probe in
                if copy {
                    let folder = site.settings.sharedRoot
                    let away = folder.appendingPathExtension("old")
                    try fs.moveItem(at: folder, to: away)
                    try fs.copyItem(at: away, to: folder)
                } else {
                    var row = site.site
                    row.creationId = UUID()
                    try encode([row], to: site.settings.sites)
                }
                XCTAssertNoThrow(try stack.shutDown(saveChanges: true))
                XCTAssertTrue(probe.captures.isEmpty)
                XCTAssertTrue(try stack.dashboard()?.sites.first?.registrationMismatch == true)
                try stack.withLocalLock(at: site.supervisorLock) {
                    XCTAssertThrowsError(try stack.shutDown(saveChanges: true))
                }
            }
        }
    }

    func testJ11DamagedInstallation() throws {
        try withQuitSaveFixture { stack, site, _ in
            var invalid = try site.journal()
            invalid.token = "invalid"
            try writeRedmineJournal(invalid, context: site)
            XCTAssertThrowsError(try stack.createSite(id: "unverified", kind: .redmine))
            let folder = site.settings.sharedRoot
            let away = folder.appendingPathExtension("old")
            try fs.moveItem(at: folder, to: away)
            try fs.copyItem(at: away, to: folder)
            try writeRedminePrivate(Data("{".utf8), to: site.journalFile)
            let before = try Data(contentsOf: site.settings.sites)
            XCTAssertThrowsError(try stack.createSite(id: "another", kind: .redmine))
            XCTAssertEqual(try Data(contentsOf: site.settings.sites), before)
            try removeRedmineRecord(site.journalFile)
            XCTAssertNoThrow(try stack.createSite(id: "fresh", kind: .redmine))
        }
    }

    func testJ11ElapsedAcrossProcesses() throws {
        let env = ProcessInfo.processInfo.environment
        let date = Date(timeIntervalSince1970: 2_000_000_000)
        if let path = env["LRS_ELAPSED_FIXTURE"] {
            let stack = LocalStack(home: URL(fileURLWithPath: path), redmineOnly: true)
            let site = try stack.redmineContext("tracker")
            try RedmineBackupBaseline.saved(site, journal: site.journal(), at: date, id: UUID(), elapsed: 500).write(site)
            return
        }
        try withQuitSaveFixture(running: true) { stack, site, _ in
            let schedule = try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            var status = RedmineSaveStatus(creationID: site.creationId)
            status.lastSuccessAt = date
            try status.write(site)
            let child = Process()
            let executable = URL(fileURLWithPath: CommandLine.arguments[0])
            child.executableURL = executable
            let name = "testJ11ElapsedAcrossProcesses"
            child.arguments = executable.lastPathComponent == "LRSRunner" ? [name + "$"] :
                ["-XCTest", "LocalWebCoreTests.RedmineTests/" + name, Bundle(for: Self.self).bundlePath]
            child.environment = env.merging(["LRS_ELAPSED_FIXTURE": stack.home.path]) { _, new in new }
            try child.run()
            child.waitUntilExit()
            XCTAssertEqual(child.terminationStatus, 0)
            let clock = RedmineScheduleClock(now: { date + 7201 }, elapsed: { 501 })
            let snapshot = try stack.redminePeriodicSnapshot(clock: clock, started: 300)
            var deadline = RedmineBackupDeadline()
            deadline.observe(try XCTUnwrap(snapshot.sites[site.site.id]?.timing))
            XCTAssertEqual(deadline.next(schedule, started: 300), 2300)
            let old = try JSONSerialization.data(withJSONObject: ["process": UUID().uuidString, "elapsed": 500])
            XCTAssertNil(try JSONDecoder().decode(RedmineElapsedMark.self, from: old).current)
        }
    }

    func testJ11PublishedWithoutBaseline() throws {
        try withQuitSaveFixture(running: true) { stack, site, _ in
            let schedule = try stack.updateRedmineBackupSchedule { $0.intervalSeconds = 1800 }
            let file = RedmineBackupBaseline.url(site)
            try directory(file, privateAccess: true)
            let date = Date(timeIntervalSince1970: 2_000_000_000)
            let clock = RedmineScheduleClock(now: { date }, elapsed: { 500 })
            XCTAssertTrue(try stack.saveRedmine(id: site.site.id, quitting: true, clock: clock).published)
            XCTAssertEqual(try RedmineGenerationStore(context: site).sharedHistory().heads.count, 1)
            let status = try RedmineSaveStatus.read(site)
            XCTAssertEqual(status.lastSuccessAt, date)
            XCTAssertTrue(status.lastResult?.published == true)
            try fs.removeItem(at: file)
            let next = RedmineScheduleClock(now: { date + 7209 }, elapsed: { 509 })
            let snapshot = try stack.redminePeriodicSnapshot(clock: next, started: 300)
            var deadline = RedmineBackupDeadline()
            deadline.observe(try XCTUnwrap(snapshot.sites[site.site.id]?.timing))
            XCTAssertEqual(deadline.next(schedule, started: 300), 2300)
        }
    }

    func testJ11SingleMacVolume() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
        try FolderIdentity.$missingVolumeUUID.withValue(true) {
            XCTAssertThrowsError(try stack.initializeForThisMac())
        }
        XCTAssertTrue(entryIsMissing(stack.layout.settings))
        XCTAssertFalse(try fs.contentsOfDirectory(atPath: root.path).contains { $0.hasPrefix(".redmine-setup-") })
    }

    func testJ11SingleMacReceipt() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "l"), redmineOnly: true)
        let receipt = stack.layout.state.appending(path: "single-mac-setup.json")
        try LocalStack.$setupCheckpoint.withValue({ stage in
            if stage == "settings" { XCTAssertEqual(chmod(stack.layout.state.path, 0o500), 0) }
        }) {
            XCTAssertNoThrow(try stack.initializeForThisMac())
        }
        XCTAssertFalse(entryIsMissing(stack.layout.settings))
        XCTAssertFalse(entryIsMissing(receipt))
        XCTAssertEqual(chmod(stack.layout.state.path, 0o700), 0)
        XCTAssertEqual(try LocalStack(home: stack.home, redmineOnly: true).dashboard()?.sites.count, 0)
        XCTAssertTrue(entryIsMissing(receipt))
    }
}
