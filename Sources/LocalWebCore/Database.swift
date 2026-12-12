import Foundation
import Darwin

public struct MariaDBRestartRequired: MessageError, Sendable {
    private static let restartMessage = StoredMessage("database.restart-mariadb-because-its-startup-data-directory")
    static var reason: String { restartMessage.display }
    let message: StoredMessage
    public var errorDescription: String? { message.display }

    init(_ message: StoredMessage = Self.restartMessage) { self.message = message }
    init(_ text: String) { self.init(.text(text)) }
}

struct MariaDBUnresponsive: MessageError {
    let message: StoredMessage
}

func databaseResponse<T>(until deadline: TimeInterval?, timeout: TimeInterval, sameProcess: () -> Bool,
                         probe: (TimeInterval) throws -> T) throws -> T {
    guard let deadline else { return try probe(timeout) }
    var remaining = deadline - ProcessInfo.processInfo.systemUptime
    // An uneventful inventory may itself take longer than the retry window. Each
    // existing check still gets its first attempt, but no retry outside the window.
    while true {
        guard sameProcess() else { throw CreationMismatch() }
        do { return try probe(remaining > 0 ? min(timeout, remaining) : timeout) }
        catch let unavailable as MariaDBUnresponsive {
            remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw unavailable }
            Thread.sleep(forTimeInterval: min(remaining, 0.075))
            remaining = deadline - ProcessInfo.processInfo.systemUptime
            guard remaining > 0 else { throw unavailable }
        }
    }
}

struct Database {
    let settings: Settings
    let layout: Layout
    enum Target {
        case normal
        case staging(RestoreTransaction)
        case recovery(RestoreTransaction)
    }

    var service = "mariadb"
    var target: Target = .normal
    var pinnedSocket: URL?
    var responseRetryDeadline: TimeInterval?

    var dataDirectory: URL {
        if case .staging(let tx) = target { return layout.backups.appending(path: tx.candidate) }
        return layout.data
    }

    var environment: [String: String] {
        var env = commandEnvironment
        env["HOME"] = layout.root.path
        env["TMPDIR"] = layout.run.path
        return env
    }

    // All local MariaDB clients and server starts pass here. Only this identity probe
    // may connect before verification, including bootstrap before lw_admin exists.
    @discardableResult
    func verifiedDatadir(allowStopped: Bool = false, inspectingRecoveryCopy: Bool = false,
                         starting processToVerify: ProcessIdentity? = nil, probeTimeout: Double = 2) throws -> URL? {
        let stack = LocalStack(home: layout.root)
        do {
            var allowed = [dataDirectory]
            switch target {
            case .normal:
                let records = try stack.restoreFiles()
                guard records.problems.isEmpty else { throw LocalWebError(.joined(records.problemMessages, separator: "\n")) }
                for (_, tx) in records.entries {
                    _ = try stack.restoreWasSwapped(tx, allowDiscardedCopy: tx.allowsDiscardedCopy)
                }
            case .staging(let tx):
                guard try !stack.restoreWasSwapped(tx) else { throw CreationMismatch() }
            case .recovery(let tx):
                let swapped = try stack.restoreWasSwapped(tx, allowDiscardedCopy: true)
                let copy = layout.backups.appending(path: tx.candidate)
                if inspectingRecoveryCopy, !swapped, !entryIsMissing(copy) { allowed.append(copy) }
            }
            let identities = try allowed.map(FolderIdentity.init)
            let record = readRecord(service, layout)
            if let processToVerify, record?.process != processToVerify {
                throw LocalWebError(StoredMessage("database.running-mariadb-data-directory-does-not-match"))
            }
            guard let process = owned(record) else {
                if let processToVerify {
                    // spawn records the forked child before it execs mariadbd.
                    guard let live = identity(processToVerify.pid), live.start == processToVerify.start,
                          live == processToVerify || live.executable == identity(getpid())?.executable else {
                        throw LocalWebError(StoredMessage("database.running-mariadb-data-directory-does-not-match"))
                    }
                    throw MariaDBUnresponsive(message: StoredMessage("database.mariadb-not-responding", layout.log(service).path))
                }
                let socket = layout.socket(service)
                if !entryIsMissing(socket) { try Endpoint.unix(socket.path).checkUnused(removeStaleSocket: false) }
                guard allowStopped else { throw MariaDBUnresponsive(message: StoredMessage("database.mariadb-stopped")) }
                return nil
            }
            guard let startupDirectory = record?.dataDirectory else {
                throw MariaDBRestartRequired()
            }
            let probe = try databaseResponse(until: responseRetryDeadline, timeout: probeTimeout, sameProcess: {
                owned(readRecord(service, layout)) == process
            }) { timeout in
                let result = command(settings.client, clientArguments(user: NSUserName()) +
                    ["--connect-timeout=1", "--batch", "--raw", "--skip-column-names"], input: "SELECT @@datadir;",
                    environment: environment, timeout: timeout)
                // Only transport failures can be transient. An unexpected reply is final.
                if !result.ok, result.timedOut || matches(result.text, #"(?m)^ERROR (2002|2003|2006|2013|2055) \("#) {
                    throw MariaDBUnresponsive(message: StoredMessage("database.mariadb-not-responding", layout.log(service).path))
                }
                return result
            }
            let path = probe.text.trimmingCharacters(in: .newlines)
            guard probe.ok, path.hasPrefix("/") else { throw LocalWebError(StoredMessage("database.cannot-identify-running-mariadb-data-directory")) }
            let running = canonical(URL(fileURLWithPath: path))
            guard let index = allowed.firstIndex(where: { canonical($0).path == running.path }),
                  try FolderIdentity(running) == identities[index],
                  startupDirectory == identities[index],
                  owned(readRecord(service, layout)) == process else {
                throw LocalWebError(StoredMessage("database.running-mariadb-data-directory-does-not-match"))
            }
            return running
        } catch let unavailable as MariaDBUnresponsive {
            throw unavailable
        } catch let restart as MariaDBRestartRequired {
            throw restart
        } catch {
            throw LocalWebError(.joined([
                .localized("database.check-interrupted-restores-site-interrupted-restores", [StoredMessage(error)]),
                StoredMessage("database.run-site-resume-restore-id-id-resume"),
            ], separator: ""))
        }
    }

    var optionsDirectory: URL { pinnedSocket?.deletingLastPathComponent() ?? layout.run }

    func requirePrivateOptionsDirectory() throws {
        var info = stat()
        let parent = optionsDirectory
        guard lstat(parent.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
              info.st_mode & 0o7777 == 0o700 else {
            throw LocalWebError(StoredMessage("database.options-private", parent.path))
        }
    }

    func cleanOldConnectionOptions(now: Date = Date()) throws {
        try requirePrivateOptionsDirectory()
        let parent = optionsDirectory
        let prefix = ".connection-options-"
        // Database client operations time out within minutes. Use a full
        // day of grace and the inode's creation time, independently of its mtime.
        for name in try fs.contentsOfDirectory(atPath: parent.path)
            where name.hasPrefix(prefix) && name.hasSuffix(".cnf") {
            let token = String(name.dropFirst(prefix.count).dropLast(4))
            guard UUID(uuidString: token)?.uuidString == token.uppercased(), token.utf8.count == 36 else { continue }
            let file = parent.appending(path: name)
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  info.st_nlink == 1, info.st_birthtimespec.tv_sec > 0,
                  Double(info.st_birthtimespec.tv_sec) < now.timeIntervalSince1970 - 86_400 else { continue }
            if unlink(file.path) != 0 && errno != ENOENT { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
    }

    private func checkedClient(_ executable: URL, _ arguments: [String], input: String = "",
                               environment: [String: String], timeout: Double, password: String? = nil,
                               inputFile: URL? = nil, outputFile: URL? = nil) throws -> CommandResult {
        var arguments = arguments
        let parent = optionsDirectory
        let defaults = parent.appending(path: ".connection-options-" + UUID().uuidString + ".cnf")
        if let password {
            try requirePrivateOptionsDirectory()
            guard matches(password, #"^[0-9a-f]{64}\z"#), arguments.first == "--no-defaults" else { throw CreationMismatch() }
            try writeRedminePrivate(Data("[client]\npassword=\(password)\n".utf8), to: defaults)
            arguments[0] = "--defaults-file=\(defaults.path)"
        }
        defer { if password != nil { try? removeIfPresent(defaults) } }
        try verifiedDatadir()
        return command(executable, arguments, input: input, environment: environment, timeout: timeout,
                       inputFile: inputFile, outputFile: outputFile)
    }

    private func connect(as name: String, password: String? = nil, sql: String, timeout: Double = 0.9,
                         raw: Bool = false, socket: URL? = nil) throws -> CommandResult {
        return try checkedClient(settings.client, clientArguments(user: name, socket: socket) +
            ["--connect-timeout=1", "--batch", "--skip-column-names"] + (raw ? ["--raw"] : []),
            input: sql, environment: environment, timeout: timeout, password: password)
    }

    func databaseAdminQuery(_ sql: String, socket: URL? = nil) throws -> CommandResult {
        try connect(as: NSUserName(), sql: sql, timeout: 10, raw: true, socket: socket)
    }

    func initialize() throws {
        let system = layout.data.appending(path: "mysql")
        if fs.fileExists(atPath: system.path) { return }
        guard try fs.contentsOfDirectory(atPath: layout.data.path).isEmpty else {
            throw LocalWebError(StoredMessage("database.mariadb-data-directory-contains-unrecognized-files"))
        }
        let stage = layout.root.appending(path: "mariadb-init-\(UUID().uuidString)")
        try directory(stage, privateAccess: true)
        defer { try? removeIfPresent(stage) }
        let install = settings.maria.appending(path: "bin/mariadb-install-db")
        let result = command(install, ["--no-defaults", "--basedir=\(settings.maria.path)",
                                       "--datadir=\(stage.path)", "--auth-root-authentication-method=socket",
                                       "--auth-root-socket-user=\(NSUserName())",
                                       "--skip-test-db", "--skip-name-resolve"],
                             environment: environment, timeout: 45)
        guard result.ok, fs.fileExists(atPath: stage.appending(path: "mysql").path) else {
            // The installer may include transient credentials in its output.
            throw LocalWebError(StoredMessage("database.cannot-initialize-app-s-mariadb-data-directory", String(describing: result.code)))
        }
        try fs.removeItem(at: layout.data)
        try fs.moveItem(at: stage, to: layout.data)
    }

    func prepare(_ sites: [Site]) throws {
        try verifiedDatadir()
        let accounts: Accounts
        if fs.fileExists(atPath: layout.account.path) {
            accounts = try decode(Accounts.self, from: layout.account)
            guard ([accounts.admin, accounts.monitor] + accounts.sites.values).allSatisfy({
                matches($0, #"^[0-9a-f]{64}\z"#)
            }) else { throw LocalWebError(StoredMessage("database.database-credentials-file-has-an-invalid-format")) }
        } else {
            accounts = Accounts(admin: randomSecret(), monitor: randomSecret(), sites: [:])
        }
        var updated = accounts
        let withDB = sites.filter { $0.database != nil }
        for site in withDB where updated.sites[site.id] == nil {
            updated.sites[site.id] = randomSecret()
        }
        try encode(updated, to: layout.account)
        try privateMode(layout.account)
        let bootstrap = NSUserName()
        let sql = """
            CREATE USER IF NOT EXISTS 'lw_admin'@'localhost' IDENTIFIED BY '\(updated.admin)';
            ALTER USER 'lw_admin'@'localhost' IDENTIFIED BY '\(updated.admin)';
            GRANT ALL PRIVILEGES ON *.* TO 'lw_admin'@'localhost';
            CREATE USER IF NOT EXISTS 'lw_monitor'@'localhost' IDENTIFIED BY '\(updated.monitor)';
            ALTER USER 'lw_monitor'@'localhost' IDENTIFIED BY '\(updated.monitor)';
            """
        guard try connect(as: bootstrap, sql: sql, timeout: 3).ok else {
            throw LocalWebError(StoredMessage("database.cannot-prepare-mariadb-administration-monitoring-accounts"))
        }
        for site in withDB {
            guard let schema = site.database, let password = updated.sites[site.id] else { continue }
            // Database-level grants treat unescaped underscores as wildcards.
            let grantName = schema.replacingOccurrences(of: "_", with: "\\_")
            let sql = """
                CREATE DATABASE IF NOT EXISTS `\(schema)`;
                CREATE USER IF NOT EXISTS '\(schema)'@'localhost' IDENTIFIED BY '\(password)';
                ALTER USER '\(schema)'@'localhost' IDENTIFIED BY '\(password)';
                GRANT ALL PRIVILEGES ON `\(grantName)`.* TO '\(schema)'@'localhost';
                """
            guard try connect(as: bootstrap, sql: sql, timeout: 3).ok else {
                throw LocalWebError(StoredMessage("database.cannot-prepare-database-site", String(describing: site.id)))
            }
            let destination = siteConfig(site.id, layout: layout)
            try save("""
                <?php
                return [
                    'socket' => '\(phpString(layout.socket(service).path))',
                    'database' => '\(schema)',
                    'user' => '\(schema)',
                    'password' => '\(password)',
                ];
                """, to: destination)
            try privateMode(destination)
        }
    }

    func ping() -> Bool { (try? checkedPing()) == true }

    func checkedPing() throws -> Bool {
        try requirePrivateOptionsDirectory()
        guard let accounts = try? decode(Accounts.self, from: layout.account) else { return false }
        guard let result = try? connect(as: "lw_monitor", password: accounts.monitor, sql: "SELECT 1;") else { return false }
        return result.ok && result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "1"
    }

    func serverValue(_ sql: String) throws -> String {
        let accounts = try decode(Accounts.self, from: layout.account)
        let result = try connect(as: "lw_admin", password: accounts.admin, sql: sql + ";", timeout: 10)
        guard result.ok else { throw LocalWebError(StoredMessage("database.cannot-retrieve-mariadb-information")) }
        return result.text.trimmingCharacters(in: .newlines)
    }

    func contains(_ site: Site) throws -> Bool {
        guard let schema = site.database else { return false }
        return try serverValue("SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)'") == "1"
    }

    // Use the server's catalog as the independent inventory: a site-account dump can omit
    // an object it could not see. Hex encoding keeps arbitrary identifier characters in one row.
    private func foreignDefinitions(_ schema: String) throws -> [String] {
        guard validDatabase(schema) else { throw CreationMismatch() }
        let sets = [
            ("'VIEW'", "TABLE_NAME", "VIEW_DEFINITION", "VIEWS", "TABLE_SCHEMA"),
            ("'TRIGGER'", "TRIGGER_NAME", "ACTION_STATEMENT", "TRIGGERS", "TRIGGER_SCHEMA"),
            ("ROUTINE_TYPE", "ROUTINE_NAME", "ROUTINE_DEFINITION", "ROUTINES", "ROUTINE_SCHEMA"),
            ("'EVENT'", "EVENT_NAME", "EVENT_DEFINITION", "EVENTS", "EVENT_SCHEMA"),
        ]
        let query = sets.map { kind, name, definition, table, owner in
            "SELECT \(kind), HEX(\(name)), HEX(DEFINER), IFNULL(SHA2(\(definition),256),'missing') " +
            "FROM information_schema.\(table) WHERE \(owner)='\(schema)' AND BINARY DEFINER <> '\(schema)@localhost'"
        }.joined(separator: " UNION ALL ")
        return try serverValue(query).split(separator: "\n").map(String.init).sorted()
    }

    func dumpForSave(_ site: Site, to sql: URL, live: Bool, fullBackup: Bool = false) throws {
        try cleanOldConnectionOptions()
        guard let schema = site.database else { throw CreationMismatch() }
        let inventory = try foreignDefinitions(schema)
        func describe(_ rows: [String]) -> String {
            rows.map { row in
                let fields = row.components(separatedBy: "\t")
                guard fields.count == 4 else { return schema }
                let hex = Array(fields[1].utf8)
                let bytes = stride(from: 0, to: hex.count, by: 2).compactMap {
                    UInt8(String(decoding: hex[$0..<min($0 + 2, hex.count)], as: UTF8.self), radix: 16)
                }
                return fields[0] + " " + String(decoding: bytes, as: UTF8.self)
            }.joined(separator: ", ")
        }
        do {
            try dump(site, to: sql, live: live)
            let after = try foreignDefinitions(schema)
            guard after == inventory else {
                throw LocalWebError(StoredMessage("database.definitions-changed", describe(after)))
            }
            guard !inventory.isEmpty else { return }
            guard !inventory.contains(where: { $0.hasSuffix("\tmissing") }) else { throw CreationMismatch() }
            try verifyRestoreCandidate(site, sql: sql, inventory: inventory, recordReservation: fullBackup)
        } catch where !inventory.isEmpty {
            throw LocalWebError(.localized("database.foreign-definer", [.text(describe(inventory)), StoredMessage(error), .text(schema)]))
        }
    }

    func verifyRestoreCandidate(_ site: Site, sql: URL, inventory: [String]? = nil, expected: BackupDatabase? = nil, recordReservation: Bool = false,
                                inspect: (Database) throws -> Void = { _ in }) throws {
        guard let schema = site.database else { throw CreationMismatch() }
        // Prefer this stack's private staging area. Long home paths need the
        // system's short per-user temporary path to fit a Unix socket address.
        var parent = fs.temporaryDirectory
        if expected != nil || recordReservation {
            try requireRedminePrivate(layout.staging, mode: 0o700, type: S_IFDIR)
            let socket = layout.staging.appending(path: "lwXXXXXX/db/run/dbsave.sock")
            if socket.path.utf8CString.count <= MemoryLayout.size(ofValue: sockaddr_un().sun_path) {
                parent = layout.staging
            }
        }
        var pattern = Array(parent.appending(path: "lwXXXXXX").path.utf8CString)
        guard mkdtemp(&pattern) != nil else { throw POSIXError(.EIO) }
        let work = URL(fileURLWithPath: String(decoding: pattern.dropLast().map { UInt8(bitPattern: $0) }, as: UTF8.self))
        let candidate = LocalStack(home: work.appending(path: "db"))
        let ledger = layout.state.appending(path: ".full-verifier-" + UUID().uuidString)
        var started: [String] = []
        var stopped = false
        defer {
            if started.isEmpty || stopped {
                if (try? removeIfPresent(work)) != nil { try? removeIfPresent(ledger) }
            }
        }
        if expected != nil || recordReservation {
            let record = BackupVerifierReservation(path: canonical(work), directory: try FolderIdentity(work))
            let bytes = try backupJSON(record)
            try writeRedminePrivate(bytes, to: work.appending(path: ".full-verifier"))
            try writeRedminePrivate(bytes, to: ledger)
        }
        try candidate.initialize(sharedRoot: work.appending(path: "shared"))
        let db = Database(settings: Settings(sharedRoot: work.appending(path: "shared"), brewPrefix: settings.brewPrefix,
                                              sitePort: settings.sitePort, healthPort: settings.healthPort), layout: candidate.layout, service: candidate.snapshotDatabaseService)
        do {
            try candidate.startDatabase(db, started: &started, purpose: .verifyBackup)
            try db.prepare([site])
            try db.replace(site, sql: sql, collation: expected?.collation)
            if let inventory, try db.foreignDefinitions(schema) != inventory { throw CreationMismatch() }
            if let expected {
                let copied = try db.backupMetadata(schema)
                guard copied.inventory == expected.inventory, copied.charset == expected.charset,
                      copied.version.split(separator: ".").prefix(2) == expected.version.split(separator: ".").prefix(2)
                else { throw backupError("database", schema) }
            }
            try inspect(db)
        } catch {
            try candidate.stop(db.service)
            stopped = true
            throw error
        }
        try candidate.stop(db.service)
        stopped = true
    }

    func dump(_ site: Site, to destination: URL, live: Bool = false, asAdministrator: Bool = false) throws {
        let accounts = try decode(Accounts.self, from: layout.account)
        guard let schema = site.database,
              let password = asAdministrator ? accounts.admin : accounts.sites[site.id], try contains(site) else {
            throw LocalWebError(StoredMessage("database.there-no-database-save"))
        }
        let lockWrites: Bool
        if live {
            let count = try serverValue("""
                SELECT COUNT(*) FROM information_schema.TABLES
                WHERE TABLE_SCHEMA = '\(schema)' AND ENGINE IS NOT NULL AND ENGINE <> 'InnoDB'
                """)
            guard let tables = Int(count) else { throw LocalWebError(StoredMessage("database.cannot-verify-table-storage-engines")) }
            lockWrites = tables > 0
        } else {
            lockWrites = false
        }
        // Nontransactional tables need a stable read view. The local admin has the RELOAD
        // privilege needed for the dump tool's global read lock. Dump only the selected schema.
        let consistency = lockWrites ? ["--lock-all-tables"] : ["--single-transaction", "--skip-lock-tables"]
        let utility = settings.maria.appending(path: "bin/mariadb-dump")
        let selection = (asAdministrator ? ["--databases"] : []) + ["--", schema]
        let result = try checkedClient(utility, clientArguments(user: lockWrites || asAdministrator ? "lw_admin" : schema) + consistency + [
            "--no-tablespaces", "--hex-blob", "--routines", "--triggers", "--events",
        ] + selection, environment: environment, timeout: 180, password: lockWrites ? accounts.admin : password, outputFile: destination)
        guard result.ok else {
            throw LocalWebError(StoredMessage("database.mariadb-dump-failed-exit-code", String(describing: result.code)))
        }
    }

    func requireUnusedSchema(_ schema: String) throws {
        let result = try connect(as: NSUserName(), sql: """
            SELECT (SELECT COUNT(*) FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(schema)') +
                   (SELECT COUNT(*) FROM mysql.user WHERE User = '\(schema)' AND Host = 'localhost');
            """, timeout: 5)
        guard result.ok else { throw LocalWebError(StoredMessage("database.cannot-verify-mariadb-database-account")) }
        guard result.text.trimmingCharacters(in: .whitespacesAndNewlines) == "0" else {
            throw LocalWebError(StoredMessage("database.local-database-or-account-same-name-already", String(describing: schema)))
        }
    }

    func revokeDatabaseAdminScope(_ schemas: [String]) throws {
        guard !schemas.isEmpty else { return }
        guard schemas.allSatisfy(validDatabase), let child = owned(readRecord(service, layout)) else { throw CreationMismatch() }
        try requireServiceOrigin(service, files: layout, process: child)
        try withDatabaseSocketPin(layout.socket(service), process: child) { pin in
            var db = self
            db.pinnedSocket = pin
            try db.verifiedDatadir()
            for schema in schemas {
                let pattern = schema.replacingOccurrences(of: "_", with: "\\_")
                let hex = pattern.utf8.map { String(format: "%02x", $0) }.joined()
                let count = try db.databaseAdminQuery("""
                    SELECT COUNT(*) FROM mysql.db WHERE User='_lws_db_admin' AND Host='localhost' AND BINARY Db=UNHEX('\(hex)');
                    """)
                guard count.ok, let grants = Int(count.text.trimmingCharacters(in: .whitespacesAndNewlines)) else { throw DatabaseAdminAccount.accessError }
                if grants > 0 {
                    let revoke = try db.databaseAdminQuery("REVOKE ALL PRIVILEGES ON `\(pattern)`.* FROM \(DatabaseAdminAccount.principal);")
                    guard revoke.ok else { throw DatabaseAdminAccount.accessError }
                }
            }
        }
    }

    func dropDatabase(_ schema: String) throws {
        guard try connect(as: NSUserName(), sql: "DROP DATABASE IF EXISTS `\(schema)`;", timeout: 30).ok else {
            throw LocalWebError(StoredMessage("database.cannot-confirm-deletion-local-database", String(describing: schema)))
        }
    }

    func dropAccount(_ schema: String) throws {
        guard try connect(as: NSUserName(), sql: "DROP USER IF EXISTS '\(schema)'@'localhost';", timeout: 30).ok else {
            throw LocalWebError(StoredMessage("database.cannot-confirm-deletion-account", String(describing: schema)))
        }
    }

    func dropSchema(_ schema: String) throws {
        try dropDatabase(schema)
        try dropAccount(schema)
    }

    func deleteWithRecovery(_ site: Site, backup: URL?,
                            perform: (DeletionStep, () throws -> Void) throws -> Void) throws {
        guard let schema = site.database else { return }
        let account = "'\(schema)'@'localhost'"
        func accountExists() throws -> Bool {
            let result = try connect(as: NSUserName(), sql: "SELECT COUNT(*) FROM mysql.user WHERE User = '\(schema)' AND Host = 'localhost';")
            let count = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard result.ok, ["0", "1"].contains(count) else { throw LocalWebError(StoredMessage("database.cannot-verify-account-delete")) }
            return count == "1"
        }
        // Keep the server's authentication and grants in memory until both drops complete.
        var accountSQL: String?
        if try accountExists() {
            let user = try connect(as: NSUserName(), sql: "SHOW CREATE USER \(account);", raw: true)
            let grants = try connect(as: NSUserName(), sql: "SHOW GRANTS FOR \(account);", raw: true)
            let create = user.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t").last ?? ""
            guard user.ok, grants.ok, create.hasPrefix("CREATE USER "), !grants.text.isEmpty else {
                throw LocalWebError(StoredMessage("database.cannot-retrieve-account-settings-before-deletion"))
            }
            accountSQL = ([create] + grants.text.split(separator: "\n").map(String.init)).joined(separator: ";\n") + ";"
        }
        var accountAttempted = false
        var databaseDropped = false
        do {
            try perform(.database) {
                if backup != nil {
                    try dropDatabase(schema)
                    databaseDropped = true
                }
            }
            try perform(.account) {
                if accountSQL != nil {
                    accountAttempted = true
                    try dropAccount(schema)
                }
            }
        } catch {
            #if DEBUG
            if error is DeletionInterruption { throw error }
            #endif
            // A newly observed owner also rules out restoring the old dump into that schema.
            if error is CreationMismatch || error is DeletionFolderConflict { throw error }
            var pending: [String] = []
            if accountAttempted, let accountSQL {
                do {
                    if try !accountExists(), try !connect(as: NSUserName(), sql: accountSQL, timeout: 30).ok {
                        pending.append(coreText("database.restore-account-privileges"))
                    }
                } catch { pending.append(coreText("database.check-restore-account-state")) }
            }
            if let backup {
                do {
                    if try !contains(site) {
                        let result = try checkedClient(settings.client, clientArguments(user: NSUserName()) +
                            ["--binary-mode", "--local-infile=0", "--skip-reconnect", "--batch"],
                            environment: environment, timeout: 180, inputFile: backup)
                        if !result.ok { pending.append(coreText("database.restore-database")) }
                    } else {
                        // An interrupted DROP can leave a partial schema. Preserve it for inspection.
                        pending.append(coreText("database.compare-existing-database-dump"))
                    }
                } catch { pending.append(coreText("database.check-restore-database-state")) }
            }
            let status = databaseDropped ? coreText("database.database-deleted-account-deletion-unconfirmed") : error.localizedDescription
            guard pending.isEmpty else {
                let dump = backup.map(\.path) ?? coreText("database.none-no-database-existed-before-deletion")
                throw LocalWebError(.joined([
                    StoredMessage("database.incomplete-pre-deletion-dump", status, pending.joined(separator: Localization.listSeparator), dump),
                    StoredMessage("database.this-operation-targets-app-s-mariadb-instance"),
                    StoredMessage("database.sql-dump-was-kept"),
                ], separator: ""))
            }
            throw LocalWebError(StoredMessage("database.database-account-were-restored-their-pre-deletion", String(describing: status)))
        }
    }

    func forgetCredentials(for id: String) throws {
        guard !entryIsMissing(layout.account) else { return }
        var accounts = try decode(Accounts.self, from: layout.account)
        guard accounts.sites.removeValue(forKey: id) != nil else { return }
        try encode(accounts, to: layout.account)
        try privateMode(layout.account)
    }

    func replace(_ site: Site, sql: URL, collation: String?, mysql80Defaults: Bool = false) throws {
        let accounts = try decode(Accounts.self, from: layout.account)
        guard let schema = site.database, let password = accounts.sites[site.id] else {
            throw LocalWebError(StoredMessage("database.site-account-restore-missing"))
        }
        let clause = collation.map { " COLLATE \($0)" } ?? ""
        let setup = try connect(as: "lw_admin", password: accounts.admin,
                            sql: "DROP DATABASE IF EXISTS `\(schema)`; CREATE DATABASE `\(schema)`\(clause);",
                            timeout: 30)
        guard setup.ok else { throw LocalWebError(StoredMessage("database.cannot-create-database-restore")) }
        let migration = mysql80Defaults
            ? ["--init-command=SET SESSION character_set_collations = 'utf8mb3=utf8mb3_general_ci'"]
            : []
        let result = try checkedClient(settings.client, clientArguments(user: schema) + migration + [
            "--binary-mode", "--local-infile=0", "--skip-reconnect", "--batch", "--database=\(schema)",
        ], environment: environment, timeout: 180, password: password, inputFile: sql)
        guard result.ok else {
            let line = result.text.range(of: #"ERROR [0-9]+ \([A-Z0-9]+\)( at line [0-9]+)?"#,
                                         options: .regularExpression).map { String(result.text[$0]) }
            throw LocalWebError(.localized("database.sql-restore-failed", [line.map(StoredMessage.text) ?? StoredMessage("database.exit-code", String(result.code))]))
        }
    }

    private func clientArguments(user: String, socket: URL? = nil) -> [String] {
        ["--no-defaults", "--protocol=socket", "--socket=\((socket ?? pinnedSocket ?? layout.socket(service)).path)", "--user=\(user)"]
    }

    func privateMode(_ url: URL) throws {
        guard chmod(url.path, 0o600) == 0 else { throw LocalWebError(StoredMessage("database.cannot-set-permissions-database-settings-file")) }
    }

    private func phpString(_ string: String) -> String {
        string.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'")
    }
}
