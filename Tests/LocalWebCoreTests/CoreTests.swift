import Darwin
import Foundation
import XCTest
@testable import LocalWebCore

final class CoreTests: XCTestCase {
    func testDatabaseSocketPinCannotReachReplacementListener() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let socket = root.appending(path: "db.sock")
        let endpoint = Endpoint.unix(socket.path)
        func makeListener() throws -> Int32 {
            let fd = try endpoint.openSocket()
            guard try endpoint.address({ Darwin.bind(fd, $0, $1) }) == 0, listen(fd, 8) == 0 else {
                close(fd)
                throw POSIXError(.init(rawValue: errno) ?? .EIO)
            }
            return fd
        }
        let pin = root.appending(path: "pin")
        let process = try XCTUnwrap(identity(getpid()))
        let original = try makeListener()
        do { try pinDatabaseSocket(socket, at: pin, process: process) }
        catch { close(original); throw error }
        close(original)
        try removeIfPresent(socket)
        let replacement = try makeListener()
        defer { close(replacement) }
        XCTAssertNoThrow(try requireDatabasePeer(socket, process: process))
        XCTAssertThrowsError(try requireDatabasePeer(pin, process: process))
        try Endpoint.unix(pin.path).checkUnused(removeStaleSocket: false)
        XCTAssertFalse(entryIsMissing(pin))
    }

    func testRepeatedCommandsReleaseTemporaryDescriptors() throws {
        func openUnlinkedFiles() throws -> Set<UInt64> {
            let descriptors = try fs.contentsOfDirectory(atPath: "/dev/fd").compactMap(Int32.init)
            return Set(descriptors.compactMap { fd in
                var info = stat()
                guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG, info.st_nlink == 0 else { return nil }
                return info.st_ino
            })
        }
        let before = try openUnlinkedFiles()
        for _ in 0..<16 {
            XCTAssertTrue(command(URL(fileURLWithPath: "/usr/bin/true"), []).ok)
        }
        XCTAssertTrue(try openUnlinkedFiles().subtracting(before).isEmpty)
    }

    func testCommandDistinguishesLaunchFailureFromTimeout() {
        let missing = command(fs.temporaryDirectory.appending(path: UUID().uuidString), [])
        let timedOut = command(URL(fileURLWithPath: "/bin/sleep"), ["3"], timeout: 0.05)
        XCTAssertEqual(missing.code, -1)
        XCTAssertEqual(timedOut.code, -1)
        XCTAssertTrue(missing.text.contains("起動"))
        XCTAssertTrue(timedOut.text.contains("タイムアウト"))
    }

    func testStalePIDRecordCannotAuthorizeSignal() throws {
        let actual = try XCTUnwrap(identity(getpid()))
        let stale = ProcessIdentity(pid: actual.pid, start: actual.start - 1, executable: actual.executable)
        let replaced = ProcessIdentity(pid: actual.pid, start: actual.start, executable: "/bin/sh")
        XCTAssertEqual(owned(ServiceRecord(process: actual, transition: nil, error: nil)), actual)
        for identity in [stale, replaced] {
            XCTAssertNil(owned(ServiceRecord(process: identity, transition: nil, error: nil)))
            XCTAssertFalse(signalOwned(identity, 0))
        }
    }

    func testFastCGIPingResponseRequiresEndRequestAndPong() {
        let response = FastCGI.frame(6, Array("Content-Type: text/plain\r\n\r\nlocalweb-pong".utf8))
        let end = FastCGI.frame(3, Array(repeating: 0, count: 8))
        XCTAssertNil(FastCGI.pong(in: response + end.dropLast()))
        XCTAssertEqual(FastCGI.pong(in: response + end), true)
        XCTAssertEqual(FastCGI.pong(in: end), false)
    }

    func testSiteValidationRejectsTraversalAndOverlappingDirectories() throws {
        let settings = Settings(sharedRoot: canonical(fs.temporaryDirectory.appending(path: UUID().uuidString)),
                                brewPrefix: URL(fileURLWithPath: "/opt/homebrew"), sitePort: 18080, healthPort: 18079)
        func site(_ id: String, _ path: String) -> Site {
            Site(id: id, name: id, path: path, kind: .php, database: nil, php: "8.3")
        }
        XCTAssertNoThrow(try checkedSites([site("one", "example/a"), site("two", "example/b")], in: settings))
        XCTAssertThrowsError(try checkedSites([site("one", "../outside")], in: settings))
        XCTAssertThrowsError(try checkedSites([site("one", "example"), site("two", "example/a")], in: settings))

        defer { try? removeIfPresent(settings.sharedRoot) }
        let actual = settings.htdocs.appending(path: "actual")
        let alias = settings.htdocs.appending(path: "alias")
        try directory(actual)
        try fs.createSymbolicLink(at: alias, withDestinationURL: actual)
        XCTAssertThrowsError(try site("one", "alias/missing").validate(in: settings))
        if try settings.htdocs.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
            .volumeSupportsCaseSensitiveNames == false {
            XCTAssertNoThrow(try site("one", "ACTUAL/missing").validate(in: settings))
            XCTAssertThrowsError(try site("one", "ALIAS/missing").validate(in: settings))
        }
    }

    func testStatusDoesNotInspectUnpublishedHtaccess() async throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        let settings = Settings(sharedRoot: root.appending(path: "shared"), brewPrefix: root.appending(path: "brew"),
                                sitePort: 47842, healthPort: 47843)
        let site = Site(id: "demo", name: "Demo", path: "demo", kind: .staticSite, database: nil, php: nil)
        let nested = settings.htdocs.appending(path: "demo/deep")
        try directory(nested)
        for folder in [stack.layout.config, stack.layout.run, stack.layout.logs, stack.layout.data,
                       stack.layout.state, stack.layout.staging, stack.layout.backups] {
            try directory(folder)
        }
        try encode(settings, to: stack.layout.settings)
        try encode([site], to: settings.sites)
        let htaccess = nested.appending(path: ".htaccess")
        try fs.createSymbolicLink(at: htaccess, withDestinationURL: nested.appending(path: "missing"))
        let status = try await stack.status(checkPages: true, detectedPHP: [])
        XCTAssertEqual(status.services.map(\.state), [.stopped, .stopped])
        XCTAssertNil(try XCTUnwrap(status.sites.first).error)
        let rejected = Publication([site], settings: settings, available: [])
        XCTAssertTrue(rejected.sites.isEmpty)
        var active = PublishedSites()
        active.recordHtaccess(rejected, checked: [site])
        try encode(active, to: stack.publicationFile)
        try fs.removeItem(at: htaccess)
        let cached = try await stack.status(detectedPHP: [])
        XCTAssertEqual(cached.sites.first?.error, rejected.problems[site.id])
        let clean = Publication([site], settings: settings, available: [])
        XCTAssertEqual(clean.sites, [site])
        active.recordHtaccess(clean, checked: [site])
        try encode(active, to: stack.publicationFile)
        let refreshed = try await stack.status(detectedPHP: [])
        XCTAssertNil(refreshed.sites.first?.error)
        for directive in ["php_value", "php_flag", "php_admin_value", "php_admin_flag"] {
            try save("\(directive) name value", to: htaccess)
            XCTAssertTrue(Publication([site], settings: settings, available: []).sites.isEmpty)
        }
    }

    func testPendingPageResponsesAreSerialAndPreserveServiceErrors() async {
        actor Requests {
            var visits: [String] = []
            var concurrent = 0
            var peak = 0
            private var released = false
            private var waiters: [CheckedContinuation<Void, Never>] = []

            func release() {
                released = true
                for waiter in waiters { waiter.resume() }
                waiters.removeAll()
            }

            func probe(_ target: PageTarget) async -> PageResponse {
                visits.append(target.path)
                concurrent += 1
                peak = max(peak, concurrent)
                defer { concurrent -= 1 }
                if !released { await withCheckedContinuation { waiters.append($0) } }
                await Task.yield()
                return Int(target.path).map(PageResponse.http) ?? .unavailable
            }
        }
        let requests = Requests()
        let monitor = PageResponseMonitor(probe: { await requests.probe($0) })
        let paths = ["200", "302", "404", "503", "offline"]
        let apache = ProcessIdentity(pid: 42, start: 1, executable: "/fixture")
        let targets = paths.map { PageTarget(id: $0, creationId: nil, port: 47842, path: $0, php: nil, apache: apache) }
        let first = await monitor.observe(targets)
        XCTAssertTrue(first.values.allSatisfy { $0 == .checking })
        _ = await monitor.observe(targets)
        let early = await monitor.finished(waitUpTo: .milliseconds(25))
        XCTAssertTrue(early.isEmpty)
        await requests.release()
        let completed = await monitor.finished()
        XCTAssertEqual(completed["200"], .http(200))
        XCTAssertNil(completed["302"]?.problem)
        XCTAssertEqual(completed["404"]?.problem, coreText("stack.site-returned-http", "404"))
        XCTAssertEqual(completed["503"]?.problem, coreText("stack.site-returned-http", "503"))
        XCTAssertEqual(completed["offline"]?.problem, coreText("stack.cannot-check-site-s-http-response"))
        let again = await monitor.observe(targets)
        let peak = await requests.peak
        let visits = await requests.visits
        XCTAssertEqual(again, completed)
        XCTAssertEqual(peak, 1)
        XCTAssertEqual(visits, paths)
        let site = SiteStatus(id: "demo", php: "8.3", version: nil, error: "FPM")
        XCTAssertEqual(site.withPageResponse(.checking).error, "FPM")
    }

    func testHTAccessReportsDirectiveWithoutItsValue() throws {
        let folder = fs.temporaryDirectory.appending(path: UUID().uuidString)
        try directory(folder, privateAccess: true)
        defer { try? removeIfPresent(folder) }
        try save("# php_value ignored\n  PHP_Value setting placeholder\nRewriteEngine On\n",
                 to: folder.appending(path: ".htaccess"))
        let findings = try legacyDirectives(in: folder)
        XCTAssertEqual(findings.count, 1)
        XCTAssertTrue(findings[0].hasSuffix(".htaccess:2: php_value"))
    }

    func testSlowPHPPageDoesNotDelayRunningServiceStatus() async throws {
        let sitePort: UInt16 = 47842
        let healthPort: UInt16 = 47843
        try Endpoint.tcp(sitePort).checkUnused()
        try Endpoint.tcp(healthPort).checkUnused()
        guard let brew = Discovery.brewPrefix() else { throw XCTSkip("Homebrew required") }
        let installations = Discovery.php(in: brew)
        guard let php = installations.first(where: { $0.fpm != nil }) else { throw XCTSkip("PHP-FPM required") }
        let root = try makeServiceTestDirectory()
        let stack = LocalStack(home: root.appending(path: "local"))
        let shared = root.appending(path: "shared")
        defer { try? removeIfPresent(root) }
        try stack.initialize(sharedRoot: shared)
        try stack.setPorts(site: sitePort, health: healthPort)
        defer { try? stack.stop() }
        let settings = try stack.settings()
        let site = Site(id: "slow", name: "Slow PHP", path: "slow", kind: .php, database: nil, php: php.series)
        let folder = settings.htdocs.appending(path: "slow")
        try directory(folder)
        try encode([site], to: settings.sites)
        let index = folder.appending(path: "index.php")
        try save("""
            <?php
            if (file_exists(__DIR__ . '/code')) { http_response_code((int)file_get_contents(__DIR__ . '/code')); exit; }
            if (file_exists(__DIR__ . '/warm')) { usleep(4500000); }
            else { touch(__DIR__ . '/warm'); sleep(10); }
            http_response_code(200);
            """, to: index)
        try stack.start(site: site.id)
        for minimum in [Duration.seconds(10), .milliseconds(4500)] {
            // A fresh client requests a new check even within the dashboard cache interval.
            let client = LocalStack(home: stack.home)
            let began = ContinuousClock.now
            let first = try await client.status(checkPages: true, detectedPHP: installations)
            XCTAssertLessThan(began.duration(to: .now), .seconds(5))
            for name in ["apache", "mariadb", "php-fpm-\(php.series)"] {
                XCTAssertEqual(first.services.first { $0.service == name }?.state, .running)
            }
            XCTAssertEqual(first.sites.first?.pageCheckPending, true)
            XCTAssertNil(first.sites.first?.error)
            let snapshot = await client.completingPageChecks(in: first, waitUpTo: .milliseconds(850))
            XCTAssertEqual(snapshot.sites.first?.pageCheckPending, true)
            let completed = await client.completingPageChecks(in: first)
            XCTAssertGreaterThanOrEqual(began.duration(to: .now), minimum)
            XCTAssertNil(completed.sites.first?.error)
            XCTAssertNil(completed.sites.first?.pageCheckPending)
        }
        for code in [302, 404, 503] {
            try save(String(code), to: folder.appending(path: "code"))
            let client = LocalStack(home: stack.home)
            let status = try await client.status(checkPages: true, detectedPHP: installations)
            let completed = await client.completingPageChecks(in: status)
            XCTAssertEqual(completed.sites.first?.error, code < 400 ? nil : coreText("stack.site-returned-http", String(code)))
        }
        try stack.stop("php-fpm-\(php.series)")
        let stoppedFPM = try await stack.status(checkPages: true, detectedPHP: installations)
        XCTAssertNotNil(stoppedFPM.sites.first?.error)
        try stack.stop()
        XCTAssertNil(httpStatus(sitePort, path: "/slow/"))
    }

    func testHtdocsApacheConfiguration() throws {
        let root = fs.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: URL(fileURLWithPath: "/opt/homebrew"), sitePort: 28080, healthPort: 28079)
        let layout = Layout(root: root.appending(path: "local"))
        try directory(settings.htdocs.appending(path: "demo"))
        let staticFolder = settings.htdocs.appending(path: "group/static.site")
        try directory(staticFolder)
        try save("<?php echo 'fixture';", to: settings.htdocs.appending(path: "single.php"))
        let registeredSites = [
            Site(id: "demo", name: "Demo", path: "demo", kind: .php, database: nil, php: "8.3"),
            Site(id: "static", name: "Static", path: "group/static.site", kind: .staticSite, database: nil, php: nil),
            Site(id: "single", name: "Single", path: "single.php", kind: .php, database: nil, php: "8.3"),
        ]
        let htdocsModes = [nil, "8.3"].map {
            HtdocsPublication(php: $0, databasePaths: ["group/word.press", "single.php"])
        }
        for mode in [nil] + htdocsModes.map(Optional.some) {
            let include = layout.config.appending(path: "shared-apache.conf")
            let sites = Publication(mode == nil ? registeredSites : [], settings: settings, available: ["8.3"])
            let config = try apacheConfiguration(settings, layout: layout, publication: sites,
                                                 revision: "test", htdocs: mode, sharedInclude: include)
            XCTAssertEqual(config.split(separator: "\n").filter { $0.hasPrefix("Listen ") },
                           ["Listen 127.0.0.1:28080", "Listen 127.0.0.1:28079"])
            XCTAssertTrue(config.contains("DocumentRoot \"\(settings.htdocs.path)\""))
            XCTAssertTrue(config.contains("DocumentRoot \"\(layout.health.path)\""))
            XCTAssertTrue(config.contains("Define LWS_SHARED_ROOT \"\(settings.sharedRoot.path)\""))
            XCTAssertTrue(config.contains("Define LWS_HTDOCS \"\(settings.htdocs.path)\""))
            XCTAssertTrue(config.contains("Include \"\(include.path)\"\n</VirtualHost>"))
            XCTAssertTrue(config.contains("mod_autoindex.so"))
            XCTAssertTrue(config.contains("LoadModule access_compat_module "))
            let vhosts = config.components(separatedBy: "<VirtualHost 127.0.0.1:").dropFirst()
            XCTAssertEqual(vhosts.count, 2)
            for (vhost, port) in zip(vhosts, [28080, 28079]) {
                XCTAssertTrue(vhost.contains("""
                    RewriteEngine On
                        RewriteCond "%{THE_REQUEST}" "^[^[:space:]]+[[:space:]]+[a-z][a-z0-9+.-]*:" [NC,OR]
                        RewriteCond "%{REQUEST_METHOD}" "^CONNECT$" [OR]
                        RewriteCond "%{HTTP_HOST}" "!^(localhost|127[.]0[.]0[.]1)(:\(port))?$" [NC]
                        RewriteRule "^" - [R=421,L]
                    """))
                XCTAssertTrue(vhost.contains("ErrorDocument 421 default"))
            }
            let deniedURLs = config.split(separator: "\n").compactMap { line -> String? in
                let rule = line.trimmingCharacters(in: .whitespaces)
                guard rule.hasPrefix("RewriteRule \""), rule.hasSuffix("\" - [F]") else { return nil }
                return String(rule.dropFirst("RewriteRule \"".count).dropLast("\" - [F]".count))
            }
            for file in [".env", ".htaccess", "notes~", "a.php.BAK", "a.php.old", "a.php.orig",
                         "a.php.org", "a.php.save", "a.php.2", "WP-CONFIG.php", "wp-config", "wp-config-local",
                         "example.PHP57", "example.phtml", "example.phar", "example.phps", "part.INC",
                         "dump.SQL", "dump.sql.gz", "dump.SQL.ZIP"] {
                for url in ["/dir/\(file)", "/dir/\(file)/", "/dir/\(file)/extra"] {
                    XCTAssertTrue(deniedURLs.contains { matches(url, $0) }, url)
                }
            }
            for url in ["/dir/index.php", "/dir/index.php/extra.html"] {
                XCTAssertEqual(deniedURLs.contains { matches(url, $0) }, mode != nil && mode?.php == nil, url)
            }
            for url in ["/dir/index.html", "/dir/wp-configuration-guide.html", "/dir/php.html"] {
                XCTAssertFalse(deniedURLs.contains { matches(url, $0) }, url)
            }
            XCTAssertTrue(deniedURLs.contains { matches("/.secret/info.txt", $0) })
            let protectedURLs = try XCTUnwrap(deniedURLs.first)
            XCTAssertTrue(config.contains("<If \"%{REQUEST_FILENAME} =~ m#\(protectedURLs.dropLast("(?:/|$)".count))$#\">"))
            guard let mode else {
                XCTAssertEqual(config.components(separatedBy: "RewriteEngine Off").count - 1, 2)
                for folder in [settings.htdocs.appending(path: "demo"), staticFolder] {
                    XCTAssertTrue(config.contains("""
                        <Directory \"\(folder.path)\">
                                AllowOverride All
                                Options FollowSymLinks
                                RewriteEngine Off
                        """))
                }
                for url in ["/group/static.site/index.php", "/GROUP/STATIC.SITE/sub/file.PHP/extra"] {
                    XCTAssertTrue(deniedURLs.contains { matches(url, $0) }, url)
                }
                for url in ["/group/static.site/index.html", "/group/staticXsite/file.php", "/demo/index.php", "/single.php"] {
                    XCTAssertFalse(deniedURLs.contains { matches(url, $0) }, url)
                }
                XCTAssertTrue(config.contains("<LocationMatch \"^\">\n        <If \"%{REQUEST_FILENAME} =~ m#(?i)^"))
                XCTAssertEqual(config.components(separatedBy: "SetHandler ").count - 1, 4)
                let fileRule = try XCTUnwrap(config.split(separator: "\n").compactMap { line -> String? in
                    guard let start = line.range(of: "m#(?i)^"), let end = line.range(of: "$#"), start.upperBound < end.lowerBound else { return nil }
                    return "(?i)^" + line[start.upperBound..<end.lowerBound].replacingOccurrences(of: "\\\\", with: "\\") + "$"
                }.first)
                XCTAssertTrue(matches(staticFolder.appending(path: "sub/INDEX.PHP").path, fileRule))
                XCTAssertFalse(matches(staticFolder.appending(path: "index.html").path, fileRule))
                XCTAssertFalse(matches(settings.htdocs.appending(path: "demo/index.php").path, fileRule))
                XCTAssertTrue(config.contains(#"<LocationMatch "^/single\.php$">"#))
                XCTAssertTrue(config.contains(#"<Files "probe-demo.php">"#))
                XCTAssertTrue(config.contains("Header set X-Localweb-Revision test"))
                continue
            }
            XCTAssertFalse(config.contains("RewriteEngine Off"))
            XCTAssertFalse(config.contains("AllowOverride All"))
            XCTAssertFalse(config.contains("FollowSymLinks"))
            XCTAssertTrue(config.contains("Options None\n        AllowOverride AuthConfig FileInfo Limit Options=Indexes\n"))
            XCTAssertTrue(config.contains("AllowOverrideList DirectoryIndex IndexIgnore ErrorDocument"))
            XCTAssertTrue(config.contains("<If \"true\">\n            Options +SymLinksIfOwnerMatch\n        </If>\n    </Directory>"))
            for url in ["/.secret/info.txt", "/group/WORD.PRESS", "/group/word.press/index.php", "/single.php"] {
                XCTAssertTrue(deniedURLs.contains { matches(url, $0) }, url)
            }
            for url in ["/group/wordXpress/index.html", "/group/word.press-other/", "/single.php.html"] {
                XCTAssertFalse(deniedURLs.contains { matches(url, $0) }, url)
            }
            if let php = mode.php {
                XCTAssertTrue(config.contains("DirectoryIndex index.php index.html"))
                XCTAssertTrue(config.contains(#"<LocationMatch "(?i)\.php(?:/|$)">"#))
                XCTAssertTrue(config.contains("SetHandler \"proxy:unix:\(layout.socket("php-fpm-\(php)").path)|fcgi://localhost\""))
            } else {
                XCTAssertTrue(config.contains("DirectoryIndex index.html"))
                XCTAssertFalse(config.contains("SetHandler"))
            }
        }
    }

    func testSharedConfigurationCreatesMissingFilesAndPreservesExistingFile() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root, brewPrefix: root, sitePort: 28080, healthPort: 28079)
        let apache = root.appending(path: SharedConfiguration.apacheName)
        let php = root.appending(path: SharedConfiguration.phpName)
        try SharedConfiguration.initialize(in: settings)
        XCTAssertTrue(try String(contentsOf: apache, encoding: .utf8).contains("${LWS_HTDOCS}"))
        XCTAssertTrue(try String(contentsOf: php, encoding: .utf8).contains("conf.d"))
        let userINI = "memory_limit = 73M\n"
        try save(userINI, to: php)
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        try fs.setAttributes([.modificationDate: date, .posixPermissions: 0o640], ofItemAtPath: php.path)
        try removeIfPresent(apache)
        try SharedConfiguration.initialize(in: settings)
        XCTAssertTrue(fs.fileExists(atPath: apache.path))
        XCTAssertEqual(try String(contentsOf: php, encoding: .utf8), userINI)
        let attributes = try fs.attributesOfItem(atPath: php.path)
        XCTAssertEqual(attributes[.modificationDate] as? Date, date)
        XCTAssertEqual(attributes[.posixPermissions] as? Int, 0o640)
    }

    func testSharedApacheRejectsRuntimeDirectives() throws {
        let allowed = """
        # Listen 9000
        <Directory "${LWS_HTDOCS}">
            DirectoryIndex home.html
        </Directory>
        Header set X-Example yes
        """
        XCTAssertNoThrow(try SharedConfiguration.validateApache(Data(allowed.utf8)))
        for directive in [
            "LiStEn 9000", "ServerRoot /tmp", "PidFile /tmp/httpd.pid", "User nobody", "Group staff",
            "LoadModule example_module example.so", "Include example.conf", "IncludeOptional example.conf",
            "<VirtualHost *:9000>", "AllowOverride All", "\"Listen\" 9000", "Header set X-Test \\",
        ] {
            XCTAssertThrowsError(try SharedConfiguration.validateApache(Data("# comment\n\t\(directive)\n".utf8))) {
                XCTAssertTrue($0.localizedDescription.contains("config/apache.conf:2:"), directive)
            }
        }
    }

    func testInvalidSharedConfigurationKeepsRunningServicesAndSettings() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        guard let brew = Discovery.brewPrefix(),
              let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series else {
            throw XCTSkip("Homebrew and PHP-FPM are required")
        }
        let shared = root.appending(path: "shared")
        let settings = Settings(sharedRoot: shared, brewPrefix: brew, sitePort: 38180, healthPort: 38179)
        guard fs.isExecutableFile(atPath: settings.httpd.path) else { throw XCTSkip("Apache is required") }
        try stack.initialize(sharedRoot: shared)
        try stack.setPorts(site: settings.sitePort, health: settings.healthPort)
        let site = Site(id: "testwp", name: "Test WordPress", path: "testwp", kind: .wordpress,
                        database: "lw_testwp", php: php)
        try directory(settings.htdocs.appending(path: site.path))
        try encode([site], to: settings.sites)
        defer { try? stack.stop() }
        try stack.startHtdocs(php: php)
        let layout = stack.layout
        let appliedFiles = [layout.apache, layout.config.appending(path: "shared-apache.conf"),
                            layout.config.appending(path: "php-fpm-\(php).d/pool.conf"),
                            layout.config.appending(path: "php-fpm-\(php).d/90-shared.ini"),
                            layout.run.appending(path: "publication.json")]
        let originalFiles = try appliedFiles.map { try Data(contentsOf: $0) }
        let apache = try XCTUnwrap(owned(readRecord("apache", layout)))
        let fpm = try XCTUnwrap(owned(readRecord("php-fpm-\(php)", layout)))
        let apacheFile = settings.sharedRoot.appending(path: SharedConfiguration.apacheName)
        let phpFile = settings.sharedRoot.appending(path: SharedConfiguration.phpName)

        for (file, content, diagnostic) in [
            (apacheFile, "Listen 9000", "Listen"),
            (apacheFile, "Header nonsense X-Test yes", "httpd -t"),
            (phpFile, "[broken\n", "php-fpm -t"),
        ] {
            try save(content, to: file)
            XCTAssertThrowsError(try stack.startHtdocs(php: php)) {
                XCTAssertTrue($0.localizedDescription.contains("config/" + file.lastPathComponent))
                XCTAssertTrue($0.localizedDescription.contains(diagnostic), $0.localizedDescription)
            }
            XCTAssertThrowsError(try stack.start(site: site.id)) {
                XCTAssertTrue($0.localizedDescription.contains("config/" + file.lastPathComponent))
            }
            XCTAssertEqual(owned(readRecord("apache", layout)), apache)
            XCTAssertEqual(owned(readRecord("php-fpm-\(php)", layout)), fpm)
            XCTAssertNil(readRecord("mariadb", layout))
            XCTAssertEqual(httpStatus(settings.healthPort, path: "/health.txt"), 200)
            XCTAssertTrue(FastCGI.ping(layout.socket("php-fpm-\(php)")))
            XCTAssertEqual(try appliedFiles.map { try Data(contentsOf: $0) }, originalFiles)
            try save("", to: file)
        }
    }

    func testHtdocsModesPreserveDatabaseGenerationsAndRejectPublishedSites() throws {
        let root = try makeServiceTestDirectory()
        defer { try? removeIfPresent(root) }
        let stack = LocalStack(home: root.appending(path: "local"))
        guard let brew = Discovery.brewPrefix() else {
            throw XCTSkip("Homebrew is required to run the service integration test")
        }
        let settings = Settings(sharedRoot: root.appending(path: "shared"),
                                brewPrefix: brew, sitePort: 38080, healthPort: 38079)
        guard fs.isExecutableFile(atPath: settings.httpd.path),
              fs.isExecutableFile(atPath: settings.maria.appending(path: "bin/mariadbd").path),
              let php = Discovery.php(in: brew).first(where: { $0.fpm != nil })?.series else {
            throw XCTSkip("Homebrew Apache, PHP-FPM, and MariaDB are required to run the service integration test")
        }
        let layout = stack.layout
        for folder in [layout.config, layout.run, layout.logs, layout.data, layout.state, layout.staging,
                       layout.backups, settings.htdocs] {
            try directory(folder)
        }
        defer { try? stack.stop() }
        try encode(settings, to: layout.settings)
        let site = Site(id: "unsaved", name: "Unsaved", path: "unsaved", kind: .wordpress,
                        database: "lw_unsaved", php: php)
        let published = Site(id: "demo", name: "Published Demo", path: "demo", kind: .staticSite,
                             database: nil, php: nil)
        try directory(settings.htdocs.appending(path: published.path))
        try encode([site, published], to: settings.sites)
        try stack.start(site: published.id)
        let store = GenerationStore(site: site, settings: settings, layout: layout)
        try directory(store.folder)
        try save("shared archive fixture", to: store.archive("saved"))
        try save("shared manifest fixture", to: store.folder.appending(path: "saved.json"))
        let pending = Generation(site: site.id, database: "lw_unsaved", id: "pending", parent: "saved",
                                 sha256: "", size: 0, createdAt: Date(), host: "test", product: "MariaDB",
                                 version: "11.8", appVersion: "0.2.0", complete: false)
        try store.write(GenerationState(generation: "saved", unsaved: true, pending: pending))
        let restoreJournal = layout.state.appending(path: ".restore.json")
        try save("interrupted restore fixture", to: restoreJournal)

        func localState() throws -> [String: Data] {
            try Dictionary(uniqueKeysWithValues: fs.contentsOfDirectory(atPath: layout.state.path).map { name in
                (name, try Data(contentsOf: layout.state.appending(path: name)))
            })
        }
        func sharedState() throws -> [String: String] {
            try Dictionary(uniqueKeysWithValues: fs.subpathsOfDirectory(atPath: settings.dumps.path).map { name in
                let url = settings.dumps.appending(path: name)
                let isDirectory = try url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true
                return (name, isDirectory ? "" : try fileDigest(url).sha256)
            })
        }
        let originalLocal = try localState()
        let originalShared = try sharedState()

        for series in [nil, php] as [String?] {
            XCTAssertThrowsError(try stack.startHtdocs(php: series)) { error in
                XCTAssertTrue(error is HtdocsStartBlocked)
                XCTAssertTrue(error.localizedDescription.contains(published.name))
                XCTAssertTrue(error.localizedDescription.contains(published.id))
            }
            XCTAssertNotNil(owned(readRecord("apache", layout)))
        }
        try stack.stop()
        // A stale publication record without a live Apache must not block htdocs.
        try save(#"{"sites":["demo"],"errors":{}}"#, to: layout.run.appending(path: "publication.json"))

        for series in [nil, php] as [String?] {
            try stack.startHtdocs(php: series)
            XCTAssertNotNil(owned(readRecord("apache", layout)))
            XCTAssertNil(owned(readRecord("mariadb", layout)))
            if let series { XCTAssertTrue(FastCGI.ping(layout.socket("php-fpm-\(series)"))) }
            XCTAssertEqual(try localState(), originalLocal)
            XCTAssertEqual(try sharedState(), originalShared)
            try stack.stop()
            XCTAssertNil(owned(readRecord("apache", layout)))
            if let series { XCTAssertNil(owned(readRecord("php-fpm-\(series)", layout))) }
            XCTAssertEqual(try localState(), originalLocal)
            XCTAssertEqual(try sharedState(), originalShared)
        }
    }

    func testMultisitePortMismatchBlocksOnlyTheNetwork() throws {
        let root = canonical(fs.temporaryDirectory).appending(path: UUID().uuidString)
        defer { try? removeIfPresent(root) }
        let settings = Settings(sharedRoot: root, brewPrefix: URL(fileURLWithPath: "/opt/homebrew"),
                                sitePort: 18081, healthPort: 18079)
        let oldSite = Data("""
            {"id":"single","name":"Single","path":"single","kind":"wordpress","database":"lw_single","php":"8.3"}
            """.utf8)
        let single = try JSONDecoder().decode(Site.self, from: oldSite)
        XCTAssertNil(single.multisiteDomain)
        let network = Site(id: "network", name: "Network", path: "network", kind: .wordpress,
                           database: "lw_network", php: "8.3", multisiteDomain: "localhost:18080")
        for site in [single, network] {
            try directory(settings.htdocs.appending(path: site.path))
        }
        let persisted = try JSONEncoder().encode(network)
        XCTAssertEqual(try JSONDecoder().decode(Site.self, from: persisted).multisiteDomain, "localhost:18080")
        let sites = try checkedSites([single, network], in: settings)
        let wrongPort = Publication(sites, settings: settings, available: ["8.3"])
        XCTAssertEqual(wrongPort.sites.map(\.id), ["single"])
        XCTAssertTrue(try XCTUnwrap(wrongPort.problems["network"]).contains("18081"))
        let matching = Settings(sharedRoot: root, brewPrefix: settings.brewPrefix, sitePort: 18080, healthPort: 18079)
        XCTAssertEqual(Publication(sites, settings: matching, available: ["8.3"]).sites.map(\.id), ["single", "network"])
    }

    func testMultisiteRequiresWordPressDatabaseAndCanonicalLoopbackPort() throws {
        let settings = Settings(sharedRoot: canonical(fs.temporaryDirectory).appending(path: UUID().uuidString),
                                brewPrefix: URL(fileURLWithPath: "/opt/homebrew"), sitePort: 18080, healthPort: 18079)
        for (kind, database, domain): (SiteKind, String?, String) in [
            (.php, "lw_network", "localhost:18080"),
            (.wordpress, nil, "localhost:18080"),
            (.wordpress, "lw_network", "localhost"),
            (.wordpress, "lw_network", "localhost:80"),
            (.wordpress, "lw_network", "localhost:018080"),
            (.wordpress, "lw_network", "example.invalid:18080"),
        ] {
            let site = Site(id: "network", name: "Network", path: "network", kind: kind,
                            database: database, php: "8.3", multisiteDomain: domain)
            XCTAssertThrowsError(try site.validate(in: settings))
        }
    }
}

// Keep real service fixtures under the caller's test directory when requested.
// Short names leave room for Unix socket paths in the fixture.
func makeServiceTestDirectory() throws -> URL {
    let parent = ProcessInfo.processInfo.environment["LOCALREDMINE_SERVICE_TEST_DIR"] ?? "/tmp"
    let directory = canonical(URL(fileURLWithPath: parent, isDirectory: true))
    let template = strdup(directory.appending(path: "tXXXXXX").path)!
    defer { free(template) }
    let path = try XCTUnwrap(mkdtemp(template))
    return URL(fileURLWithPath: String(cString: path), isDirectory: true)
}
