import Darwin
import Foundation

struct RedminePruneMarker: Codable {
    let generation: UUID
    let prunedAt: Date
    let mac: String
    let reason: String
    let archive: RedminePayload
}

public struct RedminePruningReport: Codable, Sendable {
    public let date: Date
    public let limit: Int
    public internal(set) var remaining: Int?
    public internal(set) var removed: [UUID] = []
    public internal(set) var kept: [UUID: [String]] = [:]
    public internal(set) var issues: [String] = []
    public internal(set) var interrupted: [UUID: String] = [:]

    public var overLimit: Bool { remaining.map { $0 > limit } ?? false }
}

extension RedmineGenerationStore {
    enum PruningStep { case marked, renamed, removed }

    func pruneMarker(_ id: UUID, in folder: URL? = nil) -> URL {
        (folder ?? shared).appending(path: "\(id).pruned.json")
    }
    func pruningArchive(_ id: UUID, in folder: URL? = nil) -> URL {
        (folder ?? shared).appending(path: "\(id).redmine.tar.gz.pruning")
    }

    func requireUnprunedSharedArchive(_ id: UUID, in folder: URL? = nil) throws {
        guard entryIsMissing(pruneMarker(id, in: folder)) else {
            throw LocalWebError(StoredMessage("redmine.archive-pruned", id.uuidString))
        }
    }

    func readPruneMarker(_ record: RedmineGenerationReceipt, in folder: URL? = nil) throws -> RedminePruneMarker? {
        let file = pruneMarker(record.generation.id, in: folder)
        if entryIsMissing(file) { return nil }
        let marker = try redmineBackupJSON(RedminePruneMarker.self, from: file)
        try validate(marker, for: record)
        return marker
    }

    func validate(_ marker: RedminePruneMarker, for record: RedmineGenerationReceipt) throws {
        guard marker.generation == record.generation.id, marker.archive == record.archive,
              marker.prunedAt.timeIntervalSinceReferenceDate.isFinite,
              !marker.mac.isEmpty, marker.mac.utf8.count <= 255, marker.reason == "retention" else {
            throw CreationMismatch()
        }
    }

    func pruneShared(keeping limit: Int, confirmed: UUID, restored: UUID?, sharedIdentity: FolderIdentity,
                     cancelled: @escaping () -> Bool = { false },
                     checkpoint: (PruningStep, UUID) throws -> Void = { _, _ in }) throws -> RedminePruningReport {
        try requireRegistration(sharedIdentity: sharedIdentity)
        try checkSharedDirectories(create: false)
        let identity = try FolderIdentity(shared)
        let fd = open(shared.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        // Publication uses the same directory lock. Retention requires a lock
        // even on filesystems where publication can use exclusive renames alone.
        while flock(fd, LOCK_EX) != 0 {
            guard errno == EINTR else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        func recheck() throws {
            guard !cancelled(), try FolderIdentity(shared) == identity else { throw CreationMismatch() }
            try requireRegistration(sharedIdentity: sharedIdentity)
            try checkSharedDirectories(create: false)
        }
        try recheck()
        var receipts: [UUID: RedmineGenerationReceipt] = [:]
        let history = try sharedHistory { receipts[$0.generation.id] = $0 }
        guard history.generations.contains(where: { $0.id == confirmed }) else { throw CreationMismatch() }
        let pendingIDs = Set(try localRecords(in: pending, pending: true).map(\.generation.id))
        var report = RedminePruningReport(date: Date(), limit: limit, issues: history.issues)

        let known = Set((history.generations + history.prunedGenerations + history.pruningGenerations)
            .filter { !history.legacyGenerationIDs.contains($0.id) }.flatMap { generation in
            let id = generation.id
            return [metadata(shared, id).lastPathComponent, archive(shared, id).lastPathComponent]
                + (entryIsMissing(pruneMarker(id)) ? [] : [pruneMarker(id).lastPathComponent, pruningArchive(id).lastPathComponent])
        })
        for name in try fs.contentsOfDirectory(atPath: shared.path).sorted()
            where name != ".DS_Store" && !name.hasSuffix(".upload") && !name.hasSuffix(".upload.manifest") && !known.contains(name) {
            report.issues.append(coreText("redmine.retention-unclassified", name))
        }

        func protected(_ id: UUID) -> [String] {
            var reasons: [String] = []
            if history.lineageHeads.contains(id) { reasons.append(coreText("redmine.retention-head")) }
            if id == restored { reasons.append(coreText("redmine.retention-restored")) }
            if pendingIDs.contains(id) { reasons.append(coreText("redmine.retention-pending")) }
            return reasons
        }

        for generation in history.pruningGenerations where !history.legacyGenerationIDs.contains(generation.id) {
            let id = generation.id
            guard !entryIsMissing(archive(shared, id)) || !entryIsMissing(pruningArchive(id)) else { continue }
            do {
                try recheck()
                // A pruned leaf can appear while another Mac is syncing the
                // next receipt. The marker still records the previous decision.
                guard id != restored, !pendingIDs.contains(id) else {
                    throw LocalWebError(StoredMessage("redmine.retention-protected"))
                }
                try finishPrune(try read(shared, id), directoryFD: fd, checkpoint: checkpoint)
                report.removed.append(id)
            } catch {
                report.interrupted[id] = error.localizedDescription
            }
        }

        let verified = history.generations.compactMap { receipts[$0.id] }
        var remaining = verified.count
        let latest = verified.last?.generation.id
        let canPrune = !history.incompleteAncestry
        for receipt in verified {
            let id = receipt.generation.id
            var reasons = protected(id)
            if id == latest || id == confirmed { reasons.append(coreText("redmine.retention-latest")) }
            if !canPrune && reasons.isEmpty {
                reasons.append(coreText("redmine.retention-ancestry"))
            }
            if reasons.isEmpty && remaining <= limit { reasons.append(coreText("redmine.retention-within-limit")) }
            if !reasons.isEmpty {
                report.kept[id] = reasons
                continue
            }
            do {
                try recheck()
                guard try read(shared, id) == receipt else { throw CreationMismatch() }
                try receipt.archive.verify(archive(shared, id))
                let mac = Host.current().localizedName.flatMap { $0.isEmpty || $0.utf8.count > 255 ? nil : $0 } ?? "Mac"
                let marker = RedminePruneMarker(generation: id, prunedAt: Date(), mac: mac,
                                                reason: "retention", archive: receipt.archive)
                let data = try JSONEncoder().encode(marker)
                // The first writer wins, including when a sync client placed
                // a marker here after our directory scan.
                let temporary = shared.appending(path: ".\(id)-\(UUID()).prune-marker")
                defer { try? removeIfPresent(temporary) }
                try data.write(to: temporary, options: .withoutOverwriting)
                guard renameatx_np(fd, temporary.lastPathComponent, fd, pruneMarker(id).lastPathComponent,
                                   UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
                remaining -= 1
                try checkpoint(.marked, id)
                try finishPrune(receipt, directoryFD: fd, checkpoint: checkpoint)
                report.removed.append(id)
            } catch {
                report.interrupted[id] = error.localizedDescription
                // Do not move on to another archive after a failed mutation.
                break
            }
        }
        for receipt in verified where report.kept[receipt.generation.id] == nil &&
            !report.removed.contains(receipt.generation.id) && report.interrupted[receipt.generation.id] == nil {
            report.kept[receipt.generation.id] = [coreText("redmine.retention-interrupted")]
        }
        report.remaining = remaining
        return report
    }

    private func finishPrune(_ receipt: RedmineGenerationReceipt, directoryFD: Int32,
                             checkpoint: (PruningStep, UUID) throws -> Void) throws {
        let id = receipt.generation.id
        guard try readPruneMarker(receipt) != nil else { throw CreationMismatch() }
        let original = archive(shared, id)
        let temporary = pruningArchive(id)
        if !entryIsMissing(original) {
            try receipt.archive.verify(original)
            guard renameatx_np(directoryFD, original.lastPathComponent, directoryFD, temporary.lastPathComponent,
                               UInt32(RENAME_EXCL)) == 0 else { throw CreationMismatch() }
            try checkpoint(.renamed, id)
        }
        if !entryIsMissing(temporary) {
            try receipt.archive.verify(temporary)
            guard unlinkat(directoryFD, temporary.lastPathComponent, 0) == 0 else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            try checkpoint(.removed, id)
        }
    }
}
