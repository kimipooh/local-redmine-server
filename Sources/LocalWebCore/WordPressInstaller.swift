import Foundation

struct WordPressInstaller {
    let cli: WordPressCLI
    let setup: WordPressSetup

    init(settings: Settings, layout: Layout, site: Site, php: URL?, setup: WordPressSetup) throws {
        cli = try WordPressCLI(settings: settings, layout: layout, site: site, php: php)
        self.setup = setup
    }

    func download() throws {
        let result = try cli.run(["core", "download", "--locale=\(setup.locale)"], timeout: 180)
        guard result.ok else {
            let reason = result.text.lowercased()
            if reason.contains("curl error") || reason.contains("http request failed") ||
                reason.contains("failed to download") || reason.contains("could not resolve") || result.code == -1 {
                throw LocalWebError(StoredMessage("wordPressInstaller.cannot-download-wordpress-check-network-connection"))
            }
            throw LocalWebError(StoredMessage("wordPressInstaller.cannot-download-wordpress-check-language-code-destination"))
        }
    }

    func configureAndInstall() throws {
        let config = cli.folder.appending(path: "wp-config.php")
        let keys = ["AUTH", "SECURE_AUTH", "LOGGED_IN", "NONCE"]
        let salts = ["KEY", "SALT"].flatMap { suffix in
            keys.map { key in "define('\(key)_\(suffix)', '\(randomSecret())');" }
        }.joined(separator: "\n")
        let generated = try cli.run(["config", "create", "--config-file=\(config.path)", "--skip-check",
                                 "--skip-salts", "--extra-php", "--dbcharset=utf8mb4",
                                 "--dbname=placeholder", "--dbuser=placeholder"], input: salts + "\n")
        guard generated.ok,
              let text = try? String(contentsOf: config, encoding: .utf8) else {
            throw LocalWebError(StoredMessage("wordPressInstaller.wp-cli-could-not-create-wp-config"))
        }
        try save(try localWordPressConfig(text), to: config)

        let url = "http://localhost:\(cli.settings.sitePort)/\(cli.site.path)"
        let installed = try cli.run(["core", "install", "--url=\(url)", "--title=\(cli.site.name)",
                                 "--admin_user=\(setup.username)", "--admin_email=\(setup.email)",
                                 "--locale=\(setup.locale)", "--skip-email", "--prompt=admin_password"],
                                input: setup.password + "\n", timeout: 90, discardOutput: true)
        guard installed.ok else { throw LocalWebError(StoredMessage("wordPressInstaller.cannot-install-wordpress-check-administrator-details-php")) }

        // WordPress can infer the document root URL during installation under a subdirectory.
        for option in ["siteurl", "home"] {
            guard try cli.run(["option", "update", option, url], discardOutput: true).ok else {
                throw LocalWebError(StoredMessage("wordPressInstaller.cannot-set-wordpress-site-url"))
            }
        }
    }
}

struct WordPressCLI {
    let settings: Settings
    let layout: Layout
    let site: Site
    let php: URL

    init(settings: Settings, layout: Layout, site: Site, php: URL?) throws {
        guard fs.isExecutableFile(atPath: settings.brewPrefix.appending(path: "bin/wp").path) else {
            throw LocalWebError(StoredMessage("wordPressInstaller.wp-cli-was-not-found-run-brew"))
        }
        guard let php else { throw LocalWebError(StoredMessage("wordPressInstaller.php-cli-selected-series-was-not-found")) }
        self.settings = settings
        self.layout = layout
        self.site = site
        self.php = php
    }

    var folder: URL { settings.htdocs.appending(path: site.path) }

    func run(_ arguments: [String], input: String = "", timeout: Double = 30,
             discardOutput: Bool = false, captureErrors: Bool = true) throws -> CommandResult {
        let download = arguments.starts(with: ["core", "download"])
        try Database(settings: settings, layout: layout).verifiedDatadir(allowStopped: download)
        var env = commandEnvironment
        env["HOME"] = layout.root.path
        env["LOCALREDMINE_SITE_CONFIG"] = siteConfig(site.id, layout: layout).path
        env["WP_CLI_DISABLE_AUTO_CHECK_UPDATE"] = "1"
        let wpCLI = settings.brewPrefix.appending(path: "bin/wp")
        return command(php, ["-d", "display_errors=stderr", wpCLI.path, "--path=\(folder.path)",
                             "--skip-packages"] + arguments, input: input, environment: env, timeout: timeout,
                       captureErrors: captureErrors, discardOutput: discardOutput, workingDirectory: layout.root)
    }
}
