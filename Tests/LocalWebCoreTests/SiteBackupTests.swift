import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class SiteBackupTests: XCTestCase {
    func testSystemTemporaryAliasKeepsUserLinksBlocked() throws {
        let folder = URL(fileURLWithPath: "/tmp").appending(path: "lws-archive-" + UUID().uuidString)
        guard mkdir(folder.path, 0o700) == 0 else { throw POSIXError(.EIO) }
        defer { try? removeIfPresent(folder) }
        let file = folder.appending(path: "item")
        let handle = try SiteBackupArchive.output(file)
        try handle.write(contentsOf: Data([42]))
        try handle.close()
        let reader = try SiteBackupArchive.input(file)
        defer { try? reader.close() }
        XCTAssertEqual(try reader.readToEnd(), Data([42]))
        let link = folder.appending(path: "link")
        try fs.createSymbolicLink(at: link, withDestinationURL: folder)
        XCTAssertThrowsError(try SiteBackupArchive.input(link.appending(path: "item")))
        XCTAssertThrowsError(try SiteBackupArchive.output(link.appending(path: "new")))
    }

    func testVaultAndArchiveBoundaries() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let stack = LocalStack(home: base.appending(path: "local"))
        let settings = Settings(sharedRoot: base.appending(path: "shared"), brewPrefix: base, sitePort: 45190, healthPort: 45191)
        let source = settings.htdocs.appending(path: "example")
        for path in [source, stack.layout.data, stack.layout.backups, settings.dumps] { try directory(path, privateAccess: true) }
        let body = source.appending(path: "body")
        try Data("body".utf8).write(to: body)
        XCTAssertEqual(chmod(body.path, 0o711), 0)
        let vault = try BackupVault(stack: stack, settings: settings, location: nil, allowShared: false)
        for root in [settings.htdocs, source, stack.layout.data, settings.sharedRoot] {
            XCTAssertThrowsError(try BackupVault(stack: stack, settings: settings, location: root.appending(path: "vault"), allowShared: false))
        }
        let generation = UUID()
        let manifest = SiteBackupManifest(formatVersion: 1, generation: generation, createdAt: "2026-12-06T00:00:00Z",
            appVersion: LocalStack.version, siteID: "example", creationId: UUID(), name: "Example", kind: .staticSite,
            originalURL: "http://localhost:45190/example/", path: "example", php: nil, hasDatabase: false, database: nil,
            members: try SiteBackupArchive.inventory(source), exclusions: [:], acquisition: "site-quiesced",
            checks: ["sha256"], secretTypes: ["site-files"], purpose: "manual")
        let record = try vault.publish(manifest, source: source, sql: nil)
        XCTAssertEqual(try vault.read(generation).creationId, manifest.creationId)
        try directory(stack.layout.state, privateAccess: true)
        for other in [UUID(uuidString: String(manifest.creationId!.uuidString.prefix(8)) + "-1111-2222-3333-444444444444"), nil] {
            let current = manifest.site(id: "example", path: "example", creation: other, schema: nil)
            XCTAssertThrowsError(try stack.beginBackupRestore(current, settings: settings, vault: vault, id: generation, recovery: nil)) {
                XCTAssertEqual(($0 as? LocalWebError)?.message, backupError("identity", "example").message)
            }
            XCTAssertTrue(entryIsMissing(try stack.backupJournal("example")))
        }
        let archive = vault.archive(generation)
        let data = try Data(contentsOf: archive)
        for index in [16, data.count - 1] {
            var changed = data
            changed[index] ^= 1
            try changed.write(to: archive)
            XCTAssertThrowsError(try vault.read(generation))
            XCTAssertEqual(try vault.list().first?.verification, "suspect")
        }
        try fs.removeItem(at: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try (data + Data([0])).write(to: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try data.dropLast().write(to: archive)
        XCTAssertThrowsError(try vault.read(generation))
        try data.write(to: archive)
        let extra = vault.generation(generation).appending(path: "extra")
        try Data().write(to: extra)
        XCTAssertThrowsError(try vault.read(generation))
        try fs.removeItem(at: extra)
        let unknown = vault.folder.appending(path: ".capture-" + UUID().uuidString)
        try directory(unknown, privateAccess: true)
        try vault.cleanReservations()
        XCTAssertTrue(fs.fileExists(atPath: unknown.path))
        XCTAssertEqual(try vault.list().map(\.generation), [generation])
        try fs.createSymbolicLink(at: source.appending(path: "outside"), withDestinationURL: base)
        XCTAssertThrowsError(try vault.publish(manifest, source: source, sql: nil))
        XCTAssertEqual(try vault.read(generation).generation, record.generation)
        XCTAssertTrue(try vault.change(generation, action: "pin").pinned)
        XCTAssertThrowsError(try vault.change(generation, action: "delete"))
        _ = try vault.change(generation, action: "unpin")
        _ = try vault.change(generation, action: "freeze")
        XCTAssertThrowsError(try vault.change(generation, action: "delete"))
        _ = try vault.change(generation, action: "unfreeze")

        var json = try XCTUnwrap(JSONSerialization.jsonObject(with: backupJSON(manifest)) as? [String: Any])
        for bad in ["/absolute", "site/../escape", "site//double", "site/body/subfile", "site/BODY"] {
            var members = try XCTUnwrap(json["members"] as? [[String: Any]])
            var item = members[1]
            item["path"] = bad
            members.append(item)
            json["members"] = members
            let decoded = try JSONDecoder().decode(SiteBackupManifest.self, from: JSONSerialization.data(withJSONObject: json))
            XCTAssertThrowsError(try SiteBackupArchive.validate(decoded), bad)
            json["members"] = Array(members.dropLast())
        }
        _ = try vault.change(generation, action: "delete")
        XCTAssertTrue(try vault.list().isEmpty)
    }
}

extension SiteBackupTests {
    func testRedmineAssessmentUsesTheRecordedReleasesOfficialFilesAndStandardGems() throws {
        let app = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(app) }
        let migrations = app.appending(path: "db/migrate")
        try directory(migrations, privateAccess: true)
        try Data("official Gemfile".utf8).write(to: app.appending(path: "Gemfile"))
        try Data("official migration".utf8).write(to: migrations.appending(path: "123_create_fixture.rb"))
        let hashes = try RedmineBackupCode.Reference.shippedFiles(app)
        XCTAssertEqual(try RedmineDistribution.migrationIDs(in: app), [123])
        let distribution = try XCTUnwrap(RedmineDistribution(recordedVersion: "7.10.0", sha256: String(repeating: "a", count: 64)))
        let lock = "GEM\n  remote: https://rubygems.org/\n  specs:\n    release-dependency (1.0)\n"
        try Data(lock.utf8).write(to: app.appending(path: "Gemfile.lock"))
        let reference = try RedmineBackupCode.Reference(distribution: distribution, hashes: hashes, standardApp: app)
        XCTAssertEqual(reference.gemNames, ["release-dependency"])

        var backedUp = hashes
        backedUp["Gemfile.local"] = SiteBackupArchive.digest(Data("gem 'puma', group: :production\n".utf8))
        backedUp["Gemfile.lock"] = SiteBackupArchive.digest(Data(lock.utf8))
        func assess(_ lock: String) throws -> RedmineImportAssessment {
            let files = backedUp.map {
                BackupMember(path: "site/app/" + $0.key, kind: .file, size: 0, sha256: $0.value, executeBits: 0)
            }
            return try RedmineBackupCode.assess(files, read: { _, _ in Data(lock.utf8) }, using: reference)
        }
        XCTAssertEqual(try assess(lock).classification, .standard)
        backedUp["Gemfile"] = SiteBackupArchive.emptyHash
        let changed = try assess(lock + "    backup-only-gem (1.0)\n")
        XCTAssertEqual(changed.classification, .requiresTrust)
        XCTAssertTrue(changed.reasons.joined().contains("Gemfile"))
        XCTAssertTrue(changed.reasons.joined().contains("backup-only-gem"))
    }

    func testConnectionOptionsCleanupAndPrivateDirectoryRequiredByPing() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let layout = Layout(root: base)
        try directory(layout.run, privateAccess: true)
        let db = Database(settings: Settings(sharedRoot: base, brewPrefix: base, sitePort: 45901, healthPort: 45902), layout: layout)
        func path() -> URL { layout.run.appending(path: ".connection-options-" + UUID().uuidString + ".cnf") }
        let orphan = path(), link = path(), dir = path(), hardlink = path()
        let other = layout.run.appending(path: ".connection-options-not-a-uuid.cnf")
        try Data().write(to: orphan)
        try Data().write(to: other)
        try fs.createSymbolicLink(at: link, withDestinationURL: other)
        try fs.linkItem(at: other, to: hardlink)
        try directory(dir, privateAccess: true)
        try db.cleanOldConnectionOptions()
        XCTAssertFalse(entryIsMissing(orphan))
        try db.cleanOldConnectionOptions(now: Date().addingTimeInterval(90_000))
        XCTAssertTrue(entryIsMissing(orphan))
        for file in [link, other, dir, hardlink] { XCTAssertFalse(entryIsMissing(file)) }
        XCTAssertEqual(chmod(layout.run.path, 0o755), 0)
        XCTAssertThrowsError(try db.checkedPing()) {
            XCTAssertEqual(($0 as? LocalWebError)?.message, StoredMessage("database.options-private", layout.run.path))
        }
        XCTAssertThrowsError(try db.cleanOldConnectionOptions())
        var stat = stat()
        XCTAssertEqual(lstat(layout.run.path, &stat), 0)
        XCTAssertEqual(stat.st_mode & 0o777, 0o755)
    }

    func testMultisiteRequiresOriginalPortAndPath() throws {
        let network = BackupMultisite(mode: .subdirectory, siteCount: 2, networkURL: "http://localhost:45190/network/")
        XCTAssertNoThrow(try network.requireDestination(port: 45190, path: "network"))
        XCTAssertThrowsError(try network.requireDestination(port: 45191, path: "network"))
        XCTAssertThrowsError(try network.requireDestination(port: 45190, path: "copy"))
    }

    func testNetworkTypeMustMatchStaticConfiguration() throws {
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        let settings = Settings(sharedRoot: base, brewPrefix: base, sitePort: 45901, healthPort: 45902)
        let stack = LocalStack(home: base)
        let site = Site(id: "blog", name: "Blog", path: "blog", kind: .wordpress, database: "lw_blog", php: "8.3")
        try directory(base, privateAccess: true)
        try Data().write(to: base.appending(path: ".htaccess"))
        let config = """
        <?php
        \(localWordPressConnectionBlock)
        $table_prefix='wp_';
        define('MULTISITE', true);
        define('SUBDOMAIN_INSTALL', true);
        define('DOMAIN_CURRENT_SITE','localhost:45901');
        define('PATH_CURRENT_SITE','/blog/');
        define('SITE_ID_CURRENT_SITE',1);
        define('BLOG_ID_CURRENT_SITE',1);
        if (!defined('ABSPATH')) { define('ABSPATH',__DIR__.'/'); }
        require_once ABSPATH.'wp-settings.php';
        """
        let file = base.appending(path: "wp-config.php")
        try Data(config.utf8).write(to: file)
        XCTAssertEqual(try stack.backupWordPressConfiguration(site, folder: base, settings: settings)?.mode, .subdomain)
        for declaration in ["define('SUBDOMAIN_INSTALL', false);", "define('SUNRISE', true);"] {
            let ambiguous = config.replacingOccurrences(of: "$table_prefix=", with: declaration + "\n$table_prefix=")
            try Data(ambiguous.utf8).write(to: file)
            XCTAssertThrowsError(try stack.backupWordPressConfiguration(site, folder: base, settings: settings))
        }
    }

    func testRedmineExclusionsSecretClassesAndOfflineCache() throws {
        for name in ["app/log", "app/tmp/cache/f", "app/vendor/bundle/x", "app/vendor/cache/a.gem", "app/.bundle/config"] {
            XCTAssertTrue(FullRedmineMetadata.excludes(name), name)
        }
        for name in ["app/config/database.yml", "app/plugins/log", "app/logbook", "app/Gemfile.lock", "files/tmp"] {
            XCTAssertFalse(FullRedmineMetadata.excludes(name), name)
        }
        XCTAssertEqual(FullRedmineMetadata.secretTypes(cipherKey: true),
                       ["database-contents", "database-credentials", "secret_key_base/secret_token", "application-configuration", "attachments", "database_cipher_key"])
        let base = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(base) }
        try directory(base, privateAccess: true)
        let stack = LocalStack(home: base)
        XCTAssertThrowsError(try stack.requireFullGemCache(nil))
        XCTAssertThrowsError(try stack.requireFullGemCache(base))
    }
}

extension SiteBackupTests {
    func testRedmineImportAssessmentAndConsent() throws {
        var hashes = RedmineRelease.backupFileHashes
        hashes["Gemfile.local"] = SiteBackupArchive.digest(Data("gem 'puma', group: :production\n".utf8))
        for (name, value) in RedmineConfiguration.managedRailsSettings {
            hashes["config/" + name] = SiteBackupArchive.digest(Data(value.utf8))
        }
        hashes["config/configuration.yml"] = SiteBackupArchive.emptyHash
        hashes["Gemfile.lock"] = SiteBackupArchive.emptyHash
        var lock = "GEM\n  remote: https://rubygems.org/\n  specs:\n    rails (8.1.0)\n"
        func assess() throws -> RedmineImportAssessment {
            let members = hashes.map { BackupMember(path: "site/app/" + $0.key, kind: .file, size: 0, sha256: $0.value, executeBits: 0) }
            return try RedmineBackupCode.assess(members) { path, _ in
                Data((path == "Gemfile.lock" ? lock : "Redmine::Plugin.register :demo do\n  name 'Demo'\nend\n").utf8)
            }
        }
        hashes["plugins/demo/init.rb"] = SiteBackupArchive.emptyHash
        hashes["themes/example/css/application.css"] = SiteBackupArchive.emptyHash
        let standard = try assess()
        XCTAssertEqual(standard.classification, .standard)
        XCTAssertEqual(standard.managedSettings, ["config/configuration.yml"])
        XCTAssertTrue(standard.reasons.isEmpty)
        for trust in [false, true] { XCTAssertNoThrow(try standard.requireAdmission(trustingCode: trust)) }
        for placed in [false, true] {
            let notes = RedmineImportAssessment.settingsNotes(standard.managedSettings, placed: placed)
            XCTAssertEqual(notes.count, 1)
            XCTAssertTrue(notes[0].contains("config/configuration.yml"))
        }
        hashes["Gemfile"] = SiteBackupArchive.emptyHash
        hashes.removeValue(forKey: "Rakefile")
        hashes["plugins/demo/lib/hook.rb"] = SiteBackupArchive.emptyHash
        hashes["themes/bright/javascripts/theme.js"] = SiteBackupArchive.emptyHash
        lock += "    fixture-extra (1.0)\n"
        let code = try assess()
        XCTAssertEqual(code.classification, .requiresTrust)
        XCTAssertThrowsError(try code.requireAdmission(trustingCode: false))
        XCTAssertNoThrow(try code.requireAdmission(trustingCode: true))
        for detail in ["Gemfile", "Rakefile", "demo", "bright", "fixture-extra", "rubygems.org"] {
            XCTAssertTrue(code.reasons.joined().contains(detail))
        }
        for n in 0..<24 { hashes[String(format: "extra-%02d.rb", n)] = SiteBackupArchive.emptyHash }
        let limited = try assess().reasons.joined()
        XCTAssertTrue(limited.contains("26"))
        XCTAssertTrue(limited.contains("extra-19.rb"))
        XCTAssertFalse(limited.contains("extra-20.rb"))
        for (header, detail) in [("GIT\n  remote: ssh://account@private.invalid/private", "GIT"),
                                 ("PATH\n  remote: /private/fixture", "PATH"),
                                 ("GEM\n  remote: https://account:credential@mirror.invalid/private?q=private", "mirror.invalid")] {
            let old = lock
            lock += header + "\n"
            let unavailable = try assess()
            XCTAssertEqual(unavailable.classification, .unavailable)
            XCTAssertTrue(unavailable.reasons.joined().contains(detail))
            XCTAssertFalse(unavailable.reasons.joined().contains("private"))
            XCTAssertFalse(unavailable.reasons.joined().contains("credential"))
            for trust in [false, true] { XCTAssertThrowsError(try unavailable.requireAdmission(trustingCode: trust)) }
            lock = old
        }
    }

    func testRedmineBackupStoresLinkTextWithoutFollowingIt() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        try directory(root, privateAccess: true)
        defer { try? removeIfPresent(root) }
        let link = root.appending(path: "external")
        try fs.createSymbolicLink(atPath: link.path, withDestinationPath: "../absent")
        let entries = try SiteBackupArchive.inventory(root, named: "site/app", recordLinks: true)
        XCTAssertEqual(entries.last?.kind, .symbolicLink)
        XCTAssertEqual(entries.last?.sha256, SiteBackupArchive.digest(Data("../absent".utf8)))
        let assessment = try RedmineBackupCode.assess(entries) { _, _ in nil }
        XCTAssertEqual(assessment.classification, .unavailable)
        XCTAssertTrue(assessment.reasons.joined().contains("external"))
        XCTAssertThrowsError(try SiteBackupArchive.inventory(root))
    }
}
