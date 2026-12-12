import Foundation

struct DatabaseAdminDistribution {
    let prefix: URL
    let source: URL
    let version: BinaryVersion
    let requirements: DatabaseAdminRequirements?

    init(prefix: URL) {
        self.prefix = prefix
        source = canonical(prefix.appending(path: "opt/phpmyadmin/share/phpmyadmin"))
        guard fs.isReadableFile(atPath: source.appending(path: "index.php").path) else {
            version = .missing
            requirements = nil
            return
        }
        let releases = (try? fs.contentsOfDirectory(atPath: source.path)) ?? []
        let identifiers = releases.filter { matches($0, #"^RELEASE-DATE-[0-9]+(?:\.[0-9]+)+\z"#) }
        if identifiers.count == 1, let release = identifiers.first {
            version = .installed(String(release.dropFirst("RELEASE-DATE-".count)))
        } else {
            version = .installedUnknownVersion
        }
        let manifest = try? decode(Manifest.self, from: source.appending(path: "composer.json"))
        requirements = manifest.flatMap { DatabaseAdminRequirements($0.require) }
    }

    private struct Manifest: Decodable {
        let require: [String: String]
    }
}

struct DatabaseAdminRequirements {
    let php: String
    let extensions: [String]
    private let alternatives: [[Bound]]

    init?(_ require: [String: String]) {
        guard let php = require["php"] else { return nil }
        var alternatives: [[Bound]] = []
        for alternative in php.components(separatedBy: "||") {
            let constraints = alternative.split(whereSeparator: { $0.isWhitespace || $0 == "," })
            let bounds = constraints.compactMap { Bound(String($0)) }
            guard !bounds.isEmpty, bounds.count == constraints.count else { return nil }
            alternatives.append(bounds)
        }
        let extensions = require.filter { $0.key.hasPrefix("ext-") }
        guard extensions.allSatisfy({ $0.value == "*" && matches($0.key, #"^ext-[a-zA-Z0-9_-]+\z"#) }) else {
            return nil
        }
        self.php = php
        self.extensions = extensions.keys.map { String($0.dropFirst(4)).lowercased() }.sorted()
        self.alternatives = alternatives
    }

    func versionMatches(_ version: String) -> Bool {
        guard let numeric = version.range(of: #"^[0-9]+\.[0-9]+\.[0-9]+"#, options: .regularExpression),
              let components = Bound.components(String(version[numeric])) else { return false }
        return alternatives.contains { $0.allSatisfy { $0.contains(components) } }
    }

    private struct Bound {
        let operation: String
        let version: [Int]

        init?(_ constraint: String) {
            let operation = [">=", "<=", "^", "~", ">", "<", "="].first { constraint.hasPrefix($0) } ?? "="
            let number = constraint.hasPrefix(operation) ? String(constraint.dropFirst(operation.count)) : constraint
            guard let version = Self.components(number) else { return nil }
            self.operation = operation
            self.version = version
        }

        static func components(_ value: String) -> [Int]? {
            guard matches(value, #"^[0-9]{1,6}(?:\.[0-9]{1,6}){0,2}\z"#) else { return nil }
            return value.split(separator: ".").compactMap { Int($0) }
        }

        func contains(_ actual: [Int]) -> Bool {
            let lower = version + Array(repeating: 0, count: 3 - version.count)
            let less = actual.lexicographicallyPrecedes(lower)
            switch operation {
            case ">=": return !less
            case "<=": return less || actual == lower
            case ">": return !less && actual != lower
            case "<": return less
            case "^", "~":
                let index = operation == "~" ? (version.count == 3 ? 1 : 0)
                    : (version.firstIndex(where: { $0 != 0 }) ?? version.count - 1)
                var upper = Array(lower.prefix(index + 1))
                upper[index] += 1
                upper += Array(repeating: 0, count: 3 - upper.count)
                return !less && actual.lexicographicallyPrecedes(upper)
            default: return actual == lower
            }
        }
    }
}

struct DatabaseAdminTarget: Codable, Equatable {
    let id: String
    let creationID: UUID?
    let sharedRoot: URL
    let socket: URL
    let schemas: [String]
    let dataIdentity: FolderIdentity?
    var process: ProcessIdentity?
    var registrations: [String: String] = [:]
}

extension DatabaseAdminTarget {
    init(from decoder: Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try fields.decode(String.self, forKey: .id),
                  creationID: try fields.decodeIfPresent(UUID.self, forKey: .creationID),
                  sharedRoot: try fields.decode(URL.self, forKey: .sharedRoot),
                  socket: try fields.decode(URL.self, forKey: .socket),
                  schemas: try fields.decode([String].self, forKey: .schemas),
                  dataIdentity: try fields.decodeIfPresent(FolderIdentity.self, forKey: .dataIdentity),
                  process: try fields.decodeIfPresent(ProcessIdentity.self, forKey: .process),
                  registrations: try fields.decodeIfPresent([String: String].self, forKey: .registrations) ?? [:])
    }
}

struct DatabaseAdminConfiguration {
    let files: Layout

    var sessions: URL { files.root.appending(path: "sessions") }
    var temporary: URL { files.root.appending(path: "tmp") }
    var documentRoot: URL { files.root.appending(path: "www") }
    var phpConfig: URL { files.config.appending(path: "php-fpm.conf") }
    var phpSocket: URL { files.socket("php") }

    // Use the same INI options for inspection and for the actual FPM master.
    // Homebrew PHP has the required extensions built in on supported installations.
    var phpArguments: [String] {
        let settings = ["display_errors=Off", "log_errors=On", "expose_php=Off", "cgi.fix_pathinfo=0",
                        "session.save_path=\(sessions.path)", "upload_tmp_dir=\(temporary.path)",
                        "sys_temp_dir=\(temporary.path)", "error_log=\(files.log("php").path)"]
        return ["-n"] + settings.flatMap { ["-d", $0] }
    }

    func pool() throws -> String {
        """
        [global]
        pid = \(try configPath(files.pid("php-fpm")))
        error_log = \(try configPath(files.log("php-fpm")))
        daemonize = no
        [db-admin]
        listen = \(try configPath(phpSocket))
        listen.mode = 0600
        pm = static
        pm.max_children = 2
        ping.path = /localweb-ping
        ping.response = localweb-pong
        clear_env = yes
        security.limit_extensions = .php
        """
    }

    func phpMyAdmin(target: DatabaseAdminTarget, secret: String, pinnedSocket: URL? = nil) -> String {
        let rule = phpString("allow \(DatabaseAdminAccount.username) from all")
        return """
        <?php
        $cfg['blowfish_secret'] = hex2bin(\(phpString(secret)));
        $cfg['VersionCheck'] = false;
        $cfg['SendErrorReports'] = 'never';
        $cfg['AllowArbitraryServer'] = false;
        $cfg['TempDir'] = \(phpString(temporary.path));
        $cfg['Servers'][1] = [
            'auth_type' => 'cookie',
            'host' => 'localhost',
            'socket' => \(phpString((pinnedSocket ?? target.socket).path)),
            'AllowNoPassword' => false,
            'AllowRoot' => false,
            'AllowDeny' => ['order' => 'explicit', 'rules' => [\(rule)]],
        ];
        """
    }

    func apache(settings: Settings, port: UInt16) throws -> String {
        let modules = ["mpm_event", "unixd", "authz_core", "authz_host", "rewrite", "dir", "mime", "proxy", "proxy_fcgi"]
        let moduleRoot = settings.formula("httpd").appending(path: "lib/httpd/modules")
        let load = try modules.map { name in
            "LoadModule \(name)_module \(try configPath(moduleRoot.appending(path: "mod_\(name).so")))"
        }.joined(separator: "\n")
        let bind = "127.0.0.1:\(port)"
        let root = try configPath(documentRoot)
        let socket = try configPath(phpSocket).dropFirst().dropLast()
        return """
        ServerRoot \(try configPath(files.root))
        DefaultRuntimeDir \(try configPath(files.run))
        PidFile \(try configPath(files.pid("apache")))
        ErrorLog \(try configPath(files.log("apache")))
        LogLevel warn
        ServerName localhost
        ServerTokens Prod
        Timeout 15
        GracefulShutdownTimeout 10
        \(load)
        Mutex fcntl default
        TypesConfig \(try configPath(settings.brewPrefix.appending(path: "etc/httpd/mime.types")))
        Listen \(bind)
        ProxyRequests Off
        <Directory "/">
            AllowOverride None
            Require all denied
        </Directory>
        <VirtualHost \(bind)>
        \(hostValidation(port: port))
            ProxyFCGIBackendType FPM
            DocumentRoot \(root)
            <Directory \(root)>
                Options None
                DirectoryIndex index.php
                Require ip 127.0.0.1
                <FilesMatch "[.]php$">
                    SetHandler "proxy:unix:\(socket)|fcgi://localhost/"
                </FilesMatch>
            </Directory>
            <LocationMatch "(?i)(?:^/(?:config[.]|setup(?:/|$)|libraries(?:/|$)|vendor(?:/|$)|sql(?:/|$)|examples(?:/|$))|/[.])">
                Require all denied
            </LocationMatch>
        </VirtualHost>
        """
    }

    private func phpString(_ text: String) -> String {
        "'" + text.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "'", with: "\\'") + "'"
    }
}
