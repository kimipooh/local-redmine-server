import Darwin
import Foundation

struct BackupFileStamp: Codable, Equatable {
    let inode: UInt64
    let size: Int64
    let changedSeconds: Int
    let changedNanoseconds: Int

    init(_ file: URL) throws {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw backupError("invalid") }
        inode = info.st_ino
        size = info.st_size
        changedSeconds = info.st_ctimespec.tv_sec
        changedNanoseconds = info.st_ctimespec.tv_nsec
    }
}

public struct SiteBackupRecord: Codable {
    public let generation: UUID
    public let site: String
    public let creationId: UUID?
    public let createdAt: String
    public let purpose: String
    public let manifestSHA256: String
    public var verification: String
    public var pinned: Bool
    var checkedFile: BackupFileStamp? = nil
}

struct BackupVault {
    let folder: URL
    let marker: UUID
    let shared: Bool

    static func overlaps(_ a: URL, _ b: URL) -> Bool {
        mampFoldersOverlap(canonical(a), canonical(b))
    }

    init(stack: LocalStack, settings: Settings, location: URL?, allowShared: Bool) throws {
        let root = stack.layout
        let url = (location ?? root.backups.appending(path: "full")).standardizedFileURL
        let actual = canonical(url)
        let protected = [settings.htdocs, settings.dumps, settings.sites, settings.sharedRoot.appending(path: "config"),
                         root.data, root.config, root.run, root.logs, root.state, root.staging,
                         root.root.appending(path: "redmine")]
        let inShared = Self.overlaps(actual, settings.sharedRoot)
        guard url.path == actual.path, actual.path != "/", actual != settings.sharedRoot,
              !Self.overlaps(actual, root.root) || actual.deletingLastPathComponent().path == root.backups.path,
              !inShared || allowShared && inside(actual, settings.sharedRoot),
              !protected.contains(where: { Self.overlaps(actual, $0) }) else { throw backupError("vault", url.path) }
        if !allowShared { try checkLocalEnvironmentPath(actual) }
        if entryIsMissing(actual) {
            guard mkdir(actual.path, 0o700) == 0 else { throw backupError("vault", url.path) }
        }
        try requireRedminePrivate(actual, mode: 0o700, type: S_IFDIR)
        let identity = actual.appending(path: ".localweb-vault")
        if entryIsMissing(identity) {
            guard try fs.contentsOfDirectory(atPath: actual.path).isEmpty else { throw backupError("vault", url.path) }
            let handle = try SiteBackupArchive.output(identity)
            defer { try? handle.close() }
            try handle.write(contentsOf: backupJSON(UUID()))
        }
        try requireRedminePrivate(identity, mode: 0o600, type: S_IFREG)
        marker = try decode(UUID.self, from: identity)
        folder = actual
        shared = inShared || (try? checkLocalEnvironmentPath(actual)) == nil
    }

    func generation(_ id: UUID) -> URL { folder.appending(path: id.uuidString) }
    func archive(_ id: UUID) -> URL { generation(id).appending(path: "generation.lws") }
    func receipt(_ id: UUID) -> URL { generation(id).appending(path: "receipt.json") }

    struct Reservation: Codable, Equatable {
        let vault: UUID
        let directory: FolderIdentity
    }

    func cleanReservations() throws {
        for name in try fs.contentsOfDirectory(atPath: folder.path) where name.hasPrefix(".capture-") {
            guard UUID(uuidString: String(name.dropFirst(9))) != nil else { continue }
            let work = folder.appending(path: name)
            let file = work.appending(path: ".reservation")
            guard let identity = try? FolderIdentity(work), (try? requireRedminePrivate(file, mode: 0o600, type: S_IFREG)) != nil,
                  (try? decode(Reservation.self, from: file)) == Reservation(vault: marker, directory: identity) else { continue }
            try fs.removeItem(at: work)
        }
    }

    func publish(_ manifest: SiteBackupManifest, source: URL, sql: URL?, checkingIn candidate: URL? = nil) throws -> SiteBackupRecord {
        let id = manifest.generation
        let work = folder.appending(path: ".capture-" + id.uuidString)
        guard mkdir(work.path, 0o700) == 0 else { throw backupError("vault", work.path) }
        defer { try? removeIfPresent(work) }
        let reservation = Reservation(vault: marker, directory: try FolderIdentity(work))
        try writeRedminePrivate(backupJSON(reservation), to: work.appending(path: ".reservation"))
        let payload = work.appending(path: "generation.lws")
        try SiteBackupArchive.write(manifest, source: source, sql: sql, to: payload)
        let (copy, digest) = try SiteBackupArchive.read(payload, into: candidate)
        let links = Set(manifest.members.filter { $0.kind == .symbolicLink }.map(\.path))
        guard copy.generation == id, try SiteBackupArchive.recordedKinds(SiteBackupArchive.inventory(source), links: links) == manifest.members.filter({ $0.path != "database.sql" })
        else { throw backupError("changed", manifest.siteID) }
        let record = SiteBackupRecord(generation: id, site: manifest.siteID, creationId: manifest.creationId,
                                      createdAt: manifest.createdAt, purpose: manifest.purpose, manifestSHA256: digest,
                                      verification: "verified", pinned: false, checkedFile: try BackupFileStamp(payload))
        try writeRedminePrivate(backupJSON(record), to: work.appending(path: "receipt.json"))
        guard renamex_np(work.path, generation(id).path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("destination", id.uuidString) }
        return record
    }

    func record(_ id: UUID) throws -> SiteBackupRecord {
        try requireRedminePrivate(generation(id), mode: 0o700, type: S_IFDIR)
        try requireRedminePrivate(receipt(id), mode: 0o600, type: S_IFREG)
        let row = try decode(SiteBackupRecord.self, from: receipt(id))
        guard row.generation == id else { throw backupError("invalid") }
        return row
    }

    func list() throws -> [SiteBackupRecord] {
        try fs.contentsOfDirectory(atPath: folder.path).compactMap { name in
            guard let id = UUID(uuidString: name), id.uuidString == name else { return nil }
            guard var row = try? record(id) else {
                return SiteBackupRecord(generation: id, site: "", creationId: nil, createdAt: "", purpose: "",
                                        manifestSHA256: "", verification: "suspect", pinned: true)
            }
            if row.verification == "verified" {
                if let stamp = try? BackupFileStamp(archive(id)) {
                    if stamp != row.checkedFile { row.verification = "unverified" }
                } else { row.verification = "suspect" }
            }
            return row
        }.sorted { ($0.createdAt, $0.generation.uuidString) > ($1.createdAt, $1.generation.uuidString) }
    }

    func isRedmine(_ row: SiteBackupRecord) throws -> Bool {
        let (manifest, hash) = try SiteBackupArchive.readManifest(archive(row.generation))
        guard manifest.generation == row.generation, manifest.siteID == row.site,
              manifest.creationId == row.creationId, hash == row.manifestSHA256 else { throw backupError("invalid") }
        return manifest.kind == .redmine
    }

    func read(_ id: UUID, into work: URL? = nil, inspectRedmine: RedmineBackupInspection? = nil) throws -> SiteBackupManifest {
        var row = try record(id)
        do {
            let expected: Set<String> = [".reservation", "receipt.json", "generation.lws"]
            guard Set(try fs.contentsOfDirectory(atPath: generation(id).path)) == expected else { throw backupError("invalid") }
            let (manifest, hash) = try SiteBackupArchive.read(archive(id), into: work, inspectRedmine: inspectRedmine)
            guard manifest.generation == id, manifest.siteID == row.site, manifest.creationId == row.creationId,
                  hash == row.manifestSHA256 else { throw backupError("invalid") }
            let stamp = try BackupFileStamp(archive(id))
            if row.verification != "verified" || stamp != row.checkedFile {
                row.checkedFile = stamp
                row.verification = "verified"
                try writeRedminePrivate(backupJSON(row), to: receipt(id))
            }
            return manifest
        } catch {
            row.verification = "suspect"
            try writeRedminePrivate(backupJSON(row), to: receipt(id))
            throw error
        }
    }

    func frozen(_ row: SiteBackupRecord) -> URL {
        folder.appending(path: ".freeze-" + SiteBackupArchive.digest(Data((row.site + ":" + (row.creationId?.uuidString ?? "")).utf8)))
    }

    func change(_ id: UUID, action: String) throws -> SiteBackupRecord {
        var row = try record(id)
        switch action {
        case "pin", "unpin":
            row.pinned = action == "pin"
            try writeRedminePrivate(backupJSON(row), to: receipt(id))
        case "freeze": try writeRedminePrivate(backupJSON(id), to: frozen(row))
        case "unfreeze": try removeIfPresent(frozen(row))
        case "delete":
            guard !row.pinned, entryIsMissing(frozen(row)) else { throw backupError("protected", row.site) }
            _ = try read(id)
            let retired = folder.appending(path: ".capture-" + id.uuidString)
            guard renamex_np(generation(id).path, retired.path, UInt32(RENAME_EXCL)) == 0 else { throw backupError("invalid") }
            try cleanReservations()
        default: throw backupError("invalid")
        }
        return row
    }
}
