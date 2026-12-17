import CLocalWeb
import Darwin
import Foundation

public enum DatabaseVerificationState: String, Codable, Sendable {
    case running, stopped, unverified
}

public struct DatabaseServicePermissions: Codable, Sendable {
    public let state: DatabaseVerificationState
    public let reason: String?
    public let users: [String]
    // A nil reason authorizes the corresponding operation.
    public let connectionBlock: String?
    public let startBlock: String?
    public let stopBlock: String?
    public var scope: RedmineScope? = nil
    public let canConnect: Bool
    public let canStart: Bool
    public let canStop: Bool

    init(state: DatabaseVerificationState, reason: String?, users: [String],
         connectionBlock: String?, startBlock: String?, stopBlock: String?) {
        self.state = state
        self.reason = reason
        self.users = users
        self.connectionBlock = connectionBlock
        self.startBlock = startBlock
        self.stopBlock = stopBlock ?? (state == .stopped ? DatabaseAdminBlock.databaseStopped.reason : nil)
        canConnect = connectionBlock == nil
        canStart = startBlock == nil
        canStop = self.stopBlock == nil
    }
}

struct DatabaseDirectoryRegistration: Codable, Equatable {
    let local: FolderIdentity
    let shared: FolderIdentity
    let data: FolderIdentity

    init(layout: Layout, settings: Settings) throws {
        local = try FolderIdentity(layout.root)
        shared = try FolderIdentity(settings.sharedRoot)
        data = try FolderIdentity(layout.data)
    }
}

struct DatabaseAdminHold: Codable {
    let directory: DatabaseDirectoryRegistration
    var process: ProcessIdentity?
    var intent = UUID()
}

struct DatabaseServiceObservation {
    let state: DatabaseVerificationState
    var process: ProcessIdentity?
    var reason: String?

    static func unknown(_ key: String) -> Self {
        .init(state: .unverified, reason: coreText(key))
    }
}

public struct DatabaseObservationBusy: LocalizedError {
    public var errorDescription: String? { coreText("stack.another-operation-using-local-database") }
}

// F_GETLK also sees BSD flock owners on Darwin. Unlike taking a shared lock,
// this query cannot cause a concurrent nonblocking writer to fail.
private func databaseLockIsHeld(_ fd: Int32) throws -> Bool {
    var query = flock()
    query.l_type = Int16(F_RDLCK)
    query.l_whence = Int16(SEEK_SET)
    guard fcntl(fd, F_GETLK, &query) == 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
    return query.l_type != F_UNLCK
}

// Monitor unlocks as well as checking the current owner: a writer can acquire
// and release a lock entirely between the two samples.
func observingDatabaseLocks<T>(_ files: [URL], _ body: (() throws -> Void) throws -> T) throws -> T {
    let queue = kqueue()
    guard queue >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { close(queue) }
    var descriptors: [Int32] = []
    defer { for fd in descriptors { close(fd) } }
    var absent: [URL] = []
    for file in files {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        if fd < 0, errno == ENOENT { absent.append(file); continue }
        guard fd >= 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        descriptors.append(fd)
        var event = kevent64_s()
        event.ident = UInt64(fd)
        event.filter = Int16(EVFILT_VNODE)
        event.flags = UInt16(EV_ADD | EV_CLEAR)
        event.fflags = UInt32(NOTE_FUNLOCK | NOTE_DELETE | NOTE_RENAME | NOTE_REVOKE)
        guard kevent64(queue, &event, 1, nil, 0, 0, nil) == 0 else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        if try databaseLockIsHeld(fd) { throw DatabaseObservationBusy() }
    }
    func checkForWriter() throws {
        for fd in descriptors where try databaseLockIsHeld(fd) { throw DatabaseObservationBusy() }
        var event = kevent64_s()
        var timeout = timespec()
        let count = kevent64(queue, nil, 0, &event, 1, 0, &timeout)
        guard count >= 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        guard count == 0, absent.allSatisfy(entryIsMissing) else { throw DatabaseObservationBusy() }
    }
    let result = Result { try body(checkForWriter) }
    try checkForWriter()
    return try result.get()
}

func databaseOperationIsActive(_ file: URL) throws -> Bool {
    let fd = open(file.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
    if fd < 0, errno == ENOENT { return false }
    guard fd >= 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
    defer { close(fd) }
    return try databaseLockIsHeld(fd)
}

func requireDatabasePeer(_ url: URL, process: ProcessIdentity) throws {
    let endpoint = Endpoint.unix(url.path)
    let fd = try endpoint.openSocket()
    defer { close(fd) }
    var pid: pid_t = 0
    var size = socklen_t(MemoryLayout.size(ofValue: pid))
    guard fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
    if try endpoint.address({ connect(fd, $0, $1) }) != 0 {
        if [ECONNREFUSED, ENOENT, EAGAIN, ETIMEDOUT].contains(errno) {
            throw MariaDBUnresponsive(message: StoredMessage(DatabaseAdminBlock.databaseUnresponsive.reasonKey))
        }
        throw LocalWebError(StoredMessage("dbAdmin.identity"))
    }
    guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0,
          pid == process.pid, identity(pid) == process else {
        throw LocalWebError(StoredMessage("dbAdmin.identity"))
    }
}

// A Unix socket hard link keeps addressing the original listening vnode, including when a
// supervisor unlinks the normal name and starts another server between two client requests.
struct DatabaseSocketIdentity: Codable, Equatable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int?
    let birthNanoseconds: Int?
    let volumeUUID: UUID?

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFSOCK, info.st_uid == geteuid(),
              let volumeUUID = verifiedVolumeUUID(at: url, for: info) else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        self.volumeUUID = volumeUUID
    }

    func matchesRecordedSocket(_ recorded: Self) -> Bool {
        // Old socket receipts contain no birth time, so they cannot authorize
        // unlinking a socket whose owner is no longer available for verification.
        guard let volumeUUID, let birthSeconds, let birthNanoseconds else { return false }
        return inode == recorded.inode && birthSeconds == recorded.birthSeconds &&
            birthNanoseconds == recorded.birthNanoseconds && volumeUUID == recorded.volumeUUID
    }

    func matchesLiveSocket(_ recorded: Self) -> Bool {
        if recorded.volumeUUID == nil, recorded.birthSeconds == nil, recorded.birthNanoseconds == nil {
            return device == recorded.device && inode == recorded.inode
        }
        return matchesRecordedSocket(recorded)
    }
}

@discardableResult
func pinDatabaseSocket(_ original: URL, at pin: URL, process: ProcessIdentity) throws -> DatabaseSocketIdentity {
    try requireRedminePrivate(original.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
    let originalIdentity = try DatabaseSocketIdentity(original)
    guard link(original.path, pin.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    do {
        guard try DatabaseSocketIdentity(pin) == originalIdentity else { throw CreationMismatch() }
        try requireDatabasePeer(pin, process: process)
        return originalIdentity
    } catch {
        if (try? DatabaseSocketIdentity(pin)) == originalIdentity { try removeIfPresent(pin) }
        throw error
    }
}

func reserveWebPinDirectory(beside socket: URL, nextName: () -> String = { "p" + UUID().uuidString.prefix(4).lowercased() }) throws -> URL {
    let parent = socket.deletingLastPathComponent()
    try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
    for _ in 0..<8 {
        let name = nextName()
        guard matches(name, #"^p[0-9a-f]{4}\z"#) else { throw CreationMismatch() }
        let directory = parent.appending(path: name)
        if mkdir(directory.path, 0o700) == 0 { return directory }
        if errno != EEXIST { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
    throw POSIXError(.EEXIST)
}

private struct TransientPinReceipt: Codable {
    let parent: FolderIdentity
    let directory: FolderIdentity
    let socket: DatabaseSocketIdentity
}

// The directory lock is the lifetime of this operation. It is released even
// if the client exits before its defer, independently of PID reuse.
private func removeTransientPin(_ directory: URL, locked fd: Int32, receipt: TransientPinReceipt) {
    let parent = directory.deletingLastPathComponent()
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_uid == geteuid(), info.st_mode & 0o777 == 0o700,
          let current = try? FolderIdentity(directory), info.st_dev == current.device, info.st_ino == current.inode,
          current == receipt.directory,
          (try? FolderIdentity(parent)) == receipt.parent,
          let names = try? fs.contentsOfDirectory(atPath: directory.path),
          names.contains("owner.json"), Set(names).isSubset(of: ["s", "owner.json"]) else { return }
    if names.contains("s") {
        guard let socket = try? DatabaseSocketIdentity(directory.appending(path: "s")),
              socket.matchesRecordedSocket(receipt.socket),
              unlinkat(fd, "s", 0) == 0 else { return }
    }
    if unlinkat(fd, "owner.json", 0) == 0 { _ = rmdir(directory.path) }
}

private func recoverTransientPins(in parent: URL) throws {
    try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
    for name in try fs.contentsOfDirectory(atPath: parent.path) where matches(name, #"^p[0-9a-f]{4}\z"#) {
        let directory = parent.appending(path: name)
        let file = directory.appending(path: "owner.json")
        guard !entryIsMissing(file) else { continue }
        let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { continue }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0,
              let receipt = try? readRedminePrivateRecord(TransientPinReceipt.self, at: file) else { continue }
        removeTransientPin(directory, locked: fd, receipt: receipt)
    }
}

// The link must be on the socket's filesystem. EXDEV is unverified, never
// grounds for falling back to an unpinned connection.
private func withObservationPin<T>(_ socket: URL, process: ProcessIdentity, _ body: (URL) throws -> T) throws -> T {
    let directory = URL(fileURLWithPath: "/private/tmp/lws-observe-" + UUID().uuidString)
    guard mkdir(directory.path, 0o700) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    let pin = directory.appending(path: "s")
    let result = Result {
        let expected: DatabaseSocketIdentity
        do { expected = try pinDatabaseSocket(socket, at: pin, process: process) }
        catch let error as POSIXError where error.code == .EXDEV {
            throw LocalWebError(StoredMessage("dbAdmin.observe-pin-volume"))
        }
        return try Result { try body(pin) }.finishing {
            guard try DatabaseSocketIdentity(pin) == expected, unlink(pin.path) == 0 else { throw CreationMismatch() }
        }
    }
    return try result.finishing {
        guard rmdir(directory.path) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    }
}

func withDatabaseSocketPin<T>(_ socket: URL, process: ProcessIdentity, observing: Bool = false, _ body: (URL) throws -> T) throws -> T {
    let parent = socket.deletingLastPathComponent()
    if observing { return try withObservationPin(socket, process: process, body) }
    try recoverTransientPins(in: parent)
    let directory = try reserveWebPinDirectory(beside: socket)
    let fd = open(directory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    defer { close(fd) }
    guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
    // Before the receipt is durable there is no socket to recover.
    let directoryID = try FolderIdentity(directory)
    defer { if (try? FolderIdentity(directory)) == directoryID { _ = rmdir(directory.path) } }
    let receipt = try TransientPinReceipt(parent: FolderIdentity(parent), directory: directoryID,
                                          socket: DatabaseSocketIdentity(socket))
    try writeRedminePrivate(JSONEncoder().encode(receipt), to: directory.appending(path: "owner.json"))
    defer { removeTransientPin(directory, locked: fd, receipt: receipt) }
    let pin = directory.appending(path: "s")
    guard try pinDatabaseSocket(socket, at: pin, process: process) == receipt.socket else { throw CreationMismatch() }
    return try body(pin)
}

class DatabaseClientSession {
    let session: Process
    let lostReason: StoredMessage
    let input = Pipe()

    private let output: FileHandle
    private var offset: off_t = 0
    private var child: ProcessIdentity?

    init(client: Process, lostReason: StoredMessage) throws {
        session = client
        self.lostReason = lostReason
        output = try unlinkedFile()
        client.standardInput = input
        client.standardOutput = output
        client.standardError = FileHandle.nullDevice
        try client.run()
        child = identity(client.processIdentifier)
        let fd = input.fileHandleForWriting.fileDescriptor
        guard fcntl(fd, F_SETNOSIGPIPE, 1) == 0, fcntl(fd, F_SETFL, O_NONBLOCK) == 0 else {
            release()
            throw LocalWebError(lostReason)
        }
    }

    func send(_ sql: String) throws {
        guard session.isRunning else { throw LocalWebError(lostReason) }
        try input.fileHandleForWriting.write(contentsOf: Data((sql + "\n").utf8))
    }

    func expect(_ answer: String, seconds: Double, reason: StoredMessage, cancelled: () -> Bool = { false }) throws {
        let expected = Data((answer + "\n").utf8)
        var buffer = Data(count: expected.count)
        var count = 0
        guard eventually(seconds: seconds, {
            if cancelled() || !session.isRunning { return true }
            count = buffer.withUnsafeMutableBytes { pread(output.fileDescriptor, $0.baseAddress, $0.count, offset) }
            return count == expected.count || (count > 0 && buffer.prefix(count).contains(10))
        }), !cancelled(), session.isRunning, count == expected.count, buffer == expected else { throw LocalWebError(reason) }
        offset += off_t(count)
    }

    func release() {
        try? input.fileHandleForWriting.close()
        if !eventually(seconds: 1, { !session.isRunning }), let child {
            _ = signalOwned(child, SIGTERM)
            if !eventually(seconds: 1, { !session.isRunning }) { _ = signalOwned(child, SIGKILL) }
        }
        try? output.close()
    }
}

func requestVerifiedShutdown(_ client: Process, ownershipQuery: String, stillOwned: () throws -> Bool) throws {
    let reason = StoredMessage("redmine.child-shutdown-unverified", "mariadb")
    let session = try DatabaseClientSession(client: client, lostReason: reason)
    defer { session.release() }
    try session.send(ownershipQuery)
    try session.expect("verified", seconds: 4, reason: reason)
    guard try stillOwned() else { throw CreationMismatch() }
    try session.send("SHUTDOWN;")
    // EOF prevents a second command. Only the original server's exit proves shutdown.
}

// The server releases the read lock at EOF, including when the caller exits unexpectedly.
final class MariaDBReadLock: DatabaseClientSession {
    private let token = UUID().uuidString

    init(client: Process, unavailableReason: StoredMessage = StoredMessage("redmine.backup-lock-unavailable"),
         lostReason: StoredMessage = StoredMessage("redmine.backup-lock-lost"), cancelled: () -> Bool = { false }) throws {
        try super.init(client: client, lostReason: lostReason)
        do {
            try send("SET SESSION lock_wait_timeout=12;\nFLUSH TABLES WITH READ LOCK;\nSET @lws_freeze='\(token)';\nSELECT 'locked';")
            try expect("locked", seconds: 15, reason: unavailableReason, cancelled: cancelled)
        } catch { release(); throw error }
    }

    func verify() throws {
        let challenge = UUID().uuidString
        try send("SELECT IF(@lws_freeze='\(token)', '\(challenge)', 'lost');")
        try expect(challenge, seconds: 3, reason: lostReason)
    }

    // The connection owning FTWRL initiates shutdown. A lost session cannot request it.
    func shutdown() throws {
        try verify()
        try send("SHUTDOWN;")
        try input.fileHandleForWriting.close()
        guard eventually(seconds: 10, { !session.isRunning }),
              session.terminationReason == .exit, session.terminationStatus == 0 else { throw LocalWebError(lostReason) }
    }

}

extension LocalStack {
    var databaseRegistrationFile: URL { layout.state.appending(path: ".db-admin-directory.json") }
    var databaseHoldFile: URL { layout.state.appending(path: ".db-admin-hold.json") }
    var databaseGrantScopeFile: URL { layout.state.appending(path: ".db-admin-grants.json") }
    var databaseSaveFile: URL { layout.state.appending(path: ".db-admin-save.json") }

    func withDatabaseStartReservation<T>(_ data: URL, _ body: () throws -> T) throws -> T {
        // Initial installation replaces the data directory. Its parent remains in place
        // for the full install/spawn/ready interval; keep the inode lock as well for aliases.
        let parent = open(data.deletingLastPathComponent().path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard parent >= 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        defer { close(parent) }
        guard flock(parent, LOCK_EX | LOCK_NB) == 0 else { throw LocalWebError(StoredMessage("dbAdmin.maintenance")) }
        let fd = open(data.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { throw LocalWebError(StoredMessage("dbAdmin.maintenance")) }
        var held = stat()
        var current = stat()
        guard fstat(fd, &held) == 0, lstat(data.path, &current) == 0,
              held.st_dev == current.st_dev, held.st_ino == current.st_ino else { throw CreationMismatch() }
        return try body()
    }

    func rememberNormalDatabase(_ database: Database) throws {
        guard entryIsMissing(databaseRegistrationFile) else { return }
        let files = database.layout
        guard (try? requireRedminePrivate(files.state, mode: 0o700, type: S_IFDIR)) != nil,
              let process = owned(readRecord(database.service, files)),
              process.executable == physicalExecutablePath(RedmineSoftware(settings: database.settings).mariaDBServer),
              lw_database_arguments_match(process.pid, "--defaults-file=\(files.maria.path)") != 0,
              (try? requireDatabasePeer(files.socket(database.service), process: process)) != nil else { return }
        // A normal start can establish first trust, never replace an existing registration.
        if entryIsMissing(databaseRegistrationFile) { try registerVerifiedDatabase(database) }
    }

    func registerVerifiedDatabase(_ database: Database, replacing previous: @autoclosure () throws -> FolderIdentity? = nil) throws {
        let current = try DatabaseDirectoryRegistration(layout: layout, settings: database.settings)
        if !entryIsMissing(databaseRegistrationFile) {
            try requireRedminePrivate(databaseRegistrationFile, mode: 0o600, type: S_IFREG)
            let saved = try decode(DatabaseDirectoryRegistration.self, from: databaseRegistrationFile)
            if saved == current { return }
            guard saved.local == current.local, saved.shared == current.shared, saved.data == (try previous()) else {
                throw LocalWebError(StoredMessage("dbAdmin.identity"))
            }
        }
        try writeRedminePrivate(JSONEncoder().encode(current), to: databaseRegistrationFile)
    }

    func requireNoDatabaseLauncher(_ files: Layout, data: URL, socket: URL) throws {
        let paths = [data, files.maria, files.config.appending(path: "my-save.cnf"), files.pid("mariadb"), socket]
        let arguments = paths.map { NSRegularExpression.escapedPattern(for: $0.path) }.joined(separator: "|")
        // Restrict output to PIDs whose DB command line names this private instance. A
        // process may already have exec'd without having opened ibdata1 or the socket yet.
        let pattern = "(^|/)(mariadbd|mysqld)([[:space:]]).*(" + arguments + ")([[:space:]]|/|$)"
        let result = command(URL(fileURLWithPath: "/usr/bin/pgrep"), ["-U", String(geteuid()), "-f", pattern])
        guard result.code == 1, !result.timedOut, result.text.isEmpty else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
    }

    #if DEBUG
    // Only the synthetic matrix substitutes the system-wide open-file scan.
    @TaskLocal static var databaseFileUnused: (@Sendable (URL) -> Bool)?
    #endif

    static func databaseFileIsUnused(_ file: URL) -> Bool {
        #if DEBUG
        if let check = Self.databaseFileUnused { return check(file) }
        #endif
        return lw_database_file_unused(file.path) != 0
    }

    func requireUnusedDatabaseFiles(_ files: Layout, dataDirectory: URL? = nil, socket: URL, retiring: Bool = false) throws {
        let data = dataDirectory ?? files.data
        try Endpoint.unix(socket.path).checkUnused(removeStaleSocket: false)
        try requireNoDatabaseLauncher(files, data: data, socket: socket)
        for name in ["aria_log_control", "ibdata1", "mysql/global_priv.frm", "mysql/global_priv.MAI", "mysql/global_priv.MAD"] {
            let file = data.appending(path: name)
            if retiring && entryIsMissing(file) { continue }
            var info = stat()
            guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(), info.st_size > 0,
                  Self.databaseFileIsUnused(file) else { throw LocalWebError(StoredMessage("dbAdmin.identity")) }
        }
    }

    func observeDatabase(files: Layout, settings: Settings, socket: URL, observing: Bool = false, allowMissingShortDirectory: Bool = false,
                         verifyStopped: () throws -> Void, verifySQL: (URL) throws -> Void) -> DatabaseServiceObservation {
        do {
            let file = files.record("mariadb")
            let record = entryIsMissing(file) ? nil : try decode(ServiceRecord.self, from: file)
            let native = files.pid("mariadb")
            try requireRedminePrivate(files.data, mode: 0o700, type: S_IFDIR)
            if let process = record?.process, checkRecordedProcess(process) == .running {
                guard process.executable == physicalExecutablePath(RedmineSoftware(settings: settings).mariaDBServer),
                      lw_database_arguments_match(process.pid, "--defaults-file=\(files.maria.path)") != 0,
                      record?.dataDirectory == (try FolderIdentity(files.data)) else { return .unknown("dbAdmin.identity") }
                if entryIsMissing(native), record?.transition == .starting { return .unknown("dbAdmin.starting") }
                var pidInfo = stat()
                guard lstat(native.path, &pidInfo) == 0, pidInfo.st_uid == geteuid(), pidInfo.st_mode & S_IFMT == S_IFREG,
                      try String(contentsOf: native, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == String(process.pid)
                else { return .unknown("dbAdmin.identity") }
                try requireRedminePrivate(socket.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
                try requireDatabasePeer(socket, process: process)
                try withDatabaseSocketPin(socket, process: process, observing: observing, verifySQL)
                guard owned(readRecord("mariadb", files)) == process else { return .unknown("dbAdmin.identity") }
                return .init(state: .running, process: process)
            }
            // Keep conflicting and incomplete records for explicit recovery.
            guard record == nil, entryIsMissing(native) else { return .unknown("dbAdmin.identity") }
            try verifyStopped()
            try requireRealDirectory(files.data.appending(path: "mysql"))
            if allowMissingShortDirectory, entryIsMissing(socket.deletingLastPathComponent()) {
                try RedmineContext.requireShortSocketBase()
            } else {
                try requireRedminePrivate(socket.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
            }
            try requireUnusedDatabaseFiles(files, socket: socket)
            return .init(state: .stopped)
        } catch is MariaDBUnresponsive {
            return .init(state: .unverified, reason: DatabaseAdminBlock.databaseUnresponsive.reason)
        } catch {
            return .init(state: .unverified, reason: error.localizedDescription)
        }
    }

    func requireRegisteredDatabase(_ settings: Settings) throws {
        guard !entryIsMissing(databaseRegistrationFile) else {
            throw LocalWebError(StoredMessage("dbAdmin.start-site-first"))
        }
        try requireRedminePrivate(databaseRegistrationFile, mode: 0o600, type: S_IFREG)
        guard try decode(DatabaseDirectoryRegistration.self, from: databaseRegistrationFile) ==
                DatabaseDirectoryRegistration(layout: layout, settings: settings) else {
            throw LocalWebError(StoredMessage("dbAdmin.identity"))
        }
    }

    func databaseSaveRegistrations() throws -> [String: String] {
        let file = entryIsMissing(databaseSaveFile) ? databaseGrantScopeFile : databaseSaveFile
        guard !entryIsMissing(file) else { return [:] }
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        return try decode([String: String].self, from: file)
    }

    func reconcileRemovedDatabaseGrants(_ sites: [Site], settings: Settings, responseRetryDeadline: TimeInterval? = nil) throws {
        guard !entryIsMissing(databaseGrantScopeFile), owned(readRecord("mariadb", layout)) != nil else { return }
        try requireRedminePrivate(databaseGrantScopeFile, mode: 0o600, type: S_IFREG)
        let old = try decode([String: String].self, from: databaseGrantScopeFile)
        let removed = old.keys.filter { schema in
            !sites.contains { $0.kind != .redmine && $0.database == schema && old[schema] == $0.id + ":" + ($0.creationId?.uuidString ?? "") }
        }
        try Database(settings: settings, layout: layout, responseRetryDeadline: responseRetryDeadline).revokeDatabaseAdminScope(removed)
    }

    func acknowledgeDatabaseSaves(_ sites: [Site]) throws -> [String: String] {
        var remaining = try databaseSaveRegistrations()
        for site in sites {
            if let schema = site.database, let creation = site.creationId,
               remaining[schema] == site.id + ":" + creation.uuidString { remaining.removeValue(forKey: schema) }
        }
        if remaining.isEmpty && entryIsMissing(databaseGrantScopeFile) { try removeIfPresent(databaseSaveFile) }
        else { try writeRedminePrivate(JSONEncoder().encode(remaining), to: databaseSaveFile) }
        return remaining
    }

    func hasManagedSaveCandidate(_ site: Site) throws -> Bool {
        guard let schema = site.database, let owner = try databaseSaveRegistrations()[schema] else { return false }
        guard let creation = site.creationId, owner == site.id + ":" + creation.uuidString else { throw CreationMismatch() }
        return true
    }

    func trackWritableDatabases(_ registrations: [String: String]) throws {
        guard !registrations.isEmpty else { return }
        let previous = try databaseSaveRegistrations()
        let next = try previous.merging(registrations) { old, new in
            guard old == new else { throw CreationMismatch() }
            return old
        }
        if next != previous { try writeRedminePrivate(JSONEncoder().encode(next), to: databaseSaveFile) }
    }

    func databaseHold() throws -> DatabaseAdminHold? {
        guard !entryIsMissing(databaseHoldFile) else { return nil }
        try requireRedminePrivate(databaseHoldFile, mode: 0o600, type: S_IFREG)
        return try decode(DatabaseAdminHold.self, from: databaseHoldFile)
    }

    func recoverStoppedAdminStart() throws {
        guard let hold = try databaseHold(),
              let record = readRecord("mariadb", layout), record.databaseAdminIntent == hold.intent,
              let child = record.process, hold.process == nil || hold.process == child,
              record.launchRoot == hold.directory.local, record.dataDirectory == hold.directory.data,
              serviceProcessState(child) == .stopped else { return }
        guard try DatabaseDirectoryRegistration(layout: layout, settings: settings()) == hold.directory else { throw CreationMismatch() }
        try requireRegisteredDatabase(settings())
        let native = layout.pid("mariadb")
        if !entryIsMissing(native) {
            guard canonical(native).path == native.path,
                  try String(contentsOf: native, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines) == String(child.pid)
            else { throw CreationMismatch() }
        }
        try Endpoint.unix(layout.socket("mariadb").path).checkUnused(removeStaleSocket: false)
        try removeIfPresent(native)
        try removeIfPresent(layout.record("mariadb"))
        try removeIfPresent(databaseHoldFile)
    }

    func adminUsers(_ target: String) throws -> [String] {
        var users = try databaseAdminWebUses(target) ? ["phpMyAdmin"] : []
        if target == "stack", try databaseHold() != nil {
            // Mutation callers hold the root lock. Observation keeps stale evidence intact.
            if try databaseServicePermissionsLocked().state == .stopped { try removeIfPresent(databaseHoldFile) }
            else { users.append(coreText("dbAdmin.hold")) }
        }
        if target.hasPrefix("redmine:"), matches(String(target.dropFirst(8)), #"^[a-z][a-z0-9_-]{0,31}\z"#),
           !entryIsMissing(layout.root.appending(path: "redmine/" + String(target.dropFirst(8)) + "/run/db-admin-hold.json")),
           let context = try redmineShutdownContext(String(target.dropFirst(8))),
           let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile) {
            guard hold.creationId == context.creationId else { throw CreationMismatch() }
            users.append(coreText("dbAdmin.hold"))
        }
        return users
    }

    @discardableResult
    func requireRedmineMaintenanceAccess(_ id: String, forQuitSave: Bool = false, launchd: RedmineLaunchd = .live) throws -> RedmineScope? {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw LocalWebError(StoredMessage("redmine.invalid-site-id")) }
        let target = "redmine:" + id
        if forQuitSave { _ = try databaseAdminWebUses(target) }
        else { try requireDatabaseAdminReleased(target) }
        let files = Layout(root: layout.root.appending(path: "redmine/" + id))
        if !entryIsMissing(files.record("mariadb")) || !entryIsMissing(files.pid("mariadb")) {
            guard let context = try redmineShutdownContext(id) else { throw CreationMismatch() }
            if entryIsMissing(context.temporaryBackupDB), try supervisorProcesses(context).isEmpty {
                guard let record = readRecord("mariadb", files), let child = record.process,
                      serviceProcessState(child) == .stopped, entryIsMissing(files.pid("mariadb")) else {
                    throw LocalWebError(StoredMessage("dbAdmin.usage-unverified"))
                }
            }
        }
        if !entryIsMissing(files.root), let context = try redmineShutdownContext(id) {
            let scope = try confirmedRedmineMaintenanceScope(context, allowDatabaseOnly: forQuitSave, forQuit: forQuitSave, launchd: launchd)
            if forQuitSave, let hold = try context.scopeRecord(RedmineDatabaseHold.self, at: context.holdFile) {
                guard let database = try redmineOwnedProcess("mariadb", files: files),
                      hold.matches(context, database: database) else {
                    // Stale holds still use the existing stopped-instance verification.
                    try requireDatabaseAdminReleased(target)
                    return scope
                }
                try requireDatabasePeer(context.databaseSocket, process: database)
            }
            return scope
        }
        return nil
    }

    // Read-only exception for quitting. A system job never becomes a
    // managed stop target, even when it owns a verified DB-only generation.
    func independentDatabaseDaemonForQuit(_ context: RedmineContext, launchd: RedmineLaunchd = .live) throws -> Bool {
        guard let parent = try redmineSupervisor(.daemon, context: context) else { return false }
        // Legacy and starting daemons may have no ACK. A checkpoint from an
        // earlier supervisor does not establish the current daemon's scope.
        if entryIsMissing(context.scopeAck), entryIsMissing(context.holdFile), entryIsMissing(context.recoveredDBIntent) {
            let checkpoint = try? context.scopeRecord(RedmineScopeAcknowledgement.self, at: context.scopeCheckpoint)
            guard checkpoint?.supervisor == parent, checkpoint?.scope == .db else { return false }
        }
        #if DEBUG
        let launchd = Self.quitLaunchd?(context) ?? launchd
        #endif
        do {
            guard try supervisorProcesses(context) == [parent],
                  let ack = try context.acknowledgement(for: parent) else { throw CreationMismatch() }
            if ack.scope == .full { return false }
            let files = context.files
            let receipt = readRecord(RedmineSupervisorMode.daemon.record, files)
            guard receipt?.scopeProtocol == 2, receipt?.transition != .stopping,
                  ack.failure == nil, ack.stopping != true, ack.webClosureUnverified != true,
                  entryIsMissing(context.holdFile), entryIsMissing(context.temporaryBackupDB),
                  entryIsMissing(context.scopeRequest), entryIsMissing(context.scopeAccepted),
                  try context.unresolvedScopeRequest() == nil else { throw CreationMismatch() }
            try context.requireRedmineRegistered()
            try requireNoRedmineRestore(context)
            try requireNoRedmineImport(context.site.id)
            let journal = try RedmineContext.readLocalJournal(files)
            try journal.verifyLocalWorkspace(context)
            guard journal.stage == .complete, let data = journal.dataIdentity, data == (try FolderIdentity(files.data)),
                  try hasRedmineMarker(files.data, journal: journal), try hasRedmineMarker(context.app, journal: journal),
                  physicalExecutablePath(URL(fileURLWithPath: ack.database.executable)) == physicalExecutablePath(RedmineSoftware(settings: context.settings).mariaDBServer),
                  let database = readRecord("mariadb", files), database.dataDirectory == data,
                  database.launchRoot == (try FolderIdentity(files.root)), database.launchParent == parent,
                  database.transition != .stopping else { throw CreationMismatch() }
            try requireServiceOrigin("mariadb", files: files, process: ack.database)
            try verifyClosedRedmineWeb(context)
            try requireDatabasePeer(context.databaseSocket, process: ack.database)
            let file = launchd.daemonFile(context.label)
            let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: file), format: nil)
            guard let fields = plist as? [String: Any], fields["Label"] as? String == context.label,
                  fields["UserName"] as? String == NSUserName(), let arguments = fields["ProgramArguments"] as? [String],
                  Array(arguments.dropFirst()) == supervisorArguments(context, mode: .daemon) else { throw CreationMismatch() }
            try verifyLoadedJob(context, launchd: launchd, domain: "system", file: file, arguments: arguments, parent: parent)
            guard entryIsMissing(context.holdFile), try context.acknowledgement(for: parent) == ack else { throw CreationMismatch() }
            return true
        } catch {
            throw LocalWebError(.joined([StoredMessage("redmine.quit-daemon"), StoredMessage(error)], separator: " "))
        }
    }

    func confirmedRedmineMaintenanceScope(_ context: RedmineContext, allowDatabaseOnly: Bool = false,
                                          forQuit: Bool = false, launchd: RedmineLaunchd = .live) throws -> RedmineScope? {
        if forQuit, try independentDatabaseDaemonForQuit(context, launchd: launchd) { return .db }
        let parents = try supervisorProcesses(context)
        guard entryIsMissing(context.scopeRequest), entryIsMissing(context.scopeAccepted) else {
            throw LocalWebError(StoredMessage("redmine.scope-busy"))
        }
        if let uncertain = try context.unresolvedScopeRequest() {
            throw RedmineScopeUncertain(generation: uncertain.generation)
        }
        if parents.isEmpty {
            guard entryIsMissing(context.scopeAck), try !databaseOperationIsActive(context.supervisorLock),
                  try !agentLoaded(context, launchd: launchd), try !launchd.daemonActive(context) else {
                throw LocalWebError(StoredMessage("redmine.scope-unsupported"))
            }
            return nil
        }
        guard parents.count == 1, let parent = parents.first,
              [RedmineSupervisorMode.direct, .agent, .daemon].contains(where: { mode in
                  let record = readRecord(mode.record, context.files)
                  return record?.process == parent && record?.scopeProtocol == 2
              }), let ack = try context.acknowledgement(for: parent), ack.failure == nil, ack.stopping != true else {
            throw LocalWebError(StoredMessage("redmine.scope-unsupported"))
        }
        if ack.scope == .db {
            guard allowDatabaseOnly, ack.webClosureUnverified != true else {
                throw LocalWebError(StoredMessage("redmine.scope-maintenance"))
            }
            _ = try managedStopExpectation(context, database: ack.database)
        }
        return ack.scope
    }

    func currentAdminUsersForControl(_ target: String) throws -> [String] {
        var users = try adminUsers(target)
        if target.hasPrefix("redmine:"), users.contains(coreText("dbAdmin.hold")),
           let context = try redmineShutdownContext(String(target.dropFirst(8))),
           try redmineDatabasePermissions(target, stopping: context).state == .stopped {
            try retireStoppedRedmineChildren(context)
            users.removeAll { $0 == coreText("dbAdmin.hold") }
        }
        return users
    }

    func requireDatabaseAdminReleased(_ target: String = "stack") throws {
        if target == "stack" { _ = try deliveryPools() }
        let users = try currentAdminUsersForControl(target)
        guard users.isEmpty else { throw LocalWebError(StoredMessage(target == "stack" || users.contains(coreText("dbAdmin.hold")) ? "dbAdmin.release" : "dbAdmin.close-redmine-web", users.joined(separator: ", "))) }
    }

    func stopDatabaseUnlessManaged() throws -> String? {
        let users = try adminUsers("stack")
        if !users.isEmpty { return coreText("dbAdmin.kept", users.joined(separator: ", ")) }
        try stop("mariadb")
        return nil
    }
}
