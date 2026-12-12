import Darwin
import Foundation

public struct MAMPWordPressSite: Identifiable, Sendable {
    public var id: URL { folder }
    public let folder: URL
    public let database: String
    public let tablePrefix: String
    public let multisite: Bool
}

public struct MAMPSiteDiscovery: Sendable {
    public let sites: [MAMPWordPressSite]
    public let mysqlRunning: Bool
}

public enum MAMPSiteImportStage: String, Sendable {
    // Preserve the existing raw values used in migration records and by callers.
    case preflight = "事前確認"
    case dump = "MAMP の DB をダンプ"
    case compare = "MariaDB で試験復元"
    case copy = "サイトフォルダをコピー"
    case configure = "WordPress の接続設定を書き換え"
    case register = "サイトを登録"
    case database = "DB を取り込み"
    case start = "サイトを起動"
    case replace = "WordPress の URL を置換"
    case verify = "サイトの動作を確認"
    case cleanup = "取り込み先を後片付け"

    public var progressLabel: String { coreText("mampSiteImport.progress", label) }

    public var label: String {
        switch self {
        case .preflight: coreText("mampSiteImport.stage.preflight")
        case .dump: coreText("mampSiteImport.stage.dump")
        case .compare: coreText("mampSiteImport.stage.compare")
        case .copy: coreText("mampSiteImport.stage.copy")
        case .configure: coreText("mampSiteImport.stage.configure")
        case .register: coreText("mampSiteImport.stage.register")
        case .database: coreText("mampSiteImport.stage.database")
        case .start: coreText("mampSiteImport.stage.start")
        case .replace: coreText("mampSiteImport.stage.replace")
        case .verify: coreText("mampSiteImport.stage.verify")
        case .cleanup: coreText("mampSiteImport.stage.cleanup")
        }
    }
}

public struct MAMPSiteImportResult: Sendable {
    public let url: URL
    public let job: URL
    public let warnings: [String]
}

extension Discovery {
    public static func mampWordPressSites() throws -> MAMPSiteDiscovery {
        let mamp = try MAMPInstallation()
        try requireRealDirectory(mamp.data)
        return MAMPSiteDiscovery(sites: mampWordPressSites(in: mamp.htdocs), mysqlRunning: try mamp.running())
    }

    static func mampWordPressSites(in htdocs: URL) -> [MAMPWordPressSite] {
        let folders = (try? fs.contentsOfDirectory(at: htdocs, includingPropertiesForKeys: nil)) ?? []
        return folders.sorted { $0.path < $1.path }.compactMap {
            try? MAMPWordPressConfig(folder: $0).site
        }
    }
}

struct MAMPWordPressConfig {
    let site: MAMPWordPressSite
    let databaseHost: String?
    let original: Data
    let text: String

    init(folder: URL, managedSchema: String? = nil) throws {
        try requireRealDirectory(folder)
        let config = folder.appending(path: "wp-config.php")
        var info = stat()
        guard lstat(config.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw LocalWebError(StoredMessage("mampSiteImport.selected-folder-does-not-contain-regular-wp"))
        }
        original = try Data(contentsOf: config)
        guard let text = String(data: original, encoding: .utf8) else {
            throw LocalWebError(StoredMessage("mampSiteImport.cannot-read-wp-config-php-as-utf"))
        }
        let analyzed: String
        if let schema = managedSchema {
            guard validDatabase(schema), text.components(separatedBy: localWordPressConnectionBlock).count == 2 else {
                throw backupError("wordpress", folder.lastPathComponent)
            }
            analyzed = text.replacingOccurrences(of: localWordPressConnectionBlock, with:
                "define('DB_NAME','\(schema)'); define('DB_USER','local'); define('DB_PASSWORD',''); define('DB_HOST','localhost');")
        } else { analyzed = text }
        self.text = analyzed
        func captures(_ pattern: String) -> [String] {
            wordpressMatches(pattern, in: analyzed).compactMap { match in
                Range(match.range(at: 1), in: analyzed).map { String(analyzed[$0]) }
            }
        }
        let databases = captures(#"(?i)\bdefine\s*\(\s*['"]DB_NAME['"]\s*,\s*['"]([A-Za-z0-9_-]+)['"]\s*\);"#)
        let hosts = captures(#"(?i)\bdefine\s*\(\s*['"]DB_HOST['"]\s*,\s*['"]([A-Za-z0-9_.:/ -]+)['"]\s*\);"#)
        databaseHost = hosts.count == 1 ? hosts[0] : nil
        let prefixes = captures(#"\$table_prefix\s*=\s*['"]([A-Za-z0-9_]*)['"]\s*;"#)
        let multisiteDefinitions = wordpressMatches(#"(?i)\bdefine\s*\(\s*['"]MULTISITE['"]\s*,"#, in: text)
        let multisiteDisabled = wordpressMatches(#"(?i)\bdefine\s*\(\s*['"]MULTISITE['"]\s*,\s*false\s*\);"#, in: text)
        let legacy = wordpressMatches(#"(?i)\bdefine\s*\(\s*['"](?:SUBDOMAIN_INSTALL|VHOST|SUNRISE)['"]\s*,"#, in: text)
        let multisite = multisiteDefinitions.isEmpty ? !legacy.isEmpty :
            multisiteDefinitions.count != 1 || multisiteDisabled.count != 1
        guard databases.count == 1, prefixes.count == 1 else {
            throw LocalWebError(StoredMessage("mampSiteImport.cannot-identify-database-name-table-prefix-wp"))
        }
        site = MAMPWordPressSite(folder: folder, database: databases[0], tablePrefix: prefixes[0], multisite: multisite)
    }
}

struct MAMPSiteImportOperations {
    let requireStopped: () throws -> Void
    let dump: (MAMPWordPressConfig, (URL) -> Void) throws -> URL
    let compare: (URL) throws -> Void
    let importDB: (Site, URL, URL) throws -> Void
    let start: (Site) throws -> Void
    var request: (URL) -> CommandResult = mampHTTPResponse
    var verifyDatabase: (MAMPWordPressDatabaseTarget, WordPressCLI) throws -> Void = { try $0.verify($1) }
}

extension LocalStack {
    public func importMAMPSite(folder: URL, id: String, path: String? = nil, name: String? = nil,
                               php: String? = nil,
                               progress: (MAMPSiteImportStage) -> Void = { _ in }) throws -> MAMPSiteImportResult {
        try importMAMPSite(folder: folder, id: id, path: path, name: name, php: php,
                           installation: MAMPInstallation.init, progress: progress)
    }

    func importMAMPSite(folder: URL, id: String, path: String?, name: String?, php: String?,
                        installation: @escaping () throws -> MAMPInstallation,
                        progress: (MAMPSiteImportStage) -> Void) throws -> MAMPSiteImportResult {
        var detectedServer: (installation: MAMPInstallation, version: String)?
        return try performMAMPSiteImport(folder: folder, id: id, path: path, name: name, php: php,
                           documentRoots: { Discovery.mampRoots().map { $0.appending(path: "htdocs") } },
                           progress: progress, mysqlVersion: { detectedServer?.version },
                           operations: MAMPSiteImportOperations(
                            requireStopped: {
                                let mamp = try installation()
                                try requireRealDirectory(mamp.data)
                                try mamp.requireStopped()
                                detectedServer = (mamp, try mamp.detectServerVersion())
                            },
                            dump: { config, jobCreated in
                                try dumpMAMPLocked(databases: [config.site.database], source: config,
                                                   detectedServer: detectedServer, jobCreated: jobCreated)
                            },
                            compare: { _ = try compareMAMPLocked(job: $0) },
                            importDB: { try importMAMPLocked(site: $0.id, job: $1, keepDatabaseRunning: false,
                                                            previousData: $2, expected: $0) },
                            start: { try startLocked(site: $0.id, expected: $0) }
                           ))
    }

    #if DEBUG
    func importMAMPSiteForTesting(folder: URL, id: String, path: String?, name: String?, php: String?,
                                 documentRoots: () -> [URL] = { [] },
                                 progress: (MAMPSiteImportStage) -> Void = { _ in },
                                 operations: MAMPSiteImportOperations) throws -> MAMPSiteImportResult {
        try performMAMPSiteImport(folder: folder, id: id, path: path, name: name, php: php,
                                  documentRoots: documentRoots, progress: progress, operations: operations)
    }
    #endif

    private func performMAMPSiteImport(folder: URL, id: String, path: String?, name: String?, php: String?,
                                      documentRoots: () -> [URL], progress: (MAMPSiteImportStage) -> Void,
                                      mysqlVersion: () -> String? = { nil },
                                      operations: MAMPSiteImportOperations) throws -> MAMPSiteImportResult {
        var stage = MAMPSiteImportStage.preflight
        var job: URL?
        func report(_ next: MAMPSiteImportStage) {
            stage = next
            progress(next)
        }
        do {
            report(.preflight)
            let source = canonical(folder)
            guard !inside(layout.root, source), !inside(source, layout.root) else {
                throw LocalWebError(StoredMessage("mampSiteImport.source-folder-overlaps-local-root"))
            }
            let config = try MAMPWordPressConfig(folder: source)
            guard !config.site.multisite else {
                throw LocalWebError(StoredMessage("mampSiteImport.multisite-see-stage-4-migration-procedure-docs"))
            }
            try WordPressContentDirectory.requireNoDatabaseDropIn(in: config)
            guard !documentRoots().contains(where: { canonical($0).path == source.path }) else {
                throw LocalWebError(StoredMessage("mampSiteImport.mamp-document-root-may-contain-other-sites"))
            }
            try requireRealDirectory(folder)
            let revised = try localWordPressConfig(config.text)
            try checkMAMPSiteContents(source)
            return try locked {
                try requireDatabaseAdminReleased()
                let settings = try settings()
                let sites = try readSites(settings)
                let available = installations(settings)
                let series = try selectedPHP(kind: .wordpress, requested: php, available: available)
                let schema = config.site.database
                var site = Site(id: id, name: name ?? id, path: path ?? id, kind: .wordpress,
                                database: schema, php: series, createdFolder: true, creationId: UUID())
                try requireNoDeletion(site)
                _ = try checkedSites(sites + [site], in: settings)
                try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: true)
                let cli = try WordPressCLI(settings: settings, layout: layout, site: site, php: available[series ?? ""]?.cli)
                let destination = cli.folder
                guard !inside(canonical(settings.sharedRoot), source),
                      !mampFoldersOverlap(source, settings.htdocs), !mampFoldersOverlap(source, destination) else {
                    throw LocalWebError(StoredMessage("mampSiteImport.source-overlaps-data-folder-or-import-destination"))
                }
                try WordPressContentDirectory.requireNoDatabaseDropIn(in: config, placingAt: destination)
                try checkMAMPDestination(destination)
                let store = GenerationStore(site: site, settings: settings, layout: layout)
                let connection = siteConfig(id, layout: layout)
                try requireRealDirectory(settings.dumps, mayBeMissing: true)
                guard entryIsMissing(store.folder), entryIsMissing(store.stateFile), entryIsMissing(connection),
                      try restoreFiles().entries.isEmpty,
                      try entryIsMissing(layout.account) || decode(Accounts.self, from: layout.account).sites[id] == nil else {
                    throw LocalWebError(StoredMessage("mampSiteImport.generation-local-configuration-or-incomplete-database-restore"))
                }
                let previousPublication = try publicationState()
                let hadPublicationFile = !entryIsMissing(publicationFile)
                let previousApacheConfig = entryIsMissing(layout.apache) ? nil : try Data(contentsOf: layout.apache)
                let apacheWasRunning = owned(readRecord("apache", layout)) != nil
                let databaseWasRunning = owned(readRecord("mariadb", layout)) != nil
                let previousFPM = recordedFPM()
                let db = Database(settings: settings, layout: layout)
                try operations.requireStopped()

                report(.dump)
                let migration = try operations.dump(config) { job = $0 }
                job = migration
                report(.compare)
                try operations.compare(migration)

                let token = UUID().uuidString.lowercased()
                let localStage = layout.staging.appending(path: "mamp-site-\(token)")
                let copied = localStage.appending(path: "site")
                let sharedStage = settings.sharedRoot.appending(path: ".mamp-site-\(token)")
                let readyFolder = sharedStage.appending(path: "site")
                let backup = layout.backups.appending(path: "\(id)-\(token)-wp-config.php")
                let previousData = layout.backups.appending(path: "restore-\(token)")
                var folders: [URL] = []
                var preserved: [String] = []
                func retireStage(_ stage: URL) throws {
                    try removeEmptyDirectory(stage)
                    if !entryIsMissing(stage) {
                        let target = migration.appending(path: "recovered-\(UUID())")
                        preserved.append(try preserveFailedFolder(stage, at: target))
                    }
                }
                var undo: [(String, () throws -> Void)] = []
                var started: [String] = []
                var apacheChanged = false
                var registered = false
                var databaseTouched = false
                do {
                    report(.copy)
                    try fs.createDirectory(at: localStage, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
                    undo.append(("mampSiteImport.local-staging-area-copy", { try retireStage(localStage) }))
                    try fs.copyItem(at: source, to: copied)
                    let excluded = try quarantineConfigBackups(in: copied, job: migration)
                    try checkMAMPSiteContents(copied)
                    let copiedWordPress = try MAMPWordPressConfig(folder: copied)
                    try WordPressContentDirectory.requireNoDatabaseDropIn(in: copiedWordPress, placingAt: destination)

                    report(.configure)
                    let copiedConfig = copied.appending(path: "wp-config.php")
                    guard copiedWordPress.original == config.original,
                          try Data(contentsOf: copiedConfig) == config.original else {
                        throw LocalWebError(StoredMessage("mampSiteImport.source-wp-config-php-changed-during-copying"))
                    }
                    try config.original.write(to: backup, options: .withoutOverwriting)
                    undo.append(("mampSiteImport.wp-config-php-backup", { try removeIfPresent(backup) }))
                    guard chmod(backup.path, 0o400) == 0 else {
                        throw LocalWebError(StoredMessage("mampSiteImport.cannot-make-wp-config-php-backup-read"))
                    }
                    let permissions = try fs.attributesOfItem(atPath: copiedConfig.path)[.posixPermissions]
                    try LocalWebCore.save(revised, to: copiedConfig)
                    if let permissions { try fs.setAttributes([.posixPermissions: permissions], ofItemAtPath: copiedConfig.path) }
                    guard command(cli.php, ["-n", "-l", copiedConfig.path], timeout: 15, discardOutput: true).ok else {
                        throw LocalWebError(StoredMessage("mampSiteImport.cannot-verify-php-syntax-revised-wp-config"))
                    }

                    // Only the rewritten copy may enter the shared root.
                    try fs.createDirectory(at: sharedStage, withIntermediateDirectories: false,
                                           attributes: [.posixPermissions: 0o700])
                    undo.append(("mampSiteImport.shared-staging-area-copy", { try retireStage(sharedStage) }))
                    try fs.moveItem(at: copied, to: readyFolder)
                    try retireStage(localStage)

                    report(.register)
                    try checkMAMPDestination(destination)
                    var parent = settings.htdocs
                    for segment in site.path.split(separator: "/").dropLast() {
                        parent.append(path: String(segment))
                        if entryIsMissing(parent) {
                            try fs.createDirectory(at: parent, withIntermediateDirectories: false)
                            folders.append(parent)
                        } else {
                            try requireRealDirectory(parent)
                        }
                    }
                    // Prevent htdocs mode from serving the copied site before it is registered.
                    if apacheWasRunning, previousPublication.currentMode != .site {
                        apacheChanged = true
                        try drainApache()
                    }
                    if entryIsMissing(destination) {
                        let placed = try FolderIdentity(readyFolder)
                        guard renamex_np(readyFolder.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                            throw LocalWebError(StoredMessage("mampSiteImport.cannot-place-site-folder-from-shared-staging"))
                        }
                        site.folderIdentity = placed
                        undo.append(("mampSiteImport.copied-site-folder", {
                            guard (try? FolderIdentity(destination)) == placed else { return }
                            preserved.append(try preserveFailedFolder(destination, at: migration.appending(path: "incomplete-site")))
                        }))
                    } else {
                        // Keep the user's directory, including its permissions and identity.
                        let existing = try FolderIdentity(destination)
                        site.createdFolder = nil
                        for name in try fs.contentsOfDirectory(atPath: readyFolder.path) {
                            let from = readyFolder.appending(path: name)
                            let to = destination.appending(path: name)
                            guard try FolderIdentity(destination) == existing,
                                  renamex_np(from.path, to.path, UInt32(RENAME_EXCL)) == 0 else {
                                throw LocalWebError(StoredMessage("mampSiteImport.cannot-place-copy-into-existing-folder"))
                            }
                            undo.append(("mampSiteImport.placed-item", {
                                guard (try? FolderIdentity(destination)) == existing, !entryIsMissing(to) else { return }
                                guard renamex_np(to.path, from.path, UInt32(RENAME_EXCL)) == 0 else {
                                    throw LocalWebError(StoredMessage("mampSiteImport.cannot-archive-placed-item"))
                                }
                            }))
                        }
                    }
                    let registration = try SiteRegistry.registration(for: site)
                    try update(sites + [site], changed: site, settings: settings, available: available,
                               change: .add(registration))
                    registered = true
                    undo.append(("mampSiteImport.site-registration", {
                        try SiteRegistry.apply(.remove(registration), id: id, in: settings, allowSharedDatabase: true)
                    }))

                    report(.database)
                    try store.requireCurrentRegistration()
                    databaseTouched = true
                    try startDatabase(db, started: &started)
                    try db.requireUnusedSchema(schema)
                    try revokeNewSchemaGrants(db, schema)
                    undo.append(("mampSiteImport.previous-database-data-backup", {
                        guard entryIsMissing(restoreFile) else { return }
                        try removeIfPresent(previousData)
                    }))
                    undo.append(("mampSiteImport.local-settings", {
                        try db.forgetCredentials(for: id)
                    }))
                    undo.append(("mampSiteImport.database-connection-settings", { try removeIfPresent(connection) }))
                    undo.append(("mampSiteImport.local-generation-state", {
                        guard entryIsMissing(restoreFile) else { return }
                        try removeIfPresent(store.stateFile)
                    }))
                    undo.append(("mampSiteImport.database-account", {
                        try store.requireCurrentRegistration()
                        try recoverRestore(for: site)
                        try startDatabase(db, started: &started)
                        let state = try store.state()
                        if state.creationId == nil {
                            // Failure before the imported state committed: only continue if both names are free.
                            try db.requireUnusedSchema(schema)
                            return
                        }
                        guard state.creationId == site.creationId, state.database == schema,
                              try !store.otherLocalSiteUses(schema) else { throw CreationMismatch() }
                        try store.requireCurrentRegistration()
                        try db.dropDatabase(schema)
                        try store.requireCurrentRegistration()
                        try db.dropAccount(schema)
                    }))
                    apacheChanged = true
                    try store.requireCurrentRegistration()
                    try operations.importDB(site, migration, previousData)

                    // The SQL restore is restricted to the new schema. Check the WordPress
                    // connection before publishing or touching the copied site's URLs.
                    try startDatabase(db, started: &started)
                    let databaseTarget = MAMPWordPressDatabaseTarget(site: config.site, layout: layout)
                    try operations.verifyDatabase(databaseTarget, cli)

                    report(.start)
                    let probe = layout.health.appending(path: "probe-\(id).php")
                    if entryIsMissing(probe) {
                        undo.append(("mampSiteImport.site-health-check-settings", { try removeIfPresent(probe) }))
                    }
                    try store.requireCurrentRegistration()
                    try operations.start(site)
                    let url = URL(string: "http://localhost:\(settings.sitePort)/\(site.path)")!
                    report(.replace)
                    try store.requireCurrentRegistration()
                    let originals = try wordpressURLs(config.site, db: db)
                    try replaceMAMPURLs(cli: cli, target: databaseTarget, originals: [originals.home, originals.site],
                                        url: url, job: migration)
                    let warnings = try adjustMAMPRewriteRules(
                        at: destination.appending(path: ".htaccess"), home: originals.home, url: url,
                        backup: layout.backups.appending(path: "\(id)-\(token)-htaccess"), job: migration)
                    report(.verify)
                    try store.requireCurrentRegistration()
                    try verifyMAMPSite(db: db, cli: cli, source: config.site, url: url, request: operations.request)
                    try removeEmptyDirectory(readyFolder)
                    try retireStage(sharedStage)
                    let notices = (excluded.isEmpty ? [] : [coreText("mampSiteImport.old-configuration-version-control-items-were-archived") + excluded.joined(separator: Localization.listSeparator)])
                        + preserved.map { coreText("mampSiteImport.working-folder-archived-at", String(describing: $0)) }
                    return MAMPSiteImportResult(url: url, job: migration, warnings: warnings + notices)
                } catch {
                    progress(.cleanup)
                    defer {
                        if databaseTouched, !databaseWasRunning, started.contains("mariadb") {
                            try? stop("mariadb")
                        }
                    }
                    let detail = redacted(error.localizedDescription)
                    var failures: [String] = []
                    func clean(_ messageKey: String, _ action: () throws -> Void) {
                        do { try action() }
                        catch { failures.append(coreText(messageKey)) }
                    }
                    if apacheChanged && owned(readRecord("apache", layout)) != nil {
                        clean("mampSiteImport.stop-publishing-apache") { try drainApache() }
                    }
                    do {
                        for (messageKey, action) in undo.reversed() {
                            if registered {
                                // A sync replacement owns the target from this point onward.
                                try store.requireCurrentRegistration()
                            } else if try readSites(settings).contains(where: { $0.id == id ||
                                mampFoldersOverlap(settings.htdocs.appending(path: $0.path), destination) }) {
                                throw CreationMismatch()
                            }
                            if messageKey == "mampSiteImport.site-registration" || messageKey == "mampSiteImport.database-account" {
                                try action()
                                if messageKey == "mampSiteImport.site-registration" { registered = false }
                            } else { clean(messageKey, action) }
                        }
                        for folder in folders.reversed() {
                            clean("mampSiteImport.parent-folder-created-during-import") {
                                try removeEmptyDirectory(folder)
                            }
                        }
                    } catch {
                        failures.append(coreText("mampSiteImport.cleanup-site-stopped", String(describing: redacted(error.localizedDescription))))
                    }
                    if databaseTouched && databaseWasRunning {
                        clean("mampSiteImport.mariadb-state-before-import") { try startDatabase(db, started: &started) }
                    }
                    if apacheChanged {
                        if apacheWasRunning {
                            clean("mampSiteImport.apache-publication-state-before-import") {
                                var publicationSites = try readSites(settings)
                                if previousPublication.currentMode != .site, !failures.isEmpty, !entryIsMissing(destination),
                                   !publicationSites.contains(where: { $0.path == site.path && $0.database != nil }) {
                                    // Keep the retained WordPress copy outside the htdocs publication.
                                    publicationSites.append(site)
                                }
                                try applyPublication(previousPublication, sites: publicationSites, settings: settings,
                                                     available: available, started: &started, reviewedSites: sites)
                            }
                        } else {
                            for service in recordedFPM() where !previousFPM.contains(service) {
                                clean(service) { try stop(service) }
                            }
                            clean("mampSiteImport.publication-state") {
                                if hadPublicationFile { try encode(previousPublication, to: publicationFile) }
                                else { try removeIfPresent(publicationFile) }
                            }
                            clean("mampSiteImport.local-apache-settings") {
                                if let previousApacheConfig { try previousApacheConfig.write(to: layout.apache, options: .atomic) }
                                else { try removeIfPresent(layout.apache) }
                            }
                        }
                    }
                    if databaseTouched, !databaseWasRunning,
                       started.contains("mariadb") || owned(readRecord("mariadb", layout)) != nil {
                        clean("mampSiteImport.stop-mariadb") { try stop("mariadb") }
                    }
                    let cleanup = failures.isEmpty ? "" : coreText("mampSiteImport.cleanup-failed", String(describing: failures.joined(separator: Localization.listSeparator)))
                    let message = detail + cleanup + preserved.map { coreText("mampSiteImport.folder-archived-at", String(describing: $0)) }.joined()
                    if error is MariaDBRestartRequired { throw MariaDBRestartRequired(message) }
                    throw LocalWebError(message)
                }
            }
        } catch {
            var failure = (error as? MAMPImportFailure)
                ?? MAMPImportFailure(kind: .other, stage: .site(stage), version: mysqlVersion(),
                                     reason: .text(redacted(error.localizedDescription)),
                                     requiresDatabaseRestart: error is MariaDBRestartRequired)
            if let job {
                try? LocalWebCore.save(coreText("mampSiteImport.failed-stage", failure.stage.label), to: job.appending(path: "site-import-error.txt"))
                failure.job = job
            }
            throw failure
        }
    }
}

func mampFoldersOverlap(_ first: URL, _ second: URL) -> Bool {
    func contains(_ ancestor: URL, _ candidate: URL) -> Bool {
        let parent = canonical(ancestor)
        var item = canonical(candidate)
        let identity = try? FolderIdentity(parent)
        while true {
            if item.path == parent.path || (identity != nil && (try? FolderIdentity(item)) == identity) { return true }
            if item.path == "/" { return false }
            item.deleteLastPathComponent()
        }
    }
    return contains(first, second) || contains(second, first)
}

private let repositories: Set<String> = [".git", ".svn", ".hg"]

func quarantineConfigBackups(in copy: URL, job: URL) throws -> [String] {
    let names = try fs.contentsOfDirectory(atPath: copy.path).filter {
        let name = $0.lowercased()
        guard $0 != "wp-config.php", $0 != "wp-config-sample.php" else { return false }
        if repositories.contains(name) { return true }
        guard name.contains("wp-config") else { return false }
        return (name.hasPrefix("wp-config") && name.hasSuffix(".php")) || name.hasPrefix("wp-config.php.") ||
            [".bak", ".backup", ".orig", ".old", ".save", ".tmp", ".rej", "~"].contains(where: name.hasSuffix) ||
            (name.hasPrefix("#") && name.hasSuffix("#")) || name.hasPrefix(".#") || name.hasPrefix(".wp-config") ||
            name.range(of: #"\A(?:wp-config[\s\S]*\.php|wp-config_php)\.s[a-z]{2}\z"#,
                       options: .regularExpression) != nil
    }.sorted()
    let archive = job.appending(path: "excluded-configs")
    var excluded: [String] = []
    for name in names {
        let file = copy.appending(path: name)
        var info = stat()
        guard lstat(file.path, &info) == 0 else { throw LocalWebError(StoredMessage("mampSiteImport.cannot-verify-item-archive")) }
        let isDirectory = info.st_mode & S_IFMT == S_IFDIR
        if isDirectory && name.lowercased().hasPrefix(".wp-config") { continue }
        guard info.st_mode & S_IFMT == S_IFREG || isDirectory && repositories.contains(name.lowercased()) else {
            throw LocalWebError(StoredMessage("mampSiteImport.cannot-verify-type-item-archive"))
        }
        if excluded.isEmpty {
            try fs.createDirectory(at: archive, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        let target = archive.appending(path: name)
        try fs.moveItem(at: file, to: target)
        // The enclosing 0700 archive also protects repository contents and their original modes.
        guard chmod(target.path, isDirectory ? 0o700 : 0o600) == 0 else {
            throw LocalWebError(StoredMessage("mampSiteImport.cannot-protect-archive-location-old-settings"))
        }
        excluded.append(name)
    }
    if !excluded.isEmpty {
        try encode(excluded, to: job.appending(path: "excluded-configs.json"))
    }
    return excluded
}

func checkMAMPDestination(_ folder: URL) throws {
    if entryIsMissing(folder) { return }
    try requireRealDirectory(folder)
    guard try fs.contentsOfDirectory(atPath: folder.path).isEmpty else {
        throw LocalWebError(StoredMessage("mampSiteImport.destination-site-folder-not-empty"))
    }
}

private func checkMAMPSiteContents(_ root: URL) throws {
    let keys: Set<URLResourceKey> = [.isSymbolicLinkKey, .isDirectoryKey, .isRegularFileKey]
    var listingFailed = false
    guard let entries = fs.enumerator(at: root, includingPropertiesForKeys: Array(keys), errorHandler: { _, _ in
        listingFailed = true
        return false
    }) else { throw LocalWebError(StoredMessage("mampSiteImport.cannot-inspect-site-folder")) }
    var inRepository = false
    for case let file as URL in entries {
        let info = try file.resourceValues(forKeys: keys)
        if entries.level == 1 {
            inRepository = repositories.contains(file.lastPathComponent.lowercased()) && info.isDirectory == true
        }
        if !inRepository, entries.level > 1, file.lastPathComponent.lowercased() == "wp-config.php", info.isDirectory != true {
            throw LocalWebError(StoredMessage("mampSiteImport.selected-folder-contains-another-wordpress-installation-nested"))
        }
        if info.isSymbolicLink == true {
            entries.skipDescendants()
            let link = try fs.destinationOfSymbolicLink(atPath: file.path)
            let target = file.deletingLastPathComponent().appending(path: link)
            guard !link.hasPrefix("/"), inside(canonical(target), root),
                  fs.fileExists(atPath: target.path) else {
                throw LocalWebError(StoredMessage("mampSiteImport.site-contains-symbolic-link-that-cannot-be"))
            }
        } else if info.isDirectory != true && info.isRegularFile != true {
            throw LocalWebError(StoredMessage("mampSiteImport.site-contains-items-other-than-regular-files"))
        }
    }
    guard !listingFailed else { throw LocalWebError(StoredMessage("mampSiteImport.cannot-inspect-site-folder")) }
}

func wordpressURLs(_ source: MAMPWordPressSite, db: Database) throws -> (home: String, site: String) {
    func read(_ option: String) throws -> String {
        let result = try db.serverValue(
            "SELECT option_value FROM `\(source.database)`.`\(source.tablePrefix)options` WHERE option_name = '\(option)'")
        guard let parsed = URLComponents(string: result),
              ["http", "https"].contains(parsed.scheme?.lowercased() ?? ""), parsed.host?.isEmpty == false,
              parsed.user == nil, parsed.password == nil, parsed.query == nil, parsed.fragment == nil,
              result.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil else {
            throw LocalWebError(StoredMessage("mampSiteImport.wordpress-does-not-contain-valid-http-url", String(describing: option)))
        }
        return result
    }
    return try (read("home"), read("siteurl"))
}

func mampURLPattern(_ original: String, destination: String) -> String {
    // WP-CLI applies PCRE to each unserialized string and serializes it again.
    func bounded(_ url: String, trailingSlash: Bool = false) -> String {
        let literal = NSRegularExpression.escapedPattern(for: url)
        let slash = trailingSlash ? #"(?:/(?=\z))?"# : ""
        let plain = literal + slash + #"(?=[/?#\s"<>]|\z)"#
        let quoted = "(?<=')" + literal + #"(?='(?:\)|\s|/?>|\z))"#
        let parenthesized = #"(?<=\()"# + literal + #"(?=\))"#
        return "(?:\(plain)|\(quoted)|\(parenthesized))"
    }
    let base = original.replacingOccurrences(of: #"/+\z"#, with: "", options: .regularExpression)
    let migrated = destination.hasPrefix(base) && destination != base ? "(?!\(bounded(destination)))" : ""
    return migrated + bounded(base, trailingSlash: original.hasSuffix("/"))
}

func mampReplacementSummary(_ result: CommandResult) -> String {
    let output = result.text.trimmingCharacters(in: .whitespacesAndNewlines)
    let count = matches(output, #"^[0-9]{1,18}\z"#) ? output : coreText("mampMigration.unknown")
    return coreText("mampSiteImport.exit-code-replacements", String(describing: result.code), String(describing: count))
}

struct MAMPWordPressDatabaseTarget {
    private struct Connection: Codable {
        let database: String
        let socket: String
        let datadir: String
        let prefix: String
        let transport: String
        let configuredName: String
        let configuredHost: String

        var description: String {
            "DB_NAME=\(configuredName), DB_HOST=\(configuredHost), DATABASE()=\(database), "
                + "socket=\(socket), datadir=\(datadir), transport=\(transport), $table_prefix=\(prefix)"
        }
    }

    private let expected: Connection
    private static let verified = "localredmine-db-verified"
    private static let diagnostic = "localredmine-db-target:"

    init(site: MAMPWordPressSite, layout: Layout) {
        let socket = canonical(layout.socket("mariadb")).path
        expected = Connection(database: site.database, socket: socket, datadir: canonical(layout.data).path,
                              prefix: site.tablePrefix, transport: "UNIX socket",
                              configuredName: site.database, configuredHost: "localhost:" + socket)
    }

    func verify(_ cli: WordPressCLI) throws {
        let result = try run(cli, arguments: ["eval", ";"], commandName: "eval")
        guard result.ok else { throw unavailable() }
    }

    func run(_ cli: WordPressCLI, arguments: [String], commandName: String, timeout: Double = 30) throws -> CommandResult {
        // Run the guard inside each WP-CLI invocation, after mu-plugins have loaded
        // and just before the command uses the same wpdb handle.
        let encoded = try JSONEncoder().encode(expected).base64EncodedString()
        let enablesWrites = commandName == "search-replace" && !arguments.contains("--dry-run")
        // WP-CLI's eval command loads WordPress from inside the command body.
        let hook = commandName == "eval" ? "after_wp_load" : "before_invoke:\(commandName)"
        let guardCode = """
            $localwebMayWrite = false;
            WP_CLI::add_hook('before_wp_load', static function () use (&$localwebMayWrite) {
                WP_CLI::add_wp_hook('query', static function ($query) use (&$localwebMayWrite) {
                    if ($localwebMayWrite || preg_match('/^\\s*(?:SELECT\\b|SHOW\\b|DESCRIBE\\b|SET\\s+(?:NAMES\\b|SESSION\\s+sql_mode\\s*=))/i', $query)) {
                        return $query;
                    }
                    return '';
                }, PHP_INT_MAX);
            });
            WP_CLI::add_hook('\(hook)', static function () use (&$localwebMayWrite) {
                $expected = json_decode(base64_decode('\(encoded)'), true);
                $actual = null;
                try {
                    global $wpdb;
                    if (get_class($wpdb) === 'wpdb' && $wpdb->dbh instanceof mysqli) {
                        $handle = $wpdb->dbh;
                        $probe = mysqli_query($handle, 'SELECT DATABASE(), @@socket, @@datadir');
                        if ($probe && ($row = mysqli_fetch_row($probe))) {
                            $hostInfo = mysqli_get_host_info($handle);
                            $actual = [
                                'database' => (string) $row[0],
                                'socket' => (string) $row[1],
                                'datadir' => rtrim((string) $row[2], '/'),
                                'prefix' => (string) $wpdb->prefix,
                                'transport' => str_ends_with($hostInfo, ' via UNIX socket') ? 'UNIX socket' : $hostInfo,
                                'configuredName' => (string) DB_NAME,
                                'configuredHost' => (string) DB_HOST,
                            ];
                        }
                    }
                } catch (Throwable $ignored) {}
                if ($actual !== null) {
                    $absoluteRealPath = static function ($path) {
                        return str_starts_with($path, '/') ? realpath($path) : false;
                    };
                    $normalized = $actual;
                    $normalized['socket'] = $absoluteRealPath($actual['socket']);
                    $normalized['datadir'] = $absoluteRealPath($actual['datadir']);
                    $configuredSocket = str_starts_with($actual['configuredHost'], 'localhost:')
                        ? $absoluteRealPath(substr($actual['configuredHost'], strlen('localhost:'))) : false;
                    $normalized['configuredHost'] = $configuredSocket === false ? false : 'localhost:' . $configuredSocket;
                    ksort($normalized);
                    ksort($expected);
                    if ($normalized === $expected) {
                        $localwebMayWrite = \(enablesWrites ? "true" : "false");
                        echo "\\n\(Self.verified)\\n";
                        return;
                    }
                }
                echo "\\n\(Self.diagnostic)", json_encode($actual), "\\n";
                WP_CLI::halt(1);
            });
            """
        let result = try cli.run(["--skip-plugins", "--skip-themes"] + arguments + ["--exec=\(guardCode)"],
                                 timeout: timeout, captureErrors: false)
        if let diagnostic = result.text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(Self.diagnostic) }) {
            let data = Data(diagnostic.dropFirst(Self.diagnostic.count).utf8)
            if let actual = try? JSONDecoder().decode(Connection.self, from: data) {
                throw LocalWebError(StoredMessage("mampSiteImport.database-target-mismatch", expected.description, actual.description))
            }
            throw unavailable()
        }
        var lines = result.text.components(separatedBy: "\n")
        guard let verified = lines.firstIndex(of: Self.verified) else { throw unavailable() }
        lines.remove(at: verified)
        return CommandResult(code: result.code, text: lines.joined(separator: "\n"))
    }

    private func unavailable() -> LocalWebError {
        LocalWebError(StoredMessage("mampSiteImport.database-target-unavailable", expected.description))
    }
}

func replaceMAMPURLs(cli: WordPressCLI, target: MAMPWordPressDatabaseTarget, originals: [String], url: URL, job: URL) throws {
    let destination = url.absoluteString
    let replacements = Set(originals).subtracting([destination]).sorted {
        $0.count == $1.count ? $0 < $1 : $0.count > $1.count
    }
    for (index, original) in replacements.enumerated() {
        let arguments = ["search-replace", mampURLPattern(original, destination: destination),
                         destination, "--all-tables-with-prefix", "--skip-columns=guid", "--regex",
                         "--format=count"]
        let record = job.appending(path: "wp-search-replace-\(index + 1).txt")
        let dryRun = try target.run(cli, arguments: arguments + ["--dry-run"], commandName: "search-replace", timeout: 180)
        let summary = coreText("mampSiteImport.dry-run", String(describing: mampReplacementSummary(dryRun)))
        try save(summary, to: record)
        guard dryRun.ok else { throw LocalWebError(StoredMessage("mampSiteImport.wp-cli-url-replacement-dry-run-failed", String(describing: record.lastPathComponent))) }
        let result = try target.run(cli, arguments: arguments, commandName: "search-replace", timeout: 180)
        try save(summary + coreText("mampSiteImport.run", String(describing: mampReplacementSummary(result))), to: record)
        guard result.ok else { throw LocalWebError(StoredMessage("mampSiteImport.wp-cli-url-replacement-failed", String(describing: record.lastPathComponent))) }
    }
}

private func verifyMAMPSite(db: Database, cli: WordPressCLI, source: MAMPWordPressSite, url: URL,
                            request: (URL) -> CommandResult) throws {
    let urls = try wordpressURLs(source, db: db)
    guard urls.home == url.absoluteString, urls.site == url.absoluteString else {
        throw LocalWebError(StoredMessage("mampSiteImport.database-s-home-siteurl-do-not-match"))
    }
    for option in ["home", "siteurl"] {
        let result = try cli.run(["--skip-plugins", "--skip-themes", "option", "get", option], captureErrors: false)
        guard result.ok, result.text.trimmingCharacters(in: .newlines) == url.absoluteString else {
            throw LocalWebError(StoredMessage("mampSiteImport.wordpress-does-not-match-import-destination-url", String(describing: option)))
        }
    }
    let response = request(URL(string: url.absoluteString + "/")!)
    guard response.ok, response.text == "200" else {
        let code = response.ok ? coreText("mampSiteImport.httpCode", String(describing: response.text)) : coreText("mampSiteImport.connection-error")
        throw LocalWebError(StoredMessage("mampSiteImport.home-page-did-not-return-http-200", String(describing: code)))
    }
    try verifyMAMPPermalink(url: url, list: {
        try cli.run(["--skip-plugins", "--skip-themes", "post", "list", "--post_type=post", "--post_status=publish",
                 "--posts_per_page=1", "--fields=ID,url", "--format=json"], captureErrors: false)
    }, request: request)
}

private func mampHTTPResponse(_ url: URL) -> CommandResult {
    command(URL(fileURLWithPath: "/usr/bin/curl"),
            ["-q", "--silent", "--globoff", "--noproxy", "*", "--max-time", "25", "--output", "/dev/null",
             "--write-out", "%{http_code}", url.absoluteString], timeout: 27, captureErrors: false)
}

func verifyMAMPPermalink(url: URL, list: () throws -> CommandResult, request: (URL) -> CommandResult) throws {
    struct Post: Decodable { let url: String }
    let result = try list()
    let message = coreText("mampSiteImport.cannot-open-permalink-check-htaccess")
    guard result.ok else { throw LocalWebError(message + coreText("mampSiteImport.wp-cli-could-not-retrieve-published-post")) }
    let invalidURL = LocalWebError(message + coreText("mampSiteImport.wp-cli-did-not-return-post-url"))
    guard let posts = try? JSONDecoder().decode([Post].self, from: Data(result.text.utf8)) else { throw invalidURL }
    guard let text = posts.first?.url else { return }
    guard text.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil,
          let permalink = URLComponents(string: text),
          permalink.scheme == url.scheme, permalink.host == url.host, permalink.port == url.port,
          permalink.user == nil, permalink.password == nil, permalink.fragment == nil,
          permalink.path == url.path || permalink.path.hasPrefix(url.path + "/"),
          let target = permalink.url else {
        throw invalidURL
    }
    let response = request(target)
    guard response.ok, response.text == "200" else {
        let detail = response.ok ? "HTTP \(response.text)" : coreText("mampSiteImport.connection-error-2")
        throw LocalWebError(message + "。\(detail)")
    }
}
