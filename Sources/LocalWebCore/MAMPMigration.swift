import Darwin
import Foundation

public struct MAMPImportFailure: LocalizedError, Sendable {
    enum Kind: Equatable {
        case compatibility, versionUnavailable, other
    }

    enum Stage {
        case installation, version, pairing, copy, startup, dump, sourceCheck, copyCleanup
        case site(MAMPSiteImportStage)

        var label: String {
            switch self {
            case .installation: coreText("mampMigration.stage.installation")
            case .version: coreText("mampMigration.stage.version")
            case .pairing: coreText("mampMigration.stage.pairing")
            case .copy: coreText("mampMigration.stage.copy")
            case .startup: coreText("mampMigration.stage.startup")
            case .dump: coreText("mampMigration.stage.dump")
            case .sourceCheck: coreText("mampMigration.stage.sourceCheck")
            case .copyCleanup: coreText("mampMigration.stage.copyCleanup")
            case .site(let stage): stage.label
            }
        }
    }

    let kind: Kind
    let stage: Stage
    let version: String?
    let reason: StoredMessage
    var job: URL?
    public internal(set) var requiresDatabaseRestart = false

    public static var title: String { coreText("mampMigration.failure.title") }

    public var body: String {
        var lines: [String] = []
        if let version {
            lines.append(coreText("mampMigration.failure.version", version))
        } else if kind == .versionUnavailable {
            lines.append(coreText("mampMigration.failure.versionUnavailable"))
        }
        lines.append(coreText("mampMigration.failure.stage", stage.label))
        if kind == .compatibility {
            lines.append(coreText("mampMigration.failure.compatibility", LocalStack.version))
        }
        lines.append(reason.display)
        return lines.joined(separator: "\n") + (job.map { coreText("mampSiteImport.migration-job", $0.path) } ?? "")
    }

    public var errorDescription: String? { Self.title + "\n" + body }

    public static func wrapping(_ error: Error, at stage: MAMPSiteImportStage) -> Self {
        if let failure = error as? Self { return failure }
        return Self(kind: .other, stage: .site(stage), version: nil, reason: StoredMessage(error),
                    requiresDatabaseRestart: error is MariaDBRestartRequired)
    }
}

func mampServerVersion(_ output: String) -> String? {
    let pattern = try! NSRegularExpression(
        pattern: #"^(?:[^\r\n]*/)?mysqld[ \t]+Ver[ \t]+([0-9]+\.[0-9]+\.[0-9]+)(?=[ \t-]|$)"#)
    let versions = output.split(whereSeparator: \.isNewline).compactMap { line -> String? in
        guard !line.localizedCaseInsensitiveContains("MariaDB"),
              let banner = pattern.firstMatch(in: String(line), range: NSRange(line.startIndex..., in: line)),
              let version = Range(banner.range(at: 1), in: line) else {
            return nil
        }
        return String(line[version])
    }
    return versions.count == 1 ? versions.first : nil
}

func mampSeriesMatches(_ series: String, version: String) -> Bool {
    let numbers = version.split(separator: ".", omittingEmptySubsequences: false)
    // MAMP uses the same concatenated major/minor suffix for its bin and DB directories.
    return numbers.count == 3 && numbers.allSatisfy { matches(String($0), #"^[0-9]+\z"#) }
        && numbers.prefix(2).joined() == series
}

func mampCompatibilityFailure(_ diagnostics: String) -> Bool {
    // A timeout, an inaccessible file or a generic server error is inconclusive.
    matches(diagnostics, #"(?im)\b(?:invalid MySQL server (?:upgrade|downgrade)|cannot (?:upgrade|downgrade) (?:the )?(?:server|data dictionary)|unsupported (?:redo log format|data dictionary version))\b"#)
        || matches(diagnostics, #"(?im)\bunknown (?:variable|option)\s+['\x22](?:--)?(?:mysqlx|persisted-globals-load|column-statistics)(?:[='\x22])"#)
}

struct MAMPInstallation {
    let root: URL
    let series: String
    let htdocs: URL
    let data: URL
    let mysqlPort: String?
    var mysql: URL { root.appending(path: "Library/bin/mysql\(series)") }
    var server: URL { mysql.appending(path: "bin/mysqld") }

    init() throws {
        let candidates = Discovery.mampRoots().filter {
            fs.fileExists(atPath: $0.appending(path: "MAMP.app").path)
        }
        let preferences = Discovery.mampSettings()
        guard candidates.count == 1, let root = candidates.first,
              let series = preferences.mysqlSeries,
              matches(series, #"^[0-9]+\z"#) else {
            throw LocalWebError(StoredMessage("mampMigration.cannot-identify-mamp-location-or-mysql-series"))
        }
        self.init(root: root, series: series, mysqlPort: preferences.mysqlPort)
    }

    init(root: URL, series: String, mysqlPort: String? = nil) {
        self.root = canonical(root)
        self.series = series
        self.mysqlPort = mysqlPort
        self.htdocs = canonical(root.appending(path: "htdocs"))
        // A relocated db directory is covered by the source snapshot. Its selected
        // mysql<series> entry must itself be a real directory.
        self.data = canonical(root.appending(path: "db")).appending(path: "mysql\(series)")
    }

    func requireBinary(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            let reason = String(cString: strerror(errno))
            throw LocalWebError(StoredMessage("mampMigration.binary-inaccessible", url.path, reason))
        }
        guard info.st_mode & S_IFMT == S_IFREG, inside(canonical(url), root) else {
            throw LocalWebError(StoredMessage("mampMigration.binary-not-regular", url.path))
        }
        guard access(url.path, X_OK) == 0 else {
            throw LocalWebError(StoredMessage("mampMigration.binary-not-executable", url.path))
        }
    }

    func detectServerVersion() throws -> String {
        do { try requireBinary(server) }
        catch {
            throw MAMPImportFailure(kind: .other, stage: .pairing, version: nil, reason: StoredMessage(error))
        }
        let result = command(server, ["--no-defaults", "--version"], captureErrors: false)
        guard result.ok, let version = mampServerVersion(result.text) else {
            throw MAMPImportFailure(kind: .versionUnavailable, stage: .version, version: nil,
                                    reason: StoredMessage("mampMigration.failure.versionOutput", String(result.code)))
        }
        return version
    }

    func verifyComponents(version: String) throws {
        guard mampSeriesMatches(series, version: version) else {
            throw MAMPImportFailure(kind: .compatibility, stage: .pairing, version: version,
                                    reason: StoredMessage("mampMigration.series-mismatch", series, version))
        }
        try requireRealDirectory(data)
        for tool in ["mysql", "mysqldump"] {
            try requireBinary(mysql.appending(path: "bin/" + tool))
        }
    }

    func running() throws -> Bool {
        let ps = URL(fileURLWithPath: "/bin/ps")
        let result = command(ps, ["-axo", "pid=,comm="], timeout: 10)
        // A partial process list cannot establish that MAMP is stopped.
        guard result.ok, result.text.utf8.count < 262_144 else {
            throw LocalWebError(StoredMessage("mampMigration.cannot-check-whether-mamp-running-bin-ps", String(describing: result.code)))
        }
        for line in result.text.split(whereSeparator: \.isNewline) {
            let fields = line.split(maxSplits: 1, whereSeparator: \.isWhitespace)
            guard fields.count == 2, let pid = Int32(fields[0]) else { continue }
            let executable = String(fields[1])
            guard ["mysqld", "mysqld_safe"].contains(URL(fileURLWithPath: executable).lastPathComponent) else { continue }
            if executable.hasPrefix(root.path + "/") || identity(pid)?.executable.hasPrefix(root.path + "/") == true {
                return true
            }
            let args = command(ps, ["-ww", "-p", String(pid), "-o", "args="])
            if !args.ok || args.text.contains(data.path) || args.text.contains(root.path + "/") {
                return true
            }
        }
        return false
    }

    func requireStopped() throws {
        guard try !running() else { throw LocalWebError(StoredMessage("mampMigration.mamp-mysql-running-stop-mysql-mamp-then")) }
    }

    func databaseNames() throws -> [String] {
        try fs.contentsOfDirectory(at: data, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey])
            .filter {
                let flags = try $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                return flags.isDirectory == true && flags.isSymbolicLink != true && !$0.lastPathComponent.hasPrefix("#")
                    && !excludedMAMP($0.lastPathComponent)
            }
            .map { decodeMAMPName($0.lastPathComponent) }.sorted()
    }

    func requireSourceDatabase(_ source: MAMPWordPressConfig) throws {
        let php = root.appending(path: "bin/php/php/bin/php")
        let defaultSocket: String?
        if let host = source.databaseHost, matches(host, #"^localhost(?::[0-9]+)?\z"#) {
            // MAMP selects PHP via symlinks. Check the resolved executable before using it.
            let executable = canonical(php)
            try requireBinary(executable)
            let result = command(php, ["-r", "echo ini_get('mysqli.default_socket');"], timeout: 10, captureErrors: false)
            defaultSocket = result.ok ? result.text : nil
        } else {
            defaultSocket = nil
        }
        try requireMAMPSourceEndpoint(host: source.databaseHost, socket: root.appending(path: "tmp/mysql/mysql.sock").path,
                                      port: mysqlPort, phpDefaultSocket: defaultSocket)
    }
}

func requireMAMPSourceEndpoint(host: String?, socket: String, port: String?, phpDefaultSocket: String?) throws {
    let localSocket = "localhost:" + socket
    let loopback = port.map { "127.0.0.1:" + $0 }
    if let host {
        if host == localSocket || host == loopback { return }
        if matches(host, #"^localhost(?::[0-9]+)?\z"#), phpDefaultSocket == socket { return }
    }
    let expected = [localSocket, loopback].compactMap { $0 }.joined(separator: Localization.listSeparator)
    let actual = host ?? coreText("mampMigration.unknown")
    let effective = host.map { matches($0, #"^localhost(?::[0-9]+)?\z"#) } == true
        ? " (mysqli.default_socket: \(phpDefaultSocket ?? coreText("mampMigration.unknown")))" : ""
    throw LocalWebError(StoredMessage("mampMigration.source-database-host-mismatch", expected, actual + effective))
}

extension Discovery {
    public static func inspectMAMP() throws -> [String] {
        let mamp = try MAMPInstallation()
        try requireRealDirectory(mamp.data)
        let version = (try? mamp.detectServerVersion()) ?? coreText("mampMigration.failure.versionUnavailable")
        var lines = [coreText("mampMigration.mysql-series", mamp.series), coreText("mampMigration.binary", mamp.server.path),
                     coreText("mampMigration.version", version), coreText("mampMigration.data-directory", String(describing: mamp.data.path)),
                     "mysqld: \(try mamp.running() ? coreText("mampMigration.running") : coreText("mampMigration.stopped"))",
                     "DB: \(try mamp.databaseNames().joined(separator: ", "))"]
        let entries = try fs.contentsOfDirectory(at: mamp.htdocs, includingPropertiesForKeys: [.isDirectoryKey])
        for config in [mamp.htdocs.appending(path: "wp-config.php")] + entries
            .filter({ (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true })
            .map({ $0.appending(path: "wp-config.php") }).sorted(by: { $0.path < $1.path }) {
            guard let contents = try? String(contentsOf: config, encoding: .utf8) else { continue }
            func capture(_ regex: String) -> String? {
                guard let pattern = try? NSRegularExpression(pattern: regex),
                      let match = pattern.firstMatch(in: contents, range: NSRange(contents.startIndex..., in: contents)),
                      let range = Range(match.range(at: 1), in: contents) else { return nil }
                return String(contents[range])
            }
            let database = capture(#"(?m)^\s*define\s*\(\s*['"]DB_NAME['"]\s*,\s*['"]([a-zA-Z0-9_-]+)['"]"#) ?? coreText("mampMigration.unknown")
            let prefix = capture(#"(?m)^\s*\$table_prefix\s*=\s*['"]([a-zA-Z0-9_]*)['"]"#) ?? coreText("mampMigration.unknown")
            let multisite = capture(#"(?im)^\s*define\s*\(\s*['"]MULTISITE['"]\s*,\s*(true|false)\b"#)
            let relative = config.path.dropFirst(mamp.htdocs.path.count + 1)
            lines.append("\(relative)  DB=\(database)  prefix=\(prefix)  multisite=\(multisite?.lowercased() == "true" ? coreText("mampMigration.yes") : coreText("mampMigration.no"))")
        }
        return lines
    }
}

func decodeMAMPName(_ name: String) -> String {
    let regex = try! NSRegularExpression(pattern: "@([0-9a-fA-F]{4})")
    var result = name
    for match in regex.matches(in: name, range: NSRange(name.startIndex..., in: name)).reversed() {
        guard let range = Range(match.range, in: result), let digits = Range(match.range(at: 1), in: result),
              let code = UInt32(result[digits], radix: 16), let scalar = UnicodeScalar(code) else { continue }
        result.replaceSubrange(range, with: String(scalar))
    }
    return result
}

private func excludedMAMP(_ name: String) -> Bool {
    name == "__conflict_quarantine__" || name.localizedCaseInsensitiveContains("conflicted copy")
        || name.localizedCaseInsensitiveContains("conflict copy") || name.contains("競合コピー")
}

private struct MAMPFile: Codable, Equatable {
    let root: String
    let path: String
    let size: Int
    let modified: Date
    let kind: String
    let link: String?
}

private func mampSnapshot(_ root: URL, label: String, validatingCopy: Bool = false) throws -> [MAMPFile] {
    var issue: Error?
    let keys: [URLResourceKey] = [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey]
    guard let walker = fs.enumerator(at: root, includingPropertiesForKeys: keys,
                                      errorHandler: { _, error in issue = error; return false }) else {
        throw LocalWebError(StoredMessage("mampMigration.cannot-list-mamp-files"))
    }
    var entries: [MAMPFile] = []
    for case let url as URL in walker {
        if validatingCopy && excludedMAMP(url.lastPathComponent) {
            walker.skipDescendants()
            continue
        }
        let info = try url.resourceValues(forKeys: Set(keys))
        let link = info.isSymbolicLink == true
        let regular = info.isRegularFile == true
        let folder = info.isDirectory == true
        if validatingCopy && (link || (!regular && !folder) || url.pathExtension == "isl") {
            throw LocalWebError(StoredMessage("mampMigration.mamp-data-contains-external-references-or-special"))
        }
        if link { walker.skipDescendants() }
        entries.append(MAMPFile(root: label, path: String(url.path.dropFirst(root.path.count + 1)),
                                size: info.fileSize ?? 0, modified: info.contentModificationDate ?? .distantPast,
                                kind: link ? "link" : (folder ? "directory" : (regular ? "file" : "other")),
                                link: link ? try fs.destinationOfSymbolicLink(atPath: url.path) : nil))
    }
    if let issue { throw issue }
    return entries.sorted { $0.path < $1.path }
}

func makeMAMPDump(_ names: [String], source: MAMPWordPressConfig?, layout: Layout,
                  detectedServer: (installation: MAMPInstallation, version: String)?,
                  jobCreated: (URL) -> Void) throws -> URL {
    var stage = MAMPImportFailure.Stage.installation
    var version = detectedServer?.version
    var migrationJob: URL?
    func contextualize(_ error: Error) -> MAMPImportFailure {
        var failure = (error as? MAMPImportFailure)
            ?? MAMPImportFailure(kind: .other, stage: stage, version: version, reason: StoredMessage(error))
        failure.job = migrationJob
        return failure
    }
    do {
        let mamp = try detectedServer?.installation ?? MAMPInstallation()
        stage = .version
        let detected = try detectedServer?.version ?? mamp.detectServerVersion()
        version = detected

        stage = .pairing
        if detectedServer != nil { try mamp.requireBinary(mamp.server) }
        try mamp.verifyComponents(version: detected)
        try mamp.requireStopped()
        guard !names.isEmpty, Set(names).count == names.count, names.allSatisfy(validDatabase) else {
            throw LocalWebError(StoredMessage("mampMigration.invalid-database-selection"))
        }
        let schemas = try mamp.databaseNames()
        if let source {
            try mamp.requireSourceDatabase(source)
            guard schemas.contains(source.site.database) else {
                let expected = schemas.isEmpty ? "—" : schemas.joined(separator: Localization.listSeparator)
                throw LocalWebError(StoredMessage("mampMigration.source-database-name-mismatch", expected, source.site.database))
            }
        }
        guard Set(names).isSubset(of: schemas) else {
            let missing = names.filter { !schemas.contains($0) }.joined(separator: Localization.listSeparator)
            throw LocalWebError(StoredMessage("mampMigration.database-not-found", missing))
        }

        stage = .copy
        let stamp = ISO8601DateFormatter().string(from: Date()).replacingOccurrences(of: ":", with: "")
        let job = layout.root.appending(path: "migration/mamp-\(stamp)-\(UUID().uuidString.prefix(8))")
        let copy = job.appending(path: "datadir")
        let original = job.appending(path: "original")
        try requireRealDirectory(job.deletingLastPathComponent(), mayBeMissing: true)
        try directory(original, privateAccess: true)
        migrationJob = job
        jobCreated(job)
        try directory(copy, privateAccess: true)
        func sourceSnapshot() throws -> [MAMPFile] {
            let source = canonical(mamp.root.appending(path: "db")).deletingLastPathComponent()
            return try mampSnapshot(mamp.root, label: "MAMP") + mampSnapshot(source, label: "MAMP data")
        }

        stage = .sourceCheck
        let before = try sourceSnapshot()
        try encode(before, to: job.appending(path: "source-before.json"))

        stage = .copy
        let outcome = Result<Void, Error> {
            let expected = try mampSnapshot(mamp.data, label: "mysql", validatingCopy: true)
            for entry in expected {
                let destination = copy.appending(path: entry.path)
                if entry.kind == "directory" {
                    try directory(destination, privateAccess: true)
                } else {
                    let source = mamp.data.appending(path: entry.path)
                    try fs.copyItem(at: source, to: destination)
                }
            }
            let actual = try mampSnapshot(copy, label: "mysql", validatingCopy: true)
            guard expected.filter({ $0.kind == "file" }) == actual.filter({ $0.kind == "file" }) else {
                throw LocalWebError(StoredMessage("mampMigration.cannot-copy-verify-mamp-data"))
            }

            try mamp.requireStopped()
            stage = .startup
            try withMAMPCopy(mamp, data: copy, job: job, layout: layout, version: detected) { mysql in
                stage = .dump
                var checksums: [String] = []
                for name in names {
                    let sql = original.appending(path: "\(name).sql")
                    let result = mysql.run("mysqldump", ["--single-transaction", "--no-tablespaces", "--set-gtid-purged=OFF",
                        "--column-statistics=0", "--hex-blob", "--routines", "--triggers", "--events", "--", name], output: sql)
                    guard result.ok else {
                        throw MAMPImportFailure(kind: mampCompatibilityFailure(result.text) ? .compatibility : .other,
                                                stage: .dump, version: detected,
                                                reason: StoredMessage("mampMigration.mysqldump-failed-exit-code", name, String(result.code)))
                    }
                    try checkDumpTrailer(sql)
                    guard chmod(sql.path, 0o400) == 0 else { throw LocalWebError(StoredMessage("mampMigration.cannot-make-original-dump-read-only")) }
                    checksums.append("\(try fileDigest(sql).sha256)  \(sql.lastPathComponent)")
                    let snapshot = try schemaSnapshot(name) { try mysql.query($0) }
                    try encode(snapshot, to: job.appending(path: "\(name)-mysql.json"))
                }
                let sums = original.appending(path: "SHA256SUMS")
                try save(checksums.joined(separator: "\n") + "\n", to: sums)
                guard chmod(sums.path, 0o400) == 0 else { throw LocalWebError(StoredMessage("mampMigration.cannot-make-sha-256-record-read-only")) }
            }
        }.mapError(contextualize)

        stage = .sourceCheck
        let after = try sourceSnapshot()
        try encode(after, to: job.appending(path: "source-after.json"))
        guard before == after else {
            throw LocalWebError(StoredMessage("mampMigration.original-mamp-metadata-changed", job.path))
        }
        try outcome.get()
        try save(coreText("mampMigration.mamp-migration-record-original-paths-types-sizes", String(before.count)),
                 to: job.appending(path: "NOTES.md"))
        return job
    } catch {
        throw contextualize(error)
    }
}

private struct CopiedMySQL {
    let bin: URL
    let socket: URL
    let environment: [String: String]

    func run(_ program: String, _ args: [String], input: String = "", output: URL? = nil) -> CommandResult {
        command(bin.appending(path: program), ["--no-defaults", "--protocol=socket", "--socket=\(socket.path)",
            "--user=root"] + args, input: input, environment: environment, timeout: 180, outputFile: output)
    }

    func query(_ sql: String) throws -> [String] {
        let result = run("mysql", ["--batch", "--skip-column-names", "--local-infile=0"], input: sql + ";")
        guard result.ok, result.text.utf8.count < 262_144 else { throw LocalWebError(StoredMessage("mampMigration.cannot-retrieve-mysql-schema")) }
        return result.text.split(whereSeparator: \.isNewline).map(String.init)
    }
}

private func withMAMPCopy(_ mamp: MAMPInstallation, data: URL, job: URL, layout: Layout,
                          version: String, _ body: (CopiedMySQL) throws -> Void) throws {
    let service = "mamp-copy"
    let socket = layout.socket(service)
    try Endpoint.unix(socket.path).checkUnused()
    guard owned(readRecord(service, layout)) == nil else { throw LocalWebError(StoredMessage("mampMigration.mysql-still-running-previous-copy")) }
    var env = commandEnvironment
    env["HOME"] = job.path
    env["TMPDIR"] = job.path
    let bin = mamp.mysql.appending(path: "bin")
    let mysql = CopiedMySQL(bin: bin, socket: socket, environment: env)
    let errorLog = job.appending(path: "mysql.log")
    let writePaths = try [job, socket, URL(fileURLWithPath: socket.path + ".lock"),
                          layout.pid(service), URL(fileURLWithPath: "/dev/null")]
        .enumerated().map { index, path in "(\(index == 0 ? "subpath" : "literal") \(try configPath(path)))" }
        .joined(separator: " ")
    let profile = "(version 1) (allow default) (deny file-write*) (allow file-write* \(writePaths))"
    try spawn(service, executable: bin.appending(path: "mysqld"), arguments: [
        "--no-defaults", "--basedir=\(mamp.mysql.path)", "--datadir=\(data.path)", "--socket=\(socket.path)",
        "--pid-file=\(layout.pid(service).path)", "--skip-networking", "--mysqlx=OFF", "--skip-grant-tables",
        "--skip-log-bin", "--persisted-globals-load=OFF", "--skip-ssl", "--event-scheduler=OFF",
        "--local-infile=0", "--secure-file-priv=NULL", "--tmpdir=\(job.path)",
        "--log-error=\(errorLog.path)",
    ], layout: layout, environment: env,
       launcher: (URL(fileURLWithPath: "/usr/bin/sandbox-exec"), ["-p", profile]))
    let outcome = Result {
        guard eventually(seconds: 15, {
            owned(readRecord(service, layout)) != nil && (try? mysql.query("SELECT 1")) == ["1"]
        }) else {
            let incompatible = mampCompatibilityFailure(mampStartupDiagnostics(errorLog))
            throw MAMPImportFailure(kind: incompatible ? .compatibility : .other, stage: .startup, version: version,
                                    reason: StoredMessage("mampMigration.cannot-start-mysql-copy-see-mysql-log"))
        }
        try body(mysql)
    }
    do {
        if let process = owned(readRecord(service, layout)) {
            _ = signalOwned(process, SIGTERM)
            guard eventually(seconds: 30, { identity(process.pid) != process }) else {
                throw LocalWebError(StoredMessage("mampMigration.cannot-confirm-that-mysql-copy-stopped"))
            }
        }
        try removeIfPresent(layout.record(service))
    } catch {
        throw MAMPImportFailure(kind: .other, stage: .copyCleanup, version: version, reason: StoredMessage(error))
    }
    try outcome.get()
}

private func mampStartupDiagnostics(_ log: URL) -> String {
    let fd = open(log.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0 else { return "" }
    let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { try? file.close() }
    var info = stat()
    guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return "" }
    let limit = 262_144
    do {
        try file.seek(toOffset: UInt64(max(0, info.st_size - off_t(limit))))
        return String(decoding: try file.read(upToCount: limit) ?? Data(), as: UTF8.self)
    } catch { return "" }
}
