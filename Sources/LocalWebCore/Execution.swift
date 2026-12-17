import Foundation
import Darwin
import CLocalWeb

let commandEnvironment = [
    "PATH": "/usr/bin:/bin:/usr/sbin:/sbin",
    "HOME": FileManager.default.homeDirectoryForCurrentUser.path,
    "LC_ALL": "C",
    "HOMEBREW_NO_AUTO_UPDATE": "1",
    "HOMEBREW_NO_ANALYTICS": "1",
    "PHP_INI_SCAN_DIR": "",
]

#if DEBUG
// Test-only barrier for read-only operations. Includes MariaDB clients and service launches.
enum ExecutionProbe {
    @TaskLocal static var tar: (@Sendable () -> CommandResult)?
    @TaskLocal static var reject: (@Sendable (String) -> Void)?
}
#endif

struct CommandResult {
    let code: Int32
    let text: String
    var timedOut = false
    var cancelled = false
    var signal: Int32?
    var ioError: Int32?
    var ok: Bool { code == 0 && !timedOut && !cancelled && signal == nil }
}

func unlinkedFile() throws -> FileHandle {
    var template = Array(fs.temporaryDirectory.appending(path: "localredmine.XXXXXX").path.utf8CString)
    let fd = mkstemp(&template)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    unlink(&template)
    _ = fcntl(fd, F_SETFD, FD_CLOEXEC)
    return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
}

func command(_ url: URL, _ arguments: [String], input: String = "",
             environment: [String: String] = commandEnvironment, timeout: Double = 4,
             inputFile: URL? = nil, outputFile: URL? = nil, captureErrors: Bool = true,
             discardOutput: Bool = false, workingDirectory: URL? = nil, progressLog: URL? = nil,
             cancelled: () -> Bool = { false }) -> CommandResult {
    #if DEBUG
    if url.path == "/usr/bin/tar", let tar = ExecutionProbe.tar { return tar() }
    if let reject = ExecutionProbe.reject {
        reject(url.lastPathComponent)
        return CommandResult(code: -1, text: "")
    }
    #endif
    do {
        if cancelled() { return CommandResult(code: -1, text: "", cancelled: true) }
        let output = try unlinkedFile()
        defer { try? output.close() }
        let stdin = try inputFile.map(FileHandle.init(forReadingFrom:)) ?? unlinkedFile()
        defer { try? stdin.close() }
        if inputFile == nil {
            try stdin.write(contentsOf: Data(input.utf8))
            try stdin.seek(toOffset: 0)
        }
        let stdout: FileHandle
        if let progressLog {
            let fd = open(progressLog.path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return CommandResult(code: -1, text: "", ioError: errno) }
            stdout = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else if let outputFile {
            let fd = open(outputFile.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { return CommandResult(code: -1, text: "", ioError: errno) }
            stdout = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        } else {
            stdout = output
        }
        defer { if outputFile != nil || progressLog != nil { try? stdout.close() } }
        let process = Process()
        process.executableURL = url
        process.currentDirectoryURL = workingDirectory
        process.arguments = arguments
        process.environment = environment
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = captureErrors && !discardOutput ? (progressLog == nil ? output : stdout) : FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            let failure = error as NSError
            return CommandResult(code: -1, text: coreText("execution.cannot-start-external-command", String(describing: failure.domain), String(describing: failure.code)))
        }
        let child = identity(process.processIdentifier)
        let deadline = ContinuousClock.now + .seconds(timeout)
        while process.isRunning && !cancelled() && ContinuousClock.now < deadline { Thread.sleep(forTimeInterval: 0.02) }
        guard !process.isRunning else {
            let wasCancelled = cancelled()
            if let child {
                if wasCancelled, signalOwned(child, SIGTERM) {
                    _ = eventually(seconds: 2) { !process.isRunning }
                }
                if process.isRunning, signalOwned(child, SIGKILL) { process.waitUntilExit() }
            }
            return CommandResult(code: -1, text: coreText("execution.external-command-timed-out"), timedOut: !wasCancelled, cancelled: wasCancelled)
        }
        try output.seek(toOffset: 0)
        let data = try output.read(upToCount: 262_144) ?? Data()
        return CommandResult(code: process.terminationStatus, text: String(decoding: data, as: UTF8.self),
                             signal: process.terminationReason == .uncaughtSignal ? process.terminationStatus : nil)
    } catch {
        return CommandResult(code: -1, text: "", ioError: (error as? POSIXError)?.code.rawValue)
    }
}

func systemCommand(_ path: String, _ arguments: [String], timeout: Double = 4) -> String {
    let result = command(URL(fileURLWithPath: path), arguments, timeout: timeout)
    return result.ok ? result.text.trimmingCharacters(in: .whitespacesAndNewlines) : ""
}

func identity(_ pid: Int32) -> ProcessIdentity? {
    guard pid > 1 else { return nil }
    var start: UInt64 = 0
    var path = [CChar](repeating: 0, count: Int(LW_MAX_PROCESS_PATH))
    guard lw_identity(pid, &start, &path, UInt32(path.count)) != 0,
          let end = path.firstIndex(of: 0) else { return nil }
    let executable = String(decoding: path[..<end].map { UInt8(bitPattern: $0) }, as: UTF8.self)
    return ProcessIdentity(pid: pid, start: start, executable: executable)
}

func readRecord(_ service: String, _ layout: Layout) -> ServiceRecord? {
    let file = layout.record(service)
    guard !entryIsMissing(file) else { return nil }
    return try? decode(ServiceRecord.self, from: file)
}

func owned(_ record: ServiceRecord?) -> ProcessIdentity? {
    guard let process = record?.process, identity(process.pid) == process else { return nil }
    return process
}

enum RecordedProcessState {
    case stopped, running, unknown
}

func checkRecordedProcess(_ process: ProcessIdentity) -> RecordedProcessState {
    switch lw_check_recorded_process(process.pid, process.start, process.executable) {
    case LW_PROCESS_STOPPED: .stopped
    case LW_PROCESS_RUNNING: .running
    default: .unknown
    }
}

// Used for shutdown. An exec on the same PID and start time cannot prove exit.
func serviceProcessState(_ process: ProcessIdentity) -> RecordedProcessState {
    guard process.pid > 1, process.start > 0 else { return .unknown }
    if let current = identity(process.pid) {
        if current.start != process.start { return .stopped }
        return current == process ? .running : .unknown
    }
    var mib = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process.pid]
    var info = kinfo_proc()
    var size = MemoryLayout<kinfo_proc>.size
    if sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
       info.kp_proc.p_pid == process.pid, info.kp_eproc.e_ucred.cr_uid == geteuid() {
        let time = info.kp_proc.p_un.__p_starttime
        if time.tv_sec > 0, time.tv_usec >= 0, time.tv_usec < 1_000_000 {
            let start = UInt64(time.tv_sec) * 1_000_000 + UInt64(time.tv_usec)
            if start != process.start || info.kp_proc.p_stat == SZOMB { return .stopped }
        }
    }
    return kill(process.pid, 0) == -1 && errno == ESRCH ? .stopped : .unknown
}

// Only designated service children use this reaper. Direct supervisors keep their
// exit status for RedmineDirectChild. Service observers use WNOWAIT or kernel identity.
private func reapServiceOnExit(_ pid: pid_t) {
    let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .global())
    source.setEventHandler {
        // The exit notification can arrive before the child is waitable.
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        source.cancel()
        source.setEventHandler(handler: nil)
    }
    source.activate()
}

func checkRecordedSupervisor(_ process: ProcessIdentity, home: URL, site: String, mode: String) -> RecordedProcessState {
    switch lw_check_recorded_supervisor(process.pid, process.start, process.executable, home.path, site, mode) {
    case LW_PROCESS_STOPPED: .stopped
    case LW_PROCESS_RUNNING: .running
    default: .unknown
    }
}

func changedSupervisorPath(_ process: ProcessIdentity, home: URL, site: String, mode: String) -> String? {
    var path = [CChar](repeating: 0, count: Int(LW_MAX_PROCESS_PATH))
    guard lw_supervisor_changed_path(process.pid, process.start, process.executable, home.path, site, mode,
                                     &path, UInt32(path.count)) != 0 else { return nil }
    return path.withUnsafeBufferPointer { String(validatingCString: $0.baseAddress!) }
}

// Foundation shortens /private/tmp to /tmp. Match the path reported by proc_pidpath.
// Preserve exec's failure for a missing program.
func physicalExecutablePath(_ executable: URL) -> String {
    let path = canonical(executable).path
    guard let resolved = realpath(path, nil) else { return path }
    defer { free(resolved) }
    return String(cString: resolved)
}

@discardableResult
func spawn(_ service: String, executable: URL, arguments: [String], layout: Layout,
           environment: [String: String], launcher: (URL, [String])? = nil,
           dataDirectory: FolderIdentity? = nil, databaseAdminIntent: UUID? = nil, reapOnExit: Bool = false,
           launchParent: ProcessIdentity? = nil) throws -> ProcessIdentity {
    #if DEBUG
    if let reject = ExecutionProbe.reject {
        reject(service)
        throw CreationMismatch()
    }
    #endif
    let executable = URL(fileURLWithPath: physicalExecutablePath(executable))
    let program = launcher?.0 ?? executable
    let prefix = launcher.map { [$0.0.path] + $0.1 } ?? []
    let output = open(layout.log(service).path, O_WRONLY | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard output >= 0 else { throw LocalWebError(StoredMessage("execution.cannot-open-log")) }
    defer { close(output) }
    let argv = (prefix + [executable.path] + arguments).map { strdup($0) } + [nil]
    let envp = environment.map { strdup("\($0.key)=\($0.value)") } + [nil]
    defer { (argv + envp).forEach { free($0) } }

    var gate: Int32 = -1
    let pid = lw_spawn(program.path, argv, envp, layout.root.path, output, &gate)
    guard pid > 1 else { throw LocalWebError(StoredMessage("execution.cannot-create-process")) }
    var released = false
    defer {
        close(gate)
        if !released {
            while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        }
    }
    guard let child = identity(pid) else { throw LocalWebError(StoredMessage("execution.cannot-read-process-start-time")) }
    let expected = ProcessIdentity(pid: pid, start: child.start, executable: executable.path)
    try encode(ServiceRecord(process: expected, transition: .starting, error: nil, dataDirectory: dataDirectory,
                             databaseAdminIntent: databaseAdminIntent, launchRoot: FolderIdentity(layout.root), launchParent: launchParent),
               to: layout.record(service))
    var token: UInt8 = 1
    guard write(gate, &token, 1) == 1 else { throw LocalWebError(StoredMessage("execution.cannot-start-process")) }
    released = true
    if reapOnExit { reapServiceOnExit(pid) }
    return expected
}

func signalOwned(_ process: ProcessIdentity, _ signal: Int32) -> Bool {
    identity(process.pid) == process && kill(process.pid, signal) == 0
}

func requireServiceOrigin(_ service: String, files: Layout, process: ProcessIdentity, adminWeb: Bool = false, receipt: ServiceRecord? = nil) throws {
    let reason = LocalWebError(StoredMessage("stack.foreign-service-record", service))
    try requireRealDirectory(files.root)
    try requireRealDirectory(files.run)
    guard canonical(files.record(service)).path == files.record(service).standardizedFileURL.path,
          let record = readRecord(service, files) ?? (entryIsMissing(files.record(service)) ? receipt : nil),
          owned(record) == process else { throw reason }
    if let root = record.launchRoot, root != (try FolderIdentity(files.root)) { throw reason }
    let valid: Bool
    switch service {
    case "mariadb", "dbsave":
        let config = service == "mariadb" ? files.maria : files.config.appending(path: "my-save.cnf")
        guard lw_database_arguments_match(process.pid, "--defaults-file=\(config.path)") != 0 else { throw reason }
        var data = files.data
        if let directory = record.dataDirectory, try FolderIdentity(data) != directory {
            let journals = try LocalStack(home: files.root).restoreFiles()
            guard journals.problems.isEmpty, let candidate = journals.entries.map({ files.backups.appending(path: $0.record.candidate) })
                .first(where: { (try? FolderIdentity($0)) == directory }) else { throw reason }
            data = candidate
        }
        if record.dataDirectory == nil {
            // Older records lack an inode. A matching argv and a file held open by this
            // exact server establish its current data directory without executing SQL.
            try requireRealDirectory(data)
            let innodb = data.appending(path: "ibdata1")
            var info = stat()
            guard canonical(innodb).path == innodb.path, lstat(innodb.path, &info) == 0,
                  info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid(),
                  lw_process_has_open_file(process.pid, innodb.path) != 0 else { throw reason }
        }
        let lines = try String(contentsOf: config, encoding: .utf8).components(separatedBy: .newlines)
        valid = try lines.filter { $0.hasPrefix("datadir=") } == ["datadir=" + configPath(data)]
    case "apache":
        valid = lw_configuration_arguments_match(process.pid, "-f", files.apache.path) != 0
    default:
        let config = adminWeb ? DatabaseAdminConfiguration(files: files).phpConfig : files.config.appending(path: "\(service).d/pool.conf")
        // PHP-FPM replaces argv with this title after parsing its pool configuration.
        valid = service.hasPrefix("php-fpm") && (lw_configuration_arguments_match(process.pid, "-y", config.path) != 0 ||
            lw_master_title_matches(process.pid, "php-fpm: master process (\(config.path))") != 0)
    }
    guard valid else { throw reason }
}

func eventually(seconds: Double, _ body: () -> Bool) -> Bool {
    let deadline = ContinuousClock.now + .seconds(seconds)
    repeat {
        if body() { return true }
        Thread.sleep(forTimeInterval: 0.075)
    } while ContinuousClock.now < deadline
    return false
}
