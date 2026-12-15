import Darwin
import Foundation

extension LocalStack {
    func removeFullBackupWork(_ work: URL, settings: Settings) throws {
        let workspace = work.appending(path: "candidate")
        if !entryIsMissing(workspace) { try discardFullRedmineCandidate(workspace, settings: settings) }
        try fs.removeItem(at: work)
    }

    func discardFullRedmineCandidate(_ workspace: URL, settings: Settings) throws {
        let files = Layout(root: workspace)
        try requireRedminePrivate(workspace, mode: 0o700, type: S_IFDIR)
        let journal = try RedmineContext.readLocalJournal(files)
        let site = Site(id: journal.site, name: journal.site, path: journal.site, kind: .redmine,
                        database: journal.database, creationId: journal.creationId, redmine: journal.registration)
        try site.validate(in: settings)
        let candidate = try RedmineContext(settings: settings, site: site, home: layout.root, workspace: workspace)
        try journal.verifyLocalWorkspace(candidate)
        try withLocalLock(at: candidate.supervisorLock, wait: false) {
            try cleanRedmineChildren(candidate, workspace: journal)
            if !entryIsMissing(files.data) {
                try requireUnusedDatabaseFiles(files, socket: candidate.databaseSocket)
            }
            try candidate.removeShortSocketDirectory()
        }
    }

    func requireFullGemCache(_ cache: URL?, allowDownload: Bool = false) throws -> URL? {
        if cache == nil, allowDownload { return nil }
        guard let cache, (try? requireRealDirectory(cache)) != nil,
              try fs.contentsOfDirectory(atPath: cache.path).contains(where: { $0.hasSuffix(".gem") }) else {
            throw backupError("redmine-gems")
        }
        return cache
    }

    func prepareFullRedmineCandidate(_ candidate: RedmineContext, manifest: SiteBackupManifest, content: URL,
                                     journal original: RedmineJournal, cache: URL?, importing: Bool,
                                     reference: RedmineBackupCode.Reference? = nil, migrationIDs: Set<UInt64>? = nil) throws -> RedmineJournal {
        guard let info = manifest.redmine, let metadata = manifest.database else { throw backupError("invalid") }
        if let link = manifest.members.first(where: { $0.kind == .symbolicLink }) {
            throw backupError("restore-link", String(link.path.dropFirst("site/app/".count)))
        }
        let source = content.appending(path: "site")
        let sql = content.appending(path: "database.sql")
        try checkDumpTrailer(sql)
        for (name, dest) in [("app", candidate.app), ("files", candidate.attachments), ("secrets", candidate.secrets)] {
            if !entryIsMissing(dest) {
                try requireRedminePrivate(dest, mode: 0o700, type: S_IFDIR)
                guard try fs.contentsOfDirectory(atPath: dest.path).isEmpty else { throw CreationMismatch() }
                try fs.removeItem(at: dest)
            }
            try fs.moveItem(at: source.appending(path: name), to: dest)
        }
        try writeRedminePrivate(Data(original.token.utf8), to: candidate.app.appending(path: ".localweb-install"), privateParent: false)
        for name in ["app", "maintenance", "read", "rails"] { _ = try readRedmineSecret(name, context: candidate) }
        if !entryIsMissing(candidate.cipherKey) { _ = try readRedmineCipherKey(candidate.cipherKey) }
        try candidate.prepareRuntime()
        var config = RedmineConfiguration(context: candidate, journal: original)
        guard case .installed(info.ruby) = config.software.version("ruby"),
              case .installed(info.bundler) = config.software.bundlerVersion() else { throw backupError("redmine-gems") }
        try config.configureRailsSettings()
        let cacheArgs = try prepareGemCache(cache, context: candidate)
        let lock = candidate.app.appending(path: "Gemfile.lock")
        let before = try RedminePayload(lock)
        var environment = config.bundleInstallEnvironment
        environment["BUNDLE_FROZEN"] = "true"
        let bundle = command(config.software.ruby, [config.software.bundle.path, "install"] + cacheArgs,
                             environment: environment, timeout: 3600, captureErrors: false, discardOutput: true,
                             workingDirectory: candidate.app)
        guard bundle.ok else { throw backupError("redmine-gems") }
        try before.verify(lock)
        if let reference {
            try writeRedminePrivate(backupJSON(reference), to: RedmineBackupCode.Reference.file(in: candidate.gems), privateParent: false)
        }
        let termination = RedmineTermination()
        try initializeRedmineDatabase(config, termination: termination)
        var journal = original
        journal.stage = .dataDirectory
        journal.dataIdentity = try FolderIdentity(candidate.files.data)
        try writeRedmineJournal(journal, context: candidate)
        config = RedmineConfiguration(context: candidate, journal: journal)
        let verify = Result {
            try writeRedminePrivate(Data(), to: candidate.temporaryBackupDB)
            try startRedmineDB(config, termination: termination)
            #if DEBUG
            backupCheckpoint?("candidate-database-started")
            #endif
            let db = RedmineDatabase(configuration: config)
            try db.provision(charset: metadata.charset, collation: metadata.collation) {
                journal.databaseCreationPending = true
                try writeRedmineJournal(journal, context: candidate)
            }
            journal.databaseCreationPending = nil
            try writeRedmineJournal(journal, context: candidate)
            let sandbox = try redmineSQLSandboxArguments(config.context.settings, required: false)
            try importRedmineSQL(sql, config: config, termination: termination, sandbox: sandbox)
            let current = try fullRedmineDatabaseMetadata(db)
            guard current.inventory == metadata.inventory, current.collation == metadata.collation,
                  current.version.split(separator: ".").prefix(2) == metadata.version.split(separator: ".").prefix(2),
                  try redmineCounts(db) == info.counts else { throw backupError("database", candidate.site.id) }
            try verifyRedmineAttachments(db, attachments: candidate.attachments, work: content, expected: info.counts["attachments"])
            if importing { try disableImportIntegrations(["webhooks_enabled": true, "autofetch_changesets": true], db: db) }
            let versions = db.query("SELECT version FROM `\(candidate.database)`.schema_migrations", timeout: 30)
            guard versions.ok else { throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid")) }
            if let migrationIDs { try verifyStandardRedmineMigrations(db, ids: migrationIDs) }
            let applied = Set(versions.text.split(whereSeparator: \.isNewline).map(String.init))
            for entry in manifest.members where entry.kind == .file && entry.path.hasPrefix("site/app/plugins/") {
                let parts = entry.path.split(separator: "/")
                guard parts.count == 7, parts[4] == "db", parts[5] == "migrate", parts[6].hasSuffix(".rb"),
                      let number = parts[6].split(separator: "_").first.flatMap({ UInt64($0) }) else { continue }
                guard applied.contains("\(number)-\(parts[3])") else { throw backupError("pending-plugin", String(parts[3])) }
            }
            let checks = """
                files = Dir.glob(Rails.root.join('db/migrate/*.rb')).map { |p| File.basename(p).split('_').first.to_i.to_s }
                Redmine::Plugin.all.each { |p| files.concat(p.migrations.map { |v| "#{v}-#{p.id}" }) }
                actual = ActiveRecord::Base.connection.select_values("SELECT version FROM schema_migrations")
                abort unless actual.sort == files.sort
                abort unless File.realpath(Attachment.storage_path) == File.realpath(ENV.fetch('LOCALREDMINE_REDMINE_ATTACHMENTS'))
                """
            let isolation = importing ? "\nabort if ActionMailer::Base.perform_deliveries || Setting.webhooks_enabled? || Setting.autofetch_changesets?" : ""
            let migrations = redmineRailsCommand(["runner", checks], config: config, termination: termination)
            guard migrations.ok else { throw LocalWebError(StoredMessage("redmine.restored-migrations-invalid")) }
            if importing {
                guard redmineRailsCommand(["runner", isolation], config: config, termination: termination).ok
                else { throw backupError("integration-check") }
            }
        }
        try verify.finishing { try cleanRedmineWorkspace(candidate) }
        journal.stage = .complete
        journal.savedLAN = .init()
        journal.requiresDatabaseCipherKey = !entryIsMissing(candidate.cipherKey)
        return journal
    }

    func importFullRedmine(_ manifest: SiteBackupManifest, content: URL, work: URL, id: String,
                           settings: Settings, gemCache: URL?, allowGemDownload: Bool, confirm: Bool, trustSiteCode: Bool) throws -> SiteBackupResult {
        guard let info = manifest.redmine, let release = info.distribution else { throw backupError("invalid") }
        let site = Site(id: id, name: manifest.name, path: id, kind: .redmine, database: "lw_" + id,
                        creationId: UUID(), redmine: .init(release))
        try site.validate(in: settings)
        let active = try RedmineContext(settings: settings, site: site, home: layout.root)
        var result = SiteBackupResult()
        result.registry = settings.sites.path
        result.destination = active.files.root.path
        result.schema = site.database
        result.dryRun = !confirm
        result.notice = coreText("siteBackup.redmine-gems")
        let verified = try fullRedmineReference(release, context: active, in: work, gemCache: gemCache, allowGemDownload: allowGemDownload)
        let assessment = try RedmineBackupCode.assess(manifest.members, read: RedmineBackupCode.reader(at: content.appending(path: "site/app")),
                                                      using: verified?.reference ?? .legacy)
        result.redmineImport = assessment
        result.addNotes(RedmineImportAssessment.settingsNotes(assessment.managedSettings, placed: false))
        if confirm {
            try assessment.requireAdmission(trustingCode: trustSiteCode)
            try reconcileFullBackupWork(settings, keeping: work)
        }
        do { try requireNewRedmineDestination(active) }
        catch { if confirm { throw error }; result.conflicts = [error.localizedDescription]; return result }
        guard confirm else { return result }
        let cache = try requireFullGemCache(gemCache, allowDownload: allowGemDownload)
        let reserved = try reservedRedminePorts(except: id, settings: settings)
        let ports = try allocateRedminePorts(excluding: reserved)
        let candidate = try RedmineContext(settings: settings, site: site, home: layout.root, workspace: work.appending(path: "candidate"))
        try createRedmineWorkspace(candidate, ports: ports, locale: info.locale) { _ in }
        let original = try candidate.journal()
        let ready = try prepareFullRedmineCandidate(candidate, manifest: manifest, content: content, journal: original,
                                                   cache: cache, importing: true, reference: verified?.reference,
                                                   migrationIDs: verified?.migrationIDs)
        try writeRedmineJournal(ready, context: candidate)
        try registerRedmineCandidate(candidate, as: active, ready: ready)
        result.notice = coreText("siteBackup.redmine-gems")
        result.addNotes(RedmineImportAssessment.settingsNotes(assessment.managedSettings, placed: true))
        result.url = "http://127.0.0.1:\(ports.web)/"
        return result
    }

    func fullRedmineReference(_ release: RedmineDistribution, context: RedmineContext, in work: URL,
                              gemCache: URL?, allowGemDownload: Bool) throws -> (reference: RedmineBackupCode.Reference, migrationIDs: Set<UInt64>)? {
        guard release != .legacy else { return nil }
        let staging = work.appending(path: ".reference-\(UUID())")
        try fs.createDirectory(at: staging, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? removeIfPresent(staging) }
        let termination = RedmineTermination()
        let source = RedmineReleaseSource.current
        _ = try source.resolve(recorded: release, in: staging, termination: termination)
        let app = try source.extract(release, archive: nil, in: staging, termination: termination, progress: { _ in })
        let software = RedmineSoftware(settings: context.settings)
        try software.check()
        try software.checkRubyRequirement(in: app)
        let hashes = try RedmineBackupCode.Reference.shippedFiles(app)
        let migrations = try RedmineDistribution.migrationIDs(in: app)
        if let reference = try? RedmineBackupCode.Reference.read(release, from: context.gems), reference.hashes == hashes {
            return (reference, migrations)
        }
        let cache = try requireFullGemCache(gemCache, allowDownload: allowGemDownload)
        let args = try prepareGemCache(cache, app: app)
        try writeRedminePrivate(Data("gem 'puma', group: :production\n".utf8),
                                to: app.appending(path: "Gemfile.local"), privateParent: false)
        var environment = commandEnvironment
        environment["PATH"] = software.ruby.deletingLastPathComponent().path + ":" + commandEnvironment["PATH"]!
        environment["BUNDLE_APP_CONFIG"] = staging.appending(path: "bundle").path
        environment["BUNDLE_USER_HOME"] = environment["BUNDLE_APP_CONFIG"]
        environment["BUNDLE_GEMFILE"] = app.appending(path: "Gemfile").path
        environment["BUNDLE_PATH"] = staging.appending(path: "gems").path
        environment["BUNDLE_LOCKFILE_CHECKSUMS"] = "false"
        environment["BUNDLE_WITHOUT"] = "development:test"
        environment["BUNDLE_BUILD__MYSQL2"] = software.mysql2BuildOptions
        let bundle = command(software.ruby, [software.bundle.path, "install"] + args, environment: environment, timeout: 3600,
                             captureErrors: false, workingDirectory: app, cancelled: { termination.requested })
        guard bundle.ok else { throw backupError("redmine-gems") }
        return (try .init(distribution: release, hashes: hashes, standardApp: app), migrations)
    }

    func requireNewRedmineDestination(_ active: RedmineContext) throws {
        let site = active.site, settings = active.settings, id = site.id
        try requireNoBackupRestore(id)
        try requireRedmineMaintenanceAccess(id)
        try requireNoRedmineImport(id)
        try requireNoSharedRedmineGenerations(active)
        guard entryIsMissing(active.files.root), entryIsMissing(active.agentFile),
              entryIsMissing(layout.root.appending(path: "redmine-unregistration/" + id + ".json")),
              try !agentLoaded(active), try !RedmineLaunchd.live.daemonPresent(active) else { throw backupError("destination", id) }
        _ = try checkedSites(SiteRegistry(settings).sites + [site], in: settings)
    }

    func registerRedmineCandidate(_ candidate: RedmineContext, as active: RedmineContext, ready: RedmineJournal) throws {
        let site = active.site, settings = active.settings, id = site.id
        try requireNewRedmineDestination(active)
        try candidate.removeShortSocketDirectory()
        try ready.ports.all.forEach { try Endpoint.tcp($0).checkUnused() }
        let parent = active.files.root.deletingLastPathComponent()
        try directory(parent, privateAccess: true)
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        guard renamex_np(candidate.files.root.path, active.files.root.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("volume", id) }
        do {
            _ = try requireInstalledRedmine(active)
            _ = try SiteRegistry.apply(.add(SiteRegistry.registration(for: site)), id: id, in: settings)
        } catch {
            try rethrowAfterCleanup(error) {
                guard try !SiteRegistry(settings).sites.contains(where: { $0.id == id }),
                      try FolderIdentity(active.files.root) == ready.workspace,
                      renamex_np(active.files.root.path, candidate.files.root.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
            }
        }
    }
}
