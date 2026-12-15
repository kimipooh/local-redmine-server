import Darwin
import Foundation

public enum RedmineComponentState: String, Codable, Equatable, Sendable {
    case stopped, starting, running, unverified
}

public struct RedmineComponentVersion: Codable, Equatable, Sendable {
    public enum Source: String, Codable, Sendable {
        case inUse, planned, unknown
    }

    public let number: String?
    public let source: Source

    init(_ number: String?, source: Source) {
        self.number = number
        self.source = number == nil ? .unknown : source
    }
}

public struct RedmineComponent: Codable, Equatable, Sendable {
    public let state: RedmineComponentState
    public let version: RedmineComponentVersion
}

public struct RedmineComponents: Codable, Equatable, Sendable {
    public let redmine: RedmineComponentVersion
    public let puma: RedmineComponent
    public let ruby: RedmineComponentVersion
    public let apache: RedmineComponent
    public let mariaDB: RedmineComponent
}

extension LocalStack {
    // Supervisor errors leave the overall state unverified. Only a child
    // confirmed by its own launch record and native PID file can be shown as live.
    public func redmineComponentsForDashboard(id: String, after error: any Error) throws -> RedmineComponents? {
        guard case .joined(let messages, _) = (error as? LocalWebError)?.message,
              case .localized(let key, _) = messages.first,
              key == "redmine.supervisor-ownership-unverified" || key == "redmine.supervisor-record-unverified"
        else { return nil }
        return try redmineComponentsWithoutHealthCheck(id: id, supervisorUnverified: true)
    }

    // The operation poll needs only the component records, without the app health
    // probes or any operation lock. The existing MariaDB observation remains
    // available to DB administration.
    public func redmineComponentsDuringOperation(id: String) throws -> RedmineComponents {
        try redmineComponentsWithoutHealthCheck(id: id, supervisorUnverified: false)
    }

    private func redmineComponentsWithoutHealthCheck(id: String, supervisorUnverified: Bool) throws -> RedmineComponents {
        let (context, _) = try redmineLocalOrRegisteredContext(id)
        let journal = entryIsMissing(context.files.root) ? nil : try RedmineContext.readLocalJournal(context.files)
        let unavailable = try context.unregistrationStatus() != nil || !entryIsMissing(context.restoreJournal)
        return redmineComponents(context, journal: journal, responding: false, active: true, unavailable: unavailable,
                                 supervisorUnverified: supervisorUnverified)
    }
}

private enum RedmineChildObservation {
    case stopped, starting, running(ProcessIdentity), unverified

    var state: RedmineComponentState {
        switch self {
        case .stopped: .stopped
        case .starting: .starting
        case .running: .running
        case .unverified: .unverified
        }
    }

    func version(planned: () -> String?, inUse: (ProcessIdentity) -> String?) -> RedmineComponentVersion {
        switch self {
        case .running(let process): .init(inUse(process), source: .inUse)
        case .stopped: .init(planned(), source: .planned)
        case .starting, .unverified: .init(nil, source: .unknown)
        }
    }
}

func redmineComponents(_ context: RedmineContext, journal: RedmineJournal?,
                       responding: Bool, active: Bool, unavailable: Bool,
                       supervisorUnverified: Bool = false) -> RedmineComponents {
    let software = RedmineSoftware(settings: context.settings)
    let lockfile = context.app.appending(path: "Gemfile.lock")
    func observe(_ service: RedmineService) -> RedmineChildObservation {
        guard !unavailable else { return .unverified }
        let observation = observeRedmineChild(service, context: context, journal: journal)
        if supervisorUnverified && observation.state != .running { return .unverified }
        return observation
    }
    func binary(_ observation: RedmineChildObservation, executable: URL, formula: String) -> RedmineComponentVersion {
        observation.version {
            guard fs.isExecutableFile(atPath: executable.path) else { return nil }
            return redmineCellarVersion(canonical(executable).path, formula: formula)
        } inUse: { process in
            redmineCellarVersion(process.executable, formula: formula)
        }
    }

    let puma = observe(.puma)
    let apache = observe(.apache)
    let mariaDB = observe(.mariadb)
    let version = journal?.version ?? context.site.redmine?.version
    let appVersion: RedmineComponentVersion
    if responding || puma.state == .running {
        appVersion = .init(version, source: .inUse)
    } else if !active && [puma.state, apache.state, mariaDB.state].allSatisfy({ $0 == .stopped }) {
        appVersion = .init(version, source: .planned)
    } else {
        appVersion = .init(nil, source: .unknown)
    }

    let pumaVersion = puma.version {
        guard journal?.stage == .complete else { return nil }
        return redmineLockedPumaVersion(lockfile)
    } inUse: { process in
        redmineLockedPumaVersion(lockfile, processStart: process.start)
    }
    return RedmineComponents(
        redmine: appVersion,
        puma: .init(state: puma.state, version: pumaVersion),
        ruby: binary(puma, executable: software.ruby, formula: "ruby"),
        apache: .init(state: apache.state, version: binary(apache, executable: context.settings.httpd, formula: "httpd")),
        mariaDB: .init(state: mariaDB.state, version: binary(mariaDB,
            executable: software.mariaDBServer, formula: "mariadb@11.8"))
    )
}

// The journal is needed only to identify a running database. Unknown and
// starting children must never count as stopped during quit.
func redmineChildIsStopped(_ service: RedmineService, context: RedmineContext) -> Bool {
    observeRedmineChild(service, context: context, journal: nil).state == .stopped
}

private func observeRedmineChild(_ service: RedmineService, context: RedmineContext,
                                 journal: RedmineJournal?) -> RedmineChildObservation {
    let files = context.files
    let recordFile = files.record(service.rawValue)
    let pidFile = files.pid(service.rawValue)
    let pidFileMissing = entryIsMissing(pidFile)
    guard !entryIsMissing(recordFile) else { return pidFileMissing ? .stopped : .unverified }
    guard let record = readRecord(service.rawValue, files) else {
        return entryIsMissing(recordFile) && entryIsMissing(pidFile) ? .stopped : .unverified
    }
    guard let expected = record.process else { return pidFileMissing ? .stopped : .unverified }

    let pid = (try? String(contentsOf: pidFile, encoding: .utf8))
        .flatMap { Int32($0.trimmingCharacters(in: .whitespacesAndNewlines)) }
    switch checkRecordedProcess(expected) {
    case .unknown:
        return .unverified
    case .stopped:
        // The existing process check also returns stopped for a changed executable.
        // A live PID with the recorded start time still has unresolved ownership.
        if let live = identity(expected.pid) {
            if live.start == expected.start { return .unverified }
        } else if expected.pid > 1, kill(expected.pid, 0) == 0 || errno != ESRCH {
            return .unverified
        }
        return pidFileMissing || pid == expected.pid ? .stopped : .unverified
    case .running:
        // A native PID file ties readiness to this site's configuration.
        // During startup the launch record can precede the native file.
        if service == .mariadb {
            guard let data = record.dataDirectory, data == journal?.dataIdentity,
                  data == (try? FolderIdentity(files.data)) else { return .unverified }
        }
        if pid == expected.pid { return .running(expected) }
        if pidFileMissing && record.transition == .starting { return .starting }
        return .unverified
    }
}

// The resolved Homebrew keg encodes the executable's version. Strip the
// formula revision suffix, which belongs to Homebrew packaging.
func redmineCellarVersion(_ path: String, formula: String) -> String? {
    let components = URL(fileURLWithPath: path).pathComponents
    guard components.count >= 6, components[components.count - 5] == "Cellar",
          components[components.count - 4] == formula, components[components.count - 2] == "bin" else { return nil }
    let version = components[components.count - 3].split(separator: "_", maxSplits: 1).first.map(String.init)
    return version.flatMap { matches($0, #"^[0-9]+(?:\.[0-9]+)+[0-9A-Za-z.+-]*$"#) ? $0 : nil }
}

func redmineLockedPumaVersion(_ lockfile: URL, processStart: UInt64? = nil) -> String? {
    guard let info = try? lockfile.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]),
          info.isRegularFile == true, let size = info.fileSize, size <= 256 * 1024,
          let contents = try? String(contentsOf: lockfile, encoding: .utf8) else { return nil }
    if let processStart {
        // Bundler starts with BUNDLE_FROZEN. A lockfile edit since launch
        // cannot establish which Puma version the live process loaded.
        guard let modified = info.contentModificationDate,
              modified.timeIntervalSince1970 <= Double(processStart) / 1_000_000 else { return nil }
    }
    let versions = Set(contents.split(whereSeparator: \.isNewline).compactMap { line -> String? in
        guard let range = line.range(of: #"^ {4}puma \([0-9]+(?:\.[0-9]+)+(?:[.][0-9A-Za-z]+)*\)$"#,
                                     options: .regularExpression) else { return nil }
        return String(line[range].dropFirst("    puma (".count).dropLast())
    })
    return versions.count == 1 ? versions.first : nil
}
