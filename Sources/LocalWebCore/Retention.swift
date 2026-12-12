import Darwin
import Foundation

public struct PruningConfirmation: Codable, Equatable, Sendable {
    public let date: Date
    public let host: String
    public let version: String
    public let build: String
}

public struct RetentionUsage: Identifiable, Sendable {
    public let id: String
    public let name: String
    public let sharedLimit: Int
    public let backupLimit: Int
    public let archives: Int
    public let archiveBytes: UInt64
    public let pruned: Int
    public let candidates: [String]
    public let reclaimableBytes: UInt64
    public let backups: Int
    public let backupBytes: UInt64
    public let protectedBackups: [String]
    public let backupCandidates: [String]
    public let reclaimableBackupBytes: UInt64
    fileprivate let fingerprint: String
    fileprivate let deferredReason: StoredMessage?
    public var deferred: String? { deferredReason?.display }
    public fileprivate(set) var lastCleanup: String?
}

public struct RetentionOverview: Sendable {
    public let confirmation: PruningConfirmation?
    public let sites: [RetentionUsage]
    public let unidentified: [String]
    public let unidentifiedBytes: UInt64
}

// Individual site files avoid replacing another site's settings when two Macs edit different limits.
private struct RetentionSettings {
    let shared: URL
    let local: URL

    init(_ settings: Settings, _ layout: Layout) throws {
        let config = settings.sharedRoot.appending(path: "config")
        try requireRealDirectory(config, mayBeMissing: true)
        shared = config.appending(path: "retention")
        local = layout.config.appending(path: "retention")
        for folder in [shared, local] { try requireRealDirectory(folder, mayBeMissing: true) }
    }

    static func validate(_ count: Int) throws {
        guard (1...100).contains(count) else { throw LocalWebError(StoredMessage("retention.range")) }
    }

    func checkSharedFiles() throws {
        guard !entryIsMissing(shared) else { return }
        for name in try fs.contentsOfDirectory(atPath: shared.path)
            where name != ".DS_Store" && name != "confirmation.json" && !matches(name, #"^site-[a-z][a-z0-9_-]{0,31}\.json\z"#) {
            throw LocalWebError(StoredMessage("retention.unexpected", name))
        }
    }

    func read<T: Decodable>(_ type: T.Type, _ url: URL) throws -> T? {
        if entryIsMissing(url) { return nil }
        _ = try fileDigest(url)
        return try decode(type, from: url)
    }

    var confirmationFile: URL { shared.appending(path: "confirmation.json") }

    func confirmation() throws -> PruningConfirmation? {
        try checkSharedFiles()
        return try read(PruningConfirmation.self, confirmationFile)
    }

    func limits(_ id: String) throws -> (shared: Int, local: Int) {
        let name = "site-\(id).json"
        let counts = (try read(Int.self, shared.appending(path: name)) ?? 7,
                      try read(Int.self, local.appending(path: name)) ?? 2)
        try Self.validate(counts.0)
        try Self.validate(counts.1)
        return counts
    }
}

struct RestoreBackupTag: Codable {
    let site: String
    let creationId: UUID?
    let date: Date
    let protected: Bool
    let identity: FolderIdentity
}

private struct CleanupResult {
    var shared = 0
    var local = 0
    var sharedDisabled = false
}

private struct BackupEntry {
    let name: String
    let bytes: UInt64
    let tag: RestoreBackupTag?
}

// Count logical regular-file bytes. Directory enumeration does not follow symbolic links.
private func backupBytes(_ folder: URL) throws -> UInt64 {
    let keys: [URLResourceKey] = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
    var failure: Error?
    guard let walk = fs.enumerator(at: folder, includingPropertiesForKeys: keys, errorHandler: { _, error in
        failure = error
        return false
    }) else { throw LocalWebError(StoredMessage("stack.cannot-verify-real-directory", folder.path)) }
    var total: UInt64 = 0
    for case let file as URL in walk {
        let info = try file.resourceValues(forKeys: Set(keys))
        if info.isRegularFile == true, info.isSymbolicLink != true { total += UInt64(info.fileSize ?? 0) }
    }
    if let failure { throw failure }
    return total
}

extension LocalStack {
    private var backupTags: URL { layout.state.appending(path: "restore-backups") }

    func recordBackup(_ tx: RestoreTransaction) throws {
        // Older journals and uncommitted candidates have no retention eligibility.
        guard let date = tx.backupDate, let protected = tx.protectBackup else { return }
        try requireRealDirectory(backupTags, mayBeMissing: true)
        try directory(backupTags, privateAccess: true)
        let identity = try FolderIdentity(layout.backups.appending(path: tx.candidate))
        guard identity.inode == tx.originalInode else { throw CreationMismatch() }
        try encode(RestoreBackupTag(site: tx.site, creationId: tx.state.creationId, date: date,
                                    protected: protected, identity: identity),
                   to: backupTags.appending(path: tx.candidate))
    }

    private func inventory(_ sites: [Site]) throws -> [BackupEntry] {
        try requireRealDirectory(backupTags, mayBeMissing: true)
        return try fs.contentsOfDirectory(atPath: layout.backups.path).sorted().compactMap { name in
            guard name.hasPrefix("restore-") else { return nil }
            let folder = layout.backups.appending(path: name)
            guard let identity = try? FolderIdentity(folder) else { return BackupEntry(name: name, bytes: 0, tag: nil) }
            let tagFile = backupTags.appending(path: name)
            var tag: RestoreBackupTag?
            if UUID(uuidString: String(name.dropFirst(8))) != nil, !entryIsMissing(tagFile),
               (try? fileDigest(tagFile)) != nil, let saved = try? decode(RestoreBackupTag.self, from: tagFile),
               saved.identity == identity, sites.contains(where: { $0.id == saved.site && $0.accepts(saved.creationId) }) {
                tag = saved
            }
            return BackupEntry(name: name, bytes: try backupBytes(folder), tag: tag)
        }
    }

    public func setRetentionLimits(site id: String, shared: Int, backups: Int) throws {
        try RetentionSettings.validate(shared)
        try RetentionSettings.validate(backups)
        try locked(wait: false) {
            let settings = try settings()
            _ = try selectSites(readSites(settings), id: id)
            let paths = try RetentionSettings(settings, layout)
            try paths.checkSharedFiles()
            for (folder, count) in [(paths.shared, shared), (paths.local, backups)] {
                try directory(folder)
                try encode(count, to: folder.appending(path: "site-\(id).json"))
            }
        }
    }

    public func confirmSharedPruning(_ enabled: Bool) throws {
        try locked(wait: false) {
            let paths = try RetentionSettings(settings(), layout)
            if enabled {
                guard try paths.confirmation() == nil else { return }
                try directory(paths.shared)
                let record = PruningConfirmation(date: Date(), host: Host.current().localizedName ?? ProcessInfo.processInfo.hostName,
                    version: Self.version, build: Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? "SwiftPM")
                try encode(record, to: paths.confirmationFile)
            } else if unlink(paths.confirmationFile.path) != 0, errno != ENOENT {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    public func retentionOverview() throws -> RetentionOverview {
        try locked(wait: false) {
            let settings = try settings()
            let sites = try readSites(settings).filter { $0.database != nil }
            let paths = try RetentionSettings(settings, layout)
            let confirmation = try paths.confirmation()
            let backups = try inventory(sites)
            let unknown = backups.filter { $0.tag == nil }
            let usage = try sites.map { site in
                let store = GenerationStore(site: site, settings: settings, layout: layout)
                var usage = try retentionUsage(store, paths: paths, backups: backups)
                if let last = try? decode(CleanupReceipt.self, from: store.cleanupReceipt),
                   last.creationId == site.creationId {
                    usage.lastCleanup = last.message.display
                }
                return usage
            }
            return RetentionOverview(confirmation: confirmation, sites: usage, unidentified: unknown.map(\.name),
                                     unidentifiedBytes: unknown.reduce(0) { $0 + $1.bytes })
        }
    }

    private func retentionUsage(_ store: GenerationStore, paths: RetentionSettings, backups: [BackupEntry],
                                cache: ArchiveDigestCache? = nil) throws -> RetentionUsage {
        let site = store.site
        let limits = try paths.limits(site.id)
        var history = GenerationHistory()
        var archiveCount = 0
        var archiveBytes: UInt64 = 0
        let ownedBackups = backups.filter { $0.tag?.site == site.id }
        let ordinary = ownedBackups.filter { $0.tag?.protected == false }.sorted {
            ($0.tag!.date, $0.name) > ($1.tag!.date, $1.name)
        }
        var deferred: StoredMessage?
        var candidates: [Generation] = []
        do {
            try requireRealDirectory(store.settings.dumps, mayBeMissing: true)
            try requireRealDirectory(store.folder, mayBeMissing: true)
            if !entryIsMissing(store.folder) {
                for name in try fs.contentsOfDirectory(atPath: store.folder.path) where name.hasSuffix(".sql.gz") {
                    let info = try store.folder.appending(path: name).resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                    if info.isRegularFile == true, info.isSymbolicLink != true, try !store.isFinderMetadata(name) {
                        archiveCount += 1
                        archiveBytes += UInt64(info.fileSize ?? 0)
                    }
                }
            }
            history = try store.scan(cache: cache)
            let available = history.records.values.filter { !history.pruned.contains($0.id) }
            try store.requireCurrentRegistration()
            try store.checkOwnership {
                // Inspect this site's local evidence, even on Macs that host other schemas.
                // Never start MariaDB for a settings preview.
                if owned(readRecord("mariadb", layout)) != nil {
                    return try Database(settings: store.settings, layout: layout).contains(site)
                }
                if !entryIsMissing(layout.account), try decode(Accounts.self, from: layout.account).sites[site.id] != nil {
                    return true
                }
                guard let schema = site.database else { return false }
                let diskName = schema.replacingOccurrences(of: "-", with: "@002d")
                return !entryIsMissing(layout.data.appending(path: diskName)) || !entryIsMissing(layout.data.appending(path: schema))
            }
            try requireNoDeletion(site)
            let journals = try restoreFiles()
            guard journals.entries.isEmpty, journals.problems.isEmpty else { throw LocalWebError(StoredMessage("retention.restore-active")) }
            let state = try store.state()
            guard state.pending == nil else { throw LocalWebError(StoredMessage("stack.save-incomplete-retry-save")) }
            guard history.issues.isEmpty else { throw LocalWebError(history.issueMessages.joinedForDisplay) }
            guard !history.hasForeignGenerations else { throw CreationMismatch() }
            if let name = history.unexpectedFiles.sorted().first { throw LocalWebError(StoredMessage("retention.unexpected", name)) }
            guard history.heads.count <= 1 else { throw LocalWebError(StoredMessage("generations.generation-history-has-branched")) }
            if let current = state.generation, history.records[current] == nil {
                throw LocalWebError(StoredMessage("generations.local-generation-missing-from-shared-history"))
            }
            // Count graph distance from the head along both parent and supersedes edges.
            var frontier = Set(history.heads)
            var keep = Set<String>()
            var retainedArchives = 0
            var depth = 0
            while !frontier.isEmpty && (depth < limits.shared || retainedArchives < limits.shared) {
                depth += 1
                retainedArchives += frontier.subtracting(history.pruned).count
                keep.formUnion(frontier)
                frontier = Set(frontier.flatMap { history.records[$0]?.predecessors ?? [] }).subtracting(keep)
            }
            if let current = state.generation { keep.insert(current) } // also the explicit selectedHistory selection
            let eligible = available.filter { !keep.contains($0.id) }
            if !history.awaitingRemoval.isEmpty {
                // Only the Mac that journaled this marker may finish an interrupted unlink.
                guard let record = eligible.first(where: { history.awaitingRemoval.contains($0.id) && store.ownsPruningIntent($0) })
                else { throw LocalWebError(StoredMessage("retention.marker-in-transit")) }
                // If both origins crashed, each may finish its own verified transaction;
                // neither may start a fresh one while the peer's deletion is in flight.
                candidates = [record]
                if history.awaitingRemoval.count == 1 {
                    candidates += eligible.filter { $0.id != record.id }.sorted { $0.id < $1.id }
                }
            } else {
                candidates = eligible.sorted { ($0.createdAt, $0.id) < ($1.createdAt, $1.id) }
            }
        } catch { deferred = StoredMessage(error) }
        let excess = deferred == nil && history.awaitingRemoval.isEmpty ? Array(ordinary.dropFirst(limits.local)) : []
        return RetentionUsage(id: site.id, name: site.name, sharedLimit: limits.shared, backupLimit: limits.local,
            archives: archiveCount, archiveBytes: archiveBytes, pruned: history.pruned.count,
            candidates: candidates.map(\.id), reclaimableBytes: candidates.reduce(0) { $0 + $1.size },
            backups: ownedBackups.count, backupBytes: ownedBackups.reduce(0) { $0 + $1.bytes },
            protectedBackups: ownedBackups.filter { $0.tag?.protected == true }.map(\.name),
            backupCandidates: excess.reversed().map(\.name), reclaimableBackupBytes: excess.reduce(0) { $0 + $1.bytes }, fingerprint: history.fingerprint, deferredReason: deferred)
    }

    public func prune(site id: String, reviewed: RetentionUsage? = nil, sharedAllowed: Bool = true) throws {
        try locked(wait: false) {
            var removed = CleanupResult()
            try pruneLocked(site: id, reviewed: reviewed, sharedAllowed: sharedAllowed, removed: &removed)
        }
    }

    // Called after the save receipt is durable or the restore journal is retired, under the local lock.
    @discardableResult
    func automaticCleanup(_ store: GenerationStore, afterPublication: Bool) -> String {
        var removed = CleanupResult()
        var reason: StoredMessage?
        do {
            try pruneLocked(site: store.site.id, reviewed: nil, expected: store.site, sharedAllowed: afterPublication, removed: &removed)
        } catch { reason = StoredMessage(error) }
        let counts = StoredMessage("retention.removed", store.site.name, String(removed.shared), String(removed.local))
        var results = [counts]
        if removed.sharedDisabled { results.append(StoredMessage("retention.shared-off")) }
        if let reason { results.append(.localized("retention.postponed", [reason])) }
        let message = StoredMessage.joined(results, separator: " ")
        do {
            try encode(CleanupReceipt(creationId: store.site.creationId, message: message), to: store.cleanupReceipt)
            return message.display
        } catch {
            return message.display + " " + coreText("retention.record-failed", error.localizedDescription)
        }
    }

    private func pruneLocked(site id: String, reviewed: RetentionUsage?, expected: Site? = nil, sharedAllowed: Bool,
                             removed: inout CleanupResult) throws {
        let settings = try settings()
        let sites = try readSites(settings)
        let site = try selectSites(sites, id: id)[0]
        if let expected, expected != site { throw CreationMismatch() }
        guard site.database != nil else { throw LocalWebError(StoredMessage("generations.specify-site-that-uses-database")) }
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        let paths = try RetentionSettings(settings, layout)
        let backups = try inventory(sites)
        let cache = ArchiveDigestCache()
        func plan() throws -> RetentionUsage {
            let usage = try retentionUsage(store, paths: paths, backups: backups, cache: cache)
            if let reason = usage.deferredReason { throw LocalWebError(reason) }
            return usage
        }
        // flock coordinates processes sharing this actual directory. Replicated directories
        // converge independently via immutable markers and graph-distance protections.
        try requireRealDirectory(settings.dumps, mayBeMissing: true)
        try requireRealDirectory(store.folder, mayBeMissing: true)
        let fd = open(store.folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 || errno == ENOENT else { throw POSIXError(.EIO) }
        defer { if fd >= 0 { close(fd) } }
        if fd >= 0, flock(fd, expected == nil ? LOCK_EX : LOCK_EX | LOCK_NB) != 0 {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        let confirmed = try paths.confirmation()
        removed.sharedDisabled = sharedAllowed && confirmed == nil
        let initial = try plan()
        func recheck() throws -> RetentionUsage {
            let current = try plan()
            guard current.fingerprint == initial.fingerprint, current.backupLimit == initial.backupLimit,
                  current.sharedLimit == initial.sharedLimit else {
                throw LocalWebError(StoredMessage("retention.changed"))
            }
            return current
        }
        if let reviewed, reviewed.fingerprint != initial.fingerprint { throw LocalWebError(StoredMessage("retention.changed")) }
        guard reviewed == nil || reviewed?.id == id else { throw CreationMismatch() }
        var remaining = Set(initial.candidates).intersection(reviewed?.candidates ?? initial.candidates)
        let localCandidates = Set(initial.backupCandidates).intersection(reviewed?.backupCandidates ?? initial.backupCandidates)
        if sharedAllowed, let confirmed {
            // Bound this run to the reviewed inventory. Re-evaluate protections before each unlink.
            while !remaining.isEmpty {
                guard try paths.confirmation() == confirmed,
                      let id = try recheck().candidates.first, remaining.remove(id) != nil else { throw LocalWebError(StoredMessage("retention.changed")) }
                let record = try store.verified(id)
                try encode(record.pruningMarker, to: store.pruningIntent)
                try store.createMarker(record)
                guard try paths.confirmation() == confirmed, try recheck().candidates.contains(id),
                      store.ownsPruningIntent(record) else { throw LocalWebError(StoredMessage("retention.changed")) }
                // Unlink only from the directory we locked, after checking the exact
                // manifest and marker again. unlinkat cannot recursively remove a directory.
                var lockedFolder = stat(), currentFolder = stat(), marker = stat()
                guard fd >= 0, fstat(fd, &lockedFolder) == 0, lstat(store.folder.path, &currentFolder) == 0,
                      currentFolder.st_dev == lockedFolder.st_dev, currentFolder.st_ino == lockedFolder.st_ino,
                      try store.manifest(id, in: store.folder).matchesPublication(record),
                      fstatat(fd, record.pruningMarker, &marker, AT_SYMLINK_NOFOLLOW) == 0,
                      marker.st_mode & S_IFMT == S_IFREG, marker.st_size == 0 else {
                    throw LocalWebError(StoredMessage("retention.invalid-marker", id))
                }
                guard unlinkat(fd, "\(id).sql.gz", 0) == 0 || errno == ENOENT else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
                removed.shared += 1
                try removeIfPresent(store.pruningIntent)
            }
        }
        guard !localCandidates.isEmpty else { return }
        for name in initial.backupCandidates where localCandidates.contains(name) {
            guard try recheck().backupCandidates.contains(name) else { throw LocalWebError(StoredMessage("retention.changed")) }
            let folder = layout.backups.appending(path: name)
            let tagFile = backupTags.appending(path: name)
            _ = try fileDigest(tagFile)
            let tag = try decode(RestoreBackupTag.self, from: tagFile)
            guard tag.site == id, site.accepts(tag.creationId), !tag.protected,
                  let planned = backups.first(where: { $0.name == name })?.tag,
                  tag.date == planned.date, tag.identity == planned.identity,
                  try FolderIdentity(folder) == tag.identity else { throw CreationMismatch() }
            try removeIfPresent(folder)
            removed.local += 1
            try removeIfPresent(backupTags.appending(path: name))
        }
    }
}

private struct CleanupReceipt: Codable {
    let creationId: UUID?
    let message: StoredMessage
}

extension GenerationStore {
    fileprivate var cleanupReceipt: URL { layout.state.appending(path: ".retention-\(site.id).json") }

    var pruningIntent: URL { layout.state.appending(path: ".prune-\(site.id)") }

    func ownsPruningIntent(_ record: Generation) -> Bool {
        !entryIsMissing(pruningIntent) && (try? decode(String.self, from: pruningIntent)) == record.pruningMarker
    }

    func createMarker(_ record: Generation) throws {
        let url = folder.appending(path: record.pruningMarker)
        // The complete record is the filename. Exclusive creation has no partial payload.
        let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if fd >= 0 { close(fd); return }
        guard errno == EEXIST, try fileDigest(url).size == 0 else {
            throw LocalWebError(StoredMessage("retention.invalid-marker", record.id))
        }
    }
}
