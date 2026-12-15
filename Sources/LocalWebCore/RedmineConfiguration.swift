import Foundation

struct RedmineSoftware {
    let settings: Settings
    var ruby: URL { settings.formula("ruby").appending(path: "bin/ruby") }
    var mariaDBServer: URL { settings.maria.appending(path: "bin/mariadbd") }
    var bundle: URL { settings.formula("ruby").appending(path: "bin/bundle") }
    var apacheModules: URL { settings.formula("httpd").appending(path: "lib/httpd/modules") }
    var mysql2BuildOptions: String {
        "--with-mysql-config=\(shellQuote(settings.maria.appending(path: "bin/mariadb_config").path)) --with-openssl-dir=\(shellQuote(settings.formula("openssl@3").path))"
    }

    func version(_ name: String, run: (URL, [String]) -> CommandResult = { command($0, $1) }) -> BinaryVersion {
        switch name {
        case "ruby":
            let version = BinaryVersion.read(ruby, arguments: ["-v"], pattern: #"^ruby ([0-9]+\.[0-9]+\.[0-9]+)\b"#, run: run)
            if case .installed(let number) = version,
               number.compare("4.0.4", options: .numeric) == .orderedAscending { return .unavailable }
            return version
        case "mod_proxy_http":
            guard fs.isReadableFile(atPath: apacheModules.appending(path: "mod_proxy_http.so").path) else { return .missing }
            return .installed(coreText("softwareCheck.apache-module-verified"))
        default:
            return .missing
        }
    }

    func bundlerVersion() -> BinaryVersion {
        .read(bundle, arguments: ["--version"],
              pattern: #"^(?:Bundler version )?([0-9]+(?:\.[0-9]+)+(?:\.[A-Za-z][A-Za-z0-9]*(?:\.[A-Za-z0-9]+)*)?)[ \t\r]*$"#) { _, arguments in
            command(ruby, [bundle.path] + arguments, timeout: 10)
        }
    }

    func dependencies() -> RedmineDependencies {
        let formulas = ["ruby"].filter { name in
            if case .installed = version(name) { return false }
            return true
        }
        var reasons = formulas.map { coreText("redmine.dependency", $0, coreText("redmine.requirement.\($0)")) }
        if case .missing = version("mod_proxy_http") {
            reasons.append(coreText("redmine.proxy-dependency"))
        }
        let maria = BinaryVersion.read(mariaDBServer, arguments: ["--version"],
                                       pattern: #"\b(11\.8\.[0-9]+)-MariaDB\b"#)
        switch maria {
        case .installed: break
        default: reasons.append(coreText("redmine.mariadb-dependency"))
        }
        if !formulas.contains("ruby"), !command(ruby, [bundle.path, "--version"], timeout: 10).ok {
            reasons.append(coreText("redmine.bundler-dependency"))
        }
        if !fs.isExecutableFile(atPath: settings.httpd.path) {
            reasons.append(coreText("redmine.httpd-dependency"))
        }
        return RedmineDependencies(missingFormulas: formulas, reasons: reasons)
    }

    func check() throws {
        let report = dependencies()
        guard report.reasons.isEmpty else {
            throw LocalWebError(report.reasons.joined(separator: "\n"))
        }
    }
}

public struct RedmineDependencies: Sendable {
    public let missingFormulas: [String]
    public let reasons: [String]
    public var installCommand: String? {
        missingFormulas.isEmpty ? nil : "brew install " + missingFormulas.joined(separator: " ")
    }
}

extension LocalStack {
    public func redmineDependencies() throws -> RedmineDependencies {
        try RedmineSoftware(settings: redmineSettings()).dependencies()
    }
}

enum RedmineService: String, CaseIterable {
    case mariadb, puma, apache
}

struct RedmineConfiguration {
    let context: RedmineContext
    let journal: RedmineJournal
    let lanBinding: RedmineLAN?

    init(context: RedmineContext, journal: RedmineJournal, lanBinding: RedmineLAN? = nil) {
        self.context = context
        self.journal = journal
        self.lanBinding = lanBinding
    }
    var files: Layout { context.files }
    var software: RedmineSoftware { RedmineSoftware(settings: context.settings) }
    var rackup: URL { files.config.appending(path: "redmine.ru") }
    var temporary: URL { files.root.appending(path: "tmp") }
    var bundleConfig: URL { files.config.appending(path: "bundler") }

    var environment: [String: String] {
        var env = commandEnvironment
        env["HOME"] = files.root.path
        env["TMPDIR"] = temporary.path
        env["RAILS_ENV"] = "production"
        env["LOCALREDMINE_REDMINE_DATABASE"] = context.database
        env["LOCALREDMINE_REDMINE_DB_SOCKET"] = context.databaseSocket.path
        env["LOCALREDMINE_REDMINE_DB_SECRET"] = context.secrets.appending(path: "app").path
        env["LOCALREDMINE_REDMINE_RAILS_SECRET"] = context.secrets.appending(path: "rails").path
        env["LOCALREDMINE_REDMINE_ATTACHMENTS"] = context.attachments.path
        env["LOCALREDMINE_REDMINE_CIPHER_KEY"] = context.cipherKey.path
        env["LOCALREDMINE_REDMINE_CONFIGURATION"] = context.restoredOptions.path
        env["PATH"] = software.ruby.deletingLastPathComponent().path + ":" + commandEnvironment["PATH"]!
        env["BUNDLE_GEMFILE"] = context.app.appending(path: "Gemfile").path
        env["BUNDLE_PATH"] = context.gems.path
        env["BUNDLE_APP_CONFIG"] = bundleConfig.path
        env["BUNDLE_USER_HOME"] = bundleConfig.path
        env["BUNDLE_WITHOUT"] = "development:test"
        env["BUNDLE_BUILD__MYSQL2"] = software.mysql2BuildOptions
        return env
    }

    var bundleInstallEnvironment: [String: String] {
        var env = environment
        // Bundler 4 can leave checksums empty for other platforms, which frozen mode rejects.
        env["BUNDLE_LOCKFILE_CHECKSUMS"] = "false"
        return env
    }

    func maria() throws -> String {
        """
        [mariadbd]
        datadir=\(try configPath(files.data))
        socket=\(try configPath(context.databaseSocket))
        pid-file=\(try configPath(files.pid("mariadb")))
        log-error=\(try configPath(files.log("mariadb")))
        tmpdir=\(try configPath(temporary))
        skip-networking
        skip-name-resolve
        general-log=0
        slow-query-log=0
        character-set-server=utf8mb4
        collation-server=utf8mb4_unicode_ci
        transaction-isolation=READ-COMMITTED
        local-infile=0
        event-scheduler=OFF
        """
    }

    func apache() throws -> String {
        let modules = ["mpm_event", "unixd", "authz_core", "authz_host", "rewrite", "headers", "alias",
                       "dir", "mime", "proxy", "proxy_http"]
        let load = try modules.map { name in
            "LoadModule \(name)_module \(try configPath(software.apacheModules.appending(path: "mod_\(name).so")))"
        }.joined(separator: "\n")
        let loopback = "127.0.0.1:\(journal.ports.web)"
        let lanBind = lanBinding.map { "\($0.host):\($0.port)" }
        let listen = ([loopback] + [lanBind].compactMap { $0 }).map { "Listen \($0)" }.joined(separator: "\n")
        let local = try webVHost(bind: loopback, port: journal.ports.web, hosts: "localhost|127[.]0[.]0[.]1",
                                allowed: ["127.0.0.1"], health: true)
        let lan = try lanBinding.map {
            try webVHost(bind: "\($0.host):\($0.port)", port: $0.port,
                         hosts: $0.hostPattern,
                         allowed: $0.allowed, health: false)
        } ?? ""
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
        TypesConfig \(try configPath(context.settings.brewPrefix.appending(path: "etc/httpd/mime.types")))
        \(listen)
        ProxyRequests Off
        <Directory "/">
            AllowOverride None
            Require all denied
        </Directory>
        \(local)
        \(lan)
        """
    }

    private func webVHost(bind: String, port: UInt16, hosts: String, allowed: [String], health: Bool) throws -> String {
        let healthRoute = health ? """
            ProxyPass /__localweb_redmine_health !
            Alias /__localweb_redmine_health \(try configPath(files.health))
            <Directory \(try configPath(files.run))>
                Require ip 127.0.0.1
            </Directory>
        """ : ""
        return """
        <VirtualHost \(bind)>
        \(hostValidation(port: port, hosts: hosts))
            ProxyPreserveHost On
            ProxyAddHeaders Off
            RequestHeader unset Forwarded early
            RequestHeader unset X-Forwarded-For early
            RequestHeader unset X-Forwarded-Host early
            RequestHeader unset X-Forwarded-Proto early
            RequestHeader unset X-Forwarded-Port early
            RequestHeader unset X-Forwarded-Server early
            <Location "/">
                Require ip \(allowed.joined(separator: " "))
            </Location>
        \(healthRoute)
            ProxyPass / http://127.0.0.1:\(journal.ports.puma)/ connectiontimeout=2
            ProxyPassReverse / http://127.0.0.1:\(journal.ports.puma)/
        </VirtualHost>
        """
    }

    var rackupContents: String {
        // Strip the whole header family at the Rack boundary, including underscore variants.
        """
        require File.join(File.dirname(ENV.fetch('BUNDLE_GEMFILE')), 'config/environment')
        use Class.new {
          def initialize(app)
            @app = app
          end
          def call(env)
            env.delete_if { |key, _| key == 'HTTP_FORWARDED' || key.start_with?('HTTP_X_FORWARDED_') }
            @app.call(env)
          end
        }
        run Rails.application
        """
    }

    func configureApplication() throws {
        try writeRedminePrivate(Data("gem 'puma', group: :production\n".utf8),
                                to: context.app.appending(path: "Gemfile.local"), privateParent: false)
        try configureRailsSettings()
        if context.site.redmineTrial != nil {
            let mail = "Rails.application.config.after_initialize { ActionMailer::Base.perform_deliveries = false }\n"
            try writeRedminePrivate(Data(mail.utf8), to: context.app.appending(path: "config/initializers/localredmine_trial_mail.rb"),
                                    privateParent: false)
        }
    }

    static var managedRailsSettings: [(String, String)] {
        let databaseYAML = """
        production:
          adapter: mysql2
          database: <%= require 'json'; JSON.generate(ENV.fetch('LOCALREDMINE_REDMINE_DATABASE')) %>
          socket: <%= require 'json'; JSON.generate(ENV.fetch('LOCALREDMINE_REDMINE_DB_SOCKET')) %>
          username: lw_redmine_app
          password: <%= require 'json'; JSON.generate(File.read(ENV.fetch('LOCALREDMINE_REDMINE_DB_SECRET')).strip) %>
          encoding: utf8mb4
        """
        let configurationYAML = """
        <%
          require 'json'
          path = ENV.fetch('LOCALREDMINE_REDMINE_CONFIGURATION', '')
          options = File.file?(path) ? JSON.parse(File.read(path)).fetch('production').slice('sudo_mode', 'common_mark_enable_hardbreaks') : {}
          options['email_delivery'] = nil
          options['attachments_storage_path'] = ENV.fetch('LOCALREDMINE_REDMINE_ATTACHMENTS')
          key = ENV.fetch('LOCALREDMINE_REDMINE_CIPHER_KEY', '')
          options['database_cipher_key'] = File.read(key).chomp if File.file?(key)
        %>
        <%= JSON.generate('production' => options) %>
        """
        let secretInitializer = """
        Rails.application.config.secret_key_base = File.read(ENV.fetch('LOCALREDMINE_REDMINE_RAILS_SECRET')).strip
        """
        return [("database.yml", databaseYAML), ("configuration.yml", configurationYAML),
                ("initializers/secret_token.rb", secretInitializer)]
    }

    func configureRailsSettings() throws {
        let config = context.app.appending(path: "config")
        for (name, original) in Self.managedRailsSettings {
            let content = name == "database.yml" && context.site.redmineTrial != nil
                ? original.replacingOccurrences(of: "username: lw_redmine_app", with: "username: " + context.appDatabaseUser)
                : original
            try writeRedminePrivate(Data(content.utf8), to: config.appending(path: name), privateParent: false)
        }
    }
}

func shellQuote(_ text: String) -> String { "'" + text.replacingOccurrences(of: "'", with: "'\\''") + "'" }
