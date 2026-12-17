import CryptoKit
import Darwin
import Foundation

enum RedmineRelease {
    static let version = "7.0.4"
    static let sha256 = "0dbe5ecee80f68df2719e4c46f8cc956000c158ef609e56cde408eddeee533a5"
}

struct RedmineRegistration: Codable, Equatable, Sendable {
    var format = 1
    var version = RedmineRelease.version
    var distributionSHA256: String? = nil

    init() {}

    init(_ distribution: RedmineDistribution) {
        version = distribution.version
        distributionSHA256 = distribution.sha256
    }

    var distribution: RedmineDistribution? {
        guard format == 1 else { return nil }
        return RedmineDistribution(recordedVersion: version, sha256: distributionSHA256)
    }
}

public struct RedminePorts: Codable, Equatable, Sendable {
    public let puma: UInt16
    public let web: UInt16
    // Preserved in existing journals and status JSON. The runtime uses puma and web.
    public let databaseAdmin: UInt16

    public init(puma: UInt16, web: UInt16, databaseAdmin: UInt16) {
        self.puma = puma
        self.web = web
        self.databaseAdmin = databaseAdmin
    }

    var all: [UInt16] { [puma, web] }
}

public struct RedmineLAN: Codable, Equatable, Sendable {
    public let address: String
    public let port: UInt16
    public let allowed: [String]

    public init(address: String, port: UInt16, allowed: [String]) throws {
        self.address = address
        self.port = port
        self.allowed = allowed
        try validate()
    }

    public var url: URL? { URL(string: "http://\(host):\(port)/") }

    var host: String { address.contains(":") ? "[\(address)]" : address }

    var hostPattern: String {
        let literal = address.replacingOccurrences(of: ".", with: "[.]")
        return address.contains(":") ? #"\x5b"# + literal + #"\x5d"# : literal
    }

    func validate() throws {
        guard Self.literal(address) != nil, address != "0.0.0.0", address != "::",
              !allowed.isEmpty, allowed.count <= 128, allowed.allSatisfy(Self.validNetwork) else {
            throw LocalWebError(StoredMessage("redmine.lan-input"))
        }
        try validateRedminePorts([port])
    }

    private static func literal(_ value: String) -> (bits: Int, canonical: String)? {
        guard value.utf8.count <= 45, matches(value, #"^[0-9A-Fa-f:.]+\z"#) else { return nil }
        let ipv6 = value.contains(":")
        let family = ipv6 ? AF_INET6 : AF_INET
        var bytes = in6_addr()
        guard inet_pton(family, value, &bytes) == 1 else { return nil }
        var result = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(family, &bytes, &result, socklen_t(result.count)) != nil else { return nil }
        let canonical = String(decoding: result.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
        // One spelling per address also excludes alternate spellings of the wildcard.
        guard value.lowercased() == canonical else { return nil }
        return (ipv6 ? 128 : 32, canonical)
    }

    private static func validNetwork(_ value: String) -> Bool {
        let parts = value.split(separator: "/", omittingEmptySubsequences: false)
        guard let text = parts.first, let address = literal(String(text)), parts.count <= 2 else { return false }
        if parts.count == 1 { return true }
        guard let prefix = Int(parts[1]), String(prefix) == parts[1] else { return false }
        return (0...address.bits).contains(prefix)
    }
}

func validateRedminePorts(_ ports: [UInt16], excluding others: Set<UInt16> = []) throws {
    let reserved: Set<UInt16> = [80, 443, 3306, 8080, 8888, 8889, 9000, 18079, 18080]
    guard ports.allSatisfy({ $0 >= 1024 && !reserved.contains($0) && !others.contains($0) }),
          Set(ports).count == ports.count else {
        throw LocalWebError(StoredMessage("redmine.reserved-ports"))
    }
}

struct RedmineJournal: Codable, Equatable {
    enum Stage: Int, Codable {
        case started, extracted, gems, dataDirectory, database, migrated, complete
    }

    let format: Int
    let site: String
    let creationId: UUID
    let database: String
    let sharedRoot: URL
    let sharedIdentity: FolderIdentity
    let workspace: FolderIdentity
    private(set) var version: String
    private(set) var distributionSHA256: String?
    var distribution: RedmineDistribution? {
        RedmineDistribution(recordedVersion: version, sha256: distributionSHA256)
    }
    var registration: RedmineRegistration? {
        guard let distribution else { return nil }
        var value = RedmineRegistration(distribution)
        value.distributionSHA256 = distributionSHA256
        return value
    }
    private(set) var locale: String
    var token: String
    let ports: RedminePorts
    private var lan: RedmineLAN?
    private var lanSettings: RedmineLANSettings?
    var legacyLAN: RedmineLAN? { lanSettings == nil ? lan : nil }
    var savedLAN: RedmineLANSettings {
        get {
            if let lanSettings { return lanSettings }
            var settings = RedmineLANSettings()
            if let lan {
                settings.enabled = true
                settings.mode = .manual
                settings.manual = lan
            }
            return settings
        }
        set {
            lan = nil
            lanSettings = newValue
        }
    }
    var stage: Stage
    var dataIdentity: FolderIdentity?
    var databaseCreationPending: Bool?
    var restoredGeneration: UUID?
    var installedAt: Date?
    var restoredAt: Date?
    var dataChangedAt: Date { max(installedAt ?? .distantPast, restoredAt ?? .distantPast) }
    var requiresDatabaseCipherKey: Bool?
    var testSite: Bool?

    init(_ context: RedmineContext, ports: RedminePorts, locale: String, restoring original: RedmineJournal? = nil) throws {
        format = 1
        site = context.site.id
        creationId = context.creationId
        database = context.database
        sharedRoot = context.settings.sharedRoot
        if let original {
            guard original.sharedRoot == sharedRoot, original.creationId == creationId, original.site == site,
                  original.database == database, original.stage == .complete else { throw CreationMismatch() }
            sharedIdentity = original.sharedIdentity
            if !entryIsMissing(sharedRoot), try FolderIdentity(sharedRoot) != sharedIdentity { throw CreationMismatch() }
        } else {
            sharedIdentity = try FolderIdentity(sharedRoot)
        }
        workspace = try FolderIdentity(context.files.root)
        guard let release = context.site.redmine?.distribution else { throw CreationMismatch() }
        version = release.version
        distributionSHA256 = context.site.redmine?.distributionSHA256
        self.locale = locale
        token = randomSecret()
        self.ports = ports
        testSite = context.site.redmineTrial == nil ? nil : true
        stage = .started
    }

    func verify(_ context: RedmineContext, locale: String? = nil, restoring original: RedmineJournal? = nil) throws {
        try verifyLocalWorkspace(context)
        guard sharedRoot == context.settings.sharedRoot, locale == nil || locale == self.locale else { throw CreationMismatch() }
        if let original {
            guard original.sharedRoot == sharedRoot, original.sharedIdentity == sharedIdentity,
                  original.creationId == creationId, original.site == site, original.database == database,
                  original.token == token, original.stage == .complete, original.workspace != workspace else { throw CreationMismatch() }
        }
        if original == nil || !entryIsMissing(sharedRoot) {
            guard try FolderIdentity(sharedRoot) == sharedIdentity else { throw CreationMismatch() }
        }
        try savedLAN.validate(ports: ports)
        try validateRedminePorts(ports.all, excluding: [context.settings.sitePort, context.settings.healthPort])
        if let dataIdentity, dataIdentity != (try FolderIdentity(context.files.data)) { throw CreationMismatch() }
        if stage.rawValue >= Stage.dataDirectory.rawValue && dataIdentity == nil { throw CreationMismatch() }
    }

    mutating func useDistribution(_ release: RedmineDistribution) {
        version = release.version
        distributionSHA256 = release.sha256
    }

    func verifyLocalRecord(_ files: Layout, siteID: String) throws {
        guard format == 1, site == siteID, validDatabase(database), distribution != nil,
              workspace == (try FolderIdentity(files.root)),
              matches(token, #"^[0-9a-f]{64}\z"#) else { throw CreationMismatch() }
    }

    func verifyLocalWorkspace(_ context: RedmineContext, alternate: RedmineDistribution? = nil) throws {
        try verifyLocalRecord(context.files, siteID: context.site.id)
        guard creationId == context.creationId, database == context.database,
              distribution == context.site.redmine?.distribution || distribution == alternate else { throw CreationMismatch() }
    }

    mutating func selectLocale(_ requested: String?, beforeDatabaseAt data: URL) throws {
        guard let requested, requested != locale else { return }
        try validateRedmineLocale(requested)
        guard stage.rawValue < Stage.dataDirectory.rawValue, dataIdentity == nil, entryIsMissing(data) else {
            throw CreationMismatch()
        }
        locale = requested
    }
}

public func validateRedmineLocale(_ language: String) throws {
    guard matches(language, #"^[a-z]{2,3}(?:-[a-zA-Z0-9]{2,8}){0,2}\z"#) else {
        throw LocalWebError(StoredMessage("redmine.invalid-locale"))
    }
}

struct RedmineContext {
    let settings: Settings
    let home: URL
    let site: Site
    let creationId: UUID
    let database: String
    let label: String
    let files: Layout
    let socketDirectory: URL
    private let gemRoot: URL?

    init(settings: Settings, site: Site, home: URL, workspace: URL? = nil, gemRoot: URL? = nil) throws {
        guard site.kind == .redmine, let creationId = site.creationId, let database = site.database else {
            throw LocalWebError(StoredMessage("redmine.missing-site"))
        }
        self.settings = settings
        self.home = home
        self.site = site
        self.creationId = creationId
        self.database = database
        label = Self.labelPrefix(home) + site.id
        files = Layout(root: workspace ?? home.appending(path: "redmine/\(site.id)"))
        self.gemRoot = gemRoot
        let local = files.run
        // Keep the legacy cutoff so a running older workspace has the same DB socket path.
        if Self.fitsSocketPath(local.appending(path: "php.sock")) {
            socketDirectory = local
        } else {
            let short = Self.digest("\(workspace?.path ?? home.path)/\(site.id)/\(creationId)")
            socketDirectory = URL(fileURLWithPath: "/private/tmp/lrs-r-\(geteuid())-\(short)")
        }
    }

    static func labelPrefix(_ home: URL) -> String {
        "org.localredmineserver.redmine.\(digest(home.path))."
    }

    private static func digest(_ text: String) -> String {
        SHA256.hash(data: Data(text.utf8)).prefix(12).map { String(format: "%02x", $0) }.joined()
    }

    static func fitsSocketPath(_ socket: URL) -> Bool {
        (try? Endpoint.unix(socket.path).address { _, _ in true }) == true
    }

    var journalFile: URL { files.state.appending(path: "install.json") }
    var pendingCreation: URL { Layout(root: home).state.appending(path: "redmine-creation-\(creationId).pending") }
    var app: URL { files.root.appending(path: "app") }
    var gems: URL { gemRoot ?? files.root.appending(path: "gems") }
    var attachments: URL { files.root.appending(path: "attachments") }
    // Location of a retained copy from older installations.
    var phpMyAdmin: URL { files.root.appending(path: "phpmyadmin") }
    var secrets: URL { files.root.appending(path: "secrets") }
    var appDatabaseUser: String { site.redmineTrial == nil ? "lw_redmine_app" : "lrs_trial_" + site.id }
    var databaseSocket: URL { socketDirectory.appending(path: "db.sock") }
    var activeLANFile: URL { files.run.appending(path: "lan.json") }
    var startupFailureFile: URL { files.state.appending(path: "startup-failure.json") }
    var supervisorLock: URL { files.run.appending(path: ".supervisor.lock") }
    var backupLock: URL { files.run.appending(path: ".backup.lock") }
    var backupRequest: URL { files.run.appending(path: "backup.request") }
    var backupReady: URL { files.run.appending(path: "backup.ready") }
    var backupResumeFailure: URL { files.run.appending(path: "backup.resume-failure") }
    var temporaryBackupDB: URL { files.run.appending(path: "backup.temporary-db") }
    var restoreJournal: URL { files.state.appending(path: "restore.json") }
    var cipherKey: URL { secrets.appending(path: "database-cipher-key") }
    var restoredOptions: URL { secrets.appending(path: "configuration.json") }
    static var agentDirectory: URL { fs.homeDirectoryForCurrentUser.appending(path: "Library/LaunchAgents") }
    var agentFile: URL { Self.agentDirectory.appending(path: "\(label).plist") }

    func journal() throws -> RedmineJournal {
        let journal = try Self.readLocalJournal(files)
        try journal.verify(self)
        return journal
    }

    static func readLocalJournal(_ files: Layout) throws -> RedmineJournal {
        try requireRedminePrivate(files.root, mode: 0o700, type: S_IFDIR)
        try requireRedminePrivate(files.state, mode: 0o700, type: S_IFDIR)
        let file = files.state.appending(path: "install.json")
        try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
        return try decode(RedmineJournal.self, from: file)
    }

    func prepareMissingDatabaseSocketDirectory(_ journal: RedmineJournal) throws {
        guard socketDirectory != files.run, entryIsMissing(socketDirectory) else { return }
        try journal.verifyLocalWorkspace(self)
        guard journal.stage == .complete, journal.dataIdentity == (try FolderIdentity(files.data)),
              try hasRedmineMarker(files.data, journal: journal),
              entryIsMissing(files.record("mariadb")), entryIsMissing(files.pid("mariadb")) else { throw CreationMismatch() }
        try LocalStack(home: home).requireUnusedDatabaseFiles(files, socket: databaseSocket)
        try prepareRuntime()
    }

    static func requireShortSocketBase() throws {
        var parent = stat()
        guard lstat("/private/tmp", &parent) == 0, parent.st_uid == 0,
              parent.st_mode & S_IFMT == S_IFDIR, parent.st_mode & S_ISVTX != 0 else {
            throw LocalWebError(StoredMessage("redmine.socket-parent"))
        }
    }

    func removeShortSocketDirectory() throws {
        guard socketDirectory != files.run, !entryIsMissing(socketDirectory) else { return }
        try requireRedminePrivate(socketDirectory, mode: 0o700, type: S_IFDIR)
        guard rmdir(socketDirectory.path) == 0 else { throw CreationMismatch() }
    }

    func prepareRuntime() throws {
        try requireRedminePrivate(files.run, mode: 0o700, type: S_IFDIR)
        if socketDirectory != files.run {
            try Self.requireShortSocketBase()
            if mkdir(socketDirectory.path, 0o700) != 0 && errno != EEXIST { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try requireRedminePrivate(socketDirectory, mode: 0o700, type: S_IFDIR)
        guard Self.fitsSocketPath(databaseSocket) else {
            throw LocalWebError(StoredMessage("redmine.socket-length"))
        }
    }
}

func requireRedminePrivate(_ path: URL, mode: mode_t, type: mode_t) throws {
    var info = stat()
    guard lstat(path.path, &info) == 0, info.st_uid == geteuid(),
          info.st_mode & S_IFMT == type, info.st_mode & 0o777 == mode else {
        throw LocalWebError(StoredMessage("redmine.file-ownership", path.path))
    }
}

// Never let a directory substituted for a state or runtime file trigger recursive removal.
func removeRedmineRecord(_ file: URL) throws {
    if unlink(file.path) != 0, errno != ENOENT {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

// Place newly generated private files with their final permissions before the atomic rename.
func writeRedminePrivate(_ data: Data, to url: URL, privateParent: Bool = true) throws {
    let parent = url.deletingLastPathComponent()
    // macOS exposes these system directories through fixed aliases at the filesystem root.
    let systemAliases = ["/tmp", "/var", "/etc"]
    let path = systemAliases.contains(where: { parent.path == $0 || parent.path.hasPrefix($0 + "/") })
        ? "/private" + parent.path : parent.path
    let directoryFD = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW_ANY)
    guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    defer { close(directoryFD) }
    var info = stat()
    guard fstat(directoryFD, &info) == 0, info.st_uid == geteuid(), info.st_mode & S_IFMT == S_IFDIR,
          privateParent ? info.st_mode & 0o777 == 0o700 : info.st_mode & 0o022 == 0 else {
        throw LocalWebError(StoredMessage("redmine.directory-ownership", parent.path))
    }
    let temporary = ".\(UUID())"
    let fd = openat(directoryFD, temporary, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
    guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    defer { unlinkat(directoryFD, temporary, 0) }
    try handle.write(contentsOf: data)
    try handle.close()
    guard renameat(directoryFD, temporary, directoryFD, url.lastPathComponent) == 0 else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
}

extension LocalStack {
    #if DEBUG
    @TaskLocal static var beforeRedmineRegistrationWrite: (@Sendable () throws -> Void)?
    #endif

    func redmineOperationSettings(for siteID: String) throws -> Settings {
        let settings = try redmineSettings()
        try checkDataFolderIdentity(settings, siteID: siteID)
        return settings
    }

    func redmineSettings() throws -> Settings {
        let settings = try readLocalSettings()
        try requireRealDirectory(settings.sharedRoot)
        return settings
    }

    public func redmineSiteNames() throws -> [(id: String, name: String)] {
        try redmineSites(in: redmineSettings()).map { ($0.id, $0.name) }
    }

    func redmineSites(in settings: Settings) throws -> [Site] {
        try SiteRegistry(settings).sites.filter { $0.kind == .redmine }
    }

    func redmineContext(_ id: String, settings: Settings? = nil) throws -> RedmineContext {
        let settings = try settings ?? redmineOperationSettings(for: id)
        let registry = try SiteRegistry(settings)
        guard let site = registry.sites.first(where: { $0.id == id && $0.kind == .redmine }) else {
            throw LocalWebError(StoredMessage("redmine.site-not-found", id))
        }
        return try RedmineContext(settings: settings, site: site, home: layout.root)
    }

    func redmineShutdownContext(_ id: String, localSettings: Settings? = nil) throws -> RedmineContext? {
        guard matches(id, #"^[a-z][a-z0-9_-]{0,31}\z"#) else { throw LocalWebError(StoredMessage("redmine.invalid-site-id")) }
        let files = Layout(root: layout.root.appending(path: "redmine/\(id)"))
        if entryIsMissing(files.root) { return nil }
        try requireRedminePrivate(files.root.deletingLastPathComponent(), mode: 0o700, type: S_IFDIR)
        let journal = try RedmineContext.readLocalJournal(files)
        let site = Site(id: id, name: id, path: id, kind: .redmine, database: journal.database,
                        creationId: journal.creationId, redmine: journal.registration)
        let context = try RedmineContext(settings: localSettings ?? dashboardLocalSettings(), site: site, home: layout.root)
        try journal.verifyLocalWorkspace(context)
        try requireRedminePrivate(files.run, mode: 0o700, type: S_IFDIR)
        return context
    }

    func createRedmine(id: String, name: String?) throws {
        try locked {
            let settings = try redmineOperationSettings(for: id)
            let site = Site(id: id, name: name ?? id, path: id, kind: .redmine, database: "lw_\(id)",
                            creationId: UUID(), redmine: RedmineRegistration())
            try site.validate(in: settings)
            let context = try RedmineContext(settings: settings, site: site, home: layout.root)
            if let existing = try SiteRegistry(settings).sites.first(where: { $0.id == id }), existing.kind == .redmine {
                let existingContext = try RedmineContext(settings: settings, site: existing, home: layout.root)
                try existingContext.requireRedmineRegistered()
            }
            try requireNoRedmineImport(id)
            guard entryIsMissing(context.files.root),
                  entryIsMissing(layout.root.appending(path: "redmine-unregistration/\(id).json")) else {
                throw LocalWebError(StoredMessage("redmine.create-retained-data"))
            }
            try requireNoSharedRedmineGenerations(context)
            try writeRedminePrivate(Data(), to: context.pendingCreation)
            do { try SiteRegistry.apply(.add(SiteRegistry.registration(for: site)), id: id, in: settings) }
            catch { try rethrowAfterCleanup(error) { try removeRedmineRecord(context.pendingCreation) } }
        }
    }

    func setRedmineRegistration(_ registration: RedmineRegistration, for context: RedmineContext) throws -> RedmineContext {
        let registry = try SiteRegistry(context.settings)
        guard let index = registry.sites.firstIndex(of: context.site) else { throw CreationMismatch() }
        if context.site.redmine == registration { return context }
        var writer = SiteRegistry.Writer()
        #if DEBUG
        writer.beforeWrite = Self.beforeRedmineRegistrationWrite
        #endif
        try writer.apply(.setRedmine(registration, matching: registry.registration(at: index)),
                         id: context.site.id, in: context.settings)
        return try redmineContext(context.site.id, settings: context.settings)
    }

    func requireNoSharedRedmineGenerations(_ context: RedmineContext) throws {
        let store = RedmineGenerationStore(context: context)
        guard entryIsMissing(store.shared), entryIsMissing(store.legacy) else {
            throw LocalWebError(StoredMessage("redmine.create-retained-generations"))
        }
    }

    func reservedRedminePorts(except id: String, settings: Settings) throws -> Set<UInt16> {
        var ports: Set<UInt16> = [settings.sitePort, settings.healthPort]
        let parent = layout.root.appending(path: "redmine")
        if entryIsMissing(parent) { return ports }
        try requireRedminePrivate(parent, mode: 0o700, type: S_IFDIR)
        for folder in try fs.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)
            where folder.lastPathComponent != id && !folder.lastPathComponent.hasPrefix(".") {
            let file = Layout(root: folder).state.appending(path: "install.json")
            if entryIsMissing(file) { continue }
            try requireRedminePrivate(file, mode: 0o600, type: S_IFREG)
            let journal = try decode(RedmineJournal.self, from: file)
            ports.formUnion(journal.ports.all)
            ports.formUnion(journal.savedLAN.reservedPorts)
            let runtime = Layout(root: folder).run.appending(path: "lan.json")
            if !entryIsMissing(runtime) {
                do {
                    if let port = try readRedmineRuntimeLAN(at: runtime)?.configuration.binding?.port { ports.insert(port) }
                } catch {
                    // A supervisor may remove the snapshot while it is being read.
                    if !entryIsMissing(runtime) { throw error }
                }
            }
        }
        return ports
    }
}
