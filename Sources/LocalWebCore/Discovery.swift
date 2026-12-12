import Foundation

public struct PHPInstallation: Sendable {
    public let series: String
    public let version: String
    public let cli: URL
    public let fpm: URL?
}

public enum Discovery {
    static func brewPrefix() -> URL? {
        ["/opt/homebrew", "/usr/local"].map { URL(fileURLWithPath: $0) }.first {
            fs.isExecutableFile(atPath: $0.appending(path: "bin/brew").path)
        }
    }

    public static func php() -> [PHPInstallation] {
        brewPrefix().map(php(in:)) ?? []
    }

    static func php(in prefix: URL) -> [PHPInstallation] {
        php(in: prefix, fpmCommand: { command($0, $1) })
    }

    static func php(in prefix: URL, fpmCommand: (URL, [String]) -> CommandResult) -> [PHPInstallation] {
        php(in: prefix, fpmCommand: fpmCommand, checkForWriter: {})
    }

    static func php(in prefix: URL, fpmCommand: (URL, [String]) -> CommandResult,
                    checkForWriter: () throws -> Void) rethrows -> [PHPInstallation] {
        let opt = prefix.appending(path: "opt")
        let names = (try? fs.contentsOfDirectory(atPath: opt.path)) ?? []
        var discovered: [String: PHPInstallation] = [:]
        for name in names.sorted() where name == "php" || matches(name, #"^php@[0-9]+\.[0-9]+\z"#) {
            try checkForWriter()
            let base = opt.appending(path: name)
            let cli = base.appending(path: "bin/php")
            let fpm = base.appending(path: "sbin/php-fpm")
            let result = command(cli, ["-n", "-r", "echo PHP_VERSION;"])
            guard result.ok,
                  let range = result.text.range(of: #"^[0-9]+\.[0-9]+"#, options: .regularExpression)
            else { continue }
            let series = String(result.text[range])
            let fpmResult = fpmCommand(fpm, ["-n", "-v"])
            let usable = fpmResult.ok && fpmResult.text.split(separator: "\n").first?.hasPrefix("PHP \(result.text) ") == true
            if discovered[series] == nil || (discovered[series]?.fpm == nil && usable) {
                discovered[series] = PHPInstallation(series: series, version: result.text, cli: cli, fpm: usable ? fpm : nil)
            }
        }
        return discovered.values.sorted { $0.series.compare($1.series, options: .numeric) == .orderedAscending }
    }

    public static func doctor(redmineOnly: Bool = false) -> [String] {
        func system(_ path: String, _ args: [String]) -> String {
            let value = systemCommand(path, args)
            return value.isEmpty ? coreText("discovery.missing-or-unavailable") : value
        }
        var lines = [
            "CPU: \(system("/usr/sbin/sysctl", ["-n", "machdep.cpu.brand_string"])) (\(system("/usr/bin/uname", ["-m"])))",
            "macOS: \(system("/usr/bin/sw_vers", ["-productVersion"]))",
            coreText("discovery.active-developer-directory", String(describing: system("/usr/bin/xcode-select", ["-p"]))),
            "Xcode: \(system("/usr/bin/xcodebuild", ["-version"]).replacingOccurrences(of: "\n", with: " / "))",
            "CLT: \(system("/usr/sbin/pkgutil", ["--pkg-info", "com.apple.pkg.CLTools_Executables"]).split(separator: "\n").first(where: { $0.hasPrefix("version:") }).map(String.init) ?? coreText("discovery.missing-or-unavailable"))",
            "Swift: \(system("/usr/bin/swift", ["--version"]).replacingOccurrences(of: "\n", with: " / "))",
        ]
        if let prefix = brewPrefix() {
            let brew = prefix.appending(path: "bin/brew").path
            lines.append("Homebrew: \(brew) — \(system(brew, ["--version"]))")
            let cellar = prefix.appending(path: "Cellar")
            let formulas = (try? fs.contentsOfDirectory(atPath: cellar.path)) ?? []
            let names = Set(["php", "ruby", "phpmyadmin", "httpd", "mariadb@11.8"]
                + (redmineOnly ? [] : ["wp-cli", "mysql@8.4"])
                + formulas.filter { matches($0, #"^php@[0-9]+\.[0-9]+\z"#) })
            for name in names.sorted() {
                let versions = ((try? fs.contentsOfDirectory(atPath: cellar.appending(path: name).path)) ?? [])
                    .filter { $0.first?.isNumber == true }.sorted()
                lines.append("  \(name): \(versions.isEmpty ? coreText("discovery.not-installed") : versions.joined(separator: ", "))")
            }
            let redmine = RedmineSoftware(settings: Settings(sharedRoot: prefix, brewPrefix: prefix, sitePort: 0, healthPort: 0))
            for name in ["ruby", "mod_proxy_http"] {
                lines.append("  Redmine / \(name): \(redmine.version(name).label)")
            }
        } else {
            lines.append(coreText("discovery.homebrew-not-found"))
        }
        let documents = fs.homeDirectoryForCurrentUser.appending(path: "Documents")
        if let bytes = (try? fs.attributesOfFileSystem(forPath: documents.path))?[.systemFreeSize] as? NSNumber {
            lines.append(coreText("discovery.free-space", String(describing: ByteCountFormatter.string(fromByteCount: bytes.int64Value, countStyle: .file))))
        } else { lines.append(coreText("discovery.free-space-unavailable")) }
        let cloud = systemCommand("/usr/bin/defaults", ["read", "com.apple.finder", "FXICloudDriveDocuments"])
        switch cloud {
        case "0", "false": lines.append(coreText("discovery.icloud-sync-documents-off"))
        case "1", "true": lines.append(coreText("discovery.icloud-sync-documents-keep-running-database-outside"))
        default: lines.append(coreText("discovery.icloud-sync-documents-unknown"))
        }
        return redmineOnly ? lines : lines + mamp()
    }

    static func mampRoots() -> [URL] {
        let root = URL(fileURLWithPath: "/Applications")
        let apps = (try? fs.contentsOfDirectory(at: root, includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return apps.filter {
            $0.lastPathComponent.lowercased().hasPrefix("mamp")
                && (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
        }
    }

    private static func mamp() -> [String] {
        let roots = mampRoots()
        var lines = roots.isEmpty ? [coreText("discovery.mamp-not-found")] : roots.sorted(by: { $0.path < $1.path }).flatMap { folder in
            let children = (try? fs.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
            var info = ["MAMP: \(folder.path)"] + children.filter {
                $0.lastPathComponent.lowercased().hasPrefix("mamp") && $0.pathExtension == "app"
            }.map { coreText("discovery.app", String(describing: $0.path)) }
            for name in ["htdocs", "db"] {
                let path = folder.appending(path: name).path
                if let destination = try? fs.destinationOfSymbolicLink(atPath: path) {
                    info.append("  \(name): \(destination)")
                } else if fs.fileExists(atPath: path) {
                    info.append("  \(name): \(path)")
                }
            }
            return info
        }
        let settings = mampSettings()
        for (label, value) in [(coreText("discovery.apache-port"), settings.apachePort), (coreText("discovery.nginx-port"), settings.nginxPort),
                               (coreText("discovery.mysql-port"), settings.mysqlPort), ("PHP", settings.php),
                               (coreText("discovery.mysql-series"), settings.mysqlSeries)] {
            lines.append("  \(label): \(value ?? coreText("discovery.not-found"))")
        }
        return lines
    }

    static func mampSettings() -> (apachePort: String?, nginxPort: String?, mysqlPort: String?, php: String?, mysqlSeries: String?) {
        let export = command(URL(fileURLWithPath: "/usr/bin/defaults"), ["export", "de.appsolute.MAMP", "-"])
        let plist = (try? PropertyListSerialization.propertyList(from: Data(export.text.utf8), format: nil)) as? [String: Any]
        func value(_ keys: [String]) -> String? {
            keys.compactMap { key -> String? in
                guard let item = plist?[key] else { return nil }
                let string = String(describing: item)
                return matches(string, #"^[0-9]+(?:\.[0-9]+)*\z"#) ? string : nil
            }.first
        }
        return (value(["apachePort"]), value(["nginxPort"]), value(["mySqlPort"]), value(["phpVersion"]),
                value(["mysqlBranch", "mysqlVersion", "mySqlVersion", "mysqlVersionThatWasLastRun", "selectedMySQLVersion"]))
    }
}
