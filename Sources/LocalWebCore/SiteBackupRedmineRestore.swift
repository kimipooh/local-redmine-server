import Darwin
import Foundation

struct FullRedmineRestore: Codable {
    enum Phase: String, Codable { case preflighting, quiescing, evacuating, prepared, switching, testing, checked, rollingBack, rolledBack, committed, aborted }
    let original: RedmineJournal
    let vault: UUID
    let candidate: UUID
    let before: UUID
    let workID: UUID
    let directory: FolderIdentity
    let scopeGeneration: UUID
    let running: Bool
    var phase: Phase
    var managedDifferences: [String]?
    var swaps: [RedmineRestoreSwap]
    var incoming: RedmineRegistration?
    var preflightComplete: Bool?

    func verify(_ context: RedmineContext) throws {
        try verifyRedmineRestoreRegistration(context, original: original, incoming: incoming)
    }
}

func requireFullRedmineAdmission(_ context: RedmineContext, forSupervisor: Bool, backupGeneration: UUID?) throws {
    let file = try LocalStack(home: context.home).backupJournal(context.site.id)
    guard !entryIsMissing(file) else { return }
    try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
    let tx = try decode(FullRedmineRestore.self, from: file)
    try tx.verify(context)
    if tx.phase == .evacuating {
        if backupGeneration == tx.scopeGeneration { return }
        if forSupervisor, let process = identity(getpid()),
           let record = readRecord(RedmineSupervisorMode.direct.record, context.files),
           record.process == process {
            let file = record.databaseAdminIntent == tx.scopeGeneration ? context.scopeRequest : context.scopeAccepted
            if let request = try context.scopeRecord(RedmineScopeRequest.self, at: file), request.matches(context),
               request.generation == tx.scopeGeneration, request.scope == .db, request.previous == nil,
               request.supervisor == nil, request.database == nil { return }
        }
    }
    if forSupervisor, tx.running, [.checked, .rolledBack, .committed, .aborted].contains(tx.phase) { return }
    throw backupError("journal", context.site.id)
}

extension LocalStack {
    func restoreFullRedmine(_ initial: RedmineContext, generation: UUID?, vault: BackupVault, executable: URL,
                            cache: URL?, allowGemDownload: Bool, recovery: String?, placedSettings: ([String]) -> Void) throws -> SiteBackupRecord {
        var context = initial
        try context.requireRegularRedmineSite()
        let id = context.site.id
        let file = try backupJournal(id)
        try context.requireRedmineRegistered()
        guard entryIsMissing(context.restoreJournal) else { throw backupError("journal", id) }
        try requireNoRedmineImport(id)
        var tx: FullRedmineRestore
        func match(_ manifest: SiteBackupManifest) throws {
            guard manifest.kind == .redmine, manifest.creationId == context.creationId, manifest.siteID == id,
                  manifest.database?.schema == context.database else { throw backupError("identity", id) }
        }
        if let recovery {
            guard ["resume", "rollback"].contains(recovery), generation == nil else { throw backupError("invalid") }
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            tx = try decode(FullRedmineRestore.self, from: file)
            try tx.verify(context)
            guard tx.vault == vault.marker else { throw backupError("identity", id) }
            try releaseFullRedmineLease(context)
            try requireRedmineMaintenanceAccess(id)
        } else {
            try requireNoBackupRestore(id)
            try requireRedmineMaintenanceAccess(id)
            guard let generation else { throw backupError("generation") }
            _ = try requireFullGemCache(cache, allowDownload: allowGemDownload)
            let manifest = try vault.read(generation)
            try match(manifest)
            guard let release = manifest.redmine?.distribution else { throw backupError("invalid") }
            let original = try requireInstalledRedmine(context)
            guard try !RedmineLaunchd.live.daemonPresent(context) else { throw LocalWebError(StoredMessage("redmine.stop-daemon-to-restore")) }
            let running = try confirmedRedmineMaintenanceScope(context) == .full
            let workID = UUID()
            let work = try redmineRestoreFolder(workID, createParent: true)
            guard mkdir(work.path, 0o700) == 0 else { throw backupError("destination", id) }
            tx = try FullRedmineRestore(original: original, vault: vault.marker, candidate: generation, before: UUID(),
                workID: workID, directory: FolderIdentity(work), scopeGeneration: UUID(), running: running, phase: .preflighting,
                swaps: [], preflightComplete: false)
            if release != .legacy || original.distribution != .legacy {
                tx.incoming = .init(release)
            }
        }
        let work = try redmineRestoreFolder(tx.workID, createParent: false)
        if !entryIsMissing(work) {
            guard try FolderIdentity(work) == tx.directory else { throw backupError("identity", id) }
        } else if ![.committed, .aborted].contains(tx.phase) { throw backupError("identity", id) }
        var candidateSite = context.site
        if let incoming = tx.incoming { candidateSite.redmine = incoming }
        let candidate = try RedmineContext(settings: context.settings, site: candidateSite, home: layout.root,
                                           workspace: work.appending(path: "candidate"))
        let content = work.appending(path: "content")
        func checkpoint(_ phase: FullRedmineRestore.Phase) throws {
            var next = tx
            next.phase = phase
            try writeRedminePrivate(backupJSON(next), to: file)
            tx = next
            #if DEBUG
            backupCheckpoint?(phase.rawValue)
            #endif
        }
        func finish() throws -> SiteBackupRecord {
            if tx.running, tx.phase != .aborted || tx.preflightComplete != false {
                try startRedmineLocked(context, executable: executable)
            }
            let rollback = tx.phase == .rolledBack || tx.phase == .aborted
            let result = try vault.record(rollback && !entryIsMissing(vault.generation(tx.before)) ? tx.before : tx.candidate)
            let terminal: FullRedmineRestore.Phase = rollback ? .aborted : .committed
            if tx.phase != terminal { try checkpoint(terminal) }
            if !entryIsMissing(work) { try removeFullBackupWork(work, settings: context.settings) }
            try removeRedmineRecord(file)
            if !rollback { placedSettings(tx.managedDifferences ?? []) }
            return result
        }
        func apply(_ forward: Bool) throws {
            guard tx.swaps.map(\.part) == RedmineRestoreSwap.Part.allCases, try supervisorProcesses(context).isEmpty,
                  try !agentLoaded(context), try SiteRegistry(context.settings).sites.contains(context.site) else { throw CreationMismatch() }
            try withLocalLock(at: context.supervisorLock, wait: false) {
                try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
                try requireUnusedDatabaseFiles(candidate.files, socket: candidate.databaseSocket)
                for swap in tx.swaps { try swap.apply(active: context, staged: candidate, forward: forward) }
                var journal = tx.original
                if forward {
                    if let distribution = tx.incoming?.distribution { journal.useDistribution(distribution) }
                    journal.dataIdentity = try FolderIdentity(context.files.data)
                    journal.savedLAN = .init()
                    journal.restoredGeneration = tx.candidate
                    journal.restoredAt = Date()
                    journal.requiresDatabaseCipherKey = !entryIsMissing(context.cipherKey)
                }
                try writeRedmineJournal(journal, context: context)
                if tx.incoming != nil, let registration = forward ? tx.incoming : tx.original.registration {
                    context = try setRedmineRegistration(registration, for: context)
                }
            }
        }
        func rollBack() throws -> SiteBackupRecord {
            if tx.phase == .preflighting { return try abortPreflight() }
            try checkpoint(.rollingBack)
            if !tx.swaps.isEmpty {
                context = try redmineContext(id, settings: context.settings)
                try stopRedmine(redmineRestoreShutdownContext(context, original: tx.original, incoming: tx.incoming))
                try apply(false)
            }
            try checkpoint(.rolledBack)
            return try finish()
        }
        if [.committed, .aborted, .rolledBack].contains(tx.phase) { return try finish() }
        if recovery == "rollback" || tx.phase == .rollingBack { return try rollBack() }
        func finishForward() throws -> SiteBackupRecord {
            do { return try finish() }
            catch {
                // After commit only cleanup remains. Before it, a failed restart
                // must put the original app, gems, attachments, keys and DB back.
                guard tx.phase == .checked else { throw error }
                try rethrowAfterCleanup(error) { _ = try rollBack() }
            }
        }
        if tx.phase == .checked { return try finishForward() }
        if tx.phase == .preflighting {
            do {
                try checkpoint(.preflighting)
                try prepareCandidate()
                tx.preflightComplete = true
                try checkpoint(.quiescing)
            } catch {
                try rethrowAfterCleanup(error) { _ = try abortPreflight() }
            }
        }
        if tx.phase == .quiescing {
            try checkpoint(.quiescing)
            try stopRedmine(context)
            guard try confirmedRedmineMaintenanceScope(context) == nil else { throw CreationMismatch() }
            try checkpoint(.evacuating)
        }
        do {
            if tx.phase == .evacuating {
                if entryIsMissing(vault.generation(tx.before)) {
                    _ = try captureFullRedmine(context, vault: vault, executable: executable, purpose: "pre-restore",
                                               id: tx.before, scopeGeneration: tx.scopeGeneration)
                }
                try match(vault.read(tx.before))
                _ = try vault.change(tx.before, action: "freeze")
                try checkpoint(.prepared)
            }
            if tx.phase == .prepared {
                if tx.preflightComplete != true { try prepareCandidate() }
                guard try candidate.journal().stage == .complete else { throw CreationMismatch() }
                tx.swaps = try RedmineRestoreSwap.Part.allCases.map { try RedmineRestoreSwap($0, active: context, staged: candidate) }
                try checkpoint(.switching)
            }
            if tx.phase == .switching {
                try apply(true)
                try checkpoint(.testing)
            }
            guard tx.phase == .testing else { throw backupError("invalid") }
            try probeRestoredRedmine(context, termination: RedmineTermination())
            try checkpoint(.checked)
        } catch {
            try rethrowAfterCleanup(error) { _ = try rollBack() }
        }
        return try finishForward()

        func abortPreflight() throws -> SiteBackupRecord {
            tx.preflightComplete = false
            try checkpoint(.aborted)
            return try finish()
        }

        func prepareCandidate() throws {
            // Reconcile any interrupted private candidate before recreating it.
            if !entryIsMissing(candidate.files.root) {
                try discardFullRedmineCandidate(candidate.files.root, settings: context.settings)
                try fs.removeItem(at: candidate.files.root)
            }
            try removeIfPresent(content)
            try directory(content, privateAccess: true)
            let manifest = try vault.read(tx.candidate, into: content)
            try match(manifest)
            guard let release = manifest.redmine?.distribution, release == candidate.site.redmine?.distribution else {
                throw backupError("invalid")
            }
            let verified = try fullRedmineReference(release, context: context, in: work, gemCache: cache, allowGemDownload: allowGemDownload)
            // Same-site restoration preserves the site's own customizations.
            // The code-admission assessment belongs to import into a new site.
            tx.managedDifferences = RedmineBackupCode.managedDifferences(manifest.members)
            let gemCache = try requireFullGemCache(cache, allowDownload: allowGemDownload)
            try createRedmineWorkspace(candidate, ports: tx.original.ports, locale: tx.original.locale) { _ in }
            var journal = try candidate.journal()
            journal.token = tx.original.token
            try writeRedmineJournal(journal, context: candidate)
            let ready = try prepareFullRedmineCandidate(candidate, manifest: manifest, content: content, journal: journal,
                cache: gemCache, importing: false, reference: verified?.reference, migrationIDs: verified?.migrationIDs)
            try writeRedmineJournal(ready, context: candidate)
        }
    }
}
