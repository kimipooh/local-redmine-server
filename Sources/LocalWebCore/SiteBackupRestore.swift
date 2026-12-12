import Darwin
import Foundation

struct BackupRestoreJournal: Codable {
    let site: Site
    let parent: FolderIdentity
    let folder: FolderIdentity?
    let vault: UUID
    let candidate: UUID
    let before: UUID
    let workID: UUID
    var state: GenerationState?
    var rollingBack: Bool
    var phase: String
}

extension LocalStack {
    func backupJournal(_ id: String) throws -> URL {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw backupError("invalid") }
        return layout.state.appending(path: ".full-restore-" + id + ".json")
    }

    func requireNoBackupRestore(_ id: String) throws {
        guard entryIsMissing(try backupJournal(id)) else { throw backupError("journal", id) }
    }

    func requireBackupReadyForAdmission(_ id: String) throws {
        let file = try backupJournal(id)
        if !entryIsMissing(file) {
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            guard ["quiescing", "evacuating", "unchanged", "checked"].contains(try decode(BackupRestoreJournal.self, from: file).phase) else { throw backupError("journal", id) }
        }
    }

    func finishBackupAdmission(_ id: String) throws {
        try requireBackupReadyForAdmission(id)
        try removeIfPresent(backupJournal(id))
    }

    func backupWordPress(_ site: Site, folder: URL, placingAt: URL? = nil) throws -> MAMPWordPressSite {
        guard let schema = site.database else { throw backupError("wordpress", site.id) }
        let config = try MAMPWordPressConfig(folder: folder, managedSchema: schema)
        guard !config.site.multisite else { throw backupError("unsupported", site.id) }
        try WordPressContentDirectory.requireNoDatabaseDropIn(in: config, placingAt: placingAt)
        return config.site
    }

    private func restoreMatches(_ manifest: SiteBackupManifest, _ site: Site) throws {
        guard let creation = site.creationId, creation == manifest.creationId, manifest.siteID == site.id,
              manifest.path == site.path, manifest.kind == site.kind, manifest.php == site.php,
              manifest.database?.schema == site.database else { throw backupError("identity", site.id) }
    }

    func beginBackupRestore(_ site: Site, settings: Settings, vault: BackupVault, id: UUID?, recovery: String?) throws {
        let file = try backupJournal(site.id)
        let live = settings.htdocs.appending(path: site.path)
        if let recovery {
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            let journal = try decode(BackupRestoreJournal.self, from: file)
            guard ["resume", "rollback"].contains(recovery), id == nil, journal.site == site, journal.vault == vault.marker,
                  try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                  journal.folder == (try? FolderIdentity(live)) else { throw backupError("identity", site.id) }
            return
        }
        try requireNoBackupRestore(site.id)
        guard site.creationId != nil, let id else { throw backupError("identity", site.id) }
        try restoreMatches(vault.read(id), site)
        let journal = BackupRestoreJournal(site: site, parent: try FolderIdentity(live.deletingLastPathComponent()),
            folder: try? FolderIdentity(live), vault: vault.marker, candidate: id, before: UUID(), workID: UUID(),
            state: nil, rollingBack: false, phase: "quiescing")
        try writeRedminePrivate(backupJSON(journal), to: file)
        #if DEBUG
        backupCheckpoint?("quiescing")
        #endif
    }

    func restoreFullBackup(_ site: Site, settings: Settings, vault: BackupVault, recovery: String?, db: Database?) throws -> SiteBackupRecord {
        let file = try backupJournal(site.id)
        let live = settings.htdocs.appending(path: site.path)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        var journal = try decode(BackupRestoreJournal.self, from: file)
        guard journal.site == site, journal.vault == vault.marker else { throw backupError("identity", site.id) }
        if recovery == "rollback" { journal.rollingBack = true }
        func checkpoint(_ phase: String) throws {
            journal.phase = phase
            try writeRedminePrivate(backupJSON(journal), to: file)
            #if DEBUG
            backupCheckpoint?(phase)
            #endif
        }
        if ["quiescing", "evacuating", "unchanged"].contains(journal.phase) {
            if journal.rollingBack || journal.phase == "unchanged" {
                try checkpoint("unchanged")
                return try vault.record(journal.candidate)
            }
            try checkpoint("evacuating")
            if entryIsMissing(vault.generation(journal.before)) {
                _ = try captureBackup(site, settings: settings, vault: vault, db: db, purpose: "pre-restore", id: journal.before)
            }
            let before = try vault.read(journal.before)
            try restoreMatches(before, site)
            _ = try vault.change(journal.before, action: "freeze")
            journal.state = try db.map { database in try store.ownedState { try database.contains(site) } }
            try checkpoint("prepared")
        } else {
            try checkpoint(journal.phase)
        }
        let work = layout.staging.appending(path: "restore-full-" + journal.workID.uuidString)
        let reservation = work.appending(path: ".reservation")
        func clearWork() throws {
            guard !entryIsMissing(work) else { return }
            try requireRedminePrivate(work, mode: 0o700, type: S_IFDIR)
            guard try decode(BackupVault.Reservation.self, from: reservation) ==
                BackupVault.Reservation(vault: journal.workID, directory: try FolderIdentity(work)) else { throw CreationMismatch() }
            try fs.removeItem(at: work)
        }
        func apply() throws -> SiteBackupRecord {
            guard try FolderIdentity(live.deletingLastPathComponent()) == journal.parent,
                  journal.folder == (try? FolderIdentity(live)), try SiteRegistry(settings).sites.contains(site)
            else { throw backupError("identity", site.id) }
            let target = journal.rollingBack ? journal.before : journal.candidate
            let other = journal.rollingBack ? journal.candidate : journal.before
            let previous = try vault.read(other)
            try clearWork()
            guard mkdir(work.path, 0o700) == 0 else { throw backupError("destination", work.path) }
            try writeRedminePrivate(backupJSON(BackupVault.Reservation(vault: journal.workID, directory: try FolderIdentity(work))), to: reservation)
            let materialized = work.appending(path: "materialized")
            try directory(materialized, privateAccess: true)
            let manifest = try vault.read(target, into: materialized)
            try restoreMatches(manifest, site)
            try restoreMatches(previous, site)
            try manifest.multisite?.requireDestination(port: settings.sitePort, path: site.path)
            let wordpress = try backupWordPressConfiguration(site, folder: materialized.appending(path: "site"), settings: settings, placingAt: live)
            guard wordpress?.mode == manifest.multisite?.mode else { throw backupError("network-config", site.id) }
            let sql = materialized.appending(path: "database.sql")
            if let metadata = manifest.database, let db {
                try checkDumpTrailer(sql)
                try db.verifyRestoreCandidate(site, sql: sql, expected: metadata) { candidate in
                    guard try wordpress?.networkMetadata(in: candidate) == manifest.multisite else { throw backupError("network-config", site.id) }
                }
            }
            try checkpoint("switching-files")
            try switchBackupFiles(live: live, staged: materialized.appending(path: "site"), other: previous.members,
                                  desired: manifest.members, work: work)
            try checkpoint("switching-database")
            if let db, let metadata = manifest.database {
                try db.requireBackupDatabaseQuiet(metadata.schema)
                try db.replace(site, sql: sql, collation: metadata.collation)
                guard try db.backupMetadata(metadata.schema).inventory == metadata.inventory else { throw backupError("database", site.id) }
                guard try wordpress?.networkMetadata(in: db) == manifest.multisite else { throw backupError("network-config", site.id) }
                guard var state = journal.state else { throw CreationMismatch() }
                if !journal.rollingBack {
                    let history = try store.scan()
                    guard history.issues.isEmpty, history.heads.count <= 1 else { throw backupError("history", site.id) }
                    state.generation = history.heads.first
                    state.unsaved = true
                }
                try store.requireCurrentRegistration()
                try store.write(state)
            }
            try checkpoint("checked")
            let row = try vault.record(target)
            try clearWork()
            return row
        }
        do { return try apply() }
        catch {
            guard !journal.rollingBack else { throw error }
            let failure = error
            journal.rollingBack = true
            try checkpoint("rolling-back")
            try rethrowAfterCleanup(failure) { _ = try apply() }
        }
    }

    // Preserve the site's directory identity in sites.json. Replace one direct child
    // atomically and accept only complete old/new subtrees when recovering a crash.
    private func switchBackupFiles(live: URL, staged: URL, other: [BackupMember], desired: [BackupMember], work: URL) throws {
        let current = try SiteBackupArchive.inventory(live)
        let next = desired.filter { $0.path != "database.sql" }
        let old = other.filter { $0.path != "database.sql" }
        guard let root = next.first, root.kind == old.first?.kind, root.kind == current.first?.kind else { throw backupError("changed", live.path) }
        if root.kind == .file {
            guard current == old || current == next else { throw backupError("changed", live.path) }
            if current != next, renamex_np(staged.path, live.path, UInt32(RENAME_SWAP)) != 0 { throw backupError("volume", live.path) }
        } else {
            func children(_ members: [BackupMember]) -> [String: [BackupMember]] {
                Dictionary(grouping: members.dropFirst(), by: { String($0.path.split(separator: "/")[1]) })
            }
            let have = children(current), want = children(next), prior = children(old)
            for name in Set(have.keys).union(want.keys).sorted() {
                guard have[name] == want[name] || have[name] == prior[name] else { throw backupError("changed", name) }
                if have[name] == want[name] { continue }
                let dest = live.appending(path: name)
                let src = staged.appending(path: name)
                let result: Int32
                if want[name] == nil {
                    result = renamex_np(dest.path, work.appending(path: UUID().uuidString).path, UInt32(RENAME_EXCL))
                } else {
                    result = renamex_np(src.path, dest.path, UInt32(have[name] == nil ? RENAME_EXCL : RENAME_SWAP))
                }
                guard result == 0 else { throw backupError("volume", dest.path) }
            }
            var info = stat()
            guard lstat(live.path, &info) == 0, chmod(live.path, (info.st_mode & 0o666) | root.executeBits) == 0 else { throw backupError("file", live.path) }
        }
        guard try SiteBackupArchive.inventory(live) == next else { throw backupError("changed", live.path) }
    }
}
