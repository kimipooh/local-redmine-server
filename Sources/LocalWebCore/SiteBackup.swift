import Darwin
import Foundation
import os

public struct SiteBackupResult: Codable {
    public var generations: [SiteBackupRecord] = []
    public var registry: String?
    public var destination: String?
    public var php: String?
    public var mariaDBVersion: String?
    public var schema: String?
    public var url: String?
    public var dryRun: Bool?
    public var conflicts: [String]?
    public var notice: String?
    public var redmineImport: RedmineImportAssessment?

    mutating func addNotes(_ notes: [String]) {
        if !notes.isEmpty { notice = ([notice].compactMap { $0 } + notes).joined(separator: "\n") }
    }

    mutating func assess(_ value: RedmineImportAssessment) {
        redmineImport = value
        addNotes(RedmineImportAssessment.settingsNotes(value.managedSettings, placed: false))
    }

    mutating func describeNetwork(_ network: BackupMultisite?) {
        if network?.mode == .subdomain { addNotes([coreText("siteBackup.subdomain-children")]) }
    }
}

private struct FullBackupFailure: Encodable {
    let operation: String
    let site: String
    let reason: String
    let time: String
    let ownership: RedmineOwnershipFailure?
}

extension LocalStack {
    public func siteBackup(action: String, site id: String? = nil, generation: UUID? = nil,
                           vault location: URL? = nil, allowSharedVault: Bool = false, file: URL? = nil,
                           path: String? = nil, schema: String? = nil, confirm: Bool = false,
                           confirmSharedFiles: Bool = false, recovery: String? = nil,
                           executable: URL? = nil, gemCache: URL? = nil, allowGemDownload: Bool = false, trustSiteCode: Bool = false) throws -> SiteBackupResult {
        try withDatabaseAdminLock {
            try locked {
                let settings = try settings()
                if ["create", "restore", "import"].contains(action) {
                    try checkDataFolderIdentity(settings, siteID: id)
                }
                if action == "import", let file {
                    return try importFullBackup(file, settings: settings, id: id, path: path, schema: schema, confirm: confirm, gemCache: gemCache, allowGemDownload: allowGemDownload, trustSiteCode: trustSiteCode)
                }
                if redmineOnly, let id, ["create", "restore"].contains(action) {
                    _ = try redmineContext(id, settings: settings)
                }
                try reconcileFullBackupWork(settings)
                let vault = try BackupVault(stack: self, settings: settings, location: location, allowShared: allowSharedVault)
                return try withLocalLock(at: vault.folder.appending(path: ".lock")) {
                    if !redmineOnly || location == nil { try vault.cleanReservations() }
                    var result = SiteBackupResult()
                    if vault.shared { result.notice = coreText("siteBackup.shared-vault") }
                    switch action {
                    case "list":
                        result.generations = try vault.list().filter {
                            (id == nil || $0.site == id) && (!redmineOnly || (try? vault.isRedmine($0)) == true)
                        }
                    case "create", "restore":
                        guard let id, let site = try SiteRegistry(settings).sites.first(where: { $0.id == id }) else {
                            throw backupError("site", id ?? "")
                        }
                        guard !redmineOnly || site.kind == .redmine else {
                            throw LocalWebError(StoredMessage("product.redmine-only"))
                        }
                        if redmineOnly, let generation, !(try vault.isRedmine(vault.record(generation))) {
                            throw LocalWebError(StoredMessage("product.redmine-only"))
                        }
                        try recordingFullBackupFailure(operation: action, site: id) {
                            if site.kind == .redmine {
                                guard let executable else { throw backupError("maintenance", id) }
                                let context = try redmineContext(id, settings: settings)
                                if action == "create" {
                                    try requireNoBackupRestore(id)
                                    result.generations = [try captureFullRedmine(context, vault: vault, executable: executable, purpose: "manual") { result.assess($0) }]
                                } else {
                                    result.generations = [try restoreFullRedmine(context, generation: generation, vault: vault, executable: executable,
                                                                                cache: gemCache, allowGemDownload: allowGemDownload, recovery: recovery) { result.addNotes(RedmineImportAssessment.settingsNotes($0, placed: true)) }]
                                }
                                result.addNotes([coreText("siteBackup.redmine-gems")])
                                return
                            }
                            if action == "restore", !confirmSharedFiles { throw backupError("shared-files", site.path) }
                            try backupGuards(site, settings: settings, recovering: recovery != nil)
                            result.generations = [try withBackupMaintenance(site, settings: settings, begin: {
                                if action == "restore" {
                                    try beginBackupRestore(site, settings: settings, vault: vault, id: generation, recovery: recovery)
                                }
                            }) {
                                try withBackupDatabase(site, settings: settings) { db in
                                    if action == "restore" {
                                        return try restoreFullBackup(site, settings: settings, vault: vault,
                                                                     recovery: recovery, db: db)
                                    }
                                    return try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "manual") { result.describeNetwork($0) }
                                }
                            }]
                        }
                    default:
                        guard let generation else { throw backupError("generation") }
                        if redmineOnly, !(try vault.isRedmine(vault.record(generation))) {
                            throw LocalWebError(StoredMessage("product.redmine-only"))
                        }
                        switch action {
                        case "verify":
                            _ = try vault.read(generation) { manifest, reader in
                                guard let release = manifest.redmine?.distribution else { throw backupError("invalid") }
                                if release == .legacy {
                                    result.assess(try RedmineBackupCode.assess(manifest.members, read: reader))
                                } else if let context = try? redmineContext(manifest.siteID, settings: settings),
                                          context.site.redmine?.distribution == release,
                                          let reference = try? RedmineBackupCode.Reference.read(release, from: context.gems) {
                                    result.assess(try RedmineBackupCode.assess(manifest.members, read: reader, using: reference))
                                } else {
                                    result.assess(RedmineImportAssessment(classification: .unavailable,
                                        summary: coreText("redmine.release-reference-unavailable", release.version),
                                        reasons: [], managedSettings: RedmineBackupCode.managedDifferences(manifest.members), requiredFlags: []))
                                }
                            }
                            result.generations = [try vault.record(generation)]
                        case "export":
                            guard let file else { throw backupError("destination", "") }
                            let output = file.standardizedFileURL
                            let shared = inside(canonical(output), settings.sharedRoot)
                            guard entryIsMissing(output), ![vault.folder, settings.htdocs, settings.dumps, settings.sharedRoot.appending(path: "config"), layout.root].contains(where: {
                                BackupVault.overlaps($0, output)
                            }) else { throw backupError("destination", output.path) }
                            let tmp = output.deletingLastPathComponent().appending(path: ".export-" + UUID().uuidString)
                            let manifest = try vault.read(generation)
                            defer { try? removeIfPresent(tmp) }
                            try RedmineArchive.copy(vault.archive(generation), to: tmp, limit: RedmineArchive.limit + UInt64(SiteBackupArchive.maxManifest) + 64)
                            let (_, digest) = try SiteBackupArchive.read(tmp)
                            let row = try vault.record(generation)
                            guard digest == row.manifestSHA256,
                                  renamex_np(tmp.path, output.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("destination", output.path) }
                            result.generations = [row]
                            result.destination = output.path
                            let knownSync = shared || (try? checkLocalEnvironmentPath(canonical(output))) == nil
                            result.notice = coreText(knownSync ? "siteBackup.export-shared" : "siteBackup.export", manifest.secretTypes.joined(separator: ", "))
                        case "pin", "unpin", "delete", "freeze", "unfreeze":
                            if ["delete", "unfreeze"].contains(action) { try requireNoBackupRestore(vault.record(generation).site) }
                            result.generations = [try vault.change(generation, action: action)]
                        default: throw backupError("invalid")
                        }
                    }
                    return result
                }
            }
        }
    }

    // Keep the failed observation even if rollback or candidate cleanup adds a second error.
    private func recordingFullBackupFailure<T>(operation: String, site: String, _ body: () throws -> T) throws -> T {
        let observation = OSAllocatedUnfairLock<RedmineOwnershipFailure?>(initialState: nil)
        let report: @Sendable (RedmineOwnershipFailure) -> Void = { failure in
            observation.withLock { if $0 == nil { $0 = failure } }
        }
        return try RedmineOwnershipFailure.$report.withValue(report) {
            do { return try body() }
            catch {
                let ownership = observation.withLock { $0 }
                if operation == "import", ownership == nil { throw error }
                let reason = redacted(error.localizedDescription)
                let failure = FullBackupFailure(operation: operation, site: site, reason: reason,
                                                time: ISO8601DateFormatter().string(from: Date()), ownership: ownership)
                try writeRedminePrivate(backupJSON(failure), to: layout.state.appending(path: ".full-backup-last-failure-" + site + ".json"))
                throw LocalWebError(reason)
            }
        }
    }

    private func importFullBackup(_ file: URL, settings: Settings, id: String?, path: String?, schema: String?,
                                  confirm: Bool, gemCache: URL?, allowGemDownload: Bool, trustSiteCode: Bool) throws -> SiteBackupResult {
        if redmineOnly {
            let (manifest, _) = try SiteBackupArchive.readManifest(file.standardizedFileURL)
            guard manifest.kind == .redmine else { throw LocalWebError(StoredMessage("product.redmine-only")) }
            try reconcileFullBackupWork(settings)
        }
        let work = try backupWork()
        return try Result {
            try importFullBackup(file, work: work, settings: settings, id: id, path: path, schema: schema, confirm: confirm,
                                 gemCache: gemCache, allowGemDownload: allowGemDownload, trustSiteCode: trustSiteCode)
        }.finishing { try removeFullBackupWork(work, settings: settings) }
    }

    private func importFullBackup(_ file: URL, work: URL, settings: Settings, id: String?, path: String?, schema: String?,
                                  confirm: Bool, gemCache: URL?, allowGemDownload: Bool, trustSiteCode: Bool) throws -> SiteBackupResult {
        let content = work.appending(path: "content")
        try directory(content, privateAccess: true)
        let (manifest, _) = try SiteBackupArchive.read(file.standardizedFileURL, into: content, admit: { manifest in
            guard !redmineOnly || manifest.kind == .redmine else { throw LocalWebError(StoredMessage("product.redmine-only")) }
            if redmineOnly && manifest.appVersion == "1.1.0" && manifest.product != ProductRoot.identifier {
                throw LocalWebError(StoredMessage("redmine.migration.legacy-full"))
            }
        })
        let newID = id ?? manifest.siteID
        if manifest.kind == .redmine {
            guard path == nil || path == newID, schema == nil || schema == "lw_" + newID else { throw backupError("identity", newID) }
            return try recordingFullBackupFailure(operation: "import", site: newID) {
                try importFullRedmine(manifest, content: content, work: work, id: newID, settings: settings,
                                      gemCache: gemCache, allowGemDownload: allowGemDownload, confirm: confirm, trustSiteCode: trustSiteCode)
            }
        }
        guard !redmineOnly else { throw LocalWebError(StoredMessage("product.redmine-only")) }
        try reconcileFullBackupWork(settings, keeping: work)
        let site = manifest.site(id: newID, path: path ?? manifest.path, creation: UUID(), schema: schema ?? manifest.database?.schema)
        guard site.kind != .redmine, (site.database != nil) == manifest.hasDatabase else { throw backupError("unsupported", newID) }
        try manifest.multisite?.requireDestination(port: settings.sitePort, path: site.path)
        try site.validate(in: settings)
        let existing = try SiteRegistry(settings).sites
        let parent = settings.htdocs.appending(path: site.path).deletingLastPathComponent()
        let destination = settings.htdocs.appending(path: site.path)
        let staged = content.appending(path: "site")
        let singleFile = manifest.members.first?.kind == .file
        guard !singleFile || (site.kind == .php && !site.path.contains("/") && site.path.hasSuffix(".php")) else {
            throw backupError("file", site.path)
        }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let url = "http://localhost:\(settings.sitePort)/" + site.path
        var result = SiteBackupResult()
        result.registry = settings.sites.path
        result.destination = destination.path
        result.url = manifest.multisite?.networkURL ?? url
        result.php = site.php
        result.mariaDBVersion = manifest.database?.version
        result.schema = site.database
        result.dryRun = !confirm
        result.notice = coreText("siteBackup.import-plan", site.id)
        result.describeNetwork(manifest.multisite)
        var conflicts: [String] = []
        if existing.contains(where: { $0.id == site.id }) { conflicts.append(coreText("siteRegistry.duplicate-site-id", site.id)) }
        for peer in existing where peer.kind != .redmine {
            if BackupVault.overlaps(settings.htdocs.appending(path: peer.path), destination) {
                conflicts.append(coreText("model.site-path-overlaps-another-site", site.id, site.path, peer.id))
            }
            if let schema = site.database, peer.database == schema {
                conflicts.append(coreText("model.duplicate-database-name", site.id))
            }
        }
        for occupied in [destination, store.folder, store.stateFile, siteConfig(site.id, layout: layout)] where !entryIsMissing(occupied) {
            conflicts.append(backupError("destination", occupied.path).localizedDescription)
        }
        if let php = site.php, installations(settings)[php] == nil { conflicts.append(backupError("php", php).localizedDescription) }
        if !conflicts.isEmpty {
            if confirm { throw LocalWebError(conflicts.joined(separator: "\n")) }
            result.conflicts = conflicts
            return result
        }
        _ = try checkedSites(existing + [site], in: settings)
        try backupGuards(site, settings: settings)
        try requireRealDirectory(parent)
        guard !(try databaseSaveRegistrations()).values.contains(where: { $0.hasPrefix(newID + ":") }),
              try entryIsMissing(layout.account) || decode(Accounts.self, from: layout.account).sites[newID] == nil
        else { throw backupError("destination", destination.path) }
        try requireNoDeletion(site)
        let wordpress = try backupWordPressConfiguration(site, folder: staged, settings: settings, placingAt: destination)
        guard wordpress?.mode == manifest.multisite?.mode else { throw backupError("network-config", site.id) }
        let apache = owned(try verifiedStopRecord("apache"))
        if apache != nil, try publicationState().currentMode != .site { throw backupError("htdocs") }
        let sql = content.appending(path: "database.sql")
        if let meta = manifest.database {
            try checkDumpTrailer(sql)
            let source = manifest.site(id: manifest.siteID, path: manifest.path, creation: manifest.creationId, schema: meta.schema)
            let verifier = Database(settings: settings, layout: layout)
            let archivedWP = try backupWordPressConfiguration(source, folder: staged, settings: settings, placingAt: destination)
            try verifier.verifyRestoreCandidate(source, sql: sql, expected: meta) { candidate in
                guard try archivedWP?.networkMetadata(in: candidate) == manifest.multisite else { throw backupError("network-config", site.id) }
            }
            if site.database != source.database {
                // Keep object definers unchanged. Prove this exact schema/user can
                // reload the dump before creating anything in the destination database.
                try verifier.verifyRestoreCandidate(site, sql: sql, expected: meta)
            }
        }
        if !confirm, !entryIsMissing(layout.data), entryIsMissing(layout.data.appending(path: "mysql")) {
            guard try fs.contentsOfDirectory(atPath: layout.data.path).isEmpty else { throw backupError("database", newID) }
            return result
        }
        try withBackupDatabase(site, settings: settings, creating: true) { db in
            if let db, let schema = site.database, let meta = manifest.database {
                try db.requireUnusedSchema(schema)
                let version = try db.serverValue("SELECT VERSION()")
                guard version.split(separator: ".").prefix(2) == meta.version.split(separator: ".").prefix(2) else {
                    throw backupError("database", schema)
                }
            }
            guard confirm else { return }
            var allocated = false
            var placed = false
            do {
                if let db, let meta = manifest.database, let schema = site.database {
                    allocated = true
                    try db.prepare([site])
                    try db.replace(site, sql: sql, collation: meta.collation)
                    guard try db.backupMetadata(schema).inventory == meta.inventory else { throw backupError("database", schema) }
                }
                guard renamex_np(staged.path, destination.path, UInt32(RENAME_EXCL)) == 0 else {
                    throw backupError("volume", destination.path)
                }
                placed = true
                guard try SiteBackupArchive.inventory(destination) == manifest.members.filter({ $0.path != "database.sql" }) else {
                    throw backupError("changed", destination.path)
                }
                if let db, let network = manifest.multisite {
                    guard try wordpress?.networkMetadata(in: db) == network else { throw backupError("network-config", site.id) }
                } else if let db, site.kind == .wordpress {
                    let source = try backupWordPress(site, folder: destination)
                    let urls = try wordpressURLs(source, db: db)
                    let cli = try WordPressCLI(settings: settings, layout: layout, site: site, php: site.php.flatMap { installations(settings)[$0]?.cli })
                    let target = MAMPWordPressDatabaseTarget(site: source, layout: layout)
                    try target.verify(cli)
                    try replaceMAMPURLs(cli: cli, target: target, originals: [urls.home, urls.site], url: URL(string: url)!, job: work)
                    let after = try wordpressURLs(source, db: db)
                    guard after.home == url, after.site == url else { throw backupError("wordpress", site.id) }
                }
                var registered = site
                if site.kind == .wordpress {
                    registered.createdFolder = true
                    registered.folderIdentity = try FolderIdentity(destination)
                }
                if db != nil { try store.write(GenerationState(unsaved: true)) }
                _ = try SiteRegistry.apply(.add(SiteRegistry.registration(for: registered)), id: site.id, in: settings)
            } catch {
                try rethrowAfterCleanup(error) {
                    // A concurrently registered destination is never ours to remove.
                    guard try !SiteRegistry(settings).sites.contains(where: {
                        $0.id == site.id || $0.path == site.path || (site.database != nil && $0.database == site.database)
                    }) else { throw backupError("changed", site.id) }
                    if placed {
                        guard try SiteBackupArchive.inventory(destination) == manifest.members.filter({ $0.path != "database.sql" }),
                              renamex_np(destination.path, staged.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("changed", destination.path) }
                    }
                    if allocated, let schema = site.database, let db {
                        try db.dropSchema(schema)
                        try db.forgetCredentials(for: site.id)
                        try removeIfPresent(siteConfig(site.id, layout: layout))
                        try removeIfPresent(store.stateFile)
                    }
                }
            }
        }
        return result
    }
}
