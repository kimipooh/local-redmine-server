import Darwin
import Foundation

public struct LocalEnvironment: Sendable {
    public struct Pending: Sendable {
        public let folder: URL
        fileprivate let identity: FolderIdentity?

        fileprivate func matches(_ other: Self) -> Bool {
            if let identity, let otherIdentity = other.identity { return identity == otherIdentity }
            return sameFolder(canonical(folder), canonical(other.folder))
        }
    }

    public let current: URL
    public let pendingChoice: Pending?
    public var pending: URL? { pendingChoice?.folder }
    public let usesEnvironmentVariable: Bool
    public let warning: String?
}

public struct LocalEnvironmentPreferences: Sendable {
    public static var defaultHome: URL {
        fs.homeDirectoryForCurrentUser.appending(path: "Documents/LocalRedmine", directoryHint: .isDirectory)
    }

    private let file: URL
    private let defaultHome: URL
    private let environmentHome: URL?
    private let redmineOnly: Bool

    public init(environment: [String: String] = ProcessInfo.processInfo.environment, redmineOnly: Bool = true) {
        let support = fs.homeDirectoryForCurrentUser.appending(path: "Library/Application Support/LocalRedmineServer")
        self.init(file: environment["LOCALREDMINE_PREFERENCES_FILE"].map(Self.fileURL)
                  ?? support.appending(path: "local-environment.json"),
                  defaultHome: Self.defaultHome, environment: environment, redmineOnly: redmineOnly)
    }

    init(file: URL, defaultHome: URL, environment: [String: String] = [:], redmineOnly: Bool = false) {
        self.redmineOnly = redmineOnly
        self.file = file.standardizedFileURL
        self.defaultHome = defaultHome
        environmentHome = environment["LOCALREDMINE_HOME"].map(Self.fileURL)
    }

    // CLI reads committed preferences, without creating files or promoting a pending choice.
    public func resolve(explicitHome: URL? = nil) -> LocalEnvironment {
        if let explicitHome { return selection(explicitHome) }
        if let environmentHome { return selection(environmentHome, overridden: true) }
        do { return try selection(load()) }
        catch { return selection(defaultHome, warning: readWarning(error)) }
    }

    public func prepareForLaunch() -> LocalEnvironment {
        prepareForLaunch(checkProcess: checkRecordedProcess)
    }

    func prepareForLaunch(checkProcess: (ProcessIdentity) -> RecordedProcessState) -> LocalEnvironment {
        let resolved = resolve()
        guard resolved.pending != nil else { return resolved }
        var current = resolved
        do {
            try checkPreferencesLocation(outside: resolved.current)
            return try withPreferencesLock {
                let preferences = try load()
                current = selection(preferences)
                guard let pending = preferences.pending else { return current }
                let stack = LocalStack(home: current.current, redmineOnly: redmineOnly)
                try stack.validateProductHome(allowingEmpty: true)
                return try stack.withServicesStoppedForEnvironmentSwitch(checkProcess: checkProcess) {
                    let (target, _) = try validate(pending, current: stack, expectedIdentity: preferences.pendingIdentity)
                    let committed = Preferences(active: target, pending: nil)
                    try write(committed)
                    return selection(committed)
                }
            }
        } catch {
            return selection(current.current, pending: current.pendingChoice,
                             warning: coreText("environment.switch-deferred", error.localizedDescription))
        }
    }

    @discardableResult
    public func schedule(_ folder: URL, from current: URL) throws -> LocalEnvironment.Pending {
        try checkPreferencesLocation(outside: canonical(current.standardizedFileURL))
        return try withPreferencesLock {
            var preferences = try editablePreferences(from: current)
            let (target, identity) = try validate(folder, current: LocalStack(home: current, redmineOnly: redmineOnly))
            preferences.pending = target
            preferences.pendingIdentity = identity
            try write(preferences)
            return .init(folder: target, identity: identity)
        }
    }

    public enum Cancellation: Sendable {
        case cancelled
        case changed(LocalEnvironment.Pending?)
    }

    public func cancel(_ displayedPending: LocalEnvironment.Pending, from current: URL) throws -> Cancellation {
        try checkPreferencesLocation(outside: canonical(current.standardizedFileURL))
        return try withPreferencesLock {
            var preferences = try load()
            guard let pending = preferences.pendingChoice, pending.matches(displayedPending) else {
                return .changed(preferences.pendingChoice)
            }
            try checkCurrent(current, preferences: preferences)
            preferences.pending = nil
            preferences.pendingIdentity = nil
            try write(preferences)
            return .cancelled
        }
    }

    private struct Preferences: Codable {
        var active: URL? = nil
        var pending: URL? = nil
        var pendingIdentity: FolderIdentity? = nil

        var pendingChoice: LocalEnvironment.Pending? {
            pending.map { .init(folder: $0, identity: pendingIdentity) }
        }
    }

    private func load() throws -> Preferences {
        guard !entryIsMissing(file) else { return Preferences() }
        try requireRegularFile(file)
        let preferences = try decode(Preferences.self, from: file)
        for folder in [preferences.active, preferences.pending].compactMap({ $0 }) {
            guard absoluteLocalURL(folder) else {
                throw LocalWebError(StoredMessage("environment.invalid-preferences"))
            }
        }
        if let active = preferences.active {
            var info = stat()
            let result = stat(active.path, &info)
            if result == 0 ? info.st_mode & S_IFMT != S_IFDIR : errno != ENOENT && errno != ENOTDIR {
                throw LocalWebError(StoredMessage("environment.invalid-active-folder", active.path))
            }
        }
        return preferences
    }

    private func write(_ preferences: Preferences) throws {
        do { try encode(preferences, to: file) }
        catch { throw LocalWebError(StoredMessage("environment.cannot-save-preferences", error.localizedDescription)) }
    }

    private func editablePreferences(from current: URL) throws -> Preferences {
        let preferences = try load()
        try checkCurrent(current, preferences: preferences)
        return preferences
    }

    private func checkCurrent(_ current: URL, preferences: Preferences) throws {
        guard sameFolder(selection(preferences).current, current) else {
            throw LocalWebError(StoredMessage("environment.current-changed"))
        }
    }

    private func withPreferencesLock<T>(_ body: () throws -> T) throws -> T {
        guard environmentHome == nil else { throw LocalWebError(StoredMessage("environment.overridden")) }
        let parent = file.deletingLastPathComponent()
        do { try directory(parent, privateAccess: true) }
        catch { throw LocalWebError(StoredMessage("environment.cannot-save-preferences", error.localizedDescription)) }
        let descriptor = open(file.path + ".lock", O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard descriptor >= 0 else { throw LocalWebError(StoredMessage("environment.cannot-lock-preferences")) }
        defer { close(descriptor) }
        while flock(descriptor, LOCK_EX) != 0 {
            guard errno == EINTR else { throw LocalWebError(StoredMessage("environment.cannot-lock-preferences")) }
        }
        return try body()
    }

    private func selection(_ preferences: Preferences) -> LocalEnvironment {
        selection(preferences.active ?? defaultHome, pending: preferences.pendingChoice)
    }

    private func selection(_ home: URL, pending: LocalEnvironment.Pending? = nil, overridden: Bool = false,
                           warning: String? = nil) -> LocalEnvironment {
        LocalEnvironment(current: canonical(home.standardizedFileURL), pendingChoice: pending,
                         usesEnvironmentVariable: overridden, warning: warning)
    }

    private static func fileURL(_ path: String) -> URL {
        URL(fileURLWithPath: (path as NSString).expandingTildeInPath)
    }

    private func readWarning(_ error: any Error) -> String {
        coreText("environment.using-default", error.localizedDescription)
    }

    private func validate(_ folder: URL, current: LocalStack,
                          expectedIdentity: FolderIdentity? = nil) throws -> (URL, FolderIdentity) {
        let root = URL(fileURLWithPath: canonical(folder.standardizedFileURL).path, isDirectory: true)
        let actualIdentity = try? FolderIdentity(root)
        if let expectedIdentity, actualIdentity != expectedIdentity {
            throw LocalWebError(StoredMessage("environment.pending-folder-changed", folder.path))
        }
        guard let identity = actualIdentity else {
            throw LocalWebError(StoredMessage("environment.folder-required", root.path))
        }
        guard !sameFolder(root, current.home) else {
            throw LocalWebError(StoredMessage("environment.same-folder"))
        }
        guard !overlaps(root, current.home) else {
            throw LocalWebError(StoredMessage("environment.overlapping-environments"))
        }
        try checkPreferencesLocation(outside: root)
        try requireWritableDirectory(root)
        try checkLocalEnvironmentPath(root)
        if redmineOnly { try ProductRoot.validate(root, allowingEmpty: true) }

        if !entryIsMissing(current.layout.settings) {
            try checkSharedRoot(try current.readLocalSettings().sharedRoot, against: root)
        }

        let layout = Layout(root: root)
        let entries: [String]
        do { entries = try fs.contentsOfDirectory(atPath: root.path) }
        catch { throw LocalWebError(StoredMessage("environment.cannot-read-folder", root.path)) }
        let onlyFinderMetadata = entries == [".DS_Store"]
            && (try? requireRegularFile(root.appending(path: ".DS_Store"))) != nil
        if !entries.isEmpty && !onlyFinderMetadata {
            let target = LocalStack(home: root, redmineOnly: redmineOnly)
            let settings: Settings
            do {
                try requireRegularFile(layout.settings)
                settings = try target.readLocalSettings()
            } catch {
                throw LocalWebError(StoredMessage("environment.not-empty-or-initialized", root.path))
            }
            try checkSharedRoot(settings.sharedRoot, against: root)
            for subfolder in [layout.config, layout.data, layout.run, layout.logs, layout.state, layout.staging, layout.backups] {
                try requireWritableDirectory(subfolder)
            }
        }
        // Reserve space for MariaDB, the snapshot server and PHP-FPM series such as 8.6 or 10.10.
        for service in ["mariadb", "dbsave", "php-fpm-10.10"] {
            try Endpoint.unix(layout.socket(service).path).address { _, _ in }
        }
        guard (try? FolderIdentity(root)) == identity else {
            throw LocalWebError(StoredMessage("environment.pending-folder-changed", folder.path))
        }
        return (root, identity)
    }

    private func checkPreferencesLocation(outside root: URL) throws {
        guard !contains(canonical(file.deletingLastPathComponent()), in: root) else {
            throw LocalWebError(StoredMessage("environment.preferences-overlap"))
        }
    }

    private func checkSharedRoot(_ shared: URL, against root: URL) throws {
        guard absoluteLocalURL(shared) else {
            throw LocalWebError(StoredMessage("environment.invalid-shared-folder"))
        }
        guard !overlaps(root, canonical(shared.standardizedFileURL)) else {
            throw LocalWebError(StoredMessage("stack.use-separate-directories-local-root-data-folder"))
        }
    }
}

func checkLocalEnvironmentPath(_ root: URL) throws {
    _ = try configPath(root)
    let library = fs.homeDirectoryForCurrentUser.appending(path: "Library")
    guard !["CloudStorage", "Mobile Documents"].contains(where: {
        inside(root, library.appending(path: $0))
    }) else { throw LocalWebError(StoredMessage("stack.place-local-root-outside-synced-storage")) }
}

private func absoluteLocalURL(_ url: URL) -> Bool {
    url.isFileURL && url.baseURL == nil && url.path.hasPrefix("/")
        && (url.host?.isEmpty != false || url.host == "localhost")
}

func requireRegularFile(_ file: URL) throws {
    var info = stat()
    guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
        throw LocalWebError(StoredMessage("environment.regular-file-required", file.path))
    }
}

private func requireWritableDirectory(_ folder: URL) throws {
    var info = stat()
    guard stat(folder.path, &info) == 0, info.st_mode & 0o222 != 0,
          access(folder.path, W_OK | X_OK) == 0 else {
        throw LocalWebError(StoredMessage("environment.not-writable", folder.path))
    }
}

private func sameFolder(_ lhs: URL, _ rhs: URL) -> Bool {
    if lhs.path == rhs.path { return true }
    guard let lhsIdentity = try? FolderIdentity(lhs) else { return false }
    return lhsIdentity == (try? FolderIdentity(rhs))
}

private func contains(_ folder: URL, in ancestor: URL) -> Bool {
    var child = folder
    while true {
        if sameFolder(child, ancestor) { return true }
        guard child.path != "/" else { return false }
        child.deleteLastPathComponent()
    }
}

private func overlaps(_ lhs: URL, _ rhs: URL) -> Bool {
    contains(lhs, in: rhs) || contains(rhs, in: lhs)
}
