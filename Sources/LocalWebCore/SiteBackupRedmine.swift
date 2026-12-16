import Darwin
import Foundation

struct FullRedmineMetadata: Codable {
    let version: String
    let ruby: String
    let bundler: String
    let platform: String
    let distributionSHA256: String?
    let locale: String
    let lanEnabled: Bool
    let counts: [String: UInt64]

    var distribution: RedmineDistribution? {
        RedmineDistribution(recordedVersion: version, sha256: distributionSHA256)
    }

    static let exclusions = [
        "app/tmp": "runtime", "app/log": "logs", "app/.bundle": "bundler-local-configuration",
        "app/vendor/bundle": "installed-gems", "app/vendor/cache": "gem-cache",
        "app/public/assets": "compiled-assets", "app/.localweb-install": "workspace-ownership"
    ]

    static func excludes(_ path: String) -> Bool {
        exclusions.keys.contains { path == $0 || path.hasPrefix($0 + "/") }
    }

    func validate(_ manifest: SiteBackupManifest) throws {
        try validateRedmineLocale(locale)
        guard distribution != nil,
              matches(ruby, #"^[0-9]+(?:\.[0-9]+){2,3}(?:[-.][a-zA-Z0-9.-]+)?\z"#),
              matches(bundler, #"^[0-9]+(?:\.[0-9]+){2,3}(?:[-.][a-zA-Z0-9.-]+)?\z"#),
              matches(platform, #"^[a-zA-Z0-9_.-]{1,128}\z"#),
              !lanEnabled, manifest.hasDatabase, manifest.php == nil, manifest.creationId != nil,
              manifest.path == manifest.siteID, manifest.exclusions == Self.exclusions,
              Set(counts.keys) == Set(RedmineBackupManifest.tables) else { throw backupError("invalid") }
        let required = ["secrets/app", "secrets/rails", "secrets/read", "secrets/maintenance"]
        let names = Set(manifest.members.filter { $0.kind == .file }.map(\.path))
        guard manifest.secretTypes == Self.secretTypes(cipherKey: names.contains("site/secrets/database-cipher-key")),
              required.allSatisfy({ names.contains("site/" + $0) }),
              manifest.members.contains(where: { $0.path == "site/app" && $0.kind == .directory }),
              manifest.members.contains(where: { $0.path == "site/files" && $0.kind == .directory }) else { throw backupError("invalid") }
        for member in manifest.members where member.path.hasPrefix("site/") {
            let relative = String(member.path.dropFirst(5))
            guard ["app", "files", "secrets"].contains(where: { relative == $0 || relative.hasPrefix($0 + "/") }),
                  !Self.excludes(relative), !(relative.hasPrefix("app/") && relative.hasSuffix(".gem"))
            else { throw backupError("file", relative) }
        }
    }

    static func secretTypes(cipherKey: Bool) -> [String] {
        ["database-contents", "database-credentials", "secret_key_base/secret_token", "application-configuration", "attachments"]
            + (cipherKey ? ["database_cipher_key"] : [])
    }
}

private struct FullRedmineDBLease: Codable {
    let creation: UUID
    let data: FolderIdentity
    let generation: UUID
}

extension LocalStack {
    func releaseFullRedmineLease(_ context: RedmineContext) throws {
        let file = context.files.state.appending(path: ".full-backup-db-lease.json")
        guard !entryIsMissing(file) else { return }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        let lease = try decode(FullRedmineDBLease.self, from: file)
        guard lease.creation == context.creationId, try FolderIdentity(context.files.data) == lease.data,
              try context.unresolvedScopeRequest() == nil,
              entryIsMissing(context.scopeRequest), entryIsMissing(context.scopeAccepted) else { throw CreationMismatch() }
        try requireDatabaseAdminReleased("redmine:" + context.site.id)
        if let parent = try redmineSupervisor(.direct, context: context) {
            guard let ack = try context.acknowledgement(for: parent), ack.generation == lease.generation,
                  ack.scope == .db else { throw CreationMismatch() }
            let expected = try managedStopExpectation(context, database: ack.database)
            guard expected.ack == ack else { throw CreationMismatch() }
            try stopRedmine(context, expecting: expected)
        }
        guard try confirmedRedmineMaintenanceScope(context) == nil else { throw CreationMismatch() }
        try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
        try removeRedmineRecord(file)
    }

    private func fullRedmineScope<T>(_ config: RedmineConfiguration, executable: URL, generation: UUID, _ body: () throws -> T) throws -> T {
        let context = config.context
        let termination = RedmineTermination()
        if try confirmedRedmineMaintenanceScope(context) == .full {
            let result = try withRedmineBackupWindow(config, termination: termination, requireRunning: true) {
                try withRedmineReadLock(config, termination: termination, body: body)
            }
            guard try confirmedRedmineMaintenanceScope(context) == .full else { throw CreationMismatch() }
            return result
        }
        let lease = try FullRedmineDBLease(creation: context.creationId, data: FolderIdentity(context.files.data), generation: generation)
        try writeRedminePrivate(backupJSON(lease), to: context.files.state.appending(path: ".full-backup-db-lease.json"))
        try launchRedmineDatabase(context, executable: executable, generation: generation)
        guard let parent = try redmineSupervisor(.direct, context: context),
              let ack = try context.acknowledgement(for: parent), ack.generation == generation, ack.scope == .db else {
            throw CreationMismatch()
        }
        return try Result {
            try withRedmineReadLock(config, termination: termination, body: body)
        }.finishing { try releaseFullRedmineLease(context) }
    }

    func captureFullRedmine(_ context: RedmineContext, vault: BackupVault, executable: URL,
                            purpose: String, id: UUID = UUID(), scopeGeneration: UUID? = nil, assess: ((RedmineImportAssessment) -> Void)? = nil) throws -> SiteBackupRecord {
        try releaseFullRedmineLease(context)
        try requireRedmineMaintenanceAccess(context.site.id)
        try context.requireRedmineRegistered()
        try context.requireRegularRedmineSite()
        try requireNoRedmineRestore(context, backupGeneration: scopeGeneration)
        let journal = try requireInstalledRedmine(context)
        guard let distribution = journal.distribution else { throw CreationMismatch() }
        if journal.requiresDatabaseCipherKey == true || !entryIsMissing(context.cipherKey) {
            _ = try readRedmineCipherKey(context.cipherKey)
        }
        let config = RedmineConfiguration(context: context, journal: journal)
        let work = try backupWork()
        defer { try? removeIfPresent(work) }
        let payload = work.appending(path: "payload")
        try directory(payload, privateAccess: true)
        let sql = work.appending(path: "database.sql")
        let manifest = try fullRedmineScope(config, executable: executable, generation: scopeGeneration ?? UUID()) {
            let db = RedmineDatabase(configuration: config)
            try db.ownershipCheck().requireMatch(at: "captureFullRedmine.begin")
            let counts = try redmineCounts(db)
            try verifyRedmineAttachments(db, attachments: context.attachments, work: work, expected: counts["attachments"])
            var links = Set<String>()
            for (name, source) in [("app", context.app), ("files", context.attachments), ("secrets", context.secrets)] {
                let members = try SiteBackupArchive.inventory(source, named: name, recordLinks: name == "app", excluding: FullRedmineMetadata.excludes)
                for member in members {
                    let suffix = String(member.path.dropFirst(name.count))
                    let dest = payload.appending(path: member.path)
                    if member.kind == .directory {
                        guard mkdir(dest.path, 0o700) == 0 else { throw backupError("file", member.path) }
                    } else if member.kind == .symbolicLink {
                        let bytes = try SiteBackupArchive.linkBytes(URL(fileURLWithPath: source.path + suffix))
                        try writeRedminePrivate(bytes, to: dest, privateParent: false)
                        links.insert(member.path)
                    } else {
                        guard !member.path.hasPrefix("app/") || !member.path.hasSuffix(".gem") else { throw backupError("file", member.path) }
                        try RedmineArchive.copy(URL(fileURLWithPath: source.path + suffix), to: dest)
                    }
                    guard chmod(dest.path, 0o600 | member.executeBits) == 0 else { throw backupError("file", member.path) }
                }
                guard try SiteBackupArchive.recordedKinds(SiteBackupArchive.inventory(payload.appending(path: name), named: name), links: links) == members,
                      try SiteBackupArchive.inventory(source, named: name, recordLinks: name == "app", excluding: FullRedmineMetadata.excludes) == members
                else { throw backupError("changed", name) }
            }
            let metadata = try fullRedmineDatabaseMetadata(db)
            let result = command(context.settings.maria.appending(path: "bin/mariadb-dump"),
                                 ["--no-defaults", "--protocol=socket", "--socket=\(context.databaseSocket.path)", "--user=\(NSUserName())",
                                  "--single-transaction", "--quick", "--routines", "--triggers", "--events", "--hex-blob",
                                  "--skip-add-locks", "--skip-lock-tables", "--no-tablespaces",
                                  "--ignore-table=\(context.database)._localweb_install", context.database],
                                 environment: config.environment, timeout: 3600, outputFile: sql, captureErrors: false)
            guard result.ok else { throw LocalWebError(StoredMessage("redmine.database-dump-failed")) }
            try checkDumpTrailer(sql)
            guard case .installed(let ruby) = config.software.version("ruby"),
                  case .installed(let bundler) = config.software.bundlerVersion() else { throw backupError("invalid") }
            let platform = command(config.software.ruby, ["-e", "print RUBY_PLATFORM"], timeout: 5)
            guard platform.ok, matches(platform.text, #"^[a-zA-Z0-9_.-]+\z"#) else { throw backupError("invalid") }
            let manifest = SiteBackupManifest(formatVersion: links.isEmpty ? 1 : 2, generation: id, createdAt: ISO8601DateFormatter().string(from: Date()),
                appVersion: Self.version, siteID: context.site.id, creationId: context.creationId, name: context.site.name,
                kind: .redmine, originalURL: "http://127.0.0.1:\(journal.ports.web)/", path: context.site.path, php: nil,
                hasDatabase: true, database: metadata,
                members: try SiteBackupArchive.recordedKinds(SiteBackupArchive.inventory(payload), links: Set(links.map { "site/" + $0 })) + SiteBackupArchive.inventory(sql, named: "database.sql"),
                exclusions: FullRedmineMetadata.exclusions, acquisition: "redmine-read-lock",
                checks: ["sha256", "source-reread", "sql-trailer", "attachments", "definers"],
                secretTypes: FullRedmineMetadata.secretTypes(cipherKey: !entryIsMissing(context.cipherKey)), purpose: purpose,
                redmine: FullRedmineMetadata(version: journal.version, ruby: ruby, bundler: bundler, platform: platform.text,
                    distributionSHA256: distribution.sha256, locale: journal.locale, lanEnabled: false, counts: counts))
            guard try SiteRegistry(context.settings).sites.contains(context.site) else { throw CreationMismatch() }
            try db.ownershipCheck().requireMatch(at: "captureFullRedmine.finish")
            return manifest
        }
        if let assess {
            let reference = try RedmineBackupCode.Reference.read(distribution, from: context.gems)
            assess(try RedmineBackupCode.assess(manifest.members, read: RedmineBackupCode.reader(at: payload.appending(path: "app")), using: reference))
        }
        return try vault.publish(manifest, source: payload, sql: sql)
    }
}

func fullRedmineDatabaseMetadata(_ db: RedmineDatabase) throws -> BackupDatabase {
    let schema = db.context.database
    guard validDatabase(schema) else { throw CreationMismatch() }
    try db.ownershipCheck().requireMatch(at: "fullRedmineDatabaseMetadata")
    func query(_ sql: String) throws -> String {
        let result = db.query(sql, timeout: 30)
        guard result.ok, result.text.utf8.count < 262_143 else { throw backupError("database", schema) }
        return result.text.trimmingCharacters(in: .newlines)
    }
    let options = try query("SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME, VERSION() FROM information_schema.SCHEMATA WHERE SCHEMA_NAME='\(schema)'").components(separatedBy: "\t")
    guard options.count == 3 else { throw backupError("database", schema) }
    let snapshot = try schemaSnapshot(schema) { sql in
        try query(sql).split(separator: "\n").map(String.init)
    }
    var bytes = try backupJSON(SchemaSnapshot(collation: snapshot.collation, tables: snapshot.tables.filter { $0.key != "_localweb_install" }))
    for (table, owner, name, definition) in [("VIEWS", "TABLE_SCHEMA", "TABLE_NAME", "VIEW_DEFINITION"),
                                             ("TRIGGERS", "TRIGGER_SCHEMA", "TRIGGER_NAME", "ACTION_STATEMENT"),
                                             ("ROUTINES", "ROUTINE_SCHEMA", "ROUTINE_NAME", "ROUTINE_DEFINITION"),
                                             ("EVENTS", "EVENT_SCHEMA", "EVENT_NAME", "EVENT_DEFINITION")] {
        let foreign = try query("SELECT \(name) FROM information_schema.\(table) WHERE \(owner)='\(schema)' AND BINARY DEFINER <> 'lw_redmine_app@localhost' ORDER BY BINARY \(name)")
        guard foreign.isEmpty else { throw backupError("redmine-definer", table + "/" + foreign) }
        let objects = try query("SELECT HEX(\(name)), IFNULL(SHA2(\(definition),256),'missing') FROM information_schema.\(table) WHERE \(owner)='\(schema)' ORDER BY BINARY \(name)")
        guard !objects.contains("\tmissing") else { throw backupError("database", table) }
        bytes.append(try backupJSON([table, objects]))
    }
    return BackupDatabase(schema: schema, charset: options[0], collation: options[1], version: options[2],
                          inventory: SiteBackupArchive.digest(bytes))
}
