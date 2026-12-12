import Foundation
import Darwin

struct SharedConfiguration {
    static let apacheName = "config/apache.conf"
    static let phpName = "config/php.ini"

    static func initialize(in settings: Settings) throws {
        let folder = settings.sharedRoot.appending(path: "config")
        try requireRealDirectory(folder, mayBeMissing: true)
        try directory(folder)
        for (name, template) in [
            (apacheName, """
            # Local Redmine Server の配信用 Apache 設定です。「起動」を再実行すると反映されます。
            # ${LWS_SHARED_ROOT} はデータ保存フォルダ、${LWS_HTDOCS} は htdocs を指します。
            # 例: SetEnv CONTENT_ROOT "${LWS_HTDOCS}"
            """),
            (phpName, """
            ; Local Redmine Server の全 PHP-FPM 系列に適用する共通設定です。「起動」を再実行すると反映されます。
            ; Homebrew の php.ini と conf.d の後に読み込まれます。既存の ini 設定を ${設定名} で参照できます。
            ; Apache の LWS_SHARED_ROOT / LWS_HTDOCS はここでは使えません。
            ; 例: memory_limit = 256M
            """),
        ] {
            let url = settings.sharedRoot.appending(path: name)
            var info = stat()
            if lstat(url.path, &info) == 0 { continue }
            do { try Data((template + "\n").utf8).write(to: url, options: .withoutOverwriting) }
            catch let error as CocoaError where error.code == .fileWriteFileExists {}
            catch { throw LocalWebError("\(name): \(error.localizedDescription)") }
        }
    }

    static func read(_ name: String, in settings: Settings) throws -> Data {
        let url = settings.sharedRoot.appending(path: name)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { throw LocalWebError("\(name): \(String(cString: strerror(errno)))") }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw LocalWebError(StoredMessage("configuration.specify-regular-file", String(describing: name)))
        }
        do { return try file.readToEnd() ?? Data() }
        catch { throw LocalWebError("\(name): \(error.localizedDescription)") }
    }

    static func validateApache(_ data: Data) throws {
        guard let content = String(data: data, encoding: .utf8),
              content.unicodeScalars.allSatisfy({ $0 == "\n" || $0 == "\r" || $0 == "\t"
                  || !CharacterSet.controlCharacters.contains($0) }) else {
            throw LocalWebError(StoredMessage("configuration.use-utf-8-text", String(describing: apacheName)))
        }
        // Only allow directives for content served by the site vhost.
        let allowed: Set<String> = [
            "<directory", "</directory>", "<files", "</files>", "<filesmatch", "</filesmatch>",
            "addcharset", "adddefaultcharset", "addlanguage", "addtype", "defaultlanguage",
            "directoryindex", "errordocument", "header", "indexignore", "indexoptions", "setenv",
        ]
        for (index, line) in content.components(separatedBy: "\n").enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.hasSuffix("\\") else {
                throw LocalWebError(StoredMessage("configuration.line-continuations-backslashes-are-unsupported", String(describing: apacheName), String(describing: index + 1)))
            }
            guard !trimmed.hasPrefix("#"), let directive = trimmed.split(whereSeparator: \.isWhitespace).first else {
                continue
            }
            guard allowed.contains(directive.lowercased()) else {
                throw LocalWebError(StoredMessage("configuration.directive-unsupported", String(describing: apacheName), String(describing: index + 1), String(describing: directive)))
            }
        }
    }
}

struct HtaccessProblem: Codable {
    let path: String
    let creationId: UUID?
    let message: StoredMessage

    func display(for site: Site) -> String? {
        path == site.path && creationId == site.creationId ? message.display : nil
    }
}

struct Publication {
    let sites: [Site]
    let problems: [String: String]

    private(set) var htaccessProblems: [String: HtaccessProblem] = [:]

    var series: Set<String> { Set(sites.compactMap(\.php)) }

    init(_ sites: [Site], settings: Settings, available: Set<String>) {
        var publishable: [Site] = []
        var problems: [String: String] = [:]
        for site in sites where site.kind != .redmine {
            if let reason = site.multisitePortIssue(in: settings) {
                problems[site.id] = reason
                continue
            }
            if let php = site.php, !available.contains(php) {
                problems[site.id] = coreText("configuration.php-fpm-was-not-found", String(describing: php))
                continue
            }
            let folder = settings.htdocs.appending(path: site.path)
            let message: StoredMessage
            do {
                let findings = site.isSingleFile(in: settings) ? [] : try legacyDirectives(in: folder)
                if findings.isEmpty {
                    publishable.append(site)
                    continue
                }
                message = StoredMessage("configuration.htaccess-contains-settings-that-php-fpm-doesn")
            } catch {
                message = StoredMessage("configuration.cannot-check-site-directory-or-htaccess")
            }
            htaccessProblems[site.id] = HtaccessProblem(path: site.path, creationId: site.creationId, message: message)
            problems[site.id] = message.display
        }
        self.sites = publishable
        self.problems = problems
    }
}

func legacyDirectives(in root: URL) throws -> [String] {
    var problem: Error?
    guard let entries = fs.enumerator(at: root, includingPropertiesForKeys: [.isSymbolicLinkKey],
                                      errorHandler: { _, error in problem = error; return false }) else {
        throw LocalWebError(StoredMessage("configuration.cannot-read-site"))
    }
    var findings: [String] = []
    for case let url as URL in entries {
        if try url.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true {
            entries.skipDescendants()
            if url.lastPathComponent == ".htaccess" {
                findings.append(coreText("configuration.symbolic-link", String(describing: url.path)))
            }
            continue
        }
        guard url.lastPathComponent == ".htaccess" else { continue }
        let text = String(decoding: try Data(contentsOf: url), as: UTF8.self)
        for (number, line) in text.components(separatedBy: .newlines).enumerated() {
            if let directive = line.split(whereSeparator: \.isWhitespace).first?.lowercased(),
               ["php_value", "php_flag", "php_admin_value", "php_admin_flag"].contains(directive) {
                findings.append("\(url.path):\(number + 1): \(directive)")
            }
        }
    }
    if let problem { throw problem }
    return findings.sorted()
}

func configPath(_ url: URL) throws -> String {
    let path = url.path
    guard !path.contains("${"), !path.contains("|"),
          path.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else {
        throw LocalWebError(StoredMessage("configuration.path-contains-characters-unsupported-configuration"))
    }
    return quoted(path)
}

private func quoted(_ value: String) -> String {
    "\"" + value.replacingOccurrences(of: "\\", with: "\\\\")
        .replacingOccurrences(of: "\"", with: "\\\"") + "\""
}

func siteConfig(_ id: String, layout: Layout) -> URL {
    layout.config.appending(path: "db-\(id).php")
}

struct HtdocsPublication {
    let php: String?
    let databasePaths: [String]
}

func hostValidation(port: UInt16, hosts: String = "localhost|127[.]0[.]0[.]1") -> String {
    // Check the original request-target form and Apache's interpreted Host
    // during vhost URL translation, before .htaccess.
    """
        RewriteEngine On
        RewriteCond "%{THE_REQUEST}" "^[^[:space:]]+[[:space:]]+[a-z][a-z0-9+.-]*:" [NC,OR]
        RewriteCond "%{REQUEST_METHOD}" "^CONNECT$" [OR]
        RewriteCond "%{HTTP_HOST}" "!^(\(hosts))(:\(port))?$" [NC]
        RewriteRule "^" - [R=421,L]
        ErrorDocument 421 default

    """
}

private func protectedPaths(allowPHP: Bool) -> String {
    let phpDigits = allowPHP ? "+" : "*"
    let suffixes = [
        "~", "[.]php[.](?:bak|old|orig|org|save|[0-9]+)", "[.]sql(?:[.](?:gz|zip))?",
        "[.]ph(?:p[0-9]\(phpDigits)|ps|tml|ar)", "[.]inc",
    ].joined(separator: "|")
    return "(?i)/(?:[.][^/]*|wp-config(?:[._~-][^/]*)?|[^/]*(?:\(suffixes)))"
}

func apacheConfiguration(_ settings: Settings, layout: Layout, publication: Publication, revision: String,
                         htdocs: HtdocsPublication? = nil, sharedInclude: URL? = nil, mimeTypes: URL? = nil) throws -> String {
    let modules = [
        "mpm_event", "unixd", "authz_core", "access_compat", "dir", "mime", "autoindex", "rewrite", "env", "headers", "proxy", "proxy_fcgi",
    ].map { name in
        "LoadModule \(name)_module \(quoted(settings.formula("httpd").appending(path: "lib/httpd/modules/mod_\(name).so").path))"
    }.joined(separator: "\n")
    let siteRoot = try configPath(settings.htdocs)
    let healthRoot = try configPath(layout.health)
    var content = """
    ServerRoot \(try configPath(layout.root))
    DefaultRuntimeDir \(try configPath(layout.run))
    PidFile \(try configPath(layout.pid("apache")))
    ServerName localhost
    ErrorLog \(try configPath(layout.log("apache")))
    LogLevel warn
    Timeout 5
    GracefulShutdownTimeout 25
    \(modules)
    TypesConfig \(try configPath(mimeTypes ?? layout.config.appending(path: "mime.types")))
    Define LWS_SHARED_ROOT \(try configPath(settings.sharedRoot))
    Define LWS_HTDOCS \(siteRoot)
    Listen 127.0.0.1:\(settings.sitePort)
    Listen 127.0.0.1:\(settings.healthPort)
    <Directory "/">
        AllowOverride None
        Require all denied
    </Directory>
    <VirtualHost 127.0.0.1:\(settings.sitePort)>
        ProxyTimeout 20
        DocumentRoot \(siteRoot)

    """
    content += hostValidation(port: settings.sitePort)
    let pathPattern = protectedPaths(allowPHP: htdocs == nil || htdocs?.php != nil)
    // Check URLs in the vhost, including internal redirects. Also check the final
    // filename during authorization for filesystem subrequests such as DirectoryIndex.
    content += """
        RewriteRule "\(pathPattern)(?:/|$)" - [F]
        <If "%{REQUEST_FILENAME} =~ m#\(pathPattern)$#">
            Require all denied
            ErrorDocument 403 default
        </If>

    """
    if let htdocs {
        content += htdocsConfiguration(htdocs, siteRoot: siteRoot, layout: layout)
    } else {
        content += """
            <Directory \(siteRoot)>
                Options None
                AllowOverride None
                Require all denied
            </Directory>

        """
        content += try siteDirectories(publication, settings: settings, layout: layout)
    }
    if let sharedInclude { content += "    Include \(try configPath(sharedInclude))\n" }
    content += """
    </VirtualHost>
    <VirtualHost 127.0.0.1:\(settings.healthPort)>
        DocumentRoot \(healthRoot)

    """
    content += hostValidation(port: settings.healthPort)
    content += """
        <Directory \(healthRoot)>
            Options None
            AllowOverride None
            Require all denied
            <Files "health.txt">
                Require all granted
                Header set X-Localweb-Revision \(revision)
            </Files>

    """
    for site in publication.sites {
        guard let php = site.php else { continue }
        content += """
                <Files "probe-\(site.id).php">
                    Require all granted
                    SetHandler \(handler(php, layout: layout))
                </Files>

        """
    }
    return content + "    </Directory>\n</VirtualHost>\n"
}

private func htdocsConfiguration(_ publication: HtdocsPublication, siteRoot: String, layout: Layout) -> String {
    let php = publication.php
    // Apache merges the <If> options after the filesystem walk. This enables
    // per-directory rewrites while keeping symlinks disabled during path resolution.
    var content = """
        <Directory \(siteRoot)>
            Options None
            AllowOverride AuthConfig FileInfo Limit Options=Indexes
            AllowOverrideList DirectoryIndex IndexIgnore ErrorDocument
            DirectoryIndex \(php == nil ? "index.html" : "index.php index.html")
            Require all granted
            <If "true">
                Options +SymLinksIfOwnerMatch
            </If>
        </Directory>

    """
    if let php {
        content += """
            <LocationMatch "(?i)\\.php(?:/|$)">
                SetHandler \(handler(php, layout: layout))
            </LocationMatch>

        """
    }
    for path in publication.databasePaths {
        let pattern = NSRegularExpression.escapedPattern(for: path).replacingOccurrences(of: "\\.", with: "[.]")
        content += """
            RewriteRule "(?i)^/\(pattern)(?:/|$)" - [F]
        <LocationMatch "(?i)^/\(pattern)(?:/|$)">
            Require all denied
            ErrorDocument 403 "Start this site in Local Redmine Server site mode to use its database."
        </LocationMatch>

        """
    }
    return content
}

private func siteDirectories(_ publication: Publication, settings: Settings, layout: Layout) throws -> String {
    var content = ""
    for site in publication.sites {
        if site.isSingleFile(in: settings), let php = site.php {
            let pattern = NSRegularExpression.escapedPattern(for: site.path)
            content += """
                <LocationMatch "^/\(pattern)$">
                    Require all granted
                    SetHandler \(handler(php, layout: layout))

            """
            if site.database != nil {
                content += "        SetEnv LOCALREDMINE_SITE_CONFIG \(try configPath(siteConfig(site.id, layout: layout)))\n"
            }
            content += "    </LocationMatch>\n"
            continue
        }
        let folder = settings.htdocs.appending(path: site.path)
        let destination = try configPath(folder)
        if site.php == nil {
            let urlPath = NSRegularExpression.escapedPattern(for: site.path).replacingOccurrences(of: "\\.", with: "[.]")
            let filePath = folder.path.components(separatedBy: "#")
                .map { NSRegularExpression.escapedPattern(for: $0) }.joined(separator: "\\x23")
            let phpFile = "(?:[^/]+/)*[^/]*[.]php"
            // Attach the filename check to the location walk so it merges after
            // directory and file sections, including those from .htaccess.
            content += """
                RewriteRule "(?i)^/\(urlPath)/\(phpFile)(?:/|$)" - [F]
                <LocationMatch "^">
                    <If \(quoted("%{REQUEST_FILENAME} =~ m#(?i)^\(filePath)/\(phpFile)$#"))>
                        Satisfy All
                        Require all denied
                        ErrorDocument 403 default
                    </If>
                </LocationMatch>

            """
        }
        // Only the vhost starts with rewriting enabled in site mode.
        content += """
            <Directory \(destination)>
                AllowOverride All
                Options FollowSymLinks
                RewriteEngine Off
                DirectoryIndex index.php index.html
                Require all granted

        """
        if let php = site.php {
            content += """
                    <FilesMatch "(?i)\\.php$">
                        SetHandler \(handler(php, layout: layout))
                    </FilesMatch>

            """
        }
        if site.database != nil {
            content += "        SetEnv LOCALREDMINE_SITE_CONFIG \(try configPath(siteConfig(site.id, layout: layout)))\n"
        }
        content += "    </Directory>\n"
    }
    return content
}

private func handler(_ php: String, layout: Layout) -> String {
    quoted("proxy:unix:\(layout.socket("php-fpm-\(php)").path)|fcgi://localhost")
}

let apacheMimeTypes = "text/html html htm\ntext/plain txt\ntext/css css\napplication/javascript js\napplication/json json\nimage/png png\nimage/jpeg jpg jpeg\nimage/svg+xml svg\n"

func prepareHealth(layout: Layout, publication: Publication, newNonce: Bool) throws {
    try directory(layout.health, privateAccess: true)
    let existing = try? String(contentsOf: layout.nonce, encoding: .utf8)
    let nonce = newNonce ? randomSecret() : existing ?? randomSecret()
    try save(nonce, to: layout.nonce)
    try save(nonce, to: layout.health.appending(path: "health.txt"))
    try save(apacheMimeTypes, to: layout.config.appending(path: "mime.types"))
    for site in publication.sites where site.php != nil {
        let code = """
        <?php
        $value = file_get_contents(dirname(__DIR__) . '/apache-nonce');
        if ($value === false || !hash_equals($value, $_SERVER['HTTP_X_LOCALWEB_PROBE'] ?? '')) {
            http_response_code(404);
            exit;
        }
        header('Content-Type: text/plain');
        echo PHP_VERSION;
        """
        try save(code, to: layout.health.appending(path: "probe-\(site.id).php"))
    }
}

func fpmConfiguration(_ service: String, layout: Layout, folder: URL, sharedINI: Data) throws -> URL {
    try directory(folder, privateAccess: true)
    let config = folder.appending(path: "pool.conf")
    let ini = folder.appending(path: "10-localredmine.ini")
    let sessions = layout.run.appending(path: "\(service)-sessions")
    try save("""
        expose_php = Off
        display_errors = Off
        log_errors = On
        error_log = \(try configPath(layout.log(service)))
        session.save_path = \(try configPath(sessions))
        """, to: ini)
    try save("""
        [global]
        pid = \(try configPath(layout.pid(service)))
        error_log = \(try configPath(layout.log(service)))
        daemonize = no
        [localredmine]
        listen = \(try configPath(layout.socket(service)))
        listen.mode = 0600
        pm = ondemand
        pm.max_children = 4
        ping.path = /localweb-ping
        ping.response = localweb-pong
        pm.status_path = /localweb-status
        security.limit_extensions = .php
        """, to: config)
    try sharedINI.write(to: folder.appending(path: "90-shared.ini"), options: .atomic)
    return config
}

func mariaConfiguration(_ settings: Settings, layout: Layout, data: URL? = nil,
                        service: String = "mariadb", configuration: URL? = nil) throws {
    try save("""
        [mariadbd]
        basedir=\(try configPath(settings.maria))
        datadir=\(try configPath(data ?? layout.data))
        socket=\(try configPath(layout.socket(service)))
        pid-file=\(try configPath(layout.pid(service)))
        log-error=\(try configPath(layout.log(service)))
        skip-networking
        skip-name-resolve
        skip-log-bin
        event_scheduler=OFF
        """, to: configuration ?? layout.maria)
}
