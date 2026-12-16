import Darwin
import Foundation

struct RedminePayload: Codable, Equatable {
    let size: UInt64
    let sha256: String

    init(_ file: URL) throws { try self.init(file, trace: nil) }

    init(_ file: URL, cancelled: () -> Bool) throws {
        try self.init(file, trace: nil, cancelled: cancelled)
    }

    private init(_ file: URL, trace: RestoreTrace?, cancelled: () -> Bool = { false }) throws {
        let total = try RedmineArchive.regularSize(file)
        (size, sha256) = try fileDigest(file, trace: trace, total: total, cancelled: cancelled)
    }

    var valid: Bool { size > 0 && size <= RedmineArchive.limit && matches(sha256, #"^[0-9a-f]{64}\z"#) }

    func verify(_ file: URL, trace: RestoreTrace? = nil, cancelled: () -> Bool = { false }) throws {
        trace?.update(.hash)
        guard valid, try RedmineArchive.regularSize(file) == size, try Self(file, trace: trace, cancelled: cancelled) == self else {
            throw LocalWebError(StoredMessage("redmine.backup-integrity-mismatch"))
        }
    }
}

public enum RedmineBackupKind: String, Codable, Sendable {
    case manual, quit, periodic, handoff
}

public struct RedmineGeneration: Codable, Equatable, Identifiable, Sendable {
    static let formatName = "localweb.redmine"
    static let formatVersion = 1
    public let id: UUID
    public let parent: UUID?
    public let createdAt: Date
    public internal(set) var sourceMac: String? = nil
    public let backupKind: RedmineBackupKind?
    let format: String
    let version: Int
    let site: String
    let creationId: UUID
    let database: String

    // The label belongs to the receipt. Keep the generation identity in
    // the archive identical when an older version republishes a receipt.
    private enum CodingKeys: String, CodingKey {
        case id, parent, createdAt, format, version, site, creationId, database, backupKind
    }

    init(_ context: RedmineContext, parent: UUID?, backupKind: RedmineBackupKind? = nil, id: UUID = UUID()) {
        self.id = id
        self.parent = parent
        createdAt = Date()
        format = Self.formatName
        version = Self.formatVersion
        site = context.site.id
        creationId = context.creationId
        database = context.database
        self.backupKind = backupKind
    }

    func verify(_ context: RedmineContext, id expected: UUID) throws {
        guard format == Self.formatName, version == Self.formatVersion,
              id == expected, id != parent, createdAt.timeIntervalSinceReferenceDate.isFinite,
              site == context.site.id, creationId == context.creationId, database == context.database else {
            throw LocalWebError(StoredMessage("redmine.backup-identity-mismatch"))
        }
    }
}

struct RedmineGenerationReceipt: Codable, Equatable {
    let generation: RedmineGeneration
    let archive: RedminePayload
    var publishedAt: Date? = nil
    var sourceMac: String? = nil
}

struct RedmineBackupManifest: Codable {
    static let configuration = "config/configuration.yml"
    static let members: Set<String> = ["db.sql.gz", "files.tar.gz", configuration]
    static let tables = ["issues", "attachments", "wiki_pages", "projects", "users"]

    struct Versions: Codable {
        let redmine: String
        let ruby: String
        let mariaDB: String
        let bundler: String
        let application: String
    }

    let generation: RedmineGeneration
    let versions: Versions
    let charset: String
    let collation: String
    let plugins: [String: String]
    let locale: String
    let sourceRoot: String
    let sourceMac: String
    let requiresDatabaseCipherKey: Bool
    let files: [String: RedminePayload]
    let counts: [String: UInt64]
    var contentDigest: String? = nil
    var distributionSHA256: String? = nil

    var distribution: RedmineDistribution? {
        RedmineDistribution(recordedVersion: versions.redmine, sha256: distributionSHA256)
    }

    func verify(_ receipt: RedmineGenerationReceipt) throws {
        guard generation == receipt.generation, distribution != nil,
              Set(files.keys) == Self.members, files.values.allSatisfy(\.valid),
              Set(counts.keys) == Set(Self.tables),
              contentDigest.map({ matches($0, #"^[0-9a-f]{64}\z"#) }) ?? true,
              [charset, collation].allSatisfy({ matches($0, #"^[a-zA-Z0-9_]{1,64}\z"#) }),
              plugins.count <= 250, plugins.allSatisfy({ matches($0.key, #"^[a-zA-Z0-9_-]{1,128}\z"#) && $0.value.utf8.count <= 128 }),
              matches(sourceRoot, #"^[0-9a-f]{24}\z"#), sourceMac.utf8.count <= 255,
              [versions.ruby, versions.mariaDB, versions.bundler, versions.application]
                .allSatisfy({ matches($0, #"^[0-9]+(?:\.[0-9]+){1,3}(?:[-+][a-zA-Z0-9.-]+)?\z"#) }) else {
            throw LocalWebError(StoredMessage("redmine.invalid-backup-manifest"))
        }
        try validateRedmineLocale(locale)
    }

    static func decodeVerified(_ receipt: RedmineGenerationReceipt, context: RedmineContext,
                               archive: URL, work: URL, trace: RestoreTrace? = nil, cancelled: @escaping () -> Bool) throws -> RedmineBackupContents {
        try receipt.generation.verify(context, id: receipt.generation.id)
        return try decodeVerifiedContents(receipt, archive: archive, work: work, trace: trace, cancelled: cancelled)
    }

    // The caller verifies either the registered workspace identity (restore)
    // or the selected external receipt identity (new-site import).
    static func decodeVerifiedContents(_ receipt: RedmineGenerationReceipt, archive: URL, work: URL,
                                       trace: RestoreTrace? = nil, inspection: GenerationInspection? = nil,
                                       cancelled: @escaping () -> Bool) throws -> RedmineBackupContents {
        try receipt.archive.verify(archive, trace: trace, cancelled: cancelled)
        inspection?.complete(.archive, next: .structure)
        if trace?.step == .verifySave { trace?.update(.unpackSave) }
        else { trace?.begin(.unpackBackup) }
        let unpacked = work.appending(path: "archive")
        let attachments = work.appending(path: "files")
        for folder in [unpacked, attachments] {
            try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        }
        try inspection?.preflight(archive, required: Self.members.union(["manifest.json"]))
        let members = try RedmineArchive.unpack(archive, into: unpacked, trace: trace, cancelled: cancelled)
        trace?.update(.contents)
        guard members == Self.members.union(["manifest.json"]),
              Set(try fs.contentsOfDirectory(atPath: unpacked.path)) == ["db.sql.gz", "files.tar.gz", "config", "manifest.json"],
              try fs.contentsOfDirectory(atPath: unpacked.appending(path: "config").path) == ["configuration.yml"] else {
            throw LocalWebError(StoredMessage("redmine.unexpected-backup-members"))
        }
        inspection?.complete(.structure, next: .manifest)
        let manifestURL = unpacked.appending(path: "manifest.json")
        try inspection?.checkFormat(at: manifestURL)
        let manifest = try redmineBackupJSON(Self.self, from: manifestURL)
        try inspection?.check(manifest, against: receipt)
        try manifest.verify(receipt)
        trace?.backup(receipt, manifest: manifest)
        inspection?.complete(.manifest, next: .payloads)
        for (name, digest) in manifest.files {
            let file = unpacked.appending(path: name)
            if inspection != nil { try GenerationInspection.checkSize(digest, file: file) }
            try digest.verify(file, cancelled: cancelled)
        }
        let options = try redmineBackupJSON(RedmineBackupOptions.self, from: unpacked.appending(path: Self.configuration))
        try options.verify()
        inspection?.complete(.payloads, next: .expansion)
        let sql = work.appending(path: "db.sql")
        let dump = unpacked.appending(path: "db.sql.gz")
        let bundle = unpacked.appending(path: "files.tar.gz")
        try inspection?.reserve(RedmineArchive.expandedSize(dump, cancelled: cancelled))
        try RedmineArchive.inflateSQL(dump, to: sql, cancelled: cancelled)
        try inspection?.preflight(bundle)
        let files = try RedmineArchive.unpack(bundle, into: attachments, cancelled: cancelled)
        inspection?.complete(.expansion, next: .contentDigest)
        if let digest = manifest.contentDigest {
            guard try manifest.digest(sql: sql, attachments: attachments, paths: files, options: options,
                                      cancelled: cancelled) == digest else {
                throw LocalWebError(StoredMessage("redmine.backup-integrity-mismatch"))
            }
            inspection?.complete(.contentDigest, next: .sql)
        }
        return RedmineBackupContents(manifest: manifest, options: options, sql: sql, attachments: attachments, attachmentFiles: files)
    }

    static func verifyForListing(_ receipt: RedmineGenerationReceipt, archive: URL, trace: RestoreTrace? = nil,
                                 cancelled: @escaping () -> Bool = { false }) throws {
        try receipt.archive.verify(archive, trace: trace, cancelled: cancelled)
        let inventory = try RedmineArchive.scan(archive, selecting: "manifest.json", trace: trace, cancelled: cancelled)
        guard inventory.files == members.union(["manifest.json"]), let manifest = inventory.selected else {
            throw LocalWebError(StoredMessage("redmine.unexpected-backup-members"))
        }
        try JSONDecoder().decode(Self.self, from: manifest).verify(receipt)
    }
}

struct ValidatedRedmineGenerationSQL {
    let file: URL
    let encryptedValues: Int

    init(contents: RedmineBackupContents, work: URL, termination: RedmineTermination, trace: RestoreTrace? = nil) throws {
        trace?.update(.scan)
        file = work.appending(path: "checked.sql")
        let output = try RedmineArchive.newFile(file)
        defer { try? output.close() }
        let result = try RedmineImportSQL.scanGeneration(contents.sql, output: output, trace: trace) {
            #if DEBUG
            RedmineWork.checkpoint?("checked", contents.sql)
            #endif
            return termination.requested
        }
        encryptedValues = result.encrypted
        try output.synchronize()
    }
}

struct RedmineBackupOptions: Codable {
    static let keys = ["sudo_mode", "common_mark_enable_hardbreaks"]
    let production: [String: Bool]

    func verify() throws {
        guard Set(production.keys).isSubset(of: Self.keys) else {
            throw LocalWebError(StoredMessage("redmine.unsupported-backup-configuration"))
        }
    }
}

struct RedmineBackupContents {
    let manifest: RedmineBackupManifest
    let options: RedmineBackupOptions
    let sql: URL
    let attachments: URL
    let attachmentFiles: Set<String>
}

public struct RedmineSaveResult: Codable, Sendable {
    public let generation: RedmineGeneration
    public let published: Bool
    public let publicationError: String?
    public var reused = false
    public var databaseRunning: Bool? = nil
    package var recovery: RedmineRecovery?
    package var recoveryCause: RedmineRecoveryCause?
    package var causeCode: RedmineBackupCause?
    package var cleanupCause: RedmineBackupCause?
    // Only the live save can attest that no other cleanup failed.
    package var workspaceCleanupOnly = false

    private enum CodingKeys: String, CodingKey {
        case generation, published, publicationError, reused, databaseRunning, recovery, recoveryCause, causeCode, cleanupCause
    }
}

public struct RedmineSharedHistory: Sendable {
    public let generations: [RedmineGeneration]
    public let heads: [UUID]
    public let issues: [String]
    public var prunedGenerations: [RedmineGeneration] = []
    public var pruningGenerations: [RedmineGeneration] = []
    public internal(set) var legacyGenerationIDs: Set<UUID> = []
    var lineageHeads: Set<UUID> = []
    var incompleteAncestry = false

    public var headGenerations: [RedmineGeneration] {
        generations.filter { heads.contains($0.id) }
    }

    public var hasBranches: Bool { heads.count > 1 }
}

struct RedmineGenerationStore {
    private static let uploadActivityWindow: TimeInterval = 30 * 60

    let context: RedmineContext
    var local: URL { context.files.state.appending(path: "generations") }
    var pending: URL { local.appending(path: "pending") }
    var retained: URL { local.appending(path: "retained") }
    var receipts: URL { local.appending(path: "published") }
    private var namespace: URL { context.settings.redmineBackups }
    var shared: URL { namespace.appending(path: context.site.id) }
    var legacy: URL { context.settings.legacyRedmineBackups.appending(path: context.site.id) }

    func archive(_ folder: URL, _ id: UUID) -> URL { folder.appending(path: "\(id).redmine.tar.gz") }
    func metadata(_ folder: URL, _ id: UUID) -> URL { folder.appending(path: "\(id).json") }

    func read(_ folder: URL, _ id: UUID) throws -> RedmineGenerationReceipt {
        let record = try redmineBackupJSON(RedmineGenerationReceipt.self, from: metadata(folder, id))
        try record.generation.verify(context, id: id)
        guard record.archive.valid else { throw LocalWebError(StoredMessage("redmine.invalid-backup-receipt")) }
        return record
    }

    func localRecords(in folder: URL, pending: Bool, toleratingInvalid: Bool = false) throws -> [RedmineGenerationReceipt] {
        if entryIsMissing(local) { return [] }
        try requireRedminePrivate(local, mode: 0o700, type: S_IFDIR)
        if entryIsMissing(folder) { return [] }
        try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
        return try fs.contentsOfDirectory(atPath: folder.path).compactMap { name in
            guard let id = UUID(uuidString: pending ? name : String(name.dropLast(5))),
                  name == (pending ? id.uuidString : "\(id).json") else { return nil }
            let source = pending ? folder.appending(path: name) : folder
            do {
                try requireRedminePrivate(source, mode: 0o700, type: S_IFDIR)
                return try read(source, id)
            } catch where toleratingInvalid { return nil }
        }.sorted { ($0.generation.createdAt, $0.generation.id.uuidString) < ($1.generation.createdAt, $1.generation.id.uuidString) }
    }

    func prepareLocal() throws {
        for folder in [local, pending, receipts, retained] {
            if entryIsMissing(folder) {
                try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
        }
    }

    func localArchive(_ id: UUID) throws -> (record: RedmineGenerationReceipt, folder: URL)? {
        if entryIsMissing(local) { return nil }
        try requireRedminePrivate(local, mode: 0o700, type: S_IFDIR)
        for base in [pending, retained] where !entryIsMissing(base) {
            try requireRedminePrivate(base, mode: 0o700, type: S_IFDIR)
            let folder = base.appending(path: id.uuidString)
            if entryIsMissing(folder) { continue }
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
            return (try read(folder, id), folder)
        }
        return nil
    }

    func sharedArchiveFolder(_ id: UUID) throws -> URL {
        try checkSharedDirectories(create: false)
        if !entryIsMissing(metadata(shared, id)) { return shared }
        try checkLegacyDirectories()
        return entryIsMissing(metadata(legacy, id)) ? shared : legacy
    }

    func reusableLocalArchive(_ id: UUID) throws -> (record: RedmineGenerationReceipt, folder: URL)? {
        guard let local = try localArchive(id), entryIsMissing(pruneMarker(id)) else { return nil }
        if (try? checkSharedDirectories(create: false)) != nil, let record = try? read(shared, id) {
            return record.generation == local.record.generation && record.archive == local.record.archive ? local : nil
        }
        // Keep retrying unpublished saves, including during a shared-folder outage.
        // A retained legacy publication is ancestry only.
        guard local.folder.deletingLastPathComponent().path == pending.path,
              entryIsMissing(metadata(legacy, id)) else { return nil }
        return local
    }

    // The local publication date is written after upload. Neither that date
    // nor the optional display label identifies the archived generation.
    func recheckPublication(_ local: RedmineGenerationReceipt, sharedIdentity: FolderIdentity,
                            trace: RestoreTrace?, cancelled: @escaping () -> Bool) throws {
        let id = local.generation.id
        func checkReceipt() throws {
            try requireRegistration(sharedIdentity: sharedIdentity)
            try checkSharedDirectories(create: false)
            try requireUnprunedSharedArchive(id)
            let remote = try read(shared, id)
            guard remote.generation == local.generation else { throw LocalWebError(StoredMessage("redmine.backup-identity-mismatch")) }
            guard remote.archive.size == local.archive.size else { throw LocalWebError(StoredMessage("redmine.receipt-size-mismatch")) }
            guard remote.archive.sha256 == local.archive.sha256 else { throw LocalWebError(StoredMessage("redmine.receipt-hash-mismatch")) }
        }
        try checkReceipt()
        let folder = try FolderIdentity(shared)
        try RedmineBackupManifest.verifyForListing(local, archive: archive(shared, id), trace: trace, cancelled: cancelled)
        try checkReceipt()
        guard try FolderIdentity(shared) == folder else { throw CreationMismatch() }
    }

    func matchesCurrentPublication(_ record: RedmineGenerationReceipt) -> Bool {
        guard (try? checkSharedDirectories(create: false)) != nil,
              let current = try? read(shared, record.generation.id) else { return true }
        return current.generation == record.generation && current.archive == record.archive
    }

    func saveHistory(_ journal: RedmineJournal) throws -> (latest: RedmineGeneration?, parent: UUID?) {
        let published = try localRecords(in: receipts, pending: false, toleratingInvalid: true)
        let pending = try localRecords(in: pending, pending: true, toleratingInvalid: true)
        let records = published + pending
        let current = records.filter { $0.generation.createdAt > (journal.restoredAt ?? .distantPast) }
            .sorted { ($0.generation.createdAt, $0.generation.id.uuidString) > ($1.generation.createdAt, $1.generation.id.uuidString) }
        // Keep ancestry for published generations, including older receipts with no local archive.
        let publishedIDs = Set(published.map(\.generation.id))
        let parent = current.first { record in
            let id = record.generation.id
            if publishedIDs.contains(id) { return true }
            return (try? record.archive.verify(archive(self.pending.appending(path: id.uuidString), id))) != nil
        }?.generation.id ?? journal.restoredGeneration
        let restored = records.first { $0.generation.id == journal.restoredGeneration }
        return (current.first?.generation ?? restored?.generation, parent)
    }

    func sharedHistory(verifyFormat: Bool = false, verified: (RedmineGenerationReceipt) -> Void = { _ in }) throws -> RedmineSharedHistory {
        try checkSharedDirectories(create: false)
        var records: [UUID: RedmineGeneration] = [:]
        var pruned: Set<UUID> = []
        var pruning: Set<UUID> = []
        var legacyIDs: Set<UUID> = []
        var seen: Set<UUID> = []
        var issues: [String] = []
        func scan(_ folder: URL) throws {
            if entryIsMissing(folder) { return }
            for name in try fs.contentsOfDirectory(atPath: folder.path).sorted() {
                if name.hasSuffix(".upload") || name.hasSuffix(".upload.manifest") {
                    issues.append(coreText("redmine.upload-in-progress", name))
                    continue
                }
                if name.hasSuffix(".redmine.tar.gz"),
                   let id = UUID(uuidString: String(name.dropLast(".redmine.tar.gz".count))),
                   entryIsMissing(metadata(folder, id)) {
                    issues.append(coreText("redmine.missing-receipt", id.uuidString))
                }
                guard name.hasSuffix(".json"), let id = UUID(uuidString: String(name.dropLast(5))),
                      name == metadata(folder, id).lastPathComponent, seen.insert(id).inserted else { continue }
                do {
                    let record = try read(folder, id)
                    let payload = archive(folder, id)
                    if try readPruneMarker(record, in: folder) != nil {
                        pruned.insert(id)
                        if !entryIsMissing(payload) || !entryIsMissing(pruningArchive(id, in: folder)) { pruning.insert(id) }
                    } else if entryIsMissing(payload) {
                        issues.append(coreText("redmine.missing-archive", id.uuidString))
                        continue
                    } else if try RedmineArchive.regularSize(payload) != record.archive.size {
                        issues.append(coreText("redmine.archive-size-mismatch", id.uuidString))
                        continue
                    } else {
                        if verifyFormat { try RedmineBackupManifest.verifyForListing(record, archive: payload) }
                        else { try record.archive.verify(payload) }
                        if folder == shared { verified(record) }
                    }
                    var generation = record.generation
                    generation.sourceMac = record.sourceMac
                    records[id] = generation
                    if folder == legacy { legacyIDs.insert(id) }
                } catch { issues.append(coreText("redmine.invalid-generation", id.uuidString)) }
            }
        }
        try scan(shared)
        do {
            try checkLegacyDirectories()
            try scan(legacy)
        } catch {
            issues.append(coreText("redmine.legacy-backup-storage-unavailable"))
        }
        var childCounts: [UUID: Int] = [:]
        var incompleteAncestry = false
        for (id, record) in records {
            if let parent = record.parent {
                if records[parent] != nil { childCounts[parent, default: 0] += 1 }
                else {
                    incompleteAncestry = true
                    issues.append(coreText("redmine.missing-parent", id.uuidString, parent.uuidString))
                }
            }
        }
        let heads = records.keys.filter { childCounts[$0] == nil }.sorted { $0.uuidString < $1.uuidString }
        var leaves = heads
        var visited = 0
        while let id = leaves.popLast() {
            visited += 1
            if let parent = records[id]?.parent, let count = childCounts[parent] {
                childCounts[parent] = count - 1
                if count == 1 { leaves.append(parent) }
            }
        }
        if visited != records.count {
            incompleteAncestry = true
            issues.append(coreText("redmine.invalid-ancestry"))
        }
        let generations = records.values.sorted {
            ($0.createdAt, $0.id.uuidString) < ($1.createdAt, $1.id.uuidString)
        }
        return .init(generations: generations.filter { !pruned.contains($0.id) },
                     heads: heads.filter { !pruned.contains($0) }, issues: issues.sorted(),
                     prunedGenerations: generations.filter { pruned.contains($0.id) && !pruning.contains($0.id) },
                     pruningGenerations: generations.filter { pruning.contains($0.id) },
                     legacyGenerationIDs: legacyIDs,
                     lineageHeads: Set(heads), incompleteAncestry: incompleteAncestry)
    }

    func checkSharedDirectories(create: Bool) throws {
        try requireRealDirectory(context.settings.sharedRoot)
        for folder in [namespace, shared] {
            try requireRealDirectory(folder, mayBeMissing: true)
            if create && entryIsMissing(folder) {
                do { try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: nil) }
                catch { try requireRealDirectory(folder) }
            }
        }
    }

    private func checkLegacyDirectories() throws {
        for folder in [context.settings.dumps, context.settings.legacyRedmineBackups, legacy] {
            try requireRealDirectory(folder, mayBeMissing: true)
        }
    }

    // Publication can rely on exclusive renames without flock. Pruning cannot.
    func lockSharedDirectory(_ fd: Int32, publishing: Bool, trace: RestoreTrace?, cancelled: () -> Bool) throws {
        var waiting = false
        defer { if waiting { trace?.update(nil) } }
        while true {
            if cancelled() { throw RedmineBackupCause.cancelled.error }
            if flock(fd, LOCK_EX | LOCK_NB) == 0 { return }
            let failure = errno
            if failure == EINTR { continue }
            if publishing && (failure == ENOTSUP || failure == EOPNOTSUPP) { return }
            guard failure == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO) }
            if !waiting { trace?.update(.waitShared); waiting = true }
            Thread.sleep(forTimeInterval: 0.01)
        }
    }

    func publish(_ record: RedmineGenerationReceipt, sharedIdentity: FolderIdentity? = nil,
                 run: RedmineRunRecorder? = nil,
                 cancelled: @escaping () -> Bool = { false }) throws {
        let id = record.generation.id
        try record.generation.verify(context, id: id)
        try requireRegistration(sharedIdentity: sharedIdentity)
        try checkSharedDirectories(create: true)
        try requireUnprunedSharedArchive(id)
        guard !entryIsMissing(metadata(shared, id)) || entryIsMissing(metadata(legacy, id)) else {
            throw LocalWebError(StoredMessage("redmine.legacy-generation-read-only"))
        }
        guard let local = try localArchive(id), local.record == record else { throw CreationMismatch() }
        let localFolder = local.folder
        let final = archive(shared, id)
        let receipt = metadata(shared, id)
        let upload = shared.appending(path: ".\(id)-\(UUID()).upload")
        let metadataUpload = upload.appendingPathExtension("manifest")
        defer { try? removeIfPresent(upload); try? removeIfPresent(metadataUpload) }
        let folderIdentity = try FolderIdentity(shared)
        if entryIsMissing(final) {
            try RedmineArchive.copy(archive(localFolder, id), to: upload, trace: run?.trace, cancelled: cancelled)
            try record.archive.verify(upload, trace: run?.trace, cancelled: cancelled)
        } else {
            try record.archive.verify(archive(localFolder, id), trace: run?.trace, cancelled: cancelled)
        }
        try encode(record, to: metadataUpload)
        let fd = open(shared.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        try lockSharedDirectory(fd, publishing: true, trace: run?.trace, cancelled: cancelled)
        try requireRegistration(sharedIdentity: sharedIdentity)
        try checkSharedDirectories(create: false)
        guard !cancelled(), try FolderIdentity(shared) == folderIdentity else { throw CreationMismatch() }
        try requireUnprunedSharedArchive(id)
        let rechecked = !entryIsMissing(receipt)
        if !rechecked {
            guard try redmineBackupJSON(RedmineGenerationReceipt.self, from: metadataUpload) == record else {
                throw CreationMismatch()
            }
            if entryIsMissing(final) {
                guard renamex_np(upload.path, final.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
            } else {
                try record.archive.verify(final, trace: run?.trace)
            }
            guard renamex_np(metadataUpload.path, receipt.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
        }
        // Keep the publication boundary observable, but the metadata
        // rename has committed the upload. Only verification can fail it now.
        _ = cancelled()
        let sharedRecord = try read(shared, id)
        // Older publishers can omit the optional display name.
        guard sharedRecord.generation == record.generation, sharedRecord.archive == record.archive,
              sharedRecord.publishedAt == record.publishedAt else { throw CreationMismatch() }
        if rechecked {
            try RedmineBackupManifest.verifyForListing(record, archive: final, trace: run?.trace, cancelled: cancelled)
        } else {
            try record.archive.verify(final, trace: run?.trace)
        }
        run?.confirmed(id, rechecked: rechecked)
        cleanStaleUploads(id)
        if entryIsMissing(metadata(receipts, id)) {
            var published = record
            published.publishedAt = Date()
            try writeRedminePrivate(JSONEncoder().encode(published), to: metadata(receipts, id))
        }
        let retainedFolder = retained.appending(path: id.uuidString)
        if localFolder != retainedFolder {
            guard renamex_np(localFolder.path, retainedFolder.path, UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
        }
        // The rename leaves either a pending or a retained archive across interruptions.
        // Only remove older published archives after this one is verified and retained.
        let retainedRecords = try localRecords(in: retained, pending: true, toleratingInvalid: true)
        if let latest = retainedRecords.last, latest.generation.id != id {
            let latestArchive = archive(retained.appending(path: latest.generation.id.uuidString), latest.generation.id)
            guard (try? latest.archive.verify(latestArchive)) != nil else { return }
        }
        for previous in retainedRecords.dropLast() {
            try? removeIfPresent(retained.appending(path: previous.generation.id.uuidString))
        }
    }

    private func cleanStaleUploads(_ id: UUID) {
        let prefix = ".\(id)-"
        let suffix = ".upload"
        let cutoff = Date().addingTimeInterval(-Self.uploadActivityWindow)
        let names = (try? fs.contentsOfDirectory(atPath: shared.path)) ?? []
        let uploads = Set(names.map { name in
            name.hasSuffix(".manifest") ? String(name.dropLast(".manifest".count)) : name
        }.filter { name in
            guard name.hasPrefix(prefix), name.hasSuffix(suffix) else { return false }
            let attempt = String(name.dropFirst(prefix.count).dropLast(suffix.count))
            return UUID(uuidString: attempt)?.uuidString == attempt
        })
        for name in uploads {
            let upload = shared.appending(path: name)
            let pair = [upload, upload.appendingPathExtension("manifest")].filter { !entryIsMissing($0) }
            guard pair.allSatisfy({ file in
                var info = stat()
                return lstat(file.path, &info) == 0 && info.st_uid == geteuid()
                    && info.st_mode & S_IFMT == S_IFREG && info.st_nlink == 1
                    && Date(timeIntervalSince1970: Double(info.st_mtimespec.tv_sec)
                            + Double(info.st_mtimespec.tv_nsec) / 1e9) < cutoff
            }) else { continue }
            for file in pair { try? removeIfPresent(file) }
        }
    }

    func requireRegistration(sharedIdentity: FolderIdentity? = nil) throws {
        try context.requireRegularRedmineSite()
        try requireRealDirectory(context.settings.sharedRoot)
        if let sharedIdentity {
            guard sharedIdentity == (try FolderIdentity(context.settings.sharedRoot)) else { throw CreationMismatch() }
        }
        let site = try SiteRegistry(context.settings).sites.first { $0.id == context.site.id }
        guard let site, site.kind == .redmine, site.redmineTrial == nil, site.creationId == context.creationId,
              site.database == context.database, site.redmine?.distribution == context.site.redmine?.distribution else { throw CreationMismatch() }
    }
}

func redmineBackupJSON<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    _ = try RedmineArchive.regularSize(url, limit: RedmineArchive.metadataLimit)
    return try decode(type, from: url)
}
