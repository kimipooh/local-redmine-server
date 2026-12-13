import CryptoKit
import Darwin
import Foundation

func backupError(_ key: String, _ detail: String = "") -> LocalWebError {
    LocalWebError(StoredMessage("siteBackup." + key, detail))
}

func backupJSON<T: Encodable>(_ value: T) throws -> Data {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    return try encoder.encode(value)
}

struct BackupMember: Codable, Equatable {
    enum Kind: String, Codable { case directory, file, symbolicLink }
    let path: String
    let kind: Kind
    let size: UInt64
    let sha256: String
    let executeBits: UInt16
}

struct BackupDatabase: Codable, Equatable {
    let schema: String
    let charset: String
    let collation: String
    let version: String
    let inventory: String
}

struct SiteBackupManifest: Codable {
    let formatVersion: Int
    let generation: UUID
    let createdAt: String
    let appVersion: String
    // New captures identify the product. Decoding older manifests leaves this nil.
    var product: String? = ProductRoot.identifier
    let siteID: String
    let creationId: UUID?
    let name: String
    let kind: SiteKind
    let originalURL: String
    let path: String
    let php: String?
    let hasDatabase: Bool
    let database: BackupDatabase?
    let members: [BackupMember]
    let exclusions: [String: String]
    let acquisition: String
    let checks: [String]
    let secretTypes: [String]
    let purpose: String
    var redmine: FullRedmineMetadata? = nil
    var multisite: BackupMultisite? = nil

    func site(id: String, path: String, creation: UUID?, schema: String?) -> Site {
        Site(id: id, name: name, path: path, kind: kind, database: schema, php: php, multisiteDomain: multisite?.domain, creationId: creation)
    }
}

// LWSB1, a big-endian manifest length, the exact JSON bytes and their SHA-256,
// followed by regular file bodies in manifest order. No archive-supplied permissions
// other than the three execute bits are applied.
typealias RedmineBackupInspection = (SiteBackupManifest, RedmineBackupCode.Reader) throws -> Void

enum SiteBackupArchive {
    static let signature = Data("LWSB1\n".utf8)
    static let maxManifest = 64 * 1024 * 1024
    static let emptyHash = digest(Data())

    static func digest(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // Darwin also returns /var and /tmp for its own per-user temporary
    // directories. Keep O_NOFOLLOW_ANY on every user-supplied component.
    private static func noFollowPath(_ url: URL) -> String {
        let path = url.path
        if ["/var/", "/tmp/", "/etc/"].contains(where: { path.hasPrefix($0) }) { return "/private" + path }
        return path
    }

    static func input(_ url: URL) throws -> FileHandle {
        let fd = open(noFollowPath(url), O_RDONLY | O_CLOEXEC | O_NONBLOCK | O_NOFOLLOW_ANY)
        guard fd >= 0 else { throw backupError("file", url.lastPathComponent) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            close(fd)
            throw backupError("file", url.lastPathComponent)
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    static func output(_ url: URL) throws -> FileHandle {
        let fd = open(noFollowPath(url), O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW_ANY, 0o600)
        guard fd >= 0 else { throw backupError("destination", url.path) }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    private static func exact(_ handle: FileHandle, _ size: Int) throws -> Data {
        var data = Data()
        while data.count < size {
            guard let chunk = try handle.read(upToCount: size - data.count), !chunk.isEmpty else { throw backupError("invalid") }
            data.append(chunk)
        }
        return data
    }

    private static func transfer(_ handle: FileHandle, size: UInt64, into destination: FileHandle?) throws -> String {
        var left = size
        var hash = SHA256()
        while left > 0 {
            let data = try exact(handle, Int(min(left, 1024 * 1024)))
            hash.update(data: data)
            try destination?.write(contentsOf: data)
            left -= UInt64(data.count)
        }
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // Read the link text through a verified parent without opening its target.
    static func linkBytes(_ url: URL) throws -> Data {
        let fd = open(noFollowPath(url.deletingLastPathComponent()), O_RDONLY | O_DIRECTORY | O_NOFOLLOW_ANY | O_CLOEXEC)
        guard fd >= 0 else { throw backupError("member-type", url.lastPathComponent) }
        defer { close(fd) }
        var bytes = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = bytes.withUnsafeMutableBytes { readlinkat(fd, url.lastPathComponent, $0.baseAddress!, $0.count) }
        guard count > 0, count <= PATH_MAX else { throw backupError("member-type", url.lastPathComponent) }
        return Data(bytes.prefix(count))
    }

    // Private staging represents links as regular files containing only the link text.
    static func recordedKinds(_ entries: [BackupMember], links: Set<String>) -> [BackupMember] {
        entries.map { entry in
            guard entry.kind == .file, links.contains(entry.path) else { return entry }
            return BackupMember(path: entry.path, kind: .symbolicLink, size: entry.size, sha256: entry.sha256, executeBits: 0)
        }
    }

    static func inventory(_ source: URL, named name: String = "site", recordLinks: Bool = false, excluding: (String) -> Bool = { _ in false }) throws -> [BackupMember] {
        var result: [BackupMember] = []
        var total: UInt64 = 0
        func visit(_ url: URL, _ path: String) throws {
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw backupError("file", path) }
            guard result.count < 249_998 else { throw backupError("count-limit", path) }
            guard path.utf8.count <= 4096, (try? RedmineArchive.memberPath(path, directory: false)) == path else {
                throw backupError("member-path", path)
            }
            let mode = info.st_mode & S_IFMT
            let bits = info.st_mode & 0o111
            if mode == S_IFDIR {
                guard canonical(url).path == url.path else { throw backupError("file", path) }
                result.append(.init(path: path, kind: .directory, size: 0, sha256: emptyHash, executeBits: bits))
                for child in try fs.contentsOfDirectory(atPath: url.path).sorted() {
                    let childPath = path + "/" + child
                    if !excluding(childPath) { try visit(url.appending(path: child), childPath) }
                }
            } else if recordLinks && mode == S_IFLNK {
                let bytes = try linkBytes(url)
                result.append(.init(path: path, kind: .symbolicLink, size: UInt64(bytes.count), sha256: digest(bytes), executeBits: 0))
                guard UInt64(bytes.count) <= RedmineArchive.limit - total else { throw backupError("size-limit", path) }
                total += UInt64(bytes.count)
            } else {
                guard mode == S_IFREG, info.st_nlink == 1 else { throw backupError("member-type", path) }
                guard info.st_size >= 0, UInt64(info.st_size) <= RedmineArchive.limit - total else {
                    throw backupError("size-limit", path)
                }
                total += UInt64(info.st_size)
                let file = try input(url)
                defer { try? file.close() }
                let hash = try transfer(file, size: UInt64(info.st_size), into: nil)
                result.append(.init(path: path, kind: .file, size: UInt64(info.st_size), sha256: hash, executeBits: bits))
            }
        }
        try visit(source, name)
        return result
    }

    static func validate(_ m: SiteBackupManifest) throws {
        let hasLinks = m.members.contains { $0.kind == .symbolicLink }
        guard m.formatVersion == (hasLinks ? 2 : 1), m.hasDatabase == (m.database != nil),
              matches(m.siteID, #"^[a-z][a-z0-9_-]{0,31}\z"#),
              !m.members.isEmpty, m.members.count <= 250_000,
              m.members.first?.path == "site",
              m.members.first?.kind != .file || (m.kind == .php && !m.path.contains("/") && m.path.hasSuffix(".php")),
              m.kind != .staticSite || (!m.hasDatabase && m.php == nil),
              m.kind != .wordpress || m.hasDatabase,
              (m.kind == .redmine) == (m.redmine != nil),
              m.kind == .staticSite || m.kind == .redmine || m.php.map(validSeries) == true,
              m.database.map({ validDatabase($0.schema) && matches($0.collation, #"^[a-zA-Z0-9_]+\z"#) }) ?? true
        else { throw backupError("invalid") }
        if let network = m.multisite { try network.validate(manifest: m) }
        if let info = m.redmine { try info.validate(m) }
        var paths = Set<String>()
        var directories = Set<String>()
        var size: UInt64 = 0
        for entry in m.members {
            let path = entry.path
            guard path.utf8.count <= 4096, (try? RedmineArchive.memberPath(path, directory: false)) == path,
                  path == "site" || path.hasPrefix("site/") || (path == "database.sql" && m.hasDatabase),
                  paths.insert(path.precomposedStringWithCanonicalMapping.lowercased()).inserted,
                  entry.executeBits & ~0o111 == 0, matches(entry.sha256, #"^[0-9a-f]{64}\z"#),
                  entry.size <= RedmineArchive.limit - size else { throw backupError("invalid") }
            if let slash = path.lastIndex(of: "/"), !directories.contains(String(path[..<slash])) { throw backupError("invalid") }
            if entry.kind == .symbolicLink {
                guard m.kind == .redmine, path.hasPrefix("site/app/"), entry.size > 0, entry.size <= PATH_MAX,
                      entry.executeBits == 0 else { throw backupError("member-type", path) }
            }
            if entry.kind == .directory {
                guard entry.size == 0, entry.sha256 == emptyHash, path != "database.sql",
                      entry.executeBits & 0o100 != 0 else { throw backupError("file", path) }
                directories.insert(path)
            }
            size += entry.size
        }
        guard paths.contains("database.sql") == m.hasDatabase else { throw backupError("invalid") }
    }

    static func write(_ manifest: SiteBackupManifest, source: URL, sql: URL?, to url: URL) throws {
        try validate(manifest)
        let data = try backupJSON(manifest)
        guard data.count <= maxManifest else { throw backupError("file", "manifest.json") }
        let file = try output(url)
        defer { try? file.close() }
        var length = UInt64(data.count).bigEndian
        try file.write(contentsOf: signature + withUnsafeBytes(of: &length) { Data($0) } + data + Data(SHA256.hash(data: data)))
        for entry in manifest.members where entry.kind != .directory {
            let path: URL
            if entry.path == "database.sql", let sql { path = sql }
            else if entry.path == "site" { path = source }
            else { path = source.appending(path: String(entry.path.dropFirst(5))) }
            let content = try input(path)
            defer { try? content.close() }
            guard try transfer(content, size: entry.size, into: file) == entry.sha256,
                  (try content.read(upToCount: 1) ?? Data()).isEmpty else { throw backupError("changed", entry.path) }
        }
        try file.synchronize()
    }

    static func read(_ url: URL, into folder: URL? = nil, admit: (SiteBackupManifest) throws -> Void = { _ in },
                     inspectRedmine: RedmineBackupInspection? = nil) throws -> (SiteBackupManifest, String) {
        let file = try input(url)
        defer { try? file.close() }
        let (m, hash) = try readManifest(file)
        try admit(m)
        if let folder {
            try requireRedminePrivate(folder, mode: 0o700, type: S_IFDIR)
            guard try fs.contentsOfDirectory(atPath: folder.path).isEmpty else { throw backupError("destination", folder.path) }
        }
        let bodyOffset = try file.offset()
        for entry in m.members {
            let path = folder?.appending(path: entry.path)
            if entry.kind == .directory {
                if let path, mkdir(path.path, 0o700) != 0 { throw backupError("file", entry.path) }
            } else {
                let target = try path.map(output)
                defer { try? target?.close() }
                guard try transfer(file, size: entry.size, into: target) == entry.sha256 else { throw backupError("changed", entry.path) }
                if let target, fchmod(target.fileDescriptor, 0o600 | entry.executeBits) != 0 { throw backupError("file", entry.path) }
            }
        }
        if let folder {
            for entry in m.members where entry.kind == .directory {
                guard chmod(folder.appending(path: entry.path).path, 0o600 | entry.executeBits) == 0 else { throw backupError("file", entry.path) }
            }
        }
        guard (try file.read(upToCount: 1) ?? Data()).isEmpty else { throw backupError("invalid") }
        if let inspectRedmine, m.kind == .redmine {
            var offsets: [String: (UInt64, UInt64)] = [:]
            var offset = bodyOffset
            for entry in m.members where entry.kind != .directory {
                if entry.path.hasPrefix("site/app/") {
                    offsets[String(entry.path.dropFirst(9))] = (offset, entry.size)
                }
                offset += entry.size
            }
            try inspectRedmine(m) { path, limit in
                guard let (position, length) = offsets[path], length <= UInt64(limit) else { return nil }
                try file.seek(toOffset: position)
                return try exact(file, Int(length))
            }
        }
        return (m, hash)
    }

    static func readManifest(_ url: URL) throws -> (SiteBackupManifest, String) {
        let file = try input(url)
        defer { try? file.close() }
        return try readManifest(file)
    }

    private static func readManifest(_ file: FileHandle) throws -> (SiteBackupManifest, String) {
        guard try exact(file, signature.count) == signature else { throw backupError("invalid") }
        let length = try exact(file, 8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
        guard length > 0, length <= maxManifest else { throw backupError("invalid") }
        let data = try exact(file, Int(length))
        guard try exact(file, 32) == Data(SHA256.hash(data: data)) else { throw backupError("invalid") }
        let m = try JSONDecoder().decode(SiteBackupManifest.self, from: data)
        try validate(m)
        return (m, digest(data))
    }

}
