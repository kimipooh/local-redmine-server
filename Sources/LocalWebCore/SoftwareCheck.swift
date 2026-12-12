import Foundation

public enum BinaryVersion: Equatable, Sendable {
    case installed(String)
    case installedUnknownVersion
    case missing
    case unavailable

    public var label: String {
        switch self {
        case .installed(let version): version
        case .installedUnknownVersion: coreText("softwareCheck.installed-unknown-version")
        case .missing: coreText("discovery.not-installed")
        case .unavailable: coreText("softwareCheck.unavailable")
        }
    }

    var brewReleaseVersion: String? {
        guard case .installed(let version) = self else { return nil }
        return version.split(separator: "-", maxSplits: 1).first.map(String.init)
    }

    static func readHomebrew(_ executable: URL) -> Self {
        read(executable, arguments: ["--version"],
             pattern: #"\AHomebrew ([0-9]+(?:\.[0-9]+)+(?:-[0-9]+-g[0-9a-fA-F]+)?(?:-dirty)?)[ \r]*$"#,
             unrecognized: .installedUnknownVersion)
    }

    static func read(_ executable: URL, arguments: [String], pattern: String, unrecognized: Self = .unavailable,
                     run: (URL, [String]) -> CommandResult = { command($0, $1) }) -> Self {
        guard fs.fileExists(atPath: executable.path) else { return .missing }
        let result = run(executable, arguments)
        guard result.ok else { return .unavailable }
        guard let expression = try? NSRegularExpression(pattern: pattern, options: .anchorsMatchLines),
              let match = expression.firstMatch(in: result.text, range: NSRange(result.text.startIndex..., in: result.text)),
              let version = Range(match.range(at: 1), in: result.text) else { return unrecognized }
        return .installed(String(result.text[version]))
    }
}

public struct SoftwareCheck: Sendable {
    public enum Section: Sendable {
        case stack, redmine, databaseAdministration

        static func forFormula(_ formula: String, stackFormulas: [String]) -> Self {
            if stackFormulas.contains(formula) { return .stack }
            switch formula {
            case "ruby": return .redmine
            case "phpmyadmin": return .databaseAdministration
            default: return .stack
            }
        }
    }

    public var stackItems: [Item] { items.filter { $0.section == .stack } }
    public var redmineItems: [Item] { items.filter { $0.section == .redmine } }
    public var databaseAdministrationItems: [Item] { items.filter { $0.section == .databaseAdministration } }

    public struct Item: Identifiable, Sendable {
        public var id: String { name }
        public let name: String
        public let formula: String?
        public let reasons: [String]
        public let section: Section
        public var required: Bool { !reasons.isEmpty }
        public let installed: BinaryVersion
        public let update: String?
        public let updateKnown: Bool

        public var command: String? {
            guard let formula else { return installed == .missing ? nil : (update == nil ? nil : "brew update") }
            if installed == .missing { return "brew install \(formula)" }
            return update == nil ? nil : "brew upgrade \(formula)"
        }
    }

    public enum Freshness: Equatable, Sendable {
        case recent(Date)
        case stale(Date)
        case unknown

        static func evaluate(_ date: Date?, now: Date = Date()) -> Self {
            guard let date, date <= now else { return .unknown }
            return now.timeIntervalSince(date) >= 7 * 24 * 60 * 60 ? .stale(date) : .recent(date)
        }
    }

    public let items: [Item]
    public let freshness: Freshness
}

private struct BrewFormula: Decodable {
    struct Versions: Decodable { let stable: String? }
    let name: String
    let versions: Versions
    let revision: Int

    var packageVersion: String? {
        guard let stable = versions.stable, revision >= 0 else { return nil }
        return revision == 0 ? stable : "\(stable)_\(revision)"
    }
}

struct BrewFormulaInfo: Decodable {
    private let formulae: [BrewFormula]

    static func versions(from payload: Data) -> [String: String]? {
        guard let info = try? JSONDecoder().decode(Self.self, from: payload) else { return nil }
        return versions(info.formulae)
    }

    static func cachedVersions(at url: URL) -> [String: String]? {
        struct Envelope: Decodable { let payload: String }
        guard let data = try? Data(contentsOf: url),
              let envelope = try? JSONDecoder().decode(Envelope.self, from: data) else { return nil }
        let base64 = envelope.payload.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let payload = Data(base64Encoded: base64 + String(repeating: "=", count: (4 - base64.count % 4) % 4)),
              let formulae = try? JSONDecoder().decode([BrewFormula].self, from: payload) else { return nil }
        return versions(formulae)
    }

    private static func versions(_ formulae: [BrewFormula]) -> [String: String] {
        formulae.reduce(into: [:]) { result, formula in
            result[formula.name] = formula.packageVersion
        }
    }
}

extension SoftwareCheck.Item {
    static func assess(name: String, formula: String?, reasons: [String], installed: BinaryVersion,
                       packageVersion: String?, candidate: String?, section: SoftwareCheck.Section = .stack) -> Self {
        func components(_ value: String?) -> (version: [Int], revision: Int)? {
            guard let value, matches(value, #"^[0-9]+(?:\.[0-9]+)+(?:_[0-9]+)?\z"#) else { return nil }
            let parts = value.split(separator: "_")
            let numbers = parts[0].split(separator: ".")
            let version = numbers.compactMap { Int($0) }
            guard version.count == numbers.count,
                  let revision = Int(parts.count == 2 ? parts[1] : "0") else { return nil }
            return (version, revision)
        }

        let update: String?
        let known: Bool
        if case .installed = installed, let current = components(packageVersion), let available = components(candidate) {
            known = true
            let newer = current.version == available.version ? current.revision < available.revision
                : current.version.lexicographicallyPrecedes(available.version)
            update = newer ? candidate : nil
        } else {
            known = false
            update = nil
        }
        return Self(name: name, formula: formula, reasons: reasons, section: section, installed: installed, update: update, updateKnown: known)
    }
}

public extension LocalStack {
    func discoverPHP() -> [PHPInstallation] {
        softwarePrefix.map(Discovery.php(in:)) ?? []
    }

    func serviceVersions() -> [String: BinaryVersion] {
        guard let prefix = softwarePrefix else { return ["apache": .missing, "mariadb": .missing] }
        let settings = Settings(sharedRoot: layout.root, brewPrefix: prefix, sitePort: 0, healthPort: 0)
        return [
            "apache": .read(settings.httpd, arguments: ["-v"], pattern: #"^Server version: Apache/([0-9]+(?:\.[0-9]+)+)\b"#),
            "mariadb": .read(settings.maria.appending(path: "bin/mariadbd"), arguments: ["--version"],
                             pattern: #"\b([0-9]+(?:\.[0-9]+)+)-MariaDB\b"#),
        ]
    }

    func checkSoftware(sites: [DashboardSite], htdocsPHP: String?, php: [PHPInstallation])
        -> (report: SoftwareCheck, services: [String: BinaryVersion]) {
        let prefix = softwarePrefix
        let services = serviceVersions()
        var reasons: [String: [String]] = [
            "httpd": [coreText("softwareCheck.used-serve-sites")],
            "mariadb@11.8": sites.filter(\.usesDatabase).map { coreText("softwareCheck.uses-database", String(describing: $0.name)) },
        ]
        var phpNames: [String: String] = [:]
        for series in Set(sites.compactMap(\.php) + [htdocsPHP].compactMap { $0 }) where validSeries(series) {
            let installation = php.first { $0.series == series }
            let formula = installation?.cli.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent ?? "php@\(series)"
            phpNames[series] = formula
            reasons[formula, default: []] += sites.filter { $0.php == series }.map { coreText("softwareCheck.used-by", String(describing: $0.name)) }
            if htdocsPHP == series { reasons[formula, default: []].append(coreText("softwareCheck.selected-apache-php-mode")) }
        }

        let brew = prefix.map { BinaryVersion.readHomebrew($0.appending(path: "bin/brew")) } ?? .missing
        let repository = prefix.map { $0.path == "/usr/local" ? $0.appending(path: "Homebrew") : $0 }
        let brewCandidate = repository.flatMap {
            Self.localGit($0, ["tag", "--list", "--sort=-version:refname"]).split(whereSeparator: \.isNewline)
                .map(String.init).first { matches($0, #"^[0-9]+\.[0-9]+\.[0-9]+\z"#) }
        }
        var items: [SoftwareCheck.Item] = [
            .assess(name: "Homebrew", formula: nil, reasons: [coreText("softwareCheck.used-install-manage-apache-mariadb-php")],
                    installed: brew, packageVersion: brew.brewReleaseVersion, candidate: brewCandidate),
        ]

        let sortedPHP = phpNames.keys.sorted { $0.compare($1, options: .numeric) == .orderedAscending }
        let formulas = ["httpd", "mariadb@11.8"] + sortedPHP.compactMap { phpNames[$0] }
        let allFormulas = (formulas + ["ruby"]).reduce(into: [String]()) {
            if !$0.contains($1) { $0.append($1) }
        }
        let redmineSoftware = prefix.map { RedmineSoftware(settings: Settings(sharedRoot: layout.root, brewPrefix: $0,
                                                                             sitePort: 0, healthPort: 0)) }
        let metadata = localFormulaInfo(repository: repository, prefix: prefix, names: allFormulas)
        for formula in allFormulas {
            let opt = prefix?.appending(path: "opt/\(formula)")
            let keg = opt.map(canonical)
            let receipt = keg.flatMap { try? Data(contentsOf: $0.appending(path: "INSTALL_RECEIPT.json")) }
                .flatMap { (try? JSONSerialization.jsonObject(with: $0)) as? [String: Any] }
            let tap = (receipt?["source"] as? [String: Any])?["tap"] as? String
            let package = receipt == nil ? nil : keg?.lastPathComponent
            let candidate = tap == nil || tap == "homebrew/core" ? metadata.versions[formula] : nil
            let section: SoftwareCheck.Section = redmineOnly ? .redmine : .forFormula(formula, stackFormulas: formulas)
            let installed: BinaryVersion
            let name: String
            switch formula {
            case "httpd":
                name = "Apache"
                installed = services["apache"] ?? .unavailable
            case "mariadb@11.8":
                name = "MariaDB"
                installed = services["mariadb"] ?? .unavailable
            case "ruby":
                name = "Ruby (≥ 4.0.4)"
                installed = redmineSoftware?.version(formula) ?? .missing
            default:
                let series = phpNames.first(where: { $0.value == formula })?.key ?? formula
                name = "PHP \(series)"
                if let found = php.first(where: { $0.series == series }), found.fpm != nil {
                    installed = .installed(found.version)
                } else {
                    installed = opt.map { fs.fileExists(atPath: $0.path) } == true ? .unavailable : .missing
                }
            }
            let itemReasons: [String]
            switch section {
            case .stack: itemReasons = reasons[formula, default: []]
            case .redmine:
                itemReasons = formula == "ruby" ? [coreText("softwareCheck.redmine-runtime")]
                    : (formula == "httpd" ? reasons[formula, default: []] : [coreText("softwareCheck.redmine-database")])
            case .databaseAdministration: itemReasons = []
            }
            items.append(.assess(name: name, formula: formula, reasons: itemReasons,
                                 installed: installed, packageVersion: package, candidate: candidate, section: section))
        }
        items.append(.assess(name: "Bundler", formula: nil, reasons: [coreText("softwareCheck.redmine-bundler")],
                             installed: redmineSoftware?.bundlerVersion() ?? .missing,
                             packageVersion: nil, candidate: nil, section: .redmine))
        items.append(.assess(name: "mod_proxy_http", formula: nil, reasons: [coreText("softwareCheck.redmine-apache-module")],
                             installed: redmineSoftware?.version("mod_proxy_http") ?? .missing,
                             packageVersion: nil, candidate: nil, section: .redmine))
        return (SoftwareCheck(items: items, freshness: .evaluate(metadata.date)), services)
    }

    private var softwarePrefix: URL? {
        if let settings = try? decode(Settings.self, from: layout.settings) { return settings.brewPrefix }
        return Discovery.brewPrefix()
    }

    private static func localGit(_ repository: URL, _ arguments: [String]) -> String {
        systemCommand("/usr/bin/git", ["--no-optional-locks", "-C", repository.path] + arguments, timeout: 3)
    }

    private func localFormulaInfo(repository: URL?, prefix: URL?, names: [String])
        -> (versions: [String: String], date: Date?) {
        guard let repository, let prefix else { return ([:], nil) }
        let core = repository.appending(path: "Library/Taps/homebrew/homebrew-core")
        let local = names.filter { name in
            guard let initial = name.first else { return false }
            return fs.fileExists(atPath: core.appending(path: "Formula/\(initial)/\(name).rb").path)
        }
        if !local.isEmpty {
            // Force the local tap. Without this, an info request can download or rewrite the API cache.
            var environment = commandEnvironment
            environment["HOMEBREW_NO_INSTALL_FROM_API"] = "1"
            let result = command(prefix.appending(path: "bin/brew"), ["info", "--json=v2", "--formula"] + local,
                                 environment: environment, timeout: 8, captureErrors: false)
            if result.ok, let versions = BrewFormulaInfo.versions(from: Data(result.text.utf8)) {
                let head = Self.localGit(core, ["log", "-1", "--format=%ct"])
                return (versions, TimeInterval(head).map(Date.init(timeIntervalSince1970:)))
            }
            return ([:], nil)
        }
        let cache = fs.homeDirectoryForCurrentUser.appending(path: "Library/Caches/Homebrew/api/formula.jws.json")
        guard let versions = BrewFormulaInfo.cachedVersions(at: cache) else { return ([:], nil) }
        return (versions, try? cache.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate)
    }
}
