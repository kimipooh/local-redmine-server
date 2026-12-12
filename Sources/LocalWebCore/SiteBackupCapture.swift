import Darwin
import Foundation

struct BackupVerifierReservation: Codable, Equatable {
    let path: URL
    let directory: FolderIdentity
}

extension Database {
    func requireBackupDatabaseQuiet(_ schema: String) throws {
        guard validDatabase(schema) else { throw CreationMismatch() }
        let active = try serverValue("SELECT COUNT(*) FROM information_schema.PROCESSLIST WHERE ID <> CONNECTION_ID() AND (BINARY USER='\(schema)' OR BINARY DB='\(schema)')")
        let scheduled = try serverValue("SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA='\(schema)' AND STATUS='ENABLED' AND @@global.event_scheduler='ON'")
        let engines = try serverValue("SELECT TABLE_NAME FROM information_schema.TABLES WHERE TABLE_SCHEMA='\(schema)' AND ENGINE IS NOT NULL AND ENGINE <> 'InnoDB' ORDER BY TABLE_NAME")
        guard active == "0", scheduled == "0", engines.isEmpty else {
            throw backupError("maintenance", engines.isEmpty ? schema : schema + "." + engines)
        }
    }

    func backupMetadata(_ schema: String) throws -> BackupDatabase {
        guard validDatabase(schema) else { throw CreationMismatch() }
        let snapshot = try schemaSnapshot(schema) { sql in
            let value = try serverValue(sql)
            guard value.utf8.count < 262_143 else { throw backupError("database", schema) }
            return value.split(separator: "\n").map(String.init)
        }
        // Definitions and SQL defaults can contain secrets. Persist digests only.
        let objects = [("VIEWS", "TABLE_SCHEMA", "TABLE_NAME", "VIEW_DEFINITION"),
                       ("TRIGGERS", "TRIGGER_SCHEMA", "TRIGGER_NAME", "ACTION_STATEMENT"),
                       ("ROUTINES", "ROUTINE_SCHEMA", "ROUTINE_NAME", "ROUTINE_DEFINITION"),
                       ("EVENTS", "EVENT_SCHEMA", "EVENT_NAME", "EVENT_DEFINITION")]
        var bytes = try backupJSON(snapshot)
        for (table, owner, name, definition) in objects {
            let value = try serverValue("SELECT HEX(\(name)), IFNULL(SHA2(\(definition),256),'missing') FROM information_schema.\(table) WHERE \(owner)='\(schema)' ORDER BY BINARY \(name)")
            guard value.utf8.count < 262_143, !value.contains("\tmissing") else { throw backupError("database", schema) }
            bytes.append(try backupJSON([table, value]))
        }
        let charset = try serverValue("SELECT DEFAULT_CHARACTER_SET_NAME FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='\(schema)'")
        return BackupDatabase(schema: schema, charset: charset, collation: snapshot.collation,
                              version: try serverValue("SELECT VERSION()"), inventory: SiteBackupArchive.digest(bytes))
    }
}

extension LocalStack {
    private var fullBackupWorkPrefix: String { redmineOnly ? "full-redmine-" : "full-" }

    func backupWork() throws -> URL {
        try requireRedminePrivate(layout.staging, mode: 0o700, type: S_IFDIR)
        let work = layout.staging.appending(path: fullBackupWorkPrefix + UUID().uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw backupError("destination", work.path) }
        let mark = BackupVault.Reservation(vault: UUID(), directory: try FolderIdentity(work))
        try writeRedminePrivate(backupJSON(mark), to: work.appending(path: ".full-work"))
        return work
    }

    func cleanBackupVerifiers() throws {
        for name in try fs.contentsOfDirectory(atPath: layout.state.path) where name.hasPrefix(".full-verifier-") {
            guard UUID(uuidString: String(name.dropFirst(".full-verifier-".count))) != nil else { continue }
            let ledger = layout.state.appending(path: name)
            try requireRedminePrivate(ledger, mode: 0o600, type: S_IFREG)
            let reservation = try decode(BackupVerifierReservation.self, from: ledger)
            let path = reservation.path
            guard path.isFileURL, canonical(path).path == path.path,
                  [canonical(layout.staging).path, canonical(fs.temporaryDirectory).path].contains(path.deletingLastPathComponent().path),
                  matches(path.lastPathComponent, #"^lw[A-Za-z0-9]{6}\z"#) else { throw backupError("maintenance", name) }
            if !entryIsMissing(path) {
                let proof = path.appending(path: ".full-verifier")
                try requireRedminePrivate(proof, mode: 0o600, type: S_IFREG)
                guard try FolderIdentity(path) == reservation.directory,
                      try decode(BackupVerifierReservation.self, from: proof) == reservation else { throw CreationMismatch() }
                let candidate = LocalStack(home: path.appending(path: "db"))
                let service = candidate.snapshotDatabaseService
                if !entryIsMissing(candidate.layout.record(service)) || !entryIsMissing(candidate.layout.pid(service)) {
                    try candidate.stop(service)
                }
                if !entryIsMissing(candidate.layout.data.appending(path: "mysql")) {
                    try candidate.requireUnusedDatabaseFiles(candidate.layout, socket: candidate.layout.socket(service))
                }
                try fs.removeItem(at: path)
            }
            try fs.removeItem(at: ledger)
        }
    }

    func reconcileFullBackupWork(_ settings: Settings, keeping current: URL? = nil) throws {
        if !redmineOnly {
            try cleanBackupVerifiers()
            try releaseBackupDatabase(settings)
        }

        for name in try fs.contentsOfDirectory(atPath: layout.staging.path) where name.hasPrefix(fullBackupWorkPrefix) {
            guard UUID(uuidString: String(name.dropFirst(fullBackupWorkPrefix.count))) != nil else { continue }
            let work = layout.staging.appending(path: name)
            if work.path == current?.path { continue }
            let file = work.appending(path: ".full-work")
            guard let identity = try? FolderIdentity(work), (try? requireRedminePrivate(file, mode: 0o600, type: S_IFREG)) != nil,
                  let receipt = try? decode(BackupVault.Reservation.self, from: file), receipt.directory == identity else { continue }
            try removeFullBackupWork(work, settings: settings)
        }
    }

    func backupGuards(_ site: Site, settings: Settings, recovering: Bool = false) throws {
        try requireReadableRecoveryRecords()
        guard try restoreFiles().entries.isEmpty, try deletionRecords().isEmpty else { throw backupError("maintenance", site.id) }
        if !recovering { try requireNoBackupRestore(site.id) }
        let unregister = layout.root.appending(path: "redmine-unregistration")
        if !entryIsMissing(unregister), try fs.contentsOfDirectory(atPath: unregister.path).contains(where: { $0.hasSuffix(".json") }) {
            throw backupError("maintenance", "Redmine")
        }
        let redmine = layout.root.appending(path: "redmine")
        if !entryIsMissing(redmine) {
            for name in try fs.contentsOfDirectory(atPath: redmine.path) where matches(name, #"^[a-z][a-z0-9_-]{0,31}\z"#) {
                if let context = try redmineShutdownContext(name) {
                    guard entryIsMissing(context.scopeRequest), entryIsMissing(context.scopeAccepted),
                          try context.unresolvedScopeRequest() == nil else { throw backupError("maintenance", name) }
                    try requireNoRedmineRestore(context)
                }
            }
        }
        guard site.kind != .redmine, site.kind == .wordpress || site.multisiteDomain == nil else { throw backupError("unsupported", site.id) }
        let source = settings.htdocs.appending(path: site.path)
        if let expected = site.folderIdentity, (try? FolderIdentity(source)) != expected { throw CreationMismatch() }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        if let schema = site.database {
            guard try !store.otherLocalSiteUses(schema), try store.state().pending == nil,
                  try !databaseAdminWebUses("stack") else { throw backupError("maintenance", site.id) }
        }
    }

    // A completed graceful Apache reload stops new requests for this site. Children
    // still serving an old configuration can outlive the successful health probe.
    // Take the child census AFTER that probe, rotate once more, then await their exit.
    private func apacheChildren(_ parent: ProcessIdentity) throws -> [ProcessIdentity] {
        let result = command(URL(fileURLWithPath: "/bin/ps"), ["-axo", "pid=,ppid="])
        guard result.ok, result.text.utf8.count < 262_144 else { throw backupError("maintenance", "Apache") }
        var workers: [ProcessIdentity] = []
        for line in result.text.split(separator: "\n") {
            let values = line.split(whereSeparator: { $0.isWhitespace }).compactMap { Int32($0) }
            guard values.count == 2 else { throw backupError("maintenance", "Apache") }
            if values[1] == parent.pid {
                if let child = identity(values[0]) { workers.append(child) }
                else if kill(values[0], 0) != -1 || errno != ESRCH { throw backupError("maintenance", "Apache") }
            }
        }
        guard identity(parent.pid) == parent else { throw CreationMismatch() }
        return workers
    }

    func withBackupMaintenance<T>(_ site: Site, settings: Settings, begin: () throws -> Void, _ body: () throws -> T) throws -> T {
        let record = try verifiedStopRecord("apache")
        let pools = try deliveryPools()
        let active = try publicationState()
        guard let apache = owned(record) else {
            try Endpoint.tcp(settings.sitePort).checkUnused()
            guard !pools.contains(where: { owned(readRecord($0, layout)) != nil }) else { throw backupError("maintenance", site.id) }
            try begin()
            return try Result { try body() }.finishing { try finishBackupAdmission(site.id) }
        }
        guard active.currentMode == .site else { throw backupError("htdocs") }
        guard active.sites.contains(site.id) else {
            try begin()
            return try Result { try body() }.finishing { try finishBackupAdmission(site.id) }
        }
        let available = installations(settings)
        let sites = try SiteRegistry(settings).sites.filter { active.sites.contains($0.id) }
        let peers = sites.filter { $0.id != site.id }
        let pool = site.php.map { "php-fpm-" + $0 }
        if site.php != nil, peers.contains(where: { $0.php == site.php }) {
            throw backupError("shared-pool", site.php ?? "")
        }
        var started: [String] = []
        func publish(_ selected: [Site]) throws {
            let publication = Publication(selected, settings: settings, available: Set(available.keys))
            guard publication.sites.count == selected.count, owned(try verifiedStopRecord("apache")) == apache else {
                throw backupError("maintenance", site.id)
            }
            try applyApache(settings, publication: publication, started: &started) {}
        }
        try begin()
        let result = Result {
            try publish(peers)
            let workers = try apacheChildren(apache)
            try publish(peers)
            guard eventually(seconds: 30, { workers.allSatisfy { serviceProcessState($0) == .stopped } }) else {
                throw backupError("maintenance", site.id)
            }
            // PHP can keep running after fastcgi_finish_request(). Drain its exclusive pool.
            if let pool, let child = owned(try verifiedStopRecord(pool)) {
                guard signalOwned(child, SIGQUIT), eventually(seconds: 30, { serviceProcessState(child) == .stopped })
                else { throw backupError("maintenance", pool) }
                try stop(pool)
            }
            return try body()
        }
        return try result.finishing {
            // Keep mixed files/DB unavailable if recovery itself failed.
            try requireBackupReadyForAdmission(site.id)
            if let php = site.php {
                try startFPM(php, settings: settings, available: available, started: &started)
            }
            try publish(sites)
            try finishBackupAdmission(site.id)
        }
    }

    private struct BackupDatabaseLease: Codable {
        let service: String
        let process: ProcessIdentity
        let directory: DatabaseDirectoryRegistration
    }

    func releaseBackupDatabase(_ settings: Settings) throws {
        let file = layout.state.appending(path: ".full-db-lease")
        guard !entryIsMissing(file) else { return }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let lease = try decode(BackupDatabaseLease.self, from: file)
        guard [snapshotDatabaseService, "mariadb"].contains(lease.service),
              try DatabaseDirectoryRegistration(layout: layout, settings: settings) == lease.directory else { throw CreationMismatch() }
        switch serviceProcessState(lease.process) {
        case .running:
            guard owned(try verifiedStopRecord(lease.service)) == lease.process else { throw CreationMismatch() }
            if try lease.service == snapshotDatabaseService || canReleaseBackupNormalDatabase() {
                try stop(lease.service, expecting: lease.process)
            }
        case .stopped: break
        case .unknown: throw CreationMismatch()
        }
        try fs.removeItem(at: file)
    }

    private func canReleaseBackupNormalDatabase() throws -> Bool {
        let published = try owned(verifiedStopRecord("apache")) != nil && !publicationState().sites.isEmpty
        return try !published && databaseHold() == nil && !databaseAdminWebUses("stack")
    }

    func withBackupDatabase<T>(_ site: Site, settings: Settings, creating: Bool = false,
                               _ body: (Database?) throws -> T) throws -> T {
        guard site.database != nil else { return try body(nil) }
        let db = Database(settings: settings, layout: layout)
        guard try !databaseAdminWebUses("stack") else { throw backupError("maintenance", site.id) }
        if owned(try verifiedStopRecord("mariadb")) != nil {
            try requireRegisteredDatabase(settings)
            try db.verifiedDatadir()
            return try body(db)
        }
        guard try databaseHold() == nil, owned(try verifiedStopRecord(snapshotDatabaseService)) == nil else {
            throw backupError("maintenance", site.id)
        }
        var standalone = db
        if !creating { standalone.service = snapshotDatabaseService }
        let file = layout.state.appending(path: ".full-db-lease")
        guard entryIsMissing(file) else { throw backupError("maintenance", site.id) }
        var started: [String] = []
        return try Result {
            try startDatabase(standalone, started: &started, purpose: creating && entryIsMissing(layout.data.appending(path: "mysql")) ? .allowInstallation : .saveExisting)
            guard let child = owned(try verifiedStopRecord(standalone.service)), started == [standalone.service] else { throw CreationMismatch() }
            let lease = BackupDatabaseLease(service: standalone.service, process: child,
                                            directory: try DatabaseDirectoryRegistration(layout: layout, settings: settings))
            try writeRedminePrivate(backupJSON(lease), to: file)
            return try body(standalone)
        }.finishing {
            if !entryIsMissing(file) { try releaseBackupDatabase(settings) }
            else if !started.isEmpty { try stop(standalone.service) }
        }
    }

    func captureBackup(_ site: Site, settings: Settings, vault: BackupVault, db: Database?,
                       purpose: String, id: UUID = UUID(), networkInfo: (BackupMultisite?) -> Void = { _ in }) throws -> SiteBackupRecord {
        let source = settings.htdocs.appending(path: site.path)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try store.checkOwnership { try db?.contains(site) ?? false }
        let work = try backupWork()
        defer { try? removeIfPresent(work) }
        let sql = work.appending(path: "database.sql")
        let wordpress = try backupWordPressConfiguration(site, folder: source, settings: settings)
        var network: BackupMultisite?
        var members = try SiteBackupArchive.inventory(source)
        var metadata: BackupDatabase?
        if let db, let schema = site.database {
            guard try db.contains(site) else { throw backupError("database", schema) }
            try db.requireBackupDatabaseQuiet(schema)
            let before = try db.backupMetadata(schema)
            try db.dumpForSave(site, to: sql, live: false, fullBackup: true)
            try checkDumpTrailer(sql)
            network = try wordpress?.networkMetadata(in: db)
            try db.verifyRestoreCandidate(site, sql: sql, expected: before) { candidate in
                guard try wordpress?.networkMetadata(in: candidate) == network else { throw backupError("network-config", site.id) }
            }
            try db.requireBackupDatabaseQuiet(schema)
            guard try db.backupMetadata(schema) == before else { throw backupError("changed", schema) }
            members += try SiteBackupArchive.inventory(sql, named: "database.sql")
            metadata = before
        }
        guard try SiteRegistry(settings).sites.contains(site) else { throw CreationMismatch() }
        let manifest = SiteBackupManifest(formatVersion: 1, generation: id, createdAt: ISO8601DateFormatter().string(from: Date()),
            appVersion: Self.version, siteID: site.id, creationId: site.creationId, name: site.name, kind: site.kind,
            originalURL: "http://localhost:\(settings.sitePort)" + site.webPath(in: settings), path: site.path, php: site.php,
            hasDatabase: metadata != nil, database: metadata, members: members, exclusions: [:],
            acquisition: "site-quiesced", checks: ["sha256", "source-reread"] + (db == nil ? [] : ["sql-trailer", "private-restore", "schema-and-row-counts"]),
            secretTypes: ["site-files"] + (db == nil ? [] : ["database-contents"]) + (site.kind == .wordpress ? ["wordpress-keys"] : []),
            purpose: purpose, multisite: network)
        networkInfo(network)
        let candidate = work.appending(path: "materialized")
        try directory(candidate, privateAccess: true)
        return try vault.publish(manifest, source: source, sql: db == nil ? nil : sql, checkingIn: candidate)
    }
}
