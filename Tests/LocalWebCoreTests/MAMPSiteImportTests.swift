import Foundation
import XCTest
@testable import LocalWebCore

final class MAMPSiteImportTests: XCTestCase {
    func testSourceConfigMustSelectMAMPMySQLEndpoint() throws {
        let socket = "/fixture/MAMP/tmp/mysql/mysql.sock"
        for host in ["localhost", "localhost:8889", "localhost:" + socket, "127.0.0.1:8889"] {
            XCTAssertNoThrow(try requireMAMPSourceEndpoint(host: host, socket: socket, port: "8889", phpDefaultSocket: socket))
        }
        for host in [nil, "127.0.0.1:3306", "localhost:/tmp/other.sock", "localhost", "remote:8889"] {
            XCTAssertThrowsError(try requireMAMPSourceEndpoint(host: host, socket: socket, port: "8889",
                                                                phpDefaultSocket: "/tmp/other.sock")) {
                XCTAssertTrue($0.localizedDescription.contains("DB_HOST"))
                XCTAssertTrue($0.localizedDescription.contains(socket))
                if let host { XCTAssertTrue($0.localizedDescription.contains(host)) }
            }
        }
    }
    func testWordPressConfigRewritesFourDistinctConstantsAndKeepsUnrelatedSettings() throws {
        let original = Self.config + """

        /*
        define('DB_NAME', 'commented_example');
        */
        define('WP_DEBUG', false);
        """
        let rewritten = try localWordPressConfig(original.replacingOccurrences(of: "\n", with: "\r\n"))
        XCTAssertTrue(rewritten.contains("getenv('LOCALREDMINE_SITE_CONFIG')"))
        XCTAssertTrue(rewritten.contains("define('DB_HOST', 'localhost:' . $localweb_database['socket']);"))
        XCTAssertTrue(rewritten.contains("define('WP_DEBUG', false);"))
        XCTAssertTrue(rewritten.contains("define('DB_NAME', 'commented_example');"))
        XCTAssertTrue(rewritten.contains("$table_prefix = 'custom_';"))
        XCTAssertFalse(rewritten.contains("db;fixture"))
        XCTAssertFalse(rewritten.contains("define( 'DB_NAME', 'mamp_blog' );"))
        XCTAssertThrowsError(try localWordPressConfig(rewritten))
        XCTAssertThrowsError(try localWordPressConfig(original.replacingOccurrences(of: "DB_HOST", with: "DB_USER")))
        XCTAssertThrowsError(try localWordPressConfig(original + "\nif (true) define('DB_NAME', 'duplicate');"))
        XCTAssertThrowsError(try localWordPressConfig(original.replacingOccurrences(of: "DB_USER", with: "OTHER")))
    }

    func testCredentialsRequireLiteralsAndRejectResidualPasswords() throws {
        for value in ["$value", "getenv('DB')", "PREFIX", "'a' . 'b'", "\"value$user\""] {
            XCTAssertThrowsError(try localWordPressConfig(Self.config.replacingOccurrences(of: "'db;fixture'", with: value)))
        }
        for field in [#""fixture""#, "'localhost'", "'mamp_blog'"] {
            XCTAssertThrowsError(try localWordPressConfig(Self.config.replacingOccurrences(of: field, with: "someFunction()")))
        }
        XCTAssertThrowsError(try localWordPressConfig(Self.config + "\n// db;fixture")) {
            XCTAssertFalse($0.localizedDescription.contains("db;fixture"))
        }
        let escaped = Self.config.replacingOccurrences(of: "'db;fixture'", with: #"'pass\'word'"#)
        XCTAssertThrowsError(try localWordPressConfig(escaped + "\n// pass'word"))
        for short in ["", "root"] {
            XCTAssertNoThrow(try localWordPressConfig(Self.config.replacingOccurrences(of: "db;fixture", with: short) + "\n// root"))
        }
    }

    func testExcludesOnlyRootConfigBackupsAndRecordsNames() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let copy = root.appending(path: "site")
        try directory(copy.appending(path: "nested"))
        let names = ["wp-config-old.php", "wp-config.php.2024", "copy-wp-config.bak", ".wp-config.orig",
                     "old-wp-config.save", "wp-config.php~", ".wp-config.php.swp", ".wp-config.php.swo",
                     ".wp-config.php.svz", ".wp-config-local.php.unknown", "#wp-config.php#",
                     "wp-config-local.php.swp", "wp-config_php.swp", "wp-config-local.php.svz"]
        let repositories = [".git", ".svn", ".hg"]
        let keep = ["wp-config.php", "wp-config-sample.php", "wp-config-helper.js", "wp-config-guide.swf",
                    "other.bak", "nested/wp-config-old.php", "nested/.wp-config.php.svz"]
        for name in names + keep { try save("fixture content", to: copy.appending(path: name)) }
        for name in repositories {
            let history = copy.appending(path: name + "/history")
            try directory(history)
            try save("fixture history", to: history.appending(path: "version"))
        }
        let excluded = (names + repositories).sorted()
        XCTAssertEqual(try quarantineConfigBackups(in: copy, job: root), excluded)
        XCTAssertEqual(try decode([String].self, from: root.appending(path: "excluded-configs.json")), excluded)
        for name in repositories {
            let local = root.appending(path: "excluded-configs/" + name)
            XCTAssertEqual(try fs.attributesOfItem(atPath: local.path)[.posixPermissions] as? Int, 0o700)
            XCTAssertEqual(try String(contentsOf: local.appending(path: "history/version"), encoding: .utf8), "fixture history")
            XCTAssertTrue(entryIsMissing(copy.appending(path: name)))
        }
        for name in names {
            let local = root.appending(path: "excluded-configs/" + name)
            XCTAssertEqual(try String(contentsOf: local, encoding: .utf8), "fixture content")
            XCTAssertEqual(try fs.attributesOfItem(atPath: local.path)[.posixPermissions] as? Int, 0o600)
            XCTAssertTrue(entryIsMissing(copy.appending(path: name)))
        }
        for name in keep { XCTAssertFalse(entryIsMissing(copy.appending(path: name))) }
    }

    func testKeepsRootHiddenConfigDirectoryAndItsContents() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let copy = root.appending(path: "site")
        let tools = copy.appending(path: ".wp-config-tools")
        try directory(tools)
        let fixture = tools.appending(path: "notes.txt")
        try save("fixture content", to: fixture)

        XCTAssertEqual(try quarantineConfigBackups(in: copy, job: root), [])
        XCTAssertEqual(try String(contentsOf: fixture, encoding: .utf8), "fixture content")
        XCTAssertTrue(entryIsMissing(root.appending(path: "excluded-configs")))
        XCTAssertTrue(entryIsMissing(root.appending(path: "excluded-configs.json")))
    }

    func testURLReplacementRespectsPathHostAndPortBoundariesAndProtectsDestination() throws {
        let old = "http://localhost:8888/site"
        let new = old + "/new"
        let regex = try NSRegularExpression(pattern: mampURLPattern(old, destination: new))
        for (input, expected) in [(old, new), (old + "/post", new + "/post"), (old + "?p=1", new + "?p=1"),
                                  (old + "#toc", new + "#toc"), (old + "2/post", old + "2/post"),
                                  (old + "-other", old + "-other"), (new + "/post", new + "/post"),
                                  (old + "'s-news", old + "'s-news"),
                                  ("<a href='\(old)'>", "<a href='\(new)'>"),
                                  ("url('\(old)')", "url('\(new)')"), ("url('\(new)')", "url('\(new)')"),
                                  ("<a href=\"\(old)'s-news\">", "<a href=\"\(old)'s-news\">"),
                                  ("[本文](\(old))。", "[本文](\(new))。"),
                                  ("[本文](\(new))。", "[本文](\(new))。"),
                                  (old + "/newer", new + "/newer")] {
            XCTAssertEqual(regex.stringByReplacingMatches(in: input, range: NSRange(input.startIndex..., in: input),
                                                         withTemplate: new), expected)
        }
        let host = try NSRegularExpression(pattern: mampURLPattern("http://localhost", destination: new))
        for input in ["http://localhost.test", "http://localhost:8889"] {
            XCTAssertNil(host.firstMatch(in: input, range: NSRange(input.startIndex..., in: input)))
        }
        XCTAssertEqual(mampReplacementSummary(CommandResult(code: 0, text: "23\n")), "終了コード 0、置換件数 23")
        XCTAssertEqual(mampReplacementSummary(CommandResult(code: 1, text: "diagnostic?private=value\n23")),
                       "終了コード 1、置換件数 不明")
    }

    func testPreflightIgnoresParentConfigAndRejectsMultisite() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let folder = root.appending(path: "site")
        try directory(folder)
        try save(Self.config, to: root.appending(path: "wp-config.php"))
        XCTAssertThrowsError(try stack.importMAMPSite(folder: folder, id: "blog")) { error in
            XCTAssertTrue(error.localizedDescription.contains("直下に通常の wp-config.php"))
        }
        XCTAssertTrue(entryIsMissing(stack.layout.root))
        let path = folder.appending(path: "wp-config.php")
        try save(Self.config + "\ndefine('MULTISITE', true);\n", to: path)
        XCTAssertThrowsError(try stack.importMAMPSite(folder: folder, id: "blog")) { error in
            XCTAssertTrue(error.localizedDescription.contains("既存マルチサイトの移行"))
        }
        try save(Self.config + "\n/*\ndefine('MULTISITE', true);\n*/\ndefine('MULTISITE', false);\n", to: path)
        let site = try MAMPWordPressConfig(folder: folder).site
        XCTAssertFalse(site.multisite)
        XCTAssertEqual(site.database, "mamp_blog")
        XCTAssertEqual(site.tablePrefix, "custom_")
    }

    #if DEBUG
    func testDiscoveryAndPreflightRejectDocumentRootAndPreflightRejectsNestedWordPress() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let htdocs = root.appending(path: "htdocs")
        let blog = htdocs.appending(path: "blog")
        let nested = blog.appending(path: ".wp-config-tools")
        try directory(nested)
        for folder in [htdocs, blog, nested] {
            try save(Self.config, to: folder.appending(path: "wp-config.php"))
        }
        XCTAssertEqual(Discovery.mampWordPressSites(in: htdocs).map(\.folder.lastPathComponent), ["blog"])

        let stack = LocalStack(home: root.appending(path: "local"))
        let operations = MAMPSiteImportOperations(
            requireStopped: { XCTFail("MAMP の稼働確認前に拒否する必要があります") },
            dump: { _, _ in throw LocalWebError("unexpected dump") },
            compare: { _ in XCTFail("unexpected compare") },
            importDB: { _, _, _ in XCTFail("unexpected import") },
            start: { _ in XCTFail("unexpected start") }
        )
        let alias = root.appending(path: "alias")
        try fs.createSymbolicLink(at: alias, withDestinationURL: htdocs)
        for (folder, message) in [(htdocs, "他のサイトを含む"), (alias, "他のサイトを含む"),
                                  (blog, "入れ子の wp-config.php")] {
            XCTAssertThrowsError(try stack.importMAMPSiteForTesting(folder: folder, id: "blog", path: nil, name: nil,
                                                          php: nil, documentRoots: { [htdocs] },
                                                          operations: operations)) { error in
                XCTAssertTrue(error.localizedDescription.contains(message), error.localizedDescription)
            }
        }
        XCTAssertTrue(entryIsMissing(stack.layout.root))
    }
    #endif

    func testRewriteAdjustsOnlyWordPressBlockAndRecordsBackupAndWarning() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let source = root.appending(path: "source.htaccess")
        let copy = root.appending(path: ".htaccess")
        let backup = root.appending(path: "original-htaccess")
        let original = """
            RewriteBase /legacy/blog/
            RewriteRule ^custom$ /legacy/blog/custom [L]
            # BEGIN WordPress
            <IfModule mod_rewrite.c>
            RewriteEngine On
              RewriteBase\t/legacy/blog/
            RewriteRule ^index\\.php$ - [L]
            RewriteRule "/legacy/blog/(.*)" "/legacy/blog/index.php?q=$1" [L]
            RewriteRule ^other$ /legacy/blogger/index.php [L]
            </IfModule>
            # END WordPress
            RewriteRule ^after$ /legacy/blog/after [L]
            """.replacingOccurrences(of: "\n", with: "\r\n")
        try save(original, to: source)
        try fs.copyItem(at: source, to: copy)
        try fs.setAttributes([.posixPermissions: 0o640], ofItemAtPath: copy.path)
        let warnings = try adjustMAMPRewriteRules(at: copy, home: "http://localhost:8888/legacy/blog/",
                                                 url: URL(string: "http://localhost:28080/team/new")!,
                                                 backup: backup, job: root)
        let expected = original.replacingOccurrences(of: "  RewriteBase\t/legacy/blog/", with: "  RewriteBase\t/team/new/")
            .replacingOccurrences(of: "\"/legacy/blog/index.php?q=$1\"", with: "\"/team/new/index.php?q=$1\"")
        XCTAssertEqual(try Data(contentsOf: copy), Data(expected.utf8))
        XCTAssertEqual(try Data(contentsOf: backup), Data(original.utf8))
        XCTAssertEqual(try Data(contentsOf: source), Data(original.utf8))
        XCTAssertEqual(try fs.attributesOfItem(atPath: copy.path)[.posixPermissions] as? Int, 0o640)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(try XCTUnwrap(warnings.first).contains("WordPress ブロック外"))
        let record = try String(contentsOf: root.appending(path: "wp-htaccess.txt"), encoding: .utf8)
        XCTAssertTrue(record.contains("6 行目 RewriteBase"))
        XCTAssertTrue(record.contains("8 行目 RewriteRule"))
        XCTAssertFalse(record.contains("/legacy/"))
        XCTAssertFalse(record.contains("?q="))
        XCTAssertTrue(record.contains(try XCTUnwrap(warnings.first)))
    }

    func testRewriteSupportsRootHomeWithoutChangingCustomTargets() throws {
        let root = try temporaryFolder()
        defer { try? removeIfPresent(root) }
        let file = root.appending(path: ".htaccess")
        let original = """
            # BEGIN WordPress
            RewriteBase /
            RewriteRule . /index.php [L]
            RewriteRule ^external$ /other/ [L]
            # END WordPress
            """
        let bom = Data([0xef, 0xbb, 0xbf])
        try (bom + Data(original.utf8)).write(to: file)
        let warnings = try adjustMAMPRewriteRules(at: file, home: "http://localhost:8888",
                                                 url: URL(string: "http://localhost:28080/new")!,
                                                 backup: root.appending(path: "backup"), job: root)
        let expected = """
            # BEGIN WordPress
            RewriteBase /new/
            RewriteRule . /new/index.php [L]
            RewriteRule ^external$ /other/ [L]
            # END WordPress
            """
        XCTAssertEqual(try Data(contentsOf: file), bom + Data(expected.utf8))
        XCTAssertEqual(warnings.count, 1)
        XCTAssertTrue(try XCTUnwrap(warnings.first).contains("自動調整できない"))
    }

    func testPermalinkVerificationFailsOnHTTP403AndSkipsWhenNoPublishedPost() throws {
        let site = try XCTUnwrap(URL(string: "http://localhost:28080/blog"))
        let permalink = "http://localhost:28080/blog/hello/"
        let post = CommandResult(code: 0, text: #"[{"ID":1,"url":"\#(permalink)"}]"#)
        XCTAssertThrowsError(try verifyMAMPPermalink(url: site, list: { post }, request: { target in
            XCTAssertEqual(target.absoluteString, permalink)
            return CommandResult(code: 0, text: "403")
        })) { error in
            XCTAssertTrue(error.localizedDescription.contains("パーマリンクを開けません（.htaccess を確認"))
            XCTAssertTrue(error.localizedDescription.contains("HTTP 403"))
        }
        XCTAssertNoThrow(try verifyMAMPPermalink(url: site, list: { post }, request: { _ in
            CommandResult(code: 0, text: "200")
        }))
        XCTAssertNoThrow(try verifyMAMPPermalink(url: site, list: { CommandResult(code: 0, text: "[]") }, request: { _ in
            XCTFail("公開済み投稿がなければ HTTP リクエストは不要です")
            return CommandResult(code: 1, text: "")
        }))
        let external = CommandResult(code: 0, text: #"[{"ID":1,"url":"http://example.test/blog/hello/"}]"#)
        XCTAssertThrowsError(try verifyMAMPPermalink(url: site, list: { external }, request: { _ in
            XCTFail("取り込み先と異なるホストへアクセスしてはいけません")
            return CommandResult(code: 1, text: "")
        }))
    }

    static let config = #"""
        <?php
        define( 'DB_NAME', 'mamp_blog' );
        define("DB_USER", "fixture");
        define('DB_PASSWORD', 'db;fixture'); // retain the comment
        define('DB_HOST', 'localhost');
        define('DB_CHARSET', 'utf8mb4');
        define('DB_COLLATE', '');
        define('AUTH_KEY', 'fixture-auth-key');
        define('SECURE_AUTH_KEY', 'fixture-secure-auth-key');
        define('LOGGED_IN_KEY', 'fixture-logged-in-key');
        define('NONCE_KEY', 'fixture-nonce-key');
        define('AUTH_SALT', 'fixture-auth-salt');
        define('SECURE_AUTH_SALT', 'fixture-secure-auth-salt');
        define('LOGGED_IN_SALT', 'fixture-logged-in-salt');
        define('NONCE_SALT', 'fixture-nonce-salt');
        $table_prefix = 'custom_';
        """#

    static func standardConfig(extra: String = "") -> String {
        config + "\n" + extra + "\n" + """
        if ( ! defined( 'WP_DEBUG' ) ) {
            define( 'WP_DEBUG', false );
        }
        if ( ! defined( 'ABSPATH' ) ) {
            define( 'ABSPATH', __DIR__ . '/' );
        }
        require_once ABSPATH . 'wp-settings.php';
        """
    }

    private func temporaryFolder() throws -> URL {
        let folder = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        try directory(folder)
        return folder
    }
}
