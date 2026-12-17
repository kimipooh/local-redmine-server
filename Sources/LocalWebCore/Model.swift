import Foundation
import Darwin

struct LocalWebError: MessageError {
    let message: StoredMessage
    let measurement: RedmineArchiveMeasurement?
    init(_ message: StoredMessage, measurement: RedmineArchiveMeasurement? = nil) {
        self.message = message
        self.measurement = measurement
    }
    init(_ text: String) { self.init(.text(text)) }
}

var fs: FileManager { FileManager.default }

func canonical(_ url: URL) -> URL {
    if fs.fileExists(atPath: url.path) { return url.resolvingSymlinksInPath().standardizedFileURL }
    guard url.path != "/" else { return url }
    return canonical(url.deletingLastPathComponent()).appending(path: url.lastPathComponent)
}

func inside(_ url: URL, _ parent: URL) -> Bool {
    url.path == parent.path || url.path.hasPrefix(parent.path + "/")
}

func directory(_ url: URL, privateAccess: Bool = false) throws {
    try fs.createDirectory(at: url, withIntermediateDirectories: true,
                           attributes: privateAccess ? [.posixPermissions: 0o700] : nil)
}

func save(_ content: String, to url: URL) throws {
    try Data(content.utf8).write(to: url, options: .atomic)
}

func encode<T: Encodable>(_ value: T, to url: URL) throws {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
    try encoder.encode(value).write(to: url, options: .atomic)
}

func decode<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
    try JSONDecoder().decode(type, from: Data(contentsOf: url))
}

func entryIsMissing(_ url: URL) -> Bool {
    var info = stat()
    return lstat(url.path, &info) == -1 && errno == ENOENT
}

func removeIfPresent(_ url: URL) throws {
    if entryIsMissing(url) { return }
    do { try fs.removeItem(at: url) }
    catch { if !entryIsMissing(url) { throw error } }
}

func randomSecret() -> String {
    var generator = SystemRandomNumberGenerator()
    return (0..<32).map { _ in String(format: "%02x", generator.next() as UInt8) }.joined()
}

func matches(_ text: String, _ pattern: String) -> Bool {
    text.range(of: pattern, options: .regularExpression) != nil
}

struct Layout: Sendable {
    let root: URL
    var config: URL { root.appending(path: "config") }
    var run: URL { root.appending(path: "run") }
    var logs: URL { root.appending(path: "logs") }
    var data: URL { root.appending(path: "mariadb") }
    var settings: URL { config.appending(path: "local.json") }
    var nonce: URL { run.appending(path: "apache-nonce") }
    var health: URL { run.appending(path: "health") }
    var apache: URL { config.appending(path: "httpd.conf") }
    var maria: URL { config.appending(path: "my.cnf") }
    var account: URL { config.appending(path: "accounts.json") }
    var state: URL { root.appending(path: "state") }
    var staging: URL { root.appending(path: "dumps-staging") }
    var backups: URL { root.appending(path: "backups") }

    func socket(_ service: String) -> URL { run.appending(path: "\(service).sock") }
    func record(_ service: String) -> URL { run.appending(path: "\(service).json") }
    func log(_ service: String) -> URL { logs.appending(path: "\(service).log") }
    func pid(_ service: String) -> URL { run.appending(path: "\(service).pid") }
}

struct Settings: Codable, Equatable, Sendable {
    let sharedRoot: URL
    let brewPrefix: URL
    let sitePort: UInt16
    let healthPort: UInt16
    var htdocs: URL { sharedRoot.appending(path: "htdocs") }
    var sites: URL { sharedRoot.appending(path: "sites.json") }
    var dumps: URL { sharedRoot.appending(path: "db-dumps") }
    var redmineBackups: URL { sharedRoot.appending(path: "redmine-backups") }
    var legacyRedmineBackups: URL { dumps.appending(path: ".redmine") }
    func formula(_ name: String) -> URL { brewPrefix.appending(path: "opt/\(name)") }
    var httpd: URL { formula("httpd").appending(path: "bin/httpd") }
    var maria: URL { formula("mariadb@11.8") }
    var client: URL { maria.appending(path: "bin/mariadb") }
}

public enum SiteKind: String, Codable, Sendable {
    case staticSite = "static"
    case php, wordpress, redmine
}

struct FolderIdentity: Codable, Equatable, Sendable {
    let device: Int32
    let inode: UInt64
    let birthSeconds: Int
    let birthNanoseconds: Int
    let volumeUUID: UUID?
    #if DEBUG
    @TaskLocal static var missingVolumeUUID = false
    #endif

    init(_ url: URL) throws {
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFDIR,
              let volumeUUID = verifiedVolumeUUID(at: url, for: info) else {
            throw LocalWebError(StoredMessage("model.cannot-verify-folder-s-identity"))
        }
        device = info.st_dev
        inode = info.st_ino
        birthSeconds = info.st_birthtimespec.tv_sec
        birthNanoseconds = info.st_birthtimespec.tv_nsec
        self.volumeUUID = volumeUUID
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        guard lhs.inode == rhs.inode, lhs.birthSeconds == rhs.birthSeconds,
              lhs.birthNanoseconds == rhs.birthNanoseconds else { return false }
        // Only decoded legacy records can lack a volume UUID. This compatibility
        // match is not transitive across records from different volumes.
        guard let lhsVolume = lhs.volumeUUID, let rhsVolume = rhs.volumeUUID else { return true }
        return lhsVolume == rhsVolume
    }
}

func verifiedVolumeUUID(at url: URL, for info: stat) -> UUID? {
    #if DEBUG
    if FolderIdentity.missingVolumeUUID { return nil }
    #endif
    // A fresh URL avoids cached resource values from an earlier mount.
    let path = URL(fileURLWithPath: url.path)
    guard let values = try? path.resourceValues(forKeys: [.volumeUUIDStringKey]),
          let uuid = values.volumeUUIDString.flatMap(UUID.init(uuidString:)) else { return nil }
    var current = stat()
    guard lstat(path.path, &current) == 0, current.st_dev == info.st_dev, current.st_ino == info.st_ino,
          current.st_birthtimespec.tv_sec == info.st_birthtimespec.tv_sec,
          current.st_birthtimespec.tv_nsec == info.st_birthtimespec.tv_nsec else { return nil }
    return uuid
}

// A rename never recursively deletes files added while cleanup is running.
func preserveFailedFolder(_ url: URL, at recovery: URL) throws -> String {
    if renamex_np(url.path, recovery.path, UInt32(RENAME_EXCL)) == 0 { return recovery.path }
    guard errno == EXDEV else { throw LocalWebError(StoredMessage("model.cannot-archive-folder", String(describing: url.path))) }
    var trashed: NSURL?
    try fs.trashItem(at: url, resultingItemURL: &trashed)
    return (trashed as URL?)?.path ?? coreText("model.trash")
}

func removeEmptyDirectory(_ url: URL) throws {
    if rmdir(url.path) != 0, errno != ENOENT, errno != ENOTEMPTY {
        throw LocalWebError(StoredMessage("model.cannot-remove-empty-folder", String(describing: url.path)))
    }
}

struct Site: Codable, Equatable, Sendable {
    let id: String
    let name: String
    let path: String
    let kind: SiteKind
    let database: String?
    var php: String?
    var multisiteDomain: String? = nil
    var createdFolder: Bool? = nil
    var folderIdentity: FolderIdentity? = nil

    var creationId: UUID?
    var creationOrigin: String?
    var redmine: RedmineRegistration? = nil
    var redmineTrial: RedmineTrial? = nil

    var isLegacyCreation: Bool { creationId == nil || creationOrigin == "legacy" }

    func accepts(_ identity: UUID?) -> Bool {
        identity.map { $0 == creationId } ?? isLegacyCreation
    }

    func ownsFolder(_ folder: URL) -> Bool {
        ownsFolder(identity: try? FolderIdentity(folder))
    }

    func ownsFolder(identity: FolderIdentity?) -> Bool {
        guard createdFolder == true, let current = identity else { return false }
        return folderIdentity == nil || current == folderIdentity
    }

    var multisitePort: UInt16? {
        guard let multisiteDomain, multisiteDomain.hasPrefix("localhost:"),
              let port = UInt16(multisiteDomain.dropFirst("localhost:".count)), port >= 1024,
              multisiteDomain == "localhost:\(port)" else { return nil }
        return port
    }

    func multisitePortIssue(in settings: Settings) -> String? {
        guard let port = multisitePort, port != settings.sitePort else { return nil }
        return coreText("model.saved-multisite-domain-localhost-does-not-match", String(describing: port), String(describing: settings.sitePort))
    }

    func isSingleFile(in settings: Settings) -> Bool {
        guard !path.contains("/"), path.hasSuffix(".php"), kind == .php else { return false }
        return (try? settings.htdocs.appending(path: path).resourceValues(forKeys: [.isRegularFileKey]))?.isRegularFile == true
    }

    func webPath(in settings: Settings) -> String {
        "/\(path)" + (isSingleFile(in: settings) ? "" : "/")
    }

    var folderPathComponents: [Substring]? {
        let components = path.split(separator: "/", omittingEmptySubsequences: false)
        return components.allSatisfy { matches(String($0), #"^[A-Za-z0-9_-][A-Za-z0-9._-]*\z"#) } ? components : nil
    }

    func validate(in settings: Settings) throws {
        if kind == .redmine {
            guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#), path == id,
                  !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  database.map(validDatabase) == true, creationId != nil, !isLegacyCreation,
                  php == nil, multisiteDomain == nil, createdFolder == nil, folderIdentity == nil,
                  redmine?.distribution != nil else {
                throw LocalWebError(StoredMessage("redmine.invalid-registration", id))
            }
            return
        }
        guard let components = folderPathComponents else {
            throw LocalWebError(StoredMessage("model.invalid-site-folder-path", id, path))
        }
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#),
              (kind == .staticSite ? php == nil && database == nil : php.map(validSeries) == true),
              multisiteDomain == nil || (kind == .wordpress && database != nil && multisitePort != nil),
              !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              redmine == nil, database.map(validDatabase) ?? true else {
            throw LocalWebError(StoredMessage("model.invalid-site-definition", String(describing: id)))
        }
        let invalidPath = LocalWebError(StoredMessage("model.site-root-cannot-be-symbolic-link", id))
        var location = settings.htdocs.standardizedFileURL
        guard canonical(location).path == location.path else { throw invalidPath }
        // On a case-insensitive volume, canonical() can change the spelling
        // without traversing a symlink. Check each registered component directly.
        for component in components {
            location.append(path: String(component))
            var info = stat()
            if lstat(location.path, &info) == -1 {
                if errno == ENOENT { break }
                throw invalidPath
            }
            guard info.st_mode & S_IFMT != S_IFLNK else { throw invalidPath }
        }
    }
}

func validSeries(_ value: String) -> Bool { matches(value, #"^[0-9]+\.[0-9]+\z"#) }

func validDatabase(_ value: String) -> Bool {
    matches(value, #"^[a-z][a-z0-9_-]{0,63}\z"#)
        && !["mysql", "information_schema", "performance_schema", "sys", "test",
             "lw_admin", "lw_monitor", NSUserName().lowercased(), "root"].contains(value)
}

func checkedSites(_ sites: [Site], in settings: Settings, allowSharedDatabase: Bool = false) throws -> [Site] {
    var ids = Set<String>()
    var paths: [(path: String, id: String)] = []
    var databases = Set<String>()
    for site in sites {
        try site.validate(in: settings)
        let path = site.path.lowercased()
        guard ids.insert(site.id).inserted else {
            throw LocalWebError(StoredMessage("model.site-id-or-path-duplicated-or-one", String(describing: site.id)))
        }
        if site.kind == .redmine { continue }
        if let peer = paths.first(where: { $0.path == path || $0.path.hasPrefix(path + "/") || path.hasPrefix($0.path + "/") }) {
            throw LocalWebError(StoredMessage("model.site-path-overlaps-another-site", site.id, site.path, peer.id))
        }
        paths.append((path, site.id))
        if !allowSharedDatabase, let name = site.database, !databases.insert(name).inserted {
            throw LocalWebError(StoredMessage("model.duplicate-database-name", String(describing: site.id)))
        }
    }
    return sites
}

struct Accounts: Codable, Sendable {
    let admin: String
    let monitor: String
    var sites: [String: String]
}

struct ProcessIdentity: Codable, Hashable, Sendable {
    let pid: Int32
    let start: UInt64
    let executable: String
}

struct ServiceRecord: Codable, Sendable {
    var process: ProcessIdentity?
    var transition: ServiceState?
    var error: String?
    var dataDirectory: FolderIdentity?
    var databaseAdminIntent: UUID?
    var scopeProtocol: Int?
    // The spawn intent is consumed on acceptance. Keep its ID for crash recovery only.
    var acceptedGeneration: UUID?
    var launchRoot: FolderIdentity?
    var launchParent: ProcessIdentity?
    var errorMessage: StoredMessage?
}

public enum ServiceState: String, Codable, Sendable {
    // These are wire values in service records and localredmine status --json.
    case stopped = "停止中"
    case starting = "起動中"
    case running = "稼働中"
    case unresponsive = "応答なし"
    case failed = "起動失敗"
    case stopping = "停止処理中"

    public var label: String {
        switch self {
        case .stopped: coreText("services.state.stopped")
        case .starting: coreText("services.state.starting")
        case .running: coreText("services.state.running")
        case .unresponsive: coreText("services.state.unresponsive")
        case .failed: coreText("services.state.failed")
        case .stopping: coreText("services.state.stopping")
        }
    }
}

public struct ServiceStatus: Codable, Sendable {
    public let service: String
    public let state: ServiceState
    public let alive: Bool
    public let responding: Bool
    public let pid: Int32?
    public let checkedAt: Date
    public let error: String?
}

public struct SiteStatus: Codable, Sendable {
    public let id: String
    public let php: String?
    public let version: String?
    public let error: String?
    public var requiresReview: Bool? = nil
    public var pageCheckPending: Bool? = nil

    func withPageResponse(_ response: PageResponse?) -> Self {
        guard let response else { return self }
        return Self(id: id, php: php, version: version, error: response.problem ?? error,
                    requiresReview: requiresReview, pageCheckPending: response == .checking ? true : nil)
    }
}

public enum StackMode: String, Codable, CaseIterable, Sendable {
    case site, apache, apachePHP = "apache-php"
}

public struct HtdocsStartBlocked: LocalizedError, Sendable {
    public let sites: [String]

    public var errorDescription: String? {
        coreText("model.some-sites-are-published-use-stop-save", String(describing: sites.joined(separator: Localization.listSeparator)))
    }
}

public struct StackStatus: Codable, Sendable {
    public let services: [ServiceStatus]
    public internal(set) var sites: [SiteStatus]
    public let mode: StackMode
    public let php: String?
    public var redmineImports: [RedmineImportProgress]? = nil
    public var redmineUnregistrations: [String: RedmineUnregistrationStatus]? = nil
}

struct CreationMismatch: MessageError {
    let message: StoredMessage
    init(_ message: StoredMessage = StoredMessage("model.creation-id-does-not-match-or-origin")) {
        self.message = message
    }
}
