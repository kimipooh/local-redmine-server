import Darwin
import Foundation

enum ProductRoot {
    private struct Marker: Codable, Equatable {
        let product: String
    }

    static let identifier = "org.localredmineserver.app"
    private static let marker = Marker(product: identifier)
    private static let legacyEntries = [
        "config/local.json", "sites.json", "db-dumps", "redmine-backups", "config/apache.conf", "config/php.ini",
        "redmine", "mariadb", "run",
    ]

    static func validate(_ root: URL, allowingEmpty: Bool = false) throws {
        let config = root.appending(path: "config")
        try requireRealDirectory(root, mayBeMissing: true)
        try requireRealDirectory(config, mayBeMissing: true)
        let file = config.appending(path: "product.json")
        if entryIsMissing(file) {
            if allowingEmpty && legacyEntries.allSatisfy({ entryIsMissing(root.appending(path: $0)) }) {
                return
            }
        } else {
            var info = stat()
            if lstat(file.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
               (try? decode(Marker.self, from: file)) == marker {
                return
            }
        }
        throw LocalWebError(StoredMessage("product.foreign-root", root.path))
    }

    static func initialize(_ root: URL) throws {
        try validate(root, allowingEmpty: true)
        let config = root.appending(path: "config")
        try directory(config)
        let file = config.appending(path: "product.json")
        if entryIsMissing(file) {
            do {
                try backupJSON(marker).write(to: file, options: .withoutOverwriting)
            } catch let error as CocoaError where error.code == .fileWriteFileExists {}
        }
        try validate(root)
    }
}
