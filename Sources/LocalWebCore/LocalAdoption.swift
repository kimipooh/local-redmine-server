import Foundation

public struct LocalAdoptionPlan: OperationPlan, Identifiable, Sendable {
    public let id: String
    public let creationId: UUID
    public let database: String
    public var token: UUID?
    public static var warning: String { coreText("localAdoption.verify-that-this-local-database-does-not") }
    let sharedRoot: URL?
    var registration: Data
    let stateHash: String?
    let connectionHash: String?
    let pendingHash: String?
    let restoreHash: String?
}

extension LocalStack {
    func adoptionTarget(_ id: String, proposed: UUID,
                        databaseExists: ((Site) -> Bool?)? = nil) throws -> (LocalAdoptionPlan, GenerationStore) {
        let settings = try settings()
        try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: true)
        let registry = try SiteRegistry(settings)
        guard let index = registry.sites.firstIndex(where: { $0.id == id }) else { throw CreationMismatch() }
        let site = registry.sites[index]
        func hasDatabase() throws -> Bool? {
            if let databaseExists { return databaseExists(site) }
            return try localDatabaseExists(site, in: settings)
        }
        try requireNoDeletion(site)
        guard site.isLegacyCreation, let schema = site.database else { throw CreationMismatch() }
        let entry = try restoreEntry(id: id)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let state = try store.state()
        let history = try store.scan(resuming: state.pending)
        let connection = siteConfig(id, layout: layout)
        if let entry {
            let tx = entry.record
            guard tx.state.creationId == nil, tx.state.database == nil, tx.state.unsaved,
                  tx.state.generation == nil, tx.state.pending == nil, state.pending == nil,
                  try restoreWasSwapped(tx), try GenerationStore.connectionDatabase(connection) == schema else {
                throw CreationMismatch()
            }
            // The dashboard can defer the SQL check when the restore record and connection match.
            guard try hasDatabase() != false else { throw CreationMismatch() }
        }
        guard history.records.isEmpty, history.issues.isEmpty, !history.hasForeignGenerations,
              state.creationId == nil || (entry != nil && state.creationId == site.creationId && state.unsaved), state.generation == nil,
              state.database == nil || state.database == schema,
              state.pending?.creationId == nil, state.pending?.parent == nil,
              state.pending?.supersedes?.isEmpty != false,
              state.pending == nil || state.pending?.database == schema,
              try !store.otherLocalSiteUses(schema),
              try !restoreFiles().entries.contains(where: { $0.record.state.database == schema }),
              try entryIsMissing(connection) || GenerationStore.connectionDatabase(connection) == schema,
              try !entryIsMissing(store.stateFile) || !entryIsMissing(connection) || hasDatabase() == true
        else { throw CreationMismatch() }
        let pending = try store.pendingDumpForDeletion()
        try store.requireCurrentRegistration()
        return try (LocalAdoptionPlan(id: id, creationId: site.creationId ?? proposed, database: schema,
                                      sharedRoot: canonical(settings.sharedRoot.standardizedFileURL),
                                      registration: registry.registration(at: index), stateHash: DeletionRecord.hash(store.stateFile),
                                      connectionHash: DeletionRecord.hash(connection), pendingHash: pending.map { try fileDigest($0).sha256 },
                                      restoreHash: entry.map { try fileDigest($0.file).sha256 }), store)
    }

    public func localAdoptionPlan(id: String) throws -> LocalAdoptionPlan {
        try locked {
            let plan = try adoptionTarget(id, proposed: UUID()).0
            return try remember(plan, at: layout.state.appending(path: ".adopt-plan-\(id).json"))
        }
    }

    public func adoptLocalData(id: String, planToken: UUID) throws {
        try locked {
            let file = layout.state.appending(path: ".adopt-plan-\(id).json")
            guard let saved = try? decode(LocalAdoptionPlan.self, from: file), saved.token == planToken else {
                throw LocalWebError(StoredMessage("localAdoption.plan-missing-used-or-replaced-reopen-plan"))
            }
            guard saved.sharedRoot != nil else {
                throw LocalWebError(StoredMessage("operationPlan.plan-changed-reopen-plan"))
            }
            var (plan, store) = try adoptionTarget(id, proposed: saved.creationId)
            try consume(plan, token: planToken, at: file)
            if store.site.creationId == nil {
                let tagged = try SiteRegistry.identify(plan.registration, id: id, proposed: plan.creationId, in: store.settings, sharedDB: false)
                var expected = plan
                expected.registration = tagged
                (plan, store) = try adoptionTarget(id, proposed: saved.creationId)
                guard plan == expected else { throw CreationMismatch() }
            }
            let entry = try restoreEntry(id: id)
            guard plan.restoreHash == (try entry.map { try fileDigest($0.file).sha256 }) else { throw CreationMismatch() }
            var state = try entry?.record.state ?? store.state()
            if entryIsMissing(store.stateFile) { state.unsaved = true }
            if let entry { try rebindInherited(entry.record) }
            try store.requireCurrentRegistration()
            try store.write(state)
            if let entry { try removeIfPresent(entry.file) }
        }
    }
}
