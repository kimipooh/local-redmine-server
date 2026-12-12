import Foundation
import XCTest
@testable import LocalWebCore

final class DatabaseAdminTests: XCTestCase {
    func testAdminWebReportsStartStopAndPreferenceFailuresInOrder() {
        XCTAssertThrowsError(try reportAdminWebStartFailure(LocalWebError("start"), stop: {
            throw LocalWebError("stop")
        }, record: { failure in
            XCTAssertEqual(failure.display, "start\nstop")
            throw LocalWebError("save")
        })) { XCTAssertEqual($0.localizedDescription, "start\nstop\nsave") }
    }

    func testObservationDoesNotCreateLockOrExcludeWriter() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let lock = root.appending(path: ".lock")
        let stack = LocalStack(home: root)
        XCTAssertEqual(try observingDatabaseLocks([lock]) { _ in 42 }, 42)
        XCTAssertTrue(entryIsMissing(lock))
        try stack.locked {
            XCTAssertThrowsError(try observingDatabaseLocks([lock]) { _ in XCTFail("Read while held") }) {
                XCTAssertTrue($0 is DatabaseObservationBusy)
            }
        }
        var wrote = false
        XCTAssertThrowsError(try observingDatabaseLocks([lock]) { _ in
            try stack.locked(wait: false) { wrote = true }
        }) { XCTAssertTrue($0 is DatabaseObservationBusy) }
        XCTAssertTrue(wrote)
        XCTAssertEqual(try observingDatabaseLocks([lock]) { _ in 42 }, 42)
    }

    func testObservationPinRemovesOnlyItsOwnLinkAfterFailure() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let socket = root.appending(path: "db.sock")
        let endpoint = Endpoint.unix(socket.path)
        let fd = try endpoint.openSocket()
        defer { close(fd) }
        guard try endpoint.address({ Darwin.bind(fd, $0, $1) }) == 0, listen(fd, 8) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let original = try DatabaseSocketIdentity(socket)
        var directory: URL?
        XCTAssertThrowsError(try withDatabaseSocketPin(socket, process: XCTUnwrap(identity(getpid())), observing: true) { pin in
            directory = pin.deletingLastPathComponent()
            XCTAssertEqual(try fs.contentsOfDirectory(atPath: XCTUnwrap(directory).path), ["s"])
            XCTAssertEqual(try DatabaseSocketIdentity(pin), original)
            throw CancellationError()
        }) { XCTAssertTrue($0 is CancellationError) }
        XCTAssertTrue(entryIsMissing(try XCTUnwrap(directory)))
        XCTAssertEqual(try DatabaseSocketIdentity(socket), original)
    }

    func testStoppedDatabaseHasStopReason() {
        let permissions = DatabaseServicePermissions(state: .stopped, reason: nil, users: [],
            connectionBlock: DatabaseAdminBlock.databaseStopped.reason, startBlock: nil, stopBlock: nil)
        XCTAssertFalse(permissions.canStop)
        XCTAssertEqual(permissions.stopBlock, DatabaseAdminBlock.databaseStopped.reason)
    }

    func testSetupRecordDoesNotConfirmTheAccountOnAnUnavailableDatabaseOrAnotherMac() throws {
        try fixture { stack, settings, _ in
            let marker = stack.layout.config.appending(path: "db-admin.json")
            try save(#"{"results":[],"accounts":{"stack":{"username":"_lws_db_admin","configuredAt":0}}}"#, to: marker)
            XCTAssertEqual(chmod(marker.path, 0o600), 0)
            let local = try stack.databaseAdminStatus()
            XCTAssertFalse(local.databaseRunning)
            XCTAssertFalse(local.connection.configured)
            XCTAssertEqual(local.connection.accountState, .recorded)

            let other = LocalStack(home: stack.home.deletingLastPathComponent().appending(path: "other-mac"))
            for folder in [other.layout.root, other.layout.config, other.layout.run, other.layout.logs,
                           other.layout.data, other.layout.state, other.layout.staging, other.layout.backups] {
                try directory(folder, privateAccess: true)
            }
            try encode(settings, to: other.layout.settings)
            let remote = try other.databaseAdminStatus()
            XCTAssertFalse(remote.connection.configured)
            XCTAssertNotEqual(remote.connection.accountState, .recorded)
            XCTAssertNotEqual(remote.connection.socket, local.connection.socket)
        }
    }

    func testStopProbeRetriesOnlyTransientFailureOfSameProcess() throws {
        let unavailable = MariaDBUnresponsive(message: .text("unresponsive"))
        let deadline = ProcessInfo.processInfo.systemUptime + 2
        var attempts = 0
        func probe(_ timeout: TimeInterval) throws -> Bool {
            attempts += 1
            XCTAssertGreaterThan(timeout, 0)
            XCTAssertLessThanOrEqual(timeout, 2)
            if attempts == 1 { throw unavailable }
            return true
        }
        XCTAssertTrue(try databaseResponse(until: deadline, timeout: 2, sameProcess: { true }, probe: probe))
        XCTAssertEqual(attempts, 2)
        attempts = 0
        XCTAssertThrowsError(try databaseResponse(until: deadline, timeout: 2, sameProcess: { attempts == 0 }, probe: probe)) {
            XCTAssertTrue($0 is CreationMismatch)
        }
        XCTAssertEqual(attempts, 1)
        attempts = 0
        XCTAssertThrowsError(try databaseResponse(until: deadline, timeout: 2, sameProcess: { true }) { _ in
            attempts += 1
            throw CreationMismatch()
        }) { XCTAssertTrue($0 is CreationMismatch) }
        XCTAssertEqual(attempts, 1)
        XCTAssertThrowsError(try databaseResponse(until: ProcessInfo.processInfo.systemUptime + 0.04, timeout: 2,
                                                  sameProcess: { true }) { timeout in
            XCTAssertLessThanOrEqual(timeout, 0.04)
            throw unavailable
        }) { XCTAssertTrue($0 is MariaDBUnresponsive) }
    }

    func testTransientPinRecoveryKeepsActiveAndCopiedReceipts() throws {
        let root = try makeServiceTestDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let socket = root.appending(path: "db.sock")
        let endpoint = Endpoint.unix(socket.path)
        let fd = try endpoint.openSocket()
        defer { close(fd) }
        guard try endpoint.address({ Darwin.bind(fd, $0, $1) }) == 0, listen(fd, 8) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let server = try XCTUnwrap(identity(getpid()))
        try withDatabaseSocketPin(socket, process: server) { active in
            let other = try reserveWebPinDirectory(beside: socket)
            let copy = other.appending(path: "s")
            try FileManager.default.copyItem(at: active.deletingLastPathComponent().appending(path: "owner.json"),
                                             to: other.appending(path: "owner.json"))
            XCTAssertEqual(link(active.path, copy.path), 0)
            let original = try DatabaseSocketIdentity(active)
            try withDatabaseSocketPin(socket, process: server) { _ in
                XCTAssertEqual(try DatabaseSocketIdentity(active), original)
                XCTAssertEqual(try DatabaseSocketIdentity(copy), original)
            }
            XCTAssertTrue(FileManager.default.fileExists(atPath: other.appending(path: "owner.json").path))
        }
    }

    func testTransientPinRecoveryIgnoresRecordedDeviceNumbers() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let socket = root.appending(path: "db.sock")
        let endpoint = Endpoint.unix(socket.path)
        let fd = try endpoint.openSocket()
        defer { close(fd) }
        guard try endpoint.address({ Darwin.bind(fd, $0, $1) }) == 0, listen(fd, 8) == 0 else {
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let server = try XCTUnwrap(identity(getpid()))
        let orphan = try reserveWebPinDirectory(beside: socket)
        let pin = orphan.appending(path: "s")
        let socketIdentity = try pinDatabaseSocket(socket, at: pin, process: server)
        func staleDeviceFields<T: Encodable>(_ identity: T) throws -> [String: Any] {
            let data = try JSONEncoder().encode(identity)
            var fields = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
            fields["device"] = try XCTUnwrap(fields["device"] as? Int32) ^ 1
            return fields
        }
        try writeRedminePrivate(JSONSerialization.data(withJSONObject: [
            "parent": staleDeviceFields(FolderIdentity(root)),
            "directory": staleDeviceFields(FolderIdentity(orphan)),
            "socket": staleDeviceFields(socketIdentity),
        ]), to: orphan.appending(path: "owner.json"))

        try withDatabaseSocketPin(socket, process: server) { _ in
            XCTAssertTrue(entryIsMissing(orphan))
            XCTAssertFalse(entryIsMissing(socket))
        }
    }

    func testLivingClientCannotAcknowledgeLostReadLock() throws {
        let client = Process()
        client.executableURL = URL(fileURLWithPath: "/bin/sh")
        client.arguments = ["-c", """
            while IFS= read -r sql; do
                case "$sql" in
                    "SELECT 'locked';") echo locked ;;
                    SELECT*) echo lost ;;
                esac
            done
            """]
        let lock = try MariaDBReadLock(client: client)
        defer { lock.release() }
        XCTAssertThrowsError(try lock.verify())
    }

    func testSourceDoesNotPinPHP85FormulaOrExecutable() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let sources = try XCTUnwrap(fs.enumerator(at: root.appending(path: "Sources"),
                                                  includingPropertiesForKeys: nil))
        for case let source as URL in sources where source.pathExtension == "swift" {
            let contents = try String(contentsOf: source, encoding: .utf8)
            XCTAssertFalse(matches(contents, #"php(?:-fpm)?@8\.5|php-fpm(?:[-@]8\.5|85)"#), source.lastPathComponent)
            if ["RedmineConfiguration.swift", "RedmineInstall.swift", "RedmineServices.swift"].contains(source.lastPathComponent) {
                XCTAssertFalse(contents.contains("8.5") || contents.contains(#"8\.5"#), source.lastPathComponent)
            }
        }
    }

    func testTargetAndGeneratedConfiguration() throws {
        let root = URL(fileURLWithPath: "/private/tmp/lws-admin")
        let socket = root.appending(path: "mariadb.sock")
        let shared = DatabaseAdminTarget(id: "stack", creationID: nil, sharedRoot: root, socket: socket,
                                         schemas: ["lw_demo", "lw_second"], dataIdentity: nil)
        let dedicated = DatabaseAdminTarget(id: "redmine:issues", creationID: UUID(), sharedRoot: root,
                                            socket: root.appending(path: "redmine.sock"), schemas: ["lw_issues"], dataIdentity: nil)
        XCTAssertFalse(validDatabase(DatabaseAdminAccount.username))
        XCTAssertFalse(matches(DatabaseAdminAccount.username, #"^[a-z][a-z0-9_-]{0,31}\z"#))
        XCTAssertEqual(try DatabaseAdminAccount.grants(shared), ["lw_demo", "lw_second"].map {
            "GRANT ALL PRIVILEGES ON `\($0.replacingOccurrences(of: "_", with: "\\_"))`.* TO \(DatabaseAdminAccount.principal);"
        })
        XCTAssertEqual(try DatabaseAdminAccount.grants(dedicated), [
            "GRANT SELECT, SHOW VIEW, INSERT, UPDATE, DELETE ON `lw\\_issues`.* TO \(DatabaseAdminAccount.principal);"
        ])
        let config = DatabaseAdminConfiguration(files: Layout(root: root))
        let pma = config.phpMyAdmin(target: dedicated, secret: randomSecret())
        for fragment in ["'auth_type' => 'cookie'", "'AllowNoPassword' => false", "'AllowRoot' => false",
                         "'SendErrorReports'] = 'never'", "'VersionCheck'] = false", "'AllowArbitraryServer'] = false",
                         "'order' => 'explicit'", "allow \(DatabaseAdminAccount.username) from all", dedicated.socket.path] {
            XCTAssertTrue(pma.contains(fragment), fragment)
        }
        XCTAssertFalse(pma.contains("only_db"))
        XCTAssertFalse(pma.contains("lw_redmine_"))
        XCTAssertNotEqual(pma, config.phpMyAdmin(target: dedicated, secret: randomSecret()))
        let settings = Settings(sharedRoot: root, brewPrefix: root, sitePort: 48600, healthPort: 48601)
        let httpd = try config.apache(settings: settings, port: 48602)
        XCTAssertEqual(httpd.split(separator: "\n").filter { $0.hasPrefix("Listen ") }, ["Listen 127.0.0.1:48602"])
        for fragment in ["<VirtualHost 127.0.0.1:48602>", #"localhost|127[.]0[.]0[.]1"#, "Require ip 127.0.0.1",
                         "Require all denied", "setup(?:/|$)", "libraries(?:/|$)", "vendor(?:/|$)", "sql(?:/|$)",
                         "examples(?:/|$)", "config[.]", "/[.]", config.phpSocket.path] {
            XCTAssertTrue(httpd.contains(fragment), fragment)
        }
        let pool = try config.pool()
        for fragment in ["[db-admin]", "listen.mode = 0600", "clear_env = yes", "security.limit_extensions = .php"] {
            XCTAssertTrue(pool.contains(fragment), fragment)
        }
        XCTAssertTrue(config.phpArguments.contains("session.save_path=\(config.sessions.path)"))
        XCTAssertTrue(config.phpArguments.contains("upload_tmp_dir=\(config.temporary.path)"))
    }

    func testRunningTargetReadsTheInstanceIdentityWithoutCheckingItsDatabase() throws {
        try fixture { stack, settings, _ in
            let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
            try directory(files.run, privateAccess: true)
            let helper = Process()
            helper.executableURL = URL(fileURLWithPath: "/bin/sleep")
            helper.arguments = ["60"]
            try helper.run()
            defer {
                if helper.isRunning { helper.terminate() }
                helper.waitUntilExit()
            }
            let process = try XCTUnwrap(identity(helper.processIdentifier))
            let configured = try SiteRegistry(settings).sites.first { $0.id == "issues" }
            let creationID = try XCTUnwrap(configured?.creationId)
            let instance: [String: Any] = [
                "settings": try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)),
                "target": ["id": "redmine:issues", "creationID": creationID.uuidString,
                           "sharedRoot": settings.sharedRoot.absoluteString, "socket": files.socket("db").absoluteString,
                           "schemas": ["lw_issues"]],
                "series": "8.3", "phpVersion": "8.3.0", "version": "5.2.3", "port": 48602,
                "executable": URL(fileURLWithPath: process.executable).absoluteString,
                "distribution": files.root.absoluteString
            ]
            try writeRedminePrivate(JSONSerialization.data(withJSONObject: instance),
                                    to: files.run.appending(path: "instance.json"))
            let record = ServiceRecord(process: process, transition: nil, error: nil)
            try encode(record, to: files.record("apache"))
            XCTAssertNil(stack.databaseAdminRunningTarget())
            try encode(record, to: files.record("php-fpm"))
            let target = DatabaseAdminTargetIdentity(id: "redmine:issues", creationID: creationID)
            XCTAssertEqual(stack.databaseAdminRunningTarget(), target)
            XCTAssertTrue(entryIsMissing(stack.layout.root.appending(path: ".db-admin.lock")))
            XCTAssertThrowsError(try stack.stopDatabaseAdmin(expectedIdentity: .stack))
            XCTAssertTrue(helper.isRunning)
            XCTAssertEqual(stack.databaseAdminRunningTarget(), target)
        }
    }

    func testStopRetainsInstanceWithForeignSocketParent() throws {
        try fixture { stack, settings, _ in
            let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
            try directory(files.root, privateAccess: true)
            try directory(files.run, privateAccess: true)
            let other = Layout(root: stack.home.appending(path: "other"))
            let instance: [String: Any] = [
                "settings": try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)),
                "target": ["id": "stack", "sharedRoot": settings.sharedRoot.absoluteString,
                           "socket": other.socket("mariadb").absoluteString, "schemas": []],
                "series": "8.3", "phpVersion": "8.3.0", "version": "5.2.3", "port": 48602,
                "executable": files.root.absoluteString, "distribution": files.root.absoluteString,
                "socketPin": "p012abc"
            ]
            let file = files.run.appending(path: "instance.json")
            let original = try JSONSerialization.data(withJSONObject: instance)
            try writeRedminePrivate(original, to: file)
            XCTAssertThrowsError(try stack.stopDatabaseAdminLocked())
            XCTAssertEqual(try Data(contentsOf: file), original)
        }
    }

    func testGeneratedConfigurationsPassInstalledBinarySyntaxChecks() throws {
        guard let prefix = Discovery.brewPrefix(),
              let php = Discovery.php(in: prefix).first(where: { $0.fpm != nil })?.fpm else {
            throw XCTSkip("Homebrew and PHP-FPM are required")
        }
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let files = Layout(root: root)
        let config = DatabaseAdminConfiguration(files: files)
        for folder in [files.config, files.run, files.logs, config.sessions, config.temporary, config.documentRoot] {
            try directory(folder, privateAccess: true)
        }
        let settings = Settings(sharedRoot: root, brewPrefix: prefix, sitePort: 48600, healthPort: 48601)
        guard fs.isExecutableFile(atPath: settings.httpd.path) else { throw XCTSkip("Homebrew httpd is required") }
        try save(config.pool(), to: config.phpConfig)
        try save(config.apache(settings: settings, port: 48602), to: files.apache)
        let fpm = command(php, config.phpArguments + ["-y", config.phpConfig.path, "-t"])
        let httpd = command(settings.httpd, ["-t", "-f", files.apache.path])
        XCTAssertTrue(fpm.ok, fpm.text)
        XCTAssertTrue(httpd.ok, httpd.text)
    }

    func testInstanceCLIRejectsUnconfiguredOpen() throws {
        try fixture(markProduct: true) { stack, _, cli in
            let args = ["--home", stack.home.path, "db-admin"]
            XCTAssertEqual(command(cli, args + ["info", "--target", "redmine:issues"]).code, 0)
            XCTAssertNotEqual(command(cli, args + ["open", "--target", "redmine:issues"]).code, 0)
            XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
        }
    }

    func testWrongExecutableAndLegacyInstanceAreObservedWithoutCleanup() throws {
        try fixture { stack, settings, _ in
            let record = stack.layout.record("mariadb")
            try encode(ServiceRecord(process: identity(getpid()), dataDirectory: FolderIdentity(stack.layout.data)), to: record)
            let before = try Data(contentsOf: record)
            let sql = stack.home.appending(path: "unexpected-query")
            try executable(settings.client, "touch '\(sql.path)'; exit 1")
            let files = Layout(root: stack.layout.run.appending(path: "db-admin"))
            try directory(files.run, privateAccess: true)
            let legacy = files.run.appending(path: "instance.json")
            try writeRedminePrivate(Data(#"{"target":{"siteID":"wp"}}"#.utf8), to: legacy)
            XCTAssertEqual(try stack.databaseAdminStatus().permissions?.state, .unverified)
            XCTAssertThrowsError(try stack.openDatabaseAdmin())
            XCTAssertThrowsError(try stack.setDatabaseAdminPassword(password: randomSecret()))
            XCTAssertThrowsError(try stack.startDatabaseService(target: "stack"))
            XCTAssertThrowsError(try stack.stopDatabaseService(target: "stack"))
            XCTAssertEqual(try Data(contentsOf: record), before)
            XCTAssertFalse(entryIsMissing(legacy))
            XCTAssertTrue(entryIsMissing(sql))
            XCTAssertTrue(entryIsMissing(stack.databaseHoldFile))
        }
    }

    func testFailedStandaloneStartRollsBackIntentAndPreservesData() throws {
        try fixture { stack, settings, _ in
            let data = stack.layout.data
            try directory(data.appending(path: "mysql"), privateAccess: true)
            for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
                try save("fixture", to: data.appending(path: name))
            }
            try stack.registerVerifiedDatabase(Database(settings: settings, layout: stack.layout))
            let registration = try Data(contentsOf: stack.databaseRegistrationFile)
            // Force spawn's log open to fail before fork, after the durable intent was acquired.
            try directory(stack.layout.log("mariadb"), privateAccess: true)
            XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").state, .stopped)
            XCTAssertThrowsError(try stack.startDatabaseService(target: "stack"))
            XCTAssertTrue(entryIsMissing(stack.databaseHoldFile))
            XCTAssertTrue(entryIsMissing(stack.layout.record("mariadb")))
            XCTAssertEqual(try Data(contentsOf: stack.databaseRegistrationFile), registration)
            XCTAssertEqual(try String(contentsOf: data.appending(path: "ibdata1"), encoding: .utf8), "fixture")
        }
    }

    func testChangedProcessGenerationAndUnexpectedArgumentsCannotAuthorizeDB() throws {
        try fixture { stack, settings, _ in
            let current = try XCTUnwrap(identity(getpid()))
            let server = RedmineSoftware(settings: settings).mariaDBServer
            try directory(server.deletingLastPathComponent())
            try fs.createSymbolicLink(at: server, withDestinationURL: URL(fileURLWithPath: current.executable))
            let mark = stack.home.appending(path: "query-attempt")
            try executable(settings.client, "touch '\(mark.path)'; exit 1")
            let dir = try FolderIdentity(stack.layout.data)
            for process in [ProcessIdentity(pid: current.pid, start: current.start + 1, executable: current.executable), current] {
                let record = stack.layout.record("mariadb")
                try encode(ServiceRecord(process: process, dataDirectory: dir), to: record)
                let bytes = try Data(contentsOf: record)
                XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").state, .unverified)
                XCTAssertThrowsError(try stack.stopDatabaseService(target: "stack"))
                XCTAssertThrowsError(try stack.startDatabaseService(target: "stack"))
                XCTAssertThrowsError(try stack.setDatabaseAdminPassword(password: randomSecret()))
                XCTAssertEqual(try Data(contentsOf: record), bytes)
                XCTAssertTrue(entryIsMissing(mark))
                XCTAssertTrue(entryIsMissing(stack.databaseHoldFile))
            }
        }
    }

    func testStoppedDatabaseRequiresTrustedDirectoryAndNoMaintenance() throws {
        try fixture { stack, settings, _ in
            let status = try stack.databaseServiceStatus(target: "stack")
            XCTAssertEqual(status.state, .unverified)
            XCTAssertEqual(status.startBlock, coreText("dbAdmin.start-site-first"))
            XCTAssertThrowsError(try stack.startDatabaseService(target: "stack"))
            XCTAssertTrue(entryIsMissing(stack.layout.data.appending(path: "mysql")))
            try stack.registerVerifiedDatabase(Database(settings: settings, layout: stack.layout))
            try fs.moveItem(at: stack.layout.data, to: stack.home.appending(path: "old-data"))
            try directory(stack.layout.data, privateAccess: true)
            XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").reason, coreText("dbAdmin.identity"))
            try save("{}", to: stack.layout.record("dbsave"))
            XCTAssertEqual(try stack.databaseServiceStatus(target: "stack").reason, coreText("dbAdmin.maintenance"))
            XCTAssertThrowsError(try stack.openDatabaseAdmin())
            XCTAssertFalse(entryIsMissing(stack.layout.record("dbsave")))
        }
    }

    func testCanonicallyEquivalentPasswordsHaveTheSameHash() throws {
        let secret = randomSecret() + "é"
        let composed = try DatabaseAdminAccount.hash(secret)
        let decomposed = try DatabaseAdminAccount.hash(secret.decomposedStringWithCanonicalMapping)
        XCTAssertTrue(composed == decomposed, "Canonically equivalent passwords must authenticate identically")
    }

    func testPasswordAndAuthorityValidation() throws {
        let secret = randomSecret()
        let hash = try DatabaseAdminAccount.hash(secret)
        let reference = command(URL(fileURLWithPath: "/usr/bin/python3"), ["-c",
            "import hashlib,sys; h=hashlib.sha1; print('*'+h(h(sys.stdin.buffer.read()).digest()).hexdigest().upper())"
        ], input: secret, captureErrors: false)
        XCTAssertEqual(reference.code, 0)
        XCTAssertTrue(reference.text.trimmingCharacters(in: .newlines) == hash, "Independent digest disagrees (output bytes: \(reference.text.utf8.count))")
        for length in [8, 128] { XCTAssertNoThrow(try DatabaseAdminAccount.hash(String(secret.prefix(1)).padding(toLength: length, withPad: secret, startingAt: 0))) }
        for invalid in ["", String(secret.prefix(7)), secret + secret + secret, secret + "\n", secret + "\0"] {
            XCTAssertThrowsError(try DatabaseAdminAccount.hash(invalid))
        }
        let root = URL(fileURLWithPath: "/synthetic")
        let target = DatabaseAdminTarget(id: "stack", creationID: nil, sharedRoot: root,
                                         socket: root, schemas: ["a_b"], dataIdentity: nil)
        var commands: [String] = []
        XCTAssertThrowsError(try DatabaseAdminAccount.synchronize(target: target, hash: hash) {
            commands.append($0)
            return "GRANT USAGE ON *.*"
        })
        XCTAssertEqual(commands, ["SHOW GRANTS FOR CURRENT_USER;"])
        try DatabaseAdminAccount.synchronize(target: target, hash: hash) { sql in
            commands.append(sql)
            return "GRANT ALL PRIVILEGES ON *.* TO current_user WITH GRANT OPTION"
        }
        let batch = try XCTUnwrap(commands.last)
        XCTAssertFalse(batch.contains(secret))
        XCTAssertTrue(batch.contains("USING '\(hash)' ACCOUNT LOCK;"))
        XCTAssertTrue(batch.hasSuffix("ACCOUNT UNLOCK;"))
    }

    func testOpenReconcilesChangedGrantsAndKeepsMatchingAccount() throws {
        let root = URL(fileURLWithPath: "/synthetic")
        let target = DatabaseAdminTarget(id: "stack", creationID: nil, sharedRoot: root,
                                         socket: root, schemas: ["new_db"], dataIdentity: nil)
        let hash = try DatabaseAdminAccount.hash(randomSecret())
        let usage = "GRANT USAGE ON *.* TO \(DatabaseAdminAccount.principal) IDENTIFIED BY PASSWORD '\(hash)'"
        let grant = try XCTUnwrap(DatabaseAdminAccount.grants(target).first).dropLast()
        for (row, needsChange) in [("\(grant)", false), ("\(grant) WITH GRANT OPTION", true),
                                   (grant.replacingOccurrences(of: "new", with: "old"), true)] {
            var changes = 0
            try DatabaseAdminAccount.synchronize(target: target, hash: hash, settingPassword: false,
                                                 beforeChange: { changes += 1 }) { sql in
                if sql == "SHOW GRANTS FOR CURRENT_USER;" { return "GRANT ALL PRIVILEGES ON *.* TO bootstrap WITH GRANT OPTION" }
                if sql.hasPrefix("SHOW GRANTS") { return usage + "\n" + row }
                XCTAssertTrue(sql.contains(grant))
                XCTAssertFalse(sql.contains("old"))
                return ""
            }
            XCTAssertEqual(changes, needsChange ? 1 : 0)
        }
    }

    func testComposerConstraintsAndInitialChoice() throws {
        let requirements = try XCTUnwrap(DatabaseAdminRequirements(["php": "^7.2.5 || ^8.0", "ext-mysqli": "*"]))
        XCTAssertFalse(requirements.versionMatches("7.2.4"))
        for version in ["7.2.5", "8.0.0", "8.3.37", "8.5.13", "8.6.0"] {
            XCTAssertTrue(requirements.versionMatches(version), version)
        }
        XCTAssertFalse(requirements.versionMatches("9.0.0"))
        let bounded = try XCTUnwrap(DatabaseAdminRequirements(["php": ">=8.2 <8.6"]))
        XCTAssertFalse(bounded.versionMatches("8.6.0"))
        XCTAssertNil(DatabaseAdminRequirements(["php": "unrecognized"]))
        XCTAssertNil(DatabaseAdminRequirements(["php": "^8.0", "ext-mysqli": "unrecognized"]))
        XCTAssertNil(DatabaseAdminRequirements(["ext-mysqli": "*"]))
        func php(_ series: String, _ compatibility: DatabaseAdminCompatibility = .untested) -> DatabaseAdminPHP {
            DatabaseAdminPHP(series: series, version: series + ".0", fpm: URL(fileURLWithPath: "/mock/php-fpm"),
                             compatibility: compatibility, reasons: [], lastResult: nil, lastError: nil)
        }
        XCTAssertEqual(defaultDatabaseAdminPHP(saved: nil, options: [php("8.3"), php("8.5"), php("8.6")]), "8.5")
        XCTAssertEqual(defaultDatabaseAdminPHP(saved: nil, options: [php("8.3"), php("8.5", .incompatible), php("8.6")]), "8.6")
        XCTAssertNil(defaultDatabaseAdminPHP(saved: nil, options: [php("8.5", .incompatible)]))
        XCTAssertEqual(defaultDatabaseAdminPHP(saved: "8.5", options: [php("8.3"), php("8.6")]), "8.5")
    }

    func testPreflightAndIndependentPHPSelection() throws {
        try fixture(markProduct: true) { stack, settings, cli in
            let package = DatabaseAdminDistribution(prefix: settings.brewPrefix).source
            XCTAssertEqual(try stack.databaseAdminTargets().map(\.id), ["stack"])
            XCTAssertFalse(try stack.databaseAdminStatus().phpMyAdminInstalled)
            try directory(package)
            try save("<?php", to: package.appending(path: "index.php"))
            try save("", to: package.appending(path: "RELEASE-DATE-5.2.3"))
            XCTAssertTrue(try stack.databaseAdminStatus().phpMyAdminInstalled)
            let manifest = package.appending(path: "composer.json")
            try save(#"{"require":{"php":"^8.0","ext-mysqli":"*"}}"#, to: manifest)

            XCTAssertTrue(try stack.databaseAdminStatus().phpOptions.isEmpty)
            try fakePHP("8.3", modules: ["mysqli"], settings)
            try fakePHP("8.5", modules: ["mysqli"], settings)
            try fakePHP("8.6", modules: ["hash"], settings)
            let status = try stack.databaseAdminStatus()
            XCTAssertEqual(status.selectedPHP, "8.5")
            XCTAssertEqual(status.connection.target.id, "stack")
            XCTAssertFalse(status.connection.configured)
            XCTAssertEqual(status.connection.username, DatabaseAdminAccount.username)
            XCTAssertEqual(status.phpMyAdminVersion, "5.2.3")
            XCTAssertEqual(status.phpOptions.map(\.compatibility), [.untested, .untested, .incompatible])
            XCTAssertTrue(try XCTUnwrap(status.phpOptions.last?.reasons.first).contains("mysqli"))
            XCTAssertEqual(status.permissions?.reason, coreText("dbAdmin.start-site-first"))
            XCTAssertThrowsError(try stack.openDatabaseAdmin())
            XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))
            let incomplete = try stack.databaseAdminStatus(target: "redmine:issues")
            XCTAssertEqual(incomplete.permissions?.state, .unverified)
            XCTAssertNotNil(incomplete.permissions?.connectionBlock)
            XCTAssertThrowsError(try stack.databaseAdminStatus(target: "html"))

            let registryBefore = try Data(contentsOf: settings.sites)
            try stack.setDatabaseAdminPHP(series: "8.6")
            XCTAssertEqual(try stack.databaseAdminStatus().phpOptions.last?.compatibility, .incompatible)
            try stack.setDatabaseAdminPHP(series: "8.5")
            try fs.removeItem(at: settings.formula("php@8.5"))
            let reloaded = LocalStack(home: stack.home)
            XCTAssertEqual(try reloaded.databaseAdminStatus().selectedPHP, "8.5")
            XCTAssertFalse(try reloaded.databaseAdminStatus().phpOptions.contains { $0.series == "8.5" })
            XCTAssertEqual(try Data(contentsOf: settings.sites), registryBefore)
            XCTAssertTrue(entryIsMissing(stack.layout.run.appending(path: "db-admin")))

            let prefix = ["--home", stack.home.path, "db-admin"]
            let result = command(cli, prefix + ["status", "--target", "redmine:issues", "--json"])
            XCTAssertEqual(result.code, 0, result.text)
            XCTAssertEqual(try JSONDecoder().decode(DatabaseAdminStatus.self, from: Data(result.text.utf8)).permissions?.state, .unverified)
            for words in [[], ["open", "--site", "wp"], ["stop", "--site", "wp"], ["php", "--series"], ["password", "--site", "wp", "--show-password"]] {
                XCTAssertEqual(command(cli, prefix + words).code, 2)
            }
            XCTAssertEqual(command(cli, prefix + ["stop"]).code, 0)
            XCTAssertEqual(command(cli, ["--home", stack.home.path, "redmine", "logs", "--site", "issues", "--service", "php-fpm"]).code, 2)
        }
    }

    func testSiteStatusWhileDatabaseAdminStatusProbesPHP() throws {
        try fixture(markProduct: true) { stack, settings, cli in
            let package = DatabaseAdminDistribution(prefix: settings.brewPrefix).source
            try directory(package)
            try save("<?php", to: package.appending(path: "index.php"))
            try save("", to: package.appending(path: "RELEASE-DATE-5.2.3"))
            try save(#"{"require":{"php":"^8.0","ext-mysqli":"*"}}"#, to: package.appending(path: "composer.json"))
            try fakePHP("8.3", modules: ["mysqli"], settings)
            let fpm = settings.formula("php@8.3").appending(path: "sbin/php-fpm")
            let marker = settings.brewPrefix.appending(path: "probe-started")
            try executable(fpm, """
                for option; do
                  case "$option" in
                    -v) echo 'PHP 8.3.0 (fpm-fcgi)'; exit 0 ;;
                    -m) touch '\(marker.path)'; sleep 2; printf '%s\\n' '[PHP Modules]' mysqli '[Zend Modules]'; exit 0 ;;
                  esac
                done
                exit 1
                """)
            let open = Process()
            open.executableURL = cli
            open.arguments = ["--home", stack.home.path, "db-admin", "status", "--target", "redmine:issues"]
            open.standardError = FileHandle.nullDevice
            try open.run()
            defer { open.waitUntilExit() }
            XCTAssertTrue(eventually(seconds: 5) { !entryIsMissing(marker) })
            XCTAssertTrue(open.isRunning)
            let clock = ContinuousClock()
            let start = clock.now
            let runtime = command(cli, ["--home", stack.home.path, "status", "--json"])
            let runtimeElapsed = start.duration(to: clock.now)
            let dashboardStart = clock.now
            let dashboard = try LocalStack(home: stack.home, redmineOnly: true).dashboard()
            let dashboardElapsed = dashboardStart.duration(to: clock.now)
            print("Concurrent DB admin status: runtime status \(runtimeElapsed), dashboard \(dashboardElapsed)")
            XCTAssertEqual(runtime.code, 0, runtime.text)
            XCTAssertNotNil(dashboard)
            XCTAssertTrue(open.isRunning, "Dashboard read waited for the DB administration probe")
        }
    }

    func testPHPProbeCacheReusesAndInvalidatesAnExecutable() throws {
        try fixture { _, settings, _ in
            let fpm = settings.formula("php@8.3").appending(path: "sbin/php-fpm")
            let marker = settings.brewPrefix.appending(path: "probe-count")
            let probes = DatabaseAdminRuntime()
            try executable(fpm, "echo probe >> '\(marker.path)'; echo original")
            XCTAssertEqual(probes.run(fpm, ["-m"]).text, "original\n")
            XCTAssertEqual(probes.run(fpm, ["-m"]).text, "original\n")
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "probe\n")
            try executable(fpm, "echo probe >> '\(marker.path)'; echo replaced-executable")
            XCTAssertEqual(probes.run(fpm, ["-m"]).text, "replaced-executable\n")
            XCTAssertEqual(try String(contentsOf: marker, encoding: .utf8), "probe\nprobe\n")
        }
    }

    func testDBAdminCleanupFailureDoesNotBlockQuitOrEnvironmentSwitch() throws {
        try fixture { stack, _, _ in
            let invalidRecordRoot = stack.layout.run.appending(path: "db-admin")
            try save("corrupt runtime directory", to: invalidRecordRoot)
            XCTAssertThrowsError(try stack.stopDatabaseAdmin())
            let copy = stack
            copy.stopDatabaseAdminBestEffort()
            XCTAssertThrowsError(try stack.databaseAdminRuntime.launch { XCTFail("Launched an admin process after termination") })

            var phases: [LocalStack.ShutdownProgress] = []
            XCTAssertNoThrow(try stack.shutDown(saveChanges: false) { phases.append($0) })
            XCTAssertEqual(phases.count, 1)
            guard case .stopping = phases.first else { return XCTFail("Expected service shutdown") }
            XCTAssertEqual(try stack.withServicesStoppedForEnvironmentSwitch(checkProcess: { _ in .stopped }) {
                "switched"
            }, "switched")
            XCTAssertTrue(fs.fileExists(atPath: invalidRecordRoot.path), "Keep evidence of failed cleanup")
        }
    }

    func testRedmineSoftwareNeedsNoPhpMyAdminOrPHPFPM() throws {
        try fixture { stack, settings, _ in
            XCTAssertEqual(try stack.redmineDependencies().missingFormulas, ["ruby"])
            try executable(settings.formula("ruby").appending(path: "bin/ruby"),
                           #"if [ "${1-}" = "-v" ]; then echo "ruby 4.0.4"; else echo "Bundler version 4.0.0"; fi"#)
            try executable(settings.httpd, "exit 0")
            try executable(settings.maria.appending(path: "bin/mariadbd"), #"echo "11.8.6-MariaDB""#)
            let proxy = settings.formula("httpd").appending(path: "lib/httpd/modules/mod_proxy_http.so")
            try directory(proxy.deletingLastPathComponent())
            try save("", to: proxy)
            XCTAssertTrue(try stack.redmineDependencies().reasons.isEmpty)
        }
    }

    private func fakePHP(_ series: String, modules: [String], _ settings: Settings) throws {
        let base = settings.formula("php@\(series)")
        try executable(base.appending(path: "bin/php"), "printf '%s' '\(series).0'")
        let listing = (["[PHP Modules]"] + modules + ["[Zend Modules]"]).joined(separator: "\n")
        try executable(base.appending(path: "sbin/php-fpm"), """
            for option; do
              case "$option" in
                -v) echo 'PHP \(series).0 (fpm-fcgi)'; exit 0 ;;
                -m) printf '%s\\n' '\(listing)'; exit 0 ;;
              esac
            done
            exit 1
            """)
    }

    private func executable(_ file: URL, _ body: String) throws {
        try directory(file.deletingLastPathComponent())
        try save("#!/bin/sh\n" + body + "\n", to: file)
        try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
    }

    func testSaveCandidatesRequireMatchingOwnerAndPreserveUnresolvedGrants() throws {
        try fixture { stack, _, _ in
            let site = Site(id: "wp", name: "WP", path: "wp", kind: .wordpress, database: "lw_wp", php: "8.3", creationId: UUID())
            let owner = site.id + ":" + (try XCTUnwrap(site.creationId)).uuidString
            let grants = ["lw_wp": owner, "lw_removed": "removed:" + UUID().uuidString]
            try writeRedminePrivate(JSONEncoder().encode(grants), to: stack.databaseGrantScopeFile)
            XCTAssertTrue(try stack.hasManagedSaveCandidate(site))
            XCTAssertThrowsError(try stack.trackWritableDatabases(["lw_wp": "new:" + UUID().uuidString]))
            XCTAssertEqual(try stack.acknowledgeDatabaseSaves([site]), ["lw_removed": grants["lw_removed"]!])
            XCTAssertFalse(try stack.hasManagedSaveCandidate(site))
            try writeRedminePrivate(Data("{".utf8), to: stack.databaseSaveFile)
            XCTAssertThrowsError(try stack.databaseSaveRegistrations())
        }
    }

    func testExistingDataInUseRejectsSpawnAtEveryEntry() throws {
        try fixture { stack, settings, _ in
            let files = stack.layout
            try directory(files.data.appending(path: "mysql"))
            for name in ["ibdata1", "aria_log_control", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
                try save("fixture", to: files.data.appending(path: name))
            }
            let database = Database(settings: settings, layout: files)
            try stack.registerVerifiedDatabase(database)
            let holder = try FileHandle(forReadingFrom: files.data.appending(path: "ibdata1"))
            defer { try? holder.close() }
            for purpose in [LocalStack.DatabaseStartPurpose.allowInstallation, .saveExisting] {
                var started: [String] = []
                XCTAssertThrowsError(try stack.startDatabase(database, started: &started, purpose: purpose))
                XCTAssertTrue(started.isEmpty)
            }
            XCTAssertThrowsError(try stack.withStoppedDatabase(settings) { _ in XCTFail("opened occupied database") })
            XCTAssertThrowsError(try stack.startDatabaseService(target: "stack"))
            for name in ["mariadb", stack.snapshotDatabaseService] {
                XCTAssertTrue(entryIsMissing(files.record(name)))
                XCTAssertTrue(entryIsMissing(files.log(name)))
            }
        }
    }

    func testSaveOnlyStartRefusesEmptyDatabaseAndReservationSurvivesReplacement() throws {
        try fixture { stack, settings, _ in
            let data = stack.layout.data
            let original = try FolderIdentity(data)
            var started: [String] = []
            XCTAssertThrowsError(try stack.startDatabase(Database(settings: settings, layout: stack.layout), started: &started, purpose: .saveExisting))
            XCTAssertTrue(started.isEmpty)
            XCTAssertEqual(try FolderIdentity(data), original)
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: data.path).isEmpty)
            try stack.withDatabaseStartReservation(data) {
                try FileManager.default.moveItem(at: data, to: stack.layout.root.appending(path: "original"))
                try directory(data, privateAccess: true)
                XCTAssertThrowsError(try stack.withDatabaseStartReservation(data) { XCTFail("duplicate reservation") })
            }
            XCTAssertNoThrow(try stack.withDatabaseStartReservation(data) {})
        }
    }

    func testWebPinDirectoryCollisionKeepsExistingEntryAndBoundsRetries() throws {
        try fixture { stack, _, _ in
            let socket = stack.layout.socket("mariadb")
            let existing = try reserveWebPinDirectory(beside: socket) { "p1234" }
            let original = try FolderIdentity(existing)
            var attempts = 0
            let other = try reserveWebPinDirectory(beside: socket) { attempts += 1; return attempts == 1 ? "p1234" : "p5678" }
            XCTAssertNotEqual(other, existing)
            attempts = 0
            XCTAssertThrowsError(try reserveWebPinDirectory(beside: socket) { attempts += 1; return "p1234" })
            XCTAssertEqual(attempts, 8)
            XCTAssertEqual(try FolderIdentity(existing), original)
        }
    }

    func testContradictoryPoolEvidenceBlocksMaintenanceAndStop() throws {
        try fixture { stack, _, _ in
            let native = stack.layout.pid("php-fpm-8.3")
            try save("99999", to: native)
            XCTAssertThrowsError(try stack.requireDatabaseAdminReleased())
            XCTAssertThrowsError(try stack.stop())
            XCTAssertFalse(entryIsMissing(native))
        }
    }

    func testDeadAdminStartRequiresExactIntentAndPreservesRecoveryEvidence() throws {
        try fixture { stack, settings, _ in
            let worker = Process()
            worker.executableURL = URL(fileURLWithPath: "/bin/sleep")
            worker.arguments = ["15"]
            try worker.run()
            let child = try XCTUnwrap(identity(worker.processIdentifier))
            worker.terminate()
            worker.waitUntilExit()
            let registration = try DatabaseDirectoryRegistration(layout: stack.layout, settings: settings)
            try writeRedminePrivate(JSONEncoder().encode(registration), to: stack.databaseRegistrationFile)
            let hold = DatabaseAdminHold(directory: registration, process: child)
            try writeRedminePrivate(JSONEncoder().encode(hold), to: stack.databaseHoldFile)
            let file = stack.layout.record("mariadb")
            var record = ServiceRecord(process: child, transition: .starting, dataDirectory: registration.data,
                                       databaseAdminIntent: UUID(), launchRoot: registration.local)
            try encode(record, to: file)
            try stack.recoverStoppedAdminStart()
            XCTAssertFalse(entryIsMissing(file))
            record.databaseAdminIntent = hold.intent
            try encode(record, to: file)
            let evidence = Data("unfinished".utf8)
            try writeRedminePrivate(evidence, to: stack.restoreFile)
            try stack.recoverStoppedAdminStart()
            XCTAssertTrue(entryIsMissing(file))
            XCTAssertTrue(entryIsMissing(stack.databaseHoldFile))
            XCTAssertEqual(try Data(contentsOf: stack.restoreFile), evidence)
        }
    }

    func testCopiedRootRefusesAllServiceRecordsAndPreservesOriginal() throws {
        try fixture { stack, settings, _ in
            let source = stack.layout
            let copy = LocalStack(home: source.root.deletingLastPathComponent().appending(path: "copied"))
            let services = ["apache", "php-fpm-8.3", "mariadb", "dbsave"]
            let root = try FolderIdentity(source.root)
            for name in services {
                try encode(ServiceRecord(transition: .failed, launchRoot: root), to: source.record(name))
            }
            try FileManager.default.copyItem(at: source.root, to: copy.home)
            for name in services {
                let bytes = try Data(contentsOf: source.record(name))
                XCTAssertThrowsError(try copy.stop(name))
                XCTAssertEqual(try Data(contentsOf: copy.layout.record(name)), bytes)
                XCTAssertEqual(try Data(contentsOf: source.record(name)), bytes)
            }
            XCTAssertThrowsError(try copy.shutDown(saveChanges: false))
            XCTAssertEqual(try copy.settings().sharedRoot, settings.sharedRoot)
        }
    }

    private func fixture(markProduct: Bool = false, _ body: (LocalStack, Settings, URL) throws -> Void) throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        if markProduct {
            try ProductRoot.initialize(stack.home)
            try ProductRoot.initialize(root.appending(path: "shared"))
        }
        for folder in [stack.layout.root, stack.layout.config, stack.layout.run, stack.layout.logs,
                       stack.layout.data, stack.layout.state, stack.layout.staging, stack.layout.backups] {
            try directory(folder, privateAccess: true)
        }
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 48600, healthPort: 48601)
        for site in ["wp", "html"] { try directory(settings.htdocs.appending(path: site)) }
        try encode(settings, to: stack.layout.settings)
        try encode([
            Site(id: "wp", name: "Synthetic WordPress", path: "wp", kind: .wordpress, database: "lw_wp", php: "8.3"),
            Site(id: "issues", name: "Synthetic Redmine", path: "issues", kind: .redmine, database: "lw_issues",
                 creationId: UUID(), redmine: RedmineRegistration()),
            Site(id: "html", name: "Synthetic HTML", path: "html", kind: .staticSite, database: nil),
        ], to: settings.sites)
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appending(path: "localredmine")
        try body(stack, settings, cli)
    }
}
