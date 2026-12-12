import Foundation

#if DEBUG
struct DeletionInterruption: Error {}
#endif

enum DeletionStep: String, Codable, CaseIterable {
    case backup, generations, connection, credentials, publication, registration, registrationRemoving, trash, database, account, state, pending, cleanup
}

struct DeletionFolderConflict: MessageError {
    let message: StoredMessage
}

enum WordPressTrashCheck: Codable, Equatable, Sendable {
    case eligible, missing, notDirectory, outsideHtdocs, symbolicLink, changed, unverified
    case overlappingSite(String), overlappingDeletion(String)

    var reason: StoredMessage? {
        switch self {
        case .eligible: nil
        case .missing: StoredMessage("siteLifecycle.wordpress-folder-missing")
        case .notDirectory: StoredMessage("siteLifecycle.wordpress-folder-not-directory")
        case .outsideHtdocs: StoredMessage("siteLifecycle.wordpress-folder-outside-htdocs")
        case .symbolicLink: StoredMessage("siteLifecycle.wordpress-folder-symbolic-link")
        case .changed: StoredMessage("deletionRecovery.site-folder-changed")
        case .unverified: StoredMessage("siteLifecycle.wordpress-folder-unverified")
        case let .overlappingSite(id): StoredMessage("siteLifecycle.wordpress-folder-overlapping-site", id)
        case let .overlappingDeletion(id): StoredMessage("siteLifecycle.wordpress-folder-overlapping-deletion", id)
        }
    }
}

struct DeletionRecord: Codable {
    let transaction: UUID
    var creationId: UUID
    let originalRegistration: Data
    var registration: Data
    let index: Int
    let sharedRoot: URL
    let path: String
    let folderIdentity: FolderIdentity?
    let generationFolder: FolderIdentity?
    var trash: Bool
    // Old journals can only replay an app-owned folder move.
    var wordpressTrashReviewed: Bool?
    let database: String?
    let account: String?
    let stateHash: String?
    let connectionHash: String?
    let pendingName: String?
    let pendingHash: String?
    let siteID: String
    struct References: Codable, Equatable {
        let work: String
        let generations: String
        let backup: String
        let state: String
        let pending: String?
        let connection: String

        init(site: String, suffix: String, pendingName: String?) {
            work = "state/.delete-\(suffix)"
            generations = "deleted-site-generations/\(suffix)"
            backup = "backups/deleted-\(suffix).sql"
            state = "state/\(site).json"
            connection = "config/db-\(site).php"
            pending = pendingName.map { "dumps-staging/\($0)" }
        }
    }

    let references: References
    var detachedGeneration: String?
    var backupHash: String?
    var step = DeletionStep.backup
    var mayReviewAgain = false
    // Absent in old journals, whose .registration step straddled the registry write.
    var registrationNotStarted: Bool? = true

    var registrationWriteUncertain: Bool {
        step == .registrationRemoving || (step == .registration && registrationNotStarted != true)
            || (step == .backup && registrationNotStarted != true && !mayReviewAgain)
    }

    // Derive every destination from validated IDs and roots, including during replay.
    var suffix: String { "\(siteID)-\(transaction.uuidString.lowercased())" }
    func file(_ layout: Layout) -> URL { layout.state.appending(path: ".deletion-\(transaction.uuidString).json") }
    func work(_ layout: Layout) -> URL { layout.root.appending(path: references.work) }
    func backup(_ layout: Layout) -> URL { layout.root.appending(path: references.backup) }
    var archive: URL { sharedRoot.appending(path: references.generations) }

    init(site: Site, registration: Data, index: Int, settings: Settings, layout: Layout,
         folderIdentity: FolderIdentity?, trash: Bool, schema: String?, pending: URL?) throws {
        creationId = site.creationId ?? UUID()
        originalRegistration = registration
        transaction = UUID()
        siteID = site.id
        self.registration = registration
        self.index = index
        sharedRoot = settings.sharedRoot
        path = site.path
        self.folderIdentity = folderIdentity
        self.trash = trash
        database = schema
        account = schema
        pendingName = pending?.lastPathComponent
        references = References(site: site.id, suffix: "\(site.id)-\(transaction.uuidString.lowercased())", pendingName: pendingName)
        pendingHash = try pending.map { try fileDigest($0).sha256 }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        generationFolder = entryIsMissing(store.folder) ? nil : try FolderIdentity(store.folder)
        stateHash = try Self.hash(store.stateFile)
        connectionHash = try Self.hash(siteConfig(site.id, layout: layout))
    }

    func validatedSite(in settings: Settings) throws -> Site {
        let site = try JSONDecoder().decode(Site.self, from: registration)
        try site.validate(in: settings)
        guard settings.sharedRoot.path == sharedRoot.path, siteID == site.id, index >= 0,
              references == References(site: siteID, suffix: suffix, pendingName: pendingName),
              site.path == path, database == nil || database == site.database, account == database,
              site.creationId == creationId || (site.creationId == nil && step == .backup && registration == originalRegistration),
              pendingName.map({ $0.hasSuffix(".sql.gz") && UUID(uuidString: String($0.dropLast(7))) != nil }) ?? true
        else { throw LocalWebError(StoredMessage("deletionRecovery.site-creation-id-path-or-database-name")) }
        return site
    }

    static func hash(_ url: URL) throws -> String? {
        entryIsMissing(url) ? nil : try fileDigest(url).sha256
    }
}

struct RecoveryFiles<Record> {
    var entries: [(file: URL, record: Record)] = []
    var problemMessages: [StoredMessage] = []
    var problems: [String] { problemMessages.map(\.display) }
}

public struct ResumeDeletionPlan: OperationPlan, Identifiable, Sendable {
    public let id: String
    public let creationId: UUID
    let transaction: UUID
    let currentRegistration: Data?
    let journalHash: String
    let blockingRegistrations: [Site]
    public var token: UUID?

    public var blocked: String? {
        guard !blockingRegistrations.isEmpty else { return nil }
        return Self.blockedMessage(id, registrations: blockingRegistrations).display
    }

    fileprivate static func blockedMessage(_ id: String, registrations: [Site]) -> StoredMessage {
        let rows = registrations.map { "\($0.id) (\($0.path), DB: \($0.database ?? "—"))" }
        return StoredMessage("deletionRecovery.registration-write-uncertain", id, rows.joined(separator: Localization.listSeparator))
    }
}

extension LocalStack {
    func recoveryFiles<Record>(prefix: String, read: (URL) throws -> Record) throws -> RecoveryFiles<Record> {
        var result = RecoveryFiles<Record>()
        for name in try fs.contentsOfDirectory(atPath: layout.state.path).sorted()
            where name.hasPrefix(prefix) && name.hasSuffix(".json") {
            let file = layout.state.appending(path: name)
            do { result.entries.append((file, try read(file))) }
            catch { result.problemMessages.append(.localized("deletionRecovery.cannot-read-recovery-record", [.text(file.path), StoredMessage(error)])) }
        }
        return result
    }

    func deletionFiles() throws -> RecoveryFiles<DeletionRecord> {
        let settings = try settings()
        return try recoveryFiles(prefix: ".deletion-") { file in
            let record = try decode(DeletionRecord.self, from: file)
            guard record.file(layout).lastPathComponent == file.lastPathComponent else {
                throw LocalWebError(StoredMessage("deletionRecovery.deletion-record-name-does-not-match"))
            }
            _ = try record.validatedSite(in: settings)
            return record
        }
    }

    func deletionRecords() throws -> [DeletionRecord] { try deletionFiles().entries.map(\.record) }

    public func recoveryProblems() throws -> [String] {
        try deletionFiles().problems + restoreFiles().problems
    }

    func requireReadableRecoveryRecords() throws {
        let problems = try deletionFiles().problemMessages + restoreFiles().problemMessages
        guard problems.isEmpty else { throw LocalWebError(.joined(problems, separator: "\n")) }
    }

    public func interruptedDeletions() throws -> [String] {
        try locked { try deletionRecords().map(\.siteID) }
    }

    func requireNoDeletion(_ site: Site) throws {
        try requireNoBackupRestore(site.id)
        let deletions = try deletionFiles()
        let restores = try restoreFiles()
        let problems = deletions.problemMessages + restores.problemMessages
        guard problems.isEmpty else { throw LocalWebError(.joined(problems, separator: "\n")) }
        if let schema = site.database, restores.entries.contains(where: {
            $0.record.site != site.id && $0.record.state.database == schema
        }) { throw CreationMismatch(StoredMessage("deletionRecovery.another-site-s-restore-record-references-same")) }
        guard !deletions.entries.map(\.record).contains(where: {
            $0.siteID == site.id || (site.database != nil && $0.database == site.database)
        }) else { throw LocalWebError(StoredMessage("deletionRecovery.deletion-was-interrupted-choose-finish-deletion-first")) }
    }

    private func resumeTarget(_ id: String) throws -> (DeletionRecord, ResumeDeletionPlan) {
        let records = try deletionRecords().filter { $0.siteID == id }
        guard records.count == 1, let record = records.first else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-identify-deletion-record", String(describing: id))) }
        let settings = try settings()
        let current = try SiteRegistry(settings, allowSharedDatabase: true)
        let row = try current.sites.firstIndex { $0.id == id }.map { try current.registration(at: $0) }
        let blockers = try blockingDeletionRegistrations(record, current: current, settings: settings)
        let plan = try ResumeDeletionPlan(id: id, creationId: record.creationId, transaction: record.transaction,
                                          currentRegistration: row, journalHash: fileDigest(record.file(layout)).sha256,
                                          blockingRegistrations: blockers)
        return (record, plan)
    }

    private func blockingDeletionRegistrations(_ record: DeletionRecord, current: SiteRegistry,
                                               settings: Settings) throws -> [Site] {
        guard record.registrationWriteUncertain, !current.sites.isEmpty else { return [] }
        let site = try record.validatedSite(in: settings)
        let sensitive = try deletionVolumeIsCaseSensitive(settings)
        return current.sites.filter {
            $0.id == record.siteID || ($0.kind != .redmine &&
                ((site.database != nil && $0.database == site.database)
                 || deletionPathsOverlap(record.path, $0.path, caseSensitive: sensitive)))
        }
    }

    private func deletionVolumeIsCaseSensitive(_ settings: Settings) throws -> Bool {
        guard let sensitive = try settings.htdocs.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames
        else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-determine-how-site-folder-compares-file")) }
        return sensitive
    }

    func checkWordPressTrash(_ site: Site, in settings: Settings, sites: [Site],
                             expectedIdentity: FolderIdentity?) throws -> WordPressTrashCheck {
        let htdocs = settings.htdocs.standardizedFileURL
        guard let components = site.folderPathComponents, !site.path.isEmpty else { return .outsideHtdocs }
        let folder = htdocs.appending(path: site.path).standardizedFileURL
        guard folder.path != htdocs.path, inside(folder, htdocs) else { return .outsideHtdocs }

        var location = htdocs.deletingLastPathComponent()
        for component in [htdocs.lastPathComponent] + components.map(String.init) {
            location.append(path: component)
            var info = stat()
            guard lstat(location.path, &info) == 0 else { return errno == ENOENT ? .missing : .notDirectory }
            if info.st_mode & S_IFMT == S_IFLNK { return .symbolicLink }
            guard info.st_mode & S_IFMT == S_IFDIR else { return .notDirectory }
        }
        let resolvedRoot = canonical(htdocs)
        let resolvedFolder = canonical(folder)
        guard resolvedFolder.path != resolvedRoot.path, inside(resolvedFolder, resolvedRoot) else { return .outsideHtdocs }
        guard let expectedIdentity, (try? FolderIdentity(folder)) == expectedIdentity else { return .changed }

        let deletions = try deletionFiles()
        guard deletions.problemMessages.isEmpty else { throw LocalWebError(.joined(deletions.problemMessages, separator: "\n")) }
        let sensitive = try deletionVolumeIsCaseSensitive(settings)
        func overlaps(_ path: String) -> Bool {
            if deletionPathsOverlap(site.path, path, caseSensitive: sensitive) { return true }
            let resolved = canonical(htdocs.appending(path: path))
            return deletionPathsOverlap(resolvedFolder.path, resolved.path, caseSensitive: sensitive)
                || (try? FolderIdentity(resolved)) == expectedIdentity
        }
        // Redmine's application is under its dedicated local root.
        if let peer = sites.first(where: { $0.kind != .redmine && $0.id != site.id && overlaps($0.path) }) {
            return .overlappingSite(peer.id)
        }
        if let peer = deletions.entries.map(\.record).first(where: {
            $0.siteID != site.id && (overlaps($0.path) || $0.folderIdentity == expectedIdentity)
        }) {
            return .overlappingDeletion(peer.siteID)
        }

        let isWordPressFolder = site.ownsFolder(identity: expectedIdentity) || ["wp-config.php", "wp-load.php"].contains { name in
            var info = stat()
            return lstat(folder.appending(path: name).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
        }
        guard isWordPressFolder else { return .unverified }
        return (try? FolderIdentity(folder)) == expectedIdentity ? .eligible : .changed
    }

    public func resumeDeletionPlan(id: String) throws -> ResumeDeletionPlan {
        try locked {
            let plan = try resumeTarget(id).1
            return try remember(plan, at: layout.state.appending(path: ".resume-plan-\(id).json"))
        }
    }

    public func resumeDeletion(id: String, planToken: UUID? = nil) throws {
        try resumeDeletion(id: id, planToken: planToken) { folder in
            var result: NSURL?
            try fs.trashItem(at: folder, resultingItemURL: &result)
            return result as URL?
        }
    }

    func resumeDeletion(id: String, planToken: UUID? = nil, trash: (URL) throws -> URL?) throws {
        try locked {
            let (record, plan) = try resumeTarget(id)
            if let token = planToken { try consume(plan, token: token, at: layout.state.appending(path: ".resume-plan-\(id).json")) }
            if let blocked = plan.blocked { throw DeletionFolderConflict(message: .text(blocked)) }
            try completeDeletion(record, initial: false, trash: trash)
        }
    }

    public func discardDeletionRecord(id: String, planToken: UUID) throws {
        try locked {
            let (record, plan) = try resumeTarget(id)
            try consume(plan, token: planToken, at: layout.state.appending(path: ".resume-plan-\(id).json"))
            try fs.removeItem(at: record.file(layout))
        }
    }

    func completeDeletion(_ saved: DeletionRecord, initial: Bool, trash: (URL) throws -> URL?) throws {
        try requireDatabaseAdminReleased()
        var record = saved
        record.mayReviewAgain = false
        let settings = try settings()
        var site = try record.validatedSite(in: settings)
        let db = Database(settings: settings, layout: layout)
        let id = site.id

        func registry() throws -> SiteRegistry {
            try SiteRegistry(settings, allowSharedDatabase: true)
        }
        func registeredFolderOverlaps(_ current: SiteRegistry, excludingTarget: Bool) throws -> Bool {
            let sites = current.sites.filter { $0.kind != .redmine && (!excludingTarget || $0.id != id) }
            guard !sites.isEmpty else { return false }
            // The target may not exist after trashing. Compare paths according to
            // the volume even when no inode can be inspected.
            let sensitive = try deletionVolumeIsCaseSensitive(settings)
            return sites.contains { deletionPathsOverlap(record.path, $0.path, caseSensitive: sensitive) }
        }
        func registrationRemoved() -> Bool {
            [.trash, .database, .account].contains(record.step)
        }
        func requireUnsharedFolder(_ current: SiteRegistry) throws {
            if try registeredFolderOverlaps(current, excludingTarget: !registrationRemoved()) {
                throw DeletionFolderConflict(message: StoredMessage("deletionRecovery.folder-used-by-another-site", record.path))
            }
        }

        // Stop a replay before any further changes, including legacy row identification.
        if !initial, ![.state, .pending, .cleanup].contains(record.step) {
            try requireUnsharedFolder(registry())
        }
        guard site.kind != .redmine else { throw CreationMismatch() }
        if site.database != nil { try db.verifiedDatadir(allowStopped: true) }
        if site.creationId == nil {
            guard record.step == .backup, record.registration == record.originalRegistration else { throw CreationMismatch() }
            #if DEBUG
            try deletionCheckpoint?("before-identify")
            #endif
            let current = try SiteRegistry(settings, allowSharedDatabase: true).sites.first { $0.id == id }
            if let current, current.isLegacyCreation {
                record.registration = try SiteRegistry.identify(record.originalRegistration, id: id, proposed: record.creationId,
                                                               in: settings, sharedDB: true)
            } else {
                // The old row vanished during sync. No write to the replacement registration.
                record.registration = try SiteRegistry.legacyRegistration(record.originalRegistration, identity: record.creationId)
            }
            #if DEBUG
            try deletionCheckpoint?("after-identify")
            #endif
            site = try JSONDecoder().decode(Site.self, from: record.registration)
            guard let winner = site.creationId else { throw CreationMismatch() }
            record.creationId = winner
            try encode(record, to: record.file(layout))
        }
        guard site.creationId == record.creationId else { throw CreationMismatch() }
        let deletionRow = record.registration
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let work = record.work(layout)
        let journal = record.file(layout)
        let backup = record.backup(layout)
        let folder = settings.htdocs.appending(path: site.path)
        let connection = siteConfig(id, layout: layout)
        try requireRealDirectory(work, mayBeMissing: true)
        try directory(work, privateAccess: true)
        var started: [String] = []
        defer { if started.contains("mariadb") { try? stop("mariadb") } }
        var undo: [() throws -> Void] = []
        var trashFailed = false

        func deletionError(_ error: Error, detail: String) -> LocalWebError {
            let reason = redacted(error.localizedDescription).trimmingCharacters(in: .whitespacesAndNewlines)
            // The localized recovery detail supplies the sentence separator.
            let reasonWithoutPeriod = reason.hasSuffix("。") || reason.hasSuffix(".") ? String(reason.dropLast()) : reason
            return LocalWebError(reasonWithoutPeriod + detail)
        }

        func move(_ source: URL, to target: URL) throws {
            guard entryIsMissing(target), !entryIsMissing(source) else { return }
            try fs.moveItem(at: source, to: target)
            if initial {
                undo.append {
                    guard try !replacement() else { throw CreationMismatch() }
                    try fs.moveItem(at: target, to: source)
                }
            }
        }

        func advance(_ step: DeletionStep, next: DeletionStep? = nil, action: () throws -> Void) throws {
            guard record.step == step else { return }
            #if DEBUG
            try deletionCheckpoint?("before-\(step.rawValue)")
            #endif
            try action()
            #if DEBUG
            try deletionCheckpoint?("after-\(step.rawValue)")
            #endif
            if let next = next ?? DeletionStep.allCases.drop(while: { $0 != step }).dropFirst().first {
                record.step = next
                try encode(record, to: journal)
            }
        }

        func replacement(in currentRegistry: SiteRegistry? = nil) throws -> Bool {
            guard let current = try (currentRegistry ?? registry()).sites.first(where: { $0.id == id }) else { return false }
            if current.creationId != record.creationId { return true }
            guard current.database == site.database, current.path == record.path else { throw CreationMismatch() }
            return false
        }
        func ownsLocal() throws -> Bool {
            let hash = try DeletionRecord.hash(store.stateFile)
            if hash != record.stateHash { return false }
            if try replacement() {
                guard hash != nil, try decode(GenerationStore.Ownership.self, from: store.stateFile).creationId == record.creationId
                else { return false }
            }
            return true
        }
        func canDrop() throws -> Bool {
            let canDropLocally = try record.database.map { schema in
                try !entryIsMissing(layout.data.appending(path: "mysql")) && ownsLocal() && !store.otherLocalSiteUses(schema)
            } ?? false
            let current = try registry()
            try requireUnsharedFolder(current)
            guard canDropLocally, let schema = record.database else { return false }
            return !current.sites.contains { candidate in
                candidate.kind != .redmine && candidate.database == schema && (registrationRemoved() || candidate.id != id || candidate.creationId != record.creationId)
            }
        }
        func verifiedBackup() throws {
            if let digest = record.backupHash {
                guard try fileDigest(backup).sha256 == digest else { throw LocalWebError(StoredMessage("deletionRecovery.pre-deletion-dump-s-sha-256-does")) }
                try checkDumpTrailer(backup)
            }
        }
        func finishDetachedGeneration() throws {
            guard let generation = record.detachedGeneration else { return }
            try requireRealDirectory(record.archive.deletingLastPathComponent())
            let files = try store.historyFiles(generation, in: record.archive)
            guard files.record.creationId == record.creationId else { throw CreationMismatch() }
            let names = files.names
            for name in names {
                let source = store.folder.appending(path: name)
                if !entryIsMissing(source),
                   try fileDigest(source).sha256 != fileDigest(record.archive.appending(path: name)).sha256 {
                    throw CreationMismatch()
                }
            }
            for name in names { try removeIfPresent(store.folder.appending(path: name)) }
            record.detachedGeneration = nil
            try encode(record, to: journal)
        }

        func archiveGenerations() throws {
            try requireRealDirectory(store.folder, mayBeMissing: true)
            try finishDetachedGeneration()
            guard !entryIsMissing(store.folder) else { return }
            let identity = try FolderIdentity(store.folder)
            let sameDirectory = identity == record.generationFolder
            let replaced = try replacement()
            let history = try store.scan()
            var metadataOnly = false
            if !sameDirectory || replaced {
                // A late generation can reference a parent already moved to the archive.
                let old = Set(history.records.values.filter { $0.creationId == record.creationId }.map(\.id))
                var files = Set(try old.flatMap { try store.historyFiles($0, in: store.folder).names })
                var new: Set<String> = []
                if replaced, let current = try registry().sites.first(where: { $0.id == id }),
                   let owner = current.creationId, owner != record.creationId {
                    let replacementStore = GenerationStore(site: current, settings: settings, layout: layout)
                    new = try Set(replacementStore.scan().records.values.filter { $0.creationId == owner }.map(\.id))
                    files.formUnion(try new.flatMap { try replacementStore.historyFiles($0, in: store.folder).names })
                    try replacementStore.requireCurrentRegistration()
                }
                let names = try fs.contentsOfDirectory(atPath: store.folder.path)
                guard files.isSubset(of: names), try Set(names).subtracting(files).allSatisfy(store.isFinderMetadata) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.cannot-verify-creation-id-newly-synced-generation", String(describing: store.folder.path)))
                }
                metadataOnly = files.isEmpty
                if metadataOnly && replaced { return }
                if !new.isEmpty {
                    // Keep the replacement folder in place. Publish and verify both old files
                    // before journaling their removal, which may be interrupted between unlinks.
                    guard !old.isEmpty else { return }
                    try requireRealDirectory(record.archive.deletingLastPathComponent(), mayBeMissing: true)
                    try requireRealDirectory(record.archive, mayBeMissing: true)
                    try directory(record.archive)
                    for generation in old.sorted() {
                        for name in try store.historyFiles(generation, in: store.folder).names {
                            let source = store.folder.appending(path: name)
                            let target = record.archive.appending(path: name)
                            if entryIsMissing(target) {
                                let temporary = record.archive.appending(path: ".\(UUID()).partial")
                                defer { try? removeIfPresent(temporary) }
                                try fs.copyItem(at: source, to: temporary)
                                try fs.moveItem(at: temporary, to: target)
                            }
                            guard try fileDigest(target).sha256 == fileDigest(source).sha256 else { throw CreationMismatch() }
                        }
                        guard try store.historyFiles(generation, in: record.archive).record.creationId == record.creationId else { throw CreationMismatch() }
                        record.detachedGeneration = generation
                        try encode(record, to: journal)
                        try finishDetachedGeneration()
                    }
                    return
                }
            } else {
                guard history.issues.isEmpty else { throw LocalWebError(history.issueMessages.joinedForDisplay) }
                guard !history.hasForeignGenerations else { throw LocalWebError(StoredMessage("deletionRecovery.cannot-move-shared-generations-because-some-have")) }
            }
            let parent = record.archive.deletingLastPathComponent()
            try requireRealDirectory(parent, mayBeMissing: true)
            try directory(parent)
            let target = entryIsMissing(record.archive) ? record.archive : parent.appending(path: "\(record.suffix)-\(UUID())")
            guard try FolderIdentity(store.folder) == identity else { throw CreationMismatch() }
            if metadataOnly {
                guard try !replacement() else { return }
                guard try fs.contentsOfDirectory(atPath: store.folder.path).allSatisfy(store.isFinderMetadata) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.generations-folder-changed-just-before-archiving-resume"))
                }
            }
            try move(store.folder, to: target)
            if metadataOnly, !entryIsMissing(store.folder), try !replacement() {
                throw LocalWebError(StoredMessage("deletionRecovery.cannot-finish-archiving-generations-folder-resume-deletion"))
            }
        }
        do {
            try advance(.backup) {
                let temporary = work.appending(path: "backup.sql")
                if record.backupHash == nil {
                    guard try canDrop() else { return }
                    try startDatabase(db, started: &started)
                    guard try db.contains(site) else { return }
                    guard entryIsMissing(backup) else { throw LocalWebError(StoredMessage("deletionRecovery.found-pre-deletion-dump-missing-from-record")) }
                    try removeIfPresent(temporary)
                    try db.dump(site, to: temporary, live: true, asAdministrator: true)
                    try checkDumpTrailer(temporary)
                    record.backupHash = try fileDigest(temporary).sha256
                    try encode(record, to: journal)
                }
                if entryIsMissing(backup) {
                    guard try fileDigest(temporary).sha256 == record.backupHash else {
                        throw LocalWebError(StoredMessage("deletionRecovery.pre-deletion-dump-has-changed-since-verification"))
                    }
                    try fs.moveItem(at: temporary, to: backup)
                }
                try verifiedBackup()
            }
            try advance(.generations) { try archiveGenerations() }
            try advance(.connection) {
                if try ownsLocal(), try DeletionRecord.hash(connection) == record.connectionHash {
                    try move(connection, to: work.appending(path: "db.php"))
                }
            }
            try advance(.credentials) {
                guard try ownsLocal(), entryIsMissing(connection), !entryIsMissing(layout.account) else { return }
                let credential = try decode(Accounts.self, from: layout.account).sites[id]
                try db.forgetCredentials(for: id)
                if initial, let credential {
                    undo.append {
                        guard try ownsLocal() else { return }
                        var latest = try decode(Accounts.self, from: layout.account)
                        if latest.sites[id] == nil {
                            latest.sites[id] = credential
                            try encode(latest, to: layout.account)
                            try db.privateMode(layout.account)
                        }
                    }
                }
            }
            try advance(.publication) {
                // Reaching this step on an old journal proves the registration write
                // has not begun. Old rollbacks reset the step to .backup instead.
                if record.registrationNotStarted == nil { record.registrationNotStarted = true }
                guard try !replacement() else { return }
                let old = try publicationState()
                var updated = old
                updated.sites.remove(id)
                updated.setError(nil, for: id)
                if old.sites != updated.sites || old.errors != updated.errors {
                    try encode(updated, to: publicationFile)
                    if initial {
                        undo.append {
                            guard try !replacement() else { return }
                            var latest = try publicationState()
                            if old.sites.contains(id) { latest.sites.insert(id) }
                            if latest.recordedError(for: id) == nil { latest.setError(old.recordedError(for: id), for: id) }
                            try encode(latest, to: publicationFile)
                        }
                    }
                }
            }
            // An unfinished registry write can only be replayed by observing absence.
            // Never infer permission to remove a row from the journal in this state.
            let replayingWrite = record.registrationWriteUncertain
            if record.step == .registrationRemoving {
                record.step = .registration
            }
            try advance(.registration, next: .trash) {
                let current = try registry()
                if replayingWrite {
                    let blockers = try blockingDeletionRegistrations(record, current: current, settings: settings)
                    if !blockers.isEmpty {
                        throw DeletionFolderConflict(message: ResumeDeletionPlan.blockedMessage(id, registrations: blockers))
                    }
                    return
                }
                try requireUnsharedFolder(current)
                guard let registered = current.sites.first(where: { $0.id == id }) else { return }
                guard registered.creationId == record.creationId else { throw CreationMismatch() }
                guard record.folderIdentity.map({ (try? FolderIdentity(folder)) == $0 }) ?? entryIsMissing(folder) else {
                    throw LocalWebError(StoredMessage("deletionRecovery.site-folder-changed"))
                }
                record.registrationNotStarted = false
                record.step = .registrationRemoving
                try encode(record, to: journal)
                try SiteRegistry.apply(.remove(record.registration), id: id, in: settings, allowSharedDatabase: true)
                if initial { undo.append {
                    do {
                        guard try !registeredFolderOverlaps(registry(), excludingTarget: true) else { throw LocalWebError(StoredMessage("deletionRecovery.registered-path-conflicts-another-registration")) }
                        #if DEBUG
                        let writer = SiteRegistry.Writer(beforeWrite: { try deletionCheckpoint?("before-rollback-write") })
                        try writer.apply(.restore(deletionRow, at: saved.index), id: id, in: settings, allowSharedDatabase: true)
                        #else
                        try SiteRegistry.apply(.restore(deletionRow, at: saved.index), id: id, in: settings, allowSharedDatabase: true)
                        #endif
                    } catch {
                        let savedRow = layout.backups.appending(path: "deleted-registration-\(record.suffix)/deleted-registration.json")
                        try directory(savedRow.deletingLastPathComponent(), privateAccess: true)
                        try deletionRow.write(to: savedRow, options: .atomic)
                        throw LocalWebError(StoredMessage("deletionRecovery.archived-registration", String(describing: error.localizedDescription), String(describing: savedRow.path)))
                    }
                } }
            }
            try advance(.trash) {
                let current = try registry()
                try requireUnsharedFolder(current)
                guard record.trash else { return }
                if site.kind == .wordpress {
                    guard record.wordpressTrashReviewed == true || site.ownsFolder(identity: record.folderIdentity) else { return }
                    guard try !replacement(in: current) else { throw CreationMismatch() }
                    let check = try checkWordPressTrash(site, in: settings, sites: current.sites, expectedIdentity: record.folderIdentity)
                    // A replay may reach this step after the move already succeeded.
                    if !initial, check == .missing { return }
                    if let reason = check.reason { throw LocalWebError(reason) }
                } else {
                    guard try !replacement(), site.ownsFolder(identity: record.folderIdentity),
                          (try? FolderIdentity(folder)) == record.folderIdentity else { return }
                }
                let trashedFolder: URL?
                do { trashedFolder = try trash(folder) }
                catch {
                    trashFailed = true
                    throw error
                }
                if let target = trashedFolder, initial { undo.append {
                    do {
                        let current = try registry()
                        if current.sites.contains(where: { $0.id == id }) {
                            _ = try current.requireRegistration(id, matching: deletionRow)
                        }
                        guard try !registeredFolderOverlaps(current, excludingTarget: true), entryIsMissing(folder), try FolderIdentity(target) == record.folderIdentity,
                           renamex_np(target.path, folder.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
                    } catch { throw LocalWebError(StoredMessage("deletionRecovery.folder-rollback-stopped-archive-location", String(describing: target.path), String(describing: error.localizedDescription))) }
                } }
            }
            if initial, record.step == .database, try canDrop() {
                try verifiedBackup()
                try startDatabase(db, started: &started)
                try db.deleteWithRecovery(site, backup: record.backupHash == nil ? nil : backup) { step, drop in
                    try advance(step) {
                        if try canDrop() { try drop() }
                    }
                }
            } else {
                try advance(.database) {
                    guard try canDrop(), record.backupHash != nil, let schema = record.database else { return }
                    try verifiedBackup()
                    try startDatabase(db, started: &started)
                    if try canDrop() { try db.dropDatabase(schema) }
                }
                try advance(.account) {
                    guard try canDrop(), let schema = record.account else { return }
                    try verifiedBackup()
                    try startDatabase(db, started: &started)
                    if try canDrop() { try db.dropAccount(schema) }
                }
            }
        } catch {
            #if DEBUG
            if error is DeletionInterruption { throw error }
            #endif
            if error is DeletionFolderConflict { throw error }
            // Preserve the existing synchronous failure recovery. A fresh process only resumes forward.
            guard initial else {
                guard site.kind == .wordpress, trashFailed else { throw error }
                var detail = ""
                if let current = try? registry(), !current.sites.contains(where: { $0.id == id }) {
                    detail += coreText("deletionRecovery.trash-retry-registration-removed")
                }
                if let identity = record.folderIdentity, (try? FolderIdentity(folder)) == identity {
                    detail += coreText("deletionRecovery.trash-retry-folder-remains")
                }
                guard !detail.isEmpty else { throw error }
                detail += coreText("deletionRecovery.trash-retry-options")
                throw deletionError(error, detail: detail)
            }
            record.step = .backup
            try encode(record, to: journal)
            var problems: [String] = []
            for action in undo.reversed() {
                do { try action() } catch { problems.append(error.localizedDescription) }
            }
            record.mayReviewAgain = problems.isEmpty
            if problems.isEmpty { record.registrationNotStarted = true }
            try encode(record, to: journal)
            let detail: String
            if !problems.isEmpty {
                detail = coreText("deletionRecovery.restore-incomplete-choose-finish-deletion-resume", problems.joined(separator: Localization.listSeparator))
            } else if site.kind == .wordpress, trashFailed, (try? registry().requireRegistration(id, matching: deletionRow)) != nil,
                      (try? FolderIdentity(folder)) == record.folderIdentity {
                detail = coreText("deletionRecovery.trash-failed-registration-and-folder-restored")
            } else {
                detail = coreText("deletionRecovery.resume-from-interrupted-deletion")
            }
            throw deletionError(error, detail: detail)
        }
        try advance(.state) {
            if try ownsLocal() { try move(store.stateFile, to: work.appending(path: "state.json")) }
        }
        try advance(.pending) {
            guard let name = record.pendingName else { return }
            let source = layout.staging.appending(path: name)
            if !entryIsMissing(source), try DeletionRecord.hash(source) == record.pendingHash,
               try !store.pendingIsReferenced(String(name.dropLast(7)), excludingOwnState: false) {
                try move(source, to: work.appending(path: name))
            }
        }
        try advance(.cleanup) {
            try archiveGenerations()
            if let schema = site.database, site.creationId == record.creationId,
               try databaseSaveRegistrations()[schema] == site.id + ":" + record.creationId.uuidString {
                _ = try acknowledgeDatabaseSaves([site])
            }
            try removeIfPresent(work)
        }
        try removeIfPresent(journal)
    }
}

func deletionPathsOverlap(_ first: String, _ second: String, caseSensitive: Bool) -> Bool {
    zip(first.components(separatedBy: "/"), second.components(separatedBy: "/")).allSatisfy {
        caseSensitive ? $0 == $1 : $0.caseInsensitiveCompare($1) == .orderedSame
    }
}
