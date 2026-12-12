import Darwin
import Foundation

// sites.json is a top-level array. Keep the JSON rows alongside their typed views.
struct SiteRegistry {
    enum Change {
        case identify(UUID, matching: Data)
        case add(Data)
        case setPHP(String, matching: Data)
        case setRedmine(RedmineRegistration, matching: Data)
        case setRedmineTrial(RedmineTrial, matching: Data)
        case remove(Data)
        case restore(Data, at: Int)
    }

    private let snapshot: Data
    private var rows: [[String: Any]]
    let sites: [Site]

    init(_ settings: Settings, allowSharedDatabase: Bool = false) throws {
        snapshot = try Data(contentsOf: settings.sites)
        sites = try checkedSites(JSONDecoder().decode([Site].self, from: snapshot), in: settings,
                                 allowSharedDatabase: allowSharedDatabase)
        guard let rows = try JSONSerialization.jsonObject(with: snapshot) as? [[String: Any]] else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
        }
        self.rows = rows
    }

    static func initialize(in settings: Settings, redmineOnly: Bool = false) throws {
        let root = settings.sharedRoot
        for name in try fs.contentsOfDirectory(atPath: root.path) where name != ".DS_Store" {
            if name == "sites.json" { _ = try SiteRegistry(settings); return }
            if redmineOnly && name == "config" {
                try ProductRoot.validate(root)
                let config = root.appending(path: name)
                if try fs.contentsOfDirectory(atPath: config.path).allSatisfy({ $0 == "product.json" || $0 == ".DS_Store" }) {
                    continue
                }
            }
            if ["htdocs", "db-dumps"].contains(name) {
                let folder = root.appending(path: name)
                try requireRealDirectory(folder)
                if try fs.contentsOfDirectory(atPath: folder.path).allSatisfy({ $0 == ".DS_Store" }) { continue }
            }
            throw LocalWebError(StoredMessage("siteRegistry.sites-json-missing-from-data-folder-already", String(describing: root.path)))
        }
        let temporary = settings.sharedRoot.appending(path: ".sites-\(UUID())")
        try Data("[]".utf8).write(to: temporary, options: .withoutOverwriting)
        defer { try? fs.removeItem(at: temporary) }
        guard renamex_np(temporary.path, settings.sites.path, UInt32(RENAME_EXCL)) == 0 else {
            if errno == EEXIST { _ = try SiteRegistry(settings); return }
            throw LocalWebError(StoredMessage("siteRegistry.cannot-initialize-sites-json"))
        }
    }

    static func registration(for site: Site) throws -> Data {
        try JSONSerialization.data(withJSONObject: row(from: JSONEncoder().encode(site)), options: [.sortedKeys])
    }

    func registration(at index: Int) throws -> Data {
        try JSONSerialization.data(withJSONObject: rows[index], options: [.sortedKeys])
    }

    func requireRegistration(_ id: String, matching expected: Data) throws -> Int {
        guard let index = sites.firstIndex(where: { $0.id == id }) else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-find-requested-site-registration", String(describing: id)))
        }
        guard try registration(at: index) == expected else {
            throw LocalWebError(StoredMessage("siteRegistry.requested-site-registration-changed-during-operation", String(describing: id)))
        }
        return index
    }

    @discardableResult
    static func apply(_ change: Change, id: String, in settings: Settings, allowSharedDatabase: Bool = false) throws -> Int {
        try Writer().apply(change, id: id, in: settings, allowSharedDatabase: allowSharedDatabase)
    }

    struct Writer {
        #if DEBUG
        var beforeWrite: (() throws -> Void)?
        #endif

        @discardableResult
        func apply(_ change: Change, id: String, in settings: Settings, allowSharedDatabase: Bool = false) throws -> Int {
            for _ in 0..<5 {
                let revision = try SiteRegistry.revision(of: settings.sites)
                var current = try SiteRegistry(settings, allowSharedDatabase: allowSharedDatabase)
                let index: Int
                switch change {
                case let .identify(identity, expected):
                    guard let i = current.sites.firstIndex(where: { $0.id == id }) else {
                        throw LocalWebError(StoredMessage("siteRegistry.site-registration-not-found", String(describing: id)))
                    }
                    if current.sites[i].creationId != nil {
                        var original = current.rows[i]
                        original.removeValue(forKey: "creationId")
                        original.removeValue(forKey: "creationOrigin")
                        guard current.sites[i].creationOrigin == "legacy",
                              try JSONSerialization.data(withJSONObject: original, options: [.sortedKeys]) == expected else {
                            throw LocalWebError(StoredMessage("siteRegistry.requested-site-registration-changed", String(describing: id)))
                        }
                        return i
                    }
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows[index]["creationId"] = identity.uuidString
                    current.rows[index]["creationOrigin"] = "legacy"
                case let .add(registration):
                    guard !current.sites.contains(where: { $0.id == id }) else {
                        throw LocalWebError(StoredMessage("siteRegistry.duplicate-site-id", String(describing: id)))
                    }
                    index = current.rows.endIndex
                    current.rows.append(try SiteRegistry.row(from: registration))
                case let .setPHP(series, expected):
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows[index]["php"] = series
                case let .setRedmine(redmine, expected):
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows[index]["redmine"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(redmine))
                case let .setRedmineTrial(trial, expected):
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows[index]["redmineTrial"] = try JSONSerialization.jsonObject(with: JSONEncoder().encode(trial))
                case let .remove(expected):
                    index = try current.requireRegistration(id, matching: expected)
                    current.rows.remove(at: index)
                case let .restore(registration, previousIndex):
                    if let existing = current.sites.firstIndex(where: { $0.id == id }) {
                        guard try current.registration(at: existing) == registration else {
                            throw LocalWebError(StoredMessage("siteRegistry.conflict-registration-same-id", String(describing: id)))
                        }
                        return existing
                    }
                    index = min(previousIndex, current.rows.endIndex)
                    current.rows.insert(try SiteRegistry.row(from: registration), at: index)
                }
                let data = try JSONSerialization.data(withJSONObject: current.rows, options: [.prettyPrinted, .sortedKeys])
                _ = try checkedSites(JSONDecoder().decode([Site].self, from: data), in: settings,
                                     allowSharedDatabase: allowSharedDatabase)
                #if DEBUG
                try beforeWrite?()
                #endif
                guard try SiteRegistry.revision(of: settings.sites) == revision,
                      try Data(contentsOf: settings.sites) == current.snapshot else {
                    continue
                }
                try data.write(to: settings.sites, options: .atomic)
                return index
            }
            throw LocalWebError(StoredMessage("siteRegistry.shared-site-registry-changed-after-it-was"))
        }
    }

    private static func revision(of file: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-verify-sites-json"))
        }
        return info.st_ino
    }

    static func identified(_ expected: Site, in settings: Settings, sharedDB: Bool = false) throws -> Site {
        let registry = try SiteRegistry(settings, allowSharedDatabase: sharedDB)
        guard let i = registry.sites.firstIndex(where: { $0.id == expected.id }) else {
            throw LocalWebError(StoredMessage("siteRegistry.site-registration-not-found", String(describing: expected.id)))
        }
        let site = registry.sites[i]
        var comparison = site
        if expected.creationId == nil && site.creationOrigin == "legacy" {
            comparison.creationId = nil
            comparison.creationOrigin = nil
        }
        guard expected == comparison else { throw CreationMismatch() }
        if site.creationId != nil { return site }
        let registration = try registry.registration(at: i)
        let tagged = try identify(registration, id: site.id, proposed: UUID(), in: settings, sharedDB: sharedDB)
        return try JSONDecoder().decode(Site.self, from: tagged)
    }

    static func legacyRegistration(_ original: Data, identity: UUID) throws -> Data {
        var tagged = try row(from: original)
        tagged["creationId"] = identity.uuidString
        tagged["creationOrigin"] = "legacy"
        return try JSONSerialization.data(withJSONObject: tagged, options: [.sortedKeys])
    }

    static func identify(_ original: Data, id: String, proposed: UUID, in settings: Settings, sharedDB: Bool) throws -> Data {
        try apply(.identify(proposed, matching: original), id: id, in: settings, allowSharedDatabase: sharedDB)
        let reread = try SiteRegistry(settings, allowSharedDatabase: sharedDB)
        guard let i = reread.sites.firstIndex(where: { $0.id == id }),
              let winner = reread.sites[i].creationId else { throw CreationMismatch() }
        let registration = try reread.registration(at: i)
        guard try legacyRegistration(original, identity: winner) == registration else { throw CreationMismatch() }
        return registration
    }

    private static func row(from registration: Data) throws -> [String: Any] {
        guard let row = try JSONSerialization.jsonObject(with: registration) as? [String: Any] else {
            throw LocalWebError(StoredMessage("siteRegistry.cannot-read-site-registry"))
        }
        return row
    }
}
