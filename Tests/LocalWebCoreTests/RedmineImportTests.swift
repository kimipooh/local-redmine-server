import Foundation
@testable import LocalWebCore

#if !REDMINE_IMPORT_HARNESS
import XCTest

final class RedmineImportTests: XCTestCase {
    func testManifestAndPreflight() throws { try RedmineImportChecks.manifestAndPreflight() }
    func testRestrictedDump() throws { try RedmineImportChecks.restrictedDump() }
    func testMariaDBTableTransactions() throws { try RedmineImportChecks.tableTransactions() }
    func testGNUArchive() throws { try RedmineImportChecks.gnuArchive() }
    func testLocalReservationsAndCancellation() throws { try RedmineImportChecks.localReservations() }
    func testRetryDiscardAndCancel() async throws { try await RedmineImportChecks.retryDiscardAndCancel() }
    func testImportedFromBackupRequiresMatchingPrivateRecord() throws { try RedmineImportChecks.importedFromBackup() }
}
#endif

enum RedmineImportChecks {
    private struct Failure: Error { let line: UInt }

    private static func check(_ condition: Bool, line: UInt = #line) throws {
        guard condition else { throw Failure(line: line) }
    }

    private static func rejected(_ perform: () throws -> Void, line: UInt = #line) throws {
        do { try perform() }
        catch { return }
        throw Failure(line: line)
    }

    private static func withFixture(_ body: (URL) throws -> Void) throws {
        // Use an explicit private test root in the standalone harness.
        let root = ProcessInfo.processInfo.environment["LOCALREDMINE_REDMINE_HARNESS_ROOT"]
            .map { URL(fileURLWithPath: $0) } ?? fs.temporaryDirectory
        let folder = root.appending(path: UUID().uuidString)
        try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: folder) }
        try body(folder)
    }

    private static func withFixture(_ body: (URL) async throws -> Void) async throws {
        let root = ProcessInfo.processInfo.environment["LOCALREDMINE_REDMINE_HARNESS_ROOT"]
            .map { URL(fileURLWithPath: $0) } ?? fs.temporaryDirectory
        let folder = root.appending(path: UUID().uuidString)
        try fs.createDirectory(at: folder, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        defer { try? fs.removeItem(at: folder) }
        try await body(folder)
    }

    private static func gzip(_ sql: String, in folder: URL) throws -> URL {
        let source = folder.appending(path: "fixture.sql")
        let target = folder.appending(path: "db.sql.gz")
        try Data(sql.utf8).write(to: source)
        try removeIfPresent(target)
        let result = command(URL(fileURLWithPath: "/usr/bin/gzip"), ["-c", source.path], outputFile: target)
        try check(result.ok)
        return target
    }

    static func importedFromBackup() throws {
        try withFixture { root in
            let stack = LocalStack(home: root.appending(path: "local"))
            let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                    sitePort: 58460, healthPort: 58461)
            let site = Site(id: "tracker", name: "Synthetic", path: "tracker", kind: .redmine,
                            database: "lw_tracker", creationId: UUID(), redmine: RedmineRegistration())
            let context = try RedmineContext(settings: settings, site: site, home: stack.home)
            let importRoot = stack.home.appending(path: "redmine-import")
            let folder = importRoot.appending(path: site.id)
            let file = folder.appending(path: "import.json")
            for directoryURL in [settings.sharedRoot, context.files.root, importRoot, folder] {
                try directory(directoryURL, privateAccess: true)
            }
            var journal = try RedmineJournal(context, ports: .init(puma: 58471, web: 58472, databaseAdmin: 58473),
                                             locale: "ja")
            journal.stage = .complete

            func json<T: Encodable>(_ value: T) throws -> Any {
                try JSONSerialization.jsonObject(with: JSONEncoder().encode(value), options: .fragmentsAllowed)
            }

            let encodedSite = try json(site) as? [String: Any] ?? [:]
            let progress: [String: Any] = ["site": site.id, "name": site.name, "attempt": UUID().uuidString,
                                           "started": 0, "completed": "complete"]
            let record: [String: Any] = [
                "site": encodedSite, "folder": try json(root), "identity": try json(FolderIdentity(folder)),
                "shared": try json(FolderIdentity(settings.sharedRoot)), "hashes": [:],
                "report": try json(RedmineImportReport()), "progress": progress, "workspace": try json(journal.workspace),
            ]
            func writeRecord(_ changes: [String: Any] = [:]) throws {
                let data = try JSONSerialization.data(withJSONObject: record.merging(changes) { _, changed in changed })
                try writeRedminePrivate(data, to: file)
            }

            try check(!stack.redmineImportedFromBackup(journal))
            try writeRecord()
            try check(stack.redmineImportedFromBackup(journal))
            try writeRecord(["progress": progress.merging(["completed": "probed"]) { _, changed in changed }])
            try check(!stack.redmineImportedFromBackup(journal))
            try writeRecord(["site": encodedSite.merging(["creationId": UUID().uuidString]) { _, changed in changed }])
            try check(!stack.redmineImportedFromBackup(journal))
            try writeRecord(["workspace": try json(FolderIdentity(root))])
            try check(!stack.redmineImportedFromBackup(journal))
            try writeRecord(["identity": try json(FolderIdentity(root))])
            try check(!stack.redmineImportedFromBackup(journal))
            try writeRedminePrivate(Data("not json".utf8), to: file)
            try check(!stack.redmineImportedFromBackup(journal))
            try writeRecord()
            for (path, mode) in [(file, 0o600), (folder, 0o700), (importRoot, 0o700)] {
                try fs.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path.path)
                try check(!stack.redmineImportedFromBackup(journal))
                try fs.setAttributes([.posixPermissions: mode], ofItemAtPath: path.path)
            }
            try check(stack.redmineImportedFromBackup(journal))
        }
    }

    private static func table(_ name: String, columns: [String]) -> String {
        "CREATE TABLE `\(name)` (\n" + columns.map { "  `\($0)` varchar(255)" }.joined(separator: ",\n")
            + "\n) ENGINE=InnoDB DEFAULT CHARSET=utf8mb4 COLLATE=utf8mb4_general_ci;\n"
    }

    private static func dump(extra: String = "", schema: String = "fixture",
                             migration: UInt64? = nil, plugin: String? = nil, encrypted: Bool = false) -> String {
        var ids = RedmineRelease.migrationIDs.sorted().map { "(\($0))" }
        if let migration { ids.append("(\(migration))") }
        if let plugin { ids.append("('\(plugin)')") }
        return """
        /*M!999999\u{005C}- enable the sandbox mode */
        -- MariaDB dump 10.19-11.8.10-MariaDB
        -- Server version 11.8.10-MariaDB
        /*!40101 SET NAMES utf8mb4 */;
        CREATE DATABASE /*!32312 IF NOT EXISTS*/ `fixture` /*!40100 DEFAULT CHARACTER SET utf8mb4 COLLATE utf8mb4_general_ci */;
        USE `\(schema)`;
        \(extra)
        \(table("settings", columns: ["name", "value"]))
        \(table("attachments", columns: ["disk_directory", "disk_filename"]))
        \(table("repositories", columns: ["password"]))
        \(table("auth_sources", columns: ["account_password"]))
        \(table("schema_migrations", columns: ["version"]))
        INSERT INTO `schema_migrations` VALUES
        \(ids.joined(separator: ",\n"));
        INSERT INTO `repositories` VALUES ('\(encrypted ? "aes-256-cbc:synthetic" : "synthetic")');
        INSERT INTO `attachments` VALUES ('2026/01','fixture.txt');
        INSERT INTO `settings` VALUES ('webhooks_enabled','1');
        -- Dump completed on 2026-12-04 14:00:00

        """
    }

    private static func archive(_ name: String, source: URL, destination: URL) throws {
        let result = command(URL(fileURLWithPath: "/usr/bin/tar"),
            ["--format", "gnutar", "--no-mac-metadata", "-czf", destination.path, "-C", source.path, name])
        try check(result.ok)
    }

    static func manifestAndPreflight() throws {
        try withFixture { folder in
            try rejected { _ = try RedmineImportInput.inventory(folder) }
            let payload = folder.appending(path: "payload")
            let month = payload.appending(path: "2026/01")
            try fs.createDirectory(at: month, withIntermediateDirectories: true)
            try Data("synthetic".utf8).write(to: month.appending(path: "fixture.txt"))
            try archive("2026", source: payload, destination: folder.appending(path: "files.tar.gz"))
            try Data("services:\n  redmine:\n    image: redmine:7.0.4\n".utf8)
                .write(to: payload.appending(path: "compose.yaml"))
            try archive("compose.yaml", source: payload, destination: folder.appending(path: "config.tar.gz"))
            let manifest = folder.appending(path: "SHA256SUMS")
            func checkInput(_ sql: String) throws -> RedmineImportReport {
                _ = try gzip(sql, in: folder)
                let hashes = try RedmineImportInput.archives.map {
                    try "\(fileDigest(folder.appending(path: $0)).sha256)  \($0)\n"
                }.joined()
                try Data(hashes.utf8).write(to: manifest)
                var report = RedmineImportReport()
                _ = RedmineImportInput.inspect(folder, report: &report, local: folder, cancelled: { false })
                return report
            }
            let report = try checkInput(dump())
            try check(report.passed && report.redmineImage == "redmine:7.0.4"
                      && report.attachmentFiles == 1 && report.missingAttachments == 0)
            let incompatible = try checkInput(dump(migration: 20991231000000, plugin: "1-synthetic", encrypted: true))
            try check(!incompatible.passed && incompatible.unknownMigrations == 1 &&
                      incompatible.plugins == ["synthetic"] && incompatible.encryptedValues == 1)
            _ = try gzip(dump(extra: "SELECT 1;"), in: folder)
            let hashes = try RedmineImportInput.manifest(folder)
            try rejected { _ = try RedmineImportInput.verify(folder, hashes: hashes, cancelled: { false }) }
            let valid = try Data(contentsOf: manifest)
            try (valid + valid).write(to: manifest)
            try rejected { _ = try RedmineImportInput.manifest(folder) }
        }
    }

    static func restrictedDump() throws {
        try withFixture { folder in
            let parsed = try RedmineImportSQL.scan(gzip(dump(), in: folder))
            try check(parsed.migrations == RedmineRelease.migrationIDs && parsed.encrypted == 0)
            try rejected { _ = try RedmineImportSQL.scan(gzip(dump(schema: "other"), in: folder)) }
            for statement in [
                "CREATE VIEW `not_a_table` AS SELECT 1;",
                "/*!50000 GRANT FILE ON *.* TO 'fixture'@'localhost' */;",
                "INSERT INTO `outside`.`settings` VALUES ('sample','1');",
                "source /fixture.sql",
                "LOAD DATA LOCAL INFILE 'fixture' INTO TABLE settings;",
                "USE `fixture`;",
            ] {
                try rejected { _ = try RedmineImportSQL.scan(gzip(dump(extra: statement), in: folder)) }
            }
        }
    }

    static func tableTransactions() throws {
        let start = "SET @OLD_AUTOCOMMIT=@@AUTOCOMMIT, @@AUTOCOMMIT=0;"
        let restore = "SET AUTOCOMMIT=@OLD_AUTOCOMMIT;"
        let lock = "LOCK TABLES `schema_migrations` WRITE;"
        let unlock = "UNLOCK TABLES;"
        let commit = "COMMIT;"
        let insert = "INSERT INTO `schema_migrations` VALUES"
        let enable = "/*!40000 ALTER TABLE `schema_migrations` ENABLE KEYS */;"
        let data = """
        \(start)
        \(lock)
        /*!40000 ALTER TABLE `schema_migrations` DISABLE KEYS */;
        \(insert)
        """
        let end = "\(enable)\n\(unlock)\n\(commit)\n\(restore)\n"
        let followingInsert = "INSERT INTO `repositories` VALUES"
        let wrapped = dump().replacingOccurrences(of: insert, with: data)
            .replacingOccurrences(of: followingInsert, with: end + followingInsert)
        try withFixture { folder in
            let parsed = try RedmineImportSQL.scan(gzip(wrapped, in: folder))
            try check(parsed.migrations == RedmineRelease.migrationIDs)
            try check(parsed.counts["schema_migrations"] == UInt64(RedmineRelease.migrationIDs.count))
            for (original, replacement) in [
                (start, ""), (start, start.replacingOccurrences(of: "=0", with: "=1")),
                (start, start + "\n" + start), (lock, "LOCK TABLES `settings` WRITE;"),
                (lock, ""), (insert, "INSERT INTO `settings` VALUES"),
                (enable, ""), (unlock, ""), (commit, ""), (restore, ""),
                ("\(unlock)\n\(commit)", "\(commit)\n\(unlock)"),
                ("\(commit)\n\(restore)", "\(restore)\n\(commit)"),
                (restore, "SET AUTOCOMMIT=1;"),
            ] {
                let malformed = wrapped.replacingOccurrences(of: original, with: replacement)
                try rejected { _ = try RedmineImportSQL.scan(gzip(malformed, in: folder)) }
            }
            for statement in [start, commit, restore, "/*!40101 \(start.dropLast()) */;"] {
                try rejected { _ = try RedmineImportSQL.scan(gzip(dump(extra: statement), in: folder)) }
            }
            let truncated = String(wrapped[..<wrapped.range(of: restore)!.lowerBound])
                + "-- Dump completed on 2026-12-04 14:00:00\n"
            try rejected { _ = try RedmineImportSQL.scan(gzip(truncated, in: folder)) }
        }
    }

    static func gnuArchive() throws {
        try withFixture { folder in
            let payload = folder.appending(path: "payload")
            let out = folder.appending(path: "out")
            let tar = folder.appending(path: "fixture.tar.gz")
            try fs.createDirectory(at: payload, withIntermediateDirectories: false)
            try fs.createDirectory(at: out, withIntermediateDirectories: false)
            let filename = String(repeating: "a", count: 120)
            try Data("synthetic".utf8).write(to: payload.appending(path: filename))
            try archive(".", source: payload, destination: tar)
            let files = try RedmineArchive.unpack(tar, into: out)
            try check(files == [filename])
            try fs.createSymbolicLink(atPath: payload.appending(path: "link").path, withDestinationPath: filename)
            try archive(".", source: payload, destination: tar)
            try rejected { _ = try RedmineArchive.scan(tar) }
            for path in ["../outside", "/absolute", "a/../outside"] {
                try rejected { _ = try RedmineArchive.memberPath(path, directory: false) }
            }
        }
    }

    static func localReservations() throws {
        try withFixture { folder in
            let shared = folder.appending(path: "shared")
            try fs.createDirectory(at: shared, withIntermediateDirectories: false)
            let home = folder.appending(path: "local")
            let stack = LocalStack(home: home)
            try stack.initialize(sharedRoot: shared)
            let id = "import-test"
            try stack.createSite(id: id, kind: .redmine, name: "Synthetic")
            let report = stack.checkRedmineImport(from: folder, id: id, name: "Synthetic")
            try check(report.checks.first?.item == "site" && report.checks.first?.passed == false)
            try rejected { try stack.discardRedmineImport(id: "missing") }
            let token = RedmineImportCancellation()
            token.cancel()
            let imports = try stack.redmineImports()
            try check(imports.isEmpty)
        }
    }
    static func retryDiscardAndCancel() async throws {
        try await withFixture { folder in
            let shared = folder.appending(path: "shared")
            let source = folder.appending(path: "source")
            let home = folder.appending(path: "local")
            let stack = LocalStack(home: home)
            let id = "fixture"
            for path in [shared, source] {
                try fs.createDirectory(at: path, withIntermediateDirectories: false)
            }
            try stack.initialize(sharedRoot: shared)
            let registry = shared.appending(path: "sites.json")
            let original = try Data(contentsOf: registry)
            let db = try gzip(dump(), in: source)
            let sql = try Data(contentsOf: db)
            let attachments = folder.appending(path: "2026/01")
            try fs.createDirectory(at: attachments, withIntermediateDirectories: true)
            try Data("synthetic".utf8).write(to: attachments.appending(path: "fixture.txt"))
            try archive("2026", source: folder, destination: source.appending(path: "files.tar.gz"))
            try Data("services: {}\n".utf8).write(to: folder.appending(path: "compose.yaml"))
            try archive("compose.yaml", source: folder, destination: source.appending(path: "config.tar.gz"))
            let manifest = try RedmineImportInput.archives.map {
                try "\(fileDigest(source.appending(path: $0)).sha256)  \($0)\n"
            }.joined()
            try Data(manifest.utf8).write(to: source.appending(path: "SHA256SUMS"))

            func failAfterPreflight() throws -> RedmineImportProgress {
                try rejected {
                    try stack.importRedmine(from: source, id: id, name: "Synthetic") { progress in
                        if progress.completed == .checked && progress.current == nil { try? fs.removeItem(at: db) }
                    }
                }
                try sql.write(to: db)
                let imports = try stack.redmineImports()
                try check(imports.count == 1 && imports[0].completed == .checked &&
                          imports[0].current == .copied && imports[0].failure != nil)
                try rejected { try stack.createSite(id: id, kind: .redmine, name: "Synthetic") }
                try rejected { try stack.createSite(id: id, kind: .staticSite, name: "Synthetic") }
                let unchanged = try Data(contentsOf: registry)
                try check(unchanged == original)
                return imports[0]
            }

            #if DEBUG
            let inspection = RestoreEventLog()
            let report = stack.checkRedmineImport(from: source, id: id, reporter: inspection.reporter)
            try check(report.passed && inspection.events.first?.step == .inspectFolder)
            try check(inspection.events.contains { $0.detail == .scan && $0.amount?.unit == .bytes })
            try check(inspection.events.contains { $0.detail == .checkReferences && $0.amount?.unit == .items })
            try check(inspection.events.last?.phase == .completed)
            #endif
            let attempt = try failAfterPreflight()
            try check(stack.redmineImportDisposition(id: id) == .retry)
            let corrupt = home.appending(path: "redmine-import/broken")
            try fs.createDirectory(at: corrupt, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try Data("not json".utf8).write(to: corrupt.appending(path: "import.json"))
            let wrongMode = home.appending(path: "redmine-import/wrong-mode")
            try fs.createDirectory(at: wrongMode, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o755])
            let displayed = stack.redmineImportDisplayRecords()
            try check(displayed.count == 1 && displayed[0].site == id)
            try rejected { _ = try stack.redmineImports() }
            let status = try await stack.status(detectedPHP: [])
            try check(status.redmineImports?.count == 1 && status.redmineImports?[0].site == id)
            try fs.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrongMode.path)
            try fs.removeItem(at: wrongMode)
            try fs.removeItem(at: corrupt)
            let token = RedmineImportCancellation()
            var resumed = false
            #if DEBUG
            let copyEvents = RestoreEventLog()
            let observer: RedmineRestoreReporter? = copyEvents.reporter
            #else
            let observer: RedmineRestoreReporter? = nil
            #endif
            try rejected {
                try stack.importRedmine(id: id, retry: true, cancellation: token, reporter: observer) { progress in
                    if progress.attempt == attempt.attempt && progress.completed == .copied {
                        resumed = true
                        token.cancel()
                    }
                }
            }
            let afterCancellation = try stack.redmineImports()
            try check(resumed && afterCancellation.isEmpty)
            try check(stack.redmineImportDisposition(id: id) == .absent)
            #if DEBUG
            try check(copyEvents.events.contains { $0.step == .copyImport && $0.amount?.unit == .bytes })
            try check(copyEvents.events.last?.step == .copyImport)
            #endif
            let second = try failAfterPreflight()
            try check(second.attempt != attempt.attempt)
            try stack.discardRedmineImport(id: id)
            let afterDiscard = try stack.redmineImports()
            try check(afterDiscard.isEmpty)
            try stack.createSite(id: id, kind: .redmine, name: "Synthetic")
        }
    }

}
