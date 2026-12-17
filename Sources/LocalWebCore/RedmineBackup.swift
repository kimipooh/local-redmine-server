import CLocalWeb
import Darwin
import Foundation
import OSLog

struct RedmineAutomaticSaveSkipped: Error {
    var reason: RedmineQuitSaveState = .skippedStopped
}

public struct RedmineTemporaryData: Codable, Sendable {
    public let path: String
    public let logicalBytes: UInt64?
    public let reason: String
    public let message: String
    public let nextAction: String

    // Retained only in the dashboard's previous status, never in status JSON.
    fileprivate var measurement: (folder: FolderIdentity, expires: ContinuousClock.Instant)?
    private enum CodingKeys: String, CodingKey { case path, logicalBytes, reason, message, nextAction }
}

// Root-locked operations own a directory lease as well. An integrity check
// releases the root while reading the archive, but keeps this lease throughout.
final class RedmineWork {
    enum Kind: String, Codable {
        case restore, verify, save
        var prefix: String { self == .save ? ".work-save-" : ".redmine-\(rawValue)-" }
    }

    private struct Owner: Codable, Equatable {
        let format: Int
        let kind: Kind
        let id: UUID
        let siteID: String
        let creationID: UUID
        let home, parent, folder: FolderIdentity
        let generationID: UUID
        let createdAt: Date
        var candidate: FolderIdentity?
        var retiring: Bool?
        var retiringData: FolderIdentity?
    }

    private struct OtherSite: Error {
        let siteID: String
        let creationID: UUID
        var busy = false
    }

    enum Issue: String, Error, Codable {
        case busy, unmarked, invalid, mismatch, otherSite, permissions, candidate, recovery, full, ready, failed

        var message: String { coreText("temporary." + rawValue) }
        var action: String {
            switch self {
            case .unmarked: coreText("temporary.review")
            case .full: coreText("temporary.fullAction")
            case .recovery, .ready: coreText("temporary.recover")
            default: coreText("temporary.retry")
            }
        }
    }

    #if DEBUG
    @TaskLocal static var checkpoint: (@Sendable (String, URL) -> Void)?
    @TaskLocal static var legacyRoot: URL?
    #endif

    private static let suffix = ".removing"
    private static let directoryFlags = O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW
    private let parentFD, fd: Int32
    private let context: RedmineContext
    private let kind: Kind
    private let id: UUID
    private let original: URL
    private(set) var url: URL
    private var marker = ".owner.json"
    private var expected: Owner?
    private let createdHere: Bool
    private var name: String { url.lastPathComponent }
    private var parent: URL { original.deletingLastPathComponent() }

    private static func openDirectory(_ url: URL) throws -> Int32 {
        let path = url.path
        let physical = path.hasPrefix("/tmp/") || path.hasPrefix("/var/") ? "/private" + path : path
        let fd = open(physical, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw Issue.permissions }
        return fd
    }

    private static func identity(_ directory: URL, _ fd: Int32) throws -> FolderIdentity {
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFDIR | 0o700 else {
            throw Issue.permissions
        }
        let identity = try FolderIdentity(directory)
        guard identity.device == info.st_dev, identity.inode == info.st_ino,
              identity.birthSeconds == info.st_birthtimespec.tv_sec,
              identity.birthNanoseconds == info.st_birthtimespec.tv_nsec else { throw Issue.mismatch }
        return identity
    }

    private init(_ context: RedmineContext, kind: Kind, id: UUID, quarantined: Bool, create: Bool) throws {
        self.context = context
        self.kind = kind
        self.id = id
        createdHere = create
        let parent = kind == .save ? context.files.root : Layout(root: context.home).staging
        original = parent.appending(path: kind.prefix + id.uuidString)
        let name = original.lastPathComponent + (quarantined ? Self.suffix : "")
        url = parent.appending(path: name)
        let p = try Self.openDirectory(parent)
        var child: Int32 = -1
        do {
            _ = try Self.identity(parent, p)
            if create, mkdirat(p, name, 0o700) != 0 { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            child = openat(p, name, Self.directoryFlags)
            guard child >= 0 else { throw Issue.permissions }
            _ = try Self.identity(url, child)
        } catch {
            if child >= 0 { close(child) }
            close(p)
            throw error
        }
        parentFD = p
        fd = child
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            // A locked folder may belong to another registered site. Read only
            // its marker for attribution, never inspect its candidate or tree.
            if !create {
                do { _ = try owner() }
                catch var other as OtherSite { other.busy = true; throw other }
                catch { /* An incomplete marker is normal while the lease is held. */ }
            }
            throw Issue.busy
        }
    }

    deinit { close(fd); close(parentFD) }

    static func create(_ context: RedmineContext, kind: Kind, generation: UUID, id: UUID = UUID()) throws -> RedmineWork {
        let work = try RedmineWork(context, kind: kind, id: id, quarantined: false, create: true)
        #if DEBUG
        checkpoint?("beforeOwner", work.url)
        #endif
        let owner = try Owner(format: 1, kind: kind, id: id, siteID: context.site.id, creationID: context.creationId,
                              home: FolderIdentity(context.home), parent: identity(work.parent, work.parentFD),
                              folder: identity(work.url, work.fd), generationID: generation, createdAt: Date())
        try work.write(owner)
        #if DEBUG
        checkpoint?("owned", work.url)
        #endif
        return work
    }

    private func write(_ record: Owner) throws {
        guard try Self.identity(url, fd) == record.folder else { throw Issue.mismatch }
        try writeRedminePrivate(JSONEncoder().encode(record), to: url.appending(path: marker))
        expected = record
        _ = try owner()
    }

    func recordCandidate(_ identity: FolderIdentity) throws {
        var record = try owner()
        record.candidate = identity
        try write(record)
    }

    private func owner() throws -> Owner {
        let home = try FolderIdentity(context.home)
        let parentID = try Self.identity(parent, parentFD)
        let folder = try Self.identity(url, fd)
        var info = stat()
        if kind == .save, fstatat(fd, marker, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT {
            marker = ".save.json"
        }
        let file = openat(fd, marker, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard file >= 0 else { throw errno == ENOENT ? Issue.unmarked : Issue.permissions }
        let handle = FileHandle(fileDescriptor: file, closeOnDealloc: true)
        defer { try? handle.close() }
        guard fstat(file, &info) == 0, info.st_uid == geteuid(), info.st_mode == S_IFREG | 0o600,
              info.st_nlink == 1 else { throw Issue.permissions }
        guard (1...4096).contains(info.st_size), let data = try handle.read(upToCount: 4096),
              data.count == info.st_size else { throw Issue.invalid }
        let record: Owner
        if marker == ".save.json" {
            // Only the exact previous save schema, inside its verified installation.
            struct Legacy: Decodable { let id, creationID: UUID; let folder: FolderIdentity }
            guard let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(fields.keys) == ["id", "creationID", "folder"],
                  let old = try? JSONDecoder().decode(Legacy.self, from: data) else { throw Issue.invalid }
            try RedmineContext.readLocalJournal(context.files).verifyLocalWorkspace(context)
            record = Owner(format: 1, kind: .save, id: old.id, siteID: context.site.id, creationID: old.creationID,
                           home: home, parent: parentID, folder: old.folder, generationID: id, createdAt: .distantPast)
        } else {
            guard let decoded = try? JSONDecoder().decode(Owner.self, from: data), decoded.format == 1 else { throw Issue.invalid }
            record = decoded
        }
        guard record.retiring == nil || (record.retiring == true && record.candidate != nil && url != original),
              record.candidate == nil || kind == .restore,
              record.id == id, record.kind == kind, record.home.volumeUUID != nil, record.home == home,
              record.parent.volumeUUID != nil, record.parent == parentID,
              record.folder.volumeUUID != nil, record.folder == folder,
              expected == nil || record == expected else { throw Issue.mismatch }
        guard record.siteID == context.site.id, record.creationID == context.creationId else {
            guard matches(record.siteID, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw Issue.invalid }
            throw OtherSite(siteID: record.siteID, creationID: record.creationID)
        }
        return record
    }

    // Always walk through directory descriptors. Preflight the entire tree
    // before moving it, then repeat the checks while removing each entry.
    private struct Pin {
        let handle: FileHandle
        let identity: FolderIdentity

        init(_ url: URL) throws {
            let fd = try openDirectory(url)
            handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            identity = try RedmineWork.identity(url, fd)
        }

        func verify(_ url: URL) throws {
            guard try RedmineWork.identity(url, handle.fileDescriptor) == identity else { throw Issue.mismatch }
        }

        func matches(_ info: stat) -> Bool {
            var checked = stat()
            return fstat(handle.fileDescriptor, &checked) == 0 &&
                checked.st_dev == info.st_dev && checked.st_ino == info.st_ino
        }
    }

    private var candidatePin: Pin?
    private var dataPin: Pin?

    private struct Level {
        let name: String
        let pin: Pin?
    }

    private func walkWork(_ record: Owner, deleting: Bool = false, checkFile: ((ino_t) throws -> Void)? = nil) throws {
        let levels = [Level(name: "candidate", pin: candidatePin), Level(name: "mariadb", pin: dataPin)]
        let recorded = [record.candidate, record.retiringData].compactMap { $0?.inode }
        _ = try Self.walk(fd, deleting: deleting, keeping: marker, protected: levels[...], recorded: recorded,
                          checkFile: checkFile)
    }

    // proc_listpidspath takes a path. Resolve the open parent, and bind that path
    // to the descriptor-relative entry before and after the open-file check.
    private static func checkUnused(_ fd: Int32, name: String, info: stat) throws {
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(fd, F_GETPATH, &path) == 0 else { throw Issue.permissions }
        let file = URL(fileURLWithPath: String(decoding: path.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self))
            .appending(path: name)
        var item = stat()
        func matches() -> Bool {
            lstat(file.path, &item) == 0 && item.st_dev == info.st_dev && item.st_ino == info.st_ino
        }
        guard matches(), LocalStack.databaseFileIsUnused(file), matches() else { throw Issue.candidate }
    }

    private static func walk(_ fd: Int32, deleting: Bool = false, keeping: String? = nil,
                             protected: ArraySlice<Level> = [], recorded: [ino_t] = [],
                             database: Bool = false, checkFile: ((ino_t) throws -> Void)? = nil) throws -> UInt64 {
        // Check before visiting siblings too. The entry may have disappeared
        // since preflight or been renamed elsewhere within the same tree.
        if let level = protected.first {
            let (name, expected) = (level.name, level.pin)
            var entry = stat()
            if fstatat(fd, name, &entry, AT_SYMLINK_NOFOLLOW) == 0 {
                guard expected?.matches(entry) == true else { throw Issue.mismatch }
            } else if errno != ENOENT || expected != nil { throw Issue.mismatch }
        }
        let copy = openat(fd, ".", directoryFlags)
        guard copy >= 0 else { throw Issue.permissions }
        guard let stream = fdopendir(copy) else { close(copy); throw Issue.failed }
        defer { closedir(stream) }
        var base = stat()
        guard fstat(fd, &base) == 0, base.st_uid == geteuid() else { throw Issue.permissions }
        var total: UInt64 = 0
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                guard errno == 0 else { throw Issue.failed }
                return total
            }
            let length = Int(entry.pointee.d_namlen)
            guard let name = withUnsafeBytes(of: entry.pointee.d_name, { String(bytes: $0.prefix(length), encoding: .utf8) })
            else { throw Issue.invalid }
            if name == "." || name == ".." || name == keeping { continue }
            var info = stat()
            guard fstatat(fd, name, &info, AT_SYMLINK_NOFOLLOW) == 0, info.st_uid == geteuid(),
                  info.st_dev == base.st_dev else { throw Issue.permissions }
            let type = info.st_mode & S_IFMT
            let directory = type == S_IFDIR
            let guarded = protected.first?.name == name
            // The walk stays on one device. On retry either recorded directory
            // may have moved anywhere in this tree, even below an unrelated sibling.
            if guarded {
                guard directory else { throw Issue.mismatch }
            } else if recorded.contains(info.st_ino) { throw Issue.mismatch }
            if directory {
                let child = openat(fd, name, directoryFlags)
                guard child >= 0 else { throw Issue.permissions }
                defer { close(child) }
                var pinned = stat()
                guard fstat(child, &pinned) == 0, pinned.st_dev == info.st_dev, pinned.st_ino == info.st_ino else {
                    throw Issue.mismatch
                }
                if guarded, protected.first?.pin?.matches(pinned) != true { throw Issue.mismatch }
                total += try walk(child, deleting: deleting, protected: guarded ? protected.dropFirst() : [],
                                  recorded: recorded, database: database || (guarded && name == "mariadb"),
                                  checkFile: checkFile)
            } else if type == S_IFREG {
                total += UInt64(info.st_size)
            } else if type != S_IFLNK && type != S_IFSOCK {
                throw Issue.permissions
            }
            if database && !directory {
                guard type == S_IFREG else { throw Issue.candidate }
                try checkFile?(info.st_ino)
            }
            if deleting {
                // A program running as the same user can still change this private
                // folder between the final check and unlinkat. There is no unlink by fd.
                func verifyEntry() throws {
                    var current = stat()
                    guard fstatat(fd, name, &current, AT_SYMLINK_NOFOLLOW) == 0, current.st_dev == info.st_dev,
                          current.st_ino == info.st_ino, current.st_mode == info.st_mode else { throw Issue.mismatch }
                }
                try verifyEntry()
                if database && !directory {
                    // A checked inode may have been opened since the batch scan.
                    if unlinkat(fd, name, AT_NODELETEBUSY) == 0 { continue }
                    guard errno == EINVAL || errno == ENOTSUP else { throw Issue.candidate }
                    // Older kernels may not support AT_NODELETEBUSY.
                    try checkUnused(fd, name: name, info: info)
                    try verifyEntry()
                }
                guard unlinkat(fd, name, directory ? AT_REMOVEDIR : 0) == 0 else { throw Issue.failed }
            }
        }
    }

    // An interrupted first placement may still have a live private database.
    // Never signal it here. Keep the supervisor lock until the tree is gone.
    private var supervisor: FileHandle?

    private func checkCandidate(_ record: Owner, deleting: Bool) throws {
        candidatePin = nil
        dataPin = nil
        let root = url.appending(path: "candidate")
        let retiring = record.retiring == true && url != original
        if entryIsMissing(root) {
            // A published candidate must be the site itself, not a directory
            // moved to another name inside the temporary tree.
            if let placed = record.candidate, !retiring {
                guard placed.volumeUUID != nil, (try? FolderIdentity(context.files.root)) == placed else { throw Issue.mismatch }
            }
            return
        }
        guard kind == .restore, let identity = record.candidate, identity.volumeUUID != nil,
              (try? FolderIdentity(root)) == identity else { throw Issue.mismatch }
        let stack = LocalStack(home: context.home)
        do {
            let pinned = try Pin(root)
            guard pinned.identity == identity else { throw Issue.mismatch }
            let files = Layout(root: root)
            let database = try entryIsMissing(files.data) ? nil : Pin(files.data)
            var site = context.site
            if !entryIsMissing(files.state.appending(path: "install.json")) {
                let journal = try RedmineContext.readLocalJournal(files)
                site.redmine = journal.registration
                let candidate = try RedmineContext(settings: context.settings, site: site, home: context.home, workspace: root)
                try journal.verifyLocalWorkspace(candidate)
                if let data = journal.dataIdentity, !retiring || !entryIsMissing(files.data) {
                    guard database?.identity == data else { throw Issue.mismatch }
                }
            } else if !retiring && !entryIsMissing(files.data) { throw Issue.candidate }
            let candidate = try RedmineContext(settings: context.settings, site: site, home: context.home, workspace: root)
            if !entryIsMissing(files.run) {
                try requireRedminePrivate(files.run, mode: 0o700, type: S_IFDIR)
                if supervisor == nil, !entryIsMissing(candidate.supervisorLock) {
                    let lock = open(candidate.supervisorLock.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
                    guard lock >= 0 else { throw Issue.candidate }
                    supervisor = FileHandle(fileDescriptor: lock, closeOnDealloc: true)
                    guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { throw Issue.busy }
                }
                guard RedmineService.allCases.allSatisfy({ redmineChildIsStopped($0, context: candidate) }),
                      try stack.supervisorProcesses(candidate).isEmpty else { throw Issue.candidate }
            }
            // Short socket paths are derived from the original workspace name.
            let before = try RedmineContext(settings: context.settings, site: site, home: context.home,
                                             workspace: original.appending(path: "candidate"))
            if url != original {
                try Endpoint.unix(before.databaseSocket.path).checkUnused(removeStaleSocket: false)
                try stack.requireNoDatabaseLauncher(before.files, data: before.files.data, socket: before.databaseSocket)
            }
            if let database {
                try pinned.verify(root)
                try database.verify(files.data)
                if retiring {
                    guard let data = record.retiringData, data.volumeUUID != nil,
                          database.identity == data else { throw Issue.mismatch }
                }
                try stack.requireUnusedDatabaseFiles(files, socket: candidate.databaseSocket, retiring: retiring)
                #if DEBUG
                if deleting { Self.checkpoint?("checkedData", url) }
                #endif
            } else {
                try Endpoint.unix(candidate.databaseSocket.path).checkUnused(removeStaleSocket: false)
                try stack.requireNoDatabaseLauncher(files, data: files.data, socket: candidate.databaseSocket)
            }
            try pinned.verify(root)
            if let database { try database.verify(files.data) }
            else if !entryIsMissing(files.data) { throw Issue.mismatch }
            candidatePin = pinned
            dataPin = database
            if deleting { try before.removeShortSocketDirectory() }
        } catch let issue as Issue { throw issue }
        catch { throw Issue.candidate }
    }

    private func validate(deleting: Bool) throws -> Owner {
        let record = try owner()
        // A read-only inspection can run during recovery. Its own newly
        // created copy is independent of both the site and the transaction.
        if !createdHere || kind != .verify {
            guard entryIsMissing(context.restoreJournal),
                  (try? LocalStack(home: context.home).requireNoBackupRestore(context.site.id)) != nil else { throw Issue.recovery }
        }
        try checkCandidate(record, deleting: deleting)
        if !deleting && url != original { try walkWork(record) }
        return record
    }

    func remove() throws {
        var record = try validate(deleting: false)
        expected = record
        if url == original {
            _ = try Self.walk(fd)
            let isolated = name + Self.suffix
            #if DEBUG
            Self.checkpoint?("beforeRename", url)
            #endif
            _ = try owner()
            guard renameatx_np(parentFD, name, parentFD, isolated, UInt32(RENAME_EXCL)) == 0 else { throw Issue.failed }
            url = parent.appending(path: isolated)
            #if DEBUG
            Self.checkpoint?("quarantined", url)
            #endif
        }
        _ = try validate(deleting: true)
        if candidatePin != nil && record.retiring != true {
            // On retry, some verified DB files and the journal may already be gone.
            record.retiringData = dataPin?.identity
            record.retiring = true
            try write(record)
        }
        #if DEBUG
        if record.retiring == true { Self.checkpoint?("retiring", url) }
        #endif
        // Reject an open replacement anywhere in the DB before deleting its siblings.
        var files = Set<ino_t>()
        try walkWork(record) { files.insert($0) }
        if let dataPin {
            let inodes = files.sorted()
            guard lw_database_files_unused(dataPin.identity.device, inodes, inodes.count) != 0 else { throw Issue.candidate }
        }
        #if DEBUG
        if dataPin != nil { Self.checkpoint?("scannedData", url) }
        #endif
        try walkWork(record, deleting: true) { inode in
            guard files.contains(inode) else { throw Issue.mismatch }
        }
        #if DEBUG
        Self.checkpoint?("removing", url)
        #endif
        _ = try owner()
        guard try fs.contentsOfDirectory(atPath: url.path) == [marker] else { throw Issue.mismatch }
        guard unlinkat(fd, marker, 0) == 0, try Self.identity(url, fd) == record.folder,
              unlinkat(parentFD, name, AT_REMOVEDIR) == 0 else { throw Issue.failed }
    }

    func warning(_ error: Error) -> String {
        coreText("temporary.warning", url.path, ((error as? Issue) ?? .failed).message)
    }

    // Status observes only. The other callers hold the root lock. Never
    // recover arbitrary paths from a receipt or guess ownership by age.
    @discardableResult
    static func scan(_ context: RedmineContext, cleanup: Bool, run: RedmineRunRecorder? = nil,
                     previous: [RedmineTemporaryData]? = nil) -> [RedmineTemporaryData] {
        var items: [RedmineTemporaryData] = []
        lazy var sites = try? SiteRegistry(context.settings).sites
        func report(_ url: URL, _ reason: Issue, checkedFD: Int32? = nil, siteID: String? = nil) {
            var issue = reason
            var bytes: UInt64?
            var measurement: (folder: FolderIdentity, expires: ContinuousClock.Instant)?
            if !cleanup, issue != .busy, let directory = checkedFD ?? (try? openDirectory(url)) {
                defer { if checkedFD == nil { close(directory) } }
                let folder = try? identity(url, directory)
                if let old = previous?.first(where: { $0.path == url.path && $0.reason == issue.rawValue }),
                   let cached = old.measurement, cached.folder == folder, cached.expires > .now {
                    bytes = old.logicalBytes
                    measurement = cached
                } else {
                    do {
                        bytes = try walk(directory)
                        // Cover two 10-second dashboard refreshes without extending the deadline on a hit.
                        if let folder { measurement = (folder, .now + .seconds(25)) }
                    } catch {
                        if issue == .ready { issue = (error as? Issue) ?? .failed }
                    }
                }
            }
            items.append(.init(path: url.path, logicalBytes: bytes, reason: issue.rawValue,
                               message: (siteID.map { $0 + " — " } ?? "") + issue.message, nextAction: issue.action,
                               measurement: measurement))
        }
        let staging = Layout(root: context.home).staging
        for parent in [staging, context.files.root] where !entryIsMissing(parent) {
            do {
                let directory = try openDirectory(parent)
                defer { close(directory) }
                _ = try identity(parent, directory)
                let kinds: [Kind] = parent == staging ? [.restore, .verify] : [.save]
                for name in try fs.contentsOfDirectory(atPath: parent.path).sorted() {
                    let url = parent.appending(path: name)
                    if parent == staging, name.hasPrefix("full-redmine-") {
                        if !cleanup { report(url, .full) }
                        continue
                    }
                    guard let kind = kinds.first(where: { name.hasPrefix($0.prefix) }) else { continue }
                    let isolated = name.hasSuffix(suffix)
                    let token = name.dropFirst(kind.prefix.count).dropLast(isolated ? suffix.count : 0)
                    guard let id = UUID(uuidString: String(token)), token == id.uuidString else {
                        report(url, .invalid)
                        continue
                    }
                    var work: RedmineWork?
                    do {
                        if kind == .save && run == nil,
                           try databaseOperationIsActive(context.files.run.appending(path: ".save.lock")) { throw Issue.busy }
                        let current = try RedmineWork(context, kind: kind, id: id, quarantined: isolated, create: false)
                        work = current
                        if cleanup {
                            try current.remove()
                            RedmineOperationLog.cleanup(context, id: id, kind: kind, issue: nil)
                        } else {
                            _ = try current.validate(deleting: false)
                            report(url, .ready, checkedFD: current.fd)
                        }
                    } catch let other as OtherSite {
                        if sites?.contains(where: { $0.kind == .redmine && $0.id == other.siteID && $0.creationId == other.creationID }) == true {
                            continue
                        }
                        report(url, other.busy ? .busy : .otherSite, siteID: other.siteID)
                    } catch {
                        let issue = (error as? Issue) ?? .failed
                        report(work?.url ?? url, issue)
                        if cleanup, issue != .busy, issue != .mismatch || kind == .save {
                            RedmineOperationLog.cleanup(context, id: id, kind: kind, issue: issue)
                        }
                    }
                }
            } catch {
                report(parent, .permissions)
                run?.event(.staleCleanupFailed)
            }
        }
        if !cleanup {
            var tmp = URL(fileURLWithPath: "/private/tmp")
            #if DEBUG
            tmp = legacyRoot ?? tmp
            #endif
            for name in (try? fs.contentsOfDirectory(atPath: tmp.path)) ?? [] where name.hasPrefix("lrs-verify-") {
                let path = tmp.appending(path: name)
                var info = stat()
                guard lstat(path.path, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR else { continue }
                report(path, .unmarked)
            }
        }
        return items
    }
}

#if DEBUG
enum RedmineBackupProbe {
    @TaskLocal static var capture: (@Sendable (RedmineConfiguration, URL, URL, RedmineTermination) throws -> RedmineCapture)?
    @TaskLocal static var response: (@Sendable () -> Bool)?
}
#endif

// Constructed only inside withRedmineSaveLock, after the run directory
// has been revalidated under the root lock.
struct RedmineSaveLease {
    let run: FolderIdentity
    fileprivate init(_ run: FolderIdentity) { self.run = run }
}

extension LocalStack {
    func redmineRegistrationIfReadable(_ id: String, settings: Settings) throws -> Site? {
        guard let snapshot = try? Data(contentsOf: settings.sites),
              (try? JSONSerialization.jsonObject(with: snapshot, options: .fragmentsAllowed)) != nil else { return nil }
        // A readable snapshot with invalid registrations is an error, even
        // when a previously verified local installation is available.
        let validated = try checkedSites(JSONDecoder().decode([Site].self, from: snapshot), in: settings)
        guard let site = validated.first(where: { $0.id == id && $0.kind == .redmine }) else {
            throw LocalWebError(StoredMessage("redmine.site-not-found", id))
        }
        return site
    }

    func redmineLocalOrRegisteredContext(_ id: String) throws -> (context: RedmineContext, registered: Bool) {
        let settings = try readLocalSettings()
        try checkDataFolderIdentity(settings, siteID: id)
        let sharedIdentity = try? FolderIdentity(settings.sharedRoot)
        func verifySharedOwnership(_ journal: RedmineJournal) throws {
            guard journal.sharedRoot == settings.sharedRoot,
                  sharedIdentity == nil || journal.sharedIdentity == sharedIdentity else { throw CreationMismatch() }
        }
        if sharedIdentity != nil, let site = try redmineRegistrationIfReadable(id, settings: settings) {
            let context = try RedmineContext(settings: settings, site: site, home: layout.root)
            if !entryIsMissing(context.files.root) {
                let journal = try RedmineContext.readLocalJournal(context.files)
                if journal.distribution != site.redmine?.distribution, !entryIsMissing(context.restoreJournal) {
                    let transaction = try readRedmineRestore(context)
                    _ = try redmineRestoreShutdownContext(context, original: transaction.original,
                                                         incoming: transaction.incoming ?? transaction.previousRegistration)
                } else {
                    try journal.verifyLocalWorkspace(context)
                }
                try verifySharedOwnership(journal)
            }
            return (context, true)
        }
        guard let local = try redmineShutdownContext(id) else {
            throw LocalWebError(StoredMessage("redmine.no-backup-storage-or-installation"))
        }
        try verifySharedOwnership(RedmineContext.readLocalJournal(local.files))
        return (local, false)
    }

    public func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil,
                            cancellation: RedmineSaveCancellation? = nil,
                            reporter: RedmineRestoreReporter? = nil) throws -> RedmineSaveResult {
        try saveRedmine(id: id, handoffFrom: expectedCreationID, quitting: false, cancellation: cancellation, reporter: reporter)
    }

    // Lock-free observation for the dashboard. A stale marker alone is
    // insufficient: the live lease and both UUIDs must agree.
    package func redmineBackupPaused(id: String, creationID: UUID) -> Bool {
        guard let context = try? redmineShutdownContext(id), context.creationId == creationID,
              let request = try? redmineBackupRequest(context) else { return false }
        return (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request
    }

    package func redmineBackupFolder(id: String, creationID: UUID) throws -> URL {
        try locked {
            let context = try redmineContext(id)
            guard context.creationId == creationID else { throw CreationMismatch() }
            let journal = try requireInstalledRedmine(context)
            let store = RedmineGenerationStore(context: context)
            try store.requireRegistration(sharedIdentity: journal.sharedIdentity)
            try store.checkSharedDirectories(create: true)
            return store.shared
        }
    }

    // Acquire the site lease before the stack or supervisor locks. No caller holding
    // the stack lock waits for this lease, including quit and explicit publication.
    private func withRedmineSaveLock<T>(_ id: String, deadline: ContinuousClock.Instant? = nil,
                                        cancellation: RedmineSaveCancellation?, trace: RestoreTrace?,
                                        body: (RedmineSaveLease) throws -> T) throws -> T {
        try validateProductHome()
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else {
            throw LocalWebError(StoredMessage("redmine.invalid-site-id"))
        }
        let parent = layout.root.appending(path: "redmine")
        let root = parent.appending(path: id)
        let run = Layout(root: root).run
        if entryIsMissing(root) { throw LocalWebError(StoredMessage("redmine.installation-required")) }
        for folder in [parent, root, run] { try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR) }
        let identity = try FolderIdentity(run)
        var waited = false
        func waiting(_ detail: RestoreDetail) {
            waited = true
            trace?.update(detail)
        }
        return try withLocalLock(at: run.appending(path: ".save.lock"), deadline: deadline,
                                 cancellation: cancellation, waiting: { waiting(.waitSave) }) {
            try locked(deadline: deadline, cancellation: cancellation, waiting: { waiting(.waitRoot) }) {
                if waited { trace?.update(nil) }
                guard try FolderIdentity(run) == identity else { throw CreationMismatch() }
                return try body(RedmineSaveLease(identity))
            }
        }
    }

    package func saveRedminePeriodically(id: String, creationID: UUID, lastSuccess: Date?, fullGeneration: UUID,
                                          ticket: RedmineCalendarTicket? = nil, timing: RedminePeriodicTiming? = nil, retry: Int = 0,
                                          clock: RedmineScheduleClock = .init(), started: TimeInterval = 0,
                                          cancellation: RedmineSaveCancellation? = nil,
                                          reporter: RedmineRestoreReporter? = nil) throws -> RedmineSaveResult? {
        do {
            return try saveRedmine(id: id, quitting: false, scheduled: (creationID, lastSuccess, fullGeneration, ticket),
                                   timing: timing, clock: clock, started: started, retry: retry, cancellation: cancellation, reporter: reporter)
        } catch is LocalLockTimeout {
            redmineScheduleLog.notice("Deferred periodic save for \(id, privacy: .public): save or root lock busy")
            return nil
        } catch is RedmineAutomaticSaveSkipped {
            return nil
        }
    }

    func saveRedmine(id: String, handoffFrom expectedCreationID: UUID? = nil, quitting: Bool,
                     quitRequestedAt: Date? = nil,
                     scheduled: (creationID: UUID, lastSuccess: Date?, fullGeneration: UUID, ticket: RedmineCalendarTicket?)? = nil,
                     timing: RedminePeriodicTiming? = nil,
                     clock: RedmineScheduleClock = .init(), started: TimeInterval = 0, retry: Int = 0,
                     cancellation: RedmineSaveCancellation? = nil, reporter: RedmineRestoreReporter? = nil,
                     progress: (RedmineSaveProgress) -> Void = { _ in }) throws -> RedmineSaveResult {
        if scheduled?.ticket == nil { progress(.checking) }
        let automatic = quitting || scheduled != nil
        let deadline: ContinuousClock.Instant? = scheduled == nil ? nil : .now
        let waiting = clock.elapsed()
        return try RestoreTrace.saving(reporter) { trace in
            try withRedmineSaveLock(id, deadline: deadline, cancellation: cancellation, trace: trace) { lease in
                try saveLocked(trace, lease: lease)
            }
        }

        func saveLocked(_ trace: RestoreTrace?, lease: RedmineSaveLease) throws -> RedmineSaveResult {
            let termination = RedmineTermination(cancellation: cancellation)
            let waited = max(0, clock.elapsed() - waiting)
            // Validate calendar tickets against the same local identity as the monitor.
            // Reading the shared registration is part of the counted preflight.
            let initial = try scheduled?.ticket == nil ? redmineLocalOrRegisteredContext(id) : nil
            guard let context = try initial?.context ?? redmineShutdownContext(id) else { throw RedmineAutomaticSaveSkipped() }
            let local = try? RedmineContext.readLocalJournal(context.files)
            if local?.testSite == true || (context.site.redmineTrial != nil && local?.creationId == context.creationId) {
                if automatic { throw RedmineAutomaticSaveSkipped(reason: .skippedTrial) }
                throw LocalWebError(StoredMessage("redmine.trial.unavailable"))
            }
            var status: RedmineSaveStatus
            if scheduled != nil {
                status = try RedmineSaveStatus.read(context)
            } else {
                status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
            }
            let kind: RedmineBackupKind = scheduled != nil ? .periodic : quitting ? .quit : expectedCreationID != nil ? .handoff : .manual
            let run = RedmineRunRecorder(context, trigger: .init(kind), clock: clock,
                                         ticket: scheduled?.ticket, retry: retry)
            if let expectedCreationID, expectedCreationID != context.creationId { throw CreationMismatch() }
            if scheduled == nil || scheduled?.creationID == context.creationId {
                try termination.checkSave()
                try context.requireRedmineRegistered()
                if automatic {
                    // Stopped sites need no automatic save. Leave any restore
                    // transaction intact and let quit check managed DBs separately.
                    let parents = try supervisorProcesses(context)
                    if quitting, parents.isEmpty, try context.startupRetry != nil || databaseOperationIsActive(context.supervisorLock) {
                        throw LocalWebError(StoredMessage("redmine.quit-unverified"))
                    }
                    if parents.allSatisfy({ $0 == context.waitingAgent }),
                       RedmineService.allCases.allSatisfy({ redmineChildIsStopped($0, context: context) }) {
                        throw RedmineAutomaticSaveSkipped()
                    }
                }
                try requireNoRedmineRestore(context)
                if !quitting { try recoverStoppedRedmineForMaintenance(context, lease: lease) }
            }
            var attempt: RedmineCalendarState?
            if let scheduled {
                let schedule = try redmineBackupSchedule()
                guard !Task.isCancelled, context.creationId == scheduled.creationID,
                      status.lastSuccessAt == scheduled.lastSuccess, schedule.enabled,
                      try timing?.matches(context, schedule: schedule) != false,
                      redmineBackupFullGeneration(context) == scheduled.fullGeneration,
                      (schedule.calendar != nil) == (scheduled.ticket != nil) else {
                    throw RedmineAutomaticSaveSkipped()
                }
                if let ticket = scheduled.ticket {
                    guard schedule.revision == ticket.revision,
                          var state = try RedmineCalendarState.read(context),
                          state.revision == ticket.revision,
                          try timing != nil || RedmineContext.readLocalJournal(context.files).dataChangedAt <= state.lowerBound
                    else { throw RedmineAutomaticSaveSkipped() }
                    let now = clock.now()
                    let success = timing.map { $0.baseline.successAt } ?? status.lastSuccessAt
                    let decision = state.evaluate(schedule, now: now, zone: clock.zone(), elapsed: clock.elapsed() - started,
                                                  full: true, successStarted: success == nil ? nil : status.lastSuccessStartedAt,
                                                  successEnded: success, uptime: clock.elapsed())
                    guard decision.ticket == ticket, !Task.isCancelled else { throw RedmineAutomaticSaveSkipped() }
                    state.begin(ticket, now: now, runID: run.id)
                    state.retryMark = RedmineElapsedMark(clock.elapsed() + 300)
                    try state.write(context)
                    attempt = state
                }
            }
            func checkQuitScope(_ scope: RedmineScope?) throws {
                switch scope {
                case .full: return
                case .db: throw RedmineAutomaticSaveSkipped(reason: .skippedDatabaseOnly)
                case nil:
                    // Absence of a supervisor does not prove that its children exited.
                    guard RedmineService.allCases.allSatisfy({ redmineChildIsStopped($0, context: context) }) else {
                        throw LocalWebError(StoredMessage("redmine.quit-unverified"))
                    }
                    throw RedmineAutomaticSaveSkipped()
                }
            }
            if quitting { try checkQuitScope(confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: true, forQuit: true)) }
            run.trace = trace
            run.event(.lockWait, elapsed: waited)
            if quitting { run.event(.quitRequested, quitRequestedAt: quitRequestedAt) }
            run.event(.begin)
            if attempt != nil {
                run.checkpoint()
                progress(.checking)
            }
            var outcome: RedmineRun.Result? = .failed
            defer {
                if let outcome, expectedCreationID == nil || expectedCreationID == context.creationId {
                    run.checkpoint(termination.requested && outcome != .success ? .interrupted : outcome)
                }
            }
            var result: RedmineSaveResult
            do {
                try termination.checkSave()
                let (context, registered) = try initial ?? redmineLocalOrRegisteredContext(id)
                guard context.creationId == status.creationID, context.site.redmineTrial == nil else { throw CreationMismatch() }
                try context.requireRedmineRegistered()
                try requireNoRedmineRestore(context)
                let journal = try RedmineContext.readLocalJournal(context.files)
                try journal.verifyLocalWorkspace(context)
                guard journal.sharedRoot == context.settings.sharedRoot,
                      journal.stage == .complete, journal.dataIdentity == (try FolderIdentity(context.files.data)),
                      try hasRedmineMarker(context.app, journal: journal),
                      try hasRedmineMarker(context.files.data, journal: journal) else { throw CreationMismatch() }
                if registered { try journal.verify(context) }
                RedmineWork.scan(context, cleanup: true, run: run)
                let scope = try requireRedmineMaintenanceAccess(id, forQuitSave: quitting)
                run.event(scope == .full ? .full : scope == .db ? .db : .stopped)
                if quitting { try checkQuitScope(scope) }
                if scheduled != nil, scope != .full {
                    if attempt != nil { throw LocalWebError(StoredMessage("redmine.scope-unsupported")) }
                    throw RedmineAutomaticSaveSkipped()
                }
                if scheduled != nil { redmineScheduleLog.notice("Starting periodic save for \(id, privacy: .public)") }
                if let expectedCreationID {
                    guard registered, context.creationId == expectedCreationID else { throw CreationMismatch() }
                    let runtime = try redmineRuntimeForDashboard(id: id)
                    guard runtime.components?.apache.state == .stopped, runtime.components?.puma.state == .stopped,
                          !runtime.closureUnverified, runtime.scopeOperationState == nil else {
                        throw LocalWebError(StoredMessage("redmine.handoff-web-not-stopped"))
                    }
                }
                let store = RedmineGenerationStore(context: context)
                try store.prepareLocal()
                run.stage = .capture
                // An interval save can still be skipped without consuming an attempt.
                let periodic = scheduled.map { (fullGeneration: $0.fullGeneration, intervalRun: $0.ticket == nil ? run : nil) }
                if periodic?.intervalRun == nil { run.checkpoint() }
                trace?.saving(.saveCheck, running: scope == .full)
                let history = try store.saveHistory(journal)
                let generationID = UUID()
                let scratch = try RedmineWork.create(context, kind: .save, generation: generationID, id: run.id)
                let work = scratch.url
                var published = false
                defer {
                    if !published { trace?.preserveFailureLocation() }
                    trace?.saving(.cleanUp)
                    do {
                        try scratch.remove()
                        run.event(.cleanup)
                    } catch {
                        run.cleanupFailed(error)
                        status.cleanupCause = run.cleanupCause
                        if published { status.lastResult?.cleanupCause = run.cleanupCause }
                        try? status.write(context)
                    }
                }
                let verification = work.appending(path: "verification")
                let previous: (record: RedmineGenerationReceipt, digest: String?)? = try history.latest.flatMap { generation in
                    guard entryIsMissing(store.pruneMarker(generation.id)) else { return nil }
                    return try verifiedRedmineSaveCandidate(generation, distribution: journal.distribution,
                        store: store, work: verification, termination: termination)
                }
                let record: RedmineGenerationReceipt
                let reused: Bool
                var captureStarted = clock.now()
                if scope == nil, let previous, status.stoppedGeneration == previous.record.generation.id,
                   !termination.requested, let fingerprint = status.stoppedFingerprint,
                   (try? stoppedRedmineFingerprint(context)) == fingerprint {
                    record = previous.record
                    reused = true
                    run.select(record, reused: reused)
                } else {
                    progress(.saving)
                    if scope != .full { trace?.saving(.saveDatabase) }
                    let contents = work.appending(path: "contents")
                    let staged = work.appending(path: "staged")
                    for folder in [contents, staged] { try directory(folder, privateAccess: true) }
                    let config = RedmineConfiguration(context: context, journal: journal)
                    let generation = RedmineGeneration(context, parent: history.parent, backupKind: kind, id: generationID)
                    let stoppedInputs = scope == nil ? try? stoppedRedmineInputs(context) : nil
                    captureStarted = clock.now()
                    let (manifest, attachmentFiles) = try captureRedmineSave(config, generation: generation, contents: contents,
                                                                           work: work, scope: scope, requireRunning: automatic,
                                                                           periodic: periodic, run: run, termination: termination, lease: lease)
                    try termination.checkSave()
                    if let previous, previous.digest == manifest.contentDigest {
                        record = previous.record
                        reused = true
                    } else {
                        run.stage = .local
                        run.checkpoint()
                        try encode(manifest, to: contents.appending(path: "manifest.json"))
                        let archive = store.archive(staged, generation.id)
                        try RedmineArchive.pack(["manifest.json", "db.sql.gz", "files.tar.gz", "config"], in: contents, to: archive) {
                            termination.requested
                        }
                        record = try RedmineGenerationReceipt(generation: generation, archive: RedminePayload(archive, cancelled: { termination.requested }),
                                                              sourceMac: manifest.sourceMac)
                        try directory(verification, privateAccess: true)
                        trace?.saving(.verifySave)
                        run.event(.verification)
                        let verified = try RedmineBackupManifest.decodeVerified(record, context: context, archive: archive, work: verification, trace: trace) {
                            termination.requested
                        }
                        try termination.checkSave()
                        guard verified.attachmentFiles == attachmentFiles else {
                            throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
                        }
                        try writeRedminePrivate(JSONEncoder().encode(record), to: store.metadata(staged, generation.id))
                        let pending = store.pending.appending(path: generation.id.uuidString)
                        guard renamex_np(staged.path, pending.path, UInt32(RENAME_EXCL)) == 0 else { throw RedmineBackupCause.io(errno) }
                        reused = false
                    }
                    run.select(record, reused: reused)
                    // A stopped stamp represents what was captured, after the temporary DB
                    // has shut down. External attachment/config edits disable the shortcut.
                    status.stoppedGeneration = nil
                    status.stoppedFingerprint = nil
                    if scope == nil, let stoppedInputs, (try? stoppedRedmineInputs(context)) == stoppedInputs,
                       let fingerprint = try? stoppedRedmineFingerprint(context) {
                        status.stoppedGeneration = record.generation.id
                        status.stoppedFingerprint = fingerprint
                    }
                }
                trace?.saving(.publishSave)
                progress(.publishing)
                let publicationError: String?
                do {
                    try termination.checkSave()
                    try publishRedmineSave(record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    publicationError = nil
                    published = true
                } catch {
                    let error = termination.saveError(error)
                    run.failed(error)
                    publicationError = redacted(error.localizedDescription)
                }
                result = RedmineSaveResult(generation: record.generation, published: publicationError == nil,
                                               publicationError: publicationError, reused: reused,
                                               databaseRunning: scope != nil, recovery: run.recovery,
                                               recoveryCause: run.recoveryCause, causeCode: run.causeCode,
                                               cleanupCause: run.cleanupCause)
                status.recordDiagnostics(run)
                status.lastResult = result
                if let publicationError {
                    status.lastFailureAt = clock.now()
                    status.lastFailureReason = coreText("redmine.save-publication-failed", publicationError)
                } else {
                    let completed = clock.now()
                    let baseline = RedmineBackupBaseline.saved(context, journal: journal, at: completed, id: run.id, elapsed: clock.elapsed())
                    do {
                        try baseline.write(context)
                        status.pendingBaseline = nil
                    } catch {
                        status.pendingBaseline = baseline
                        redmineScheduleLog.notice("Published backup succeeded. Could not write its baseline. Will retry from save status.")
                    }
                    status.lastSuccessAt = completed
                    status.lastSuccessStartedAt = captureStarted
                }
                try status.write(context)
                if publicationError == nil {
                    recordRedminePruning(status, store: store, journal: journal, confirmed: record.generation.id,
                                          termination: termination, trace: trace)
                }
            } catch let skipped as RedmineAutomaticSaveSkipped where attempt == nil {
                outcome = nil
                throw skipped
            } catch {
                let error = error is RedmineAutomaticSaveSkipped ? LocalWebError(StoredMessage("redmine.scope-unsupported")) : termination.saveError(error)
                run.failed(error)
                status.recordDiagnostics(run)
                status.lastResult = nil
                status.lastFailureAt = clock.now()
                status.lastFailureReason = redacted(error.localizedDescription)
                try? status.write(context)
                attempt?.retryMark = RedmineElapsedMark(clock.elapsed() + 300)
                attempt?.finish(success: false, now: clock.now())
                try attempt?.write(context)
                throw error
            }
            // The scratch lease is released by the defer above, after publication.
            result.workspaceCleanupOnly = result.cleanupCause == nil && run.cleanupCause != nil
            result.cleanupCause = run.cleanupCause
            attempt?.retryMark = RedmineElapsedMark(clock.elapsed() + 300)
            attempt?.finish(success: result.publicationError == nil, now: clock.now())
            try attempt?.write(context)
            outcome = result.published ? .success : run.stage == .publication ? .savedNotPublished : .failed
            return result
        }
    }

    private func recordRedminePruning(_ saved: RedmineSaveStatus, store: RedmineGenerationStore,
                                      journal: RedmineJournal, confirmed: UUID,
                                      termination: RedmineTermination, trace: RestoreTrace?) {
        var status = saved
        var keep = RedmineBackupSchedule().keep
        do {
            keep = try redmineBackupKeep(creationID: store.context.creationId)
            status.pruning = try store.pruneShared(keeping: keep, confirmed: confirmed, restored: journal.restoredGeneration,
                                                   sharedIdentity: journal.sharedIdentity, trace: trace,
                                                   cancelled: { termination.requested })
        } catch {
            status.pruning = RedminePruningReport(date: Date(), limit: keep, issues: [redacted(error.localizedDescription)])
        }
        do { try status.write(store.context) }
        catch {
            Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                .error("Could not write Redmine pruning results")
        }
    }

    private func captureRedmineSave(_ config: RedmineConfiguration, generation: RedmineGeneration, contents: URL,
                                    work: URL, scope: RedmineScope?, requireRunning: Bool,
                                    periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)?,
                                    run: RedmineRunRecorder, termination: RedmineTermination, lease: RedmineSaveLease) throws
        -> (RedmineBackupManifest, Set<String>) {
        #if DEBUG
        if let redmineSaveCapture {
            periodic?.intervalRun?.checkpoint()
            let capture = try redmineSaveCapture(config, generation, contents, work, scope)
            if scope == .full { run.recovered(redmineSaveRecoveryFailure.map { LocalWebError(StoredMessage($0.rawValue)) }) }
            return capture
        }
        #endif
        let prepared: RedmineBackupPreparation?
        if scope == .full {
            run.event(.prepareConfiguration)
            prepared = try RedmineBackupPreparation(config, termination: termination)
            run.event(.configurationPrepared)
        } else {
            prepared = nil
        }
        let snapshot: RedmineCapture = try withRedmineBackupWindow(config, termination: termination, requireRunning: requireRunning,
                                                    scope: scope, periodic: periodic, run: run, lease: lease) {
            #if DEBUG
            if let capture = RedmineBackupProbe.capture { return try capture(config, contents, work, termination) }
            #endif
            return try withRedmineReadLock(config, termination: termination) {
                try captureRedmineBackup(config, into: contents, work: work, prepared: prepared, termination: termination, run: run)
            }
        }
        try termination.checkSave()
        run.trace?.saving(.createSave)
        run.event(.archive)
        return try snapshot.finish(config, generation: generation, contents: contents, termination: termination, trace: run.trace)
    }

    private func stoppedRedmineInputs(_ context: RedmineContext) throws -> String {
        try RedmineStoppedFingerprint.attachments(context) + ":" + RedmineStoppedFingerprint.settings(context)
    }

    private func stoppedRedmineFingerprint(_ context: RedmineContext) throws -> String {
        guard entryIsMissing(context.temporaryBackupDB), try redmineOwnedProcess("mariadb", files: context.files) == nil,
              entryIsMissing(context.files.pid("mariadb")) else { throw CreationMismatch() }
        try requireUnusedDatabaseFiles(context.files, socket: context.databaseSocket)
        // A fingerprint saved by an older build did not attest to the object check.
        return try "objects-checked:" + RedmineStoppedFingerprint.collect(context)
    }

    private func verifiedRedmineSaveCandidate(_ generation: RedmineGeneration, distribution: RedmineDistribution?,
                                              store: RedmineGenerationStore,
                                              work: URL, termination: RedmineTermination) throws
        -> (record: RedmineGenerationReceipt, digest: String?)? {
        defer { try? removeIfPresent(work) }
        do {
            guard let source = try store.reusableLocalArchive(generation.id) else { return nil }
            try directory(work, privateAccess: true)
            let archive = store.archive(source.folder, generation.id)
            let verified = try RedmineBackupManifest.decodeVerified(source.record, context: store.context, archive: archive, work: work) {
                termination.requested
            }
            guard verified.manifest.distribution == distribution else { return nil }
            return (source.record, verified.manifest.contentDigest)
        } catch {
            if termination.requested || RedmineBackupCause.classify(error).interruptedSave { throw error }
            return nil
        }
    }

    private func publishRedmineSave(_ record: RedmineGenerationReceipt, store: RedmineGenerationStore,
                                    sharedIdentity: FolderIdentity, termination: RedmineTermination, run: RedmineRunRecorder) throws {
        // A later save can follow an unpublished parent from an outage. Publish that
        // local chain in order so a second Mac sees the same ancestry.
        var chain = [record]
        var seen: Set<UUID> = [record.generation.id]
        while let parent = chain.last?.generation.parent,
              let local = try store.reusableLocalArchive(parent), local.folder.deletingLastPathComponent().path == store.pending.path {
            guard seen.insert(parent).inserted else { throw CreationMismatch() }
            chain.append(local.record)
        }
        for item in chain.reversed() {
            try store.publish(item, sharedIdentity: sharedIdentity, run: run) { termination.requested }
        }
    }

    public func publishRedmine(id: String, generation: UUID? = nil,
                               cancellation: RedmineSaveCancellation? = nil, reporter: RedmineRestoreReporter? = nil) throws -> [RedmineSaveResult] {
        return try RestoreTrace.saving(reporter, publishing: true) { trace in
            try withRedmineSaveLock(id, cancellation: cancellation, trace: trace) { _ in try publishLocked(trace) }
        }

        func publishLocked(_ trace: RestoreTrace?) throws -> [RedmineSaveResult] {
            let termination = RedmineTermination(cancellation: cancellation)
            try termination.checkSave()
            let context = try redmineContext(id)
            try context.requireRedmineRegistered()
            try context.requireRegularRedmineSite()
            try requireNoRedmineRestore(context)
            let journal = try requireInstalledRedmine(context)
            let run = RedmineRunRecorder(context, trigger: .publish, generation: generation)
            run.trace = trace
            run.event(.begin)
            run.checkpoint()
            do {
                let results = try publishPending(context, journal: journal, termination: termination, run: run, trace: trace)
                run.checkpoint(.success)
                return results
            } catch {
                run.failed(error)
                run.checkpoint(termination.requested ? .interrupted : .failed)
                throw error
            }
        }

        func publishPending(_ context: RedmineContext, journal: RedmineJournal, termination: RedmineTermination,
                            run: RedmineRunRecorder, trace: RestoreTrace?) throws -> [RedmineSaveResult] {
            let store = RedmineGenerationStore(context: context)
            try store.prepareLocal()
            let pending = try store.localRecords(in: store.pending, pending: true)
            trace?.saving(.publishSave)
            let selected = pending.filter { generation == nil || $0.generation.id == generation }
            if let generation, selected.isEmpty {
                if let local = try store.localArchive(generation) {
                    run.select(local.record, reused: true)
                    try publishRedmineSave(local.record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                    return [RedmineSaveResult(generation: local.record.generation, published: true, publicationError: nil)]
                }
                if let record = try store.localRecords(in: store.receipts, pending: false).first(where: { $0.generation.id == generation }) {
                    run.select(record, reused: true)
                    try store.recheckPublication(record, sharedIdentity: journal.sharedIdentity, trace: trace) { termination.requested }
                    try termination.checkSave()
                    run.confirmed(generation, rechecked: true)
                    return [RedmineSaveResult(generation: record.generation, published: true, publicationError: nil)]
                }
                throw LocalWebError(StoredMessage("redmine.pending-generation-not-found"))
            }
            let results = try selected.map { record in
                run.select(record, reused: true)
                try publishRedmineSave(record, store: store, sharedIdentity: journal.sharedIdentity, termination: termination, run: run)
                return RedmineSaveResult(generation: record.generation, published: true, publicationError: nil)
            }
            if let confirmed = results.last?.generation.id {
                let status = (try? RedmineSaveStatus.read(context)) ?? RedmineSaveStatus(creationID: context.creationId)
                recordRedminePruning(status, store: store, journal: journal, confirmed: confirmed, termination: termination, trace: trace)
            }
            return results
        }
    }

    func withRedmineBackupWindow<T>(_ config: RedmineConfiguration, termination: RedmineTermination, requireRunning: Bool = false,
                                    scope: RedmineScope? = nil, periodic: (fullGeneration: UUID, intervalRun: RedmineRunRecorder?)? = nil,
                                    run: RedmineRunRecorder? = nil, lease: RedmineSaveLease? = nil, body: () throws -> T) throws -> T {
        let context = config.context
        // DB-only supervisors have no Puma to pause. Their verified MariaDB
        // instance is locked and dumped in place, then released by quit.
        if scope == .db { return try body() }
        let supervisors = try supervisorProcesses(context)
        if try !supervisors.isEmpty || agentLoaded(context) {
            let started = ContinuousClock.now
            defer {
                let elapsed = started.duration(to: .now)
                Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
                    .notice("Redmine Web backup window: \(elapsed.description, privacy: .public)")
            }
            let request = UUID().uuidString
            var confirmResume = false
            let result = Result {
                try withLocalLock(at: context.backupLock, wait: false) {
                    for marker in [context.backupReady, context.backupResumeFailure] where !entryIsMissing(marker) {
                        try requireRedminePrivate(marker, mode: 0o600, type: S_IFREG)
                        try removeRedmineRecord(marker)
                    }
                    func scopeGeneration() -> UUID? {
                        guard let ack = try? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeAck),
                              ack.site == context.site.id, ack.creationId == context.creationId else { return nil }
                        return ack.generation
                    }
                    let generation = try withLocalLock(at: context.scopeLock, deadline: .now + .seconds(2)) {
                        if let periodic, redmineBackupFullGeneration(context) != periodic.fullGeneration {
                            throw RedmineAutomaticSaveSkipped()
                        }
                        let generation = periodic?.fullGeneration ?? scopeGeneration()
                        try termination.checkSave()
                        run?.trace?.saving(.pauseRedmine)
                        run?.event(.pauseRequested)
                        try writeRedminePrivate(Data(request.utf8), to: context.backupRequest)
                        return generation
                    }
                    defer {
                        if (try? String(contentsOf: context.backupRequest, encoding: .utf8)) == request {
                            do { try removeRedmineRecord(context.backupRequest) }
                            catch { run?.cleanupFailed(error) }
                        }
                    }
                    // A stop may already be in flight. Keep the lease through
                    // the acknowledgement so an early HTTP 200 from the old
                    // Puma cannot be mistaken for recovery on cancellation.
                    var pauseFailure: RedmineBackupCause?
                    let ready = eventually(seconds: 32) {
                        let acknowledged = (try? String(contentsOf: context.backupReady, encoding: .utf8)) == request
                        if let generation, let current = scopeGeneration(), current != generation {
                            pauseFailure = .stateChanged
                        } else if !supervisors.isEmpty, supervisors.allSatisfy({ serviceProcessState($0) == .stopped }) {
                            pauseFailure = (try? supervisorProcesses(context).isEmpty) == false ? .stateChanged : .supervisorGone
                        }
                        return pauseFailure != nil || acknowledged
                    }
                    if let pauseFailure {
                        // The lease belongs to the old generation. Never wait
                        // for a replacement to resume a pause it did not accept.
                        run?.event(.pauseFailed)
                        throw pauseFailure.error
                    }
                    periodic?.intervalRun?.checkpoint()
                    guard ready else {
                        // A late supervisor may still be stopping the old Puma.
                        // Its HTTP response cannot prove that this request resumed.
                        run?.event(.pauseFailed)
                        run?.recovered(RedmineBackupCause.timeout.error)
                        try termination.checkSave()
                        throw RedmineBackupCause.timeout.error
                    }
                    confirmResume = true
                    try termination.checkSave()
                    run?.event(.paused)
                    run?.trace?.saving(.saveDatabase)
                    run?.trace?.update(.paused)
                    return try body()
                }
            }
            if case .failure(let skipped as RedmineAutomaticSaveSkipped) = result { throw skipped }
            guard confirmResume else { return try result.get() }
            // Releasing the lease is the resume request. Never start a service
            // here, even if cancellation or an external stop races with capture.
            if case .failure = result { run?.trace?.preserveFailureLocation() }
            run?.trace?.saving(.resumeRedmine)
            run?.event(.resumeRequested)
            do {
                try waitForRedmine(context, journal: config.journal, backupRequest: request)
                run?.recovered()
            } catch {
                if let run { run.recovered(error) }
                else { return try result.finishing { throw error } }
            }
            return try result.get()
        }
        guard !requireRunning else { throw LocalWebError(StoredMessage("redmine.backup-maintenance-unavailable")) }
        return try withLocalLock(at: context.supervisorLock, wait: false) {
            try context.prepareRuntime()
            try cleanRedmineChildren(context, lease: lease)
            // The service record is written before MariaDB is released by the spawn
            // gate. Leave an intent that status or the next service operation can recover.
            try writeRedminePrivate(Data(), to: context.temporaryBackupDB)
            let result = Result {
                try startRedmineDB(config, termination: termination)
                return try body()
            }
            do { try cleanRedmineChildren(context, lease: lease) }
            catch {
                run?.cleanupFailed(error)
                if case .failure(let primary) = result, run != nil { throw primary }
                return try result.finishing { throw error }
            }
            return try result.get()
        }
    }
}

// The supervisor ignores stale requests as soon as the saving process releases
// its lease. This also resumes Puma after an abrupt exit of the saving process.
func redmineBackupRequest(_ context: RedmineContext,
                          read: (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }) throws -> String? {
    guard try databaseOperationIsActive(context.backupLock) else { return nil }
    guard !entryIsMissing(context.backupRequest) else { return nil }
    let request: String
    do {
        request = try read(context.backupRequest)
    } catch let error as CocoaError where error.code == .fileReadNoSuchFile && entryIsMissing(context.backupRequest) {
        // The saver can remove the request after the existence check.
        return nil
    }
    guard UUID(uuidString: request) != nil else { throw CreationMismatch() }
    return request
}

// Keep a separate socket session open while taking the dump and attachment
// snapshot. EOF releases the dedicated server's read lock even if save is killed.
func withRedmineReadLock<T>(_ config: RedmineConfiguration, termination: RedmineTermination,
                                    body: () throws -> T) throws -> T {
    let context = config.context
    let ownership = RedmineDatabase(configuration: config, termination: termination).ownershipCheck()
    guard ownership.ownsSchema() else { throw ownership.failure(at: "withRedmineReadLock") }
    let client = Process()
    client.executableURL = context.settings.client
    client.arguments = ["--no-defaults", "--protocol=socket", "--socket=\(context.databaseSocket.path)",
                        "--user=\(NSUserName())", "--connect-timeout=1", "--batch", "--skip-column-names",
                        "--unbuffered", "--skip-reconnect"]
    client.environment = config.environment
    let lock = try MariaDBReadLock(client: client, cancelled: { termination.requested })
    let started = ContinuousClock.now
    defer {
        lock.release()
        let elapsed = started.duration(to: .now)
        Logger(subsystem: "org.localredmineserver.core", category: "redmine-backup")
            .notice("Redmine database read lock: \(elapsed.description, privacy: .public)")
    }
    let value = try body()
    try lock.verify()
    return value
}

// A failed clone must never turn into a full copy under the read lock. On
// non-cloning volumes the tar itself is the immutable snapshot.
struct RedmineAttachmentSnapshot {
    let root: URL
    let paths: Set<String>
    let packed: Bool

    static func capture(_ source: URL, work: URL, archive: URL, termination: RedmineTermination,
                        clone: (URL, URL) -> Bool = {
                            clonefile($0.path, $1.path, UInt32(CLONE_NOFOLLOW)) == 0
                        }) throws -> Self {
        try requireRedminePrivate(source, mode: 0o700, type: S_IFDIR)
        let paths = try RedmineArchive.attachmentFiles(in: source) { termination.requested }
        try termination.checkSave()
        let copy = work.appending(path: "attachment-snapshot")
        if clone(source, copy) { return Self(root: copy, paths: paths, packed: false) }
        try RedmineArchive.pack(["."], in: source, to: archive) { termination.requested }
        return Self(root: work.appending(path: "attachment-replay"), paths: paths, packed: true)
    }

    func prepare(archive: URL, termination: RedmineTermination) throws {
        if packed {
            // Never re-read the live attachments after Puma has resumed. Release
            // the replay tree before the normal full archive verification.
            try directory(root, privateAccess: true)
            guard try RedmineArchive.unpack(archive, into: root, cancelled: { termination.requested }) == paths else {
                throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
            }
        }
        try requireRedminePrivate(root, mode: 0o700, type: S_IFDIR)
        guard try RedmineArchive.attachmentFiles(in: root, cancelled: { termination.requested }) == paths else {
            throw LocalWebError(StoredMessage("redmine.attachment-list-mismatch"))
        }
        if !packed { try RedmineArchive.pack(["."], in: root, to: archive) { termination.requested } }
    }
}

private func redmineBackupToolVersions(_ config: RedmineConfiguration, termination: RedmineTermination) throws
    -> (ruby: String, bundler: String) {
    var versionFailure: CommandResult?
    let readVersion: (URL, [String]) -> CommandResult = { executable, arguments in
        let result = command(executable, arguments, cancelled: { termination.requested })
        if !result.ok { versionFailure = result }
        return result
    }
    let bundler = BinaryVersion.read(config.software.ruby, arguments: [config.software.bundle.path, "--version"],
                                     pattern: #"^(?:Bundler version )?([0-9]+(?:\.[0-9]+){2}(?:[-+][a-zA-Z0-9.-]+)?)\s*\z"#, run: readVersion)
    try versionFailure?.checkBackupInterruption()
    let ruby = config.software.version("ruby", run: readVersion)
    try versionFailure?.checkBackupInterruption()
    guard case let .installed(bundleVersion) = bundler, case let .installed(rubyVersion) = ruby else {
        throw LocalWebError(StoredMessage("redmine.backup-versions-unavailable"))
    }
    return (rubyVersion, bundleVersion)
}

// Without an output file this is only an executable check. --version does not connect.
private func redmineBackupDump(_ config: RedmineConfiguration, sql: URL?, termination: RedmineTermination) throws {
    let context = config.context
    let executable = context.settings.maria.appending(path: "bin/mariadb-dump")
    let arguments = sql == nil ? ["--no-defaults", "--version"] : [
        "--no-defaults", "--protocol=socket", "--socket=\(context.databaseSocket.path)", "--user=\(NSUserName())",
        "--single-transaction", "--quick", "--skip-triggers", "--hex-blob",
        "--skip-add-locks", "--skip-lock-tables", "--no-tablespaces",
        "--ignore-table=\(context.database)._localweb_install", context.database
    ]
    try command(executable, arguments, environment: config.environment, timeout: sql == nil ? 5 : 3600,
                outputFile: sql, cancelled: { termination.requested }).checkBackupCommand(.dump)
}

struct RedmineBackupPreparation {
    let versions: (ruby: String, bundler: String)
    private let runtime: RedmineRuntimeConfiguration?
    private let fingerprint: RedmineRuntimeFingerprint?

    init(_ config: RedmineConfiguration, termination: RedmineTermination) throws {
        versions = try redmineBackupToolVersions(config, termination: termination)
        try redmineBackupDump(config, sql: nil, termination: termination)
        fingerprint = try? RedmineRuntimeFingerprint(config, termination: termination)
        try termination.checkSave()
        runtime = fingerprint == nil ? nil : try redmineRuntimeConfiguration(config, termination: termination)
    }

    func resolve(_ config: RedmineConfiguration, termination: RedmineTermination,
                 reload: () throws -> RedmineRuntimeConfiguration) throws -> RedmineRuntimeConfiguration {
        if let runtime, let fingerprint,
           let current = try? RedmineRuntimeFingerprint(config, termination: termination), fingerprint == current {
            return runtime
        }
        try termination.checkSave()
        return try reload()
    }
}

private func captureRedmineBackup(_ config: RedmineConfiguration, into contents: URL, work: URL,
                                  prepared: RedmineBackupPreparation?,
                                  termination: RedmineTermination, run: RedmineRunRecorder) throws -> RedmineCapture {
    run.event(.database)
    let context = config.context
    let db = RedmineDatabase(configuration: config, termination: termination)
    try db.ownershipCheck().requireMatch(at: "captureRedmineBackup")
    let database = context.database
    let objects = db.query("""
        SELECT
          (SELECT COUNT(*) FROM information_schema.TRIGGERS WHERE TRIGGER_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.ROUTINES WHERE ROUTINE_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.EVENTS WHERE EVENT_SCHEMA = '\(database)'),
          (SELECT COUNT(*) FROM information_schema.VIEWS WHERE TABLE_SCHEMA = '\(database)');
        """)
    try objects.checkBackupInterruption()
    try requireSupportedRedmineBackupObjects(objects)
    let schema = db.query("""
        SELECT DEFAULT_CHARACTER_SET_NAME, DEFAULT_COLLATION_NAME, VERSION()
        FROM information_schema.SCHEMATA WHERE SCHEMA_NAME = '\(context.database)';
        """)
    try schema.checkBackupInterruption()
    let attributes = schema.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    run.event(.checkConfiguration)
    let tools = try prepared?.versions ?? redmineBackupToolVersions(config, termination: termination)
    guard schema.ok, attributes.count == 3,
          let mariaVersion = attributes[2].components(separatedBy: "-").first else {
        throw LocalWebError(StoredMessage("redmine.backup-versions-unavailable"))
    }
    func load() throws -> RedmineRuntimeConfiguration {
        try redmineRuntimeConfiguration(config, termination: termination)
    }
    let runtime = try prepared?.resolve(config, termination: termination, reload: load) ?? load()
    run.event(.dump)
    let sql = work.appending(path: "dump.sql")
    try redmineBackupDump(config, sql: sql, termination: termination)
    do {
        _ = try RedmineArchive.regularSize(sql)
        try checkDumpTrailer(sql)
    } catch where RedmineBackupCause.classify(error) == .unknown {
        throw LocalWebError(.localized("redmine.database-dump-detail", [StoredMessage(error)]))
    }
    run.event(.counts)
    let counts = try redmineCounts(db)
    run.trace?.saving(.collectFiles)
    run.event(.attachments)
    let rows = work.appending(path: "attachment-index")
    try captureRedmineAttachmentIndex(db, rows: rows)
    run.event(.copyAttachments)
    let attachments = try RedmineAttachmentSnapshot.capture(context.attachments, work: work,
        archive: contents.appending(path: "files.tar.gz"), termination: termination)
    run.event(.attachmentsCopied)
    guard let distribution = config.journal.distribution else { throw CreationMismatch() }
    let versions = RedmineBackupManifest.Versions(redmine: distribution.version, ruby: tools.ruby, mariaDB: mariaVersion,
                                                  bundler: tools.bundler, application: LocalStack.version)
    return RedmineCapture(sql: sql, rows: rows, counts: counts, runtime: runtime, attachments: attachments,
                          versions: versions, charset: attributes[0], collation: attributes[1], distributionSHA256: distribution.sha256)
}

struct RedmineCapture {
    let sql: URL
    let rows: URL
    let counts: [String: UInt64]
    let runtime: RedmineRuntimeConfiguration
    let attachments: RedmineAttachmentSnapshot
    let versions: RedmineBackupManifest.Versions
    let charset: String
    let collation: String
    let distributionSHA256: String

    func finish(_ config: RedmineConfiguration, generation: RedmineGeneration, contents: URL,
                termination: RedmineTermination, trace: RestoreTrace? = nil) throws -> (RedmineBackupManifest, Set<String>) {
        let context = config.context
        let gzip = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-cn", sql.path], timeout: 3600,
                           outputFile: contents.appending(path: "db.sql.gz"), cancelled: { termination.requested })
        try gzip.checkBackupCommand(.compression)
        try attachments.prepare(archive: contents.appending(path: "files.tar.gz"), termination: termination)
        defer { try? removeIfPresent(attachments.root) }
        trace?.update(.verifyFiles)
        try verifyRedmineAttachmentIndex(rows, attachments: attachments.root, expected: counts["attachments"], trace: trace,
                                         cancelled: { termination.requested })
        trace?.update(nil)
        try directory(contents.appending(path: "config"), privateAccess: true)
        try encode(runtime.options, to: contents.appending(path: RedmineBackupManifest.configuration))
        var files: [String: RedminePayload] = [:]
        for member in RedmineBackupManifest.members {
            files[member] = try RedminePayload(contents.appending(path: member), cancelled: { termination.requested })
        }
        let sourceRoot = context.label.components(separatedBy: ".").dropLast().last ?? ""
        var manifest = RedmineBackupManifest(generation: generation, versions: versions, charset: charset, collation: collation,
                                     plugins: runtime.plugins, locale: config.journal.locale, sourceRoot: sourceRoot,
                                     sourceMac: Host.current().localizedName ?? "Mac",
                                     requiresDatabaseCipherKey: runtime.requiresKey || config.journal.requiresDatabaseCipherKey == true,
                                     files: files, counts: counts, distributionSHA256: distributionSHA256)
        manifest.contentDigest = try manifest.digest(sql: sql, attachments: attachments.root, paths: attachments.paths,
                                                     options: runtime.options, cancelled: { termination.requested })
        return (manifest, attachments.paths)
    }
}

func requireSupportedRedmineBackupObjects(_ result: CommandResult) throws {
    let fields = result.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let counts = fields.compactMap(UInt64.init)
    guard result.ok, fields.count == 4, counts.count == 4 else {
        throw LocalWebError(StoredMessage("redmine.backup-object-counts-unavailable"))
    }
    guard counts.allSatisfy({ $0 == 0 }) else {
        throw LocalWebError(.localized("redmine.backup-unsupported-objects", counts.map { .text(String($0)) }))
    }
}

struct RedmineRuntimeConfiguration: Decodable {
    let options: RedmineBackupOptions
    let plugins: [String: String]
    let requiresKey: Bool
}

func redmineRuntimeConfiguration(_ config: RedmineConfiguration, termination: RedmineTermination) throws -> RedmineRuntimeConfiguration {
    let result = redmineRailsCommand(["runner", """
        options = %w(sudo_mode common_mark_enable_hardbreaks).to_h { |key| [key, Redmine::Configuration[key]] }
        abort if File.realpath(Attachment.storage_path) != File.realpath(ENV.fetch('LOCALREDMINE_REDMINE_ATTACHMENTS'))
        puts 'LOCALREDMINE_BACKUP=' + JSON.generate({
          options: {production: options}, plugins: Redmine::Plugin.all.to_h { |plugin| [plugin.id.to_s, plugin.version.to_s] },
          requiresKey: !Redmine::Configuration['database_cipher_key'].to_s.empty?
        })
        """], config: config, termination: termination)
    let prefix = "LOCALREDMINE_BACKUP="
    try result.checkBackupInterruption()
    guard result.ok, let line = result.text.split(whereSeparator: \.isNewline).last(where: { $0.hasPrefix(prefix) }) else {
        throw LocalWebError(StoredMessage("redmine.backup-configuration-unavailable"))
    }
    let runtime = try JSONDecoder().decode(RedmineRuntimeConfiguration.self, from: Data(line.dropFirst(prefix.count).utf8))
    try runtime.options.verify()
    return runtime
}

func redmineRailsCommand(_ arguments: [String], config: RedmineConfiguration, termination: RedmineTermination) -> CommandResult {
    var environment = config.environment
    environment["BUNDLE_FROZEN"] = "true"
    let tool = arguments.first == "runner" ? "rails" : "rake"
    return command(config.software.ruby, [config.software.bundle.path, "exec", tool] + arguments,
                   environment: environment, timeout: 180, captureErrors: false, workingDirectory: config.context.app,
                   cancelled: { termination.requested })
}

func redmineCounts(_ db: RedmineDatabase) throws -> [String: UInt64] {
    let tables = RedmineBackupManifest.tables
    let columns = tables.map { "(SELECT COUNT(*) FROM `\(db.context.database)`.`\($0)`)" }.joined(separator: ", ")
    let results = db.query("SELECT \(columns);", timeout: 45)
    try results.checkBackupInterruption()
    let columnsRead = results.text.trimmingCharacters(in: .newlines).components(separatedBy: "\t")
    let counts = columnsRead.compactMap(UInt64.init)
    guard results.ok, counts.count == tables.count else { throw LocalWebError(StoredMessage("redmine.record-counts-unavailable")) }
    return Dictionary(uniqueKeysWithValues: zip(tables, counts))
}

func verifyRedmineAttachments(_ db: RedmineDatabase, attachments: URL, work: URL, expected: UInt64?,
                               trace: RestoreTrace? = nil) throws {
    trace?.update(.verifyFiles)
    let rows = work.appending(path: "attachment-index")
    defer { try? removeIfPresent(rows) }
    try captureRedmineAttachmentIndex(db, rows: rows)
    try verifyRedmineAttachmentIndex(rows, attachments: attachments, expected: expected, trace: trace)
}

private func captureRedmineAttachmentIndex(_ db: RedmineDatabase, rows: URL) throws {
    let result = db.query("""
        SELECT HEX(CONCAT_WS('/', NULLIF(disk_directory,''),disk_filename)), filesize, digest
        FROM `\(db.context.database)`.attachments;
        """, timeout: 60, outputFile: rows)
    try result.checkBackupInterruption()
    guard result.ok else { throw LocalWebError(StoredMessage("redmine.attachment-references-unavailable")) }
}

private func verifyRedmineAttachmentIndex(_ rows: URL, attachments: URL, expected: UInt64?,
                                          trace: RestoreTrace? = nil, cancelled: () -> Bool = { false }) throws {
    _ = try RedmineArchive.regularSize(rows, limit: 64 * 1024 * 1024)
    let data = try String(contentsOf: rows, encoding: .utf8)
    let lines = data.split(whereSeparator: \.isNewline)
    guard UInt64(lines.count) == expected else { throw LocalWebError(StoredMessage("redmine.attachment-count-changed")) }
    var checked: [String: RedminePayload] = [:]
    trace?.amount(0, of: UInt64(lines.count), unit: .items)
    for (index, line) in lines.enumerated() {
        if cancelled() { throw RedmineBackupCause.cancelled.error }
        let fields = line.components(separatedBy: "\t")
        guard fields.count == 3, let size = UInt64(fields[1]), fields[0].utf8.count.isMultiple(of: 2) else {
            throw LocalWebError(StoredMessage("redmine.invalid-attachment-reference"))
        }
        var bytes = [UInt8]()
        var cursor = fields[0].startIndex
        while cursor < fields[0].endIndex {
            let end = fields[0].index(cursor, offsetBy: 2)
            guard let byte = UInt8(fields[0][cursor..<end], radix: 16) else { throw CreationMismatch() }
            bytes.append(byte)
            cursor = end
        }
        guard let name = String(bytes: bytes, encoding: .utf8), try RedmineArchive.memberPath(name, directory: false) == name else {
            throw CreationMismatch()
        }
        let target = attachments.appending(path: name)
        var parent = target.deletingLastPathComponent()
        while parent.path != attachments.path {
            try requireRealDirectory(parent)
            parent.deleteLastPathComponent()
        }
        let digest = try checked[name] ?? RedminePayload(target, cancelled: cancelled)
        checked[name] = digest
        var matchesDigest = digest.sha256 == fields[2].lowercased()
        if digest.size == size, !matchesDigest, matches(fields[2], #"^[a-fA-F0-9]{32}\z"#) {
            let md5 = command(URL(fileURLWithPath: "/sbin/md5"), ["-q", target.path], timeout: 60, cancelled: cancelled)
            try md5.checkBackupInterruption()
            matchesDigest = md5.ok && md5.text.trimmingCharacters(in: .whitespacesAndNewlines) == fields[2].lowercased()
        }
        guard digest.size == size, matchesDigest else {
            throw LocalWebError(StoredMessage("redmine.attachment-content-mismatch"))
        }
        trace?.amount(UInt64(index + 1), of: UInt64(lines.count), unit: .items)
    }
}
