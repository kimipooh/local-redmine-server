import Foundation

public struct LocalArchivePlan: OperationPlan, Sendable, Identifiable {
    public let id: String
    public let database: String?
    public var token: UUID?
    public var retainedReason: String? { retention?.message?.display }
    let retention: Retention?
    let sharedRoot: URL?

    enum Retention: Codable, Equatable, Sendable {
        case none, rollbackCopyRemoved, legacyRestore, invalidConnection(StoredMessage), sharedDatabase(String), ambiguousDatabase

        var message: StoredMessage? {
            switch self {
            case .none: nil
            case .rollbackCopyRemoved: StoredMessage("localArchive.rollback-has-already-removed-copy-standard-database")
            case .legacyRestore: StoredMessage("localArchive.restore-record-from-previous-version-will-be")
            case .invalidConnection(let error): .localized("localArchive.database-account-will-be-kept", [error])
            case .sharedDatabase(let schema): StoredMessage("localArchive.database-its-account-will-be-kept-because", schema)
            case .ambiguousDatabase: StoredMessage("localArchive.database-account-will-be-kept-because-this")
            }
        }

        func matches(_ expected: Self?) -> Bool {
            // The connection file hash is compared separately from its diagnostic.
            if case .invalidConnection = self, case .invalidConnection? = expected { return true }
            return self == expected
        }
    }

    func matches(_ expected: Self) -> Bool {
        guard let retention else { return false }
        return id == expected.id && sharedRoot == expected.sharedRoot && database == expected.database &&
            retention.matches(expected.retention) && journalOnly == expected.journalOnly &&
            swapped == expected.swapped && registration == expected.registration && restoreName == expected.restoreName &&
            restoreHash == expected.restoreHash && stateHash == expected.stateHash &&
            connectionHash == expected.connectionHash && pendingHash == expected.pendingHash
    }
    public var preservesLocalData: Bool { journalOnly == true }
    let journalOnly: Bool?
    let swapped: Bool?
    var registration: Data?
    let restoreName: String?
    let restoreHash: String?
    let stateHash: String?
    let connectionHash: String?
    let pendingHash: String?
}

extension LocalStack {
    private func archiveTarget(id: String) throws -> (LocalArchivePlan, GenerationStore, URL?) {
        let settings = try settings()
        let registry = try SiteRegistry(settings, allowSharedDatabase: true)
        let index = registry.sites.firstIndex { $0.id == id }
        let row = index.map { registry.sites[$0] }
        guard row?.kind != .redmine else { throw LocalWebError(StoredMessage("redmine.dedicated-management")) }
        let entry = try restoreEntry(id: id)
        let restore = entry?.record.state
        var committedRestore = false
        let site: Site
        if let entry {
            let tx = entry.record
            committedRestore = try restoreWasSwapped(tx, allowDiscardedCopy: tx.allowsDiscardedCopy)
            if let identity = tx.state.creationId {
                guard tx.state.database != nil, row?.creationId != identity else { throw CreationMismatch() }
            } else if tx.state.database != nil {
                throw CreationMismatch()
            }
            site = row ?? Site(id: id, name: id, path: id, kind: .php, database: tx.state.database, creationId: tx.state.creationId)
        } else if let row { site = row }
        else { throw LocalWebError(StoredMessage("localArchive.cannot-find-site-registration-or-restore-record")) }
        try requireNoDeletion(site)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        if restore == nil {
            try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: true)
            do {
                try store.checkOwnership { try localDatabaseExists(site, in: settings) }
                throw LocalWebError(StoredMessage("localArchive.no-local-data-an-unknown-origin-or"))
            } catch is CreationMismatch {
                // The explicit detach operation is available for data refused by the normal paths.
            }
        }
        if owned(readRecord("apache", layout)) != nil, try publicationState().sites.contains(id) {
            throw LocalWebError(StoredMessage("localArchive.stop-publishing-before-archiving-local-data"))
        }
        let discardedCopy = entry.map { entryIsMissing(layout.backups.appending(path: $0.record.candidate)) } ?? false
        if let entry, discardedCopy || entry.record.state.creationId == nil {
            if discardedCopy {
                let db = Database(settings: settings, layout: layout, target: .recovery(entry.record))
                try db.verifiedDatadir(allowStopped: true)
            }
            let plan = try LocalArchivePlan(id: id, database: nil,
                retention: discardedCopy ? .rollbackCopyRemoved : .legacyRestore, sharedRoot: settings.sharedRoot,
                journalOnly: true, swapped: committedRestore, registration: index.map { try registry.registration(at: $0) },
                restoreName: entry.file.lastPathComponent, restoreHash: fileDigest(entry.file).sha256,
                stateHash: nil, connectionHash: nil, pendingHash: nil)
            return (plan, store, nil)
        }
        let metadata = entryIsMissing(store.stateFile) ? nil : try decode(GenerationStore.Ownership.self, from: store.stateFile)
        let connection = siteConfig(id, layout: layout)
        if restore != nil, let identity = metadata?.creationId, identity != restore?.creationId { throw CreationMismatch() }
        var connectionProblem: StoredMessage?
        var schemas = Set([committedRestore ? restore?.database : nil, metadata?.database, metadata?.pending?.database].compactMap { $0 })
        if !entryIsMissing(connection) {
            do { schemas.insert(try GenerationStore.connectionDatabase(connection)) }
            catch { connectionProblem = StoredMessage(error) }
        }
        if let restore, connectionProblem != nil || schemas.contains(where: { $0 != restore.database }) || metadata?.pending?.creationId.map({ $0 != restore.creationId }) == true {
            throw CreationMismatch()
        }
        let schema = schemas.count == 1 ? schemas.first : nil
        var retention = LocalArchivePlan.Retention.none
        if let connectionProblem { retention = .invalidConnection(connectionProblem) }
        else if let schema {
            guard validDatabase(schema) else { throw CreationMismatch() }
            if try registry.sites.contains(where: { $0.kind != .redmine && $0.id != id && $0.database == schema })
                || (try? store.otherLocalSiteUses(schema)) != false
                || (try restoreFiles()).entries.contains(where: { $0.record.site != id && $0.record.state.database == schema }) {
                retention = .sharedDatabase(schema)
            }
        } else {
            retention = .ambiguousDatabase
        }
        let local = Site(id: id, name: site.name, path: site.path, kind: site.kind,
                         database: metadata?.pending?.database ?? schema, php: site.php, creationId: metadata?.creationId)
        let localStore = GenerationStore(site: local, settings: settings, layout: layout)
        let pending = try localStore.pendingDumpForDeletion()
        return (try LocalArchivePlan(id: id, database: retention == .none ? schema : nil, retention: retention, sharedRoot: settings.sharedRoot,
                                     journalOnly: nil, swapped: entry == nil ? nil : committedRestore,
                                     registration: index.map { try registry.registration(at: $0) },
                                     restoreName: entry?.file.lastPathComponent,
                                     restoreHash: entry.flatMap { try DeletionRecord.hash($0.file) },
                                     stateHash: DeletionRecord.hash(store.stateFile),
                                     connectionHash: DeletionRecord.hash(connection),
                                     pendingHash: pending.map { try fileDigest($0).sha256 }), localStore, pending)
    }

    public func localArchivePlan(id: String, remember: Bool = false) throws -> LocalArchivePlan {
        try locked {
            let plan = try archiveTarget(id: id).0
            if remember { return try self.remember(plan, at: layout.state.appending(path: ".archive-plan-\(id).json")) }
            return plan
        }
    }

    public func archiveLocalData(id: String, confirmedPlan: LocalArchivePlan? = nil, planToken: UUID? = nil) throws -> URL {
        try locked {
            try requireDatabaseAdminReleased()
            let (review, store, pending) = try archiveTarget(id: id)
            var plan = review
            let confirmation = layout.state.appending(path: ".archive-plan-\(id).json")
            if let token = planToken ?? confirmedPlan?.token { try consume(plan, token: token, at: confirmation) }
            else if let confirmedPlan, !plan.matches(confirmedPlan) { throw LocalWebError(StoredMessage("localArchive.archive-plan-changed-reopen-plan")) }
            if !plan.preservesLocalData, let row = plan.registration,
               try JSONDecoder().decode(Site.self, from: row).creationId == nil {
                plan.registration = try SiteRegistry.identify(row, id: id, proposed: UUID(), in: store.settings, sharedDB: true)
                guard try archiveTarget(id: id).0 == plan else { throw CreationMismatch() }
            }
            let backup = layout.backups.appending(path: "detached-\(id)-\(UUID())")
            try directory(backup, privateAccess: true)
            let db = Database(settings: store.settings, layout: layout)
            let initialized = !entryIsMissing(layout.data.appending(path: "mysql"))
            var started: [String] = []
            defer { if started.contains("mariadb") { try? stop("mariadb") } }
            if let entry = try restoreEntry(id: id) {
                guard plan.restoreHash == (try fileDigest(entry.file).sha256),
                      plan.swapped == (try restoreWasSwapped(entry.record, allowDiscardedCopy: entry.record.allowsDiscardedCopy)) else { throw CreationMismatch() }
                try restoreNormalDatadir(entry.record, db: db, allowDiscardedCopy: entry.record.allowsDiscardedCopy)
                if plan.swapped == true { try rebindInherited(entry.record) }
            }
            var verifiedDump: URL?
            if initialized, plan.database != nil {
                try startDatabase(db, started: &started)
                if try db.contains(store.site) {
                    let dump = backup.appending(path: "database.sql")
                    let temporary = backup.appending(path: ".database.sql.partial")
                    defer { try? removeIfPresent(temporary) }
                    try db.dump(store.site, to: temporary, live: true, asAdministrator: true)
                    try checkDumpTrailer(temporary)
                    try fs.moveItem(at: temporary, to: dump)
                    verifiedDump = dump
                }
            }
            let connection = siteConfig(id, layout: layout)
            let metadataFiles = plan.preservesLocalData ? [] : [store.stateFile, connection] + [pending].compactMap { $0 }
            let files = metadataFiles + [plan.restoreName.map { layout.state.appending(path: $0) }].compactMap { $0 }
            for source in files where !entryIsMissing(source) {
                let copy = backup.appending(path: source.lastPathComponent)
                try fs.copyItem(at: source, to: copy)
                guard try fileDigest(copy).sha256 == fileDigest(source).sha256 else {
                    throw LocalWebError(StoredMessage("localArchive.cannot-verify-archived-files"))
                }
            }
            guard try archiveTarget(id: id).0 == plan else { throw CreationMismatch() }
            do {
                if initialized, plan.database != nil {
                    try db.deleteWithRecovery(store.site, backup: verifiedDump) { _, drop in
                        guard (try? archiveTarget(id: id).0) == plan else { throw CreationMismatch() }
                        try drop()
                    }
                }
                if plan.database != nil { try db.forgetCredentials(for: id) }
                for source in files { try removeIfPresent(source) }
                try removeIfPresent(confirmation)
            } catch {
                throw LocalWebError(StoredMessage("localArchive.archived-data", String(describing: redacted(error.localizedDescription)), String(describing: backup.path)))
            }
            return backup
        }
    }
}
